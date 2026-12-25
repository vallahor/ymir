//! Guide hints: one triggered line after a tool batch that names a cheaper form of what the batch
//! did. A hint costs no payload when its case does not happen, unlike fixed prompt text. Each
//! kind fires at most `GUIDE_HINT_MAX` times in a session (Search, Clone and Tests once).
//!
//! The batch comes in as plain calls: a top-level call or a script's nested call, with its
//! arguments as JSON text and its result text. The functions read the calls and the guide's
//! session state; the only file access is the Tests hint's look for a sibling test file.
//!
//! The session state of the hints.

const Guide = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Value = std.json.Value;
const phase_module = @import("guide_phase.zig");
const composite_module = @import("guide_composite.zig");
const route_module = @import("guide_route.zig");
const types = @import("../providers/types.zig");
const tree_print = @import("tree_print.zig");
const ChangedFiles = @import("../harness/changed_files.zig");
const git_run = @import("../git/run.zig");
const helpers = @import("../codemode/helpers.zig");
const effort_escalate = @import("effort_escalate.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const model_text = @import("../harness/model_text.zig");
const NestedOp = @import("../codemode/NestedOp.zig");
const tool_names = @import("../codemode/tool_names.zig");
const Tools = @import("tools.zig").Tools;
const prompts = @import("../prompts/guides.zig");
const texts = @import("../prompts/texts.zig");

gpa: Allocator,
fired: std.enums.EnumArray(Kind, u8) = .initFill(0),
/// The last scout id and its scope; `scouted`: a scout call ran in this session.
scout_id: []u8 = &.{},
scope: []u8 = &.{},
scouted: bool = false,
/// The test files read in this session.
tests_read: std.ArrayList([]u8) = .empty,
/// An edit or a write ran: the explore phase is over.
mutated: bool = false,
/// The turn is in a failed phase: hints wait.
failed: bool = false,
/// Edits: the last batch's last short edit pair and its file; the files its edit{find=...}
/// wrote, with the find and with texts.
edit_old: []u8 = &.{},
edit_new: []u8 = &.{},
edit_path: []u8 = &.{},
rw_find: []u8 = &.{},
rw_with: []u8 = &.{},
rw_files: std.ArrayList([]u8) = .empty,
/// The phase line's state.
phase: phase_module.State,
/// Per-session state for route guide hints.
route: route_module.RouteState = .{},
/// Most recent route guide hint kind fired during the last `turn`/`hint` call; null if none.
last_route_kind: ?Kind = null,
/// The tree after the last batch: a change no edit explains is a change a command made.
/// Null until the first batch (`begin`) or without a working folder.
print: ?tree_print.Print = null,
/// True after an edit-only batch deferred refreshing `print` until a shell batch needs it.
print_stale: bool = false,
git_env: ?*const std.process.Environ.Map = null,
index_cache: ?*ChangedFiles = null,
idem_key: []u8 = &.{},
/// The last batch's structured outcome: the effort escalation reads it.
outcome: effort_escalate.Outcome = .none,
/// The outcome pieces on (`YMIR_OUTCOME`): without `guide` no text, without `composite` the
/// loose line, without `expect` neither the why clause nor the snippet that uses expect=.
pieces: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
/// The tests{} and headless{} runs of the session: each run's key is new.
runner_runs: u32 = 0,
/// Consecutive read-only scripts hint; fires at most once per session.
single_read_enabled: bool = true,
/// Read specs from the immediately preceding read-only script (empty when streak is 0).
prev_reads: std.ArrayList(ReadSpec) = .empty,
/// The background jobs this session started, up to JOBS_MAX: a look that sees one end is the
/// verification of its command.
jobs: std.ArrayList(Job) = .empty,
/// Paths edited or written in this session (suppresses sliced_read on tag-refresh reads).
edited_paths: std.ArrayList([]u8) = .empty,
/// Line ranges shown by read{} calls in this session (for old_text_edit).
read_ranges: std.ArrayList(ReadRange) = .empty,
/// True when a `tests{}` call ran since the last non-failed edit or write.
tests_ran_since_edit: bool = false,
/// Consecutive read-only batches in the current user request (reset on any action or new request).
read_only_streak: u32 = 0,

/// A background job of the session: its number (b1: 1) and its command.
const Job = struct {
    number: u32,
    command: []u8,
    /// An edit ran after its start: its pass says nothing of that edit.
    stale: bool = false,
};

const PREV_READS_MAX: usize = 8;

const ReadSpec = struct {
    path: []u8,
    first: u32 = 0,
    last: u32 = 0,
    whole: bool = false,
    outline: bool = false,
    symbol: []u8 = &.{},

    fn deinit(spec: ReadSpec, gpa: Allocator) void {
        gpa.free(spec.path);
        gpa.free(spec.symbol);
    }
};
const ReadRange = struct {
    path: []u8,
    first: u32,
    last: u32,
    whole: bool = false,

    fn deinit(range: ReadRange, gpa: Allocator) void {
        gpa.free(range.path);
    }
};

const ReadSpecView = struct {
    path: []const u8,
    first: u32 = 0,
    last: u32 = 0,
    whole: bool = false,
    outline: bool = false,
    symbol: []const u8 = "",
};

pub const Kind = prompts.Kind;

pub const GUIDE_HINT_MAX: u8 = 2;
/// The start of a guide line in a tool result.
pub const PREFIX = prompts.PREFIX;
/// Edits: an edit's old and new count up to these bytes each.
pub const PAIR_BYTES_MAX = 120;
/// Search: more hits is an exhaustive job, where grep is right.
pub const HITS_MAX = 40;
/// Body: the definitions the hint names at most, in at most this many files.
pub const DEFS_MAX = model_text.BODY_DEFS_MAX;
pub const FILES_MAX = model_text.BODY_FILES_MAX;
/// Wait: the shortest sleep in seconds, and the shortest wait_for timeout.
pub const SLEEP_MIN = 5;
pub const WAIT_MIN = 120;
/// Search: a literal pattern has at least 3 bytes; hits in one file need at least 3.
pub const TERM_MIN = 3;
pub const SEARCH_HITS_MIN = 3;
/// Tests: a longer test file is read by its tail.
pub const TEST_LINES_MAX = 800;
/// Sliced read: files up to this many lines fit in one bare read{path} call.
pub const SLICED_READ_LINES_MAX: u32 = 800;
/// The most calls of one batch, test files remembered and edit{find=...} files remembered.
pub const CALLS_MAX = 256;
pub const TRACKED_MAX = 256;
/// The background jobs remembered: a job past it never verifies.
pub const JOBS_MAX = 64;
const TEST_BYTES_MAX = 4 * 1024 * 1024;

pub const TEXT = prompts.TEXT;

pub const RouteContext = route_module.RouteContext;
pub const RouteState = route_module.RouteState;
pub const RouteRole = route_module.Role;
pub const RouteVerb = route_module.Verb;
pub const RouteRefusalKind = route_module.RefusalKind;
pub const RouteRefusal = route_module.Refusal;
pub const RouteResultCall = route_module.ResultCall;
pub const RouteResultStatus = route_module.ResultStatus;
pub const RouteResultIssue = route_module.ResultIssue;
pub const RouteEndedPass = route_module.EndedPass;
pub const RouteCleanupRefusalKind = route_module.CleanupRefusalKind;
pub const RouteCleanupRefusal = route_module.CleanupRefusal;

/// One call of a batch. The strings stay valid for the call to `turn`.
pub const Call = struct {
    name: []const u8,
    /// The arguments as JSON object text.
    args: []const u8 = "{}",
    /// The result text.
    text: []const u8 = "",
    failed: bool = false,
    /// The gate refused the call (a deny, a denied ask): it ran nothing, so it is neither a
    /// verification nor a mutation, and no hint reads it.
    refused: bool = false,
    structured: bool = false,
    created_plan: i64 = 0,
    /// A script's nested calls, in run order: the guide reads them as calls of the batch.
    nested: []const Call = &.{},
    /// For a codemode call: whether an unrecorded mutating helper ran (null: unknown/synthetic).
    unrecorded_effect: ?bool = null,
    /// Precomputed tree print before the script's first shell/MCP/git-write call.
    tree_before: ?tree_print.Print = null,
    /// Precomputed tree diff across shell/MCP/git-write calls inside a codemode script.
    tree_diff: ?tree_print.Tree.Diff = null,
    /// Precomputed tree print after the script's last shell/MCP/git-write call.
    tree_after: ?tree_print.Print = null,
};

/// What the hints read of the agent.
pub const Context = struct {
    schemas: []const types.ToolSchema = &.{},
    io: std.Io,
    /// The working folder: relative paths in the calls are under it. Empty: the process folder.
    cwd: []const u8 = "",
    /// The agent's tools: the Root hint asks them for a shell command's root form.
    tools: Tools = .none,
    /// The plan of the session (0: none).
    plan: i64 = 0,
    /// The open steps of the plan that edit code: C7 waits for the last one to end.
    edit_steps: u32 = 0,
    /// The text blocks of the answer that made the batch: its "Done when:" line.
    answer: []const []const u8 = &.{},
    /// The codemode has mark{} and revert(m): the C1 and C4 composites use them.
    revert: bool = false,
    /// The batch's result texts, one per call: a failed check that stopped a kept run gets
    /// the C1 fix in its resume line here.
    results: [][]const u8 = &.{},
    /// Coordination route state for the 9 route guide kinds.
    route: route_module.RouteContext = .{},
    /// Whether this role can edit files (false for reviewer, eval, oracle, summarize).
    can_edit: bool = true,
};

pub fn init(gpa: Allocator) Guide {
    return .{ .gpa = gpa, .phase = .init(gpa) };
}

pub fn deinit(guide: *Guide) void {
    const gpa = guide.gpa;
    for ([_][]u8{
        guide.idem_key,
        guide.scout_id,
        guide.scope,
        guide.edit_old,
        guide.edit_new,
        guide.edit_path,
        guide.rw_find,
        guide.rw_with,
    }) |text| gpa.free(text);
    free_list(gpa, &guide.tests_read);
    free_list(gpa, &guide.rw_files);
    for (guide.jobs.items) |job| gpa.free(job.command);
    guide.jobs.deinit(gpa);
    for (guide.prev_reads.items) |spec| spec.deinit(gpa);
    guide.prev_reads.deinit(gpa);
    free_list(gpa, &guide.edited_paths);
    for (guide.read_ranges.items) |range| range.deinit(gpa);
    guide.read_ranges.deinit(gpa);
    guide.route.deinit(gpa);
    guide.phase.deinit();
    guide.* = undefined;
}

fn set(guide: *Guide, slot: *[]u8, text: []const u8) error{OutOfMemory}!void {
    const copy = try guide.gpa.dupe(u8, text);
    guide.gpa.free(slot.*);
    slot.* = copy;
}

pub fn pick(guide: *Guide, kind: Kind) bool {
    const limit: u8 = switch (kind) {
        .search,
        .single_read,
        .sliced_read,
        .old_text_edit,
        .clone,
        .tests,
        .repeat_tests,
        .route_inline,
        => 1,
        else => GUIDE_HINT_MAX,
    };
    if (guide.fired.get(kind) >= limit) return false;
    guide.fired.set(kind, guide.fired.get(kind) + 1);
    if (kind.is_route()) guide.last_route_kind = kind;
    return true;
}

fn prints_equal(a: tree_print.Print, b: tree_print.Print) bool {
    return a.git == b.git and a.hash == b.hash and std.mem.eql(u8, a.base_id(), b.base_id());
}

fn tree(guide: *const Guide, io: std.Io, cwd: []const u8) tree_print.Tree {
    return .{
        .io = io,
        .cwd = cwd,
        .git_env = guide.git_env,
        .index_cache = guide.index_cache,
    };
}

/// Before the first batch: the tree it starts from. Later batches start from the print
/// `turn` takes after each one.
pub fn begin(guide: *Guide, io: std.Io, cwd: []const u8) error{OutOfMemory}!void {
    if (!guide.pieces.contains(.guide) or guide.print != null or cwd.len == 0) return;
    guide.print = try guide.tree(io, cwd).take(guide.gpa, .{});
    guide.print_stale = false;
}

/// Ensures `guide.print` is fresh before a direct shell/plugin batch runs.
pub fn ensure_print(guide: *Guide, io: std.Io, cwd: []const u8) error{OutOfMemory}!void {
    if (!guide.pieces.contains(.guide) or cwd.len == 0) return;
    if (guide.print == null or guide.print_stale) {
        guide.print = try guide.tree(io, cwd).take(guide.gpa, .{});
        guide.print_stale = false;
    }
}

/// A new user request: clears any prior turn's "Done when:" call and resets the why flag.
pub fn request(guide: *Guide) void {
    guide.phase.why_sent = false;
    guide.phase.clear_done();
    guide.read_only_streak = 0;
}

/// The guide text of one batch, each line with `PREFIX`: a hint line, or else the phase line
/// when it differs from the last one sent; then the Edits line. A script's nested calls count
/// as calls of the batch. Empty: none. The text lives in `arena`.
pub fn turn(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
    explored: bool,
) error{OutOfMemory}![]const u8 {
    guide.last_route_kind = null;
    const state = &guide.phase;
    try state.read_done(arena, context.answer);
    var ops = try guide.ops_of(arena, context, calls);
    guide.outcome = effort_escalate.outcome_of(ops.items);
    // Off: the batch still gives its outcome to the effort escalation.
    if (!guide.pieces.contains(.guide)) return "";
    var has_shell = false;
    var has_mutation = false;
    for (ops.items) |op| {
        if (op.shell) has_shell = true;
        if (op.kind == .mutation) has_mutation = true;
    }
    if (has_shell) {
        const precomputed: ?struct { diff: tree_print.Tree.Diff, after: ?tree_print.Print } = blk: {
            if (calls.len != 1) break :blk null;
            const d = calls[0].tree_diff orelse break :blk null;
            if (calls[0].tree_after == null and d != .unchanged and !has_mutation) break :blk null;
            if (guide.print) |prev| {
                if (!guide.print_stale) {
                    const before = calls[0].tree_before orelse break :blk null;
                    if (!prints_equal(before, prev)) break :blk null;
                }
            }
            break :blk .{ .diff = d, .after = calls[0].tree_after };
        };
        if (precomputed) |res| {
            const in_git = if (res.after) |after|
                after.git
            else if (calls[0].tree_before) |before|
                before.git
            else if (guide.print) |p|
                p.git
            else
                true;
            switch (try shell_change_diff(&ops, arena, in_git, res.diff)) {
                .unchanged => {},
                .head_moved => {
                    state.reset_baseline();
                    guide.mutated = false;
                    guide.failed = false;
                    guide.tests_ran_since_edit = false;
                },
                .changed => try guide.set(&state.last_line, ""),
            }
            if (res.after) |after| {
                guide.print = after;
                guide.print_stale = false;
            } else if (has_mutation or res.diff != .unchanged) {
                guide.print_stale = true;
            }
        } else {
            const diff_baseline: ?tree_print.Print = if (guide.print != null and !guide.print_stale)
                guide.print
            else if (calls.len == 1)
                calls[0].tree_before
            else
                null;
            if (diff_baseline) |before| {
                if (context.cwd.len > 0) {
                    const work_tree = guide.tree(context.io, context.cwd);
                    const res = try work_tree.diff_print(guide.gpa, before);
                    switch (try shell_change_diff(&ops, arena, before.git, res.diff)) {
                        .unchanged => {},
                        .head_moved => {
                            state.reset_baseline();
                            guide.mutated = false;
                            guide.failed = false;
                            guide.tests_ran_since_edit = false;
                        },
                        .changed => try guide.set(&state.last_line, ""),
                    }
                    guide.print = res.print;
                    guide.print_stale = false;
                }
            } else if (context.cwd.len > 0) {
                guide.print = try guide.tree(context.io, context.cwd).take(guide.gpa, .{});
                guide.print_stale = false;
            }
        }
    } else if (has_mutation) {
        guide.print_stale = true;
    }
    state.declared = declared(context);
    state.expect = guide.pieces.contains(.expect);
    state.batch_edit = false;
    var has_phase_op = false;
    for (ops.items) |op| {
        state.batch_edit = state.batch_edit or op.kind == .mutation;
        if (op.kind != .other) has_phase_op = true;
    }
    for (ops.items) |op| try state.step(arena, op);
    if (!state.mutated) state.phase = .explore;
    if (state.mutated) guide.mutated = true;
    guide.failed = state.phase == .failed or state.phase == .hard;
    var ran_buffer: [CALLS_MAX]Call = undefined;
    var ran_count: usize = 0;
    for (calls) |call| {
        if (call.refused or ran_count == CALLS_MAX) continue;
        ran_buffer[ran_count] = call;
        ran_count += 1;
        for (call.nested) |nested| {
            if (nested.refused or ran_count == CALLS_MAX) continue;
            ran_buffer[ran_count] = nested;
            ran_count += 1;
        }
    }
    const ran = ran_buffer[0..ran_count];
    var streak_line: []const u8 = "";
    if (context.can_edit and ran.len > 0) {
        const batch_has_action = has_phase_op or has_action_call(ran);
        if (batch_has_action) {
            guide.read_only_streak = 0;
        } else {
            guide.read_only_streak +|= 1;
            if (prompts.read_streak_milestone(guide.read_only_streak)) {
                streak_line = try prompts.read_streak(arena, PREFIX, guide.read_only_streak);
            }
        }
    } else if (!context.can_edit) {
        guide.read_only_streak = 0;
    }
    const pair = try guide.lines(arena, context, ran, explored);
    if (pair.hint.len > 0) {
        const base = try join(arena, pair.hint, pair.edits);
        return join(arena, base, streak_line);
    }
    // A batch that edits keeps its phase line: the Tests line comes after it.
    const tests = try guide.hint_tests(arena, context, ran);
    const tests_line = if (tests.len > 0 and guide.pick(.tests))
        try arena.print("{s}{s}", .{ PREFIX, tests })
    else
        "";
    const options: composite_module.Options = .{
        .io = context.io,
        .cwd = context.cwd,
        .revert = context.revert,
        .expect = state.expect,
        .near = guide.pieces.contains(.near),
        .edit_steps = context.edit_steps,
    };
    const composites = guide.pieces.contains(.composite);
    var line: []const u8 = undefined;
    const resumed = composites and guide.pieces.contains(.@"resume") and
        state.phase == .failed and
        try composite_module.c1_resume(state, arena, options, context.results);
    if (resumed) {
        // The failed check stopped a kept run: its resume line holds the C1 fix; the head alone
        // here.
        var head: Writer.Allocating = .init(arena);
        head.writer.writeAll(PREFIX) catch return error.OutOfMemory;
        state.write_failed_head(&head.writer) catch return error.OutOfMemory;
        head.writer.writeByte('.') catch return error.OutOfMemory;
        line = head.written();
    } else {
        const composite = if (composites)
            try composite_module.composite(state, arena, options)
        else
            "";
        line = try arena.print(
            "{s}{s}",
            .{ PREFIX, try state.line(arena, composite) },
        );
    }
    // A pure read-only batch does not repeat a `.changed` reminder already emitted.
    if (state.phase == .changed and !has_phase_op and state.changed_notified) {
        const base = try join(arena, tests_line, pair.edits);
        return join(arena, base, streak_line);
    }
    // The line the last result ended with is still in the context: not again (compare without WHY).
    const dedup = line_without_why(line);
    if (eql(dedup, state.last_line)) {
        const base = try join(arena, tests_line, pair.edits);
        return join(arena, base, streak_line);
    }
    try guide.set(&state.last_line, dedup);
    if (state.phase == .changed) state.changed_notified = true;
    if (std.mem.find(u8, line, phase_module.WHY) != null) state.why_sent = true;
    const base = try join(arena, try join(arena, line, tests_line), pair.edits);
    return join(arena, base, streak_line);
}

fn line_without_why(line: []const u8) []const u8 {
    if (std.mem.find(u8, line, "\n" ++ phase_module.WHY)) |idx| return line[0..idx];
    return line;
}

fn has_action_call(calls: []const Call) bool {
    for (calls) |call| {
        if (eql(call.name, tool_names.CODEMODE_NAME)) continue;
        const tool = NestedOp.Tool.from_call(tool_names.CallName.decode(call.name));
        if (tool.breaks_read_streak()) return true;
        // Dotted coordination actions like `workflow.start` or `subagent.code`.
        if (std.mem.findScalar(u8, call.name, '.')) |dot| {
            const prefix = NestedOp.Tool.from_call(tool_names.CallName.decode(call.name[0..dot]));
            if (prefix.breaks_read_streak()) return true;
        }
    }
    return false;
}

/// The hint text of one batch, without the phase line: its hint line and the Edits line,
/// each with `PREFIX`, joined by a line feed. Empty: none. The text lives in `arena`.
pub fn hints(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
    explored: bool,
) error{OutOfMemory}![]const u8 {
    assert(calls.len <= CALLS_MAX);
    var ran_buffer: [CALLS_MAX]Call = undefined;
    var ran_count: usize = 0;
    for (calls) |call| {
        if (call.refused) continue;
        ran_buffer[ran_count] = call;
        ran_count += 1;
    }
    const pair = try guide.lines(arena, context, ran_buffer[0..ran_count], explored);
    return join(arena, pair.hint, pair.edits);
}

const ShellChange = enum { unchanged, head_moved, changed };

/// A file change no edit explains. In git it is a change a command made: after the last
/// call that may make one. Outside git a build's outputs change the files too: before the
/// first such call, so a run that passes still verifies.
fn shell_change_diff(
    ops: *std.ArrayList(phase_module.Op),
    arena: Allocator,
    in_git: bool,
    tree_diff: tree_print.Tree.Diff,
) error{OutOfMemory}!ShellChange {
    var mutated = false;
    var first_shell: ?usize = null;
    var last_shell: ?usize = null;
    for (ops.items, 0..) |op, index| {
        if (op.kind == .mutation) mutated = true;
        if (!op.shell) continue;
        if (first_shell == null) first_shell = index;
        last_shell = index;
    }
    const last = last_shell orelse return .unchanged;
    switch (tree_diff) {
        .unchanged => return .unchanged,
        .head_moved => return .head_moved,
        .changed => {},
    }
    if (mutated) return .unchanged;
    const at = if (ops.items[last].gate and !ops.items[last].failed)
        last
    else if (in_git)
        last + 1
    else
        first_shell.?;
    try ops.insert(arena, at, .{ .kind = .mutation });
    return .changed;
}

const Lines = struct { hint: []const u8, edits: []const u8 };

/// The hint line with `PREFIX` and the Edits line of calls that ran.
fn lines(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    ran: []const Call,
    explored: bool,
) error{OutOfMemory}!Lines {
    const line = try guide.hint(arena, context, ran, explored);
    const edits_hint = try guide.hint_edits(arena, context, ran, explored);
    const old_text = try guide.hint_old_text_edit(arena, context, ran, explored);
    return .{
        .hint = if (line.len > 0) try arena.print(
            "{s}{s}",
            .{ PREFIX, line },
        ) else "",
        .edits = try join(arena, edits_hint, old_text),
    };
}

/// After a batch: tracks its scout and test-file reads, then the hint for it (empty: none),
/// without `PREFIX`. The text lives in `arena`.
pub fn hint(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
    explored: bool,
) error{OutOfMemory}![]const u8 {
    assert(calls.len <= CALLS_MAX);
    guide.last_route_kind = null;
    var sliced_hit = false;
    var repeat_tests_hit = false;
    for (calls) |call| {
        const hit = try guide.track(context, call);
        if (hit.sliced_read) sliced_hit = true;
        if (hit.repeat_tests) repeat_tests_hit = true;
    }
    const route = try route_module.evaluate(guide, arena, context, calls);
    if (route.len > 0) {
        guide.clear_prev_reads();
        return route;
    }
    if (repeat_tests_hit and !guide.phase.batch_edit and !explored and guide.pick(.repeat_tests)) {
        guide.clear_prev_reads();
        return prompts.text(.repeat_tests);
    }
    if (guide.phase.batch_edit or guide.failed or explored) {
        guide.clear_prev_reads();
        return "";
    }
    var combined_reads: []const u8 = "";
    if (is_reads_only_script(calls)) {
        const curr_specs = try extract_read_specs(arena, calls);
        if (guide.prev_reads.items.len > 0 and curr_specs.len > 0) {
            combined_reads = try format_combined_reads(arena, guide.prev_reads.items, curr_specs);
        }
        try guide.save_prev_reads(curr_specs);
    } else {
        guide.clear_prev_reads();
    }

    // Subagents: one status call per id.
    var ids: [CALLS_MAX][]const u8 = undefined;
    var id_count: usize = 0;
    for (calls) |call| {
        if (tool_of(call) != .subagent) continue;
        const args = parse(arena, call.args) orelse continue;
        const action = action_of(args);
        const id = text_of(args, "id");
        if (!(action == .status or action == .activity) or id.len == 0) continue;
        if (contains(ids[0..id_count], id)) continue;
        ids[id_count] = id;
        id_count += 1;
    }
    if (id_count >= 2 and guide.pick(.subagents)) return format_text(
        arena,
        "{s}\ntext(subagent.status{{activity=true}})",
        .{prompts.text(.subagents)},
    );

    for (calls) |call| {
        if (tool_of(call) != .bash) continue;
        const args = parse(arena, call.args) orelse continue;
        const command = text_of(args, "command");
        const seconds = sleep_seconds(command);
        if (seconds >= SLEEP_MIN and guide.pick(.wait)) {
            const wait = @max(seconds, WAIT_MIN);
            if (starts_job(command)) return format_text(
                arena,
                "{s}\nlocal j = run{{cmd=[=[<the command that starts the job>]=], " ++
                    "background=true}}.job\nlocal r = wait_for{{job=j, " ++
                    "match=\"<the line that means done>\", seconds={d}}}\ntext(r.tail)",
                .{ prompts.text(.wait), wait },
            );
            return format_text(
                arena,
                "{s}\nlocal r = wait_for{{path=\"<the file it waits for>\", " ++
                    "match=\"<the line that means done>\", seconds={d}}}\ntext(r.tail)",
                .{ prompts.text(.wait), wait },
            );
        }
        const form = try context.tools.root_hint(arena, command);
        if (form.len > 0 and guide.pick(.root)) return format_text(
            arena,
            "{s}\n{s}",
            .{ prompts.text(.root), form },
        );
    }

    // Clone: a start that skips scout evidence while the session holds a scout id whose
    // scope its task names.
    if (guide.scout_id.len > 0) for (calls) |call| {
        if (tool_of(call) != .subagent) continue;
        const args = parse(arena, call.args) orelse continue;
        if (action_of(args) != .start or field(args, "query_skip") == null) continue;
        const scope = guide.scope;
        const covers = scope.len == 0 or eql(
            scope,
            ".",
        ) or std.mem.find(u8, text_of(args, "task"), scope) != null;
        if (covers and guide.pick(.clone)) {
            var out: Writer.Allocating = .init(arena);
            texts.render(&out.writer, prompts.text(.clone), &.{
                .{ .name = "id", .text = guide.scout_id },
                .{ .name = "scope", .text = scope },
            }) catch return error.OutOfMemory;
            out.writer.writeAll(
                "\nsubagent.code{task=[=[<goal, scope, check, report>]=], query={{clone=",
            ) catch return error.OutOfMemory;
            quote(&out.writer, guide.scout_id) catch return error.OutOfMemory;
            out.writer.writeAll("}}}") catch return error.OutOfMemory;
            return out.written();
        }
    };

    const search = try guide.hint_search(arena, context, calls, explored);
    if (search.len > 0 and guide.pick(.search)) return search;
    if (sliced_hit and guide.pick(.sliced_read)) return prompts.text(.sliced_read);
    if (combined_reads.len > 0 and guide.single_read_enabled and guide.pick(.single_read)) {
        return format_text(arena, "{s}\n{s}", .{ prompts.text(.single_read), combined_reads });
    }
    const body = try hint_body(arena, calls);
    if (body.len > 0 and guide.pick(.body)) return body;
    return "";
}

const TrackHit = struct {
    sliced_read: bool = false,
    repeat_tests: bool = false,
};

fn is_tests_call(call: Call) bool {
    if (call.refused) return false;
    if (eql(call.name, "tests")) return true;
    if (!eql(call.name, "test_run")) return false;
    var scratch: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const args = parse(fixed.allocator(), call.args) orelse return false;
    return eql(text_of(args, "action"), "command") and eql(text_of(args, "kind"), "tests");
}

/// State from one call: a scout result's id and scope, a test file read, read ranges, sliced
/// reads on files <= SLICED_READ_LINES_MAX lines, and repeated `tests{}` runs without an edit.
fn track(guide: *Guide, context: Context, call: Call) error{OutOfMemory}!TrackHit {
    if (call.refused) return .{};
    if (is_tests_call(call)) {
        const repeated = guide.tests_ran_since_edit;
        guide.tests_ran_since_edit = true;
        return .{ .repeat_tests = repeated };
    }
    const tool = tool_of(call) orelse return .{};
    if (tool == .edit or tool == .write) {
        if (!call.failed) {
            guide.tests_ran_since_edit = false;
            try guide.remember_edited_call(context, call.args);
        }
        return .{};
    }
    if (tool == .read) {
        if (call.failed) return .{};
        var scratch: [8192]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const args = parse(fixed.allocator(), call.args) orelse return .{};
        try guide.remember_batch_test_files(context, args);
        const path = relative(text_of(args, "path"), context.cwd);
        if (path.len == 0) {
            try guide.record_batch_read_ranges(context, args, call.text);
            return .{};
        }
        if (test_file(path)) try guide.remember_test_file(path);
        const total = read_total_lines(call.text);
        try guide.record_read_ranges(path, args, call.text, total);
        const is_sliced = array_of(args, "lines").len > 0 or
            int_of(args, "offset") != null or int_of(args, "limit") != null;
        if (is_sliced and total != null and total.? <= SLICED_READ_LINES_MAX and
            !guide.was_read_whole(path) and !guide.was_edited(path))
        {
            return .{ .sliced_read = true };
        }
        return .{};
    }
    if (tool != .query and tool != .files and tool != .symbols and tool != .db) return .{};
    guide.scouted = true;
    const at = std.mem.find(u8, call.text, "Evidence s") orelse return .{};
    const rest = call.text[at + "Evidence ".len ..];
    const space = std.mem.findScalar(u8, rest, ' ') orelse return .{};
    const scope_at = std.mem.find(u8, rest, "(scope: ") orelse return .{};
    if (space == 0) return .{};
    const scope = rest[scope_at + "(scope: ".len ..];
    const end = std.mem.findAny(u8, scope, ";)") orelse return .{};
    try guide.set(&guide.scout_id, rest[0..space]);
    try guide.set(&guide.scope, scope[0..end]);
    return .{};
}

fn remember_test_file(guide: *Guide, path: []const u8) error{OutOfMemory}!void {
    for (guide.tests_read.items) |known| if (eql(known, path)) return;
    if (guide.tests_read.items.len >= TRACKED_MAX) return;
    const copy = try guide.gpa.dupe(u8, path);
    errdefer guide.gpa.free(copy);
    try guide.tests_read.append(guide.gpa, copy);
}

fn add_read_range(
    guide: *Guide,
    path: []const u8,
    first: u32,
    last: u32,
    whole: bool,
) error{OutOfMemory}!void {
    if (first == 0 or last < first or guide.read_ranges.items.len >= TRACKED_MAX) return;
    const copy = try guide.gpa.dupe(u8, path);
    errdefer guide.gpa.free(copy);
    try guide.read_ranges.append(guide.gpa, .{
        .path = copy,
        .first = first,
        .last = last,
        .whole = whole,
    });
}

fn record_read_ranges(
    guide: *Guide,
    path: []const u8,
    args: Value,
    text: []const u8,
    total: ?u32,
) error{OutOfMemory}!void {
    if (try guide.record_ranges_from_text(path, text, total)) return;
    const arr = array_of(args, "lines");
    if (arr.len > 0) {
        if (arr.len == 2) {
            if (json_u32(arr[0])) |a| {
                if (json_u32(arr[1])) |b| {
                    if (b >= a) {
                        try guide.add_read_range(path, a, b, false);
                        return;
                    }
                }
            }
        }
        var added = false;
        for (arr) |item| {
            if (item != .array or item.array.items.len != 2) continue;
            const a = json_u32(item.array.items[0]) orelse continue;
            const b = json_u32(item.array.items[1]) orelse continue;
            if (b < a) continue;
            try guide.add_read_range(path, a, b, false);
            added = true;
        }
        if (added) return;
    }
    const off = int_of(args, "offset");
    const lim = int_of(args, "limit");
    if (off != null or lim != null) {
        const first = off orelse 1;
        const last = if (lim) |l| first +| l -| 1 else (total orelse std.math.maxInt(u32));
        try guide.add_read_range(path, first, last, false);
        return;
    }
    if (text_of(args, "symbol").len > 0 or bool_of(args, "outline") or
        int_of(args, "tail") != null or bool_of(args, "tail")) return;
    try guide.add_read_range(path, 1, total orelse std.math.maxInt(u32), true);
}

fn is_partial_read_args(args: Value) bool {
    return array_of(args, "lines").len > 0 or
        int_of(args, "offset") != null or
        int_of(args, "limit") != null or
        int_of(args, "tail") != null or
        bool_of(args, "tail") or
        text_of(args, "symbol").len > 0 or
        bool_of(args, "outline");
}

fn record_batch_read_ranges(
    guide: *Guide,
    context: Context,
    args: Value,
    text: []const u8,
) error{OutOfMemory}!void {
    const partial = is_partial_read_args(args);
    const trimmed = std.mem.trimStart(u8, text, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        var json_arena: std.heap.ArenaAllocator = .init(guide.gpa);
        defer json_arena.deinit();
        if (parse(json_arena.allocator(), trimmed)) |root| {
            const items = array_of(root, "items");
            if (items.len > 0) {
                for (items) |item| {
                    const p = relative(text_of(item, "path"), context.cwd);
                    if (p.len == 0) continue;
                    const more = bool_of(item, "more");
                    const first = int_of(item, "first");
                    const last = int_of(item, "last");
                    const total = int_of(item, "total");
                    const spans_all = if (first != null and last != null and total != null)
                        first.? == 1 and last.? >= total.?
                    else
                        true;
                    if (!partial and !more and spans_all) {
                        const end = last orelse (total orelse std.math.maxInt(u32));
                        try guide.add_read_range(p, first orelse 1, end, true);
                    } else if (first != null and last != null and last.? >= first.?) {
                        try guide.add_read_range(p, first.?, last.?, false);
                    }
                }
                return;
            }
        }
    }
    if (has_batch_headers(text)) {
        for ([_][]const u8{ "path", "paths" }) |key| {
            for (array_of(args, key)) |item| {
                if (item != .string) continue;
                const p = relative(item.string, context.cwd);
                if (p.len == 0) continue;
                const total = batch_header_total(text, p) orelse continue;
                if (batch_cut_range(text, p)) |cut| {
                    try guide.add_read_range(p, cut.first, cut.last, false);
                    continue;
                }
                if (partial) {
                    try guide.record_read_ranges(p, args, "", total);
                    continue;
                }
                try guide.add_read_range(p, 1, total, true);
            }
        }
        return;
    }
    if (text.len > 0 and (std.mem.find(u8, text, "[truncated") != null or
        std.mem.find(u8, text, "\"more\":true") != null or
        std.mem.find(u8, text, "\"more\": true") != null))
    {
        return;
    }
    for ([_][]const u8{ "path", "paths" }) |key| {
        for (array_of(args, key)) |item| {
            if (item != .string) continue;
            const p = relative(item.string, context.cwd);
            if (p.len == 0) continue;
            try guide.record_read_ranges(p, args, "", null);
        }
    }
}

fn has_batch_headers(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (std.mem.startsWith(u8, line, "=== ") and
            std.mem.find(u8, line, " lines") != null) return true;
    }
    return false;
}

fn batch_header_total(text: []const u8, path: []const u8) ?u32 {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "=== ")) continue;
        const after_prefix = relative(line["=== ".len..], "");
        if (!std.mem.startsWith(u8, after_prefix, path)) continue;
        const after_path = after_prefix[path.len..];
        if (!std.mem.startsWith(u8, after_path, " (")) continue;
        const digits = after_path[" (".len..];
        var end: usize = 0;
        while (end < digits.len and std.ascii.isDigit(digits[end])) : (end += 1) {}
        if (end == 0 or !std.mem.startsWith(u8, digits[end..], " lines")) continue;
        return std.fmt.parseInt(u32, digits[0..end], 10) catch null;
    }
    return null;
}

const LineSpan = struct { first: u32, last: u32 };

fn batch_cut_range(text: []const u8, path: []const u8) ?LineSpan {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "[truncated: ")) continue;
        const after_prefix = relative(line["[truncated: ".len..], "");
        if (!std.mem.startsWith(u8, after_prefix, path)) continue;
        const after_path = after_prefix[path.len..];
        if (!std.mem.startsWith(u8, after_path, " shows lines ")) continue;
        const range = after_path[" shows lines ".len..];
        const dash = std.mem.findScalar(u8, range, '-') orelse continue;
        const first = std.fmt.parseInt(u32, range[0..dash], 10) catch continue;
        const tail = range[dash + 1 ..];
        var end: usize = 0;
        while (end < tail.len and std.ascii.isDigit(tail[end])) : (end += 1) {}
        if (end == 0) continue;
        const last = std.fmt.parseInt(u32, tail[0..end], 10) catch continue;
        if (first > 0 and last >= first) return .{ .first = first, .last = last };
    }
    return null;
}

fn record_ranges_from_text(
    guide: *Guide,
    path: []const u8,
    text: []const u8,
    total: ?u32,
) error{OutOfMemory}!bool {
    const header = lines_header(text) orelse return false;
    const body = if (std.mem.find(u8, header, " of ")) |at| header[0..at] else header;
    var added = false;
    var parts = std.mem.splitScalar(u8, body, ',');
    while (parts.next()) |raw| {
        const part = std.mem.trim(u8, raw, " \t");
        const dash = std.mem.findScalar(u8, part, '-') orelse continue;
        const a = std.fmt.parseInt(u32, part[0..dash], 10) catch continue;
        const b = std.fmt.parseInt(u32, part[dash + 1 ..], 10) catch continue;
        if (a == 0 or b < a) continue;
        const whole = a == 1 and total != null and b >= total.?;
        try guide.add_read_range(path, a, b, whole);
        added = true;
    }
    return added;
}

fn lines_header(text: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, text, '\n');
    var seen: usize = 0;
    while (it.next()) |line| : (seen += 1) {
        if (seen >= 4) break;
        if (std.mem.startsWith(u8, line, "lines: ")) return line["lines: ".len..];
    }
    return null;
}

fn read_total_lines(text: []const u8) ?u32 {
    if (lines_header(text)) |header| {
        if (std.mem.find(u8, header, " of ")) |at| {
            const tail = std.mem.trim(u8, header[at + " of ".len ..], " \t\r");
            var end: usize = 0;
            while (end < tail.len and std.ascii.isDigit(tail[end])) : (end += 1) {}
            if (end > 0) return std.fmt.parseInt(u32, tail[0..end], 10) catch null;
        }
    }
    if (std.mem.find(u8, text, "\"total\":")) |at| {
        const tail = std.mem.trimStart(u8, text[at + "\"total\":".len ..], " \t");
        var end: usize = 0;
        while (end < tail.len and std.ascii.isDigit(tail[end])) : (end += 1) {}
        if (end > 0) return std.fmt.parseInt(u32, tail[0..end], 10) catch null;
    }
    return null;
}

fn edit_matched_line(text: []const u8) ?u32 {
    const marker = "(line ";
    const at = std.mem.find(u8, text, marker) orelse return null;
    const tail = text[at + marker.len ..];
    var end: usize = 0;
    while (end < tail.len and std.ascii.isDigit(tail[end])) : (end += 1) {}
    if (end == 0) return null;
    return std.fmt.parseInt(u32, tail[0..end], 10) catch null;
}

fn read_covers(guide: *const Guide, path: []const u8, line_num: ?u32) bool {
    for (guide.read_ranges.items) |range| {
        if (!eql(range.path, path)) continue;
        if (line_num) |n| {
            if (range.first <= n and n <= range.last) return true;
        } else if (range.whole) {
            return true;
        }
    }
    return false;
}
fn remember_edited_path(guide: *Guide, path: []const u8) error{OutOfMemory}!void {
    if (path.len == 0 or contains(guide.edited_paths.items, path)) return;
    if (guide.edited_paths.items.len >= TRACKED_MAX) return;
    const copy = try guide.gpa.dupe(u8, path);
    errdefer guide.gpa.free(copy);
    try guide.edited_paths.append(guide.gpa, copy);
}

fn remember_edited_call(
    guide: *Guide,
    context: Context,
    raw_args: []const u8,
) error{OutOfMemory}!void {
    var scratch: [8192]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const args = parse(fixed.allocator(), raw_args) orelse return;
    try guide.remember_edited_path(relative(text_of(args, "path"), context.cwd));
    for (array_of(args, "paths")) |item| {
        if (item != .string) continue;
        try guide.remember_edited_path(relative(item.string, context.cwd));
    }
}

fn remember_batch_test_files(
    guide: *Guide,
    context: Context,
    args: Value,
) error{OutOfMemory}!void {
    for ([_][]const u8{ "path", "paths" }) |key| {
        for (array_of(args, key)) |item| {
            if (item != .string) continue;
            const p = relative(item.string, context.cwd);
            if (p.len > 0 and test_file(p)) try guide.remember_test_file(p);
        }
    }
}

fn was_read_whole(guide: *const Guide, path: []const u8) bool {
    for (guide.read_ranges.items) |range| {
        if (range.whole and eql(range.path, path)) return true;
    }
    return false;
}

fn was_edited(guide: *const Guide, path: []const u8) bool {
    return contains(guide.edited_paths.items, path);
}

fn hint_old_text_edit(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
    explored: bool,
) error{OutOfMemory}![]const u8 {
    if (guide.failed or explored or guide.fired.get(.old_text_edit) >= 1) return "";
    for (calls) |call| {
        if (call.refused or call.failed or tool_of(call) != .edit) continue;
        const args = parse(arena, call.args) orelse continue;
        const path = relative(text_of(args, "path"), context.cwd);
        if (path.len == 0) continue;
        if (text_of(args, "glob").len > 0 or
            array_of(args, "paths").len > 0 or
            text_of(args, "qid").len > 0) continue;
        if (text_of(args, "find").len == 0) continue;
        if (!guide.read_covers(path, edit_matched_line(call.text))) continue;
        if (guide.pick(.old_text_edit)) {
            return arena.print("{s}{s}", .{ PREFIX, prompts.text(.old_text_edit) });
        }
    }
    return "";
}

/// Search: the batch's literal greps (at most 2) whose hits need reading, when the batch
/// reads nothing: one scout call with each grep's occurrences and their bodies.
fn hint_search(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
    explored: bool,
) error{OutOfMemory}![]const u8 {
    if (guide.mutated or explored or guide.scouted) return "";
    var queries: [FILES_MAX]SearchQuery = undefined;
    var query_count: usize = 0;
    var files: i64 = 0;
    for (calls) |call| {
        switch (tool_of(call) orelse continue) {
            .read, .query, .files, .symbols, .db => return "",
            .grep => {},
            else => continue,
        }
        const args = parse(arena, call.args) orelse continue;
        if (field(args, "expand") != null or bool_of(args, "body")) continue;
        const pattern = text_of(args, "pattern");
        if (!literal(pattern)) continue;
        // A structured result shows items, not the lines in the internal grep report.
        if (call.structured) continue;
        const hits = hits_of(call.text) orelse continue;
        if (hits.hits > HITS_MAX or (hits.files < 2 and hits.hits < SEARCH_HITS_MIN) or
            query_count == FILES_MAX) continue;
        var path = text_of(args, "path");
        if (context.cwd.len > 0 and std.mem.startsWith(u8, path, context.cwd)) path = trim_slash(
            path[context.cwd.len..],
        );
        queries[query_count] = .{ .path = if (path.len > 0) path else ".", .pattern = pattern };
        query_count += 1;
        files += hits.files;
    }
    if (query_count == 0) return "";
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    write_search(w, queries[0..query_count], files) catch return error.OutOfMemory;
    return out.written();
}

const SearchQuery = struct { path: []const u8, pattern: []const u8 };

/// One grep per search with body=true: that call returns each hit with the whole definition
/// it is in. read{qid=} of a grep gives the hit files, not the definitions.
fn write_search(w: *Writer, queries: []const SearchQuery, files: i64) Writer.Error!void {
    assert(queries.len > 0);
    try w.print("Hits in {d} files, shown as lines. {s}", .{ files, prompts.text(.search) });
    for (queries) |query| {
        try w.writeAll("\ntext(grep{pattern=");
        try quote(w, query.pattern);
        try w.writeAll(", path=");
        try quote(w, query.path);
        try w.writeAll(", body=true})");
    }
}

/// Tests: when `context.can_edit`, fires on an edit batch (before verification) or on a
/// turn-1/2 explore read batch that read 1 or 2 source files whose sibling test file this
/// session has not read; more files is exploration. A file the batch changed gets none, and
/// read-only roles (`!context.can_edit`) get none. Early reads get a concise non-imperative
/// sibling path; edit batches get the actionable read suggestion.
fn hint_tests(guide: *Guide, arena: Allocator, context: Context, calls: []const Call) error{
    OutOfMemory,
}![]const u8 {
    if (!context.can_edit) return "";
    const on_edit = guide.phase.batch_edit and guide.phase.phase == .changed;
    const on_early_read = !guide.phase.batch_edit and
        guide.phase.phase == .explore and
        guide.read_only_streak >= 1 and guide.read_only_streak <= 2;
    if (!on_edit and !on_early_read) return "";
    var changed_buffer: [CALLS_MAX][]const u8 = undefined;
    var changed_count: usize = 0;
    for (calls) |call| {
        const tool = tool_of(call) orelse continue;
        if (tool != .edit and tool != .write) continue;
        if (call.failed or changed_count == CALLS_MAX) continue;
        const args = parse(arena, call.args) orelse continue;
        changed_buffer[changed_count] = relative(text_of(args, "path"), context.cwd);
        changed_count += 1;
    }
    const changed = changed_buffer[0..changed_count];
    var source: []const u8 = "";
    var test_path: []const u8 = "";
    var count: usize = 0;
    for (calls) |call| {
        if (tool_of(call) != .read) continue;
        const args = parse(arena, call.args) orelse continue;
        var read_buf: [CALLS_MAX][]const u8 = undefined;
        var read_n: usize = 0;
        const single = relative(text_of(args, "path"), context.cwd);
        if (single.len > 0) {
            read_buf[0] = single;
            read_n = 1;
        } else {
            for ([_][]const u8{ "path", "paths" }) |key| {
                for (array_of(args, key)) |item| {
                    if (item != .string or read_n == CALLS_MAX) continue;
                    const p = relative(item.string, context.cwd);
                    if (p.len > 0) {
                        read_buf[read_n] = p;
                        read_n += 1;
                    }
                }
            }
        }
        for (read_buf[0..read_n]) |path| {
            if (test_file(path) or contains(changed, path)) continue;
            const sibling = try sibling_test(arena, context, path);
            if (sibling.len == 0) continue;
            if (contains(guide.tests_read.items, sibling)) continue;
            count += 1;
            if (test_path.len == 0) {
                source = path;
                test_path = sibling;
            }
        }
    }
    if (count == 0 or count > 2) return "";
    const full = try under(arena, context.cwd, test_path);
    var tail: []const u8 = "";
    if (std.Io.Dir.cwd().readFileAlloc(context.io, full, arena, .limited(TEST_BYTES_MAX))) |data| {
        if (std.mem.count(u8, data, "\n") > TEST_LINES_MAX) tail = ", tail=120";
    } else |_| {}
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    if (on_early_read) {
        const suffix = if (tail.len > 0) " (tail=120)" else "";
        w.print("Sibling test: {s}{s}", .{ test_path, suffix }) catch return error.OutOfMemory;
        return out.written();
    }
    const base = source[if (std.mem.findScalarLast(u8, source, '/')) |slash| slash + 1 else 0..];
    texts.render(w, prompts.text(.tests), &.{
        .{ .name = "file", .text = base },
        .{ .name = "test_path", .text = test_path },
        .{ .name = "tail", .text = tail },
    }) catch return error.OutOfMemory;
    return out.written();
}

/// Edits: the same old -> new (each at most `PAIR_BYTES_MAX` bytes) in edits of 2
/// or more files, in this batch or with the last pair of an earlier one; or an edit{find=...}
/// wrote files and this batch or the next edits 2 or more of them. One edit{steps=...} call
/// filled from those calls, with `PREFIX` (empty: none). Failed edits do not count. Never
/// again once a script calls edit{steps=...}.
pub fn hint_edits(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
    explored: bool,
) error{OutOfMemory}![]const u8 {
    assert(calls.len <= CALLS_MAX);
    if (guide.fired.get(.edits) >= GUIDE_HINT_MAX) return "";
    const Edit = struct { path: []const u8, old: []const u8, new: []const u8 };
    var edits: std.ArrayList(Edit) = .empty;
    var wrote: std.ArrayList([]const u8) = .empty;
    var grep: ?Value = null;
    var find: []const u8 = "";
    var with: []const u8 = "";
    for (calls) |call| {
        const tool = tool_of(call) orelse continue;
        if (tool == .codemode) {
            const args = parse(arena, call.args) orelse continue;
            const code = text_of(args, "code");
            if (block_of(code, "edit")) |block| {
                if (std.mem.find(u8, block, "steps=") != null) {
                    guide.fired.set(.edits, GUIDE_HINT_MAX);
                    return "";
                }
                if (find.len == 0) {
                    find = try lua_string(arena, block, "find");
                    with = try lua_string(arena, block, "with");
                }
            }
        } else if (tool == .grep) {
            if (grep == null) grep = parse(arena, call.args);
        } else if (tool == .write) {
            const args = parse(arena, call.args) orelse continue;
            const path = relative(text_of(args, "path"), context.cwd);
            if (find.len > 0 and !call.failed and path.len > 0) try wrote.append(arena, path);
        } else if (tool == .edit) {
            if (call.failed) continue;
            const args = parse(arena, call.args) orelse continue;
            const path = relative(text_of(args, "path"), context.cwd);
            if (path.len == 0) continue;
            const list = array_of(args, "edits");
            if (list.len > 0) {
                for (list) |item| {
                    const old_s = text_of(item, "old");
                    const new_s = text_of(item, "new");
                    try edits.append(arena, .{
                        .path = path,
                        .old = if (old_s.len > 0) old_s else text_of(item, "find"),
                        .new = if (new_s.len > 0) new_s else text_of(item, "with"),
                    });
                }
            } else {
                const old_s = text_of(args, "old");
                const new_s = text_of(args, "new");
                try edits.append(arena, .{
                    .path = path,
                    .old = if (old_s.len > 0) old_s else text_of(args, "find"),
                    .new = if (new_s.len > 0) new_s else text_of(args, "with"),
                });
            }
        }
    }
    const short = struct {
        fn of(edit: Edit) bool {
            return edit.old.len > 0 and !eql(
                edit.old,
                edit.new,
            ) and edit.old.len <= PAIR_BYTES_MAX and edit.new.len <= PAIR_BYTES_MAX;
        }
    }.of;
    // The same pair in two files.
    var pair: ?usize = null;
    for (edits.items, 0..) |edit, index| {
        if (pair != null or !short(edit)) continue;
        if (eql(
            edit.old,
            guide.edit_old,
        ) and eql(edit.new, guide.edit_new) and !eql(edit.path, guide.edit_path)) pair = index;
        for (edits.items[index + 1 ..]) |other| {
            if (eql(
                other.old,
                edit.old,
            ) and eql(other.new, edit.new) and !eql(other.path, edit.path)) pair = index;
        }
    }
    // The files of an edit{find=...} (this batch's, else the last batch's) edited again.
    var rw_find = find;
    var rw_with = with;
    var files: []const []const u8 = wrote.items;
    if (files.len == 0) {
        files = @ptrCast(guide.rw_files.items);
        rw_find = guide.rw_find;
        rw_with = guide.rw_with;
    }
    var again: std.ArrayList([]const u8) = .empty;
    for (edits.items) |edit| {
        if (contains(files, edit.path) and !contains(again.items, edit.path)) try again.append(
            arena,
            edit.path,
        );
    }
    // Copies first: the state for the next batch replaces the texts they come from.
    rw_find = try arena.dupe(u8, rw_find);
    rw_with = try arena.dupe(u8, rw_with);
    for (again.items) |*path| path.* = try arena.dupe(u8, path.*);
    for (edits.items) |edit| if (short(edit)) {
        try guide.set(&guide.edit_old, edit.old);
        try guide.set(&guide.edit_new, edit.new);
        try guide.set(&guide.edit_path, edit.path);
    };
    try guide.set(&guide.rw_find, find);
    try guide.set(&guide.rw_with, with);
    free_list(guide.gpa, &guide.rw_files);
    for (wrote.items) |path| {
        if (guide.rw_files.items.len >= TRACKED_MAX) break;
        const copy = try guide.gpa.dupe(u8, path);
        errdefer guide.gpa.free(copy);
        try guide.rw_files.append(guide.gpa, copy);
    }

    const by_replace = again.items.len >= 2 and rw_find.len > 0;
    if (pair == null and !by_replace) return "";
    if (guide.failed or explored) return "";
    guide.fired.set(.edits, guide.fired.get(.edits) + 1);
    // The edit{find=...} pair first: the edits after it add what it could not.
    var old = rw_find;
    var new = rw_with;
    if (!by_replace) {
        old = edits.items[pair.?].old;
        new = edits.items[pair.?].new;
    }
    // The insert: the line another edit added (its new is its old plus one line).
    var insert: []const u8 = "<the line to add>";
    for (edits.items) |edit| {
        if (edit.old.len == 0 or (eql(edit.old, old) and eql(edit.new, new))) continue;
        var added: []const u8 = "";
        if (std.mem.startsWith(u8, edit.new, edit.old)) {
            added = edit.new[edit.old.len..];
        } else if (std.mem.endsWith(u8, edit.new, edit.old)) {
            added = edit.new[0 .. edit.new.len - edit.old.len];
        }
        added = std.mem.trim(u8, added, "\r\n");
        if (added.len > 0 and std.mem.findScalar(u8, added, '\n') == null) {
            insert = added;
            break;
        }
    }
    var out: Writer.Allocating = .init(arena);
    write_edits(&out.writer, context, grep, old, new, insert) catch return error.OutOfMemory;
    return out.written();
}

fn write_edits(
    w: *Writer,
    context: Context,
    grep: ?Value,
    old: []const u8,
    new: []const u8,
    insert: []const u8,
) Writer.Error!void {
    try w.print("{s}{s}\n", .{ PREFIX, prompts.text(.edits) });
    const pattern = if (grep) |g| text_of(g, "pattern") else "";
    if (pattern.len > 0) {
        const path = relative(text_of(grep.?, "path"), context.cwd);
        try w.writeAll("local r = grep{pattern=");
        try quote(w, pattern);
        try w.writeAll(", path=");
        try quote(w, if (path.len > 0) path else ".");
        if (bool_of(grep.?, "literal")) try w.writeAll(", literal=true");
        const glob = text_of(grep.?, "glob");
        if (glob.len > 0) {
            try w.writeAll(", glob=");
            try quote(w, glob);
        }
        if (bool_of(grep.?, "ignoreCase")) try w.writeAll(", ignoreCase=true");
        try w.writeAll("}\n");
    } else {
        try w.writeAll("local r = grep{pattern=");
        try quote(w, old);
        try w.writeAll(", path=\"<folder>\", literal=true}\n");
    }
    try w.writeAll("text(edit{paths=r.qid, steps={{find=");
    try quote(w, old);
    try w.writeAll(", with=");
    try quote(w, new);
    try w.writeAll("}, {insert=");
    try quote(w, insert);
    try w.writeAll(", after=\"<a regex of the line it follows>\", last=true}}})");
}

/// Built-in operations have fixed roles. Other tools get theirs from the session catalog.
fn operation(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    call: Call,
) Allocator.Error!phase_module.Op {
    const role = for (context.schemas) |schema| {
        if (eql(schema.name, call.name) or eql(schema.route_name, call.name))
            break schema.guide_role;
    } else types.GuideRole.ordinary;
    switch (role) {
        .ordinary => {
            const op = try phase_module.op_of(
                arena,
                context.cwd,
                call.name,
                call.args,
                call.failed,
            );
            if (op.kind == .mutation and op.path.len > 0 and context.cwd.len > 0 and
                try guide.is_git_ignored(arena, context.io, context.cwd, op.path))
            {
                return .{};
            }
            return op;
        },
        .mcp_read => return .{},
        .plugin, .mcp_write, .mcp_idempotent => {
            const key = try arena.print("{s} {s}", .{ call.name, call.args });
            if (role == .plugin or call.failed) return .{
                .kind = .verify,
                .failed = call.failed,
                .shell = role == .plugin,
                .key = key,
                .text = call.args,
            };
            if (role == .mcp_idempotent and eql(guide.idem_key, key)) return .{};
            try guide.set(&guide.idem_key, if (role == .mcp_idempotent) key else "");
            return .{ .kind = .mutation };
        },
    }
}

fn is_git_ignored(
    guide: *const Guide,
    arena: Allocator,
    io: std.Io,
    cwd: []const u8,
    path: []const u8,
) error{OutOfMemory}!bool {
    const res = try git_run.run(
        arena,
        io,
        guide.git_env,
        cwd,
        &.{ "check-ignore", "-q", "--", path },
        64,
    );
    if (!res.success) return false;
    // If `cwd` itself is ignored by an enclosing repo (e.g. a temp folder under .zig-cache),
    // paths inside it are not ignored by this checkout.
    const top = try git_run.run(
        arena,
        io,
        guide.git_env,
        cwd,
        &.{ "rev-parse", "--show-toplevel" },
        4096,
    );
    if (!top.success) return false;
    const root = std.mem.trim(u8, top.output, " \t\r\n");
    const clean_cwd = std.mem.trimEnd(u8, cwd, "/");
    if (eql(root, clean_cwd)) return true;
    const cwd_ignored = try git_run.run(
        arena,
        io,
        guide.git_env,
        root,
        &.{ "check-ignore", "-q", "--", clean_cwd },
        64,
    );
    return !cwd_ignored.success;
}

/// The phase ops of a batch, in run order. A script is one op that changes nothing it names
/// itself, then one op per nested call; a script that failed with no nested call before it is
/// not a verification.
fn ops_of(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    calls: []const Call,
) error{OutOfMemory}!std.ArrayList(phase_module.Op) {
    var ops: std.ArrayList(phase_module.Op) = .empty;
    for (calls) |call| {
        // A refused call ran nothing: neither a verification nor a change.
        if (call.refused) {
            try ops.append(arena, .{});
            continue;
        }
        const found: phase_module.Locations = if (call.failed)
            try phase_module.locations(arena, context.io, call.text, context.cwd)
        else
            .{};
        const loc = found.loc;
        if (tool_of(call) == .codemode) {
            const args = parse(arena, call.args);
            const code = if (args) |value| text_of(value, "code") else "";
            // gate{job=ID} in a later script looks at the job a gate{} started.
            var gate = std.mem.find(u8, code, "gate{") != null or
                std.mem.find(u8, code, "gate(") != null;
            // A script with no nested calls may still have run an unrecorded tool unless
            // codemode explicitly reported whether an unrecorded mutating helper ran.
            const unknown_shell = if (call.unrecorded_effect) |u|
                u and !call.failed
            else
                call.nested.len == 0 and !call.failed;
            try ops.append(arena, .{ .shell = unknown_shell });
            // tests{} and headless{}: test_run's command action names the call, the bash call
            // after it is the run, and the parse action's report goes to that run.
            var prev: []const u8 = "";
            var pending: []const u8 = "";
            for (call.nested) |nested| {
                defer prev = nested.name;
                if (eql(nested.name, "test_run")) {
                    if (std.mem.find(u8, nested.args, "\"command\"") != null) {
                        pending = try phase_module.test_run_call(arena, nested.args);
                    } else if (nested.text.len > 0 and ops.items.len > 0 and
                        ops.items[ops.items.len - 1].declared)
                    {
                        const run = &ops.items[ops.items.len - 1];
                        run.report = nested.text;
                        // The report decides: a structured call does not raise the run's exit.
                        if (parse(arena, nested.text)) |value| if (field(value, "ok")) |ok| {
                            if (ok == .bool and !ok.bool) run.failed = true;
                        };
                    }
                }
                if (nested.refused) {
                    try ops.append(arena, .{});
                    continue;
                }
                var op = try guide.operation(arena, context, nested);
                if (op.kind == .verify) op.text = code;
                // tests{} and headless{} keep their report for the composites. Their failure
                // comes from the report: it has no location unless the script failed.
                const runner = op.kind == .verify and (eql(nested.name, "tests") or
                    eql(nested.name, "headless"));
                const report = if (runner) parse(arena, nested.text) else null;
                if (op.failed) {
                    const own: phase_module.Locations = if (loc.len > 0)
                        found
                    else if (runner)
                        .{}
                    else
                        try phase_module.locations(arena, context.io, nested.text, context.cwd);
                    op.loc = own.loc;
                    op.locs = own.locs;
                }
                if (op.kind == .verify and eql(nested.name, "bash") and eql(prev, "test_run")) {
                    op.declared = true;
                    op.call = pending;
                }
                if (runner) {
                    op.report = nested.text;
                    // The runner's command is the scope: a run covers a package only when its
                    // command names it.
                    const command = if (report) |value| text_of(value, "command") else "";
                    op.scope = try phase_module.without_cwd(arena, context.cwd, command);
                    // Each run writes its own log: a rerun is never the same failure again.
                    guide.runner_runs +%= 1;
                    op.key = try arena.print("{s} {d}", .{ op.key, guide.runner_runs });
                }
                // gate{}: its background start verifies nothing; a look at its job that saw it
                // end is the verification.
                if (eql(nested.name, "bash")) {
                    if (std.mem.find(u8, nested.args, helpers.GATE_MARK) != null) {
                        gate = true;
                        op = .{ .shell = true };
                    } else if (!gate or std.mem.find(u8, nested.args, "\"job\"") == null) {
                        op = try guide.job_op(arena, context, nested, op);
                    } else {
                        const ended = std.mem.find(u8, nested.text, " · exit 0 · ") != null;
                        // Still running.
                        if (!nested.failed and !ended) op = .{ .shell = true } else op = .{
                            .kind = .verify,
                            .failed = nested.failed,
                            .declared = true,
                            .gate = true,
                            .key = "gate",
                            .text = code,
                            .scope = op.scope,
                            .shell = true,
                            .call = "gate{}",
                            .loc = op.loc,
                            .locs = op.locs,
                        };
                    }
                }
                guide.stale_jobs(op);
                try ops.append(arena, op);
            }
            continue;
        }
        var op = try guide.operation(arena, context, call);
        if (tool_of(call) == .bash) op = try guide.job_op(arena, context, call, op);
        if (op.failed) {
            op.loc = loc;
            op.locs = found.locs;
        }
        guide.stale_jobs(op);
        try ops.append(arena, op);
    }
    return ops;
}

/// A bash call's role when it starts a background job or looks at one. A start (also a
/// foreground command its time limit made a job) and a look at a running job verify nothing.
/// A look that sees a job of this session end is the verification of the job's command,
/// unless an edit ran after the job started.
fn job_op(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    call: Call,
    op: phase_module.Op,
) error{OutOfMemory}!phase_module.Op {
    const args = parse(arena, call.args) orelse return op;
    const started = job_number(call.text, "started background job ") orelse
        job_number(call.text, "running after ");
    if (started) |number| {
        try guide.add_job(number, text_of(args, "command"));
        return .{ .shell = op.shell };
    }
    if (bool_of(args, "background")) return .{ .shell = op.shell };
    const id = text_of(args, "job");
    if (id.len == 0) return op;
    const number = job_id(id) orelse return .{};
    const index = for (guide.jobs.items, 0..) |job, index| {
        if (job.number == number) break index;
    } else return .{};
    // A running, cancelled or timed out job: no exit to judge.
    if (std.mem.find(u8, call.text, " · exit ") == null) return .{ .shell = true };
    const job = guide.jobs.orderedRemove(index);
    defer guide.gpa.free(job.command);
    if (job.stale) return .{ .shell = true };
    const job_args = try std.json.Stringify.valueAlloc(arena, .{ .command = job.command }, .{});
    var ended = try phase_module.op_of(arena, context.cwd, "bash", job_args, call.failed);
    if (ended.kind != .verify) return .{ .shell = true };
    // The key and the scope are in the arena already; the command is freed below.
    ended.text = try arena.dupe(u8, job.command);
    ended.shell = true;
    ended.loc = op.loc;
    ended.locs = op.locs;
    return ended;
}

fn add_job(guide: *Guide, number: u32, command: []const u8) error{OutOfMemory}!void {
    if (guide.jobs.items.len == JOBS_MAX) return;
    const copy = try guide.gpa.dupe(u8, command);
    errdefer guide.gpa.free(copy);
    try guide.jobs.append(guide.gpa, .{ .number = number, .command = copy });
}

/// A change makes every job started before it stale.
fn stale_jobs(guide: *Guide, op: phase_module.Op) void {
    if (op.kind != .mutation) return;
    for (guide.jobs.items) |*job| job.stale = true;
}

/// The job number in the first line of `text` when it starts with `head`: "job b7" gives 7.
fn job_number(text: []const u8, head: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, text, head)) return null;
    const line = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    const at = std.mem.find(u8, line, "job b") orelse return null;
    const digits = line[at + "job b".len ..];
    const end = std.mem.findNone(u8, digits, "0123456789") orelse digits.len;
    return std.fmt.parseInt(u32, digits[0..end], 10) catch null;
}

/// The number of a job id: "b7" gives 7; null for another form.
fn job_id(id: []const u8) ?u32 {
    if (!std.mem.startsWith(u8, id, "b")) return null;
    return std.fmt.parseInt(u32, id[1..], 10) catch null;
}

/// The project declares its checks: .ymir/checks.json is in the working folder.
fn declared(context: Context) bool {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = if (context.cwd.len > 0) std.mem.print(
        &buffer,
        "{s}/.ymir/checks.json",
        .{context.cwd},
    ) catch return false else ".ymir/checks.json";
    std.Io.Dir.cwd().access(context.io, path, .{}) catch return false;
    return true;
}

/// Two guide texts, a line feed between them when both are there.
fn join(arena: Allocator, first: []const u8, second: []const u8) error{OutOfMemory}![]const u8 {
    if (first.len == 0) return second;
    if (second.len == 0) return first;
    return std.mem.concat(arena, u8, &.{ first, "\n", second });
}

fn free_list(gpa: Allocator, list: *std.ArrayList([]u8)) void {
    for (list.items) |text| gpa.free(text);
    list.clearAndFree(gpa);
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// The tools whose calls the hints read. The calls of other tools (helpers, MCP and plugin
/// tools) are read by none.
const Tool = enum {
    read,
    write,
    edit,
    bash,
    grep,
    query,
    files,
    symbols,
    db,
    codemode,
    subagent,
};

/// The tool of a call; null for a tool that no hint reads.
fn tool_of(call: Call) ?Tool {
    return std.meta.stringToEnum(Tool, call.name);
}

/// A single codemode script whose only nested calls are reads.
fn is_reads_only_script(calls: []const Call) bool {
    var reads: usize = 0;
    var scripts: usize = 0;
    for (calls) |call| {
        if (call.refused) continue;
        if (tool_of(call)) |tool| switch (tool) {
            .read => reads += 1,
            .codemode => {
                scripts += 1;
                if (scripts > 1) return false;
            },
            else => return false,
        } else return false;
    }
    return scripts == 1 and reads >= 1;
}

fn clear_prev_reads(guide: *Guide) void {
    for (guide.prev_reads.items) |spec| spec.deinit(guide.gpa);
    guide.prev_reads.clearRetainingCapacity();
}

fn save_prev_reads(guide: *Guide, specs: []const ReadSpecView) error{OutOfMemory}!void {
    guide.clear_prev_reads();
    const limit = @min(specs.len, PREV_READS_MAX);
    for (specs[0..limit]) |s| {
        const path = try guide.gpa.dupe(u8, s.path);
        errdefer guide.gpa.free(path);
        const symbol = try guide.gpa.dupe(u8, s.symbol);
        errdefer guide.gpa.free(symbol);
        try guide.prev_reads.append(guide.gpa, .{
            .path = path,
            .first = s.first,
            .last = s.last,
            .whole = s.whole,
            .outline = s.outline,
            .symbol = symbol,
        });
    }
}

fn int_of(args: Value, key: []const u8) ?u32 {
    const v = field(args, key) orelse return null;
    return switch (v) {
        .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn json_u32(v: Value) ?u32 {
    return switch (v) {
        .integer => |n| if (n > 0 and n <= std.math.maxInt(u32)) @intCast(n) else null,
        else => null,
    };
}

fn extract_read_specs(
    arena: Allocator,
    calls: []const Call,
) error{OutOfMemory}![]const ReadSpecView {
    var out: std.ArrayList(ReadSpecView) = .empty;
    for (calls) |call| {
        if (call.refused or tool_of(call) != .read) continue;
        const args = parse(arena, call.args) orelse continue;
        const path = text_of(args, "path");
        if (path.len == 0) continue;

        const arr = array_of(args, "lines");
        if (arr.len > 0) {
            if (arr.len == 2) {
                if (json_u32(arr[0])) |a| {
                    if (json_u32(arr[1])) |b| {
                        if (b >= a) {
                            try out.append(arena, .{ .path = path, .first = a, .last = b });
                            continue;
                        }
                    }
                }
            }
            var added_multi = false;
            for (arr) |item| {
                if (item != .array or item.array.items.len != 2) continue;
                const a = json_u32(item.array.items[0]) orelse continue;
                const b = json_u32(item.array.items[1]) orelse continue;
                if (b < a) continue;
                try out.append(arena, .{ .path = path, .first = a, .last = b });
                added_multi = true;
            }
            if (added_multi) continue;
        }

        const off = int_of(args, "offset");
        const lim = int_of(args, "limit");
        if (off != null or lim != null) {
            const first = off orelse 1;
            const last = if (lim) |l| first +| l -| 1 else 0;
            try out.append(arena, .{ .path = path, .first = first, .last = last });
            continue;
        }

        const sym = text_of(args, "symbol");
        if (sym.len > 0) {
            try out.append(arena, .{ .path = path, .symbol = sym });
            continue;
        }
        if (bool_of(args, "outline")) {
            try out.append(arena, .{ .path = path, .outline = true });
            continue;
        }
        if (bool_of(args, "whole")) {
            try out.append(arena, .{ .path = path, .whole = true });
            continue;
        }
        try out.append(arena, .{ .path = path });
    }
    return out.items;
}

fn format_combined_reads(
    arena: Allocator,
    prev: []const ReadSpec,
    curr: []const ReadSpecView,
) error{OutOfMemory}![]const u8 {
    var all: std.ArrayList(ReadSpecView) = .empty;
    for (prev) |s| {
        try all.append(arena, .{
            .path = s.path,
            .first = s.first,
            .last = s.last,
            .whole = s.whole,
            .outline = s.outline,
            .symbol = s.symbol,
        });
    }
    for (curr) |s| try all.append(arena, s);
    if (all.items.len == 0) return "";

    // Group in first-seen path order; range-only reads of the same file merge into lines={{...}}.
    var seen_paths: std.ArrayList([]const u8) = .empty;
    for (all.items) |s| {
        if (!contains(seen_paths.items, s.path)) try seen_paths.append(arena, s.path);
    }

    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    var emitted: usize = 0;
    for (seen_paths.items) |path| {
        var ranges: std.ArrayList(struct { first: u32, last: u32 }) = .empty;
        var has_other = false;
        for (all.items) |s| {
            if (!eql(s.path, path)) continue;
            if (s.first > 0 and s.last >= s.first and !s.whole and !s.outline and
                s.symbol.len == 0)
            {
                try ranges.append(arena, .{ .first = s.first, .last = s.last });
            } else {
                has_other = true;
            }
        }
        if (!has_other and ranges.items.len > 0) {
            if (emitted > 0) w.writeAll("; ") catch return error.OutOfMemory;
            w.writeAll("text(read{path=") catch return error.OutOfMemory;
            quote(w, path) catch return error.OutOfMemory;
            if (ranges.items.len == 1) {
                w.print(", lines={{{d}, {d}}}}})", .{
                    ranges.items[0].first,
                    ranges.items[0].last,
                }) catch return error.OutOfMemory;
            } else {
                w.writeAll(", lines={") catch return error.OutOfMemory;
                for (ranges.items, 0..) |r, idx| {
                    if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
                    w.print("{{{d}, {d}}}", .{ r.first, r.last }) catch return error.OutOfMemory;
                }
                w.writeAll("}})") catch return error.OutOfMemory;
            }
            emitted += 1;
            continue;
        }
        for (all.items) |s| {
            if (!eql(s.path, path)) continue;
            if (emitted > 0) w.writeAll("; ") catch return error.OutOfMemory;
            w.writeAll("text(read{path=") catch return error.OutOfMemory;
            quote(w, path) catch return error.OutOfMemory;
            if (s.first > 0 and s.last >= s.first) {
                w.print(", lines={{{d}, {d}}}}})", .{ s.first, s.last }) catch
                    return error.OutOfMemory;
            } else if (s.first > 0) {
                w.print(", lines={{{d}, {d}}}}})", .{ s.first, s.first + 99 }) catch
                    return error.OutOfMemory;
            } else if (s.symbol.len > 0) {
                w.writeAll(", symbol=") catch return error.OutOfMemory;
                quote(w, s.symbol) catch return error.OutOfMemory;
                w.writeAll("})") catch return error.OutOfMemory;
            } else {
                w.writeAll("})") catch return error.OutOfMemory;
            }
            emitted += 1;
        }
    }
    return out.written();
}

/// The `action` arguments that the hints read.
const Action = enum { status, activity, start };

fn action_of(args: Value) ?Action {
    return std.meta.stringToEnum(Action, text_of(args, "action"));
}

fn contains(list: []const []const u8, text: []const u8) bool {
    for (list) |item| if (eql(item, text)) return true;
    return false;
}

fn format_text(arena: Allocator, comptime format: []const u8, args: anytype) error{
    OutOfMemory,
}![]const u8 {
    return arena.print(format, args);
}

/// A Lua string literal in double quotes.
pub fn quote(w: *Writer, text: []const u8) Writer.Error!void {
    try w.writeByte('"');
    for (text) |c| switch (c) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\t' => try w.writeAll("\\t"),
        else => try w.writeByte(c),
    };
    try w.writeByte('"');
}

/// The object of `text`; null for text that is not a JSON object. No memory gives no guide
/// either: the guide is optional.
fn parse(arena: Allocator, text: []const u8) ?Value {
    const value = std.json.parseFromSliceLeaky(Value, arena, text, .{}) catch return null;
    if (value != .object) return null;
    return value;
}

fn field(value: Value, name: []const u8) ?Value {
    if (value != .object) return null;
    return value.object.get(name);
}

fn text_of(value: Value, name: []const u8) []const u8 {
    const member = field(value, name) orelse return "";
    return if (member == .string) member.string else "";
}

fn bool_of(value: Value, name: []const u8) bool {
    const member = field(value, name) orelse return false;
    return member == .bool and member.bool;
}

fn array_of(value: Value, name: []const u8) []const Value {
    const member = field(value, name) orelse return &.{};
    return if (member == .array) member.array.items else &.{};
}

fn trim_slash(path: []const u8) []const u8 {
    return std.mem.trimStart(u8, path, "/");
}

/// A path relative to the working folder (a slice of `path`).
fn relative(path: []const u8, cwd: []const u8) []const u8 {
    var out = path;
    if (cwd.len > 0 and std.mem.startsWith(u8, out, cwd)) out = trim_slash(out[cwd.len..]);
    var step: usize = 0;
    while (step < 64 and std.mem.startsWith(u8, out, "./")) : (step += 1) out = out[2..];
    return out;
}

fn under(arena: Allocator, cwd: []const u8, path: []const u8) error{OutOfMemory}![]const u8 {
    if (cwd.len == 0) return path;
    return arena.print("{s}/{s}", .{ cwd, path });
}

/// A test file by its name or folder: test_x, x_test., x.test., x_spec., x.spec., or a part of
/// the folder named test, tests, __tests__ or spec.
pub fn test_file(path: []const u8) bool {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const base = path[if (slash) |at| at + 1 else 0..];
    if (std.mem.startsWith(u8, base, "test_")) return true;
    for ([_][]const u8{ "_test.", ".test.", "_spec.", ".spec." }) |word| {
        if (std.mem.find(u8, base, word) != null) return true;
    }
    const folder = path[0 .. slash orelse return false];
    var parts = std.mem.splitScalar(u8, folder, '/');
    while (parts.next()) |part| {
        for ([_][]const u8{ "test", "tests", "__tests__", "spec" }) |name|
            if (eql(part, name)) return true;
    }
    return false;
}

/// The test file next to a source file that exists: x_test.e, test_x.e, x.test.e, x.spec.e,
/// tests/test_x.e beside it or at the root. Empty: none.
fn sibling_test(
    arena: Allocator,
    context: Context,
    path: []const u8,
) error{OutOfMemory}![]const u8 {
    const slash = std.mem.findScalarLast(u8, path, '/');
    const folder = path[0..if (slash) |at| at + 1 else 0];
    const base = path[folder.len..];
    const dot = std.mem.findScalarLast(u8, base, '.') orelse return "";
    if (dot == 0) return "";
    const stem = base[0..dot];
    const ext = base[dot..];
    const candidates = [_][]const u8{
        try format_text(arena, "{s}{s}_test{s}", .{ folder, stem, ext }),
        try format_text(arena, "{s}test_{s}{s}", .{ folder, stem, ext }),
        try format_text(arena, "{s}{s}.test{s}", .{ folder, stem, ext }),
        try format_text(arena, "{s}{s}.spec{s}", .{ folder, stem, ext }),
        try format_text(arena, "{s}tests/test_{s}{s}", .{ folder, stem, ext }),
        try format_text(arena, "tests/test_{s}{s}", .{ stem, ext }),
    };
    for (candidates) |candidate| {
        const full = try under(arena, context.cwd, candidate);
        std.Io.Dir.cwd().access(context.io, full, .{}) catch continue;
        return candidate;
    }
    return "";
}

/// Body: the last grep without expand or body, when no later call of the batch reads a file:
/// the read of its definitions by name.
fn hint_body(arena: Allocator, calls: []const Call) error{OutOfMemory}![]const u8 {
    var last: ?usize = null;
    for (calls, 0..) |call, index| if (tool_of(call) == .grep) {
        last = index;
    };
    const index = last orelse return "";
    for (calls[index + 1 ..]) |call|
        if (tool_of(call) == .read or tool_of(call) == .query or
            tool_of(call) == .files or tool_of(call) == .symbols or
            tool_of(call) == .db) return "";
    const call = calls[index];
    // Structured grep already returns the enclosing definitions as item fields.
    if (call.structured) return "";
    const args = parse(arena, call.args) orelse return "";
    if (field(args, "expand")) |expand| {
        if (expand == .bool or (expand == .string and expand.string.len > 0)) return "";
    }
    if (bool_of(args, "body")) return "";
    if (model_text.is_body_report(call.text)) return "";
    const snippet = try definitions(arena, call.text, text_of(args, "path"));
    if (snippet.len == 0) return "";
    return format_text(arena, "{s}\n{s}", .{ prompts.text(.body), snippet });
}

/// The read of a grep's enclosing definitions ("  [in Name first-last" tags, or the table
/// format's enclosing column): one read per file, by name, when they are 1 to `DEFS_MAX`
/// definitions in at most `FILES_MAX` files. Empty: none.
fn definitions(
    arena: Allocator,
    text: []const u8,
    one_path: []const u8,
) error{OutOfMemory}![]const u8 {
    var targets: model_text.BodyTargets = .{};
    var group = one_path;
    var source_lines = std.mem.splitScalar(u8, text, '\n');
    while (source_lines.next()) |line| {
        var name: []const u8 = "";
        var path: []const u8 = "";
        if (std.mem.startsWith(u8, line, "\"")) {
            if (std.mem.findScalar(u8, line[1..], '"')) |end| {
                if (end > 0) group = line[1 .. 1 + end];
            }
            continue;
        } else if (line.len > 2 and std.mem.startsWith(u8, line, "  ") and
            std.ascii.isDigit(line[2]))
        {
            var parts = std.mem.splitScalar(u8, line[2..], ',');
            _ = parts.next();
            _ = parts.next() orelse continue;
            const enclosing = parts.next() orelse continue;
            if (parts.rest().len == 0 and parts.index == null) continue;
            if (enclosing.len == 0 or eql(enclosing, "\"\"")) return "";
            name = enclosing;
            path = group;
        } else {
            const at = std.mem.find(u8, line, "  [in ") orelse continue;
            const tag = line[at + 6 ..];
            const space = std.mem.findScalar(u8, tag, ' ') orelse return "";
            if (space == 0) return "";
            name = tag[0..space];
            path = one_path;
            if (line.len > 0 and !std.ascii.isDigit(line[0])) {
                const colon = std.mem.findScalar(u8, line, ':') orelse continue;
                if (colon == 0) continue;
                path = line[0..colon];
            }
        }
        if (!targets.add(path, name)) return "";
    }
    if (!targets.ok()) return "";
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    for (targets.files[0..targets.file_count], 0..) |path, index| {
        if (index > 0) w.writeByte('\n') catch return error.OutOfMemory;
        w.writeAll("text(read{path=") catch return error.OutOfMemory;
        quote(w, path) catch return error.OutOfMemory;
        w.writeAll(", symbols={") catch return error.OutOfMemory;
        for (targets.names[index][0..targets.name_counts[index]], 0..) |name, k| {
            if (k > 0) w.writeAll(", ") catch return error.OutOfMemory;
            quote(w, name) catch return error.OutOfMemory;
        }
        w.writeAll("}})") catch return error.OutOfMemory;
    }
    return out.written();
}

/// The longest `sleep N` of a command, in seconds (0: none).
fn sleep_seconds(command: []const u8) u32 {
    var best: u32 = 0;
    var rest = command;
    while (std.mem.find(u8, rest, "sleep ")) |at| {
        const word_part = at > 0 and (rest[at - 1] == '_' or std.ascii.isLower(rest[at - 1]));
        rest = rest[at + "sleep ".len ..];
        if (word_part) continue;
        var end: usize = 0;
        while (end < rest.len and (std.ascii.isDigit(rest[end]) or rest[end] == '.')) end += 1;
        const seconds = std.fmt.parseFloat(f64, rest[0..end]) catch continue;
        if (seconds >= 0 and seconds < 1e9) best = @max(best, @as(u32, @intFromFloat(seconds)));
    }
    return best;
}

/// The command starts a job it then waits for: a trailing & or nohup.
fn starts_job(command: []const u8) bool {
    if (std.mem.find(u8, command, "nohup ") != null) return true;
    for (command, 0..) |c, index| {
        if (c != '&') continue;
        const next_ok = index + 1 == command.len or command[index + 1] != '&';
        const prev_ok = index == 0 or (command[index - 1] != '&' and command[index - 1] != '>');
        if (next_ok and prev_ok) return true;
    }
    return false;
}

/// A grep pattern scout searches as it is: no regex operator, at least `TERM_MIN` bytes.
fn literal(pattern: []const u8) bool {
    return pattern.len >= TERM_MIN and std.mem.findAny(u8, pattern, "\\[]()|*+?^${}") == null;
}

const Hits = struct { hits: i64, files: i64 };

/// The hits and files of a grep result's summary line ("summary: 5 occurrences of x in 3
/// files"). Null: no summary line.
fn hits_of(text: []const u8) ?Hits {
    const first = text[0 .. std.mem.findScalar(u8, text, '\n') orelse text.len];
    if (!std.mem.startsWith(u8, first, "summary: ")) return null;
    const hits = leading_number(first["summary: ".len..]) orelse return null;
    var files: i64 = 1;
    if (std.mem.endsWith(u8, first, "files")) {
        if (std.mem.findLast(u8, first, " in ")) |at|
            files = leading_number(first[at + 4 ..]) orelse return null;
    }
    return .{ .hits = hits, .files = files };
}

fn leading_number(text: []const u8) ?i64 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    return std.fmt.parseInt(i64, text[0..end], 10) catch null;
}

/// The first `name{...}` block of a script (its braces), or null.
fn block_of(code: []const u8, name: []const u8) ?[]const u8 {
    var start: usize = 0;
    while (std.mem.findPos(u8, code, start, name)) |at| {
        start = at + name.len;
        const open = at + name.len;
        if (open >= code.len or code[open] != '{') continue;
        var depth: usize = 0;
        for (code[open..], open..) |c, index| {
            if (c == '{') depth += 1;
            if (c == '}') {
                depth -= 1;
                if (depth == 0) return code[open .. index + 1];
            }
        }
        return null;
    }
    return null;
}

/// The string value of `name=` in a Lua table block ("..." or '...'). Empty: none.
fn lua_string(arena: Allocator, block: []const u8, name: []const u8) error{OutOfMemory}![]const u8 {
    var start: usize = 0;
    while (std.mem.findPos(u8, block, start, name)) |at| {
        start = at + name.len;
        const before_ok = at == 0 or !(std.ascii.isAlphanumeric(block[at - 1]) or
            block[at - 1] == '_');
        var index = at + name.len;
        while (index < block.len and block[index] == ' ') index += 1;
        if (!before_ok or index >= block.len or block[index] != '=') continue;
        index += 1;
        while (index < block.len and block[index] == ' ') index += 1;
        if (index >= block.len or (block[index] != '"' and block[index] != '\'')) return "";
        const delimiter = block[index];
        var out: std.ArrayList(u8) = .empty;
        index += 1;
        while (index < block.len and block[index] != delimiter) : (index += 1) {
            if (block[index] == '\\' and index + 1 < block.len) index += 1;
            try out.append(arena, block[index]);
        }
        return out.items;
    }
    return "";
}

// Private-API unit tests (public-API tests live in guide_test.zig).

const testing = std.testing;

fn script_of(nested: []const Call) Call {
    return .{ .name = "codemode", .nested = nested };
}

// expected from: rand-ref-c call 9 (rendered hint on a failed script)
test "guide parity replay: a scratch write does not hide the sibling test" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try tmp.dir.createDirPath(testing.io, "src/agent");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/agent/adapter_test.odin",
        .data = "package agent\n",
    });
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = testing.io, .cwd = cwd };
    const outside = try guide.operation(arena, context, .{
        .name = "write",
        .args = "{\"path\":\"/elsewhere/out.jsonl\"}",
    });
    try testing.expectEqual(.other, outside.kind);
    const inside = try guide.operation(arena, context, .{
        .name = "write",
        .args = try std.json.Stringify.valueAlloc(
            arena,
            .{ .path = try arena.print("{s}/src/a.odin", .{cwd}) },
            .{},
        ),
    });
    try testing.expectEqualStrings("src/a.odin", inside.path);
    _ = try guide.turn(arena, context, &.{script_of(&.{
        .{ .name = "bash", .args = "{\"command\":\"echo ${TMPDIR:-/tmp}\"}" },
        .{ .name = "write", .args = "{\"path\":\"/tmp/callcount/count.py\"}" },
        .{ .name = "bash", .args = "{}", .failed = true },
    })}, false);
    const old_temp = "/tmp/project/.ymir/local/tmp/" ++
        "yw_f73ea51e514566d5/rand-ref-c/tmp.VUxsvj/callcount/";
    _ = try guide.turn(arena, context, &.{script_of(&.{.{
        .name = "edit",
        .args = "{\"path\":\"" ++ old_temp ++ "count.py\"," ++
            "\"old\":\"j+=2\\n                    ;\\n\",\"new\":\"j+=2\\n\"}",
        .failed = true,
    }})}, false);
    var script = script_of(&.{
        .{
            .name = "read",
            .args = "{\"path\":\"src/agent/adapter.odin\",\"offset\":14,\"limit\":26}",
        },
        .{
            .name = "read",
            .args = "{\"path\":\"src/testkit/testkit.odin\",\"offset\":55,\"limit\":30}",
        },
        .{ .name = "read", .args = "{\"path\":\"" ++ old_temp ++ "out.json\"}", .failed = true },
        // The tests hint needs a batch that edits: a question gets none.
        .{
            .name = "edit",
            .args = "{\"path\":\"src/testkit/testkit.odin\",\"old\":\"a\",\"new\":\"b\"}",
        },
    });
    script.failed = true;
    const line = try guide.turn(arena, context, &.{script}, false);
    try testing.expectEqualStrings(
        "[ymir guide] Changed since the last verification: src/testkit/testkit.odin. Next, " ++
            "one call that verifies and reads a failure in the same script:\n" ++
            "local r = steps{{\"tests\", \"<the project's test command>\"}}\n" ++
            "if not r.ok then text(r); text(read{path=\"src/testkit/testkit.odin\", " ++
            "lines={<first failing line - 5>, <first failing line + 5>}}) end\n" ++
            phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".\n" ++
            "[ymir guide] Tests of adapter.odin: src/agent/adapter_test.odin. " ++
            "Add read{path=\"src/agent/adapter_test.odin\"} to your next script.",
        line,
    );
}

test "guide: Search uses summary thresholds and skips a batch that reads code" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ctx: Context = .{ .io = testing.io };
    const grep: Call = .{
        .name = "grep",
        .args = "{\"pattern\":\"retry\",\"path\":\"src\"}",
        .text = "summary: 5 occurrences of retry in 3 files\n",
    };
    var other = grep;
    other.args = "{\"pattern\":\"send_all\",\"path\":\"src/net\"}";
    other.text = "summary: 3 occurrences of send_all in 1 file\n";
    const two = try guide.hint_search(a, ctx, &.{ grep, other }, false);
    try testing.expect(std.mem.startsWith(u8, two, "Hits in 4 files"));
    try testing.expect(std.mem.endsWith(
        u8,
        two,
        "\ntext(grep{pattern=\"retry\", path=\"src\", body=true})\n" ++
            "text(grep{pattern=\"send_all\", path=\"src/net\", body=true})",
    ));
    for ([_][]const u8{ "read", "query" }) |name| {
        const reads = [_]Call{ grep, .{ .name = name } };
        try testing.expectEqualStrings("", try guide.hint_search(a, ctx, &reads, false));
    }
    for ([_][]const u8{ "2 occurrences in 1 file", "41 occurrences in 9 files" }) |summary| {
        other.text = try a.print("summary: {s}\n", .{summary});
        try testing.expectEqualStrings("", try guide.hint_search(a, ctx, &.{other}, false));
    }
    other = grep;
    other.args = "{\"pattern\":\"retry\",\"expand\":\"definition\"}";
    try testing.expectEqualStrings("", try guide.hint_search(a, ctx, &.{other}, false));
    try testing.expectEqualStrings("", try guide.hint_search(a, ctx, &.{grep}, true));
    _ = try guide.track(ctx, .{ .name = "query" });
    try testing.expectEqualStrings("", try guide.hint_search(a, ctx, &.{grep}, false));
}

test "guide: a job lookup and plugin verify; remote annotations classify nested calls" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const schema = types.ToolSchema;
    const catalog = [_]schema{
        .{ .name = "build_it", .description = "", .schema = "{}", .guide_role = .plugin },
        .{ .name = "fetch", .description = "", .schema = "{}", .guide_role = .mcp_read },
        .{ .name = "set", .description = "", .schema = "{}", .guide_role = .mcp_idempotent },
        .{ .name = "save", .description = "", .schema = "{}", .guide_role = .mcp_write },
    };
    const context: Context = .{ .io = testing.io, .schemas = &catalog };
    const calls = [_]Call{
        .{ .name = "bash", .args = "{\"job\":1}" },
        .{ .name = "build_it" },
        .{
            .name = "codemode",
            .nested = &.{
                .{ .name = "fetch" },
                .{ .name = "set" },
                .{ .name = "set" },
                .{ .name = "save" },
                // Neither failure nor refusal changes state.
                .{ .name = "save", .failed = true },
                .{ .name = "save", .refused = true },
            },
        },
    };
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const ops = try guide.ops_of(scratch.allocator(), context, &calls);
    const kinds = [_]phase_module.OpKind{
        .verify, .verify, .other, .other, .mutation, .other, .mutation, .verify, .other,
    };
    try testing.expectEqual(kinds.len, ops.items.len);
    for (kinds, ops.items, 0..) |kind, op, i| {
        try testing.expectEqual(kind, op.kind);
        try testing.expectEqual(i < 2, op.shell);
        try testing.expectEqual(i == 7, op.failed);
    }
}

test "guide: an MCP call without annotations is a change; read-only and repeated idempotent not" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const schema = types.ToolSchema;
    const catalog = [_]schema{
        .{ .name = "mcp__s__plain", .description = "", .schema = "{}", .guide_role = .mcp_write },
        .{ .name = "mcp__s__look", .description = "", .schema = "{}", .guide_role = .mcp_read },
        .{
            .name = "mcp__s__put",
            .description = "",
            .schema = "{}",
            .guide_role = .mcp_idempotent,
        },
    };
    const context: Context = .{ .io = testing.io, .schemas = &catalog };
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const Case = struct { name: []const u8, args: []const u8, kind: phase_module.OpKind };
    for ([_]Case{
        .{ .name = "mcp__s__plain", .args = "{}", .kind = .mutation },
        .{ .name = "mcp__s__plain", .args = "{}", .kind = .mutation },
        .{ .name = "mcp__s__look", .args = "{}", .kind = .other },
        .{ .name = "mcp__s__put", .args = "{\"k\":1}", .kind = .mutation },
        .{ .name = "mcp__s__put", .args = "{\"k\":1}", .kind = .other },
        .{ .name = "mcp__s__put", .args = "{\"k\":2}", .kind = .mutation },
    }) |case| {
        const op = try guide.operation(arena, context, .{ .name = case.name, .args = case.args });
        try testing.expectEqual(case.kind, op.kind);
    }
    const failed = try guide.operation(arena, context, .{
        .name = "mcp__s__plain",
        .args = "{}",
        .failed = true,
    });
    try testing.expect(failed.kind == .verify and failed.failed);
    const read = try guide.operation(arena, context, .{ .name = "read", .args = "{}" });
    try testing.expectEqual(phase_module.OpKind.other, read.kind);
}

test "guide: a write outside the checkout is no change; a hidden pipe pass is no verification" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = testing.io, .cwd = cwd };
    const other = try guide.operation(arena, context, .{
        .name = "write",
        .args = "{\"path\":\"/elsewhere/out.jsonl\"}",
    });
    try testing.expectEqual(phase_module.OpKind.other, other.kind);
    const inside = try guide.operation(arena, context, .{
        .name = "write",
        .args = try arena.print("{{\"path\":\"{s}/src/a.odin\"}}", .{cwd}),
    });
    try testing.expectEqualStrings("src/a.odin", inside.path);
    const Case = struct { command: []const u8, failed: bool, kind: phase_module.OpKind };
    for ([_]Case{
        .{ .command = "./test.sh src | head", .failed = false, .kind = .other },
        .{ .command = "./test.sh src | head", .failed = true, .kind = .verify },
        .{ .command = "set -o pipefail; ./test.sh src | head", .failed = false, .kind = .verify },
        .{ .command = "./build.sh || exit 1", .failed = false, .kind = .verify },
        .{ .command = "grep -E 'a|b' src/a.odin", .failed = false, .kind = .verify },
    }) |case| {
        var args: Writer.Allocating = .init(arena);
        std.json.Stringify.value(.{ .command = case.command }, .{}, &args.writer) catch
            return error.OutOfMemory;
        const op = try guide.operation(arena, context, .{
            .name = "bash",
            .args = args.written(),
            .failed = case.failed,
        });
        try testing.expectEqual(case.kind, op.kind);
    }
}

test "guide repeat_tests: 2nd tests{} with no edit fires repeat_tests" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const context: Context = .{ .io = testing.io };
    const want = TEXT.get(.repeat_tests);

    // Direct tests{} call repeated without an edit.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const run_tests = [_]Call{.{
            .name = "codemode",
            .args = "{\"code\":\"tests{}\"}",
            .nested = &.{.{ .name = "tests", .args = "{}" }},
        }};
        const first = try guide.turn(arena, context, &run_tests, false);
        try testing.expect(std.mem.find(u8, first, want) == null);
        const second = try guide.turn(arena, context, &run_tests, false);
        try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), second);
    }

    // Runtime test_run command/parse sequence repeated after a failed test without an edit.
    {
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        const edit_and_test = [_]Call{.{
            .name = "codemode",
            .args = "{\"code\":\"edit+tests\"}",
            .nested = &.{
                .{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" },
                .{
                    .name = "test_run",
                    .args = "{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"src\"]}",
                },
                .{ .name = "bash", .args = "{\"command\":\"./test.sh src\"}", .failed = true },
                .{
                    .name = "test_run",
                    .args = "{\"action\":\"parse\",\"kind\":\"tests\"}",
                    .text = "{\"ok\":false,\"failed\":1}",
                },
            },
        }};
        const first = try guide.turn(arena, context, &edit_and_test, false);
        try testing.expect(std.mem.find(u8, first, want) == null);
        try testing.expect(guide.failed);

        const repeat_test = [_]Call{.{
            .name = "codemode",
            .args = "{\"code\":\"tests{}\"}",
            .nested = &.{
                .{
                    .name = "test_run",
                    .args = "{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"src\"]}",
                },
                .{ .name = "bash", .args = "{\"command\":\"./test.sh src\"}", .failed = true },
                .{
                    .name = "test_run",
                    .args = "{\"action\":\"parse\",\"kind\":\"tests\"}",
                    .text = "{\"ok\":false,\"failed\":1}",
                },
            },
        }};
        const second = try guide.turn(arena, context, &repeat_test, false);
        try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), second);
    }
}

test "guide repeat_tests: tests{} -> edit{} -> tests{} does not trigger repeat_tests" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const context: Context = .{ .io = testing.io };
    const want = TEXT.get(.repeat_tests);

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const run_tests = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"tests{}\"}",
        .nested = &.{.{ .name = "tests", .args = "{}" }},
    }};
    const run_edit = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"edit{}\"}",
        .nested = &.{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }},
    }};
    const run_write = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"write{}\"}",
        .nested = &.{.{ .name = "write", .args = "{\"path\":\"src/b.zig\"}" }},
    }};

    const r1 = try guide.turn(arena, context, &run_tests, false);
    try testing.expect(std.mem.find(u8, r1, want) == null);
    _ = try guide.turn(arena, context, &run_edit, false);
    const r2 = try guide.turn(arena, context, &run_tests, false);
    try testing.expect(std.mem.find(u8, r2, want) == null);
    _ = try guide.turn(arena, context, &run_write, false);
    const r3 = try guide.turn(arena, context, &run_tests, false);
    try testing.expect(std.mem.find(u8, r3, want) == null);
}

test "guide repeat_tests: fires at most once per session" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const context: Context = .{ .io = testing.io };
    const want = TEXT.get(.repeat_tests);

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const run_tests = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"tests{}\"}",
        .nested = &.{.{ .name = "tests", .args = "{}" }},
    }};
    _ = try guide.turn(arena, context, &run_tests, false);
    const second = try guide.turn(arena, context, &run_tests, false);
    try testing.expectEqualStrings(try arena.print("{s}{s}", .{ PREFIX, want }), second);
    const third = try guide.turn(arena, context, &run_tests, false);
    try testing.expect(std.mem.find(u8, third, want) == null);
}
