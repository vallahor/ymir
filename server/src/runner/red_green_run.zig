//! Verify a named test at the merge base and at HEAD when history has no pair.
const std = @import("std");
const builtin = @import("builtin");
const red_green = @import("../subagent/red_green.zig");
const git = @import("../subagent/risk_review.zig").git;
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
    while (changed.next()) |path| {
        if (!test_path(path)) continue;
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
    return compare(arena, io, run, input, base_tree, fork, head, applied);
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

const Outcome = union(enum) { red: []const u8, green: []const u8, no_run: []const u8 };

fn compare(arena: Allocator, io: Io, runtime: Runtime, input: Input, tree: []const u8, fork: []const u8, head: []const u8, applied: u32) Allocator.Error!Result {
    const base = git_facts.short(fork);
    const at_base = try one(arena, io, runtime, input, tree);
    const red_detail = switch (at_base) {
        .red => |why| try arena.print("fails at base {s} ({s})", .{ base, why }),
        .green => |why| return .{ .verdict = .not_red_at_base, .detail = try arena.print(
            "passes at base {s} with the head's {d} test file(s){s}: it proves nothing",
            .{ base, applied, try parenthesized(arena, why) },
        ) },
        .no_run => |why| return .{ .detail = try arena.print("at base {s}: {s}", .{ base, why }) },
    };
    for (input.records) |record| {
        if (std.mem.eql(u8, record.state, input.now) and red_green.green(record, input.test_name)) {
            return .{ .verdict = .verified, .detail = try arena.print("{s}; passes at head (recorded run)", .{red_detail}) };
        }
    }
    return switch (try one(arena, io, runtime, input, input.cwd)) {
        .green => |why| .{ .verdict = .verified, .detail = try arena.print("{s}; passes at head {s}{s}", .{
            red_detail, git_facts.short(head), try parenthesized(arena, why),
        }) },
        .red => |why| .{ .verdict = .not_green_at_head, .detail = try arena.print("{s}; fails at head too ({s})", .{ red_detail, why }) },
        .no_run => |why| .{ .verdict = .not_green_at_head, .detail = try arena.print("{s}; no result at head: {s}", .{ red_detail, why }) },
    };
}

fn parenthesized(arena: Allocator, why: []const u8) Allocator.Error![]const u8 {
    return if (why.len == 0) "" else arena.print(" ({s})", .{why});
}

fn seconds_left(io: Io, input: Input) u32 {
    if (input.stop.load(.acquire)) return 0;
    const elapsed = input.started.untilNow(io, .awake).toMilliseconds();
    return @intCast(@divTrunc(@max(0, TOTAL_MS_MAX - elapsed), 1000));
}

fn one(arena: Allocator, io: Io, runtime: Runtime, input: Input, dir: []const u8) Allocator.Error!Outcome {
    const available = seconds_left(io, input);
    if (available < 5) return .{ .no_run = "no time left in this script" };
    const config = try runtime.harness.checks.reread(arena);
    const runner = config.runner("tests") orelse return .{ .no_run = "the project has no tests runner (.ymir/checks.json runners)" };
    var timeout = @min(RUN_S_MAX, available);
    if (runner.timeout_s > 0) timeout = @min(timeout, runner.timeout_s);
    const test_name = input.test_name;
    const filters: []const []const u8 = if (red_green.whole(test_name)) &.{} else &.{test_name.@"test"};
    const words = try checks.words(arena, runner, &.{test_name.package}, filters);
    const command = try arena.print("(cd -- {s} && {s})", .{ try checks.shell_quote(arena, dir), words });
    const args = try std.json.Stringify.valueAlloc(arena, .{ .command = command, .timeout = timeout }, .{});
    switch (runtime.gate.check(.{ .id = "red-green", .name = "bash", .args = args, .stop = input.stop })) {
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
    const detail = std.json.parseFromSliceLeaky(Details, arena, result.details_json, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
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
    if (exit == 0) {
        if (report.failed == 0 and report.failures.len == 0) return .{
            .green = if (report.cached > 0 and report.passed == 0) "the runner's cache" else "",
        };
    } else if (report.failures.len == 0) {
        report = try test_report.without_result(arena, report, .tests, exit, "", command, output);
    }
    for (report.failures) |failure| {
        const name = try red_green.failure_id(arena, failure.pkg, failure.name);
        if (red_green.matches(name, test_name.@"test")) return .{ .red = first_text(failure.message) };
    }
    if (red_green.whole(test_name)) return .{ .red = if (report.failures.len > 0)
        first_text(report.failures[0].message)
    else
        try arena.print("exit {d}", .{exit}) };
    if (report.failures.len > 0) {
        const failure = report.failures[0];
        return .{ .no_run = try arena.print("the test gave no result ({s}: {s})", .{
            try red_green.failure_id(arena, failure.pkg, failure.name), first_text(failure.message),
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
