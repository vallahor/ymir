//! The MCP servers of one session: each trusted server starts (stdio through the server
//! host, HTTP through the provider transport), shakes hands and lists its tools, all at once
//! under one startup deadline. The first server that fails stops the start of all: every
//! child is killed and no MCP tool is offered; the session goes on without them. A reload
//! makes a new `Servers` at an idle boundary and ends the old one, with all its children.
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
/// The index of the server whose failure stopped the start; NONE when all started.
failed: std.atomic.Value(u32) = .init(NONE),
/// Set by the first failure or by the caller's stop: the other starts end.
halt: std.atomic.Value(bool) = .init(false),

/// One deadline for `initialize` and `tools/list` of all servers together. Each request also
/// stops at the server's own `timeout_ms`; the earlier of the two wins.
pub const STARTUP_TIMEOUT_MS: u32 = 30_000;
/// The most time the closing DELETE of an HTTP session takes.
const CLOSE_TIMEOUT_MS: u32 = 1_000;
const POLL_MS = 10;
const NONE: u32 = std.math.maxInt(u32);

/// Why a stdio server whose command was not found did not start. A stdio server gets no PATH,
/// so a command without a slash is searched only in /usr/bin and /bin.
pub const NOT_FOUND_TEXT = "the MCP server did not start: its command was not found";
pub const BARE_NOT_FOUND_TEXT =
    "the MCP server did not start: its command was not found. A stdio server gets no PATH, " ++
    "so a bare command resolves only in /usr/bin:/bin; give the command's full path in the config";

pub const State = enum { ready, failed };

pub const Entry = struct {
    id: []const u8,
    transport: config.Transport,
    state: State = .failed,
    /// Why the server is out (a fixed text); "" when ready.
    why: []const u8 = "",
    arena: std.heap.ArenaAllocator,
    line: stdio.LineChannel = undefined,
    web: http.Channel = undefined,
    channel_live: bool = false,
    client: Client = undefined,
    tools: []const client_module.Tool = &.{},
};

/// Starts every server and waits for all to be ready, or for the first failure (then
/// nothing stays: see `failure`). `stop` ends the waits; `startup_ms` is the one
/// deadline of the whole start (`STARTUP_TIMEOUT_MS` outside tests).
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
    assert(configs.len <= config.CONFIGS_MAX);
    servers.* = .{ .gpa = gpa, .io = io, .clock = clock };
    const until = clock.monotonic_ns() +| @as(u64, startup_ms) * std.time.ns_per_ms;
    var spawns: [config.CONFIGS_MAX]stdio.Spawn = undefined;
    var spawn_of: [config.CONFIGS_MAX]u32 = undefined;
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
                spawn_of[index] = spawn_count;
                spawn_count += 1;
            },
            .http => has_web = true,
        }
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
    for (configs, servers.entries[0..servers.count], 0..) |server, *entry, index| {
        switch (server.transport) {
            .stdio => {
                if (builtin.os.tag == .windows) {
                    servers.fail(@intCast(index), protocol.error_text(error.Unsupported));
                    continue;
                }
                const fd = if (servers.host_live) servers.host.socket(spawn_of[index]) else null;
                if (fd == null) {
                    const not_found = servers.host_live and
                        servers.host.program_not_found(spawn_of[index]);
                    const bare = std.mem.findScalar(u8, server.argv[0], '/') == null;
                    const why = if (!not_found)
                        "the MCP server did not start"
                    else if (bare)
                        BARE_NOT_FOUND_TEXT
                    else
                        NOT_FOUND_TEXT;
                    servers.fail(@intCast(index), why);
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
                    servers.fail(@intCast(index), protocol.error_text(err));
                    continue;
                };
                entry.channel_live = true;
                entry.client = .init(io, clock, entry.web.channel(), limits);
            },
        }
        entry.client.cap_ns = until;
    }
    if (servers.failure() == null) {
        // One watcher turns the caller's stop and the startup deadline into `halt`. When
        // it cannot start, the requests still end at the same deadline.
        var watcher: ?std.Io.Future(void) =
            io.concurrent(watch, .{ servers, stop, until }) catch null;
        // Each server shakes hands and lists its tools as its own concurrent task; when
        // none can start, here.
        var group: std.Io.Group = .init;
        for (0..servers.count) |index| {
            group.concurrent(io, ready, .{ servers, @as(u32, @intCast(index)) }) catch
                servers.ready(@intCast(index));
        }
        group.await(io) catch |err| switch (err) {
            error.Canceled => io.recancel(),
        };
        if (watcher) |*future| future.cancel(io);
    }
    if (servers.failure() != null) {
        servers.release();
        return;
    }
    for (servers.entries[0..servers.count]) |*entry| {
        entry.client.cap_ns = std.math.maxInt(u64);
        entry.state = .ready;
    }
}

/// The server whose failure stopped the start, with why; null when all started.
pub fn failure(servers: *const Servers) ?*const Entry {
    const index = servers.failed.load(.acquire);
    return if (index == NONE) null else &servers.entries[index];
}

/// Records the first failure and ends the other starts.
fn fail(servers: *Servers, index: u32, why: []const u8) void {
    servers.entries[index].why = why;
    _ = servers.failed.cmpxchgStrong(NONE, index, .acq_rel, .acquire);
    servers.halt.store(true, .release);
}

/// Sets `halt` at the caller's stop or at `until`, then ends; a cancel ends it before.
/// Each pass waits up to POLL_MS; the startup deadline bounds the passes.
fn watch(servers: *Servers, stop: *const std.atomic.Value(bool), until: u64) void {
    while (!servers.halt.load(.acquire)) {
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
    entry.client.handshake(arena, &servers.halt) catch |err|
        return servers.fail(index, protocol.error_text(err));
    entry.tools = if (entry.client.has_tools)
        entry.client.list_tools(arena, &servers.halt) catch |err| {
            return servers.fail(index, protocol.error_text(err));
        }
    else
        &.{};
    // A new session after a 404 must list these same tools.
    entry.client.published = entry.tools;
}

/// The ready servers, for `tools.Set.build`; none after a failed start. Lives in `arena`.
pub fn listed(
    servers: *Servers,
    arena: std.mem.Allocator,
) error{OutOfMemory}![]tools_module.Listed {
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

/// Kills and reaps the children and closes the connections; an open HTTP session ends
/// with its DELETE. The entries stay, out.
fn release(servers: *Servers) void {
    if (servers.host_live) servers.host.deinit();
    servers.host_live = false;
    for (servers.entries[0..servers.count]) |*entry| {
        entry.state = .failed;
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

/// Ends every server: the children are killed and reaped, the connections closed.
pub fn deinit(servers: *Servers) void {
    servers.release();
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

test "mcp servers: the first failure stops the start of all: no catalog and no child stays" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    // A crash ends the start at once, not at the hung server's 20 s limit.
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
            .{ .timeout_ms = 20_000 },
            STARTUP_TIMEOUT_MS,
            &stop,
        );
        defer servers.deinit();
        try testing.expect(system.clock().monotonic_ns() - started < 5 * std.time.ns_per_s);
        const failed = servers.failure().?;
        try testing.expectEqualStrings("crash", failed.id);
        try testing.expectEqualStrings(protocol.error_text(error.Closed), failed.why);
        try testing.expect(!servers.host_live);
        for (servers.entries[0..servers.count]) |entry|
            try testing.expectEqual(State.failed, entry.state);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        try testing.expectEqual(@as(usize, 0), (try servers.listed(arena_state.allocator())).len);
    }
    // A program that does not start stops the start before any handshake.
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
    }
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
