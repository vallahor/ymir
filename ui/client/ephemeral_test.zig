//! Tests for `Link` `.stdio` transport, `Client.open_stdio`/`attach_link`, and zero-host
//! `EphemeralSession` spawning with live SQLite WAL observation and lock contention.

const std = @import("std");
const builtin = @import("builtin");
const test_options = @import("test_options");
const safe_root = @import("safe_root");
const client_module = @import("client.zig");
const wire = @import("wire.zig");
const Link = @import("Link.zig");
const local_store = @import("local_store.zig");
const ephemeral = @import("ephemeral.zig");

const testing = std.testing;
const Io = std.Io;
const Client = client_module.Client;

const WAIT_EVENTS_MAX: u32 = 256;

test "ephemeral: parse_handshake_line handles ready, busy, failed, and malformed lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ready = try ephemeral.parse_handshake_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"runner/ready\"," ++
            "\"params\":{\"session\":\"s_1\",\"last_seq\":7}}",
    );
    try testing.expectEqualStrings("s_1", ready.ready.session);
    try testing.expectEqual(@as(i64, 7), ready.ready.last_seq);

    const busy_pid = try ephemeral.parse_handshake_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\"," ++
            "\"params\":{\"session\":\"s_1\",\"message\":" ++
            "\"session s_1 is busy: another ymir process (pid 4242) writes its session.db\"}}",
    );
    try testing.expectEqual(@as(?u32, 4242), busy_pid.busy.holder_pid);
    try testing.expect(std.mem.find(u8, busy_pid.busy.message(), "is busy:") != null);

    const busy_no_pid = try ephemeral.parse_handshake_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\"," ++
            "\"params\":{\"session\":\"s_1\",\"message\":" ++
            "\"session s_1 is busy: another ymir process writes its session.db\"}}",
    );
    try testing.expectEqual(@as(?u32, null), busy_no_pid.busy.holder_pid);

    const busy_kind = try ephemeral.parse_handshake_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"runner/error\"," ++
            "\"params\":{\"session\":\"s_1\",\"kind\":\"busy\",\"holder_pid\":99," ++
            "\"message\":\"locked\"}}",
    );
    try testing.expectEqual(@as(?u32, 99), busy_kind.busy.holder_pid);

    const failed = try ephemeral.parse_handshake_line(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"runner/failed\"," ++
            "\"params\":{\"session\":\"s_1\",\"message\":\"bad backend\"}}",
    );
    try testing.expectEqualStrings("bad backend", failed.failed);

    try testing.expectError(
        error.BadHandshake,
        ephemeral.parse_handshake_line(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"other\"}"),
    );
    try testing.expectError(
        error.BadHandshake,
        ephemeral.parse_handshake_line(arena, "not json"),
    );
}

test "ephemeral: Link stdio transport and Client open_stdio round-trip RPC and events" {
    // skip: requires POSIX pipe() for in-process stdio pair test.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;

    var c2s: [2]std.c.fd_t = undefined;
    var s2c: [2]std.c.fd_t = undefined;
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&c2s));
    errdefer {
        _ = std.c.close(c2s[0]);
        _ = std.c.close(c2s[1]);
    }
    try testing.expectEqual(@as(c_int, 0), std.c.pipe(&s2c));
    errdefer {
        _ = std.c.close(s2c[0]);
        _ = std.c.close(s2c[1]);
    }

    const client_read: Io.File = .{ .handle = s2c[0], .flags = .{ .nonblocking = false } };
    const client_write: Io.File = .{ .handle = c2s[1], .flags = .{ .nonblocking = false } };
    const server_read: Io.File = .{ .handle = c2s[0], .flags = .{ .nonblocking = false } };
    const server_write: Io.File = .{ .handle = s2c[1], .flags = .{ .nonblocking = false } };
    defer server_read.close(io);
    defer server_write.close(io);

    var client: Client = try .init(gpa, io, .{ .name = "stdio-test", .timeout_ms = 5_000 });
    defer client.deinit();
    try client.open_stdio(client_read, client_write);

    const Peer = struct {
        io: Io,
        in_file: Io.File,
        out_file: Io.File,

        fn run(self: *@This()) void {
            var buf: [4096]u8 = undefined;
            var reader = self.in_file.readerStreaming(self.io, &buf);
            _ = reader.interface.takeDelimiterExclusive('\n') catch return;
            const reply =
                "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"seq\":1," ++
                "\"session\":\"s_pipe\",\"type\":\"turn.completed\",\"at\":\"t\"," ++
                "\"data\":{\"status\":\"completed\"}}}\n" ++
                "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"item\":\"i_1\"," ++
                "\"queued\":false,\"seq\":1}}\n";
            self.out_file.writeStreamingAll(self.io, reply) catch |err|
                std.log.debug("stdio test peer write: {t}", .{err});
        }
    };
    var peer: Peer = .{ .io = io, .in_file = server_read, .out_file = server_write };
    var task = try io.concurrent(Peer.run, .{&peer});
    defer task.cancel(io);

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const start_res = try client.call(arena, .@"turn/start", .{
        .session = "s_pipe",
        .input = .{ .text = "ping" },
    });
    try testing.expectEqualStrings("i_1", start_res.item);
    try testing.expectEqual(@as(i64, 1), start_res.seq);

    const msg = (try client.poll_message(arena)) orelse return error.TestExpectedEvent;
    try testing.expectEqual(wire.EventType.@"turn.completed", msg.event.type);
    try testing.expectEqual(@as(?i64, 1), msg.event.seq);

    task.await(io);
    client.close();
    try testing.expect(client.link == null);
}

fn wait_for_turn_completed(client: *Client, arena: std.mem.Allocator) !u32 {
    var seen_events: u32 = 0;
    for (0..WAIT_EVENTS_MAX) |_| {
        const message = try client.next_message(arena);
        switch (message) {
            .event => |ev| {
                seen_events += 1;
                if (ev.type == .@"turn.completed") return seen_events;
            },
            .request, .host_closing, .unknown => {},
        }
    }
    return error.TurnDidNotComplete;
}

test "ephemeral: zero-host live turn, WAL SessionObserver, busy contention, and clean close" {
    // skip: requires POSIX ymir-server runner fixture.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // skip: missing test_options.ymir_server build artifact.
    if (test_options.ymir_server.len == 0) return error.SkipZigTest;

    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project");
    try tmp.dir.createDirPath(io, "state");
    try tmp.dir.writeFile(io, .{
        .sub_path = "state/settings.json",
        .data = "{\"sandbox\":\"off\"}",
    });

    var iso = try safe_root.IsolatedRoot.create(gpa, io);
    defer iso.deinit(gpa, io);
    var env_map = try safe_root.build_isolated_env(gpa, io, iso.env());
    defer env_map.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const server_path = try std.Io.Dir.cwd().realPathFileAlloc(io, test_options.ymir_server, arena);
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project_dir = try std.fs.path.join(arena, &.{ base, "project" });
    const state_dir = try std.fs.path.join(arena, &.{ base, "state" });
    const session_id = "s_ephemeral_1";

    // 1. Spawn Session 1 directly over stdio pipes (zero --host, zero Unix sockets).
    const outcome1 = try ephemeral.EphemeralSession.spawn(gpa, io, .{
        .server_path = server_path,
        .root = project_dir,
        .session_id = session_id,
        .backend = .fake,
        .state_dir = state_dir,
        .environ_map = &env_map,
        .client_config = .{ .name = "ephemeral-test", .timeout_ms = 15_000 },
    });
    try testing.expect(outcome1 == .ready);
    var session1 = outcome1.ready;
    defer session1.deinit();

    const pid1 = session1.child_pid() orelse return error.TestExpectedChildPid;

    // 2. Run Turn 1 over Client (.stdio) and receive streamed events + completion.
    const turn1 = try session1.client.call(arena, .@"turn/start", .{
        .session = session_id,
        .input = .{ .text = "first prompt" },
    });
    try testing.expect(!turn1.queued);
    const turn1_events = try wait_for_turn_completed(&session1.client, arena);
    try testing.expect(turn1_events > 0);

    // 3. While Session 1 is still open and holding its writer lock:
    //    (a) local_store.list_sessions lists Session 1 with held lock + holder_pid.
    const listed = try local_store.list_sessions(arena, io, project_dir, .{});
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings(session_id, listed[0].id);
    try testing.expectEqual(local_store.LockStatus.held, listed[0].lock.status);
    try testing.expectEqual(@as(?u32, pid1), listed[0].lock.holder_pid);

    //    (b) SessionObserver opens session.db read-only over SQLite WAL and reads meta + Turn 1.
    var observer = try local_store.SessionObserver.open(gpa, io, project_dir, session_id);
    defer observer.close();

    const meta = (try observer.read_meta(arena)) orelse return error.TestExpectedMeta;
    try testing.expectEqualStrings(session_id, meta.id);
    try testing.expect(meta.created > 0);

    const initial_events = try observer.poll_events(arena, 0, 256);
    try testing.expect(initial_events.len > 0);
    const after_turn1_seq = observer.last_seq;
    try testing.expect(after_turn1_seq >= initial_events[initial_events.len - 1].seq);

    //    (c) Session 1 runs Turn 2 and SessionObserver incrementally receives ONLY new events.
    const turn2 = try session1.client.call(arena, .@"turn/start", .{
        .session = session_id,
        .input = .{ .text = "second prompt" },
    });
    try testing.expect(!turn2.queued);
    const turn2_events = try wait_for_turn_completed(&session1.client, arena);
    try testing.expect(turn2_events > 0);

    const live_delta = try observer.poll_events(arena, after_turn1_seq, 256);
    try testing.expect(live_delta.len > 0);
    var prev_seq = after_turn1_seq;
    var saw_turn_completed = false;
    for (live_delta) |ev| {
        try testing.expect(ev.seq > prev_seq);
        prev_seq = ev.seq;
        if (std.meta.stringToEnum(wire.EventType, ev.type) == .@"turn.completed") {
            saw_turn_completed = true;
        }
    }
    try testing.expect(saw_turn_completed);
    try testing.expectEqual(prev_seq, observer.last_seq);

    const held_probe = try observer.probe_lock();
    try testing.expectEqual(local_store.LockStatus.held, held_probe.status);
    try testing.expectEqual(@as(?u32, pid1), held_probe.holder_pid);
    //    (d) A 2nd EphemeralSession.spawn on the same locked session returns .busy cleanly
    //        without disturbing Session 1.
    var outcome2 = try ephemeral.EphemeralSession.spawn(gpa, io, .{
        .server_path = server_path,
        .root = project_dir,
        .session_id = session_id,
        .backend = .fake,
        .state_dir = state_dir,
        .environ_map = &env_map,
        .lock_wait_ms = 200,
        .client_config = .{ .name = "ephemeral-test-2", .timeout_ms = 5_000 },
    });
    switch (outcome2) {
        .ready => |*unexpected| {
            unexpected.deinit();
            return error.TestExpectedBusy;
        },
        .busy => |busy| {
            try testing.expectEqual(@as(?u32, pid1), busy.holder_pid);
            try testing.expect(busy.message().len > 0);
        },
    }

    // Session 1 must still be alive and responsive after the contending spawn returned .busy.
    const read_res = try session1.client.call(arena, .@"session/read", .{
        .session = session_id,
    });
    try testing.expectEqualStrings(session_id, read_res.session.id);
    try testing.expect(read_res.session.last_seq >= prev_seq);

    // 4. Close Session 1 cleanly -> child exits cleanly and lock transitions to .free.
    session1.close();

    const sess_db_path = try local_store.session_db_path(arena, project_dir, session_id);
    const free_probe = try local_store.probe_session_lock(gpa, io, sess_db_path);
    try testing.expectEqual(local_store.LockStatus.free, free_probe.status);
    try testing.expectEqual(@as(?u32, null), free_probe.holder_pid);

    const observer_free = try observer.probe_lock();
    try testing.expectEqual(local_store.LockStatus.free, observer_free.status);
    try testing.expectEqual(@as(?u32, null), observer_free.holder_pid);

    const listed_after = try local_store.list_sessions(arena, io, project_dir, .{});
    try testing.expectEqual(@as(usize, 1), listed_after.len);
    try testing.expectEqual(local_store.LockStatus.free, listed_after[0].lock.status);
}
