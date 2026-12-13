//! The MCP servers of one session: each trusted server starts (stdio through the server
//! host, HTTP through the provider transport), shakes hands and lists its tools concurrently
//! under one startup deadline. Failures are isolated per server: a server that fails to spawn,
//! times out, or fails `initialize`/`tools/list` has only its own child/channel stopped and
//! records a sanitized diagnostic status while all healthy sibling servers finish starting and
//! expose their tools. Caller-initiated cancellation (`stop`) halts all servers cleanly. A
//! reload makes a new `Servers` at an idle boundary and ends the old one, with all its children.
//!
//! Must not move after `start`.

const Servers = @This();

const std = @import("std");
const metric = @import("../metric.zig");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Clock = @import("../clock.zig").Clock;
const protocol = @import("protocol.zig");
const client_module = @import("client.zig");
const Client = client_module.Client;
const config = @import("config.zig");
const stdio = @import("stdio.zig");
const http = @import("http.zig");
const tools_module = @import("tools.zig");

gpa: std.mem.Allocator,
io: std.Io,
clock: Clock,
host: stdio.Host = undefined,
host_live: bool = false,
web: http.Web = undefined,
web_live: bool = false,
entries: [config.CONFIGS_MAX]Entry = undefined,
count: u32 = 0,
/// Set ONLY by caller cancellation (`stop`) or the global startup deadline; never by one
/// server failing so healthy sibling servers finish starting.
halt: std.atomic.Value(bool) = .init(false),
watch_done: std.atomic.Value(bool) = .init(false),
/// True when caller-initiated cancellation (`stop`) aborted startup.
cancelled: bool = false,
mutex: std.Io.Mutex = .init,
/// Serializes per-server `host.stop_server` calls so concurrent failures do not post
/// overlapping stop tokens while the stdio host loop drains one child's shutdown.
stop_mutex: std.Io.Mutex = .init,
state_changed: std.Io.Condition = .init,
bg_group: std.Io.Group = .init,
bg_watcher: ?std.Io.Future(void) = null,
bg_stop: ?*const std.atomic.Value(bool) = null,
bg_active: bool = false,
pending_remaining: u32 = 0,

/// One deadline for `initialize` and `tools/list` of all servers together. Each request also
/// stops at the server's own `timeout_ms`; the earlier of the two wins.
pub const STARTUP_TIMEOUT_MS: u32 = 30_000;
/// Maximum bytes retained from a failed stdio server's sanitized stderr ring for diagnostics.
pub const STDERR_TAIL_MAX: usize = 512;
/// The most time the closing DELETE of an HTTP session takes.
const CLOSE_TIMEOUT_MS: u32 = 1_000;
const POLL_MS = 10;

/// Why a stdio server whose command was not found did not start. A stdio server gets no PATH,
/// so a command without a slash is searched only in /usr/bin and /bin.
pub const NOT_FOUND_TEXT = "the MCP server did not start: its command was not found";
pub const BARE_NOT_FOUND_TEXT =
    "the MCP server did not start: its command was not found. A stdio server gets no PATH, " ++
    "so a bare command resolves only in /usr/bin:/bin; give the command's full path in the config";

pub const ServerStatus = enum { pending, ready, failed, timed_out, unsupported };
pub const State = ServerStatus;

/// Closed readiness state for an MCP server namespace.
pub const NamespaceState = enum {
    connecting,
    ready,
    failed,
    timed_out,
};

pub fn namespace_state(status: ServerStatus) NamespaceState {
    return switch (status) {
        .pending => .connecting,
        .ready => .ready,
        .failed, .unsupported => .failed,
        .timed_out => .timed_out,
    };
}

pub const FailurePhase = enum { none, spawn, transport, initialize, tools_list, cancelled };

/// Read-only snapshot of one configured MCP server's namespace readiness and diagnostics.
pub const NamespaceSnapshot = struct {
    id: []const u8,
    transport: config.Transport,
    state: NamespaceState,
    failure_phase: FailurePhase,
    failure_reason: []const u8,
    stderr_tail: []const u8,
};

/// Read-only sanitized diagnostic snapshot for a non-ready MCP server.
pub const ServerDiagnostic = struct {
    id: []const u8,
    transport: config.Transport,
    status: ServerStatus,
    failure_phase: FailurePhase,
    failure_reason: []const u8,
    stderr_tail: []const u8,
};
pub const Entry = struct {
    id: []const u8,
    transport: config.Transport,
    state: ServerStatus = .pending,
    /// Fixed protocol/spawn reason text for callers expecting `Entry.why`; "" when ready.
    why: []const u8 = "",
    failure_phase: FailurePhase = .none,
    /// Sanitized diagnostic reason; "" when ready.
    failure_reason: []const u8 = "",
    /// Optional sanitized stderr tail captured on stdio failure; "" when none.
    stderr_tail: []const u8 = "",
    spawn_index: ?u32 = null,
    arena: std.heap.ArenaAllocator,
    line: stdio.LineChannel = undefined,
    web: http.Channel = undefined,
    channel_live: bool = false,
    client: Client = undefined,
    tools: []const client_module.Tool = &.{},

    pub fn namespace_state(entry: *const Entry) NamespaceState {
        return Servers.namespace_state(entry.state);
    }

    pub fn namespace_snapshot(entry: *const Entry) NamespaceSnapshot {
        return .{
            .id = entry.id,
            .transport = entry.transport,
            .state = Servers.namespace_state(entry.state),
            .failure_phase = entry.failure_phase,
            .failure_reason = entry.failure_reason,
            .stderr_tail = entry.stderr_tail,
        };
    }
};
/// Starts every configured server concurrently and waits until all settle or reach `startup_ms`.
/// Healthy servers become `.ready` and expose their tools even if other servers fail or time out.
/// Caller-initiated `stop` halts all servers cleanly; `startup_ms` is the global deadline.
pub fn start(
    servers: *Servers,
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    configs: []const config.Server,
    sandbox: ?stdio.Sandbox,
    limits: client_module.Limits,
    startup_ms: u32,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}!void {
    try servers.start_async(gpa, io, clock, configs, sandbox, limits, startup_ms, stop);
    servers.finish_startup();
}

/// Starts every configured server concurrently without waiting for slow `initialize`/`tools/list`
/// handshakes to finish. Callers inspect readiness via `namespace_snapshots` / `server_snapshot`
/// and wait on-demand via `wait_server` / `wait_all`, or block for completion via `finish_startup`.
pub fn start_async(
    servers: *Servers,
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    configs: []const config.Server,
    sandbox: ?stdio.Sandbox,
    limits: client_module.Limits,
    startup_ms: u32,
    stop: *const std.atomic.Value(bool),
) error{OutOfMemory}!void {
    assert(configs.len <= config.CONFIGS_MAX);
    servers.* = .{ .gpa = gpa, .io = io, .clock = clock };
    const until = clock.monotonic_ns() +| @as(u64, startup_ms) * std.time.ns_per_ms;
    var spawns: [config.CONFIGS_MAX]stdio.Spawn = undefined;
    var spawn_count: u32 = 0;
    var has_web = false;
    for (configs, 0..) |server, index| {
        servers.entries[index] = .{
            .id = server.id,
            .transport = server.transport,
            .arena = .init(gpa),
        };
        servers.count += 1;
        switch (server.transport) {
            .stdio => {
                spawns[spawn_count] = .{ .argv = server.argv, .env = server.env };
                servers.entries[index].spawn_index = spawn_count;
                spawn_count += 1;
            },
            .http => has_web = true,
        }
    }
    if (stop.load(.acquire)) {
        servers.cancelled = true;
        for (0..servers.count) |index| {
            servers.mark_entry_failed(
                @intCast(index),
                .failed,
                .cancelled,
                protocol.error_text(error.Interrupted),
                protocol.error_text(error.Interrupted),
                "",
            );
        }
        return;
    }
    if (spawn_count > 0) {
        if (servers.host.start(gpa, io, clock, spawns[0..spawn_count], sandbox)) {
            servers.host_live = true;
        } else |_| {}
    }
    if (has_web) {
        servers.web = http.Web.init(gpa, io);
        servers.web_live = true;
    }
    var pending_count: u32 = 0;
    for (configs, servers.entries[0..servers.count], 0..) |server, *entry, index| {
        switch (server.transport) {
            .stdio => {
                if (builtin.os.tag == .windows) {
                    const why = protocol.error_text(error.Unsupported);
                    servers.mark_entry_failed(@intCast(index), .unsupported, .spawn, why, why, "");
                    continue;
                }
                const si = entry.spawn_index.?;
                const fd = if (servers.host_live) servers.host.socket(si) else null;
                if (fd == null) {
                    const not_found = servers.host_live and servers.host.program_not_found(si);
                    const bare = std.mem.findScalar(u8, server.argv[0], '/') == null;
                    const why = if (!not_found)
                        "the MCP server did not start"
                    else if (bare)
                        BARE_NOT_FOUND_TEXT
                    else
                        NOT_FOUND_TEXT;
                    const tail = servers.capture_stderr_tail(entry, si);
                    servers.mark_entry_failed(@intCast(index), .failed, .spawn, why, why, tail);
                    continue;
                }
                entry.line = .{
                    .gpa = gpa,
                    .clock = clock,
                    .fd = fd.?,
                    .message_bytes = limits.message_bytes,
                };
                entry.channel_live = true;
                entry.client = .init(io, clock, entry.line.channel(), limits);
            },
            .http => {
                entry.web = http.Channel.init(
                    &servers.web,
                    server.url,
                    server.headers,
                    limits.message_bytes,
                ) catch |err| {
                    const why = protocol.error_text(err);
                    servers.mark_entry_failed(
                        @intCast(index),
                        status_of_error(err),
                        .transport,
                        why,
                        why,
                        "",
                    );
                    continue;
                };
                entry.channel_live = true;
                entry.client = .init(io, clock, entry.web.channel(), limits);
            },
        }
        entry.client.cap_ns = until;
        pending_count += 1;
    }
    if (pending_count > 0) {
        // One watcher turns caller cancellation (`stop`) and the global startup deadline into
        // `halt`. Individual server failures never set `halt`.
        servers.pending_remaining = pending_count;
        servers.bg_active = true;
        servers.bg_stop = stop;
        servers.bg_watcher = io.concurrent(watch, .{ servers, stop, until }) catch null;
        for (0..servers.count) |index| {
            if (!servers.entries[index].channel_live) continue;
            servers.bg_group.concurrent(io, ready, .{ servers, @as(u32, @intCast(index)) }) catch
                servers.ready(@intCast(index));
        }
        return;
    }
    servers.bg_stop = stop;
    servers.finish_startup();
}

/// Waits for any in-flight background startup launched by `start_async` to finish and releases
/// unused host/web transports.
pub fn finish_startup(servers: *Servers) void {
    if (servers.bg_active) {
        servers.bg_group.await(servers.io) catch |err| switch (err) {
            error.Canceled => servers.io.recancel(),
        };
        servers.watch_done.store(true, .release);
        if (servers.bg_watcher) |*future| {
            future.cancel(servers.io);
            servers.bg_watcher = null;
        }
        servers.bg_active = false;
    }
    // Caller-initiated cancellation halts every server cleanly, even if one finished racing.
    if (servers.bg_stop) |stop| {
        if (stop.load(.acquire)) {
            servers.cancelled = true;
            for (servers.entries[0..servers.count], 0..) |*entry, index| {
                if (entry.state == .ready or entry.state == .pending) {
                    const why = protocol.error_text(error.Interrupted);
                    servers.mark_entry_failed(@intCast(index), .failed, .cancelled, why, why, "");
                }
            }
            servers.release_transports();
            return;
        }
    }
    var ready_stdio: u32 = 0;
    var ready_http: u32 = 0;
    for (servers.entries[0..servers.count]) |entry| {
        if (entry.state != .ready) continue;
        switch (entry.transport) {
            .stdio => ready_stdio += 1,
            .http => ready_http += 1,
        }
    }
    if (ready_stdio == 0 and servers.host_live) {
        servers.host.deinit();
        servers.host_live = false;
    }
    if (ready_http == 0 and servers.web_live) {
        servers.web.deinit();
        servers.web_live = false;
    }
}

/// Returns the first non-ready entry when startup produced zero ready servers (or was
/// cancelled by the caller); returns null when at least one server is ready or none were
/// configured. Use `degraded_servers` / `status_summary` to inspect partial failures.
pub fn failure(servers: *const Servers) ?*const Entry {
    if (servers.count == 0) return null;
    if (!servers.cancelled and servers.ready_count() > 0) return null;
    for (servers.entries[0..servers.count]) |*entry| {
        if (entry.state != .ready) return entry;
    }
    return null;
}

/// Read-only slice of all configured server entries and their current statuses.
pub fn statuses(servers: *const Servers) []const Entry {
    return servers.entries[0..servers.count];
}

/// Non-blocking snapshot of one configured server's namespace state, or null if not configured.
pub fn server_snapshot(servers: *Servers, id: []const u8) ?NamespaceSnapshot {
    servers.mutex.lockUncancelable(servers.io);
    defer servers.mutex.unlock(servers.io);
    for (servers.entries[0..servers.count]) |*entry| {
        if (std.mem.eql(u8, entry.id, id)) return entry.namespace_snapshot();
    }
    return null;
}

/// Non-blocking snapshots of all configured servers in config order.
pub fn namespace_snapshots(
    servers: *Servers,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]NamespaceSnapshot {
    servers.mutex.lockUncancelable(servers.io);
    defer servers.mutex.unlock(servers.io);
    const out = try arena.alloc(NamespaceSnapshot, servers.count);
    for (servers.entries[0..servers.count], out) |*entry, *dst| {
        dst.* = entry.namespace_snapshot();
    }
    return out;
}

/// Bounded on-demand wait for one configured server by id. Returns its resulting snapshot, or null
/// if not configured. If the server is still `.connecting` when `timeout_ms` elapses (or `stop` is
/// set), returns `.state = .connecting` without aborting background startup.
pub fn wait_server(
    servers: *Servers,
    id: []const u8,
    timeout_ms: u32,
    stop: ?*const std.atomic.Value(bool),
) ?NamespaceSnapshot {
    servers.mutex.lockUncancelable(servers.io);
    defer servers.mutex.unlock(servers.io);
    const entry = for (servers.entries[0..servers.count]) |*candidate| {
        if (std.mem.eql(u8, candidate.id, id)) break candidate;
    } else return null;
    const deadline_ns = servers.clock.monotonic_ns() +|
        @as(u64, timeout_ms) * std.time.ns_per_ms;
    while (entry.state == .pending) {
        if (stop) |flag| {
            if (flag.load(.acquire)) break;
        }
        const now = servers.clock.monotonic_ns();
        if (now >= deadline_ns) break;
        const slice_ns = @min(deadline_ns - now, @as(u64, POLL_MS) * std.time.ns_per_ms);
        const timeout: std.Io.Timeout = .{
            .duration = .{ .raw = .fromNanoseconds(@intCast(slice_ns)), .clock = .awake },
        };
        servers.state_changed.waitTimeout(servers.io, &servers.mutex, timeout) catch |err| {
            switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            }
        };
    }
    return entry.namespace_snapshot();
}

/// Bounded on-demand wait for all still-connecting servers up to `timeout_ms` (or `stop`).
pub fn wait_all(
    servers: *Servers,
    timeout_ms: u32,
    stop: ?*const std.atomic.Value(bool),
) void {
    servers.mutex.lockUncancelable(servers.io);
    defer servers.mutex.unlock(servers.io);
    const deadline_ns = servers.clock.monotonic_ns() +|
        @as(u64, timeout_ms) * std.time.ns_per_ms;
    while (servers.pending_remaining > 0) {
        if (stop) |flag| {
            if (flag.load(.acquire)) break;
        }
        const now = servers.clock.monotonic_ns();
        if (now >= deadline_ns) break;
        const slice_ns = @min(deadline_ns - now, @as(u64, POLL_MS) * std.time.ns_per_ms);
        const timeout: std.Io.Timeout = .{
            .duration = .{ .raw = .fromNanoseconds(@intCast(slice_ns)), .clock = .awake },
        };
        servers.state_changed.waitTimeout(servers.io, &servers.mutex, timeout) catch |err| {
            switch (err) {
                error.Timeout => {},
                error.Canceled => break,
            }
        };
    }
}

/// Returns the ready server's client and tool list, or null when not configured or not `.ready`.
pub fn listed_server(servers: *Servers, id: []const u8) ?tools_module.Listed {
    servers.mutex.lockUncancelable(servers.io);
    defer servers.mutex.unlock(servers.io);
    for (servers.entries[0..servers.count]) |*entry| {
        if (!std.mem.eql(u8, entry.id, id)) continue;
        if (entry.state != .ready) return null;
        return .{
            .server = entry.id,
            .client = &entry.client,
            .tools = entry.tools,
        };
    }
    return null;
}

pub fn ready_count(servers: *const Servers) u32 {
    var n: u32 = 0;
    for (servers.entries[0..servers.count]) |entry| {
        if (entry.state == .ready) n += 1;
    }
    return n;
}

pub fn degraded_count(servers: *const Servers) u32 {
    return servers.count - servers.ready_count();
}
/// Returns sanitized diagnostic records for every non-ready server, in config order.
pub fn degraded_servers(
    servers: *const Servers,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]ServerDiagnostic {
    var out: std.ArrayList(ServerDiagnostic) = .empty;
    for (servers.entries[0..servers.count]) |entry| {
        if (entry.state == .ready) continue;
        try out.append(arena, .{
            .id = entry.id,
            .transport = entry.transport,
            .status = entry.state,
            .failure_phase = entry.failure_phase,
            .failure_reason = entry.failure_reason,
            .stderr_tail = entry.stderr_tail,
        });
    }
    return out.items;
}

/// Formats a concise, sanitized human/UI status summary covering ready and degraded servers.
pub fn status_summary(
    servers: *const Servers,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]u8 {
    if (servers.count == 0) return arena.dupe(u8, "mcp: 0 servers configured");
    const ready_n = servers.ready_count();
    const degraded_n = servers.count - ready_n;
    if (degraded_n == 0) {
        return arena.print("mcp: {d}/{d} ready", .{ ready_n, servers.count });
    }
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(
        arena,
        try arena.print("mcp: {d}/{d} ready, {d} degraded: ", .{
            ready_n,
            servers.count,
            degraded_n,
        }),
    );
    var written: u32 = 0;
    for (servers.entries[0..servers.count]) |entry| {
        if (entry.state == .ready) continue;
        if (written > 0) try buf.appendSlice(arena, "; ");
        try buf.appendSlice(
            arena,
            try arena.print("{s} [{s}/{s}: {s}", .{
                entry.id,
                @tagName(entry.state),
                @tagName(entry.failure_phase),
                entry.failure_reason,
            }),
        );
        if (entry.stderr_tail.len > 0) {
            const compact = try compact_single_line(arena, entry.stderr_tail);
            if (compact.len > 0) {
                try buf.appendSlice(arena, ", stderr: ");
                try buf.appendSlice(arena, compact);
            }
        }
        try buf.append(arena, ']');
        written += 1;
    }
    return buf.items;
}

fn compact_single_line(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]u8 {
    var out: std.ArrayList(u8) = .empty;
    var pending_sep = false;
    for (text) |b| {
        if (b == '\n' or b == '\r') {
            if (out.items.len > 0) pending_sep = true;
            continue;
        }
        if (b == '\t') {
            if (out.items.len > 0 and !pending_sep) try out.append(arena, ' ');
            continue;
        }
        if (pending_sep) {
            try out.appendSlice(arena, " | ");
            pending_sep = false;
        }
        try out.append(arena, b);
    }
    return out.items;
}

fn status_of_error(err: protocol.Error) ServerStatus {
    return switch (err) {
        error.Timeout => .timed_out,
        error.Unsupported => .unsupported,
        else => .failed,
    };
}

fn mark_entry_failed(
    servers: *Servers,
    index: u32,
    status: ServerStatus,
    phase: FailurePhase,
    why: []const u8,
    reason: []const u8,
    tail: []const u8,
) void {
    const entry = &servers.entries[index];
    entry.state = status;
    entry.failure_phase = phase;
    entry.why = why;
    entry.failure_reason = reason;
    entry.stderr_tail = tail;
}

fn capture_stderr_tail(servers: *Servers, entry: *Entry, spawn_index: u32) []const u8 {
    if (!servers.host_live) return "";
    var tail_buf: [STDERR_TAIL_MAX]u8 = undefined;
    const raw_tail = servers.host.stderr_tail(spawn_index, &tail_buf);
    const trimmed = std.mem.trim(u8, raw_tail, " \t\n\r");
    if (trimmed.len == 0) return "";
    return entry.arena.allocator().dupe(u8, trimmed) catch "";
}

/// Tears down ONLY the failed entry's channel and stdio child, and records its sanitized status.
fn fail_live_entry(servers: *Servers, index: u32, phase: FailurePhase, err: protocol.Error) void {
    const entry = &servers.entries[index];
    const why = protocol.error_text(err);
    const reason: []const u8 = if (err == error.Remote) blk: {
        if (entry.client.last_remote_error) |remote| {
            const msg = remote.message();
            if (msg.len > 0) {
                break :blk entry.arena.allocator().print(
                    "{s} ({d}: {s})",
                    .{ why, remote.code, msg },
                ) catch why;
            }
            break :blk entry.arena.allocator().print("{s} ({d})", .{ why, remote.code }) catch why;
        }
        break :blk why;
    } else why;
    if (entry.channel_live) {
        switch (entry.transport) {
            .stdio => entry.line.deinit(),
            .http => {
                entry.web.close(CLOSE_TIMEOUT_MS) catch |close_err|
                    std.log.debug("mcp: close {s}: {t}", .{ entry.id, close_err });
                entry.web.deinit();
            },
        }
        entry.channel_live = false;
    }
    var tail: []const u8 = "";
    if (entry.transport == .stdio and servers.host_live) {
        if (entry.spawn_index) |si| {
            servers.stop_mutex.lockUncancelable(servers.io);
            defer servers.stop_mutex.unlock(servers.io);
            servers.host.stop_server(si);
            tail = servers.capture_stderr_tail(entry, si);
        }
    }
    servers.mutex.lockUncancelable(servers.io);
    servers.mark_entry_failed(index, status_of_error(err), phase, why, reason, tail);
    if (servers.pending_remaining > 0) {
        if (servers.pending_remaining == 0) servers.watch_done.store(true, .release);
    }
    servers.mutex.unlock(servers.io);
    servers.state_changed.broadcast(servers.io);
}

/// Sets `halt` at the caller's stop or at `until`; a cancel or `watch_done` ends it early.
/// Each pass waits up to POLL_MS; the startup deadline bounds the passes.
fn watch(servers: *Servers, stop: *const std.atomic.Value(bool), until: u64) void {
    while (!servers.halt.load(.acquire) and !servers.watch_done.load(.acquire)) {
        if (stop.load(.acquire) or servers.clock.monotonic_ns() >= until) {
            servers.halt.store(true, .release);
            return;
        }
        servers.io.sleep(.fromMilliseconds(POLL_MS), .awake) catch return;
    }
}

fn ready(servers: *Servers, index: u32) void {
    const entry = &servers.entries[index];
    const arena = entry.arena.allocator();
    entry.client.handshake(arena, &servers.halt) catch |err| {
        const phase: FailurePhase = if (err == error.Interrupted) .cancelled else .initialize;
        return servers.fail_live_entry(index, phase, err);
    };
    const tools = if (entry.client.has_tools)
        entry.client.list_tools(arena, &servers.halt) catch |err| {
            const phase: FailurePhase = if (err == error.Interrupted) .cancelled else .tools_list;
            return servers.fail_live_entry(index, phase, err);
        }
    else
        &.{};
    servers.mutex.lockUncancelable(servers.io);
    entry.tools = tools;
    // A new session after a 404 must list these same tools.
    entry.client.published = entry.tools;
    entry.client.cap_ns = std.math.maxInt(u64);
    entry.state = .ready;
    if (servers.pending_remaining > 0) {
        servers.pending_remaining -= 1;
        if (servers.pending_remaining == 0) servers.watch_done.store(true, .release);
    }
    servers.mutex.unlock(servers.io);
    servers.state_changed.broadcast(servers.io);
}

/// The ready servers, for `tools.Set.build`; only healthy servers are included. Lives in `arena`.
pub fn listed(
    servers: *Servers,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]tools_module.Listed {
    servers.mutex.lockUncancelable(servers.io);
    defer servers.mutex.unlock(servers.io);
    var out: std.ArrayList(tools_module.Listed) = .empty;
    for (servers.entries[0..servers.count]) |*entry| {
        if (entry.state != .ready) continue;
        try out.append(arena, .{
            .server = entry.id,
            .client = &entry.client,
            .tools = entry.tools,
        });
    }
    return out.items;
}

/// Kills and reaps remaining children and closes remaining connections while preserving entry
/// status and diagnostics.
fn release_transports(servers: *Servers) void {
    if (servers.host_live) servers.host.deinit();
    servers.host_live = false;
    for (servers.entries[0..servers.count]) |*entry| {
        if (!entry.channel_live) continue;
        switch (entry.transport) {
            .stdio => entry.line.deinit(),
            .http => {
                entry.web.close(CLOSE_TIMEOUT_MS) catch |err|
                    std.log.debug("mcp: close {s}: {t}", .{ entry.id, err });
                entry.web.deinit();
            },
        }
        entry.channel_live = false;
    }
    if (servers.web_live) servers.web.deinit();
    servers.web_live = false;
}

/// Ends every server: cancels any in-flight background startup, kills and reaps children,
/// and closes connections.
pub fn deinit(servers: *Servers) void {
    if (servers.bg_active) {
        servers.halt.store(true, .release);
        servers.watch_done.store(true, .release);
        servers.bg_group.await(servers.io) catch |err| switch (err) {
            error.Canceled => servers.io.recancel(),
        };
        if (servers.bg_watcher) |*future| {
            future.cancel(servers.io);
            servers.bg_watcher = null;
        }
        servers.bg_active = false;
    }
    servers.release_transports();
    for (servers.entries[0..servers.count]) |*entry| entry.arena.deinit();
    servers.* = undefined;
}
const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;

/// The fake stdio MCP server built by build.zig (server/tests/mcp/fake_server.zig); `mode` is
/// its argv[1]: `serve` answers, the others crash, hang or break the protocol.
const FAKE_MCP = @import("test_options").fake_mcp;

fn fake_server(id: []const u8, comptime mode: []const u8) config.Server {
    return .{ .id = id, .transport = .stdio, .argv = &.{ FAKE_MCP, mode }, .env = &.{} };
}

fn start_test(
    servers: *Servers,
    system: *SystemClock,
    configs: []const config.Server,
    limits: client_module.Limits,
    startup_ms: u32,
    stop: *const std.atomic.Value(bool),
) !void {
    try servers.start(
        testing.allocator,
        testing.io,
        system.clock(),
        configs,
        null,
        limits,
        startup_ms,
        stop,
    );
}

test "mcp servers: stdio servers start and answer; a crash during a call reports and nothing hangs" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{ fake_server("good", "serve"), fake_server("more", "serve") };
    var servers: Servers = undefined;
    try start_test(
        &servers,
        &system,
        &configs,
        .{ .timeout_ms = 2_000 },
        STARTUP_TIMEOUT_MS,
        &stop,
    );
    defer servers.deinit();
    try testing.expect(servers.failure() == null);
    try testing.expectEqual(State.ready, servers.entries[0].state);
    try testing.expectEqual(State.ready, servers.entries[1].state);
    // The startup deadline is gone after the start.
    try testing.expectEqual(std.math.maxInt(u64), servers.entries[0].client.cap_ns);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed_tools = try servers.listed(arena);
    try testing.expectEqual(@as(usize, 2), listed_tools.len);
    var set = try tools_module.Set.build(
        arena,
        @import("../agent/tools.zig").Tools.none,
        listed_tools,
    );
    const tools = set.tools();
    try testing.expectEqualStrings("mcp__good__echo", tools.schemas()[0].name);
    const first = tools.run(
        arena,
        .{ .id = "c1", .name = "mcp__good__echo", .args_json = "{}" },
        &stop,
    );
    try testing.expectEqualStrings("ok", first.text);
    // The server crashes during a call: the call reports it, the next call too, and nothing hangs.
    const crashed = tools.run(
        arena,
        .{ .id = "c2", .name = "mcp__good__echo", .args_json = "{\"crash\":1}" },
        &stop,
    );
    try testing.expect(crashed.is_error);
    try testing.expectEqualStrings("the MCP server ended the connection (good)", crashed.text);
    try testing.expect(tools.run(
        arena,
        .{ .id = "c3", .name = "mcp__good__echo", .args_json = "{}" },
        &stop,
    ).is_error);
    try testing.expectEqualStrings(
        "ok",
        tools.run(arena, .{ .id = "c4", .name = "mcp__more__echo", .args_json = "{}" }, &stop).text,
    );
}

test "mcp servers: failures and timeouts isolate per server while healthy servers serve tools" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    // When one server crashes and another times out, the healthy server still becomes ready
    // and serves its tools, while failed/timed-out servers are stopped and report diagnostics.
    {
        const configs = [_]config.Server{
            fake_server("good", "serve"),
            fake_server("crash", "crash"),
            fake_server("hang", "hang"),
        };
        var servers: Servers = undefined;
        const started = system.clock().monotonic_ns();
        try start_test(
            &servers,
            &system,
            &configs,
            .{ .timeout_ms = 300 },
            STARTUP_TIMEOUT_MS,
            &stop,
        );
        defer servers.deinit();
        try testing.expect(system.clock().monotonic_ns() - started < 5 * std.time.ns_per_s);
        try testing.expect(servers.failure() == null);
        try testing.expect(servers.host_live);
        try testing.expectEqual(@as(u32, 1), servers.ready_count());
        try testing.expectEqual(@as(u32, 2), servers.degraded_count());
        try testing.expectEqual(ServerStatus.ready, servers.entries[0].state);
        try testing.expectEqual(ServerStatus.failed, servers.entries[1].state);
        try testing.expectEqual(FailurePhase.initialize, servers.entries[1].failure_phase);
        try testing.expectEqualStrings(protocol.error_text(error.Closed), servers.entries[1].why);
        try testing.expect(!servers.entries[1].channel_live);
        try testing.expectEqual(ServerStatus.timed_out, servers.entries[2].state);
        try testing.expectEqual(FailurePhase.initialize, servers.entries[2].failure_phase);
        try testing.expectEqualStrings(protocol.error_text(error.Timeout), servers.entries[2].why);
        try testing.expect(!servers.entries[2].channel_live);

        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const listed_tools = try servers.listed(arena);
        try testing.expectEqual(@as(usize, 1), listed_tools.len);
        try testing.expectEqualStrings("good", listed_tools[0].server);
        var set = try tools_module.Set.build(
            arena,
            @import("../agent/tools.zig").Tools.none,
            listed_tools,
        );
        const res = set.tools().run(
            arena,
            .{ .id = "c1", .name = "mcp__good__echo", .args_json = "{}" },
            &stop,
        );
        try testing.expect(!res.is_error);
        try testing.expectEqualStrings("ok", res.text);

        const degraded = try servers.degraded_servers(arena);
        try testing.expectEqual(@as(usize, 2), degraded.len);
        try testing.expectEqualStrings("crash", degraded[0].id);
        try testing.expectEqual(ServerStatus.failed, degraded[0].status);
        try testing.expectEqualStrings("hang", degraded[1].id);
        try testing.expectEqual(ServerStatus.timed_out, degraded[1].status);

        const summary = try servers.status_summary(arena);
        try testing.expect(std.mem.startsWith(u8, summary, "mcp: 1/3 ready, 2 degraded: "));
        try testing.expect(std.mem.find(u8, summary, "crash [failed/initialize:") != null);
        try testing.expect(std.mem.find(u8, summary, "hang [timed_out/initialize:") != null);
    }
    // A missing binary fails only itself; the healthy sibling still becomes ready and serves.
    {
        const configs = [_]config.Server{
            fake_server("good", "serve"),
            .{
                .id = "missing",
                .transport = .stdio,
                .argv = &.{"/nonexistent/mcp-server"},
                .env = &.{},
            },
        };
        var servers: Servers = undefined;
        try start_test(&servers, &system, &configs, .{}, STARTUP_TIMEOUT_MS, &stop);
        defer servers.deinit();
        try testing.expect(servers.failure() == null);
        try testing.expectEqual(ServerStatus.ready, servers.entries[0].state);
        try testing.expectEqual(ServerStatus.failed, servers.entries[1].state);
        try testing.expectEqual(FailurePhase.spawn, servers.entries[1].failure_phase);
        try testing.expectEqualStrings(NOT_FOUND_TEXT, servers.entries[1].failure_reason);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const listed_tools = try servers.listed(arena_state.allocator());
        try testing.expectEqual(@as(usize, 1), listed_tools.len);
        try testing.expectEqualStrings("good", listed_tools[0].server);
    }
    // When every server fails to spawn, `failure()` reports it and the host stops.
    {
        const configs = [_]config.Server{
            .{
                .id = "missing",
                .transport = .stdio,
                .argv = &.{"/nonexistent/mcp-server"},
                .env = &.{},
            },
        };
        var servers: Servers = undefined;
        try start_test(&servers, &system, &configs, .{}, STARTUP_TIMEOUT_MS, &stop);
        defer servers.deinit();
        try testing.expectEqualStrings("missing", servers.failure().?.id);
        try testing.expectEqualStrings(NOT_FOUND_TEXT, servers.failure().?.why);
        try testing.expect(!servers.host_live);
    }
    // A bare command is searched only in /usr/bin:/bin: the stdio server gets no PATH.
    {
        const configs = [_]config.Server{
            .{
                .id = "bare",
                .transport = .stdio,
                .argv = &.{"ymir-no-such-mcp-server"},
                .env = &.{},
            },
        };
        var servers: Servers = undefined;
        try start_test(&servers, &system, &configs, .{}, STARTUP_TIMEOUT_MS, &stop);
        defer servers.deinit();
        try testing.expectEqualStrings("bare", servers.failure().?.id);
        try testing.expectEqualStrings(BARE_NOT_FOUND_TEXT, servers.failure().?.why);
        try testing.expect(!servers.host_live);
    }
}

test "mcp servers: failing stdio server attaches sanitized stderr tail while sibling stays ready" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{
        .{
            .id = "noisy_fail",
            .transport = .stdio,
            .argv = &.{
                "/bin/sh",
                "-c",
                "printf '\\033[31mboot failed\\033[0m: SECRET_TOKEN=topsecret99\\n' >&2; exit 2",
            },
            .env = &.{"PATH=/usr/bin:/bin"},
        },
        fake_server("healthy", "serve"),
    };
    var servers: Servers = undefined;
    try start_test(
        &servers,
        &system,
        &configs,
        .{ .timeout_ms = 2_000 },
        STARTUP_TIMEOUT_MS,
        &stop,
    );
    defer servers.deinit();
    try testing.expect(servers.failure() == null);
    try testing.expectEqual(ServerStatus.failed, servers.entries[0].state);
    try testing.expectEqual(ServerStatus.ready, servers.entries[1].state);
    try testing.expectEqualStrings(
        "boot failed: SECRET_TOKEN=[REDACTED]",
        servers.entries[0].stderr_tail,
    );
    try testing.expect(std.mem.find(u8, servers.entries[0].stderr_tail, "topsecret99") == null);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const summary = try servers.status_summary(arena);
    try testing.expect(
        std.mem.find(u8, summary, "stderr: boot failed: SECRET_TOKEN=[REDACTED]") != null,
    );
    try testing.expect(std.mem.find(u8, summary, "topsecret99") == null);
}

test "mcp servers: one startup deadline for all servers; each request also stops at its own limit" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{
        fake_server("slow", "hang"),
        fake_server("late", "hang"),
    };
    // The startup deadline comes first: 300 ms for both together, not 20 s each.
    {
        var servers: Servers = undefined;
        const started = system.clock().monotonic_ns();
        try start_test(&servers, &system, &configs, .{ .timeout_ms = 20_000 }, 300, &stop);
        defer servers.deinit();
        try testing.expect(system.clock().monotonic_ns() - started < 3 * std.time.ns_per_s);
        try testing.expectEqualStrings(protocol.error_text(error.Timeout), servers.failure().?.why);
    }
    // The server's own limit comes first.
    {
        var servers: Servers = undefined;
        const started = system.clock().monotonic_ns();
        try start_test(&servers, &system, &configs, .{ .timeout_ms = 300 }, 20_000, &stop);
        defer servers.deinit();
        try testing.expect(system.clock().monotonic_ns() - started < 3 * std.time.ns_per_s);
        try testing.expectEqualStrings(protocol.error_text(error.Timeout), servers.failure().?.why);
    }
}

test "mcp servers: a request past its deadline is a timeout, also when the stop is set" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // At the startup deadline the start also sets the stop of every request. A request whose
    // thread wakes after that must still report the timeout, not an interrupt.
    var system: SystemClock = .init(testing.io);
    var pair: [2]std.c.fd_t = undefined;
    try testing.expectEqual(
        @as(c_int, 0),
        std.c.socketpair(std.c.AF.UNIX, std.c.SOCK.STREAM, 0, &pair),
    );
    defer for (pair) |fd| {
        _ = std.c.close(fd);
    };
    var line: stdio.LineChannel = .{
        .gpa = testing.allocator,
        .clock = system.clock(),
        .fd = pair[0],
        .message_bytes = 1024,
    };
    defer line.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const stop: std.atomic.Value(bool) = .init(true);
    const channel = line.channel();
    try testing.expectError(error.Timeout, channel.receive(arena_state.allocator(), 0, &stop));
    // Before the deadline the stop ends the request.
    try testing.expectError(
        error.Interrupted,
        channel.receive(arena_state.allocator(), std.math.maxInt(u64), &stop),
    );
}

test "mcp servers: a stdio server that breaks the protocol or a bound is refused" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const cases = [_]struct { server: config.Server, why: protocol.Error }{
        .{ .server = fake_server("text", "text"), .why = error.Protocol },
        .{ .server = fake_server("long", "long"), .why = error.Limit },
        .{ .server = fake_server("twice", "twice"), .why = error.Protocol },
        .{ .server = fake_server("version", "version"), .why = error.Protocol },
    };
    for (cases) |case| {
        var servers: Servers = undefined;
        try start_test(
            &servers,
            &system,
            &.{case.server},
            .{ .timeout_ms = 2_000, .message_bytes = 1024 },
            STARTUP_TIMEOUT_MS,
            &stop,
        );
        defer servers.deinit();
        try testing.expectEqualStrings(protocol.error_text(case.why), servers.failure().?.why);
    }
}

test "mcp servers: a stop ends a start that waits" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(true);
    const configs = [_]config.Server{fake_server("hang", "sleep")};
    var servers: Servers = undefined;
    const started = system.clock().monotonic_ns();
    try servers.start(
        testing.allocator,
        testing.io,
        system.clock(),
        &configs,
        null,
        .{ .timeout_ms = 20_000 },
        STARTUP_TIMEOUT_MS,
        &stop,
    );
    defer servers.deinit();
    try testing.expect(system.clock().monotonic_ns() - started < 5 * std.time.ns_per_s);
    try testing.expectEqualStrings("interrupted", servers.failure().?.why);

    // Caller-initiated cancellation mid-start halts all servers (including healthy siblings).
    var mid_stop: std.atomic.Value(bool) = .init(false);
    const Trigger = struct {
        fn fire(io: std.Io, flag: *std.atomic.Value(bool)) void {
            io.sleep(.fromMilliseconds(80), .awake) catch return;
            flag.store(true, .release);
        }
    };
    var trigger = try testing.io.concurrent(Trigger.fire, .{ testing.io, &mid_stop });
    const mixed = [_]config.Server{
        fake_server("good", "serve"),
        fake_server("hang", "sleep"),
    };
    var mid_servers: Servers = undefined;
    const mid_started = system.clock().monotonic_ns();
    try start_test(
        &mid_servers,
        &system,
        &mixed,
        .{ .timeout_ms = 20_000 },
        STARTUP_TIMEOUT_MS,
        &mid_stop,
    );
    trigger.await(testing.io);
    defer mid_servers.deinit();
    try testing.expect(system.clock().monotonic_ns() - mid_started < 5 * std.time.ns_per_s);
    try testing.expect(!mid_servers.host_live);
    try testing.expectEqual(@as(u32, 0), mid_servers.ready_count());
    try testing.expectEqualStrings("interrupted", mid_servers.failure().?.why);
}

// The metric of P8: the time of one MCP call through the client and a local stdio server.
test "mcp servers: call overhead with a local server" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{fake_server("fake", "serve")};
    var servers: Servers = undefined;
    try servers.start(
        testing.allocator,
        testing.io,
        system.clock(),
        &configs,
        null,
        .{},
        STARTUP_TIMEOUT_MS,
        &stop,
    );
    defer servers.deinit();
    try testing.expectEqual(State.ready, servers.entries[0].state);
    const CALLS = 200;
    var samples: [CALLS]u64 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (&samples) |*sample| {
        _ = arena_state.reset(.retain_capacity);
        const started = system.clock().monotonic_ns();
        const result = try servers.entries[0].client.call(
            arena_state.allocator(),
            "echo",
            "{\"text\":\"x\"}",
            &stop,
        );
        sample.* = system.clock().monotonic_ns() - started;
        try testing.expectEqualStrings("ok", result.text);
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    try metric.line("mcp call overhead (Debug, stdio Zig server, {d} calls): p50 {d} us, p90 " ++
        "{d} us, max {d} us", .{
        CALLS, samples[CALLS / 2] / 1000, samples[CALLS * 9 / 10] / 1000, samples[CALLS - 1] / 1000,
    });
}

test "mcp servers: start_async is non-blocking, wait_server resolves on demand, deinit cleans up" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{
        fake_server("good", "serve"),
        fake_server("crash", "crash"),
        fake_server("slow", "hang"),
    };
    var servers: Servers = undefined;
    const started = system.clock().monotonic_ns();
    try servers.start_async(
        testing.allocator,
        testing.io,
        system.clock(),
        &configs,
        null,
        .{ .timeout_ms = 20_000 },
        STARTUP_TIMEOUT_MS,
        &stop,
    );
    defer servers.deinit();
    // start_async must return promptly without waiting for the hanging server.
    try testing.expect(system.clock().monotonic_ns() - started < 2 * std.time.ns_per_s);

    // Waiting on-demand for `good` resolves to `.ready` and exposes its tool.
    const good = servers.wait_server("good", 2_000, &stop) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(NamespaceState.ready, good.state);
    try testing.expect(servers.listed_server("good") != null);

    // Waiting on-demand for `crash` resolves to `.failed` with phase/reason diagnostics.
    const crashed = servers.wait_server("crash", 2_000, &stop) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(NamespaceState.failed, crashed.state);
    try testing.expectEqual(FailurePhase.initialize, crashed.failure_phase);
    try testing.expect(crashed.failure_reason.len > 0);

    // Bounded wait on `slow` returns `.connecting` after timeout without aborting background start.
    const slow_wait_started = system.clock().monotonic_ns();
    const slow = servers.wait_server("slow", 60, &stop) orelse return error.TestUnexpectedResult;
    try testing.expect(system.clock().monotonic_ns() - slow_wait_started < 2 * std.time.ns_per_s);
    try testing.expectEqual(NamespaceState.connecting, slow.state);
    try testing.expectEqual(NamespaceState.connecting, servers.server_snapshot("slow").?.state);
}
