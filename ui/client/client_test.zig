//! The client against a real host (`fixture.zig`): the handshake, a turn, and a reconnect.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("wire.zig");
const client_module = @import("client.zig");
const fixture_file = @import("fixture.zig");
const timeline_module = @import("timeline.zig");

const testing = std.testing;
const Client = client_module.Client;
const Fixture = fixture_file.Fixture;

const TIMEOUT_MS = fixture_file.TIMEOUT_MS;
/// The messages a test reads before it gives up on the turn's end.
const MESSAGES_MAX: u32 = 20_000;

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
