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
const git_run = @import("../git/run.zig");
const helpers = @import("../codemode/helpers.zig");
const effort_escalate = @import("effort_escalate.zig");
const outcome_pieces = @import("../harness/outcome_pieces.zig");
const model_text = @import("../harness/model_text.zig");
const Tools = @import("tools.zig").Tools;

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
/// Edits: the last batch's last short edit pair and its file; the files its replace_all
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
/// The tree after the last batch: a change no edit explains is a change a command made.
/// Null until the first batch (`begin`) or without a working folder.
print: ?tree_print.Print = null,
git_env: ?*const std.process.Environ.Map = null,
idem_key: []u8 = &.{},
/// The last batch's structured outcome: the effort escalation reads it.
outcome: effort_escalate.Outcome = .none,
/// The outcome pieces on (`YMIR_OUTCOME`): without `guide` no text, without `composite` the
/// loose line, without `expect` neither the why clause nor the snippet that uses expect=.
pieces: outcome_pieces.Pieces = outcome_pieces.DEFAULT,
/// The tests{} and headless{} runs of the session: each run's key is new.
runner_runs: u32 = 0,
/// Experimental prompt variant `guide_single_read` turns this hint on; off by default.
single_read_enabled: bool = false,
/// The previous batch was a read-only call with one read op.
prev_single_read: bool = false,

pub const Kind = enum {
    /// A grep whose matches lie in at most 3 definitions of at most 2 files: read them by name.
    body,
    /// A bash command that sleeps 5 s or more: wait_for.
    wait,
    /// 2 or more worker status or activity calls in one batch: worker_activity{}.
    workers,
    /// A shell grep, rg, find, ls or cat under a library root: the path tool's call in the root
    /// form.
    root,
    /// A literal grep whose hits need reading and no read in the batch: one scout call with the
    /// bodies.
    search,
    /// A read-only call with one read op directly after another read-only call with one read op.
    single_read,
    /// A worker start with scout_skip while a session scout id covers its task: the clone.
    clone,
    /// A main session created a plan and started no worker: the starts of its ready steps.
    delegate,
    /// A read of a source file before the first edit whose sibling test file is not read: name it.
    tests,
    /// One change repeated in several files: edit_files (an extra line).
    edits,
    /// Main started 2+ loose lanes or a 2nd lane while one runs outside a workflow.
    route_loose,
    /// Main edited a checkout file with no open inline stage and no live child for it.
    route_inline,
    /// done{}/deliver{} refused with ResultRefusal or empty pass_schema fields.
    route_result,
    /// Parent called done{}/ended its turn while children are still live.
    route_children,
    /// A call refused with RouteRefusal or InputRefusal.
    route_refused,
    /// 2+ subagent.status{} calls in one batch or status within 30 s of start with no mail.
    route_status,
    /// A subagent start verb used scout_skip while a session scout covers its task.
    route_clone,
    /// A code/fix/integrate child ended pass with no review/eval started.
    route_review,
    /// A cleanup was refused with CleanupRefusal.not_merged_not_saved.
    route_cleanup,
};

pub const GUIDE_HINT_MAX: u8 = 2;
/// The start of a guide line in a tool result.
pub const PREFIX = "[ymir guide] ";
/// Edits: an edit's oldText and newText count up to these bytes each.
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
/// Delegate: the ready steps the snippet starts at most.
pub const STEPS_MAX = 3;
/// Tests: a longer test file is read as its outline.
pub const TEST_LINES_MAX = 400;
/// The most calls of one batch, test files remembered and replace_all files remembered.
pub const CALLS_MAX = 256;
pub const TRACKED_MAX = 256;
const TEST_BYTES_MAX = 4 * 1024 * 1024;

pub const TEXT = std.enums.EnumArray(Kind, []const u8).init(.{
    .body = "If the next step reads these definitions: one call reads them by name. A grep with " ++
        "body=true returns the definitions with its matches, in the same call; reads change " ++
        "nothing.",
    .wait = "If this command waits for a job or a file: wait_for returns as soon as the line " ++
        "appears and stops at its timeout; a fixed sleep always waits the whole time.",
    .workers = "If you check several workers: worker_activity{} without an id gives one line " ++
        "per running worker of yours, in one call. It only reads.",
    .root = "If the shell command failed or you look into this library folder again: this call " ++
        "does the same by its root path NAME:REL and needs no shell or absolute path. It only " ++
        "reads.",
    .search = "If you will read the code around them: one call returns each hit with the whole " ++
        "definition it is in, so there are no offsets to work out. It only reads. Limit: the " ++
        "result has a size budget; a long body is cut at a line, later bodies are left out, " ++
        "and the result says so.",
    .single_read = "The last 2 calls each held one read. Next, one script: every read you " ++
        "can name now, and the follow-up reads chosen in Lua from the first result " ++
        "(for _,h in ipairs(r.items) do ... end).",
    .clone = "This start passes no code evidence, so the worker begins from the brief only. %s " ++
        "(%s) is already in this session: a clone hands it to the next worker without a " ++
        "rerun. Limit: a clone is the stored result; the worker sees which files changed " ++
        "since.",
    .delegate = "If you delegate steps of this plan: one script starts the workers of the steps " ++
        "that can run now, and the turn can end after it; each report arrives as mail, so a " ++
        "status call or a wait returns nothing new. A failed start stops the script before " ++
        "the next one. Next time the plan goes in the same script: subagent.code takes the id " ++
        "plan_create returns.",
    .tests = "If you will change %s: its tests are in %s. One call reads them with your next " ++
        "reads; read alone later, they cost a round. Reads change nothing.",
    .edits = "If these edits are one change repeated in several files (a call replaced, plus " ++
        "the line it needs, such as an import): one edit_files call reads each file once, " ++
        "applies the steps in order and writes it once. Nothing is written when expect " ++
        "differs from the total. Limit: an insert is a whole line next to the statement of " ++
        "the first match of its regex (last=true: the last); a file without a match is not " ++
        "changed and is listed in missing.",
    .route_loose = "These lanes depend on each other or run together: one workflow.start{} " ++
        "holds them, checks each step's typed result and ends as one mail. Next: " ++
        "workflow.start{name=\"<goal>\", code=[=[local a=subagent.%s{task=args.a, " ++
        "accept=args.accept_a}; local r=subagent.review{of=a.run}]=], args={...}}",
    .route_inline = "You are doing a %s stage by hand: subagent.%s{inline=true, task=...} " ++
        "returns its checklist and the fields deliver{} needs; then deliver{verb=\"%s\", ...}.",
    .route_result = "The %s result needs: %s. Form: %s{status=\"pass\", summary=..., " ++
        "checks={{cmd=..., exit=0}}, result={%s}}.",
    .route_children = "Your subagents %s still run; their ends come as mail. Next: " ++
        "subagent.wait{ids={%s}}; or subagent.cancel{id=...} for one you no longer need.",
    .route_refused = "Refused (%s). The allowed call: %s",
    .route_status = "Each end arrives as mail with its typed result; a status call before that " ++
        "returns nothing new. subagent.list{} gives one row per subagent in one call; " ++
        "wait{mail=true} waits for the next end.",
    .route_clone = "This start passes no code evidence, so the worker begins from the brief " ++
        "only. %s (%s) is already in this session: a clone hands it to the next worker " ++
        "without a rerun. Limit: a clone is the stored result; the worker sees which files " ++
        "changed since.",
    .route_review = "%s (%s) passed its checks. A merge needs a review: " ++
        "subagent.review{of=\"%s\"}; or put both in one workflow next time.",
    .route_cleanup = "%s holds commits that are not in main. Save first: " ++
        "subagent.handoff{id=\"%s\", save=true} (writes a bundle), then " ++
        "subagent.cleanup{ids={\"%s\"}}.",
});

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
};

/// What the hints read of the agent.
pub const Context = struct {
    schemas: []const types.ToolSchema = &.{},
    io: std.Io,
    /// The working folder: relative paths in the calls are under it. Empty: the process folder.
    cwd: []const u8 = "",
    /// The agent's tools: the Root hint asks them for a shell command's root form.
    tools: Tools = .none,
    /// A worker session: no Delegate hint.
    worker: bool = false,
    /// The plan of the session (0: none).
    plan: i64 = 0,
    /// The text blocks of the answer that made the batch: its "Done when:" line.
    answer: []const []const u8 = &.{},
    /// The codemode has mark{} and revert(m): the C1 and C4 composites use them.
    revert: bool = false,
    /// The batch's result texts, one per call: a failed check that stopped a kept run gets
    /// the C1 fix in its resume line here.
    results: [][]const u8 = &.{},
    /// Coordination route state for the 9 route guide kinds.
    route: route_module.RouteContext = .{},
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
        .search, .single_read, .clone, .tests => 1,
        else => GUIDE_HINT_MAX,
    };
    if (guide.fired.get(kind) >= limit) return false;
    guide.fired.set(kind, guide.fired.get(kind) + 1);
    return true;
}

fn tree(guide: *const Guide, io: std.Io, cwd: []const u8) tree_print.Tree {
    return .{ .io = io, .cwd = cwd, .git_env = guide.git_env };
}

/// Before the first batch: the tree it starts from. Later batches start from the print
/// `turn` takes after each one.
pub fn begin(guide: *Guide, io: std.Io, cwd: []const u8) error{OutOfMemory}!void {
    if (!guide.pieces.contains(.guide) or guide.print != null or cwd.len == 0) return;
    guide.print = try guide.tree(io, cwd).take(guide.gpa, .{});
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
    const state = &guide.phase;
    try state.read_done(arena, context.answer);
    var ops = try guide.ops_of(arena, context, calls);
    guide.outcome = effort_escalate.outcome_of(ops.items);
    // Off: the batch still gives its outcome to the effort escalation.
    if (!guide.pieces.contains(.guide)) return "";
    if (guide.print) |before| {
        if (try guide.shell_change(&ops, arena, context, before)) {
            state.reset_baseline();
            guide.mutated = false;
            guide.failed = false;
        }
        // The next batch's baseline, this batch's changes in it.
        guide.print = try guide.tree(context.io, context.cwd).take(guide.gpa, .{});
    }
    state.declared = declared(context);
    state.expect = guide.pieces.contains(.expect);
    state.batch_edit = false;
    for (ops.items) |op| state.batch_edit = state.batch_edit or op.kind == .mutation;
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
    const pair = try guide.lines(arena, context, ran_buffer[0..ran_count], explored);
    if (pair.hint.len > 0) return join(arena, pair.hint, pair.edits);
    const options: composite_module.Options = .{
        .io = context.io,
        .cwd = context.cwd,
        .revert = context.revert,
        .expect = state.expect,
        .near = guide.pieces.contains(.near),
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
    // The line the last result ended with is still in the context: not again.
    if (eql(line, state.last_line)) return pair.edits;
    try guide.set(&state.last_line, line);
    return join(arena, line, pair.edits);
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

/// A file change no edit explains. In git it is a change a command made: after the last
/// call that may make one. Outside git a build's outputs change the files too: before the
/// first such call, so a run that passes still verifies. Returns true when a git operation
/// moved HEAD and the verification baseline should reset.
fn shell_change(guide: *Guide, ops: *std.ArrayList(
    phase_module.Op,
), arena: Allocator, context: Context, before: tree_print.Print) error{OutOfMemory}!bool {
    var mutated = false;
    var first_shell: ?usize = null;
    var last_shell: ?usize = null;
    for (ops.items, 0..) |op, index| {
        if (op.kind == .mutation) mutated = true;
        if (!op.shell) continue;
        if (first_shell == null) first_shell = index;
        last_shell = index;
    }
    const last = last_shell orelse return false;
    switch (try guide.tree(context.io, context.cwd).diff(guide.gpa, before)) {
        .unchanged => return false,
        .head_moved => return true,
        .changed => {},
    }
    if (mutated) return false;
    const at = if (ops.items[last].gate and !ops.items[last].failed)
        last
    else if (before.git)
        last + 1
    else
        first_shell.?;
    try ops.insert(arena, at, .{ .kind = .mutation });
    return false;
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
    return .{
        .hint = if (line.len > 0) try arena.print(
            "{s}{s}",
            .{ PREFIX, line },
        ) else "",
        .edits = try guide.hint_edits(arena, context, ran, explored),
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
    for (calls) |call| try guide.track(context, call);
    const route = try route_module.evaluate(guide, arena, context, calls);
    if (route.len > 0) {
        guide.prev_single_read = false;
        return route;
    }
    if (guide.phase.batch_edit or guide.failed or explored) {
        guide.prev_single_read = false;
        return "";
    }
    const single_read = is_single_read(calls);
    const consecutive_single_read = guide.prev_single_read and single_read;
    guide.prev_single_read = single_read;

    // Workers: one status call per id.
    var ids: [CALLS_MAX][]const u8 = undefined;
    var id_count: usize = 0;
    for (calls) |call| {
        if (tool_of(call) != .worker) continue;
        const args = parse(arena, call.args) orelse continue;
        const action = action_of(args);
        const id = text_of(args, "id");
        if (!(action == .status or action == .activity) or id.len == 0) continue;
        if (contains(ids[0..id_count], id)) continue;
        ids[id_count] = id;
        id_count += 1;
    }
    if (id_count >= 2 and guide.pick(.workers)) return format_text(
        arena,
        "{s}\ntext(worker_activity{{}})",
        .{TEXT.get(.workers)},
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
                "{s}\nlocal j = tools.bash({{command=[=[<the command that starts the job>]=], " ++
                    "background=true}}, {{structured=true}}).job\nlocal r = wait_for{{job=j, " ++
                    "match=\"<the line that means done>\", seconds={d}}}\ntext(r.tail)",
                .{ TEXT.get(.wait), wait },
            );
            return format_text(
                arena,
                "{s}\nlocal r = wait_for{{path=\"<the file it waits for>\", " ++
                    "match=\"<the line that means done>\", seconds={d}}}\ntext(r.tail)",
                .{ TEXT.get(.wait), wait },
            );
        }
        const form = try context.tools.root_hint(arena, command);
        if (form.len > 0 and guide.pick(.root)) return format_text(
            arena,
            "{s}\n{s}",
            .{ TEXT.get(.root), form },
        );
    }

    // Clone: a start that skips scout evidence while the session holds a scout id whose
    // scope its task names.
    if (guide.scout_id.len > 0) for (calls) |call| {
        if (tool_of(call) != .worker) continue;
        const args = parse(arena, call.args) orelse continue;
        if (action_of(args) != .start or field(args, "scout_skip") == null) continue;
        const scope = guide.scope;
        const covers = scope.len == 0 or eql(
            scope,
            ".",
        ) or std.mem.find(u8, text_of(args, "task"), scope) != null;
        if (covers and guide.pick(.clone)) {
            var out: Writer.Allocating = .init(arena);
            fill(
                &out.writer,
                TEXT.get(.clone),
                &.{ guide.scout_id, scope },
            ) catch return error.OutOfMemory;
            out.writer.writeAll(
                "\nsubagent.code{task=[=[<goal, scope, check, report>]=], scout={{clone=",
            ) catch return error.OutOfMemory;
            quote(&out.writer, guide.scout_id) catch return error.OutOfMemory;
            out.writer.writeAll("}}}") catch return error.OutOfMemory;
            return out.written();
        }
    };

    const delegate = try guide.hint_delegate(arena, context, calls);
    if (delegate.len > 0 and guide.pick(.delegate)) return delegate;
    const search = try guide.hint_search(arena, context, calls, explored);
    if (search.len > 0 and guide.pick(.search)) return search;
    if (consecutive_single_read and guide.single_read_enabled and guide.pick(.single_read)) {
        return TEXT.get(.single_read);
    }
    const body = try hint_body(arena, calls);
    if (body.len > 0 and guide.pick(.body)) return body;
    const tests = try guide.hint_tests(arena, context, calls);
    if (tests.len > 0 and guide.pick(.tests)) return tests;
    return "";
}

// reference: src/agent_core/guide_test.odin:750-756 (classification)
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
    const old_temp = "/Users/vallahor/projects/ymir/.ymir/local/tmp/" ++
        "yw_f73ea51e514566d5/rand-ref-c/tmp.VUxsvj/callcount/";
    _ = try guide.turn(arena, context, &.{script_of(&.{.{
        .name = "edit",
        .args = "{\"path\":\"" ++ old_temp ++ "count.py\"," ++
            "\"oldText\":\"j+=2\\n                    ;\\n\",\"newText\":\"j+=2\\n\"}",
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
    });
    script.failed = true;
    const line = try guide.turn(arena, context, &.{script}, false);
    try testing.expectEqualStrings(
        "[ymir guide] If you will change adapter.odin: its tests are in " ++
            "src/agent/adapter_test.odin. One call reads them with your next reads; " ++
            "read alone later, they cost a round. Reads change nothing.\n" ++
            "text(tools.read{path=\"src/agent/adapter_test.odin\"})\n<your next reads>",
        line,
    );
}

/// State from one call: a scout result's id and scope, a test file read.
fn track(guide: *Guide, context: Context, call: Call) error{OutOfMemory}!void {
    const tool = tool_of(call) orelse return;
    if (tool == .read) {
        var scratch: [8192]u8 = undefined;
        var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
        const args = parse(fixed.allocator(), call.args) orelse return;
        const path = relative(text_of(args, "path"), context.cwd);
        if (!test_file(path)) return;
        for (guide.tests_read.items) |known| if (eql(known, path)) return;
        if (guide.tests_read.items.len >= TRACKED_MAX) return;
        const copy = try guide.gpa.dupe(u8, path);
        errdefer guide.gpa.free(copy);
        try guide.tests_read.append(guide.gpa, copy);
        return;
    }
    if (tool != .scout) return;
    guide.scouted = true;
    const at = std.mem.find(u8, call.text, "Evidence s") orelse return;
    const rest = call.text[at + "Evidence ".len ..];
    const space = std.mem.findScalar(u8, rest, ' ') orelse return;
    const scope_at = std.mem.find(u8, rest, "(scope: ") orelse return;
    if (space == 0) return;
    const scope = rest[scope_at + "(scope: ".len ..];
    const end = std.mem.findAny(u8, scope, ";)") orelse return;
    try guide.set(&guide.scout_id, rest[0..space]);
    try guide.set(&guide.scope, scope[0..end]);
}

/// Delegate: a main session's batch created a plan and started no worker: one start per
/// ready step (no needs), at most `STEPS_MAX`.
fn hint_delegate(guide: *Guide, arena: Allocator, context: Context, calls: []const Call) error{
    OutOfMemory,
}![]const u8 {
    if (context.worker) return "";
    var plan = context.plan;
    var steps: []const Value = &.{};
    var created = false;
    for (calls) |call| {
        const tool = tool_of(call) orelse continue;
        switch (tool) {
            .subagent => return "",
            .plan, .worker, .plan_create => {},
            else => continue,
        }
        const args = parse(arena, call.args) orelse continue;
        const action = action_of(args);
        if (tool == .worker and action == .start) return "";
        if (tool == .plan_create) {
            const id = field(args, "plan") orelse continue;
            if (id != .integer or id.integer <= 0) continue;
            plan = id.integer;
        }
        if (call.failed) continue;
        if (tool == .plan and action == .create and call.created_plan > 0) {
            plan = call.created_plan;
        }
        if (tool == .plan_create or (tool == .plan and action == .create)) {
            created = true;
            steps = array_of(args, "steps");
        }
    }
    if (!created or plan == 0) return "";
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll(TEXT.get(.delegate)) catch return error.OutOfMemory;
    var count: usize = 0;
    for (steps, 1..) |step, number| {
        if (array_of(step, "needs").len > 0) continue;
        if (count == STEPS_MAX) break;
        w.print(
            "\ntext(subagent.code{{task=[=[<the brief of step {d}>]=], " ++
                "plan={d}, step={d}, scout={{",
            .{ number, plan, number },
        ) catch return error.OutOfMemory;
        w.writeByte('{') catch return error.OutOfMemory;
        if (guide.scout_id.len > 0) {
            w.writeAll("clone=") catch return error.OutOfMemory;
            quote(w, guide.scout_id) catch return error.OutOfMemory;
        } else {
            w.print(
                "path=\"<the folder step {d} changes>\"",
                .{number},
            ) catch return error.OutOfMemory;
        }
        w.writeAll("}}})") catch return error.OutOfMemory;
        count += 1;
    }
    return if (count > 0) out.written() else "";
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
            .read, .scout, .lsp => return "",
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

fn write_search(w: *Writer, queries: []const SearchQuery, files: i64) Writer.Error!void {
    try w.print("Hits in {d} files, shown as lines. {s}\n", .{ files, TEXT.get(.search) });
    if (queries.len == 1) {
        try w.writeAll("text(tools.scout{path=");
        try quote(w, queries[0].path);
        try w.writeAll(",queries={{id=\"h\",op=\"occurrences\",pattern=");
        try quote(w, queries[0].pattern);
        try w.writeAll("},{id=\"b\",op=\"body\",from=\"h\"}},view=\"full\"})");
        return;
    }
    try w.writeAll("text(tools.scout{path=");
    try quote(w, common_folder(queries[0].path, queries[1].path));
    try w.writeAll(",queries={");
    for (queries, 1..) |query, number| {
        if (number > 1) try w.writeByte(',');
        try w.print("{{id=\"h{d}\",op=\"occurrences\",path=", .{number});
        try quote(w, query.path);
        try w.writeAll(",pattern=");
        try quote(w, query.pattern);
        try w.print("}},{{id=\"b{d}\",op=\"body\",from=\"h{d}\"}}", .{ number, number });
    }
    try w.writeAll("},view=\"full\"})");
}

/// Tests: before the first edit, a batch read 1 or 2 source files whose sibling test file
/// this session has not read: the test file's name and its read; more files is exploration.
fn hint_tests(guide: *Guide, arena: Allocator, context: Context, calls: []const Call) error{
    OutOfMemory,
}![]const u8 {
    if (guide.mutated) return "";
    var source: []const u8 = "";
    var test_path: []const u8 = "";
    var count: usize = 0;
    for (calls) |call| {
        if (tool_of(call) != .read) continue;
        const args = parse(arena, call.args) orelse continue;
        const path = relative(text_of(args, "path"), context.cwd);
        if (path.len == 0 or test_file(path)) continue;
        const sibling = try sibling_test(arena, context, path);
        if (sibling.len == 0) continue;
        if (contains(guide.tests_read.items, sibling)) continue;
        count += 1;
        if (test_path.len == 0) {
            source = path;
            test_path = sibling;
        }
    }
    if (count == 0 or count > 2) return "";
    const full = try under(arena, context.cwd, test_path);
    var outline: []const u8 = "";
    if (std.Io.Dir.cwd().readFileAlloc(context.io, full, arena, .limited(TEST_BYTES_MAX))) |data| {
        if (std.mem.count(u8, data, "\n") > TEST_LINES_MAX) outline = ", outline=true";
    } else |_| {}
    const base = source[if (std.mem.findScalarLast(u8, source, '/')) |slash| slash + 1 else 0..];
    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;
    fill(w, TEXT.get(.tests), &.{ base, test_path }) catch return error.OutOfMemory;
    w.writeAll("\ntext(tools.read{path=") catch return error.OutOfMemory;
    quote(w, test_path) catch return error.OutOfMemory;
    w.print("{s}}})\n<your next reads>", .{outline}) catch return error.OutOfMemory;
    return out.written();
}

/// Edits: the same oldText -> newText (each at most `PAIR_BYTES_MAX` bytes) in edits of 2
/// or more files, in this batch or with the last pair of an earlier one; or replace_all wrote
/// files and this batch or the next edits 2 or more of them. One edit_files call filled from
/// those calls, with `PREFIX` (empty: none). Failed edits do not count. Never again once a
/// script calls edit_files.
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
            if (std.mem.find(u8, code, "edit_files") != null) {
                guide.fired.set(.edits, GUIDE_HINT_MAX);
                return "";
            }
            if (find.len == 0) if (block_of(code, "replace_all")) |block| {
                find = try lua_string(arena, block, "find");
                with = try lua_string(arena, block, "with");
            };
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
                for (list) |item| try edits.append(arena, .{
                    .path = path,
                    .old = text_of(item, "oldText"),
                    .new = text_of(item, "newText"),
                });
            } else {
                try edits.append(arena, .{
                    .path = path,
                    .old = text_of(args, "oldText"),
                    .new = text_of(args, "newText"),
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
    // replace_all's files (this batch's, else the last batch's) edited again.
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
    // replace_all's pair first: the edits after it add what it could not.
    var old = rw_find;
    var new = rw_with;
    if (!by_replace) {
        old = edits.items[pair.?].old;
        new = edits.items[pair.?].new;
    }
    // The insert: the line another edit added (its newText is its oldText plus one line).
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
    try w.print("{s}{s}\n", .{ PREFIX, TEXT.get(.edits) });
    const pattern = if (grep) |g| text_of(g, "pattern") else "";
    if (pattern.len > 0) {
        const path = relative(text_of(grep.?, "path"), context.cwd);
        try w.writeAll("local r = tools.grep({pattern=");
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
        try w.writeAll("}, {structured=true})\n");
    } else {
        try w.writeAll("local r = tools.grep({pattern=");
        try quote(w, old);
        try w.writeAll(", path=\"<folder>\", literal=true}, {structured=true})\n");
    }
    try w.writeAll("text(edit_files{paths=r.paths, steps={{find=");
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
            // A script with no nested calls may still have run an unrecorded tool.
            try ops.append(arena, .{ .shell = call.nested.len == 0 and !call.failed });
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
                    } else if (gate and std.mem.find(u8, nested.args, "\"job\"") != null) {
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
                try ops.append(arena, op);
            }
            continue;
        }
        var op = try guide.operation(arena, context, call);
        if (op.failed) {
            op.loc = loc;
            op.locs = found.locs;
        }
        try ops.append(arena, op);
    }
    return ops;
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
    scout,
    lsp,
    worker,
    plan,
    codemode,
    plan_create,
    subagent,
};

/// The tool of a call; null for a tool that no hint reads.
fn tool_of(call: Call) ?Tool {
    return std.meta.stringToEnum(Tool, call.name);
}

/// A read-only batch containing one read op (direct or inside one codemode script).
fn is_single_read(calls: []const Call) bool {
    var reads: usize = 0;
    var scripts: usize = 0;
    for (calls) |call| {
        if (call.refused) continue;
        if (tool_of(call)) |tool| switch (tool) {
            .read => {
                reads += 1;
                if (reads > 1) return false;
            },
            .codemode => {
                scripts += 1;
                if (scripts > 1) return false;
            },
            else => return false,
        } else return false;
    }
    return reads == 1;
}

/// The `action` arguments that the hints read.
const Action = enum { status, activity, start, create };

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

/// Writes `text` with each `%s` replaced by the next of `args`.
pub fn fill(w: *Writer, text: []const u8, args: []const []const u8) Writer.Error!void {
    var rest = text;
    var index: usize = 0;
    while (std.mem.find(u8, rest, "%s")) |at| : (index += 1) {
        assert(index < args.len);
        try w.writeAll(rest[0..at]);
        try w.writeAll(args[index]);
        rest = rest[at + 2 ..];
    }
    try w.writeAll(rest);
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
        if (tool_of(call) == .read or tool_of(call) == .scout) return "";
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
    return format_text(arena, "{s}\n{s}", .{ TEXT.get(.body), snippet });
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
        w.writeAll("text(tools.read{path=") catch return error.OutOfMemory;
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

/// The common folder of two relative paths ("." when none); a slice of `a`.
fn common_folder(a: []const u8, b: []const u8) []const u8 {
    var end: usize = 0;
    var index: usize = 0;
    while (index <= a.len and index <= b.len) : (index += 1) {
        const a_end = index == a.len or a[index] == '/';
        const b_end = index == b.len or b[index] == '/';
        if (a_end and b_end) end = index;
        if (index == a.len or index == b.len or a[index] != b[index]) break;
    }
    return if (end == 0) "." else a[0..end];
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

// Tests

const testing = std.testing;
// reference: src/agent_core/guide_hint_test.odin:18
fn hint_batch(
    guide: *Guide,
    arena: *std.heap.ArenaAllocator,
    context: Context,
    calls: []const Call,
) ![]const u8 {
    // The parent call id and ordinals have already been resolved in Call.nested.
    const line = try turn_batch(guide, arena, context, &.{script_of(calls)});
    return if (std.mem.startsWith(u8, line, PREFIX)) line[PREFIX.len..] else line;
}

const HINT_CONTEXT: Context = .{ .io = testing.io, .cwd = "/w" };

fn expect_no_hint_prefix(prefix: []const u8, line: []const u8) !void {
    if (std.mem.startsWith(u8, line, prefix)) {
        std.debug.print("unexpected prefix {s}:\n{s}\n", .{ prefix, line });
        return error.TestUnexpectedResult;
    }
}

fn expect_hint_fragment(fragment: []const u8, line: []const u8) !void {
    if (std.mem.find(u8, line, fragment) == null) {
        std.debug.print("expected fragment:\n{s}\nactual:\n{s}\n", .{ fragment, line });
        return error.TestUnexpectedResult;
    }
}

// reference: src/agent_core/guide_hint_test.odin:44
test "guide hint reference wait" {
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const wait = "If this command waits for a job or a file: " ++
        "wait_for returns as soon as the line " ++
        "appears and stops at its timeout; a fixed sleep always waits the whole time.";
    const file = try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"sleep 30; tail -5 run.log\"}",
    }});
    const prefix = wait ++ "\nlocal r = wait_for{path=\"<the file it waits for>\", " ++
        "match=\"<the line that means done>\", seconds=120}";
    try testing.expectEqualStrings(prefix, file[0..@min(prefix.len, file.len)]);
    const job = try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"nohup ./run.sh > log 2>&1 & sleep 300\"}",
    }});
    try expect_hint_fragment("background=true", job);
    try expect_hint_fragment(
        "wait_for{job=j, match=\"<the line that means done>\", seconds=300}",
        job,
    );
    try expect_no_hint_prefix(wait, try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"sleep 60\"}",
    }}));
    try expect_no_hint_prefix(wait, try hint_batch(&b, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"sleep 2 && ls\"}",
    }}));
    try expect_no_hint_prefix(wait, try hint_batch(&b, &arena, HINT_CONTEXT, &.{.{
        .name = "bash",
        .args = "{\"command\":\"time_sleep 30\"}",
    }}));
    try expect_no_hint_prefix(wait, try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        .{ .name = "edit", .args = "{\"path\":\"/w/a.txt\"}" },
        .{ .name = "bash", .args = "{\"command\":\"sleep 30\"}" },
    }));
}

// reference: src/agent_core/guide_hint_test.odin:61
test "guide hint reference workers" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const status: Call = .{ .name = "worker", .args = "{\"action\":\"status\",\"id\":\"yw_1\"}" };
    const prefix = "If you check several workers: worker_activity{} without an id " ++
        "gives one line " ++
        "per running worker of yours, in one call. It only reads.";
    const single = try hint_batch(&guide, &arena, HINT_CONTEXT, &.{status});
    try expect_no_hint_prefix(prefix, single);
    try expect_no_hint_prefix(prefix, try hint_batch(&guide, &arena, HINT_CONTEXT, &.{
        status, status,
    }));
    try expect_no_hint_prefix(prefix, try hint_batch(&guide, &arena, HINT_CONTEXT, &.{
        .{ .name = "worker", .args = "{\"action\":\"start\",\"id\":\"yw_1\"}" },
        .{ .name = "worker", .args = "{\"action\":\"start\",\"id\":\"yw_2\"}" },
    }));
    try testing.expectEqualStrings(prefix ++ "\ntext(worker_activity{})", try hint_batch(
        &guide,
        &arena,
        HINT_CONTEXT,
        &.{
            status, .{ .name = "worker", .args = "{\"action\":\"activity\",\"id\":\"yw_2\"}" },
        },
    ));
}

const BODY_HITS = "src/a.odin:3:x := old_name(1)  [in x 3-3]\n" ++
    "src/a.odin:9:z := old_name(2)  [in z 8-10]\nsrc/b.odin:4:y := old_name  [in y 4-5]\n";
const BODY_GREP: Call = .{
    .name = "grep",
    .args = "{\"pattern\":\"old_name\",\"path\":\"src\"}",
    .text = BODY_HITS,
};

// reference: src/agent_core/guide_hint_test.odin:111
test "guide hint reference body" {
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const prefix = "If the next step reads these definitions: " ++
        "one call reads them by name. A grep with " ++
        "body=true returns the definitions with its matches, in the same call; reads change " ++
        "nothing.";
    const two = "\ntext(tools.read{path=\"src/a.odin\", symbols={\"x\", \"z\"}})";
    const multi = try hint_batch(&a, &arena, HINT_CONTEXT, &.{BODY_GREP});
    try testing.expectEqualStrings(
        prefix ++ two ++ "\ntext(tools.read{path=\"src/b.odin\", symbols={\"y\"}})",
        multi,
    );
    const single = try hint_batch(&a, &arena, HINT_CONTEXT, &.{.{
        .name = "grep",
        .args = "{\"pattern\":\"n\",\"path\":\"src/a.odin\"}",
        .text = "3:x := n  [in x 3-3]\n",
    }});
    try testing.expectEqualStrings(
        prefix ++ "\ntext(tools.read{path=\"src/a.odin\", symbols={\"x\"}})",
        single,
    );
    const table: Call = .{
        .name = BODY_GREP.name,
        .args = BODY_GREP.args,
        .text = "summary: 2 occurrences of old_name in 1 file\nshown: all\n" ++
            "\"src/a.odin\"[2]{line,role,enclosing,text:raw}:\n" ++
            "  3,ref,x,x := old_name(1)\n  9,ref,z,z := old_name(2)\n",
    };
    const tabular = try hint_batch(&c, &arena, HINT_CONTEXT, &.{table});
    try testing.expectEqualStrings(prefix ++ two, tabular);
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    _ = try hint_batch(&b, &arena, HINT_CONTEXT, &.{.{ .name = "read" }});
    // reference: src/agent_core/guide_hint_test.odin:124
    const no = [_]Call{
        .{
            .name = "grep",
            .args = "{\"pattern\":\"old_name\",\"path\":\"src\",\"body\":true}",
            .text = BODY_HITS,
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"old_name\",\"path\":\"src\",\"expand\":\"definition\"}",
            .text = BODY_HITS,
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"n\",\"path\":\"src\"}",
            .text = BODY_HITS ++ "src/c.odin:1:n  [in w 1-1]\n",
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"n\",\"path\":\"src\"}",
            .text = "src/a.odin:3:n\n",
        },
    };
    for (no) |call| {
        const line = try hint_batch(&b, &arena, HINT_CONTEXT, &.{call});
        try expect_no_hint_prefix(prefix, line);
    }
    try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        BODY_GREP, .{ .name = "read", .args = "{\"path\":\"src/a.odin\"}" },
    }));
}

// reference: src/agent_core/guide_hint_test.odin:134
const GUIDE_SEARCH_HITS = "summary: 5 occurrences of retry in 3 files\nshown: all\n" ++
    "\"src/a.odin\"[2]{line,role,enclosing,text:raw}:\n  3,ref,x,retry()\n  9,ref,z,retry()\n" ++
    "\"src/b.odin\"[2]:\n  4,ref,y,retry()\n  7,ref,w,retry()\n" ++
    "\"src/c.odin\"[1]:\n  2,ref,v,retry()\n";

// reference: src/agent_core/guide_hint_test.odin:140
test "guide hint reference search" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    var two: Guide = .init(testing.allocator);
    defer two.deinit();
    const grep: Call = .{
        .name = "grep",
        .args = "{\"pattern\":\"retry\",\"path\":\"src\"}",
        .text = GUIDE_SEARCH_HITS,
    };
    const prefix = "Hits in";
    const intro = ", shown as lines. If you will read the code around them: " ++
        "one call returns each hit with the whole " ++
        "definition it is in, so there are no offsets to work out. It only reads. Limit: the " ++
        "result has a size budget; a long body is cut at a line, later bodies are left out, " ++
        "and the result says so.";
    try testing.expectEqualStrings("Hits in 3 files" ++ intro ++
        "\ntext(tools.scout{path=\"src\",queries={{id=\"h\",op=\"occurrences\"," ++
        "pattern=\"retry\"}," ++
        "{id=\"b\",op=\"body\",from=\"h\"}},view=\"full\"})", try hint_batch(
        &a,
        &arena,
        HINT_CONTEXT,
        &.{grep},
    ));
    try expect_no_hint_prefix(prefix, try hint_batch(&a, &arena, HINT_CONTEXT, &.{grep}));
    try testing.expectEqualStrings(
        "Hits in 4 files" ++ intro ++
            "\ntext(tools.scout{path=\"src\",queries={{id=\"h1\",op=\"occurrences\"," ++
            "path=\"src\",pattern=\"retry\"},{id=\"b1\",op=\"body\",from=\"h1\"}," ++
            "{id=\"h2\",op=\"occurrences\",path=\"src/net\",pattern=\"send_all\"}," ++
            "{id=\"b2\",op=\"body\",from=\"h2\"}},view=\"full\"})",
        try hint_batch(&two, &arena, HINT_CONTEXT, &.{ grep, .{
            .name = "grep",
            .args = "{\"pattern\":\"send_all\",\"path\":\"src/net\"}",
            .text = "summary: 3 occurrences of send_all in 1 file\n",
        } }),
    );
    // reference: src/agent_core/guide_hint_test.odin:150
    const no = [_]Call{
        .{
            .name = "grep",
            .args = "{\"pattern\":\"retry|again\",\"path\":\"src\"}",
            .text = GUIDE_SEARCH_HITS,
        },
        .{
            .name = grep.name,
            .args = grep.args,
            .text = "summary: 2 occurrences of retry in 1 file\n",
        },
        .{
            .name = grep.name,
            .args = grep.args,
            .text = "summary: 41 occurrences of retry in 9 files\n",
        },
        .{
            .name = "grep",
            .args = "{\"pattern\":\"retry\",\"path\":\"src\",\"expand\":\"definition\"}",
            .text = GUIDE_SEARCH_HITS,
        },
    };
    for (no) |call| {
        var b: Guide = .init(testing.allocator);
        defer b.deinit();
        try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, HINT_CONTEXT, &.{call}));
    }
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        grep, .{ .name = "read", .args = "{\"path\":\"src/a.odin\"}" },
    }));
    var scouted: Guide = .init(testing.allocator);
    defer scouted.deinit();
    _ = try hint_batch(&scouted, &arena, HINT_CONTEXT, &.{.{
        .name = "scout",
        .text = "Evidence s1-ab (scope: src; files as of now).",
    }});
    try expect_no_hint_prefix(prefix, try hint_batch(&scouted, &arena, HINT_CONTEXT, &.{grep}));
    var explored: Guide = .init(testing.allocator);
    defer explored.deinit();
    const none = try explored.hint(arena.allocator(), HINT_CONTEXT, &.{grep}, true);
    try testing.expectEqualStrings("", none);
}

// reference: src/agent_core/guide_hint_test.odin:219
test "guide hint reference edits" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const hint_text = "If these edits are one change repeated in several files " ++
        "(a call replaced, plus " ++
        "the line it needs, such as an import): one edit_files call reads each file once, " ++
        "applies the steps in order and writes it once. Nothing is written when expect " ++
        "differs from the total. Limit: an insert is a whole line next to the statement of " ++
        "the first match of its regex (last=true: the last); a file without a match is not " ++
        "changed and is listed in missing.";
    const one: Call = .{
        .name = "edit",
        .args = "{\"path\":\"/w/src/a.c\",\"oldText\":\"old(\",\"newText\":\"new(\"}",
    };
    const two: Call = .{ .name = "edit", .args = "{\"path\":\"/w/src/a.c\"," ++
        "\"oldText\":\"#include <a.h>\",\"newText\":\"#include <a.h>\\n#include <b.h>\"}" };
    const other: Call = .{
        .name = "edit",
        .args = "{\"path\":\"/w/src/b.c\",\"oldText\":\"old(\",\"newText\":\"new(\"}",
    };
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &.{one}), hint_text));
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &.{ one, two }), hint_text));
    const line = try hint_batch(&a, &arena, HINT_CONTEXT, &.{ one, two, other });
    try expect_hint_fragment(hint_text, line);
    try expect_hint_fragment(
        "local r = tools.grep({pattern=\"old(\", path=\"<folder>\", literal=true}, " ++
            "{structured=true})",
        line,
    );
    try expect_hint_fragment(
        "text(edit_files{paths=r.paths, steps={{find=\"old(\", with=\"new(\"}, " ++
            "{insert=\"#include <b.h>\", after=\"<a regex of the line it follows>\", last=true}}})",
        line,
    );
    try testing.expect(!has(line, "dry=true"));
    try testing.expect(!has(line, "unless"));
    const pair = [_]Call{ one, other };
    const second = try hint_batch(&a, &arena, HINT_CONTEXT, &pair);
    try expect_hint_fragment("{insert=\"<the line to add>\"", second);
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &pair), hint_text));
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    try testing.expect(!has(try hint_batch(&b, &arena, HINT_CONTEXT, &.{one}), hint_text));
    const copied = try hint_batch(&b, &arena, HINT_CONTEXT, &.{
        .{ .name = "grep", .args = "{\"pattern\":\"old(\",\"path\":\"/w/src\",\"literal\":true," ++
            "\"glob\":\"*.c\",\"ignoreCase\":true}" },
        other,
    });
    try expect_hint_fragment(hint_text, copied);
    try expect_hint_fragment(
        "local r = tools.grep({pattern=\"old(\", path=\"src\", literal=true, " ++
            "glob=\"*.c\", ignoreCase=true}, {structured=true})",
        copied,
    );
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    var failed = one;
    failed.failed = true;
    _ = try hint_batch(&c, &arena, HINT_CONTEXT, &.{failed});
    try testing.expect(!has(try hint_batch(&c, &arena, HINT_CONTEXT, &.{other}), hint_text));
    var d: Guide = .init(testing.allocator);
    defer d.deinit();
    try testing.expectEqualStrings(
        "",
        try d.hint_edits(arena.allocator(), HINT_CONTEXT, &pair, true),
    );
    d.phase.phase = .failed;
    d.failed = true;
    try testing.expectEqualStrings(
        "",
        try d.hint_edits(arena.allocator(), HINT_CONTEXT, &pair, false),
    );
    try testing.expectEqual(0, d.fired.get(.edits));
    var e: Guide = .init(testing.allocator);
    defer e.deinit();
    var replace = script_of(&.{
        .{ .name = "write", .args = "{\"path\":\"/w/src/a.c\"}" },
        .{ .name = "write", .args = "{\"path\":\"/w/src/b.c\"}" },
    });
    replace.args = "{\"code\":\"replace_all{find=\\\"old(\\\",with=\\\"new(\\\"," ++
        "glob=\\\"src/*.c\\\"}\"}";
    try testing.expect(!has(try turn_batch(&e, &arena, HINT_CONTEXT, &.{replace}), hint_text));
    const again = try hint_batch(&e, &arena, HINT_CONTEXT, &.{ two, .{
        .name = "edit",
        .args = "{\"path\":\"/w/src/b.c\",\"oldText\":\"#include <a.h>\"," ++
            "\"newText\":\"#include <a.h>\\n#include <b.h>\"}",
    } });
    try expect_hint_fragment("{find=\"old(\", with=\"new(\"}, {insert=\"#include <b.h>\"", again);
    var f: Guide = .init(testing.allocator);
    defer f.deinit();
    var bulk = script_of(&.{});
    bulk.args = "{\"code\":\"edit_files{paths={'a'},steps={{insert='x'}}}\"}";
    _ = try turn_batch(&f, &arena, HINT_CONTEXT, &.{bulk});
    try testing.expect(!has(try hint_batch(&f, &arena, HINT_CONTEXT, &pair), hint_text));
}

fn guide_hint_read(arena: Allocator, path: []const u8) !Call {
    return .{ .name = "read", .args = try arena.print("{{\"path\":\"{s}\"}}", .{path}) };
}

// reference: src/agent_core/guide_hint_test.odin:273
test "guide hint reference tests" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(cwd);
    try tmp.dir.createDir(testing.io, "src", .default_dir);
    for ([_][]const u8{ "a", "b", "c" }) |stem| {
        var name: [32]u8 = undefined;
        const source = try std.mem.print(&name, "src/{s}.odin", .{stem});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = source, .data = "package a\n" });
        const sibling = try std.mem.print(&name, "src/{s}_test.odin", .{stem});
        try tmp.dir.writeFile(testing.io, .{ .sub_path = sibling, .data = "package a\n" });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/n.odin", .data = "package a\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/big.py", .data = "x = 1\n" });
    const py_line = "x = 1\n";
    var big: [401 * py_line.len]u8 = undefined;
    for (0..401) |i| @memcpy(big[i * py_line.len ..][0..py_line.len], py_line);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/test_big.py", .data = &big });
    const context: Context = .{ .io = testing.io, .cwd = cwd };
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var input: std.heap.ArenaAllocator = .init(testing.allocator);
    defer input.deinit();
    const args = input.allocator();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const full_path = try args.print("{s}/src/a.odin", .{cwd});
    const read_a = try guide_hint_read(args, "src/a.odin");
    const read_b = try guide_hint_read(args, "src/b.odin");
    const read_test = try guide_hint_read(args, "src/a_test.odin");
    const prefix = "If you will change";
    const first = try hint_batch(&a, &arena, context, &.{try guide_hint_read(args, full_path)});
    try testing.expectEqualStrings(
        "If you will change a.odin: its tests are in src/a_test.odin. " ++
            "One call reads them with your next reads; read alone later, they cost a round. " ++
            "Reads change nothing.\ntext(tools.read{path=\"src/a_test.odin\"})\n<your next reads>",
        first,
    );
    try expect_no_hint_prefix(prefix, try hint_batch(&a, &arena, context, &.{read_b}));
    var py: Guide = .init(testing.allocator);
    defer py.deinit();
    const outline = "\ntext(tools.read{path=\"src/test_big.py\", outline=true})\n<your next reads>";
    const py_result = try hint_batch(&py, &arena, context, &.{
        try guide_hint_read(args, "src/big.py"),
    });
    try testing.expectEqualStrings(outline, py_result[py_result.len -| outline.len..]);
    const no = [_][]const Call{
        &.{ read_a, read_test },
        &.{try guide_hint_read(args, "src/n.odin")},
        &.{ read_a, read_b, try guide_hint_read(args, "src/c.odin") },
    };
    for (no) |calls| {
        var n: Guide = .init(testing.allocator);
        defer n.deinit();
        try expect_no_hint_prefix(prefix, try hint_batch(&n, &arena, context, calls));
    }
    var e: Guide = .init(testing.allocator);
    defer e.deinit();
    _ = try hint_batch(&e, &arena, context, &.{.{
        .name = "edit",
        .args = "{\"path\":\"src/n.odin\",\"oldText\":\"a\",\"newText\":\"b\"}",
    }});
    try expect_no_hint_prefix(prefix, try hint_batch(&e, &arena, context, &.{read_a}));
    var r: Guide = .init(testing.allocator);
    defer r.deinit();
    _ = try hint_batch(&r, &arena, context, &.{read_test});
    try expect_no_hint_prefix(prefix, try hint_batch(&r, &arena, context, &.{read_a}));
}

/// One batch's guide text, with a fresh arena per batch.
fn run_batch(
    guide: *Guide,
    arena_state: *std.heap.ArenaAllocator,
    context: Context,
    calls: []const Call,
) ![]const u8 {
    _ = arena_state.reset(.retain_capacity);
    return guide.hints(arena_state.allocator(), context, calls, false);
}

test "guide: a plan create result gives the plan id to the delegation hint" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const calls = [_]Call{.{
        .name = "plan",
        .args = "{\"action\":\"create\",\"steps\":[{\"title\":\"s\"}]}",
        .created_plan = 1,
    }};
    try testing.expectEqualStrings(
        PREFIX ++ (comptime TEXT.get(.delegate)) ++
            "\ntext(subagent.code{task=[=[<the brief of step 1>]=], plan=1, " ++
            "step=1, scout={{path=\"<the folder step 1 changes>\"}}})",
        try run_batch(&guide, &arena, context, &calls),
    );
}

test "guide: Workers fires for 2 status calls, at most GUIDE_HINT_MAX times a session" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const one = [_]Call{.{ .name = "worker", .args = "{\"action\":\"status\",\"id\":\"w1\"}" }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &one));
    const two = [_]Call{
        one[0],
        .{ .name = "worker", .args = "{\"action\":\"activity\",\"id\":\"w2\"}" },
    };
    const text = try run_batch(&guide, &arena, context, &two);
    try testing.expect(std.mem.startsWith(u8, text, PREFIX ++ "If you check several workers"));
    try testing.expect(std.mem.endsWith(u8, text, "text(worker_activity{})"));
    try testing.expect((try run_batch(&guide, &arena, context, &two)).len > 0);
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &two));
    try testing.expectEqual(@as(u8, GUIDE_HINT_MAX), guide.fired.get(.workers));
}

test "guide: Wait names wait_for with a job for a background command, a file otherwise" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const short = [_]Call{.{ .name = "bash", .args = "{\"command\":\"sleep 2\"}" }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &short));
    const job = [_]Call{.{ .name = "bash", .args = "{\"command\":\"make & sleep 30\"}" }};
    const job_text = try run_batch(&guide, &arena, context, &job);
    try testing.expect(std.mem.find(u8, job_text, "background=true") != null);
    try testing.expect(std.mem.find(u8, job_text, "seconds=120") != null);
    const file = [_]Call{.{ .name = "bash", .args = "{\"command\":\"sleep 300; cat out.log\"}" }};
    const file_text = try run_batch(&guide, &arena, context, &file);
    try testing.expect(std.mem.find(u8, file_text, "wait_for{path=") != null);
    try testing.expect(std.mem.find(u8, file_text, "seconds=300") != null);
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &file));
}

const ROOT_FORMS = std.StaticStringMap([]const u8).initComptime(.{
    .{
        "grep -rn retry_after /deps/pkg",
        "text(tools.grep{pattern=[=[retry_after]=], path=\"deps:pkg\"})",
    },
    .{ "ls /deps", "text(tools.ls{path=\"deps:\"})" },
    .{ "cat /deps/pkg/a.x", "text(tools.read{path=\"deps:pkg/a.x\"})" },
});

fn test_root_hint(_: *anyopaque, _: Allocator, command: []const u8) error{OutOfMemory}![]const u8 {
    return ROOT_FORMS.get(command) orelse "";
}

fn script_of(nested: []const Call) Call {
    return .{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = nested };
}

/// One batch's whole guide text (`turn`: a script's nested calls count), fresh arena.
fn turn_batch(
    guide: *Guide,
    arena_state: *std.heap.ArenaAllocator,
    context: Context,
    calls: []const Call,
) ![]const u8 {
    _ = arena_state.reset(.retain_capacity);
    return guide.turn(arena_state.allocator(), context, calls, false);
}

test "guide: Root gives the path tool's call by root name, at most GUIDE_HINT_MAX times" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var vtable = Tools.none.vtable.*;
    vtable.root_hint = test_root_hint;
    const tools: Tools = .{ .context = Tools.none.context, .vtable = &vtable };
    const context: Context = .{ .io = testing.io, .cwd = "/w", .tools = tools };
    const root = PREFIX ++ comptime TEXT.get(.root);
    const project = [_]Call{.{ .name = "bash", .args = "{\"command\":\"grep -rn x src\"}" }};
    const in_project = try turn_batch(&guide, &arena, context, &.{script_of(&project)});
    try testing.expect(!std.mem.startsWith(u8, in_project, root));
    const grep = [_]Call{
        .{ .name = "bash", .args = "{\"command\":\"grep -rn retry_after /deps/pkg\"}" },
    };
    try testing.expectEqualStrings(
        root ++ "\ntext(tools.grep{pattern=[=[retry_after]=], path=\"deps:pkg\"})",
        try turn_batch(&guide, &arena, context, &.{script_of(&grep)}),
    );
    const top = [_]Call{.{ .name = "bash", .args = "{\"command\":\"ls /deps\"}" }};
    try testing.expectEqualStrings(
        root ++ "\ntext(tools.ls{path=\"deps:\"})",
        try turn_batch(&guide, &arena, context, &top),
    );
    const cat = [_]Call{.{ .name = "bash", .args = "{\"command\":\"cat /deps/pkg/a.x\"}" }};
    const third = try turn_batch(&guide, &arena, context, &.{script_of(&cat)});
    try testing.expect(!std.mem.startsWith(u8, third, root));
    try testing.expectEqual(GUIDE_HINT_MAX, guide.fired.get(.root));

    // A batch with an edit gets no Root hint.
    var other: Guide = .init(testing.allocator);
    defer other.deinit();
    const edit = [_]Call{ .{ .name = "edit", .args = "{\"path\":\"src/a.x\"}" }, cat[0] };
    const edited = try turn_batch(&other, &arena, context, &.{script_of(&edit)});
    try testing.expect(std.mem.find(u8, edited, comptime TEXT.get(.root)) == null);
}

test "guide: Search fires once for a literal grep with hits to read and no read" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io, .cwd = "/p" };
    const regex = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"a.*b\",\"path\":\"src\"}",
        .text = "summary: 5 occurrences of a.*b in 3 files",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &regex));
    const grep = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"retry\",\"path\":\"/p/src\"}",
        .text = "summary: 5 occurrences of retry in 3 files",
    }};
    const text = try run_batch(&guide, &arena, context, &grep);
    try testing.expectEqualStrings(PREFIX ++ "Hits in 3 files, shown as lines. " ++
        comptime TEXT.get(.search) ++
            "\ntext(tools.scout{path=\"src\",queries={{id=\"h\",op=\"occurrences\"," ++
            "pattern=\"retry\"" ++
            "},{id=\"b\",op=\"body\",from=\"h\"}},view=\"full\"})", text);
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &grep));
    try testing.expectEqual(@as(u8, 1), guide.fired.get(.search));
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
    try testing.expect(std.mem.endsWith(u8, two, "from=\"h2\"}},view=\"full\"})"));
    for ([_][]const u8{ "read", "scout", "lsp" }) |name| {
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
    try guide.track(ctx, .{ .name = "scout" });
    try testing.expectEqualStrings("", try guide.hint_search(a, ctx, &.{grep}, false));
}

test "guide: a nested structured grep leaves the phase line in place" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const grep: Call = .{
        .name = "grep",
        .args = "{\"pattern\":\"func\",\"path\":\"src\"}",
        .text = "summary: 3 occurrences of func in 2 files\n",
        .structured = true,
    };
    const script: Call = .{ .name = "codemode", .args = "{}", .nested = &.{grep} };
    const line = try guide.turn(arena.allocator(), .{ .io = testing.io }, &.{script}, false);
    try testing.expectEqualStrings(PREFIX ++ "No change yet. Next: the remaining reads in one " ++
        "call. Edit when you can name the place, the existing code it reuses and the done " ++
        "check; for a question, answer from what you read.", line);
    try testing.expectEqual(0, guide.fired.get(.search));
}

test "guide: Body reads 1 to 3 enclosing definitions by name; more gives none" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    // A search already ran, so the Search hint is out of the way.
    guide.scouted = true;
    const two = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"send\"}",
        .text = "src/a.zig:10: send()  [in run 5-20]\nsrc/a.zig:30: send()  [in stop 25-40]",
    }};
    var structured = two;
    structured[0].structured = true;
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &structured));
    try testing.expectEqualStrings(
        PREFIX ++ comptime TEXT.get(
            .body,
        ) ++ "\ntext(tools.read{path=\"src/a.zig\", symbols={\"run\", \"stop\"}})",
        try run_batch(&guide, &arena, context, &two),
    );
    const four = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"send\"}",
        .text = "a.zig:1: x  [in a 1-2]\na.zig:3: x  [in b 3-4]\na.zig:5: x  [in c " ++
            "5-6]\na.zig:7: x  [in d 7-8]",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &four));
    const then_read = [_]Call{ two[0], .{ .name = "read", .args = "{\"path\":\"src/a.zig\"}" } };
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &then_read));
    const already_bodies = [_]Call{.{
        .name = "grep",
        .args = "{\"pattern\":\"send\"}",
        .text = "run · src/a.zig:5-20 · 16 lines\n" ++
            "     5\tfn run() void {\n" ++
            "    10\t    // src/a.zig:10: send()  [in run 5-20]\n" ++
            "    20\t}\n",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &already_bodies));
}

// reference: src/agent_core/guide_hint_test.odin:171
test "guide hint reference clone" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const scout: Call = .{
        .name = "scout",
        .args = "{\"path\":\"src\"}",
        .text = "Evidence s1-ab (scope: src; files as of now). Rows are verbatim.",
    };
    const skip: Call = .{ .name = "worker", .args = "{\"action\":\"start\"," ++
        "\"task\":\"Fix src/a.odin\",\"scout_skip\":\"known target\"}" };
    _ = try hint_batch(&a, &arena, HINT_CONTEXT, &.{scout});
    const expected = "This start passes no code evidence, so the worker begins from the brief " ++
        "only. s1-ab (src) is already in this session: a clone hands it to the next worker " ++
        "without a rerun. Limit: a clone is the stored result; the worker sees which files " ++
        "changed since.\nsubagent.code{task=[=[<goal, scope, check, report>]=], " ++
        "scout={{clone=\"s1-ab\"}}}";
    try testing.expectEqualStrings(expected, try hint_batch(&a, &arena, HINT_CONTEXT, &.{skip}));
    try testing.expect(!has(try hint_batch(&a, &arena, HINT_CONTEXT, &.{skip}), "clone="));
    var b: Guide = .init(testing.allocator);
    defer b.deinit();
    try testing.expect(!has(try hint_batch(&b, &arena, HINT_CONTEXT, &.{skip}), "clone="));
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    _ = try hint_batch(&c, &arena, HINT_CONTEXT, &.{.{
        .name = "scout",
        .text = "Evidence s2-cd (scope: lib; files as of now).",
    }});
    try testing.expect(!has(try hint_batch(&c, &arena, HINT_CONTEXT, &.{skip}), "clone="));
    var d: Guide = .init(testing.allocator);
    defer d.deinit();
    _ = try hint_batch(&d, &arena, HINT_CONTEXT, &.{scout});
    const start: Call = .{ .name = "worker", .args = "{\"action\":\"start\"," ++
        "\"task\":\"Fix src/a.odin\",\"scout\":[{\"clone\":\"s1-ab\"}]}" };
    const known = try hint_batch(&d, &arena, HINT_CONTEXT, &.{start});
    try testing.expect(!has(known, "clone=\"s1-ab\"}}}"));
}

// reference: src/agent_core/guide_hint_test.odin:192
test "guide hint reference delegate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var a: Guide = .init(testing.allocator);
    defer a.deinit();
    const create: Call = .{ .name = "plan", .args = "{\"action\":\"create\",\"title\":\"x\"," ++
        "\"steps\":[{\"title\":\"a\"},{\"title\":\"b\",\"needs\":[1]},{\"title\":\"c\"}]}" };
    var context = HINT_CONTEXT;
    context.plan = 912;
    const prefix = "If you delegate steps of this plan: " ++
        "one script starts the workers of the steps " ++
        "that can run now, and the turn can end after it; each report arrives as mail, so a " ++
        "status call or a wait returns nothing new. A failed start stops the script before " ++
        "the next one. Next time the plan goes in the same script: subagent.code takes the id " ++
        "plan_create returns.";
    try testing.expectEqualStrings(
        prefix ++
            "\ntext(subagent.code{task=[=[<the brief of step 1>]=], plan=912, step=1, " ++
            "scout={{path=\"<the folder step 1 changes>\"}}})" ++
            "\ntext(subagent.code{task=[=[<the brief of step 3>]=], plan=912, step=3, " ++
            "scout={{path=\"<the folder step 3 changes>\"}}})",
        try hint_batch(&a, &arena, context, &.{create}),
    );
    var c: Guide = .init(testing.allocator);
    defer c.deinit();
    var clone_context = HINT_CONTEXT;
    clone_context.plan = 7;
    _ = try hint_batch(&c, &arena, clone_context, &.{.{
        .name = "scout",
        .args = "{\"path\":\"src\"}",
        .text = "Evidence s1-ab (scope: src; files as of now).",
    }});
    const cloned = try hint_batch(&c, &arena, clone_context, &.{.{
        .name = "plan",
        .args = "{\"action\":\"create\",\"title\":\"x\",\"steps\":[\"a\"]}",
    }});
    try expect_hint_fragment("plan=7, step=1, scout={{clone=\"s1-ab\"}}})", cloned);
    const no = [_]struct { plan: i64, worker: bool, calls: []const Call }{
        .{
            .plan = 912,
            .worker = false,
            .calls = &.{ create, .{
                .name = "worker",
                .args = "{\"action\":\"start\",\"task\":\"t\",\"plan\":912,\"step\":1}",
            } },
        },
        .{ .plan = 912, .worker = true, .calls = &.{create} },
        .{ .plan = 0, .worker = false, .calls = &.{create} },
        .{
            .plan = 912,
            .worker = false,
            .calls = &.{.{
                .name = "plan",
                .args = "{\"action\":\"create\",\"title\":\"x\"," ++
                    "\"steps\":[{\"title\":\"a\",\"needs\":[2]}]}",
            }},
        },
    };
    for (no) |case| {
        var b: Guide = .init(testing.allocator);
        defer b.deinit();
        context.plan = case.plan;
        context.worker = case.worker;
        try expect_no_hint_prefix(prefix, try hint_batch(&b, &arena, context, case.calls));
    }
}
test "guide: Delegate starts the ready steps of a new plan; never in a worker" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const create = [_]Call{.{ .name = "plan", .args = "{\"action\":\"create\",\"steps\":[{\"titl" ++
        "e\":\"a\"},{\"title\":\"b\",\"needs\":[1]},{\"title\":\"c\"}]}" }};
    try testing.expectEqualStrings(
        "",
        try run_batch(&guide, &arena, .{ .io = testing.io, .plan = 7, .worker = true }, &create),
    );
    const text = try run_batch(&guide, &arena, .{ .io = testing.io, .plan = 7 }, &create);
    try testing.expect(std.mem.find(u8, text, "plan=7, step=1,") != null);
    try testing.expect(std.mem.find(u8, text, "step=2,") == null);
    try testing.expect(std.mem.find(u8, text, "plan=7, step=3,") != null);
    const started = [_]Call{ create[0], .{ .name = "worker", .args = "{\"action\":\"start\"}" } };
    try testing.expectEqualStrings(
        "",
        try run_batch(&guide, &arena, .{ .io = testing.io, .plan = 7 }, &started),
    );
}

test "guide: Edits fills one edit_files call for one pair in 2 files; edit_files stops it" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const first = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"a.zig\",\"oldText\":\"old_name(\",\"newText\":\"new_name(\"}",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &first));
    const second = [_]Call{.{ .name = "edit", .args = "{\"path\":\"b.zig\",\"edits\":[{\"oldText" ++
        "\":\"old_name(\",\"newText\":\"new_name(\"},{\"oldText\":\"const a = 1;\"," ++
        "\"newText\":\"const a = 1;\\nconst b = 2;\"}]}" }};
    const text = try run_batch(&guide, &arena, context, &second);
    try testing.expect(std.mem.startsWith(u8, text, PREFIX ++ comptime TEXT.get(.edits)));
    try testing.expect(std.mem.find(u8, text, "old_name(") != null);
    try testing.expect(std.mem.find(u8, text, "const b = 2;") != null);
    const script = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"edit_files{}\"}" }};
    _ = try run_batch(&guide, &arena, context, &script);
    const third = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"c.zig\",\"oldText\":\"old_name(\",\"newText\":\"new_name(\"}",
    }};
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &third));
}

test "guide: a failed phase or an explored batch gets no hint" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const two = [_]Call{
        .{ .name = "worker", .args = "{\"action\":\"status\",\"id\":\"w1\"}" },
        .{ .name = "worker", .args = "{\"action\":\"status\",\"id\":\"w2\"}" },
    };
    try testing.expectEqualStrings("", try guide.hints(arena.allocator(), context, &two, true));
    guide.failed = true;
    try testing.expectEqualStrings("", try run_batch(&guide, &arena, context, &two));
    try testing.expectEqual(@as(u8, 0), guide.fired.get(.workers));
}

test "guide: a refused call is neither a verification nor a mutation" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const refused = [_]Call{
        .{
            .name = "mcp__files__write",
            .args = "{\"path\":\"a.zig\"}",
            .text = "Blocked by the global policy rule",
            .failed = true,
            .refused = true,
        },
        .{
            .name = "edit",
            .args = "{\"path\":\"a.zig\",\"oldText\":\"a\",\"newText\":\"b\"}",
            .text = "Blocked",
            .failed = true,
            .refused = true,
        },
        .{
            .name = "bash",
            .args = "{\"command\":\"sleep 60\"}",
            .text = "Blocked",
            .failed = true,
            .refused = true,
        },
    };
    try testing.expectEqualStrings(
        PREFIX ++ comptime phase_module.TEXT.get(.explore),
        try guide.turn(arena.allocator(), context, &refused, false),
    );
    try testing.expect(!guide.mutated);
    try testing.expectEqual(@as(u8, 0), guide.fired.get(.wait));
    // The same edit, run: a mutation.
    var ran = refused[1];
    ran.refused = false;
    ran.failed = false;
    _ = try guide.turn(arena.allocator(), context, &.{ran}, false);
    try testing.expect(guide.mutated);
}

test "guide: a refused plugin call is neither a verification nor a mutation" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const refused = [_]Call{.{
        .name = "plugin__notes__write",
        .args = "{\"path\":\"a.zig\"}",
        .text = "Blocked by the global policy rule",
        .failed = true,
        .refused = true,
    }};
    _ = try guide.turn(arena.allocator(), context, &refused, false);
    try testing.expect(!guide.mutated);
}

test "guide: the phase line reads a script's nested calls and is not sent twice in a row" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io, .cwd = "/p" };
    const explore = PREFIX ++ comptime phase_module.TEXT.get(.explore);
    const read = [_]Call{.{ .name = "read", .args = "{\"path\":\"a.zig\"}" }};
    const look = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = &read }};
    try testing.expectEqualStrings(
        explore,
        try guide.turn(arena.allocator(), context, &look, false),
    );
    try testing.expectEqualStrings("", try guide.turn(arena.allocator(), context, &look, false));
    const edit = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/p/src/b.zig\",\"oldText\":\"a\",\"newText\":\"b\"}",
        },
    };
    const change = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"y\"}", .nested = &edit }};
    const changed = try guide.turn(arena.allocator(), context, &change, false);
    try testing.expect(std.mem.startsWith(u8, changed, PREFIX ++
        "Changed since the last verification: src/b.zig. Next,"));
    try testing.expect(guide.mutated);
    // A failed nested shell command after the change: the failed phase, with the script as its
    // text.
    const run = [_]Call{
        .{ .name = "bash", .args = "{\"command\":\"make\"}", .text = "exit 2", .failed = true },
    };
    const check = [_]Call{
        .{ .name = "codemode", .args = "{\"code\":\"z\"}", .failed = true, .nested = &run },
    };
    const failed = try guide.turn(arena.allocator(), context, &check, false);
    try testing.expect(std.mem.startsWith(u8, failed, PREFIX ++
        "The verification failed after the edits of src/b.zig."));
    try testing.expect(guide.failed);
}

test "guide: a hint replaces the phase line; a refused nested call is no change" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const context: Context = .{ .io = testing.io };
    const status = [_]Call{
        .{ .name = "worker", .args = "{\"action\":\"status\",\"id\":\"w1\"}" },
        .{ .name = "worker", .args = "{\"action\":\"status\",\"id\":\"w2\"}" },
    };
    const script = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = &status }};
    const text = try guide.turn(arena.allocator(), context, &script, false);
    try testing.expect(std.mem.startsWith(u8, text, PREFIX ++ "If you check several workers"));
    const refused = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"a.zig\",\"oldText\":\"a\",\"newText\":\"b\"}",
        .failed = true,
        .refused = true,
    }};
    const blocked = [_]Call{
        .{ .name = "codemode", .args = "{\"code\":\"y\"}", .failed = true, .nested = &refused },
    };
    _ = try guide.turn(arena.allocator(), context, &blocked, false);
    try testing.expect(!guide.mutated);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);
}

// A structured tests{} call does not raise: its report decides the failure (the reference's
// guide, lines 264-270), and the failed line comes after the edits.
test "guide: a test_run report with ok false fails the run before it when the run did not fail" {
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\n" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const context: Context = .{ .io = testing.io, .cwd = cwd };
    // The script's record: test_run's command action, the run, test_run's parse action.
    const nested = [_]Call{ .{
        .name = "edit",
        .args = try arena.print("{{\"path\":\"{s}/src/a.zig\"}}", .{cwd}),
    }, .{
        .name = "test_run",
        .args = "{\"action\":\"command\",\"args\":[\"src\"],\"kind\":\"tests\",\"names\":[]}",
    }, .{
        .name = "bash",
        .args = "{\"command\":\"./test.sh src > /tmp/out/tests-1.txt 2>&1\"}",
    }, .{
        .name = "test_run",
        .args = "{\"action\":\"parse\",\"args\":[\"src\"],\"kind\":\"tests\"}",
        .text = "{\"ok\":false,\"kind\":\"tests\",\"failed\":1}",
    } };
    const batch = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"x\"}", .nested = &nested }};
    const line = try guide.turn(arena, context, &batch, false);
    try testing.expectEqual(phase_module.Phase.failed, guide.phase.phase);
    try testing.expectEqualStrings("tests{packages={\"src\"}}", guide.phase.tests_call);
    try testing.expectEqualStrings(PREFIX ++ "The verification failed after the edits of " ++
        "src/a.zig. Next, one call: fix from this output, then rerun the same verification " ++
        "and the wider one only if it passes:\n<the fix>\nlocal r = steps{{\"tests\", " ++
        "\"<the project's test command>\"}}\nif not r.ok then text(r) return end\n" ++
        phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".", line);
}

test "guide: test_file knows test names and folders" {
    for ([_][]const u8{
        "a_test.zig",
        "test_a.py",
        "x/a.test.ts",
        "a.spec.js",
        "tests/a.zig",
        "src/__tests__/a.js",
    }) |path| try testing.expect(test_file(path));
    for ([_][]const u8{ "a.zig", "src/latest.zig", "contest/a.zig" }) |path|
        try testing.expect(!test_file(path));
}

fn test_git(io: std.Io, cwd: []const u8, args: []const []const u8) !void {
    var argv: [16][]const u8 = undefined;
    const head = [_][]const u8{
        "git",
        "-C",
        cwd,
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.com",
        "-c",
        "commit.gpgsign=false",
    };
    @memcpy(argv[0..head.len], &head);
    @memcpy(argv[head.len..][0..args.len], args);
    const result = try std.process.run(
        testing.allocator,
        io,
        .{ .argv = argv[0 .. head.len + args.len] },
    );
    defer testing.allocator.free(result.stdout);
    defer testing.allocator.free(result.stderr);
    if (!result.term.success()) return error.GitFailed;
}

test "guide: a file a shell command changed is a change; the same tree again is none" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);
    // The command wrote b.txt: a change after it, with no known file.
    const make = [_]Call{.{ .name = "bash", .args = "{\"command\":\"make\"}" }};
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "out" });
    const changed = try guide.turn(arena.allocator(), context, &make, false);
    try testing.expect(std.mem.startsWith(u8, changed, PREFIX ++
        "Changed since the last verification: files a command changed. Next,"));
    // The same command leaves the tree as it was: it verifies the change.
    const checked = try guide.turn(arena.allocator(), context, &make, false);
    try testing.expectEqualStrings(PREFIX ++ "A verification passed after the last edit of " ++
        "files a command changed. If it covers the request, answer; else run the one that " ++
        "does, once.", checked);
    // A commit changes no file.
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "b" });
    _ = try guide.turn(arena.allocator(), context, &make, false);
    try testing.expectEqual(phase_module.Phase.checked, guide.phase.phase);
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

test "guide: a successful final gate verifies the file it produced" {
    for ([_]bool{ true, false }) |use_git| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
        if (use_git) {
            try test_git(testing.io, cwd, &.{ "init", "-q" });
        } else {
            try tmp.dir.writeFile(testing.io, .{ .sub_path = ".git", .data = "invalid" });
        }
        var guide: Guide = .init(testing.allocator);
        defer guide.deinit();
        try guide.begin(testing.io, cwd);
        try testing.expectEqual(use_git, guide.print.?.git);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "artifact", .data = "output" });
        const line = try guide.turn(arena, .{ .io = testing.io, .cwd = cwd }, &.{.{
            .name = "codemode",
            .nested = &.{ .{ .name = "bash" }, .{ .name = "gate" } },
        }}, false);
        try testing.expectEqualStrings(PREFIX ++ "Done: a declared check that covers the " ++
            "changed files passed after the last edit of files a command changed. Next: the " ++
            "steps the request still asks for, then answer; a wider run repeats a passed " ++
            "check and costs a round trip.", line);
    }
}

test "guide: a disabled first batch makes no tree print" {
    // A print allocates before starting Git. No allocation or command is permitted here.
    var guide: Guide = .init(testing.failing_allocator);
    defer guide.deinit();
    guide.pieces = .empty;
    try guide.begin(testing.io, "unused");
    try testing.expectEqual(null, guide.print);
}

test "guide: an external save after the first script baseline appears in this result" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    try guide.begin(io, cwd);
    const script = [_]Call{.{ .name = "bash", .args = "{\"command\":\"make\"}" }};
    // The editor saves after the first script ends and before the guide publishes its result.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "out" });
    const after: Context = .{ .io = io, .cwd = cwd };
    const first = try guide.turn(arena.allocator(), after, &script, false);
    try testing.expect(std.mem.startsWith(u8, first, PREFIX ++
        "Changed since the last verification: files a command changed. Next,"));
    try testing.expectEqual(try tree_print.of(testing.allocator, io, cwd, .{}), guide.print.?);
}

test "guide: a failed check that stopped a kept run keeps the line's head; the resume line gets C1" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    _ = try guide.turn(arena.allocator(), .{ .io = io, .cwd = cwd }, &edit, false);
    const stop = "src/a.zig:2:1: error: x\nresume: run r1 kept (s2's outcome stopped it before " ++
        "s3). If a fix lets s3 run unchanged: one call resume{run=\"r1\", code=[[...]]} runs " ++
        "your code, then s3 with the kept locals; s1-s2 do not run again and their effects " ++
        "stay. Repeat s2 in the code when it checks the fix.";
    const check = [_]Call{
        .{ .name = "check", .args = "{\"paths\":[\"src\"]}", .text = stop, .failed = true },
    };
    var texts = [_][]const u8{stop};
    const line = try guide.turn(
        arena.allocator(),
        .{ .io = io, .cwd = cwd, .revert = true, .results = &texts },
        &check,
        false,
    );
    try testing.expectEqualStrings(
        PREFIX ++ "The verification failed at src/a.zig:2 after the edits of src/a.zig.",
        line,
    );
    try testing.expect(
        std.mem.find(u8, texts[0], "the failed check at s2 stopped it before s3") != null,
    );
    try testing.expect(std.mem.endsWith(u8, texts[0], "\nresume{run=\"r1\", code=[[do\nlocal m " ++
        "= mark{}\ntools.edit{path=\"src/a.zig\", oldText=[=[const b = x;]=], newText=[=[<the " ++
        "fix>]=]}\nlocal ok, rep = check{paths={\"src\"}}\nif not ok then text(rep); " ++
        "text(tools.read{path=\"src/a.zig\", offset=1, limit=11}); revert(m); return " ++
        "end\nend]]}"));
}

test "guide: without the composite piece alone the loose line keeps the why clause; the resume line stays" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const a = 1;\nconst b = x;\n" });
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena.allocator());
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    guide.pieces = outcome_pieces.DEFAULT.differenceWith(.initOne(.composite));
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    _ = try guide.turn(arena.allocator(), .{ .io = io, .cwd = cwd }, &edit, false);
    const stop = "src/a.zig:2:1: error: x\n" ++
        "resume: run r1 kept (s2's outcome stopped it before s3).";
    const check = [_]Call{.{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = stop,
        .failed = true,
    }};
    var texts = [_][]const u8{stop};
    const context: Context = .{ .io = io, .cwd = cwd, .revert = true, .results = &texts };
    const line = try guide.turn(arena.allocator(), context, &check, false);
    const head = PREFIX ++ "The verification failed at src/a.zig:2 " ++
        "after the edits of src/a.zig. Next, one call: fix";
    try testing.expectStringStartsWith(line, head);
    try testing.expectStringEndsWith(line, phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".");
    try testing.expectEqualStrings(stop, texts[0]);
}

test "guide: without the composite and expect pieces the loose line without the why clause; without guide no text" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"/p/src/a.zig\"}" }};
    const check = [_]Call{.{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = "src/a.zig:2:1: error: x",
        .failed = true,
    }};
    const context: Context = .{ .io = testing.io, .cwd = "/p", .revert = true };
    var loose: Guide = .init(testing.allocator);
    defer loose.deinit();
    loose.pieces = outcome_pieces.DEFAULT.differenceWith(.initMany(&.{ .composite, .expect }));
    _ = try loose.turn(arena.allocator(), context, &edit, false);
    const line = try loose.turn(arena.allocator(), context, &check, false);
    const head = PREFIX ++ "The verification failed after the edits of src/a.zig. " ++
        "Next, one call: fix from this output,";
    try testing.expectStringStartsWith(line, head);
    try testing.expectStringEndsWith(line, phase_module.WHY ++ ".");
    var off: Guide = .init(testing.allocator);
    defer off.deinit();
    off.pieces = .empty;
    try testing.expectEqualStrings("", try off.turn(arena.allocator(), context, &edit, false));
    try testing.expectEqualStrings("", try off.turn(arena.allocator(), context, &check, false));
    // The effort escalation still reads the batch.
    try testing.expectEqual(effort_escalate.Outcome.failed, off.outcome);
}

// Reference tests of the phase guide: the fixtures and expected strings of the reference's guide
// tests, each named by its file and line.

/// A test batch's guide line without its prefix (and without a context block before it).
fn gc_line(line_in: []const u8) []const u8 {
    var line = line_in;
    if (std.mem.startsWith(u8, line, "[ymir context]")) {
        if (std.mem.find(u8, line, "\n" ++ PREFIX)) |at| line = line[at + 1 ..];
    }
    return if (std.mem.startsWith(u8, line, PREFIX)) line[PREFIX.len..] else line;
}

/// One codemode call `{"code":"check"}` with these nested calls; its guide line without the
/// prefix.
fn gc_batch(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    nested: []const Call,
) error{OutOfMemory}![]const u8 {
    var texts = [_][]const u8{""};
    var with = context;
    with.results = &texts;
    const batch = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"check\"}", .nested = nested }};
    return gc_line(try guide.turn(arena, with, &batch, false));
}

/// The head of a guide line: the phase TEXT it starts with, or the line.
fn gc_head(line: []const u8) []const u8 {
    for (std.enums.values(phase_module.Phase)) |phase| {
        const head = phase_module.TEXT.get(phase);
        if (head.len > 0 and std.mem.startsWith(u8, line, head)) return head;
    }
    return line;
}

fn gc_fixture(tmp: *testing.TmpDir, with_checks: bool) !void {
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "src/a.odin",
        .data = "package a\n\nx := old_name(1)\n\n\n\ny := other(2)\n\nz := 3\n",
    });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/a_test.odin", .data = "package a\n" });
    if (with_checks) {
        try tmp.dir.createDirPath(testing.io, ".ymir");
        try tmp.dir.writeFile(testing.io, .{
            .sub_path = ".ymir/checks.json",
            .data = "{\"runners\":[]}",
        });
    }
}

/// A guide with these pieces; its context in `cwd` (mark{} and revert(m) with the composites).
fn gc_guide(pieces: outcome_pieces.Pieces) Guide {
    var guide: Guide = .init(testing.allocator);
    guide.pieces = pieces;
    return guide;
}

fn gc_context(cwd: []const u8, pieces: outcome_pieces.Pieces) Context {
    return .{ .io = testing.io, .cwd = cwd, .revert = outcome_pieces.revert_on(pieces) };
}

const GC_EDIT: Call = .{ .name = "edit", .args = "{\"path\":\"src/a.odin\"}" };
const GC_EDIT_TEST: Call = .{ .name = "edit", .args = "{\"path\":\"src/a_test.odin\"}" };
const GC_WHY = "\n" ++ phase_module.WHY ++ phase_module.WHY_EXPECT ++ ".";
const GC_C1 = composite_module.TEXT.get(.c1);
const GC_C4 = composite_module.TEXT.get(.c4);
const GC_C7 = composite_module.TEXT.get(.c7);
const GC_C9 = composite_module.TEXT.get(.c9);

fn gc_check(arena: Allocator, line: u32) error{OutOfMemory}!Call {
    if (line == 0) return .{ .name = "check", .args = "{\"paths\":[\"src\"]}", .text = "clean" };
    return .{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = try arena.print("src/a.odin:{d}:5: error: x", .{line}),
        .failed = true,
    };
}

fn has(text: []const u8, part: []const u8) bool {
    return std.mem.find(u8, text, part) != null;
}

// reference: src/agent_core/guide_test.odin:113
test "guide: an MCP call without annotations is a change; read-only and repeated idempotent not" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const schema = types.ToolSchema;
    const catalog = [_]schema{
        .{ .name = "mcp__s__plain", .description = "", .schema = "{}", .guide_role = .mcp_write },
        .{ .name = "mcp__s__look", .description = "", .schema = "{}", .guide_role = .mcp_read },
        .{ .name = "mcp__s__put", .description = "", .schema = "{}", .guide_role = .mcp_idempotent },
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

// reference: src/agent_core/guide_test.odin:288
test "guide: a script's nested edit counts in its batch; a declared run is done when it names ." {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = ".ymir/checks.json", .data = "{\"runners\":[]}" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initOne(.guide);
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    try testing.expect(guide.pieces.contains(.guide));
    try guide.begin(testing.io, cwd);
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"a.txt\"}" }};
    const calls = [_]Call{.{ .name = "codemode", .args = "{\"code\":\"tools.edit{}\"}", .nested = &edit }};
    const line = try guide.turn(arena, context, &calls, false);
    try testing.expectEqualStrings(
        try arena.print("{s}{s}", .{ PREFIX, try guide.phase.line(arena, "") }),
        line,
    );
    try testing.expect(guide.phase.phase == .changed);
    // tests{} is test_run's command, the bash run, test_run's parse: without a done key, a
    // declared runner's pass is done when its command names the changed file's folder (a.txt:
    // ".")
    for ([_][]const u8{ "./test.sh p", "./test.sh ." }, 0..) |cmd, k| {
        const nested = [_]Call{
            .{ .name = "test_run", .args = "{}" },
            .{ .name = "bash", .args = try arena.print("{{\"command\":\"{s}\"}}", .{cmd}) },
            .{ .name = "test_run", .args = "{}" },
        };
        const run = [_]Call{.{
            .name = "codemode",
            .args = "{\"code\":\"tests{packages={'p'}}\"}",
            .nested = &nested,
        }};
        const want = phase_module.TEXT.get(if (k == 0) .checked else .done);
        const got = try guide.turn(arena, context, &run, false);
        try testing.expectEqualStrings(want, gc_head(gc_line(got)));
    }
}

/// One codemode call with this code and these nested calls; the head of its guide line.
fn gate_batch(
    guide: *Guide,
    arena: Allocator,
    context: Context,
    code: []const u8,
    nested: []const Call,
) error{OutOfMemory}![]const u8 {
    const args = try arena.print("{{\"code\":\"{s}\"}}", .{code});
    const batch = [_]Call{.{ .name = "codemode", .args = args, .nested = nested }};
    return gc_head(gc_line(try guide.turn(arena, context, &batch, false)));
}

// reference: src/agent_core/guide_test.odin:325
test "guide: a gate seen ended with exit 0 is done; a running one verifies nothing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try tmp.dir.createDirPath(io, ".ymir");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{\"runners\":[],\"gate\":[\"make\"]}",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try test_git(io, cwd, &.{ "init", "-q" });
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-qm", "a" });
    const pieces: outcome_pieces.Pieces = .initOne(.guide);
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    try guide.begin(io, cwd);
    const edit: Call = .{ .name = "edit", .args = "{\"path\":\"a.txt\"}" };
    const start: Call = .{
        .name = "bash",
        .args = "{\"command\":\"echo '@@ymir-gate 1 command - make'\",\"background\":true}",
    };
    const wait = "{\"job\":\"j1\",\"wait\":120}";
    const running: Call = .{
        .name = "bash",
        .args = wait,
        .text = "[job j1 · running · 3 s · whole output: /x]\n",
    };
    const ended: Call = .{
        .name = "bash",
        .args = wait,
        .text = "[job j1 · exit 0 · 9 s · whole output: /x]\n",
    };
    const failed: Call = .{
        .name = "bash",
        .args = wait,
        .text = "[job j1 · exit 2 · 9 s · whole output: /x]\n",
        .failed = true,
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "uno\n" });
    const text = phase_module.TEXT;
    // Still running: no verification.
    try testing.expectEqualStrings(text.get(.changed), try gate_batch(
        &guide,
        arena,
        context,
        "tools.edit{}; gate{}",
        &.{ edit, start, running },
    ));
    try testing.expectEqualStrings(
        text.get(.failed),
        try gate_batch(&guide, arena, context, "gate{job='j1'}", &.{failed}),
    );
    // The gate's build output.
    try tmp.dir.writeFile(io, .{ .sub_path = "build.out", .data = "built\n" });
    try testing.expectEqualStrings(
        text.get(.done),
        try gate_batch(&guide, arena, context, "gate{job='j1'}", &.{ended}),
    );
    try testing.expect(guide.phase.all_verified);
    // The next edit: only its file is changed since the last verification.
    const testdata: Call = .{ .name = "edit", .args = "{\"path\":\"src/p/testdata/x.txt\"}" };
    try testing.expectEqualStrings(
        text.get(.changed),
        try gate_batch(&guide, arena, context, "tools.edit{}", &.{testdata}),
    );
    try testing.expectEqual(1, guide.phase.changed.items.len);
    try testing.expectEqualStrings("src/p/testdata/x.txt", guide.phase.changed.items[0]);
    try testing.expect(!guide.phase.unknown);
    // A package's declared run covers its testdata.
    try testing.expect(guide.phase.covers("./test.sh src/p"));
    try testing.expect(!guide.phase.covers("./test.sh src/q"));
}

// reference: src/agent_core/guide_test.odin:367
test "guide: the line after a change holds the filled one-call template; guide off: no line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var guide = gc_guide(.empty);
    defer guide.deinit();
    const script = "{\"code\":\"tools.edit{}\"}";
    const plain = [_]Call{.{ .name = "codemode", .args = script }};
    // The piece off: no line.
    try testing.expectEqualStrings("", try guide.turn(arena, gc_context(cwd, .empty), &plain, false));
    try testing.expect(!guide.mutated);
    const tpl: outcome_pieces.Pieces = .initMany(&.{ .guide, .tpl });
    guide.pieces = tpl;
    try guide.begin(testing.io, cwd);
    // The first firing.
    try testing.expectEqualStrings(
        PREFIX ++ comptime phase_module.TEXT.get(.explore),
        try guide.turn(arena, gc_context(cwd, tpl), &plain, false),
    );
    const edit_a = [_]Call{.{ .name = "edit", .args = "{\"path\":\"a.txt\"}" }};
    var line = try guide.turn(arena, gc_context(cwd, tpl), &.{.{
        .name = "codemode",
        .args = script,
        .nested = &edit_a,
    }}, false);
    try testing.expectStringStartsWith(line, PREFIX ++
        "Changed since the last verification: a.txt. Next, one call");
    try testing.expect(has(line, "\nlocal r = steps{{\"tests\", \"<the project's test command>\"}}" ++
        "\nif not r.ok then text(r); text(tools.read{path=\"a.txt\", " ++
        "offset=<first failing line - 5>, limit=11}) end\n"));
    try testing.expect(has(line, phase_module.WHY ++ ".") and !has(line, phase_module.WHY_EXPECT));
    const full: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    guide.pieces = full;
    const edit_b = [_]Call{.{ .name = "edit", .args = "{\"path\":\"b.txt\"}" }};
    line = try guide.turn(arena, gc_context(cwd, full), &.{.{
        .name = "codemode",
        .args = script,
        .nested = &edit_b,
    }}, false);
    try testing.expectStringStartsWith(line, PREFIX ++
        "Changed since the last verification: a.txt, b.txt.");
    try testing.expect(has(line, phase_module.WHY_EXPECT ++ "."));
}

// reference: src/agent_core/guide_test.odin:512
test "guide: C1 at a failed compile check, once per check; the same place again is the hard step" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, false);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    var line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 3) });
    try testing.expectEqualStrings("The verification failed at src/a.odin:3 after the edits of " ++
        "src/a.odin. " ++ GC_C1 ++ "\nlocal p = \"src/a.odin\"\nlocal m = mark{}\n" ++
        "tools.edit{path=p, oldText=[=[x := old_name(1)]=], newText=[=[<the fix>]=]}\n" ++
        "local ok, rep = check{paths={\"src\"}}\nif not ok then text(rep); " ++
        "text(tools.read{path=p, offset=1, limit=11}); revert(m) return end\n" ++
        "local r = steps{{\"tests\", \"<the project's test command>\"}}\n" ++
        "if not r.ok then text(r) end" ++ GC_WHY, line);
    // C1 shown for this check; a check gets no C4.
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 7) });
    try testing.expect(has(line, "fix from this output") and !has(line, GC_C1) and
        !has(line, GC_C4));
    // The same place again.
    try testing.expectEqualStrings(
        phase_module.TEXT.get(.hard),
        try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 7) }),
    );
    try testing.expectEqual(1, guide.phase.shown.items.len);
    // Composite off: the loose line.
    const loose = outcome_pieces.DEFAULT.differenceWith(.initOne(.composite));
    var off = gc_guide(loose);
    defer off.deinit();
    line = try gc_batch(&off, arena, gc_context(cwd, loose), &.{ GC_EDIT, try gc_check(arena, 3) });
    try testing.expect(has(line, "fix from this output") and !has(line, GC_C1));
    try testing.expectEqual(0, off.phase.shown.items.len);
}

// reference: src/agent_core/guide_test.odin:535
test "guide: C1 fills one edits entry with near= per failing line of the file the check names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, false);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/b.odin", .data = "package a\n\nw := 1\n" });
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .near, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const failed: Call = .{
        .name = "check",
        .args = "{\"paths\":[\"src\"]}",
        .text = "src/a.odin:3:5: error: x\nsrc/a.odin:3:9: error: x2\nsrc/b.odin:3:1: error: w\n" ++
            "src/a.odin:9:1: error: z\n\nSource at the failures:\nsrc/a.odin:5-9\n     5\t\n",
        .failed = true,
    };
    const line = try gc_batch(&guide, arena, gc_context(cwd, pieces), &.{ GC_EDIT, failed });
    try testing.expectEqualStrings("The verification failed at src/a.odin:3 after the edits of " ++
        "src/a.odin. " ++ GC_C1 ++ "\nlocal p = \"src/a.odin\"\nlocal m = mark{}\n" ++
        "tools.edit{path=p, edits={\n" ++
        "  {oldText=[=[x := old_name(1)]=], newText=[=[<the fix>]=], near=3},\n" ++
        "  {oldText=[=[z := 3]=], newText=[=[<the fix>]=], near=9}}}\n" ++
        "local ok, rep = check{paths={\"src\"}}\nif not ok then text(rep); " ++
        "text(tools.read{path=p, offset=1, limit=14}); revert(m) return end\n" ++
        "local r = steps{{\"tests\", \"<the project's test command>\"}}\n" ++
        "if not r.ok then text(r) end" ++ GC_WHY, line);
    try testing.expectEqualStrings("src/a.odin:3\nsrc/a.odin:9", guide.phase.fail_locs);
}

// reference: src/agent_core/guide_test.odin:554
test "guide: C7 after a passing check when no edit is pending, once a session; after done's line" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    const context = gc_context(cwd, pieces);
    const verifies = "Next, one call that verifies";
    var guide = gc_guide(pieces);
    defer guide.deinit();
    var line = try gc_batch(&guide, arena, context, &.{GC_EDIT});
    try testing.expect(has(line, verifies) and !has(line, GC_C9));
    try guide.phase.set(&guide.phase.done_call, "tests{packages={\"src\"}, names={\"test_x\"}}");
    // Mid-implementation: the batch edited a code file.
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, try gc_check(arena, 0) });
    try testing.expect(guide.phase.signal == .compile_pass and has(line, verifies) and
        !has(line, GC_C7));
    // A check-only batch after the edits.
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expectEqualStrings("Changed since the last verification: src/a.odin. " ++ GC_C7 ++
        "\nlocal r = tests{packages={\"src\"}, names={\"test_x\"}}\ntext(r)\n" ++
        "if r.ok then text(tests{packages={\"src\"}}) end" ++ GC_WHY, line);
    line = try gc_batch(&guide, arena, context, &.{try gc_check(arena, 0)});
    try testing.expect(has(line, verifies) and !has(line, GC_C7));
    // Another check.
    const lib: Call = .{ .name = "check", .args = "{\"paths\":[\"lib\"]}", .text = "clean" };
    line = try gc_batch(&guide, arena, context, &.{lib});
    try testing.expect(guide.phase.signal == .compile_pass and !has(line, GC_C7));
    // An edit of a test file with the check: C7 in the same batch; the named tests run the
    // changed package whole: no wider step.
    var whole = gc_guide(pieces);
    defer whole.deinit();
    try whole.phase.set(&whole.phase.done_call, "tests{packages={\"src\", \"lib\"}}");
    line = try gc_batch(&whole, arena, context, &.{ GC_EDIT_TEST, try gc_check(arena, 0) });
    try testing.expectStringEndsWith(line, "\nlocal r = tests{packages={\"src\", \"lib\"}}\n" ++
        "text(r)" ++ GC_WHY);
    // The done key is the check: the done line, then C7.
    var done = gc_guide(pieces);
    defer done.deinit();
    try done.phase.set(&done.phase.done_key, "check");
    try done.phase.set(&done.phase.done_call, "check{paths={\"src\"}}");
    line = try gc_batch(&done, arena, context, &.{ GC_EDIT, try gc_check(arena, 0) });
    try testing.expectEqual(phase_module.Phase.done, done.phase.phase);
    try testing.expectEqualStrings("Done: check{paths={\"src\"}} passed after the last edit of " ++
        "src/a.odin. Next: the steps the request still asks for, then answer; a wider run " ++
        "repeats a passed check and costs a round trip.\n" ++ GC_C7 ++
        "\nlocal r = tests{<the tests that cover the changed files>}\ntext(r)\n" ++
        "if r.ok then text(tests{packages={\"src\"}}) end", line);
}

// reference: src/agent_core/guide_test.odin:646
test "guide: C9 when every changed file is a test file and no tests ran; once; with expect only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    const context = gc_context(cwd, pieces);
    var guide = gc_guide(pieces);
    defer guide.deinit();
    var line = try gc_batch(&guide, arena, context, &.{GC_EDIT_TEST});
    try testing.expectEqualStrings("Changed since the last verification: src/a_test.odin. " ++
        GC_C9 ++ "\ntests{packages={\"src\"}, names={\"<the new test>\"}, expect=\"fail\"}\n" ++
        "tools.edit{path=\"<the file with the bug>\", oldText=[=[<the buggy lines>]=], " ++
        "newText=[=[<the fix>]=]}\ntext(tests{packages={\"src\"}, names={\"<the new test>\"}})" ++
        GC_WHY, line);
    line = try gc_batch(&guide, arena, context, &.{GC_EDIT_TEST});
    try testing.expect(has(line, "Next, one call that verifies") and !has(line, GC_C9));
    var named = gc_guide(pieces);
    defer named.deinit();
    try named.phase.set(&named.phase.done_call, "tests{packages={\"src\"}, names={\"test_new\"}}");
    line = try gc_batch(&named, arena, context, &.{GC_EDIT_TEST});
    try testing.expect(has(line, "\ntests{packages={\"src\"}, names={\"test_new\"}, " ++
        "expect=\"fail\"}\n") and has(line, "\ntext(tests{packages={\"src\"}, " ++
        "names={\"test_new\"}})\n"));
    // Expect off.
    const no_expect: outcome_pieces.Pieces = .initMany(&.{ .guide, .composite });
    var bare = gc_guide(no_expect);
    defer bare.deinit();
    line = try gc_batch(&bare, arena, gc_context(cwd, no_expect), &.{GC_EDIT_TEST});
    try testing.expect(!has(line, GC_C9));
    // A non-test file changed.
    var mixed = gc_guide(pieces);
    defer mixed.deinit();
    line = try gc_batch(&mixed, arena, context, &.{ GC_EDIT, GC_EDIT_TEST });
    try testing.expect(!has(line, GC_C9));
    for ([_][]const u8{ "src/a_test.odin", "test_a.py", "a.test.ts", "tests/x.c", "src/spec/x.rb" }) |path|
        try testing.expect(test_file(path));
    for ([_][]const u8{ "src/a.odin", "src/latest.go", "contest/a.c" }) |path|
        try testing.expect(!test_file(path));
}

// reference: src/agent_core/guide_test.odin:719
test "guide: C1 in a kept run's resume line; the guide line is its head alone; resume off: C1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, false);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const report = "check failed\nresume: run r2 kept (s2's outcome stopped it before s3). If a " ++
        "fix lets s3-s4 run unchanged: one call resume{run=\"r2\", code=[[...]]} runs your " ++
        "code, then s3-s4 with the kept locals; s1-s2 do not run again and their effects stay. " ++
        "Repeat s2 in the code when it checks the fix. If s3-s4 must change, send a whole " ++
        "script that does not repeat s1-s2. A script that only reads keeps the run; one with " ++
        "effects drops it.\nresume{run=\"r2\", code=[[check{paths={\"src\"}}]]}\nnot_run[2]";
    for ([_]bool{ true, false }) |on| {
        const base: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
        const pieces = if (on) base.unionWith(.initOne(.@"resume")) else base;
        var guide = gc_guide(pieces);
        defer guide.deinit();
        var texts = [_][]const u8{report};
        var context = gc_context(cwd, pieces);
        context.results = &texts;
        const nested = [_]Call{ GC_EDIT, try gc_check(arena, 3) };
        const line = try guide.turn(arena, context, &.{.{
            .name = "codemode",
            .args = "{\"code\":\"check\"}",
            .nested = &nested,
        }}, false);
        try testing.expectEqual(1, guide.phase.shown.items.len);
        if (!on) {
            try testing.expect(has(line, GC_C1));
            try testing.expectEqualStrings(report, texts[0]);
            continue;
        }
        try testing.expectEqualStrings(PREFIX ++ "The verification failed at src/a.odin:3 after " ++
            "the edits of src/a.odin.", line);
        try testing.expect(has(texts[0], "resume: run r2 kept (the failed check at s2 stopped " ++
            "it before s3). If the fix changes only the lines the check names:"));
        try testing.expect(has(texts[0], "\nresume{run=\"r2\", code=[[do\nlocal m = mark{}\n" ++
            "tools.edit{path=\"src/a.odin\", oldText=[=[x := old_name(1)]=], " ++
            "newText=[=[<the fix>]=]}\nlocal ok, rep = check{paths={\"src\"}}\n" ++
            "if not ok then text(rep); text(tools.read{path=\"src/a.odin\", offset=1, " ++
            "limit=11}); revert(m); return end\nend]]}\nnot_run[2]"));
        try testing.expect(!has(texts[0], "Repeat s2"));
    }
}

// reference: src/agent_core/guide_test.odin:750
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

/// tests{} in the reference record: test_run's command action, the bash run, test_run's parse
/// action with the report.
fn gc_run(arena: Allocator, name: []const u8, at: u32, outside: bool) error{OutOfMemory}![3]Call {
    const frames = if (outside)
        "[{\"path\":\"src/a_test.odin\",\"line\":12,\"symbol\":\"test_x\"}," ++
            "{\"path\":\"src/a.odin\",\"line\":3,\"symbol\":\"old_name\"}]"
    else
        "[{\"path\":\"src/a_test.odin\",\"line\":12,\"symbol\":\"test_y\"}]";
    return .{ .{
        .name = "test_run",
        .args = try arena.print("{{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"src\"]," ++
            "\"names\":[\"{s}\"]}}", .{name}),
        .text = "{}",
    }, .{
        .name = "bash",
        .args = try arena.print("{{\"command\":\"./test.sh src {s}\"}}", .{name}),
        .text = try arena.print("src/a.odin:{d}: FAIL", .{at}),
        .failed = true,
    }, .{
        .name = "test_run",
        .args = "{\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"l\"}",
        .text = try arena.print("{{\"ok\":false,\"failures\":[{{\"name\":\"a.{s}\"," ++
            "\"pkg\":\"a\",\"path\":\"src/a_test.odin\",\"line\":12,\"frames\":{s}}}]}}", .{ name, frames }),
    } };
}

// reference: src/agent_core/guide_test.odin:592
test "guide: C2 at a failed test; C4 when the same test fails again after a fix in the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    var x = try gc_run(arena, "test_x", 3, true);
    var line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, x[0], x[1], x[2] });
    try testing.expectEqualStrings("The verification failed at src/a.odin:3 after the edits of " ++
        "src/a.odin. " ++ (comptime composite_module.TEXT.get(.c2)) ++
        "\ntext(tools.read{path=\"src/a_test.odin\", offset=7, limit=11})\n" ++
        "text(tools.read{path=\"src/a.odin\", symbol=\"old_" ++
        "name\"})\ntext(tools.grep{pattern=[=[<the asserted name>]=], path=\"src\", context=3})" ++
        GC_WHY, line);
    try testing.expectEqualStrings(
        "tests{packages={\"src\"}, names={\"test_x\"}}",
        guide.phase.tests_call,
    );
    // The same test after a fix, at another line of the file.
    x = try gc_run(arena, "test_x", 7, true);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, x[0], x[1], x[2] });
    try testing.expectEqualStrings("The verification failed at src/a.odin:7 after the edits of " ++
        "src/a.odin. " ++ GC_C4 ++ "\nlocal p, old = \"src/a.odin\", " ++
        "[=[<the lines to replace>]=]\nfor i, new in ipairs{[=[<fix A>]=], [=[<fix B>]=]} do\n" ++
        "  local m = mark{}\n  " ++
        "tools.edit{path=p, oldText=old, newText=new}\n  local r = tests{packages={\"src\"}, " ++
        "names={\"test_x\"}}\n  if r.ok then text(\"kept fix \" .. i) break end\n  text(r); " ++
        "revert(m)\nend" ++ GC_WHY, line);
    // C4 shown for this file, C2 for this test: the loose line.
    x = try gc_run(arena, "test_x", 9, true);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, x[0], x[1], x[2] });
    const c2 = composite_module.TEXT.get(.c2);
    try testing.expect(has(line, "fix from this output") and !has(line, c2) and !has(line, GC_C4));
    // Every frame in the test file.
    const y = try gc_run(arena, "test_y", 3, false);
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, y[0], y[1], y[2] });
    try testing.expect(has(line, "fix from this output") and !has(line, c2));
    try testing.expectEqual(2, guide.phase.shown.items.len);
}

// reference: src/agent_core/guide_test.odin:625
test "guide: a passed check, then a tests{} report that failed: the latest verification failed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try gc_fixture(&tmp, true);
    const cwd = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const pieces: outcome_pieces.Pieces = .initMany(&.{ .guide, .expect, .composite });
    var guide = gc_guide(pieces);
    defer guide.deinit();
    const context = gc_context(cwd, pieces);
    const cmd: Call = .{
        .name = "test_run",
        .args = "{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"src\"]," ++
            "\"names\":[\"test_x\"]}",
        .text = "{}",
    };
    const run: Call = .{
        .name = "bash",
        .args = "{\"command\":\"./test.sh src test_x\"}",
        .text = "FAIL",
    };
    var rep: Call = .{
        .name = "test_run",
        .args = "{\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"l\"}",
        .text = "{\"ok\":false,\"failures\":[{\"name\":\"a.test_x\",\"pkg\":\"a\"," ++
            "\"path\":\"src/a_test.odin\",\"line\":12}]}",
    };
    const check = try gc_check(arena, 0);
    var line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, check, cmd, run, rep });
    try testing.expectEqual(phase_module.Phase.failed, guide.phase.phase);
    const text = phase_module.TEXT;
    try testing.expect(std.mem.startsWith(u8, line, text.get(.failed)) and
        !has(line, text.get(.checked)));
    // The same run passes: the latest result again.
    rep.text = "{\"ok\":true}";
    line = try gc_batch(&guide, arena, context, &.{ GC_EDIT, check, cmd, run, rep });
    try testing.expect(guide.phase.phase == .checked or guide.phase.phase == .done);
}

test "guide single_read: off by default, fires once after two consecutive single reads" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const context: Context = .{ .io = testing.io };
    const read_a: Call = .{ .name = "read", .args = "{\"path\":\"src/a.zig\"}", .text = "a" };
    const read_b: Call = .{ .name = "read", .args = "{\"path\":\"src/b.zig\"}", .text = "b" };
    const grep_c: Call = .{ .name = "grep", .args = "{\"pattern\":\"foo\"}", .text = "0 hits" };
    const expected = PREFIX ++
        "The last 2 calls each held one read. Next, one script: every read you can name now, " ++
        "and the follow-up reads chosen in Lua from the first result " ++
        "(for _,h in ipairs(r.items) do ... end).";

    // Off by default: two single reads in a row do not trigger single_read.
    {
        var off: Guide = .init(testing.allocator);
        defer off.deinit();
        _ = try off.turn(arena, context, &.{script_of(&.{read_a})}, false);
        const second = try off.turn(arena, context, &.{script_of(&.{read_b})}, false);
        try testing.expect(std.mem.find(u8, second, "The last 2 calls") == null);
    }

    // Enabled: two single reads separated by a multi-read or mixed call do not fire;
    // two consecutive single reads fire once with the exact PP4 text, then never again.
    var on: Guide = .init(testing.allocator);
    defer on.deinit();
    on.single_read_enabled = true;
    const first = try on.turn(arena, context, &.{script_of(&.{read_a})}, false);
    try testing.expect(std.mem.find(u8, first, "The last 2 calls") == null);
    // Multi-read batch breaks the streak.
    const batched = try on.turn(arena, context, &.{script_of(&.{ read_a, read_b })}, false);
    try testing.expect(std.mem.find(u8, batched, "The last 2 calls") == null);
    // Single read after multi-read starts a new streak of 1.
    const after_batch = try on.turn(arena, context, &.{script_of(&.{read_a})}, false);
    try testing.expect(std.mem.find(u8, after_batch, "The last 2 calls") == null);
    // Mixed read + grep breaks the streak.
    const mixed = try on.turn(arena, context, &.{script_of(&.{ read_a, grep_c })}, false);
    try testing.expect(std.mem.find(u8, mixed, "The last 2 calls") == null);
    // Direct consecutive pair: read_a then read_b fires exact PP4 text.
    _ = try on.turn(arena, context, &.{script_of(&.{read_a})}, false);
    const fired = try on.turn(arena, context, &.{script_of(&.{read_b})}, false);
    try testing.expectEqualStrings(expected, fired);
    // Limit is 1 firing per session: a third and fourth consecutive single read do not fire.
    const third = try on.turn(arena, context, &.{script_of(&.{read_a})}, false);
    try testing.expect(std.mem.find(u8, third, "The last 2 calls") == null);
    const fourth = try on.turn(arena, context, &.{script_of(&.{read_b})}, false);
    try testing.expect(std.mem.find(u8, fourth, "The last 2 calls") == null);
}

test "guide TR-7: read-only or outside-cwd bash after another writer gives no changed line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);

    // Another writer changes a file; a read-only direct bash gets no changed line.
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "other writer\n" });
    const ro_direct = [_]Call{.{ .name = "bash", .args = "{\"command\":\"ls -la\"}" }};
    const line1 = try guide.turn(arena, context, &ro_direct, false);
    try testing.expect(std.mem.find(u8, line1, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // Another writer changes a file; a codemode script with only read-only bash gets none.
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "other writer 2\n" });
    const ro_script = [_]Call{script_of(&.{
        .{ .name = "bash", .args = "{\"command\":\"df -h\"}" },
    })};
    const line2 = try guide.turn(arena, context, &ro_script, false);
    try testing.expect(std.mem.find(u8, line2, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // A command targeting another directory outside cwd does not credit cwd changes to it.
    try tmp.dir.writeFile(io, .{ .sub_path = "d.txt", .data = "other writer 3\n" });
    const other_cd = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"cd /elsewhere && git merge side\"}",
    }};
    const line3 = try guide.turn(arena, context, &other_cd, false);
    try testing.expect(std.mem.find(u8, line3, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    try tmp.dir.writeFile(io, .{ .sub_path = "e.txt", .data = "other writer 4\n" });
    const other_git_c = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"git -C /elsewhere merge side\"}",
    }};
    const line4 = try guide.turn(arena, context, &other_git_c, false);
    try testing.expect(std.mem.find(u8, line4, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);
}

test "guide TR-7: edit to a git-ignored path or outside worktree gives no changed line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = ".gitignore", .data = ".ymir/local/\n" });
    try tmp.dir.createDirPath(io, ".ymir/local/runs/r1");
    try tmp.dir.writeFile(io, .{ .sub_path = ".ymir/local/runs/r1/ledger.md", .data = "note\n" });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/a.zig", .data = "const x = 1;\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", ".gitignore", "src/a.zig" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "a" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);

    const ignored_edit = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\".ymir/local/runs/r1/ledger.md\"}",
    }};
    const line1 = try guide.turn(arena, context, &ignored_edit, false);
    try testing.expect(std.mem.find(u8, line1, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    const outside_rel = [_]Call{.{ .name = "write", .args = "{\"path\":\"../outside.txt\"}" }};
    const line2 = try guide.turn(arena, context, &outside_rel, false);
    try testing.expect(std.mem.find(u8, line2, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // True case: editing a tracked source file still produces the changed line.
    const real_edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    const line3 = try guide.turn(arena, context, &real_edit, false);
    try testing.expect(
        std.mem.find(u8, line3, "Changed since the last verification: src/a.zig") != null,
    );
}

test "guide TR-7: HEAD move by git merge or checkout resets baseline with no changed line" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "one\n" });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cwd = try tmp.dir.realPathFileAlloc(io, ".", arena);
    // skip: missing git binary on PATH.
    test_git(io, cwd, &.{ "init", "-q", "-b", "main" }) catch return error.SkipZigTest;
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "base" });
    try test_git(io, cwd, &.{ "checkout", "-qb", "side" });
    try tmp.dir.writeFile(io, .{ .sub_path = "b.txt", .data = "from side\n" });
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "side" });
    try test_git(io, cwd, &.{ "checkout", "-q", "main" });
    try tmp.dir.writeFile(io, .{ .sub_path = "c.txt", .data = "on main\n" });
    try test_git(io, cwd, &.{ "add", "-A" });
    try test_git(io, cwd, &.{ "commit", "-q", "-m", "main2" });

    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = io, .cwd = cwd };
    try guide.begin(io, cwd);

    // Non-ancestor checkout moves HEAD: resets baseline, no changed line.
    try test_git(io, cwd, &.{ "checkout", "-q", "side" });
    const co = [_]Call{.{ .name = "bash", .args = "{\"command\":\"git checkout side\"}" }};
    const line1 = try guide.turn(arena, context, &co, false);
    try testing.expect(std.mem.find(u8, line1, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);

    // Earlier edit followed by clean merge moves HEAD: resets baseline, no changed line.
    try test_git(io, cwd, &.{ "checkout", "-q", "main" });
    guide.print = try tree_print.of(testing.allocator, io, cwd, .{});
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"c.txt\"}" }};
    _ = try guide.turn(arena, context, &edit, false);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);
    try test_git(io, cwd, &.{ "merge", "-q", "--no-edit", "side" });
    const merge = [_]Call{.{ .name = "bash", .args = "{\"command\":\"git merge side\"}" }};
    const line2 = try guide.turn(arena, context, &merge, false);
    try testing.expect(std.mem.find(u8, line2, "Changed since the last verification") == null);
    try testing.expectEqual(phase_module.Phase.explore, guide.phase.phase);
}

test "guide TR-7: argument check error or non-verify bash exit gives no verification failed line" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();
    const context: Context = .{ .io = testing.io, .cwd = "/p" };

    // First make a real edit so we are in the changed phase.
    const edit = [_]Call{.{ .name = "edit", .args = "{\"path\":\"src/a.zig\"}" }};
    _ = try guide.turn(arena, context, &edit, false);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);

    // Failed helper argument check (no nested call): no verification failed line.
    const arg_err = [_]Call{.{
        .name = "codemode",
        .args = "{\"code\":\"query{limit=400}\"}",
        .text = "query: limit must be 1..200",
        .failed = true,
    }};
    const line1 = try guide.turn(arena, context, &arg_err, false);
    try testing.expect(std.mem.find(u8, line1, "The verification failed") == null);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);

    // Non-verify bash nonzero exit (git merge-base --is-ancestor): no verification failed line.
    const git_check = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"git merge-base --is-ancestor main HEAD\"}",
        .text = "exit 1",
        .failed = true,
    }};
    const line2 = try guide.turn(arena, context, &git_check, false);
    try testing.expect(std.mem.find(u8, line2, "The verification failed") == null);
    try testing.expectEqual(phase_module.Phase.changed, guide.phase.phase);

    // True case: failed zig build still produces "The verification failed".
    const build_fail = [_]Call{.{
        .name = "bash",
        .args = "{\"command\":\"zig build check\"}",
        .text = "exit 1",
        .failed = true,
    }};
    const line3 = try guide.turn(arena, context, &build_fail, false);
    try testing.expect(std.mem.find(u8, line3, "The verification failed") != null);
    try testing.expectEqual(phase_module.Phase.failed, guide.phase.phase);
}
test "guide: route_loose fires for 2+ start verbs or 2nd start while a child runs" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    };
    const two_starts = [_]Call{
        .{ .name = "subagent.code", .args = "{\"task\":\"implement A\"}" },
        .{ .name = "subagent.fix", .args = "{\"task\":\"fix B\"}" },
    };
    const first = try guide.hint(arena, ctx, &two_starts, false);
    try testing.expectEqualStrings(
        "These lanes depend on each other or run together: one workflow.start{} holds them, " ++
            "checks each step's typed result and ends as one mail. Next: " ++
            "workflow.start{name=\"<goal>\", code=[=[local a=subagent.code{task=args.a, " ++
            "accept=args.accept_a}; local r=subagent.review{of=a.run}]=], args={...}}",
        first,
    );

    const live = [_][]const u8{"w1"};
    const ctx_live: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    };
    const one_more = [_]Call{
        .{ .name = "subagent.fix", .args = "{\"task\":\"fix C\"}" },
    };
    const second = try guide.hint(arena, ctx_live, &one_more, false);
    try testing.expect(std.mem.find(u8, second, "subagent.fix{task=args.a") != null);

    // Cap: GUIDE_HINT_MAX (2) per session.
    const third = try guide.hint(arena, ctx_live, &one_more, false);
    try testing.expectEqualStrings("", third);
}

test "guide: route_loose stays silent when one start verb, workflow, review of ended, or worker" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const one = [_]Call{.{ .name = "subagent.code", .args = "{\"task\":\"one\"}" }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &one, false));

    const two = [_]Call{
        .{ .name = "subagent.code", .args = "{\"task\":\"a\"}" },
        .{ .name = "subagent.code", .args = "{\"task\":\"b\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .in_workflow = true },
    }, &two, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .worker },
    }, &two, false));

    const live = [_][]const u8{"w1"};
    const review_ended = [_]Call{
        .{ .name = "subagent.review", .args = "{\"of\":\"w0\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &review_ended, false));

    const eval_ended = [_]Call{
        .{ .name = "subagent.eval", .args = "{\"of\":\"w0\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &eval_ended, false));
}

test "guide: route_inline fires for main checkout edit with no open inline stage" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const edit_call = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"/w/src/app.zig\",\"oldText\":\"a\",\"newText\":\"b\"}",
    }};
    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_verb = .code },
    };
    const out = try guide.turn(arena, ctx, &edit_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "You are doing a code stage by hand: subagent.code{inline=true, task=...} " ++
            "returns its checklist and the fields deliver{} needs; then " ++
            "deliver{verb=\"code\", ...}.",
        out,
    );
}

test "guide: route_inline stays silent when stage open, scratch file, live child, or C17 on" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const edit_call = [_]Call{.{
        .name = "edit",
        .args = "{\"path\":\"/w/src/app.zig\",\"oldText\":\"a\",\"newText\":\"b\"}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_stage_open = true },
    }, &edit_call, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .c17_enabled = true },
    }, &edit_call, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .has_live_child_for_edit = true },
    }, &edit_call, false));

    const run_write = [_]Call{.{
        .name = "write",
        .args = "{\"path\":\"/w/.ymir/local/runs/r1/out/notes.md\",\"content\":\"hi\"}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &run_write, false));

    const outside_write = [_]Call{.{
        .name = "write",
        .args = "{\"path\":\"/scratch/notes.md\",\"content\":\"hi\"}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &outside_write, false));
}

test "guide: route_result fires for refused result or empty pass_schema" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const done_call = [_]Call{.{ .name = "done", .failed = true, .refused = true }};
    const out_done = try guide.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .worker,
            .result_issue = .{
                .verb = .code,
                .call = .done,
                .missing_fields = "files, tests",
                .result_form = "files={...}, tests={...}",
            },
        },
    }, &done_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "The code result needs: files, tests. Form: " ++
            "done{status=\"pass\", summary=..., checks={{cmd=..., exit=0}}, " ++
            "result={files={...}, tests={...}}}.",
        out_done,
    );

    const deliver_call = [_]Call{.{ .name = "deliver", .failed = true }};
    const out_deliver = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .result_issue = .{
                .verb = .review,
                .call = .deliver,
                .missing_fields = "verdict, findings",
                .result_form = "verdict=\"approve\", findings={}",
            },
        },
    }, &deliver_call, false);
    try testing.expectEqualStrings(
        "The review result needs: verdict, findings. Form: " ++
            "deliver{status=\"pass\", summary=..., checks={{cmd=..., exit=0}}, " ++
            "result={verdict=\"approve\", findings={}}}.",
        out_deliver,
    );
}

test "guide: route_result stays silent when validated or issues/blocked with summary" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const done_call = [_]Call{.{ .name = "done" }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .worker,
            .result_issue = .{
                .verb = .code,
                .missing_fields = "files",
                .result_form = "files={...}",
                .validated = true,
            },
        },
    }, &done_call, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .worker,
            .result_issue = .{
                .verb = .code,
                .missing_fields = "files",
                .result_form = "files={...}",
                .status = .issues,
                .has_summary = true,
            },
        },
    }, &done_call, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .result_issue = .{
                .verb = .code,
                .missing_fields = "files",
                .result_form = "files={...}",
                .status = .blocked,
                .has_summary = true,
            },
        },
    }, &done_call, false));
}

test "guide: route_children fires for done or turn end with live children" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const live = [_][]const u8{ "w12", "w13" };
    const done_call = [_]Call{.{ .name = "done", .args = "{\"status\":\"pass\"}" }};
    const out = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &done_call, false);
    try testing.expectEqualStrings(
        "Your subagents w12, w13 still run; their ends come as mail. Next: " ++
            "subagent.wait{ids={\"w12\", \"w13\"}}; or subagent.cancel{id=...} for one you " ++
            "no longer need.",
        out,
    );

    const out_end = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .orchestrator, .live_children = &live, .turn_ending = true },
    }, &.{}, false);
    try testing.expect(std.mem.find(u8, out_end, "subagent.wait{ids={\"w12\", \"w13\"}}") != null);
}

test "guide: route_children stays silent when no live children or batch already waits" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const done_call = [_]Call{.{ .name = "done", .args = "{\"status\":\"pass\"}" }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &done_call, false));

    const live = [_][]const u8{"w12"};
    const waits = [_]Call{
        .{ .name = "subagent.wait", .args = "{\"ids\":[\"w12\"]}" },
        .{ .name = "done", .args = "{\"status\":\"pass\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .live_children = &live },
    }, &waits, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .live_children = &live,
            .turn_ending = true,
            .batch_waits = true,
        },
    }, &.{}, false));
}

test "guide: route_refused fires for RouteRefusal and InputRefusal" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const refused_call = [_]Call{.{ .name = "subagent.code", .refused = true, .failed = true }};
    const out1 = try guide.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .worker,
            .refusal = .{
                .kind = .route,
                .reason = "worker cannot start subagents",
                .allowed_call = "done{status=\"blocked\", summary=\"...\"}",
            },
        },
    }, &refused_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "Refused (worker cannot start subagents). The allowed call: " ++
            "done{status=\"blocked\", summary=\"...\"}",
        out1,
    );

    const out2 = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .refusal = .{
                .kind = .input,
                .reason = "missing accept",
                .allowed_call = "subagent.code{task=\"...\", accept={\"...\"}}",
            },
        },
    }, &refused_call, false);
    try testing.expectEqualStrings(
        "Refused (missing accept). The allowed call: " ++
            "subagent.code{task=\"...\", accept={\"...\"}}",
        out2,
    );
}

test "guide: route_refused stays silent when no refusal or same refusal already guided" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &.{}, false));

    const ctx: Context = .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .refusal = .{
                .kind = .input,
                .reason = "missing accept",
                .allowed_call = "subagent.code{task=\"...\", accept={\"...\"}}",
            },
        },
    };
    const first = try guide.hint(arena, ctx, &.{}, false);
    try testing.expect(first.len > 0);
    // Same refusal in the same session stays silent.
    const repeat = try guide.hint(arena, ctx, &.{}, false);
    try testing.expectEqualStrings("", repeat);
}

test "guide: route_status fires for 2+ status calls or status within 30 s with no mail" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const expected =
        "Each end arrives as mail with its typed result; a status call before that returns " ++
        "nothing new. subagent.list{} gives one row per subagent in one call; " ++
        "wait{mail=true} waits for the next end.";

    const two_status = [_]Call{
        .{ .name = "subagent.status", .args = "{\"id\":\"w1\"}" },
        .{ .name = "subagent.status", .args = "{\"id\":\"w2\"}" },
    };
    const out1 = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &two_status, false);
    try testing.expectEqualStrings(expected, out1);

    const one_status = [_]Call{
        .{ .name = "subagent.status", .args = "{\"id\":\"w1\"}" },
    };
    const out2 = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .orchestrator,
            .seconds_since_start = 12,
            .mail_since_start = false,
        },
    }, &one_status, false);
    try testing.expectEqualStrings(expected, out2);
}

test "guide: route_status stays silent when one status call after 30 s or mail arrived" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const one_status = [_]Call{
        .{ .name = "subagent.status", .args = "{\"id\":\"w1\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .seconds_since_start = 45, .mail_since_start = false },
    }, &one_status, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .seconds_since_start = 10, .mail_since_start = true },
    }, &one_status, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .worker, .seconds_since_start = 5, .mail_since_start = false },
    }, &one_status, false));
}

test "guide: route_clone fires for start verb with scout_skip covered by session scout" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const scout = [_]Call{.{
        .name = "scout",
        .text = "Evidence s7-ab (scope: server/src/agent)\n",
    }};
    _ = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &scout, false);

    const start_skip = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent/guide.zig\",\"scout_skip\":\"known\"}",
    }};
    const out = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &start_skip, false);
    try testing.expect(std.mem.find(u8, out, "s7-ab (server/src/agent)") != null);
    try testing.expect(
        std.mem.find(u8, out, "subagent.code{..., scout={{clone=\"s7-ab\"}}}") != null,
    );
}

test "guide: route_clone stays silent when scout passed or no session scout" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const start_skip = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent/guide.zig\",\"scout_skip\":\"known\"}",
    }};
    // No session scout yet.
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &start_skip, false));

    const scout = [_]Call{.{
        .name = "scout",
        .text = "Evidence s7-ab (scope: server/src/agent)\n",
    }};
    _ = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &scout, false);

    const with_scout = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent/guide.zig\"," ++
            "\"scout\":[{\"clone\":\"s7-ab\"}]}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &with_scout, false));
}

test "guide: route_review fires for code/fix/integrate pass without review" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const out = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w12", .verb = .code },
        },
    }, &.{}, false);
    try testing.expectEqualStrings(
        "w12 (code) passed its checks. A merge needs a review: subagent.review{of=\"w12\"}; " ++
            "or put both in one workflow next time.",
        out,
    );
}

test "guide: route_review stays silent when reviewed, non-code verb, or delivered inline" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w12", .verb = .code, .has_review = true },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w13", .verb = .investigate },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w14", .verb = .design },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w15", .verb = .docs },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w16", .verb = .fix, .delivered_inline = true },
        },
    }, &.{}, false));

    // Current batch starts review of w12 -> silent.
    const review_now = [_]Call{
        .{ .name = "subagent.review", .args = "{\"of\":\"w12\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .ended_pass = .{ .id = "w12", .verb = .code },
        },
    }, &review_now, false));
}

test "guide: route_cleanup fires for cleanup refused with not_merged_not_saved" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const cleanup_call = [_]Call{.{
        .name = "subagent.cleanup",
        .args = "{\"ids\":[\"w12\"]}",
        .refused = true,
        .failed = true,
    }};
    const out = try guide.turn(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .cleanup_refusal = .{ .id = "w12", .kind = .not_merged_not_saved },
        },
    }, &cleanup_call, false);
    try testing.expectEqualStrings(
        PREFIX ++ "w12 holds commits that are not in main. Save first: " ++
            "subagent.handoff{id=\"w12\", save=true} (writes a bundle), then " ++
            "subagent.cleanup{ids={\"w12\"}}.",
        out,
    );
}

test "guide: route_cleanup stays silent when branch is merged or saved" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .cleanup_refusal = .{ .id = "w12", .kind = .none },
        },
    }, &.{}, false));

    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .cleanup_refusal = .{ .id = "w12", .kind = .other },
        },
    }, &.{}, false));
}

test "guide: route bench replay produces no route guide line" {
    // Recorded bench batch: main opens an inline stage, edits a checkout file, runs checks,
    // starts one single subagent with a cloned scout, and waits for its child before done.
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var guide: Guide = .init(testing.allocator);
    defer guide.deinit();

    const scout_batch = [_]Call{.{
        .name = "scout",
        .text = "Evidence s1-00 (scope: server/src/agent)\n",
    }};
    _ = try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &scout_batch, false);

    const inline_edit = [_]Call{
        .{
            .name = "edit",
            .args = "{\"path\":\"/w/server/src/agent/guide.zig\"," ++
                "\"oldText\":\"a\",\"newText\":\"b\"}",
        },
        .{ .name = "bash", .args = "{\"command\":\"zig build check\"}", .text = "ok" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main, .inline_stage_open = true },
    }, &inline_edit, false));

    const one_start = [_]Call{.{
        .name = "subagent.code",
        .args = "{\"task\":\"update server/src/agent\",\"scout\":[{\"clone\":\"s1-00\"}]}",
    }};
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{ .role = .main },
    }, &one_start, false));

    const live = [_][]const u8{"w1"};
    const wait_and_done = [_]Call{
        .{ .name = "subagent.wait", .args = "{\"ids\":[\"w1\"]}" },
        .{ .name = "done", .args = "{\"status\":\"pass\"}" },
    };
    try testing.expectEqualStrings("", try guide.hint(arena, .{
        .io = testing.io,
        .cwd = "/w",
        .route = .{
            .role = .main,
            .live_children = &live,
            .ended_pass = .{ .id = "w1", .verb = .code, .has_review = true },
        },
    }, &wait_and_done, false));
}
