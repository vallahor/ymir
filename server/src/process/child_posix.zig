//! POSIX part of the child process wrapper: fork and execve, a new session (which is also a
//! new process group, with no controlling terminal), pipes for stdin, stdout and stderr, and a
//! close-on-exec pipe that carries the errno of a failed execve back to the parent.

const std = @import("std");
const c = std.c;
const posix = std.posix;
const child_module = @import("child.zig");
const Child = child_module;
const Capture = child_module.Capture;
const Options = child_module.Options;
const StartFailure = child_module.StartFailure;
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;
const fd_module = @import("../loop/fd.zig");

const PATH_DEFAULT = "/usr/bin:/bin";
const PATH_ENTRIES_MAX = 1024;
/// Reads per readiness event, so one busy stream cannot hold the loop.
const READS_PER_EVENT = 16;
const READ_CHUNK = 16 * 1024;
pub const STDOUT_BURST_MAX: u32 = READS_PER_EVENT * READ_CHUNK;
const X_OK: c_uint = 1;

pub const State = struct {
    pid: c.pid_t = 0,
    stdout_fd: c.fd_t = -1,
    stderr_fd: c.fd_t = -1,
    watch: ?Loop.ProcessWatch = null,
    reaped: bool = true,
    keep_group: bool = false,
    keep_session: bool = false,
};

fn errno_now() c.E {
    return @fromBackingInt(@as(u16, @intCast(c._errno().*)));
}

fn failure_from_errno(code: c.E) StartFailure {
    const reason: StartFailure.Reason = switch (code) {
        .NOENT, .NOTDIR => .not_found,
        .ACCES, .PERM => .access_denied,
        .NOEXEC => .not_executable,
        .@"2BIG", .NAMETOOLONG => .bad_argument,
        else => .system_resources,
    };
    return .{ .reason = reason, .code = @backingInt(code) };
}

fn system_failure() StartFailure {
    return .{ .reason = .system_resources, .code = 0 };
}

/// The program path: argv[0] as given when it holds a slash, else the first executable
/// match in the PATH of the child's environment. Empty PATH entries (the current folder)
/// are skipped.
fn resolve(
    arena: std.mem.Allocator,
    name: []const u8,
    env: []const []const u8,
) error{ OutOfMemory, NotFound }![:0]const u8 {
    if (std.mem.findScalar(u8, name, '/') != null) return arena.dupeSentinel(u8, name, 0);
    var path_value: []const u8 = PATH_DEFAULT;
    for (env) |entry| {
        if (std.mem.startsWith(u8, entry, "PATH=")) path_value = entry["PATH=".len..];
    }
    var entries = std.mem.splitScalar(u8, path_value, ':');
    var count: u32 = 0;
    while (entries.next()) |dir| : (count += 1) {
        if (count >= PATH_ENTRIES_MAX) break;
        if (dir.len == 0) continue;
        const candidate = try arena.printSentinel("{s}/{s}", .{ dir, name }, 0);
        if (c.access(candidate, X_OK) == 0) return candidate;
    }
    return error.NotFound;
}

fn strings_z(
    arena: std.mem.Allocator,
    items: []const []const u8,
) error{ OutOfMemory, ZeroByte }![:null]?[*:0]const u8 {
    const out = try arena.allocSentinel(?[*:0]const u8, items.len, null);
    for (items, out) |item, *slot| {
        if (std.mem.findScalar(u8, item, 0) != null) return error.ZeroByte;
        slot.* = try arena.dupeSentinel(u8, item, 0);
    }
    return out;
}

pub fn start(child: *Child, options: Options) ?StartFailure {
    var arena_state: std.heap.ArenaAllocator = .init(child.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = strings_z(arena, options.argv) catch |err| return switch (err) {
        error.ZeroByte => .{ .reason = .bad_argument, .code = 0 },
        error.OutOfMemory => system_failure(),
    };
    const envp = strings_z(arena, options.env) catch |err| return switch (err) {
        error.ZeroByte => .{ .reason = .bad_argument, .code = 0 },
        error.OutOfMemory => system_failure(),
    };
    const path = resolve(arena, options.argv[0], options.env) catch |err| return switch (err) {
        error.NotFound => failure_from_errno(.NOENT),
        error.OutOfMemory => system_failure(),
    };
    const cwd: ?[*:0]const u8 = if (options.cwd) |dir|
        (arena.dupeSentinel(u8, dir, 0) catch return system_failure())
    else
        null;

    const devnull = c.open("/dev/null", .{ .CLOEXEC = true });
    if (devnull < 0) return failure_from_errno(errno_now());
    defer fd_module.close(devnull);
    if (options.stdio) |stdio| return start_with_stdio(
        child,
        path,
        argv,
        envp,
        cwd,
        stdio.in_out,
        stdio.err orelse devnull,
        stdio.fd3 orelse -1,
        options.limits,
    );
    const input: c.fd_t = if (options.stdin.len > 0)
        (input_pipe(options.stdin) catch |err| switch (err) {
            error.SystemResources => return system_failure(),
        })
    else
        devnull;
    defer if (input != devnull) fd_module.close(input);
    const out = fd_module.pipe_cloexec() catch return failure_from_errno(errno_now());
    const err_pipe = fd_module.pipe_cloexec() catch {
        fd_module.close_pair(out);
        return failure_from_errno(errno_now());
    };

    if (can_use_posix_spawn(input, out[1], err_pipe[1], -1, options.limits)) {
        const spawned = spawn_fast(path, argv, envp, cwd, input, out[1], err_pipe[1], -1);
        fd_module.close(out[1]);
        fd_module.close(err_pipe[1]);
        const pid = switch (spawned) {
            .pid => |p| p,
            .failed => |fail| {
                fd_module.close(out[0]);
                fd_module.close(err_pipe[0]);
                return fail;
            },
        };
        child.os = .{ .pid = pid, .stdout_fd = out[0], .stderr_fd = err_pipe[0], .reaped = false };
    } else {
        const report = fd_module.pipe_cloexec() catch {
            fd_module.close_pair(out);
            fd_module.close_pair(err_pipe);
            return failure_from_errno(errno_now());
        };

        const pid = fd_module.fork();
        if (pid == 0) exec_in_child(
            path,
            argv,
            envp,
            cwd,
            input,
            out[1],
            err_pipe[1],
            -1,
            report[1],
            options.limits,
        );
        fd_module.close(out[1]);
        fd_module.close(err_pipe[1]);
        fd_module.close(report[1]);
        if (pid < 0) {
            const code = errno_now();
            fd_module.close(out[0]);
            fd_module.close(err_pipe[0]);
            fd_module.close(report[0]);
            return failure_from_errno(code);
        }

        const failed = read_report(report[0]);
        fd_module.close(report[0]);
        child.os = .{ .pid = pid, .stdout_fd = out[0], .stderr_fd = err_pipe[0], .reaped = false };
        if (failed) |code| {
            reap_blocking(child);
            close_streams(child);
            return failure_from_errno(code);
        }
    }

    child.stdout.open = true;
    child.stderr.open = true;
    if (register(child)) |_| {} else |_| {
        kill_group(child);
        reap_blocking(child);
        close_streams(child);
        return system_failure();
    }
    return null;
}

/// A pipe that already holds `bytes` and whose write end is closed: the read end.
/// The bytes fit in the pipe buffer (`child.STDIN_MAX`), so the non-blocking write takes them
/// all at once; a short write fails the start instead of waiting.
fn input_pipe(bytes: []const u8) error{SystemResources}!c.fd_t {
    std.debug.assert(bytes.len <= child_module.STDIN_MAX);
    const fds = try fd_module.pipe_cloexec();
    defer fd_module.close(fds[1]);
    errdefer fd_module.close(fds[0]);
    try fd_module.set_nonblock(fds[1]);
    var written: usize = 0;
    var attempts: u32 = 0;
    while (written < bytes.len and attempts < 64) : (attempts += 1) {
        const n = c.write(fds[1], bytes[written..].ptr, bytes.len - written);
        if (n > 0) {
            written += @intCast(n);
            continue;
        }
        if (n < 0 and errno_now() == .INTR) continue;
        break;
    }
    if (written < bytes.len) return error.SystemResources;
    return fds[0];
}

/// Reads the errno of a failed execve from the report pipe; null when the execve succeeded.
fn read_report(report_fd: c.fd_t) ?c.E {
    var code_bytes: [4]u8 = undefined;
    var got: usize = 0;
    while (got < code_bytes.len) {
        const n = c.read(report_fd, code_bytes[got..].ptr, code_bytes.len - got);
        if (n == 0) break;
        if (n < 0) {
            if (errno_now() == .INTR) continue;
            break;
        }
        got += @intCast(n);
    }
    if (got < code_bytes.len) return null;
    const code: u32 = @bitCast(code_bytes);
    return @fromBackingInt(@as(u16, @intCast(code)));
}

/// The start with caller-owned standard streams. The wait right stays unwatched.
fn start_with_stdio(
    child: *Child,
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    in_out: c.fd_t,
    err_fd: c.fd_t,
    fd3: c.fd_t,
    limits: child_module.Limits,
) ?StartFailure {
    if (can_use_posix_spawn(in_out, in_out, err_fd, fd3, limits)) {
        const pid = switch (spawn_fast(path, argv, envp, cwd, in_out, in_out, err_fd, fd3)) {
            .pid => |p| p,
            .failed => |fail| return fail,
        };
        child.os = .{ .pid = pid, .reaped = false };
        return null;
    }
    const report = fd_module.pipe_cloexec() catch return failure_from_errno(errno_now());
    const pid = fd_module.fork();
    if (pid == 0)
        exec_in_child(path, argv, envp, cwd, in_out, in_out, err_fd, fd3, report[1], limits);
    fd_module.close(report[1]);
    if (pid < 0) {
        const code = errno_now();
        fd_module.close(report[0]);
        return failure_from_errno(code);
    }
    const failed = read_report(report[0]);
    fd_module.close(report[0]);
    child.os = .{ .pid = pid, .reaped = false };
    if (failed) |code| {
        reap_blocking(child);
        return failure_from_errno(code);
    }
    return null;
}

/// Attaches a child without captured streams to its owner's loop.
pub fn watch_stdio(child: *Child) ?StartFailure {
    std.debug.assert(!child.os.reaped);
    std.debug.assert(child.os.watch == null);
    child.os.watch = child.loop.watch_process(
        child.os.pid,
        child.token_base + child_module.PART_EXIT,
    ) catch {
        kill_group(child);
        reap_blocking(child);
        return system_failure();
    };
    return null;
}

fn register(child: *Child) !void {
    try fd_module.set_nonblock(child.os.stdout_fd);
    try fd_module.set_nonblock(child.os.stderr_fd);
    const base = child.token_base;
    try child.loop.watch_fd(child.os.stdout_fd, .{ .read = true }, base + child_module.PART_STDOUT);
    try child.loop.watch_fd(child.os.stderr_fd, .{ .read = true }, base + child_module.PART_STDERR);
    child.os.watch = try child.loop.watch_process(child.os.pid, base + child_module.PART_EXIT);
}

/// Runs in the forked child: only async-signal-safe calls until execve.
fn exec_in_child(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    stdin_fd: c.fd_t,
    stdout_fd: c.fd_t,
    stderr_fd: c.fd_t,
    /// -1: the program gets no fd 3.
    fd3: c.fd_t,
    report_fd: c.fd_t,
    limits: child_module.Limits,
) noreturn {
    // A new session: own process group, no controlling terminal.
    if (c.setsid() < 0) report_and_exit(report_fd);
    if (limits.file_size_bytes != 0) set_limit(.FSIZE, limits.file_size_bytes, report_fd);
    if (limits.cpu_seconds != 0) set_limit(.CPU, limits.cpu_seconds, report_fd);
    if (limits.processes != 0) set_limit(.NPROC, limits.processes, report_fd);
    if (limits.memory_bytes != 0) set_limit(c.rlimit_resource.AS, limits.memory_bytes, report_fd);
    if (c.dup2(stdin_fd, 0) < 0) report_and_exit(report_fd);
    if (c.dup2(stdout_fd, 1) < 0) report_and_exit(report_fd);
    if (c.dup2(stderr_fd, 2) < 0) report_and_exit(report_fd);
    if (fd3 == 3) {
        // dup2 onto itself keeps close-on-exec: clear it so the program keeps the fd.
        if (c.fcntl(3, c.F.SETFD, @as(c_int, 0)) < 0) report_and_exit(report_fd);
    } else if (fd3 >= 0) {
        if (c.dup2(fd3, 3) < 0) report_and_exit(report_fd);
    }
    if (cwd) |dir| {
        if (c.chdir(dir) < 0) report_and_exit(report_fd);
    }
    // The server may ignore SIGPIPE or block signals; the program starts with the defaults.
    const default_action: posix.Sigaction = .{
        .handler = .{ .handler = posix.SIG.DFL },
        .mask = std.mem.zeroes(posix.sigset_t),
        .flags = 0,
    };
    posix.sigaction(.PIPE, &default_action, null);
    const empty = std.mem.zeroes(c.sigset_t);
    _ = c.sigprocmask(c.SIG.SETMASK, &empty, null);
    _ = c.execve(path, argv, envp);
    report_and_exit(report_fd);
}

const SpawnResult = union(enum) {
    pid: c.pid_t,
    failed: StartFailure,
};

fn has_limits(limits: child_module.Limits) bool {
    return limits.file_size_bytes != 0 or
        limits.cpu_seconds != 0 or
        limits.processes != 0 or
        limits.memory_bytes != 0;
}

/// Fast `posix_spawnp` path avoids `fork()` page-table copy overhead on large multithreaded
/// processes whenever no `setrlimit` hooks or low-fd aliasing (`0..3`) require `fork()`.
fn can_use_posix_spawn(
    stdin_fd: c.fd_t,
    stdout_fd: c.fd_t,
    stderr_fd: c.fd_t,
    fd3: c.fd_t,
    limits: child_module.Limits,
) bool {
    if (comptime os_tag != .macos) return false;
    if (has_limits(limits)) return false;
    if (stdin_fd <= 2 or stdout_fd <= 2 or stderr_fd <= 2) return false;
    if (fd3 >= 0 and fd3 <= 3) return false;
    return true;
}

fn failure_from_spawn_rc(rc: c_int) StartFailure {
    if (rc > 0 and rc <= std.math.maxInt(u16)) {
        return failure_from_errno(@fromBackingInt(@as(u16, @intCast(rc))));
    }
    return system_failure();
}

const darwin_spawn = if (os_tag == .macos) struct {
    extern "c" fn posix_spawnattr_setsigdefault(
        attr: *c.posix_spawnattr_t,
        sigdefault: *const c.sigset_t,
    ) c_int;
    extern "c" fn posix_spawnattr_setsigmask(
        attr: *c.posix_spawnattr_t,
        sigmask: *const c.sigset_t,
    ) c_int;

    fn run(
        path: [*:0]const u8,
        argv: [*:null]const ?[*:0]const u8,
        envp: [*:null]const ?[*:0]const u8,
        cwd: ?[*:0]const u8,
        stdin_fd: c.fd_t,
        stdout_fd: c.fd_t,
        stderr_fd: c.fd_t,
        fd3: c.fd_t,
    ) SpawnResult {
        var attr: c.posix_spawnattr_t = undefined;
        const attr_rc = c.posix_spawnattr_init(&attr);
        if (attr_rc != 0) return .{ .failed = failure_from_spawn_rc(attr_rc) };
        defer _ = c.posix_spawnattr_destroy(&attr);

        var actions: c.posix_spawn_file_actions_t = undefined;
        const act_rc = c.posix_spawn_file_actions_init(&actions);
        if (act_rc != 0) return .{ .failed = failure_from_spawn_rc(act_rc) };
        defer _ = c.posix_spawn_file_actions_destroy(&actions);

        const flags: c.POSIX_SPAWN = .{
            .SETSID = true,
            .SETSIGDEF = true,
            .SETSIGMASK = true,
            .CLOEXEC_DEFAULT = true,
        };
        const flag_rc = c.posix_spawnattr_setflags(&attr, flags);
        if (flag_rc != 0) return .{ .failed = failure_from_spawn_rc(flag_rc) };

        const sigdef: c.sigset_t = @as(c.sigset_t, 1) << (@backingInt(c.SIG.PIPE) - 1);
        const sigdef_rc = posix_spawnattr_setsigdefault(&attr, &sigdef);
        if (sigdef_rc != 0) return .{ .failed = failure_from_spawn_rc(sigdef_rc) };

        const empty_mask = std.mem.zeroes(c.sigset_t);
        const mask_rc = posix_spawnattr_setsigmask(&attr, &empty_mask);
        if (mask_rc != 0) return .{ .failed = failure_from_spawn_rc(mask_rc) };

        const dup0_rc = c.posix_spawn_file_actions_adddup2(&actions, stdin_fd, 0);
        if (dup0_rc != 0) return .{ .failed = failure_from_spawn_rc(dup0_rc) };
        const dup1_rc = c.posix_spawn_file_actions_adddup2(&actions, stdout_fd, 1);
        if (dup1_rc != 0) return .{ .failed = failure_from_spawn_rc(dup1_rc) };
        const dup2_rc = c.posix_spawn_file_actions_adddup2(&actions, stderr_fd, 2);
        if (dup2_rc != 0) return .{ .failed = failure_from_spawn_rc(dup2_rc) };
        if (fd3 >= 0) {
            const dup3_rc = c.posix_spawn_file_actions_adddup2(&actions, fd3, 3);
            if (dup3_rc != 0) return .{ .failed = failure_from_spawn_rc(dup3_rc) };
        }
        if (cwd) |dir| {
            const chdir_rc = c.posix_spawn_file_actions_addchdir_np(&actions, dir);
            if (chdir_rc != 0) return .{ .failed = failure_from_spawn_rc(chdir_rc) };
        }

        var pid: c.pid_t = 0;
        fd_module.lock_inheritance();
        const spawn_rc = c.posix_spawnp(&pid, path, &actions, &attr, argv, envp);
        fd_module.unlock_inheritance();
        if (spawn_rc != 0) return .{ .failed = failure_from_spawn_rc(spawn_rc) };
        return .{ .pid = pid };
    }
} else struct {};

fn spawn_fast(
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    cwd: ?[*:0]const u8,
    stdin_fd: c.fd_t,
    stdout_fd: c.fd_t,
    stderr_fd: c.fd_t,
    fd3: c.fd_t,
) SpawnResult {
    if (comptime os_tag == .macos) {
        return darwin_spawn.run(path, argv, envp, cwd, stdin_fd, stdout_fd, stderr_fd, fd3);
    }
    unreachable;
}

/// Sets the soft and hard bound of one resource; a refused bound fails the start, so a child
/// never runs without the bound it was given.
fn set_limit(resource: c.rlimit_resource, value: u64, report_fd: c.fd_t) void {
    const bound: c.rlimit = .{ .cur = value, .max = value };
    if (c.setrlimit(resource, &bound) < 0) report_and_exit(report_fd);
}

fn report_and_exit(report_fd: c.fd_t) noreturn {
    const code: u32 = @intCast(c._errno().*);
    const bytes: [4]u8 = @bitCast(code);
    _ = c.write(report_fd, &bytes, bytes.len);
    c._exit(127);
}

pub fn on_stream(child: *Child, capture: *Capture, part: u32, ev: Event) void {
    _ = ev;
    const fd = if (part == child_module.PART_STDOUT) child.os.stdout_fd else child.os.stderr_fd;
    if (!capture.open) return;
    var buffer: [READ_CHUNK]u8 = undefined;
    var reads: u32 = 0;
    while (reads < READS_PER_EVENT) : (reads += 1) {
        const n = c.read(fd, &buffer, buffer.len);
        if (n > 0) {
            capture.append(buffer[0..@intCast(n)]);
            continue;
        }
        if (n < 0) {
            switch (errno_now()) {
                .AGAIN => return,
                .INTR => continue,
                else => {},
            }
        }
        // End of stream, or a read error that ends it.
        close_stream(child, part);
        return;
    }
}

fn close_stream(child: *Child, part: u32) void {
    const fd_slot = if (part == child_module.PART_STDOUT)
        &child.os.stdout_fd
    else
        &child.os.stderr_fd;
    const capture = if (part == child_module.PART_STDOUT) &child.stdout else &child.stderr;
    if (fd_slot.* >= 0) {
        const watched = capture.open and !(part == child_module.PART_STDOUT and
            child.stdout_paused);
        if (watched) child.loop.unwatch_fd(fd_slot.*) catch unreachable;
        fd_module.close(fd_slot.*);
        fd_slot.* = -1;
    }
    capture.open = false;
}

fn close_streams(child: *Child) void {
    close_stream(child, child_module.PART_STDOUT);
    close_stream(child, child_module.PART_STDERR);
}

/// Stops the readiness watch of stdout; the pipe keeps its bytes.
pub fn pause_stdout(child: *Child) void {
    child.loop.unwatch_fd(child.os.stdout_fd) catch unreachable;
}

/// Watches stdout again; a watch that fails ends the stream. Called while still paused.
pub fn resume_stdout(child: *Child) void {
    child.loop.watch_fd(
        child.os.stdout_fd,
        .{ .read = true },
        child.token_base + child_module.PART_STDOUT,
    ) catch
        close_stream(child, child_module.PART_STDOUT);
}

const linux = std.os.linux;
const os_tag = @import("builtin").os.tag;
extern "c" fn waitid(c_int, c_uint, *c.siginfo_t, c_int) c_int;
extern "c" fn proc_listpids(u32, u32, *anyopaque, c_int) c_int;

extern "c" fn getsid(c.pid_t) c.pid_t;

/// The unreaped leader pins the session number. Check membership just before each signal.
fn session_empty(leader: c.pid_t, sig: ?c.SIG) bool {
    if (os_tag != .macos) unreachable;
    var pids: [8192]c.pid_t = undefined;
    const bytes = proc_listpids(1, 0, &pids, @sizeOf(@TypeOf(pids)));
    if (bytes <= 0) return false;
    var empty = bytes < @sizeOf(@TypeOf(pids));
    for (pids[0..@divTrunc(@as(usize, @intCast(bytes)), @sizeOf(c.pid_t))]) |pid| {
        if (pid <= 1 or pid == leader) continue;
        if (getsid(pid) != leader) continue;
        empty = false;
        if (sig) |signal| _ = c.kill(pid, signal) else break;
    }
    return empty;
}

/// The loop thread alone holds the right to reap this leader, or holds the kernel's
/// reference to its group. Neither signal path can address a reused group number.
pub const Group = union(enum) {
    leader: c.pid_t,
    session: c.pid_t,
    descriptor: c.fd_t,

    const PIDFD_SIGNAL_PROCESS_GROUP = 1 << 2;

    fn signal_fd(fd: c.fd_t, sig: linux.SIG) linux.E {
        return linux.errno(linux.pidfd_send_signal(fd, sig, null, PIDFD_SIGNAL_PROCESS_GROUP));
    }

    pub fn empty(group: Group) bool {
        switch (group) {
            .session => |pid| return session_empty(pid, null),
            .descriptor => |fd| return if (os_tag == .linux)
                signal_fd(fd, @fromBackingInt(0)) == .SRCH
            else
                unreachable,
            .leader => |pid| {
                if (os_tag != .macos) return false;
                // Ask for two members: only the owned leader can be ignored. Errors
                // retain the pin. A final group kill precedes even the empty reap.
                var members: [2]c.pid_t = undefined;
                c._errno().* = 0;
                const bytes = proc_listpids(2, @intCast(pid), &members, @sizeOf(@TypeOf(members)));
                return (bytes == 0 and c._errno().* == 0) or
                    (bytes == @sizeOf(c.pid_t) and members[0] == pid);
            },
        }
    }

    fn signal(group: Group, sig: c.SIG) void {
        switch (group) {
            .descriptor => |fd| {
                if (os_tag != .linux) unreachable;
                _ = signal_fd(fd, sig);
            },
            .leader => |pid| _ = c.kill(-pid, sig),
            .session => |pid| _ = session_empty(pid, sig),
        }
    }

    pub fn end(group: Group, io: std.Io) bool {
        if (!group.empty()) {
            group.signal(.TERM);
            // Give the group two seconds to finish its writes before escalation.
            for (0..100) |_| {
                if (group.empty()) break;
                io.sleep(.fromMilliseconds(20), .awake) catch break;
            }
            for (0..3) |_| {
                if (group.empty()) break;
                group.signal(.KILL);
                io.sleep(.fromMilliseconds(20), .awake) catch continue;
            }
        }
        const empty_after = group.empty();
        switch (group) {
            .descriptor => |fd| fd_module.close(fd),
            .leader, .session => |pid| {
                // waitid confirmed an exited child. Only this thread can reap it.
                var status: c_int = 0;
                for (0..1000) |_| {
                    if (c.waitpid(pid, &status, 0) == pid) break;
                    if (errno_now() != .INTR) return false;
                } else return false;
            },
        }
        return empty_after;
    }
};

/// Called instead of the normal exit handler, only for an opted-in shell with external
/// stdio. On null the caller still runs the normal handler, unless we recorded the end.
pub fn take_group(child: *Child) ?Group {
    const session = os_tag == .macos and child.os.keep_session;
    if (child.os.reaped or child.end != null or (child.killed and !session)) return null;
    const pid = child.os.pid;
    const flags = switch (os_tag) {
        .macos => 0x04 | 0x20, // WEXITED | WNOWAIT
        .linux => linux.W.EXITED | linux.W.NOWAIT,
        else => return null,
    };
    var info: c.siginfo_t = undefined;
    if (waitid(1, @intCast(pid), &info, flags) < 0) {
        if (errno_now() == .CHILD) {
            // There is no longer a wait right. Do not signal this numeric pid.
            unwatch(child);
            child.os.reaped = true;
            child.end = .{ .failed_start = system_failure() };
        }
        return null;
    }
    // A fresh session keeps its wait right through EOF even on signal or core dump.
    if (info.code != 1 and !(session and (info.code == 2 or info.code == 3))) return null;
    if (os_tag == .linux) {
        if (child.os.watch) |watch| {
            // Since Linux 6.9 the pidfd can signal the group itself, even after reap.
            if (Group.signal_fd(watch.pidfd, @fromBackingInt(0)) == .SUCCESS) {
                const fd = c.fcntl(watch.pidfd, c.F.DUPFD_CLOEXEC, @as(c_int, 0));
                if (fd >= 0) {
                    reap_blocking(child);
                    return .{ .descriptor = fd };
                }
            }
        }
    }
    const status = if (os_tag == .linux) info.fields.common.second.sigchld.status else info.status;
    child.end = if (info.code == 1) .{ .exited = @intCast(status) } else .{
        .signaled = @intCast(status),
    };
    unwatch(child);
    // Move the wait right to Group. Child.release must not signal or reap again.
    child.os = .{};
    return if (session) .{ .session = pid } else .{ .leader = pid };
}

pub fn on_exit(child: *Child) void {
    if (child.os.reaped) return;
    // The program ended; whatever it left in its group would hold the pipes open and outlive
    // the call. The leader is not reaped yet, so the group id cannot belong to anyone else.
    kill_group(child);
    reap_blocking(child);
}

fn unwatch(child: *Child) void {
    if (child.os.watch) |watch| {
        child.loop.unwatch_process(watch) catch unreachable;
        child.os.watch = null;
    }
}

/// Waits for the process (it has ended or was killed) and records how it ended.
fn reap_blocking(child: *Child) void {
    if (child.os.reaped) return;
    unwatch(child);
    var status: c_int = 0;
    var attempts: u32 = 0;
    while (attempts < 1000) : (attempts += 1) {
        const rc = c.waitpid(child.os.pid, &status, 0);
        if (rc == child.os.pid) break;
        if (rc < 0 and errno_now() == .INTR) continue;
        // ECHILD: someone else reaped it; the end is unknown.
        child.os.reaped = true;
        if (child.end == null) child.end = .{ .failed_start = system_failure() };
        return;
    }
    child.os.reaped = true;
    const raw: u32 = @bitCast(status);
    if (c.W.IFEXITED(raw)) {
        child.end = .{ .exited = c.W.EXITSTATUS(raw) };
    } else if (c.W.IFSIGNALED(raw)) {
        child.end = .{ .signaled = @backingInt(c.W.TERMSIG(raw)) };
    } else {
        child.end = .{ .exited = raw };
    }
}

pub fn request_stop(child: *Child) bool {
    if (child.os.reaped) return false;
    return c.kill(-child.os.pid, .TERM) == 0;
}

pub fn kill_group(child: *Child) void {
    if (child.os.reaped) return;
    // The child still holds the wait right here, including during run teardown.
    _ = c.kill(-child.os.pid, .KILL);
    if (os_tag == .macos and child.os.keep_session) _ = session_empty(child.os.pid, .KILL);
}

pub fn release(child: *Child) void {
    if (!child.os.reaped) {
        kill_group(child);
        reap_blocking(child);
    }
    close_streams(child);
}
