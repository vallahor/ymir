//! Drive attach and reconnect outside the frame loop. The worker owns the client until joined.
const HostConnection = @This();
const std = @import("std");
const builtin = @import("builtin");
const ymir_client = @import("ymir_client");
const ymir_app = @import("ymir_app");
const discover = ymir_client.discover;
const wire = ymir_client.wire;
const Client = ymir_client.Client;
const App = ymir_app.App;
const link = ymir_app.link;
const Startup = @import("startup.zig").Session;
const Io = std.Io;
const Allocator = std.mem.Allocator;

const POLL_MS = 25;
const BACKOFF_FIRST_MS = 100;
const BACKOFF_MAX_MS = 2000;
/// One deadline for the whole attach: the handshake and replay, then the activation's reads.
/// The reference waits up to 30 s for each reply of its first attach
/// (src/host_conn/host_conn_unix.odin:23); a host on Windows answers settings/read in up to
/// 370 ms, because its trust check starts `git rev-parse`.
const ATTACH_TIMEOUT_MS = 5000;
const STOP_TRIES_MAX = 200;

const Attempt = enum { start, attach, restart };
const Failure = discover.StartError || ymir_client.client.ConnectError ||
    ymir_client.client.Error || std.process.ExecutablePathError ||
    error{ NoStateFolder, NoSpaceLeft, NotAHost, UnexpectedSocket, StopFailed };
const Attached = struct {
    server: wire.ServerInfo,
    project: link.Project,
    page: ?*link.SessionPage = null,
    compatible: bool,
};

client: Client,
arena: std.heap.ArenaAllocator,
root: ?[]const u8,
folder: []const u8,
startup: Startup,
create_at_start: bool = false,
future: ?Io.Future(Failure!Attached) = null,
ready: Io.Event = .unset,
diagnostics: discover.StartDiagnostics = .{},
project: link.Project = undefined,
started: bool = false,
attached_once: bool = false,
restarting: bool = false,
retry_at_ms: u64 = 0,
backoff_ms: u32 = BACKOFF_FIRST_MS,
server_build: [64]u8 = undefined,
server_build_len: u8 = 0,
server_pid: i64 = 0,

pub fn init(
    gpa: Allocator,
    io: Io,
    root: ?[]const u8,
    folder: []const u8,
    startup: Startup,
) Allocator.Error!HostConnection {
    return .{
        .client = try .init(gpa, io, .{ .name = "ymir" }),
        .arena = .init(gpa),
        .root = root,
        .folder = folder,
        .startup = startup,
    };
}

pub fn deinit(connection: *HostConnection) void {
    if (connection.future) |*future| {
        if (future.cancel(connection.client.io)) |_| {} else |err| switch (err) {
            error.Canceled => {},
            else => std.log.debug("Host attach ended: {t}", .{err}),
        }
    }
    connection.client.deinit();
    connection.arena.deinit();
    connection.* = undefined;
}

pub fn wait_ms(connection: *const HostConnection, app: *const App, now: u64) ?u32 {
    if (connection.future != null) return POLL_MS;
    if (app.host_status.state == .retrying) return @intCast(connection.retry_at_ms -| now);
    return null;
}

pub fn online(app: *const App) bool {
    return switch (app.host_status.state) {
        .online, .stale => true,
        else => false,
    };
}

/// Do not use the client while the attach worker owns it.
pub fn open_folder(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
    path: []const u8,
) bool {
    if (connection.future != null or !online(app)) return false;
    if (!link.open_folder(app, &connection.client, arena, path)) return false;
    // Both the folder and the project must survive the next reconnect.
    connection.folder = app.project_root();
    connection.project = .{ .root = connection.folder };
    return true;
}

/// A session of another sidebar group moved the app to that group's folder: the next
/// session and the next reconnect use it.
fn follow_folder(connection: *HostConnection, app: *const App) void {
    const root = app.project_root();
    if (root.len == 0 or std.mem.eql(u8, root, connection.folder)) return;
    connection.folder = root;
    connection.project = .{ .root = root };
}

/// Only the frame thread changes App. Discard offline intents, never replay them as commands.
pub fn perform(connection: *HostConnection, app: *App, arena: Allocator, now: u64) void {
    const action = app.host_status.action;
    app.host_status.action = .none;
    if (connection.future != null) {
        _ = app.take_intent();
        return;
    }
    switch (action) {
        .restart => {
            _ = app.take_intent();
            link.freeze_deliveries(app);
            connection.begin(app, .restart, now);
        },
        .retry => {
            _ = app.take_intent();
            connection.begin(app, .start, now);
        },
        .none => if (online(app)) {
            link.perform(app, &connection.client, arena, connection.project) catch
                connection.lost(app, now);
            connection.follow_folder(app);
        } else {
            _ = app.take_intent();
            app.side.pending = null;
        },
    }
}

pub fn pump(connection: *HostConnection, app: *App, arena: Allocator, now: u64) bool {
    const client = &connection.client;
    if (connection.future) |*future| {
        if (!connection.ready.isSet()) return false;
        const result = future.await(client.io);
        connection.future = null;
        connection.ready = .unset;
        connection.finish(app, result, now);
        return true;
    }
    if (!connection.started) {
        connection.started = true;
        connection.begin(app, .start, now);
        return true;
    }
    if (app.host_status.state == .retrying and now >= connection.retry_at_ms) {
        connection.begin(app, .attach, now);
        return true;
    }
    if (!online(app)) return false;
    const changed = link.read_connected(app, client, arena, connection.project) catch |err|
        return connection.read_error(app, now, err);
    const clock = ymir_app.ProviderUsage.Clock.read(client.io);
    const usage = link.update_usage(app, client, clock) catch |err|
        return connection.read_error(app, now, err);
    return changed or usage;
}

fn read_error(connection: *HostConnection, app: *App, now: u64, err: link.Error) bool {
    switch (err) {
        error.Closed, error.NotConnected => connection.lost(app, now),
        else => app.composer.set_notice(.failure, "Could not read from the host: {t}", .{err}),
    }
    return true;
}

fn lost(connection: *HostConnection, app: *App, now: u64) void {
    link.mark_disconnected(app, &connection.client);
    app.host_status.state = .retrying;
    app.host_status.confirm = false;
    app.host_status.set_detail("");
    connection.retry_at_ms = now;
}

fn begin(connection: *HostConnection, app: *App, attempt: Attempt, now: u64) void {
    std.debug.assert(connection.future == null);
    connection.restarting = attempt == .restart;
    app.host_status.state = switch (attempt) {
        .restart => .stopping,
        .start => .starting,
        .attach => .retrying,
    };
    app.host_status.confirm = false;
    connection.diagnostics.len = 0;
    _ = connection.arena.reset(.retain_capacity);
    const io = connection.client.io;
    connection.future = io.concurrent(execute, .{ connection, attempt }) catch |err| {
        connection.failed(app, now, @errorName(err));
        return;
    };
}

fn failed(connection: *HostConnection, app: *App, now: u64, name: []const u8) void {
    connection.client.close_link();
    app.status.usage.connected(false);
    const retry = connection.attached_once and !connection.restarting;
    app.host_status.state = if (retry) .retrying else .failed;
    connection.retry_at_ms = now + connection.backoff_ms;
    connection.backoff_ms = @min(connection.backoff_ms * 2, BACKOFF_MAX_MS);
    const tail = connection.diagnostics.tail();
    const last_line = if (std.mem.findScalarLast(u8, tail, '\n')) |index|
        tail[index + 1 ..]
    else
        tail;
    var buffer: [800]u8 = undefined;
    const detail = std.mem.print(&buffer, "{s}: {s}", .{
        name, last_line[last_line.len -| 700..],
    }) catch name;
    app.host_status.set_detail(if (last_line.len > 0) detail else name);
}

fn finish(connection: *HostConnection, app: *App, result: Failure!Attached, now: u64) void {
    const attached = result catch |err| {
        connection.failed(app, now, @errorName(err));
        return;
    };
    const server = attached.server;
    const shown = server.build[0..@min(server.build.len, connection.server_build.len)];
    @memcpy(connection.server_build[0..shown.len], shown);
    connection.server_build_len = @intCast(shown.len);
    connection.server_pid = server.pid;
    app.host_status.set_detail("");
    if (!attached.compatible) {
        app.host_status.state = .incompatible;
        return;
    }
    connection.project = attached.project;
    connection.activate(app, attached.page) catch |err| {
        connection.failed(app, now, @errorName(err));
        return;
    };
    connection.attached_once = true;
    connection.backoff_ms = BACKOFF_FIRST_MS;
    const same_build = std.mem.eql(u8, server.build, ymir_client.client.BUILD_ID);
    app.host_status.state = if (same_build) .online else .stale;
}

fn activate(connection: *HostConnection, app: *App, page: ?*link.SessionPage) link.Error!void {
    const client = &connection.client;
    const arena = connection.arena.allocator();
    if (page) |rows| try link.install_sessions(app, rows);
    client.deadline = discover.timeout_of(client.io, ATTACH_TIMEOUT_MS);
    defer client.deadline = null;
    if (connection.attached_once or app.current() != null) {
        try link.restore_link(app, client, arena, connection.project);
    } else if (connection.startup.requested(app)) |id| {
        try link.open(app, client, arena, try arena.dupe(u8, id));
    } else {
        try link.load_project_draft(app, client, arena, connection.project);
        if (connection.create_at_start and connection.startup != .continue_last) {
            app.intent = .create;
            try link.perform(app, client, arena, connection.project);
        }
    }
}

fn execute(connection: *HostConnection, attempt: Attempt) Failure!Attached {
    const client = &connection.client;
    const io = client.io;
    defer connection.ready.set(io);
    const arena = connection.arena.allocator();
    const root = connection.root orelse return error.NoStateFolder;
    var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
    const socket = try std.mem.print(&socket_buffer, "{s}/run/host/server.sock", .{root});
    if (attempt == .restart) try connection.stop(socket);
    if (client.connect(socket)) {} else |err| switch (err) {
        error.FileNotFound, error.ConnectionRefused => {
            if (attempt == .attach) return err;
            try connection.spawn(socket);
        },
        else => |other| return other,
    }
    client.deadline = discover.timeout_of(io, ATTACH_TIMEOUT_MS);
    defer client.deadline = null;
    const hello = try client.handshake(arena);
    const host = hello.host orelse return error.NotAHost;
    const folder = connection.folder;
    const project: link.Project = if (discover.project_of(io, host.projects, folder)) |found|
        .{ .id = found.id }
    else
        .{ .root = folder };
    const compatible = hello.protocol_version == wire.PROTOCOL_VERSION and
        std.mem.eql(u8, hello.server_info.wire, ymir_client.client.WIRE_ID);
    if (!compatible) return .{
        .server = hello.server_info,
        .project = project,
        .compatible = false,
    };
    try client.replay(arena);
    var method: wire.Method = .@"project/sessions";
    const page = try link.fetch_sessions(client, arena, project, &method);
    return .{ .server = hello.server_info, .project = project, .page = page, .compatible = true };
}

fn spawn(connection: *HostConnection, socket: []const u8) Failure!void {
    const client = &connection.client;
    const io = client.io;
    var buffer: [4096]u8 = undefined;
    const server = try discover.server_next_to_self(io, &buffer);
    var host = discover.start_host(io, .{
        .server_path = server,
        .args = &.{ "--state", connection.root.?, "--project", connection.folder },
        .diagnostics = &connection.diagnostics,
    }) catch |err| switch (err) {
        // Another window may have won the host lock while we were starting.
        error.Closed => return client.connect(socket) catch return err,
        else => |other| return other,
    };
    errdefer host.child.kill(io);
    // Windows: the ready line names the host's pipe, not the socket path.
    if (builtin.os.tag == .windows) return client.connect(host.socket_path());
    if (!std.mem.eql(u8, host.socket_path(), socket)) return error.UnexpectedSocket;
    try client.connect(socket);
}

fn stop(connection: *HostConnection, socket: []const u8) Failure!void {
    if (builtin.os.tag == .windows) return connection.stop_pipe_host(socket);
    const client = &connection.client;
    const io = client.io;
    const fd = client.socket_handle() orelse return error.StopFailed;
    const pid = peer_pid(fd) orelse return error.StopFailed;
    if (pid <= 1 or pid != connection.server_pid) return error.StopFailed;
    // Do not signal a stale credential on a socket whose peer no longer listens here.
    try client.connect(socket);
    const fresh = client.socket_handle() orelse return error.StopFailed;
    if (peer_pid(fresh) != pid) return error.StopFailed;
    std.posix.kill(pid, .TERM) catch return error.StopFailed;
    for (0..STOP_TRIES_MAX) |_| {
        client.connect(socket) catch |err| switch (err) {
            error.ConnectionRefused, error.FileNotFound => return,
            else => |other| return other,
        };
        if (client.socket_handle()) |current| {
            if (peer_pid(current) != pid) return;
        }
        try io.sleep(.fromMilliseconds(POLL_MS), .awake);
    }
    return error.StopFailed;
}

/// Windows: the kernel names the pipe's server process, as `peer_pid` names a socket's peer.
fn stop_pipe_host(connection: *HostConnection, socket: []const u8) Failure!void {
    const host_pipe = ymir_client.host_pipe;
    const client = &connection.client;
    const pipe = client.pipe orelse return error.StopFailed;
    const pid = host_pipe.server_pid(pipe) orelse return error.StopFailed;
    if (pid <= 1 or pid != connection.server_pid) return error.StopFailed;
    var process = host_pipe.Process.open(pid) orelse return error.StopFailed;
    defer process.close();
    // The open handle keeps `pid` from naming a new process; a fresh link must still name it
    // as the pipe's server, else the host ended and another process may have taken the pid.
    try client.connect(socket);
    const fresh = client.pipe orelse return error.StopFailed;
    if (host_pipe.server_pid(fresh) != pid) return error.StopFailed;
    client.close_link();
    if (!process.stop(STOP_TRIES_MAX * POLL_MS)) return error.StopFailed;
}

/// The test host's side: reads one request, waits `delay_ms`, then answers it with no settings.
fn answer_late(io: Io, peer: Io.net.Stream, delay_ms: u32) !void {
    var read_buffer: [1024]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    var scratch: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const Head = struct { id: u64 };
    const head = try std.json.parseFromSliceLeaky(Head, fixed.allocator(), line, .{
        .ignore_unknown_fields = true,
    });
    try io.sleep(.fromMilliseconds(delay_ms), .awake);
    var reply_buffer: [128]u8 = undefined;
    const reply = try std.mem.print(&reply_buffer,
        \\{{"jsonrpc":"2.0","id":{d},"result":{{"settings":[]}}}}
        \\
    , .{head.id});
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(reply);
}

// no reference test: `git grep -n -i 'REPLY_DEADLINE' a0301b53d -- 'src/*_test.odin'` finds
// none. The reference waits up to REPLY_DEADLINE (30 s) for each reply of its first attach
// (src/host_conn/host_conn_unix.odin:23 and :203); the Windows host answers settings/read in
// 180 to 370 ms, because its trust check starts `git rev-parse`.
test "host connection: the first attach waits for a project settings reply of 400 ms" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var dir = std.testing.tmpDir(.{});
    defer dir.cleanup();
    var path_buffer: [64]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "{s}/{s}/host", .{
        std.testing.TmpDir.parent_dir_path, &dir.sub_path,
    });
    const address: Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);

    var connection: HostConnection = try .init(gpa, io, null, "/p", .normal);
    defer connection.deinit();
    try connection.client.connect(path);
    connection.client.served.insert(.@"settings/read");
    const peer = try server.accept(io);
    defer peer.close(io);
    var late = try io.concurrent(answer_late, .{ io, peer, 400 });
    defer late.cancel(io) catch |err| std.log.warn("test host: {t}", .{err});
    connection.project = .{ .root = "/p" };

    var app: App = .init(gpa);
    defer app.deinit();
    try connection.activate(&app, null);
    try late.await(io);
    try std.testing.expectEqualStrings("", app.composer.notice());
}

/// Never signal a PID based on untrusted initialize JSON alone.
fn peer_pid(fd: Io.net.Socket.Handle) ?std.posix.pid_t {
    switch (builtin.os.tag) {
        .macos => {
            const sol_local = 0;
            const local_peerpid = 2;
            var pid: std.posix.pid_t = 0;
            var size: std.c.socklen_t = @sizeOf(@TypeOf(pid));
            if (std.c.getsockopt(fd, sol_local, local_peerpid, &pid, &size) != 0) return null;
            return if (size == @sizeOf(@TypeOf(pid))) pid else null;
        },
        .linux => {
            const Cred = extern struct { pid: std.posix.pid_t, uid: u32, gid: u32 };
            var cred: Cred = undefined;
            var size: std.c.socklen_t = @sizeOf(Cred);
            if (std.c.getsockopt(fd, std.c.SOL.SOCKET, std.os.linux.SO.PEERCRED, &cred, &size) != 0)
                return null;
            return if (size == @sizeOf(Cred)) cred.pid else null;
        },
        else => return null,
    }
}
