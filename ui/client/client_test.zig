//! The client against a real host: the ymir-server binary built with the tests, started as a
//! host on a private root with the fake provider. Each test owns its host, its HOME and its
//! state, under a short /tmp root (a Unix socket path holds about 100 bytes).

const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("test_options");
const wire = @import("wire.zig");
const client_module = @import("client.zig");
const discover = @import("discover.zig");
const timeline_module = @import("timeline.zig");

const testing = std.testing;
const Client = client_module.Client;

const TIMEOUT_MS: u32 = 20_000;
/// The messages a test reads before it gives up on the turn's end.
const MESSAGES_MAX: u32 = 20_000;
const PATH_BYTES_MAX = 96;

/// A private root with a HOME and a project, the fake provider and a host.
const Fixture = struct {
    root_buffer: [PATH_BYTES_MAX]u8 = undefined,
    root_len: usize = 0,
    project_buffer: [PATH_BYTES_MAX]u8 = undefined,
    project_len: usize = 0,
    url_buffer: [128]u8 = undefined,
    /// The server binary's absolute path: the host starts in the project folder.
    server_buffer: [1024]u8 = undefined,
    fake: ?std.process.Child = null,
    host: ?discover.Host = null,

    fn root(fixture: *const Fixture) []const u8 {
        return fixture.root_buffer[0..fixture.root_len];
    }

    fn project(fixture: *const Fixture) []const u8 {
        return fixture.project_buffer[0..fixture.project_len];
    }

    /// Makes the root, starts `ymir-server fake-provider FAKE_ARGS`, then the host.
    fn start(fixture: *Fixture, gpa: std.mem.Allocator, io: std.Io, fake_args: []const []const u8) !void {
        const server_len = try std.Io.Dir.cwd().realPathFile(io, test_options.ymir_server, &fixture.server_buffer);
        const server = fixture.server_buffer[0..server_len];
        var random: [4]u8 = undefined;
        io.random(&random);
        const root_path = try std.mem.print(&fixture.root_buffer, "/tmp/yc_{x:0>8}", .{std.mem.readInt(u32, &random, .little)});
        fixture.root_len = root_path.len;
        const cwd = std.Io.Dir.cwd();
        var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/h", .{root_path}));
        try cwd.createDirPath(io, try std.mem.print(&path_buffer, "{s}/p/.git", .{root_path}));
        fixture.project_len = (try std.mem.print(&fixture.project_buffer, "{s}/p", .{root_path})).len;

        var fake_argv: [8][]const u8 = undefined;
        fake_argv[0] = server;
        fake_argv[1] = "fake-provider";
        @memcpy(fake_argv[2..][0..fake_args.len], fake_args);
        fixture.fake = try std.process.spawn(io, .{
            .argv = fake_argv[0 .. fake_args.len + 2],
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .ignore,
        });
        var line_buffer: [discover.LINE_BYTES_MAX]u8 = undefined;
        const url = try discover.wait_line(io, fixture.fake.?.stdout.?, "listening on ", &line_buffer, discover.timeout_of(io, TIMEOUT_MS));
        @memcpy(fixture.url_buffer[0..url.len], url);

        var environ_map: std.process.Environ.Map = .init(gpa);
        defer environ_map.deinit();
        try environ_map.put("PATH", "/usr/bin:/bin");
        try environ_map.put("HOME", try std.mem.print(&path_buffer, "{s}/h", .{root_path}));
        try environ_map.put("TMPDIR", try std.mem.print(&path_buffer, "{s}/", .{root_path}));
        try environ_map.put("YMIR_PROVIDER_FAKE_URL", fixture.url_buffer[0..url.len]);
        try environ_map.put("YMIR_PROVIDER_FAKE_MODELS", "m");
        try environ_map.put("YMIR_MODEL", "fake/m");
        var listen_buffer: [PATH_BYTES_MAX]u8 = undefined;
        const listen = try std.mem.print(&listen_buffer, "unix:{s}/s", .{root_path});
        fixture.host = try discover.start_host(io, .{
            .server_path = server,
            .args = &.{ "--listen", listen, "--project", fixture.project() },
            .environ_map = &environ_map,
            .cwd = fixture.project(),
            .timeout_ms = TIMEOUT_MS,
        });
    }

    fn stop(fixture: *Fixture, io: std.Io) void {
        if (fixture.host) |*host| {
            const term = host.stop(io) catch |err| switch (err) {
                error.AccessDenied, error.Canceled, error.Unexpected => std.process.Child.Term{ .unknown = 0 },
            };
            if (!term.success()) std.log.warn("client test: the host ended: {f}", .{term});
        }
        if (fixture.fake) |*fake| fake.kill(io);
        if (fixture.root_len > 0) std.Io.Dir.cwd().deleteTree(io, fixture.root()) catch |err|
            std.log.warn("client test: {s} stays: {t}", .{ fixture.root(), err });
    }
};

/// What a test saw of a turn's events.
const TurnSeen = struct {
    turn_started: bool = false,
    agent_items: u32 = 0,
    deltas: u32 = 0,
    status: ?wire.TurnStatus = null,
    /// The last durable seq; each next one is this one plus 1.
    last_seq: i64 = 0,
    gaps: u32 = 0,

    /// Reads messages until the turn ends, or until `stop_after_deltas` deltas came. Each
    /// event goes to `timeline` too.
    fn read(seen: *TurnSeen, client: *Client, arena: std.mem.Allocator, timeline: *timeline_module.Timeline, stop_after_deltas: ?u32) !void {
        for (0..MESSAGES_MAX) |_| {
            const message = try client.next_message(arena);
            const event = switch (message) {
                .event => |event| event,
                .request, .unknown => continue,
            };
            try testing.expect(try timeline.apply(arena, event) != .resync);
            if (event.seq) |seq| {
                if (seen.last_seq != 0 and seq != seen.last_seq + 1) seen.gaps += 1;
                seen.last_seq = seq;
            }
            switch (event.type) {
                .@"turn.started" => seen.turn_started = true,
                .@"item.started" => {
                    const item = try std.json.parseFromValueLeaky(wire.Item, arena, event.data, .{ .ignore_unknown_fields = true });
                    if (item.kind == .agent_message) seen.agent_items += 1;
                },
                .@"item.delta" => {
                    seen.deltas += 1;
                    if (stop_after_deltas) |count| if (seen.deltas >= count) return;
                },
                .@"turn.completed" => {
                    const data = try std.json.parseFromValueLeaky(wire.TurnCompletedData, arena, event.data, .{ .ignore_unknown_fields = true });
                    seen.status = data.status;
                    return;
                },
                else => {},
            }
        }
        return error.NoTurnEnd;
    }
};

test "client: a real host: initialize, create a session, start a turn and read its events to turn.completed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "t ", "--deltas", "4" });

    var client: Client = try .init(gpa, io, .{ .name = "client-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    try testing.expectEqual(1, hello.protocol_version);
    try testing.expectEqual(wire.Level.drive, hello.client.level);
    try testing.expect(hello.server_info.wire.len > 0);

    const created = try client.call(arena, .@"session/create", .{ .root = fixture.project() });
    const session = created.session.id;
    try testing.expect(std.mem.startsWith(u8, session, "s_"));

    const subscribed = try client.subscribe(arena, .{ .session = session, .snapshot = .full });
    try testing.expectEqualStrings(session, subscribed.snapshot.?.session.id);
    try testing.expectEqual(wire.SessionStatus.idle, subscribed.snapshot.?.session.status);
    var timeline: timeline_module.Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, subscribed.snapshot.?);

    const started = try client.call(arena, .@"turn/start", .{ .session = session, .input = .{ .text = "hello" } });
    try testing.expect(!started.queued);

    var seen: TurnSeen = .{};
    try seen.read(&client, arena, &timeline, null);
    try testing.expect(seen.turn_started);
    try testing.expectEqual(@as(?wire.TurnStatus, .completed), seen.status);
    try testing.expect(seen.agent_items >= 1);
    try testing.expect(seen.deltas >= 1);
    try testing.expectEqual(0, seen.gaps);
    try testing.expectEqual(@as(?i64, seen.last_seq), client.delivered_seq(session));
    try expect_answered(&timeline);

    const stats = try client.call(arena, .@"session/stats", .{ .session = session });
    try testing.expect(stats.context_window > 0);

    // The host lists the session it made; its turn is done, so it is idle. One page holds it.
    const listed = try client.call(arena, .@"project/sessions", .{ .project = hello.host.?.projects[0].id });
    try testing.expectEqual(1, listed.sessions.len);
    try testing.expectEqualStrings(session, listed.sessions[0].id);
    try testing.expectEqual(wire.SessionStatus.idle, listed.sessions[0].status);
    try testing.expect(listed.sessions[0].parent == null);
    try testing.expect(listed.next == null);
}

test "client: a real host: after a link loss the client subscribes after its last seq and reads the turn on with no gap" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    // 40 deltas 25 ms apart: the turn runs about one second, so the link drops in its middle.
    try fixture.start(gpa, io, &.{ "--text", "t ", "--deltas", "40", "--delay", "25" });

    var client: Client = try .init(gpa, io, .{ .name = "client-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try client.connect(fixture.host.?.socket_path());
    _ = try client.handshake(arena);
    const session = (try client.call(arena, .@"session/create", .{ .root = fixture.project() })).session.id;
    const subscribed = try client.subscribe(arena, .{ .session = session, .snapshot = .full });
    var timeline: timeline_module.Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, subscribed.snapshot.?);
    _ = try client.call(arena, .@"turn/start", .{ .session = session, .input = .{ .text = "hello" } });

    var seen: TurnSeen = .{};
    try seen.read(&client, arena, &timeline, 2);
    try testing.expectEqual(null, seen.status);
    const before = client.delivered_seq(session).?;
    try testing.expect(before > 0);

    client.close_link();
    try testing.expectError(error.NotConnected, client.call(arena, .@"session/stats", .{ .session = session }));
    _ = try client.reconnect(arena);

    try seen.read(&client, arena, &timeline, null);
    try testing.expectEqual(@as(?wire.TurnStatus, .completed), seen.status);
    try testing.expectEqual(0, seen.gaps);
    try testing.expect(seen.last_seq > before);
    // The deltas of the link loss are gone; the completed item brings the whole text.
    try expect_answered(&timeline);
}

/// The timeline holds the user's message and the agent's whole answer of a completed turn.
fn expect_answered(timeline: *const timeline_module.Timeline) !void {
    try testing.expectEqual(@as(?wire.TurnStatus, .completed), timeline.turn_status);
    var users: u32 = 0;
    var agents: u32 = 0;
    for (0..timeline.row_count()) |index| {
        const row = timeline.row(@intCast(index));
        switch (row.kind) {
            .user_message => {
                users += 1;
                try testing.expectEqualStrings("hello", row.body);
            },
            .agent_message => {
                agents += 1;
                try testing.expectEqual(timeline_module.State.completed, row.state);
                try testing.expect(std.mem.startsWith(u8, row.body, "t t "));
            },
            else => {},
        }
    }
    try testing.expectEqual(1, users);
    try testing.expectEqual(1, agents);
}
