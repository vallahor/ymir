//! Restore tests: the fixture program runs in a pseudo terminal and ends on each exit path.
//! After it ends, the termios of the terminal must be the old one, and the output must leave
//! every mode that it entered.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const posix = std.posix;
const c = std.c;
const test_options = @import("test_options");
const renderer = @import("renderer.zig");
const Wake = @import("renderer.zig").Wake;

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

pub fn open_flags(flags: c.O) c_int {
    return @bitCast(@as(u32, @bitCast(flags)));
}

/// TIOCSWINSZ: the std constants of macOS do not have it.
const SET_WINDOW_SIZE: u32 = if (builtin.os.tag.isDarwin()) 0x80087467 else 0x5414;

/// A pseudo terminal: the test holds its master side; a program opens `path`.
pub const Pty = struct {
    master: posix.fd_t,
    /// The test's own descriptor of the terminal: the size goes there, and the termios stays
    /// readable after the program ends.
    slave: posix.fd_t,
    path_buffer: [256]u8 = undefined,
    path_len: usize = 0,

    /// A pseudo terminal of `columns` × `rows`, its master side not blocking.
    pub fn open(pty: *Pty, columns: u16, rows: u16) !void {
        const master = posix_openpt(open_flags(.{ .ACCMODE = .RDWR, .NOCTTY = true }));
        // skip: cannot allocate a PTY (posix_openpt failed).
        if (master < 0) return error.SkipZigTest;
        errdefer _ = c.close(master);
        if (grantpt(master) != 0) return error.NoPseudoTerminal;
        if (unlockpt(master) != 0) return error.NoPseudoTerminal;
        const name = std.mem.span(ptsname(master) orelse return error.NoPseudoTerminal);
        if (name.len >= pty.path_buffer.len) return error.NoPseudoTerminal;
        const slave = c.open(ptsname(master).?, .{ .ACCMODE = .RDWR, .NOCTTY = true });
        if (slave < 0) return error.NoPseudoTerminal;
        errdefer _ = c.close(slave);
        const window: posix.winsize = .{ .row = rows, .col = columns, .xpixel = 0, .ypixel = 0 };
        if (c.ioctl(slave, @bitCast(SET_WINDOW_SIZE), &window) != 0) return error.NoPseudoTerminal;
        const status_flags = c.fcntl(master, c.F.GETFL);
        if (status_flags < 0) return error.NoPseudoTerminal;
        if (c.fcntl(master, c.F.SETFL, status_flags | open_flags(.{ .NONBLOCK = true })) != 0) return error.NoPseudoTerminal;
        pty.* = .{ .master = master, .slave = slave };
        @memcpy(pty.path_buffer[0..name.len], name);
        pty.path_buffer[name.len] = 0;
        pty.path_len = name.len;
    }

    pub fn path(pty: *const Pty) [:0]const u8 {
        return pty.path_buffer[0..pty.path_len :0];
    }

    /// Ends the master side: the terminal's other side reads its end.
    pub fn close_master(pty: *Pty) void {
        if (pty.master < 0) return;
        _ = c.close(pty.master);
        pty.master = -1;
    }

    pub fn close(pty: *Pty) void {
        pty.close_master();
        _ = c.close(pty.slave);
        pty.* = undefined;
    }

    /// Kills `pid`, closes the master so tty drain cannot stall exit, and reaps with a limit.
    pub fn kill_and_reap(pty: *Pty, pid: posix.pid_t) void {
        _ = c.kill(-pid, .KILL);
        _ = c.kill(pid, .KILL);
        pty.close_master();
        reap_bounded(pid);
    }
};

fn reap_bounded(pid: posix.pid_t) void {
    var status: c_int = 0;
    for (0..POLLS_MAX) |_| {
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) return;
        if (rc < 0 and posix.errno(rc) != .INTR) return;
        testing.io.sleep(.fromMilliseconds(5), .awake) catch return;
    }
}

fn run_fixture(mode: []const u8, output: *[OUTPUT_BYTES_MAX]u8) !Outcome {
    // skip: missing test_options.restore_fixture build artifact.
    if (test_options.restore_fixture.len == 0) return error.SkipZigTest;
    var master = posix_openpt(open_flags(.{ .ACCMODE = .RDWR, .NOCTTY = true }));
    // skip: cannot allocate a PTY (posix_openpt failed).
    if (master < 0) return error.SkipZigTest;
    defer if (master >= 0) {
        _ = c.close(master);
    };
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

    const safe_root = @import("ymir_client").fixture.safe_root;
    var iso = try safe_root.IsolatedRoot.create(testing.allocator, testing.io);
    defer iso.deinit(testing.allocator, testing.io);
    const child = try safe_root.spawn_isolated(testing.allocator, testing.io, iso.env(), .{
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
        _ = c.close(master);
        master = -1;
        reap_bounded(pid);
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

test "tui wait: the renderer wakes for a handle and for input, and the end of the terminal ends its wait" {
    const gpa = testing.allocator;
    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var r: renderer.Renderer = undefined;
    try r.init(gpa, testing.io, 1, 1, .{});
    defer r.deinit();
    try r.open_terminal(.{ .path = pty.path() });
    try testing.expectEqual(80, r.front.cols);
    try testing.expectEqual(24, r.front.rows);

    var pipe: [2]posix.fd_t = undefined;
    try testing.expectEqual(0, c.pipe(&pipe));
    defer for (pipe) |end| {
        _ = c.close(end);
    };
    const handles = [_]u32{@intCast(pipe[0])};
    const wait_ms = 5000;
    try testing.expectEqual(Wake.timeout, try r.wait(0, &handles));
    try testing.expectError(error.TooManyHandles, r.wait(0, &(@as([9]u32, @splat(handles[0])))));

    try testing.expectEqual(1, c.write(pipe[1], "x", 1));
    try testing.expectEqual(Wake{ .handle = 0 }, try r.wait(wait_ms, &handles));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(1, c.read(pipe[0], &byte, 1));

    try testing.expectEqual(1, c.write(pty.master, "a", 1));
    try testing.expectEqual(Wake.input, try r.wait(wait_ms, &handles));
    try testing.expect(r.event_list.events.items.len > 0);
    r.event_list.clear();
    try testing.expect(!r.input_ended);

    // A resize may already be queued when the master closes. End the input without returning
    // a resize event that would make the caller draw another frame to the closed terminal.
    try testing.expectEqual(0, c.raise(.WINCH));
    pty.close_master();
    try testing.expectEqual(Wake.timeout, try r.wait(wait_ms, &handles));
    try testing.expect(r.input_ended);
    try testing.expectEqual(Wake.timeout, try r.wait(null, &handles));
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

test "stop: SIGTSTP restores, SIGCONT enters again; a dropped stop enters again at once" {
    // skip: missing test_options.restore_fixture build artifact.
    if (test_options.restore_fixture.len == 0) return error.SkipZigTest;
    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    const before = try posix.tcgetattr(pty.slave);
    const safe_root = @import("ymir_client").fixture.safe_root;
    var iso = try safe_root.IsolatedRoot.create(testing.allocator, testing.io);
    defer iso.deinit(testing.allocator, testing.io);
    const child = try safe_root.spawn_isolated(testing.allocator, testing.io, iso.env(), .{
        .argv = &.{ test_options.restore_fixture, pty.path(), "stop" },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    const pid = child.id.?;
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    var len: usize = 0;
    var status: c_int = 0;
    var stopped = false;
    for (0..POLLS_MAX) |_| {
        len = read_available(pty.master, &output, len);
        if (c.waitpid(pid, &status, c.W.NOHANG | c.W.UNTRACED) == pid) {
            stopped = c.W.IFSTOPPED(@bitCast(status));
            break;
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    } else {
        pty.kill_and_reap(pid);
        return error.FixtureTimeout;
    }
    // In an orphaned process group the system drops SIGTSTP: the fixture enters again at once
    // and goes on, with the same output.
    var ended = !stopped;
    if (stopped) {
        len = read_available(pty.master, &output, len);
        try testing.expectEqualStrings(RUN, output[0..len]);
        const during = try posix.tcgetattr(pty.slave);
        try testing.expectEqual(before.lflag, during.lflag);
        try testing.expectEqual(before.oflag, during.oflag);
        try testing.expectEqual(0, c.kill(pid, .CONT));
    }
    for (0..POLLS_MAX) |_| {
        if (ended) break;
        len = read_available(pty.master, &output, len);
        if (c.waitpid(pid, &status, c.W.NOHANG) == pid) {
            ended = true;
            break;
        }
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    if (!ended) {
        pty.kill_and_reap(pid);
        return error.FixtureTimeout;
    }
    len = read_available(pty.master, &output, len);
    try testing.expect(c.W.IFEXITED(@bitCast(status)));
    try testing.expectEqual(0, c.W.EXITSTATUS(@bitCast(status)));
    try testing.expectEqualStrings(RUN ++ ENTER ++ "back\n" ++ LEAVE, output[0..len]);
    const after = try posix.tcgetattr(pty.slave);
    try testing.expectEqual(before.lflag, after.lflag);
}

test "tui clipboard: a copy goes to the terminal as OSC 52; a copy over the limit does not" {
    const gpa = testing.allocator;
    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();
    var r: renderer.Renderer = undefined;
    try r.init(gpa, testing.io, 1, 1, .{});
    defer r.deinit();
    try r.open_terminal(.{ .path = pty.path() });
    // The restore drains the output first: with the master side open and unread it waits.
    defer pty.close_master();
    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    const entered = read_available(pty.master, &output, 0);
    try testing.expectEqualStrings(ENTER, output[0..entered]);
    r.clipboard_set("hello");
    var len = read_available(pty.master, &output, 0);
    try testing.expectEqualStrings("\x1b]52;c;aGVsbG8=\x1b\\", output[0..len]);
    const large = try gpa.alloc(u8, renderer.CLIPBOARD_BYTES_MAX + 1);
    defer gpa.free(large);
    @memset(large, 'a');
    r.clipboard_set(large);
    len = read_available(pty.master, &output, 0);
    try testing.expectEqual(0, len);
}

test "tui tty: EPIPE write returns TerminalLost, Windows Ctrl+Break restores cleanly" {
    const tty = @import("tty.zig");
    try testing.expect(tty.is_terminal_loss_errno(.PIPE));
    try testing.expect(tty.is_terminal_loss_errno(.IO));
    try testing.expect(tty.is_terminal_loss_errno(.NXIO));
    try testing.expect(!tty.is_terminal_loss_errno(.AGAIN));

    const Ctrl = tty.ConsoleCtrlEvent;
    try testing.expect(tty.handle_console_ctrl_event(@backingInt(Ctrl.ctrl_break)));
    try testing.expect(tty.handle_console_ctrl_event(@backingInt(Ctrl.ctrl_close)));
    try testing.expect(tty.handle_console_ctrl_event(@backingInt(Ctrl.ctrl_logoff)));
    try testing.expect(tty.handle_console_ctrl_event(@backingInt(Ctrl.ctrl_shutdown)));
    try testing.expect(!tty.handle_console_ctrl_event(@backingInt(Ctrl.ctrl_c)));
    try testing.expect(!tty.handle_console_ctrl_event(99));

    // Ignore SIGPIPE locally, close read end of a pipe, and verify write_all reports TerminalLost.
    var prev_pipe: posix.Sigaction = undefined;
    const ign: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &ign, &prev_pipe);
    defer posix.sigaction(.PIPE, &prev_pipe, null);

    var pipe_fds: [2]posix.fd_t = undefined;
    try testing.expectEqual(0, c.pipe(&pipe_fds));
    _ = c.close(pipe_fds[0]);
    defer _ = c.close(pipe_fds[1]);
    try testing.expectError(error.TerminalLost, tty.write_all(pipe_fds[1], "lost"));
}

test "tui osc 7501 and 7577: PTY emission respects transitions and NO_COLOR guard" {
    const gpa = testing.allocator;
    var pty: Pty = undefined;
    try pty.open(80, 24);
    defer pty.close();

    var r: renderer.Renderer = undefined;
    try r.init(gpa, testing.io, 1, 1, .{ .depth = .truecolor, .osc_status = true });
    defer r.deinit();
    r.set_resume_token("resume-tok-1");
    try r.open_terminal(.{ .path = pty.path() });
    defer pty.close_master();

    var output: [OUTPUT_BYTES_MAX]u8 = undefined;
    _ = read_available(pty.master, &output, 0);

    // Entering permission, repeating permission (deduped), transitioning to question, clearing.
    r.blocked_set(.permission);
    r.blocked_set(.permission);
    r.blocked_set(.question);
    r.blocked_set(null);
    r.emit_resume(.@"suspend");
    r.emit_resume(.@"resume");
    const len = read_available(pty.master, &output, 0);
    try testing.expectEqualStrings(
        "\x1b]7501;state=blocked:kind=permission\x1b\\" ++
            "\x1b]7501;state=blocked:kind=question\x1b\\" ++
            "\x1b]7501;state=clear\x1b\\" ++
            "\x1b]7577;resume-tok-1;suspend\x1b\\" ++
            "\x1b]7577;resume-tok-1;resume\x1b\\",
        output[0..len],
    );

    // NO_COLOR (depth == .none) suppresses OSC 7501 emission.
    r.options.depth = .none;
    r.blocked_set(.login);
    const suppressed = read_available(pty.master, &output, 0);
    try testing.expectEqual(@as(usize, 0), suppressed);
}

fn key_record(
    key_down: bool,
    repeat_count: u16,
    vk: u16,
    unicode_char: u16,
    ctrl_state: u32,
) @import("tty.zig").InputRecord {
    const tty = @import("tty.zig");
    return .{
        .event_type = @backingInt(tty.InputEventType.key),
        .event = .{ .key = .{
            .key_down = if (key_down) 1 else 0,
            .repeat_count = repeat_count,
            .virtual_key_code = vk,
            .virtual_scan_code = 0,
            .unicode_char = unicode_char,
            .control_key_state = ctrl_state,
        } },
    };
}

fn resize_record(columns: i16, rows: i16) @import("tty.zig").InputRecord {
    const tty = @import("tty.zig");
    return .{
        .event_type = @backingInt(tty.InputEventType.window_buffer_size),
        .event = .{ .window_buffer_size = .{ .size = .{ .x = columns, .y = rows } } },
    };
}

test "tui tty windows: console input and output raw VT mode flags" {
    const tty = @import("tty.zig");
    const In = tty.ConsoleInputMode;
    const Out = tty.ConsoleOutputMode;

    const cooked_in = In.PROCESSED_INPUT | In.LINE_INPUT | In.ECHO_INPUT |
        In.MOUSE_INPUT | In.INSERT_MODE | In.QUICK_EDIT_MODE;

    const raw_no_mouse = tty.make_windows_input_mode(cooked_in, false);
    try testing.expectEqual(@as(u32, 0), raw_no_mouse & In.PROCESSED_INPUT);
    try testing.expectEqual(@as(u32, 0), raw_no_mouse & In.LINE_INPUT);
    try testing.expectEqual(@as(u32, 0), raw_no_mouse & In.ECHO_INPUT);
    try testing.expectEqual(@as(u32, 0), raw_no_mouse & In.MOUSE_INPUT);
    try testing.expectEqual(@as(u32, 0), raw_no_mouse & In.INSERT_MODE);
    try testing.expect(raw_no_mouse & In.WINDOW_INPUT != 0);
    try testing.expect(raw_no_mouse & In.VIRTUAL_TERMINAL_INPUT != 0);
    // QuickEdit stays untouched when mouse reporting is disabled.
    try testing.expect(raw_no_mouse & In.QUICK_EDIT_MODE != 0);

    const raw_mouse = tty.make_windows_input_mode(cooked_in, true);
    try testing.expectEqual(@as(u32, 0), raw_mouse & In.QUICK_EDIT_MODE);
    try testing.expect(raw_mouse & In.EXTENDED_FLAGS != 0);
    try testing.expect(raw_mouse & In.WINDOW_INPUT != 0);
    try testing.expect(raw_mouse & In.VIRTUAL_TERMINAL_INPUT != 0);

    const raw_out = tty.make_windows_output_mode(Out.WRAP_AT_EOL_OUTPUT);
    try testing.expect(raw_out & Out.PROCESSED_OUTPUT != 0);
    try testing.expect(raw_out & Out.VIRTUAL_TERMINAL_PROCESSING != 0);
    try testing.expect(raw_out & Out.DISABLE_NEWLINE_AUTO_RETURN != 0);
    try testing.expect(raw_out & Out.WRAP_AT_EOL_OUTPUT != 0);
}

test "tui tty windows: viewport size from CONSOLE_SCREEN_BUFFER_INFO" {
    const tty = @import("tty.zig");

    // Standard viewport at origin inside a larger scrollback buffer.
    const standard: tty.ConsoleScreenBufferInfo = .{
        .size = .{ .x = 80, .y = 9001 },
        .cursor_position = .{ .x = 0, .y = 0 },
        .attributes = 7,
        .window = .{ .left = 0, .top = 0, .right = 79, .bottom = 23 },
        .maximum_window_size = .{ .x = 120, .y = 40 },
    };
    try testing.expectEqual(
        tty.CellSize{ .columns = 80, .rows = 24 },
        tty.cell_size_from_console_info(standard),
    );

    // Scrolled viewport uses window dimensions, not scrollback buffer height.
    const scrolled: tty.ConsoleScreenBufferInfo = .{
        .size = .{ .x = 120, .y = 3000 },
        .cursor_position = .{ .x = 5, .y = 110 },
        .attributes = 7,
        .window = .{ .left = 0, .top = 100, .right = 119, .bottom = 139 },
        .maximum_window_size = .{ .x = 160, .y = 50 },
    };
    try testing.expectEqual(
        tty.CellSize{ .columns = 120, .rows = 40 },
        tty.cell_size_from_console_info(scrolled),
    );

    // Degenerate window rect falls back to buffer size; negative buffer clamps to 0.
    const fallback: tty.ConsoleScreenBufferInfo = .{
        .size = .{ .x = 100, .y = 30 },
        .cursor_position = .{ .x = 0, .y = 0 },
        .attributes = 0,
        .window = .{ .left = 10, .top = 10, .right = 5, .bottom = 5 },
        .maximum_window_size = .{ .x = 100, .y = 30 },
    };
    try testing.expectEqual(
        tty.CellSize{ .columns = 100, .rows = 30 },
        tty.cell_size_from_console_info(fallback),
    );

    const negative: tty.ConsoleScreenBufferInfo = .{
        .size = .{ .x = -1, .y = -5 },
        .cursor_position = .{ .x = 0, .y = 0 },
        .attributes = 0,
        .window = .{ .left = 2, .top = 2, .right = 0, .bottom = 0 },
        .maximum_window_size = .{ .x = 0, .y = 0 },
    };
    try testing.expectEqual(
        tty.CellSize{ .columns = 0, .rows = 0 },
        tty.cell_size_from_console_info(negative),
    );
}

test "tui tty windows: ctrl event classification and terminal loss error codes" {
    const tty = @import("tty.zig");
    const Ctrl = tty.ConsoleCtrlEvent;

    try testing.expectEqual(
        tty.ConsoleCtrlAction.ctrl_c,
        tty.classify_console_ctrl_event(@backingInt(Ctrl.ctrl_c), false),
    );
    try testing.expectEqual(
        tty.ConsoleCtrlAction.ignore,
        tty.classify_console_ctrl_event(@backingInt(Ctrl.ctrl_c), true),
    );
    try testing.expectEqual(
        tty.ConsoleCtrlAction.terminate,
        tty.classify_console_ctrl_event(@backingInt(Ctrl.ctrl_break), true),
    );
    try testing.expectEqual(
        tty.ConsoleCtrlAction.terminate,
        tty.classify_console_ctrl_event(@backingInt(Ctrl.ctrl_close), false),
    );
    try testing.expectEqual(
        tty.ConsoleCtrlAction.terminate,
        tty.classify_console_ctrl_event(@backingInt(Ctrl.ctrl_logoff), false),
    );
    try testing.expectEqual(
        tty.ConsoleCtrlAction.terminate,
        tty.classify_console_ctrl_event(@backingInt(Ctrl.ctrl_shutdown), false),
    );
    try testing.expectEqual(
        tty.ConsoleCtrlAction.ignore,
        tty.classify_console_ctrl_event(99, false),
    );

    const Err = tty.WindowsErrorCode;
    try testing.expect(tty.is_windows_terminal_loss_error(@backingInt(Err.invalid_handle)));
    try testing.expect(tty.is_windows_terminal_loss_error(@backingInt(Err.gen_failure)));
    try testing.expect(tty.is_windows_terminal_loss_error(@backingInt(Err.broken_pipe)));
    try testing.expect(tty.is_windows_terminal_loss_error(@backingInt(Err.no_data)));
    try testing.expect(tty.is_windows_terminal_loss_error(@backingInt(Err.pipe_not_connected)));
    try testing.expect(!tty.is_windows_terminal_loss_error(0));
    try testing.expect(!tty.is_windows_terminal_loss_error(5));
    try testing.expect(!tty.is_windows_terminal_loss_error(87));
}

test "tui tty windows: ConsoleInputDecoder decodes VT keys, UTF-16 surrogates, Ctrl+C and resize" {
    const tty = @import("tty.zig");
    const input = @import("input.zig");
    const event = @import("event.zig");

    var dec: tty.ConsoleInputDecoder = .{};
    // Key-up and lone modifiers produce nothing.
    dec.feed_record(key_record(false, 1, 'A', 'a', 0));
    dec.feed_record(key_record(true, 1, 0x10, 0, tty.ControlKeyState.SHIFT_PRESSED));
    dec.feed_record(.{
        .event_type = @backingInt(tty.InputEventType.focus),
        .event = .{ .focus = .{ .set_focus = 1 } },
    });
    dec.feed_record(.{
        .event_type = @backingInt(tty.InputEventType.mouse),
        .event = .{ .padding = @splat(0) },
    });
    try testing.expectEqual(@as(usize, 0), dec.available());
    try testing.expect(!dec.take_resize());

    // VT sequence for Up arrow (\x1b[A), Ctrl+C (\x03), Ctrl+Space (\x00), BMP + surrogate emoji.
    dec.feed_record(key_record(true, 1, 0, 0x1b, 0));
    dec.feed_record(key_record(true, 1, 0, '[', 0));
    dec.feed_record(key_record(true, 1, 0, 'A', 0));
    dec.feed_record(key_record(true, 1, 'C', 0x03, tty.ControlKeyState.LEFT_CTRL_PRESSED));
    dec.feed_record(key_record(true, 1, 0x20, 0, tty.ControlKeyState.LEFT_CTRL_PRESSED));
    dec.feed_record(key_record(true, 2, 'X', 'x', 0));
    // 'é' (U+00E9) and '🙂' (U+1F642 = 0xD83D 0xDE42).
    dec.feed_record(key_record(true, 1, 0, 0x00e9, 0));
    dec.feed_record(key_record(true, 1, 0, 0xd83d, 0));
    dec.feed_record(key_record(true, 1, 0, 0xde42, 0));
    // Resize event sets resize flag without injecting bytes.
    dec.feed_record(resize_record(120, 40));

    try testing.expect(dec.take_resize());
    try testing.expect(!dec.take_resize());

    var buf: [64]u8 = undefined;
    const n = dec.drain(&buf);
    try testing.expectEqualStrings("\x1b[A\x03\x00xxé🙂", buf[0..n]);
    try testing.expectEqual(@as(usize, 0), dec.available());

    // Verify the decoded VT stream parses cleanly through tui.input.Parser.
    var parser: input.Parser = .init();
    defer parser.deinit(testing.allocator);
    var events: event.EventList = .empty;
    defer events.deinit(testing.allocator);
    try parser.feed(testing.allocator, buf[0..n], 0, &events);
    try parser.flush(testing.allocator, 1000, &events);
    try testing.expectEqual(@as(usize, 7), events.events.items.len);
    try testing.expectEqual(event.KeyCode.up, events.events.items[0].data.key.code);
    try testing.expect(events.events.items[1].data.key.mods.ctrl);
    try testing.expectEqual(@as(u21, 'c'), events.events.items[1].data.key.codepoint);
    try testing.expect(events.events.items[2].data.key.mods.ctrl);
    try testing.expectEqual(@as(u21, ' '), events.events.items[2].data.key.codepoint);
    try testing.expectEqual(@as(u21, 'x'), events.events.items[3].data.key.codepoint);
    try testing.expectEqual(@as(u21, 'x'), events.events.items[4].data.key.codepoint);
    try testing.expectEqual(@as(u21, 0x00e9), events.events.items[5].data.key.codepoint);
    try testing.expectEqual(@as(u21, 0x1f642), events.events.items[6].data.key.codepoint);
}

test "tui tty windows: ConsoleInputDecoder unpaired surrogates and ring wraparound" {
    const tty = @import("tty.zig");
    var dec: tty.ConsoleInputDecoder = .{};

    // Unpaired high surrogate followed by ASCII, then unpaired low surrogate -> U+FFFD each.
    dec.feed_record(key_record(true, 1, 0, 0xd83d, 0));
    dec.feed_record(key_record(true, 1, 0, 'a', 0));
    dec.feed_record(key_record(true, 1, 0, 0xde42, 0));
    var out: [32]u8 = undefined;
    const len = dec.drain(&out);
    try testing.expectEqualStrings("\u{fffd}a\u{fffd}", out[0..len]);

    // Ring wraparound across BUF_CAP boundary preserves exact order.
    var chunk: [200]u8 = undefined;
    for (0..4) |round| {
        const ch: u16 = @intCast('a' + round);
        for (0..200) |_| dec.feed_record(key_record(true, 1, 0, ch, 0));
        try testing.expectEqual(@as(usize, 200), dec.available());
        const got = dec.drain(&chunk);
        try testing.expectEqual(@as(usize, 200), got);
        for (chunk) |byte| try testing.expectEqual(@as(u8, @intCast(ch)), byte);
    }
    try testing.expectEqual(@as(usize, 0), dec.available());
}
