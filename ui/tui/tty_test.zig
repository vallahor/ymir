//! Restore tests: the fixture program runs in a pseudo terminal and ends on each exit path.
//! After it ends, the termios of the terminal must be the old one, and the output must leave
//! every mode that it entered.

const std = @import("std");
const testing = std.testing;
const posix = std.posix;
const c = std.c;
const test_options = @import("test_options");

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

const ENTER = "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h" ++
    "\x1b[?1004h\x1b[22;0t\x1b[>1u\x1b[?u";
const LEAVE = "\x18\x1b[<u\x1b[23;0t\x1b[?1004l\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l" ++
    "\x1b[?2004l\x1b[0 q\x1b[?25h\x1b[?1049l";
/// The fixture output in raw mode: no CR before the LF.
const RUN = ENTER ++ "frame\n" ++ LEAVE;

const OUTPUT_BYTES_MAX = 64 << 10;
/// Polls of 5 ms: the fixture has 10 s to end.
const POLLS_MAX = 2000;

const Outcome = struct {
    term: std.process.Child.Term,
    output: []const u8,
    before: posix.termios,
    after: posix.termios,
};

fn open_flags(flags: c.O) c_int {
    return @bitCast(@as(u32, @bitCast(flags)));
}

fn run_fixture(mode: []const u8, output: *[OUTPUT_BYTES_MAX]u8) !Outcome {
    if (test_options.restore_fixture.len == 0) return error.SkipZigTest;
    const master = posix_openpt(open_flags(.{ .ACCMODE = .RDWR, .NOCTTY = true }));
    if (master < 0) return error.SkipZigTest;
    defer _ = c.close(master);
    try testing.expectEqual(0, grantpt(master));
    try testing.expectEqual(0, unlockpt(master));
    var path_buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}", .{ptsname(master) orelse return error.NoPseudoTerminal}, 0);
    // The test keeps the terminal open, so it can read the termios after the fixture ends.
    const slave = c.open(path, .{ .ACCMODE = .RDWR, .NOCTTY = true });
    try testing.expect(slave >= 0);
    defer _ = c.close(slave);
    const before = try posix.tcgetattr(slave);
    const status_flags = c.fcntl(master, c.F.GETFL);
    try testing.expect(status_flags >= 0);
    try testing.expect(c.fcntl(master, c.F.SETFL, status_flags | open_flags(.{ .NONBLOCK = true })) == 0);

    const child = try std.process.spawn(testing.io, .{
        .argv = &.{ test_options.restore_fixture, path, mode },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    // Read the output while the fixture runs: a full terminal buffer would stop its writes.
    var len: usize = 0;
    var status: c_int = 0;
    var ended = false;
    for (0..POLLS_MAX) |_| {
        len = read_available(master, output, len);
        if (c.waitpid(pid, &status, c.W.NOHANG) == pid) {
            ended = true;
            break;
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    if (!ended) {
        _ = c.kill(pid, .KILL);
        _ = c.waitpid(pid, &status, 0);
        return error.FixtureTimeout;
    }
    len = read_available(master, output, len);
    const raw_status: u32 = @bitCast(status);
    const term: std.process.Child.Term = if (c.W.IFEXITED(raw_status))
        .{ .exited = c.W.EXITSTATUS(raw_status) }
    else if (c.W.IFSIGNALED(raw_status))
        .{ .signal = c.W.TERMSIG(raw_status) }
    else
        .{ .unknown = raw_status };
    return .{ .term = term, .output = output[0..len], .before = before, .after = try posix.tcgetattr(slave) };
}

fn read_available(fd: posix.fd_t, output: *[OUTPUT_BYTES_MAX]u8, start: usize) usize {
    var len = start;
    while (len < output.len) {
        const count = c.read(fd, output[len..].ptr, output.len - len);
        if (count <= 0) break;
        len += @intCast(count);
    }
    return len;
}

fn expect_old_termios(outcome: Outcome) !void {
    // The terminal starts in canonical mode with echo: the fixture changed it, then restored it.
    try testing.expect(outcome.before.lflag.ICANON);
    try testing.expect(outcome.before.lflag.ECHO);
    try testing.expectEqual(outcome.before.iflag, outcome.after.iflag);
    try testing.expectEqual(outcome.before.oflag, outcome.after.oflag);
    try testing.expectEqual(outcome.before.cflag, outcome.after.cflag);
    try testing.expectEqual(outcome.before.lflag, outcome.after.lflag);
    try testing.expectEqualSlices(u8, &outcome.before.cc, &outcome.after.cc);
}

fn expect_signal(sig: posix.SIG, term: std.process.Child.Term) !void {
    try testing.expectEqual(std.process.Child.Term{ .signal = sig }, term);
}

test "restore after a normal exit" {
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const outcome = try run_fixture("exit", &output);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, outcome.term);
    try testing.expectEqualStrings(RUN, outcome.output);
    try expect_old_termios(outcome);
}

test "restore after an error return from main" {
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const outcome = try run_fixture("fail", &output);
    try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, outcome.term);
    try testing.expectStringStartsWith(outcome.output, RUN);
    // The error name shows after the restore, on the main screen.
    try testing.expect(std.mem.find(u8, outcome.output[RUN.len..], "FixtureFailed") != null);
    try expect_old_termios(outcome);
}

test "restore before the panic message" {
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const outcome = try run_fixture("panic", &output);
    try expect_signal(.ABRT, outcome.term);
    try testing.expectStringStartsWith(outcome.output, RUN);
    try testing.expect(std.mem.find(u8, outcome.output[RUN.len..], "fixture panic") != null);
    try expect_old_termios(outcome);
}

test "restore on SIGINT, then the signal ends the process" {
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const outcome = try run_fixture("interrupt", &output);
    try expect_signal(.INT, outcome.term);
    try testing.expectEqualStrings(RUN, outcome.output);
    try expect_old_termios(outcome);
}

test "restore on SIGTERM, then the signal ends the process" {
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const outcome = try run_fixture("terminate", &output);
    try expect_signal(.TERM, outcome.term);
    try testing.expectEqualStrings(RUN, outcome.output);
    try expect_old_termios(outcome);
}

test "restore on SIGHUP, then the signal ends the process" {
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const outcome = try run_fixture("hangup", &output);
    try expect_signal(.HUP, outcome.term);
    try testing.expectEqualStrings(RUN, outcome.output);
    try expect_old_termios(outcome);
}
