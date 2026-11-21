//! The bash tool and the check runner over the process thread: a command in a shell of the
//! sandbox profile, its time limit, its interrupt, background jobs and the result the model
//! reads (a cleaned preview of the output, the spill file of a cut output, the end).

const std = @import("std");
const assert = std.debug.assert;
const catalog = @import("catalog.zig");
const files = @import("files.zig");
const model_text = @import("model_text.zig");
const outcome = @import("outcome.zig");
const procs_module = @import("procs.zig");
const Procs = procs_module.Procs;

const Result = catalog.Result;
const Args = files.Args;

pub const TIMEOUT_S_DEFAULT: u32 = 120;
pub const TIMEOUT_S_MAX: u32 = 3600;
/// The longest wait on a job in one call.
pub const WAIT_S_MAX: u32 = 600;
/// A kill waits this long for the job's end.
const KILL_WAIT_NS: u64 = 5 * std.time.ns_per_s;
/// The output bytes the model reads; a longer output shows its end and names its spill file.
pub const PREVIEW_MAX: u32 = procs_module.HEAD_MAX;
/// The bash tool's text when the machine has no bash (Windows without Git Bash).
pub const NO_BASH = "no bash on this machine; use tools.pwsh";
const KILL_REASON = "the call asked to kill the job";

comptime {
    // A cut preview always has the whole output in a spill file.
    assert(PREVIEW_MAX <= procs_module.HEAD_MAX);
    assert(PREVIEW_MAX <= procs_module.TAIL_MAX);
}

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

/// The output as the model reads it: clean text, at most PREVIEW_MAX bytes from its end,
/// starting on a line.
const Preview = struct {
    text: []const u8,
    /// The text is not the whole output.
    cut: bool,
};

fn preview_of(arena: std.mem.Allocator, bytes: []const u8, whole: bool) error{OutOfMemory}!Preview {
    const cleaned = try model_text.clean(arena, bytes);
    if (cleaned.binary) return .{ .text = try std.fmt.allocPrint(arena, "(binary output: {d} bytes)", .{bytes.len}), .cut = !whole };
    var text = cleaned.text;
    var cut = !whole;
    if (text.len > PREVIEW_MAX) {
        text = text[text.len - PREVIEW_MAX ..];
        cut = true;
    }
    if (cut) {
        // Start on a whole line (and never inside a UTF-8 sequence).
        if (std.mem.findScalar(u8, text, '\n')) |newline| {
            if (newline + 1 < text.len) text = text[newline + 1 ..];
        } else {
            var start: usize = 0;
            while (start < text.len and start < 4 and (text[start] & 0xC0) == 0x80) start += 1;
            text = text[start..];
        }
    }
    return .{ .text = text, .cut = cut };
}

/// One ended command as a result: the preview, then a cut note, then the end when it is not
/// a plain success.
fn ended(arena: std.mem.Allocator, finished: procs_module.Finished, timeout_s: u32, stop_reason: []const u8, job: ?u32, structured: bool) error{OutOfMemory}!Result {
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
    const preview = try preview_of(arena, finished.output, !finished.cut);
    var out: std.Io.Writer.Allocating = .init(arena);
    const writer = &out.writer;
    const exit: ?u32 = if (finished.end == .exited) finished.end.exited else null;
    write_text(writer, preview, finished, result, exit, job) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        var job_buffer: [16]u8 = undefined;
        const job_text: ?[]const u8 = if (job) |n| std.fmt.bufPrint(&job_buffer, "{d}", .{n}) catch unreachable else null;
        details = try json(arena, .{
            .exit = exit,
            .state = @tagName(result.state),
            .output = preview.text,
            .truncated = preview.cut,
            .spill = if (finished.spill.len > 0) finished.spill else null,
            .job = job_text,
        });
    }
    return .{ .text = out.written(), .details_json = details, .failed = result.state != .passed };
}

fn write_text(writer: *std.Io.Writer, preview: Preview, finished: procs_module.Finished, result: outcome.Outcome, exit: ?u32, job: ?u32) std.Io.Writer.Error!void {
    if (job) |n| try writer.print("job {d} ended\n", .{n});
    try writer.writeAll(preview.text);
    if (preview.text.len > 0 and preview.text[preview.text.len - 1] != '\n') try writer.writeByte('\n');
    if (preview.cut) {
        if (finished.spill.len > 0) {
            try writer.print("[output cut: {d} bytes in all, the last shown; the whole output: {s}]\n", .{ finished.total, finished.spill });
        } else {
            try writer.print("[output cut: {d} bytes in all, the last shown]\n", .{finished.total});
        }
    }
    switch (result.state) {
        .passed => {},
        .failed => try writer.print("exit {d}\n", .{exit.?}),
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
pub fn run(arena: std.mem.Allocator, procs: ?*Procs, args: Args, structured: bool, stop: *const std.atomic.Value(bool)) error{OutOfMemory}!Result {
    const shells = procs orelse return files.fail(arena, NO_BASH, .{});
    if (args.get("job") != null) return run_job(arena, shells, args, structured, stop);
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
    _ = shells.wait(id, stop, null, true);
    const finished = try shells.take(id, arena);
    return ended(arena, finished, timeout_s, "", null, structured);
}

fn run_job(arena: std.mem.Allocator, shells: *Procs, args: Args, structured: bool, stop: *const std.atomic.Value(bool)) error{OutOfMemory}!Result {
    const number = job_arg(args) orelse return files.fail(arena, "job must be a job number", .{});
    const id = shells.find_job(number) orelse return files.fail(arena, "no job {d}: it ended and was read, or never started", .{number});
    const kill = args.boolean("kill");
    if (kill) shells.cancel(id, .kill);
    const wait_s = seconds_arg(args, "wait", 0, WAIT_S_MAX) orelse 0;
    const wait_ns: u64 = if (kill) KILL_WAIT_NS else @as(u64, wait_s) * std.time.ns_per_s;
    const done = shells.wait(id, stop, wait_ns, false);
    if (!done and stop.load(.acquire)) return interrupted();
    if (done) {
        const finished = try shells.take(id, arena);
        return ended(arena, finished, 0, KILL_REASON, number, structured);
    }
    const peek = try shells.peek(id, arena);
    const preview = try preview_of(arena, peek.tail, peek.total == peek.tail.len);
    var out: std.Io.Writer.Allocating = .init(arena);
    out.writer.print("job {d} running for {d} s\n{s}", .{ number, peek.ms / std.time.ms_per_s, preview.text }) catch return error.OutOfMemory;
    if (preview.cut) out.writer.print("\n[output so far: {d} bytes, the last shown]", .{peek.total}) catch return error.OutOfMemory;
    var details: []const u8 = "";
    if (structured) {
        details = try json(arena, .{
            .state = "running",
            .output = preview.text,
            .truncated = preview.cut,
            .spill = if (peek.spill.len > 0) peek.spill else null,
            .job = try std.fmt.allocPrint(arena, "{d}", .{number}),
        });
    }
    return .{ .text = out.written(), .details_json = details };
}

/// Runs one check, test or gate command and gives its outcome. `stop` interrupts it.
pub fn check(arena: std.mem.Allocator, shells: *Procs, command: []const u8, timeout_s: u32, parser: outcome.Parser, stop: *const std.atomic.Value(bool)) (procs_module.RequestError || error{OutOfMemory})!outcome.Outcome {
    assert(timeout_s > 0);
    const id = try shells.submit(.{ .command = command, .timeout_ns = @as(u64, timeout_s) * std.time.ns_per_s });
    _ = shells.wait(id, stop, null, true);
    const finished = try shells.take(id, arena);
    if (finished.missing.count() > 0) {
        return .{ .state = .not_started, .report = "did not start: the sandbox lacks a capability the profile needs" };
    }
    return outcome.of(arena, .{
        .end = finished.end,
        .stop = finished.stop,
        .timeout_s = timeout_s,
        .machine = finished.machine,
        .output = finished.output,
    }, parser);
}
