//! Direct ephemeral `ymir-server --run` launcher over `Link` `.stdio` pipes.
//! Runs a session directly with zero `--host` daemon and zero per-session Unix sockets.
//! When another process already holds the session writer lock, `spawn` returns `.busy` cleanly
//! so callers can fall back to `local_store.SessionObserver` passive mode and offer Fork.

const std = @import("std");
const builtin = @import("builtin");
const client_module = @import("client.zig");
const discover = @import("discover.zig");
const local_store = @import("local_store.zig");
const Link = @import("Link.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Client = client_module.Client;
const is_windows = builtin.os.tag == .windows;
/// Exceeds the runner's internal 15s writer-lock wait so a busy handshake arrives before timeout.
pub const DEFAULT_READY_TIMEOUT_MS: u32 = 25_000;
pub const DEFAULT_CLOSE_TIMEOUT_MS: u32 = 3_000;
pub const ERROR_MESSAGE_BYTES_MAX: u32 = 256;
const REAP_POLL_MS: u32 = 10;
const REAP_POLLS_MAX: u32 = 10_000;
/// Closed set of runner `--backend` overrides exposed by the wire client.
pub const Backend = enum {
    ymir,
    /// Test-only agent with no model.
    fake,
};
/// Closed set of initial handshake notifications emitted by `ymir-server --run`.
const HandshakeMethod = enum {
    @"runner/ready",
    @"runner/failed",
    @"runner/error",
};

/// Closed set of error kinds recognized inside `runner/failed` or `runner/error` params.
const HandshakeErrorKind = enum {
    busy,
};

pub const SpawnOptions = struct {
    /// Path to `ymir-server`; when null, resolves next to the current executable.
    server_path: ?[]const u8 = null,
    /// Project root passed to `--root`.
    root: []const u8,
    /// Session identifier passed to `--session`.
    session_id: []const u8,
    /// Optional `--backend` override; null omits the flag so ymir-server picks the backend.
    backend: ?Backend = null,
    state_dir: ?[]const u8 = null,
    /// Optional working directory passed to `--cwd` (defaults to `root` for child cwd).
    cwd: ?[]const u8 = null,
    /// Optional environment override for the child process.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Wire client configuration applied to the attached `Client`.
    client_config: client_module.Config = .{},
    /// Optional writer-lock wait passed to `--lock-wait-ms` (null uses runner default).
    lock_wait_ms: ?u32 = null,
    /// Maximum time to wait for `runner/ready` or `runner/failed`.
    ready_timeout_ms: u32 = DEFAULT_READY_TIMEOUT_MS,
    /// Maximum time to wait for graceful child exit on `close` before force-killing.
    close_timeout_ms: u32 = DEFAULT_CLOSE_TIMEOUT_MS,
};
pub const BusyInfo = struct {
    holder_pid: ?u32 = null,
    message_buf: [ERROR_MESSAGE_BYTES_MAX]u8 = undefined,
    message_len: u16 = 0,

    pub fn message(info: *const BusyInfo) []const u8 {
        return info.message_buf[0..info.message_len];
    }

    fn set_message(info: *BusyInfo, text: []const u8) void {
        const len = @min(text.len, info.message_buf.len);
        @memcpy(info.message_buf[0..len], text[0..len]);
        info.message_len = @intCast(len);
    }
};

pub const SpawnOutcome = union(enum) {
    ready: EphemeralSession,
    busy: BusyInfo,
};

pub const SpawnError = std.process.SpawnError ||
    std.process.ExecutablePathError ||
    Link.OpenError ||
    error{
        InvalidSessionId,
        InvalidRoot,
        NoSpaceLeft,
        Timeout,
        Canceled,
        HandshakeClosed,
        BadHandshake,
        RunnerFailed,
    };

pub const HandshakeResult = union(enum) {
    ready: struct {
        session: []const u8,
        last_seq: i64,
    },
    busy: BusyInfo,
    failed: []const u8,
};

const HandshakeEnvelope = struct {
    method: ?[]const u8 = null,
    params: ?struct {
        session: ?[]const u8 = null,
        last_seq: ?i64 = null,
        message: ?[]const u8 = null,
        kind: ?[]const u8 = null,
        holder_pid: ?u32 = null,
    } = null,
};

/// Parses the first JSON-RPC handshake line from `ymir-server --run`.
/// Slices inside `.ready.session` and `.failed` live in `arena`.
pub fn parse_handshake_line(
    arena: Allocator,
    line: []const u8,
) error{ OutOfMemory, BadHandshake }!HandshakeResult {
    const parsed = std.json.parseFromSliceLeaky(HandshakeEnvelope, arena, line, .{
        .ignore_unknown_fields = true,
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.BadHandshake,
    };
    const method_name = parsed.method orelse return error.BadHandshake;
    const method = std.meta.stringToEnum(HandshakeMethod, method_name) orelse
        return error.BadHandshake;
    const params = parsed.params orelse return error.BadHandshake;

    switch (method) {
        .@"runner/ready" => {
            const session = params.session orelse return error.BadHandshake;
            const last_seq = params.last_seq orelse 0;
            return .{ .ready = .{ .session = session, .last_seq = last_seq } };
        },
        .@"runner/failed", .@"runner/error" => {
            const msg = params.message orelse "";
            const explicit_busy = if (params.kind) |kind_text|
                std.meta.stringToEnum(HandshakeErrorKind, kind_text) == .busy
            else
                false;
            if (explicit_busy or is_busy_message(msg)) {
                var info: BusyInfo = .{
                    .holder_pid = normalize_pid(params.holder_pid) orelse parse_pid_in_message(msg),
                };
                info.set_message(msg);
                return .{ .busy = info };
            }
            return .{ .failed = msg };
        },
    }
}

/// Live direct stdio session backed by an ephemeral `ymir-server --run` child process.
pub const EphemeralSession = struct {
    io: Io,
    client: Client,
    child: std.process.Child,
    last_seq: i64,
    close_timeout_ms: u32,
    closed: bool = false,

    /// Spawns `ymir-server --run` over piped stdin/stdout and completes the initial handshake.
    pub fn spawn(
        gpa: Allocator,
        io: Io,
        options: SpawnOptions,
    ) SpawnError!SpawnOutcome {
        if (options.root.len == 0 or std.mem.findScalar(u8, options.root, 0) != null) {
            return error.InvalidRoot;
        }
        if (!local_store.valid_session_id(options.session_id)) {
            return error.InvalidSessionId;
        }

        var server_buf: [std.fs.max_path_bytes]u8 = undefined;
        const server_path = options.server_path orelse
            try discover.server_next_to_self(io, &server_buf);
        var argv_buf: [16][]const u8 = undefined;
        var lock_wait_buf: [16]u8 = undefined;
        var argc: usize = 0;
        argv_buf[argc] = server_path;
        argc += 1;
        argv_buf[argc] = "--run";
        argc += 1;
        argv_buf[argc] = "--root";
        argc += 1;
        argv_buf[argc] = options.root;
        argc += 1;
        argv_buf[argc] = "--session";
        argc += 1;
        argv_buf[argc] = options.session_id;
        argc += 1;
        if (options.backend) |backend| {
            argv_buf[argc] = "--backend";
            argc += 1;
            argv_buf[argc] = @tagName(backend);
            argc += 1;
        }
        if (options.state_dir) |state_dir| {
            argv_buf[argc] = "--state";
            argc += 1;
            argv_buf[argc] = state_dir;
            argc += 1;
        }
        if (options.cwd) |cwd_arg| {
            argv_buf[argc] = "--cwd";
            argc += 1;
            argv_buf[argc] = cwd_arg;
            argc += 1;
        }
        if (options.lock_wait_ms) |wait_ms| {
            argv_buf[argc] = "--lock-wait-ms";
            argc += 1;
            argv_buf[argc] = std.fmt.bufPrint(&lock_wait_buf, "{d}", .{wait_ms}) catch unreachable;
            argc += 1;
        }
        const child_cwd = options.cwd orelse options.root;
        var child = try std.process.spawn(io, .{
            .argv = argv_buf[0..argc],
            .cwd = .{ .path = child_cwd },
            .environ_map = options.environ_map,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        errdefer reap_child(io, &child, options.close_timeout_ms);

        const stdout = child.stdout.?;
        const stdin = child.stdin.?;
        child.stdout = null;
        child.stdin = null;

        var client = Client.init(gpa, io, options.client_config) catch |err| {
            stdin.close(io);
            stdout.close(io);
            return err;
        };
        errdefer client.deinit();

        client.open_stdio(stdout, stdin) catch |err| {
            stdin.close(io);
            stdout.close(io);
            return err;
        };

        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(gpa);
        const deadline = discover.timeout_of(io, options.ready_timeout_ms);
        const take = try client.link.?.take(&line, deadline);
        switch (take) {
            .empty => return error.Timeout,
            .ended => return error.HandshakeClosed,
            .line => {},
        }

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const handshake = try parse_handshake_line(arena_state.allocator(), line.items);
        switch (handshake) {
            .ready => |ready| {
                return .{ .ready = .{
                    .io = io,
                    .client = client,
                    .child = child,
                    .last_seq = ready.last_seq,
                    .close_timeout_ms = options.close_timeout_ms,
                } };
            },
            .busy => |busy_info| {
                var info = busy_info;
                if (info.holder_pid == null) {
                    if (local_store.session_db_path(
                        arena_state.allocator(),
                        options.root,
                        options.session_id,
                    )) |sdb| {
                        const probe: local_store.LockProbe = local_store.probe_session_lock(
                            arena_state.allocator(),
                            io,
                            sdb,
                        ) catch .{ .status = .unknown, .holder_pid = null };
                        if (probe.holder_pid) |pid| info.holder_pid = pid;
                    } else |_| {}
                }
                client.deinit();
                reap_child(io, &child, options.close_timeout_ms);
                return .{ .busy = info };
            },
            .failed => return error.RunnerFailed,
        }
    }
    /// Process identifier of the live runner child, or null if already reaped.
    pub fn child_pid(session: *const EphemeralSession) ?u32 {
        if (session.closed) return null;
        const id = session.child.id orelse return null;
        if (is_windows) {
            const pid = win_proc.GetProcessId(id);
            return if (pid > 0) pid else null;
        }
        return if (id > 0) @intCast(id) else null;
    }

    /// Closes the stdio link (signaling EOF on child stdin), waits briefly for graceful exit,
    /// and force-kills + reaps on timeout. Idempotent.
    pub fn close(session: *EphemeralSession) void {
        if (session.closed) return;
        session.closed = true;
        session.client.close();
        reap_child(session.io, &session.child, session.close_timeout_ms);
    }

    /// Closes the session and frees all client resources.
    pub fn deinit(session: *EphemeralSession) void {
        session.close();
        session.client.deinit();
        session.* = undefined;
    }
};

fn normalize_pid(pid: ?u32) ?u32 {
    const value = pid orelse return null;
    return if (value > 0) value else null;
}

fn is_busy_message(msg: []const u8) bool {
    return std.mem.find(u8, msg, " is busy:") != null;
}

/// Extracts `<N>` from `(pid <N>)` inside a runner busy message.
pub fn parse_pid_in_message(msg: []const u8) ?u32 {
    const marker = "(pid ";
    const start = std.mem.find(u8, msg, marker) orelse return null;
    const rest = msg[start + marker.len ..];
    const end = std.mem.findScalar(u8, rest, ')') orelse return null;
    const pid = std.fmt.parseInt(u32, rest[0..end], 10) catch return null;
    return if (pid > 0) pid else null;
}

const win_proc = if (is_windows) struct {
    const windows = std.os.windows;
    const WAIT_OBJECT_0: u32 = 0;

    extern "kernel32" fn WaitForSingleObject(
        hHandle: windows.HANDLE,
        dwMilliseconds: u32,
    ) callconv(.winapi) u32;
    extern "kernel32" fn GetProcessId(
        Process: windows.HANDLE,
    ) callconv(.winapi) u32;
} else struct {};

fn reap_child(io: Io, child: *std.process.Child, timeout_ms: u32) void {
    if (child.stdin) |stdin| {
        stdin.close(io);
        child.stdin = null;
    }
    if (child.stdout) |stdout| {
        stdout.close(io);
        child.stdout = null;
    }
    if (child.stderr) |stderr| {
        stderr.close(io);
        child.stderr = null;
    }

    if (is_windows) {
        const handle = child.id orelse return;
        if (win_proc.WaitForSingleObject(handle, timeout_ms) == win_proc.WAIT_OBJECT_0) {
            _ = child.wait(io) catch {
                child.kill(io);
            };
            return;
        }
        child.kill(io);
        return;
    }

    const pid = child.id orelse return;
    const started = Io.Timestamp.now(io, .awake);
    var status: c_int = 0;
    for (0..REAP_POLLS_MAX) |_| {
        const rc = std.c.waitpid(pid, &status, std.c.W.NOHANG);
        if (rc == pid) {
            child.id = null;
            return;
        }
        if (rc < 0) {
            const err = std.c._errno().*;
            if (err == @backingInt(std.c.E.INTR)) continue;
            if (err == @backingInt(std.c.E.CHILD)) {
                child.id = null;
                return;
            }
            break;
        }
        if (started.untilNow(io, .awake).toMilliseconds() >= timeout_ms) break;
        io.sleep(.fromMilliseconds(REAP_POLL_MS), .awake) catch break;
    }
    child.kill(io);
}
