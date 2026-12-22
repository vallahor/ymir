//! A child process on a pseudo terminal and the terminal model that receives its output.
//! macOS and Linux only: on Windows `supported` is false and the script call says so.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const c = std.c;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.pty);

pub const supported = builtin.os.tag != .windows;
const vt = if (supported) @import("vt") else struct {};

/// The largest terminal a script can ask for.
pub const COLUMNS_MAX: u16 = 1000;
pub const ROWS_MAX: u16 = 1000;
/// The most bytes one send writes.
pub const SEND_BYTES_MAX: usize = 64 << 10;
/// The most rounds of one wait; each round polls for output once.
const WAIT_ROUNDS_MAX: u32 = 10_000_000;
/// The longest poll of one round: a screen check follows each.
const POLL_MS_MAX: u32 = 50;
/// The most time `kill` waits to reap a killed child, and the step between polls.
const KILL_WAIT_MS: u32 = 5_000;
const KILL_POLL_MS: u32 = 5;
/// The most EINTR retries when waiting on an exiting child.
const WAIT_INTR_MAX: u32 = 1024;
/// The most time `send` waits while the terminal's input queue is full.
const SEND_TIMEOUT_MS: u32 = 5_000;
/// The bytes of one read, and the reads of one pump; more output waits for the next pump.
const READ_BYTES_MAX = 16 << 10;
const READS_MAX = 64;
const PATH_BYTES_MAX = 256;
/// TIOCSWINSZ and TIOCSCTTY: the std constants of macOS do not have them.
const SET_WINDOW_SIZE: u32 = if (builtin.os.tag.isDarwin()) 0x80087467 else 0x5414;
const SET_CONTROLLING_TERMINAL: u32 = if (builtin.os.tag.isDarwin()) 0x20007461 else 0x540E;
/// The exit code of the child when it cannot become the program: the terminal, the folder
/// or the exec failed.
pub const EXIT_START_FAILED: u8 = 127;

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname(fd: c_int) ?[*:0]const u8;

pub const Options = struct {
    /// argv[0] is a path to the program: no PATH search.
    argv: []const []const u8,
    /// The whole environment of the program, as NAME=value.
    env: []const []const u8,
    cwd: ?[]const u8 = null,
    columns: u16,
    rows: u16,
};

pub const StartError = error{ NoPseudoTerminal, ForkFailed, TerminalModel } || Allocator.Error;

/// How the program ended.
pub const End = union(enum) { exited: u8, signaled: u8 };

/// What a wait for a text gives.
pub const Wait = enum { done, timeout, ended };

/// Whether a wait wants the text on the screen or gone from it.
pub const Presence = enum { shown, gone };

const ReapResult = enum { reaped, timeout };

pub const Process = if (supported) PosixProcess else struct {};

const Stream = if (supported) @TypeOf(@as(*vt.Terminal, undefined).vtStream()) else void;

/// One program in a pseudo terminal. The stream points at the terminal model, so a started
/// process does not move: it lives in a fixed slot until deinit.
const PosixProcess = struct {
    pid: posix.pid_t,
    master: posix.fd_t,
    /// The script's own descriptor of the terminal: the size goes there, and the output stays
    /// readable after the program ends.
    slave: posix.fd_t,
    path_buffer: [PATH_BYTES_MAX]u8,
    path_len: u32,
    /// The termios before the program ran: `leftover` compares the one after it.
    before: posix.termios,
    terminal: vt.Terminal,
    stream: Stream,
    meta_mode_match: u8,
    end: ?End,

    /// Starts `options.argv` in a new pseudo terminal of `options.columns` × `options.rows`.
    /// `scratch` holds the C strings of the start only.
    pub fn start(
        p: *PosixProcess,
        gpa: Allocator,
        io: Io,
        scratch: Allocator,
        options: Options,
    ) StartError!void {
        assert(options.argv.len > 0);
        assert(options.columns > 0 and options.rows > 0);
        // Everything the child needs is ready before the fork: after it, the child calls only
        // async-signal-safe functions, then exec.
        const argv = try c_strings(scratch, options.argv);
        const envp = try c_strings(scratch, options.env);
        const cwd: ?[*:0]const u8 = if (options.cwd) |dir|
            (try scratch.dupeSentinel(u8, dir, 0)).ptr
        else
            null;

        const master = posix_openpt(open_flags(.{ .ACCMODE = .RDWR, .NOCTTY = true }));
        if (master < 0) return error.NoPseudoTerminal;
        errdefer _ = c.close(master);
        if (grantpt(master) != 0) return error.NoPseudoTerminal;
        if (unlockpt(master) != 0) return error.NoPseudoTerminal;
        const name = std.mem.span(ptsname(master) orelse return error.NoPseudoTerminal);
        if (name.len >= PATH_BYTES_MAX) return error.NoPseudoTerminal;
        @memcpy(p.path_buffer[0..name.len], name);
        p.path_buffer[name.len] = 0;
        p.path_len = @intCast(name.len);
        const slave = c.open(p.path(), .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
            .NONBLOCK = true,
        });
        if (slave < 0) return error.NoPseudoTerminal;
        errdefer _ = c.close(slave);
        const window: posix.winsize = .{
            .row = options.rows,
            .col = options.columns,
            .xpixel = 0,
            .ypixel = 0,
        };
        if (c.ioctl(slave, @bitCast(SET_WINDOW_SIZE), &window) != 0) return error.NoPseudoTerminal;
        // Other children of the script do not get the master side; its reads never block.
        const close_on_exec: c_int = c.FD_CLOEXEC;
        if (c.fcntl(master, c.F.SETFD, close_on_exec) != 0) return error.NoPseudoTerminal;
        const status_flags = c.fcntl(master, c.F.GETFL);
        if (status_flags < 0) return error.NoPseudoTerminal;
        const nonblocking = status_flags | open_flags(.{ .NONBLOCK = true });
        if (c.fcntl(master, c.F.SETFL, nonblocking) != 0) return error.NoPseudoTerminal;
        p.before = posix.tcgetattr(slave) catch return error.NoPseudoTerminal;
        p.terminal = vt.Terminal.init(io, gpa, .{
            .cols = options.columns,
            .rows = options.rows,
        }) catch |e| {
            return if (e == error.OutOfMemory) error.OutOfMemory else error.TerminalModel;
        };
        errdefer p.terminal.deinit(gpa);

        const pid = c.fork();
        if (pid < 0) return error.ForkFailed;
        if (pid == 0) exec_in_child(master, p.path(), argv, envp, cwd);
        errdefer comptime unreachable;
        p.pid = pid;
        p.master = master;
        p.slave = slave;
        p.stream = p.terminal.vtStream();
        p.meta_mode_match = 0;
        p.end = null;
    }

    pub fn path(p: *const PosixProcess) [:0]const u8 {
        return p.path_buffer[0..p.path_len :0];
    }

    fn close_fds(p: *PosixProcess) void {
        if (p.master >= 0) {
            _ = c.close(p.master);
            p.master = -1;
        }
        if (p.slave >= 0) {
            _ = c.close(p.slave);
            p.slave = -1;
        }
    }

    /// Kills the program's group if it still runs, reaps it, and frees the terminal.
    pub fn deinit(p: *PosixProcess, gpa: Allocator) void {
        p.kill();
        p.close_fds();
        p.stream.deinit();
        p.terminal.deinit(gpa);
        p.* = undefined;
    }

    /// Kills the program with its process group (its session), closes the terminal descriptors
    /// so an exiting child cannot stall in tty drain, and waits up to `KILL_WAIT_MS` to reap it.
    pub fn kill(p: *PosixProcess) void {
        if (p.end != null) return;
        _ = c.kill(-p.pid, .KILL);
        _ = c.kill(p.pid, .KILL);
        // Close the PTY before waiting: on macOS a killed session leader with unread output
        // blocks in kernel exit1()/ttywait until the master closes or drains.
        p.close_fds();
        // Signal the group again in case setsid() ran between the first kills and close_fds().
        // The child is still unreaped, so its pid cannot be reused yet.
        _ = c.kill(-p.pid, .KILL);
        if (wait_reap(p.pid, KILL_WAIT_MS) == .timeout) {
            log.warn(
                "pty child pid={d} did not exit within {d}ms after SIGKILL",
                .{ p.pid, KILL_WAIT_MS },
            );
        }
        p.end = .{ .signaled = @intCast(@backingInt(posix.SIG.KILL)) };
    }

    /// Waits up to `wait_ms` for output, reads what is there into the terminal model, and
    /// reaps the program once it ended.
    pub fn pump(p: *PosixProcess, wait_ms: u32) void {
        _ = p.poll_output(wait_ms);
    }

    pub fn poll_output(p: *PosixProcess, wait_ms: u32) bool {
        const ended = p.end != null;
        if (p.master < 0) {
            p.reap();
            return ended != (p.end != null);
        }
        var changed = false;
        const clamped: u32 = @min(wait_ms, POLL_MS_MAX);
        var poll_fd = [1]c.pollfd{.{ .fd = p.master, .events = c.POLL.IN, .revents = 0 }};
        const ready = c.poll(&poll_fd, 1, @intCast(clamped));
        var chunk: [READ_BYTES_MAX]u8 = undefined;
        for (0..READS_MAX) |_| {
            const count = c.read(p.master, &chunk, chunk.len);
            if (count <= 0) break;
            changed = true;
            p.feed(chunk[0..@intCast(count)]);
        }
        p.reap();
        if (!changed and ready > 0 and clamped > 0 and p.end == null) {
            sleep_ms(@min(clamped, KILL_POLL_MS));
            p.reap();
        }
        return changed or (ended != (p.end != null));
    }

    pub const ResizeError = error{ TerminalSize, TerminalModel };

    pub fn resize(p: *PosixProcess, gpa: Allocator, columns: u16, rows: u16) ResizeError!void {
        assert(columns > 0);
        assert(rows > 0);
        p.terminal.resize(gpa, .{ .cols = columns, .rows = rows }) catch {
            return error.TerminalModel;
        };
        if (p.slave < 0) return error.TerminalSize;
        const size: posix.winsize = .{ .row = rows, .col = columns, .xpixel = 0, .ypixel = 0 };
        if (c.ioctl(p.slave, @bitCast(SET_WINDOW_SIZE), &size) != 0) return error.TerminalSize;
    }

    /// Writes available bytes without waiting. The caller keeps the unwritten part.
    pub fn write_some(p: *PosixProcess, bytes: []const u8) error{SendFailed}!usize {
        assert(bytes.len <= SEND_BYTES_MAX);
        if (p.end != null or p.master < 0) return error.SendFailed;
        const count = c.write(p.master, bytes.ptr, bytes.len);
        if (count >= 0) return @intCast(count);
        return switch (posix.errno(count)) {
            .AGAIN, .INTR => 0,
            else => error.SendFailed,
        };
    }

    const META_MODE_PREFIX = "\x1b[?1034";

    fn feed(p: *PosixProcess, bytes: []const u8) void {
        // CAN only ends a sequence that a write cut; the model logs it as a warning, so it
        // does not get it.
        var parts = std.mem.splitScalar(u8, bytes, 0x18);
        while (parts.next()) |part| p.feed_without_meta_mode(part);
    }

    /// Ignore xterm 8-bit meta mode (DEC private mode 1034, set/reset by readline/zsh):
    /// ghostty-vt does not implement it and logs a warning to stderr on every terminal open.
    fn feed_without_meta_mode(p: *PosixProcess, bytes: []const u8) void {
        var plain_start: usize = 0;
        for (bytes, 0..) |byte, i| {
            if (p.meta_mode_match == META_MODE_PREFIX.len) {
                if (byte == 'h' or byte == 'l') {
                    p.meta_mode_match = 0;
                    plain_start = i + 1;
                    continue;
                }
                p.stream.nextSlice(META_MODE_PREFIX);
                p.meta_mode_match = 0;
                plain_start = i;
            }
            if (byte == META_MODE_PREFIX[p.meta_mode_match]) {
                if (p.meta_mode_match == 0 and i > plain_start) {
                    p.stream.nextSlice(bytes[plain_start..i]);
                }
                p.meta_mode_match += 1;
                plain_start = i + 1;
            } else if (p.meta_mode_match > 0) {
                p.stream.nextSlice(META_MODE_PREFIX[0..p.meta_mode_match]);
                p.meta_mode_match = 0;
                if (byte == META_MODE_PREFIX[0]) {
                    p.meta_mode_match = 1;
                    plain_start = i + 1;
                } else {
                    plain_start = i;
                }
            }
        }
        if (plain_start < bytes.len) p.stream.nextSlice(bytes[plain_start..]);
    }

    fn record_status(p: *PosixProcess, status: c_int) void {
        const raw: u32 = @bitCast(status);
        if (c.W.IFEXITED(raw)) {
            p.end = .{ .exited = @intCast(c.W.EXITSTATUS(raw)) };
        } else {
            p.end = .{ .signaled = @intCast(@backingInt(c.W.TERMSIG(raw))) };
        }
    }

    fn reap(p: *PosixProcess) void {
        if (p.end != null) return;
        var status: c_int = 0;
        if (c.waitpid(p.pid, &status, c.W.NOHANG) != p.pid) return;
        p.record_status(status);
    }

    /// Blocks until the child exits and records its exit status through the reap path.
    pub fn wait_exit(p: *PosixProcess) void {
        if (p.end != null) return;
        var status: c_int = 0;
        for (0..WAIT_INTR_MAX) |_| {
            const rc = c.waitpid(p.pid, &status, 0);
            if (rc == p.pid) {
                p.record_status(status);
                return;
            }
            if (rc < 0 and posix.errno(rc) == .INTR) continue;
            return;
        }
    }

    const ManualClock = struct {
        now_ms: u64 = 0,
        pumps: u32 = 0,
        waited_ms: u64 = 0,
        writes: u32 = 0,
        advance_on_write_ms: u32 = 0,
    };

    /// Writes `bytes` to the program as typed keys. The output is read while the terminal's
    /// buffer is full, so a program that writes while the keys come does not stall.
    pub fn send(p: *PosixProcess, bytes: []const u8) error{SendFailed}!void {
        return p.send_within(bytes, SEND_TIMEOUT_MS, null);
    }

    fn send_now_ms(manual: ?*const ManualClock) u64 {
        return if (manual) |clock| clock.now_ms else monotonic_ms();
    }

    fn send_within(
        p: *PosixProcess,
        bytes: []const u8,
        timeout_ms: u32,
        manual: ?*ManualClock,
    ) error{SendFailed}!void {
        assert(bytes.len <= SEND_BYTES_MAX);
        const started = send_now_ms(manual);
        var sent: usize = 0;
        for (0..WAIT_ROUNDS_MAX) |_| {
            if (sent == bytes.len) return;
            if (p.end != null or p.master < 0) return error.SendFailed;
            const count = c.write(p.master, bytes[sent..].ptr, bytes.len - sent);
            if (manual) |clock| {
                clock.writes += 1;
                if (count > 0) clock.now_ms += clock.advance_on_write_ms;
            }
            if (count > 0) {
                sent += @intCast(count);
                if (sent < bytes.len and send_now_ms(manual) -| started >= timeout_ms) {
                    return error.SendFailed;
                }
                continue;
            }
            const err = posix.errno(count);
            if (err != .AGAIN and err != .INTR) return error.SendFailed;
            const elapsed = send_now_ms(manual) -| started;
            if (elapsed >= timeout_ms) return error.SendFailed;
            const step: u32 = @intCast(@min(timeout_ms -| elapsed, KILL_POLL_MS));
            if (manual) |clock| {
                p.pump(0);
                clock.pumps += 1;
                clock.waited_ms += step;
                clock.now_ms += step;
            } else {
                p.pump(step);
            }
        }
        return error.SendFailed;
    }

    /// The screen as text, its rows joined by "\n"; the caller frees it.
    pub fn screen_text(p: *PosixProcess, gpa: Allocator) Allocator.Error![]const u8 {
        // The text goes through an allocating writer: its only failure is a failed allocation.
        return p.terminal.plainString(gpa) catch return error.OutOfMemory;
    }

    /// The lines that left the screen, then the lines of the screen; the caller frees it.
    pub fn history_text(p: *PosixProcess, gpa: Allocator) Allocator.Error![]const u8 {
        return p.terminal.screens.active.dumpStringAlloc(gpa, .{});
    }

    /// The count of lines in `history_text` that are above the screen.
    pub fn history_lines(p: *const PosixProcess) u32 {
        return @intCast(p.terminal.screens.active.scrollback.items.len);
    }

    /// Waits up to `timeout_ms` until `needle` is on the screen (`.shown`) or not (`.gone`).
    /// `.ended` when the program ended before.
    pub fn wait_text(
        p: *PosixProcess,
        gpa: Allocator,
        io: Io,
        needle: []const u8,
        presence: Presence,
        timeout_ms: u32,
    ) Allocator.Error!Wait {
        const started = Io.Timestamp.now(io, .awake);
        for (0..WAIT_ROUNDS_MAX) |round| {
            const elapsed_ms = elapsed_of(io, started);
            const left_ms = timeout_ms -| elapsed_ms;
            p.pump(if (round == 0) 0 else left_ms);
            const text = try p.screen_text(gpa);
            defer gpa.free(text);
            const shown = std.mem.find(u8, text, needle) != null;
            if (shown == (presence == .shown)) return .done;
            if (p.end != null) return .ended;
            if (round > 0 and left_ms == 0) return .timeout;
        }
        return .timeout;
    }

    /// Waits up to `timeout_ms` for the program's end, and reads its output meanwhile.
    pub fn wait_end(p: *PosixProcess, io: Io, timeout_ms: u32) ?End {
        const started = Io.Timestamp.now(io, .awake);
        for (0..WAIT_ROUNDS_MAX) |round| {
            const left_ms = timeout_ms -| elapsed_of(io, started);
            p.pump(if (round == 0) 0 else left_ms);
            if (p.end) |end| {
                // The last output came before the end: read it now.
                p.pump(0);
                return end;
            }
            if (round > 0 and left_ms == 0) return null;
        }
        return null;
    }

    /// Null when the program left the terminal as it found it: the termios of the start, the
    /// main screen, a visible cursor, and no mouse, focus or paste mode. Else what it left.
    pub fn leftover(p: *PosixProcess) ?[]const u8 {
        // macOS revokes the descriptors of a terminal when its session leader ends: a new
        // descriptor reads the termios.
        const fd = c.open(p.path(), .{
            .ACCMODE = .RDWR,
            .NOCTTY = true,
            .CLOEXEC = true,
            .NONBLOCK = true,
        });
        defer if (fd >= 0) {
            _ = c.close(fd);
        };
        const target = if (fd >= 0) fd else p.slave;
        if (target < 0) return "the termios cannot be read";
        const after = posix.tcgetattr(target) catch {
            return "the termios cannot be read";
        };
        if (!std.meta.eql(p.before.iflag, after.iflag)) return "the termios input flags changed";
        if (!std.meta.eql(p.before.oflag, after.oflag)) return "the termios output flags changed";
        if (!std.meta.eql(p.before.cflag, after.cflag)) return "the termios control flags changed";
        if (!std.meta.eql(p.before.lflag, after.lflag)) {
            return "the termios local flags changed (raw mode left on)";
        }
        if (!std.mem.eql(u8, &p.before.cc, &after.cc)) {
            return "the termios control characters changed";
        }
        if (p.terminal.screens.active_key != .primary) return "the alternate screen is on";
        const modes = &p.terminal.modes;
        if (!modes.get(.cursor_visible)) return "the cursor is hidden";
        if (modes.get(.bracketed_paste)) return "bracketed paste is on";
        if (modes.get(.focus_event)) return "focus events are on";
        const mouse = modes.get(.mouse_event_x10) or modes.get(.mouse_event_normal) or
            modes.get(.mouse_event_button) or modes.get(.mouse_event_any);
        if (mouse) return "mouse tracking is on";
        return null;
    }
};

fn wait_reap(pid: posix.pid_t, timeout_ms: u32) ReapResult {
    const started = monotonic_ms();
    const rounds_max = @divTrunc(timeout_ms, KILL_POLL_MS) + 64;
    for (0..rounds_max) |_| {
        var status: c_int = 0;
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        if (rc == pid) return .reaped;
        if (rc < 0 and posix.errno(rc) != .INTR) return .reaped;
        const elapsed = monotonic_ms() -| started;
        if (elapsed >= timeout_ms) return .timeout;
        const left: u32 = @intCast(@min(timeout_ms -| elapsed, KILL_POLL_MS));
        sleep_ms(left);
    }
    return .timeout;
}

fn monotonic_ms() u64 {
    var ts: c.timespec = undefined;
    if (c.clock_gettime(c.CLOCK.MONOTONIC, &ts) != 0) return 0;
    if (ts.sec < 0 or ts.nsec < 0) return 0;
    const sec: u64 = @intCast(ts.sec);
    const nsec: u64 = @intCast(ts.nsec);
    return sec * std.time.ms_per_s + @divTrunc(nsec, std.time.ns_per_ms);
}

fn sleep_ms(ms: u32) void {
    if (ms == 0) return;
    const req: c.timespec = .{
        .sec = @intCast(@divTrunc(ms, std.time.ms_per_s)),
        .nsec = @intCast((ms % std.time.ms_per_s) * std.time.ns_per_ms),
    };
    _ = c.nanosleep(&req, null);
}

fn elapsed_of(io: Io, started: Io.Timestamp) u32 {
    const ns = started.untilNow(io, .awake).toNanoseconds();
    if (ns <= 0) return 0;
    return @intCast(@min(@divTrunc(ns, std.time.ns_per_ms), std.math.maxInt(u32)));
}

fn open_flags(flags: c.O) c_int {
    return @bitCast(@as(u32, @bitCast(flags)));
}

/// `items` as a null-terminated array of C strings in `scratch`.
fn c_strings(
    scratch: Allocator,
    items: []const []const u8,
) Allocator.Error![*:null]const ?[*:0]const u8 {
    const out = try scratch.allocSentinel(?[*:0]const u8, items.len, null);
    for (out, items) |*slot, item| slot.* = (try scratch.dupeSentinel(u8, item, 0)).ptr;
    return out.ptr;
}

/// The child side of the fork: a new session, the terminal as its controlling terminal and as
/// its standard files, the folder, the default signals, then the program.
fn exec_in_child(
    master: posix.fd_t,
    terminal: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
) noreturn {
    // The master side closes in the script alone, or the program never reads the end.
    _ = c.close(master);
    if (c.setsid() < 0) c._exit(EXIT_START_FAILED);
    const fd = c.open(terminal, .{ .ACCMODE = .RDWR });
    if (fd < 0) c._exit(EXIT_START_FAILED);
    const no_steal: c_int = 0;
    if (c.ioctl(fd, @bitCast(SET_CONTROLLING_TERMINAL), no_steal) != 0) c._exit(EXIT_START_FAILED);
    for (0..3) |target| {
        if (c.dup2(fd, @intCast(target)) < 0) c._exit(EXIT_START_FAILED);
    }
    if (fd > 2) _ = c.close(fd);
    if (cwd) |dir| {
        if (c.chdir(dir) != 0) c._exit(EXIT_START_FAILED);
    }
    // The script may ignore or block signals; the program starts with the defaults.
    const default_action: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = std.mem.zeroes(posix.sigset_t),
        .flags = 0,
    };
    const defaults = [_]posix.SIG{
        .HUP,  .INT,   .QUIT, .PIPE, .TERM,
        .CHLD, .WINCH, .TSTP, .TTIN, .TTOU,
    };
    for (defaults) |sig| {
        posix.sigaction(sig, &default_action, null);
    }
    const empty = std.mem.zeroes(c.sigset_t);
    _ = c.sigprocmask(c.SIG.SETMASK, &empty, null);
    _ = c.execve(argv[0].?, argv, envp);
    c._exit(EXIT_START_FAILED);
}

const testing = std.testing;

fn drain_after_deadline(
    fd: posix.fd_t,
    done: *std.atomic.Value(bool),
    hung: *std.atomic.Value(bool),
    limit_ms: u32,
) void {
    const step_ms: u32 = 10;
    const steps: u32 = @divTrunc(limit_ms, step_ms) + 1;
    for (0..steps) |_| {
        if (done.load(.acquire)) return;
        sleep_ms(step_ms);
    }
    if (done.load(.acquire)) return;
    hung.store(true, .release);
    var buf: [4096]u8 = undefined;
    for (0..500) |_| {
        if (done.load(.acquire)) return;
        const n = c.read(fd, &buf, buf.len);
        if (n <= 0) sleep_ms(KILL_POLL_MS);
    }
}

test "pty: deinit kills and reaps a child with unread output before the deadline" {
    // skip: PTY tests require a POSIX OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..8) |_| {
        _ = arena.reset(.retain_capacity);
        var process: Process = undefined;
        try process.start(gpa, testing.io, arena.allocator(), .{
            .argv = &.{ "/bin/sh", "-c", "yes xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx" },
            .env = &.{"PATH=/usr/bin:/bin"},
            .columns = 80,
            .rows = 24,
        });
        const master_fd = process.master;
        const pid = process.pid;
        try testing.io.sleep(.fromMilliseconds(40), .awake);

        var done: std.atomic.Value(bool) = .init(false);
        var hung: std.atomic.Value(bool) = .init(false);
        const watchdog = try std.Thread.spawn(
            .{},
            drain_after_deadline,
            .{ master_fd, &done, &hung, 1500 },
        );
        process.deinit(gpa);
        done.store(true, .release);
        watchdog.join();

        try testing.expect(!hung.load(.acquire));
        var status: c_int = 0;
        const rc = c.waitpid(pid, &status, c.W.NOHANG);
        try testing.expectEqual(posix.E.CHILD, posix.errno(rc));
    }
}

test "pty: send fails within the deadline when a live child stalls on input" {
    // skip: PTY tests require a POSIX OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var process: Process = undefined;
    try process.start(gpa, testing.io, arena.allocator(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 10" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .columns = 80,
        .rows = 24,
    });
    defer process.deinit(gpa);

    var payload: [SEND_BYTES_MAX]u8 = @splat('\n');
    // Partial write that already reaches the deadline fails without retrying another write.
    var expired: Process.ManualClock = .{ .advance_on_write_ms = 150 };
    try testing.expectError(error.SendFailed, process.send_within(&payload, 150, &expired));
    try testing.expectEqual(@as(u32, 1), expired.writes);
    try testing.expectEqual(@as(u32, 0), expired.pumps);

    // A stalled input queue advances the driven clock in bounded steps until the exact deadline.
    var clock: Process.ManualClock = .{};
    const result = process.send_within(&payload, 150, &clock);
    try testing.expectError(error.SendFailed, result);
    try testing.expectEqual(@as(u64, 150), clock.waited_ms);
    try testing.expectEqual(@as(u32, 150 / KILL_POLL_MS), clock.pumps);
    try testing.expectEqual(@as(?End, null), process.end);
}

test "pty: send fails at once after the child has exited" {
    // skip: PTY tests require a POSIX OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var process: Process = undefined;
    try process.start(gpa, testing.io, arena.allocator(), .{
        .argv = &.{ "/bin/sh", "-c", "exit 0" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .columns = 80,
        .rows = 24,
    });
    defer process.deinit(gpa);
    try testing.expect(process.wait_end(testing.io, 5_000) != null);
    try testing.expectError(error.SendFailed, process.send("x"));
}

test "pty: wait_reap returns timeout on a live child and reaped after SIGKILL" {
    // skip: PTY tests require a POSIX OS.
    if (!supported) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var process: Process = undefined;
    try process.start(gpa, testing.io, arena.allocator(), .{
        .argv = &.{ "/bin/sh", "-c", "sleep 10" },
        .env = &.{"PATH=/usr/bin:/bin"},
        .columns = 80,
        .rows = 24,
    });
    defer process.deinit(gpa);
    try testing.expectEqual(ReapResult.timeout, wait_reap(process.pid, 50));
    _ = c.kill(-process.pid, .KILL);
    _ = c.kill(process.pid, .KILL);
    process.close_fds();
    try testing.expectEqual(ReapResult.reaped, wait_reap(process.pid, KILL_WAIT_MS));
    process.end = .{ .signaled = @intCast(@backingInt(posix.SIG.KILL)) };
}
