//! The client against a real host (`fixture.zig`): the handshake, a turn, and a reconnect.

const std = @import("std");
const builtin = @import("builtin");
const wire = @import("wire.zig");
const client_module = @import("client.zig");
const fixture_file = @import("fixture.zig");
const timeline_module = @import("timeline.zig");
const Wake = @import("Wake.zig");

const testing = std.testing;
const Client = client_module.Client;
const Fixture = fixture_file.Fixture;
const safe_root = fixture_file.safe_root;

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
                .request, .host_closing, .unknown => continue,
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
    // skip: requires POSIX (not supported on Windows).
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

    const created = try client.call(arena, .@"session/create", .{ .root = fixture.project(), .title = "a titled session" });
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
    try testing.expectEqualStrings("a titled session", listed.sessions[0].title);

    // The runner wrote the create's title to session.db before the turn: a new snapshot has it.
    _ = try client.unsubscribe(session);
    const again = try client.subscribe(arena, .{ .session = session, .snapshot = .full });
    try testing.expectEqualStrings("a titled session", again.snapshot.?.session.title);
}

test "vcs/diff: real session returns the tracked working file after it changes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    const gpa = testing.allocator;
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    const private_state = try safe_root.create_private_state_root(gpa, io);
    defer {
        std.Io.Dir.cwd().deleteTree(io, private_state) catch |err|
            std.log.warn("client test: removing {s}: {t}", .{ private_state, err });
        gpa.free(private_state);
    }
    var fixture: Fixture = .{ .state_override = private_state };
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{});
    const file = try std.fs.path.join(arena, &.{ fixture.project(), "line.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "before\n" });
    const lines = "one\ntwo\nthree\nfour\nfive\nsix\nseven\neight\nnine\nten\n";
    const big = try std.fs.path.join(arena, &.{ fixture.project(), "big.txt" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = big, .data = lines });
    const git: []const []const []const u8 = &.{
        &.{ "add", "line.txt", "big.txt" },
        &.{ "-c", "user.email=user@example.org", "-c", "user.name=User", "commit", "-m", "Base" },
    };
    for (git) |args| {
        const run = try safe_root.run_git(arena, io, .{
            .args = args,
            .cwd = .{ .path = fixture.project() },
            .home = fixture.root(),
            .timeout = @import("discover.zig").timeout_of(io, TIMEOUT_MS),
        });
        try testing.expect(run.term.eql(.success));
    }
    var client = try Client.init(gpa, io, .{ .name = "diff-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    _ = try client.handshake(arena);
    const created = try client.call(arena, .@"session/create", .{ .root = fixture.project() });
    const session = created.session.id;
    const params: wire.VcsDiffParams = .{
        .session = session,
        .path = "line.txt",
        .against = "HEAD",
    };
    const clean = try client.call(arena, .@"vcs/diff", params);
    try testing.expectEqualStrings("", clean.diff);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = file, .data = "after\n" });
    const changed = try client.call(arena, .@"vcs/diff", params);
    const found = try @import("diff.zig").files(arena, changed.diff, 1);
    try testing.expectEqualStrings("line.txt", found.files[0].path);
    try testing.expect(std.mem.find(u8, found.files[0].patch, "-before\n+after\n") != null);
    // Git detects a moved and edited file as a rename (-M): the client lists it.
    const moved = try std.fs.path.join(arena, &.{ fixture.project(), "moved big.txt" });
    const move = try safe_root.run_git(arena, io, .{
        .args = &.{ "mv", "big.txt", "moved big.txt" },
        .cwd = .{ .path = fixture.project() },
        .home = fixture.root(),
        .timeout = @import("discover.zig").timeout_of(io, TIMEOUT_MS),
    });
    try testing.expect(move.term.eql(.success));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = moved, .data = "zero\n" ++ lines });
    const renamed = try client.call(arena, .@"vcs/diff", .{
        .session = session,
        .against = "HEAD",
    });
    try testing.expect(std.mem.find(u8, renamed.diff, "rename to moved big.txt\n") != null);
    const all = try @import("diff.zig").files_from_result(arena, renamed, 8);
    try testing.expect(!all.truncated);
    try testing.expectEqual(2, all.files.len);
    var saw_rename = false;
    for (all.files) |item| {
        if (!std.mem.eql(u8, item.path, "moved big.txt")) continue;
        saw_rename = true;
        try testing.expectEqualStrings("big.txt", item.old_path);
        try testing.expectEqual(wire.VcsFileStatus.renamed, item.status);
        try testing.expectEqual(1, item.add);
        try testing.expectEqual(0, item.del);
    }
    try testing.expect(saw_rename);
    try testing.expectError(error.Remote, client.call(arena, .@"vcs/diff", .{
        .session = session,
        .path = "../outside",
    }));
    try testing.expectEqual(wire.ErrorKind.invalid_params, client.last_error.kind.?);
    try testing.expectError(error.Remote, client.call(arena, .@"vcs/diff", .{
        .session = session,
        .against = "--no-index",
    }));
    try testing.expectEqual(wire.ErrorKind.invalid_params, client.last_error.kind.?);
}

test "client: a real host: after a link loss the client subscribes after its last seq and reads the turn on with no gap" {
    // skip: requires POSIX (not supported on Windows).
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

test "fixture: stop ends the host, its runners and the fake provider during a turn" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "t ", "--deltas", "400", "--delay", "50" });

    var client: Client = try .init(gpa, io, .{ .name = "client-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(fixture.host.?.socket_path());
    const hello = try client.handshake(arena);
    const host_pid: std.posix.pid_t = @intCast(hello.server_info.pid);
    try testing.expectEqual(fixture.host.?.child.id.?, host_pid);
    const fake_pid = fixture.fake.?.id.?;
    const create: wire.SessionCreateParams = .{ .root = fixture.project() };
    const session = (try client.call(arena, .@"session/create", create)).session.id;
    var timeline: timeline_module.Timeline = .init(gpa);
    defer timeline.deinit();
    _ = try client.subscribe(arena, .{ .session = session, .snapshot = .none });
    _ = try client.call(arena, .@"turn/start", .{
        .session = session,
        .input = .{ .text = "hello" },
    });
    // Deltas come: a runner runs the turn, in the host's process group.
    var seen: TurnSeen = .{};
    try seen.read(&client, arena, &timeline, 2);
    try testing.expectEqual(null, seen.status);

    fixture.stop(io);
    const probe: std.posix.SIG = @fromBackingInt(@intCast(0));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(host_pid, probe));
    try testing.expectError(error.ProcessNotFound, std.posix.kill(fake_pid, probe));
    // Nothing of the host's group stays: a killed runner leaves when its new parent reaps it.
    for (0..POLLS_MAX) |_| {
        std.posix.kill(-host_pid, probe) catch |err| switch (err) {
            error.ProcessNotFound => break,
            else => return err,
        };
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.GroupStays;
}

test "session/stats batch: the Zig client keeps a completion after the reply and partial lines" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var random: [4]u8 = undefined;
    io.random(&random);
    var path_buffer: [64]u8 = undefined;
    const path = try std.mem.print(&path_buffer, "/tmp/yc_poll_{x:0>8}", .{std.mem.readInt(u32, &random, .little)});
    const address: std.Io.net.UnixAddress = try .init(path);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    defer std.Io.Dir.cwd().deleteFile(io, path) catch |err| std.log.warn("client test: {s} stays: {t}", .{ path, err });

    var client: Client = try .init(gpa, io, .{ .name = "client-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(path);
    try testing.expect(client.socket_handle() != null);
    var peer = try server.accept(io);
    var peer_open = true;
    defer if (peer_open) peer.close(io);

    // Nothing came: null at once.
    try testing.expectEqual(null, try client.poll_message(arena));

    const reply = "{\"jsonrpc\":\"2.0\",\"id\":9,\"result\":{}}\n";
    const event = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":3,\"session\":\"s_1\"," ++
        "\"type\":\"turn.started\",\"at\":\"t\",\"data\":{}}}\n";
    const part = 30;
    var writer = peer.writer(io, &.{});
    // A reply nobody waits for and the first part of an event: the reply goes, the part stays.
    try writer.interface.writeAll(reply ++ event[0..part]);
    const wake = client.wait_handle() orelse return error.NoHandle;
    try testing.expect(try Wake.wait_ready(wake, TIMEOUT_MS));
    try testing.expectEqual(null, try client.poll_message(arena));
    // The part is no line: nothing waits, and the handle does not wake the loop.
    try testing.expectEqual(null, try client.poll_message(arena));
    try testing.expect(!try Wake.wait_ready(wake, 0));

    // The rest of the line: the whole event.
    try writer.interface.writeAll(event[part..]);
    const message = for (0..POLLS_MAX) |_| {
        if (try client.poll_message(arena)) |message| break message;
        try io.sleep(.fromMilliseconds(5), .awake);
    } else return error.NoMessage;
    try testing.expectEqual(wire.EventType.@"turn.started", message.event.type);
    try testing.expectEqual(@as(?i64, 3), message.event.seq);
    try testing.expectEqualStrings("s_1", message.event.session);

    // The stats reply and a full completion share one write. A synchronous call must
    // leave the completion for the one-shot client's nonblocking read.
    const stats_reply = "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"tokens\":3}}\n";
    const completed = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":4," ++
        "\"session\":\"s_1\",\"type\":\"turn.completed\",\"data\":{\"status\":\"completed\"}}}\n";
    try writer.interface.writeAll(stats_reply ++ completed);
    const stats = try client.call(arena, .@"session/stats", .{ .session = "s_1" });
    try testing.expectEqual(3, stats.tokens);
    const after_reply = (try client.poll_message(arena)) orelse return error.NoTurnEnd;
    try testing.expectEqual(wire.EventType.@"turn.completed", after_reply.event.type);
    try testing.expectEqual(@as(?i64, 4), after_reply.event.seq);

    // The end of the link: Closed, and no handle to wait on.
    peer.close(io);
    peer_open = false;
    for (0..POLLS_MAX) |_| {
        if (client.poll_message(arena)) |none| {
            try testing.expectEqual(null, none);
        } else |err| {
            try testing.expectEqual(error.Closed, err);
            break;
        }
        try io.sleep(.fromMilliseconds(5), .awake);
    }
    try testing.expectEqual(null, client.socket_handle());
}

/// Polls of 5 ms: 10 s for bytes to come through a local socket.
const POLLS_MAX = 2000;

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

// no reference test: git grep plan/read a0301b53d -- src (host RPC added in Zig server)
test "plan/read wire params and result encode and decode enum states" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw =
        \\{"plans":[{"id":5,"title":"Rollout","state":"open","steps":[
        \\{"step":1,"title":"Build","state":"done","subagent":"yw_1"},
        \\{"step":2,"title":"Verify","state":"blocked"}]}]}
    ;
    const parsed = try std.json.parseFromSlice(wire.PlanReadResult, arena, raw, .{
        .ignore_unknown_fields = true,
    });
    try testing.expectEqual(@as(usize, 1), parsed.value.plans.len);
    const p = parsed.value.plans[0];
    try testing.expectEqual(@as(i64, 5), p.id);
    try testing.expectEqualStrings("Rollout", p.title);
    try testing.expectEqual(wire.PlanState.open, p.state);
    try testing.expectEqual(@as(usize, 2), p.steps.len);
    try testing.expectEqual(wire.PlanStepState.done, p.steps[0].state);
    try testing.expectEqualStrings("yw_1", p.steps[0].subagent.?);
    try testing.expectEqual(wire.PlanStepState.blocked, p.steps[1].state);
    try testing.expectEqual(@as(?[]const u8, null), p.steps[1].subagent);

    const params: wire.Params(.@"plan/read") = .{ .root = "/project", .plan = 5 };
    const encoded = try std.json.Stringify.valueAlloc(arena, params, .{
        .emit_null_optional_fields = false,
    });
    try testing.expectEqualStrings("{\"root\":\"/project\",\"plan\":5}", encoded);
    try testing.expectEqualStrings("plan/read", @tagName(wire.Method.@"plan/read"));
    try testing.expect(wire.Result(.@"plan/read") == wire.PlanReadResult);
}

test "client: multiplexed async requests handle out-of-order replies, events, cancel, and call" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const root = try safe_root.create_host_root(gpa, io);
    defer gpa.free(root);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err|
        std.log.warn("client async test cleanup: {t}", .{err});
    const path = try std.fs.path.join(arena, &.{ root, "a.sock" });
    var listener = try (try std.Io.net.UnixAddress.init(path)).listen(io, .{});
    defer listener.deinit(io);

    var client: Client = try .init(gpa, io, .{ .name = "async-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(path);
    var peer = try listener.accept(io);
    defer peer.close(io);

    // 1. Dispatch 3 concurrent async requests without blocking.
    const id_stats = try client.begin_async(
        .session_stats,
        .@"session/stats",
        .{ .session = "s_1" },
        .{ .tag = "s_1" },
    );
    const id_diff = try client.begin_async(.subagent_diff, .@"vcs/diff", .{
        .session = "s_1",
        .subagent = "w_1",
        .stats_only = true,
    }, .{ .tag = "w_1", .aux = "s_1" });
    const id_cancel = try client.begin_async(
        .subagents_list,
        .@"subagents/list",
        .{ .session = "s_1" },
        .{ .tag = "s_1" },
    );
    try testing.expect(client.has_async(.session_stats));
    try testing.expect(client.has_async(.subagent_diff));
    try testing.expect(client.has_async(.subagents_list));

    // Before any reply arrives, polling returns null without blocking.
    const no_stats = try client.poll_async(arena, .@"session/stats", id_stats);
    const no_diff = try client.poll_async(arena, .@"vcs/diff", id_diff);
    try testing.expectEqual(@as(?wire.SessionStats, null), no_stats);
    try testing.expectEqual(@as(?wire.VcsDiffResult, null), no_diff);

    // Cancel the third request before its late reply arrives.
    client.cancel_async_id(id_cancel);
    try testing.expect(!client.has_async(.subagents_list));

    // 2. Peer replies out of order: cancelled + event + diff + sync call + stats.
    var writer = peer.writer(io, &.{});
    try writer.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[]}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"seq\":1," ++
            "\"session\":\"s_1\",\"type\":\"turn.started\",\"data\":{{\"id\":\"t_1\"}}}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"diff\":\"\"," ++
            "\"files\":[{{\"path\":\"a.zig\",\"status\":\"modified\"," ++
            "\"added\":7,\"deleted\":2}}]}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":4,\"result\":{{\"session\":{{\"id\":\"s_1\"," ++
            "\"status\":\"idle\",\"last_seq\":1}}}}}}\n" ++
            "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"tokens\":42,\"cost\":0.12}}}}\n",
        .{ id_cancel, id_diff, id_stats },
    );

    // 3. Coexistence: sync client.call() (id 4) runs while async replies and events arrive first.
    const sync_read = try client.call(arena, .@"session/read", .{ .session = "s_1" });
    try testing.expectEqualStrings("s_1", sync_read.session.id);

    // The diff reply arrived before the sync reply and stayed in its async slot.
    const diff_res = (try client.poll_async(arena, .@"vcs/diff", id_diff)) orelse
        return error.TestExpectedDiffReply;
    try testing.expectEqual(@as(usize, 1), diff_res.files.len);
    try testing.expectEqual(@as(u32, 7), diff_res.files[0].added);

    // The stats reply arrived AFTER the sync reply and is collected via poll_async.
    const stats_res = for (0..POLLS_MAX) |_| {
        if (try client.poll_async(arena, .@"session/stats", id_stats)) |s| break s;
        try io.sleep(.fromMilliseconds(2), .awake);
    } else return error.TestExpectedStatsReply;
    try testing.expectEqual(@as(i64, 42), stats_res.tokens);
    try testing.expectApproxEqAbs(@as(f64, 0.12), stats_res.cost.?, 1e-6);

    // The interleaved event was preserved in pending_bytes and delivered in order by poll_message.
    const msg = (try client.poll_message(arena)) orelse return error.TestExpectedEvent;
    try testing.expectEqual(wire.EventType.@"turn.started", msg.event.type);
    try testing.expectEqual(@as(?i64, 1), msg.event.seq);
    try testing.expectEqual(@as(?u32, null), client.async_wait_ms());

    // 4. The deadline of a synchronous part (the open of a session) is not the deadline of a
    // background request that starts in it.
    client.deadline = .{ .duration = .{ .raw = .fromMilliseconds(1000), .clock = .awake } };
    client.deadline = client.deadline.?.toDeadline(io);
    defer client.deadline = null;
    _ = try client.begin_async(
        .session_stats,
        .@"session/stats",
        .{ .session = "s_1" },
        .{ .tag = "s_1" },
    );
    try testing.expect((client.async_wait_ms() orelse 0) > 1000);
    _ = try client.begin_diff(.{ .session = "s_1" });
    try testing.expect((client.diff_wait_ms() orelse 0) > 1000);
}

test "client: spawned ymir-server --host with harness refuses real user state" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const test_options = @import("test_options");
    // skip: missing test_options.ymir_server build artifact.
    if (test_options.ymir_server.len == 0) return error.SkipZigTest;
    const state_paths = @import("state_paths");
    const gpa = testing.allocator;
    const io = testing.io;
    var iso = try safe_root.IsolatedRoot.create(gpa, io);
    defer iso.deinit(gpa, io);
    const real_home = try state_paths.account_home(gpa);
    defer gpa.free(real_home);
    const real_state = try std.fs.path.join(gpa, &.{ real_home, state_paths.STATE_FOLDER });
    defer gpa.free(real_state);

    const server_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.ymir_server, gpa);
    defer gpa.free(server_bin);
    const res = try safe_root.run_isolated(gpa, io, iso.env(), .{
        .argv = &.{
            server_bin,
            "--host",
            "--state",
            real_state,
            "--project",
            iso.root,
        },
        .cwd = .{ .path = iso.root },
        .timeout = @import("discover.zig").timeout_of(io, TIMEOUT_MS),
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);
    try testing.expect(!res.term.eql(.success));
    try testing.expect(std.mem.find(u8, res.stderr, "refusing real user state") != null);
}
