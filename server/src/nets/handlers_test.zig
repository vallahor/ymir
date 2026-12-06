//! The handlers of a net on the real routes: the bash tool of the harness catalog with a real
//! bash in a private git checkout, the policy seam, and the records of a check and a worker end.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const handlers = @import("handlers.zig");
const blocks = @import("blocks.zig");
const seam = @import("../runner/agent.zig");
const Coordination = @import("../runner/coordination.zig");
const ask_card = @import("../runner/ask_card.zig");
const clock_module = @import("../clock.zig");
const worker_db = @import("../workers/db.zig");
const Harness = @import("../harness/harness.zig");
const harness_catalog = @import("../harness/catalog.zig");
const catalog = @import("../codemode/catalog.zig");
const guard = @import("../sandbox/guard.zig");
const SystemClock = @import("../clock.zig").SystemClock;
const git_facts = @import("../workers/git_facts.zig");
const run_module = @import("../workers/run.zig");
const codemode = @import("../codemode/codemode.zig");
const NestedPolicy = @import("../codemode/agent_tool.zig").NestedPolicy;
const Check = @import("../checks/Check.zig");
const checks_config = @import("../codemode/checks_config.zig");
const Admission = @import("../sandbox/admission.zig");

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
    // skip: requires POSIX (not supported on Windows).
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

/// Runs one net check on its own thread and notes its end.
const CheckThread = struct {
    checker: *const Check,
    check_mutex: *std.Io.Mutex,
    admission: *Admission,
    paths: []const []const u8,
    stop: *const std.atomic.Value(bool),
    started: std.Io.Event = .unset,
    ended: std.atomic.Value(bool) = .init(false),
    outcome: ?handlers.Outcome = null,

    fn run(thread: *CheckThread) void {
        defer thread.ended.store(true, .release);
        thread.started.set(testing.io);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const policy: handlers.Policy = .{ .gate = .none, .asker = null, .stop = thread.stop };
        const record = handlers.check(
            arena_state.allocator(),
            testing.io,
            policy,
            thread.checker,
            thread.check_mutex,
            thread.admission,
            thread.paths,
            OP,
        ) catch |err| switch (err) {
            error.OutOfMemory => return,
        };
        thread.outcome = record.outcome;
    }
};

// no reference test: git -C /Users/vallahor/projects/odin/ymir grep -n net_drive a0301b53d
// -- src (none: the reference has no background net drive thread)
test "nets handlers: a check waits for the session's check lock" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const config: checks_config.Config = .{};
    const checker: Check = .{
        .io = io,
        .clock = fixture.system.clock(),
        .root = fixture.tree,
        .env = &.{"PATH=/usr/bin:/bin"},
        .path_env = "/usr/bin:/bin",
        .guard = PLAIN,
        .gate = .none,
        .checks = &config,
        // A path list over the limit ends the check before it reads the LSP table.
        .lsp_tool = undefined,
    };
    const paths = try arena.alloc([]const u8, 2049);
    for (paths) |*path| path.* = "a.zig";
    var admission: Admission = .{};
    var check_mutex: std.Io.Mutex = .init;
    var thread: CheckThread = .{
        .checker = &checker,
        .check_mutex = &check_mutex,
        .admission = &admission,
        .paths = paths,
        .stop = &fixture.no_stop,
    };
    check_mutex.lockUncancelable(io);
    const spawned = std.Thread.spawn(.{}, CheckThread.run, .{&thread}) catch |err| {
        check_mutex.unlock(io);
        return err;
    };
    try thread.started.waitTimeout(io, .{
        .duration = .{ .clock = .awake, .raw = .fromSeconds(5) },
    });
    // Wait until the worker blocks on check_mutex (contended) or finishes (broken lock).
    var contended = false;
    const yields_max = 1_000_000;
    for (0..yields_max) |_| {
        if (thread.ended.load(.acquire)) break;
        if (check_mutex.state.load(.acquire) == .contended) {
            contended = true;
            break;
        }
        std.Thread.yield() catch |err| std.log.debug("check lock yield: {t}", .{err});
    }
    const ended_while_locked = thread.ended.load(.acquire);
    check_mutex.unlock(io);
    spawned.join();
    try testing.expect(contended);
    try testing.expect(!ended_while_locked);
    try testing.expect(thread.ended.load(.acquire));
    try testing.expectEqual(handlers.Outcome.failed, thread.outcome.?);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: a bash command in a clean subfolder passes with no counts" {
    // skip: requires POSIX (not supported on Windows).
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
    // skip: requires POSIX (not supported on Windows).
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
    // skip: requires POSIX (not supported on Windows).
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
    // skip: requires POSIX (not supported on Windows).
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

test "inbox lane handoff checks the send and link at the returned clean tip" {
    const engine = @import("engine.zig");
    const store = @import("../store/store.zig");
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const gpa = testing.allocator;
    const limit = std.Io.Limit.limited(@import("markdown.zig").FILE_BYTES_MAX);
    const path = "docs/orchestration/examples/inbox-lane.md";
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit);
    const note = try std.Io.Dir.cwd().readFileAlloc(io, "docs/workers.md", arena, limit);
    try fixture.tmp.dir.createDirPath(io, "repo/wt/docs");
    try fixture.tmp.dir.writeFile(io, .{ .sub_path = "repo/wt/docs/workers.md", .data = note });
    const setup = try fixture.bash(.none, null, .{ .cmd = "git add . && " ++
        "git -c user.name=t -c user.email=t@t commit -qm note" });
    try testing.expectEqual(0, setup.exit_code);
    const worker = try handlers.worker_end(arena, io, .{
        .id = "yw_docs",
        .state = .done,
        .report = .pass,
        .result = "Every literal passed.", // The same claim on the negative control.
        .worktree = true,
        .wt_path = fixture.tree,
    });
    try testing.expect(!worker.dirty);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    // NW1: a successful-looking answer with no done{} report must not pass the handoff.
    const refused = try engine.start(gpa, arena, db, "answered", source, &.{.{
        .place = "brief",
        .token = "{task = 'inspect', line = '523'}",
    }}, "owner", 0);
    try testing.expect(refused == .run);
    var answered = refused.run;
    defer answered.deinit(gpa);
    var ops: std.ArrayList(u32) = .empty;
    defer ops.deinit(gpa);
    try testing.expectEqual(.fired, try engine.round(&answered, gpa, db, 0, &ops));
    const missing_report = try handlers.worker_end(arena, io, .{
        .id = "yw_docs",
        .state = .done,
        .reason = .answered,
        .worktree = true,
        .wt_path = fixture.tree,
    });
    const failed = try engine.res_of_record(arena, missing_report);
    const settled = try engine.settle(&answered, gpa, db, ops.items[0], failed, 0);
    try testing.expectEqual(.settled, settled);
    try testing.expectEqual(1, answered.tokens.items.len);
    const expected = try arena.print("{{dirty = false, n = 1, outcome = \"failed\", " ++
        "reason = \"no clean passing tip\", run = \"yw_docs\", status = \"failed\", tip = \"{s}\"}}", .{
        worker.tip,
    });
    try testing.expectEqualStrings(expected, answered.tokens.items[0].text);
    inline for (.{ "523", "999999" }, .{ "verified", "blocked" }, .{ 0, 1 }) |line, place, exit| {
        const token = try arena.print("{{task = 'inspect', line = '{s}'}}", .{line});
        const started = try engine.start(testing.allocator, arena, db, place, source, &.{.{
            .place = "brief",
            .token = token,
        }}, "owner", 0);
        try testing.expect(started == .run);
        var run = started.run;
        defer run.deinit(testing.allocator);
        var began: std.ArrayList(u32) = .empty;
        defer began.deinit(gpa);
        var proof: []const u8 = "";
        for ([_]handlers.Handler{ .worker, .bash }) |handler| {
            try testing.expectEqual(.fired, try engine.round(&run, gpa, db, 0, &began));
            try testing.expectEqual(1, run.ops.items.len);
            const op = run.ops.items[0];
            try testing.expectEqual(handler, run.handler_of(op));
            var record = worker;
            if (handler == .worker) {
                const parsed = try eval_args(arena, handler, op.args);
                try testing.expect(parsed == .args);
                try testing.expectEqualStrings("inspect\nFinish with done{}: use status=\"pass\" " ++
                    "only if criterion 1 passes; otherwise report issues or blocked. " ++
                    "A prose answer is not a report.", parsed.args.worker.task);
            }
            if (handler == .bash) {
                const parsed = try eval_args(arena, handler, op.args);
                try testing.expect(parsed == .args);
                const args = parsed.args.bash;
                try testing.expectEqual(3, std.mem.count(u8, args.cmd, worker.tip));
                record = try fixture.bash(.none, null, args);
                try testing.expectEqual(@as(i64, exit), record.exit_code);
                const cmd = try std.json.Stringify.valueAlloc(arena, args.cmd, .{});
                proof = try arena.print("{{cmd = {s}, exit = {d}, n = 1, " ++
                    "run = \"yw_docs\", tip = \"{s}\"}}", .{ cmd, exit, worker.tip });
            }
            const res = try engine.res_of_record(arena, record);
            const result = try engine.settle(&run, gpa, db, op.number, res, 0);
            try testing.expectEqual(.settled, result);
        }
        try testing.expectEqual(.ended, try engine.round(&run, gpa, db, 0, &began));
        const marking = run.tokens.items;
        try testing.expectEqual(1, marking.len);
        try testing.expectEqualStrings(place, run.net.places[@backingInt(marking[0].place)].name);
        try testing.expectEqualStrings(proof, marking[0].text);
    }
}

test "pinned verifier checks NW1 at two commits without a worker" {
    const engine = @import("engine.zig");
    const store = @import("../store/store.zig");
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena_state.allocator();
    const io = testing.io;
    const gpa = testing.allocator;
    const limit = std.Io.Limit.limited(@import("markdown.zig").FILE_BYTES_MAX);
    const path = "docs/orchestration/examples/pinned-verifier.md";
    const source = try std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit);
    const good = try std.Io.Dir.cwd().readFileAlloc(io, "docs/workers.md", arena, limit);
    const wrong = try std.mem.replaceOwned(u8, arena, good, "tools_test.zig#L523", "wrong.zig#L1");
    try fixture.tmp.dir.createDirPath(io, "repo/wt/docs");
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    var good_tip: []const u8 = "";
    for ([_][]const u8{ good, wrong }, 0..) |note, i| {
        try fixture.tmp.dir.writeFile(io, .{ .sub_path = "repo/wt/docs/workers.md", .data = note });
        const commit = try fixture.bash(.none, null, .{ .cmd = "git add . && " ++
            "git -c user.name=t -c user.email=t@t commit -qm note" });
        try testing.expectEqual(0, commit.exit_code);
        if (i == 0) good_tip = commit.tip;
        for (0..3) |variant| {
            const tip = if (variant == 2) good_tip else commit.tip;
            const token = try arena.print("{{tip = '{s}'}}", .{tip});
            const id = try arena.print("run{d}_{d}", .{ i, variant });
            const started = try engine.start(gpa, arena, db, id, source, &.{.{
                .place = "candidate",
                .token = token,
            }}, "owner", 0);
            try testing.expect(started == .run);
            var run = started.run;
            defer run.deinit(gpa);
            var ops: std.ArrayList(u32) = .empty;
            defer ops.deinit(gpa);
            try testing.expectEqual(.fired, try engine.round(&run, gpa, db, 0, &ops));
            try testing.expectEqual(1, run.ops.items.len);
            const op = run.ops.items[0];
            try testing.expectEqual(.bash, run.handler_of(op));
            const parsed = try eval_args(arena, .bash, op.args);
            try testing.expect(parsed == .args);
            const record = try fixture.bash(.none, null, parsed.args.bash);
            const exit: i64 = if (i == 0 or variant == 2) 0 else 1;
            try testing.expectEqual(exit, record.exit_code);
            try testing.expectEqualStrings(commit.tip, record.tip);
            const actual = try engine.res_of_record(arena, record);
            const res = if (variant == 1) "{tail = 'all checks passed'}" else actual;
            try testing.expectEqual(.settled, try engine.settle(&run, gpa, db, op.number, res, 0));
            try testing.expectEqual(.ended, try engine.round(&run, gpa, db, 0, &ops));
            try testing.expectEqual(1, run.tokens.items.len);
            const result = run.tokens.items[0];
            const place = if (i == 0 and variant != 1) "verified" else "blocked";
            try testing.expectEqualStrings(place, run.net.places[@backingInt(result.place)].name);
            if (variant != 1) {
                const receipt = try arena.print("{{exit = {d}, outcome = \"{t}\", " ++
                    "requested = \"{s}\", tip = \"{s}\"}}", .{
                    exit, record.outcome, tip, record.tip,
                });
                try testing.expectEqualStrings(receipt, result.text);
            }
        }
    }
}

fn eval_args(
    arena: std.mem.Allocator,
    handler: handlers.Handler,
    expr: []const u8,
) !handlers.ParsedArgs {
    const src = try std.mem.concat(arena, u8, &.{ "return ", expr, "\n" });
    const outcome = try blocks.run(testing.allocator, arena, .{ .block = src, .name = "args" });
    return handlers.parse_args(handler, outcome.returned);
}

// no reference test: git grep -n -i 'petri' a0301b53d -- src (0 hits)
// spec: docs/workers.md:541
test "nets handlers: a worker takes scout recipes as JSON and a scout_skip reason" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const scouted = (try eval_args(
        arena,
        .worker,
        "{task = 't', scout = {{path = 'src', queries = {{id = 'h', op = 'symbols'}}}}}",
    )).args.worker;
    try testing.expectEqualStrings(
        "[{\"path\":\"src\",\"queries\":[{\"id\":\"h\",\"op\":\"symbols\"}]}]",
        scouted.scout,
    );
    try testing.expectEqualStrings("", scouted.scout_skip);
    const skipped = (try eval_args(arena, .worker, "{task = 't', scout_skip = 'no files'}"))
        .args.worker;
    try testing.expectEqualStrings("no files", skipped.scout_skip);
    try testing.expectEqualStrings("", skipped.scout);
    const bad_scout = try eval_args(arena, .worker, "{task = 't', scout = 'src'}");
    try testing.expectEqual(.scout, bad_scout.refused.bad_value);
    const bad_skip = try eval_args(arena, .worker, "{task = 't', scout_skip = 3}");
    try testing.expectEqual(.scout_skip, bad_skip.refused.bad_value);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: parse_args validates all 7 effect handlers and refuses unknown arguments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Valid minimal and full arguments for every effect handler.
    const bash_min = (try eval_args(arena, .bash, "{cmd = 'echo ok'}")).args.bash;
    try testing.expectEqualStrings("echo ok", bash_min.cmd);
    try testing.expectEqualStrings("", bash_min.cwd);
    try testing.expectEqual(handlers.TIMEOUT_S_DEFAULT, bash_min.timeout_s);
    const bash_full = (try eval_args(
        arena,
        .bash,
        "{cmd = 'make', cwd = 'sub', timeout = 3600}",
    )).args.bash;
    try testing.expectEqualStrings("make", bash_full.cmd);
    try testing.expectEqualStrings("sub", bash_full.cwd);
    try testing.expectEqual(3600, bash_full.timeout_s);

    const check_empty = (try eval_args(arena, .check, "{}")).args.check;
    try testing.expectEqual(0, check_empty.paths.len);
    const check_paths = (try eval_args(arena, .check, "{paths = {'a.zig', 'b.zig'}}")).args.check;
    try testing.expectEqual(2, check_paths.paths.len);
    try testing.expectEqualStrings("a.zig", check_paths.paths[0]);
    try testing.expectEqualStrings("b.zig", check_paths.paths[1]);

    const worker_full = (try eval_args(
        arena,
        .worker,
        "{task = 'fix bug', model = 'fast'}",
    )).args.worker;
    try testing.expectEqualStrings("fix bug", worker_full.task);
    try testing.expectEqualStrings("fast", worker_full.model);

    const msg_min = (try eval_args(arena, .msg, "{text = 'done'}")).args.msg;
    try testing.expectEqualStrings("done", msg_min.text);
    try testing.expectEqualStrings("", msg_min.to);
    const msg_to = (try eval_args(arena, .msg, "{text = 'hi', to = 'yw_1'}")).args.msg;
    try testing.expectEqualStrings("yw_1", msg_to.to);

    const ask_full = (try eval_args(
        arena,
        .ask_user,
        "{question = 'Ship?', choices = {'yes', 'no'}}",
    )).args.ask_user;
    try testing.expectEqualStrings("Ship?", ask_full.question);
    try testing.expectEqual(2, ask_full.choices.len);
    try testing.expectEqualStrings("no", ask_full.choices[1]);

    const wait_full = (try eval_args(arena, .wait, "{runs = {'yw_a', 'yw_b'}}")).args.wait;
    try testing.expectEqual(2, wait_full.runs.len);
    try testing.expectEqualStrings("yw_a", wait_full.runs[0]);
    try testing.expectEqualStrings("yw_b", wait_full.runs[1]);
    try testing.expectEqual(0, (try eval_args(arena, .wait, "{runs = {}}")).args.wait.runs.len);

    try testing.expectEqual(0.0, (try eval_args(arena, .timer, "{seconds = 0}")).args.timer.seconds);
    try testing.expectEqual(
        604800.0,
        (try eval_args(arena, .timer, "{seconds = 604800}")).args.timer.seconds,
    );

    // Unknown arguments must be refused with their exact name for all 7 handlers.
    const unknown_cases = [_]struct {
        handler: handlers.Handler,
        expr: []const u8,
        bad: []const u8,
        want: []const u8,
    }{
        .{
            .handler = .bash,
            .expr = "{cmd = 'ls', bogus = 1}",
            .bad = "bogus",
            .want = "unknown argument \"bogus\" of bash",
        },
        .{
            .handler = .check,
            .expr = "{paths = {}, extra = true}",
            .bad = "extra",
            .want = "unknown argument \"extra\" of check",
        },
        .{
            .handler = .worker,
            .expr = "{task = 't', prompt = 'x'}",
            .bad = "prompt",
            .want = "unknown argument \"prompt\" of worker",
        },
        .{
            .handler = .msg,
            .expr = "{text = 'hi', urgent = true}",
            .bad = "urgent",
            .want = "unknown argument \"urgent\" of msg",
        },
        .{
            .handler = .ask_user,
            .expr = "{question = 'q', timeout = 5}",
            .bad = "timeout",
            .want = "unknown argument \"timeout\" of ask_user",
        },
        .{
            .handler = .wait,
            .expr = "{runs = {}, ids = {}}",
            .bad = "ids",
            .want = "unknown argument \"ids\" of wait",
        },
        .{
            .handler = .timer,
            .expr = "{seconds = 1, ms = 1000}",
            .bad = "ms",
            .want = "unknown argument \"ms\" of timer",
        },
    };
    for (unknown_cases) |case| {
        const refused = (try eval_args(arena, case.handler, case.expr)).refused;
        try testing.expectEqualStrings(case.bad, refused.unknown);
        try testing.expectEqualStrings(case.want, try refused.text(arena, case.handler));
    }

    // Non-table / positional key refusals and bad field values.
    try testing.expectEqualStrings(
        "the arguments of bash must be a table",
        try (try eval_args(arena, .bash, "42")).refused.text(arena, .bash),
    );
    try testing.expectEqualStrings(
        "the arguments of bash must be a table",
        try (try eval_args(arena, .bash, "{cmd = 'ls', 'pos'}")).refused.text(arena, .bash),
    );
    const bad_cases = [_]struct {
        handler: handlers.Handler,
        expr: []const u8,
        which: handlers.ArgsRefusal.BadArg,
    }{
        .{ .handler = .bash, .expr = "{}", .which = .cmd },
        .{ .handler = .bash, .expr = "{cmd = ''}", .which = .cmd },
        .{ .handler = .bash, .expr = "{cmd = 'ls', cwd = 1}", .which = .cwd },
        .{ .handler = .bash, .expr = "{cmd = 'ls', timeout = 0}", .which = .timeout },
        .{ .handler = .bash, .expr = "{cmd = 'ls', timeout = 3601}", .which = .timeout },
        .{ .handler = .bash, .expr = "{cmd = 'ls', timeout = 1.5}", .which = .timeout },
        .{ .handler = .check, .expr = "{paths = 'a.zig'}", .which = .paths },
        .{ .handler = .check, .expr = "{paths = {1}}", .which = .paths },
        .{ .handler = .worker, .expr = "{}", .which = .task },
        .{ .handler = .worker, .expr = "{task = ''}", .which = .task },
        .{ .handler = .worker, .expr = "{task = 'x', model = 1}", .which = .model },
        .{ .handler = .msg, .expr = "{}", .which = .text },
        .{ .handler = .msg, .expr = "{text = ''}", .which = .text },
        .{ .handler = .msg, .expr = "{text = 'hi', to = 1}", .which = .to },
        .{ .handler = .ask_user, .expr = "{}", .which = .question },
        .{ .handler = .ask_user, .expr = "{question = ''}", .which = .question },
        .{ .handler = .ask_user, .expr = "{question = 'q', choices = 'y'}", .which = .choices },
        .{ .handler = .ask_user, .expr = "{question = 'q', choices = {1}}", .which = .choices },
        .{ .handler = .wait, .expr = "{}", .which = .runs },
        .{ .handler = .wait, .expr = "{runs = 'yw_1'}", .which = .runs },
        .{ .handler = .wait, .expr = "{runs = {1}}", .which = .runs },
        .{ .handler = .timer, .expr = "{}", .which = .seconds },
        .{ .handler = .timer, .expr = "{seconds = -1}", .which = .seconds },
        .{ .handler = .timer, .expr = "{seconds = 604801}", .which = .seconds },
        .{ .handler = .timer, .expr = "{seconds = '5'}", .which = .seconds },
    };
    for (bad_cases) |case| {
        const refused = (try eval_args(arena, case.handler, case.expr)).refused;
        try testing.expectEqual(case.which, refused.bad_value);
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: msg routes through Coordination with policy and request-id dedup" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: clock_module.FakeClock = .{ .wall = 1_000_000 };
    var coordination: Coordination = undefined;
    try coordination.open(gpa, testing.io, clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "yw_net", .session = "s_1", .cwd = "/p", .role = .worker },
    });
    defer coordination.deinit();
    try worker_db.run_put(coordination.db, gpa, &.{
        .id = "yw_net",
        .parent = "sup:s_1",
        .state = .running,
    }, "s_1", null);
    try worker_db.run_put(coordination.db, gpa, &.{
        .id = "yw_peer",
        .parent = "yw_net",
        .state = .running,
    }, "s_1", null);
    var stop: std.atomic.Value(bool) = .init(false);
    var allow: Recorder = .{ .answer = .allow };
    const coord = coordination.helpers();

    // Default `to` goes to parent; same `op` deduplicates to the first mail id.
    const first = try handlers.msg(
        arena,
        .{ .gate = allow.gate(), .stop = &stop },
        coord,
        .{ .text = "ready" },
        "nr_1.1",
    );
    try testing.expectEqual(1, allow.calls);
    try testing.expectEqualStrings("msg", allow.name[0..allow.name_len]);
    try testing.expectEqual(handlers.Outcome.ok, first.outcome);
    try testing.expectEqual(1, first.id);
    try testing.expectEqual(handlers.MsgState.queued, first.state);

    const dup = try handlers.msg(
        arena,
        .{ .gate = allow.gate(), .stop = &stop },
        coord,
        .{ .text = "ready", .to = "parent" },
        "nr_1.1",
    );
    try testing.expectEqual(handlers.Outcome.ok, dup.outcome);
    try testing.expectEqual(1, dup.id);
    try testing.expectEqual(handlers.MsgState.queued, dup.state);

    // Explicit run id sends a new message.
    const to_peer = try handlers.msg(
        arena,
        .{ .gate = allow.gate(), .stop = &stop },
        coord,
        .{ .text = "check this", .to = "yw_peer" },
        "nr_1.2",
    );
    try testing.expectEqual(handlers.Outcome.ok, to_peer.outcome);
    try testing.expectEqual(2, to_peer.id);
    try testing.expectEqual(handlers.MsgState.queued, to_peer.state);

    // Policy deny and ask-stop refuse/interrupt before sending.
    var deny: Recorder = .{ .answer = .{ .deny = "Blocked: msg denied" } };
    const denied = try handlers.msg(
        arena,
        .{ .gate = deny.gate(), .stop = &stop },
        coord,
        .{ .text = "blocked" },
        "nr_1.3",
    );
    try testing.expectEqual(handlers.Outcome.refused, denied.outcome);
    try testing.expectEqualStrings("Blocked: msg denied", denied.tail);

    const approval: seam.Approval = .{
        .call_id = "nr_1.4",
        .what = "msg parent",
        .refused = "Blocked: ask",
    };
    var ask: Recorder = .{ .answer = .{ .ask = approval } };
    var stopped: Answer = .{ .outcome = .stopped };
    const interrupted = try handlers.msg(
        arena,
        .{ .gate = ask.gate(), .asker = stopped.asker(), .stop = &stop },
        coord,
        .{ .text = "ask" },
        "nr_1.4",
    );
    try testing.expectEqual(handlers.Outcome.interrupted, interrupted.outcome);

    // `record_of_msg` maps resumed details and refusal/error receipts.
    const resumed = try handlers.record_of_msg(arena, .{
        .text = "Resumed yw_old",
        .details_json = "{\"resumed\":\"yw_old\"}",
    }, false);
    try testing.expectEqual(handlers.Outcome.ok, resumed.outcome);
    try testing.expectEqual(handlers.MsgState.resumed, resumed.state);
    const undeliv = try handlers.record_of_msg(arena, .{
        .text = "Sent to yw_x:\n#9 to yw_x: undeliverable (stopped)\n",
    }, false);
    try testing.expectEqual(handlers.Outcome.ok, undeliv.outcome);
    try testing.expectEqual(9, undeliv.id);
    try testing.expectEqual(handlers.MsgState.undeliverable, undeliv.state);
}

const CardResponder = struct {
    card: *ask_card.Card,
    reply: ?[]const u8,
    seen_question: bool = false,
    seen_choice: bool = false,

    fn run(self: *CardResponder) void {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var rounds: u32 = 0;
        while (rounds < 200) : (rounds += 1) {
            const posted = self.card.take_posted(arena) catch return;
            if (posted) |text| {
                self.seen_question = std.mem.find(u8, text, "Pick one?") != null;
                self.seen_choice = std.mem.find(u8, text, "beta") != null;
                self.card.resolve(self.reply) catch return;
                return;
            }
            self.card.io.sleep(.fromMilliseconds(5), .awake) catch return;
        }
    }
};

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: ask_user routes through Coordination with live card, dedup and outcomes" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: clock_module.FakeClock = .{ .wall = 1_000_000 };
    var coordination: Coordination = undefined;
    try coordination.open(gpa, testing.io, clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = "/p" },
    });
    defer coordination.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    const coord = coordination.helpers();

    // Without a card, ask_user is refused with NO_CARD.
    const no_card = try handlers.ask_user(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .question = "Name?" },
        "nr_2.0",
    );
    try testing.expectEqual(handlers.Outcome.refused, no_card.outcome);
    try testing.expectEqualStrings(ask_card.NO_CARD, no_card.tail);

    // Policy deny refuses before touching the card.
    var deny: Recorder = .{ .answer = .{ .deny = "Blocked: no ask" } };
    const denied = try handlers.ask_user(
        arena,
        .{ .gate = deny.gate(), .stop = &stop },
        coord,
        .{ .question = "Name?" },
        "nr_2.deny",
    );
    try testing.expectEqual(handlers.Outcome.refused, denied.outcome);
    try testing.expectEqualStrings("Blocked: no ask", denied.tail);

    // Live card: answered with choice, then deduplicated on repeat `op` even without a card.
    var card: ask_card.Card = .init(gpa, testing.io);
    defer card.deinit();
    coordination.ask_card = &card;
    var responder: CardResponder = .{
        .card = &card,
        .reply = "{\"answers\":[{\"picked\":[1],\"text\":\"\"}]}",
    };
    const thread = try std.Thread.spawn(.{}, CardResponder.run, .{&responder});
    const answered = try handlers.ask_user(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .question = "Pick one?", .choices = &.{ "alpha", "beta" } },
        "nr_2.1",
    );
    thread.join();
    try testing.expect(responder.seen_question);
    try testing.expect(responder.seen_choice);
    try testing.expectEqual(handlers.Outcome.ok, answered.outcome);
    try testing.expectEqualStrings("beta", answered.answer);

    // Detach card: same op returns cached answer via Coordination's request_id store.
    coordination.ask_card = null;
    const deduped = try handlers.ask_user(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .question = "Pick one?", .choices = &.{ "alpha", "beta" } },
        "nr_2.1",
    );
    try testing.expectEqual(handlers.Outcome.ok, deduped.outcome);
    try testing.expectEqualStrings("beta", deduped.answer);

    // Dismissed card returns interrupted with DISMISSED text.
    coordination.ask_card = &card;
    var dismisser: CardResponder = .{ .card = &card, .reply = null };
    const thread2 = try std.Thread.spawn(.{}, CardResponder.run, .{&dismisser});
    const dismissed = try handlers.ask_user(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .question = "Pick one?" },
        "nr_2.2",
    );
    thread2.join();
    try testing.expectEqual(handlers.Outcome.interrupted, dismissed.outcome);
    try testing.expectEqualStrings(ask_card.DISMISSED, dismissed.tail);

    // `record_of_ask_user` handles multi-line answers, timeout and stopped text.
    const multi = try handlers.record_of_ask_user(arena, .{
        .text = "The user answered:\nQ: Why?\nA: first\n  second\n",
    }, false);
    try testing.expectEqual(handlers.Outcome.ok, multi.outcome);
    try testing.expectEqualStrings("first\nsecond", multi.answer);
    const timed = try handlers.record_of_ask_user(arena, .{ .text = ask_card.TIMED_OUT }, false);
    try testing.expectEqual(handlers.Outcome.timeout, timed.outcome);
    const stopped_res = try handlers.record_of_ask_user(arena, .{ .text = ask_card.STOPPED }, true);
    try testing.expectEqual(handlers.Outcome.interrupted, stopped_res.outcome);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: wait routes through Coordination and maps every worker status" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: clock_module.FakeClock = .{ .wall = 1_000_000 };
    var coordination: Coordination = undefined;
    try coordination.open(gpa, testing.io, clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = "/p" },
    });
    defer coordination.deinit();
    const rows = [_]struct {
        id: []const u8,
        state: run_module.State,
        report: run_module.Report,
        want: handlers.WorkerStatus,
    }{
        .{ .id = "yw_pass", .state = .done, .report = .pass, .want = .pass },
        .{ .id = "yw_issues", .state = .done, .report = .issues, .want = .issues },
        .{ .id = "yw_blocked", .state = .done, .report = .blocked, .want = .blocked },
        .{ .id = "yw_cancel", .state = .cancelled, .report = .none, .want = .cancelled },
        .{ .id = "yw_died", .state = .died, .report = .none, .want = .failed },
    };
    for (rows) |row| {
        try worker_db.run_put(coordination.db, gpa, &.{
            .id = row.id,
            .parent = "sup:s_1",
            .state = row.state,
            .report = row.report,
        }, "s_1", null);
    }
    var stop: std.atomic.Value(bool) = .init(false);
    const coord = coordination.helpers();
    const ids = [_][]const u8{ "yw_pass", "yw_issues", "yw_blocked", "yw_cancel", "yw_died" };
    const waited = try handlers.wait(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .runs = &ids },
        1,
    );
    try testing.expectEqual(handlers.Outcome.ok, waited.outcome);
    try testing.expectEqual(rows.len, waited.ended.len);
    for (rows, waited.ended) |row, entry| {
        try testing.expectEqualStrings(row.id, entry.run);
        try testing.expectEqual(row.want, entry.status);
    }

    // Empty run list succeeds with empty ended list.
    const empty = try handlers.wait(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .runs = &.{} },
        1,
    );
    try testing.expectEqual(handlers.Outcome.ok, empty.outcome);
    try testing.expectEqual(0, empty.ended.len);

    // Unknown run id fails with the coordinator's message.
    const missing = try handlers.wait(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .runs = &.{"yw_missing"} },
        1,
    );
    try testing.expectEqual(handlers.Outcome.failed, missing.outcome);
    try testing.expect(std.mem.find(u8, missing.tail, "yw_missing") != null);

    // Stopped flag interrupts before calling.
    stop.store(true, .release);
    const stopped = try handlers.wait(
        arena,
        .{ .gate = .none, .stop = &stop },
        coord,
        .{ .runs = &.{"yw_pass"} },
        1,
    );
    try testing.expectEqual(handlers.Outcome.interrupted, stopped.outcome);

    // `record_of_wait` maps timeout and incomplete states.
    const timed = try handlers.record_of_wait(arena, &.{"yw_a"}, .{
        .text = "timed out",
        .details_json = "{\"yw_a\":{\"id\":\"yw_a\",\"state\":\"timeout\"}}",
    }, false);
    try testing.expectEqual(handlers.Outcome.timeout, timed.outcome);
    try testing.expectEqual(0, timed.ended.len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets handlers: timer computes deadline and settles on the engine clock" {
    var clock: clock_module.FakeClock = .{ .wall = 1_700_000_000_000 };
    const clk = clock.clock();
    const deadline = handlers.timer_deadline_ms(clk.wall_ms(), .{ .seconds = 2.5 });
    try testing.expectEqual(1_700_000_002_500, deadline);
    clock.wall = deadline - 1;
    try testing.expectEqual(@as(?handlers.TimerResult, null), handlers.timer_due(clk, deadline));
    clock.wall = deadline;
    const due = handlers.timer_due(clk, deadline).?;
    try testing.expectEqual(1_700_000_002, due.at);
    const zero = handlers.timer_deadline_ms(clk.wall_ms(), .{ .seconds = 0 });
    try testing.expectEqual(1_700_000_002, handlers.timer_due(clk, zero).?.at);
}
