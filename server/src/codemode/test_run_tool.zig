//! The host tool test_run: the data side of tests{} and headless{}. Action `command` gives the
//! shell command of the project's runner (checks.json "runners"), which the script runs with
//! run{} (its lock, time limit and cancel); action `parse` reads that run's log and gives
//! the report as JSON; action `runners` gives each runner's bare command and the gate list
//! (steps{}, gate{}). A script calls it; the model's tool list does not hold it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const catalog_module = @import("catalog.zig");
const checks_config = @import("checks_config.zig");
const lua_parsers = @import("lua_parsers.zig");
const test_report = @import("test_report.zig");
const test_parsers = @import("test_parsers.zig");
const test_context = @import("test_context.zig");
const helpers = @import("helpers.zig");
const red_green = @import("../subagent/red_green.zig");
const SpecTests = @import("SpecTests.zig");
const spill_module = @import("../harness/spill.zig");
const Harness = @import("../harness/harness.zig");
const TestReuse = Harness.TestReuse;
const Finder = @import("../scout/finder.zig");

pub const NAME = "test_run";

pub const DESCRIPTION = "Data side of the tests{} and headless{} helpers: action command gives " ++
    "{command, log, timeout} for the project's runner (checks.json runners); action parse " ++
    "reads that log and returns the report JSON; action runners gives each runner's bare " ++
    "command and the checks.json gate list (steps{}, gate{}). Use the helpers.";

pub const SCHEMA = "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{\"action\":" ++
    "{\"type\":\"string\",\"enum\":[\"command\",\"parse\",\"runners\"]},\"kind\":{\"type\":" ++
    "\"string\",\"enum\":[\"tests\",\"headless\"]},\"args\":{\"type\":\"array\",\"items\":" ++
    "{\"type\":\"string\"},\"description\":\"packages or scripts\"},\"names\":{\"type\":" ++
    "\"array\",\"items\":{\"type\":\"string\"},\"description\":\"test names\"},\"seconds\":" ++
    "{\"type\":\"integer\"},\"log\":{\"type\":\"string\",\"description\":\"parse: the " ++
    "command's log\"},\"stopped\":{\"type\":\"string\",\"description\":\"parse: the " ++
    "command's error when it timed out or was cancelled\"}}}";

/// Listed: a script may call test_run{}; only the codemode catalog has it. Not a read: a
/// command call can take the speculative run's job.
pub const TOOL: catalog_module.Tool = .{
    .name = NAME,
    .description = DESCRIPTION,
    .schema_json = SCHEMA,
    .effect = .process,
};

/// The time limit of a runner command with no seconds and no runner timeout.
pub const TESTS_TIMEOUT_S: i64 = 1800;
pub const HEADLESS_TIMEOUT_S: i64 = 900;

pub const NOT_JSON = "test_run: the arguments are not JSON";
pub const KIND_REFUSAL = "test_run: kind is \"tests\" or \"headless\"";

pub const ACTION_REFUSAL = "test_run: action is \"command\" or \"parse\"";
pub const NO_LOG_FOLDER = "test_run: no private folder for the log";
pub const NOT_A_LOG = "test_run: log is not a test_run log";

const Action = enum { runners, command, parse };

/// What one call reads: the session's checks (read again from their files), its spill folder
/// and its speculative tests{}.
pub const Context = struct {
    io: std.Io,
    checks: checks_config.Config,
    /// The session's private spill folder; "": none.
    log_dir: []const u8,
    /// The session's speculative tests{}; null: none.
    spec: ?SpecTests.Link = null,
    /// The project's root: parse resolves paths and reads sources under it; "": none.
    root: []const u8 = "",
    /// The catalog below this tool: a cached pass runs its check tool. Null: no check.
    inner: ?catalog_module.Catalog = null,
    /// The call's stop, for the check call.
    stop: ?*const std.atomic.Value(bool) = null,
    /// The subagent's coordination: parse records each run for red-green evidence.
    coordination: ?helpers.Coordination = null,
    /// Set only on the helper route, not on an explicit test_run command or parse.
    reuse: ?*Harness = null,
    origin: TestReuse.Origin = .{ .call = "" },
    /// The session's definition finder: parse reads the frames' definitions from its syntax
    /// trees. Null: the line guesses.
    finder: ?Finder = null,
};

const Fields = ?std.json.ObjectMap;

/// One test_run call with `args_json`. The result text is the JSON answer; a refusal fails with
/// its text.
pub fn call(
    arena: Allocator,
    context: Context,
    args_json: []const u8,
) Allocator.Error!catalog_module.Result {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, args_json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return refused(NOT_JSON),
        };
    const fields: Fields = switch (parsed) {
        .object => |object| object,
        else => null,
    };
    const action = std.meta.stringToEnum(Action, text_of(fields, "action"));
    const kind = std.meta.stringToEnum(checks_config.Kind, text_of(fields, "kind"));
    // A tests command call, whatever its answer: the edits before it need no speculative run.
    if (context.spec) |link| {
        if (action == .command and kind == .tests) link.state.note_tested(link.io);
    }
    const checks = try context.checks.reread(arena);
    if (action == .runners) return .{ .text = try runners_json(arena, checks) };
    const k = kind orelse return refused(KIND_REFUSAL);
    const r = (try checks.resolve_runner(arena, k)) orelse return refused(try arena.print(
        "test_run: the project has no {s} runner in .ymir/checks.json: run the project's own " ++
            "test command with bash. A runner can be added there{s} (formats: {s}).",
        .{
            @tagName(k),
            if (k == .tests) try checks.example(arena) else "",
            try lua_parsers.format_names(arena, checks.parsers),
        },
    ));
    const format = format_of(k, r);
    if (std.meta.stringToEnum(test_report.Format, format) == null and
        checks.parser(format) == null)
    {
        return refused(try arena.print("test_run: runner {t}: unknown format {s} ({s})", .{
            k,
            try quoted(arena, format),
            try lua_parsers.format_names(arena, checks.parsers),
        }));
    }
    const items = try list_of(arena, fields, "args");
    const project_root = if (context.root.len > 0) context.root else checks.launch;
    // A package named as its path is the same package: "src/agent/" with dirs ["src/{arg}"].
    // For Zig `zig build {args}` runners, resolve friendly short aliases (`app` -> `test_app`)
    // only when `test_<name>` exists in `build.zig`.
    if (k == .tests and items.len > 0) {
        const zig_steps: []const []const u8 = if (project_root.len > 0 and
            checks_config.is_zig_build_args_runner(r))
            try checks_config.discover_zig_steps(arena, context.io, project_root)
        else
            &.{};
        for (items) |*item| {
            item.* = runner_item(r.dirs, item.*);
            if (zig_steps.len > 0) {
                item.* = try checks_config.resolve_zig_package(arena, zig_steps, item.*);
            }
        }
    }
    const names = try list_of(arena, fields, "names");
    const a = action orelse return refused(ACTION_REFUSAL);
    const args: ParseArgs = .{
        .kind = k,
        .format = format,
        .runner = r,
        .parsers = checks.parsers,
        .log = text_of(fields, "log"),
        .items = items,
        .names = names,
        .command = try checks_config.words(arena, r, items, names),
        .stopped = text_of(fields, "stopped"),
    };
    return switch (a) {
        .runners => .{ .text = try runners_json(arena, checks) },
        .command => command(arena, context, args, int_of(fields, "seconds")),
        .parse => parse(arena, context, args),
    };
}

/// The runner's shell command for `items` and `names`: its output goes to a new log in the
/// spill folder, its exit to the log's `.rc`. A tests command takes the speculative run of the
/// same command on the same tree.
fn command(
    arena: Allocator,
    context: Context,
    args: ParseArgs,
    seconds: i64,
) Allocator.Error!catalog_module.Result {
    const kind = args.kind;
    if (context.log_dir.len == 0) return refused(NO_LOG_FOLDER);
    var spill: spill_module.Spill = .{ .io = context.io, .dir = context.log_dir };
    const log = (try spill.path(arena, @tagName(kind))) orelse return refused(NO_LOG_FOLDER);
    // The empty log (0600, its folder made) before the shell writes it: the redirect keeps it.
    if (!try spill.write_at(arena, log, "")) std.log.debug("test_run: no log file {s}", .{log});
    var timeout: i64 = seconds;
    if (timeout <= 0) timeout = args.runner.timeout_s;
    if (timeout <= 0) timeout = switch (kind) {
        .tests => TESTS_TIMEOUT_S,
        .headless => HEADLESS_TIMEOUT_S,
    };
    const key = args.command;
    var shell: []const u8 = try arena.print("{s} > {s} 2>&1; echo $? > {s}", .{
        key,
        try checks_config.shell_quote(arena, log),
        try checks_config.shell_quote(arena, try arena.print("{s}.rc", .{log})),
    });
    if (kind == .tests) {
        var claim: ?SpecTests.Claim = null;
        if (context.spec) |link| {
            claim = try SpecTests.claim_log(link, arena, key, log, shell);
            if (claim) |claimed| shell = claimed.shell;
            if (link.on) try link.state.set_last(link.gpa, link.io, key, timeout);
        }
        if (context.reuse) |harness| {
            try expect_log(arena, harness, &args, log, shell, claim);
        }
    }
    assert(timeout > 0);
    const answer = "{{\"command\":{s},\"log\":{s},\"timeout\":{d},\"key\":{s}}}";
    return .{ .text = try arena.print(answer, .{
        try quoted(arena, shell),
        try quoted(arena, log),
        timeout,
        try quoted(arena, key),
    }) };
}

fn expect_log(
    arena: Allocator,
    harness: *Harness,
    args: *const ParseArgs,
    log: []const u8,
    shell: []const u8,
    claim: ?SpecTests.Claim,
) Allocator.Error!void {
    const reuse = if (claim) |claimed| claimed.reuse else null;
    if (claim != null and reuse == null) return;
    var print_opt: ?@import("../agent/tree_print.zig").Print = null;
    const stamp = if (reuse) |proof| proof.stamp else blk: {
        const both = try harness.test_stamp_and_print(arena, harness.context.root);
        print_opt = both.print;
        break :blk both.stamp orelse return;
    };
    const io = harness.context.io;
    const query = try reuse_query(arena, args);
    const cache = &harness.test_reuse;
    try cache.expect_log(harness.gpa, io, .{
        .log = TestReuse.key(log),
        .shell = TestReuse.key(shell),
        .key = query.key,
        .stamp = stamp,
        .print = print_opt,
        .cwd_key = TestReuse.key(harness.context.root),
        .spec_job = if (reuse) |proof| proof.job else null,
        // A claim must collect its job's result, not answer from an earlier pass.
        .hit = if (claim == null) try cache.lookup(arena, io, .helper, stamp, query) else null,
    });
}

/// The bytes of a log that parse reads.
const LOG_BYTES_MAX: u32 = 64 * 1024 * 1024;
/// The bytes of an exit file that parse reads.
const RC_BYTES_MAX: u32 = 64;

/// What parse reads besides the log's files.
const ParseArgs = struct {
    kind: checks_config.Kind,
    format: []const u8,
    runner: *const checks_config.Runner,
    parsers: []const checks_config.Parser,
    /// The log of a command action: its `.rc` holds the exit.
    log: []const u8,
    /// The packages or scripts, each as the runner names it.
    items: []const []const u8,
    /// The test name filter.
    names: []const []const u8,
    /// The runner's words: the not_ran text names them.
    command: []const u8,
    /// The bash call's error when the run did not end by itself ("... timed out after N s").
    stopped: []const u8,
};

/// The word for a log that cannot be read, as the reference reader names its error: a general
/// error by its name, any other error by its errno name.
fn read_error_word(err: std.Io.Dir.ReadFileAllocError) []const u8 {
    return switch (err) {
        error.FileNotFound => "Not_Exist",
        error.AccessDenied, error.PermissionDenied => "Permission_Denied",
        error.IsDir => "EISDIR",
        error.NotDir => "ENOTDIR",
        error.NameTooLong => "ENAMETOOLONG",
        error.SymLinkLoop => "ELOOP",
        error.StreamTooLong => "EFBIG",
        error.OutOfMemory => "ENOMEM",
        else => "EIO",
    };
}

/// The report of the run whose log is `args.log` as JSON: only a log of this session's spill
/// folder. A log with no exit file is a run that did not end by itself.
fn parse(
    arena: Allocator,
    context: Context,
    args: ParseArgs,
) Allocator.Error!catalog_module.Result {
    if (!is_log_of(context.log_dir, args.log)) return refused(NOT_A_LOG);
    const ticket = if (context.reuse) |harness| try harness.test_reuse.take_log(
        arena,
        context.io,
        args.log,
    ) else null;
    if (ticket) |pending| if (pending.hit) |hit| {
        if (args.stopped.len == 0) return .{ .text = try replay_report(arena, hit) };
    };
    const cwd = std.Io.Dir.cwd();
    const limit: std.Io.Limit = .limited(LOG_BYTES_MAX);
    const output = cwd.readFileAlloc(context.io, args.log, arena, limit) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |e| return refused(
                try arena.print("test_run: {s}: {s}", .{ args.log, read_error_word(e) }),
            ),
        };
    var exit_code: i64 = -1;
    var timed_out = true;
    const rc_path = try arena.print("{s}.rc", .{args.log});
    if (cwd.readFileAlloc(context.io, rc_path, arena, .limited(RC_BYTES_MAX))) |rc| {
        const digits = std.mem.trim(u8, rc, " \t\r\n");
        if (std.fmt.parseInt(i64, digits, 10)) |n| {
            exit_code = n;
            timed_out = false;
        } else |_| {}
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {}, // no exit file: the run did not end by itself
    }
    var input = output;
    const r = args.runner;
    if (std.mem.eql(u8, args.format, "junit") and r.report.len > 0) {
        const path = if (std.fs.path.isAbsolute(r.report))
            r.report
        else
            try arena.print("{s}/{s}", .{ context.root, r.report });
        if (cwd.readFileAlloc(context.io, path, arena, limit)) |x| {
            input = x;
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {}, // no report file: the log is the input
        }
    }
    const format = std.meta.stringToEnum(test_report.Format, args.format);
    const zig_build = args.kind == .tests and format == .lines and
        test_parsers.has_zig_build_counts(input);
    var report = if (zig_build)
        try test_report.parse(arena, .zig, input)
    else
        try lua_parsers.parse(arena, args.parsers, args.format, input, .{ .io = context.io });
    if (timed_out) report.timed_out = true;
    const root = context.root;
    if (args.kind == .headless) try test_context.headless_enrich(arena, context.io, root, &report);
    // Without a project root there is no project side: the parser's own frames stay.
    if (root.len > 0) {
        const real_root = cwd.realPathFileAlloc(context.io, root, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => root,
        };
        const items = args.items;
        try test_context.resolve_paths(arena, context.io, root, real_root, &report, r.dirs, items);
        const failures = try arena.dupe(test_report.Failure, report.failures);
        try test_context.enrich(
            arena,
            context.io,
            root,
            real_root,
            r.dirs,
            items,
            context.finder,
            failures,
        );
        try test_context.add_commits(arena, context.io, root, failures);
        report.failures = failures;
    }
    if (args.kind == .tests and report.cached > 0) {
        const cached = if (report.cached_items.len > 0) report.cached_items else args.items;
        try cached_check(arena, context, r.dirs, cached, &report);
    }
    if (exit_code != 0 and report.failed == 0 and report.failures.len == 0) {
        const cause: []const u8 = if (!timed_out)
            ""
        else if (std.mem.find(u8, args.stopped, "timed out") != null)
            test_report.TIMED_OUT
        else
            test_report.INTERRUPTED;
        report = try test_report.without_result(
            arena,
            report,
            args.kind,
            exit_code,
            cause,
            args.command,
            output,
        );
    }
    const odin = std.meta.stringToEnum(test_report.Format, args.format) == .odin;
    if (args.kind == .tests and odin) {
        try test_context.runs_check(
            arena,
            context.io,
            root,
            r.dirs,
            args.items,
            args.names,
            exit_code,
            &report,
        );
    }
    const ok = exit_code == 0 and report.failed == 0 and report.failures.len == 0;
    // A filter that matched no test ran nothing: no red of it.
    var no_match = false;
    for (report.failures) |f| {
        if (std.mem.eql(u8, f.name, test_report.NO_MATCH)) no_match = true;
    }
    if (!no_match) try test_record(arena, context, args, report, ok, exit_code);
    const project_root = if (root.len > 0) root else context.checks.launch;
    var extras: ReportExtras = .{};
    if (!ok) {
        if (args.kind == .tests and project_root.len > 0) {
            if (checks_config.missing_zig_step(output)) |missing| {
                extras.hint = try checks_config.missing_step_hint(
                    arena,
                    context.io,
                    project_root,
                    args.runner,
                    missing,
                );
            }
        }
        if (project_root.len > 0 and report.failures.len > 0 and extras.hint.len == 0) {
            extras.snippets = try test_report.snippets_for(
                arena,
                context.io,
                project_root,
                report,
                test_report.FAILURES_SHOWN_MAX,
            );
        }
    } else if (args.kind == .tests and args.items.len == 0 and project_root.len > 0) {
        extras.hint = try checks_config.ui_only_changes_note(
            arena,
            context.io,
            project_root,
            args.runner,
        );
    }
    const result = try report_json_with(arena, report, ok, args.kind, args.log, exit_code, extras);
    if (ticket) |pending| {
        if (ok and args.stopped.len == 0 and !report.timed_out and report.not_ran.len == 0) {
            try save_pass(arena, context, &args, pending, report, result);
        }
    }
    return .{ .text = result };
}

fn reuse_query(arena: Allocator, args: *const ParseArgs) Allocator.Error!TestReuse.Query {
    const command_key = TestReuse.key(try std.json.Stringify.valueAlloc(arena, .{
        .command = args.command,
        .items = args.items,
        .names = args.names,
        .format = args.format,
        .parsers = args.parsers,
        .dirs = args.runner.dirs,
        .report = args.runner.report,
    }, .{}));
    var filters_names = false;
    for (args.runner.run) |word| {
        if (std.mem.find(u8, word, "{names}") != null) filters_names = true;
    }
    for (args.runner.env) |pair| {
        if (std.mem.find(u8, pair.value, "{names}") != null) filters_names = true;
    }
    if (!filters_names) return .{ .key = command_key };
    const runner = TestReuse.key(try std.json.Stringify.valueAlloc(arena, .{
        .runner = args.runner.*,
        .format = args.format,
        .parsers = args.parsers,
    }, .{}));
    return .{ .key = command_key, .scope = .{
        .runner = runner,
        .packages = args.items,
        .names = args.names,
    } };
}

fn save_pass(
    arena: Allocator,
    context: Context,
    args: *const ParseArgs,
    pending: TestReuse.Pending,
    report: test_report.Report,
    result: []const u8,
) Allocator.Error!void {
    const harness = context.reuse.?;
    const query = try reuse_query(arena, args);
    if (!std.mem.eql(u8, &query.key, &pending.key)) return;
    if (pending.spec_job) |job| harness.settle_test_job(job, context.stop orelse SpecTests.never());
    const after = (try harness.test_stamp(arena)) orelse return;
    if (!std.meta.eql(pending.stamp, after)) return;
    var display = report;
    // Runner marker counts are already included in the requested packages. Do not add
    // the marker count to the number of packages supplied by the caller.
    display.cached = @max(1, @max(report.cached, @as(u32, @intCast(args.items.len))));
    display.cached_tests = 0;
    display.ok_uncounted = 0;
    const cached_text = try test_report.report_text(arena, display, true, args.kind, 0, 0);
    try harness.test_reuse.save(harness.gpa, context.io, .{
        .kind = .helper,
        .stamp = after,
        .query = query,
        .origin = context.origin,
        .result = .{ .text = result, .details_json = cached_text },
        .passed = report.listed,
        .cached_count = display.cached,
    });
}

fn replay_report(arena: Allocator, hit: TestReuse.Hit) Allocator.Error![]const u8 {
    const parsed = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        hit.result.text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => unreachable, // The stored report came from report_json.
    };
    var object = parsed.object;
    const cached = object.getPtr("cached").?;
    cached.integer = hit.cached_count;
    const body = object.getPtr("text").?;
    body.string = try TestReuse.append_note(arena, hit.result.details_json, hit.note);
    return std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = object }, .{});
}

/// The project's check of the cached packages' dirs: each error is a "build" failure.
fn cached_check(
    arena: Allocator,
    context: Context,
    dirs: []const []const u8,
    names: []const []const u8,
    report: *test_report.Report,
) Allocator.Error!void {
    const inner = context.inner orelse return;
    const stop = context.stop orelse return;
    if (inner.find("check") == null) return;
    const root = std.mem.trimEnd(u8, context.root, "/");
    if (root.len == 0) return;
    const cached = try test_context.cached_dirs(arena, context.io, root, dirs, names);
    if (cached.paths.len == 0) return;
    const args = try std.json.Stringify.valueAlloc(arena, .{ .paths = cached.paths }, .{});
    const id = inner.start_with("check", args, .{ .structured = true }, stop) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
    const result = try inner.wait(id, arena);
    try test_context.cached_failures(arena, root, cached, result.text, report);
}

/// A subagent's run in its red-green history.
fn test_record(
    arena: Allocator,
    context: Context,
    args: ParseArgs,
    report: test_report.Report,
    ok: bool,
    exit_code: i64,
) Allocator.Error!void {
    const coordination = context.coordination orelse return;
    const record = coordination.test_record orelse return;
    const failed = try arena.alloc([]const u8, report.failures.len);
    for (report.failures, failed) |f, *id| id.* = try red_green.failure_id(arena, f.pkg, f.name);
    try record(coordination.context, arena, .{
        .kind = switch (args.kind) {
            .tests => .tests,
            .headless => .headless,
        },
        .cmd = args.command,
        .items = args.items,
        .names = args.names,
        .ok = ok,
        .exit = exit_code,
        .passed = report.passed,
        .failed = failed,
        .log = args.log,
    });
}

/// The failures (and scripts, leaks) the JSON report lists at most.
const JSON_FAILURES_MAX: u32 = 30;
/// The bytes of the JSON report at most: a cut would break the JSON.
const JSON_BYTES_MAX: u32 = 11_000;
/// The excerpt limits, from the whole to none.
const EXCERPT_LIMITS = [_]u32{ 1200, 300, 0 };

/// How much of a report the JSON keeps: the frames and commits, the bodies, the whole text.
const Detail = enum(u2) { all, no_frames, no_bodies, first_line };
const ReportExtras = struct {
    hint: []const u8 = "",
    snippets: []const u8 = "",
};

/// The report as one JSON object of at most JSON_BYTES_MAX bytes. Past it, before a failure is
/// dropped: the frames and commits go, then the bodies, then the text keeps its first line;
/// then the list halves, then the excerpts shrink.
fn report_json(
    arena: Allocator,
    report: test_report.Report,
    ok: bool,
    kind: checks_config.Kind,
    log: []const u8,
    exit_code: i64,
) Allocator.Error![]const u8 {
    return report_json_with(arena, report, ok, kind, log, exit_code, .{});
}

fn report_json_with(
    arena: Allocator,
    report: test_report.Report,
    ok: bool,
    kind: checks_config.Kind,
    log: []const u8,
    exit_code: i64,
    extras: ReportExtras,
) Allocator.Error![]const u8 {
    var out: []const u8 = "";
    for (EXCERPT_LIMITS) |limit| {
        var count: u32 = JSON_FAILURES_MAX;
        while (count >= 1) : (count /= 2) {
            for (std.enums.values(Detail)) |detail| {
                out = try json_with(arena, report, ok, kind, log, exit_code, .{
                    .limit = limit,
                    .count = count,
                    .detail = detail,
                }, extras);
                if (out.len <= JSON_BYTES_MAX) return out;
            }
        }
    }
    return out;
}

const Cut = struct { limit: u32, count: u32, detail: Detail };

/// `s` in at most `limit` bytes, not inside a UTF-8 sequence.
fn cut(s: []const u8, limit: u32) []const u8 {
    if (s.len <= limit) return s;
    var n: usize = limit;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

fn json_with(
    arena: Allocator,
    report: test_report.Report,
    ok: bool,
    kind: checks_config.Kind,
    log: []const u8,
    exit_code: i64,
    shape: Cut,
    extras: ReportExtras,
) Allocator.Error![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.print(arena, "{{\"ok\":{},\"kind\":\"{t}\",\"passed\":{d},\"failed\":{d}," ++
        "\"skipped\":{d},\"cached\":{d},\"timed_out\":{},\"exit_code\":{d}", .{
        ok,
        kind,
        report.passed,
        report.failed,
        report.skipped,
        report.cached,
        report.timed_out,
        exit_code,
    });
    // Packages that passed with no test count printed: passed=0 then is no "nothing ran".
    if (report.ok_uncounted > 0) try b.print(arena, ",\"uncounted\":{d}", .{report.ok_uncounted});
    if (report.not_ran.len > 0) {
        try b.print(arena, ",\"not_ran\":{s}", .{try quoted(arena, report.not_ran)});
    }
    // ran: the tests this call ran (cached ones passed before and did not run again).
    const ran = @as(i64, report.passed) - report.cached_tests + report.failed;
    try b.print(arena, ",\"ran\":{d}", .{ran});
    if (report.listed.len > 0) {
        try b.appendSlice(arena, ",\"passed_names\":[");
        const listed_cap: usize = switch (shape.detail) {
            .all => report.listed.len,
            .no_frames, .no_bodies => @min(report.listed.len, 256),
            .first_line => @min(report.listed.len, 64),
        };
        for (report.listed[0..listed_cap], 0..) |entry, li| {
            if (li > 0) try b.append(arena, ',');
            try b.appendSlice(arena, try quoted(arena, entry.name));
        }
        try b.append(arena, ']');
    }
    if (report.cached_tests > 0) {
        try b.print(arena, ",\"cached_tests\":{d}", .{report.cached_tests});
    }
    if (kind == .headless) {
        try b.appendSlice(arena, ",\"results\":[");
        for (report.scripts[0..@min(report.scripts.len, shape.count)], 0..) |x, i| {
            if (i > 0) try b.append(arena, ',');
            try b.print(arena, "{{\"script\":{s},\"ok\":{},\"step\":{s},\"line\":{d}," ++
                "\"expected\":{s},\"got\":{s},\"screenshot\":{s}}}", .{
                try quoted(arena, x.script),
                x.ok,
                try quoted(arena, x.step),
                x.line,
                try quoted(arena, x.expected),
                try quoted(arena, cut(x.got, @max(shape.limit, 200))),
                try quoted(arena, x.screenshot),
            });
        }
        try b.append(arena, ']');
    }
    try b.appendSlice(arena, ",\"failures\":[");
    for (report.failures[0..@min(report.failures.len, shape.count)], 0..) |f, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"name\":{s},\"pkg\":{s},\"path\":{s},\"line\":{d}," ++
            "\"message\":{s},\"log_excerpt\":{s}", .{
            try quoted(arena, f.name),
            try quoted(arena, f.pkg),
            try quoted(arena, f.path),
            f.line,
            try quoted(arena, cut(f.message, @max(shape.limit, 300))),
            try quoted(arena, cut(f.log_excerpt, shape.limit)),
        });
        if (shape.detail == .all) {
            try b.appendSlice(arena, ",\"frames\":[");
            for (f.frames, 0..) |x, k| {
                if (k > 0) try b.append(arena, ',');
                const path = try quoted(arena, x.path);
                try b.print(arena, "{{\"path\":{s},\"line\":{d}", .{ path, x.line });
                if (x.symbol.len > 0) {
                    try b.print(arena, ",\"symbol\":{s}", .{try quoted(arena, x.symbol)});
                }
                if (x.signature.len > 0) {
                    try b.print(arena, ",\"signature\":{s}", .{try quoted(arena, x.signature)});
                }
                if (x.text.len > 0) {
                    try b.print(arena, ",\"text\":{s}", .{try quoted(arena, cut(x.text, 200))});
                }
                try b.append(arena, '}');
            }
            try b.append(arena, ']');
            if (f.commit.len > 0) {
                try b.print(arena, ",\"commit\":{s}", .{try quoted(arena, f.commit)});
            }
        }
        if (@backingInt(shape.detail) <= @backingInt(Detail.no_frames) and f.body.len > 0) {
            try b.print(arena, ",\"body\":{s}", .{try quoted(arena, f.body)});
        }
        try b.append(arena, '}');
    }
    try b.appendSlice(arena, "],\"leaks\":[");
    for (report.leaks[0..@min(report.leaks.len, shape.count)], 0..) |l, i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"name\":{s},\"pkg\":{s},\"path\":{s},\"line\":{d},\"kind\":{s}," ++
            "\"bytes\":{d}}}", .{
            try quoted(arena, l.name),
            try quoted(arena, l.pkg),
            try quoted(arena, l.path),
            l.line,
            try quoted(arena, @tagName(l.kind)),
            l.bytes,
        });
    }
    var text = try test_report.report_text(arena, report, ok, kind, exit_code, shape.count);
    if (shape.detail == .first_line) {
        if (std.mem.findScalar(u8, text, '\n')) |end| text = text[0..end];
    } else {
        if (extras.hint.len > 0) {
            text = try std.mem.concat(arena, u8, &.{ text, "\n", extras.hint });
        }
        const include_snippets = shape.detail == .all or shape.detail == .no_frames;
        if (include_snippets and extras.snippets.len > 0 and
            std.mem.find(u8, text, "Source at the failures:\n") == null)
        {
            text = try std.mem.concat(arena, u8, &.{ text, "\n", extras.snippets });
        }
    }
    try b.print(arena, "],\"text\":{s},\"log\":{s}}}", .{
        try quoted(arena, text),
        try quoted(arena, log),
    });
    return b.items;
}

/// Whether `log` is a file under the spill folder `dir`, with no `..`.
fn is_log_of(dir: []const u8, log: []const u8) bool {
    if (dir.len == 0) return false;
    if (log.len <= dir.len + 1) return false;
    if (!std.mem.startsWith(u8, log, dir) or log[dir.len] != '/') return false;
    return std.mem.find(u8, log, "..") == null;
}

/// `{"tests":WORDS,"headless":WORDS,"gate":[...]}`: each configured runner's bare command,
/// then the gate list.
fn runners_json(arena: Allocator, checks: checks_config.Config) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '{');
    for ([_]checks_config.Kind{ .tests, .headless }) |kind| {
        const r = (try checks.resolve_runner(arena, kind)) orelse continue;
        const words = try checks_config.words(arena, r, &.{}, &.{});
        try out.print(arena, "\"{t}\":{s},", .{ kind, try quoted(arena, words) });
    }
    try out.appendSlice(arena, "\"gate\":[");
    for (checks.gate, 0..) |step, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, try quoted(arena, step));
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}

/// `x` without a trailing "/", a leading "./" and the fixed prefix of the first runner dir
/// "P{arg}" (src/agent -> agent). A first dir without "{arg}" is all prefix.
fn runner_item(dirs: []const []const u8, x: []const u8) []const u8 {
    var s = x;
    while (s.len > 1 and s[s.len - 1] == '/') s = s[0 .. s.len - 1];
    while (s.len > 2 and std.mem.startsWith(u8, s, "./")) s = s[2..];
    if (dirs.len > 0) {
        const at = std.mem.find(u8, dirs[0], "{arg}");
        const prefix = if (at) |i| dirs[0][0..i] else dirs[0];
        const rest = if (at) |i| dirs[0][i + "{arg}".len ..] else "";
        if (prefix.len > 0 and rest.len == 0 and s.len > prefix.len) {
            if (std.mem.startsWith(u8, s, prefix)) s = s[prefix.len..];
        }
    }
    return s;
}

fn format_of(kind: checks_config.Kind, r: *const checks_config.Runner) []const u8 {
    return if (r.format.len > 0) r.format else switch (kind) {
        .tests => "lines",
        .headless => "headless",
    };
}

fn quoted(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, s, .{});
}

fn refused(why: []const u8) catalog_module.Result {
    return .{ .text = why, .failed = true };
}

fn field_of(fields: Fields, name: []const u8) ?std.json.Value {
    const object = fields orelse return null;
    return object.get(name);
}

/// A string field; any other value is "".
fn text_of(fields: Fields, name: []const u8) []const u8 {
    const v = field_of(fields, name) orelse return "";
    return switch (v) {
        .string => |s| s,
        else => "",
    };
}

/// A number field cut to an integer; any other value is 0.
fn int_of(fields: Fields, name: []const u8) i64 {
    const v = field_of(fields, name) orelse return 0;
    return switch (v) {
        .integer => |n| n,
        .float => |f| if (std.math.isFinite(f) and @abs(f) < 1e15) @intFromFloat(f) else 0,
        else => 0,
    };
}

/// The non-empty strings of an array field; any other value is none.
fn list_of(arena: Allocator, fields: Fields, name: []const u8) Allocator.Error![][]const u8 {
    const v = field_of(fields, name) orelse return &.{};
    const items = switch (v) {
        .array => |array| array.items,
        else => return &.{},
    };
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, items.len);
    for (items) |item| switch (item) {
        .string => |s| if (s.len > 0) out.appendAssumeCapacity(s),
        else => {},
    };
    assert(out.items.len <= items.len);
    return out.items;
}

const testing = std.testing;

const RUNNERS = [_]checks_config.Runner{
    .{ .id = "tests", .run = &.{ "./test.sh", "{args}" }, .dirs = &.{"src/{arg}"} },
    .{ .id = "headless", .run = &.{"./headless.sh"}, .timeout_s = 30 },
};

test "test run tool: runners gives each runner's bare command and the gate" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none = try call(arena, .{ .io = testing.io, .checks = .{}, .log_dir = "" },
        \\{"action":"runners"}
    );
    try testing.expect(!none.failed);
    try testing.expectEqualStrings("{\"gate\":[]}", none.text);
    const both = try call(arena, .{
        .io = testing.io,
        .checks = .{ .runners = &RUNNERS, .gate = &.{ "make", "tests" } },
        .log_dir = "",
    },
        \\{"action":"runners","kind":"bogus"}
    );
    try testing.expect(!both.failed);
    try testing.expectEqualStrings("{\"tests\":\"./test.sh\",\"headless\":\"./headless.sh\"," ++
        "\"gate\":[\"make\",\"tests\"]}", both.text);
}

test "test run tool: each refusal has its own text, in the order of the checks" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bad_format = [_]checks_config.Runner{
        .{ .id = "tests", .run = &.{"true"}, .format = "bogus" },
    };
    const Case = struct {
        runners: []const checks_config.Runner,
        args: []const u8,
        text: []const u8,
    };
    const tests_command = "{\"action\":\"command\",\"kind\":\"tests\"}";
    const headless_run = "{\"action\":\"run\",\"kind\":\"headless\"}";
    const cases = [_]Case{
        .{ .runners = &RUNNERS, .args = "[", .text = NOT_JSON },
        .{ .runners = &RUNNERS, .args = "{\"action\":\"command\"}", .text = KIND_REFUSAL },
        .{
            .runners = &RUNNERS,
            .args = "{\"action\":\"parse\",\"kind\":\"unit\"}",
            .text = KIND_REFUSAL,
        },
        .{ .runners = &.{}, .args = tests_command, .text = "test_run: the project has no " ++
            "tests runner in .ymir/checks.json: run the project's own test command with " ++
            "bash. A runner can be added there (formats: tap, junit, lines, headless, cargo, " ++
            "gotest, odin, pytest)." },
        .{ .runners = &.{}, .args = headless_run, .text = "test_run: " ++
            "the project has no headless runner in .ymir/checks.json: run the project's own " ++
            "test command with bash. A runner can be added there (formats: tap, junit, lines, " ++
            "headless, cargo, gotest, odin, pytest)." },
        .{ .runners = &bad_format, .args = tests_command, .text = "test_run: runner tests: " ++
            "unknown format \"bogus\" (tap, junit, lines, headless, cargo, gotest, odin, " ++
            "pytest)" },
        .{
            .runners = &RUNNERS,
            .args = "{\"action\":\"run\",\"kind\":\"tests\"}",
            .text = ACTION_REFUSAL,
        },
        .{ .runners = &RUNNERS, .args = tests_command, .text = NO_LOG_FOLDER },
        .{
            .runners = &RUNNERS,
            .args = "{\"action\":\"parse\",\"kind\":\"tests\",\"log\":\"/etc/passwd\"}",
            .text = NOT_A_LOG,
        },
    };
    for (cases) |case| {
        const r = try call(arena, .{
            .io = testing.io,
            .checks = .{ .runners = case.runners },
            .log_dir = "",
        }, case.args);
        try testing.expect(r.failed);
        try testing.expectEqualStrings(case.text, r.text);
    }
}

test "test run tool: a package loses the fixed prefix of the first runner dir" {
    try testing.expectEqualStrings("agent", runner_item(&.{"src/{arg}"}, "./src/agent/"));
    try testing.expectEqualStrings("/a", runner_item(&.{"src"}, "src/a"));
    try testing.expectEqualStrings("src", runner_item(&.{"src"}, "src"));
    try testing.expectEqualStrings("lib/x", runner_item(&.{}, "./lib/x/"));
}

test "test run tool: the report JSON halves its list, then drops excerpts, to fit" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const failures = try arena.alloc(test_report.Failure, 40);
    const long: [1500]u8 = @splat('x');
    for (failures) |*f| f.* = .{ .name = "t", .message = "m", .log_excerpt = &long };
    const report: test_report.Report = .{ .failed = 40, .failures = failures };
    const json = try report_json(arena, report, false, .tests, "/s/l", 1);
    try testing.expect(json.len <= JSON_BYTES_MAX);
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const listed = parsed.object.get("failures").?.array.items;
    try testing.expectEqual(7, listed.len);
    try testing.expectEqual(1200, listed[0].object.get("log_excerpt").?.string.len);
    try testing.expectEqualStrings("é", cut("éa", 2));
    try testing.expectEqualStrings("", cut("é", 1));
}

/// The records of a fake subagent coordination.
const Recorded = struct {
    count: u32 = 0,
    ok: bool = true,
    exit: i64 = 0,
    failed: []const []const u8 = &.{},
    items: []const []const u8 = &.{},

    fn record(
        context: *anyopaque,
        arena: Allocator,
        record_value: red_green.Record,
    ) Allocator.Error!void {
        const recorded: *Recorded = @ptrCast(@alignCast(context));
        _ = arena;
        recorded.count += 1;
        recorded.ok = record_value.ok;
        recorded.exit = record_value.exit;
        recorded.failed = record_value.failed;
        recorded.items = record_value.items;
    }

    fn call_none(
        _: *anyopaque,
        _: Allocator,
        _: helpers.Helper,
        _: []const u8,
        _: *const std.atomic.Value(bool),
        _: ?i64,
    ) Allocator.Error!catalog_module.Result {
        return .{ .text = "" };
    }
};

test "test run tool: parse records a subagent's run, not a filter that matched no test" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const boom = "a.zig:2: error: boom\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tests-1.txt", .data = boom });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tests-1.txt.rc", .data = "1\n" });
    const none_ran = "[test] start\nno test matched\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tests-2.txt", .data = none_ran });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "tests-2.txt.rc", .data = "1\n" });
    var recorded: Recorded = .{};
    const context: Context = .{
        .io = testing.io,
        .checks = .{ .runners = &RUNNERS },
        .log_dir = dir,
        .coordination = .{
            .context = &recorded,
            .call = Recorded.call_none,
            .test_record = Recorded.record,
        },
    };
    const args = try arena.print("{{\"action\":\"parse\",\"kind\":\"tests\"," ++
        "\"args\":[\"./src/p/\"],\"log\":\"{s}/tests-1.txt\"}}", .{dir});
    const r = try call(arena, context, args);
    try testing.expect(!r.failed);
    try testing.expectEqual(1, recorded.count);
    try testing.expect(!recorded.ok);
    try testing.expectEqual(1, recorded.exit);
    try testing.expectEqual(1, recorded.failed.len);
    try testing.expectEqualStrings("a.zig", recorded.failed[0]);
    try testing.expectEqual(1, recorded.items.len);
    try testing.expectEqualStrings("p", recorded.items[0]);
    const odin = [_]checks_config.Runner{
        .{ .id = "tests", .run = &.{"./test.sh"}, .format = "odin" },
    };
    var no_match = context;
    no_match.checks = .{ .runners = &odin };
    const none = try arena.print("{{\"action\":\"parse\",\"kind\":\"tests\"," ++
        "\"log\":\"{s}/tests-2.txt\"}}", .{dir});
    const r2 = try call(arena, no_match, none);
    try testing.expect(!r2.failed);
    try testing.expect(std.mem.find(u8, r2.text, test_report.NO_MATCH) != null);
    try testing.expectEqual(1, recorded.count);
}

test "test run tool: a log outside the spill folder is not a test_run log" {
    try testing.expect(is_log_of("/s/spill", "/s/spill/tests-1.txt"));
    try testing.expect(!is_log_of("/s/spill", "/s/spillx/tests-1.txt"));
    try testing.expect(!is_log_of("/s/spill", "/s/spill/../x.txt"));
    try testing.expect(!is_log_of("", "/s/spill/tests-1.txt"));
}
fn expect_fragment(fragment: []const u8, actual: []const u8) !void {
    if (std.mem.find(u8, actual, fragment) != null) return;
    std.debug.print("expected fragment: {s}\nactual text: {s}\n", .{ fragment, actual });
    return error.TestUnexpectedResult;
}

// reference: src/agent_core/test_run_test.odin:139
test "test run tool: reference run did not run" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const io = testing.io;
    var fixture = testing.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDirPath(io, ".ymir");
    try fixture.dir.writeFile(io, .{
        .sub_path = ".ymir/checks.json",
        .data = "{\"runners\":[{\"id\":\"tests\",\"run\":[\"./run-tests\",\"{args}\"]," ++
            "\"format\":\"lines\"}]}",
    });
    const root = try fixture.dir.realPathFileAlloc(io, ".", arena);
    const checks_file = try std.fs.path.join(arena, &.{ root, ".ymir/checks.json" });
    try fixture.dir.createDirPath(io, "spill");
    const spill = try std.fs.path.join(arena, &.{ root, "spill" });
    const context: Context = .{
        .io = io,
        .checks = .{ .io = io, .files = &.{checks_file}, .launch = root },
        .log_dir = spill,
        .root = root,
    };
    const cases = [_]struct {
        output: []const u8,
        rc: []const u8 = "",
        stopped: []const u8 = "",
        want: []const u8,
    }{
        .{
            .output = "sh: ./run-tests: not found\n",
            .rc = "127",
            .want = "not started: command not found (exit 127)",
        },
        .{
            .output = "sh: ./run-tests: Permission denied\n",
            .rc = "126",
            .want = "not started: permission denied or not executable (exit 126)",
        },
        .{ .output = "about to die\n", .rc = "137", .want = "killed by signal SIGKILL (exit 137)" },
        .{ .output = "slow test\n", .stopped = "command timed out after 1 s", .want = "timed out" },
        .{ .output = "slow test\n", .stopped = "cancelled", .want = "interrupted" },
    };
    for (cases, 0..) |case, index| {
        const path = try arena.print("spill/nr-{d}.txt", .{index});
        try fixture.dir.writeFile(io, .{ .sub_path = path, .data = case.output });
        if (case.rc.len > 0) try fixture.dir.writeFile(io, .{
            .sub_path = try arena.print("{s}.rc", .{path}),
            .data = case.rc,
        });
        const log = try std.fs.path.join(arena, &.{ root, path });
        const args = try arena.print("{{\"action\":\"parse\",\"kind\":\"tests\",\"log\":{s}," ++
            "\"stopped\":{s}}}", .{ try quoted(arena, log), try quoted(arena, case.stopped) });
        const result = try call(arena, context, args);
        try testing.expect(!result.failed);
        const report = try std.json.parseFromSliceLeaky(std.json.Value, arena, result.text, .{});
        try testing.expect(report == .object);
        const status = field_of(report.object, "ok") orelse return error.MissingReportStatus;
        try testing.expect(status == .bool);
        try testing.expectEqual(false, status.bool);
        const summary = text_of(report.object, "text");
        try expect_fragment(try arena.print("did not run: {s}", .{case.want}), summary);
        try expect_fragment("command: ./run-tests", summary);
        try expect_fragment(std.mem.trim(u8, case.output, " \t\r\n"), summary);
        try testing.expect(std.mem.find(u8, summary, "0 errors") == null);
        try testing.expect(std.mem.find(u8, summary, "no problems") == null);
        try testing.expect(std.mem.startsWith(u8, summary, "FAIL"));
    }
}
const EXAMPLE_PREFIX = ", e.g. ";

/// The reference fixtures are not in a repository. The build's temporary folder can be.
fn runner_example_fixture(arena: Allocator) !testing.TmpDir {
    const io = testing.io;
    const windows = @import("builtin").os.tag == .windows;
    const parent_path = try testing.environ.getAlloc(arena, if (windows) "USERPROFILE" else "HOME");
    const parent = try std.Io.Dir.openDirAbsolute(io, parent_path, .{});
    errdefer parent.close(io);
    const name_bytes: u32 = 12;
    var random: [name_bytes]u8 = undefined;
    io.random(&random);
    var name: [std.base64.url_safe.Encoder.calcSize(name_bytes)]u8 = undefined;
    _ = std.base64.url_safe.Encoder.encode(&name, &random);
    try parent.createDir(io, &name, if (windows) .default_dir else .fromMode(0o700));
    errdefer parent.deleteDir(io, &name) catch |err| std.debug.print(
        "could not remove runner example fixture: {s}\n",
        .{@errorName(err)},
    );
    const dir = try parent.openDir(io, &name, .{ .follow_symlinks = false });
    return .{ .dir = dir, .parent_dir = parent, .sub_path = name };
}

// reference: src/agent_core/test_run_test.odin:97
test "test run tool: reference runner example and missing runner" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const io = testing.io;
    var fixture = try runner_example_fixture(arena);
    defer fixture.cleanup();
    const root = try fixture.dir.realPathFileAlloc(io, ".", arena);
    const languages = try @import("../settings/languages.zig").merge(arena, &.{});
    const python = "\"-m\",\"pytest\",\"{args}\"],\"format\":\"pytest\"";
    const cases = [_]struct { file: []const u8, want: []const u8 }{
        .{ .file = "go.mod", .want = "\"run\":[\"go\",\"test\",\"{args}\"],\"format\":\"gotest\"" },
        .{ .file = "Cargo.toml", .want = "\"run\":[\"cargo\",\"test\",\"{args}\"]" },
        .{ .file = "package.json", .want = "\"run\":[\"npm\",\"test\",\"--\",\"{args}\"]" },
        .{ .file = "pyproject.toml", .want = python },
        .{ .file = "setup.py", .want = python },
        .{ .file = "build.zig", .want = "\"run\":[\"zig\",\"build\",\"test\"]" },
        .{ .file = "main.odin", .want = "\"run\":[\"odin\",\"test\",\"{args}\"]" },
    };
    const args = "{\"action\":\"command\",\"kind\":\"tests\"}";
    for (cases, 0..) |case, index| {
        try fixture.dir.createDirPath(io, case.file);
        const marker = try std.fs.path.join(arena, &.{ case.file, case.file });
        try fixture.dir.writeFile(io, .{ .sub_path = marker, .data = "x\n" });
        const folder = try std.fs.path.join(arena, &.{ root, case.file });
        const config: checks_config.Config = .{
            .io = io,
            .launch = folder,
            .languages = languages,
        };
        const example = try config.example(arena);
        try expect_fragment(case.want, example);
        try testing.expect(std.mem.find(u8, example, "%!") == null);
        const answer = try call(
            arena,
            .{ .io = io, .checks = config, .log_dir = "", .root = folder },
            args,
        );
        try testing.expect(answer.failed);
        try testing.expect(std.mem.startsWith(u8, example, EXAMPLE_PREFIX));
        try expect_fragment(example[2..], answer.text);
        if (index != 0) {
            try testing.expect(std.mem.find(u8, answer.text, "go test") == null);
            try testing.expect(std.mem.find(u8, answer.text, "\"go\"") == null);
        }
    }
    try fixture.dir.createDirPath(io, "unknown");
    try fixture.dir.writeFile(io, .{ .sub_path = "unknown/notes.txt", .data = "x\n" });
    const folder = try std.fs.path.join(arena, &.{ root, "unknown" });
    const config: checks_config.Config = .{ .io = io, .launch = folder, .languages = languages };
    try testing.expectEqualStrings("", try config.example(arena));
    const answer = try call(
        arena,
        .{ .io = io, .checks = config, .log_dir = "", .root = folder },
        args,
    );
    try testing.expect(answer.failed);
    try testing.expect(std.mem.find(u8, answer.text, "e.g.") == null);
    try expect_fragment("own test command with bash", answer.text);
}

// reference: src/agent_core/test_run_test.odin:343
test "test run tool: reference runner example from language settings" {
    var storage: std.heap.ArenaAllocator = .init(testing.allocator);
    defer storage.deinit();
    const arena = storage.allocator();
    const io = testing.io;
    var fixture = try runner_example_fixture(arena);
    defer fixture.cleanup();
    try fixture.dir.createDirPath(io, "cs");
    try fixture.dir.writeFile(io, .{ .sub_path = "cs/app.csproj", .data = "x\n" });
    const folder = try fixture.dir.realPathFileAlloc(io, "cs", arena);
    const languages = @import("../settings/languages.zig");
    const custom: languages.Table = .{ .entries = &.{
        .{ .id = "cs", .fields = &.{
            .{ .key = "markers", .value = "[\"*.csproj\"]" },
            .{ .key = "test", .value = "{\"run\":[\"dotnet\",\"test\"]}" },
        } },
        .{ .id = "go", .fields = &.{
            .{ .key = "markers", .value = "[\"go.mod\"]" },
            .{ .key = "test", .value = "{\"run\":[\"go\",\"test\"],\"format\":\"gotest\"}" },
        } },
    } };
    var config: checks_config.Config = .{ .io = io, .launch = folder, .languages = custom };
    const answer = try config.example(arena);
    try testing.expectEqualStrings(EXAMPLE_PREFIX ++
        "{\"runners\":[{\"id\":\"tests\",\"run\":[\"dotnet\",\"test\"]}]}", answer);
    config.languages = .{};
    try testing.expectEqualStrings("", try config.example(arena));
    config.languages = custom;
    const headless = try call(
        arena,
        .{ .io = io, .checks = config, .log_dir = "", .root = folder },
        "{\"action\":\"command\",\"kind\":\"headless\"}",
    );
    try testing.expect(headless.failed);
    try testing.expect(std.mem.find(u8, headless.text, "e.g.") == null);
    config.languages = try languages.merge(arena, &.{});
    try testing.expectEqualStrings("", try config.example(arena));
}

test "test run tool: zig short alias resolution, missing step hint, and inline failure snippets" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".ymir");
    try tmp.dir.createDirPath(io, "spill");
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/checks.json",
        .data =
        \\{"runners":[{"id":"tests","run":["zig","build","{args}","-Dfilter={name}"],
        \\  "args":["test_server","-Dui=none"],"format":"zig"}]}
        ,
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "build.zig",
        .data =
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.step("test_server", "server");
        \\    _ = b.step("test_app", "app");
        \\    _ = b.step("ui_test", "ui");
        \\}
        ,
    });
    var src_buf: std.ArrayList(u8) = .empty;
    for (1..31) |i| try src_buf.print(arena, "const line_{d} = {d};\n", .{ i, i });
    try tmp.dir.writeFile(io, .{ .sub_path = "src/demo.zig", .data = src_buf.items });

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const checks_file = try std.fs.path.join(arena, &.{ root, ".ymir/checks.json" });
    const spill = try std.fs.path.join(arena, &.{ root, "spill" });
    const ctx: Context = .{
        .io = io,
        .checks = .{ .io = io, .files = &.{checks_file}, .launch = root },
        .log_dir = spill,
        .root = root,
    };

    // Short alias "app" resolves to "test_app"; exact step "ui_test" stays unchanged.
    const cmd_app = try call(
        arena,
        ctx,
        "{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"app\"]}",
    );
    try testing.expect(!cmd_app.failed);
    const app_obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        cmd_app.text,
        .{},
    )).object;
    try testing.expectEqualStrings("zig build test_app", text_of(app_obj, "key"));

    const cmd_ui = try call(
        arena,
        ctx,
        "{\"action\":\"command\",\"kind\":\"tests\",\"args\":[\"ui_test\"]}",
    );
    try testing.expect(!cmd_ui.failed);
    const ui_obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        cmd_ui.text,
        .{},
    )).object;
    try testing.expectEqualStrings("zig build ui_test", text_of(ui_obj, "key"));

    // Missing step log appends valid test steps and copy-paste Next step hint.
    try tmp.dir.writeFile(io, .{
        .sub_path = "spill/missing.log",
        .data = "error: no step named 'ui'\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "spill/missing.log.rc", .data = "1\n" });
    const missing_log = try std.fs.path.join(arena, &.{ root, "spill/missing.log" });
    const missing_res = try call(arena, ctx, try arena.print(
        "{{\"action\":\"parse\",\"kind\":\"tests\",\"args\":[\"ui\"],\"log\":{s}}}",
        .{try quoted(arena, missing_log)},
    ));
    try testing.expect(!missing_res.failed);
    const missing_obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        missing_res.text,
        .{},
    )).object;
    const missing_text = text_of(missing_obj, "text");
    try expect_fragment("Valid test steps: test_server, test_app, ui_test", missing_text);
    try expect_fragment("Next step: tests{packages={\"ui_test\"}}", missing_text);

    // Compile error log attaches ±10 inline source context in report text.
    try tmp.dir.writeFile(io, .{
        .sub_path = "spill/compile.log",
        .data = "src/demo.zig:15:7: error: undeclared identifier\n",
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "spill/compile.log.rc", .data = "1\n" });
    const compile_log = try std.fs.path.join(arena, &.{ root, "spill/compile.log" });
    const compile_res = try call(arena, ctx, try arena.print(
        "{{\"action\":\"parse\",\"kind\":\"tests\",\"log\":{s}}}",
        .{try quoted(arena, compile_log)},
    ));
    try testing.expect(!compile_res.failed);
    const compile_obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        compile_res.text,
        .{},
    )).object;
    const compile_text = text_of(compile_obj, "text");
    try expect_fragment("--- src/demo.zig:15 (lines 5-25) ---", compile_text);
    try expect_fragment(">   15 | const line_15 = 15;", compile_text);
    try expect_fragment("     5 | const line_5 = 5;", compile_text);
    try expect_fragment("    25 | const line_25 = 25;", compile_text);
}
