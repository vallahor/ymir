//! A child process on a pseudo terminal and the terminal model that receives its output.
//! macOS and Linux only: on Windows `supported` is false and the script call says so.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const posix = std.posix;
const c = std.c;
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const supported = builtin.os.tag != .windows;
const vt = if (supported) @import("ghostty-vt") else struct {};

/// The largest terminal a script can ask for.
pub const COLUMNS_MAX: u16 = 1000;
pub const ROWS_MAX: u16 = 1000;
/// The most bytes one send writes.
pub const SEND_BYTES_MAX: usize = 64 << 10;
/// The most rounds of one wait; each round polls for output once.
const WAIT_ROUNDS_MAX: u32 = 10_000_000;
/// The longest poll of one round: a screen check follows each.
const POLL_MS_MAX: u32 = 50;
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
        const slave = c.open(p.path(), .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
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

    /// Kills the program's group if it still runs, reaps it, and frees the terminal.
    pub fn deinit(p: *PosixProcess, gpa: Allocator) void {
        p.kill();
        p.stream.deinit();
        p.terminal.deinit(gpa);
        _ = c.close(p.master);
        _ = c.close(p.slave);
        p.* = undefined;
    }

    /// Kills the program with its process group (its session) and waits for its end.
    pub fn kill(p: *PosixProcess) void {
        if (p.end != null) return;
        _ = c.kill(-p.pid, .KILL);
        _ = c.kill(p.pid, .KILL);
        var status: c_int = 0;
        // A killed child ends; an interrupted wait is tried again a bounded number of times.
        for (0..1000) |_| {
            const rc = c.waitpid(p.pid, &status, 0);
            if (rc == p.pid) break;
            if (posix.errno(rc) != .INTR) break;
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
        var changed = false;
        var poll_fd = [1]c.pollfd{.{ .fd = p.master, .events = c.POLL.IN, .revents = 0 }};
        _ = c.poll(&poll_fd, 1, @intCast(@min(wait_ms, POLL_MS_MAX)));
        var chunk: [READ_BYTES_MAX]u8 = undefined;
        for (0..READS_MAX) |_| {
            const count = c.read(p.master, &chunk, chunk.len);
            if (count <= 0) break;
            changed = true;
            p.feed(chunk[0..@intCast(count)]);
        }
        p.reap();
        return changed or (ended != (p.end != null));
    }

    pub const ResizeError = error{ TerminalSize, TerminalModel };

    pub fn resize(p: *PosixProcess, gpa: Allocator, columns: u16, rows: u16) ResizeError!void {
        assert(columns > 0);
        assert(rows > 0);
        p.terminal.resize(gpa, .{ .cols = columns, .rows = rows }) catch {
            return error.TerminalModel;
        };
        const size: posix.winsize = .{ .row = rows, .col = columns, .xpixel = 0, .ypixel = 0 };
        if (c.ioctl(p.slave, @bitCast(SET_WINDOW_SIZE), &size) != 0) return error.TerminalSize;
    }

    /// Writes available bytes without waiting. The caller keeps the unwritten part.
    pub fn write_some(p: *PosixProcess, bytes: []const u8) error{SendFailed}!usize {
        assert(bytes.len <= SEND_BYTES_MAX);
        if (p.end != null) return error.SendFailed;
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

    fn reap(p: *PosixProcess) void {
        if (p.end != null) return;
        var status: c_int = 0;
        if (c.waitpid(p.pid, &status, c.W.NOHANG) != p.pid) return;
        const raw: u32 = @bitCast(status);
        if (c.W.IFEXITED(raw)) {
            p.end = .{ .exited = @intCast(c.W.EXITSTATUS(raw)) };
        } else {
            p.end = .{ .signaled = @intCast(@backingInt(c.W.TERMSIG(raw))) };
        }
    }

    /// Writes `bytes` to the program as typed keys. The output is read while the terminal's
    /// buffer is full, so a program that writes while the keys come does not stall.
    pub fn send(p: *PosixProcess, bytes: []const u8) error{SendFailed}!void {
        assert(bytes.len <= SEND_BYTES_MAX);
        var sent: usize = 0;
        for (0..WAIT_ROUNDS_MAX) |_| {
            if (sent == bytes.len) return;
            const count = c.write(p.master, bytes[sent..].ptr, bytes.len - sent);
            if (count > 0) {
                sent += @intCast(count);
            } else {
                if (posix.errno(count) != .AGAIN) return error.SendFailed;
                p.pump(5);
            }
        }
        return error.SendFailed;
    }

    /// The screen as text, its rows joined by "\n"; the caller frees it.
    pub fn screen_text(p: *PosixProcess, gpa: Allocator) Allocator.Error![]const u8 {
        // The text goes through an allocating writer: its only failure is a failed allocation.
        return p.terminal.plainString(gpa) catch return error.OutOfMemory;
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
        const fd = c.open(p.path(), .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true });
        defer if (fd >= 0) {
            _ = c.close(fd);
        };
        const after = posix.tcgetattr(if (fd >= 0) fd else p.slave) catch {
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
