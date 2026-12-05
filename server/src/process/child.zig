//! The one child process wrapper. A child starts from an argv and an explicit environment
//! (never through a shell) in its own process group and session with no terminal (POSIX) or
//! in its own job object (Windows). Its stdout and stderr are captured up to a bound, it can
//! be cancelled (the whole group or job ends) and it is always reaped.
//!
//! The wrapper runs on the loop: the owner routes every event whose token is in
//! `[token_base, token_base + TOKEN_SPAN)` to `handle`. `run` wraps the same steps with a
//! private loop for code that only needs the result (scripts, tests).
//!
//! The end state says how the program ended: an exit code, a signal (POSIX), a crash
//! (Windows exception), or a failed start. A failed start is never an exit code, so a caller
//! cannot read it as a pass.

const Child = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const Token = Loop.Token;
const TimerId = Loop.TimerId;
const Clock = @import("../clock.zig").Clock;

const IS_WINDOWS = builtin.os.tag == .windows;
const Os = if (IS_WINDOWS) @import("child_windows.zig") else @import("child_posix.zig");

gpa: std.mem.Allocator,
loop: *Loop,
token_base: Token,
stdout: Capture,
stderr: Capture,
end: ?End = null,
/// The wrapper ended the program (cancel or kill), so its end is not its own.
killed: bool = false,
grace_timer: ?TimerId = null,
stdout_flow: bool = false,
/// stdout is not read until `take_stdout` makes room (only with `stdout_flow`).
stdout_paused: bool = false,
os: Os.State = .{},

/// Tokens a child uses after its base: stdout, stderr, exit and the grace timer.
pub const TOKEN_SPAN = 4;
pub const PART_STDOUT = 0;
pub const PART_STDERR = 1;
pub const PART_EXIT = 2;
pub const PART_GRACE = 3;

pub const ARGV_MAX = 4096;
pub const ENV_MAX = 4096;
/// The most stdin bytes a child gets. They go into the pipe before the program starts, so the
/// bound stays within the smallest pipe buffer (16 KiB on macOS) and the write never waits.
pub const STDIN_MAX: u32 = 16 * 1024;
/// Default capture bound per stream.
pub const CAPTURE_MAX_DEFAULT: u32 = 1 << 20;
/// The most bytes one stdout event adds to the capture. With `Options.stdout_flow`, stdout is
/// read only while the capture has at least this much room.
pub const STDOUT_BURST_MAX: u32 = Os.STDOUT_BURST_MAX;

pub const Options = struct {
    /// argv[0] is the program: a path, or a name searched in the PATH of `env`.
    argv: []const []const u8,
    /// "NAME=value" entries; the child gets exactly these.
    env: []const []const u8,
    cwd: ?[]const u8 = null,
    /// Bytes the child reads on its stdin, then the end of the stream; empty: the null device.
    /// At most `STDIN_MAX`; not with `stdio`.
    stdin: []const u8 = "",
    /// Bytes kept per stream; the rest is read and counted, not kept.
    capture_max: u32 = CAPTURE_MAX_DEFAULT,
    /// Bytes kept of stderr when not 0; 0: `capture_max`.
    stderr_capture_max: u32 = 0,
    /// Keep the last bytes of stderr instead of the first.
    stderr_tail: bool = false,
    /// The owner consumes stdout as it comes (`Child.take_stdout`): when the capture has less
    /// room than `STDOUT_BURST_MAX`, stdout is not read, the pipe fills and the program waits
    /// on its writes; nothing is dropped. Needs `capture_max` over `STDOUT_BURST_MAX`.
    stdout_flow: bool = false,
    /// The child's standard streams on fds of the caller instead of captured pipes: fd 0 and 1
    /// on `in_out` (one socket pair end), fd 2 on `err` (null: the null device), fd 3 on `fd3`
    /// (null: closed). Nothing is captured; only the exit is watched. POSIX only for now.
    stdio: ?Stdio = null,
    /// Bounds on the child and what it starts; 0 is no bound. The sandbox layer sets them.
    limits: Limits = .{},
};

/// Process limits, set in the child before the program starts. POSIX: `setrlimit` (file size,
/// CPU seconds, processes per user, address space). Windows: the job object (CPU seconds,
/// active processes, job memory); the file size bound has no Windows form.
pub const Limits = struct {
    file_size_bytes: u64 = 0,
    cpu_seconds: u32 = 0,
    processes: u32 = 0,
    memory_bytes: u64 = 0,

    pub fn any(limits: Limits) bool {
        return limits.file_size_bytes != 0 or limits.cpu_seconds != 0 or limits.processes != 0 or
            limits.memory_bytes != 0;
    }
};

pub const Stdio = struct {
    in_out: std.c.fd_t,
    err: ?std.c.fd_t = null,
    /// A side channel of the caller, such as a report the program writes at its end.
    fd3: ?std.c.fd_t = null,
};

pub const StartFailure = struct {
    reason: Reason,
    /// errno (POSIX) or the Win32 error code; 0 when the wrapper refused before a call.
    code: u32,

    pub const Reason = enum {
        not_found,
        access_denied,
        not_executable,
        /// An argument the wrapper refuses (a zero byte, or an unsafe batch file argument).
        bad_argument,
        system_resources,
    };
};

pub const End = union(enum) {
    exited: u32,
    /// POSIX signal number.
    signaled: u32,
    /// Windows exception code (NTSTATUS), such as 0xC0000005 for an access violation.
    crashed: u32,
    failed_start: StartFailure,

    pub fn success(end: End) bool {
        return switch (end) {
            .exited => |code| code == 0,
            else => false,
        };
    }
};

pub const Capture = struct {
    data: std.ArrayList(u8) = .empty,
    /// Every byte the stream produced, kept or not.
    total: u64 = 0,
    max: u32,
    open: bool = false,
    tail: bool = false,

    pub fn truncated(capture: *const Capture) bool {
        return capture.total > capture.data.items.len;
    }

    /// Keeps bytes up to the bound; the buffer was reserved at start, so this never allocates.
    pub fn append(capture: *Capture, bytes: []const u8) void {
        capture.total += bytes.len;
        if (capture.tail) {
            const keep = @min(capture.max, bytes.len);
            const previous = capture.data.items;
            const retained = @min(previous.len, capture.max - keep);
            @memmove(previous[0..retained], previous[previous.len - retained ..]);
            capture.data.items.len = retained;
            capture.data.appendSliceAssumeCapacity(bytes[bytes.len - keep ..]);
        } else {
            const room = capture.max - capture.data.items.len;
            const keep = @min(room, bytes.len);
            capture.data.appendSliceAssumeCapacity(bytes[0..keep]);
        }
    }
};

/// Starts the program. Never fails: a start that cannot happen sets `end` to
/// `failed_start`. The child must not move until `deinit`; the loop must outlive it.
pub fn start(
    self: *Child,
    gpa: std.mem.Allocator,
    loop: *Loop,
    options: Options,
    token_base: Token,
) void {
    assert(token_base + TOKEN_SPAN - 1 <= Loop.TOKEN_MAX);
    self.* = .{
        .gpa = gpa,
        .loop = loop,
        .token_base = token_base,
        .stdout = .{ .max = options.capture_max },
        .stderr = .{
            .max = if (options.stderr_capture_max != 0)
                options.stderr_capture_max
            else
                options.capture_max,
            .tail = options.stderr_tail,
        },
        .stdout_flow = options.stdout_flow,
    };
    if (options.argv.len == 0 or options.argv.len > ARGV_MAX or options.env.len > ENV_MAX or
        options.stdin.len > STDIN_MAX or (options.stdio != null and options.stdin.len > 0) or
        (options.stdout_flow and options.capture_max <= STDOUT_BURST_MAX))
    {
        self.end = .{ .failed_start = .{ .reason = .bad_argument, .code = 0 } };
        return;
    }
    if (options.stdio != null) {
        if (Os.start(self, options)) |failure| {
            self.end = .{ .failed_start = failure };
        } else if (!IS_WINDOWS) {
            if (Os.watch_stdio(self)) |failure| self.end = .{ .failed_start = failure };
        }
        return;
    }
    self.stdout.data.ensureTotalCapacityPrecise(gpa, options.capture_max) catch {
        self.end = .{ .failed_start = .{ .reason = .system_resources, .code = 0 } };
        return;
    };
    self.stderr.data.ensureTotalCapacityPrecise(gpa, self.stderr.max) catch {
        self.end = .{ .failed_start = .{ .reason = .system_resources, .code = 0 } };
        return;
    };
    if (Os.start(self, options)) |failure| self.end = .{ .failed_start = failure };
}

pub const Redirected = if (IS_WINDOWS) Os.Redirected else void;

pub fn spawn_redirected(
    gpa: std.mem.Allocator,
    options: Options,
    log_path: ?[]const u8,
) ?Redirected {
    if (!IS_WINDOWS) @compileError("POSIX uses spawn_stdio");
    if (options.argv.len == 0 or options.argv.len > ARGV_MAX or options.env.len > ENV_MAX)
        return null;
    return Os.spawn_redirected(gpa, options, log_path);
}

pub fn discard_redirected(
    gpa: std.mem.Allocator,
    loop: *Loop,
    token_base: Token,
    redirected: Redirected,
) void {
    if (!IS_WINDOWS) @compileError("POSIX has no redirected handles");
    Os.close_redirected_pipes(redirected);
    var child: Child = undefined;
    child.adopt_redirected(gpa, loop, token_base, redirected);
    child.deinit();
}

pub fn adopt_redirected(
    self: *Child,
    gpa: std.mem.Allocator,
    loop: *Loop,
    token_base: Token,
    redirected: Redirected,
) void {
    if (!IS_WINDOWS) @compileError("POSIX uses adopt_stdio");
    assert(token_base + TOKEN_SPAN - 1 <= Loop.TOKEN_MAX);
    self.* = .{
        .gpa = gpa,
        .loop = loop,
        .token_base = token_base,
        .stdout = .{ .max = 0 },
        .stderr = .{ .max = 0 },
        .os = redirected.state,
    };
    if (Os.watch_stdio(self)) |failure| self.end = .{ .failed_start = failure };
}

/// Starts a POSIX child with caller-owned streams, without touching the event loop.
/// The caller owns the wait right on success and must give it to `adopt_stdio`.
pub fn spawn_stdio(gpa: std.mem.Allocator, options: Options) ?std.c.pid_t {
    if (IS_WINDOWS) return null;
    assert(options.stdio != null);
    assert(options.stdin.len == 0);
    assert(!options.stdout_flow);
    if (options.argv.len == 0 or options.argv.len > ARGV_MAX or options.env.len > ENV_MAX)
        return null;
    var child: Child = .{
        .gpa = gpa,
        .loop = undefined,
        .token_base = undefined,
        .stdout = .{ .max = 0 },
        .stderr = .{ .max = 0 },
    };
    if (Os.start(&child, options) != null) return null;
    return child.os.pid;
}

/// Takes the wait right from `spawn_stdio` on the loop thread. A failed watch kills and
/// reaps the child and sets `end` just as `start` does.
pub fn adopt_stdio(
    self: *Child,
    gpa: std.mem.Allocator,
    loop: *Loop,
    token_base: Token,
    pid: std.c.pid_t,
) void {
    if (IS_WINDOWS) unreachable;
    assert(pid > 0);
    assert(token_base + TOKEN_SPAN - 1 <= Loop.TOKEN_MAX);
    self.* = .{
        .gpa = gpa,
        .loop = loop,
        .token_base = token_base,
        .stdout = .{ .max = 0 },
        .stderr = .{ .max = 0 },
        .os = .{ .pid = pid, .reaped = false },
    };
    if (Os.watch_stdio(self)) |failure| self.end = .{ .failed_start = failure };
}

/// A POSIX shell with caller-owned streams can move its group to the run at exit.
pub const Group = if (IS_WINDOWS) void else Os.Group;

pub fn take_group(self: *Child) ?Group {
    if (IS_WINDOWS) return null;
    assert(!self.stdout.open and !self.stderr.open);
    return Os.take_group(self);
}

pub fn owns(self: *const Child, token: Token) bool {
    return token >= self.token_base and token < self.token_base + TOKEN_SPAN;
}

/// True when the program was reaped and both streams reached their end.
pub fn done(self: *const Child) bool {
    return self.end != null and !self.stdout.open and !self.stderr.open;
}

/// Takes one loop event whose token `owns` accepts.
pub fn handle(self: *Child, ev: Event) void {
    assert(self.owns(ev.token));
    switch (ev.token - self.token_base) {
        PART_STDOUT => {
            Os.on_stream(self, &self.stdout, PART_STDOUT, ev);
            self.flow_check();
        },
        PART_STDERR => Os.on_stream(self, &self.stderr, PART_STDERR, ev),
        PART_EXIT => {
            Os.on_exit(self);
            if (self.grace_timer) |timer| {
                _ = self.loop.timer_cancel(timer) catch unreachable;
                self.grace_timer = null;
            }
        },
        PART_GRACE => {
            self.grace_timer = null;
            if (self.end == null) Os.kill_group(self);
        },
        else => unreachable,
    }
}

/// With `stdout_flow`: stops reading stdout when the capture has no room for one more burst.
fn flow_check(self: *Child) void {
    if (!self.stdout_flow or self.stdout_paused or !self.stdout.open) return;
    if (self.stdout.max - self.stdout.data.items.len >= STDOUT_BURST_MAX) return;
    Os.pause_stdout(self);
    self.stdout_paused = true;
}

/// Drops the first `n` kept stdout bytes, which the owner has consumed. A paused stdout
/// with room for a burst again is read again.
pub fn take_stdout(self: *Child, n: usize) void {
    const data = &self.stdout.data;
    assert(n <= data.items.len);
    const rest = data.items.len - n;
    @memmove(data.items[0..rest], data.items[n..]);
    data.shrinkRetainingCapacity(rest);
    if (self.stdout_paused and self.stdout.max - rest >= STDOUT_BURST_MAX) {
        // A resume that fails ends the stream; either way the stream is no longer paused.
        if (self.stdout.open) Os.resume_stdout(self);
        self.stdout_paused = false;
    }
}

/// Asks the whole group to stop (SIGTERM), then kills it after `grace_ns`. On Windows the
/// job ends at once: a console-less child has no stop request to receive.
pub fn cancel(self: *Child, grace_ns: u64) void {
    if (self.end != null or self.killed) return;
    self.killed = true;
    if (Os.request_stop(self)) {
        // With no timer the group is killed at once below.
        self.grace_timer = self.loop.timer_after(
            grace_ns,
            self.token_base + PART_GRACE,
        ) catch |err| timer: {
            std.log.debug("child: grace timer: {t}", .{err});
            break :timer null;
        };
        if (self.grace_timer != null) return;
    }
    Os.kill_group(self);
}

/// Kills the whole group or job at once.
pub fn kill(self: *Child) void {
    if (self.end != null) return;
    self.killed = true;
    Os.kill_group(self);
}

/// A child that is still running is killed and reaped here, so no process is left.
pub fn deinit(self: *Child) void {
    if (self.grace_timer) |timer| _ = self.loop.timer_cancel(timer) catch unreachable;
    Os.release(self);
    self.stdout.data.deinit(self.gpa);
    self.stderr.data.deinit(self.gpa);
    self.* = undefined;
}

/// What `run` returns. The caller frees it with `deinit`.
pub const Output = struct {
    end: End,
    killed: bool,
    timed_out: bool,
    stdout: []u8,
    stderr: []u8,
    stdout_total: u64,
    stderr_total: u64,

    pub fn deinit(output: *Output, gpa: std.mem.Allocator) void {
        gpa.free(output.stdout);
        gpa.free(output.stderr);
        output.* = undefined;
    }
};

pub const RunError = error{ LoopExists, SystemResources, OutOfMemory };

/// Runs one program to its end on a private loop. The calling thread must not own a loop:
/// a loop thread starts a `Child` on its own loop instead. `timeout_ns` kills the group.
pub fn run(
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    options: Options,
    timeout_ns: ?u64,
) RunError!Output {
    return run_controlled(gpa, io, clock, options, timeout_ns, null);
}

/// Like `run`, but also kills the process group when `stop` is set. The caller
/// owns the flag until this call returns and the process has been reaped.
pub fn run_controlled(
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    options: Options,
    timeout_ns: ?u64,
    stop: ?*const std.atomic.Value(bool),
) RunError!Output {
    const TOKEN_TIMEOUT: Token = TOKEN_SPAN;
    const STOP_POLL_NS = 50 * std.time.ns_per_ms;
    var loop = try Loop.init(gpa, io, clock, .{ .post_max = 16 });
    defer loop.deinit();
    var child: Child = undefined;
    child.start(gpa, &loop, options, 0);
    defer child.deinit();
    var timed_out = false;
    if (timeout_ns) |ns| {
        if (!child.done())
            _ = loop.timer_after(ns, TOKEN_TIMEOUT) catch return error.SystemResources;
    }
    var events: [16]Event = undefined;
    while (!child.done()) {
        var wait_ns: ?u64 = null;
        if (!child.killed) {
            if (stop) |flag| {
                if (flag.load(.acquire)) child.kill() else wait_ns = STOP_POLL_NS;
            }
        }
        const ready = loop.wait(&events, wait_ns) catch |err| switch (err) {
            error.WrongThread => unreachable,
            error.SystemResources => return error.SystemResources,
        };
        for (ready) |ev| {
            if (child.owns(ev.token)) {
                child.handle(ev);
            } else if (ev.token == TOKEN_TIMEOUT and !child.done()) {
                timed_out = true;
                child.kill();
            }
        }
    }
    const stdout = try gpa.dupe(u8, child.stdout.data.items);
    errdefer gpa.free(stdout);
    const stderr = try gpa.dupe(u8, child.stderr.data.items);
    return .{
        .end = child.end.?,
        .killed = child.killed,
        .timed_out = timed_out,
        .stdout = stdout,
        .stderr = stderr,
        .stdout_total = child.stdout.total,
        .stderr_total = child.stderr.total,
    };
}

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;

fn run_for_test(options: Options, timeout_ns: ?u64) !Output {
    var system: SystemClock = .init(testing.io);
    return run(testing.allocator, testing.io, system.clock(), options, timeout_ns);
}

const TEST_ENV = [_][]const u8{"PATH=/usr/bin:/bin"};

/// A process that is gone answers kill(pid, 0) with ESRCH. An orphan is reaped by init
/// shortly after it dies, so this waits up to 2 s.
fn expect_process_gone(pid: std.c.pid_t) !void {
    var tries: u32 = 0;
    while (tries < 200) : (tries += 1) {
        if (std.c.kill(pid, @fromBackingInt(0)) < 0) return;
        try testing.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.ProcessStillAlive;
}

fn first_line_pid(text: []const u8) !std.c.pid_t {
    const end = std.mem.findScalar(u8, text, '\n') orelse return error.NoPid;
    return std.fmt.parseInt(std.c.pid_t, text[0..end], 10);
}

// no reference test: the reference starts a session child on the accepting thread.
test "process child: a launched child does not hold an accepted client socket" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const c = std.c;
    const sockets = @import("../loop/unix_socket.zig");
    const fd = @import("../loop/fd.zig");
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [128]u8 = undefined;
    const path = try std.mem.print(&path_buffer, ".zig-cache/tmp/{s}/s.sock", .{tmp.sub_path});
    const listener = try sockets.listen(path);
    defer fd.close(listener);
    const peer = try sockets.connect(path);
    defer fd.close(peer);
    var accepted = (try sockets.accept(listener)) orelse return error.NoAcceptedSocket;
    defer if (accepted >= 0) fd.close(accepted);
    const flags = c.fcntl(accepted, c.F.GETFD);
    try testing.expect(flags >= 0);
    try testing.expect(flags & c.FD_CLOEXEC != 0);

    const gate = try fd.stream_pair();
    defer fd.close_pair(gate);
    var clock: SystemClock = .init(io);
    var loop = try Loop.init(gpa, io, clock.clock(), .{});
    defer loop.deinit();
    const pid = spawn_stdio(gpa, .{
        .argv = &.{"/bin/cat"},
        .env = &TEST_ENV,
        .stdio = .{ .in_out = gate[1] },
    }) orelse return error.ChildDidNotStart;
    var child: Child = undefined;
    child.adopt_stdio(gpa, &loop, 1, pid);
    defer child.deinit();
    try testing.expect(child.end == null);

    fd.close(accepted);
    accepted = -1;
    const timeout_ms: c_int = 5000;
    var poll_fd: [1]c.pollfd = .{.{ .fd = peer, .events = c.POLL.IN, .revents = 0 }};
    try testing.expectEqual(1, c.poll(&poll_fd, 1, timeout_ms));
    var byte: [1]u8 = undefined;
    try testing.expectEqual(0, c.read(peer, &byte, byte.len));

    // The child still has its own stream, so EOF did not come from its exit.
    try testing.expectEqual(1, c.write(gate[0], "x", 1));
    poll_fd[0] = .{ .fd = gate[0], .events = c.POLL.IN, .revents = 0 };
    try testing.expectEqual(1, c.poll(&poll_fd, 1, timeout_ms));
    try testing.expectEqual(1, c.read(gate[0], &byte, byte.len));
    try testing.expectEqualStrings("x", &byte);
}

test "process child: exit code, success and output" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{ "sh", "-c", "echo out; echo err >&2; exit 3" }, .env = &TEST_ENV },
        null,
    );
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 3 }, output.end);
    try testing.expect(!output.end.success());
    try testing.expect(!output.killed);
    try testing.expectEqualStrings("out\n", output.stdout);
    try testing.expectEqualStrings("err\n", output.stderr);
}

test "process child: the limits bind the child and what it starts" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    // A write past the file size bound fails (SIGXFSZ ends `head`); a smaller one passes.
    const script =
        "cd \"$1\" && head -c 4096 /dev/zero > small && head -c 2000000 /dev/zero > big; echo $?";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &path_buffer);
    var output = try run_for_test(.{
        .argv = &.{ "/bin/sh", "-c", script, "sh", path_buffer[0..length] },
        .env = &TEST_ENV,
        .limits = .{ .file_size_bytes = 1 << 20 },
    }, null);
    defer output.deinit(testing.allocator);
    try testing.expect(output.end.success());
    try testing.expect(!std.mem.eql(u8, "0\n", output.stdout));
    const small = try tmp.dir.statFile(testing.io, "small", .{});
    try testing.expectEqual(@as(u64, 4096), small.size);
    const big = try tmp.dir.statFile(testing.io, "big", .{});
    try testing.expect(big.size <= 1 << 20);
}

test "process child: a signal is an end of its own, not an exit code" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{ "/bin/sh", "-c", "kill -9 $$" }, .env = &TEST_ENV },
        null,
    );
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .signaled = 9 }, output.end);
    try testing.expect(!output.end.success());
}

test "process child: a failed start is never an exit code" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var missing = try run_for_test(.{ .argv = &.{"/nonexistent/program"}, .env = &TEST_ENV }, null);
    defer missing.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.not_found, missing.end.failed_start.reason);
    try testing.expect(!missing.end.success());

    var not_in_path = try run_for_test(
        .{ .argv = &.{"ymir-no-such-program"}, .env = &TEST_ENV },
        null,
    );
    defer not_in_path.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.not_found, not_in_path.end.failed_start.reason);

    var not_executable = try run_for_test(.{ .argv = &.{"/etc/hosts"}, .env = &TEST_ENV }, null);
    defer not_executable.deinit(testing.allocator);
    try testing.expectEqual(
        StartFailure.Reason.access_denied,
        not_executable.end.failed_start.reason,
    );

    var bad_cwd = try run_for_test(
        .{ .argv = &.{"/bin/pwd"}, .env = &TEST_ENV, .cwd = "/nonexistent" },
        null,
    );
    defer bad_cwd.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.not_found, bad_cwd.end.failed_start.reason);

    var zero_byte = try run_for_test(
        .{ .argv = &.{ "/bin/echo", "a\x00b" }, .env = &TEST_ENV },
        null,
    );
    defer zero_byte.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.bad_argument, zero_byte.end.failed_start.reason);

    var empty = try run_for_test(.{ .argv = &.{}, .env = &TEST_ENV }, null);
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.bad_argument, empty.end.failed_start.reason);
}

test "process child: the child gets exactly the given environment and folder" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var env = try run_for_test(
        .{ .argv = &.{"/usr/bin/env"}, .env = &.{ "A=1", "B=two words" } },
        null,
    );
    defer env.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, env.end);
    try testing.expectEqualStrings("A=1\nB=two words\n", env.stdout);

    var cwd = try run_for_test(.{ .argv = &.{"/bin/pwd"}, .env = &TEST_ENV, .cwd = "/" }, null);
    defer cwd.deinit(testing.allocator);
    try testing.expectEqualStrings("/\n", cwd.stdout);
}

test "process child: the child reads the given stdin bytes, then the end of the stream" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{"/bin/cat"}, .env = &TEST_ENV, .stdin = "line 1\nline 2\n" },
        null,
    );
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, output.end);
    try testing.expectEqualStrings("line 1\nline 2\n", output.stdout);

    const too_big = try testing.allocator.alloc(u8, STDIN_MAX + 1);
    defer testing.allocator.free(too_big);
    @memset(too_big, 'x');
    var refused = try run_for_test(
        .{ .argv = &.{"/bin/cat"}, .env = &TEST_ENV, .stdin = too_big },
        null,
    );
    defer refused.deinit(testing.allocator);
    try testing.expectEqual(StartFailure.Reason.bad_argument, refused.end.failed_start.reason);
}

test "process child: capture stops at its bound and counts the rest" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(.{
        .argv = &.{ "/bin/dd", "if=/dev/zero", "bs=1000", "count=100" },
        .env = &TEST_ENV,
        .capture_max = 4096,
    }, null);
    defer output.deinit(testing.allocator);
    try testing.expectEqual(End{ .exited = 0 }, output.end);
    try testing.expectEqual(@as(usize, 4096), output.stdout.len);
    try testing.expectEqual(@as(u64, 100_000), output.stdout_total);
}

test "process child: the run timeout kills the group" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var output = try run_for_test(
        .{ .argv = &.{ "/bin/sleep", "10" }, .env = &TEST_ENV },
        50 * std.time.ns_per_ms,
    );
    defer output.deinit(testing.allocator);
    try testing.expect(output.timed_out);
    try testing.expect(output.killed);
    try testing.expectEqual(End{ .signaled = 9 }, output.end);
}

/// Starts `argv` on a loop, waits for the first stdout line (a pid), then calls `stop`.
fn run_and_stop(
    argv: []const []const u8,
    grace_ns: u64,
) !struct { end: End, killed: bool, grandchild: std.c.pid_t, pid: std.c.pid_t } {
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    child.start(testing.allocator, &loop, .{ .argv = argv, .env = &TEST_ENV }, 10);
    defer child.deinit();
    var events: [8]Event = undefined;
    var cancelled = false;
    var rounds: u32 = 0;
    while (!child.done() and rounds < 1000) : (rounds += 1) {
        for (try loop.wait(&events, 5 * std.time.ns_per_s)) |ev| child.handle(ev);
        if (!cancelled and std.mem.findScalar(u8, child.stdout.data.items, '\n') != null) {
            child.cancel(grace_ns);
            cancelled = true;
        }
    }
    try testing.expect(child.done());
    return .{
        .end = child.end.?,
        .killed = child.killed,
        .grandchild = try first_line_pid(child.stdout.data.items),
        .pid = child.os.pid,
    };
}

test "process child: cancel ends the whole group" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const result = try run_and_stop(
        &.{ "/bin/sh", "-c", "sleep 100 & echo $!; wait" },
        std.time.ns_per_s,
    );
    try testing.expectEqual(End{ .signaled = 15 }, result.end);
    try testing.expect(result.killed);
    try expect_process_gone(result.grandchild);
}

test "process child: a group that ignores the stop request is killed after the grace" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    const result = try run_and_stop(
        &.{ "/bin/sh", "-c", "trap '' TERM; sleep 100 & echo $!; wait" },
        100 * std.time.ns_per_ms,
    );
    try testing.expectEqual(End{ .signaled = 9 }, result.end);
    try expect_process_gone(result.grandchild);
}

test "process child: no zombie after reap, and nothing left in the group" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    // The program exits at once and leaves a background child in its group.
    child.start(
        testing.allocator,
        &loop,
        .{ .argv = &.{ "/bin/sh", "-c", "sleep 100 & echo $!" }, .env = &TEST_ENV },
        0,
    );
    defer child.deinit();
    var events: [8]Event = undefined;
    var rounds: u32 = 0;
    while (!child.done() and rounds < 1000) : (rounds += 1) {
        for (try loop.wait(&events, 5 * std.time.ns_per_s)) |ev| child.handle(ev);
    }
    try testing.expectEqual(End{ .exited = 0 }, child.end.?);
    var status: c_int = 0;
    try testing.expectEqual(
        @as(std.c.pid_t, -1),
        std.c.waitpid(child.os.pid, &status, std.c.W.NOHANG),
    );
    try testing.expectEqual(std.c.E.CHILD, std.c.errno(@as(c_int, -1)));
    try expect_process_gone(child.os.pid);
    try expect_process_gone(try first_line_pid(child.stdout.data.items));
}

test "process child: deinit of a running child kills and reaps it" {
    // skip: requires POSIX (not supported on Windows).
    if (IS_WINDOWS) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var loop = try Loop.init(testing.allocator, testing.io, system.clock(), .{});
    defer loop.deinit();
    var child: Child = undefined;
    child.start(
        testing.allocator,
        &loop,
        .{ .argv = &.{ "/bin/sleep", "100" }, .env = &TEST_ENV },
        0,
    );
    try testing.expect(child.end == null);
    const pid = child.os.pid;
    child.deinit();
    try expect_process_gone(pid);
}
