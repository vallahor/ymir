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
const safe_root = @import("safe_root");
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
/// Where the gate resolved its fff shared library candidate.
pub const FffSource = enum {
    flag,
    env,
    repo_bin,
    gate_cache,
};

/// Resolved fff library path, its source, and whether the file exists on disk.
pub const FffResolution = struct {
    path: []const u8,
    source: FffSource,
    exists: bool,
};

/// Resolves the fff library path: `--fff`, else non-empty `YMIR_FFF_LIB`, else
/// `<repo>/zig-out/bin/<FFF_LIBRARY>`, else `<cache>/ymir-gate/current/<FFF_LIBRARY>`.
pub fn resolve_fff(
    arena: Allocator,
    io: Io,
    environ: *const std.process.Environ.Map,
    flag_fff: []const u8,
    repo: []const u8,
    cache: []const u8,
) error{OutOfMemory}!FffResolution {
    const cwd = Io.Dir.cwd();
    if (flag_fff.len > 0) {
        return .{
            .path = flag_fff,
            .source = .flag,
            .exists = common.exists(io, cwd, flag_fff),
        };
    }
    if (environ.get("YMIR_FFF_LIB")) |lib| {
        if (lib.len > 0) {
            return .{
                .path = lib,
                .source = .env,
                .exists = common.exists(io, cwd, lib),
            };
        }
    }
    const local_fff = try common.join(arena, &.{ repo, "zig-out", "bin", FFF_LIBRARY });
    if (common.exists(io, cwd, local_fff)) {
        return .{
            .path = local_fff,
            .source = .repo_bin,
            .exists = true,
        };
    }
    const cache_fff = try common.join(arena, &.{ cache, "ymir-gate", "current", FFF_LIBRARY });
    return .{
        .path = cache_fff,
        .source = .gate_cache,
        .exists = common.exists(io, cwd, cache_fff),
    };
}

/// Action taken when hard-linking `libfff` into the gate root returns an error.
pub const LinkAction = enum {
    copy_fallback,
    missing,
    fail,
};

/// Maps a hard-link error to whether staging should fall back to an atomic file copy.
pub fn link_error_action(err: Io.Dir.HardLinkError) LinkAction {
    return switch (err) {
        error.CrossDevice,
        error.AccessDenied,
        error.PermissionDenied,
        error.OperationUnsupported,
        error.LinkQuotaExceeded,
        error.PathAlreadyExists,
        => .copy_fallback,
        error.FileNotFound => .missing,
        else => .fail,
    };
}

/// How `stage_fff` placed the library inside the gate root.
pub const StageMethod = enum {
    hard_link,
    copied,
};

/// Outcome of staging the fff shared library into the isolated gate root.
pub const StageOutcome = union(enum) {
    staged: struct {
        path: []const u8,
        method: StageMethod,
    },
    missing,
    failed: []const u8,
};

/// Copies `source_path` to `tmp_path` and atomically renames it onto `dest_path`.
fn copy_file_atomic(
    io: Io,
    source_path: []const u8,
    dest_path: []const u8,
    tmp_path: []const u8,
) !void {
    const cwd = Io.Dir.cwd();
    try cwd.copyFile(source_path, cwd, tmp_path, io, .{ .replace = true });
    errdefer cwd.deleteFile(io, tmp_path) catch |err|
        std.log.warn("gate: temporary fff file {s} not removed: {t}", .{ tmp_path, err });
    try cwd.rename(tmp_path, cwd, dest_path, io);
}

/// Stages `source_path` as `<dest_dir>/<FFF_LIBRARY>` by hard-linking first and falling back
/// to an atomic copy across volumes or when hard-linking is unavailable.
pub fn stage_fff(
    arena: Allocator,
    io: Io,
    source_path: []const u8,
    dest_dir: []const u8,
) error{OutOfMemory}!StageOutcome {
    const cwd = Io.Dir.cwd();
    if (!common.exists(io, cwd, source_path)) return .missing;
    cwd.createDirPath(io, dest_dir) catch |err| return .{ .failed = @errorName(err) };
    const dest_path = try common.join(arena, &.{ dest_dir, FFF_LIBRARY });
    const tmp_path = try common.join(arena, &.{ dest_dir, ".tmp." ++ FFF_LIBRARY });
    cwd.hardLink(source_path, cwd, dest_path, io, .{}) catch |err| switch (link_error_action(err)) {
        .copy_fallback => {
            copy_file_atomic(io, source_path, dest_path, tmp_path) catch |copy_err|
                return .{ .failed = @errorName(copy_err) };
            return .{ .staged = .{ .path = dest_path, .method = .copied } };
        },
        .missing => return .missing,
        .fail => return .{ .failed = @errorName(err) },
    };
    return .{ .staged = .{ .path = dest_path, .method = .hard_link } };
}

/// How `apply_step_fff` configured `YMIR_FFF_LIB` in the isolated step environment.
pub const StepFffMode = enum {
    staged,
    direct,
    unset,
};

/// Result of applying a resolved fff library to the gate step environment.
pub const StepFffApplied = struct {
    mode: StepFffMode,
    path: ?[]const u8,
};

/// Configures `YMIR_FFF_LIB` on `env`: stages an existing library into `<root>/.fff` (falling
/// back to the resolved path if staging fails) and unsets `YMIR_FFF_LIB` when no library exists.
pub fn apply_step_fff(
    arena: Allocator,
    io: Io,
    env: *std.process.Environ.Map,
    fff: FffResolution,
    root: []const u8,
) error{OutOfMemory}!StepFffApplied {
    if (!fff.exists) {
        _ = env.swapRemove("YMIR_FFF_LIB");
        return .{ .mode = .unset, .path = null };
    }
    const stage_dir = try common.join(arena, &.{ root, ".fff" });
    switch (try stage_fff(arena, io, fff.path, stage_dir)) {
        .staged => |s| {
            try env.put("YMIR_FFF_LIB", s.path);
            return .{ .mode = .staged, .path = s.path };
        },
        .missing => {
            _ = env.swapRemove("YMIR_FFF_LIB");
            return .{ .mode = .unset, .path = null };
        },
        .failed => {
            try env.put("YMIR_FFF_LIB", fff.path);
            return .{ .mode = .direct, .path = fff.path };
        },
    }
}

/// The gate steps, in the order they run.
pub const Step = enum {
    disk,
    fetch,
    fmt,
    @"test",
    conformance,
    doc_check,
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
    var out_file = Io.File.stdout().writerStreaming(io, &out_buffer);
    var err_file = Io.File.stderr().writerStreaming(io, &err_buffer);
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
    const fff = try resolve_fff(arena, io, environ, options.fff, repo, cache);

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
    fff: FffResolution,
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
        fff.path,
        if (fff.exists) "" else " (missing)",
    });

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

    // The steps run under their own home, temporary, and state folder, outside any git repository.
    const home = try common.join(arena, &.{ root, ".home" });
    const tmp = try common.join(arena, &.{ root, ".tmp" });
    const state_dir = try common.join(arena, &.{ root, ".state" });
    for ([_][]const u8{ home, tmp, state_dir }) |dir| {
        cwd.createDirPath(io, dir) catch |err| return fatal(output, "{s}: {t}", .{ dir, err });
    }
    if (builtin.os.tag != .windows) {
        safe_root.require(arena, io, .{
            .root = root,
            .paths = &.{ home, tmp, state_dir },
        }) catch |err| return fatal(output, "safe-root: {s}", .{safe_root.describe(err)});
    }
    var env = try isolate_step_env(arena, environ, home, tmp, state_dir);
    _ = try apply_step_fff(arena, io, &env, fff, root);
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
    for (std.enums.values(Step)) |step| {
        if (step == .disk or !options.steps.contains(step)) continue;
        const argv = try step_argv(arena, step, .{
            .zig = options.zig,
            .jobs = jobs,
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
    /// The conformance step runs too: the test step also compiles its server.
    conformance: bool,
};

/// The command of a step, run in the clone.
fn step_argv(arena: Allocator, step: Step, in: StepInputs) error{OutOfMemory}![]const []const u8 {
    const z = in.zig;
    const j = in.jobs;
    return switch (step) {
        .disk => arena.dupe([]const u8, &.{ z, "build", "disk" }),
        .fetch => arena.dupe([]const u8, &.{ z, "build", "--fetch=needed" }),
        .fmt => arena.dupe([]const u8, &.{ z, "fmt", "--check", "--exclude", "zig-pkg", "." }),
        .@"test" => if (in.conformance) arena.dupe([]const u8, &.{
            z, "build", "test", "conformance_server", "--summary", "all", j,
        }) else arena.dupe([]const u8, &.{ z, "build", "test", "--summary", "all", j }),
        .conformance => arena.dupe([]const u8, &.{ z, "build", "conformance", j }),
        .doc_check => arena.dupe([]const u8, &.{ z, "build", "doc_check", j }),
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

fn isolate_step_env(
    arena: Allocator,
    environ: *const std.process.Environ.Map,
    home: []const u8,
    tmp: []const u8,
    state_dir: []const u8,
) error{OutOfMemory}!std.process.Environ.Map {
    var env = try environ.clone(arena);
    if (builtin.os.tag == .windows) {
        try env.put("USERPROFILE", home);
        try env.put("LOCALAPPDATA", home);
        try env.put("APPDATA", home);
        try env.put("TEMP", tmp);
        try env.put("TMP", tmp);
    } else {
        try env.put("HOME", home);
        try env.put("TMPDIR", tmp);
    }
    try env.put("YMIR_STATE_DIR", state_dir);
    _ = env.swapRemove(safe_root.STATE_DB_ENV);
    _ = env.swapRemove(safe_root.OWNER_ENV);
    return env;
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
    try write_step_line(&w, .conformance, .{ .signal = 9 });
    try write_step_line(&w, .doc_check, .{ .crashed = 0xC0000005 });
    try write_step_line(&w, .fmt, .{ .not_started = "FileNotFound" });
    try std.testing.expectEqualStrings(
        "fetch exit 0\n" ++
            "test exit 1\n" ++
            "conformance exit 137\n" ++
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
    try std.testing.expect(default.contains(.doc_check));
    try std.testing.expectError(error.UnknownStep, parse_steps("headless"));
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

test "gate: the options take --tag and one revision" {
    const plain = try parse_options(&.{ "gate", "--zig", "z", "R" });
    try std.testing.expectEqual(false, plain.tag);
    try std.testing.expect(plain.steps.eql(DEFAULT_STEPS));
    const set = try parse_options(&.{ "gate", "--zig", "z", "--tag", "R" });
    try std.testing.expectEqual(true, set.tag);
    try std.testing.expectEqualStrings("R", set.rev);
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

test "gate: the test step compiles the conformance server only when conformance runs" {
    // no reference test: a new gate step order
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var in: StepInputs = .{
        .zig = "zig",
        .jobs = "-j2",
        .conformance = true,
    };
    const both = try step_argv(arena, .@"test", in);
    const want_both = [_][]const u8{
        "zig", "build", "test", "conformance_server", "--summary", "all", "-j2",
    };
    try std.testing.expectEqual(want_both.len, both.len);
    for (want_both, both) |want, got| try std.testing.expectEqualStrings(want, got);
    in.conformance = false;
    const alone = try step_argv(arena, .@"test", in);
    const want_alone = [_][]const u8{ "zig", "build", "test", "--summary", "all", "-j2" };
    try std.testing.expectEqual(want_alone.len, alone.len);
    for (want_alone, alone) |want, got| try std.testing.expectEqualStrings(want, got);
}

test "gate: step environment isolates YMIR_STATE_DIR and drops state db" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parent: std.process.Environ.Map = .init(arena);
    try parent.put("YMIR_STATE_DIR", "/real/user/.ymir");
    try parent.put("YMIR_STATE_DB", "{\"db\":\"/real/user/.ymir/ymir.db\"}");
    try parent.put("YMIR_PROC_OWNER", "42424");
    var env = try isolate_step_env(arena, &parent, "/gate/.home", "/gate/.tmp", "/gate/.state");
    defer env.deinit();
    try std.testing.expectEqualStrings("/gate/.state", env.get("YMIR_STATE_DIR").?);
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("YMIR_STATE_DB"));
    try std.testing.expectEqual(@as(?[]const u8, null), env.get("YMIR_PROC_OWNER"));
}

test "gate: resolve_fff fallback order when YMIR_FFF_LIB is unset or empty" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const repo = try common.join(arena, &.{ base, "repo" });
    const cache = try common.join(arena, &.{ base, "cache" });
    const repo_bin = try common.join(arena, &.{ repo, "zig-out", "bin" });
    const cache_cur = try common.join(arena, &.{ cache, "ymir-gate", "current" });
    const repo_fff = try common.join(arena, &.{ repo_bin, FFF_LIBRARY });
    const cache_fff = try common.join(arena, &.{ cache_cur, FFF_LIBRARY });

    var empty_env: std.process.Environ.Map = .init(arena);

    // 1. Nothing present and YMIR_FFF_LIB unset -> cache fallback marked missing.
    const missing = try resolve_fff(arena, io, &empty_env, "", repo, cache);
    try std.testing.expectEqual(FffSource.gate_cache, missing.source);
    try std.testing.expectEqualStrings(cache_fff, missing.path);
    try std.testing.expect(!missing.exists);

    // 2. Cached libfff exists while YMIR_FFF_LIB is unset -> resolves to cache path.
    try Io.Dir.cwd().createDirPath(io, cache_cur);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = cache_fff, .data = "cache-fff" });
    const from_cache = try resolve_fff(arena, io, &empty_env, "", repo, cache);
    try std.testing.expectEqual(FffSource.gate_cache, from_cache.source);
    try std.testing.expectEqualStrings(cache_fff, from_cache.path);
    try std.testing.expect(from_cache.exists);

    // 3. Repo zig-out/bin libfff exists -> preferred over cache when YMIR_FFF_LIB is unset/empty.
    try Io.Dir.cwd().createDirPath(io, repo_bin);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = repo_fff, .data = "repo-fff" });
    const from_repo = try resolve_fff(arena, io, &empty_env, "", repo, cache);
    try std.testing.expectEqual(FffSource.repo_bin, from_repo.source);
    try std.testing.expectEqualStrings(repo_fff, from_repo.path);
    try std.testing.expect(from_repo.exists);

    try empty_env.put("YMIR_FFF_LIB", "");
    const from_repo_empty_env = try resolve_fff(arena, io, &empty_env, "", repo, cache);
    try std.testing.expectEqual(FffSource.repo_bin, from_repo_empty_env.source);
    try std.testing.expectEqualStrings(repo_fff, from_repo_empty_env.path);
    try std.testing.expect(from_repo_empty_env.exists);

    // 4. Explicit YMIR_FFF_LIB and --fff override fallbacks in order.
    const env_fff = try common.join(arena, &.{ base, "env-" ++ FFF_LIBRARY });
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = env_fff, .data = "env-fff" });
    try empty_env.put("YMIR_FFF_LIB", env_fff);
    const from_env = try resolve_fff(arena, io, &empty_env, "", repo, cache);
    try std.testing.expectEqual(FffSource.env, from_env.source);
    try std.testing.expectEqualStrings(env_fff, from_env.path);
    try std.testing.expect(from_env.exists);

    const flag_fff = try common.join(arena, &.{ base, "flag-" ++ FFF_LIBRARY });
    const from_flag = try resolve_fff(arena, io, &empty_env, flag_fff, repo, cache);
    try std.testing.expectEqual(FffSource.flag, from_flag.source);
    try std.testing.expectEqualStrings(flag_fff, from_flag.path);
    try std.testing.expect(!from_flag.exists);
}

test "gate: apply_step_fff clears YMIR_FFF_LIB when missing and stages when present" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const repo = try common.join(arena, &.{ base, "repo" });
    const cache = try common.join(arena, &.{ base, "cache" });
    const gate_root = try common.join(arena, &.{ base, "gate-root" });

    var parent_env: std.process.Environ.Map = .init(arena);
    const missing = try resolve_fff(arena, io, &parent_env, "", repo, cache);
    try std.testing.expect(!missing.exists);

    var step_env: std.process.Environ.Map = .init(arena);
    try step_env.put("YMIR_FFF_LIB", "/stale/path");
    const applied_missing = try apply_step_fff(arena, io, &step_env, missing, gate_root);
    try std.testing.expectEqual(StepFffMode.unset, applied_missing.mode);
    try std.testing.expectEqual(@as(?[]const u8, null), applied_missing.path);
    try std.testing.expectEqual(@as(?[]const u8, null), step_env.get("YMIR_FFF_LIB"));

    const repo_bin = try common.join(arena, &.{ repo, "zig-out", "bin" });
    const repo_fff = try common.join(arena, &.{ repo_bin, FFF_LIBRARY });
    try Io.Dir.cwd().createDirPath(io, repo_bin);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = repo_fff, .data = "libfff-payload-v1" });

    const resolved = try resolve_fff(arena, io, &parent_env, "", repo, cache);
    try std.testing.expect(resolved.exists);
    const applied = try apply_step_fff(arena, io, &step_env, resolved, gate_root);
    try std.testing.expectEqual(StepFffMode.staged, applied.mode);
    const staged_path = applied.path.?;
    try std.testing.expectEqualStrings(staged_path, step_env.get("YMIR_FFF_LIB").?);
    const staged_bytes = try Io.Dir.cwd().readFileAlloc(io, staged_path, arena, .limited(1024));
    try std.testing.expectEqualStrings("libfff-payload-v1", staged_bytes);
}

test "gate: stage_fff hard-links on same volume and falls back to atomic copy across volumes" {
    const io = std.testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    var root_buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const base = root_buf[0..try tmp.dir.realPath(io, &root_buf)];
    const src_v1 = try common.join(arena, &.{ base, "src-v1" });
    const src_v2 = try common.join(arena, &.{ base, "src-v2" });
    const dest_dir = try common.join(arena, &.{ base, "staged" });
    const tmp_file = try common.join(arena, &.{ dest_dir, ".tmp." ++ FFF_LIBRARY });

    try std.testing.expectEqual(
        LinkAction.copy_fallback,
        link_error_action(error.CrossDevice),
    );
    try std.testing.expectEqual(
        LinkAction.copy_fallback,
        link_error_action(error.OperationUnsupported),
    );
    try std.testing.expectEqual(
        LinkAction.copy_fallback,
        link_error_action(error.PathAlreadyExists),
    );
    try std.testing.expectEqual(
        LinkAction.missing,
        link_error_action(error.FileNotFound),
    );

    // Missing source returns .missing without creating destination file.
    const missing_res = try stage_fff(arena, io, src_v1, dest_dir);
    try std.testing.expectEqual(StageOutcome.missing, missing_res);

    // Same-volume fresh target uses hard link.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = src_v1, .data = "libfff-v1" });
    const first = try stage_fff(arena, io, src_v1, dest_dir);
    const first_staged = switch (first) {
        .staged => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(StageMethod.hard_link, first_staged.method);
    const bytes_v1 = try Io.Dir.cwd().readFileAlloc(io, first_staged.path, arena, .limited(1024));
    try std.testing.expectEqualStrings("libfff-v1", bytes_v1);
    if (builtin.os.tag != .windows) {
        const stat = try Io.Dir.cwd().statFile(io, first_staged.path, .{});
        try std.testing.expect(stat.nlink >= 2);
    }

    // Existing destination causes hardLink PathAlreadyExists -> atomic copy fallback replaces it.
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = src_v2, .data = "libfff-v2-copied" });
    const second = try stage_fff(arena, io, src_v2, dest_dir);
    const second_staged = switch (second) {
        .staged => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqual(StageMethod.copied, second_staged.method);
    const bytes_v2 = try Io.Dir.cwd().readFileAlloc(io, second_staged.path, arena, .limited(1024));
    try std.testing.expectEqualStrings("libfff-v2-copied", bytes_v2);
    try std.testing.expect(!common.exists(io, .cwd(), tmp_file));

    // Original src_v1 must remain untouched after atomic replacement of the staged target.
    const src_v1_after = try Io.Dir.cwd().readFileAlloc(io, src_v1, arena, .limited(1024));
    try std.testing.expectEqualStrings("libfff-v1", src_v1_after);

    // Direct copy_file_atomic replaces target cleanly and cleans up on missing source.
    const direct_dest = try common.join(arena, &.{ dest_dir, "direct-" ++ FFF_LIBRARY });
    const direct_tmp = try common.join(arena, &.{ dest_dir, ".tmp.direct" });
    try copy_file_atomic(io, src_v1, direct_dest, direct_tmp);
    const direct_bytes = try Io.Dir.cwd().readFileAlloc(io, direct_dest, arena, .limited(1024));
    try std.testing.expectEqualStrings("libfff-v1", direct_bytes);
    try std.testing.expect(!common.exists(io, .cwd(), direct_tmp));

    const nonexistent = try common.join(arena, &.{ base, "does-not-exist" });
    try std.testing.expectError(
        error.FileNotFound,
        copy_file_atomic(io, nonexistent, direct_dest, direct_tmp),
    );
    try std.testing.expect(!common.exists(io, .cwd(), direct_tmp));
    const preserved = try Io.Dir.cwd().readFileAlloc(io, direct_dest, arena, .limited(1024));
    try std.testing.expectEqualStrings("libfff-v1", preserved);
}
