//! The bash tool and the check runner over the process thread: a command in a shell of the
//! sandbox profile, its time limit, its interrupt, background jobs and the result the model
//! reads (a cleaned preview of the output, the spill file of a cut output, the end).

const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const model_text = @import("model_text.zig");
const outcome = @import("outcome.zig");
const cap = @import("cap.zig");
const Spill = @import("spill.zig").Spill;
const procs_module = @import("procs.zig");
const Procs = procs_module.Procs;

const Result = catalog.Result;
const Args = files.Args;

pub const TIMEOUT_S_DEFAULT: u32 = 120;
pub const TIMEOUT_S_MAX: u32 = 3600;
/// The longest wait on a job in one call.
pub const WAIT_S_MAX: u32 = 600;
comptime {
    // A command's own time limit ends it before a wait with no limit gives up.
    assert(@as(u64, TIMEOUT_S_MAX) * std.time.ns_per_s < procs_module.WAIT_NS_MAX);
}
/// A kill waits this long for the job's end.
const KILL_WAIT_NS: u64 = 5 * std.time.ns_per_s;
/// The bash tool's text when the machine has no bash (Windows without Git Bash).
pub const NO_BASH = "no bash on this machine; use tools.pwsh";
const KILL_REASON = "the call asked to kill the job";

/// The word of each end state in a job read (bash job=ID) and its status read: the words the
/// model reads (running, ended, timeout, cancelled). The state stays an enum inside.
pub const JOB_STATE_WORDS = std.EnumArray(outcome.State, []const u8).init(.{
    .passed = "ended",
    .failed = "ended",
    .not_started = "ended",
    .killed = "cancelled",
    .timed_out = "timeout",
    .interrupted = "cancelled",
    .machine_error = "ended",
});

/// No result counts: the bash tool reports an end, not a test run.
const NO_COUNTS: outcome.Parser = .{ .parse_fn = no_counts };

fn no_counts(_: ?*anyopaque, _: []const u8) ?outcome.Counts {
    return null;
}

fn interrupted() Result {
    return .{ .text = catalog.INTERRUPTED, .failed = true };
}

fn json(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{ .emit_null_optional_fields = false }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// The output as the model reads it: clean text within the tool cap.
const Preview = struct {
    text: []const u8,
    /// The text is not the whole output.
    cut: bool,
};

/// The whole output when it fits the tool cap; else its head and its end around the cut
/// line, which names the spill file with the whole output. A spill file the process thread
/// did not write (an output under HEAD_MAX with too many lines) is written here.
fn preview_of(arena: std.mem.Allocator, spill: *Spill, kind: []const u8, parts: cap.Parts, spill_path: []const u8) error{OutOfMemory}!Preview {
    if (!cap.over(parts, cap.CAP, cap.OUT_LINES)) {
        const cleaned = try model_text.clean(arena, parts.head);
        if (cleaned.binary) return .{ .text = try std.fmt.allocPrint(arena, "(binary output: {d} bytes)", .{parts.total}), .cut = false };
        return .{ .text = cleaned.text, .cut = false };
    }
    const whole_here = parts.head.len == parts.total;
    const path = if (spill_path.len > 0) spill_path else if (whole_here) (try spill.write(arena, kind, parts.head)) orelse "" else "";
    const kept = (try cap.cut(arena, parts, cap.CAP, cap.CAP_HEAD, cap.OUT_LINES, path, 0)).?;
    const head = try model_text.clean(arena, kept.head);
    const tail = try model_text.clean(arena, kept.tail);
    if (head.binary or tail.binary) return .{ .text = try std.fmt.allocPrint(arena, "(binary output: {d} bytes)", .{parts.total}), .cut = true };
    return .{ .text = try std.mem.concat(arena, u8, &.{ head.text, kept.note, tail.text }), .cut = true };
}

fn parts_of(finished: procs_module.Finished) cap.Parts {
    if (!finished.cut) return .of_text(finished.output);
    return .{ .head = finished.head, .tail = finished.output, .total = finished.total, .newlines = finished.newlines };
}

/// One ended command as a result: the preview, then a cut note, then the end when it is not
/// a plain success.
fn ended(arena: std.mem.Allocator, spill: *Spill, kind: []const u8, finished: procs_module.Finished, timeout_s: u32, stop_reason: []const u8, job: ?u32, structured: bool) error{OutOfMemory}!Result {
    if (finished.stop == .interrupt) return interrupted();
    if (finished.missing.count() > 0) {
        return files.fail(arena, "the sandbox cannot start this command: it lacks {d} capabilities the profile needs", .{finished.missing.count()});
    }
    const how: outcome.Run = .{
        .end = finished.end,
        .stop = finished.stop,
        .stop_reason = stop_reason,
        .timeout_s = timeout_s,
        .machine = finished.machine,
        .output = finished.output,
    };
    const result = try outcome.of(arena, how, NO_COUNTS);
    const preview = try preview_of(arena, spill, kind, parts_of(finished), finished.spill);
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    const exit: ?u32 = if (finished.end == .exited) finished.end.exited else null;
    write_text(writer, preview, result, exit, finished.ms, job) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        var job_buffer: [16]u8 = undefined;
        const job_text: ?[]const u8 = if (job) |n| std.fmt.bufPrint(&job_buffer, "{d}", .{n}) catch unreachable else null;
        details = try json(arena, .{
            .exit = exit,
            .state = if (job != null) JOB_STATE_WORDS.get(result.state) else @tagName(result.state),
            .ms = finished.ms,
            .output = preview.text,
            .truncated = preview.cut,
            .spill = if (finished.spill.len > 0) finished.spill else null,
            .job = job_text,
        });
    }
    return .{ .text = out.written(), .details_json = details, .failed = result.state != .passed };
}

fn write_text(writer: *std.Io.Writer, preview: Preview, result: outcome.Outcome, exit: ?u32, ms: u64, job: ?u32) std.Io.Writer.Error!void {
    if (job) |n| try writer.print("job {d} ended\n", .{n});
    try writer.writeAll(preview.text);
    if (preview.text.len > 0 and preview.text[preview.text.len - 1] != '\n') try writer.writeByte('\n');
    switch (result.state) {
        .passed => {},
        .failed => {
            try writer.print("[exit {d} · ", .{exit.?});
            try write_time(writer, ms);
            try writer.writeAll("]\n");
        },
        else => try writer.print("{s}\n", .{result.report}),
    }
}

fn seconds_arg(args: Args, name: []const u8, fallback: u32, max: u32) ?u32 {
    const value = args.number(name) orelse return fallback;
    if (!(value > 0)) return null;
    if (value >= @as(f64, @floatFromInt(max))) return max;
    return @intFromFloat(@ceil(value));
}

fn job_arg(args: Args) ?u32 {
    if (args.int("job")) |n| {
        if (n > 0 and n <= std.math.maxInt(u32)) return @intCast(n);
        return null;
    }
    const text = args.string("job") orelse return null;
    const digits = if (std.mem.startsWith(u8, text, "job ")) text["job ".len..] else text;
    return std.fmt.parseInt(u32, digits, 10) catch null;
}

/// The bash tool. `procs` is null when the machine has no bash.
pub fn run(arena: std.mem.Allocator, procs: ?*Procs, spill: *Spill, args: Args, structured: bool, stop: *const std.atomic.Value(bool)) error{OutOfMemory}!Result {
    const shells = procs orelse return files.fail(arena, NO_BASH, .{});
    if (args.get("job") != null) return run_job(arena, shells, spill, args, structured, stop);
    if (args.boolean("status_only")) return files.fail(arena, "status_only requires an owned background job; no command ran", .{});
    const command = args.string("command") orelse return files.fail(arena, "bash needs command (or job)", .{});
    if (std.mem.trim(u8, command, " \t\r\n").len == 0) return files.fail(arena, "bash needs a command that is not empty", .{});
    const timeout_s = seconds_arg(args, "timeout", TIMEOUT_S_DEFAULT, TIMEOUT_S_MAX) orelse
        return files.fail(arena, "timeout must be a number of seconds above 0", .{});
    const background = args.boolean("background");
    const id = shells.submit(.{
        .command = command,
        .timeout_ns = if (background) 0 else @as(u64, timeout_s) * std.time.ns_per_s,
        .job = background,
    }) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.Busy => files.fail(arena, "bash is busy: too many shells and jobs run", .{}),
        error.TooManyJobs => files.fail(arena, "too many background jobs: at most {d}; end one with job=ID, kill=true", .{procs_module.JOBS_MAX}),
        error.CommandTooLong => files.fail(arena, "the command is longer than {d} bytes", .{procs_module.COMMAND_MAX}),
        error.BadCommand => files.fail(arena, "the command has a NUL byte", .{}),
    };
    if (background) {
        const number = shells.job_number(id);
        const details = if (structured) try json(arena, .{ .job = try std.fmt.allocPrint(arena, "{d}", .{number}), .state = "running" }) else "";
        return .{ .text = try std.fmt.allocPrint(arena, "job {d} started; job={d} with wait=seconds or kill=true", .{ number, number }), .details_json = details };
    }
    if (!shells.wait(id, stop, null, true)) return files.fail(arena, outcome.NOT_WATCHED, .{});
    const finished = try shells.take(id, arena);
    return ended(arena, spill, "out", finished, timeout_s, "", null, structured);
}

/// A user's shell line (`command/exec`) that ended, as its item keeps it.
pub const UserEnd = struct {
    /// The text the bash tool gives: the output within the tool cap, then the end.
    text: []const u8,
    /// Null: the command did not exit by itself.
    exit: ?u32,
    failed: bool,
};

/// The end of a user's shell line that ran `timeout_s` at most. A cut text that the process
/// thread did not spill goes to a `user` spill file.
pub fn user_end(arena: std.mem.Allocator, spill: *Spill, finished: procs_module.Finished, timeout_s: u32) error{OutOfMemory}!UserEnd {
    const result = try ended(arena, spill, "user", finished, timeout_s, "", null, false);
    const exit: ?u32 = if (finished.end == .exited) finished.end.exited else null;
    return .{ .text = result.text, .exit = exit, .failed = result.failed };
}

fn run_job(arena: std.mem.Allocator, shells: *Procs, spill: *Spill, args: Args, structured: bool, stop: *const std.atomic.Value(bool)) error{OutOfMemory}!Result {
    const number = job_arg(args) orelse return files.fail(arena, "job must be a job number", .{});
    const id = shells.find_job(number) orelse return files.fail(arena, "no job {d}: it ended and was read, or never started", .{number});
    const kill = args.boolean("kill");
    const status_only = args.boolean("status_only");
    if (kill) shells.cancel(id, .kill);
    const wait_s = seconds_arg(args, "wait", 0, WAIT_S_MAX) orelse 0;
    const wait_ns: u64 = if (kill) KILL_WAIT_NS else @as(u64, wait_s) * std.time.ns_per_s;
    const done = shells.wait(id, stop, wait_ns, false);
    if (!done and stop.load(.acquire)) return interrupted();
    if (status_only) return status(arena, shells, id, number, structured);
    if (done) {
        const finished = try shells.take(id, arena);
        return ended(arena, spill, "out", finished, 0, KILL_REASON, number, structured);
    }
    const peek = try shells.peek(id, arena);
    const parts: cap.Parts = if (peek.head.len == peek.total) .of_text(peek.head) else .{ .head = peek.head, .tail = peek.tail, .total = peek.total, .newlines = peek.newlines };
    const preview = try preview_of(arena, spill, "out", parts, peek.spill);
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print("job {d} running for {d} s\n{s}", .{ number, peek.ms / std.time.ms_per_s, preview.text }) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        details = try json(arena, .{
            .state = "running",
            .ms = peek.ms,
            .output = preview.text,
            .truncated = preview.cut,
            .spill = if (peek.spill.len > 0) peek.spill else null,
            .job = try std.fmt.allocPrint(arena, "{d}", .{number}),
        });
    }
    return .{ .text = out.written(), .details_json = details };
}

/// A job's state without taking it: an ended job stays readable by job=ID. The text is one facts
/// line, `[job N · STATE · TIME · whole output: PATH]`: a job writes its whole output to the file
/// PATH from its start (no path only when that file did not open). The details have job, state,
/// exit (-1 while it runs or when it ended with no exit code), ms, spill (the file) and killed
/// (timeout or cancelled, when the job was ended), and no output: a reader reads the file. ms is
/// the time since its start (to its end once it ended).
fn status(arena: std.mem.Allocator, shells: *Procs, id: procs_module.SlotId, number: u32, structured: bool) error{OutOfMemory}!Result {
    const peek = try shells.peek(id, arena);
    var state: ?outcome.State = null;
    var exit: ?u32 = null;
    var killed: ?[]const u8 = null;
    if (peek.end) |end| {
        const result = try outcome.of(arena, .{ .end = end, .stop = peek.stop, .stop_reason = KILL_REASON, .machine = peek.machine, .output = peek.tail }, NO_COUNTS);
        state = result.state;
        if (end == .exited) exit = end.exited;
        killed = killed_of(result.state);
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    write_status(&out.writer, number, state, exit, peek.ms, peek.spill) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        details = try json(arena, .{
            .job = try std.fmt.allocPrint(arena, "{d}", .{number}),
            .state = if (state) |s| JOB_STATE_WORDS.get(s) else "running",
            .exit = if (exit) |code| @as(i64, code) else -1,
            .ms = peek.ms,
            .spill = if (peek.spill.len > 0) peek.spill else null,
            .killed = killed,
        });
    }
    return .{ .text = out.written(), .details_json = details };
}

/// The `killed` member of a status read: `timeout` or `cancelled` when the job was ended by its
/// time limit or by a kill; null for any other end, so the member is absent (never null).
fn killed_of(state: outcome.State) ?[]const u8 {
    return switch (state) {
        .killed, .timed_out, .interrupted => JOB_STATE_WORDS.get(state),
        .passed, .failed, .not_started, .machine_error => null,
    };
}

/// The facts line of a status read: the running, timeout and cancelled states by their word, an
/// ended job by its exit. A null state is a job that still runs.
fn write_status(writer: *std.Io.Writer, number: u32, state: ?outcome.State, exit: ?u32, ms: u64, spill: []const u8) std.Io.Writer.Error!void {
    try writer.print("[job {d} · ", .{number});
    if (state == .timed_out) {
        try writer.print("timed out after {d} s", .{@as(f64, @floatFromInt(ms)) / std.time.ms_per_s});
    } else if (exit) |code| {
        try writer.print("exit {d}", .{code});
    } else if (state) |ended_state| {
        try writer.writeAll(JOB_STATE_WORDS.get(ended_state));
    } else {
        try writer.writeAll("running");
    }
    try writer.writeAll(" · ");
    try write_time(writer, ms);
    if (spill.len > 0) try writer.print(" · whole output: {s}", .{spill});
    try writer.writeAll("]\n");
}

/// A run time as people read it: `850 ms`, `2.5 s`, `3m 7s`.
fn write_time(writer: *std.Io.Writer, ms: u64) std.Io.Writer.Error!void {
    if (ms < std.time.ms_per_s) return writer.print("{d} ms", .{ms});
    if (ms < std.time.ms_per_min) return writer.print("{d:.1} s", .{@as(f64, @floatFromInt(ms)) / std.time.ms_per_s});
    return writer.print("{d}m {d}s", .{ ms / std.time.ms_per_min, ms / std.time.ms_per_s % 60 });
}

/// Runs one check, test or gate command and gives its outcome. `stop` interrupts it.
pub fn check(arena: std.mem.Allocator, shells: *Procs, command: []const u8, timeout_s: u32, parser: outcome.Parser, stop: *const std.atomic.Value(bool)) (procs_module.RequestError || error{OutOfMemory})!outcome.Outcome {
    assert(timeout_s > 0);
    const limit_s = @min(timeout_s, TIMEOUT_S_MAX);
    const id = try shells.submit(.{ .command = command, .timeout_ns = @as(u64, limit_s) * std.time.ns_per_s });
    if (!shells.wait(id, stop, null, true)) return .{ .state = .machine_error, .report = outcome.NOT_WATCHED };
    const finished = try shells.take(id, arena);
    if (finished.missing.count() > 0) {
        return .{ .state = .not_started, .report = "not started: the sandbox lacks a capability the profile needs" };
    }
    return outcome.of(arena, .{
        .end = finished.end,
        .stop = finished.stop,
        .timeout_s = limit_s,
        .machine = finished.machine,
        .output = finished.output,
    }, parser);
}

/// Runs checks in order into `outcomes`; after one that timed out or was interrupted, the
/// rest are not launched.
pub fn check_all(arena: std.mem.Allocator, shells: *Procs, commands: []const []const u8, timeout_s: u32, parser: outcome.Parser, stop: *const std.atomic.Value(bool), outcomes: []outcome.Outcome) (procs_module.RequestError || error{OutOfMemory})!void {
    assert(outcomes.len == commands.len);
    var stopped: ?outcome.State = null;
    for (commands, outcomes) |command, *result| {
        if (stopped) |state| {
            result.* = outcome.not_launched(state);
            continue;
        }
        result.* = try check(arena, shells, command, timeout_s, parser, stop);
        switch (result.state) {
            .timed_out, .interrupted => stopped = result.state,
            else => {},
        }
    }
}

test "harness bash: killed is timeout or cancelled for a job that was ended, else absent" {
    const testing = std.testing;
    try testing.expectEqualStrings("timeout", killed_of(.timed_out).?);
    try testing.expectEqualStrings("cancelled", killed_of(.killed).?);
    try testing.expectEqualStrings("cancelled", killed_of(.interrupted).?);
    for ([_]outcome.State{ .passed, .failed, .not_started, .machine_error }) |state| {
        try testing.expectEqual(@as(?[]const u8, null), killed_of(state));
    }
    // A null member is left out of the details.
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const details = try json(arena_state.allocator(), .{ .state = "ended", .killed = killed_of(.passed) });
    try testing.expectEqualStrings("{\"state\":\"ended\"}", details);
}

test "harness bash: a status read is one facts line: state or exit, time, whole output" {
    const Case = struct { state: ?outcome.State, exit: ?u32, ms: u64, spill: []const u8, text: []const u8 };
    const cases = [_]Case{
        .{ .state = null, .exit = null, .ms = 850, .spill = "", .text = "[job 1 · running · 850 ms]\n" },
        .{ .state = .passed, .exit = 0, .ms = 2500, .spill = "/x/bash-1-1.log", .text = "[job 1 · exit 0 · 2.5 s · whole output: /x/bash-1-1.log]\n" },
        .{ .state = .failed, .exit = 2, .ms = 187_000, .spill = "", .text = "[job 1 · exit 2 · 3m 7s]\n" },
        .{ .state = .killed, .exit = null, .ms = 9000, .spill = "", .text = "[job 1 · cancelled · 9.0 s]\n" },
        .{ .state = .timed_out, .exit = null, .ms = 9000, .spill = "", .text = "[job 1 · timed out after 9 s · 9.0 s]\n" },
    };
    for (cases) |c| {
        var buffer: [128]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buffer);
        try write_status(&writer, 1, c.state, c.exit, c.ms, c.spill);
        try std.testing.expectEqualStrings(c.text, writer.buffered());
    }
}
