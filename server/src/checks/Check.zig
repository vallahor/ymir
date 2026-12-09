//! Selects project checkers, runs them in the session sandbox and reports their diagnostics.
const Check = @This();
const std = @import("std");
const Admission = @import("../sandbox/admission.zig");
const Profile = @import("../sandbox/profile.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Clock = @import("../clock.zig").Clock;
const guard_module = @import("../sandbox/guard.zig");
const Child = @import("../process/child.zig");
const lsp = @import("../lsp/tool.zig");
const lsp_config = @import("../lsp/config.zig");
const seam = @import("../runner/agent.zig");
const catalog = @import("../codemode/catalog.zig");
const report = @import("report.zig");
const config = @import("config.zig");
const formatting = @import("format.zig");
const format_note = @import("format_note.zig");
pub const Note = format_note.Note;

pub const TOOL: catalog.Tool = .{
    .name = "check",
    .description = "Check edited code before builds/tests: compiler/type/lint diagnostics, " ++
        "no tests. paths selects files/folders; empty checks changes since the last commit.",
    .schema_json =
    \\{"type":"object","properties":{"paths":{"type":"array","items":{"type":"string"},"description":"files/folders; empty = uncommitted changes"}}}
    ,
    .effect = .process,
    .fields = &.{"paths"},
};

const TIMEOUT_NS = 300 * std.time.ns_per_s;
const OUTPUT_BYTES_MAX = 1024 * 1024;
const PATHS_MAX = 2048;
const UNITS_AT_ONCE = 8;
const DIR_ENTRIES_MAX = 8192;
const LSP_FILES_MAX = 8;
const LSP_WAIT_NS = 60 * std.time.ns_per_s;
const LSP_NOT_CLEAN = "; not a clean result)";
const SKIP_DIRS = std.StaticStringMap(void).initComptime(.{
    .{"vendor"}, .{"build"}, .{"node_modules"}, .{"dist"},  .{"target"},
    .{".git"},   .{".ymir"}, .{"__pycache__"},  .{".venv"},
});

io: Io,
clock: Clock,
root: []const u8,
env: []const []const u8,
path_env: []const u8,
guard: guard_module.Guard,
gate: seam.Gate,
checks: *const @import("../codemode/checks_config.zig").Config,
lsp_tool: *lsp.LspTool,

const Unit = struct {
    checker: u32,
    dir: []const u8,
    root: []const u8,
    files: std.ArrayList([]const u8) = .empty,
};
const Args = struct { paths: []const std.json.Value = &.{}, path: []const u8 = "" };
const CheckOutcome = @import("outcome.zig");
const Outcome = CheckOutcome.Tag;
const Stop = *const std.atomic.Value(bool);
const Failure = Allocator.Error;

pub fn call(
    check: *const Check,
    arena: Allocator,
    args_json: []const u8,
    structured: bool,
    stop: Stop,
    admission: *Admission,
) Failure!catalog.Result {
    var notes: []const Note = &.{};
    return check.call_noted(arena, args_json, structured, stop, admission, &notes);
}

/// call, and the format-on-edit notes of the files it formatted (`format_note.zig`).
pub fn call_noted(
    check: *const Check,
    arena: Allocator,
    args_json: []const u8,
    structured: bool,
    stop: Stop,
    admission: *Admission,
    notes: *[]const Note,
) Failure!catalog.Result {
    const done = try check.checked(arena, args_json, structured, stop, admission, notes);
    return done.result;
}

/// The result of one check and its typed outcome, which a caller reads instead of the text.
pub const Checked = struct {
    result: catalog.Result,
    outcome: CheckOutcome,
};

/// call_noted with the typed outcome: the one route of the check tool and of a net's check.
pub fn checked(
    check: *const Check,
    arena: Allocator,
    args_json: []const u8,
    structured: bool,
    stop: Stop,
    admission: *Admission,
    notes: *[]const Note,
) Failure!Checked {
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return result(arena, "check: paths must be an array of paths", .failed, true, structured),
    };
    if (args.paths.len > PATHS_MAX) return result(
        arena,
        "check: too many paths",
        .failed,
        true,
        structured,
    );
    const cwd = try check.real(arena, check.root);
    var paths: std.ArrayList([]const u8) = .empty;
    for (args.paths) |arg| {
        if (arg == .string and arg.string.len > 0) try paths.append(arena, arg.string);
    }
    if (args.path.len > 0) try paths.append(arena, args.path);
    const explicit = paths.items.len > 0;
    const began = Io.Timestamp.now(check.io, .awake);
    if (!explicit and !try check.changed(arena, cwd, &paths, began, stop, admission)) return result(
        arena,
        "check: cannot inspect changed files",
        .failed,
        true,
        structured,
    );
    if (paths.items.len == 0) return result(
        arena,
        "No files to check: nothing changed since the last commit (give paths).",
        .unknown,
        false,
        structured,
    );
    const checkers = try config.load(arena, check.io, check.lsp_tool.table, check.checks.files);
    const given: []const []const u8 = if (explicit) paths.items else &.{};
    const before = try format_note.snapshots(arena, check.io, check.path_env, checkers, cwd, given);
    const out = try check.check_paths(
        arena,
        cwd,
        paths.items,
        explicit,
        checkers,
        began,
        structured,
        stop,
        admission,
    );
    notes.* = try format_note.notes(
        arena,
        check.io,
        check.path_env,
        checkers,
        cwd,
        out.result.text,
        before,
    );
    return out;
}

fn check_paths(
    check: *const Check,
    arena: Allocator,
    cwd: []const u8,
    paths: []const []const u8,
    explicit: bool,
    checkers: []config.Checker,
    began: Io.Timestamp,
    structured: bool,
    stop: Stop,
    admission: *Admission,
) Failure!Checked {
    var units: std.ArrayList(Unit) = .empty;
    var skipped: std.ArrayList([]const u8) = .empty;
    var writer: std.ArrayList(u8) = .empty;
    var formatted: std.StringHashMapUnmanaged(void) = .empty;
    for (paths) |path| {
        const absolute = try std.fs.path.resolveAlloc(arena, &.{ cwd, path });
        const file = try check.real(arena, absolute);
        if (try report.read_refusal(arena, check.gate, file)) |why| {
            return result(arena, why, .failed, true, structured);
        }
        if (try check.select(arena, cwd, file, checkers, &units, &skipped)) |index| {
            const checker = &checkers[index];
            if (!checker.format_on or checker.format.len == 0) continue;
            const seen = try formatted.getOrPut(arena, file);
            if (seen.found_existing) continue;
            switch (try check.format_file(arena, cwd, file, checker, began, stop, admission)) {
                .changed => |count| {
                    if (count > 0) try writer.print(arena, "formatted {s} ({d} lines)\n", .{
                        report.rel(file, cwd), count,
                    });
                },
                .failed => |failure| {
                    try writer.print(arena, "format {s}: {s}", .{ report.rel(file, cwd), failure.text });
                    return result(arena, writer.items, failure.outcome, true, structured);
                },
            }
        }
    }
    return check.run_units(
        arena,
        cwd,
        checkers,
        units.items,
        if (explicit) skipped.items else &.{},
        began,
        structured,
        stop,
        writer,
        admission,
    );
}

fn select(
    check: *const Check,
    arena: Allocator,
    cwd: []const u8,
    file: []const u8,
    checkers: []config.Checker,
    units: *std.ArrayList(Unit),
    skipped: *std.ArrayList([]const u8),
) Failure!?usize {
    const kind = check.file_kind(file);
    for (checkers, 0..) |*checker, i| {
        if (!checker.enabled or checker.run.len == 0 or checker.run[0].len == 0) continue;
        if (kind == .directory) {
            if (checker.per != .dir or !check.has_match(file, checker)) continue;
        } else if (!checker.matches(file)) continue;
        if (checker.available == null) checker.available = try lsp_config.find_program(
            arena,
            check.io,
            check.path_env,
            checker.run[0],
        ) != null;
        if (!checker.available.?) continue;
        const folder = if (kind == .directory) file else std.fs.path.dirname(file) orelse cwd;
        const root = check.root_of(cwd, folder, checker.markers);
        const dir = if (checker.per == .root) root else folder;
        if (checker.per != .file) {
            for (units.items) |*unit| {
                if (unit.checker == i and std.mem.eql(u8, unit.dir, dir)) {
                    if (kind != .directory) try unit.files.append(arena, file);
                    break;
                }
            } else {
                try add_unit(arena, units, @intCast(i), dir, root, if (kind == .directory) null else file);
            }
        } else try add_unit(arena, units, @intCast(i), dir, root, file);
        if (kind != .directory) return if (kind == .file) i else null;
    }
    if (kind != .directory) try skipped.append(arena, file);
    return null;
}

fn add_unit(
    arena: Allocator,
    units: *std.ArrayList(Unit),
    checker: u32,
    dir: []const u8,
    root: []const u8,
    file: ?[]const u8,
) Failure!void {
    var unit: Unit = .{ .checker = checker, .dir = dir, .root = root };
    if (file) |path| try unit.files.append(arena, path);
    try units.append(arena, unit);
}

fn run_units(
    check: *const Check,
    arena: Allocator,
    cwd: []const u8,
    checkers: []const config.Checker,
    units: []const Unit,
    skipped: []const []const u8,
    began: Io.Timestamp,
    structured: bool,
    stop: Stop,
    prefix: std.ArrayList(u8),
    admission: *Admission,
) Failure!Checked {
    var writer = prefix;
    var state: report.State = .{};
    var outcome: Outcome = .unknown;
    var launched: usize = 0;
    while (launched < units.len) {
        const end = @min(launched + UNITS_AT_ONCE, units.len);
        try check.run_batch(arena, .{
            .cwd = cwd,
            .checkers = checkers,
            .units = units[launched..end],
            .began = began,
            .stop = stop,
            .single = units.len == 1,
            .admission = admission,
        }, &writer, &state, &outcome);
        launched = end;
    }
    try state.finish(arena, &writer);
    const completed = outcome == .unknown;
    if (completed) {
        outcome = if (state.diagnostics > 0) .diagnostics else if (state.bad) .failed else if (units.len > 0) .clean else .unknown;
    }
    const user_file = if (check.checks.files.len > 0) check.checks.files[0] else "~/.ymir/checks.json";
    try report.skipped_files(arena, &writer, skipped, cwd, user_file);
    if (completed) try check.diagnose(arena, &writer, skipped, cwd, &outcome, &state, began, stop);
    return result_with_count(
        arena,
        std.mem.trimEnd(u8, writer.items, &std.ascii.whitespace),
        .{ .tag = outcome, .count = state.diagnostics },
        state.bad,
        structured,
    );
}

const Batch = struct {
    cwd: []const u8,
    checkers: []const config.Checker,
    units: []const Unit,
    began: Io.Timestamp,
    stop: Stop,
    single: bool,
    admission: *Admission,
};

const Job = struct {
    argv: []const []const u8 = &.{},
    label: []const u8 = "",
    memory: std.heap.ArenaAllocator = .init(std.heap.smp_allocator),
    future: ?Io.Future(Failure!TimedExecution) = null,
    refusal: ?[]const u8 = null,
};

fn run_batch(check: *const Check, arena: Allocator, batch: Batch, writer: *std.ArrayList(u8), state: *report.State, outcome: *Outcome) Failure!void {
    var storage: [UNITS_AT_ONCE]Job = @splat(.{});
    const jobs = storage[0..batch.units.len];
    defer for (jobs) |*job| job.memory.deinit();
    // Finish fallible admission before a checker can start and write files.
    for (batch.units, jobs) |unit, *job| {
        const checker = &batch.checkers[unit.checker];
        job.argv = try config.fill(arena, checker.run, unit.files.items, unit.dir, unit.root);
        if (job.argv.len == 0) continue;
        job.label = try arena.print("{s} {s}", .{ checker.id, report.rel(unit.dir, batch.cwd) });
        if (batch.stop.load(.acquire)) outcome.* = .cancelled else if (remaining(check.io, batch.began) == 0) outcome.* = .timeout;
        if (outcome.* != .unknown) {
            job.refusal = switch (outcome.*) {
                .cancelled => "not started: an earlier check was interrupted",
                .timeout => "not started: an earlier check timed out",
                else => "not started: an earlier check failed",
            };
            continue;
        }
        // The policy gate belongs to the caller. Subagents only start approved commands.
        if (try check.refusal(arena, job.argv, unit.root)) |why| {
            job.refusal = why;
            outcome.* = .failed;
            continue;
        }
    }
    for (batch.units, jobs) |unit, *job| {
        if (job.argv.len == 0 or job.refusal != null) continue;
        if (batch.stop.load(.acquire)) {
            outcome.* = .cancelled;
            job.refusal = "not started: an earlier check was interrupted";
            continue;
        }
        if (remaining(check.io, batch.began) == 0) {
            if (outcome.* != .cancelled) outcome.* = .timeout;
            job.refusal = "not started: an earlier check timed out";
            continue;
        }
        const args = .{
            check,       job.memory.allocator(), job.argv,                 unit.root,
            batch.began, batch.stop,             batch.admission.select(),
        };
        job.future = check.io.concurrent(timed_exec, args) catch check.io.async(timed_exec, args);
    }
    errdefer for (jobs) |*job| {
        // Reap the jobs whose results we have not taken before their arenas go away.
        if (job.future) |*future| {
            _ = future.await(check.io) catch |err| switch (err) {
                error.OutOfMemory => {},
            };
        }
    };
    for (batch.units, jobs) |unit, *job| {
        if (job.refusal) |why| {
            try report.not_ran(arena, writer, job.label, job.argv, why, "");
            state.bad = true;
            continue;
        }
        const future = if (job.future) |*item| item else continue;
        const pending_result = future.await(check.io);
        job.future = null;
        const completed = try pending_result;
        const execution = completed.execution;
        if (execution.failure) |why| {
            try report.not_ran(arena, writer, job.label, job.argv, why, execution.text);
            state.bad = true;
            if (outcome.* == .unknown or execution.outcome == .cancelled or execution.outcome == .timeout and outcome.* != .cancelled) {
                outcome.* = execution.outcome;
            }
            continue;
        }
        try report.unit(arena, writer, state, .{
            .label = job.label,
            .id = batch.checkers[unit.checker].id,
            .cwd = batch.cwd,
            .root = unit.root,
            .argv = job.argv,
            .text = execution.text,
            .code = execution.code,
            .seconds = completed.seconds,
            .single = batch.single,
            .io = check.io,
            .finder = check.lsp_tool.client.options.fallback,
            .gate = check.gate,
        });
    }
    errdefer comptime unreachable;
}

const TimedExecution = struct { execution: Execution, seconds: f64 };

fn timed_exec(
    check: *const Check,
    arena: Allocator,
    argv: []const []const u8,
    dir: []const u8,
    began: @FieldType(Batch, "began"),
    stop: Stop,
    profile: ?*const Profile,
) Failure!TimedExecution {
    const start = Io.Timestamp.now(check.io, .awake);
    const execution = try check.exec(arena, argv, dir, remaining(check.io, began), stop, profile);
    const seconds = @as(f64, @floatFromInt(start.untilNow(check.io, .awake).nanoseconds)) /
        std.time.ns_per_s;
    return .{ .execution = execution, .seconds = seconds };
}

fn result(
    arena: Allocator,
    message: []const u8,
    outcome: Outcome,
    bad: bool,
    structured: bool,
) Failure!Checked {
    return result_with_count(arena, message, .{ .tag = outcome }, bad, structured);
}

fn result_with_count(
    arena: Allocator,
    message: []const u8,
    outcome: CheckOutcome,
    bad: bool,
    structured: bool,
) Failure!Checked {
    return .{ .outcome = outcome, .result = .{
        .text = message,
        .failed = bad,
        .details_json = if (structured)
            try std.json.Stringify.valueAlloc(arena, outcome.wire(), .{})
        else
            "",
    } };
}

fn remaining(io: Io, began: Io.Timestamp) u64 {
    const elapsed = began.untilNow(io, .awake).nanoseconds;
    return TIMEOUT_NS -| @as(u64, @intCast(@max(0, elapsed)));
}

fn real(check: *const Check, arena: Allocator, path: []const u8) Failure![]const u8 {
    return @import("../platform/paths.zig").real_path(arena, check.io, path) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => path,
    };
}

fn file_kind(check: *const Check, path: []const u8) ?Io.File.Kind {
    const info = Io.Dir.cwd().statFile(check.io, path, .{}) catch return null;
    return info.kind;
}

fn has_match(check: *const Check, path: []const u8, checker: *const config.Checker) bool {
    var dir = Io.Dir.cwd().openDir(check.io, path, .{ .iterate = true }) catch return false;
    defer dir.close(check.io);
    var entries = dir.iterate();
    for (0..DIR_ENTRIES_MAX) |_| {
        const entry = entries.next(check.io) catch return false;
        const item = entry orelse return false;
        if (item.kind != .directory and checker.matches(item.name)) return true;
    }
    return false;
}

fn root_of(check: *const Check, cwd: []const u8, folder: []const u8, markers: []const []const u8) []const u8 {
    const inside = !std.fs.path.isAbsolute(report.rel(folder, cwd));
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    var dir = folder;
    for (0..256) |_| {
        for (markers) |marker| {
            const path = std.fs.path.join(scratch, &.{ dir, marker }) catch return folder;
            if (check.file_kind(path) != null) return dir;
        }
        if (std.mem.eql(u8, dir, cwd)) return cwd;
        if (!inside) {
            const git = std.fs.path.join(scratch, &.{ dir, ".git" }) catch return folder;
            if (check.file_kind(git) != null) return dir;
        }
        dir = std.fs.path.dirname(dir) orelse break;
    }
    return if (inside) cwd else folder;
}

fn changed(
    check: *const Check,
    arena: Allocator,
    cwd: []const u8,
    paths: *std.ArrayList([]const u8),
    began: @FieldType(Batch, "began"),
    stop: Stop,
    admission: *Admission,
) Failure!bool {
    const status = try check.exec(
        arena,
        &.{ "git", "status", "--porcelain", "-z", "--untracked-files=all" },
        cwd,
        remaining(check.io, began),
        stop,
        admission.select(),
    );
    if (status.failure != null or status.code != 0) return false;
    const top = try check.exec(
        arena,
        &.{ "git", "rev-parse", "--show-toplevel" },
        cwd,
        remaining(check.io, began),
        stop,
        admission.select(),
    );
    if (top.failure != null or top.code != 0) return false;
    const base = std.mem.trimEnd(u8, top.text, "\r\n");
    var entries = std.mem.splitScalar(u8, status.text, 0);
    while (entries.next()) |entry| {
        if (entry.len < 4) continue;
        if (entry[0] == 'R' or entry[1] == 'R' or entry[0] == 'C' or entry[1] == 'C') _ = entries.next();
        if (entry[0] == 'D' or entry[1] == 'D') continue;
        const path = entry[3..];
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            if (SKIP_DIRS.has(part)) break;
        } else {
            if (paths.items.len == PATHS_MAX) return false;
            try paths.append(arena, try std.fs.path.join(arena, &.{ base, path }));
        }
    }
    return true;
}

const Formatted = union(enum) {
    changed: usize,
    failed: struct { text: []const u8, outcome: Outcome = .failed },
};

fn format_file(
    check: *const Check,
    arena: Allocator,
    cwd: []const u8,
    file: []const u8,
    checker: *const config.Checker,
    began: @FieldType(Batch, "began"),
    stop: Stop,
    admission: *Admission,
) Failure!Formatted {
    if (std.fs.path.isAbsolute(report.rel(file, cwd))) {
        return .{ .failed = .{ .text = "the file is outside the workspace" } };
    }
    const dir = std.fs.path.dirname(file) orelse cwd;
    const root = check.root_of(cwd, dir, checker.markers);
    const argv = try config.fill(arena, checker.format, &.{file}, dir, root);
    if (try check.refusal(arena, argv, dir)) |why| return .{ .failed = .{ .text = why } };
    const current = Io.Dir.cwd().readFileAlloc(check.io, file, arena, .limited(OUTPUT_BYTES_MAX)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failed = .{ .text = @errorName(err) } },
    };
    const stdin = if (checker.format_stdin) current else "";
    if (stdin.len > Child.STDIN_MAX) return .{ .failed = .{ .text = "formatter input is too large" } };
    if (std.mem.findScalar(u8, stdin, 0) != null) return .{ .failed = .{ .text = "formatter input contains a NUL byte" } };
    const output = try check.exec_input(
        arena,
        argv,
        dir,
        remaining(check.io, began),
        stop,
        stdin,
        admission.select(),
    );
    if (output.failure) |why| return .{ .failed = .{ .text = why, .outcome = output.outcome } };
    if (output.code != 0) {
        const trimmed = std.mem.trim(u8, output.text, &std.ascii.whitespace);
        const line = trimmed[0..@min(200, std.mem.findScalar(u8, trimmed, '\n') orelse trimmed.len)];
        return .{ .failed = .{ .text = if (line.len > 0) line else "formatter failed" } };
    }
    if (std.mem.eql(u8, current, output.text)) return .{ .changed = 0 };
    const ref = try arena.print("HEAD:./{s}", .{std.fs.path.basename(file)});
    const history = &.{ "git", "show", ref };
    if (try check.refusal(arena, history, dir)) |why| return .{ .failed = .{ .text = why } };
    const base = try check.exec(
        arena,
        history,
        dir,
        remaining(check.io, began),
        stop,
        admission.select(),
    );
    if (base.failure) |why| return .{ .failed = .{ .text = why, .outcome = base.outcome } };
    const merged = try formatting.keep_blame(arena, current, if (base.code == 0) base.text else null, output.text) orelse
        return .{ .failed = .{ .text = "formatter diff limit passed" } };
    if (merged.lines == 0) return .{ .changed = 0 };
    const write_target = @import("../platform/write_target.zig");
    var bound_target: ?write_target.WriteTarget = null;
    defer if (bound_target) |*t| t.deinit(check.io);
    if (check.gate.check_fn != null) {
        const args = try std.json.Stringify.valueAlloc(arena, .{ .path = file }, .{});
        var bound = check.gate.check_bound(arena, .{ .id = "check", .name = "edit", .args = args });
        defer bound.deinit(check.io);
        switch (bound.result) {
            .allow => {
                bound_target = bound.write_target orelse return .{
                    .failed = .{ .text = "cannot bind write target to its parent folder" },
                };
                bound.write_target = null;
            },
            .deny => |why| return .{ .failed = .{ .text = try arena.dupe(u8, why) } },
            .ask => return .{ .failed = .{ .text = "the format change requires approval" } },
        }
    }
    if (stop.load(.acquire)) return .{ .failed = .{ .text = INTERRUPTED, .outcome = .cancelled } };
    if (remaining(check.io, began) == 0) {
        return .{ .failed = .{ .text = TIMED_OUT, .outcome = .timeout } };
    }
    if (bound_target == null) {
        bound_target = write_target.open(arena, check.io, file) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.SymLinkParent => return .{
                .failed = .{ .text = "a parent folder is a symbolic link" },
            },
            error.UnresolvedLink => return .{
                .failed = .{
                    .text = "cannot resolve link target (link loop or too many links)",
                },
            },
            error.CannotBind => return .{
                .failed = .{ .text = "cannot bind write target to its parent folder" },
            },
            error.BadPathName => return .{ .failed = .{ .text = "invalid file path" } },
            error.NameTooLong => return .{
                .failed = .{ .text = "path is too long or too deep" },
            },
            else => return .{ .failed = .{ .text = @errorName(err) } },
        };
    }
    bound_target.?.write_atomic(check.io, merged.text) catch |err| switch (err) {
        error.SymLinkParent => return .{
            .failed = .{ .text = "a parent folder is a symbolic link" },
        },
        error.NotRegularFile => return .{ .failed = .{ .text = "not a regular file" } },
        else => return .{ .failed = .{ .text = @errorName(err) } },
    };
    return .{ .changed = merged.lines };
}

fn refusal(check: *const Check, arena: Allocator, argv: []const []const u8, dir: []const u8) Failure!?[]const u8 {
    if (check.gate.check_fn == null) return null;
    var quoted: std.ArrayList([]const u8) = .empty;
    for (argv) |arg| try quoted.append(arena, try @import("../codemode/checks_config.zig").shell_quote(arena, arg));
    const args = try std.json.Stringify.valueAlloc(arena, .{
        .command = try std.mem.join(arena, " ", quoted.items),
        .dir = dir,
    }, .{});
    return switch (check.gate.check(.{ .id = "check", .name = "bash", .args = args })) {
        .allow => null,
        .deny => |line| try arena.dupe(u8, line),
        .ask => "the checker command requires approval; run it with bash to request approval",
    };
}

const Execution = struct {
    text: []const u8 = "",
    code: i32 = -1,
    failure: ?[]const u8 = null,
    outcome: Outcome = .failed,
};

fn exec(
    check: *const Check,
    arena: Allocator,
    argv: []const []const u8,
    dir: []const u8,
    timeout_ns: u64,
    stop: Stop,
    profile: ?*const Profile,
) Failure!Execution {
    return check.exec_input(arena, argv, dir, timeout_ns, stop, "", profile);
}

fn exec_input(
    check: *const Check,
    arena: Allocator,
    argv: []const []const u8,
    dir: []const u8,
    timeout_ns: u64,
    stop: Stop,
    stdin: []const u8,
    profile: ?*const Profile,
) Failure!Execution {
    if (stop.load(.acquire)) return .{ .failure = INTERRUPTED, .outcome = .cancelled };
    if (timeout_ns == 0) return .{ .failure = TIMED_OUT, .outcome = .timeout };
    var missing: guard_module.Capabilities = .empty;
    const options = guard_module.prepare(arena, &check.guard, .{
        .profile = profile,
        .options = .{ .argv = argv, .cwd = dir, .env = check.env, .stdin = stdin, .capture_max = OUTPUT_BYTES_MAX },
    }, &missing) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CapabilityMissing, error.PathUnresolved => {
            return .{ .failure = "the sandbox cannot start the checker" };
        },
    };
    const output = Child.run_controlled(arena, check.io, check.clock, options, timeout_ns, stop) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .failure = try arena.print("machine problem: {t}", .{err}) },
    };
    const joiner = if (output.stdout.len > 0 and !std.mem.endsWith(u8, output.stdout, "\n") and output.stderr.len > 0) "\n" else "";
    const message = try std.mem.concat(arena, u8, &.{ output.stdout, joiner, output.stderr });
    if (stop.load(.acquire)) return .{ .failure = INTERRUPTED, .outcome = .cancelled, .text = message };
    if (output.timed_out) return .{ .failure = TIMED_OUT, .outcome = .timeout, .text = message };
    if (output.stdout_total > output.stdout.len or output.stderr_total > output.stderr.len) {
        return .{ .failure = "the check's output limit passed", .text = message };
    }
    return switch (output.end) {
        .exited => |code| .{ .code = @intCast(code), .text = message },
        .failed_start => |why| .{ .failure = switch (why.reason) {
            .not_found => "not started: command not found",
            .access_denied, .not_executable => "not started: permission denied or not executable",
            else => "machine problem: the process could not be started or watched",
        }, .text = message },
        .signaled => |signal| .{ .code = 128 + @as(i32, @intCast(signal)), .text = message },
        .crashed => .{ .failure = "machine problem: the process could not be started or watched", .text = message },
    };
}

const INTERRUPTED = "interrupted (cancelled by the user or a steer)";
const TIMED_OUT = "timed out (the check's time limit passed)";

fn diagnose(
    check: *const Check,
    arena: Allocator,
    writer: *std.ArrayList(u8),
    skipped: []const []const u8,
    cwd: []const u8,
    outcome: *Outcome,
    state: *report.State,
    began: Io.Timestamp,
    stop: Stop,
) Failure!void {
    var asked: u32 = 0;
    var left: u32 = 0;
    var unanswered = false;
    var answered = false;
    const started = Io.Timestamp.now(check.io, .awake);
    const budget_ns = @min(remaining(check.io, began), LSP_WAIT_NS);
    for (skipped) |file| {
        if (check.file_kind(file) != .file) continue;
        const shown = report.rel(file, cwd);
        // As the reference route: a file no installed server takes, or a tie, gets no line.
        const client = check.lsp_tool.client;
        const server = try client.server_of(arena, check.lsp_tool.table, shown) orelse continue;
        const elapsed = started.untilNow(check.io, .awake).nanoseconds;
        const wait_ns = budget_ns -| @as(u64, @intCast(@max(0, elapsed)));
        if (asked == LSP_FILES_MAX or wait_ns == 0 or stop.load(.acquire)) {
            left += 1;
            continue;
        }
        asked += 1;
        const answer = try client.ask(arena, check.lsp_tool.table, .{
            .kind = .diagnostics,
            .path = shown,
            .within_ns = wait_ns,
        });
        if (answer.diagnostics) |batch| {
            try writer.print(arena, "{s}\n", .{answer.text});
            if (batch.received) {
                answered = true;
                if (batch.total > 0 and (outcome.* == .clean or outcome.* == .unknown))
                    outcome.* = .diagnostics;
                state.diagnostics += batch.total;
                state.bad = state.bad or batch.errors > 0;
                continue;
            }
        } else {
            const why = if (answer.reason.len > 0) answer.reason else std.mem.trim(u8, answer.text, &std.ascii.whitespace);
            try writer.print(arena, "lsp {s}: no diagnostics of {s} ({s}{s}\n", .{
                server, shown, why, LSP_NOT_CLEAN,
            });
        }
        unanswered = true;
    }
    if (left > 0) {
        unanswered = true;
        try writer.print(arena, "lsp: {d} more {s} not asked ({d} at most, or the call stopped{s}\n", .{
            left, if (left == 1) "file" else "files", LSP_FILES_MAX, LSP_NOT_CLEAN,
        });
    }
    if (unanswered and outcome.* == .clean) outcome.* = .unknown;
    if (answered and !unanswered and outcome.* == .unknown) outcome.* = .clean;
}
