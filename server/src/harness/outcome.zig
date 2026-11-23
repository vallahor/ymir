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
    /// For a run that did not run to its own end: the last NOT_RAN_LINES lines of its output.
    last_output: []const u8 = "",
};

pub const INTERRUPTED = "interrupted (cancelled by the user or a steer)";
pub const TIMED_OUT = "timed out (the check's time limit passed)";
pub const NOT_WATCHED = "machine problem: the process could not be started or watched";
/// The output lines a run that did not run to its own end shows under its report.
pub const NOT_RAN_LINES: u32 = 10;
/// The shell's exit for a command it did not find.
const EXIT_NOT_FOUND: u32 = 127;
/// The shell's exit for a command it found but could not run.
const EXIT_NOT_EXECUTABLE: u32 = 126;
/// The shell's exit for a program a signal ended: this plus the signal number.
const EXIT_SIGNAL_BASE: u32 = 128;
const SIGNAL_MAX: u32 = 64;

/// The outcome of a run. The order of the causes: a stop by ymir, a machine problem, a failed
/// start, a signal or crash, then for an exit that is not 0 its cause (a machine sign in the
/// output, the shell's "not started" codes, a signal's exit code), then the exit code.
pub fn of(arena: std.mem.Allocator, run: Run, parser: Parser) error{OutOfMemory}!Outcome {
    var result = try of_end(arena, run, parser);
    switch (result.state) {
        .passed, .failed => {},
        else => result.last_output = last_lines(run.output, NOT_RAN_LINES),
    }
    return result;
}

/// The outcome of a check that did not start because an earlier one of the same run stopped.
pub fn not_launched(earlier: State) Outcome {
    return .{ .state = .not_started, .report = switch (earlier) {
        .timed_out => "not started: an earlier check timed out",
        .interrupted => "not started: an earlier check was interrupted",
        else => "not started: an earlier check failed",
    } };
}

fn of_end(arena: std.mem.Allocator, run: Run, parser: Parser) error{OutOfMemory}!Outcome {
    switch (run.stop) {
        .interrupt => return .{ .state = .interrupted, .report = INTERRUPTED },
        .timeout => return .{ .state = .timed_out, .report = TIMED_OUT },
        .kill => return .{ .state = .killed, .report = try arena.print(
            "killed by ymir: {s}",
            .{if (run.stop_reason.len > 0) run.stop_reason else "stopped"},
        ) },
        .none => {},
    }
    const machine = if (run.machine != .none) run.machine else machine_of_end(run.end);
    if (machine != .none) return .{ .state = .machine_error, .report = machine_report(machine) };
    switch (run.end) {
        .failed_start => |failure| return switch (failure.reason) {
            .not_found => .{ .state = .not_started, .report = "not started: command not found" },
            .access_denied, .not_executable => .{
                .state = .not_started,
                .report = "not started: permission denied or not executable",
            },
            .bad_argument, .system_resources => .{ .state = .machine_error, .report = NOT_WATCHED },
        },
        .signaled => |signal| return .{ .state = .killed, .report = try killed_by(
            arena,
            signal,
            EXIT_SIGNAL_BASE + signal,
        ) },
        .crashed => |code| return .{ .state = .killed, .report = try arena.print(
            "killed: crash 0x{X:0>8} ({s})",
            .{ code, crash_name(code) },
        ) },
        .exited => |code| {
            if (code != 0) {
                if (try exit_cause(arena, code, run.output)) |cause| return cause;
            }
            const state: State = if (code == 0) .passed else .failed;
            const counts = parser.parse(run.output);
            const word = @tagName(state);
            if (counts) |c| {
                return .{ .state = state, .counts = c, .report = try arena.print(
                    "{s} (exit {d}): {d} passed, {d} failed, {d} skipped",
                    .{ word, code, c.passed, c.failed, c.skipped },
                ) };
            }
            return .{ .state = state, .report = try arena.print(
                "{s} (exit {d}): no results found",
                .{ word, code },
            ) };
        },
    }
}

/// What an exit that is not 0 says when the program did not run to its own end; null: a
/// normal failure.
pub fn exit_cause(
    arena: std.mem.Allocator,
    code: u32,
    output: []const u8,
) error{OutOfMemory}!?Outcome {
    assert(code != 0);
    const tail = output[output.len -| SIGN_TAIL_MAX..];
    if (machine_of_output(tail)) |sign|
        return .{ .state = .machine_error, .report = machine_report(sign) };
    if (code == EXIT_NOT_FOUND)
        return .{ .state = .not_started, .report = "not started: command not found (exit 127)" };
    if (code == EXIT_NOT_EXECUTABLE) {
        // bash's exec of a path that does not exist.
        if (std.ascii.findIgnoreCase(tail, "no such file") != null)
            return .{
                .state = .not_started,
                .report = "not started: command not found (exit 126)",
            };
        return .{
            .state = .not_started,
            .report = "not started: permission denied or not executable (exit 126)",
        };
    }
    if (code > EXIT_SIGNAL_BASE and code <= EXIT_SIGNAL_BASE + SIGNAL_MAX) {
        return .{ .state = .killed, .report = try killed_by(arena, code - EXIT_SIGNAL_BASE, code) };
    }
    return null;
}

fn killed_by(arena: std.mem.Allocator, signal: u32, exit: u32) error{OutOfMemory}![]const u8 {
    if (signal_name(signal)) |name|
        return arena.print("killed by signal SIG{s} (exit {d})", .{ name, exit });
    return arena.print("killed by signal signal {d} (exit {d})", .{ signal, exit });
}

/// The last `count` lines of `output`, its outer blank space trimmed.
fn last_lines(output: []const u8, count: u32) []const u8 {
    const text = std.mem.trim(u8, output, " \t\r\n");
    var start = text.len;
    var lines: u32 = 0;
    while (start > 0) : (start -= 1) {
        if (text[start - 1] != '\n') continue;
        lines += 1;
        if (lines == count) break;
    }
    return text[start..];
}

fn machine_report(machine: Machine) []const u8 {
    return switch (machine) {
        .none => unreachable,
        .disk_full => "machine problem: disk full (no space left on device)",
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

/// The texts programs print for a full disk or an exhausted resource, in the order they are
/// looked for; the case does not count.
const MACHINE_SIGNS = [_]struct { text: []const u8, machine: Machine }{
    .{ .text = "no space left on device", .machine = .disk_full },
    .{ .text = "disk full", .machine = .disk_full },
    .{ .text = "disk quota exceeded", .machine = .disk_full },
    .{ .text = "there is not enough space on the disk", .machine = .disk_full },
    .{ .text = "cannot allocate memory", .machine = .out_of_memory },
    .{ .text = "out of memory", .machine = .out_of_memory },
    .{ .text = "memoryerror", .machine = .out_of_memory },
    .{ .text = "too many open files", .machine = .too_many_files },
    .{ .text = "fork: resource temporarily unavailable", .machine = .too_many_processes },
};

/// The most output bytes searched for a machine sign: the end holds the error.
const SIGN_TAIL_MAX: usize = 64 * 1024;

fn machine_of_output(tail: []const u8) ?Machine {
    assert(tail.len <= SIGN_TAIL_MAX);
    for (MACHINE_SIGNS) |sign| {
        if (std.ascii.findIgnoreCase(tail, sign.text) != null) return sign.machine;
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
        else => null,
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
        const count_word = COUNT_WORDS.get(word);
        if (count_word == .tests) continue;
        number = null;
        switch (count_word orelse continue) {
            .tests => unreachable,
            .passed => counts.passed +|= n,
            .failed => counts.failed +|= n,
            .skipped => counts.skipped +|= n,
        }
        found = true;
    }
    return if (found) counts else null;
}

/// The words of a count line: a noun after the number, or the count it adds to.
const CountWord = enum { tests, passed, failed, skipped };
const COUNT_WORDS = std.StaticStringMap(CountWord).initComptime(.{
    .{ "tests", .tests },
    .{ "test", .tests },
    .{ "passed", .passed },
    .{ "pass", .passed },
    .{ "failed", .failed },
    .{ "fail", .failed },
    .{ "skipped", .skipped },
    .{ "skip", .skipped },
});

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
    try expect_outcome(
        .passed,
        "passed (exit 0): 16 passed, 0 failed, 0 skipped",
        .{ .passed = 16 },
        .{
            .end = .{ .exited = 0 },
            .output = "Build Summary: 4/4 steps succeeded; 16/16 tests passed\n",
        },
    );
    try expect_outcome(
        .failed,
        "failed (exit 1): 3 passed, 1 failed, 2 skipped",
        .{ .passed = 3, .failed = 1, .skipped = 2 },
        .{ .end = .{ .exited = 1 }, .output = "x\n3 passed; 2 skipped; 1 failed.\n" },
    );
    try expect_outcome(
        .passed,
        "passed (exit 0): no results found",
        null,
        .{ .end = .{ .exited = 0 }, .output = "ok\n" },
    );
    try expect_outcome(
        .failed,
        "failed (exit 2): no results found",
        null,
        .{ .end = .{ .exited = 2 }, .output = "error: x\n" },
    );
    // A stop wins over output that looks like counts.
    try expect_outcome(
        .timed_out,
        "timed out (the check's time limit passed)",
        null,
        .{ .end = .{ .signaled = 9 }, .stop = .timeout, .timeout_s = 5, .output = "1 passed\n" },
    );
    try expect_outcome(
        .interrupted,
        "interrupted (cancelled by the user or a steer)",
        null,
        .{ .end = .{ .signaled = 15 }, .stop = .interrupt },
    );
    try expect_outcome(
        .killed,
        "killed by ymir: job kill",
        null,
        .{ .end = .{ .signaled = 15 }, .stop = .kill, .stop_reason = "job kill" },
    );
    try expect_outcome(
        .killed,
        "killed by signal SIGKILL (exit 137)",
        null,
        .{ .end = .{ .signaled = 9 } },
    );
    try expect_outcome(
        .killed,
        "killed by signal SIGKILL (exit 137)",
        null,
        .{ .end = .{ .exited = 137 } },
    );
    try expect_outcome(
        .killed,
        "killed by signal signal 7 (exit 135)",
        null,
        .{ .end = .{ .exited = 135 } },
    );
    try expect_outcome(
        .killed,
        "killed: crash 0xC0000005 (access violation)",
        null,
        .{ .end = .{ .crashed = 0xC0000005 } },
    );
    try expect_outcome(
        .not_started,
        "not started: command not found (exit 127)",
        null,
        .{ .end = .{ .exited = 127 } },
    );
    try expect_outcome(
        .not_started,
        "not started: command not found (exit 126)",
        null,
        .{ .end = .{ .exited = 126 }, .output = "bash: ./gone: No such file or directory\n" },
    );
    try expect_outcome(
        .not_started,
        "not started: permission denied or not executable (exit 126)",
        null,
        .{ .end = .{ .exited = 126 } },
    );
    try expect_outcome(
        .not_started,
        "not started: command not found",
        null,
        .{ .end = .{ .failed_start = .{ .reason = .not_found, .code = 2 } } },
    );
    try expect_outcome(
        .not_started,
        "not started: permission denied or not executable",
        null,
        .{ .end = .{ .failed_start = .{ .reason = .access_denied, .code = 13 } } },
    );
    try expect_outcome(
        .machine_error,
        "machine problem: the process could not be started or watched",
        null,
        .{ .end = .{ .failed_start = .{ .reason = .bad_argument, .code = 0 } } },
    );
    try expect_outcome(
        .machine_error,
        "machine problem: disk full (no space left on device)",
        null,
        .{ .end = .{ .exited = 1 }, .output = "write: No space left on device\n" },
    );
    try expect_outcome(
        .machine_error,
        "machine problem: disk full (no space left on device)",
        null,
        .{ .end = .{ .exited = 0 }, .machine = .disk_full },
    );
    try expect_outcome(
        .machine_error,
        "machine problem: out of memory",
        null,
        .{ .end = .{ .exited = 1 }, .output = "Traceback\nMemoryError\n" },
    );
    try expect_outcome(
        .machine_error,
        "machine problem: out of memory",
        null,
        .{ .end = .{ .exited = 0 }, .machine = .out_of_memory },
    );
}

test "harness outcome: a check after a stopped one is not launched" {
    try testing.expectEqualStrings(
        "not started: an earlier check timed out",
        not_launched(.timed_out).report,
    );
    try testing.expectEqualStrings(
        "not started: an earlier check was interrupted",
        not_launched(.interrupted).report,
    );
    try testing.expectEqualStrings(
        "not started: an earlier check failed",
        not_launched(.machine_error).report,
    );
    try testing.expectEqual(State.not_started, not_launched(.timed_out).state);
}

test "harness outcome: a run that did not end on its own keeps its last 10 output lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var output: std.ArrayList(u8) = .empty;
    for (1..16) |n| try output.print(arena, "line {d}\n", .{n});
    const timed = try of(
        arena,
        .{ .end = .{ .signaled = 9 }, .stop = .timeout, .output = output.items },
        Parser.words,
    );
    try testing.expectEqual(
        NOT_RAN_LINES,
        @as(u32, @intCast(std.mem.countScalar(u8, timed.last_output, '\n') + 1)),
    );
    try testing.expect(std.mem.startsWith(u8, timed.last_output, "line 6\n"));
    try testing.expect(std.mem.endsWith(u8, timed.last_output, "line 15"));
    const passed = try of(
        arena,
        .{ .end = .{ .exited = 0 }, .output = output.items },
        Parser.words,
    );
    try testing.expectEqualStrings("", passed.last_output);
}
