//! The handlers of a net transition that run an effect, and their typed result records
//! (docs/nets.md, "Handlers"). Each handler passes the policy check of the owner session, runs
//! the route that the codemode call runs (`tools.bash` structured, `check{}`, `start{}`) and
//! returns one `Record`. A guard compares the fields of the record, never a text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const seam = @import("../runner/agent.zig");
const NestedPolicy = @import("../codemode/agent_tool.zig").NestedPolicy;
const catalog = @import("../codemode/catalog.zig");
const bash_tool = @import("../harness/bash.zig");
const run_outcome = @import("../harness/outcome.zig");
const Check = @import("../checks/Check.zig");
const CheckOutcome = @import("../checks/outcome.zig");
const Admission = @import("../sandbox/admission.zig");
const Coordinator = @import("../workers/tools.zig");
const run_module = @import("../workers/run.zig");
const git_facts = @import("../workers/git_facts.zig");
const shell_quote = @import("../codemode/checks_config.zig").shell_quote;

/// The closed set of handlers (docs/nets.md, "The transitions table").
pub const Handler = enum { bash, check, worker, msg, ask_user, wait, timer, lua };

/// How the effect of one operation ended.
pub const Outcome = enum {
    /// The effect ran to its end and passed: exit 0, a clean check, a `pass` report.
    ok,
    /// The effect ran to its end and did not pass.
    failed,
    /// The effect did not end by itself: a stop, a kill, a crash of the host.
    interrupted,
    /// The policy check or the route refused the effect: nothing ran.
    refused,
    /// The time limit of the effect passed.
    timeout,
};

/// What the counts of a record count.
pub const CheckKind = enum {
    /// No counts.
    none,
    /// The check tool: `failed` is the number of diagnostics.
    diagnostics,
    /// A test run: the command's output had a result line.
    tests,
};

pub const Counts = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
};

/// The end of a worker run.
pub const WorkerStatus = enum {
    none,
    /// The start was accepted; the run did not end yet.
    running,
    pass,
    issues,
    blocked,
    /// The run ended without a report.
    failed,
    cancelled,
};

/// The exit code of an effect that did not end by itself.
pub const EXIT_NONE: i64 = -1;
/// The most bytes of `Record.tail` (docs/nets.md, "Limits").
pub const TAIL_BYTES_MAX: u32 = 4096;
pub const TIMEOUT_S_DEFAULT: u32 = 600;
/// The time limit of the shell pool that runs the bash tool.
pub const TIMEOUT_S_MAX: u32 = bash_tool.TIMEOUT_S_MAX;
/// The most continuation bytes of one UTF-8 character.
const CONTINUATION_BYTES_MAX: u32 = 3;

/// The result of one handler call: each field a guard needs. A handler fills the fields that
/// it knows; the others keep their defaults. The texts live in the arena of the call.
pub const Record = struct {
    outcome: Outcome,
    exit_code: i64 = EXIT_NONE,
    check_kind: CheckKind = .none,
    counts: Counts = .{},
    /// The branch of the checkout the effect ran in; "": none or a detached HEAD.
    branch: []const u8 = "",
    /// The HEAD commit of that checkout; "": no repository.
    tip: []const u8 = "",
    /// The checkout has uncommitted files, or git could not tell.
    dirty: bool = false,
    duration_ms: u64 = 0,
    /// The output end of a command, the check report, the refusal or the worker's result; at
    /// most `TAIL_BYTES_MAX` bytes.
    tail: []const u8 = "",
    /// The worker run id; "": none.
    run: []const u8 = "",
    /// The worker run's own checkout; "": it ran in the owner's checkout.
    worktree: []const u8 = "",
    status: WorkerStatus = .none,
};

/// The policy of the owner session, for one handler call.
pub const Policy = struct {
    gate: seam.Gate,
    /// Answers an ask of the policy; null: an ask is a deny.
    asker: ?seam.ApprovalWait = null,
    stop: *const std.atomic.Value(bool),
};

pub const BashArgs = struct {
    cmd: []const u8,
    /// A folder relative to the workspace; "": the workspace.
    cwd: []const u8 = "",
    timeout_s: u32 = TIMEOUT_S_DEFAULT,
};

pub const WorkerArgs = struct {
    task: []const u8,
    /// "": the model of the owner session.
    model: []const u8 = "",
};

const Admit = union(enum) {
    allow,
    refused: []const u8,
    interrupted,
};

/// Runs `args.cmd` as the codemode call `tools.bash({command, timeout}, {structured=true})`
/// runs it: the same policy check, then the bash tool of `tools`. `op` is the operation id: the
/// call id of the check and of the output file.
pub fn bash(
    arena: Allocator,
    io: Io,
    policy: Policy,
    tools: catalog.Catalog,
    workspace: []const u8,
    args: BashArgs,
    op: []const u8,
) Allocator.Error!Record {
    assert(args.cmd.len > 0);
    assert(std.fs.path.isAbsolute(workspace));
    assert(args.timeout_s >= 1 and args.timeout_s <= TIMEOUT_S_MAX);
    const folder = try std.fs.path.resolveAlloc(arena, &.{ workspace, args.cwd });
    if (!inside(workspace, folder))
        return .{ .outcome = .refused, .tail = "bash: cwd is outside the workspace" };
    const command = if (args.cwd.len == 0) args.cmd else try arena.print(
        "cd {s} && {s}",
        .{ try shell_quote(arena, folder), args.cmd },
    );
    const call_args = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = command, .timeout = args.timeout_s },
        .{},
    );
    var nested: Nested = undefined;
    nested.init(policy, op);
    switch (try admit(arena, &nested, "bash", call_args)) {
        .allow => {},
        .refused => |why| return .{ .outcome = .refused, .tail = tail_of(why) },
        .interrupted => return .{ .outcome = .interrupted },
    }
    const options: catalog.StartOptions = .{
        .structured = true,
        .script = true,
        .helper = true,
        .call_id = op,
    };
    const id = tools.start_with("bash", call_args, options, policy.stop) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownTool => return .{ .outcome = .refused, .tail = "bash: no bash tool" },
    };
    const result = try tools.wait(id, arena);
    // A sandbox refusal gets its audit row, as a script's call does.
    const gate = nested.policy.evaluator_gate();
    if (gate.ended) |ended| ended(gate.context, "bash", call_args, result.text);
    var record = try record_of_bash(arena, result, policy.stop.load(.acquire));
    try add_git_facts(arena, io, folder, &record);
    return record;
}

/// The structured details of a bash call (`bash_facts.write_details`), as a script reads them.
const BashDetails = struct {
    exit: i64 = EXIT_NONE,
    ms: u64 = 0,
    killed: ?Killed = null,
    /// Present when the shell itself ended: the command did not end by itself.
    shell_ended: ?[]const u8 = null,
    /// A helper call's output with no trailer.
    output: []const u8 = "",

    const Killed = enum { timeout, cancelled };
};

/// The record of a structured bash result. `stopped`: the stop of the call was set.
pub fn record_of_bash(
    arena: Allocator,
    result: catalog.Result,
    stopped: bool,
) Allocator.Error!Record {
    if (result.refused) return .{ .outcome = .refused, .tail = tail_of(result.text) };
    // No details: the call ended before the command did (a stop, a sandbox refusal).
    if (result.details_json.len == 0) return .{
        .outcome = if (stopped) .interrupted else .failed,
        .tail = tail_of(result.text),
    };
    const details = std.json.parseFromSliceLeaky(BashDetails, arena, result.details_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .outcome = .failed, .tail = tail_of(result.text) },
    };
    var record: Record = .{
        .outcome = if (details.exit == 0) .ok else .failed,
        .exit_code = details.exit,
        .duration_ms = details.ms,
        .tail = tail_of(details.output),
    };
    if (details.killed) |killed| {
        record.outcome = switch (killed) {
            .timeout => .timeout,
            .cancelled => .interrupted,
        };
        record.exit_code = EXIT_NONE;
    } else if (details.shell_ended != null) {
        record.outcome = .interrupted;
        record.exit_code = EXIT_NONE;
    }
    if (run_outcome.Parser.words.parse(details.output)) |counts| {
        record.check_kind = .tests;
        record.counts.passed = counts.passed;
        record.counts.failed = counts.failed;
        record.counts.skipped = counts.skipped;
    }
    return record;
}

/// Runs the check tool on `paths` (empty: the changed files), after the policy check of the
/// call `check {paths}`.
pub fn check(
    arena: Allocator,
    io: Io,
    policy: Policy,
    checker: *const Check,
    admission: *Admission,
    paths: []const []const u8,
    op: []const u8,
) Allocator.Error!Record {
    const call_args = try std.json.Stringify.valueAlloc(arena, .{ .paths = paths }, .{});
    var nested: Nested = undefined;
    nested.init(policy, op);
    switch (try admit(arena, &nested, "check", call_args)) {
        .allow => {},
        .refused => |why| return .{ .outcome = .refused, .tail = tail_of(why) },
        .interrupted => return .{ .outcome = .interrupted },
    }
    const began = Io.Timestamp.now(io, .awake);
    var notes: []const Check.Note = &.{};
    const done = try checker.checked(arena, call_args, false, policy.stop, admission, &notes);
    const elapsed_ns = began.untilNow(io, .awake).nanoseconds;
    var record = record_of_check(done);
    record.duration_ms = @intCast(@divFloor(@max(0, elapsed_ns), std.time.ns_per_ms));
    try add_git_facts(arena, io, checker.root, &record);
    return record;
}

/// Starts a worker run with the request id `op`, after the policy check of the call
/// `start {task, model}`. A repeat of `op` starts nothing (docs/nets.md, decision 11). The
/// record names the run; `worker_end` gives the record of its end.
pub fn worker_start(
    arena: Allocator,
    policy: Policy,
    coordinator: *Coordinator,
    args: WorkerArgs,
    op: []const u8,
) Allocator.Error!Record {
    assert(args.task.len > 0);
    const call_args = try std.json.Stringify.valueAlloc(arena, args, .{});
    var nested: Nested = undefined;
    nested.init(policy, op);
    switch (try admit(arena, &nested, "start", call_args)) {
        .allow => {},
        .refused => |why| return .{ .outcome = .refused, .tail = tail_of(why) },
        .interrupted => return .{ .outcome = .interrupted },
    }
    const started = try coordinator.worker_start(arena, call_args, .{ .request_id = op });
    if (started.refused or started.failed) return .{
        .outcome = if (started.refused) .refused else .failed,
        .tail = head_of(started.text),
    };
    var buffer: [19]u8 = undefined;
    const run = run_module.request_run_id(&buffer, coordinator.caller.id, op);
    return .{ .outcome = .ok, .run = try arena.dupe(u8, run), .status = .running };
}

/// The record of a worker run that ended: its report, its time and the git facts of its
/// checkout.
pub fn worker_end(arena: Allocator, io: Io, run: run_module.Run) Allocator.Error!Record {
    assert(run.state.terminal());
    const status: WorkerStatus = switch (run.report) {
        .pass => .pass,
        .issues => .issues,
        .blocked => .blocked,
        .none => switch (run.state) {
            .cancelled => .cancelled,
            .done, .failed, .died => .failed,
            .queued, .running, .sleeping => unreachable,
        },
    };
    var record: Record = .{
        .outcome = switch (status) {
            .pass => .ok,
            .issues, .blocked, .failed => .failed,
            .cancelled => .interrupted,
            .none, .running => unreachable,
        },
        .status = status,
        .run = run.id,
        .duration_ms = @intCast(@max(0, run.ended_ms - run.started_ms)),
        .tail = head_of(run.result),
    };
    const own = run.worktree and run.wt_path.len > 0;
    if (own) record.worktree = run.wt_path;
    const folder = if (own) run.wt_path else run.cwd;
    try add_git_facts(arena, io, folder, &record);
    return record;
}

/// The record of a check tool result, from its typed outcome.
pub fn record_of_check(done: Check.Checked) Record {
    const tag = done.outcome.tag;
    return .{
        .outcome = switch (tag) {
            .clean => .ok,
            .diagnostics, .failed => .failed,
            // Nothing to check passes; a refusal before any checker ran fails.
            .unknown => if (done.result.failed) .failed else .ok,
            .cancelled => .interrupted,
            .timeout => .timeout,
        },
        .check_kind = switch (tag) {
            .unknown => .none,
            .clean, .diagnostics, .failed, .cancelled, .timeout => .diagnostics,
        },
        .counts = .{ .failed = std.math.lossyCast(u32, done.outcome.count) },
        .tail = head_of(done.result.text),
    };
}

/// The policy check of one handler call: the evaluator's nested policy check of the owner
/// session, the check of a codemode script's call. It lives in the frame of the call.
const Nested = struct {
    policy: NestedPolicy,
    asker: ?seam.ApprovalWait,
    /// The asker answered `stopped`: the call is interrupted, not refused.
    stopped: bool = false,

    fn init(nested: *Nested, policy: Policy, op: []const u8) void {
        nested.* = .{
            .policy = .{
                .gate = policy.gate,
                .call_id = op,
                .stop = policy.stop,
                .approval = null,
            },
            .asker = policy.asker,
        };
        if (policy.asker != null) nested.policy.approval = .{ .context = nested, .wait = wait };
    }

    fn wait(
        context: *anyopaque,
        approval: seam.Approval,
    ) Allocator.Error!seam.ApprovalWait.Outcome {
        const nested: *Nested = @ptrCast(@alignCast(context));
        const asker = nested.asker.?;
        const outcome = try asker.wait(asker.context, approval);
        if (outcome == .stopped) nested.stopped = true;
        return outcome;
    }
};

/// The policy check of one call, as a codemode script's call gets it: a deny refuses, an ask
/// waits for the answer of the asker, and with no asker it refuses with the script's text.
fn admit(
    arena: Allocator,
    nested: *Nested,
    name: []const u8,
    args_json: []const u8,
) Allocator.Error!Admit {
    const gate = nested.policy.evaluator_gate();
    const refused = try gate.check(gate.context, arena, name, args_json, 0);
    if (refused.len == 0) return .allow;
    if (nested.stopped) return .interrupted;
    return .{ .refused = refused };
}

fn add_git_facts(
    arena: Allocator,
    io: Io,
    folder: []const u8,
    record: *Record,
) Allocator.Error!void {
    const facts = (try git_facts.read(arena, io, folder)) orelse return;
    record.branch = facts.branch;
    record.tip = facts.head;
    record.dirty = if (facts.dirty) |count| count > 0 else true;
}

fn inside(workspace: []const u8, folder: []const u8) bool {
    if (!std.mem.startsWith(u8, folder, workspace)) return false;
    if (folder.len == workspace.len) return true;
    return folder[workspace.len] == std.fs.path.sep;
}

/// The last `TAIL_BYTES_MAX` bytes of `text`, from the start of a character.
fn tail_of(text: []const u8) []const u8 {
    if (text.len <= TAIL_BYTES_MAX) return text;
    var start = text.len - TAIL_BYTES_MAX;
    var skipped: u32 = 0;
    while (skipped < CONTINUATION_BYTES_MAX and text[start] & 0xC0 == 0x80) : (skipped += 1) {
        start += 1;
    }
    return text[start..];
}

/// The first `TAIL_BYTES_MAX` bytes of `text`, up to the end of a character.
fn head_of(text: []const u8) []const u8 {
    if (text.len <= TAIL_BYTES_MAX) return text;
    var end: usize = TAIL_BYTES_MAX;
    var skipped: u32 = 0;
    while (skipped < CONTINUATION_BYTES_MAX and text[end] & 0xC0 == 0x80) : (skipped += 1) {
        end -= 1;
    }
    return text[0..end];
}
