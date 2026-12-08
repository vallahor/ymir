//! The gate of a revision, on macOS, Linux and Windows: `zig build gate -- REV`
//! (docs/gate.md).
//!
//!   gate --zig ZIG [--fff LIB] [--out DIR] [--path DIRS]
//!        [--steps a,b] [--jobs N] [--case-jobs N] [--tag] [--keep] REV
//!
//! Run it from a checkout. It makes a shared clone of the repository at REV in a new folder
//! under the user cache folder (outside any git repository), with its own HOME and TMPDIR
//! (USERPROFILE, TEMP and TMP on Windows). It runs each step with ZIG in the clone and writes
//! OUT/gate-SHA/: STEP.log per step, env.txt (zig, revision and folders), root (the clone
//! folder) and summary.txt with one line per step and DONE at the end. --tag makes the local
//! tag green/SHA on REV when every step ran and passed. The clone folder is removed at the end
//! unless --keep.
//! Exit 0 when every step exits 0, 1 when a step or the clone fails, 2 on a usage error.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const disk = @import("disk.zig");
const triage = @import("triage.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const USAGE = "usage: gate --zig ZIG [--fff LIB] " ++
    "[--out DIR] [--path DIRS] [--steps a,b] [--jobs N] [--case-jobs N] [--tag] [--keep] " ++
    "REV\n";
const GIT_SECONDS_MAX = 600;
/// The folder of rg on macOS (AGENTS.md "Build and test"), put first on PATH when it exists.
const HOMEBREW_BIN = "/opt/homebrew/bin";
/// The fff library that ymir-server loads (server/src/search/fff.zig LIBRARY_NAME).
pub const FFF_LIBRARY = switch (builtin.os.tag) {
    .macos => "libfff_c.dylib",
    .windows => "libfff_c.dll",
    else => "libfff_c.so",
};
const PATH_SEPARATOR = if (builtin.os.tag == .windows) ";" else ":";

/// The gate steps, in the order they run.
pub const Step = enum {
    disk,
    fetch,
    fmt,
    @"test",
    conformance,
    doc_check,
    headless,
};
pub const StepSet = std.enums.EnumSet(Step);

/// The steps of a gate with no --steps: all of them.
pub const DEFAULT_STEPS: StepSet = .full;

/// The steps of a comma list; an empty list is the default steps.
pub fn parse_steps(text: []const u8) error{UnknownStep}!StepSet {
    if (text.len == 0) return DEFAULT_STEPS;
    var set: StepSet = .empty;
    var it = std.mem.splitScalar(u8, text, ',');
    while (it.next()) |name| {
        const step = std.meta.stringToEnum(Step, name) orelse return error.UnknownStep;
        set.insert(step);
    }
    return set;
}

/// How a step's program ended.
pub const StepEnd = union(enum) {
    exited: u8,
    signal: u32,
    /// A Windows exception code.
    crashed: u32,
    not_started: []const u8,
};

/// The summary line of a step. A signal gives 128 plus its number, as a POSIX shell does.
pub fn write_step_line(w: *Io.Writer, step: Step, end: StepEnd) Io.Writer.Error!void {
    switch (end) {
        .exited => |code| try w.print("{t} exit {d}\n", .{ step, code }),
        .signal => |number| try w.print("{t} exit {d}\n", .{ step, @as(u64, 128) + number }),
        .crashed => |code| try w.print("{t} crashed 0x{X}\n", .{ step, code }),
        .not_started => |why| try w.print("{t} not started: {s}\n", .{ step, why }),
    }
}

/// The summary line of the disk step: `disk exit CODE` followed by both readings.
pub fn write_disk_step_line(w: *Io.Writer, report: disk.Report) Io.Writer.Error!void {
    const code: u8 = if (report.ok()) 0 else 1;
    try w.print("disk exit {d} ", .{code});
    try disk.write_summary_readings(w, report);
    try w.writeByte('\n');
}

/// The `.global_cache_dir` string of the ZON that `zig env` prints, with its `\\` and `\"`
/// escapes undone; null when it has none.
pub fn global_cache_dir(arena: Allocator, zon: []const u8) error{OutOfMemory}!?[]const u8 {
    const key = ".global_cache_dir = \"";
    const start = (std.mem.find(u8, zon, key) orelse return null) + key.len;
    var dir: std.ArrayList(u8) = .empty;
    var i = start;
    while (i < zon.len) : (i += 1) {
        switch (zon[i]) {
            '"' => return dir.items,
            '\\' => {
                i += 1;
                if (i >= zon.len) return null;
                try dir.append(arena, zon[i]);
            },
            else => try dir.append(arena, zon[i]),
        }
    }
    return null;
}

const Options = struct {
    zig: []const u8 = "",
    fff: []const u8 = "",
    out: []const u8 = "",
    path: []const u8 = "",
    steps: StepSet = DEFAULT_STEPS,
    jobs: u16 = 2,
    /// The headless scripts at a time; 0: twice `jobs`.
    case_jobs: u16 = 0,
    /// Tag REV green/SHA in the repository when every default step ran and passed.
    tag: bool = false,
    keep: bool = false,
    rev: []const u8 = "",
};

fn parse_options(args: []const []const u8) error{Usage}!Options {
    var o: Options = .{};
    var positional: u32 = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        const Flag = enum {
            @"--zig",
            @"--fff",
            @"--out",
            @"--path",
            @"--steps",
            @"--jobs",
            @"--case-jobs",
            @"--tag",
            @"--keep",
        };
        const flag = std.meta.stringToEnum(Flag, arg) orelse {
            switch (positional) {
                0 => o.rev = arg,
                else => return error.Usage,
            }
            positional += 1;
            continue;
        };
        if (flag == .@"--keep") {
            o.keep = true;
            continue;
        }
        if (flag == .@"--tag") {
            o.tag = true;
            continue;
        }
        i += 1;
        if (i >= args.len) return error.Usage;
        const value = args[i];
        switch (flag) {
            .@"--zig" => o.zig = value,
            .@"--fff" => o.fff = value,
            .@"--out" => o.out = value,
            .@"--path" => o.path = value,
            .@"--steps" => o.steps = parse_steps(value) catch return error.Usage,
            .@"--jobs" => o.jobs = std.fmt.parseInt(u16, value, 10) catch return error.Usage,
            .@"--case-jobs" => {
                o.case_jobs = std.fmt.parseInt(u16, value, 10) catch return error.Usage;
                if (o.case_jobs == 0) return error.Usage;
            },
            .@"--keep", .@"--tag" => unreachable,
        }
    }
    if (o.zig.len == 0 or o.rev.len == 0) return error.Usage;
    return o;
}
pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    var arena_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buffer: [4096]u8 = undefined;
    var err_buffer: [1024]u8 = undefined;
    var out_file = Io.File.stdout().writer(io, &out_buffer);
    var err_file = Io.File.stderr().writer(io, &err_buffer);
    const output: common.Output = .{ .out = &out_file.interface, .err = &err_file.interface };

    const options = parse_options(args) catch {
        try output.print_err(USAGE, .{});
        return 2;
    };
    return gate(arena, io, output, init.environ_map, options) catch |err| switch (err) {
        error.Fatal => 1,
        else => |e| return e,
    };
}

const GateError = error{ Fatal, OutOfMemory } || Io.Writer.Error;

fn fatal(output: common.Output, comptime format: []const u8, args: anytype) GateError {
    try output.print_err("gate: " ++ format ++ "\n", args);
    return error.Fatal;
}

/// The trimmed stdout of a git command in cwd, or a fatal error with its stderr.
fn git_text(
    arena: Allocator,
    io: Io,
    output: common.Output,
    argv: []const []const u8,
) GateError![]const u8 {
    const r = try common.run(arena, io, argv, .{ .timeout_seconds = GIT_SECONDS_MAX });
    if (!r.ok()) return fatal(output, "{s}\n{s}", .{ r.failure orelse "git failed", r.stderr });
    return std.mem.trim(u8, r.stdout, " \t\r\n");
}

fn gate(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
) GateError!u8 {
    const cwd = Io.Dir.cwd();
    const repo = try git_text(arena, io, output, &.{ "git", "rev-parse", "--show-toplevel" });
    const commit = try git_text(arena, io, output, &.{
        "git",                                             "-C", repo, "rev-parse", "--verify",
        try arena.print("{s}^{{commit}}", .{options.rev}),
    });
    if (commit.len < 8) return fatal(output, "{s}: not a commit", .{options.rev});
    const sha = commit[0..8];
    const cache = try common.user_cache_dir(arena, environ) orelse
        return fatal(output, "no user cache folder: set HOME (LOCALAPPDATA on Windows)", .{});
    const fff = if (options.fff.len > 0)
        options.fff
    else if (environ.get("YMIR_FFF_LIB")) |lib|
        lib
    else
        try common.join(arena, &.{ cache, "ymir-gate", "current", FFF_LIBRARY });

    const out_root = if (options.out.len > 0)
        options.out
    else
        try common.join(arena, &.{ repo, ".ymir/local/runs" });
    const out = try common.join(arena, &.{ out_root, try arena.print("gate-{s}", .{sha}) });
    cwd.createDirPath(io, out) catch |err| return fatal(output, "{s}: {t}", .{ out, err });
    const gate_base = try common.join(arena, &.{ cache, "ymir-gate" });
    cwd.createDirPath(io, gate_base) catch |err|
        return fatal(output, "{s}: {t}", .{ gate_base, err });
    const root = common.private_root(arena, io, gate_base, "yg") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.RootUnavailable => return fatal(output, "{s}: no new folder", .{gate_base}),
    };
    const status = gate_in_root(arena, io, output, environ, options, .{
        .repo = repo,
        .commit = commit,
        .out = out,
        .root = root,
        .fff = fff,
    });
    if (options.keep) {
        try output.print("gate: kept {s}\n", .{root});
    } else {
        cwd.deleteTree(io, root) catch |err|
            try output.print_err("gate: {s} not removed: {t}\n", .{ root, err });
    }
    return status;
}

const Places = struct {
    repo: []const u8,
    commit: []const u8,
    out: []const u8,
    root: []const u8,
    fff: []const u8,
};

fn gate_in_root(
    arena: Allocator,
    io: Io,
    output: common.Output,
    environ: *const std.process.Environ.Map,
    options: Options,
    places: Places,
) GateError!u8 {
    const cwd = Io.Dir.cwd();
    const out = places.out;
    const root = places.root;
    const fff = places.fff;
    const sha = places.commit[0..8];
    try write_file(output, io, try common.join(arena, &.{ out, "root" }), try arena.print(
        "{s}\n",
        .{root},
    ));

    const summary_path = try common.join(arena, &.{ out, "summary.txt" });
    const summary_file = cwd.createFile(io, summary_path, .{}) catch |err|
        return fatal(output, "{s}: {t}", .{ summary_path, err });
    defer summary_file.close(io);
    var summary_buffer: [1024]u8 = undefined;
    var summary_writer = summary_file.writer(io, &summary_buffer);
    const summary = &summary_writer.interface;

    // env.txt: the zig, the revision and the folders. Written before disk and clone so
    // early failures still leave revision metadata for triage.
    var env_text: Io.Writer.Allocating = .init(arena);
    const e = &env_text.writer;
    const version = try common.run(arena, io, &.{ options.zig, "version" }, .{
        .timeout_seconds = GIT_SECONDS_MAX,
    });
    try e.print("zig {s} {s} rev {s}\n", .{
        options.zig,
        std.mem.trim(u8, version.stdout, " \t\r\n"),
        sha,
    });
    try e.print("root {s}\nfff {s}{s}\n", .{
        root,
        fff,
        if (common.exists(io, cwd, fff)) "" else " (missing)",
    });
    try write_file(output, io, try common.join(arena, &.{ out, "env.txt" }), env_text.written());

    // Run the disk check first, in-process, before cloning or compiling anything.
    if (options.steps.contains(.disk)) {
        const cache_path = try disk.resolve_cache_path(arena, environ, places.repo, false, "");
        const report = disk.check(io, root, cache_path);
        var log_text: Io.Writer.Allocating = .init(arena);
        try disk.write_report(&log_text.writer, report, root, cache_path);
        const log = try common.join(arena, &.{ out, "disk.log" });
        try write_file(output, io, log, log_text.written());
        var readings_text: Io.Writer.Allocating = .init(arena);
        try disk.write_summary_readings(&readings_text.writer, report);
        try output.print("gate: disk: {s}\n", .{readings_text.written()});
        try write_disk_step_line(summary, report);
        try summary.flush();
        if (!report.ok()) {
            try summary.writeAll("DONE\n");
            try summary.flush();
            try output.print("gate: {s}\n", .{summary_path});
            triage.run_for_gate(arena, io, output, out, places.repo, places.commit) catch |err|
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => try output.print_err("gate: triage failed: {t}\n", .{err}),
                };
            if (options.tag) try tag_green(arena, io, output, places, .{
                .failed = true,
                .default_steps = options.steps.supersetOf(DEFAULT_STEPS),
            });
            return 1;
        }
    }

    var remaining = options.steps;
    remaining.remove(.disk);
    if (remaining.count() == 0) {
        try summary.writeAll("DONE\n");
        try summary.flush();
        try output.print("gate: {s}\n", .{summary_path});
        if (options.tag) try tag_green(arena, io, output, places, .{
            .failed = false,
            .default_steps = options.steps.supersetOf(DEFAULT_STEPS),
        });
        return 0;
    }

    const src = try common.join(arena, &.{ root, "src" });
    const clone_failure = try common.shared_clone(arena, io, places.repo, places.commit, src);
    if (clone_failure) |failed| {
        try output.print_err("gate: clone: {s}\n{s}", .{
            failed.failure orelse "failed",
            failed.stderr,
        });
        try summary.print("clone exit {d}\nDONE\n", .{failed.exit orelse 1});
        try summary.flush();
        return 1;
    }

    var env = try environ.clone(arena);
    // The steps run under their own home and temporary folder, outside any git repository.
    const home = try common.join(arena, &.{ root, ".home" });
    const tmp = try common.join(arena, &.{ root, ".tmp" });
    for ([_][]const u8{ home, tmp }) |dir| {
        cwd.createDirPath(io, dir) catch |err| return fatal(output, "{s}: {t}", .{ dir, err });
    }
    if (builtin.os.tag == .windows) {
        try env.put("USERPROFILE", home);
        try env.put("TEMP", tmp);
        try env.put("TMP", tmp);
    } else {
        try env.put("HOME", home);
        try env.put("TMPDIR", tmp);
    }
    try env.put("YMIR_FFF_LIB", fff);
    // The zig cache stays where it was (by default under the old HOME), so the clone does not
    // fetch and build every package again.
    if (env.get("ZIG_GLOBAL_CACHE_DIR") == null) {
        const zig_env = try common.run(arena, io, &.{ options.zig, "env" }, .{
            .timeout_seconds = GIT_SECONDS_MAX,
        });
        if (try global_cache_dir(arena, zig_env.stdout)) |dir| {
            try env.put("ZIG_GLOBAL_CACHE_DIR", dir);
        }
    }
    // The nested builds keep their own local cache and do not report to this build's progress.
    _ = env.swapRemove("ZIG_LOCAL_CACHE_DIR");
    _ = env.swapRemove("ZIG_PROGRESS");
    var path_first = options.path;
    if (path_first.len == 0 and builtin.os.tag == .macos and common.exists(io, cwd, HOMEBREW_BIN)) {
        path_first = HOMEBREW_BIN;
    }
    if (path_first.len > 0) {
        const old = env.get("PATH") orelse "";
        try env.put("PATH", try arena.print("{s}{s}{s}", .{ path_first, PATH_SEPARATOR, old }));
    }
    // Put this build's zig folder first on PATH so child steps do not hit a version-manager shim
    // that breaks under the gate's private HOME.
    if (std.fs.path.dirname(options.zig)) |zig_dir| {
        if (zig_dir.len > 0) {
            const old = env.get("PATH") orelse "";
            try env.put("PATH", try arena.print("{s}{s}{s}", .{ zig_dir, PATH_SEPARATOR, old }));
        }
    }

    var failed = false;
    const jobs = try arena.print("-j{d}", .{options.jobs});
    const case_jobs: u32 = if (options.case_jobs > 0)
        options.case_jobs
    else
        2 * @as(u32, options.jobs);
    const headless_times = try common.join(arena, &.{ out, "headless-times.txt" });
    for (std.enums.values(Step)) |step| {
        if (step == .disk or !options.steps.contains(step)) continue;
        const argv = try step_argv(arena, step, .{
            .zig = options.zig,
            .jobs = jobs,
            .case_jobs = case_jobs,
            .headless_times = headless_times,
            .conformance = options.steps.contains(.conformance),
        });
        const log = try common.join(arena, &.{ out, try arena.print("{t}.log", .{step}) });
        try output.print("gate: {t}\n", .{step});
        const end = run_logged(io, argv, src, log, &env);
        if (end != .exited or end.exited != 0) failed = true;
        try write_step_line(summary, step, end);
        try summary.flush();
    }
    try summary.writeAll("DONE\n");
    try summary.flush();
    try output.print("gate: {s}\n", .{summary_path});
    if (failed) {
        triage.run_for_gate(arena, io, output, out, src, places.commit) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try output.print_err("gate: triage failed: {t}\n", .{err}),
        };
    }
    if (options.tag) try tag_green(arena, io, output, places, .{
        .failed = failed,
        .default_steps = options.steps.supersetOf(DEFAULT_STEPS),
    });
    return if (failed) 1 else 0;
}

/// The end of a gate run, for its green tag.
pub const TagRun = struct { failed: bool, default_steps: bool };

/// Why a gate gives no green tag; null when it does.
pub fn tag_refusal(run: TagRun) ?[]const u8 {
    if (run.failed) return "a step failed";
    if (!run.default_steps) return "--steps left out a default step";
    return null;
}

/// The local tag green/SHA on REV in the source repository after a gate where every default
/// step ran and passed. No push.
fn tag_green(
    arena: Allocator,
    io: Io,
    output: common.Output,
    places: Places,
    run: TagRun,
) GateError!void {
    if (tag_refusal(run)) |why| {
        try output.print("gate: no tag: {s}\n", .{why});
        return;
    }
    const name = try arena.print("green/{s}", .{places.commit});
    const r = try common.run(arena, io, &.{
        "git", "-C", places.repo, "tag", name, places.commit,
    }, .{ .timeout_seconds = GIT_SECONDS_MAX });
    if (!r.ok()) {
        const why = std.mem.trim(u8, r.stderr, " \t\r\n");
        try output.print("gate: no tag {s}: {s}\n", .{ name, why });
        return;
    }
    try output.print("gate: tagged {s}\n", .{name});
}

const StepInputs = struct {
    zig: []const u8,
    jobs: []const u8,
    case_jobs: u32,
    headless_times: []const u8,
    /// The conformance step runs too: the test step also compiles its server.
    conformance: bool,
};

/// The command of a step, run in the clone.
fn step_argv(arena: Allocator, step: Step, in: StepInputs) error{OutOfMemory}![]const []const u8 {
    const z = in.zig;
    const j = in.jobs;
    return switch (step) {
        .disk => arena.dupe([]const u8, &.{ z, "build", "disk" }),
        .fetch => arena.dupe([]const u8, &.{ z, "build", "--fetch" }),
        .fmt => arena.dupe([]const u8, &.{ z, "fmt", "--check", "--exclude", "zig-pkg", "." }),
        .@"test" => if (in.conformance) arena.dupe([]const u8, &.{
            z, "build", "test", "conformance_server", "-Dgui", "--summary", "all", j,
        }) else arena.dupe([]const u8, &.{ z, "build", "test", "-Dgui", "--summary", "all", j }),
        .conformance => arena.dupe([]const u8, &.{ z, "build", "conformance", j }),
        .doc_check => arena.dupe([]const u8, &.{ z, "build", "doc_check", j }),
        .headless => arena.dupe([]const u8, &.{
            z,
            "build",
            "headless",
            "-Dgui",
            "-Doptimize=ReleaseSafe",
            j,
            try arena.print("-Dheadless_jobs={d}", .{in.case_jobs}),
            try arena.print("-Dheadless_times={s}", .{in.headless_times}),
        }),
    };
}

/// Runs argv in cwd with stdout and stderr in the log file, and waits for its end. A step has
/// no timeout, as the steps of main's gate script had none: the test step takes hours.
fn run_logged(
    io: Io,
    argv: []const []const u8,
    cwd: []const u8,
    log: []const u8,
    env: *const std.process.Environ.Map,
) StepEnd {
    const file = Io.Dir.cwd().createFile(io, log, .{}) catch |err|
        return .{ .not_started = @errorName(err) };
    defer file.close(io);
    var child = std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = cwd },
        .environ_map = env,
        .stdin = .ignore,
        .stdout = .{ .file = file },
        .stderr = .{ .file = file },
    }) catch |err| return .{ .not_started = @errorName(err) };
    const term = child.wait(io) catch |err| {
        child.kill(io);
        return .{ .not_started = @errorName(err) };
    };
    return switch (term) {
        .exited => |code| .{ .exited = code },
        .signal, .stopped => |sig| .{ .signal = signal_number(sig) },
        .unknown => |code| .{ .crashed = code },
    };
}

fn signal_number(sig: std.posix.SIG) u32 {
    if (@typeInfo(std.posix.SIG) == .@"enum") return @intCast(@backingInt(sig));
    return 0;
}

fn write_file(output: common.Output, io: Io, path: []const u8, data: []const u8) GateError!void {
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data }) catch |err|
        return fatal(output, "{s}: {t}", .{ path, err });
}

test "gate: the summary has one line per step and the shell's exit codes" {
    // no reference test: the reference has no gate; main's gate script
    // (.ymir/local/runs/main-gate.sh) writes "NAME exit CODE" per step.
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    try write_step_line(&w, .fetch, .{ .exited = 0 });
    try write_step_line(&w, .@"test", .{ .exited = 1 });
    try write_step_line(&w, .headless, .{ .signal = 9 });
    try write_step_line(&w, .doc_check, .{ .crashed = 0xC0000005 });
    try write_step_line(&w, .fmt, .{ .not_started = "FileNotFound" });
    try std.testing.expectEqualStrings(
        "fetch exit 0\n" ++
            "test exit 1\n" ++
            "headless exit 137\n" ++
            "doc_check crashed 0xC0000005\n" ++
            "fmt not started: FileNotFound\n",
        w.buffered(),
    );
}

test "gate: the step list takes known names only" {
    // no reference test: the reference has no gate; -Dgate_steps is new.
    try std.testing.expectEqual(Step.disk, std.enums.values(Step)[0]);
    const only_disk = try parse_steps("disk");
    try std.testing.expectEqual(1, only_disk.count());
    try std.testing.expect(only_disk.contains(.disk));
    const some = try parse_steps("fmt,doc_check");
    try std.testing.expectEqual(2, some.count());
    try std.testing.expect(some.contains(.fmt));
    try std.testing.expect(some.contains(.doc_check));
    const default = try parse_steps("");
    try std.testing.expectEqual(std.enums.values(Step).len, default.count());
    try std.testing.expect(default.contains(.disk));
    try std.testing.expect(default.contains(.headless));
    try std.testing.expectError(error.UnknownStep, parse_steps("fmt,lint"));
    try std.testing.expectError(error.UnknownStep, parse_steps("parity"));
    try std.testing.expectError(error.UnknownStep, parse_steps("reference_tests"));
}

test "gate: the disk summary line includes both readings" {
    var buffer: [256]u8 = undefined;
    var w: Io.Writer = .fixed(&buffer);
    const pass = disk.evaluate(.{
        .free_bytes = 20 * disk.GIB,
        .cache_bytes = 500 * disk.KIB,
    }, .{});
    const fail = disk.evaluate(.{
        .free_bytes = disk.FREE_SPACE_FLOOR_BYTES - 1,
        .cache_bytes = disk.LOCAL_CACHE_CAP_BYTES,
    }, .{});
    try write_disk_step_line(&w, pass);
    try write_disk_step_line(&w, fail);
    try std.testing.expectEqualStrings(
        "disk exit 0 free 20.0 GiB (floor 13 GiB), cache 500 KiB (cap 976562 KiB)\n" ++
            "disk exit 1 free 12.9 GiB (floor 13 GiB), cache 976562 KiB (cap 976562 KiB)\n",
        w.buffered(),
    );
}

test "gate: the zig cache folder comes from the ZON of zig env" {
    // no reference test: the reference has no gate; main's gate script set
    // ZIG_GLOBAL_CACHE_DIR by hand.
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/Users/a/.cache/zig", (try global_cache_dir(
        arena,
        ".{\n    .zig_exe = \"/bin/zig\",\n    .global_cache_dir = \"/Users/a/.cache/zig\",\n}\n",
    )).?);
    try std.testing.expectEqualStrings("C:\\Users\\a\\zig", (try global_cache_dir(
        arena,
        ".{ .global_cache_dir = \"C:\\\\Users\\\\a\\\\zig\" }",
    )).?);
    try std.testing.expectEqual(null, try global_cache_dir(arena, ".{ .zig_exe = \"zig\" }"));
}

test "gate: the options take --case-jobs N, --tag and one revision" {
    const plain = try parse_options(&.{ "gate", "--zig", "z", "R" });
    try std.testing.expectEqual(false, plain.tag);
    try std.testing.expectEqual(0, plain.case_jobs);
    try std.testing.expect(plain.steps.eql(DEFAULT_STEPS));
    const set = try parse_options(&.{
        "gate", "--zig", "z", "--case-jobs", "6", "--tag", "R",
    });
    try std.testing.expectEqual(true, set.tag);
    try std.testing.expectEqual(6, set.case_jobs);
    try std.testing.expectEqualStrings("R", set.rev);
    const no_jobs = [_][]const u8{ "gate", "--zig", "z", "--case-jobs", "0", "R" };
    try std.testing.expectError(error.Usage, parse_options(&no_jobs));
    const two_revisions = [_][]const u8{ "gate", "--zig", "z", "R", "B" };
    try std.testing.expectError(error.Usage, parse_options(&two_revisions));
    const reference = [_][]const u8{ "gate", "--zig", "z", "--reference", "BIN", "R" };
    try std.testing.expectError(error.Usage, parse_options(&reference));
}

test "gate: the green tag needs every default step run and passed" {
    const ok: TagRun = .{ .failed = false, .default_steps = true };
    try std.testing.expectEqual(null, tag_refusal(ok));
    try std.testing.expectEqualStrings(
        "a step failed",
        tag_refusal(.{ .failed = true, .default_steps = true }).?,
    );
    try std.testing.expectEqualStrings(
        "--steps left out a default step",
        tag_refusal(.{ .failed = false, .default_steps = false }).?,
    );
}

test "gate: the headless step passes the case jobs and times file" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const argv = try step_argv(arena_state.allocator(), .headless, .{
        .zig = "zig",
        .jobs = "-j2",
        .case_jobs = 4,
        .headless_times = "/out/gate-12345678/headless-times.txt",
        .conformance = true,
    });
    const want = [_][]const u8{
        "zig",
        "build",
        "headless",
        "-Dgui",
        "-Doptimize=ReleaseSafe",
        "-j2",
        "-Dheadless_jobs=4",
        "-Dheadless_times=/out/gate-12345678/headless-times.txt",
    };
    try std.testing.expectEqual(want.len, argv.len);
    for (want, argv) |w, got| try std.testing.expectEqualStrings(w, got);
}

test "gate: the test step compiles the conformance server only when conformance runs" {
    // no reference test: a new gate step order
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var in: StepInputs = .{
        .zig = "zig",
        .jobs = "-j2",
        .case_jobs = 4,
        .headless_times = "/out/gate-12345678/headless-times.txt",
        .conformance = true,
    };
    const both = try step_argv(arena, .@"test", in);
    const want_both = [_][]const u8{
        "zig", "build", "test", "conformance_server", "-Dgui", "--summary", "all", "-j2",
    };
    try std.testing.expectEqual(want_both.len, both.len);
    for (want_both, both) |want, got| try std.testing.expectEqualStrings(want, got);
    in.conformance = false;
    const alone = try step_argv(arena, .@"test", in);
    const want_alone = [_][]const u8{ "zig", "build", "test", "-Dgui", "--summary", "all", "-j2" };
    try std.testing.expectEqual(want_alone.len, alone.len);
    for (want_alone, alone) |want, got| try std.testing.expectEqualStrings(want, got);
}
