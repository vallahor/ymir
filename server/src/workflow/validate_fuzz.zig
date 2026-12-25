//! Deterministic workflow check: static graph, template, and Lua lint checks of a `.zon` workflow,
//! then a seeded multi-path fuzz of its compiled Lua on the replay runtime with a host mock: no
//! process, no model, no file write. `ymir-server workflow check` and `zig build workflow_check`
//! run it; the Flow Report states the validated workflow for a confirmation before a paid run.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const journal = @import("journal.zig");
const runtime = @import("runtime.zig");
const zon_workflow = @import("zon_workflow.zig");
const project_workflows = @import("project_workflows.zig");
const run_module = @import("../subagent/run.zig");
const store = @import("../store/store.zig");

const WorkflowSpec = zon_workflow.WorkflowSpec;
const StageSpec = zon_workflow.StageSpec;
const CallbackError = runtime.CallbackError;

pub const DEFAULT_FUZZ_RUNS: u32 = 32;
pub const FUZZ_RUNS_MAX: u32 = 256;
pub const DEFAULT_SEED: u64 = 0x5eed_0f10;
/// The most replays of one fuzz run: each gate and each expired child costs one.
const ROUNDS_MAX: u32 = 512;
const BLOCK_REASONS_MAX: usize = 8;
const REASON_BYTES_MAX: usize = 72;
const TRACE_BYTES_MAX: usize = 2048;
const OWNER = "yw_00000000000f0220";
const FUZZ_TASK = "Fuzz task: exercise every branch of the workflow";
const STEP_LIMIT_TEXT = "workflow exceeded step limit";
const UNKNOWN_STAGE_TEXT = "unknown stage ";
const STAGE_NAME_SEPARATOR = " \u{b7} ";

/// String methods of codemode scripts that a workflow script must not call.
const METHOD_NEEDLES = [_][]const u8{
    ":split(", ":trim(", ":contains(", ":replace(", ":starts_with(", ":ends_with(",
};
/// Built in two parts so that the source holds no literal use of the global or the model.
const FORBIDDEN_GLOBAL = "tostr" ++ "ing(";
const FORBIDDEN_MODEL = "gemini-4" ++ "-carbon";

const AGENT_TEXTS = [_][]const u8{ "", "fuzz output", "{\"ok\":true}", "[]", "line one\nline two" };
const NESTED_OK = "{\"ok\":true,\"status\":\"done\"}";
const NESTED_BLOCKED = "{\"ok\":false,\"status\":\"blocked\",\"feedback\":\"fuzz block\"}";
const CHECK_PASSED = "{\"ok\":true,\"status\":\"passed\",\"summary\":\"fuzz check passed\"}";
const CHECK_FAILED = "{\"ok\":false,\"status\":\"failed\",\"summary\":\"fuzz check failed\"}";
const CHECK_SKIPPED = "{\"ok\":false,\"status\":\"skipped\",\"summary\":\"no checks configured\"}";

pub const Options = struct {
    fuzz_runs: u32 = DEFAULT_FUZZ_RUNS,
    seed: u64 = DEFAULT_SEED,
};

pub const Severity = enum { @"error", warning };

/// The closed set of findings.
pub const Code = enum {
    read,
    parse,
    callbacks,
    compile,
    unreachable_stage,
    no_path_to_done,
    unknown_stage_placeholder,
    unknown_input_placeholder,
    loop_placeholder_outside_loop,
    duplicate_branch_id,
    eval_missing_of,
    unsupported_string_method,
    forbidden_global,
    forbidden_model,
    check_validate_ok,
    fuzz_setup,
    lua_runtime_error,
    /// A replay ran out of `runtime.STEP_BUDGET`: the host fails the run the same way.
    instruction_budget,
    unknown_stage_transition,
    step_limit,
    stuck_replay,
};

const TransitionTarget = enum { done, block };
const LoopPlaceholder = enum { item, index };
const ResultStatus = enum { done, blocked };

pub const Issue = struct {
    severity: Severity,
    code: Code,
    stage: []const u8 = "",
    message: []const u8,
    /// Seed, fuzz mode, input JSON, and stage trace of the run that found a runtime fault.
    reproducer: []const u8 = "",
};

pub const Coverage = struct {
    seed: u64 = 0,
    runs: u32 = 0,
    stages_total: u32 = 0,
    stages_visited: u32 = 0,
    done: u32 = 0,
    blocked: u32 = 0,
};

/// The result of one workflow check; every slice lives in its arena.
pub const Report = struct {
    arena_state: *std.heap.ArenaAllocator,
    name: []const u8,
    spec: ?WorkflowSpec = null,
    issues: std.ArrayList(Issue) = .empty,
    coverage: Coverage = .{},
    visited: []bool = &.{},
    block_reasons: std.ArrayList([]const u8) = .empty,

    fn init(gpa: Allocator, name: []const u8) error{OutOfMemory}!Report {
        const state = try gpa.create(std.heap.ArenaAllocator);
        state.* = .init(gpa);
        errdefer {
            state.deinit();
            gpa.destroy(state);
        }
        return .{ .arena_state = state, .name = try state.allocator().dupe(u8, name) };
    }

    pub fn deinit(self: *Report, gpa: Allocator) void {
        self.arena_state.deinit();
        gpa.destroy(self.arena_state);
        self.* = undefined;
    }

    fn arena(self: *const Report) Allocator {
        return self.arena_state.allocator();
    }

    fn add(
        self: *Report,
        severity: Severity,
        code: Code,
        stage: []const u8,
        comptime fmt: []const u8,
        args: anytype,
    ) error{OutOfMemory}!void {
        const a = self.arena();
        const message = try std.fmt.allocPrint(a, fmt, args);
        try self.issues.append(a, .{
            .severity = severity,
            .code = code,
            .stage = try a.dupe(u8, stage),
            .message = message,
        });
    }

    /// Adds a runtime fault once per code and message, with the reproducer of its first run.
    fn add_runtime(
        self: *Report,
        code: Code,
        message: []const u8,
        plan: *const Plan,
        trace: []const u8,
    ) error{OutOfMemory}!void {
        for (self.issues.items) |issue| {
            if (issue.code == code and std.mem.eql(u8, issue.message, message)) return;
        }
        const a = self.arena();
        const reproducer = try std.fmt.allocPrint(
            a,
            "seed=0x{x} mode={t} args={s} trace={s}",
            .{ plan.seed, plan.mode, plan.args_json, trace },
        );
        try self.issues.append(a, .{
            .severity = .@"error",
            .code = code,
            .message = try a.dupe(u8, message),
            .reproducer = reproducer,
        });
    }

    pub fn count(self: *const Report, severity: Severity) usize {
        var n: usize = 0;
        for (self.issues.items) |issue| {
            if (issue.severity == severity) n += 1;
        }
        return n;
    }

    pub fn passed(self: *const Report) bool {
        return self.count(.@"error") == 0;
    }

    pub fn has(self: *const Report, code: Code) bool {
        for (self.issues.items) |issue| {
            if (issue.code == code) return true;
        }
        return false;
    }

    /// Writes the verdict and the findings; `flow` adds the Flow Report of the workflow.
    pub fn write(self: *const Report, w: *Writer, flow: bool) Writer.Error!void {
        const errors = self.count(.@"error");
        try w.print("workflow {s}: {s} ({d} errors, {d} warnings)\n", .{
            self.name,
            if (errors == 0) "PASS" else "FAIL",
            errors,
            self.count(.warning),
        });
        for (self.issues.items) |issue| {
            try w.print("  {t} {t}", .{ issue.severity, issue.code });
            if (issue.stage.len > 0) try w.print(" [{s}]", .{issue.stage});
            try w.print(": {s}\n", .{issue.message});
            if (issue.reproducer.len > 0) try w.print("    reproducer: {s}\n", .{issue.reproducer});
        }
        if (flow) {
            if (self.spec) |spec| try write_flow(w, spec);
        }
        try self.write_fuzz(w);
        if (flow) try w.print("  verdict: {s}\n", .{if (errors == 0) "PASS" else "FAIL"});
    }

    fn write_fuzz(self: *const Report, w: *Writer) Writer.Error!void {
        const c = self.coverage;
        try w.print("  fuzz: seed=0x{x} runs={d} stages={d}/{d}", .{
            c.seed, c.runs, c.stages_visited, c.stages_total,
        });
        if (self.spec) |spec| {
            if (c.runs > 0 and c.stages_visited < c.stages_total) {
                try w.writeAll(" unvisited=");
                var first = true;
                for (spec.stages, 0..) |stage, i| {
                    if (self.visited[i]) continue;
                    if (!first) try w.writeByte(',');
                    first = false;
                    try w.writeAll(stage.id);
                }
            }
        }
        try w.print(" done={d} blocked={d}\n", .{ c.done, c.blocked });
        for (self.block_reasons.items) |reason| try w.print("    block: {s}\n", .{reason});
    }
};

fn write_flow(w: *Writer, spec: WorkflowSpec) Writer.Error!void {
    try w.writeAll("  inputs:");
    if (spec.inputs.len == 0) try w.writeAll(" none");
    try w.writeByte('\n');
    for (spec.inputs) |input| {
        try w.print("    - {s} required={} default=", .{ input.name, input.required });
        if (input.default) |d| try w.print("\"{s}\"\n", .{d}) else try w.writeAll("none\n");
    }
    try w.print("  root: entry={s} max_revisions={d} callbacks={s} target={s} inline={}\n", .{
        spec.entry orelse spec.stages[0].id,
        spec.max_revisions,
        spec.callbacks orelse "none",
        spec.target orelse "local",
        spec.@"inline",
    });
    try w.writeAll("  stages:\n");
    for (spec.stages) |stage| {
        try w.print("    - {s} kind={t}", .{ stage.id, stage.kind });
        if (stage.role) |role| try w.print(" role={t}", .{role});
        if (stage.workflow) |name| try w.print(" workflow={s}", .{name});
        if (stage.worktree) |wt| try w.print(" worktree={}", .{wt});
        if (stage.of) |of| try w.print(" of={s}", .{of});
        try w.print(" on_ok={s} on_fail={s}", .{ stage.on_ok, stage.on_fail });
        try w.print(" before={} validate={} next={}", .{
            stage.before != null, stage.validate != null, stage.next != null,
        });
        if (stage.branches.len > 0) {
            try w.writeAll(" branches=");
            for (stage.branches, 0..) |branch, i| {
                if (i > 0) try w.writeByte(',');
                try w.writeAll(branch.id);
                if (branch.role) |role| try w.print(":{t}", .{role});
                if (branch.workflow) |name| try w.print(":workflow={s}", .{name});
            }
        }
        try w.writeByte('\n');
    }
}

/// Checks one `.zon` workflow source; `callbacks_lua` is its loaded `.callbacks` module.
pub fn check_workflow(
    gpa: Allocator,
    name: []const u8,
    source: []const u8,
    callbacks_lua: ?[]const u8,
    opts: Options,
) error{OutOfMemory}!Report {
    var report: Report = try .init(gpa, name);
    errdefer report.deinit(gpa);
    const arena = report.arena();
    const spec = switch (try zon_workflow.parse_spec(gpa, arena, source, report.name)) {
        .ok => |s| s,
        .invalid => |msg| {
            defer gpa.free(msg);
            try report.add(.@"error", .parse, "", "{s}", .{msg});
            return report;
        },
    };
    if (spec.stages.len == 0) {
        try report.add(.@"error", .parse, "", "the workflow has no stage", .{});
        return report;
    }
    report.spec = spec;
    report.coverage = .{ .seed = opts.seed, .stages_total = @intCast(spec.stages.len) };
    report.visited = try arena.alloc(bool, spec.stages.len);
    @memset(report.visited, false);

    var compiled = try zon_workflow.parse_and_compile_with_callbacks(
        gpa,
        source,
        report.name,
        callbacks_lua,
    );
    defer compiled.deinit(gpa);
    switch (compiled) {
        .ok => {},
        .invalid => |msg| try report.add(.@"error", .compile, "", "{s}", .{msg}),
    }
    try check_graph(&report, spec, callbacks_lua);
    try check_templates(&report, spec);
    try check_branch_ids(&report, spec);
    try check_roles(&report, spec);
    try check_lua(&report, spec, callbacks_lua);
    switch (compiled) {
        .ok => |code| try fuzz(gpa, &report, code, opts),
        .invalid => {},
    }
    return report;
}

/// Reads the workflow at `path` and its sibling `.callbacks` module, then checks it.
pub fn check_file(
    gpa: Allocator,
    io: std.Io,
    path: []const u8,
    opts: Options,
) error{OutOfMemory}!Report {
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(run_module.WORKFLOW_CODE_MAX);
    const source = cwd.readFileAlloc(io, path, gpa, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            var report: Report = try .init(gpa, path);
            errdefer report.deinit(gpa);
            try report.add(.@"error", .read, "", "cannot read the workflow: {t}", .{err});
            return report;
        },
    };
    defer gpa.free(source);
    const callbacks_name = try zon_workflow.peek_callbacks_path(gpa, source);
    defer if (callbacks_name) |n| gpa.free(n);
    var callbacks: ?[]u8 = null;
    defer if (callbacks) |c| gpa.free(c);
    if (callbacks_name) |n| {
        const dir = std.fs.path.dirname(path) orelse ".";
        switch (try project_workflows.read_callbacks(gpa, io, dir, n)) {
            .ok => |bytes| callbacks = bytes,
            .refused => |refusal| {
                defer gpa.free(refusal.detail);
                var report: Report = try .init(gpa, path);
                errdefer report.deinit(gpa);
                try report.add(.@"error", .callbacks, "", "{s}", .{refusal.detail});
                return report;
            },
        }
    }
    return check_workflow(gpa, path, source, callbacks, opts);
}

fn stage_index(spec: WorkflowSpec, id: []const u8) ?usize {
    for (spec.stages, 0..) |stage, i| {
        if (std.mem.eql(u8, stage.id, id)) return i;
    }
    return null;
}

fn has_quoted(arena: Allocator, text: []const u8, id: []const u8) error{OutOfMemory}!bool {
    const double = try std.fmt.allocPrint(arena, "\"{s}\"", .{id});
    if (std.mem.find(u8, text, double) != null) return true;
    const single = try std.fmt.allocPrint(arena, "'{s}'", .{id});
    return std.mem.find(u8, text, single) != null;
}

/// Static reachability: forward from `entry`, backward from `"done"`. A `.next` router reaches
/// the stages its source or the callbacks module names in quotes, or every stage when none.
fn check_graph(
    report: *Report,
    spec: WorkflowSpec,
    callbacks_lua: ?[]const u8,
) error{OutOfMemory}!void {
    const arena = report.arena();
    const n = spec.stages.len;
    if (n == 0 or n > zon_workflow.STAGES_MAX) return;
    const edges = try arena.alloc(bool, n * n);
    @memset(edges, false);
    const to_done = try arena.alloc(bool, n);
    @memset(to_done, false);
    for (spec.stages, 0..) |stage, i| {
        for ([_][]const u8{ stage.on_ok, stage.on_fail }) |target| {
            if (std.meta.stringToEnum(TransitionTarget, target)) |special| {
                switch (special) {
                    .done => to_done[i] = true,
                    .block => {},
                }
            } else if (stage_index(spec, target)) |j| {
                edges[i * n + j] = true;
            }
        }
        const router = stage.next orelse continue;
        var named = false;
        for (spec.stages, 0..) |other, j| {
            var hit = try has_quoted(arena, router, other.id);
            if (!hit) {
                if (callbacks_lua) |cb| hit = try has_quoted(arena, cb, other.id);
            }
            if (hit) {
                edges[i * n + j] = true;
                named = true;
            }
        }
        if (!named) {
            for (0..n) |j| edges[i * n + j] = true;
            to_done[i] = true;
        } else if (try has_quoted(arena, router, "done")) {
            to_done[i] = true;
        }
        if (callbacks_lua) |cb| {
            if (try has_quoted(arena, cb, "done")) to_done[i] = true;
        }
    }

    const reach = try arena.alloc(bool, n);
    @memset(reach, false);
    const entry_id = spec.entry orelse spec.stages[0].id;
    const entry = stage_index(spec, entry_id) orelse return;
    reach[entry] = true;
    var changed = true;
    while (changed) {
        changed = false;
        for (0..n) |i| {
            if (!reach[i]) continue;
            for (0..n) |j| {
                if (edges[i * n + j] and !reach[j]) {
                    reach[j] = true;
                    changed = true;
                }
            }
        }
    }
    changed = true;
    while (changed) {
        changed = false;
        for (0..n) |i| {
            if (to_done[i]) continue;
            for (0..n) |j| {
                if (edges[i * n + j] and to_done[j]) {
                    to_done[i] = true;
                    changed = true;
                    break;
                }
            }
        }
    }
    for (spec.stages, 0..) |stage, i| {
        if (!reach[i]) {
            try report.add(.@"error", .unreachable_stage, stage.id, "stage \"{s}\" is not " ++
                "reachable from entry \"{s}\"", .{ stage.id, entry_id });
        } else if (!to_done[i]) {
            const is_block = if (std.meta.stringToEnum(TransitionTarget, stage.on_ok)) |sp|
                switch (sp) {
                    .block => true,
                    .done => false,
                }
            else
                false;
            if (!is_block) {
                try report.add(
                    .@"error",
                    .no_path_to_done,
                    stage.id,
                    "stage \"{s}\" has no path to \"done\" " ++
                        "(set on_ok = \"block\" for an error sink)",
                    .{stage.id},
                );
            }
        }
    }
}

fn is_plain_key(key: []const u8) bool {
    if (key.len == 0) return false;
    for (key) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') return false;
    }
    return true;
}

fn is_stage_or_branch(spec: WorkflowSpec, id: []const u8) bool {
    for (spec.stages) |stage| {
        if (std.mem.eql(u8, stage.id, id)) return true;
        for (stage.branches) |branch| {
            if (std.mem.eql(u8, branch.id, id)) return true;
        }
    }
    return false;
}

fn is_input(spec: WorkflowSpec, name: []const u8) bool {
    for (spec.inputs) |input| {
        if (std.mem.eql(u8, input.name, name)) return true;
    }
    return false;
}

fn check_template(
    report: *Report,
    spec: WorkflowSpec,
    stage_id: []const u8,
    text: []const u8,
    in_loop: bool,
) error{OutOfMemory}!void {
    var at: usize = 0;
    while (std.mem.findScalar(u8, text[at..], '{')) |rel| {
        const open = at + rel;
        at = open + 1;
        const close = open + 1 + (std.mem.findScalar(u8, text[open + 1 ..], '}') orelse break);
        const key = text[open + 1 .. close];
        if (!is_plain_key(key)) continue;
        if (std.mem.startsWith(u8, key, "stage.")) {
            if (!is_stage_or_branch(spec, key["stage.".len..])) {
                try report.add(.@"error", .unknown_stage_placeholder, stage_id, "{{{s}}} names " ++
                    "no stage or parallel branch", .{key});
            }
        } else if (std.mem.startsWith(u8, key, "input.")) {
            if (!is_input(spec, key["input.".len..])) {
                try report.add(.@"error", .unknown_input_placeholder, stage_id, "{{{s}}} names " ++
                    "no declared input", .{key});
            }
        } else if (!in_loop) {
            if (std.meta.stringToEnum(LoopPlaceholder, key)) |ph| {
                switch (ph) {
                    .item, .index => try report.add(
                        .@"error",
                        .loop_placeholder_outside_loop,
                        stage_id,
                        "{{{s}}} is only set inside a .loop stage",
                        .{key},
                    ),
                }
            }
        }
    }
}

fn check_templates(report: *Report, spec: WorkflowSpec) error{OutOfMemory}!void {
    if (spec.agent_defaults.instructions) |text| {
        try check_template(report, spec, "", text, false);
    }
    for (spec.stages) |stage| {
        const in_loop = stage.kind == .loop;
        if (stage.task) |text| try check_template(report, spec, stage.id, text, in_loop);
        if (stage.instructions) |text| try check_template(report, spec, stage.id, text, in_loop);
        if (stage.question) |text| try check_template(report, spec, stage.id, text, in_loop);
        for (stage.branches) |branch| {
            if (branch.task) |text| try check_template(report, spec, stage.id, text, false);
            if (branch.instructions) |text| {
                try check_template(report, spec, stage.id, text, false);
            }
        }
    }
}

fn check_roles(report: *Report, spec: WorkflowSpec) error{OutOfMemory}!void {
    for (spec.stages) |stage| {
        if (stage.role == .eval and stage.of == null) {
            try report.add(.@"error", .eval_missing_of, stage.id, "stage \"{s}\" has role " ++
                ".eval without an .of target", .{stage.id});
        }
    }
}

fn check_branch_ids(report: *Report, spec: WorkflowSpec) error{OutOfMemory}!void {
    for (spec.stages, 0..) |stage, si| {
        for (stage.branches, 0..) |branch, bi| {
            const first = first: for (spec.stages[0 .. si + 1], 0..) |other, oi| {
                const end = if (oi == si) bi else other.branches.len;
                for (other.branches[0..end]) |prior| {
                    if (std.mem.eql(u8, prior.id, branch.id)) break :first false;
                }
            } else true;
            if (first) {
                var copies: usize = 0;
                for (spec.stages) |other| {
                    for (other.branches) |b| {
                        if (std.mem.eql(u8, b.id, branch.id)) copies += 1;
                    }
                }
                if (copies > 1) {
                    try report.add(.@"error", .duplicate_branch_id, stage.id, "parallel branch " ++
                        "id \"{s}\" appears {d} times (models={{<branch_id>=...}} is ambiguous)", .{
                        branch.id, copies,
                    });
                }
            }
        }
    }
}

fn lint_lua(
    report: *Report,
    stage_id: []const u8,
    field: []const u8,
    text: []const u8,
) error{OutOfMemory}!void {
    for (METHOD_NEEDLES) |needle| {
        if (std.mem.find(u8, text, needle) != null) {
            try report.add(.@"error", .unsupported_string_method, stage_id, "{s} calls {s}: the " ++
                "workflow VM has no codemode string methods", .{ field, needle });
        }
    }
    if (std.mem.find(u8, text, FORBIDDEN_GLOBAL) != null) {
        try report.add(.@"error", .forbidden_global, stage_id, "{s} calls {s}: use .. " ++
            "concatenation or string.format", .{ field, FORBIDDEN_GLOBAL });
    }
    // A guard may name the model to refuse it (e.g. `local BANNED = "..."`); only an
    // assignment to a non-guard identifier selects it.
    const assigned = [_][]const u8{
        "= \"" ++ FORBIDDEN_MODEL, "=\"" ++ FORBIDDEN_MODEL,
        "= '" ++ FORBIDDEN_MODEL,  "='" ++ FORBIDDEN_MODEL,
    };
    for (assigned) |needle| {
        var at: usize = 0;
        while (std.mem.find(u8, text[at..], needle)) |rel| {
            const pos = at + rel;
            at = pos + needle.len;
            if (is_guard_lhs(text, pos)) continue;
            try report.add(.@"error", .forbidden_model, stage_id, "{s} selects the forbidden " ++
                "model {s}", .{ field, FORBIDDEN_MODEL });
            return;
        }
    }
}

fn contains_icase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len > haystack.len) return false;
    for (0..haystack.len - needle.len + 1) |i| {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn is_guard_lhs(text: []const u8, eq_pos: usize) bool {
    var end = eq_pos;
    while (end > 0 and (text[end - 1] == ' ' or text[end - 1] == '\t')) end -= 1;
    var start = end;
    while (start > 0 and (std.ascii.isAlphanumeric(text[start - 1]) or text[start - 1] == '_')) {
        start -= 1;
    }
    const lhs = text[start..end];
    return contains_icase(lhs, "ban") or contains_icase(lhs, "forbid");
}

fn lint_model(report: *Report, stage_id: []const u8, model: ?[]const u8) error{OutOfMemory}!void {
    const name = model orelse return;
    if (std.mem.find(u8, name, FORBIDDEN_MODEL) == null) return;
    try report.add(.@"error", .forbidden_model, stage_id, "model \"{s}\" is forbidden", .{name});
}

fn check_lua(
    report: *Report,
    spec: WorkflowSpec,
    callbacks_lua: ?[]const u8,
) error{OutOfMemory}!void {
    if (callbacks_lua) |cb| try lint_lua(report, "", "callbacks module", cb);
    try lint_model(report, "", spec.agent_defaults.model);
    for (spec.stages) |stage| {
        const fields = [_]struct { []const u8, ?[]const u8 }{
            .{ "before", stage.before },         .{ "validate", stage.validate },
            .{ "next", stage.next },             .{ "script", stage.script },
            .{ "foreach", stage.foreach },       .{ "while_expr", stage.while_expr },
            .{ "until_expr", stage.until_expr }, .{ "args", stage.args },
        };
        for (fields) |field| {
            if (field[1]) |text| try lint_lua(report, stage.id, field[0], text);
        }
        try lint_model(report, stage.id, stage.model);
        for (stage.branches) |branch| {
            if (branch.args) |text| try lint_lua(report, stage.id, "branch args", text);
            try lint_model(report, stage.id, branch.model);
        }
        if (stage.kind == .check) {
            if (stage.validate) |text| {
                if (std.mem.find(u8, text, "result.ok") != null and
                    std.mem.find(u8, text, "skipped") == null)
                {
                    try report.add(.@"error", .check_validate_ok, stage.id, "validate tests " ++
                        "result.ok on a .check stage: a \"skipped\" check then fails", .{});
                }
            }
        }
    }
}

const AgentOutcome = enum { pass, issues, blocked, timed_out };
const CheckOutcome = enum { passed, failed, skipped };
const GateOutcome = enum { approve, reject };
/// The outcome policy of one fuzz run: the first ones are systematic, `random` picks per call.
const Mode = enum {
    happy,
    issues,
    blocked,
    timed_out,
    check_failed,
    check_skipped,
    gate_reject,
    random,
};
/// The value that one fuzz run gives to every declared input (later runs pick per input).
const Mutation = enum {
    defaults,
    omit_optional,
    empty,
    zero,
    negative,
    one,
    large,
    bad_enum,
    bad_json,
    empty_array,
    json_array,
    comma_list,
    oversized_list,
    list_table,
};

const Plan = struct {
    seed: u64,
    mode: Mode,
    args_json: []const u8,
    random: std.Random,
};

fn stage_label(name: []const u8) []const u8 {
    const cut = std.mem.find(u8, name, STAGE_NAME_SEPARATOR) orelse return name;
    return name[0..cut];
}

/// The host of a fuzz run: children end at once with the outcome the plan picks.
const Mock = struct {
    arena: Allocator,
    spec: *const WorkflowSpec,
    mode: Mode,
    random: std.Random,
    children: std.ArrayList(runtime.ChildStatus) = .empty,
    pending: std.ArrayList(AgentOutcome) = .empty,
    replies: std.ArrayList([]const u8) = .empty,
    trace: std.ArrayList(u8) = .empty,

    fn of(ctx: *anyopaque) *Mock {
        return @ptrCast(@alignCast(ctx));
    }

    fn callbacks(m: *Mock) runtime.Callbacks {
        return .{
            .ctx = m,
            .start_child = start_child,
            .lookup_child = lookup_child,
            .list_children = list_children,
            .read_mail = read_mail,
            .send_decide = send_decide,
            .lookup_reply = lookup_reply,
            .start_workflow = start_workflow,
            .dispatch_remote = dispatch_remote,
        };
    }

    fn verbs(m: *Mock) [2]runtime.VerbHandler {
        return .{
            .{ .verb = .check, .name = "check", .call = run_check, .ctx = m },
            .{ .verb = .cancel, .name = "cancel", .call = run_cancel, .ctx = m },
        };
    }

    fn pick(m: *Mock, comptime E: type) E {
        const values = comptime std.enums.values(E);
        return values[m.random.uintLessThan(usize, values.len)];
    }

    fn note(m: *Mock, label: []const u8, outcome: []const u8) error{OutOfMemory}!void {
        if (m.trace.items.len > TRACE_BYTES_MAX) return;
        try m.trace.appendSlice(m.arena, label);
        try m.trace.append(m.arena, '=');
        try m.trace.appendSlice(m.arena, outcome);
        try m.trace.appendSlice(m.arena, "; ");
    }

    fn agent_outcome(m: *Mock) AgentOutcome {
        return switch (m.mode) {
            .issues => .issues,
            .blocked => .blocked,
            .timed_out => .timed_out,
            .random => m.pick(AgentOutcome),
            .happy, .check_failed, .check_skipped, .gate_reject => .pass,
        };
    }

    fn add_child(
        m: *Mock,
        id: []const u8,
        label: []const u8,
        nested: bool,
    ) CallbackError!runtime.StartResult {
        const outcome = m.agent_outcome();
        const id_copy = try m.arena.dupe(u8, id);
        var status: runtime.ChildStatus = .{ .id = id_copy, .state = .running };
        status.result = if (!nested)
            AGENT_TEXTS[m.random.uintLessThan(usize, AGENT_TEXTS.len)]
        else if (outcome == .pass) NESTED_OK else NESTED_BLOCKED;
        switch (outcome) {
            .pass => status.status = .pass,
            .issues => status.status = .issues,
            .blocked => status.status = .blocked,
            .timed_out => {},
        }
        try m.children.append(m.arena, status);
        try m.pending.append(m.arena, outcome);
        try m.note(stage_label(label), @tagName(outcome));
        return .{ .ok = id_copy };
    }

    fn start_child(
        ctx: *anyopaque,
        _: Allocator,
        spec: runtime.ChildSpec,
    ) CallbackError!runtime.StartResult {
        return of(ctx).add_child(spec.id, spec.name, false);
    }

    fn start_workflow(
        ctx: *anyopaque,
        _: Allocator,
        spec: runtime.WorkflowChildSpec,
    ) CallbackError!runtime.StartResult {
        return of(ctx).add_child(spec.id, spec.name, true);
    }

    fn dispatch_remote(
        ctx: *anyopaque,
        _: Allocator,
        _: []const u8,
        spec: runtime.RemoteSpec,
    ) CallbackError!runtime.StartResult {
        return switch (spec) {
            .child => |c| of(ctx).add_child(c.id, c.name, false),
            .workflow => |w| of(ctx).add_child(w.id, w.name, true),
        };
    }

    fn lookup_child(
        ctx: *anyopaque,
        _: Allocator,
        id: []const u8,
    ) CallbackError!?runtime.ChildStatus {
        for (of(ctx).children.items) |child| {
            if (std.mem.eql(u8, child.id, id)) return child;
        }
        return null;
    }

    fn list_children(ctx: *anyopaque, _: Allocator) CallbackError![]const runtime.ChildStatus {
        return of(ctx).children.items;
    }

    fn read_mail(_: *anyopaque, _: Allocator) CallbackError![]const runtime.MailItem {
        return &.{};
    }

    /// The answer that approves the gate that asks `text`.
    fn approve_answer(m: *Mock, text: []const u8) error{OutOfMemory}![]const u8 {
        for (m.spec.stages) |stage| {
            if (stage.kind != .gate) continue;
            const question = stage.question orelse "";
            const literal = question[0 .. std.mem.findScalar(u8, question, '{') orelse
                question.len];
            if (!std.mem.startsWith(u8, text, literal)) continue;
            if (stage.options.len > 0) {
                var suffix: std.ArrayList(u8) = .empty;
                try suffix.appendSlice(m.arena, "\nOptions: ");
                for (stage.options, 0..) |opt, i| {
                    if (i > 0) try suffix.appendSlice(m.arena, " / ");
                    try suffix.appendSlice(m.arena, opt);
                }
                if (!std.mem.endsWith(u8, text, suffix.items)) continue;
            } else if (std.mem.find(u8, text, "\nOptions: ") != null) continue;
            if (stage.approve) |value| return value;
            return if (stage.options.len > 0) stage.options[0] else "approve";
        }
        return "approve";
    }

    fn send_decide(ctx: *anyopaque, _: Allocator, text: []const u8) CallbackError!i64 {
        const m = of(ctx);
        const outcome: GateOutcome = switch (m.mode) {
            .gate_reject => .reject,
            .random => m.pick(GateOutcome),
            else => .approve,
        };
        const answer = switch (outcome) {
            .approve => try m.approve_answer(text),
            .reject => "reject",
        };
        try m.replies.append(m.arena, answer);
        try m.note("gate", @tagName(outcome));
        return @intCast(m.replies.items.len);
    }

    fn lookup_reply(ctx: *anyopaque, _: Allocator, call_id: i64) CallbackError!?[]const u8 {
        const m = of(ctx);
        if (call_id < 1 or call_id > m.replies.items.len) return null;
        return m.replies.items[@intCast(call_id - 1)];
    }

    fn run_check(ctx: ?*anyopaque, _: Allocator, _: []const u8) CallbackError!journal.Outcome {
        const m: *Mock = @ptrCast(@alignCast(ctx.?));
        const outcome: CheckOutcome = switch (m.mode) {
            .check_failed => .failed,
            .check_skipped => .skipped,
            .random => m.pick(CheckOutcome),
            else => .passed,
        };
        try m.note("check", @tagName(outcome));
        return .{ .done = switch (outcome) {
            .passed => CHECK_PASSED,
            .failed => CHECK_FAILED,
            .skipped => CHECK_SKIPPED,
        } };
    }

    fn run_cancel(_: ?*anyopaque, _: Allocator, _: []const u8) CallbackError!journal.Outcome {
        return .{ .done = "{\"ok\":true}" };
    }

    fn complete_ready(m: *Mock) bool {
        var any = false;
        for (m.children.items, m.pending.items) |*child, outcome| {
            if (child.state != .running or outcome == .timed_out) continue;
            child.state = .done;
            any = true;
        }
        return any;
    }
    /// A child with no stage timeout cannot wait forever: it ends as a died run.
    fn expire_running(m: *Mock) void {
        for (m.children.items) |*child| {
            if (child.state != .running) continue;
            child.state = .died;
            child.@"error" = "fuzz: the run timed out";
        }
    }
};

fn append_json_string(
    arena: Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
) error{OutOfMemory}!void {
    try out.append(arena, '"');
    for (text) |c| {
        switch (c) {
            '"', '\\' => {
                try out.append(arena, '\\');
                try out.append(arena, c);
            },
            '\n' => try out.appendSlice(arena, "\\n"),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
}

fn mutation_json(m: Mutation) []const u8 {
    return switch (m) {
        .defaults, .omit_optional => "\"fuzz value\"",
        .empty => "\"\"",
        .zero => "\"0\"",
        .negative => "\"-1\"",
        .one => "\"1\"",
        .large => "\"99\"",
        .bad_enum => "\"not_a_choice\"",
        .bad_json => "\"{bad\"",
        .empty_array => "\"[]\"",
        .json_array => "\"[\\\"a\\\",\\\"b\\\"]\"",
        .comma_list => "\"a,b,c\"",
        .oversized_list => "",
        .list_table => "[\"a\",\"b\"]",
    };
}

fn append_clean_input(
    arena: Allocator,
    out: *std.ArrayList(u8),
    input: zon_workflow.InputSpec,
    first: *bool,
) error{OutOfMemory}!void {
    if (!input.required) return;
    if (!first.*) try out.append(arena, ',');
    first.* = false;
    try append_json_string(arena, out, input.name);
    try out.append(arena, ':');
    if (std.mem.eql(u8, input.name, "task")) {
        try append_json_string(arena, out, FUZZ_TASK);
    } else if (input.default) |def| {
        try append_json_string(arena, out, def);
    } else if (input.example != null or std.mem.eql(u8, input.name, "accept")) {
        try out.appendSlice(arena, "[\"a\",\"b\"]");
    } else {
        try out.appendSlice(arena, "\"fuzz value\"");
    }
}

fn append_mutated_input(
    arena: Allocator,
    out: *std.ArrayList(u8),
    input: zon_workflow.InputSpec,
    picked: Mutation,
    first: *bool,
) error{OutOfMemory}!void {
    // Only a non-text input (an `accept` list, a declared Lua `example`) gets a table.
    const takes_table = input.example != null or std.mem.eql(u8, input.name, "accept");
    const m: Mutation = if (picked == .list_table and !takes_table) .json_array else picked;
    switch (m) {
        .defaults => return,
        .omit_optional => if (!input.required) return,
        else => {},
    }
    if (!first.*) try out.append(arena, ',');
    first.* = false;
    try append_json_string(arena, out, input.name);
    try out.append(arena, ':');
    if (m == .oversized_list) {
        try out.append(arena, '"');
        for (0..zon_workflow.ITERATIONS_MAX + 1) |i| {
            if (i > 0) try out.append(arena, ',');
            try out.print(arena, "i{d}", .{i});
        }
        try out.append(arena, '"');
    } else {
        try out.appendSlice(arena, mutation_json(m));
    }
}

fn fuzz_clean_args(arena: Allocator, spec: WorkflowSpec) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    var first = true;
    if (!is_input(spec, "task")) {
        try out.appendSlice(arena, "\"task\":");
        try append_json_string(arena, &out, FUZZ_TASK);
        first = false;
    }
    for (spec.inputs) |input| {
        try append_clean_input(arena, &out, input, &first);
    }
    try out.append(arena, '}');
    return out.items;
}

fn fuzz_mutated_args(
    arena: Allocator,
    spec: WorkflowSpec,
    mut_run: u32,
    random: std.Random,
) error{OutOfMemory}![]const u8 {
    const mutations = comptime std.enums.values(Mutation);
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    var first = true;
    if (!is_input(spec, "task")) {
        try out.appendSlice(arena, "\"task\":");
        try append_json_string(arena, &out, FUZZ_TASK);
        first = false;
    }
    const modes_len: u32 = @intCast(std.enums.values(Mode).len);
    const wave = mut_run / modes_len;
    const single_target: ?usize = if (spec.inputs.len > 0 and wave % 2 == 0)
        mut_run % spec.inputs.len
    else
        null;
    for (spec.inputs, 0..) |input, idx| {
        if (single_target) |target| {
            if (idx != target) {
                try append_clean_input(arena, &out, input, &first);
                continue;
            }
        }
        const picked = if (mut_run < mutations.len)
            mutations[mut_run]
        else
            mutations[random.uintLessThan(usize, mutations.len)];
        try append_mutated_input(arena, &out, input, picked, &first);
    }
    try out.append(arena, '}');
    return out.items;
}

fn fuzz(gpa: Allocator, report: *Report, code: []const u8, opts: Options) error{OutOfMemory}!void {
    const modes = comptime std.enums.values(Mode);
    const clean_runs: u32 = @intCast(modes.len);
    const total_runs = @min(opts.fuzz_runs, FUZZ_RUNS_MAX);
    const spec = &report.spec.?;
    var mock_arena: std.heap.ArenaAllocator = .init(gpa);
    defer mock_arena.deinit();
    var run: u32 = 0;
    while (run < total_runs) : (run += 1) {
        _ = mock_arena.reset(.retain_capacity);
        const run_alloc = mock_arena.allocator();
        const run_seed = opts.seed +% @as(u64, run) *% 0x9e37_79b9_7f4a_7c15;
        var prng: std.Random.DefaultPrng = .init(run_seed);
        const random = prng.random();
        const is_clean = run < clean_runs;
        const mode: Mode = if (is_clean)
            modes[run]
        else
            modes[(run - clean_runs) % modes.len];
        const args_json = if (is_clean)
            try fuzz_clean_args(run_alloc, spec.*)
        else
            try fuzz_mutated_args(run_alloc, spec.*, run - clean_runs, random);
        const plan: Plan = .{
            .seed = run_seed,
            .mode = mode,
            .args_json = args_json,
            .random = random,
        };
        try run_once(gpa, run_alloc, report, spec, code, &plan);
        report.coverage.runs += 1;
        if (report.has(.fuzz_setup)) break;
    }
    var visited: u32 = 0;
    for (report.visited) |v| visited += @intFromBool(v);
    report.coverage.stages_visited = visited;
}

fn run_once(
    gpa: Allocator,
    run_alloc: Allocator,
    report: *Report,
    spec: *const WorkflowSpec,
    code: []const u8,
    plan: *const Plan,
) error{OutOfMemory}!void {
    var refusal: store.Refusal = .{};
    var db = store.open(.project, ":memory:", .read_write, &refusal) catch |err| {
        try report.add(
            .@"error",
            .fuzz_setup,
            "",
            "cannot open the in-memory journal: {t}",
            .{err},
        );
        return;
    };
    defer db.close();
    var mock: Mock = .{
        .arena = run_alloc,
        .spec = spec,
        .mode = plan.mode,
        .random = plan.random,
    };
    const verbs = mock.verbs();
    var now_ms: i64 = 10_000;
    var round: u32 = 0;
    while (round < ROUNDS_MAX) : (round += 1) {
        var res = try runtime.replay(gpa, .{
            .db = db,
            .owner = OWNER,
            .code = code,
            .args_json = plan.args_json,
            .now_ms = now_ms,
            .callbacks = mock.callbacks(),
            .verbs = &verbs,
        });
        defer res.deinit(gpa);
        switch (res) {
            .done => |text| return finish(run_alloc, report, spec.*, plan, mock.trace.items, text),
            .failed => |text| {
                const budget = std.mem.eql(u8, text, runtime.BUDGET_TEXT);
                const code_of: Code = if (budget) .instruction_budget else .lua_runtime_error;
                return report.add_runtime(code_of, text, plan, mock.trace.items);
            },
            .wait => |w| {
                if (mock.complete_ready()) {
                    now_ms += 1000;
                } else if (w.until_ms > now_ms) {
                    now_ms = w.until_ms;
                } else {
                    mock.expire_running();
                    now_ms += 1000;
                }
            },
            .stage => {
                const text = "the replay asked for an inline stage";
                return report.add_runtime(.stuck_replay, text, plan, mock.trace.items);
            },
        }
    }
    const text = "the workflow did not end within the replay limit";
    try report.add_runtime(.stuck_replay, text, plan, mock.trace.items);
}

fn json_text(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const value = obj.get(key) orelse return "";
    return switch (value) {
        .string => |s| s,
        else => "",
    };
}

fn finish(
    run_alloc: Allocator,
    report: *Report,
    spec: WorkflowSpec,
    plan: *const Plan,
    trace: []const u8,
    text: []const u8,
) error{OutOfMemory}!void {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, run_alloc, text, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                report.coverage.done += 1;
                return;
            },
        };
    if (parsed != .object) {
        report.coverage.done += 1;
        return;
    }
    const obj = parsed.object;
    if (obj.get("outputs")) |outputs| {
        if (outputs == .object) {
            for (outputs.object.keys()) |key| {
                if (stage_index(spec, key)) |i| report.visited[i] = true;
            }
        }
    }
    const status = json_text(obj, "status");
    const feedback = json_text(obj, "feedback");
    const is_done = if (std.meta.stringToEnum(ResultStatus, status)) |st| switch (st) {
        .done => true,
        .blocked => false,
    } else false;
    if (is_done) {
        report.coverage.done += 1;
    } else {
        report.coverage.blocked += 1;
        try note_block_reason(report, json_text(obj, "stage"), feedback);
    }
    if (std.mem.eql(u8, feedback, STEP_LIMIT_TEXT)) {
        try report.add_runtime(.step_limit, STEP_LIMIT_TEXT, plan, trace);
    } else if (std.mem.startsWith(u8, feedback, UNKNOWN_STAGE_TEXT)) {
        try report.add_runtime(.unknown_stage_transition, feedback, plan, trace);
    }
}

fn note_block_reason(
    report: *Report,
    stage: []const u8,
    feedback: []const u8,
) error{OutOfMemory}!void {
    if (report.block_reasons.items.len >= BLOCK_REASONS_MAX) return;
    const line = feedback[0 .. std.mem.findScalar(u8, feedback, '\n') orelse feedback.len];
    var cut = @min(line.len, REASON_BYTES_MAX);
    while (cut > 0 and cut < line.len and (line[cut] & 0xC0) == 0x80) cut -= 1;
    const arena = report.arena();
    const reason = try std.fmt.allocPrint(arena, "{s}: {s}", .{
        if (stage.len > 0) stage else "input",
        if (line.len > 0) line[0..cut] else "(no feedback)",
    });
    for (report.block_reasons.items) |known| {
        if (std.mem.eql(u8, known, reason)) return;
    }
    try report.block_reasons.append(arena, reason);
}

const testing = std.testing;
const bundled = @import("bundled.zig");

fn expect_passed(report: *const Report) !void {
    if (report.passed()) return;
    var buffer: [8192]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    report.write(&w, false) catch |err| {
        std.debug.print("report.write failed: {t}\n", .{err});
    };
    std.debug.print("{s}\n", .{w.buffered()});
    return error.TestUnexpectedResult;
}

const GOOD_ZON =
    \\.{
    \\    .name = "good",
    \\    .description = "Code, check, and review.",
    \\    .when = "tests",
    \\    .callbacks = "good_cb.lua",
    \\    .inputs = .{ .{ .name = "task", .required = true } },
    \\    .stages = .{
    \\        .{ .id = "code", .kind = .agent, .role = .code, .task = "Do {input.task}",
    \\           .on_ok = "verify", .on_fail = "block" },
    \\        .{ .id = "verify", .kind = .check, .on_ok = "review", .on_fail = "code" },
    \\        .{ .id = "review", .kind = .agent, .role = .review, .of = "code",
    \\           .task = "Review {stage.code}", .next = "cb.route(ok)",
    \\           .on_ok = "done", .on_fail = "code" },
    \\    },
    \\}
;
const GOOD_CB =
    \\local M = {}
    \\function M.route(ok)
    \\  if ok then return "done" end
    \\  return "code"
    \\end
    \\return M
;

test "validate_fuzz: a valid workflow with a callbacks module passes with full coverage" {
    const gpa = testing.allocator;
    var report = try check_workflow(gpa, "good.zon", GOOD_ZON, GOOD_CB, .{ .fuzz_runs = 16 });
    defer report.deinit(gpa);
    try expect_passed(&report);
    try testing.expectEqual(@as(u32, 16), report.coverage.runs);
    try testing.expectEqual(report.coverage.stages_total, report.coverage.stages_visited);
    try testing.expect(report.coverage.done > 0 and report.coverage.blocked > 0);

    var again = try check_workflow(gpa, "good.zon", GOOD_ZON, GOOD_CB, .{ .fuzz_runs = 16 });
    defer again.deinit(gpa);
    try testing.expectEqual(report.coverage, again.coverage);

    var buffer: [8192]u8 = undefined;
    var w: Writer = .fixed(&buffer);
    try report.write(&w, true);
    const text = w.buffered();
    try testing.expect(std.mem.find(u8, text, "root: entry=code max_revisions=2") != null);
    try testing.expect(std.mem.find(u8, text, "- review kind=agent role=review of=code") != null);
    try testing.expect(std.mem.find(u8, text, "verdict: PASS") != null);
}

const TRAP_ZON =
    \\.{
    \\    .name = "trap",
    \\    .stages = .{
    \\        .{ .id = "plan", .kind = .agent, .role = .code, .task = "Plan {stage.typo}",
    \\           .on_ok = "cut", .on_fail = "block" },
    \\        .{ .id = "cut", .kind = .script,
    \\           .script = "local parts = (\"a,b\"):split(\",\") return #parts > 0",
    \\           .on_ok = "conv", .on_fail = "block" },
    \\        .{ .id = "conv", .kind = .script, .script = "return
++ " " ++ FORBIDDEN_GLOBAL ++
    \\1) ~= nil", .on_ok = "done", .on_fail = "block" },
    \\        .{ .id = "orphan", .kind = .script, .script = "true",
    \\           .on_ok = "done", .on_fail = "block" },
    \\    },
    \\}
;

test "validate_fuzz: static traps are caught with the stage that holds them" {
    const gpa = testing.allocator;
    var report = try check_workflow(gpa, "trap.zon", TRAP_ZON, null, .{ .fuzz_runs = 4 });
    defer report.deinit(gpa);
    try testing.expect(!report.passed());
    try testing.expect(report.has(.unsupported_string_method));
    try testing.expect(report.has(.unknown_stage_placeholder));
    try testing.expect(report.has(.unreachable_stage));
    try testing.expect(report.has(.forbidden_global));
    for (report.issues.items) |issue| {
        if (issue.code == .unreachable_stage) try testing.expectEqualStrings("orphan", issue.stage);
    }
}

const SKIPPED_CRASH_ZON =
    \\.{
    \\    .name = "skipped_crash",
    \\    .stages = .{
    \\        .{ .id = "build", .kind = .agent, .role = .code, .task = "Build it",
    \\           .on_ok = "verify", .on_fail = "block" },
    \\        .{ .id = "verify", .kind = .check,
    \\    .validate = "local t if result.status == \"skipped\" then return t.x end return ok",
    \\           .on_ok = "done", .on_fail = "block" },
    \\    },
    \\}
;

test "validate_fuzz: a crash on the skipped check branch is caught with a reproducer" {
    const gpa = testing.allocator;
    var report = try check_workflow(gpa, "skip.zon", SKIPPED_CRASH_ZON, null, .{ .fuzz_runs = 8 });
    defer report.deinit(gpa);
    try testing.expect(!report.passed());
    try testing.expect(report.has(.lua_runtime_error));
    for (report.issues.items) |issue| {
        if (issue.code != .lua_runtime_error) continue;
        try testing.expect(std.mem.find(u8, issue.reproducer, "seed=0x") != null);
        try testing.expect(std.mem.find(u8, issue.reproducer, "check=skipped") != null);
        try testing.expect(std.mem.find(u8, issue.reproducer, "args={") != null);
    }
}

const CYCLE_ZON =
    \\.{
    \\    .name = "cycle",
    \\    .max_revisions = 10,
    \\    .stages = .{
    \\        .{ .id = "s1", .kind = .script, .script = "true", .on_ok = "s2" },
    \\        .{ .id = "s2", .kind = .script, .script = "true", .on_ok = "s3" },
    \\        .{ .id = "s3", .kind = .script, .script = "true", .on_ok = "s4" },
    \\        .{ .id = "s4", .kind = .script, .script = "true", .on_ok = "s5" },
    \\        .{ .id = "s5", .kind = .script, .script = "true", .on_ok = "s6" },
    \\        .{ .id = "s6", .kind = .script, .script = "true", .on_ok = "s7" },
    \\        .{ .id = "s7", .kind = .script, .script = "true", .on_ok = "s8" },
    \\        .{ .id = "s8", .kind = .script, .script = "true", .on_ok = "s9" },
    \\        .{ .id = "s9", .kind = .script, .script = "true", .on_ok = "s10" },
    \\        .{ .id = "s10", .kind = .script, .script = "true", .on_ok = "s11" },
    \\        .{ .id = "s11", .kind = .script, .script = "true", .on_ok = "s12" },
    \\        .{ .id = "s12", .kind = .script, .script = "true", .on_ok = "s1" },
    \\    },
    \\}
;

test "validate_fuzz: an endless cycle that reaches the step limit is caught" {
    const gpa = testing.allocator;
    var report = try check_workflow(gpa, "cycle.zon", CYCLE_ZON, null, .{ .fuzz_runs = 2 });
    defer report.deinit(gpa);
    try testing.expect(report.has(.step_limit));
    try testing.expect(report.has(.no_path_to_done));
}

test "validate_fuzz: every bundled workflow passes the static checks and the fuzz" {
    const gpa = testing.allocator;
    try testing.expectEqual(15, bundled.ENTRIES.len);
    for (bundled.ENTRIES) |entry| {
        var report = try check_workflow(gpa, entry.name, entry.source, null, .{ .fuzz_runs = 10 });
        defer report.deinit(gpa);
        try expect_passed(&report);
        try testing.expect(report.coverage.stages_visited > 0);
    }
}

const EVAL_NO_OF_ZON =
    \\.{
    \\    .name = "eval_no_of",
    \\    .stages = .{
    \\        .{ .id = "work", .kind = .agent, .role = .code, .task = "Work",
    \\           .on_ok = "score", .on_fail = "block" },
    \\        .{ .id = "score", .kind = .agent, .role = .eval, .task = "Score it",
    \\           .on_ok = "done", .on_fail = "block" },
    \\    },
    \\}
;

test "validate_fuzz: an eval stage without .of is rejected" {
    const gpa = testing.allocator;
    var report = try check_workflow(gpa, "eval_no_of.zon", EVAL_NO_OF_ZON, null, .{
        .fuzz_runs = 2,
    });
    defer report.deinit(gpa);
    try testing.expect(!report.passed());
    try testing.expect(report.has(.eval_missing_of));
    for (report.issues.items) |issue| {
        if (issue.code == .eval_missing_of) {
            try testing.expectEqualStrings("score", issue.stage);
        }
    }
}

const DYNAMIC_NEXT_ZON =
    \\.{
    \\    .name = "dynamic_next",
    \\    .stages = .{
    \\        .{ .id = "router", .kind = .script, .script = "true",
    \\           .next = "ok and ('tar' .. 'get') or 'done'" },
    \\        .{ .id = "target", .kind = .script, .script = "true",
    \\           .on_ok = "done", .on_fail = "block" },
    \\    },
    \\}
;

test "validate_fuzz: a dynamic-only .next router does not flag stages unreachable" {
    const gpa = testing.allocator;
    var report = try check_workflow(gpa, "dynamic_next.zon", DYNAMIC_NEXT_ZON, null, .{
        .fuzz_runs = 4,
    });
    defer report.deinit(gpa);
    try expect_passed(&report);
    try testing.expect(!report.has(.unreachable_stage));
}

test "project_workflows: listing hides the .callbacks modules of .zon workflows (#3532)" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const ws = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(ws);

    try tmp.dir.createDirPath(io, project_workflows.WORKFLOWS_REL_DIR);
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/workflows/tune.zon",
        .data =
        \\.{ .name = "tune", .callbacks = "tune_cb.lua", .stages = .{
        \\    .{ .id = "a", .kind = .script, .script = "true" },
        \\} }
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/workflows/tune_cb.lua",
        .data = "return {}\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/workflows/other.lua",
        .data = "return 1\n",
    });

    const list = try project_workflows.list_project_workflows(gpa, io, ws);
    defer project_workflows.free_workflow_list(gpa, list);
    try testing.expectEqual(@as(usize, 2), list.len);
    try testing.expectEqualStrings("other", list[0]);
    try testing.expectEqualStrings("tune", list[1]);

    const all = try project_workflows.list_workflows(gpa, io, ws, "");
    defer project_workflows.free_workflow_list(gpa, all);
    for (all) |name| try testing.expect(!std.mem.eql(u8, name, "tune_cb"));
}
