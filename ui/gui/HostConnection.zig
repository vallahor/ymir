//! Drive attach and reconnect outside the frame loop. The thread owns the client until joined.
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
const startup_file = @import("startup.zig");
const Startup = startup_file.Session;
comptime {
    if (@import("builtin").is_test) _ = startup_file;
}
const Io = std.Io;
const Allocator = std.mem.Allocator;

const POLL_MS = 25;
const SUBAGENT_DIFF_POLL_MIN_MS: u64 = 250;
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
    /// False when the host refused the folder as a project: a bare launch in a folder such
    /// as the home folder. The reference lists it with no sessions
    /// (src/gui/app_project_list.odin:28, the launch dir stays when its root is "").
    folder_is_project: bool = true,
    /// The saved projects' sessions, read on the attach task.
    groups: []const link.GroupFetch = &.{},
};

client: Client,
arena: std.heap.ArenaAllocator,
root: ?[]const u8,
folder: []const u8,
startup: Startup,
/// The saved projects the attach task lists; the frame thread copies them in `begin`.
saved_roots: []const []const u8 = &.{},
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
subagent_diff_next_ms: u64 = 0,
server_build: [64]u8 = undefined,
server_build_len: u8 = 0,
server_pid: i64 = 0,
/// The ymir-server that starts a host; "" is the one next to this program. The reference
/// connect takes its exe and env the same way (src/host_conn/host_conn_unix.odin:32).
server_path: []const u8 = "",
/// The started host's environment; null is this process's.
host_environ: ?*const std.process.Environ.Map = null,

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
    if (online(app)) return connection.client.async_wait_ms();
    return null;
}

pub fn online(app: *const App) bool {
    return switch (app.host_status.state) {
        .online, .stale => true,
        else => false,
    };
}

/// Do not use the client while the attach task owns it.
pub fn open_folder(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
    path: []const u8,
) bool {
    if (connection.future != null or !online(app)) {
        // The client is away: the folder joins the sidebar; its sessions load at the attach.
        link.list_folder(app, connection.client.io, path);
        return false;
    }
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
            // A project's New session moved the app to that project's folder first.
            connection.follow_folder(app);
            link.sync_limits(app, &connection.client, arena) catch
                return connection.lost(app, now);
            if (link.perform(app, &connection.client, arena, connection.project)) |_| {
                if (app.open_details != null) return;
                if (app.subagents.count == 0 or now >= connection.subagent_diff_next_ms) {
                    link.poll_subagent_diffs(app, &connection.client, arena) catch
                        connection.lost(app, now);
                    if (app.subagents.count > 0) {
                        connection.subagent_diff_next_ms = now + SUBAGENT_DIFF_POLL_MIN_MS;
                    }
                }
            } else |_| connection.lost(app, now);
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
    connection.saved_roots = link.saved_project_roots(app, connection.arena.allocator()) catch |err| {
        connection.failed(app, now, @errorName(err));
        return;
    };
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
    app.settings_window.set_grammars(server.grammars);
    app.host_status.set_detail("");
    if (!attached.compatible) {
        app.host_status.state = .incompatible;
        return;
    }
    connection.project = attached.project;
    connection.activate(app, attached) catch |err| {
        connection.failed(app, now, @errorName(err));
        return;
    };
    connection.attached_once = true;
    connection.backoff_ms = BACKOFF_FIRST_MS;
    const same_build = std.mem.eql(u8, server.build, ymir_client.client.BUILD_ID);
    app.host_status.state = if (same_build) .online else .stale;
}

fn activate(connection: *HostConnection, app: *App, attached: Attached) link.Error!void {
    const client = &connection.client;
    const arena = connection.arena.allocator();
    const folder_is_project = attached.folder_is_project;
    if (!folder_is_project) {
        _ = ymir_app.state.remove_project(app.gpa, &app.ui_state, connection.folder);
        _ = ymir_app.state.remove_project(app.gpa, &app.ui_state, app.project_root());
    }
    try link.install_project_groups(app, attached.groups);
    if (attached.page) |rows| try link.install_sessions(app, rows);
    client.deadline = discover.timeout_of(client.io, ATTACH_TIMEOUT_MS);
    defer client.deadline = null;
    if (connection.attached_once or app.current() != null) {
        try link.restore_link(app, client, arena, connection.project);
    } else if (connection.startup.requested(app)) |id| {
        try link.open_sidebar(app, client, arena, try arena.dupe(u8, id));
    } else if (folder_is_project) {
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
        // No host answers: start one, also on a reconnect after the host ended
        // (src/host_conn/host_conn_unix.odin:49-61). A running host is attached.
        error.FileNotFound, error.ConnectionRefused => try connection.spawn(socket),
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
    // A bare launch from a non-project or refused folder (e.g. `/` or `$HOME`) still connects
    // to the host so `activate` loads the user's saved project groups into the sidebar.
    const page = link.fetch_sessions(client, arena, project, &method) catch |err| switch (err) {
        error.Remote => return .{
            .server = hello.server_info,
            .project = project,
            .compatible = true,
            .folder_is_project = false,
            .groups = try link.fetch_project_groups(client, arena, connection.saved_roots),
        },
        else => |rest| return rest,
    };
    return .{
        .server = hello.server_info,
        .project = project,
        .page = page,
        .compatible = true,
        .groups = try link.fetch_project_groups(client, arena, connection.saved_roots),
    };
}

fn spawn(connection: *HostConnection, socket: []const u8) Failure!void {
    const client = &connection.client;
    const io = client.io;
    var buffer: [4096]u8 = undefined;
    const server = if (connection.server_path.len > 0)
        connection.server_path
    else
        try discover.server_next_to_self(io, &buffer);
    var host = discover.start_host(io, .{
        .server_path = server,
        // The reference starts the host with `--state` only, no `--project`
        // (host_conn_unix.odin:163): a bare launch from `/` or `$HOME` must still start it.
        .args = &.{ "--state", connection.root.? },
        .environ_map = connection.host_environ,
        .cwd = connection.root.?,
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
    // Wait for the host socket peer to close on exit before probing reconnect.
    var pfd = [1]std.c.pollfd{.{ .fd = fresh, .events = std.c.POLL.IN, .revents = 0 }};
    _ = std.c.poll(&pfd, 1, @intCast(STOP_TRIES_MAX * POLL_MS));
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

/// The passes of `settle_online` before it gives up.
const SETTLE_PASSES_MAX = 2000;

/// Runs the frame loop's pump and perform until the app is online.
fn settle_online(connection: *HostConnection, app: *App, arena: Allocator, now: *u64) !void {
    const io = connection.client.io;
    const settle_rounds_max = 64;
    for (0..settle_rounds_max) |_| {
        _ = connection.pump(app, arena, now.*);
        connection.perform(app, arena, now.*);
        if (online(app)) return;
        if (connection.future != null) {
            try connection.ready.waitTimeout(io, .{
                .duration = .{ .clock = .awake, .raw = .fromSeconds(20) },
            });
        } else if (app.host_status.state == .retrying) {
            now.* = @max(now.*, connection.retry_at_ms);
        } else {
            return error.NotOnline;
        }
    }
    return error.NotOnline;
}

// no reference test: the reference GUI has no reconnect loop; each link calls
// host_conn.connect (src/host_conn/host_conn_unix.odin:49-61), which dials the host first and
// starts one only when none answers. A search of src/gui for "reconnect" found nothing.
test "host connection: a lost link attaches again to the running host" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var connection: HostConnection = try .init(
        gpa,
        io,
        fixture.state_dir(),
        fixture.project(),
        .normal,
    );
    defer connection.deinit();
    var now: u64 = 1000;
    try connection.settle_online(&app, arena, &now);
    const host_pid: i64 = fixture.host.?.child.id orelse return error.NoHostPid;
    try std.testing.expectEqual(host_pid, connection.server_pid);
    try std.testing.expect(connection.attached_once);

    connection.lost(&app, now);
    try std.testing.expectEqual(.retrying, app.host_status.state);
    try connection.settle_online(&app, arena, &now);
    try std.testing.expectEqual(host_pid, connection.server_pid);
    try std.testing.expectEqual(0, connection.diagnostics.len);
}

// The GUI drops the pick while the link is down; the link test calls link.open_folder and
// misses that guard. src/gui/app_palette.odin:176-181: dir_action lists the folder through
// unhide_project; no host call decides it.
// reference: src/gui/main.odin:526 (a picked folder becomes dir_action)
test "host connection: a folder picked while the link is down joins the sidebar" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sidebar = ymir_app.sidebar;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var folder_buffer: [256]u8 = undefined;
    const other = try discover.real_folder(io, other_folder, &folder_buffer);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    // As the GUI starts (main.zig app_screen): the launch folder is the app's.
    var launch_buffer: [256]u8 = undefined;
    const launch = try discover.real_folder(io, fixture.project(), &launch_buffer);
    app.set_project(std.fs.path.basename(launch));
    app.set_project_root(launch);
    var connection: HostConnection = try .init(gpa, io, fixture.state_dir(), launch, .normal);
    defer connection.deinit();
    var now: u64 = 1000;
    try connection.settle_online(&app, arena, &now);

    connection.lost(&app, now);
    try std.testing.expect(!online(&app));
    _ = connection.open_folder(&app, arena, other);
    try std.testing.expectEqual(2, app.side.project_count);
    try std.testing.expectEqualStrings(launch, app.side.projects[0].cwd.get());
    try std.testing.expectEqualStrings(other, app.side.projects[1].cwd.get());
    try std.testing.expectEqualStrings("q", app.side.projects[1].name.get());

    // The link comes back: the folder stays and no group is added twice.
    try connection.settle_online(&app, arena, &now);
    try std.testing.expectEqual(2, app.side.project_count);
    try std.testing.expectEqual(0, sidebar.current_project(&app));
}

// no reference test: user report 2026-12-05, after a restart the sidebar showed only the launch
// folder. A view state saved by an older build (the right item "terminal", gone from
// dock.Item) made the whole saved state fail to decode, so the saved projects were lost.
test "host connection: a restart lists every saved project that still exists" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const state_store = @import("state_store");
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var other_buffer: [256]u8 = undefined;
    const other = try discover.real_folder(io, other_folder, &other_buffer);
    var first_buffer: [256]u8 = undefined;
    const first = try discover.real_folder(io, fixture.project(), &first_buffer);
    var gone_buffer: [256]u8 = undefined;
    const gone = try std.mem.print(&gone_buffer, "{s}/gone", .{fixture.root()});
    var home_buffer: [256]u8 = undefined;
    const home_folder = try std.mem.print(&home_buffer, "{s}/h", .{fixture.root()});
    var launch_buffer: [256]u8 = undefined;
    const launch = try discover.real_folder(io, home_folder, &launch_buffer);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // The saved state as an older build wrote it: three projects, one view with a terminal.
    const bytes = try arena.print(
        "{{\"version\":1,\"projects\":[\"{s}\",\"{s}\",\"{s}\"]," ++
            "\"view_states\":[{{\"id\":\"old\",\"right_item\":\"terminal\"}}]}}",
        .{ first, other, gone },
    );
    const saved = try state_store.schema.decode(arena, bytes);
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project(std.fs.path.basename(launch));
    app.set_project_root(launch);
    try state_store.bridge.restore(&app, &saved, launch);
    var connection: HostConnection = try .init(gpa, io, fixture.state_dir(), launch, .normal);
    defer connection.deinit();
    var now: u64 = 1000;
    try connection.settle_online(&app, arena, &now);
    try std.testing.expectEqualStrings("", app.composer.notice());
    // The launch folder, then both saved projects that exist; the gone one is left out.
    try std.testing.expectEqual(3, app.side.project_count);
    try std.testing.expectEqualStrings(launch, app.side.projects[0].cwd.get());
    try std.testing.expectEqualStrings(first, app.side.projects[1].cwd.get());
    try std.testing.expectEqualStrings(other, app.side.projects[2].cwd.get());
}

// reference: src/cli/cli.odin:24 (a bare launch's folder is "."), src/gui/main.odin:359 and
// src/gui/app_project_list.odin:17-31 (the launch folder, then each saved project), and
// src/gui/app_ctxmenu.odin:278 (a project's New session starts in that project's folder).
test "host connection: a bare launch lists the saved projects and starts a chat in the second" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const sidebar = ymir_app.sidebar;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var path_buffer: [256]u8 = undefined;
    const other_folder = try std.mem.print(&path_buffer, "{s}/q", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), other_folder);
    var other_buffer: [256]u8 = undefined;
    const other = try discover.real_folder(io, other_folder, &other_buffer);
    var first_buffer: [256]u8 = undefined;
    const first = try discover.real_folder(io, fixture.project(), &first_buffer);
    // A bare launch starts in the current folder, here a home folder that is no project.
    var home_buffer: [256]u8 = undefined;
    const home_folder = try std.mem.print(&home_buffer, "{s}/h", .{fixture.root()});
    var launch_buffer: [256]u8 = undefined;
    const launch = try discover.real_folder(io, home_folder, &launch_buffer);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project(std.fs.path.basename(launch));
    app.set_project_root(launch);
    // The saved state knows two projects; the start lists the launch folder too.
    try ymir_app.state.add_project(gpa, &app.ui_state, first);
    try ymir_app.state.add_project(gpa, &app.ui_state, other);
    try ymir_app.state.seed_projects(gpa, &app.ui_state, launch);
    var connection: HostConnection = try .init(gpa, io, fixture.state_dir(), launch, .normal);
    defer connection.deinit();
    var now: u64 = 1000;
    try connection.settle_online(&app, arena, &now);
    try std.testing.expectEqualStrings("", app.composer.notice());
    try std.testing.expect(!ymir_app.state.is_pinned(app.ui_state.projects.items, launch));
    try std.testing.expectEqual(3, app.side.project_count);
    var second: ?u8 = null;
    var first_listed = false;
    for (0..app.side.project_count) |index| {
        const cwd = app.side.projects[index].cwd.get();
        if (std.mem.eql(u8, cwd, other)) second = @intCast(index);
        if (std.mem.eql(u8, cwd, first)) first_listed = true;
    }
    try std.testing.expect(first_listed);
    const group = second orelse return error.SecondProjectNotListed;

    // New session on the second project's header: the chat starts in that project.
    try sidebar.new_session_in(&app, group);
    connection.perform(&app, arena, now);
    try std.testing.expectEqualStrings("", app.composer.notice());
    try std.testing.expectEqualStrings(other, app.project_root());
    const session = app.current() orelse return error.NoSession;
    const index = app.find_session(session) orelse return error.NoSession;
    try std.testing.expectEqual(group, app.sessions.items[index].project);
}

// reference: src/host_conn/host_conn_unix.odin:49-61 (each link dials the host's socket and
// starts a host when none answers), src/host_conn/host_conn_unix.odin:158-177 (start_host)
test "host connection: a lost link starts a new host when the old one is gone" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture_file = ymir_client.fixture;
    var fixture: fixture_file.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The new host gets the fixture's private HOME and state, and ends with the test process.
    var home_buffer: [128]u8 = undefined;
    const home = try std.mem.print(&home_buffer, "{s}/h", .{fixture.root()});
    var environ_map: std.process.Environ.Map = .init(gpa);
    defer environ_map.deinit();
    try environ_map.put("PATH", "/usr/bin:/bin");
    try environ_map.put("HOME", home);
    try environ_map.put("TMPDIR", fixture.root());
    try environ_map.put(discover.STATE_ENV, fixture.state_dir());
    var pid_buffer: [24]u8 = undefined;
    const self_pid = try std.mem.print(&pid_buffer, "{d}", .{fixture_file.self_pid()});
    try environ_map.put(fixture_file.HARNESS_ENV, self_pid);

    var app: App = .init(gpa);
    defer app.deinit();
    var connection: HostConnection = try .init(
        gpa,
        io,
        fixture.state_dir(),
        fixture.project(),
        .normal,
    );
    defer connection.deinit();
    connection.server_path = fixture.server_path();
    connection.host_environ = &environ_map;
    var now: u64 = 1000;
    try connection.settle_online(&app, arena, &now);
    const old_pid: i64 = fixture.host.?.child.id orelse return error.NoHostPid;
    try std.testing.expectEqual(old_pid, connection.server_pid);

    // The host ends; the link is lost; no Retry press.
    var old_host = fixture.host.?;
    fixture.host = null;
    _ = try old_host.stop(io);
    connection.lost(&app, now);
    try connection.settle_online(&app, arena, &now);
    const new_pid = connection.server_pid;
    defer if (new_pid > 1) std.posix.kill(@intCast(-new_pid), .KILL) catch |err|
        std.log.warn("host connection test: the new host stays: {t}", .{err});
    try std.testing.expectEqual(.none, app.host_status.action);
    try std.testing.expect(new_pid > 1);
    try std.testing.expect(new_pid != old_pid);
}

/// Windows: the kernel names the pipe's server process, as `peer_pid` names a socket's peer.
fn stop_pipe_host(connection: *HostConnection, socket: []const u8) Failure!void {
    const host_pipe = ymir_client.host_pipe;
    const client = &connection.client;
    const pipe = client.pipe_file() orelse return error.StopFailed;
    const pid = host_pipe.server_pid(pipe) orelse return error.StopFailed;
    if (pid <= 1 or pid != connection.server_pid) return error.StopFailed;
    var process = host_pipe.Process.open(pid) orelse return error.StopFailed;
    defer process.close();
    // The open handle keeps `pid` from naming a new process; a fresh link must still name it
    // as the pipe's server, else the host ended and another process may have taken the pid.
    try client.connect(socket);
    const fresh = client.pipe_file() orelse return error.StopFailed;
    if (host_pipe.server_pid(fresh) != pid) return error.StopFailed;
    client.close_link();
    if (!process.stop(STOP_TRIES_MAX * POLL_MS)) return error.StopFailed;
}

/// The test host's side: reads one request, waits `delay_ms`, then answers it with no settings.
fn answer_with_deadline_check(
    io: Io,
    peer: Io.net.Stream,
    client: *const Client,
    min_budget_ms: i64,
) !void {
    var read_buffer: [1024]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    const line = try reader.interface.takeDelimiterExclusive('\n');
    var scratch: [1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&scratch);
    const Head = struct { id: u64 };
    const head = try std.json.parseFromSliceLeaky(Head, fixed.allocator(), line, .{
        .ignore_unknown_fields = true,
    });
    const dl = client.deadline orelse return error.MissingAttachDeadline;
    const left = dl.toDurationFromNow(io) orelse return error.MissingAttachDeadline;
    if (left.raw.toMilliseconds() < min_budget_ms) return error.ShortAttachDeadline;
    var reply_buffer: [128]u8 = undefined;
    const reply = try std.mem.print(&reply_buffer,
        \\{{"jsonrpc":"2.0","id":{d},"result":{{"settings":[]}}}}
        \\
    , .{head.id});
    var writer = peer.writer(io, &.{});
    try writer.interface.writeAll(reply);
}

// The reference waits up to REPLY_DEADLINE (30 s) for each reply of its first attach
// (src/host_conn/host_conn_unix.odin:23 and :203); the Windows host answers settings/read in
// 180 to 370 ms, because its trust check starts `git rev-parse`.
// no reference test: `git grep -n -i 'REPLY_DEADLINE' a0301b53d -- 'src/*_test.odin'` (none).
test "host connection: the first attach waits for a project settings reply of 400 ms" {
    // skip: requires POSIX (not supported on Windows).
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
    // Zero default timeout so activate only succeeds when it sets an attach deadline >= 400 ms.
    connection.client.config.timeout_ms = 0;
    try connection.client.connect(path);
    connection.client.served.insert(.@"settings/read");
    const peer = try server.accept(io);
    defer peer.close(io);
    var late = try io.concurrent(answer_with_deadline_check, .{
        io, peer, &connection.client, 400,
    });
    defer late.cancel(io) catch |err| std.log.warn("test host: {t}", .{err});
    connection.project = .{ .root = "/p" };

    var app: App = .init(gpa);
    defer app.deinit();
    try connection.activate(&app, .{
        .server = .{ .name = "test", .version = "0", .backend = "test" },
        .project = connection.project,
        .compatible = true,
    });
    try late.await(io);
    try std.testing.expectEqualStrings("", app.composer.notice());
}

// reference: src/host_conn/host_conn_unix.odin:163 (start_host passes --host --state STATE
// with no --project), src/gui/app_project_list.odin:17-31 (saved projects load on bare launch)
test "host connection: bare launch from refused folder starts host and loads saved projects" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    const fixture_file = ymir_client.fixture;
    var fixture: fixture_file.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Stop the pre-started host so bare launch must spawn ymir-server itself.
    var old_host = fixture.host.?;
    fixture.host = null;
    _ = try old_host.stop(io);

    var home_buffer: [128]u8 = undefined;
    const home = try std.mem.print(&home_buffer, "{s}/h", .{fixture.root()});
    var environ_map: std.process.Environ.Map = .init(gpa);
    defer environ_map.deinit();
    try environ_map.put("PATH", "/usr/bin:/bin");
    try environ_map.put("HOME", home);
    try environ_map.put("TMPDIR", fixture.root());
    try environ_map.put(discover.STATE_ENV, fixture.state_dir());
    var pid_buffer: [24]u8 = undefined;
    const self_pid = try std.mem.print(&pid_buffer, "{d}", .{fixture_file.self_pid()});
    try environ_map.put(fixture_file.HARNESS_ENV, self_pid);

    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project_root(home);
    try ymir_app.state.add_pin(gpa, &app.ui_state.projects, fixture.project());

    var connection: HostConnection = try .init(
        gpa,
        io,
        fixture.state_dir(),
        home,
        .normal,
    );
    defer connection.deinit();
    connection.server_path = fixture.server_path();
    connection.host_environ = &environ_map;
    var now: u64 = 1000;
    try connection.settle_online(&app, arena, &now);
    const new_pid = connection.server_pid;
    defer if (new_pid > 1) std.posix.kill(@intCast(-new_pid), .KILL) catch |err|
        std.log.warn("host connection test: the new host stays: {t}", .{err});
    try std.testing.expect(new_pid > 1);
    var found = false;
    for (app.side.projects[0..app.side.project_count]) |group| {
        if (std.mem.eql(u8, group.cwd.get(), fixture.project())) found = true;
    }
    try std.testing.expect(found);
}

/// The longest time one frame (`pump` and `perform`) holds the frame thread, in a phase.
const FrameBlock = struct {
    longest_ns: u64 = 0,
    frames: u32 = 0,

    fn frame(block: *FrameBlock, connection: *HostConnection, app: *App, arena: Allocator) void {
        const io = connection.client.io;
        const start = Io.Timestamp.now(io, .awake);
        const now: u64 = @intCast(start.toMilliseconds());
        _ = connection.pump(app, arena, now);
        connection.perform(app, arena, now);
        const ns: u64 = @intCast(start.untilNow(io, .awake).toNanoseconds());
        block.longest_ns = @max(block.longest_ns, ns);
        block.frames += 1;
    }
};

/// The frames of one measured phase before the test gives up.
const MEASURE_FRAMES_MAX = 20_000;
/// The longest sleep of the measure loop between frames: the frame loop's own wait.
const MEASURE_WAIT_MS = 20;

/// Sleeps as the frame loop does: until the attach ends, the link has lines, or a short wait.
fn measure_wait(connection: *HostConnection, app: *const App) !void {
    const io = connection.client.io;
    if (connection.future != null) {
        connection.ready.waitTimeout(io, .{
            .duration = .{ .clock = .awake, .raw = .fromMilliseconds(MEASURE_WAIT_MS) },
        }) catch |err| switch (err) {
            error.Timeout => {},
            else => |other| return other,
        };
        return;
    }
    const handle = link.wait_handle(app, &connection.client) orelse return;
    _ = try ymir_client.Wake.wait_ready(handle, MEASURE_WAIT_MS);
}

// A measure, not a limit: it prints the longest frame of each phase on stderr.
test "host connection: the longest frame block in an attach, an open, a turn and a reopen" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--deltas", "200", "--delay", "5", "--text", "tok " });
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = .init(gpa);
    defer app.deinit();
    var connection: HostConnection = try .init(
        gpa,
        io,
        fixture.state_dir(),
        fixture.project(),
        .normal,
    );
    defer connection.deinit();

    var attach: FrameBlock = .{};
    for (0..MEASURE_FRAMES_MAX) |_| {
        attach.frame(&connection, &app, arena);
        if (online(&app)) break;
        try measure_wait(&connection, &app);
    } else return error.NotOnline;

    try app.direct_prompt.appendSlice(gpa, "measure");
    app.intent = .send_prompt;
    var open: FrameBlock = .{};
    for (0..MEASURE_FRAMES_MAX) |_| {
        open.frame(&connection, &app, arena);
        if (app.current() != null and app.open_details == null) break;
        try measure_wait(&connection, &app);
    } else return error.NoSession;

    var turn: FrameBlock = .{};
    var running = false;
    for (0..MEASURE_FRAMES_MAX) |_| {
        turn.frame(&connection, &app, arena);
        const index = app.find_session(app.current().?) orelse return error.NoSession;
        switch (app.session_status(index)) {
            .running => running = true,
            .idle, .interrupted => if (running) break,
        }
        try measure_wait(&connection, &app);
    } else return error.TurnNotEnded;

    // A sidebar click on the session: its subscribe, then the catalog of the open.
    app.intent = .{ .open = app.find_session(app.current().?) orelse return error.NoSession };
    var reopen: FrameBlock = .{};
    for (0..MEASURE_FRAMES_MAX) |_| {
        reopen.frame(&connection, &app, arena);
        if (app.opening == null and app.open_details == null) break;
        try measure_wait(&connection, &app);
    } else return error.NoSession;
    std.debug.print("frame block: attach {d} us in {d} frames, open {d} us in {d} frames, " ++
        "turn {d} us in {d} frames, sidebar open {d} us in {d} frames\n", .{
        attach.longest_ns / 1000, attach.frames,
        open.longest_ns / 1000,   open.frames,
        turn.longest_ns / 1000,   turn.frames,
        reopen.longest_ns / 1000, reopen.frames,
    });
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
