//! The terminal device of the TUI: raw mode, the alternate screen, the size, the resize wake and
//! the restore of the terminal on every exit path: `close`, an error return, a panic and a
//! signal. One terminal per process: the restore state is global, so a signal handler and the
//! panic hook can reach it without allocation or locks.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const c = std.c;

extern "c" fn getpgrp() c.pid_t;
extern "c" fn tcgetpgrp(fd: c_int) c.pid_t;

/// The output buffer; a frame larger than this goes out in more than one write.
pub const OUTPUT_BYTES_MAX = 64 << 10;
/// The enter and the leave sequences fit in this.
const MODES_BYTES_MAX = 160;
/// CAN ends a sequence that a write cut in half, so the leave sequences parse.
const CANCEL = "\x18";
/// Partial writes per flush before the flush gives up.
const WRITES_MAX = 1024;
/// The handles a wait watches besides the terminal: one bit each in `Ready.handles`.
pub const HANDLES_MAX = 8;

pub const Options = struct {
    /// The device. `/dev/tty`, not stdin and stdout, so the TUI works when stdout is a pipe.
    path: [:0]const u8 = "/dev/tty",
    alternate_screen: bool = true,
    mouse: bool = true,
    focus: bool = true,
    /// Push the kitty keyboard mode (disambiguate) and query it.
    kitty_keyboard: bool = true,
};

pub const Error = error{
    AlreadyOpen,
    NotATerminal,
    TerminalLost,
    SetupFailed,
    ReadFailed,
    WriteFailed,
    WaitFailed,
    TooManyHandles,
};

pub const CellSize = struct { columns: u16, rows: u16 };

/// What woke `wait`.
pub const Ready = struct {
    input: bool = false,
    /// The terminal closed or reported hang-up/error without SIGHUP.
    hangup: bool = false,
    resize: bool = false,
    /// Bit i: handle i of the wait can be read.
    handles: u8 = 0,
};

/// Windows console control events delivered to `SetConsoleCtrlHandler`.
pub const ConsoleCtrlEvent = enum(u32) {
    ctrl_c = 0,
    ctrl_break = 1,
    ctrl_close = 2,
    ctrl_logoff = 5,
    ctrl_shutdown = 6,
};

/// True when a Windows console control event should restore the terminal and end the TUI loop.
pub fn handle_console_ctrl_event(ctrl_type: u32) bool {
    const kind = std.enums.fromInt(ConsoleCtrlEvent, ctrl_type) orelse return false;
    return switch (kind) {
        .ctrl_break, .ctrl_close, .ctrl_logoff, .ctrl_shutdown => true,
        .ctrl_c => false,
    };
}

/// True when a POSIX errno indicates the controlling terminal or output pipe was lost.
pub fn is_terminal_loss_errno(err: posix.E) bool {
    return switch (err) {
        .PIPE, .IO, .NXIO => true,
        else => false,
    };
}
comptime {
    assert(HANDLES_MAX <= @bitSizeOf(@FieldType(Ready, "handles")));
}

/// The state the restore needs. Written before the signal handlers go in and read by them.
const Saved = struct {
    fd: posix.fd_t = -1,
    wake_write: posix.fd_t = -1,
    original: posix.termios = undefined,
    raw: posix.termios = undefined,
    enter: [MODES_BYTES_MAX]u8 = undefined,
    enter_len: u8 = 0,
    leave: [MODES_BYTES_MAX]u8 = undefined,
    leave_len: u8 = 0,
};

var saved: Saved = .{};
/// True while the terminal is in raw mode on the alternate screen. The swap makes the restore
/// run once, also when a signal comes while `close` runs.
var entered: std.atomic.Value(bool) = .init(false);
var resized: std.atomic.Value(bool) = .init(false);
/// The continue handler ran since the last `stop_process`.
var continued: std.atomic.Value(bool) = .init(false);
/// Set when a console control event (such as Windows Ctrl+Break) requests clean shutdown.
var terminal_lost: std.atomic.Value(bool) = .init(false);

/// The signals that end the process: restore, then the action from before (the default one
/// ends the process with the same signal, so the exit status stays true).
const END_SIGNALS = [_]posix.SIG{ .INT, .TERM, .HUP, .QUIT, .SEGV, .BUS, .FPE, .ILL, .TRAP, .ABRT };
/// Every signal with a handler: the end signals, then stop, continue and resize.
const SIGNALS = END_SIGNALS ++ [_]posix.SIG{ .TSTP, .CONT, .WINCH };
var previous_actions: [SIGNALS.len]posix.Sigaction = undefined;
var handled: [SIGNALS.len]bool = @splat(false);
var previous_pipe_action: posix.Sigaction = undefined;
var pipe_ignored: bool = false;

pub fn is_terminal_lost() bool {
    return terminal_lost.load(.acquire);
}

pub fn mark_terminal_lost() void {
    terminal_lost.store(true, .release);
}
pub const Tty = struct {
    fd: posix.fd_t,
    wake_read: posix.fd_t,
    out: [OUTPUT_BYTES_MAX]u8 = undefined,
    out_len: u32 = 0,

    /// Open the device, set raw mode and enter the alternate screen. One terminal per process.
    pub fn open(t: *Tty, options: Options) Error!void {
        if (saved.fd != -1) return error.AlreadyOpen;
        const fd = c.open(options.path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
        if (fd < 0) return error.NotATerminal;
        errdefer _ = c.close(fd);
        const original = posix.tcgetattr(fd) catch return error.NotATerminal;

        var wake: [2]posix.fd_t = undefined;
        if (c.pipe(&wake) != 0) return error.SetupFailed;
        errdefer for (wake) |end| {
            _ = c.close(end);
        };
        for (wake) |end| try set_descriptor_flags(end);

        saved = .{ .fd = fd, .wake_write = wake[1], .original = original, .raw = make_raw(original) };
        modes(&saved.enter, &saved.enter_len, options, .enter);
        modes(&saved.leave, &saved.leave_len, options, .leave);
        errdefer saved = .{};
        terminal_lost.store(false, .release);
        t.* = .{ .fd = fd, .wake_read = wake[0] };
        install_handlers();
        errdefer uninstall_handlers();
        if (!enter()) return error.SetupFailed;
    }

    /// Restore the terminal and close the device. Safe after a failed restore.
    pub fn close(t: *Tty) void {
        assert(saved.fd == t.fd);
        restore();
        uninstall_handlers();
        _ = c.close(t.wake_read);
        _ = c.close(saved.wake_write);
        _ = c.close(t.fd);
        saved = .{};
        t.* = undefined;
    }

    /// The size in cells.
    pub fn size(t: *const Tty) Error!CellSize {
        var window: posix.winsize = .{ .row = 0, .col = 0, .xpixel = 0, .ypixel = 0 };
        const rc = c.ioctl(t.fd, @bitCast(@as(u32, c.T.IOCGWINSZ)), &window);
        if (rc != 0) {
            if (is_terminal_loss_errno(c.errno(rc))) return error.TerminalLost;
            return error.NotATerminal;
        }
        return .{ .columns = window.col, .rows = window.row };
    }

    /// Wait for input, a resize or one of `handles` (descriptors to read, at most
    /// HANDLES_MAX), at most `timeout_ms` (null: no limit).
    pub fn wait(t: *Tty, timeout_ms: ?u32, handles: []const posix.fd_t) Error!Ready {
        if (handles.len > HANDLES_MAX) return error.TooManyHandles;
        if (is_terminal_lost()) return .{ .hangup = true };
        var ready: Ready = .{};
        // A queued resize must not hide terminal EOF from the caller.
        const timeout: i32 = if (resized.load(.acquire)) 0 else if (timeout_ms) |ms|
            @intCast(@min(ms, std.math.maxInt(i32)))
        else
            -1;
        var fds: [HANDLES_MAX + 2]posix.fd_t = undefined;
        fds[0] = t.fd;
        fds[1] = t.wake_read;
        @memcpy(fds[2..][0..handles.len], handles);
        const waited = try wait_readable(fds[0 .. handles.len + 2], timeout);
        ready.hangup = waited.hangup or is_terminal_lost();
        ready.input = waited.readable & 1 != 0;
        if (waited.readable & 2 != 0) drain(t.wake_read);
        ready.handles = @truncate(waited.readable >> 2);
        ready.resize = resized.swap(false, .acq_rel);
        // A resize may also have interrupted the wait before it reported readable fds.
        if (ready.resize and !ready.input and !ready.hangup) {
            const probe_wait = try wait_readable(fds[0..1], 0);
            ready.input = probe_wait.readable != 0;
            ready.hangup = probe_wait.hangup;
        }
        return ready;
    }

    /// Read what the terminal sent: 0 when nothing waits, null when the terminal is gone (the
    /// end of the file, or EIO/EPIPE/ENXIO after the other side closed without SIGHUP). After
    /// null the descriptor stays readable, so a loop that goes on would spin: it must end.
    pub fn read(t: *Tty, buffer: []u8) Error!?usize {
        assert(buffer.len > 0);
        const count = c.read(t.fd, buffer.ptr, buffer.len);
        if (count == 0) return null;
        if (count < 0) {
            const err = c.errno(count);
            switch (err) {
                .AGAIN, .INTR => return 0,
                else => {
                    if (is_terminal_loss_errno(err)) return null;
                    return error.ReadFailed;
                },
            }
        }
        return @intCast(count);
    }

    /// Queue bytes for the next flush.
    pub fn write(t: *Tty, bytes: []const u8) Error!void {
        if (t.out_len + bytes.len > t.out.len) try t.flush();
        if (bytes.len > t.out.len) return write_all(t.fd, bytes);
        @memcpy(t.out[t.out_len..][0..bytes.len], bytes);
        t.out_len += @intCast(bytes.len);
    }

    /// Set mode 2027 (grapheme clusters) now and after a resume; reset it at the restore.
    pub fn grapheme_clusters_on(t: *Tty) Error!void {
        const on = "\x1b[?2027h";
        const off = "\x1b[?2027l";
        if (saved.enter_len + on.len > MODES_BYTES_MAX) return error.SetupFailed;
        if (saved.leave_len + off.len > MODES_BYTES_MAX) return error.SetupFailed;
        @memcpy(saved.enter[saved.enter_len..][0..on.len], on);
        saved.enter_len += on.len;
        // The bytes first, then the length: a signal sees the old or the new sequence.
        @memcpy(saved.leave[saved.leave_len..][0..off.len], off);
        saved.leave_len += off.len;
        try t.write(on);
    }

    /// Write the queued bytes in one write (more only after a partial write).
    pub fn flush(t: *Tty) Error!void {
        const len = t.out_len;
        t.out_len = 0;
        try write_all(t.fd, t.out[0..len]);
    }
};

/// The panic hook of a TUI binary: restore first, so the message shows on the main screen.
/// Use it as `pub const panic = std.debug.FullPanic(tui.tty.panic);` in the root file.
pub fn panic(message: []const u8, first_trace_address: ?usize) noreturn {
    restore();
    std.debug.defaultPanic(message, first_trace_address);
}

/// Ctrl+Z: restore the terminal and stop as SIGTSTP does (its handler restores). The process
/// goes on here after SIGCONT; the continue handler has entered the terminal again, unless the
/// process goes on as a background job.
pub fn stop_process() void {
    continued.store(false, .release);
    _ = c.raise(.TSTP);
    if (continued.load(.acquire)) return;
    // No stop came: the system drops SIGTSTP in an orphaned process group (a session that
    // `script` or `setsid` starts). Take the terminal again at once.
    if (handled[signal_index(.TSTP).?]) install(.TSTP);
    if (!is_foreground()) return;
    // The screen is new: the resize event makes the app draw all of it.
    if (enter()) wake_resize();
}

/// The keys of a cooked terminal that signal the whole foreground process group.
const INTERRUPT_SIGNALS = [_]posix.SIG{ .INT, .QUIT };

/// Ctrl+G: a child in this process group has the terminal that `restore` gave back. Its
/// Ctrl+C and Ctrl+\ reach this process too and must not end it. Call it after the spawn:
/// an ignored signal stays ignored across exec.
pub fn ignore_interrupts() void {
    const ignore: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.IGN },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    for (INTERRUPT_SIGNALS) |sig| {
        if (handled[signal_index(sig).?]) posix.sigaction(sig, &ignore, null);
    }
}

/// After the child: handle the interrupts again and enter raw mode; false when the termios
/// change failed.
pub fn take_back() bool {
    for (INTERRUPT_SIGNALS) |sig| {
        if (handled[signal_index(sig).?]) install(sig);
    }
    return enter();
}

/// True while the terminal is in raw mode on the alternate screen.
pub fn active() bool {
    return entered.load(.acquire);
}

/// Leave the alternate screen and set the old termios. Idempotent and safe in a signal
/// handler: no allocation and no locks.
pub fn restore() void {
    if (!entered.swap(false, .acq_rel)) return;
    // A background job restores too (an end signal, the exit): with SIGTTOU blocked, the
    // writes and tcsetattr go through and do not stop the process.
    var ttou = posix.sigemptyset();
    posix.sigaddset(&ttou, .TTOU);
    var mask_before: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &ttou, &mask_before);
    defer posix.sigprocmask(posix.SIG.SETMASK, &mask_before, null);
    _ = c.write(saved.fd, CANCEL, CANCEL.len);
    _ = c.write(saved.fd, &saved.leave, saved.leave_len);
    _ = c.tcsetattr(saved.fd, .FLUSH, &saved.original);
}

/// Set raw mode and enter the alternate screen; false when the termios change failed.
/// Safe in a signal handler.
fn enter() bool {
    if (entered.swap(true, .acq_rel)) return true;
    if (c.tcsetattr(saved.fd, .FLUSH, &saved.raw) != 0) {
        entered.store(false, .release);
        return false;
    }
    _ = c.write(saved.fd, &saved.enter, saved.enter_len);
    return true;
}

const Direction = enum { enter, leave };

/// The mode sequences. The kitty keyboard stack is per screen, so its push comes after the
/// alternate screen and its pop before the alternate screen ends.
fn modes(buffer: *[MODES_BYTES_MAX]u8, len: *u8, options: Options, direction: Direction) void {
    var w: std.Io.Writer = .fixed(buffer);
    const parts = [_]struct { on: bool, enter: []const u8, leave: []const u8 }{
        .{ .on = options.alternate_screen, .enter = "\x1b[?1049h", .leave = "\x1b[?1049l" },
        // The leave also sets the cursor shape back to the terminal's default (DECSCUSR 0).
        .{ .on = true, .enter = "\x1b[?25l", .leave = "\x1b[0 q\x1b[?25h" },
        .{ .on = true, .enter = "\x1b[?2004h", .leave = "\x1b[?2004l" },
        .{
            .on = options.mouse,
            .enter = "\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h",
            .leave = "\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l",
        },
        .{ .on = options.focus, .enter = "\x1b[?1004h", .leave = "\x1b[?1004l" },
        // The window title: push it, pop it at the end.
        .{ .on = true, .enter = "\x1b[22;0t", .leave = "\x1b[23;0t" },
        .{ .on = options.kitty_keyboard, .enter = "\x1b[>1u\x1b[?u", .leave = "\x1b[<u" },
    };
    switch (direction) {
        .enter => for (parts) |part| {
            if (part.on) w.writeAll(part.enter) catch unreachable;
        },
        .leave => for (0..parts.len) |index| {
            const part = parts[parts.len - 1 - index];
            if (part.on) w.writeAll(part.leave) catch unreachable;
        },
    }
    len.* = @intCast(w.end);
}

fn make_raw(original: posix.termios) posix.termios {
    var raw = original;
    raw.iflag.IGNBRK = false;
    raw.iflag.BRKINT = false;
    raw.iflag.PARMRK = false;
    raw.iflag.ISTRIP = false;
    raw.iflag.INLCR = false;
    raw.iflag.IGNCR = false;
    raw.iflag.ICRNL = false;
    raw.iflag.IXON = false;
    raw.oflag.OPOST = false;
    raw.lflag.ECHO = false;
    raw.lflag.ECHONL = false;
    raw.lflag.ICANON = false;
    raw.lflag.ISIG = false;
    raw.lflag.IEXTEN = false;
    raw.cflag.CSIZE = .CS8;
    raw.cflag.PARENB = false;
    raw.cc[@backingInt(posix.V.MIN)] = 1;
    raw.cc[@backingInt(posix.V.TIME)] = 0;
    return raw;
}

fn set_descriptor_flags(fd: posix.fd_t) Error!void {
    const status = c.fcntl(fd, c.F.GETFL);
    if (status < 0) return error.SetupFailed;
    const nonblock: c_int = @bitCast(@as(u32, @bitCast(c.O{ .NONBLOCK = true })));
    if (c.fcntl(fd, c.F.SETFL, status | nonblock) != 0) return error.SetupFailed;
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.SetupFailed;
}

/// Write every byte of `bytes` to `fd`; returns `error.TerminalLost` on EPIPE/EIO/ENXIO.
pub fn write_all(fd: posix.fd_t, bytes: []const u8) Error!void {
    var done: usize = 0;
    for (0..WRITES_MAX) |_| {
        if (done == bytes.len) return;
        const written = c.write(fd, bytes[done..].ptr, bytes.len - done);
        if (written < 0) {
            const err = c.errno(written);
            switch (err) {
                .INTR, .AGAIN => continue,
                else => {
                    if (is_terminal_loss_errno(err)) return error.TerminalLost;
                    return error.WriteFailed;
                },
            }
        }
        done += @intCast(written);
    }
    if (done < bytes.len) return error.WriteFailed;
}

fn drain(fd: posix.fd_t) void {
    var buffer: [64]u8 = undefined;
    for (0..16) |_| {
        if (c.read(fd, &buffer, buffer.len) <= 0) return;
    }
}

/// The descriptors one wait watches: the terminal, the wake pipe and the handles.
const WAIT_FDS_MAX = HANDLES_MAX + 2;
/// Bit i of the result: descriptor i.
const ReadableMask = u16;

comptime {
    assert(WAIT_FDS_MAX <= @bitSizeOf(ReadableMask));
}

const WaitResult = struct {
    readable: ReadableMask = 0,
    hangup: bool = false,
};

/// Wait until one of the descriptors can be read; bit i of `readable` is `fds[i]`. A hang-up
/// or error on the terminal descriptor (`fds[0]`) without pending input sets `hangup` so callers
/// exit cleanly without spinning. macOS uses `select`: its `poll` does not work on terminal
/// devices. An interrupt by a signal returns with nothing ready.
fn wait_readable(fds: []const posix.fd_t, timeout_ms: i32) Error!WaitResult {
    assert(fds.len > 0 and fds.len <= WAIT_FDS_MAX);
    var result: WaitResult = .{};
    if (builtin.os.tag.isDarwin()) {
        var set: FdSet = .{};
        var err_set: FdSet = .{};
        var fd_max: posix.fd_t = 0;
        for (fds) |fd| {
            if (fd < 0 or fd >= FdSet.FDS_MAX) return error.WaitFailed;
            set.add(fd);
            fd_max = @max(fd_max, fd);
        }
        err_set.add(fds[0]);
        var timeout: c.timeval = .{
            .sec = @divTrunc(timeout_ms, 1000),
            .usec = @rem(timeout_ms, 1000) * 1000,
        };
        const rc = select(
            fd_max + 1,
            &set,
            null,
            &err_set,
            if (timeout_ms < 0) null else &timeout,
        );
        if (rc < 0) {
            const err = c.errno(rc);
            if (err == .INTR) return .{};
            if (err == .BADF or is_terminal_loss_errno(err)) return error.TerminalLost;
            return error.WaitFailed;
        }
        for (fds, 0..) |fd, index| {
            if (set.has(fd)) result.readable |= @as(ReadableMask, 1) << @intCast(index);
        }
        if (err_set.has(fds[0]) and (result.readable & 1) == 0) result.hangup = true;
        return result;
    }
    var poll_fds: [WAIT_FDS_MAX]posix.pollfd = undefined;
    for (fds, 0..) |fd, index| {
        poll_fds[index] = .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
    }
    const rc = c.poll(&poll_fds, @intCast(fds.len), timeout_ms);
    if (rc < 0) {
        if (c.errno(rc) == .INTR) return .{};
        return error.WaitFailed;
    }
    const hup_mask = posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL;
    const ready_mask = posix.POLL.IN | hup_mask;
    if (poll_fds[0].revents & hup_mask != 0 and poll_fds[0].revents & posix.POLL.IN == 0) {
        result.hangup = true;
    }
    for (poll_fds[0..fds.len], 0..) |poll_fd, index| {
        if (index == 0 and result.hangup) continue;
        if (poll_fd.revents & ready_mask != 0) {
            result.readable |= @as(ReadableMask, 1) << @intCast(index);
        }
    }
    return result;
}

/// The Darwin `fd_set`: 1024 bits in 32-bit words.
const FdSet = extern struct {
    const FDS_MAX = 1024;
    words: [FDS_MAX / 32]i32 = @splat(0),

    fn add(set: *FdSet, fd: posix.fd_t) void {
        const index: usize = @intCast(fd);
        set.words[index / 32] |= @as(i32, 1) << @intCast(index % 32);
    }

    fn has(set: *const FdSet, fd: posix.fd_t) bool {
        const index: usize = @intCast(fd);
        return set.words[index / 32] & (@as(i32, 1) << @intCast(index % 32)) != 0;
    }
};

extern "c" fn select(nfds: c_int, read: ?*FdSet, write: ?*FdSet, errors: ?*FdSet, timeout: ?*c.timeval) c_int;

fn signal_index(sig: posix.SIG) ?usize {
    for (SIGNALS, 0..) |known, index| {
        if (known == sig) return index;
    }
    return null;
}

fn handler_for(sig: posix.SIG) posix.Sigaction.handler_fn {
    return switch (sig) {
        .TSTP => on_stop,
        .CONT => on_continue,
        .WINCH => on_resize,
        else => on_end,
    };
}

const windows_ctrl = if (builtin.os.tag == .windows) struct {
    const windows = std.os.windows;
    const HandlerRoutine = *const fn (ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn SetConsoleCtrlHandler(
        handler: ?HandlerRoutine,
        add: windows.BOOL,
    ) callconv(.winapi) windows.BOOL;

    fn on_ctrl(ctrl_type: windows.DWORD) callconv(.winapi) windows.BOOL {
        if (!handle_console_ctrl_event(ctrl_type)) return windows.FALSE;
        restore();
        mark_terminal_lost();
        return windows.TRUE;
    }

    fn install() void {
        _ = SetConsoleCtrlHandler(on_ctrl, windows.TRUE);
    }

    fn uninstall() void {
        _ = SetConsoleCtrlHandler(on_ctrl, windows.FALSE);
    }
} else struct {
    fn install() void {}
    fn uninstall() void {}
};

fn install_handlers() void {
    for (SIGNALS, 0..) |sig, index| {
        posix.sigaction(sig, null, &previous_actions[index]);
        // A signal the parent ignores (nohup) stays ignored.
        if (previous_actions[index].handler.handler == posix.SIG.IGN) continue;
        install(sig);
        handled[index] = true;
    }
    // Ignore SIGPIPE while the terminal is open so writes to a lost terminal/pipe return
    // EPIPE (`error.TerminalLost`) and restore cleanly instead of terminating abruptly.
    posix.sigaction(.PIPE, null, &previous_pipe_action);
    if (previous_pipe_action.handler.handler != posix.SIG.IGN) {
        const ignore: posix.Sigaction = .{
            .handler = .{ .handler = posix.SIG.IGN },
            .mask = posix.sigemptyset(),
            .flags = 0,
        };
        posix.sigaction(.PIPE, &ignore, null);
        pipe_ignored = true;
    }
    windows_ctrl.install();
}

fn install(sig: posix.SIG) void {
    const action: posix.Sigaction = .{
        .handler = .{ .handler = handler_for(sig) },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    posix.sigaction(sig, &action, null);
}

fn uninstall_handlers() void {
    windows_ctrl.uninstall();
    if (pipe_ignored) {
        posix.sigaction(.PIPE, &previous_pipe_action, null);
        pipe_ignored = false;
    }
    for (SIGNALS, 0..) |sig, index| {
        if (!handled[index]) continue;
        posix.sigaction(sig, &previous_actions[index], null);
        handled[index] = false;
    }
}
/// A signal handler must keep errno for the code it interrupts.
fn errno_save() c_int {
    return c._errno().*;
}

fn errno_load(value: c_int) void {
    c._errno().* = value;
}

fn on_end(sig: posix.SIG) callconv(.c) void {
    const errno_before = errno_save();
    defer errno_load(errno_before);
    restore();
    const index = signal_index(sig) orelse return;
    // The signal stays blocked until the handler returns; then the action from before runs.
    posix.sigaction(sig, &previous_actions[index], null);
    handled[index] = false;
    _ = c.raise(sig);
}

fn on_stop(sig: posix.SIG) callconv(.c) void {
    const errno_before = errno_save();
    defer errno_load(errno_before);
    restore();
    const default: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = posix.sigemptyset(),
        .flags = 0,
    };
    posix.sigaction(sig, &default, null);
    _ = c.raise(sig);
}

fn on_continue(_: posix.SIG) callconv(.c) void {
    const errno_before = errno_save();
    defer errno_load(errno_before);
    continued.store(true, .release);
    install(.TSTP);
    if (entered.load(.acquire)) return;
    // A background job (`bg`) must not take the terminal: tcsetattr would stop it with
    // SIGTTOU, and raw mode would break the shell. It enters at the SIGCONT of `fg`.
    if (!is_foreground()) return;
    if (!enter()) return;
    // The screen is new: the resize event makes the app draw all of it.
    wake_resize();
}

/// The process group of the terminal is ours. A terminal that is not the controlling one has
/// no foreground group: it sends no SIGTTOU, so it counts as ours.
fn is_foreground() bool {
    const group = tcgetpgrp(saved.fd);
    if (group < 0) return true;
    return group == getpgrp();
}

fn on_resize(_: posix.SIG) callconv(.c) void {
    const errno_before = errno_save();
    defer errno_load(errno_before);
    wake_resize();
}

fn wake_resize() void {
    resized.store(true, .release);
    const byte = [1]u8{0};
    _ = c.write(saved.wake_write, &byte, 1);
}

test {
    _ = @import("tty_test.zig");
}

test "the mode sequences: the order to enter and the reverse order to leave" {
    var buffer: [MODES_BYTES_MAX]u8 = undefined;
    var len: u8 = 0;
    modes(&buffer, &len, .{}, .enter);
    try std.testing.expectEqualStrings(
        "\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[?1000h\x1b[?1002h\x1b[?1003h\x1b[?1006h\x1b[?1004h" ++
            "\x1b[22;0t\x1b[>1u\x1b[?u",
        buffer[0..len],
    );
    modes(&buffer, &len, .{}, .leave);
    try std.testing.expectEqualStrings(
        "\x1b[<u\x1b[23;0t\x1b[?1004l\x1b[?1006l\x1b[?1003l\x1b[?1002l\x1b[?1000l\x1b[?2004l" ++
            "\x1b[0 q\x1b[?25h\x1b[?1049l",
        buffer[0..len],
    );
    modes(&buffer, &len, .{ .mouse = false, .focus = false, .kitty_keyboard = false }, .enter);
    try std.testing.expectEqualStrings("\x1b[?1049h\x1b[?25l\x1b[?2004h\x1b[22;0t", buffer[0..len]);
}
