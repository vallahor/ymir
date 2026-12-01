//! The handlers of a net on the real routes: the bash tool of the harness catalog with a real
//! bash in a private git checkout, the policy seam, and the records of a check and a worker end.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const handlers = @import("handlers.zig");
const seam = @import("../runner/agent.zig");
const Harness = @import("../harness/harness.zig");
const harness_catalog = @import("../harness/catalog.zig");
const catalog = @import("../codemode/catalog.zig");
const guard = @import("../sandbox/guard.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const git_facts = @import("../workers/git_facts.zig");
const run_module = @import("../workers/run.zig");
const codemode = @import("../codemode/codemode.zig");
const NestedPolicy = @import("../codemode/agent_tool.zig").NestedPolicy;

const BASH = "/bin/bash";
const PLAIN: guard.Guard = .{ .kind = .passthrough, .available = false };
const OP = "yw_0000000000000001.1";

/// The codemode view of the harness tools, as a session gives it: start and wait.
const View = struct {
    inner: harness_catalog.Catalog,

    const VTABLE: catalog.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };

    fn tools(view: *View) catalog.Catalog {
        return .{ .context = view, .vtable = &VTABLE };
    }

    const LISTED = [_]catalog.Tool{.{
        .name = "bash",
        .description = "",
        .schema_json = "{}",
        .effect = .process,
    }};

    fn list(context: *anyopaque) []const catalog.Tool {
        _ = context;
        return &LISTED;
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        options: catalog.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog.StartError!catalog.CallId {
        const view: *View = @ptrCast(@alignCast(context));
        const id = view.inner.start_with(name, args_json, options, stop) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.UnknownTool, error.TooManyCalls => return error.UnknownTool,
        };
        return @fromBackingInt(@backingInt(id));
    }

    fn wait(
        context: *anyopaque,
        id: catalog.CallId,
        arena: std.mem.Allocator,
    ) error{OutOfMemory}!catalog.Result {
        const view: *View = @ptrCast(@alignCast(context));
        const result = try view.inner.wait(@fromBackingInt(@backingInt(id)), arena);
        return .{
            .text = result.text,
            .details_json = result.details_json,
            .failed = result.failed,
        };
    }
};

const Fixture = struct {
    tmp: testing.TmpDir,
    arena_state: std.heap.ArenaAllocator,
    tree: []const u8,
    system: SystemClock,
    harness: Harness,
    view: View,
    no_stop: std.atomic.Value(bool) = .init(false),

    fn init(fixture: *Fixture) !void {
        const io = testing.io;
        fixture.* = .{
            .tmp = testing.tmpDir(.{}),
            .arena_state = .init(testing.allocator),
            .tree = "",
            .system = .init(io),
            .harness = undefined,
            .view = undefined,
        };
        errdefer fixture.tmp.cleanup();
        errdefer fixture.arena_state.deinit();
        const arena = fixture.arena_state.allocator();
        fixture.tree = try git_facts.test_repo(arena, io, &fixture.tmp);
        const base = try fixture.tmp.dir.realPathFileAlloc(io, ".", arena);
        try fixture.tmp.dir.createDirPath(io, "home");
        const env = try arena.dupe([]const u8, &.{
            "PATH=/usr/bin:/bin",
            try arena.print("HOME={s}/home", .{base}),
        });
        try fixture.harness.init(.{
            .gpa = testing.allocator,
            .io = io,
            .clock = fixture.system.clock(),
            .guard = PLAIN,
            .profiles = &.{null},
            .root = fixture.tree,
            .env = env,
            .spill_dir = try std.fs.path.join(arena, &.{ base, "spill" }),
            .bash = BASH,
        });
        fixture.view = .{ .inner = fixture.harness.tool_catalog() };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.harness.deinit();
        fixture.arena_state.deinit();
        fixture.tmp.cleanup();
    }

    fn policy(fixture: *Fixture, gate: seam.Gate, asker: ?seam.ApprovalWait) handlers.Policy {
        return .{ .gate = gate, .asker = asker, .stop = &fixture.no_stop };
    }

    fn bash(
        fixture: *Fixture,
        gate: seam.Gate,
        asker: ?seam.ApprovalWait,
        args: handlers.BashArgs,
    ) !handlers.Record {
        const arena = fixture.arena_state.allocator();
        const policy_now = fixture.policy(gate, asker);
        const tools = fixture.view.tools();
        return handlers.bash(arena, testing.io, policy_now, tools, fixture.tree, args, OP);
    }
};

/// A gate that keeps the last call it saw and gives one answer.
const Recorder = struct {
    answer: seam.GateResult,
    calls: u32 = 0,
    name: [16]u8 = @splat(0),
    name_len: usize = 0,
    args: [256]u8 = @splat(0),
    args_len: usize = 0,

    fn gate(recorder: *Recorder) seam.Gate {
        return .{ .context = recorder, .check_fn = check };
    }

    fn check(context: ?*anyopaque, call: seam.ToolCall) seam.GateResult {
        const recorder: *Recorder = @ptrCast(@alignCast(context.?));
        recorder.calls += 1;
        recorder.name_len = @min(call.name.len, recorder.name.len);
        @memcpy(recorder.name[0..recorder.name_len], call.name[0..recorder.name_len]);
        recorder.args_len = @min(call.args.len, recorder.args.len);
        @memcpy(recorder.args[0..recorder.args_len], call.args[0..recorder.args_len]);
        return recorder.answer;
    }
};

/// An asker that gives one answer.
const Answer = struct {
    outcome: seam.ApprovalWait.Outcome,

    fn asker(answer: *Answer) seam.ApprovalWait {
        return .{ .context = answer, .wait = wait };
    }

    fn wait(
        context: *anyopaque,
        approval: seam.Approval,
    ) std.mem.Allocator.Error!seam.ApprovalWait.Outcome {
        _ = approval;
        const answer: *Answer = @ptrCast(@alignCast(context));
        return answer.outcome;
    }
};

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a bash command gives its exit code, counts, output end and git facts" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    var recorder: Recorder = .{ .answer = .allow };
    const record = try handlers.bash(
        arena,
        testing.io,
        fixture.policy(recorder.gate(), null),
        fixture.view.tools(),
        fixture.tree,
        .{ .cmd = "echo '3 passed; 1 failed; 2 skipped'; exit 1" },
        OP,
    );
    try testing.expectEqual(1, recorder.calls);
    try testing.expectEqualStrings("bash", recorder.name[0..recorder.name_len]);
    try testing.expectEqualStrings(
        "{\"command\":\"echo '3 passed; 1 failed; 2 skipped'; exit 1\",\"timeout\":600}",
        recorder.args[0..recorder.args_len],
    );
    try testing.expectEqual(handlers.Outcome.failed, record.outcome);
    try testing.expectEqual(1, record.exit_code);
    try testing.expectEqual(handlers.CheckKind.tests, record.check_kind);
    const counts: handlers.Counts = .{ .passed = 3, .failed = 1, .skipped = 2 };
    try testing.expectEqual(counts, record.counts);
    try testing.expectEqualStrings("3 passed; 1 failed; 2 skipped\n", record.tail);
    // The test checkout is on branch ymir/w with one uncommitted file.
    try testing.expectEqualStrings("ymir/w", record.branch);
    try testing.expectEqual(40, record.tip.len);
    try testing.expect(record.dirty);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a bash command in a clean subfolder passes with no counts" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const tree = try fixture.tmp.dir.openDir(io, "repo/wt", .{});
    defer tree.close(io);
    // An empty folder is not a git change.
    try tree.createDirPath(io, "sub");
    const record = try handlers.bash(
        arena,
        io,
        fixture.policy(.none, null),
        fixture.view.tools(),
        fixture.tree,
        .{ .cmd = "git checkout -q -- ../readme.md && pwd -P", .cwd = "sub" },
        OP,
    );
    try testing.expectEqual(handlers.Outcome.ok, record.outcome);
    try testing.expectEqual(0, record.exit_code);
    try testing.expectEqual(handlers.CheckKind.none, record.check_kind);
    try testing.expectEqual(handlers.Counts{}, record.counts);
    try testing.expectEqualStrings(try arena.print("{s}/sub\n", .{fixture.tree}), record.tail);
    try testing.expectEqualStrings("ymir/w", record.branch);
    try testing.expect(!record.dirty);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a denied or unanswered bash runs nothing and is refused with the reason" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const args: handlers.BashArgs = .{ .cmd = "touch marker" };
    var deny: Recorder = .{ .answer = .{ .deny = "Blocked: the rule denies touch" } };
    const denied = try fixture.bash(deny.gate(), null, args);
    try testing.expectEqual(handlers.Outcome.refused, denied.outcome);
    try testing.expectEqual(handlers.EXIT_NONE, denied.exit_code);
    try testing.expectEqualStrings("Blocked: the rule denies touch", denied.tail);
    const approval: seam.Approval = .{
        .call_id = OP,
        .what = "touch marker",
        .refused = "Blocked: ask",
    };
    var ask: Recorder = .{ .answer = .{ .ask = approval } };
    // An ask with no asker is a deny, with the text that a script gets.
    const unasked = try fixture.bash(ask.gate(), null, args);
    try testing.expectEqual(handlers.Outcome.refused, unasked.outcome);
    try testing.expectEqualStrings(
        "Blocked: the policy asks before bash touch marker, and a script cannot ask; " ++
            "make this call directly.",
        unasked.tail,
    );
    var no: Answer = .{ .outcome = .deny };
    const answered = try fixture.bash(ask.gate(), no.asker(), args);
    try testing.expectEqual(handlers.Outcome.refused, answered.outcome);
    var stopped: Answer = .{ .outcome = .stopped };
    const interrupted = try fixture.bash(ask.gate(), stopped.asker(), args);
    try testing.expectEqual(handlers.Outcome.interrupted, interrupted.outcome);
    // A cwd outside the workspace is refused before the policy check.
    var outside: Recorder = .{ .answer = .allow };
    const escaped = try handlers.bash(
        arena,
        io,
        fixture.policy(outside.gate(), null),
        fixture.view.tools(),
        fixture.tree,
        .{ .cmd = "touch marker", .cwd = ".." },
        OP,
    );
    try testing.expectEqual(handlers.Outcome.refused, escaped.outcome);
    try testing.expectEqualStrings("bash: cwd is outside the workspace", escaped.tail);
    try testing.expectEqual(0, outside.calls);
    const tree = try fixture.tmp.dir.openDir(io, "repo/wt", .{});
    defer tree.close(io);
    try testing.expectError(error.FileNotFound, tree.access(io, "marker", .{}));
    try testing.expectError(error.FileNotFound, fixture.tmp.dir.access(io, "repo/marker", .{}));
    // An allowed ask runs the command.
    var yes: Answer = .{ .outcome = .allow };
    const allowed = try fixture.bash(ask.gate(), yes.asker(), args);
    try testing.expectEqual(handlers.Outcome.ok, allowed.outcome);
    try tree.access(io, "marker", .{});
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a bash command past its time limit is a timeout with no exit code" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const record = try handlers.bash(
        fixture.arena_state.allocator(),
        testing.io,
        fixture.policy(.none, null),
        fixture.view.tools(),
        fixture.tree,
        .{ .cmd = "sleep 30", .timeout_s = 1 },
        OP,
    );
    try testing.expectEqual(handlers.Outcome.timeout, record.outcome);
    try testing.expectEqual(handlers.EXIT_NONE, record.exit_code);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a check record takes its outcome and count from the typed check outcome" {
    const Case = struct {
        tag: @import("../checks/outcome.zig").Tag,
        failed: bool,
        outcome: handlers.Outcome,
        kind: handlers.CheckKind,
    };
    const cases = [_]Case{
        .{ .tag = .clean, .failed = false, .outcome = .ok, .kind = .diagnostics },
        .{ .tag = .diagnostics, .failed = false, .outcome = .failed, .kind = .diagnostics },
        .{ .tag = .failed, .failed = true, .outcome = .failed, .kind = .diagnostics },
        .{ .tag = .cancelled, .failed = false, .outcome = .interrupted, .kind = .diagnostics },
        .{ .tag = .timeout, .failed = false, .outcome = .timeout, .kind = .diagnostics },
        .{ .tag = .unknown, .failed = false, .outcome = .ok, .kind = .none },
        .{ .tag = .unknown, .failed = true, .outcome = .failed, .kind = .none },
    };
    for (cases) |case| {
        const record = handlers.record_of_check(.{
            .outcome = .{ .tag = case.tag, .count = 7 },
            .result = .{ .text = "report", .failed = case.failed },
        });
        try testing.expectEqual(case.outcome, record.outcome);
        try testing.expectEqual(case.kind, record.check_kind);
        try testing.expectEqual(handlers.Counts{ .failed = 7 }, record.counts);
        try testing.expectEqualStrings("report", record.tail);
    }
    // A report over the limit keeps its first bytes, up to a whole character.
    var long: [handlers.TAIL_BYTES_MAX + 8]u8 = @splat('a');
    @memcpy(long[handlers.TAIL_BYTES_MAX - 1 ..][0..2], "é");
    const cut = handlers.record_of_check(.{
        .outcome = .{ .tag = .clean },
        .result = .{ .text = &long },
    });
    try testing.expectEqual(handlers.TAIL_BYTES_MAX - 1, cut.tail.len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a worker end record takes its status from the report, else the state" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tree = try git_facts.test_repo(arena, testing.io, &tmp);
    const Case = struct {
        state: run_module.State,
        report: run_module.Report,
        status: handlers.WorkerStatus,
        outcome: handlers.Outcome,
    };
    const cases = [_]Case{
        .{ .state = .done, .report = .pass, .status = .pass, .outcome = .ok },
        .{ .state = .done, .report = .issues, .status = .issues, .outcome = .failed },
        .{ .state = .done, .report = .blocked, .status = .blocked, .outcome = .failed },
        .{ .state = .done, .report = .none, .status = .failed, .outcome = .failed },
        .{ .state = .died, .report = .none, .status = .failed, .outcome = .failed },
        .{ .state = .cancelled, .report = .none, .status = .cancelled, .outcome = .interrupted },
    };
    for (cases) |case| {
        const record = try handlers.worker_end(arena, testing.io, .{
            .id = "yw_00000000000000aa",
            .state = case.state,
            .report = case.report,
            .worktree = true,
            .wt_path = tree,
            .started_ms = 1000,
            .ended_ms = 4500,
            .result = "the summary",
        });
        try testing.expectEqual(case.status, record.status);
        try testing.expectEqual(case.outcome, record.outcome);
        try testing.expectEqualStrings("yw_00000000000000aa", record.run);
        try testing.expectEqual(3500, record.duration_ms);
        try testing.expectEqualStrings("the summary", record.tail);
        try testing.expectEqualStrings(tree, record.worktree);
        try testing.expectEqualStrings("ymir/w", record.branch);
        try testing.expectEqual(40, record.tip.len);
        try testing.expect(record.dirty);
    }
    // A run with no checkout has no git facts.
    const bare = try handlers.worker_end(arena, testing.io, .{ .state = .done, .report = .pass });
    try testing.expectEqualStrings("", bare.worktree);
    try testing.expectEqualStrings("", bare.branch);
    try testing.expectEqualStrings("", bare.tip);
    try testing.expect(!bare.dirty);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a bash result with no details is interrupted on a stop, else failed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const of = handlers.record_of_bash;
    const stopped = try of(arena, .{ .text = "interrupted", .failed = true }, true);
    try testing.expectEqual(handlers.Outcome.interrupted, stopped.outcome);
    try testing.expectEqual(handlers.EXIT_NONE, stopped.exit_code);
    const failed = try of(arena, .{ .text = "no shell", .failed = true }, false);
    try testing.expectEqual(handlers.Outcome.failed, failed.outcome);
    try testing.expectEqualStrings("no shell", failed.tail);
    const refused = try of(arena, .{ .text = "Blocked", .refused = true }, false);
    try testing.expectEqual(handlers.Outcome.refused, refused.outcome);
    // A shell that ended did not end the command by itself.
    const ended = try of(arena, .{
        .text = "",
        .details_json = "{\"exit\":0,\"ms\":3,\"shell_ended\":\"signal 9\",\"output\":\"\"}",
    }, false);
    try testing.expectEqual(handlers.Outcome.interrupted, ended.outcome);
    try testing.expectEqual(handlers.EXIT_NONE, ended.exit_code);
    try testing.expectEqual(3, ended.duration_ms);
}
/// The same bash call as a codemode script makes it, under the evaluator's policy check of
/// `gate`: the script's result text and the call that the gate saw.
fn codemode_bash(fixture: *Fixture, recorder: *Recorder) ![]const u8 {
    var nested: NestedPolicy = .{
        .gate = recorder.gate(),
        .call_id = OP,
        .stop = &fixture.no_stop,
        .approval = null,
    };
    const result = try codemode.run(
        testing.allocator,
        fixture.arena_state.allocator(),
        fixture.view.tools(),
        "print(tools.bash{command='touch marker', timeout=600, expect='any'})",
        .{ .stop = &fixture.no_stop, .gate = nested.evaluator_gate() },
    );
    return result.text;
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
// The expected texts come from the codemode route itself: the net must match the script.
test "nets handlers: a denied bash gives the refusal record of the same codemode call" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const args: handlers.BashArgs = .{ .cmd = "touch marker" };
    const approval: seam.Approval = .{
        .call_id = OP,
        .what = "touch marker",
        .refused = "Blocked: ask",
    };
    const answers = [_]seam.GateResult{
        .{ .deny = "Blocked: the rule denies touch" },
        .{ .ask = approval },
    };
    for (answers) |answer| {
        var script_gate: Recorder = .{ .answer = answer };
        const script_text = try codemode_bash(&fixture, &script_gate);
        var net_gate: Recorder = .{ .answer = answer };
        const record = try fixture.bash(net_gate.gate(), null, args);
        try testing.expectEqual(handlers.Outcome.refused, record.outcome);
        try testing.expectEqual(handlers.EXIT_NONE, record.exit_code);
        try testing.expectEqualStrings(script_text, record.tail);
        try testing.expectEqual(1, script_gate.calls);
        try testing.expectEqual(1, net_gate.calls);
        try testing.expectEqualStrings(
            script_gate.args[0..script_gate.args_len],
            net_gate.args[0..net_gate.args_len],
        );
    }
    const tree = try fixture.tmp.dir.openDir(testing.io, "repo/wt", .{});
    defer tree.close(testing.io);
    try testing.expectError(error.FileNotFound, tree.access(testing.io, "marker", .{}));
}
