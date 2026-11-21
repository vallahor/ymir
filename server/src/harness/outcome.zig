//! The outcome of a check, a test run or a gate: what happened to the program, never a pass
//! by default. A program that did not run to its own end gets the state of what stopped it and
//! no counts; only `passed` and `failed` carry the counts a parser read from the output, and a
//! normal run whose output has no result line says "no results found", not 0 errors.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const End = @import("../process/child.zig").End;

pub const State = enum(u8) {
    passed,
    failed,
    not_started,
    killed,
    timed_out,
    interrupted,
    machine_error,
};

pub const Counts = struct {
    passed: u32 = 0,
    failed: u32 = 0,
    skipped: u32 = 0,
};

/// Why ymir ended the program before its own end.
pub const Stop = enum(u8) {
    none,
    /// The time limit ran out.
    timeout,
    /// The user (or a steer) cancelled the call.
    interrupt,
    /// ymir ended it for another reason (a job kill, a shutdown).
    kill,
};

/// A machine problem seen while the program ran, outside its own result.
pub const Machine = enum(u8) {
    none,
    disk_full,
    out_of_memory,
    too_many_processes,
    too_many_files,
};

/// How one run ended, as the process layer saw it.
pub const Run = struct {
    end: End,
    stop: Stop = .none,
    /// For `stop == .kill`: why ymir ended it.
    stop_reason: []const u8 = "",
    /// For `stop == .timeout`: the limit in seconds.
    timeout_s: u32 = 0,
    machine: Machine = .none,
    /// The program's output (stdout and stderr), for the parser and the machine signs.
    output: []const u8 = "",
};

/// Reads result counts from a run's output; null: no result line. A seam: each checker
/// passes its own.
pub const Parser = struct {
    context: ?*anyopaque = null,
    parse_fn: *const fn (context: ?*anyopaque, output: []const u8) ?Counts,

    pub fn parse(parser: Parser, output: []const u8) ?Counts {
        return parser.parse_fn(parser.context, output);
    }

    /// Lines like `3 passed; 1 failed`, `16/16 tests passed`, `All 4 tests passed.`, `2 fail`:
    /// the last line that has a count gives the counts.
    pub const words: Parser = .{ .parse_fn = parse_words };
};

pub const Outcome = struct {
    state: State,
    /// Only for `passed` and `failed`, and only when the parser found a result line.
    counts: ?Counts = null,
    /// One line: what happened. In the arena `of` got.
    report: []const u8,
};

/// The outcome of a run. The order of the causes: a stop by ymir, a machine problem, a failed
/// start, the shell's own "did not start" exits, a signal or crash, then the exit code.
pub fn of(arena: std.mem.Allocator, run: Run, parser: Parser) error{OutOfMemory}!Outcome {
    switch (run.stop) {
        .interrupt => return .{ .state = .interrupted, .report = "interrupted by the user" },
        .timeout => return .{ .state = .timed_out, .report = try std.fmt.allocPrint(arena, "timed out: the limit of {d} s ran out", .{run.timeout_s}) },
        .kill => return .{ .state = .killed, .report = try std.fmt.allocPrint(arena, "killed by ymir: {s}", .{if (run.stop_reason.len > 0) run.stop_reason else "stopped"}) },
        .none => {},
    }
    const machine = if (run.machine != .none) run.machine else machine_of_end(run.end);
    if (machine != .none) return .{ .state = .machine_error, .report = machine_report(machine) };
    switch (run.end) {
        .failed_start => |failure| {
            const why = switch (failure.reason) {
                .not_found => "the program was not found",
                .access_denied => "permission denied",
                .not_executable => "the file is not executable",
                .bad_argument => "an argument was refused",
                .system_resources => "the system refused the start",
            };
            if (failure.code == 0) return .{ .state = .not_started, .report = try std.fmt.allocPrint(arena, "did not start: {s}", .{why}) };
            return .{ .state = .not_started, .report = try std.fmt.allocPrint(arena, "did not start: {s} (OS error {d})", .{ why, failure.code }) };
        },
        .signaled => |signal| {
            if (signal_name(signal)) |name| return .{ .state = .killed, .report = try std.fmt.allocPrint(arena, "killed: signal SIG{s} ({d})", .{ name, signal }) };
            return .{ .state = .killed, .report = try std.fmt.allocPrint(arena, "killed: signal {d}", .{signal}) };
        },
        .crashed => |code| return .{ .state = .killed, .report = try std.fmt.allocPrint(arena, "killed: crash 0x{X:0>8} ({s})", .{ code, crash_name(code) }) },
        .exited => |code| {
            // The shell's own codes: 127 command not found, 126 found but not runnable.
            if (code == 127) return .{ .state = .not_started, .report = "did not start: command not found (exit 127)" };
            if (code == 126) return .{ .state = .not_started, .report = "did not start: permission denied or not executable (exit 126)" };
            if (code != 0) {
                if (machine_of_output(run.output)) |sign| return .{ .state = .machine_error, .report = machine_report(sign) };
            }
            const state: State = if (code == 0) .passed else .failed;
            const counts = parser.parse(run.output);
            const word = @tagName(state);
            if (counts) |c| {
                return .{ .state = state, .counts = c, .report = try std.fmt.allocPrint(arena, "{s} (exit {d}): {d} passed, {d} failed, {d} skipped", .{ word, code, c.passed, c.failed, c.skipped }) };
            }
            return .{ .state = state, .report = try std.fmt.allocPrint(arena, "{s} (exit {d}): no results found", .{ word, code }) };
        },
    }
}

fn machine_report(machine: Machine) []const u8 {
    return switch (machine) {
        .none => unreachable,
        .disk_full => "machine problem: disk full",
        .out_of_memory => "machine problem: out of memory",
        .too_many_processes => "machine problem: too many processes",
        .too_many_files => "machine problem: too many open files",
    };
}

/// A start that failed for want of a machine resource.
fn machine_of_end(end: End) Machine {
    const failure = switch (end) {
        .failed_start => |f| f,
        else => return .none,
    };
    if (failure.reason != .system_resources or failure.code == 0) return .none;
    if (builtin.os.tag == .windows) {
        return switch (failure.code) {
            8, 14 => .out_of_memory, // ERROR_NOT_ENOUGH_MEMORY, ERROR_OUTOFMEMORY
            4 => .too_many_files, // ERROR_TOO_MANY_OPEN_FILES
            112 => .disk_full, // ERROR_DISK_FULL
            else => .none,
        };
    }
    const E = std.c.E;
    const code = failure.code;
    if (code == @backingInt(E.NOMEM)) return .out_of_memory;
    if (code == @backingInt(E.AGAIN)) return .too_many_processes;
    if (code == @backingInt(E.MFILE) or code == @backingInt(E.NFILE)) return .too_many_files;
    if (code == @backingInt(E.NOSPC)) return .disk_full;
    return .none;
}

/// The texts the C library prints for a full disk or an exhausted resource.
const MACHINE_SIGNS = [_]struct { text: []const u8, machine: Machine }{
    .{ .text = "No space left on device", .machine = .disk_full },
    .{ .text = "Disk quota exceeded", .machine = .disk_full },
    .{ .text = "There is not enough space on the disk", .machine = .disk_full },
    .{ .text = "Cannot allocate memory", .machine = .out_of_memory },
    .{ .text = "Too many open files", .machine = .too_many_files },
    .{ .text = "fork: Resource temporarily unavailable", .machine = .too_many_processes },
};

/// The most output bytes searched for a machine sign: the end holds the error.
const SIGN_TAIL_MAX: usize = 64 * 1024;

fn machine_of_output(output: []const u8) ?Machine {
    const tail = output[output.len -| SIGN_TAIL_MAX..];
    for (MACHINE_SIGNS) |sign| {
        if (std.mem.find(u8, tail, sign.text) != null) return sign.machine;
    }
    return null;
}

/// The common signals by number; numbers past 15 differ between systems.
fn signal_name(signal: u32) ?[]const u8 {
    return switch (signal) {
        1 => "HUP",
        2 => "INT",
        3 => "QUIT",
        4 => "ILL",
        5 => "TRAP",
        6 => "ABRT",
        8 => "FPE",
        9 => "KILL",
        11 => "SEGV",
        13 => "PIPE",
        14 => "ALRM",
        15 => "TERM",
        else => if (builtin.os.tag == .linux and signal == 7) "BUS" else if (builtin.os.tag != .linux and signal == 10) "BUS" else null,
    };
}

fn crash_name(code: u32) []const u8 {
    return switch (code) {
        0xC0000005 => "access violation",
        0xC00000FD => "stack overflow",
        0xC0000094 => "integer divide by zero",
        0xC000001D => "illegal instruction",
        0xC0000409 => "stack buffer overrun",
        0xC0000017 => "no memory",
        0x40010004 => "killed",
        else => "unknown exception",
    };
}

/// The most lines `parse_words` reads.
const PARSE_LINES_MAX: u32 = 200_000;

fn parse_words(_: ?*anyopaque, output: []const u8) ?Counts {
    var last: ?Counts = null;
    var lines = std.mem.splitScalar(u8, output, '\n');
    var count: u32 = 0;
    while (lines.next()) |line| : (count += 1) {
        if (count >= PARSE_LINES_MAX) break;
        if (line_counts(line)) |c| last = c;
    }
    return last;
}

/// The counts of one line: a number followed by `passed`/`pass`, `failed`/`fail` or
/// `skipped`/`skip`, possibly with `tests` between; `N/M` counts N.
fn line_counts(line: []const u8) ?Counts {
    var counts: Counts = .{};
    var found = false;
    var words = std.mem.tokenizeAny(u8, line, " \t,;:()[].");
    var number: ?u32 = null;
    var steps: u32 = 0;
    while (words.next()) |word| : (steps += 1) {
        if (steps > 256) break;
        if (number_of(word)) |n| {
            number = n;
            continue;
        }
        const n = number orelse continue;
        if (std.mem.eql(u8, word, "tests") or std.mem.eql(u8, word, "test")) continue;
        number = null;
        if (std.mem.eql(u8, word, "passed") or std.mem.eql(u8, word, "pass")) {
            counts.passed +|= n;
        } else if (std.mem.eql(u8, word, "failed") or std.mem.eql(u8, word, "fail")) {
            counts.failed +|= n;
        } else if (std.mem.eql(u8, word, "skipped") or std.mem.eql(u8, word, "skip")) {
            counts.skipped +|= n;
        } else continue;
        found = true;
    }
    return if (found) counts else null;
}

/// `12` or `12/16` (the first number).
fn number_of(word: []const u8) ?u32 {
    const end = std.mem.findScalar(u8, word, '/') orelse word.len;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, word[0..end], 10) catch null;
}

const testing = std.testing;

fn expect_outcome(state: State, report: []const u8, counts: ?Counts, run: Run) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const outcome = try of(arena_state.allocator(), run, Parser.words);
    try testing.expectEqual(state, outcome.state);
    try testing.expectEqualStrings(report, outcome.report);
    try testing.expectEqual(counts, outcome.counts);
}

test "harness outcome: only passed and failed carry counts" {
    try expect_outcome(.passed, "passed (exit 0): 16 passed, 0 failed, 0 skipped", .{ .passed = 16 }, .{ .end = .{ .exited = 0 }, .output = "Build Summary: 4/4 steps succeeded; 16/16 tests passed\n" });
    try expect_outcome(.failed, "failed (exit 1): 3 passed, 1 failed, 2 skipped", .{ .passed = 3, .failed = 1, .skipped = 2 }, .{ .end = .{ .exited = 1 }, .output = "x\n3 passed; 2 skipped; 1 failed.\n" });
    try expect_outcome(.passed, "passed (exit 0): no results found", null, .{ .end = .{ .exited = 0 }, .output = "ok\n" });
    try expect_outcome(.failed, "failed (exit 2): no results found", null, .{ .end = .{ .exited = 2 }, .output = "error: x\n" });
    // A stop wins over output that looks like counts.
    try expect_outcome(.timed_out, "timed out: the limit of 5 s ran out", null, .{ .end = .{ .signaled = 9 }, .stop = .timeout, .timeout_s = 5, .output = "1 passed\n" });
    try expect_outcome(.interrupted, "interrupted by the user", null, .{ .end = .{ .signaled = 15 }, .stop = .interrupt });
    try expect_outcome(.killed, "killed by ymir: job kill", null, .{ .end = .{ .signaled = 15 }, .stop = .kill, .stop_reason = "job kill" });
    try expect_outcome(.killed, "killed: signal SIGKILL (9)", null, .{ .end = .{ .signaled = 9 } });
    try expect_outcome(.killed, "killed: crash 0xC0000005 (access violation)", null, .{ .end = .{ .crashed = 0xC0000005 } });
    try expect_outcome(.not_started, "did not start: command not found (exit 127)", null, .{ .end = .{ .exited = 127 } });
    try expect_outcome(.not_started, "did not start: permission denied or not executable (exit 126)", null, .{ .end = .{ .exited = 126 } });
    try expect_outcome(.not_started, "did not start: the program was not found (OS error 2)", null, .{ .end = .{ .failed_start = .{ .reason = .not_found, .code = 2 } } });
    try expect_outcome(.machine_error, "machine problem: disk full", null, .{ .end = .{ .exited = 1 }, .output = "write: No space left on device\n" });
    try expect_outcome(.machine_error, "machine problem: disk full", null, .{ .end = .{ .exited = 0 }, .machine = .disk_full });
}
