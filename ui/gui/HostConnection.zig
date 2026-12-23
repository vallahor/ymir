//! Drive attach and reconnect outside the frame loop. The thread owns the client until joined.
const HostConnection = @This();
const std = @import("std");
const builtin = @import("builtin");
const ymir_client = @import("ymir_client");
const ymir_app = @import("ymir_app");
const discover = ymir_client.discover;
const local_store = ymir_client.local_store;
const ephemeral_mod = ymir_client.ephemeral;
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
const SUBAGENT_DIFF_POLL_IDLE_MS: u64 = 2_000;
const WAL_POLL_ACTIVE_MS: u64 = 250;
const WAL_POLL_IDLE_MS: u64 = 1_500;
const BACKOFF_FIRST_MS = 100;
const BACKOFF_MAX_MS = 2000;

/// Closed set of GUI session connection modes.
pub const Mode = enum {
    /// Private per-instance `--host --ephemeral --exit-with-parent` child owned by this window.
    ephemeral_host,
    /// Attach to or start the shared `--host` daemon at `STATE/run/host/server.sock`.
    shared_host,
    /// Direct local SQLite WAL observation plus ephemeral `ymir-server --run` over stdio.
    ephemeral_stdio,

    pub fn is_host(self: Mode) bool {
        return switch (self) {
            .ephemeral_host, .shared_host => true,
            .ephemeral_stdio => false,
        };
    }
};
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

mode: Mode = .shared_host,
backend: ?ephemeral_mod.Backend = null,
client: Client,
owned_host: ?discover.Host = null,
ephemeral: ?ephemeral_mod.EphemeralSession = null,
observer: ?local_store.SessionObserver = null,
observed_id_buf: [local_store.SESSION_ID_BYTES_MAX]u8 = undefined,
observed_id_len: u8 = 0,
wal_poll_next_ms: u64 = 0,
fork_counter: u32 = 0,
throttled: bool = false,
arena: std.heap.ArenaAllocator,
root: ?[]const u8,
folder_bytes: [std.fs.max_path_bytes]u8 = undefined,
folder_len: usize = 0,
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
/// The ymir-server that starts a host or ephemeral runner; "" is the one next to this program.
server_path: []const u8 = "",
/// The started host or runner's environment; null is this process's.
host_environ: ?*const std.process.Environ.Map = null,

pub fn init(
    gpa: Allocator,
    io: Io,
    root: ?[]const u8,
    folder: []const u8,
    startup: Startup,
) Allocator.Error!HostConnection {
    return init_with_mode(gpa, io, .shared_host, root, folder, startup);
}

/// Initializes a host-backed connection in `.ephemeral_host` or `.shared_host` mode.
pub fn init_with_mode(
    gpa: Allocator,
    io: Io,
    mode: Mode,
    root: ?[]const u8,
    folder: []const u8,
    startup: Startup,
) Allocator.Error!HostConnection {
    var connection: HostConnection = .{
        .mode = mode,
        .client = try .init(gpa, io, .{ .name = "ymir" }),
        .arena = .init(gpa),
        .root = root,
        .startup = startup,
    };
    connection.set_folder(folder);
    return connection;
}

/// Initializes a zero-host local-WAL + ephemeral stdio runner connection.
pub fn init_ephemeral(
    gpa: Allocator,
    io: Io,
    root: ?[]const u8,
    folder: []const u8,
    startup: Startup,
    backend: ?ephemeral_mod.Backend,
) Allocator.Error!HostConnection {
    var connection: HostConnection = .{
        .mode = .ephemeral_stdio,
        .backend = backend,
        .client = try .init(gpa, io, .{ .name = "ymir" }),
        .arena = .init(gpa),
        .root = root,
        .startup = startup,
    };
    connection.set_folder(folder);
    return connection;
}
fn current_folder(connection: *const HostConnection) []const u8 {
    return connection.folder_bytes[0..connection.folder_len];
}

fn set_folder(connection: *HostConnection, path: []const u8) void {
    const len = @min(path.len, connection.folder_bytes.len);
    @memcpy(connection.folder_bytes[0..len], path[0..len]);
    connection.folder_len = len;
}

pub fn deinit(connection: *HostConnection) void {
    const io = connection.client.io;
    if (connection.future) |*future| {
        if (future.cancel(io)) |_| {} else |err| switch (err) {
            error.Canceled => {},
            else => std.log.debug("Host attach ended: {t}", .{err}),
        }
    }
    connection.close_ephemeral_handles();
    connection.client.deinit();
    connection.stop_owned_host(io);
    connection.arena.deinit();
    connection.* = undefined;
}

fn stop_owned_host(connection: *HostConnection, io: Io) void {
    if (connection.owned_host) |*owned| {
        _ = owned.stop(io) catch |err| {
            std.log.debug("Owned ephemeral host stop ended: {t}", .{err});
        };
        connection.owned_host = null;
    }
}

fn close_ephemeral_handles(connection: *HostConnection) void {
    if (connection.observer) |*obs| {
        obs.close();
        connection.observer = null;
    }
    connection.observed_id_len = 0;
    if (connection.ephemeral) |*eph| {
        eph.deinit();
        connection.ephemeral = null;
    }
}
/// Updates idle activity throttle state. Resuming from throttled resets poll timers immediately.
pub fn set_throttled(connection: *HostConnection, throttled: bool) void {
    const resuming = connection.throttled and !throttled;
    connection.throttled = throttled;
    if (resuming) {
        connection.subagent_diff_next_ms = 0;
        connection.wal_poll_next_ms = 0;
    }
}

pub fn subagent_diff_interval_ms(connection: *const HostConnection) u64 {
    return if (connection.throttled) SUBAGENT_DIFF_POLL_IDLE_MS else SUBAGENT_DIFF_POLL_MIN_MS;
}

pub fn wal_poll_interval_ms(connection: *const HostConnection) u64 {
    return if (connection.throttled) WAL_POLL_IDLE_MS else WAL_POLL_ACTIVE_MS;
}

/// Active runner PID for native CPU/RSS monitoring (ephemeral child PID or attached host PID).
pub fn active_runner_pid(connection: *const HostConnection) ?u32 {
    switch (connection.mode) {
        .ephemeral_stdio => {
            if (connection.ephemeral) |*eph| {
                if (eph.child_pid()) |pid| return pid;
            }
            return null;
        },
        .ephemeral_host, .shared_host => {
            if (connection.server_pid > 0) return @intCast(connection.server_pid);
            return null;
        },
    }
}

/// Active wait handle for the window event loop.
pub fn wait_handle(connection: *const HostConnection, app: *const App) ?u32 {
    return switch (connection.mode) {
        .ephemeral_host, .shared_host => if (online(app))
            link.wait_handle(app, &connection.client)
        else
            null,
        .ephemeral_stdio => if (connection.ephemeral) |*eph| eph.client.wait_handle() else null,
    };
}

pub fn observed_session_id(connection: *const HostConnection) []const u8 {
    return connection.observed_id_buf[0..connection.observed_id_len];
}

fn set_observed_session_id(connection: *HostConnection, id: []const u8) void {
    const len = @min(id.len, connection.observed_id_buf.len);
    @memcpy(connection.observed_id_buf[0..len], id[0..len]);
    connection.observed_id_len = @intCast(len);
}

pub fn wait_ms(connection: *const HostConnection, app: *const App, now: u64) ?u32 {
    if (connection.mode == .ephemeral_stdio) {
        if (connection.observer != null) {
            return @intCast(connection.wal_poll_next_ms -| now);
        }
        if (connection.ephemeral) |*eph| {
            return eph.client.async_wait_ms();
        }
        return null;
    }
    if (connection.future != null) return POLL_MS;
    if (app.host_status.state == .retrying) return @intCast(connection.retry_at_ms -| now);
    if (online(app)) {
        const client = &connection.client;
        const again_ms = link.sessions_wait_ms(app, client, now) orelse
            return client.async_wait_ms();
        return @min(again_ms, client.async_wait_ms() orelse again_ms);
    }
    return null;
}

pub fn online(app: *const App) bool {
    return switch (app.host_status.state) {
        .online, .stale => true,
        else => false,
    };
}

/// Computes the persistent scratch folder used for "No project" chats.
/// Lives outside `state_dir` and `$HOME` so the server accepts it as a loose workspace.
pub fn scratch_folder_path(
    state_dir: []const u8,
    home: ?[]const u8,
    buffer: []u8,
) error{NoSpaceLeft}![]const u8 {
    const sep: u8 = if (builtin.os.tag == .windows) '\\' else '/';
    const trimmed = std.mem.trimEnd(u8, state_dir, "/\\");
    const base = std.fs.path.basename(trimmed);
    const parent = std.fs.path.dirname(trimmed) orelse "";
    if (builtin.os.tag == .windows) {
        if (parent.len > 0) return std.mem.print(buffer, "{s}\\ymir-scratch", .{parent});
        return std.mem.print(buffer, "{s}-scratch", .{trimmed});
    }
    if (std.mem.eql(u8, base, ".ymir")) {
        if (home) |h| {
            const h_trim = std.mem.trimEnd(u8, h, "/");
            if (h_trim.len > 0) {
                return std.mem.print(buffer, "{s}/.local/share/ymir/scratch", .{h_trim});
            }
        }
        if (parent.len > 0) {
            return std.mem.print(buffer, "{s}/.local/share/ymir/scratch", .{parent});
        }
    }
    if (parent.len > 0) return std.mem.print(buffer, "{s}{c}ymir-scratch", .{ parent, sep });
    return std.mem.print(buffer, "{s}-scratch", .{trimmed});
}

fn sync_no_project_root(connection: *const HostConnection, app: *App) void {
    if (app.no_project_root().len > 0) return;
    const state = connection.root orelse return;
    const home = if (connection.host_environ) |env| env.get("HOME") else null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = scratch_folder_path(state, home, &buf) catch return;
    app.set_no_project_root(path);
}

/// Do not use the client while the attach task owns it.
pub fn open_folder(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
    path: []const u8,
) bool {
    if (connection.future != null or !online(app)) {
        // The client is away: the folder joins the sidebar and opens the Home Hub immediately.
        link.list_folder(app, connection.client.io, path);
        const root = app.project_root();
        if (root.len > 0) {
            connection.set_folder(root);
            connection.project = .{ .root = connection.current_folder() };
        }
        return false;
    }
    if (!link.open_folder(app, &connection.client, arena, path)) return false;
    // Both the folder and the project must survive the next reconnect.
    connection.set_folder(app.project_root());
    connection.project = .{ .root = connection.current_folder() };
    return true;
}
/// A session of another sidebar group moved the app to that group's folder: the next
/// session and the next reconnect use it.
fn follow_folder(connection: *HostConnection, app: *const App) void {
    const root = app.project_root();
    if (root.len == 0 or std.mem.eql(u8, root, connection.current_folder())) return;
    connection.set_folder(root);
    connection.project = .{ .root = connection.current_folder() };
}

fn discard_intent(app: *App) void {
    switch (app.take_intent()) {
        .start_chat, .start_worktree => app.start_worktree.cancel_start(),
        else => {},
    }
}

/// Only the frame thread changes App. Discard offline intents, never replay them as commands.
pub fn perform(connection: *HostConnection, app: *App, arena: Allocator, now: u64) void {
    if (connection.mode == .ephemeral_stdio) {
        connection.perform_ephemeral(app, arena, now);
        return;
    }
    const action = app.host_status.action;
    app.host_status.action = .none;
    if (connection.future != null) {
        discard_intent(app);
        return;
    }
    switch (action) {
        .restart => {
            discard_intent(app);
            link.freeze_deliveries(app);
            connection.begin(app, .restart, now);
        },
        .retry => {
            discard_intent(app);
            connection.begin(app, .start, now);
        },
        .fork => {
            discard_intent(app);
        },
        .none => if (online(app)) {
            connection.sync_no_project_root(app);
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
                        const interval = connection.subagent_diff_interval_ms();
                        connection.subagent_diff_next_ms = now + interval;
                    }
                }
            } else |_| connection.lost(app, now);
            connection.follow_folder(app);
        } else {
            discard_intent(app);
            app.side.pending = null;
        },
    }
}

pub fn pump(connection: *HostConnection, app: *App, arena: Allocator, now: u64) bool {
    if (connection.mode == .ephemeral_stdio) {
        return connection.pump_ephemeral(app, arena, now);
    }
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
    const read = link.read_connected(app, client, arena, connection.project) catch |err|
        return connection.read_error(app, now, err);
    const listed = link.poll_sessions(app, client, connection.project, now) catch |err|
        return connection.read_error(app, now, err);
    const clock = ymir_app.ProviderUsage.Clock.read(client.io);
    const usage = link.update_usage(app, client, clock) catch |err|
        return connection.read_error(app, now, err);
    return read or listed or usage;
}

/// Refreshes local project sessions directly via read-only SQLite WAL (`local_store`).
pub fn refresh_local_sessions(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
) !usize {
    return link.load_local_sessions(app, connection.client.io, arena, connection.current_folder());
}

/// Opens a local session in ephemeral mode: enters passive WAL observation when `.held`,
/// otherwise spawns a direct stdio `ymir-server --run` child via `EphemeralSession`.
pub fn open_local_session(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
    id: []const u8,
    now: u64,
) !void {
    const gpa = connection.client.gpa;
    const io = connection.client.io;
    connection.close_ephemeral_handles();
    connection.server_pid = 0;

    const folder = connection.current_folder();
    // Probe writer lock non-creatingly first to detect held sessions immediately.
    if (local_store.session_db_path(arena, folder, id)) |db_path| {
        if (local_store.probe_session_lock(gpa, io, db_path)) |probe| {
            if (probe.status == .held) {
                try connection.enter_passive_observation(app, arena, id, probe.holder_pid, now);
                return;
            }
        } else |_| {}
    } else |_| {}
    const outcome = try ephemeral_mod.EphemeralSession.spawn(gpa, io, .{
        .server_path = if (connection.server_path.len > 0) connection.server_path else null,
        .root = folder,
        .session_id = id,
        .backend = connection.backend,
        .state_dir = connection.root,
        .environ_map = connection.host_environ,
        .client_config = .{ .name = "ymir", .timeout_ms = 15_000 },
    });
    switch (outcome) {
        .busy => |busy| {
            try connection.enter_passive_observation(app, arena, id, busy.holder_pid, now);
        },
        .ready => |session| {
            connection.ephemeral = session;
            connection.server_pid = if (session.child_pid()) |pid| pid else 0;
            app.host_status.state = .online;
            app.host_status.detail_len = 0;
            app.host_status.confirm = false;
            try app.set_current(id);
            app.timeline.clear();
            // Hydrate any prior WAL history via a quick read-only pass, then read live metadata.
            if (local_store.SessionObserver.open(gpa, io, folder, id)) |obs_val| {
                var obs = obs_val;
                defer obs.close();
                if (obs.poll_events(arena, 0, local_store.DEFAULT_POLL_LIMIT)) |events| {
                    _ = link.apply_local_events(app, arena, id, events) catch |err| {
                        std.log.debug("WAL hydrate failed: {t}", .{err});
                    };
                } else |_| {}
            } else |_| {}
            if (connection.ephemeral.?.client.call(arena, .@"session/read", .{
                .session = id,
            })) |read_res| {
                if (read_res.session.title.len > 0) {
                    app.set_session_title(id, read_res.session.title);
                }
            } else |_| {}
            _ = connection.refresh_local_sessions(app, arena) catch |err| {
                std.log.debug("Local session list refresh failed: {t}", .{err});
            };
        },
    }
}

fn enter_passive_observation(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
    id: []const u8,
    holder_pid: ?u32,
    now: u64,
) !void {
    const gpa = connection.client.gpa;
    const io = connection.client.io;
    var observer = try local_store.SessionObserver.open(gpa, io, connection.current_folder(), id);
    errdefer observer.close();

    try app.set_current(id);
    app.timeline.clear();
    if (try observer.read_meta(arena)) |meta| {
        if (meta.title.len > 0) app.set_session_title(id, meta.title);
    }
    const initial = try observer.poll_events(arena, 0, local_store.DEFAULT_POLL_LIMIT);
    _ = try link.apply_local_events(app, arena, id, initial);

    connection.observer = observer;
    connection.set_observed_session_id(id);
    connection.wal_poll_next_ms = now + connection.wal_poll_interval_ms();
    app.host_status.state = .observing;
    app.host_status.confirm = false;
    var detail_buf: [256]u8 = undefined;
    const detail = if (holder_pid) |pid|
        std.fmt.bufPrint(
            &detail_buf,
            "Open in another window (pid {d}). Fork to edit a writable copy.",
            .{pid},
        ) catch "Open in another window. Fork to edit a writable copy."
    else
        "Open in another window. Fork to edit a writable copy.";
    app.host_status.set_detail(detail);
    app.set_session_lock(id, .{ .status = .held, .holder_pid = holder_pid });
}

/// Forks an observed or held session into a fresh writable ephemeral session over stdio.
pub fn fork_observed_session(
    connection: *HostConnection,
    app: *App,
    arena: Allocator,
    source_id: []const u8,
    now: u64,
) ![]const u8 {
    const gpa = connection.client.gpa;
    const io = connection.client.io;
    connection.fork_counter += 1;
    var id_buf: [local_store.SESSION_ID_BYTES_MAX]u8 = undefined;
    const hash: u32 = @truncate(std.hash.Wyhash.hash(now ^ connection.fork_counter, source_id));
    const fork_id = try std.fmt.bufPrint(
        &id_buf,
        "s_fork_{d}_{x:0>8}",
        .{ connection.fork_counter, hash },
    );

    // Snapshot any observed events from the source session before closing observer.
    var source_events: []const local_store.StoredEvent = &.{};
    const folder = connection.current_folder();
    if (local_store.SessionObserver.open(gpa, io, folder, source_id)) |obs_val| {
        var obs = obs_val;
        defer obs.close();
        source_events = obs.poll_events(arena, 0, local_store.DEFAULT_POLL_LIMIT) catch &.{};
    } else |_| {}

    connection.close_ephemeral_handles();
    const outcome = try ephemeral_mod.EphemeralSession.spawn(gpa, io, .{
        .server_path = if (connection.server_path.len > 0) connection.server_path else null,
        .root = folder,
        .session_id = fork_id,
        .backend = connection.backend,
        .state_dir = connection.root,
        .environ_map = connection.host_environ,
        .client_config = .{ .name = "ymir", .timeout_ms = 15_000 },
    });
    switch (outcome) {
        .busy => return error.StopFailed,
        .ready => |session| {
            connection.ephemeral = session;
            connection.server_pid = if (session.child_pid()) |pid| pid else 0;
            app.host_status.state = .online;
            app.host_status.detail_len = 0;
            app.host_status.confirm = false;
            try app.set_current(fork_id);
            app.timeline.clear();
            if (source_events.len > 0) {
                _ = link.apply_local_events(app, arena, fork_id, source_events) catch |err| {
                    std.log.debug("Fork WAL replay failed: {t}", .{err});
                };
            }
            _ = connection.refresh_local_sessions(app, arena) catch |err| {
                std.log.debug("Local session list refresh failed: {t}", .{err});
            };
            return try arena.dupe(u8, fork_id);
        },
    }
}

fn pump_ephemeral(connection: *HostConnection, app: *App, arena: Allocator, now: u64) bool {
    if (!connection.started) {
        connection.started = true;
        _ = connection.refresh_local_sessions(app, arena) catch |err| {
            std.log.debug("Initial local session list failed: {t}", .{err});
        };
        if (app.host_status.state == .starting) app.host_status.state = .hidden;
        return true;
    }
    var changed = false;
    if (connection.observer) |*obs| {
        if (now >= connection.wal_poll_next_ms) {
            connection.wal_poll_next_ms = now + connection.wal_poll_interval_ms();
            const id = connection.observed_session_id();
            if (obs.poll_next(arena, local_store.DEFAULT_POLL_LIMIT)) |events| {
                if (events.len > 0) {
                    if (link.apply_local_events(app, arena, id, events) catch false) {
                        changed = true;
                    }
                }
            } else |_| {}
            if (obs.probe_lock()) |probe| {
                app.set_session_lock(id, probe);
            } else |_| {}
        }
    }
    if (connection.ephemeral) |*eph| {
        for (0..64) |_| {
            const msg = eph.client.poll_message(arena) catch break;
            const message = msg orelse break;
            if ((link.apply(app, arena, message) catch .ignored) == .applied) {
                changed = true;
            }
        }
    }
    return changed;
}

fn perform_ephemeral(connection: *HostConnection, app: *App, arena: Allocator, now: u64) void {
    const action = app.host_status.action;
    app.host_status.action = .none;
    if (action == .fork) {
        _ = app.take_intent();
        const source = if (connection.observed_id_len > 0)
            connection.observed_session_id()
        else
            app.current() orelse return;
        const source_copy = arena.dupe(u8, source) catch return;
        _ = connection.fork_observed_session(app, arena, source_copy, now) catch |err| {
            app.composer.set_notice(.failure, "Fork failed: {t}", .{err});
        };
        return;
    }
    const intent = app.take_intent();
    switch (intent) {
        .none => {},
        .open => |index| {
            if (index >= app.session_count()) return;
            const id = arena.dupe(u8, app.session_id(index)) catch return;
            connection.open_local_session(app, arena, id, now) catch |err| {
                app.composer.set_notice(.failure, "Open session failed: {t}", .{err});
            };
        },
        .fork_session => |index| {
            if (index >= app.session_count()) return;
            const id = arena.dupe(u8, app.session_id(index)) catch return;
            _ = connection.fork_observed_session(app, arena, id, now) catch |err| {
                app.composer.set_notice(.failure, "Fork failed: {t}", .{err});
            };
        },
        .open_hub => {
            if (app.current() != null) {
                app.leave_session() catch |err| {
                    app.composer.set_notice(.failure, "Leave session failed: {t}", .{err});
                };
            }
            connection.close_ephemeral_handles();
        },
        .create, .start_chat => {
            connection.fork_counter += 1;
            var id_buf: [local_store.SESSION_ID_BYTES_MAX]u8 = undefined;
            const new_id = std.fmt.bufPrint(
                &id_buf,
                "s_local_{d}_{d}",
                .{ now, connection.fork_counter },
            ) catch return;
            connection.open_local_session(app, arena, new_id, now) catch |err| {
                app.composer.set_notice(.failure, "Start session failed: {t}", .{err});
            };
        },
        .submit => |mode| {
            if (connection.observer != null) {
                app.composer.set_notice(
                    .info,
                    "Read-only session: click Fork to take over a writable copy.",
                    .{},
                );
                return;
            }
            const eph = &(connection.ephemeral orelse return);
            const session = app.current() orelse return;
            const body = std.mem.trim(u8, app.composer.text(), " \t\r\n");
            if (body.len == 0) return;
            const input = app.composer.input_for(arena, body) catch return;
            _ = eph.client.call(arena, .@"turn/start", .{
                .session = session,
                .input = input,
                .mode = mode,
            }) catch |err| {
                app.composer.set_notice(.failure, "Send failed: {t}", .{err});
                return;
            };
            app.composer.sent();
            ymir_app.queue_link.follow_sent(app, session);
        },
        .interrupt => {
            const eph = &(connection.ephemeral orelse return);
            const session = app.current() orelse return;
            _ = eph.client.call(arena, .@"turn/interrupt", .{ .session = session }) catch |err| {
                std.log.debug("Ephemeral turn interrupt failed: {t}", .{err});
            };
        },
        else => {},
    }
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
        _ = ymir_app.state.remove_project(app.gpa, &app.ui_state, connection.current_folder());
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
    } else {
        // Bare launch from a refused folder (e.g. `$HOME` or `/`): point Home Hub at the first
        // valid saved project, or fall back to No project mode so Start chat works immediately.
        connection.sync_no_project_root(app);
        const refused = connection.current_folder();
        var fallback_idx: ?u8 = null;
        for (0..app.side.project_count) |i| {
            const p_idx: u8 = @intCast(i);
            const proj = &app.side.projects[p_idx];
            if (proj.loose) continue;
            const cwd = proj.cwd.get();
            if (cwd.len == 0 or std.mem.eql(u8, cwd, refused)) continue;
            fallback_idx = p_idx;
            break;
        }
        if (fallback_idx) |idx| {
            const proj = &app.side.projects[idx];
            const root = proj.cwd.get();
            app.set_project_root(root);
            if (proj.name.len > 0) {
                app.set_project(proj.name.get());
            } else {
                app.set_project(std.fs.path.basename(root));
            }
            connection.set_folder(root);
            connection.project = .{ .root = connection.current_folder() };
            app.start_worktree.no_project = false;
            app.start_worktree.reset_project();
            try link.load_project_draft(app, client, arena, connection.project);
        } else {
            app.start_worktree.no_project = true;
            app.start_worktree.mark_list_loaded();
        }
    }
}

fn execute(connection: *HostConnection, attempt: Attempt) Failure!Attached {
    const client = &connection.client;
    const io = client.io;
    defer connection.ready.set(io);
    const arena = connection.arena.allocator();
    const root = connection.root orelse return error.NoStateFolder;
    switch (connection.mode) {
        .ephemeral_host => try connection.spawn_ephemeral_host(root),
        .shared_host => {
            var socket_buffer: [ymir_client.client.SOCKET_PATH_BYTES_MAX]u8 = undefined;
            const socket = try std.mem.print(&socket_buffer, "{s}/run/host/server.sock", .{root});
            if (attempt == .restart) try connection.stop(socket);
            if (client.connect(socket)) {} else |err| switch (err) {
                // No host answers: start one, also on a reconnect after the host ended
                // (src/host_conn/host_conn_unix.odin:49-61). A running host is attached.
                error.FileNotFound, error.ConnectionRefused => try connection.spawn(socket),
                else => |other| return other,
            }
        },
        .ephemeral_stdio => unreachable,
    }
    client.deadline = discover.timeout_of(io, ATTACH_TIMEOUT_MS);
    defer client.deadline = null;
    const hello = try client.handshake(arena);
    const host = hello.host orelse return error.NotAHost;
    const folder = connection.current_folder();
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

fn spawn_ephemeral_host(connection: *HostConnection, root: []const u8) Failure!void {
    const client = &connection.client;
    const io = client.io;
    client.close();
    connection.stop_owned_host(io);
    var buffer: [4096]u8 = undefined;
    const server = if (connection.server_path.len > 0)
        connection.server_path
    else
        try discover.server_next_to_self(io, &buffer);
    connection.owned_host = try discover.start_ephemeral_host(client, io, .{
        .server_path = server,
        .args = &.{ "--state", root },
        .environ_map = connection.host_environ,
        .cwd = root,
        .diagnostics = &connection.diagnostics,
    });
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
        // Pass --exit-when-empty so the host shuts down cleanly once all clients close.
        .args = &.{ "--exit-when-empty", "--state", connection.root.? },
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
    try std.testing.expectEqualStrings(other, app.project_root());
    try std.testing.expectEqual(null, app.current());
    try std.testing.expect(app.start_worktree.focus_draft);

    // The link comes back: the opened folder stays active and no group is added twice.
    try connection.settle_online(&app, arena, &now);
    try std.testing.expectEqual(2, app.side.project_count);
    try std.testing.expectEqual(1, sidebar.current_project(&app));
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

test "host connection: idle activity throttle slows background polls and resumes immediately" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var connection: HostConnection = try .init_ephemeral(gpa, io, null, ".", .normal, .fake);
    defer connection.deinit();

    try std.testing.expectEqual(SUBAGENT_DIFF_POLL_MIN_MS, connection.subagent_diff_interval_ms());
    try std.testing.expectEqual(WAL_POLL_ACTIVE_MS, connection.wal_poll_interval_ms());

    connection.subagent_diff_next_ms = 5_000;
    connection.wal_poll_next_ms = 5_000;
    connection.set_throttled(true);
    try std.testing.expectEqual(SUBAGENT_DIFF_POLL_IDLE_MS, connection.subagent_diff_interval_ms());
    try std.testing.expectEqual(WAL_POLL_IDLE_MS, connection.wal_poll_interval_ms());
    try std.testing.expectEqual(@as(u64, 5_000), connection.subagent_diff_next_ms);
    try std.testing.expectEqual(@as(u64, 5_000), connection.wal_poll_next_ms);

    // Resuming from throttled resets background poll deadlines immediately.
    connection.set_throttled(false);
    try std.testing.expectEqual(SUBAGENT_DIFF_POLL_MIN_MS, connection.subagent_diff_interval_ms());
    try std.testing.expectEqual(WAL_POLL_ACTIVE_MS, connection.wal_poll_interval_ms());
    try std.testing.expectEqual(@as(u64, 0), connection.subagent_diff_next_ms);
    try std.testing.expectEqual(@as(u64, 0), connection.wal_poll_next_ms);
}

test "host connection: ephemeral stdio, WAL listing, passive held observation, and Fork" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;

    // Borrow only the built server path and an isolated workspace directory; zero --host daemon
    // is used for the project tested here.
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });

    var dir_buf: [256]u8 = undefined;
    const project_raw = try std.fmt.bufPrint(&dir_buf, "{s}/eph_proj", .{fixture.root()});
    try ymir_client.fixture.init_project(gpa, io, fixture.root(), project_raw);
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const project_dir = try discover.real_folder(io, project_raw, &real_buf);

    var env_map: std.process.Environ.Map = .init(gpa);
    defer env_map.deinit();
    try env_map.put("HOME", fixture.root());
    try env_map.put("YMIR_STATE_DIR", fixture.state_dir());

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Window 1 spawns an ephemeral stdio runner directly (no --host daemon) on session `s_held`.
    const session_id = "s_held";
    const outcome1 = try ephemeral_mod.EphemeralSession.spawn(gpa, io, .{
        .server_path = fixture.server_path(),
        .root = project_dir,
        .session_id = session_id,
        .backend = .fake,
        .state_dir = fixture.state_dir(),
        .environ_map = &env_map,
        .client_config = .{ .name = "gui-eph-owner", .timeout_ms = 15_000 },
    });
    var owner = switch (outcome1) {
        .ready => |session| session,
        .busy => return error.UnexpectedBusy,
    };
    defer owner.deinit();
    const owner_pid: u32 = @intCast(owner.child.id orelse return error.MissingOwnerPid);

    // Run a turn on Window 1 so WAL session.db has real persisted events.
    _ = try owner.client.call(arena, .@"turn/start", .{
        .session = session_id,
        .input = .{ .text = "hello from owner" },
    });
    var saw_done = false;
    for (0..128) |_| {
        const msg = try owner.client.next_message(arena);
        if (msg == .event and msg.event.type == .@"turn.completed") {
            saw_done = true;
            break;
        }
    }
    try std.testing.expect(saw_done);

    // 2. Window 2 initializes HostConnection in .ephemeral mode and lists local WAL sessions.
    var app: App = .init(gpa);
    defer app.deinit();
    var connection: HostConnection = try .init_ephemeral(
        gpa,
        io,
        fixture.state_dir(),
        project_dir,
        .normal,
        .fake,
    );
    defer connection.deinit();
    connection.server_path = fixture.server_path();
    connection.host_environ = &env_map;

    var now: u64 = 1_000;
    try std.testing.expect(connection.pump(&app, arena, now));
    try std.testing.expectEqual(@as(u32, 1), app.session_count());
    try std.testing.expectEqualStrings(session_id, app.session_id(0));
    const listed_lock = app.session_lock(0);
    try std.testing.expectEqual(local_store.LockStatus.held, listed_lock.status);
    try std.testing.expectEqual(@as(?u32, owner_pid), listed_lock.holder_pid);

    // 3. Opening the .held session transitions Window 2 into passive read-only WAL observation.
    app.ask(.{ .open = 0 });
    connection.perform(&app, arena, now);
    try std.testing.expectEqual(.observing, app.host_status.state);
    try std.testing.expect(connection.ephemeral == null);
    try std.testing.expectEqualStrings(session_id, app.current().?);
    const initial_rows = app.timeline.row_count();
    try std.testing.expect(initial_rows > 0);
    app.composer.set_text("should not write");
    app.ask(.{ .submit = .queue });
    connection.perform(&app, arena, now);
    try std.testing.expectEqualStrings("should not write", app.composer.text());
    try std.testing.expect(app.composer.notice_len > 0);

    // 4. Window 1 runs a second turn; Window 2 passively observes the new WAL events live.
    _ = try owner.client.call(arena, .@"turn/start", .{
        .session = session_id,
        .input = .{ .text = "live wal update" },
    });
    saw_done = false;
    for (0..128) |_| {
        const msg = try owner.client.next_message(arena);
        if (msg == .event and msg.event.type == .@"turn.completed") {
            saw_done = true;
            break;
        }
    }
    try std.testing.expect(saw_done);
    now += WAL_POLL_ACTIVE_MS + 1;
    try std.testing.expect(connection.pump(&app, arena, now));
    try std.testing.expect(app.timeline.row_count() > initial_rows);
    app.host_status.action = .fork;
    connection.perform(&app, arena, now);
    try std.testing.expectEqual(.online, app.host_status.state);
    try std.testing.expect(connection.observer == null);
    try std.testing.expect(connection.ephemeral != null);
    const forked_id = app.current().?;
    try std.testing.expect(!std.mem.eql(u8, session_id, forked_id));
    const forked_pid = connection.active_runner_pid() orelse return error.MissingForkPid;
    try std.testing.expect(forked_pid != owner_pid);

    // Writable forked session accepts a real turn over direct stdio without disturbing owner.
    app.composer.set_text("hello on fork");
    app.view.follow_requested = false;
    app.ask(.{ .submit = .queue });
    connection.perform(&app, arena, now);
    try std.testing.expectEqualStrings("", app.composer.text());
    try std.testing.expect(app.view.follow_requested);
    var fork_done = false;
    for (0..128) |_| {
        const msg = try connection.ephemeral.?.client.next_message(arena);
        if (msg == .event and msg.event.type == .@"turn.completed") {
            fork_done = true;
            break;
        }
    }
    try std.testing.expect(fork_done);
}

test "host connection: scratch_folder_path avoids state_dir and HOME" {
    var buf: [256]u8 = undefined;
    const prod = try scratch_folder_path("/Users/alice/.ymir", "/Users/alice", &buf);
    if (builtin.os.tag == .windows) {
        try std.testing.expect(std.mem.endsWith(u8, prod, "ymir-scratch"));
    } else {
        try std.testing.expectEqualStrings("/Users/alice/.local/share/ymir/scratch", prod);
    }
    const test_state = try scratch_folder_path("/tmp/ymir-test-123/state", "/Users/alice", &buf);
    try std.testing.expect(std.mem.endsWith(u8, test_state, "ymir-scratch"));
    try std.testing.expect(!std.mem.startsWith(u8, test_state, "/tmp/ymir-test-123/state"));
}

test "host connection: bare launch from refused folder falls back to valid target for start_chat" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var fixture: ymir_client.fixture.Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "ok" });
    var first_buf: [256]u8 = undefined;
    const first = try discover.real_folder(io, fixture.project(), &first_buf);
    var home_buf: [256]u8 = undefined;
    const home_folder = try std.mem.print(&home_buf, "{s}/h", .{fixture.root()});
    var launch_buf: [256]u8 = undefined;
    const launch = try discover.real_folder(io, home_folder, &launch_buf);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Case 1: with a saved project, Home Hub defaults to that project and Start chat succeeds.
    {
        var app: App = .init(gpa);
        defer app.deinit();
        app.set_project(std.fs.path.basename(launch));
        app.set_project_root(launch);
        try ymir_app.state.add_project(gpa, &app.ui_state, first);
        var connection: HostConnection = try .init(gpa, io, fixture.state_dir(), launch, .normal);
        defer connection.deinit();
        var now: u64 = 1000;
        try connection.settle_online(&app, arena, &now);
        try std.testing.expectEqualStrings(first, app.project_root());
        try std.testing.expect(!app.start_worktree.no_project);
        app.start_worktree.start_phase = .starting_session;
        app.ask(.start_chat);
        connection.perform(&app, arena, now);
        try std.testing.expect(app.current() != null);
        try std.testing.expectEqual(.idle, app.start_worktree.start_phase);
    }

    // Case 2: with no saved projects, Home Hub enters No project mode and Start chat succeeds.
    {
        var app: App = .init(gpa);
        defer app.deinit();
        app.set_project(std.fs.path.basename(launch));
        app.set_project_root(launch);
        var connection: HostConnection = try .init(gpa, io, fixture.state_dir(), launch, .normal);
        defer connection.deinit();
        var now: u64 = 1000;
        try connection.settle_online(&app, arena, &now);
        try std.testing.expect(app.start_worktree.no_project);
        try std.testing.expect(app.no_project_root().len > 0);
        app.start_worktree.start_phase = .starting_session;
        app.ask(.start_chat);
        connection.perform(&app, arena, now);
        try std.testing.expect(app.current() != null);
        try std.testing.expectEqual(.idle, app.start_worktree.start_phase);
    }
}

test "host connection: offline perform clears start_phase and follow_folder owns its path" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var app: App = .init(gpa);
    defer app.deinit();
    var connection: HostConnection = try .init(gpa, io, "/tmp/state", "/tmp/initial", .normal);
    defer connection.deinit();

    // Offline discard must not leave Start chat permanently disabled.
    app.host_status.state = .incompatible;
    app.start_worktree.start_phase = .starting_session;
    app.ask(.start_chat);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    connection.perform(&app, arena_state.allocator(), 1000);
    try std.testing.expectEqual(.idle, app.start_worktree.start_phase);

    // follow_folder must copy app.project_root() rather than alias app.project_root_bytes.
    app.set_project_root("/tmp/project-alpha");
    connection.follow_folder(&app);
    try std.testing.expectEqualStrings("/tmp/project-alpha", connection.current_folder());
    app.set_project_root("/tmp/p");
    try std.testing.expectEqualStrings("/tmp/project-alpha", connection.current_folder());
    connection.follow_folder(&app);
    try std.testing.expectEqualStrings("/tmp/p", connection.current_folder());
}

test "host connection: two ephemeral_host instances run concurrently without breaking each other" {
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
    const safe_root = ymir_client.fixture.safe_root;
    var home_buf: [256]u8 = undefined;
    const home = try std.mem.print(&home_buf, "{s}/h", .{fixture.root()});
    var pid_buf: [24]u8 = undefined;
    var host_env = try safe_root.build_isolated_env(gpa, io, .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = fixture.project(),
        .harness = try std.mem.print(&pid_buf, "{d}", .{ymir_client.fixture.self_pid()}),
    });
    defer host_env.deinit();

    // Window 1 and Window 2 both run in .ephemeral_host mode against the SAME state folder
    // (where fixture's shared host is already running!). Neither may touch fixture's host or
    // each other's host.
    var app1: App = .init(gpa);
    defer app1.deinit();
    var conn1: HostConnection = try .init_with_mode(
        gpa,
        io,
        .ephemeral_host,
        fixture.state_dir(),
        fixture.project(),
        .normal,
    );
    defer conn1.deinit();
    conn1.server_path = fixture.server_path();
    conn1.host_environ = &host_env;

    var app2: App = .init(gpa);
    defer app2.deinit();
    var conn2: HostConnection = try .init_with_mode(
        gpa,
        io,
        .ephemeral_host,
        fixture.state_dir(),
        fixture.project(),
        .normal,
    );
    defer conn2.deinit();
    conn2.server_path = fixture.server_path();
    conn2.host_environ = &host_env;

    var now: u64 = 1000;
    try conn1.settle_online(&app1, arena, &now);
    try conn2.settle_online(&app2, arena, &now);
    try std.testing.expect(conn1.server_pid > 0);
    try std.testing.expect(conn2.server_pid > 0);
    try std.testing.expect(conn1.server_pid != conn2.server_pid);
    try std.testing.expect(conn1.owned_host != null);
    try std.testing.expect(conn2.owned_host != null);
    const sock2_copy = try arena.dupe(u8, conn2.owned_host.?.socket_path());

    // Restarting Window 2 replaces only its own private host; Window 1 stays online.
    const pid1_before = conn1.server_pid;
    const pid2_before = conn2.server_pid;
    app2.host_status.action = .restart;
    conn2.perform(&app2, arena, now);
    try conn2.settle_online(&app2, arena, &now);
    try std.testing.expect(conn2.server_pid != pid2_before);
    try std.testing.expectEqual(pid1_before, conn1.server_pid);
    try std.testing.expect(HostConnection.online(&app1));

    // Closing Window 2 cleans up its ephemeral socket while Window 1 stays live and responsive.
    const sock2_after = try arena.dupe(u8, conn2.owned_host.?.socket_path());
    conn2.stop_owned_host(io);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, sock2_copy, .{}));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, sock2_after, .{}));
    const check_reply = try conn1.client.call(arena, .@"project/sessions", .{
        .root = fixture.project(),
    });
    _ = check_reply;
}
