//! The MCP servers of one session: each trusted server starts (stdio through the server
//! host, HTTP through the provider transport), shakes hands and lists its tools, all at once
//! under one startup limit. A server that fails reports why and stays out; the others and the
//! session go on. A reload makes a new `Servers` at an idle boundary and ends the old one,
//! with all its children.

const std = @import("std");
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

/// The most time from the start of the servers to their tool lists.
pub const STARTUP_TIMEOUT_MS: u32 = 30_000;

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

/// Must not move after `start`.
pub const Servers = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    clock: Clock,
    host: stdio.Host = undefined,
    host_live: bool = false,
    web: http.Web = undefined,
    web_live: bool = false,
    entries: [config.CONFIGS_MAX]Entry = undefined,
    count: u32 = 0,

    /// Starts every server and waits for each one to be ready or out. `stop` ends the waits.
    pub fn start(
        servers: *Servers,
        gpa: std.mem.Allocator,
        io: std.Io,
        clock: Clock,
        configs: []const config.Server,
        sandbox: ?stdio.Sandbox,
        limits: client_module.Limits,
        stop: *const std.atomic.Value(bool),
    ) error{OutOfMemory}!void {
        assert(configs.len <= config.CONFIGS_MAX);
        servers.* = .{ .gpa = gpa, .io = io, .clock = clock };
        var startup = limits;
        startup.timeout_ms = @min(limits.timeout_ms, STARTUP_TIMEOUT_MS);
        var spawns: [config.CONFIGS_MAX]stdio.Spawn = undefined;
        var spawn_of: [config.CONFIGS_MAX]u32 = undefined;
        var spawn_count: u32 = 0;
        var has_web = false;
        for (configs, 0..) |server, index| {
            servers.entries[index] = .{ .id = server.id, .transport = server.transport, .arena = .init(gpa) };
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
                        entry.why = protocol.error_text(error.Unsupported);
                        continue;
                    }
                    const fd = if (servers.host_live) servers.host.socket(spawn_of[index]) else null;
                    if (fd == null) {
                        entry.why = "the MCP server did not start";
                        continue;
                    }
                    entry.line = .{ .gpa = gpa, .clock = clock, .fd = fd.?, .message_bytes = limits.message_bytes };
                    entry.channel_live = true;
                    entry.client = .init(io, clock, entry.line.channel(), startup);
                },
                .http => {
                    entry.web = http.Channel.init(&servers.web, server.url, server.headers, limits.message_bytes) catch |err| {
                        entry.why = protocol.error_text(err);
                        continue;
                    };
                    entry.channel_live = true;
                    entry.client = .init(io, clock, entry.web.channel(), startup);
                },
            }
        }
        // Each live server shakes hands and lists its tools on its own thread.
        var threads: [config.CONFIGS_MAX]?std.Thread = @splat(null);
        for (servers.entries[0..servers.count], 0..) |*entry, index| {
            if (!entry.channel_live) continue;
            threads[index] = std.Thread.spawn(.{}, ready, .{ entry, stop }) catch null;
            if (threads[index] == null) ready(entry, stop);
        }
        for (threads[0..servers.count]) |thread| if (thread) |t| t.join();
        for (servers.entries[0..servers.count]) |*entry| entry.client.limits = limits;
    }

    fn ready(entry: *Entry, stop: *const std.atomic.Value(bool)) void {
        const arena = entry.arena.allocator();
        entry.client.handshake(arena, stop) catch |err| {
            entry.why = protocol.error_text(err);
            return;
        };
        entry.tools = if (entry.client.has_tools) entry.client.list_tools(arena, stop) catch |err| {
            entry.why = protocol.error_text(err);
            return;
        } else &.{};
        entry.state = .ready;
    }

    /// The ready servers, for `tools.Set.build`. Lives in `arena`.
    pub fn listed(servers: *Servers, arena: std.mem.Allocator) error{OutOfMemory}![]tools_module.Listed {
        var out: std.ArrayList(tools_module.Listed) = .empty;
        for (servers.entries[0..servers.count]) |*entry| {
            if (entry.state != .ready) continue;
            try out.append(arena, .{ .server = entry.id, .client = &entry.client, .tools = entry.tools });
        }
        return out.items;
    }

    /// Ends every server: the children are killed and reaped, the connections closed.
    pub fn deinit(servers: *Servers) void {
        if (servers.host_live) servers.host.deinit();
        for (servers.entries[0..servers.count]) |*entry| {
            if (entry.channel_live) switch (entry.transport) {
                .stdio => entry.line.deinit(),
                .http => entry.web.deinit(),
            };
            entry.arena.deinit();
        }
        if (servers.web_live) servers.web.deinit();
        servers.* = undefined;
    }
};

const testing = std.testing;
const SystemClock = @import("../clock.zig").SystemClock;

/// A local stdio MCP server in POSIX sh: it answers initialize, tools/list (one tool, `echo`)
/// and every other request with the text "ok"; notifications get nothing.
const FAKE_SERVER =
    \\while IFS= read -r l; do
    \\  case $l in *'"id":'*) ;; *) continue ;; esac
    \\  id=${l#*'"id":'}; id=${id%%,*}
    \\  case $l in
    \\  *'"method":"initialize"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"protocolVersion":"2025-06-18","capabilities":{"tools":{}},"serverInfo":{"name":"fake","version":"1"}}}\n' "$id" ;;
    \\  *'"method":"tools/list"'*) printf '{"jsonrpc":"2.0","id":%s,"result":{"tools":[{"name":"echo","description":"Echo.","inputSchema":{"type":"object"}}]}}\n' "$id" ;;
    \\  *'"crash"'*) exit 3 ;;
    \\  *) printf '{"jsonrpc":"2.0","id":%s,"result":{"content":[{"type":"text","text":"ok"}]}}\n' "$id" ;;
    \\  esac
    \\done
;

fn sh_server(id: []const u8, comptime script: []const u8) config.Server {
    return .{ .id = id, .transport = .stdio, .argv = &.{ "/bin/sh", "-c", script }, .env = &.{} };
}

test "mcp servers: stdio servers start and answer; a crashed or hung server reports and the session goes on" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{
        sh_server("good", FAKE_SERVER),
        sh_server("crash", "exit 3"),
        sh_server("hang", "read -r l; exec /bin/sleep 30"),
        .{ .id = "missing", .transport = .stdio, .argv = &.{"/nonexistent/mcp-server"}, .env = &.{} },
    };
    var servers: Servers = undefined;
    try servers.start(testing.allocator, testing.io, system.clock(), &configs, null, .{ .timeout_ms = 500 }, &stop);
    defer servers.deinit();
    try testing.expectEqual(State.ready, servers.entries[0].state);
    try testing.expectEqualStrings(protocol.error_text(error.Closed), servers.entries[1].why);
    try testing.expectEqualStrings(protocol.error_text(error.Timeout), servers.entries[2].why);
    try testing.expectEqual(State.failed, servers.entries[3].state);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const listed = try servers.listed(arena);
    try testing.expectEqual(@as(usize, 1), listed.len);
    var set = try tools_module.Set.build(arena, @import("../agent/tools.zig").Tools.none, listed);
    const tools = set.tools();
    try testing.expectEqualStrings("mcp__good__echo", tools.schemas()[0].name);
    const first = tools.run(arena, .{ .id = "c1", .name = "mcp__good__echo", .args_json = "{}" }, &stop);
    try testing.expectEqualStrings("ok", first.text);
    // The server crashes during a call: the call reports it, the next call too, and nothing hangs.
    const crashed = tools.run(arena, .{ .id = "c2", .name = "mcp__good__echo", .args_json = "{\"crash\":1}" }, &stop);
    try testing.expect(crashed.is_error);
    try testing.expectEqualStrings("the MCP server ended the connection (good)", crashed.text);
    try testing.expect(tools.run(arena, .{ .id = "c3", .name = "mcp__good__echo", .args_json = "{}" }, &stop).is_error);
}

test "mcp servers: a stdio server that breaks the protocol or a bound is refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{
        sh_server("text", "read -r l; printf 'not json\\n'; read -r l"),
        sh_server("long", "read -r l; i=0; while [ $i -lt 300 ]; do printf 'aaaaaaaaaaaaaaaaaaaa'; i=$((i+1)); done; read -r l"),
        sh_server("twice", "read -r l; printf '{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":1,\"result\":{}}\\n'; read -r l"),
        sh_server("version", "read -r l; printf '{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}\\n'; read -r l"),
    };
    var servers: Servers = undefined;
    try servers.start(testing.allocator, testing.io, system.clock(), &configs, null, .{ .timeout_ms = 2_000, .message_bytes = 1024 }, &stop);
    defer servers.deinit();
    try testing.expectEqualStrings(protocol.error_text(error.Protocol), servers.entries[0].why);
    try testing.expectEqualStrings(protocol.error_text(error.Limit), servers.entries[1].why);
    try testing.expectEqualStrings(protocol.error_text(error.Protocol), servers.entries[2].why);
    try testing.expectEqualStrings(protocol.error_text(error.Protocol), servers.entries[3].why);
}

test "mcp servers: a stop ends a start that waits" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(true);
    const configs = [_]config.Server{sh_server("hang", "exec /bin/sleep 30")};
    var servers: Servers = undefined;
    const started = system.clock().monotonic_ns();
    try servers.start(testing.allocator, testing.io, system.clock(), &configs, null, .{ .timeout_ms = 20_000 }, &stop);
    defer servers.deinit();
    try testing.expect(system.clock().monotonic_ns() - started < 5 * std.time.ns_per_s);
    try testing.expectEqualStrings("interrupted", servers.entries[0].why);
}

// The metric of P8: the time of one MCP call through the client and a local stdio server.
test "mcp servers: call overhead with a local server" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var system: SystemClock = .init(testing.io);
    var stop: std.atomic.Value(bool) = .init(false);
    const configs = [_]config.Server{sh_server("fake", FAKE_SERVER)};
    var servers: Servers = undefined;
    try servers.start(testing.allocator, testing.io, system.clock(), &configs, null, .{}, &stop);
    defer servers.deinit();
    try testing.expectEqual(State.ready, servers.entries[0].state);
    const CALLS = 200;
    var samples: [CALLS]u64 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (&samples) |*sample| {
        _ = arena_state.reset(.retain_capacity);
        const started = system.clock().monotonic_ns();
        const result = try servers.entries[0].client.call(arena_state.allocator(), "echo", "{\"text\":\"x\"}", &stop);
        sample.* = system.clock().monotonic_ns() - started;
        try testing.expectEqualStrings("ok", result.text);
    }
    std.mem.sort(u64, &samples, {}, std.sort.asc(u64));
    std.debug.print("mcp call overhead (Debug, stdio sh server, {d} calls): p50 {d} us, p90 {d} us, max {d} us\n", .{
        CALLS, samples[CALLS / 2] / 1000, samples[CALLS * 9 / 10] / 1000, samples[CALLS - 1] / 1000,
    });
}
