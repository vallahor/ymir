//! Host `WorkflowHooks.run_check` implementation backed by `checks/config.zig` and `Child`.
//! Runs project/language checkers in a workflow child's worktree (or project root) with a bounded
//! timeout so declarative `.check` stages verify real code across every supported language.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Clock = @import("../clock.zig").Clock;
const Child = @import("../process/child.zig");
const checks_config = @import("../checks/config.zig");
const languages = @import("../settings/languages.zig");
const platform_paths = @import("../platform/paths.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const workflow_runtime = @import("runtime.zig");

pub const DEFAULT_TIMEOUT_NS: u64 = 180 * std.time.ns_per_s;
const GIT_TIMEOUT_NS: u64 = 15 * std.time.ns_per_s;
const OUTPUT_BYTES_MAX: usize = 256 * 1024;
const DIAGNOSTIC_CAP_BYTES: usize = 8 * 1024;
const UNITS_MAX: usize = 8;
const PATHS_MAX: usize = 2048;

const SKIP_DIRS = std.StaticStringMap(void).initComptime(.{
    .{"vendor"}, .{"build"}, .{"node_modules"}, .{"dist"},  .{"target"},
    .{".git"},   .{".ymir"}, .{"__pycache__"},  .{".venv"},
});

pub const Options = struct {
    io: Io,
    clock: Clock,
    project_root: []const u8,
    work_dir: []const u8,
    base_commit: []const u8 = "",
    home: []const u8 = "",
    env: []const []const u8 = &.{},
    timeout_ns: u64 = DEFAULT_TIMEOUT_NS,
    stop: ?*const std.atomic.Value(bool) = null,
};

const Unit = struct {
    checker: usize,
    dir: []const u8,
    root: []const u8,
    files: std.ArrayList([]const u8) = .empty,
};

pub fn run(
    arena: Allocator,
    opts: Options,
) workflow_runtime.CallbackError!Scheduler.CheckResult {
    const work_dir = if (opts.work_dir.len > 0) opts.work_dir else opts.project_root;
    if (work_dir.len == 0) return .missing_config;

    const real_dir = Io.Dir.cwd().realPathFileAlloc(opts.io, work_dir, arena) catch work_dir;
    const path_env = find_path_env(opts.env);
    const table = try languages.merge(arena, &.{});

    var checks_files: std.ArrayList([]const u8) = .empty;
    if (opts.home.len > 0) {
        try checks_files.append(
            arena,
            try std.fs.path.join(arena, &.{ opts.home, ".ymir", "checks.json" }),
        );
    }
    if (opts.project_root.len > 0 and !std.mem.eql(u8, opts.project_root, work_dir)) {
        try checks_files.append(
            arena,
            try std.fs.path.join(arena, &.{ opts.project_root, ".ymir", "checks.json" }),
        );
    }
    try checks_files.append(
        arena,
        try std.fs.path.join(arena, &.{ real_dir, ".ymir", "checks.json" }),
    );

    const checkers = try checks_config.load(arena, opts.io, &table, checks_files.items);
    if (checkers.len == 0) return .missing_config;

    var changed: std.ArrayList([]const u8) = .empty;
    const in_git_repo = try collect_changed_files(arena, opts, real_dir, &changed);
    if (in_git_repo and changed.items.len == 0) return .passed;

    var units: std.ArrayList(Unit) = .empty;
    for (changed.items) |file| {
        try select_file(arena, opts.io, path_env, real_dir, file, checkers, &units);
    }

    if (units.items.len == 0) {
        try select_root_markers(arena, opts.io, path_env, real_dir, checkers, &units);
    }
    if (units.items.len == 0) return .missing_config;

    const began = Io.Timestamp.now(opts.io, .awake);
    var failures: std.ArrayList(u8) = .empty;
    var first_exit: ?i32 = null;

    const count = @min(units.items.len, UNITS_MAX);
    for (units.items[0..count]) |unit| {
        const rem_ns = remaining_ns(opts.io, began, opts.timeout_ns);
        if (rem_ns == 0) {
            if (first_exit == null) first_exit = 124;
            try append_failure(arena, &failures, checkers[unit.checker].id, "check timed out");
            break;
        }
        const checker = &checkers[unit.checker];
        const argv = try checks_config.fill(
            arena,
            checker.run,
            unit.files.items,
            unit.dir,
            unit.root,
        );
        if (argv.len == 0) continue;

        const out = run_child_safe(
            arena,
            opts.io,
            opts.clock,
            .{
                .argv = argv,
                .cwd = unit.dir,
                .env = opts.env,
                .capture_max = OUTPUT_BYTES_MAX,
            },
            rem_ns,
            opts.stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (first_exit == null) first_exit = 1;
                const msg = try arena.print("failed to start checker: {t}", .{err});
                try append_failure(arena, &failures, checker.id, msg);
                continue;
            },
        };

        const combined = try join_output(arena, out.stdout, out.stderr);
        if (out.timed_out) {
            if (first_exit == null) first_exit = 124;
            const msg = if (combined.len > 0)
                try arena.print("timed out\n{s}", .{combined})
            else
                "timed out";
            try append_failure(arena, &failures, checker.id, msg);
            continue;
        }

        switch (out.end) {
            .exited => |code| {
                if (code != 0) {
                    const exit_i32: i32 = @intCast(code);
                    if (first_exit == null) first_exit = exit_i32;
                    try append_failure(
                        arena,
                        &failures,
                        checker.id,
                        if (combined.len > 0) combined else try arena.print("exit {d}", .{code}),
                    );
                }
            },
            .signaled => |sig| {
                const exit_i32: i32 = 128 + @as(i32, @intCast(sig));
                if (first_exit == null) first_exit = exit_i32;
                try append_failure(
                    arena,
                    &failures,
                    checker.id,
                    if (combined.len > 0) combined else try arena.print("signal {d}", .{sig}),
                );
            },
            .failed_start => |why| {
                if (first_exit == null) first_exit = 127;
                try append_failure(
                    arena,
                    &failures,
                    checker.id,
                    try arena.print("failed to start: {t}", .{why.reason}),
                );
            },
            .crashed => {
                if (first_exit == null) first_exit = 1;
                try append_failure(
                    arena,
                    &failures,
                    checker.id,
                    if (combined.len > 0) combined else "checker crashed",
                );
            },
        }
    }

    if (first_exit) |code| {
        return .{ .failed = .{
            .exit_code = code,
            .output = std.mem.trimEnd(u8, failures.items, &std.ascii.whitespace),
        } };
    }
    return .passed;
}

fn find_path_env(env: []const []const u8) []const u8 {
    for (env) |entry| {
        if (std.mem.cutPrefix(u8, entry, "PATH=")) |val| return val;
    }
    if (std.c.getenv("PATH")) |raw| return std.mem.span(raw);
    return "";
}

fn remaining_ns(io: Io, began: Io.Timestamp, limit_ns: u64) u64 {
    const elapsed = began.durationTo(Io.Timestamp.now(io, .awake)).toNanoseconds();
    if (elapsed <= 0) return limit_ns;
    const used: u64 = @intCast(elapsed);
    return if (used >= limit_ns) 0 else limit_ns - used;
}

fn collect_changed_files(
    arena: Allocator,
    opts: Options,
    real_dir: []const u8,
    paths: *std.ArrayList([]const u8),
) Allocator.Error!bool {
    const top_raw = try run_git(
        arena,
        opts,
        real_dir,
        &.{ "git", "rev-parse", "--show-toplevel" },
    );
    const toplevel = std.mem.trimEnd(u8, top_raw orelse return false, "\r\n");
    if (toplevel.len == 0) return false;
    const real_top = Io.Dir.cwd().realPathFileAlloc(opts.io, toplevel, arena) catch toplevel;
    if (!std.mem.eql(u8, real_dir, real_top)) {
        if ((try run_git(arena, opts, real_dir, &.{ "git", "check-ignore", "-q", "." })) != null) {
            return false;
        }
    }

    const status_out = try run_git(
        arena,
        opts,
        real_dir,
        &.{ "git", "status", "--porcelain", "-z", "--untracked-files=all", "--", "." },
    );
    const status_txt = status_out orelse return false;
    var status_entries = std.mem.splitScalar(u8, status_txt, 0);
    while (status_entries.next()) |entry| {
        if (entry.len < 4) continue;
        if (entry[0] == 'R' or entry[1] == 'R' or entry[0] == 'C' or entry[1] == 'C') {
            _ = status_entries.next();
        }
        if (entry[0] == 'D' or entry[1] == 'D') continue;
        try append_if_eligible(arena, real_top, real_dir, entry[3..], paths);
    }

    // Also include files committed on the worktree branch since its base commit.
    if (opts.base_commit.len > 0) {
        const range = try arena.print("{s}..HEAD", .{opts.base_commit});
        const diff_out = try run_git(
            arena,
            opts,
            real_dir,
            &.{ "git", "diff", "--name-only", "--diff-filter=d", "-z", range, "--", "." },
        );
        const diff_txt = diff_out orelse return false;
        var entries = std.mem.splitScalar(u8, diff_txt, 0);
        while (entries.next()) |rel| {
            if (rel.len == 0) continue;
            try append_if_eligible(arena, real_top, real_dir, rel, paths);
        }
    } else if (paths.items.len == 0 and opts.project_root.len > 0 and
        !std.mem.eql(u8, opts.work_dir, opts.project_root))
    {
        const diff_out = try run_git(
            arena,
            opts,
            real_dir,
            &.{
                "git",             "diff-tree", "--no-commit-id", "--name-only",
                "--diff-filter=d", "-r",        "-z",             "HEAD",
                "--",              ".",
            },
        );
        const diff_txt = diff_out orelse return false;
        var entries = std.mem.splitScalar(u8, diff_txt, 0);
        while (entries.next()) |rel| {
            if (rel.len == 0) continue;
            try append_if_eligible(arena, real_top, real_dir, rel, paths);
        }
    }
    return true;
}

fn run_git(
    arena: Allocator,
    opts: Options,
    cwd: []const u8,
    argv: []const []const u8,
) Allocator.Error!?[]const u8 {
    const out = run_child_safe(
        arena,
        opts.io,
        opts.clock,
        .{
            .argv = argv,
            .cwd = cwd,
            .env = opts.env,
            .capture_max = OUTPUT_BYTES_MAX,
        },
        @min(opts.timeout_ns, GIT_TIMEOUT_NS),
        opts.stop,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (out.timed_out) return null;
    switch (out.end) {
        .exited => |code| if (code == 0) return out.stdout,
        else => {},
    }
    return null;
}

fn run_child_safe(
    arena: Allocator,
    io: Io,
    clock: Clock,
    options: Child.Options,
    timeout_ns: ?u64,
    stop: ?*const std.atomic.Value(bool),
) Child.RunError!Child.Output {
    const Worker = struct {
        io: Io,
        clock: Clock,
        options: Child.Options,
        timeout_ns: ?u64,
        stop: ?*const std.atomic.Value(bool),
        worker_arena: std.heap.ArenaAllocator,
        result: Child.RunError!Child.Output = error.SystemResources,

        fn exec(self: *@This()) void {
            self.result = Child.run_controlled(
                self.worker_arena.allocator(),
                self.io,
                self.clock,
                self.options,
                self.timeout_ns,
                self.stop,
            );
        }
    };

    var worker: Worker = .{
        .io = io,
        .clock = clock,
        .options = options,
        .timeout_ns = timeout_ns,
        .stop = stop,
        .worker_arena = .init(std.heap.page_allocator),
    };
    defer worker.worker_arena.deinit();

    const thread = std.Thread.spawn(.{}, Worker.exec, .{&worker}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.SystemResources,
    };
    thread.join();

    const raw = try worker.result;
    const stdout = try arena.dupe(u8, raw.stdout);
    const stderr = try arena.dupe(u8, raw.stderr);
    return .{
        .end = raw.end,
        .killed = raw.killed,
        .timed_out = raw.timed_out,
        .stdout = stdout,
        .stderr = stderr,
        .stdout_total = raw.stdout_total,
        .stderr_total = raw.stderr_total,
    };
}

fn append_if_eligible(
    arena: Allocator,
    repo_top: []const u8,
    work_dir: []const u8,
    rel: []const u8,
    paths: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (paths.items.len >= PATHS_MAX) return;
    const full = try std.fs.path.join(arena, &.{ repo_top, rel });
    const sub_rel = if (std.mem.eql(u8, full, work_dir))
        ""
    else if (std.mem.startsWith(u8, full, work_dir) and
        full.len > work_dir.len and full[work_dir.len] == '/')
        full[work_dir.len + 1 ..]
    else
        return;
    var parts = std.mem.splitScalar(u8, sub_rel, '/');
    while (parts.next()) |part| {
        if (SKIP_DIRS.has(part)) return;
    }
    for (paths.items) |existing| {
        if (std.mem.eql(u8, existing, full)) return;
    }
    try paths.append(arena, full);
}

fn select_file(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    cwd: []const u8,
    file: []const u8,
    checkers: []checks_config.Checker,
    units: *std.ArrayList(Unit),
) Allocator.Error!void {
    for (checkers, 0..) |*checker, i| {
        if (!checker.enabled or checker.run.len == 0 or checker.run[0].len == 0) continue;
        if (!checker.matches(file)) continue;
        if (!try checker_available(arena, io, path_env, checker)) continue;

        const folder = std.fs.path.dirname(file) orelse cwd;
        const root = root_of(io, cwd, folder, checker.markers);
        const dir = if (checker.per == .root) root else folder;
        try append_unit(arena, units, i, dir, root, file, checker.per);
        return;
    }
}

fn select_root_markers(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    cwd: []const u8,
    checkers: []checks_config.Checker,
    units: *std.ArrayList(Unit),
) Allocator.Error!void {
    for (checkers, 0..) |*checker, i| {
        if (!checker.enabled or checker.run.len == 0 or checker.run[0].len == 0) continue;
        if (checker.per != .root or checker.markers.len == 0) continue;
        if (!has_any_marker(io, cwd, checker.markers)) continue;
        if (!try checker_available(arena, io, path_env, checker)) continue;
        try append_unit(arena, units, i, cwd, cwd, null, .root);
    }
}

fn checker_available(
    arena: Allocator,
    io: Io,
    path_env: []const u8,
    checker: *checks_config.Checker,
) Allocator.Error!bool {
    if (checker.available) |avail| return avail;
    const found = (try platform_paths.find_program(arena, io, path_env, checker.run[0])) != null;
    checker.available = found;
    return found;
}

fn append_unit(
    arena: Allocator,
    units: *std.ArrayList(Unit),
    checker: usize,
    dir: []const u8,
    root: []const u8,
    file: ?[]const u8,
    per: checks_config.Per,
) Allocator.Error!void {
    if (per != .file) {
        for (units.items) |*unit| {
            if (unit.checker == checker and std.mem.eql(u8, unit.dir, dir)) {
                if (file) |f| try unit.files.append(arena, f);
                return;
            }
        }
    }
    var unit: Unit = .{ .checker = checker, .dir = dir, .root = root };
    if (file) |f| try unit.files.append(arena, f);
    try units.append(arena, unit);
}

fn has_any_marker(io: Io, dir: []const u8, markers: []const []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    for (markers) |marker| {
        const joined = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, marker }) catch continue;
        if (Io.Dir.cwd().access(io, joined, .{})) |_| return true else |_| {}
    }
    return false;
}

fn root_of(io: Io, cwd: []const u8, start: []const u8, markers: []const []const u8) []const u8 {
    if (markers.len == 0) return cwd;
    var cur = start;
    while (true) {
        if (has_any_marker(io, cur, markers)) return cur;
        if (std.mem.eql(u8, cur, cwd)) return cwd;
        const parent = std.fs.path.dirname(cur) orelse return cwd;
        if (std.mem.eql(u8, parent, cur)) return cwd;
        cur = parent;
    }
}

fn join_output(
    arena: Allocator,
    stdout: []const u8,
    stderr: []const u8,
) Allocator.Error![]const u8 {
    const trim_out = std.mem.trim(u8, stdout, "\r\n");
    const trim_err = std.mem.trim(u8, stderr, "\r\n");
    if (trim_out.len == 0) return trim_err;
    if (trim_err.len == 0) return trim_out;
    return arena.print("{s}\n{s}", .{ trim_out, trim_err });
}

fn append_failure(
    arena: Allocator,
    out: *std.ArrayList(u8),
    id: []const u8,
    detail: []const u8,
) Allocator.Error!void {
    if (out.items.len >= DIAGNOSTIC_CAP_BYTES) return;
    if (out.items.len > 0) try out.append(arena, '\n');
    const header = try arena.print("{s}: ", .{id});
    try out.appendSlice(arena, header);
    const budget = DIAGNOSTIC_CAP_BYTES -| out.items.len;
    if (detail.len <= budget) {
        try out.appendSlice(arena, detail);
    } else if (budget > 32) {
        var cut = budget - 24;
        while (cut > 0 and (detail[cut] & 0xC0) == 0x80) : (cut -= 1) {}
        try out.appendSlice(arena, detail[0..cut]);
        try out.appendSlice(arena, "\n...[output truncated]");
    }
}

test "workflow check_hook: returns missing_config in empty directory" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var clk = @import("../clock.zig").SystemClock.init(testing.io);
    const res = try run(arena, .{
        .io = testing.io,
        .clock = clk.clock(),
        .project_root = dir,
        .work_dir = dir,
    });
    try testing.expect(res == .missing_config);
}

test "workflow check_hook: runs configured root checker from .ymir/checks.json (pass and fail)" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "marker.txt", .data = "ok\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data =
        \\{"checks":[{"id":"custom_ok","per":"root","markers":["marker.txt"],"run":["true"]}]}
        ,
    });

    var clk = @import("../clock.zig").SystemClock.init(testing.io);
    const pass_res = try run(arena, .{
        .io = testing.io,
        .clock = clk.clock(),
        .project_root = dir,
        .work_dir = dir,
    });
    try testing.expect(pass_res == .passed);

    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data =
        \\{"checks":[{"id":"custom_fail","per":"root","markers":["marker.txt"],"run":["false"]}]}
        ,
    });
    const fail_res = try run(arena, .{
        .io = testing.io,
        .clock = clk.clock(),
        .project_root = dir,
        .work_dir = dir,
    });
    try testing.expect(fail_res == .failed);
    try testing.expectEqual(@as(i32, 1), fail_res.failed.exit_code);
    try testing.expect(std.mem.find(u8, fail_res.failed.output, "custom_fail") != null);
}

test "workflow check_hook: succeeds while thread owns an active Loop" {
    const testing = std.testing;
    const Loop = @import("../loop/loop.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "marker.txt", .data = "ok\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data =
        \\{"checks":[{"id":"loop_ok","per":"root","markers":["marker.txt"],"run":["true"]}]}
        ,
    });

    var clk = @import("../clock.zig").SystemClock.init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, clk.clock(), .{ .post_max = 16 });
    defer loop.deinit();

    const res = try run(arena, .{
        .io = testing.io,
        .clock = clk.clock(),
        .project_root = dir,
        .work_dir = dir,
    });
    try testing.expect(res == .passed);
}

test "workflow check_hook: skips root checkers on untouched git repo" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);

    try tmp.dir.createDirPath(testing.io, ".ymir");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "marker.txt", .data = "ok\n" });
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = ".ymir/checks.json",
        .data =
        \\{"checks":[{"id":"root_fail","per":"root","markers":["marker.txt"],"run":["false"]}]}
        ,
    });

    var clk = @import("../clock.zig").SystemClock.init(testing.io);
    const git_opts: Options = .{
        .io = testing.io,
        .clock = clk.clock(),
        .project_root = dir,
        .work_dir = dir,
    };
    try testing.expect((try run_git(arena, git_opts, dir, &.{ "git", "init" })) != null);
    try testing.expect((try run_git(arena, git_opts, dir, &.{ "git", "add", "." })) != null);
    try testing.expect((try run_git(arena, git_opts, dir, &.{
        "git", "-c", "user.name=test", "-c", "user.email=test@example.com", "commit", "-m", "init",
    })) != null);
    const head_raw = (try run_git(arena, git_opts, dir, &.{ "git", "rev-parse", "HEAD" })) orelse
        return error.TestUnexpectedResult;
    const base_commit = std.mem.trimEnd(u8, head_raw, "\r\n");

    const res = try run(arena, .{
        .io = testing.io,
        .clock = clk.clock(),
        .project_root = dir,
        .work_dir = dir,
        .base_commit = base_commit,
    });
    try testing.expect(res == .passed);
}
