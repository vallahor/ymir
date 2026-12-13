//! Verify a named test at the merge base and at HEAD when history has no pair.
const std = @import("std");
const builtin = @import("builtin");
const red_green = @import("../subagent/red_green.zig");
const end_checks = @import("../subagent/end_checks.zig");
const git = @import("../subagent/git_exec.zig").git;
const git_facts = @import("../subagent/git_facts.zig");
const checks = @import("../codemode/checks_config.zig");
const parsers = @import("../codemode/lua_parsers.zig");
const test_report = @import("../codemode/test_report.zig");
const Harness = @import("../harness/harness.zig");
const Gate = @import("agent.zig").Gate;
const paths = @import("../platform/paths.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const SPACE = " \t\r\n\x0b\x0c";
const TOTAL_MS_MAX = 230_000;
const RUN_S_MAX = 180;
const OUTPUT_BYTES_MAX = 16 << 20;
const CHANGED_TEST_PATHS_MAX = 256;

pub const Runtime = struct { harness: *Harness, gate: Gate };
pub const Result = struct { verdict: red_green.Verdict = .could_not_run, detail: []const u8 };
pub const Input = struct {
    cwd: []const u8,
    base: []const u8,
    test_name: red_green.Named,
    records: []const red_green.Record,
    now: []const u8,
    started: Io.Timestamp,
    stop: *const std.atomic.Value(bool),
};

pub fn verify(arena: Allocator, io: Io, runtime: ?Runtime, input: Input) Allocator.Error!Result {
    if (input.base.len == 0) return .{ .detail = "no base commit known (not a worktree run)" };
    const head_output = (try git(arena, io, input.cwd, &.{ "rev-parse", "HEAD" })) orelse
        return .{ .detail = "no HEAD commit" };
    const head = std.mem.trim(u8, head_output, SPACE);
    const fork_output = (try git(arena, io, input.cwd, &.{ "merge-base", "--", input.base, "HEAD" })) orelse
        return .{ .detail = try arena.print("no common commit with the base {s}", .{input.base}) };
    const fork = std.mem.trim(u8, fork_output, SPACE);
    if (std.mem.eql(u8, fork, head)) return .{ .detail = "HEAD is the base: no commit to compare" };
    const listing = (try git(arena, io, input.cwd, &.{
        "diff", "--name-only", "-z", "--no-renames", "--no-ext-diff", fork, head,
    })) orelse return .{ .detail = "git diff of base and HEAD failed" };
    const run = runtime orelse return .{ .detail = "no private folder for the base worktree" };
    if (run.harness.spill.dir.len == 0) return .{ .detail = "no private folder for the base worktree" };
    if (seconds_left(io, input) < 5) return .{ .detail = "no time left in this script" };

    const parent = try private_parent(arena, io, input.cwd, run.harness.spill.dir) orelse
        return .{ .detail = "the base worktree path is not private" };
    defer Io.Dir.cwd().deleteTree(io, parent) catch |err|
        std.log.warn("subagents: temporary test folder was not removed: {t}", .{err});
    const base_tree = try std.fs.path.join(arena, &.{ parent, "base" });
    if (try git(arena, io, input.cwd, &.{
        "-c",       "core.hooksPath=/dev/null",
        "worktree", "add",
        "--detach", "-q",
        base_tree,  fork,
    }) == null) return .{ .detail = "git worktree add failed: " };
    defer {
        var cleanup: std.heap.ArenaAllocator = .init(arena);
        defer cleanup.deinit();
        const removed = git(cleanup.allocator(), io, input.cwd, &.{ "worktree", "remove", "--force", base_tree }) catch null;
        if (removed == null) {
            std.log.warn("subagents: temporary test worktree was not unregistered", .{});
        }
    }
    const patch = try std.fs.path.join(arena, &.{ parent, "test.patch" });
    const range = try arena.print("{s}..{s}", .{ fork, head });
    var changed = std.mem.splitScalar(u8, listing, 0);
    var applied: u32 = 0;
    var inferred_pkgs: std.EnumSet(ZigPackage) = .empty;
    while (changed.next()) |path| {
        if (!test_path(path)) continue;
        if (zig_package_for_path(path)) |pkg| inferred_pkgs.insert(pkg);
        if (applied == CHANGED_TEST_PATHS_MAX or seconds_left(io, input) < 5)
            return .{ .detail = "git diff of base and HEAD failed" };
        const data = (try git(arena, io, input.cwd, &.{
            "--literal-pathspecs", "diff", "--binary", "--no-ext-diff", "--no-renames",
            range,                 "--",   path,
        })) orelse return .{ .detail = try arena.print("cannot read {s} at HEAD", .{path}) };
        Io.Dir.cwd().writeFile(io, .{ .sub_path = patch, .data = data }) catch
            return .{ .detail = try arena.print("cannot write {s} in the base worktree", .{path}) };
        if (try git(arena, io, base_tree, &.{ "apply", "--index", "--", patch }) == null)
            return .{ .detail = try arena.print("cannot write {s} in the base worktree", .{path}) };
        applied += 1;
    }
    var run_input = input;
    if (!run_input.test_name.explicit_package and
        red_green.recorded_package(run_input.records, run_input.test_name) == null)
    {
        if (infer_package_for_name(run_input.test_name.@"test", inferred_pkgs)) |pkg| {
            run_input.test_name.package = @tagName(pkg);
            run_input.test_name.explicit_package = true;
        }
    }
    return compare(arena, io, run, run_input, base_tree, fork, head, applied);
}

fn private_parent(arena: Allocator, io: Io, cwd: []const u8, spill: []const u8) Allocator.Error!?[]const u8 {
    const dir = Io.Dir.cwd();
    dir.createDirPath(io, spill) catch return null;
    const real_spill = dir.realPathFileAlloc(io, spill, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const tree = dir.realPathFileAlloc(io, cwd, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const os: paths.Os = switch (builtin.os.tag) {
        .windows => .windows,
        .macos => .macos,
        else => .linux,
    };
    if (paths.is_inside(os, real_spill, tree)) return null;
    var random: [8]u8 = undefined;
    io.random(&random);
    const path = try arena.print("{s}{c}red-green-{x}", .{
        real_spill, std.fs.path.sep, std.mem.readInt(u64, &random, .little),
    });
    const perms: Io.File.Permissions = if (builtin.os.tag == .windows) .default_dir else .fromMode(0o700);
    dir.createDir(io, path, perms) catch return null;
    return path;
}

fn test_path(path: []const u8) bool {
    if (path.len == 0) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        for ([_][]const u8{ "test", "tests", "testdata", "spec", "specs", "__tests__" }) |dir| {
            if (std.ascii.eqlIgnoreCase(part, dir)) return true;
        }
    }
    const name = std.fs.path.basenamePosix(path);
    if (std.ascii.startsWithIgnoreCase(name, "test_") or std.ascii.startsWithIgnoreCase(name, "test.")) return true;
    for ([_][]const u8{ "_test.", ".test.", "-test.", "_spec.", ".spec.", "-spec.", "_tests." }) |part| {
        if (std.ascii.findIgnoreCase(name, part) != null) return true;
    }
    const stem = name[0..if (std.mem.findScalar(u8, name, '.')) |dot| if (dot > 0) dot else name.len else name.len];
    return std.mem.endsWith(u8, stem, "Test") or std.mem.endsWith(u8, stem, "Tests") or std.mem.endsWith(u8, stem, "Spec");
}

pub const Outcome = union(enum) {
    red: []const u8,
    green: []const u8,
    /// Zero tests matched the filter (for example a newly-added test absent at base).
    not_at_base: []const u8,
    /// Head's test files failed to compile against the base tree in a Zig runner.
    build_error: []const u8,
    no_run: []const u8,
};

fn compare(
    arena: Allocator,
    io: Io,
    runtime: Runtime,
    input: Input,
    tree: []const u8,
    fork: []const u8,
    head: []const u8,
    applied: u32,
) Allocator.Error!Result {
    const base = git_facts.short(fork);
    const at_base = try one(arena, io, runtime, input, tree, true, applied);
    const base_prefix = switch (at_base) {
        .red => |why| try arena.print("fails at base {s} ({s})", .{ base, why }),
        .green => |why| return .{ .verdict = .not_red_at_base, .detail = try arena.print(
            "passes at base {s} with the head's {d} test file(s){s}: it proves nothing",
            .{ base, applied, try parenthesized(arena, why) },
        ) },
        .not_at_base => try arena.print("new test at head (not present at base {s})", .{base}),
        .build_error => |why| try arena.print(
            "fails to compile at base {s} with head's test(s) ({s})",
            .{ base, why },
        ),
        .no_run => |why| return .{ .detail = try arena.print("at base {s}: {s}", .{ base, why }) },
    };
    const need_explicit_head = switch (at_base) {
        .not_at_base, .build_error => true,
        .red, .green, .no_run => false,
    };
    if (need_explicit_head) {
        if (red_green.has_explicit_green_at(input.records, input.test_name, input.now)) {
            return .{
                .verdict = .verified,
                .detail = try arena.print("{s}; passes at head (recorded run)", .{base_prefix}),
            };
        }
    } else {
        for (input.records) |record| {
            if (std.mem.eql(u8, record.state, input.now) and
                red_green.green(record, input.test_name))
            {
                return .{
                    .verdict = .verified,
                    .detail = try arena.print("{s}; passes at head (recorded run)", .{base_prefix}),
                };
            }
        }
    }
    const at_head = try one(arena, io, runtime, input, input.cwd, false, applied);
    return finish_with_head(arena, base_prefix, head, at_head);
}

pub fn finish_with_head(
    arena: Allocator,
    base_prefix: []const u8,
    head: []const u8,
    at_head: Outcome,
) Allocator.Error!Result {
    return switch (at_head) {
        .green => |why| .{ .verdict = .verified, .detail = try arena.print(
            "{s}; passes at head {s}{s}",
            .{ base_prefix, git_facts.short(head), try parenthesized(arena, why) },
        ) },
        .red => |why| .{ .verdict = .not_green_at_head, .detail = try arena.print(
            "{s}; fails at head too ({s})",
            .{ base_prefix, why },
        ) },
        .not_at_base => |why| .{ .verdict = .not_green_at_head, .detail = try arena.print(
            "{s}; 0 tests matched at head {s}{s}",
            .{ base_prefix, git_facts.short(head), try parenthesized(arena, why) },
        ) },
        .build_error => |why| .{ .verdict = .not_green_at_head, .detail = try arena.print(
            "{s}; fails to compile at head ({s})",
            .{ base_prefix, why },
        ) },
        .no_run => |why| .{ .verdict = .not_green_at_head, .detail = try arena.print(
            "{s}; no result at head: {s}",
            .{ base_prefix, why },
        ) },
    };
}

/// Uses a recorded package step (such as `test_app`) when the caller named a test without an
/// explicit `package` override.
pub fn effective_test_name(
    test_name: red_green.Named,
    records: []const red_green.Record,
) red_green.Named {
    if (test_name.explicit_package) return test_name;
    const pkg = red_green.recorded_package(records, test_name) orelse return test_name;
    return .{
        .@"test" = test_name.@"test",
        .package = pkg,
        .explicit_package = true,
    };
}

pub const ZigPackage = enum {
    test_ymui,
    test_app,
    test_gui,
    test_tui,
    test_client,
    test_tools,
    test_server,
};

/// Maps a changed Zig test file path to its `zig build <step>` package target.
pub fn zig_package_for_path(path: []const u8) ?ZigPackage {
    if (!std.mem.endsWith(u8, path, ".zig")) return null;
    if (std.mem.startsWith(u8, path, "ui/ymui/")) return .test_ymui;
    if (std.mem.startsWith(u8, path, "ui/app/")) return .test_app;
    if (std.mem.startsWith(u8, path, "ui/gui/")) return .test_gui;
    if (std.mem.startsWith(u8, path, "ui/tui/")) return .test_tui;
    if (std.mem.startsWith(u8, path, "ui/client/")) return .test_client;
    if (std.mem.startsWith(u8, path, "tools/")) return .test_tools;
    if (std.mem.startsWith(u8, path, "server/")) return .test_server;
    return null;
}

/// Picks an inferred Zig package step when changed test files all belong to one package,
/// or when the test name prefix matches one of the changed packages.
pub fn infer_package_for_name(name: []const u8, inferred: std.EnumSet(ZigPackage)) ?ZigPackage {
    const count = inferred.count();
    if (count == 0) return null;
    if (count == 1) {
        var it = inferred.iterator();
        const only = it.next().?;
        return switch (only) {
            .test_server => null,
            else => only,
        };
    }
    const Hints = struct { needle: []const u8, pkg: ZigPackage };
    const hints = [_]Hints{
        .{ .needle = "ymui", .pkg = .test_ymui },
        .{ .needle = "scroll_hint", .pkg = .test_gui },
        .{ .needle = "cached SDL", .pkg = .test_gui },
        .{ .needle = "window:", .pkg = .test_gui },
        .{ .needle = "tui", .pkg = .test_tui },
        .{ .needle = "client", .pkg = .test_client },
        .{ .needle = "tools", .pkg = .test_tools },
    };
    for (hints) |h| {
        if (std.ascii.findIgnoreCase(name, h.needle) != null and inferred.contains(h.pkg)) {
            return h.pkg;
        }
    }
    return null;
}
fn parenthesized(arena: Allocator, why: []const u8) Allocator.Error![]const u8 {
    return if (why.len == 0) "" else arena.print(" ({s})", .{why});
}

fn seconds_left(io: Io, input: Input) u32 {
    if (input.stop.load(.acquire)) return 0;
    const elapsed = input.started.untilNow(io, .awake).toMilliseconds();
    return @intCast(@divTrunc(@max(0, TOTAL_MS_MAX - elapsed), 1000));
}

pub const BuiltCommand = struct {
    command: []const u8,
    whole: bool,
};

fn runner_has_name_filter(runner: *const checks.Runner) bool {
    for (runner.run) |word| {
        if (std.mem.find(u8, word, "{name}") != null or std.mem.find(u8, word, "{names}") != null) {
            return true;
        }
    }
    for (runner.env) |pair| {
        if (std.mem.find(u8, pair.value, "{name}") != null or
            std.mem.find(u8, pair.value, "{names}") != null)
        {
            return true;
        }
    }
    return false;
}

fn runner_has_args(runner: *const checks.Runner) bool {
    for (runner.run) |word| {
        if (std.mem.eql(u8, word, "{args}")) return true;
    }
    return false;
}

/// Builds the runner command for one `red_green` test from the project's `checks.json` runner.
/// When a runner configures default `args` (such as Zig's `["test_server", "-Dui=none"]`) and
/// filters by `{name}`/`{names}` without `dirs`, an implicit test name is passed as the filter
/// while `{args}` keeps `runner.args` instead of treating the test name as a build step.
pub fn build_command(
    arena: Allocator,
    runner: *const checks.Runner,
    test_name: red_green.Named,
) Allocator.Error!BuiltCommand {
    const has_filter = runner_has_name_filter(runner);
    const use_default_args = !test_name.explicit_package and has_filter and
        ((runner.args.len > 0 and (runner.dirs.len == 0 or red_green.whole(test_name))) or
            !runner_has_args(runner));
    if (use_default_args) {
        return .{
            .command = try checks.words(arena, runner, &.{}, &.{test_name.@"test"}),
            .whole = false,
        };
    }
    const is_whole = red_green.whole(test_name);
    const filters: []const []const u8 = if (is_whole) &.{} else &.{test_name.@"test"};
    return .{
        .command = try checks.words(arena, runner, &.{test_name.package}, filters),
        .whole = is_whole,
    };
}

fn one(
    arena: Allocator,
    io: Io,
    runtime: Runtime,
    input: Input,
    dir: []const u8,
    is_base: bool,
    applied: u32,
) Allocator.Error!Outcome {
    const available = seconds_left(io, input);
    if (available < 5) return .{ .no_run = "no time left in this script" };
    const config = try runtime.harness.checks.reread(arena);
    const runner = config.runner("tests") orelse
        return .{ .no_run = "the project has no tests runner (.ymir/checks.json runners)" };
    var timeout = @min(RUN_S_MAX, available);
    if (runner.timeout_s > 0) timeout = @min(timeout, runner.timeout_s);
    const test_name = effective_test_name(input.test_name, input.records);
    const built = try build_command(arena, runner, test_name);
    const command = try arena.print(
        "(cd -- {s} && {s})",
        .{ try checks.shell_quote(arena, dir), built.command },
    );
    const args = try std.json.Stringify.valueAlloc(
        arena,
        .{ .command = command, .timeout = timeout },
        .{},
    );
    switch (runtime.gate.check(.{
        .id = "red-green",
        .name = "bash",
        .args = args,
        .stop = input.stop,
    })) {
        .allow => {},
        .deny => |why| return .{ .no_run = try arena.dupe(u8, why) },
        .ask => |approval| return .{ .no_run = try arena.dupe(u8, approval.policy) },
    }
    const result = runtime.harness.run(arena, .bash, args, true, input.stop, .script);
    if (result.details_json.len == 0) return .{ .no_run = result.text };
    const Details = struct {
        exit: ?i64 = null,
        killed: ?[]const u8 = null,
        spill: ?[]const u8 = null,
    };
    const detail = std.json.parseFromSliceLeaky(
        Details,
        arena,
        result.details_json,
        .{ .ignore_unknown_fields = true },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .no_run = result.text },
    };
    // A stopped command or a shell that ended has no exit of its own.
    const no_exit: Outcome = .{ .no_run = try arena.print("no exit within {d} s", .{timeout}) };
    if (detail.killed != null) return no_exit;
    const exit = detail.exit orelse return no_exit;
    if (exit < 0) return no_exit;
    // A cut text names its spill file, which holds the whole output.
    const output = if (detail.spill) |file|
        Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(OUTPUT_BYTES_MAX)) catch result.text
    else
        result.text;
    const format = if (runner.format.len > 0) runner.format else "lines";
    var report = try parsers.parse(arena, config.parsers, format, output, .{ .io = io });
    if (exit != 0 and report.failures.len == 0) {
        report = try test_report.without_result(arena, report, .tests, exit, "", command, output);
    }
    return classify_outcome(
        arena,
        format,
        built,
        test_name,
        report,
        exit,
        output,
        is_base,
        applied,
    );
}

pub fn classify_outcome(
    arena: Allocator,
    format: []const u8,
    built: BuiltCommand,
    test_name: red_green.Named,
    report: test_report.Report,
    exit: i64,
    output: []const u8,
    is_base: bool,
    applied: u32,
) Allocator.Error!Outcome {
    if (exit == 0 and report.failed == 0 and report.failures.len == 0) {
        const zero_ran = report.passed == 0 and report.cached == 0 and
            report.cached_tests == 0 and
            (end_checks.is_zero_test_run(output) or
                (!built.whole and report.ok_uncounted == 0));
        if (zero_ran) return .{ .not_at_base = first_text(output) };
        return .{
            .green = if (report.cached > 0 and report.passed == 0) "the runner's cache" else "",
        };
    }
    for (report.failures) |failure| {
        if (std.mem.eql(u8, failure.name, test_report.NO_MATCH)) {
            return .{ .not_at_base = first_text(failure.message) };
        }
    }
    if (!built.whole and end_checks.is_zero_test_run(output)) {
        return .{ .not_at_base = first_text(output) };
    }
    for (report.failures) |failure| {
        const name = try red_green.failure_id(arena, failure.pkg, failure.name);
        if (red_green.matches(name, test_name.@"test")) {
            return .{ .red = first_text(failure.message) };
        }
        if (!built.whole and std.mem.eql(u8, format, "zig") and
            !std.mem.eql(u8, failure.name, "build") and
            std.mem.find(u8, failure.name, test_name.@"test") != null)
        {
            return .{ .red = first_text(failure.message) };
        }
    }
    if (built.whole) {
        return .{ .red = if (report.failures.len > 0)
            first_text(report.failures[0].message)
        else
            try arena.print("exit {d}", .{exit}) };
    }
    if (is_base and applied > 0 and std.mem.eql(u8, format, "zig") and report.failures.len > 0) {
        var all_build = true;
        for (report.failures) |failure| {
            if (!std.mem.eql(u8, failure.name, "build")) {
                all_build = false;
                break;
            }
        }
        if (all_build) return .{ .build_error = first_text(report.failures[0].message) };
    }
    if (report.failures.len > 0) {
        const failure = report.failures[0];
        return .{ .no_run = try arena.print("the test gave no result ({s}: {s})", .{
            try red_green.failure_id(arena, failure.pkg, failure.name),
            first_text(failure.message),
        }) };
    }
    return .{ .no_run = try arena.print("the test gave no result (exit {d})", .{exit}) };
}
fn first_text(text: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, text, SPACE);
    const first = trimmed[0 .. std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len];
    if (first.len <= 160) return first;
    var end: usize = 160;
    while (end > 0 and (first[end] & 0xc0) == 0x80) end -= 1;
    return first[0..end];
}

test "red_green_run: builds zig test command from checks config" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Reads the repo .ymir/checks.json and checks a named zig test uses test_server -Dui=none.
    const loaded = try checks.load(arena, testing.io, &.{".ymir/checks.json"});
    const repo_runner = loaded.config.runner("tests") orelse return error.MissingTestsRunner;
    const bare = switch (try red_green.names(
        arena,
        .{ .string = "done: signature and contract" },
        8,
    )) {
        .tests => |t| t[0],
        .why => return error.BadName,
    };
    const cmd_bare = try build_command(arena, repo_runner, bare);
    try testing.expect(!cmd_bare.whole);
    try testing.expectEqualStrings(
        "zig build test_server -Dui=none '-Dfilter=done: signature and contract'",
        cmd_bare.command,
    );

    // A Zig test name containing a dot still uses runner.args instead of splitting as a step name.
    const dotted = switch (try red_green.names(
        arena,
        .{ .string = "red_green.zig: parses named" },
        8,
    )) {
        .tests => |t| t[0],
        .why => return error.BadName,
    };
    const cmd_dotted = try build_command(arena, repo_runner, dotted);
    try testing.expect(!cmd_dotted.whole);
    try testing.expectEqualStrings(
        "zig build test_server -Dui=none '-Dfilter=red_green.zig: parses named'",
        cmd_dotted.command,
    );

    // Another Zig project's checks.json (not hard-coded to this repo).
    const other_zig: checks.Runner = .{
        .id = "tests",
        .run = &.{ "zig", "build", "{args}", "-Dfilter={name}" },
        .args = &.{"test"},
        .format = "zig",
    };
    const cmd_other = try build_command(arena, &other_zig, bare);
    try testing.expect(!cmd_other.whole);
    try testing.expectEqualStrings(
        "zig build test '-Dfilter=done: signature and contract'",
        cmd_other.command,
    );

    // Explicit package override still substitutes {args}.
    const obj_val = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        "{\"name\":\"ui widget\",\"package\":\"ui_test\"}",
        .{},
    );
    const explicit = switch (try red_green.names(arena, obj_val, 8)) {
        .tests => |t| t[0],
        .why => return error.BadName,
    };
    const cmd_explicit = try build_command(arena, repo_runner, explicit);
    try testing.expect(!cmd_explicit.whole);
    try testing.expectEqualStrings(
        "zig build ui_test '-Dfilter=ui widget'",
        cmd_explicit.command,
    );

    // Package-based runner with no default args keeps pkg.test behavior.
    const pkg_runner: checks.Runner = .{
        .id = "tests",
        .run = &.{ "sh", "run_tests.sh", "{args}" },
        .env = &.{.{ .key = "NAMES", .value = "{names}" }},
        .format = "tap",
    };
    const pkg_test = switch (try red_green.names(arena, .{ .string = "pk.red" }, 8)) {
        .tests => |t| t[0],
        .why => return error.BadName,
    };
    const cmd_pkg = try build_command(arena, &pkg_runner, pkg_test);
    try testing.expect(!cmd_pkg.whole);
    try testing.expectEqualStrings("NAMES=pk.red sh run_tests.sh pk", cmd_pkg.command);
}

test "red_green_run: classifies new-test-only-at-head, base pass, and compile-red cleanly" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const new_test: red_green.Named = .{
        .@"test" = "fix: handles empty input",
        .package = "fix: handles empty input",
    };
    const built: BuiltCommand = .{ .command = "zig build test_server", .whole = false };

    // 1. tools/test_impact.zig reports unmatched filter at base -> not_at_base (not could_not_run).
    const no_match_out = "error: no selected test matches \"fix: handles empty input\"\n";
    const no_match_rep = try test_report.without_result(
        arena,
        .{},
        .tests,
        1,
        "",
        built.command,
        no_match_out,
    );
    const out_missing = try classify_outcome(
        arena,
        "zig",
        built,
        new_test,
        no_match_rep,
        1,
        no_match_out,
        true,
        0,
    );
    try testing.expect(out_missing == .not_at_base);

    // 2. Exit 0 with 0 tests executed at base -> not_at_base (not false not_red_at_base).
    const zero_out = "All 0 tests passed.\n";
    const zero_rep = try test_report.parse(arena, .zig, zero_out);
    const out_zero = try classify_outcome(
        arena,
        "zig",
        built,
        new_test,
        zero_rep,
        0,
        zero_out,
        true,
        0,
    );
    try testing.expect(out_zero == .not_at_base);

    // 3. Existing test passes at base -> green (so compare returns genuine not_red_at_base).
    const pass_out = "All 1 tests passed.\n";
    const pass_rep = try test_report.parse(arena, .zig, pass_out);
    const out_pass = try classify_outcome(
        arena,
        "zig",
        built,
        new_test,
        pass_rep,
        0,
        pass_out,
        true,
        1,
    );
    try testing.expect(out_pass == .green);

    // 4. Zig compile error at base with head's test file -> build_error; at head -> no_run.
    const compile_out = "server/src/x_test.zig:10:5: error: no field named 'foo'\n";
    const compile_rep = try test_report.parse(arena, .zig, compile_out);
    const out_compile_base = try classify_outcome(
        arena,
        "zig",
        built,
        new_test,
        compile_rep,
        1,
        compile_out,
        true,
        1,
    );
    try testing.expect(out_compile_base == .build_error);
    const out_compile_head = try classify_outcome(
        arena,
        "zig",
        built,
        new_test,
        compile_rep,
        1,
        compile_out,
        false,
        1,
    );
    try testing.expect(out_compile_head == .no_run);

    // 5. finish_with_head verifies new test passing at head and catches 0-match/failure at head.
    const ok_res = try finish_with_head(
        arena,
        "new test at head (not present at base abc1234)",
        "def567890",
        .{ .green = "" },
    );
    try testing.expectEqual(red_green.Verdict.verified, ok_res.verdict);

    const typo_res = try finish_with_head(
        arena,
        "new test at head (not present at base abc1234)",
        "def567890",
        .{ .not_at_base = "All 0 tests passed." },
    );
    try testing.expectEqual(red_green.Verdict.not_green_at_head, typo_res.verdict);

    // 6. effective_test_name picks recorded package step for UI test filters.
    const recs = [_]red_green.Record{.{
        .kind = .tests,
        .items = &.{"test_app"},
        .names = &.{"fix: handles empty input"},
        .state = "def567890",
        .ok = true,
        .exit = 0,
        .passed = 1,
    }};
    const eff = effective_test_name(new_test, &recs);
    try testing.expect(eff.explicit_package);
    try testing.expectEqualStrings("test_app", eff.package);
}
test "red_green_run: infers UI test package from changed test paths" {
    const testing = std.testing;
    try testing.expectEqual(ZigPackage.test_ymui, zig_package_for_path("ui/ymui/scroll.zig").?);
    try testing.expectEqual(ZigPackage.test_app, zig_package_for_path("ui/app/sidebar_test.zig").?);
    try testing.expectEqual(ZigPackage.test_gui, zig_package_for_path("ui/gui/window_test.zig").?);
    var app_only: std.EnumSet(ZigPackage) = .empty;
    app_only.insert(.test_app);
    try testing.expectEqual(
        ZigPackage.test_app,
        infer_package_for_name("sidebar: dismissing", app_only).?,
    );
    var srv_only: std.EnumSet(ZigPackage) = .empty;
    srv_only.insert(.test_server);
    try testing.expectEqual(
        @as(?ZigPackage, null),
        infer_package_for_name("server: test", srv_only),
    );
    var multi: std.EnumSet(ZigPackage) = .empty;
    multi.insert(.test_ymui);
    multi.insert(.test_gui);
    multi.insert(.test_app);
    try testing.expectEqual(
        ZigPackage.test_ymui,
        infer_package_for_name("ymui scroll: continuous pixel axis", multi).?,
    );
}
