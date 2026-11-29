//! Windows part of the child process wrapper: CreateProcessW with a command line built by the
//! C runtime quoting rules, an explicit environment block, a handle list that passes only the
//! three standard handles, and a job object per child, so a kill ends the whole tree. Output
//! is read with overlapped reads on named pipes, whose completions come back through the loop.

const std = @import("std");
const windows = std.os.windows;
const win32 = @import("../loop/win32.zig");
const named_pipe = @import("../loop/named_pipe.zig");
const child_module = @import("child.zig");
const Child = child_module;
const Capture = child_module.Capture;
const Options = child_module.Options;
const StartFailure = child_module.StartFailure;
const command_line = @import("command_line.zig");
const Loop = @import("../loop/loop.zig");
const Event = Loop.Event;

const READ_CHUNK = 16 * 1024;
/// A pause comes after the next read was issued, so one more chunk can land after it.
pub const STDOUT_BURST_MAX: u32 = 2 * READ_CHUNK;
const PIPE_BUFFER = 64 * 1024;
const PATH_ENTRIES_MAX = 1024;
const PATHEXT_DEFAULT = ".COM;.EXE;.BAT;.CMD";
const CMD_DEFAULT = "C:\\Windows\\System32\\cmd.exe";
/// The exit code a job kill gives every process in the job.
const KILL_EXIT_CODE: u32 = 1;

var pipe_counter: std.atomic.Value(u32) = .init(0);

pub const State = struct {
    pid: u32 = 0,
    process: ?win32.HANDLE = null,
    job: ?win32.HANDLE = null,
    pipes: [2]?win32.HANDLE = .{ null, null },
    overlapped: [2]win32.OVERLAPPED = .{ .{}, .{} },
    pending: [2]bool = .{ false, false },
    buffers: ?*[2][READ_CHUNK]u8 = null,
    watch: ?Loop.ProcessWatch = null,
    reaped: bool = true,
};

fn failure_from_code(code: win32.DWORD) StartFailure {
    const reason: StartFailure.Reason = switch (code) {
        win32.ERROR_FILE_NOT_FOUND, win32.ERROR_PATH_NOT_FOUND => .not_found,
        win32.ERROR_ACCESS_DENIED => .access_denied,
        win32.ERROR_BAD_EXE_FORMAT => .not_executable,
        else => .system_resources,
    };
    return .{ .reason = reason, .code = code };
}

fn last_failure() StartFailure {
    return failure_from_code(win32.GetLastError());
}

fn system_failure() StartFailure {
    return .{ .reason = .system_resources, .code = 0 };
}

fn env_value(env: []const []const u8, name: []const u8) ?[]const u8 {
    for (env) |entry| {
        if (entry.len > name.len and entry[name.len] == '=' and
            std.ascii.eqlIgnoreCase(entry[0..name.len], name)) return entry[name.len + 1 ..];
    }
    return null;
}

fn is_file(arena: std.mem.Allocator, path: []const u8) bool {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(arena, path) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidWtf8 => return false,
    };
    const attributes = win32.GetFileAttributesW(wide);
    if (attributes == win32.INVALID_FILE_ATTRIBUTES) return false;
    return attributes & win32.FILE_ATTRIBUTE_DIRECTORY == 0;
}

/// Tries `base` as given when it has an extension, then with each PATHEXT extension.
fn with_extensions(
    arena: std.mem.Allocator,
    base: []const u8,
    pathext: []const u8,
) error{OutOfMemory}!?[]const u8 {
    if (std.fs.path.extension(base).len > 0 and is_file(arena, base)) return base;
    var extensions = std.mem.splitScalar(u8, pathext, ';');
    var count: u32 = 0;
    while (extensions.next()) |extension| : (count += 1) {
        if (count >= PATH_ENTRIES_MAX) break;
        if (extension.len == 0) continue;
        const candidate = try std.mem.concat(arena, u8, &.{ base, extension });
        if (is_file(arena, candidate)) return candidate;
    }
    return null;
}

/// The program path from the server's own search of PATH and PATHEXT. The current folder is
/// never searched (CreateProcessW would search it first).
fn resolve(
    arena: std.mem.Allocator,
    name: []const u8,
    env: []const []const u8,
) error{ OutOfMemory, NotFound }![]const u8 {
    const pathext = env_value(env, "PATHEXT") orelse PATHEXT_DEFAULT;
    if (std.mem.findAny(u8, name, "\\/:") != null) {
        return (try with_extensions(arena, name, pathext)) orelse error.NotFound;
    }
    const path_value = env_value(env, "PATH") orelse return error.NotFound;
    var entries = std.mem.splitScalar(u8, path_value, ';');
    var count: u32 = 0;
    while (entries.next()) |dir| : (count += 1) {
        if (count >= PATH_ENTRIES_MAX) break;
        if (dir.len == 0) continue;
        const base = try std.mem.concat(arena, u8, &.{ dir, "\\", name });
        if (try with_extensions(arena, base, pathext)) |found| return found;
    }
    return error.NotFound;
}

/// "NAME=value\0...\0\0" in UTF-16.
fn environment_block(
    arena: std.mem.Allocator,
    env: []const []const u8,
) error{ OutOfMemory, InvalidWtf8 }![:0]u16 {
    var block: std.ArrayList(u16) = .empty;
    for (env) |entry| {
        const wide = try std.unicode.wtf8ToWtf16LeAllocZ(arena, entry);
        try block.appendSlice(arena, wide);
        try block.append(arena, 0);
    }
    if (env.len == 0) try block.append(arena, 0);
    return block.toOwnedSliceSentinel(arena, 0);
}

const Prepared = struct {
    application: [:0]u16,
    command: [:0]u16,
    environment: [:0]u16,
    cwd: ?[:0]u16,
};

fn prepare(
    arena: std.mem.Allocator,
    options: Options,
) union(enum) { ok: Prepared, failed: StartFailure } {
    for (options.argv) |argument| {
        if (std.mem.findScalar(u8, argument, 0) != null)
            return .{ .failed = .{ .reason = .bad_argument, .code = 0 } };
    }
    const program = resolve(
        arena,
        options.argv[0],
        options.env,
    ) catch |err| return .{ .failed = switch (err) {
        error.NotFound => failure_from_code(win32.ERROR_FILE_NOT_FOUND),
        error.OutOfMemory => system_failure(),
    } };
    var application: []const u8 = program;
    var line: []const u8 = undefined;
    const argv = arena.alloc(
        []const u8,
        options.argv.len,
    ) catch return .{ .failed = system_failure() };
    @memcpy(argv, options.argv);
    argv[0] = program;
    if (command_line.is_batch_file(program)) {
        // cmd.exe has its own quoting: refuse any argument it could read as syntax.
        for (options.argv[1..]) |argument| {
            if (!command_line.batch_argument_is_safe(argument))
                return .{ .failed = .{ .reason = .bad_argument, .code = 0 } };
        }
        application = env_value(options.env, "ComSpec") orelse CMD_DEFAULT;
        const inner = command_line.build(arena, argv) catch return .{ .failed = system_failure() };
        line = std.mem.concat(arena, u8, &.{ "cmd.exe /d /e:off /v:off /c \"", inner, "\"" }) catch
            return .{ .failed = system_failure() };
    } else {
        line = command_line.build(arena, argv) catch return .{ .failed = system_failure() };
    }
    const prepared: Prepared = .{
        .application = std.unicode.wtf8ToWtf16LeAllocZ(
            arena,
            application,
        ) catch return .{ .failed = system_failure() },
        .command = std.unicode.wtf8ToWtf16LeAllocZ(
            arena,
            line,
        ) catch return .{ .failed = system_failure() },
        .environment = environment_block(
            arena,
            options.env,
        ) catch return .{ .failed = system_failure() },
        .cwd = if (options.cwd) |dir| (std.unicode.wtf8ToWtf16LeAllocZ(arena, dir) catch
            return .{ .failed = system_failure() }) else null,
    };
    return .{ .ok = prepared };
}

/// A named pipe whose server end (overlapped, for the loop) reads what the child writes into
/// the inheritable client end.
fn output_pipe(arena: std.mem.Allocator, part: u32) ?[2]win32.HANDLE {
    return stdio_pipe(arena, part, .output);
}

fn stdio_pipe(
    arena: std.mem.Allocator,
    part: u32,
    direction: enum { input, output },
) ?[2]win32.HANDLE {
    const number = pipe_counter.fetchAdd(1, .monotonic);
    const own_pid = windows.GetCurrentProcessId();
    const name = arena.print(
        "\\\\.\\pipe\\ymir-child-{d}-{d}-{d}",
        .{ own_pid, number, part },
    ) catch |err| switch (err) {
        error.OutOfMemory => return null,
    };
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(arena, name) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidWtf8 => return null,
    };
    var security = named_pipe.UserSecurity.init() catch return null;
    defer security.deinit();
    const server = win32.CreateNamedPipeW(
        wide,
        (if (direction == .input) win32.PIPE_ACCESS_OUTBOUND else win32.PIPE_ACCESS_INBOUND) |
            win32.FILE_FLAG_OVERLAPPED |
            win32.FILE_FLAG_FIRST_PIPE_INSTANCE,
        win32.PIPE_TYPE_BYTE | win32.PIPE_READMODE_BYTE | win32.PIPE_WAIT |
            win32.PIPE_REJECT_REMOTE_CLIENTS,
        1,
        if (direction == .input) PIPE_BUFFER else 0,
        if (direction == .output) PIPE_BUFFER else 0,
        0,
        &security.attributes,
    );
    if (server == win32.INVALID_HANDLE_VALUE) return null;
    var inherit: win32.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = 1,
    };
    const client = win32.CreateFileW(
        wide,
        if (direction == .input) win32.GENERIC_READ else win32.GENERIC_WRITE,
        0,
        &inherit,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    if (client == win32.INVALID_HANDLE_VALUE) {
        _ = win32.CloseHandle(server);
        return null;
    }
    return .{ server, client };
}

/// A named pipe that already holds `bytes`: the inheritable client end the child reads, or
/// null. The server end does not wait (PIPE_NOWAIT) and its buffer is `child.STDIN_MAX`, so a
/// short write fails the start instead of waiting. The server end closes after the write; the
/// child reads the bytes, then the end of the stream.
fn input_pipe(arena: std.mem.Allocator, bytes: []const u8) ?win32.HANDLE {
    std.debug.assert(bytes.len <= child_module.STDIN_MAX);
    const number = pipe_counter.fetchAdd(1, .monotonic);
    const own_pid = windows.GetCurrentProcessId();
    const name = arena.print(
        "\\\\.\\pipe\\ymir-child-{d}-{d}-in",
        .{ own_pid, number },
    ) catch |err| switch (err) {
        error.OutOfMemory => return null,
    };
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(arena, name) catch |err| switch (err) {
        error.OutOfMemory, error.InvalidWtf8 => return null,
    };
    var security = named_pipe.UserSecurity.init() catch return null;
    defer security.deinit();
    const server = win32.CreateNamedPipeW(
        wide,
        win32.PIPE_ACCESS_OUTBOUND | win32.FILE_FLAG_FIRST_PIPE_INSTANCE,
        win32.PIPE_TYPE_BYTE | win32.PIPE_READMODE_BYTE | win32.PIPE_NOWAIT |
            win32.PIPE_REJECT_REMOTE_CLIENTS,
        1,
        child_module.STDIN_MAX,
        0,
        0,
        &security.attributes,
    );
    if (server == win32.INVALID_HANDLE_VALUE) return null;
    defer _ = win32.CloseHandle(server);
    var inherit: win32.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = 1,
    };
    const client = win32.CreateFileW(
        wide,
        win32.GENERIC_READ,
        0,
        &inherit,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    if (client == win32.INVALID_HANDLE_VALUE) return null;
    var written: win32.DWORD = 0;
    if (win32.WriteFile(server, bytes.ptr, @intCast(bytes.len), &written, null) == 0 or
        written != bytes.len)
    {
        _ = win32.CloseHandle(client);
        return null;
    }
    return client;
}

pub fn start(child: *Child, options: Options) ?StartFailure {
    // Windows host runners use spawn_redirected instead of POSIX caller-owned streams.
    if (options.stdio != null) return .{ .reason = .bad_argument, .code = 0 };
    var arena_state: std.heap.ArenaAllocator = .init(child.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const prepared = switch (prepare(arena, options)) {
        .ok => |value| value,
        .failed => |failure| return failure,
    };

    const buffers = child.gpa.create([2][READ_CHUNK]u8) catch return system_failure();
    child.os.buffers = buffers;

    var inherit: win32.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = 1,
    };
    const nul = win32.CreateFileW(
        std.unicode.utf8ToUtf16LeStringLiteral("NUL"),
        win32.GENERIC_READ,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        &inherit,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    if (nul == win32.INVALID_HANDLE_VALUE) return last_failure();
    defer _ = win32.CloseHandle(nul);
    const input = if (options.stdin.len > 0)
        (input_pipe(arena, options.stdin) orelse return last_failure())
    else
        nul;
    defer if (input != nul) {
        _ = win32.CloseHandle(input);
    };
    const out = output_pipe(arena, 0) orelse return last_failure();
    child.os.pipes[0] = out[0];
    defer _ = win32.CloseHandle(out[1]);
    const err = output_pipe(arena, 1) orelse return last_failure();
    child.os.pipes[1] = err[0];
    defer _ = win32.CloseHandle(err[1]);

    const streams = .{ input, out[1], err[1] };
    if (create(&child.os, arena, prepared, options.limits, streams)) |failure| return failure;

    child.stdout.open = true;
    child.stderr.open = true;
    register(child) catch {
        kill_group(child);
        release(child);
        return system_failure();
    };
    return null;
}

fn create(
    state: *State,
    arena: std.mem.Allocator,
    prepared: Prepared,
    limits: child_module.Limits,
    streams: [3]win32.HANDLE,
) ?StartFailure {
    // Only the three standard handles reach the child, even when another thread spawns too.
    var handles = streams;
    var list_size: usize = 0;
    _ = win32.InitializeProcThreadAttributeList(null, 1, 0, &list_size);
    const list_memory = arena.alignedAlloc(u8, .of(usize), list_size) catch return system_failure();
    if (win32.InitializeProcThreadAttributeList(list_memory.ptr, 1, 0, &list_size) == 0)
        return last_failure();
    defer win32.DeleteProcThreadAttributeList(list_memory.ptr);
    if (win32.UpdateProcThreadAttribute(
        list_memory.ptr,
        0,
        win32.PROC_THREAD_ATTRIBUTE_HANDLE_LIST,
        &handles,
        @sizeOf(@TypeOf(handles)),
        null,
        null,
    ) == 0) {
        return last_failure();
    }

    var startup: win32.STARTUPINFOEXW = .{
        .StartupInfo = std.mem.zeroes(windows.STARTUPINFOW),
        .lpAttributeList = list_memory.ptr,
    };
    startup.StartupInfo.cb = @sizeOf(win32.STARTUPINFOEXW);
    startup.StartupInfo.dwFlags = win32.STARTF_USESTDHANDLES;
    startup.StartupInfo.hStdInput = handles[0];
    startup.StartupInfo.hStdOutput = handles[1];
    startup.StartupInfo.hStdError = handles[2];
    var info: windows.PROCESS.INFORMATION = undefined;
    const created = windows.kernel32.CreateProcessW(
        prepared.application,
        prepared.command,
        null,
        null,
        .TRUE,
        .{
            .create_suspended = true,
            .create_unicode_environment = true,
            .extended_startupinfo_present = true,
            .create_no_window = true,
        },
        prepared.environment,
        if (prepared.cwd) |dir| dir else null,
        &startup.StartupInfo,
        &info,
    );
    if (!created.toBool()) return last_failure();
    state.process = info.hProcess;
    state.pid = info.dwProcessId;
    state.reaped = false;

    // The job is set while the child is suspended, so its own children start inside it.
    const job_failure: ?StartFailure = make_job(state, info.hProcess, limits);
    if (job_failure) |failure| {
        _ = win32.TerminateProcess(info.hProcess, KILL_EXIT_CODE);
        _ = win32.CloseHandle(info.hThread);
        _ = win32.WaitForSingleObject(info.hProcess, win32.INFINITE);
        state.reaped = true;
        return failure;
    }
    defer _ = win32.CloseHandle(info.hThread);
    if (win32.ResumeThread(info.hThread) == std.math.maxInt(u32)) return last_failure();
    return null;
}

fn make_job(state: *State, process: win32.HANDLE, bounds: child_module.Limits) ?StartFailure {
    const job = win32.CreateJobObjectW(null, null) orelse return last_failure();
    state.job = job;
    var limits: win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION = .{};
    limits.BasicLimitInformation.LimitFlags = win32.JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE |
        win32.JOB_OBJECT_LIMIT_DIE_ON_UNHANDLED_EXCEPTION;
    if (bounds.cpu_seconds != 0) {
        // 100 ns units.
        limits.BasicLimitInformation.PerJobUserTimeLimit = @as(i64, bounds.cpu_seconds) *
            10_000_000;
        limits.BasicLimitInformation.LimitFlags |= win32.JOB_OBJECT_LIMIT_JOB_TIME;
    }
    if (bounds.processes != 0) {
        limits.BasicLimitInformation.ActiveProcessLimit = bounds.processes;
        limits.BasicLimitInformation.LimitFlags |= win32.JOB_OBJECT_LIMIT_ACTIVE_PROCESS;
    }
    if (bounds.memory_bytes != 0) {
        limits.JobMemoryLimit = std.math.cast(
            usize,
            bounds.memory_bytes,
        ) orelse std.math.maxInt(usize);
        limits.BasicLimitInformation.LimitFlags |= win32.JOB_OBJECT_LIMIT_JOB_MEMORY;
    }
    if (win32.SetInformationJobObject(
        job,
        win32.JOB_OBJECT_EXTENDED_LIMIT_INFORMATION_CLASS,
        &limits,
        @sizeOf(win32.JOBOBJECT_EXTENDED_LIMIT_INFORMATION),
    ) == 0) {
        return last_failure();
    }
    if (win32.AssignProcessToJobObject(job, process) == 0) return last_failure();
    return null;
}

pub const Redirected = struct {
    state: State,
    input: win32.HANDLE,
    output: win32.HANDLE,
};

/// The launch task owns the process, job and both host ends until the loop takes them.
pub fn spawn_redirected(
    gpa: std.mem.Allocator,
    options: Options,
    log_path: ?[]const u8,
) ?Redirected {
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    const prepared = switch (prepare(arena, options)) {
        .ok => |value| value,
        .failed => |failure| {
            std.log.warn("runner start: {t} ({d})", .{ failure.reason, failure.code });
            return null;
        },
    };
    const input = stdio_pipe(arena, 0, .input) orelse return null;
    defer _ = win32.CloseHandle(input[1]);
    const output = stdio_pipe(arena, 1, .output) orelse {
        _ = win32.CloseHandle(input[0]);
        return null;
    };
    defer _ = win32.CloseHandle(output[1]);
    var transferred = false;
    defer if (!transferred) {
        _ = win32.CloseHandle(input[0]);
        _ = win32.CloseHandle(output[0]);
    };
    const log = open_redirect_log(arena, log_path) orelse return null;
    defer _ = win32.CloseHandle(log);
    var state: State = .{};
    if (create(&state, arena, prepared, options.limits, .{ input[1], output[1], log })) |failure| {
        std.log.warn("runner start: {t} ({d})", .{ failure.reason, failure.code });
        if (state.job) |job| _ = win32.CloseHandle(job);
        if (state.process) |handle| {
            _ = win32.WaitForSingleObject(handle, win32.INFINITE);
            _ = win32.CloseHandle(handle);
        }
        return null;
    }
    transferred = true;
    return .{ .state = state, .input = input[0], .output = output[0] };
}

pub fn close_redirected_pipes(redirected: Redirected) void {
    _ = win32.CloseHandle(redirected.input);
    _ = win32.CloseHandle(redirected.output);
}

fn open_redirect_log(arena: std.mem.Allocator, path: ?[]const u8) ?win32.HANDLE {
    var inherit: win32.SECURITY_ATTRIBUTES = .{
        .nLength = @sizeOf(win32.SECURITY_ATTRIBUTES),
        .lpSecurityDescriptor = null,
        .bInheritHandle = 1,
    };
    if (path) |text| log: {
        const wide = std.unicode.wtf8ToWtf16LeAllocZ(arena, text) catch break :log;
        const file = win32.CreateFileW(
            wide,
            win32.FILE_APPEND_DATA,
            win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
            &inherit,
            win32.OPEN_ALWAYS,
            0,
            null,
        );
        if (file != win32.INVALID_HANDLE_VALUE) return file;
        std.log.warn("host: the runner log did not open: {d}", .{win32.GetLastError()});
    }
    const nul = win32.CreateFileW(
        std.unicode.utf8ToUtf16LeStringLiteral("NUL"),
        win32.GENERIC_WRITE,
        win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE,
        &inherit,
        win32.OPEN_EXISTING,
        0,
        null,
    );
    return if (nul == win32.INVALID_HANDLE_VALUE) null else nul;
}

pub fn watch_stdio(child: *Child) ?StartFailure {
    child.os.watch = child.loop.watch_process(
        child.os.process.?,
        child.token_base + child_module.PART_EXIT,
    ) catch {
        kill_group(child);
        record_end(child);
        return system_failure();
    };
    return null;
}

fn register(child: *Child) !void {
    const base = child.token_base;
    try child.loop.associate(child.os.pipes[0].?, base + child_module.PART_STDOUT);
    try child.loop.associate(child.os.pipes[1].?, base + child_module.PART_STDERR);
    issue_read(child, 0);
    issue_read(child, 1);
    child.os.watch = try child.loop.watch_process(
        child.os.process.?,
        base + child_module.PART_EXIT,
    );
}

fn capture_of(child: *Child, index: usize) *Capture {
    return if (index == 0) &child.stdout else &child.stderr;
}

/// Starts the next overlapped read. A completion arrives through the loop even when the read
/// finishes at once; a read that fails at once ends the stream.
fn issue_read(child: *Child, index: usize) void {
    const pipe = child.os.pipes[index] orelse return;
    child.os.overlapped[index] = .{};
    const buffer = &child.os.buffers.?[index];
    if (win32.ReadFile(pipe, buffer, buffer.len, null, &child.os.overlapped[index]) == 0) {
        if (win32.GetLastError() != win32.ERROR_IO_PENDING) {
            close_stream(child, index);
            return;
        }
    }
    child.os.pending[index] = true;
}

pub fn on_stream(child: *Child, capture: *Capture, part: u32, ev: Event) void {
    const index: usize = part;
    child.os.pending[index] = false;
    if (!capture.open) return;
    if (ev.status != 0) {
        close_stream(child, index);
        return;
    }
    capture.append(child.os.buffers.?[index][0..ev.bytes]);
    // A paused stdout gets no next read until resume_stdout.
    if (part == child_module.PART_STDOUT and child.stdout_paused) return;
    issue_read(child, index);
}

/// The read in flight still completes; on_stream issues no next one while paused.
pub fn pause_stdout(child: *Child) void {
    _ = child;
}

pub fn resume_stdout(child: *Child) void {
    if (!child.os.pending[0] and child.stdout.open) issue_read(child, 0);
}

fn close_stream(child: *Child, index: usize) void {
    capture_of(child, index).open = false;
    const pipe = child.os.pipes[index] orelse return;
    if (child.os.pending[index]) {
        // The kernel writes into the OVERLAPPED until the cancel completes: wait for it.
        _ = win32.CancelIoEx(pipe, &child.os.overlapped[index]);
        var moved: win32.DWORD = 0;
        _ = win32.GetOverlappedResult(pipe, &child.os.overlapped[index], &moved, 1);
        child.os.pending[index] = false;
    }
    _ = win32.CloseHandle(pipe);
    child.os.pipes[index] = null;
}

pub fn on_exit(child: *Child) void {
    if (child.os.reaped) return;
    // End what the program left in its job; it would hold the pipes open.
    if (child.os.job) |job| _ = win32.TerminateJobObject(job, KILL_EXIT_CODE);
    record_end(child);
}

fn record_end(child: *Child) void {
    if (child.os.watch) |watch| {
        child.loop.unwatch_process(watch) catch unreachable;
        child.os.watch = null;
    }
    const process = child.os.process.?;
    _ = win32.WaitForSingleObject(process, win32.INFINITE);
    var code: win32.DWORD = 0;
    if (win32.GetExitCodeProcess(process, &code) == 0) code = KILL_EXIT_CODE;
    child.os.reaped = true;
    // A job kill gives the code the wrapper chose; `killed` records that it was the wrapper.
    if (!child.killed and code >= 0xC000_0000) {
        child.end = .{ .crashed = code };
    } else {
        child.end = .{ .exited = code };
    }
}

pub fn request_stop(child: *Child) bool {
    _ = child;
    return false;
}

pub fn kill_group(child: *Child) void {
    if (child.os.reaped) return;
    if (child.os.job) |job| _ = win32.TerminateJobObject(job, KILL_EXIT_CODE);
}

pub fn release(child: *Child) void {
    if (!child.os.reaped and child.os.process != null) {
        kill_group(child);
        record_end(child);
    }
    close_stream(child, 0);
    close_stream(child, 1);
    if (child.os.job) |job| _ = win32.CloseHandle(job);
    if (child.os.process) |process| _ = win32.CloseHandle(process);
    if (child.os.buffers) |buffers| child.gpa.destroy(buffers);
    child.os = .{};
}
