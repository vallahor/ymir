//! The handlers of a net transition that run an effect, and their typed result records
//! (docs/workers.md, "Handlers"). Each handler passes the policy check of the owner session, runs
//! the exact codemode/server route (`tools.bash` structured, `check{}`, `start{}`, `msg{}`,
//! `ask_user`, `wait`, engine clock `timer`) and returns a typed result. A guard compares the
//! fields of the record, never a text.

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
const start_scout = @import("../workers/start_scout.zig");
const workers_db = @import("../workers/db.zig");
const worker_status = @import("../workers/status.zig");
const git_facts = @import("../workers/git_facts.zig");
const shell_quote = @import("../codemode/checks_config.zig").shell_quote;
const helpers = @import("../codemode/helpers.zig");
const ask_card = @import("../runner/ask_card.zig");
const clock_module = @import("../clock.zig");
const blocks = @import("blocks.zig");
const engine = @import("engine.zig");

/// The closed set of handlers (docs/workers.md, "The transitions table").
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
/// The most bytes of `Record.tail` (docs/workers.md, "Limits").
pub const TAIL_BYTES_MAX: u32 = 4096;
pub const TIMEOUT_S_DEFAULT: u32 = 600;
/// The time limit of the shell pool that runs the bash tool.
pub const TIMEOUT_S_MAX: u32 = bash_tool.TIMEOUT_S_MAX;
/// The longest timer wait, in seconds (7 days; docs/workers.md, "Handlers").
pub const TIMER_S_MAX: u32 = 604_800;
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

pub const CheckArgs = struct {
    paths: []const []const u8 = &.{},
};

pub const WorkerArgs = struct {
    task: []const u8,
    /// "": the model of the owner session.
    model: []const u8 = "",
    /// The JSON text of the scout recipes, as start{scout=...} takes them; "": none given.
    scout: []const u8 = "",
    /// The reason to skip the scout; "": none given.
    scout_skip: []const u8 = "",
};

pub const MsgArgs = struct {
    text: []const u8,
    /// "" or "parent": the caller's parent (supervisor).
    to: []const u8 = "",
};

pub const AskUserArgs = struct {
    question: []const u8,
    choices: []const []const u8 = &.{},
};

pub const WaitArgs = struct {
    runs: []const []const u8,
};

pub const TimerArgs = struct {
    seconds: f64,
};

/// Typed arguments parsed from `T.run` for any effect handler.
pub const Args = union(enum) {
    bash: BashArgs,
    check: CheckArgs,
    worker: WorkerArgs,
    msg: MsgArgs,
    ask_user: AskUserArgs,
    wait: WaitArgs,
    timer: TimerArgs,
};

/// Why a `T.run` result table is refused before any effect runs.
pub const ArgsRefusal = union(enum) {
    not_table,
    unknown: []const u8,
    bad_value: BadArg,

    pub const BadArg = enum {
        cmd,
        cwd,
        timeout,
        paths,
        task,
        model,
        scout,
        scout_skip,
        text,
        to,
        question,
        choices,
        runs,
        seconds,
    };

    pub fn text(
        refusal: ArgsRefusal,
        arena: Allocator,
        handler: Handler,
    ) Allocator.Error![]const u8 {
        return switch (refusal) {
            .not_table => arena.print("the arguments of {t} must be a table", .{handler}),
            .unknown => |name| arena.print("unknown argument \"{s}\" of {t}", .{ name, handler }),
            .bad_value => |which| switch (which) {
                .cmd => "cmd must be a non-empty string",
                .cwd => "cwd must be a string",
                .timeout => std.fmt.comptimePrint(
                    "timeout must be an integer 1 to {d}",
                    .{TIMEOUT_S_MAX},
                ),
                .paths => "paths must be a list of strings",
                .task => "task must be a non-empty string",
                .model => "model must be a string",
                .scout => "scout must be a list of scout recipes",
                .scout_skip => "scout_skip must be a string",
                .text => "text must be a non-empty string",
                .to => "to must be a string",
                .question => "question must be a non-empty string",
                .choices => "choices must be a list of strings",
                .runs => "runs must be a list of run ids",
                .seconds => std.fmt.comptimePrint(
                    "seconds must be a number 0 to {d}",
                    .{TIMER_S_MAX},
                ),
            },
        };
    }
};

pub const ParsedArgs = union(enum) {
    args: Args,
    refused: ArgsRefusal,
};

/// The delivery state of a sent message (docs/workers.md, "Handlers").
pub const MsgState = enum {
    none,
    queued,
    delivered,
    answered,
    resumed,
    undeliverable,
};

/// The typed result of a `msg` handler call.
pub const MsgResult = struct {
    outcome: Outcome,
    id: i64 = 0,
    state: MsgState = .none,
    tail: []const u8 = "",
};

/// The typed result of an `ask_user` handler call.
pub const AskUserResult = struct {
    outcome: Outcome,
    answer: []const u8 = "",
    tail: []const u8 = "",
};

/// One ended run in a `wait` result.
pub const WaitEntry = struct {
    run: []const u8,
    status: WorkerStatus,
};

/// The typed result of a `wait` handler call.
pub const WaitResult = struct {
    outcome: Outcome,
    ended: []const WaitEntry = &.{},
    tail: []const u8 = "",
};

/// The typed result of a `timer` handler settlement.
pub const TimerResult = struct {
    /// The deadline in seconds since 1970.
    at: i64,
};

/// The typed result of any effect handler, for `res` serialization.
pub const Result = union(enum) {
    record: Record,
    msg: MsgResult,
    ask_user: AskUserResult,
    wait: WaitResult,
    timer: TimerResult,
};

const BashKey = enum { cmd, cwd, timeout };
const CheckKey = enum { paths };
const WorkerKey = enum { task, model, scout, scout_skip };
const MsgKey = enum { text, to };
const AskKey = enum { question, choices };
const WaitKey = enum { runs };
const TimerKey = enum { seconds };

/// Parses and validates `T.run`'s returned table into typed handler arguments. Unknown keys
/// are refused with their name (docs/workers.md, "Handlers").
pub fn parse_args(handler: Handler, returned: blocks.Returned) ParsedArgs {
    assert(handler != .lua);
    if (!returned.is_table or returned.other_keys or returned.not_token != null) {
        return .{ .refused = .not_table };
    }
    return switch (handler) {
        .bash => parse_bash_args(returned.fields),
        .check => parse_check_args(returned.fields),
        .worker => parse_worker_args(returned.fields),
        .msg => parse_msg_args(returned.fields),
        .ask_user => parse_ask_user_args(returned.fields),
        .wait => parse_wait_args(returned.fields),
        .timer => parse_timer_args(returned.fields),
        .lua => unreachable,
    };
}

fn parse_bash_args(fields: []const blocks.Field) ParsedArgs {
    var cmd: ?[]const u8 = null;
    var cwd: []const u8 = "";
    var timeout_s: u32 = TIMEOUT_S_DEFAULT;
    for (fields) |field| {
        const key = std.meta.stringToEnum(BashKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .cmd => cmd = field.string orelse return .{ .refused = .{ .bad_value = .cmd } },
            .cwd => cwd = field.string orelse return .{ .refused = .{ .bad_value = .cwd } },
            .timeout => {
                const n = field.number orelse return .{ .refused = .{ .bad_value = .timeout } };
                const max: f64 = @floatFromInt(TIMEOUT_S_MAX);
                if (!(n >= 1 and n <= max and n == @trunc(n))) {
                    return .{ .refused = .{ .bad_value = .timeout } };
                }
                timeout_s = @intFromFloat(n);
            },
        }
    }
    const given_cmd = cmd orelse return .{ .refused = .{ .bad_value = .cmd } };
    if (given_cmd.len == 0) return .{ .refused = .{ .bad_value = .cmd } };
    return .{ .args = .{ .bash = .{ .cmd = given_cmd, .cwd = cwd, .timeout_s = timeout_s } } };
}

fn parse_check_args(fields: []const blocks.Field) ParsedArgs {
    var paths: []const []const u8 = &.{};
    for (fields) |field| {
        const key = std.meta.stringToEnum(CheckKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .paths => paths = field.string_items orelse
                return .{ .refused = .{ .bad_value = .paths } },
        }
    }
    return .{ .args = .{ .check = .{ .paths = paths } } };
}

fn parse_worker_args(fields: []const blocks.Field) ParsedArgs {
    var task: ?[]const u8 = null;
    var model: []const u8 = "";
    var scout: []const u8 = "";
    var scout_skip: []const u8 = "";
    for (fields) |field| {
        const key = std.meta.stringToEnum(WorkerKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .task => task = field.string orelse return .{ .refused = .{ .bad_value = .task } },
            .model => model = field.string orelse return .{ .refused = .{ .bad_value = .model } },
            .scout => scout = field.json orelse return .{ .refused = .{ .bad_value = .scout } },
            .scout_skip => scout_skip = field.string orelse
                return .{ .refused = .{ .bad_value = .scout_skip } },
        }
    }
    const given_task = task orelse return .{ .refused = .{ .bad_value = .task } };
    if (given_task.len == 0) return .{ .refused = .{ .bad_value = .task } };
    return .{ .args = .{ .worker = .{
        .task = given_task,
        .model = model,
        .scout = scout,
        .scout_skip = scout_skip,
    } } };
}

fn parse_msg_args(fields: []const blocks.Field) ParsedArgs {
    var msg_text: ?[]const u8 = null;
    var to: []const u8 = "";
    for (fields) |field| {
        const key = std.meta.stringToEnum(MsgKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .text => msg_text = field.string orelse return .{ .refused = .{ .bad_value = .text } },
            .to => to = field.string orelse return .{ .refused = .{ .bad_value = .to } },
        }
    }
    const given_text = msg_text orelse return .{ .refused = .{ .bad_value = .text } };
    if (given_text.len == 0) return .{ .refused = .{ .bad_value = .text } };
    return .{ .args = .{ .msg = .{ .text = given_text, .to = to } } };
}

fn parse_ask_user_args(fields: []const blocks.Field) ParsedArgs {
    var question: ?[]const u8 = null;
    var choices: []const []const u8 = &.{};
    for (fields) |field| {
        const key = std.meta.stringToEnum(AskKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .question => question = field.string orelse
                return .{ .refused = .{ .bad_value = .question } },
            .choices => choices = field.string_items orelse
                return .{ .refused = .{ .bad_value = .choices } },
        }
    }
    const given = question orelse return .{ .refused = .{ .bad_value = .question } };
    if (given.len == 0) return .{ .refused = .{ .bad_value = .question } };
    return .{ .args = .{ .ask_user = .{ .question = given, .choices = choices } } };
}

fn parse_wait_args(fields: []const blocks.Field) ParsedArgs {
    var runs: ?[]const []const u8 = null;
    for (fields) |field| {
        const key = std.meta.stringToEnum(WaitKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .runs => runs = field.string_items orelse
                return .{ .refused = .{ .bad_value = .runs } },
        }
    }
    const given = runs orelse return .{ .refused = .{ .bad_value = .runs } };
    for (given) |id| {
        if (id.len == 0) return .{ .refused = .{ .bad_value = .runs } };
    }
    return .{ .args = .{ .wait = .{ .runs = given } } };
}

fn parse_timer_args(fields: []const blocks.Field) ParsedArgs {
    var seconds: ?f64 = null;
    for (fields) |field| {
        const key = std.meta.stringToEnum(TimerKey, field.key) orelse
            return .{ .refused = .{ .unknown = field.key } };
        switch (key) {
            .seconds => seconds = field.number orelse
                return .{ .refused = .{ .bad_value = .seconds } },
        }
    }
    const value = seconds orelse return .{ .refused = .{ .bad_value = .seconds } };
    const max: f64 = @floatFromInt(TIMER_S_MAX);
    if (!(value >= 0 and value <= max)) return .{ .refused = .{ .bad_value = .seconds } };
    return .{ .args = .{ .timer = .{ .seconds = value } } };
}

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
/// call `check {paths}`. `check_mutex` is the session's check lock (`CheckCatalog`): a net
/// drive thread and a turn do not use the checkers and the LSP client at once.
pub fn check(
    arena: Allocator,
    io: Io,
    policy: Policy,
    checker: *const Check,
    check_mutex: *Io.Mutex,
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
    // The same lock as the check tool's catalog route: one check at a time per session.
    check_mutex.lockUncancelable(io);
    const checked = checker.checked(arena, call_args, false, policy.stop, admission, &notes);
    check_mutex.unlock(io);
    const done = try checked;
    const elapsed_ns = began.untilNow(io, .awake).nanoseconds;
    var record = record_of_check(done);
    record.duration_ms = @intCast(@divFloor(@max(0, elapsed_ns), std.time.ns_per_ms));
    try add_git_facts(arena, io, checker.root, &record);
    return record;
}

/// Starts a worker run with the request id `op`, after the policy check of the call
/// `start {task, model}`. A repeat of `op` starts nothing (docs/workers.md, decision 11). The
/// record names the run; `worker_end` gives the record of its end.
pub fn worker_start(
    arena: Allocator,
    policy: Policy,
    coordinator: *Coordinator,
    args: WorkerArgs,
    op: []const u8,
) Allocator.Error!Record {
    assert(args.task.len > 0);
    // The start route needs a scout recipe or a reason to skip it. A net gives its own, which
    // start checks. With neither, start runs the scout of the checkout files the task names;
    // for a task that names none the handler gives its own reason (docs/workers.md, handlers).
    const scout: ?std.json.Value = if (args.scout.len == 0) null else std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        args.scout,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .outcome = .refused, .tail = "scout must be a list of scout recipes" },
    };
    const derived = scout == null and args.scout_skip.len == 0 and
        try start_scout.names_source(arena, coordinator.scout, args.task);
    const scout_skip: ?[]const u8 = if (args.scout_skip.len > 0)
        args.scout_skip
    else if (scout == null and !derived)
        try arena.print("started by the net operation {s}; the task is the brief", .{op})
    else
        null;
    const call_args = try std.json.Stringify.valueAlloc(arena, .{
        .task = args.task,
        .model = args.model,
        .scout = scout,
        .scout_skip = scout_skip,
    }, .{ .emit_null_optional_fields = false });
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
/// Maps a terminal worker run row to the net `WorkerStatus` enum.
pub fn worker_status_of_run(run: run_module.Run) WorkerStatus {
    assert(run.state.terminal());
    return switch (run.report) {
        .pass => .pass,
        .issues => .issues,
        .blocked => .blocked,
        .none => switch (run.state) {
            .cancelled => .cancelled,
            .done, .failed, .died => .failed,
            .queued, .running, .sleeping => unreachable,
        },
    };
}

/// Ends the worker run of operation `op` when it still runs: a net stop cancels its open
/// operations (docs/workers.md, "The whole process"). No run, or an ended one: nothing to do.
pub fn worker_cancel(
    arena: Allocator,
    coordinator: *Coordinator,
    op: []const u8,
) Allocator.Error!void {
    var buffer: [19]u8 = undefined;
    const id = run_module.request_run_id(&buffer, coordinator.caller.id, op);
    const row = workers_db.run_get(coordinator.db, arena, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            std.log.warn("net: the run of {s} was not read for its cancel: {t}", .{ op, err });
            return;
        },
    };
    const found = row orelse return;
    if (found.state.terminal()) return;
    coordinator.cancel_run(arena, id);
}

/// Ends the worker runs of the open worker operations of `run` before a stop: a stop cancels
/// the open operations (docs/workers.md, "The whole process"). A run that already ended: none.
pub fn cancel_open_workers(
    arena: Allocator,
    coordinator: *Coordinator,
    run: *const engine.Run,
) Allocator.Error!void {
    switch (run.state) {
        .stopped, .ended => return,
        .running, .paused, .failed => {},
    }
    for (run.ops.items) |op| {
        if (op.res.len > 0 or run.handler_of(op) != .worker) continue;
        try worker_cancel(arena, coordinator, try run.op_id(arena, op.number));
    }
}

pub fn worker_end(arena: Allocator, io: Io, run: run_module.Run) Allocator.Error!Record {
    assert(run.state.terminal());
    const status: WorkerStatus = worker_status_of_run(run);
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

/// Sends `args.text` through the codemode `msg{}` route with request id `op`, after the
/// policy check of the `msg` call. Default `to` ("" or "parent") goes to the caller's parent.
pub fn msg(
    arena: Allocator,
    policy: Policy,
    coordination: helpers.Coordination,
    args: MsgArgs,
    op: []const u8,
) Allocator.Error!MsgResult {
    assert(args.text.len > 0);
    const DefaultTarget = enum { parent };
    const to = if (args.to.len == 0 or std.meta.stringToEnum(DefaultTarget, args.to) != null)
        ""
    else
        args.to;
    const call_args = try std.json.Stringify.valueAlloc(arena, .{
        .to = to,
        .text = args.text,
        .request_id = op,
    }, .{});
    var nested: Nested = undefined;
    nested.init(policy, op);
    switch (try admit(arena, &nested, "msg", call_args)) {
        .allow => {},
        .refused => |why| return .{ .outcome = .refused, .tail = tail_of(why) },
        .interrupted => return .{ .outcome = .interrupted },
    }
    const result = try coordination.call(
        coordination.context,
        arena,
        .msg,
        call_args,
        policy.stop,
        null,
    );
    const gate = nested.policy.evaluator_gate();
    if (gate.ended) |ended| ended(gate.context, "msg", call_args, result.text);
    return record_of_msg(arena, result, policy.stop.load(.acquire));
}

const MsgDetails = struct {
    resumed: ?[]const u8 = null,
};

/// The typed result of a codemode `msg{}` call.
pub fn record_of_msg(
    arena: Allocator,
    result: catalog.Result,
    stopped: bool,
) Allocator.Error!MsgResult {
    if (result.refused) return .{ .outcome = .refused, .tail = tail_of(result.text) };
    if (result.failed) return .{
        .outcome = if (stopped) .interrupted else .failed,
        .tail = tail_of(result.text),
    };
    if (result.details_json.len > 0) {
        const parsed = std.json.parseFromSliceLeaky(MsgDetails, arena, result.details_json, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => MsgDetails{},
        };
        if (parsed.resumed != null) {
            return .{ .outcome = .ok, .id = 0, .state = .resumed };
        }
    }
    const parsed = parse_msg_receipt(result.text);
    return .{ .outcome = .ok, .id = parsed.id, .state = parsed.state };
}

const MsgReceipt = struct {
    id: i64 = 0,
    state: MsgState = .none,
};

/// Extracts `#<id> to <who>: <state>` from Coordinator's `msg` receipt line.
fn parse_msg_receipt(text: []const u8) MsgReceipt {
    const start = if (std.mem.startsWith(u8, text, "#"))
        @as(usize, 1)
    else if (std.mem.find(u8, text, "\n#")) |pos|
        pos + 2
    else
        return .{};
    var end = start;
    while (end < text.len and std.ascii.isDigit(text[end])) : (end += 1) {}
    if (end == start) return .{};
    const id = std.fmt.parseInt(i64, text[start..end], 10) catch return .{};
    const line_end = std.mem.findScalarPos(u8, text, end, '\n') orelse text.len;
    const rest = text[end..line_end];
    const colon = std.mem.find(u8, rest, ": ") orelse return .{ .id = id };
    const after = rest[colon + 2 ..];
    var word_end: usize = 0;
    while (word_end < after.len and std.ascii.isAlphabetic(after[word_end])) : (word_end += 1) {}
    const state = std.meta.stringToEnum(MsgState, after[0..word_end]) orelse .none;
    return .{ .id = id, .state = state };
}

/// Refusal text returned when a net runs `ask_user` without an attached user card.
pub const ASK_NO_CARD = ask_card.NO_CARD;

const ASK_CARD_OUTCOMES = std.StaticStringMap(Outcome).initComptime(.{
    .{ ask_card.TIMED_OUT, .timeout },
    .{ ask_card.STOPPED, .interrupted },
    .{ ask_card.DISMISSED, .interrupted },
    .{ ask_card.NO_CARD, .refused },
});

const ASK_ANSWER_HEADER = "The user answered:\n";

/// Asks `args.question` (with optional `args.choices`) through the codemode `ask_user` route
/// with request id `op`, after the policy check of `ask_user`.
pub fn ask_user(
    arena: Allocator,
    policy: Policy,
    coordination: helpers.Coordination,
    args: AskUserArgs,
    op: []const u8,
) Allocator.Error!AskUserResult {
    assert(args.question.len > 0);
    const Option = struct { label: []const u8 };
    const Question = struct {
        question: []const u8,
        kind: ask_card.Kind,
        options: []const Option,
    };
    const options = try arena.alloc(Option, args.choices.len);
    for (args.choices, options) |choice, *slot| slot.* = .{ .label = choice };
    const questions = [_]Question{.{
        .question = args.question,
        .kind = if (args.choices.len > 0) .choice else .text,
        .options = options,
    }};
    const call_args = try std.json.Stringify.valueAlloc(arena, .{
        .questions = &questions,
        .request_id = op,
    }, .{});
    var nested: Nested = undefined;
    nested.init(policy, op);
    switch (try admit(arena, &nested, "ask_user", call_args)) {
        .allow => {},
        .refused => |why| return .{ .outcome = .refused, .tail = tail_of(why) },
        .interrupted => return .{ .outcome = .interrupted },
    }
    const result = try coordination.call(
        coordination.context,
        arena,
        .ask_user,
        call_args,
        policy.stop,
        null,
    );
    const gate = nested.policy.evaluator_gate();
    if (gate.ended) |ended| ended(gate.context, "ask_user", call_args, result.text);
    return record_of_ask_user(arena, result, policy.stop.load(.acquire));
}

/// The typed result of a codemode `ask_user` call.
pub fn record_of_ask_user(
    arena: Allocator,
    result: catalog.Result,
    stopped: bool,
) Allocator.Error!AskUserResult {
    if (result.refused) return .{ .outcome = .refused, .tail = tail_of(result.text) };
    if (ASK_CARD_OUTCOMES.get(result.text)) |outcome| {
        return .{ .outcome = outcome, .tail = tail_of(result.text) };
    }
    if (result.failed) return .{
        .outcome = if (stopped) .interrupted else .failed,
        .tail = tail_of(result.text),
    };
    if (!std.mem.startsWith(u8, result.text, ASK_ANSWER_HEADER)) {
        return .{ .outcome = .ok, .answer = result.text };
    }
    const body = result.text[ASK_ANSWER_HEADER.len..];
    const start = if (std.mem.startsWith(u8, body, "A: "))
        @as(usize, 3)
    else if (std.mem.find(u8, body, "\nA: ")) |pos|
        pos + 4
    else
        return .{ .outcome = .ok, .answer = "" };
    const raw = std.mem.trimEnd(u8, body[start..], "\n");
    if (std.mem.find(u8, raw, "\n  ") == null) {
        return .{ .outcome = .ok, .answer = raw };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    var lines = std.mem.splitScalar(u8, raw, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) out.writer.writeByte('\n') catch return error.OutOfMemory;
        const clean = if (!first and std.mem.startsWith(u8, line, "  ")) line[2..] else line;
        out.writer.writeAll(clean) catch return error.OutOfMemory;
        first = false;
    }
    return .{ .outcome = .ok, .answer = out.written() };
}

/// Waits for every run in `args.runs` through the codemode `wait{}` route. `wait` only reads,
/// so it needs no policy gate (docs/workers.md, "Policy").
pub fn wait(
    arena: Allocator,
    policy: Policy,
    coordination: helpers.Coordination,
    args: WaitArgs,
    timeout_s: ?u32,
) Allocator.Error!WaitResult {
    if (policy.stop.load(.acquire)) return .{ .outcome = .interrupted };
    const call_args = if (timeout_s) |seconds|
        try std.json.Stringify.valueAlloc(arena, .{ .ids = args.runs, .seconds = seconds }, .{})
    else
        try std.json.Stringify.valueAlloc(arena, .{ .ids = args.runs }, .{});
    const result = try coordination.call(
        coordination.context,
        arena,
        .wait,
        call_args,
        policy.stop,
        null,
    );
    return record_of_wait(arena, args.runs, result, policy.stop.load(.acquire));
}

const WaitEntryState = enum { ended, timeout, waiting, running };

/// The typed result of a codemode `wait{ids=...}` call, read from its structured details JSON.
pub fn record_of_wait(
    arena: Allocator,
    runs: []const []const u8,
    result: catalog.Result,
    stopped: bool,
) Allocator.Error!WaitResult {
    if (result.refused) return .{ .outcome = .refused, .tail = tail_of(result.text) };
    if (result.failed) return .{
        .outcome = if (stopped) .interrupted else .failed,
        .tail = tail_of(result.text),
    };
    if (runs.len == 0) return .{ .outcome = .ok, .ended = &.{} };
    if (result.details_json.len == 0) return .{
        .outcome = if (stopped) .interrupted else .failed,
        .tail = tail_of(result.text),
    };
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        result.details_json,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .outcome = .failed, .tail = tail_of(result.text) },
    };
    if (root != .object) return .{ .outcome = .failed, .tail = tail_of(result.text) };
    var ended: std.ArrayList(WaitEntry) = .empty;
    var timed_out = false;
    var incomplete = false;
    for (runs) |id| {
        const entry = root.object.get(id) orelse {
            incomplete = true;
            continue;
        };
        if (entry != .object) {
            incomplete = true;
            continue;
        }
        const state_val = entry.object.get("state") orelse {
            incomplete = true;
            continue;
        };
        if (state_val != .string) {
            incomplete = true;
            continue;
        }
        const state = std.meta.stringToEnum(WaitEntryState, state_val.string) orelse {
            incomplete = true;
            continue;
        };
        switch (state) {
            .ended => {
                const resolved = if (entry.object.get("id")) |v|
                    (if (v == .string and v.string.len > 0) v.string else id)
                else
                    id;
                const reason_text = if (entry.object.get("reason")) |v|
                    (if (v == .string) v.string else "")
                else
                    "";
                const reason = std.meta.stringToEnum(worker_status.Reason, reason_text);
                try ended.append(arena, .{
                    .run = resolved,
                    .status = worker_status_of_reason(reason),
                });
            },
            .timeout => timed_out = true,
            .waiting, .running => incomplete = true,
        }
    }
    if (stopped) {
        return .{ .outcome = .interrupted, .ended = ended.items, .tail = tail_of(result.text) };
    }
    if (timed_out) {
        return .{ .outcome = .timeout, .ended = ended.items, .tail = tail_of(result.text) };
    }
    if (incomplete) {
        return .{ .outcome = .interrupted, .ended = ended.items, .tail = tail_of(result.text) };
    }
    return .{ .outcome = .ok, .ended = ended.items };
}

fn worker_status_of_reason(reason: ?worker_status.Reason) WorkerStatus {
    const given = reason orelse return .failed;
    return switch (given) {
        .pass => .pass,
        .issues => .issues,
        .reported_blocked => .blocked,
        .cancelled => .cancelled,
        else => .failed,
    };
}

/// Computes the deadline in milliseconds of a timer started at `now_ms`.
pub fn timer_deadline_ms(now_ms: i64, args: TimerArgs) i64 {
    const max: f64 = @floatFromInt(TIMER_S_MAX);
    assert(args.seconds >= 0 and args.seconds <= max);
    const delta_ms: i64 = @intFromFloat(@round(args.seconds * @as(f64, std.time.ms_per_s)));
    return now_ms + delta_ms;
}

/// The typed result of a timer at `deadline_ms` (seconds since 1970).
pub fn timer_result(deadline_ms: i64) TimerResult {
    return .{ .at = @divFloor(deadline_ms, std.time.ms_per_s) };
}

/// Checks `deadline_ms` against the engine `clock`; non-null when the timer is due.
pub fn timer_due(clock: clock_module.Clock, deadline_ms: i64) ?TimerResult {
    if (clock.wall_ms() < deadline_ms) return null;
    return timer_result(deadline_ms);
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
        if (policy.asker != null) {
            nested.policy.approval = .{ .context = nested, .wait = Nested.wait };
        }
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
    const checked = try gate.check(gate.context, arena, name, args_json, 0);
    if (checked.refused.len == 0) return .allow;
    if (nested.stopped) return .interrupted;
    return .{ .refused = checked.refused };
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
