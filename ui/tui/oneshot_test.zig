//! The one-shot run against a real host (`ymir_client.fixture`) with the fake provider: the
//! exit code of a pass, a failed turn, the spend cap and a denied approval, the three output
//! formats, and `ymir-tui -p -` as a program. The command line has its own tests, with no host.

const std = @import("std");
const builtin = @import("builtin");
const ymir_client = @import("ymir_client");
const test_options = @import("test_options");
const cli = @import("cli.zig");
const model_match = @import("model_match.zig");
const oneshot = @import("oneshot.zig");

const testing = std.testing;
const Client = ymir_client.Client;
const Fixture = ymir_client.fixture.Fixture;
const Exit = oneshot.Exit;

const TIMEOUT_MS = ymir_client.fixture.TIMEOUT_MS;
const OUTPUT_BYTES_MAX = 1 << 20;
const LINES_MAX = 10_000;
const PATH_BYTES_MAX = 1024;

/// What one run wrote and how it ended; the slices are owned by the test allocator.
const Ran = struct {
    exit: Exit,
    out: []u8,
    err: []u8,

    fn deinit(ran: *Ran) void {
        testing.allocator.free(ran.out);
        testing.allocator.free(ran.err);
    }
};

/// One run of `options` with a host and a fake provider of its own. The fake provider serves one
/// connection at a time and each session's runner keeps its connection, so a second session
/// on one fixture can wait for the provider forever.
fn run_alone(fake_args: []const []const u8, options: oneshot.Options) !Ran {
    var fixture: Fixture = .{};
    defer fixture.stop(testing.io);
    try fixture.start(testing.allocator, testing.io, fake_args);
    return run_in(&fixture, options);
}

/// One run of `options` in the fixture's project, in this process: one session per fixture.
fn run_in(fixture: *const Fixture, options: oneshot.Options) !Ran {
    const gpa = testing.allocator;
    var client: Client = try .init(gpa, testing.io, .{ .name = "oneshot-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try client.connect(fixture.host.?.socket_path());
    _ = try client.handshake(arena_state.allocator());
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(gpa);
    defer err.deinit();
    const params: ymir_client.wire.SessionCreateParams = .{ .root = fixture.project() };
    const exit = try oneshot.run(gpa, &client, options, params, &out.writer, &err.writer);
    const out_bytes = try out.toOwnedSlice();
    errdefer gpa.free(out_bytes);
    return .{ .exit = exit, .out = out_bytes, .err = try err.toOwnedSlice() };
}

/// A recorded provider stream in a file of its own under /tmp, for `--replay`.
const Replay = struct {
    path_buffer: [64]u8 = undefined,
    path_len: usize = 0,

    fn write(replay: *Replay, bytes: []const u8) !void {
        var random: [4]u8 = undefined;
        testing.io.random(&random);
        const written = try std.mem.print(&replay.path_buffer, "/tmp/yo_{x:0>8}.sse", .{std.mem.readInt(u32, &random, .little)});
        replay.path_len = written.len;
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = written, .data = bytes });
    }

    fn path(replay: *const Replay) []const u8 {
        return replay.path_buffer[0..replay.path_len];
    }

    fn delete(replay: *const Replay) void {
        if (replay.path_len == 0) return;
        std.Io.Dir.cwd().deleteFile(testing.io, replay.path()) catch |err|
            std.log.warn("oneshot test: {s} stays: {t}", .{ replay.path(), err });
    }
};

/// The result object with the session id as "S".
fn expect_result(expected: []const u8, line: []const u8) !void {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, line, .{});
    defer parsed.deinit();
    const session = parsed.value.object.get("session_id").?.string;
    const normal = try std.mem.replaceOwned(u8, testing.allocator, line, session, "S");
    defer testing.allocator.free(normal);
    try testing.expectEqualStrings(expected, normal);
}

/// Closing a second time acknowledges the close but cannot end an already absent runner.
fn expect_runner_ended(fixture: *const Fixture, result: []const u8) !void {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const Session = struct { session_id: []const u8 };
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const session = try std.json.parseFromSliceLeaky(Session, arena, result, options);
    var client: Client = try .init(testing.allocator, testing.io, .{ .name = "close-test" });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    _ = try client.handshake(arena);
    const listed = try client.call(arena, .@"project/sessions", .{ .root = fixture.project() });
    try testing.expectEqual(1, listed.sessions.len);
    try testing.expectEqualStrings(session.session_id, listed.sessions[0].id);
    const closed = try client.call(arena, .@"session/close", .{ .session = session.session_id });
    try testing.expect(closed.closed);
    try testing.expect(!(closed.ended orelse false));
}

const CloseCase = enum { dropped, canceled, late_event, output_error };
const Stream = std.Io.net.Stream;
const Listener = std.Io.net.Server;
const WireCall = struct { method: []const u8, id: i64 = 0, params: ymir_client.wire.Value };

fn ready(fd: std.posix.fd_t, timeout: i32) bool {
    var poll: std.c.pollfd = .{ .fd = fd, .events = std.c.POLL.IN, .revents = 0 };
    return std.c.poll(@ptrCast(&poll), 1, timeout) == 1;
}

// Read exactly one line: initialized and the following request can share one packet.
fn next_call(peer: Stream, arena: std.mem.Allocator) !WireCall {
    var buffer: [4096]u8 = undefined;
    for (&buffer, 0..) |*byte, i| {
        if (!ready(peer.socket.handle, 3000)) return error.WireTimeout;
        if (std.c.read(peer.socket.handle, @ptrCast(byte), 1) != 1) return error.PeerClosed;
        if (byte.* == '\n') return std.json.parseFromSliceLeaky(WireCall, arena, buffer[0..i], .{
            .ignore_unknown_fields = true,
            .allocate = .alloc_always,
        });
    }
    return error.LongLine;
}

fn send_result(peer: Stream, call: WireCall, json: []const u8) !void {
    var out = peer.writer(testing.io, &.{});
    try out.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n",
        .{ call.id, json },
    );
}

fn serve_close(listener: *Listener) !void {
    const io = testing.io;
    if (!ready(listener.socket.handle, 5000)) return error.NoCloseConnection;
    const peer = try listener.accept(io);
    defer peer.close(io);
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const init = try next_call(peer, arena);
    try testing.expectEqualStrings("initialize", init.method);
    try send_result(peer, init, "{\"protocol_version\":1," ++
        "\"server_info\":{\"name\":\"test\",\"version\":\"1\"}," ++
        "\"client\":{\"id\":\"c\",\"level\":\"drive\"}," ++
        "\"capabilities\":{\"methods\":[\"session/close\"]}}");
    try testing.expectEqualStrings("initialized", (try next_call(peer, arena)).method);
    const close = try next_call(peer, arena);
    try testing.expectEqualStrings("session/close", close.method);
    const id = close.params.object.get("session") orelse return error.NoSession;
    try testing.expectEqualStrings("s_created", id.string);
    const force = close.params.object.get("force") orelse return error.NoForce;
    try testing.expectEqual(false, force.bool);
    try send_result(peer, close, "{\"closed\":true}");
    try testing.expectError(error.PeerClosed, next_call(peer, arena));
}

fn close_client(client: *Client, out: *std.Io.Writer) !Exit {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    return oneshot.run(
        testing.allocator,
        client,
        .{ .prompt = "test", .format = .json },
        .{ .root = "." },
        out,
        &discard.writer,
    );
}

test "one-shot session close: a new connection on a dropped link, cancel, late event, bad output" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try ymir_client.fixture.safe_root.create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("fixture: {t}", .{err});
    const path = try std.fs.path.join(arena, &.{ root, "wire.sock" });
    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    for (std.enums.values(CloseCase)) |case| {
        var client: Client = try .init(testing.allocator, io, .{ .timeout_ms = 3000 });
        defer client.deinit();
        try client.connect(path);
        const peer = try listener.accept(io);
        var open = true;
        defer if (open) peer.close(io);
        var bytes: [2048]u8 = undefined;
        var out = std.Io.Writer.fixed(if (case == .output_error) &.{} else &bytes);
        var run = try io.concurrent(close_client, .{ &client, &out });
        defer _ = run.cancel(io) catch null;
        const create = try next_call(peer, arena);
        try testing.expectEqualStrings("session/create", create.method);
        try send_result(peer, create, "{\"session\":\"s_created\"}");
        const sub = try next_call(peer, arena);
        try testing.expectEqualStrings("session/subscribe", sub.method);
        if (case == .dropped) {
            peer.close(io);
            open = false;
        } else if (case != .canceled) {
            try send_result(peer, sub, "{\"last_seq\":0}");
            const turn = try next_call(peer, arena);
            try testing.expectEqualStrings("turn/start", turn.method);
            var events = peer.writer(io, &.{});
            const end = "{\"jsonrpc\":\"2.0\",\"method\":\"event\"," ++
                "\"params\":{\"session\":\"s_created\"," ++
                "\"type\":\"turn.completed\",\"data\":{\"status\":\"completed\"}}}\n";
            try events.interface.writeAll(end);
            try send_result(peer, turn, "{\"item\":\"i\",\"queued\":false,\"seq\":1}");
            for (0..20) |_| {
                const call = try next_call(peer, arena);
                const method = std.meta.stringToEnum(ymir_client.wire.Method, call.method) orelse
                    return error.UnexpectedRequest;
                switch (method) {
                    .@"session/stats", .@"subagents/list" => try send_result(peer, call, "{}"),
                    .@"session/unsubscribe" => {
                        try events.interface.writeAll(end);
                        try send_result(peer, call, "{}");
                        break;
                    },
                    else => return error.UnexpectedRequest,
                }
            } else return error.NoUnsubscribe;
        }
        var responder = try io.concurrent(serve_close, .{&listener});
        defer responder.cancel(io) catch |err| std.log.debug("close responder: {t}", .{err});
        const ended = if (case == .canceled) run.cancel(io) else run.await(io);
        try responder.await(io);
        switch (case) {
            .dropped, .canceled => try testing.expectEqual(Exit.failed, try ended),
            .output_error => try testing.expectError(error.WriteFailed, ended),
            .late_event => {
                try testing.expectEqual(Exit.done, try ended);
                const json = try std.json.parseFromSliceLeaky(
                    struct { turns: u32 },
                    arena,
                    out.buffered(),
                    .{ .ignore_unknown_fields = true },
                );
                try testing.expectEqual(2, json.turns);
            },
        }
        try testing.expect(!ready(listener.socket.handle, 0));
    }
}

test "one-shot session close: one total deadline when the host never accepts the close connection" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try ymir_client.fixture.safe_root.create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("fixture: {t}", .{err});
    const path = try std.fs.path.join(arena, &.{ root, "wire.sock" });
    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);
    // Each wait of the client alone may take 10 s: the close as a whole may not.
    var client: Client = try .init(testing.allocator, io, .{ .timeout_ms = 10_000 });
    defer client.deinit();
    try client.connect(path);
    const peer = try listener.accept(io);
    var open = true;
    defer if (open) peer.close(io);
    var bytes: [2048]u8 = undefined;
    var out = std.Io.Writer.fixed(&bytes);
    var run = try io.concurrent(close_client, .{ &client, &out });
    defer _ = run.cancel(io) catch null;
    const create = try next_call(peer, arena);
    try testing.expectEqualStrings("session/create", create.method);
    try send_result(peer, create, "{\"session\":\"s_created\"}");
    const sub = try next_call(peer, arena);
    try testing.expectEqualStrings("session/subscribe", sub.method);
    const started = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    // The link drops; the close then connects to a listener that never accepts it.
    peer.close(io);
    open = false;
    try testing.expectEqual(Exit.failed, try run.await(io));
    const elapsed_ms = std.Io.Timestamp.now(io, .awake).toMilliseconds() - started;
    try testing.expect(elapsed_ms < 5_000);
}

test "one-shot session close releases the completed runner" {
    var fixture: Fixture = .{};
    defer fixture.stop(testing.io);
    try fixture.start(testing.allocator, testing.io, &.{ "--text", "ok" });
    var result = try run_in(&fixture, .{ .prompt = "hello", .format = .json });
    defer result.deinit();
    try testing.expectEqual(Exit.done, result.exit);
    try expect_runner_ended(&fixture, result.out);
}

test "oneshot: a pass prints the answer on stdout and exits 0" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var ran = try run_alone(&.{ "--text", "t ", "--deltas", "3" }, .{ .prompt = "hello" });
    defer ran.deinit();
    try testing.expectEqual(Exit.done, ran.exit);
    try testing.expectEqualStrings("t t t \n", ran.out);
    try testing.expectEqualStrings("", ran.err);
}

test "oneshot: json writes one result object; stream-json writes each event of the session, then the result" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const fake_args: []const []const u8 = &.{ "--text", "t ", "--deltas", "3" };
    const result_golden =
        \\{"type":"result","result":"t t t ","session_id":"S","status":"completed","cost":0,"tokens":103,"turns":1,"is_error":false}
    ;

    var json = try run_alone(fake_args, .{ .prompt = "hello", .format = .json });
    defer json.deinit();
    try testing.expectEqual(Exit.done, json.exit);
    try testing.expectEqualStrings("", json.err);
    try testing.expect(std.mem.endsWith(u8, json.out, "}\n"));
    try testing.expectEqual(1, std.mem.countScalar(u8, json.out, '\n'));
    try expect_result(result_golden, json.out[0 .. json.out.len - 1]);

    var stream = try run_alone(fake_args, .{ .prompt = "hello", .format = .@"stream-json" });
    defer stream.deinit();
    try testing.expectEqual(Exit.done, stream.exit);
    try testing.expectEqualStrings("", stream.err);
    // The durable events of the turn, in seq order; the ephemeral ones (status, deltas,
    // presence) come between them as the host sends them. No usage event comes.
    const durable_golden =
        \\1 turn.started
        \\2 queue.updated
        \\3 item.started
        \\4 item.completed
        \\5 item.started
        \\6 item.completed
        \\7 turn.completed
        \\
    ;
    var durable: std.Io.Writer.Allocating = .init(testing.allocator);
    defer durable.deinit();
    var lines = std.mem.splitScalar(u8, stream.out[0 .. stream.out.len - 1], '\n');
    var last: []const u8 = "";
    var session: []const u8 = "";
    var usage_lines: u32 = 0;
    for (0..LINES_MAX) |_| {
        const line = lines.next() orelse break;
        if (last.len > 0) {
            const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, last, .{});
            defer parsed.deinit();
            const event = parsed.value.object;
            if (session.len == 0) session = try testing.allocator.dupe(u8, event.get("session").?.string);
            try testing.expectEqualStrings(session, event.get("session").?.string);
            const kind = event.get("type").?.string;
            if (std.mem.eql(u8, kind, "x-ymir/usage")) usage_lines += 1;
            if (event.get("seq")) |seq| try durable.writer.print("{d} {s}\n", .{ seq.integer, kind });
        }
        last = line;
    } else return error.TooManyLines;
    defer if (session.len > 0) testing.allocator.free(session);
    try testing.expectEqualStrings(durable_golden, durable.written());
    try testing.expectEqual(0, usage_lines);
    try expect_result(result_golden, last);
}

test "oneshot: a turn that fails exits 1 with the provider's error on stderr" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var replay: Replay = .{};
    defer replay.delete();
    try replay.write("data: {\"error\":{\"message\":\"boom\",\"code\":400}}\n\n");
    var text = try run_alone(&.{ "--replay", replay.path() }, .{ .prompt = "hello" });
    defer text.deinit();
    try testing.expectEqual(Exit.failed, text.exit);
    try testing.expect(std.mem.startsWith(u8, text.err, "ymir -p: "));
    try testing.expect(std.mem.find(u8, text.err, "boom") != null);

    var fixture: Fixture = .{};
    defer fixture.stop(testing.io);
    try fixture.start(testing.allocator, testing.io, &.{ "--replay", replay.path() });
    var json = try run_in(&fixture, .{ .prompt = "hello", .format = .json });
    defer json.deinit();
    try testing.expectEqual(Exit.failed, json.exit);
    try expect_runner_ended(&fixture, json.out);
    try testing.expect(std.mem.find(u8, json.out, "\"is_error\":true") != null);
    try testing.expect(std.mem.find(u8, json.out, "boom") != null);
}

// no reference test: git grep -n "max-cost\|over_cap" a0301b53d -- src tools
// nearest: src/one_shot/one_shot_test.odin:148-165; tools/one_shot_check.sh:107-110
test "oneshot: past --max-cost the run interrupts its turn and exits 3" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Each model call asks for the same tool call and costs US$ 0.6: the turn never ends by
    // itself, and the second call passes a cap of US$ 1.
    const head = "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",";
    var replay: Replay = .{};
    defer replay.delete();
    try replay.write(head ++ "\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":null}]}\n\n" ++
        head ++ "\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\"," ++
        "\"function\":{\"name\":\"bash\",\"arguments\":\"{\\\"command\\\":\\\"true\\\"}\"}}]},\"finish_reason\":null}]}\n\n" ++
        head ++ "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        head ++ "\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":12,\"total_tokens\":112,\"cost\":0.6}}\n\n" ++
        "data: [DONE]\n\n");
    var fixture: Fixture = .{};
    defer fixture.stop(testing.io);
    try fixture.start(testing.allocator, testing.io, &.{ "--replay", replay.path() });
    var ran = try run_in(&fixture, .{ .prompt = "loop", .format = .json, .max_cost = 1.0 });
    defer ran.deinit();
    try testing.expectEqual(Exit.capped, ran.exit);
    try expect_runner_ended(&fixture, ran.out);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, ran.out, .{});
    defer parsed.deinit();
    const result = parsed.value.object;
    try testing.expectEqualStrings("cost_cap", result.get("status").?.string);
    try testing.expect(result.get("is_error").?.bool);
    const cost: f64 = switch (result.get("cost") orelse return error.MissingCost) {
        .integer => |amount| @floatFromInt(amount),
        .float => |amount| amount,
        .null, .bool, .number_string, .string, .array, .object => return error.InvalidCost,
    };
    try testing.expect(cost >= 1.0);
    const cap_note = "the one-shot run reached its cost cap (--max-cost)";
    try testing.expect(std.mem.startsWith(u8, result.get("error").?.string, cap_note));
    // The interrupt ended the turn: one turn, not a run to the end of the clock.
    try testing.expectEqual(1, result.get("turns").?.integer);
}

test "oneshot: past --max-cost the run cancels each live subagent of its session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Each model call starts a workflow of one subagent via codemode and costs US$ 0.6. A
    // subagent's model calls get the same stream, so a subagent never ends by itself: only a
    // cancel ends it. The wait gives the workflow the time to start its subagent.
    const call = "{\\\"code\\\":\\\"workflow.start{code=[[" ++
        "local c=subagent.code{task='wait',name='w',query_skip='a test'} " ++
        "return wait{runs={c.run}}]]} wait{mail=true,seconds=3}\\\"}";
    const head = "data: {\"id\":\"c\",\"object\":\"chat.completion.chunk\",\"created\":0,\"model\":\"m\",";
    var replay: Replay = .{};
    defer replay.delete();
    try replay.write(head ++ "\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":null}]}\n\n" ++
        head ++ "\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"type\":\"function\"," ++
        "\"function\":{\"name\":\"codemode\",\"arguments\":\"" ++ call ++ "\"}}]},\"finish_reason\":null}]}\n\n" ++
        head ++ "\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"tool_calls\"}]}\n\n" ++
        head ++ "\"choices\":[],\"usage\":{\"prompt_tokens\":100,\"completion_tokens\":12,\"total_tokens\":112,\"cost\":0.6}}\n\n" ++
        "data: [DONE]\n\n");
    var fixture: Fixture = .{};
    defer fixture.stop(testing.io);
    try fixture.start(testing.allocator, testing.io, &.{ "--replay", replay.path() });
    const options: oneshot.Options = .{
        .prompt = "start subagents",
        .format = .@"stream-json",
        .mode = .full,
        .max_cost = 1.0,
    };
    var ran = try run_in(&fixture, options);
    defer ran.deinit();
    try testing.expectEqual(Exit.capped, ran.exit);

    // The session's subagents, as the host sent them: each one ended by its cancel. An ended
    // subagent leaves `subagents/list`, so its last `subagent.updated` event holds its end state.
    const Seen = struct { id: []const u8, state: []const u8 };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var seen: std.ArrayList(Seen) = .empty;
    var lines = std.mem.splitScalar(u8, ran.out, '\n');
    for (0..LINES_MAX) |_| {
        const line = lines.next() orelse break;
        if (line.len == 0) continue;
        const event = try std.json.parseFromSliceLeaky(std.json.Value, arena, line, .{});
        const kind = event.object.get("type") orelse return error.NoType;
        if (!std.mem.eql(u8, kind.string, "subagent.updated")) continue;
        const data = (event.object.get("data") orelse return error.NoData).object;
        const id = (data.get("session") orelse return error.NoSubagent).string;
        const state = (data.get("state") orelse return error.NoState).string;
        for (seen.items) |*subagent| {
            if (std.mem.eql(u8, subagent.id, id)) {
                subagent.state = state;
                break;
            }
        } else try seen.append(arena, .{ .id = id, .state = state });
    } else return error.TooManyLines;
    try testing.expect(seen.items.len > 0);
    for (seen.items) |subagent| try testing.expectEqualStrings("cancelled", subagent.state);
}

test "oneshot: an approval is answered no; the run goes on and exits 0" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = .{};
    defer fixture.stop(testing.io);
    try fixture.start(testing.allocator, testing.io, &.{ "--tool", "touch denied.txt", "--text", "done" });
    // The fake provider sends a direct call. Let it reach the approval request: with
    // sandbox_bash "ask", a sandboxed bash call of ask mode asks too (H20).
    var settings_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const settings_path = try std.mem.print(&settings_buffer, "{s}/settings.json", .{fixture.state_dir()});
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = settings_path,
        .data = "{\"tools_mode\":\"all\",\"policy_enabled\":\"on\"," ++
            "\"sandbox\":\"on\",\"sandbox_bash\":\"ask\"}",
    });

    var ran = try run_in(&fixture, .{ .prompt = "make a file", .format = .@"stream-json", .mode = .ask });
    defer ran.deinit();
    try testing.expectEqual(Exit.done, ran.exit);
    try testing.expect(std.mem.find(u8, ran.out, "\"type\":\"request.opened\"") != null);
    try testing.expect(std.mem.find(u8, ran.out, "\"type\":\"request.resolved\"") != null);
    try testing.expect(std.mem.find(u8, ran.out, "\"decision\":\"deny\"") != null);
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const denied = try std.mem.print(&path_buffer, "{s}/denied.txt", .{fixture.project()});
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, denied, .{}));
}

test "oneshot: ymir-tui -p - reads the prompt on stdin, finds the host of its state folder and exits 0" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // skip: missing test_options.ymir_tui build artifact.
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(gpa, io, &.{ "--text", "t ", "--deltas", "3" });

    // The build gives a path from the build root; the child runs in the project.
    var tui_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tui_len = try std.Io.Dir.cwd().realPathFile(io, test_options.ymir_tui, &tui_buffer);
    const safe_root = ymir_client.fixture.safe_root;
    var home_buf: [PATH_BYTES_MAX]u8 = undefined;
    const home = try std.mem.print(&home_buf, "{s}/h", .{fixture.root()});
    var pid_buf: [24]u8 = undefined;
    const env_cfg: safe_root.IsolatedEnv = .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = fixture.project(),
        .harness = try std.mem.print(&pid_buf, "{d}", .{ymir_client.fixture.self_pid()}),
    };
    var environ_map = try safe_root.build_isolated_env(gpa, io, env_cfg);
    defer environ_map.deinit();
    var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const socket = try ymir_client.discover.default_socket_path(&socket_buffer, &environ_map);
    const shared_env = [_]safe_root.EnvPair{.{ .name = "YMIR_HOST_MODE", .value = "shared" }};
    var checked_cfg = env_cfg;
    checked_cfg.extra_paths = &.{socket};
    checked_cfg.extra_env = &shared_env;
    var child = try safe_root.spawn_isolated(gpa, io, checked_cfg, .{
        .argv = &.{ tui_buffer[0..tui_len], "-p", "-" },
        .cwd = .{ .path = fixture.project() },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(io);
    try child.stdin.?.writeStreamingAll(io, "hello\n");
    child.stdin.?.close(io);
    child.stdin = null;
    var read_buffer: [4096]u8 = undefined;
    var reader = child.stdout.?.reader(io, &read_buffer);
    const out = try reader.interface.allocRemaining(gpa, .limited(OUTPUT_BYTES_MAX));
    defer gpa.free(out);
    const term = try child.wait(io);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, term);
    try testing.expectEqualStrings("t t t \n", out);
}

test "oneshot start folder: print uses the launch folder" {
    try expect_start_folder(.launch);
}

test "oneshot start folder: print uses the selected git root" {
    try expect_start_folder(.git_root);
}

test "oneshot start folder: an explicit dot wins over git root" {
    try expect_start_folder(.explicit);
}

test "oneshot start folder: damaged GUI state refuses the run with its exact message" {
    try expect_state_message(.damaged);
}

test "oneshot start folder: a busy unreadable journal names the launch folder fallback" {
    try expect_state_message(.busy);
}

const StateCase = enum { damaged, busy };

/// The stderr bytes and the exit of a print run whose GUI state does not give a preference.
fn expect_state_message(case: StateCase) !void {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = .{ .capture_body = true };
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "ok" });
    const cwd = std.Io.Dir.cwd();
    const project = try cwd.realPathFileAlloc(io, fixture.project(), arena);
    const database = try std.fs.path.join(arena, &.{ fixture.state_dir(), "ymir.db" });
    try cwd.writeFile(io, .{ .sub_path = database, .data = "not a database" });
    // A journal with data and no WAL index: the GUI writes, and no committed value is readable.
    if (case == .busy) try cwd.writeFile(io, .{
        .sub_path = try arena.print("{s}-wal", .{database}),
        .data = "not a journal",
    });
    const safe_root = ymir_client.fixture.safe_root;
    const shared_env = [_]safe_root.EnvPair{.{ .name = "YMIR_HOST_MODE", .value = "shared" }};
    const result = try safe_root.run_isolated(arena, io, .{
        .root = fixture.root(),
        .home = try std.fs.path.join(arena, &.{ fixture.root(), "h" }),
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .extra_env = &shared_env,
    }, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .cwd = .{ .path = project },
        .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    });
    switch (case) {
        .damaged => {
            try testing.expectEqual(std.process.Child.Term{ .exited = 1 }, result.term);
            try testing.expectEqualStrings("ymir -p: the GUI state (ymir.db or state.json in " ++
                "the state folder) cannot be read\n", result.stderr);
        },
        .busy => {
            try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, result.term);
            const notice = "ymir: the GUI start folder preference cannot be read while the GUI " ++
                "writes it; the run starts in the launch folder\n";
            try testing.expectEqualStrings(notice, result.stderr);
            const body_path = try std.fs.path.join(arena, &.{ fixture.root(), Fixture.BODY_FILE });
            const body = try cwd.readFileAlloc(io, body_path, arena, .limited(4 * 1024 * 1024));
            const working = try arena.print("Working directory: {s}\\n", .{project});
            try testing.expect(std.mem.find(u8, body, working) != null);
        },
    }
}

const FolderCase = enum { launch, git_root, explicit };

fn expect_start_folder(case: FolderCase) !void {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = .{ .capture_body = true };
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "ok" });
    const cwd = std.Io.Dir.cwd();
    const project = try cwd.realPathFileAlloc(io, fixture.project(), arena);
    const sub = try std.fs.path.join(arena, &.{ project, "sub" });
    try cwd.createDir(io, sub, .default_dir);
    const state_file = try std.fs.path.join(arena, &.{ fixture.state_dir(), "state.json" });
    try cwd.writeFile(io, .{
        .sub_path = state_file,
        .data = switch (case) {
            .launch => "{\"version\":1,\"settings\":{\"start_at\":\"launch\"}}",
            .git_root, .explicit => "{\"version\":1,\"settings\":{\"start_at\":\"git_root\"}}",
        },
    });
    const safe_root = ymir_client.fixture.safe_root;
    const args: []const []const u8 = &.{ fixture.server_path(), "-p", "hello", "." };
    const shared_env = [_]safe_root.EnvPair{.{ .name = "YMIR_HOST_MODE", .value = "shared" }};
    const result = try safe_root.run_isolated(arena, io, .{
        .root = fixture.root(),
        .home = try std.fs.path.join(arena, &.{ fixture.root(), "h" }),
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .extra_env = &shared_env,
    }, .{
        .argv = if (case == .explicit) args else args[0..3],
        .cwd = .{ .path = sub },
        .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    });
    if (!result.term.eql(.success)) std.log.err("print: {s}", .{result.stderr});
    try testing.expect(result.term.eql(.success));
    try cwd.access(io, state_file, .{});
    try testing.expectError(
        error.FileNotFound,
        cwd.access(io, try arena.print("{s}.migrated", .{state_file}), .{}),
    );
    const body_path = try std.fs.path.join(arena, &.{ fixture.root(), Fixture.BODY_FILE });
    const body = try cwd.readFileAlloc(io, body_path, arena, .limited(4 * 1024 * 1024));
    const folder = if (case == .git_root) project else sub;
    const working = try arena.print("Working directory: {s}\\n", .{folder});
    try testing.expect(std.mem.find(u8, body, working) != null);
    const root_line = try arena.print(
        "Project root: {s} (relative paths start at the working directory)",
        .{project},
    );
    try testing.expectEqual(case != .git_root, std.mem.find(u8, body, root_line) != null);
}

// reference: src/cli/one_shot_test.odin:6
test "oneshot: select print mode before the option terminator" {
    try testing.expect(oneshot.wanted(&.{ "-p", "hi" }));
    try testing.expect(oneshot.wanted(&.{ "/x", "--print", "hi" }));
    try testing.expect(!oneshot.wanted(&.{"/x"}));
    try testing.expect(!oneshot.wanted(&.{ "--", "-p" }));
}

// no reference test: git grep -n help a0301b53d -- src/cli/one_shot_test.odin (only parse -h)
test "oneshot: the command line" {
    try testing.expect(oneshot.wanted(&.{ "-p", "hi" }));
    try testing.expect(oneshot.wanted(&.{ "--mode", "ask", "--print", "hi" }));
    try testing.expect(!oneshot.wanted(&.{ "--", "-p" }));
    try testing.expect(!oneshot.wanted(&.{"--gallery"}));
    try testing.expect(!oneshot.wanted(&.{"--help"}));
    try testing.expect(oneshot.wanted(&.{ "-p", "x", "--help" }));

    const tty: cli.Tty = .{ .stdin = true, .stdout = true };
    const full_args: []const []const u8 = &.{
        "-p",         "-",         "--output-format", "stream-json",
        "--mode",     "read-only", "--model",         "fake/m",
        "--max-cost", "0.5",       "work",
    };
    const options = (try cli.parse(full_args, tty)).print;
    try testing.expect(options.read_stdin);
    try testing.expectEqual(oneshot.OutputFormat.@"stream-json", options.format);
    try testing.expectEqual(@as(?oneshot.Mode, .@"read-only"), options.mode);
    try testing.expectEqualStrings("fake/m", options.model.?);
    try testing.expectEqual(@as(?f64, 0.5), options.max_cost);
    try testing.expectEqualStrings("work", options.dir.?);

    const defaults = (try cli.parse(&.{ "-p", "hi" }, tty)).print;
    try testing.expectEqual(oneshot.OutputFormat.text, defaults.format);
    try testing.expectEqual(null, defaults.mode);
    try testing.expectEqual(null, defaults.model);
    try testing.expectEqual(null, defaults.max_cost);
    try testing.expectEqual(null, defaults.dir);
    try testing.expectEqual(cli.Command.help, try cli.parse(&.{"--help"}, tty));
    try testing.expectEqual(
        cli.Command.help,
        try cli.parse(&.{ "--bad", "-p", "hi", "--help" }, tty),
    );
    try testing.expectEqual(cli.Command.help, try cli.parse(&.{ "-p", "--help" }, tty));
    // After `--` a word that starts with a dash is the dir when `-p` already took a prompt.
    const escaped = (try cli.parse(&.{ "-p", "hi", "--", "-dir" }, tty)).print;
    try testing.expectEqualStrings("-dir", escaped.dir.?);

    try testing.expectError(error.NoPrompt, cli.parse(&.{"-p"}, tty));
    try testing.expectError(error.TwoPrompts, cli.parse(&.{ "-p", "a", "--print", "b" }, tty));
    try testing.expectError(
        error.BadFormat,
        cli.parse(&.{ "-p", "a", "--output-format", "yaml" }, tty),
    );
    try testing.expectError(error.BadMode, cli.parse(&.{ "-p", "a", "--mode", "yolo" }, tty));
    const fuzzy_m = (try cli.parse(&.{ "-p", "a", "--model", "m" }, tty)).print.model.?;
    try testing.expectEqualStrings("m", fuzzy_m);
    try testing.expectError(error.BadModel, cli.parse(&.{ "-p", "a", "--model", "/m" }, tty));
    try testing.expectError(error.BadModel, cli.parse(&.{ "-p", "a", "--model", "fake/" }, tty));
    try testing.expectError(error.BadCost, cli.parse(&.{ "-p", "a", "--max-cost", "0" }, tty));
    try testing.expectError(error.BadCost, cli.parse(&.{ "-p", "a", "--max-cost", "x" }, tty));
    try testing.expectError(
        error.BadCost,
        cli.parse(&.{ "-p", "a", "--max-cost", "2000000" }, tty),
    );
    try testing.expectError(error.UnknownFlag, cli.parse(&.{ "-p", "a", "--fast" }, tty));
    try testing.expectError(error.TwoDirs, cli.parse(&.{ "-p", "a", "x", "y" }, tty));
    try testing.expectError(error.EmptyPrompt, cli.parse(&.{ "-p", " \t" }, tty));
    try testing.expect((try cli.parse(&.{ "-p", "-" }, tty)).print.read_stdin);
    // The full check finds an error that a help flag hides.
    try testing.expectEqual(
        cli.Command.help,
        try cli.parse(&.{ "-p", "hi", "-h", "--bogus" }, tty),
    );
    try testing.expectError(
        error.UnknownFlag,
        cli.parse_all(&.{ "-p", "hi", "-h", "--bogus" }, tty),
    );
}

const HOST_PROBE_POLLS_MAX: u32 = 500;
const HOST_PROBE_STEP_MS: u32 = 10;
fn probe_host_pid(gpa: std.mem.Allocator, io: std.Io, socket_path: []const u8) ?std.posix.pid_t {
    var client: Client = Client.init(gpa, io, .{
        .name = "probe",
        .timeout_ms = 500,
    }) catch return null;
    defer client.deinit();
    client.connect(socket_path) catch return null;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const init_res = client.handshake(arena_state.allocator()) catch return null;
    if (init_res.server_info.pid <= 0) return null;
    return @intCast(init_res.server_info.pid);
}

fn pid_alive(pid: std.posix.pid_t) bool {
    std.posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
        error.ProcessNotFound => return false,
        else => return true,
    };
    return true;
}

fn wait_pid_gone(io: std.Io, pid: std.posix.pid_t) bool {
    for (0..HOST_PROBE_POLLS_MAX) |_| {
        if (!pid_alive(pid)) return true;
        io.sleep(.fromMilliseconds(HOST_PROBE_STEP_MS), .awake) catch return !pid_alive(pid);
    }
    return !pid_alive(pid);
}

fn cleanup_leaked_host(io: std.Io, pid: ?std.posix.pid_t) void {
    const id = pid orelse return;
    if (!pid_alive(id)) return;
    std.posix.kill(id, .TERM) catch |err|
        std.log.warn("oneshot test: TERM host {d}: {t}", .{ id, err });
    if (!wait_pid_gone(io, id)) {
        std.posix.kill(-id, .KILL) catch |err|
            std.log.warn("oneshot test: KILL host group {d}: {t}", .{ id, err });
    }
}

test "oneshot: cold host stops on exit, SIGINT, SIGTERM, SIGKILL; warm host stays" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(gpa);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "ok" });

    const cwd = std.Io.Dir.cwd();
    const project = try cwd.realPathFileAlloc(io, fixture.project(), arena);
    const home = try arena.print("{s}/h", .{fixture.root()});

    const warm_pid = probe_host_pid(gpa, io, fixture.host.?.socket_path()) orelse
        return error.NoWarmHost;

    const safe_root = ymir_client.fixture.safe_root;
    const provider_extra = [_]safe_root.EnvPair{
        .{ .name = "YMIR_PROVIDER_FAKE_MODELS", .value = "m" },
        .{ .name = "YMIR_MODEL", .value = "fake/m" },
    };
    var fast_provider = try safe_root.spawn_isolated(arena, io, .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .extra_env = &provider_extra,
    }, .{
        .argv = &.{ fixture.server_path(), "fake-provider", "--text", "ok" },
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer fast_provider.kill(io);
    var line_buffer: [ymir_client.discover.LINE_BYTES_MAX]u8 = undefined;
    const fast_url = try ymir_client.discover.wait_line(
        io,
        fast_provider.stdout.?,
        "listening on ",
        &line_buffer,
        ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    );
    const fast_extra = [_]safe_root.EnvPair{
        .{ .name = "YMIR_HOST_MODE", .value = "shared" },
        .{ .name = "YMIR_PROVIDER_FAKE_MODELS", .value = "m" },
        .{ .name = "YMIR_MODEL", .value = "fake/m" },
        .{ .name = "YMIR_PROVIDER_FAKE_URL", .value = fast_url },
    };
    // 1) Normal cold exit: host started by -p must not stay alive.
    const cold_ok = try arena.print("{s}/c_ok", .{fixture.root()});
    const cold_ok_sock = try arena.print("{s}/run/host/server.sock", .{cold_ok});
    const ok_result = try safe_root.run_isolated(arena, io, .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = cold_ok,
        .project = project,
        .extra_env = &fast_extra,
    }, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .cwd = .{ .path = project },
        .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ok_result.term);
    try testing.expectEqualStrings("ok\n", ok_result.stdout);
    var leaked_ok = probe_host_pid(gpa, io, cold_ok_sock);
    defer cleanup_leaked_host(io, leaked_ok);
    try testing.expectEqual(@as(?std.posix.pid_t, null), leaked_ok);
    leaked_ok = null;
    try testing.expectError(error.FileNotFound, cwd.access(io, cold_ok_sock, .{}));

    // 2) Warm host stays alive after normal -p run.
    const warm_result = try safe_root.run_isolated(arena, io, .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .extra_env = &fast_extra,
    }, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .cwd = .{ .path = project },
        .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, warm_result.term);
    try testing.expectEqual(warm_pid, probe_host_pid(gpa, io, fixture.host.?.socket_path()).?);

    // 3) Slow provider for SIGINT, SIGTERM, and SIGKILL tests.
    var slow_provider = try safe_root.spawn_isolated(arena, io, .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .extra_env = &provider_extra,
    }, .{
        .argv = &.{ fixture.server_path(), "fake-provider", "--text", "ok", "--delay", "10000" },
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer slow_provider.kill(io);
    const slow_url = try ymir_client.discover.wait_line(
        io,
        slow_provider.stdout.?,
        "listening on ",
        &line_buffer,
        ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    );
    const slow_extra = [_]safe_root.EnvPair{
        .{ .name = "YMIR_HOST_MODE", .value = "shared" },
        .{ .name = "YMIR_PROVIDER_FAKE_MODELS", .value = "m" },
        .{ .name = "YMIR_MODEL", .value = "fake/m" },
        .{ .name = "YMIR_PROVIDER_FAKE_URL", .value = slow_url },
    };
    for ([_]std.posix.SIG{ .INT, .TERM, .KILL }, 0..) |sig, index| {
        const cold_sig = try arena.print("{s}/c_s{d}", .{ fixture.root(), index });
        const cold_sock = try arena.print("{s}/run/host/server.sock", .{cold_sig});
        var child = try safe_root.spawn_isolated(arena, io, .{
            .root = fixture.root(),
            .home = home,
            .tmp = fixture.root(),
            .state_dir = cold_sig,
            .project = project,
            .extra_env = &slow_extra,
        }, .{
            .argv = &.{ fixture.server_path(), "-p", "hello" },
            .cwd = .{ .path = project },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        var spawned_pid: ?std.posix.pid_t = null;
        for (0..HOST_PROBE_POLLS_MAX) |_| {
            if (probe_host_pid(gpa, io, cold_sock)) |pid| {
                spawned_pid = pid;
                break;
            }
            try io.sleep(.fromMilliseconds(HOST_PROBE_STEP_MS), .awake);
        }
        const host_pid = spawned_pid orelse return error.ColdHostNeverStarted;
        defer cleanup_leaked_host(io, host_pid);
        try std.posix.kill(child.id.?, sig);
        _ = try child.wait(io);
        try testing.expect(wait_pid_gone(io, host_pid));
        try testing.expectError(error.FileNotFound, cwd.access(io, cold_sock, .{}));
    }

    // 4) Warm host stays alive when a -p run that reused it receives SIGINT.
    var warm_child = try safe_root.spawn_isolated(arena, io, .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .extra_env = &slow_extra,
    }, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer warm_child.kill(io);
    try io.sleep(.fromMilliseconds(150), .awake);
    try std.posix.kill(warm_child.id.?, .INT);
    _ = try warm_child.wait(io);
    try testing.expectEqual(warm_pid, probe_host_pid(gpa, io, fixture.host.?.socket_path()).?);
}

test "oneshot: cli parse routes no args to TUI, args to CLI, flags, subcommands, and errors" {
    const tty: cli.Tty = .{ .stdin = true, .stdout = true };

    // No args in a TTY -> interactive TUI.
    const def = try cli.parse(&.{}, tty);
    try testing.expect(def == .tui);
    try testing.expectEqual(cli.SessionTarget.new, def.tui.session);
    try testing.expectEqualStrings(".", def.tui.folder);

    // -h / --help and -v / --version.
    try testing.expectEqual(cli.Command.help, try cli.parse(&.{"-h"}, tty));
    try testing.expectEqual(cli.Command.help, try cli.parse(&.{"--help"}, tty));
    try testing.expectEqual(cli.Command.help, try cli.parse(&.{ "-p", "hi", "-h" }, tty));
    try testing.expectEqual(cli.Command.version, try cli.parse(&.{"-v"}, tty));
    try testing.expectEqual(cli.Command.version, try cli.parse(&.{"--version"}, tty));

    // Subcommand routing preserves trailing flags (including -h).
    const sub_usage = try cli.parse(&.{ "usage", "--json" }, tty);
    try testing.expectEqual(cli.Subcommand.usage, sub_usage.subcommand.kind);
    try testing.expectEqual(@as(usize, 1), sub_usage.subcommand.args.len);
    try testing.expectEqualStrings("--json", sub_usage.subcommand.args[0]);

    const sub_vault = try cli.parse(&.{ "vault", "--help" }, tty);
    try testing.expectEqual(cli.Subcommand.vault, sub_vault.subcommand.kind);
    try testing.expectEqualStrings("--help", sub_vault.subcommand.args[0]);

    const sub_auth = try cli.parse(&.{"auth"}, tty);
    try testing.expectEqual(cli.Subcommand.auth, sub_auth.subcommand.kind);

    // Positional prompt triggers CLI print mode.
    const pos = try cli.parse(&.{"fix tests"}, tty);
    try testing.expect(pos == .print);
    try testing.expectEqualStrings("fix tests", pos.print.prompt.?);
    try testing.expect(!pos.print.read_stdin);

    // Non-TTY stdout triggers auto-print; non-TTY stdin reads stdin automatically.
    const piped = try cli.parse(&.{"review"}, .{ .stdin = false, .stdout = true });
    try testing.expect(piped == .print);
    try testing.expect(piped.print.read_stdin);
    try testing.expectEqualStrings("review", piped.print.prompt.?);

    const stdin_only = try cli.parse(&.{}, .{ .stdin = false, .stdout = false });
    try testing.expect(stdin_only == .print);
    try testing.expect(stdin_only.print.read_stdin);
    try testing.expectEqual(@as(?[]const u8, null), stdin_only.print.prompt);

    try testing.expectError(error.NoPrompt, cli.parse(&.{}, .{ .stdin = true, .stdout = false }));

    // @file and @image tokens before `--`; after `--` treated as literal prompt.
    const att = try cli.parse(&.{ "@notes.md", "@shot.png", "explain" }, tty);
    try testing.expect(att == .print);
    try testing.expectEqual(@as(usize, 2), att.print.attachment_slice().len);
    try testing.expectEqualStrings("notes.md", att.print.attachment_slice()[0]);
    try testing.expectEqualStrings("shot.png", att.print.attachment_slice()[1]);
    try testing.expectEqualStrings("explain", att.print.prompt.?);

    const escaped = try cli.parse(&.{ "--", "@literal" }, tty);
    try testing.expect(escaped == .print);
    try testing.expectEqual(@as(usize, 0), escaped.print.attachment_slice().len);
    try testing.expectEqualStrings("@literal", escaped.print.prompt.?);

    // Fuzzy --model with :thinking suffix, --thinking override, --no-session, --dir.
    const mod_tui = try cli.parse(&.{ "--model", "sonnet:high", "--dir", "/proj" }, tty);
    try testing.expect(mod_tui == .tui);
    try testing.expectEqualStrings("sonnet", mod_tui.tui.model.?);
    try testing.expectEqual(@as(?cli.Thinking, .high), mod_tui.tui.thinking);
    try testing.expectEqualStrings("/proj", mod_tui.tui.folder);

    const mod_override = try cli.parse(&.{ "--model", "sonnet:high", "--thinking", "low" }, tty);
    try testing.expect(mod_override == .tui);
    try testing.expectEqual(@as(?cli.Thinking, .low), mod_override.tui.thinking);

    const no_sess = try cli.parse(&.{ "--no-session", "hi" }, tty);
    try testing.expect(no_sess == .print);
    try testing.expectEqual(cli.SessionTarget.no_session, no_sess.print.session);

    // --list-models with optional query.
    const lm_all = try cli.parse(&.{"--list-models"}, tty);
    try testing.expect(lm_all == .list_models);
    try testing.expectEqual(@as(?[]const u8, null), lm_all.list_models.query);

    const lm_q = try cli.parse(&.{ "--list-models", "sonnet" }, tty);
    try testing.expect(lm_q == .list_models);
    try testing.expectEqualStrings("sonnet", lm_q.list_models.query.?);

    // Error cases (exit 2).
    try testing.expectError(error.UnknownFlag, cli.parse(&.{"--bogus"}, tty));
    try testing.expectError(error.BadThinking, cli.parse(&.{ "--thinking", "turbo" }, tty));
    try testing.expectError(error.BadModel, cli.parse(&.{ "--model", "/m" }, tty));
    try testing.expectError(error.BadModel, cli.parse(&.{ "--model", "fake/" }, tty));
    try testing.expectError(error.BadModel, cli.parse(&.{ "--model", ":high" }, tty));
    try testing.expectError(error.ConflictingSession, cli.parse(&.{ "-c", "-r" }, tty));
    try testing.expectError(
        error.ConflictingSession,
        cli.parse(&.{ "--no-session", "-c", "hi" }, tty),
    );
    try testing.expectError(error.ResumeNotInteractive, cli.parse(&.{ "-r", "hi" }, tty));
    try testing.expectError(
        error.ResumeNotInteractive,
        cli.parse(&.{"-r"}, .{ .stdin = false, .stdout = true }),
    );
    try testing.expectError(error.EmptyAttachment, cli.parse(&.{"@"}, tty));
}

test "oneshot: cli model_match resolves exact, substring, fuzzy, :thinking suffix, and ambiguity" {
    const models = [_]ymir_client.wire.ModelInfo{
        .{
            .provider = "anthropic",
            .id = "claude-sonnet-4-6",
            .name = "Claude Sonnet 4.6",
            .context_window = 200_000,
        },
        .{
            .provider = "anthropic",
            .id = "claude-opus-4-6",
            .name = "Claude Opus 4.6",
            .context_window = 200_000,
        },
        .{ .provider = "openai", .id = "gpt-5", .name = "GPT-5", .context_window = 128_000 },
    };

    const s1 = try model_match.parse_spec("sonnet:high");
    try testing.expectEqualStrings("sonnet", s1.query);
    try testing.expectEqual(@as(?model_match.Thinking, .high), s1.thinking);

    const s2 = try model_match.parse_spec("anthropic/claude-opus-4-6:off");
    try testing.expectEqualStrings("anthropic/claude-opus-4-6", s2.query);
    try testing.expectEqual(@as(?model_match.Thinking, .off), s2.thinking);

    try testing.expectError(error.BadModel, model_match.parse_spec(""));
    try testing.expectError(error.BadModel, model_match.parse_spec(":high"));
    try testing.expectError(error.BadModel, model_match.parse_spec("/m"));
    try testing.expectError(error.BadModel, model_match.parse_spec("p/"));

    // Exact provider/id.
    const exact = model_match.match(&models, "openai/gpt-5");
    try testing.expectEqualStrings("gpt-5", exact.unique.id);

    // Unique substring.
    const sub = model_match.match(&models, "sonnet");
    try testing.expectEqualStrings("claude-sonnet-4-6", sub.unique.id);

    // Ambiguous substring ("claude" matches both sonnet and opus).
    const amb = model_match.match(&models, "claude");
    try testing.expect(amb == .ambiguous);
    try testing.expectEqual(@as(usize, 2), amb.ambiguous.total);

    // Fuzzy subsequence ("cop46" -> claude-opus-4-6).
    const fz = model_match.match(&models, "cop46");
    try testing.expectEqualStrings("claude-opus-4-6", fz.unique.id);

    // No match.
    try testing.expectEqual(model_match.Match.none, model_match.match(&models, "nonexistent"));

    // Ambiguous formatting and --list-models formatting.
    var amb_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer amb_out.deinit();
    try model_match.format_ambiguous(&amb_out.writer, "claude", amb.ambiguous);
    try testing.expect(std.mem.find(u8, amb_out.written(), "anthropic/claude-sonnet-4-6") != null);
    try testing.expect(std.mem.find(u8, amb_out.written(), "anthropic/claude-opus-4-6") != null);

    var list_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer list_out.deinit();
    try model_match.format_model_list(&list_out.writer, &models, "sonnet");
    try testing.expect(std.mem.find(u8, list_out.written(), "anthropic/claude-sonnet-4-6") != null);
    try testing.expect(std.mem.find(u8, list_out.written(), "200k") != null);
    const listed_text = list_out.written();
    try testing.expect(std.mem.find(u8, listed_text, "adaptive,off,low,medium,high") != null);
    try testing.expect(std.mem.find(u8, list_out.written(), "gpt-5") == null);
}

fn spawn_ymir_binary(
    arena: std.mem.Allocator,
    io: std.Io,
    fixture: *const Fixture,
    bin_path: []const u8,
    extra_args: []const []const u8,
    stdin_bytes: ?[]const u8,
) !struct { term: std.process.Child.Term, stdout: []u8, stderr: []u8 } {
    const safe_root = ymir_client.fixture.safe_root;
    const cwd = std.Io.Dir.cwd();
    const project = try cwd.realPathFileAlloc(io, fixture.project(), arena);
    const home = try std.fs.path.join(arena, &.{ fixture.root(), "h" });
    var pid_buf: [24]u8 = undefined;
    const env_cfg: safe_root.IsolatedEnv = .{
        .root = fixture.root(),
        .home = home,
        .tmp = fixture.root(),
        .state_dir = fixture.state_dir(),
        .project = project,
        .harness = try std.mem.print(&pid_buf, "{d}", .{ymir_client.fixture.self_pid()}),
    };
    var environ_map = try safe_root.build_isolated_env(arena, io, env_cfg);
    defer environ_map.deinit();
    var sock_buf: [PATH_BYTES_MAX]u8 = undefined;
    const socket = try ymir_client.discover.default_socket_path(&sock_buf, &environ_map);
    const shared_env = [_]safe_root.EnvPair{.{ .name = "YMIR_HOST_MODE", .value = "shared" }};
    var checked_cfg = env_cfg;
    checked_cfg.extra_paths = &.{socket};
    checked_cfg.extra_env = &shared_env;
    const argv = try arena.alloc([]const u8, 1 + extra_args.len);
    argv[0] = bin_path;
    @memcpy(argv[1..], extra_args);

    var child = try safe_root.spawn_isolated(arena, io, checked_cfg, .{
        .argv = argv,
        .cwd = .{ .path = project },
        .stdin = if (stdin_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    defer child.kill(io);
    if (stdin_bytes) |bytes| {
        try child.stdin.?.writeStreamingAll(io, bytes);
        child.stdin.?.close(io);
        child.stdin = null;
    }
    var out_buf: [4096]u8 = undefined;
    var out_reader = child.stdout.?.reader(io, &out_buf);
    const stdout = try out_reader.interface.allocRemaining(arena, .limited(OUTPUT_BYTES_MAX));
    var err_buf: [4096]u8 = undefined;
    var err_reader = child.stderr.?.reader(io, &err_buf);
    const stderr = try err_reader.interface.allocRemaining(arena, .limited(OUTPUT_BYTES_MAX));
    const term = try child.wait(io);
    return .{ .term = term, .stdout = stdout, .stderr = stderr };
}

test "oneshot: cli binary -h, -v, bad flag exit 2, and subcommand dispatch" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "ok" });

    const cwd = std.Io.Dir.cwd();
    const real_bin = try cwd.realPathFileAlloc(io, test_options.ymir_tui, arena);
    const real_srv = try cwd.realPathFileAlloc(io, fixture.server_path(), arena);
    // Place ymir and ymir-server side by side so discover.server_next_to_self finds ymir-server.
    const bin_dir = try std.fs.path.join(arena, &.{ fixture.root(), "bin" });
    try cwd.createDir(io, bin_dir, .default_dir);
    const ymir_link = try std.fs.path.join(arena, &.{ bin_dir, "ymir" });
    const srv_link = try std.fs.path.join(arena, &.{ bin_dir, "ymir-server" });
    try cwd.copyFile(real_bin, cwd, ymir_link, io, .{});
    try cwd.copyFile(real_srv, cwd, srv_link, io, .{});

    // -h prints USAGE to stdout and exits 0.
    const help = try spawn_ymir_binary(arena, io, &fixture, ymir_link, &.{"-h"}, null);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, help.term);
    try testing.expectEqualStrings(cli.USAGE, help.stdout);
    try testing.expectEqualStrings("", help.stderr);

    // -v prints one line `ymir <version> build <build_id>` to stdout and exits 0.
    const ver = try spawn_ymir_binary(arena, io, &fixture, ymir_link, &.{"-v"}, null);
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, ver.term);
    try testing.expectEqualStrings("", ver.stderr);
    try testing.expect(std.mem.startsWith(u8, ver.stdout, "ymir "));
    try testing.expect(std.mem.find(u8, ver.stdout, " build ") != null);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, ver.stdout, "\n"));

    // Bad flag prints error to stderr and exits 2.
    const bad = try spawn_ymir_binary(
        arena,
        io,
        &fixture,
        ymir_link,
        &.{"--not-a-real-flag"},
        null,
    );
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, bad.term);
    try testing.expectEqualStrings("", bad.stdout);
    try testing.expect(bad.stderr.len > 0);

    // Subcommand `usage --help` runs in-process.
    const usage = try spawn_ymir_binary(
        arena,
        io,
        &fixture,
        ymir_link,
        &.{ "usage", "--help" },
        null,
    );
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, usage.term);
    try testing.expect(std.mem.find(u8, usage.stdout, "usage: ymir usage") != null);

    // Subcommand `vault help` spawns ymir-server next to self and forwards stdout and exit 0.
    const vault_help = try spawn_ymir_binary(
        arena,
        io,
        &fixture,
        ymir_link,
        &.{ "vault", "help" },
        null,
    );
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, vault_help.term);
    try testing.expect(std.mem.find(u8, vault_help.stdout, "usage: ymir-server vault") != null);

    // Non-zero exit codes from ymir-server subcommands are forwarded verbatim.
    const vault_bad = try spawn_ymir_binary(
        arena,
        io,
        &fixture,
        ymir_link,
        &.{ "vault", "--bogus" },
        null,
    );
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, vault_bad.term);

    // Reserved subcommand `auth` reports not available yet on stderr.
    const auth = try spawn_ymir_binary(arena, io, &fixture, ymir_link, &.{"auth"}, null);
    try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, auth.term);
    try testing.expect(std.mem.find(u8, auth.stderr, "not available") != null);
}

test "oneshot: cli real host prompt, stdin, @file, @image, --model, --list-models, --no-session" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    if (test_options.ymir_tui.len == 0) return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    const cwd = std.Io.Dir.cwd();
    const real_bin = try cwd.realPathFileAlloc(io, test_options.ymir_tui, arena);

    // 1) Positional prompt, piped stdin, @file, @image, fuzzy --model:thinking, and --no-session.
    {
        var fixture: Fixture = .{ .capture_body = true };
        defer fixture.stop(io);
        try fixture.start(arena, io, &.{ "--text", "answered" });
        const project = try cwd.realPathFileAlloc(io, fixture.project(), arena);

        try cwd.writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ project, "note.txt" }),
            .data = "hello from note file",
        });
        // Minimal 1x1 PNG header bytes.
        const tiny_png = [_]u8{ 0x89, 'P', 'N', 'G', 0x0d, 0x0a, 0x1a, 0x0a };
        try cwd.writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ project, "pic.png" }),
            .data = &tiny_png,
        });

        // Missing @file fails fast with exit 2.
        const missing = try spawn_ymir_binary(
            arena,
            io,
            &fixture,
            real_bin,
            &.{ "@no_such.txt", "hi" },
            null,
        );
        try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, missing.term);
        try testing.expect(std.mem.find(u8, missing.stderr, "no_such.txt") != null);

        // A file with an image name and no image in it fails the same way.
        try cwd.writeFile(io, .{
            .sub_path = try std.fs.path.join(arena, &.{ project, "bad.png" }),
            .data = "not an image",
        });
        const bad_image = try spawn_ymir_binary(
            arena,
            io,
            &fixture,
            real_bin,
            &.{ "@bad.png", "hi" },
            null,
        );
        try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, bad_image.term);
        try testing.expect(std.mem.find(u8, bad_image.stderr, "bad.png") != null);

        // Unknown model fails fast with exit 2.
        const bad_mod = try spawn_ymir_binary(
            arena,
            io,
            &fixture,
            real_bin,
            &.{ "--model", "does-not-exist", "hi" },
            null,
        );
        try testing.expectEqual(std.process.Child.Term{ .exited = 2 }, bad_mod.term);

        // Piped stdin + prompt + @file + @image + fuzzy --model m:high + --no-session.
        const res = try spawn_ymir_binary(
            arena,
            io,
            &fixture,
            real_bin,
            &.{ "--no-session", "--model", "m:high", "@note.txt", "@pic.png", "ask this" },
            "piped context\n",
        );
        if (!res.term.eql(.success)) std.log.err("cli run stderr: {s}", .{res.stderr});
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, res.term);
        try testing.expectEqualStrings("answered\n", res.stdout);

        const body_path = try std.fs.path.join(arena, &.{ fixture.root(), Fixture.BODY_FILE });
        const body = try cwd.readFileAlloc(io, body_path, arena, .limited(4 * 1024 * 1024));
        try testing.expect(std.mem.find(u8, body, "hello from note file") != null);
        try testing.expect(std.mem.find(u8, body, "piped context") != null);
        try testing.expect(std.mem.find(u8, body, "ask this") != null);
        // Base64 of tiny_png: "iVBORw0KGgo="
        try testing.expect(std.mem.find(u8, body, "iVBORw0KGgo=") != null);

        // --no-session trashed the temporary session: project/sessions lists none.
        var client: Client = try .init(testing.allocator, io, .{ .name = "check-no-session" });
        defer client.deinit();
        try client.connect(fixture.host.?.socket_path());
        _ = try client.handshake(arena);
        const listed = try client.call(arena, .@"project/sessions", .{ .root = project });
        try testing.expectEqual(@as(usize, 0), listed.sessions.len);
    }

    // 2) --list-models lists models with context and efforts, exits 0.
    {
        var fixture: Fixture = .{};
        defer fixture.stop(io);
        try fixture.start(arena, io, &.{ "--text", "ok" });
        const lm = try spawn_ymir_binary(arena, io, &fixture, real_bin, &.{"--list-models"}, null);
        if (!lm.term.eql(.success)) std.log.err("list-models stderr: {s}", .{lm.stderr});
        try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, lm.term);
        try testing.expect(std.mem.find(u8, lm.stdout, "fake/m") != null);
    }
}

fn send_error(peer: Stream, call: WireCall, code: i64, message: []const u8) !void {
    var out = peer.writer(testing.io, &.{});
    try out.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}\n",
        .{ call.id, code, message },
    );
}

fn send_raw(peer: Stream, line: []const u8) !void {
    var out = peer.writer(testing.io, &.{});
    try out.interface.writeAll(line);
}

fn serve_handshake(peer: Stream, arena: std.mem.Allocator, methods_json: []const u8) !void {
    const init = try next_call(peer, arena);
    try testing.expectEqualStrings("initialize", init.method);
    const body = try std.fmt.allocPrint(
        arena,
        "{{\"protocol_version\":1,\"server_info\":{{\"name\":\"test\",\"version\":\"1\"}}," ++
            "\"client\":{{\"id\":\"c\",\"level\":\"drive\"}}," ++
            "\"capabilities\":{{\"methods\":[{s}]}}}}",
        .{methods_json},
    );
    try send_result(peer, init, body);
    try testing.expectEqualStrings("initialized", (try next_call(peer, arena)).method);
}

fn serve_close_within(listener: *Listener, wait_ms: i32) !void {
    const io = testing.io;
    if (!ready(listener.socket.handle, wait_ms)) return error.NoCloseConnection;
    const peer = try listener.accept(io);
    defer peer.close(io);
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    try serve_handshake(peer, arena, "\"session/close\"");
    const close = try next_call(peer, arena);
    try testing.expectEqualStrings("session/close", close.method);
    try send_result(peer, close, "{\"closed\":true}");
}

fn run_mock_client(
    client: *Client,
    options: oneshot.Options,
    out: *std.Io.Writer,
    err_out: *std.Io.Writer,
) !Exit {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    _ = try client.handshake(memory.allocator());
    return oneshot.run(testing.allocator, client, options, .{ .root = "." }, out, err_out);
}

const ALL_MOCK_METHODS =
    "\"session/create\",\"session/subscribe\",\"session/unsubscribe\",\"session/close\"," ++
    "\"session/stats\",\"subagents/list\",\"subagents/cancel\",\"turn/start\"," ++
    "\"turn/interrupt\",\"request/respond\",\"model/list\",\"settings/write\"";

test "oneshot: async backlog retries unanswered request/respond denies instead of dropping them" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try ymir_client.fixture.safe_root.create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("fixture: {t}", .{err});
    const path = try std.fs.path.join(arena, &.{ root, "wire.sock" });
    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    var client: Client = try .init(testing.allocator, io, .{ .timeout_ms = 3000 });
    defer client.deinit();
    try client.connect(path);
    const peer = try listener.accept(io);
    defer peer.close(io);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();
    const opts: oneshot.Options = .{ .prompt = "test", .format = .json };
    var run_task = try io.concurrent(
        run_mock_client,
        .{ &client, opts, &out.writer, &err_out.writer },
    );
    defer _ = run_task.cancel(io) catch null;

    try serve_handshake(peer, arena, ALL_MOCK_METHODS);
    const create = try next_call(peer, arena);
    try testing.expectEqualStrings("session/create", create.method);
    try send_result(peer, create, "{\"session\":\"s_created\"}");
    const sub = try next_call(peer, arena);
    try testing.expectEqualStrings("session/subscribe", sub.method);
    try send_result(peer, sub, "{\"last_seq\":0}");
    const turn = try next_call(peer, arena);
    try testing.expectEqualStrings("turn/start", turn.method);

    // Burst 18 request.opened events (more than ASYNC_SLOTS_MAX = 16) before answering any.
    const burst: usize = ymir_client.client.ASYNC_SLOTS_MAX + 2;
    for (0..burst) |i| {
        const ev = try std.fmt.allocPrint(
            arena,
            "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"s_created\"," ++
                "\"type\":\"request.opened\",\"data\":{{\"request\":\"r_{d}\"," ++
                "\"session\":\"s_created\",\"kind\":\"tool\"}}}}}}\n",
            .{i},
        );
        try send_raw(peer, ev);
    }
    try send_result(peer, turn, "{\"item\":\"i\",\"queued\":false,\"seq\":1}");

    // Collect the first 16 denies without replying so all async slots saturate and hit Backlog.
    var first_batch: [ymir_client.client.ASYNC_SLOTS_MAX]WireCall = undefined;
    var received: [burst]bool = @splat(false);
    var first_count: usize = 0;
    for (0..burst * 2) |_| {
        if (first_count == first_batch.len) break;
        const call = try next_call(peer, arena);
        const method = std.meta.stringToEnum(ymir_client.wire.Method, call.method) orelse
            return error.UnexpectedRequest;
        switch (method) {
            .@"request/respond" => {
                first_batch[first_count] = call;
                first_count += 1;
                const req_id = call.params.object.get("request").?.string;
                const idx = try std.fmt.parseInt(usize, req_id[2..], 10);
                received[idx] = true;
            },
            .@"session/stats", .@"subagents/list" => try send_result(peer, call, "{}"),
            else => return error.UnexpectedRequest,
        }
    }
    try testing.expectEqual(first_batch.len, first_count);
    // Now release the 16 slots and require the remaining 2 denies to be retried and arrive.
    for (first_batch) |call| try send_result(peer, call, "{\"seq\":1}");

    var remaining: usize = burst - first_batch.len;
    for (0..6) |_| {
        if (remaining == 0) break;
        const call = try next_call(peer, arena);
        const method = std.meta.stringToEnum(ymir_client.wire.Method, call.method) orelse
            return error.UnexpectedRequest;
        switch (method) {
            .@"request/respond" => {
                const req_id = call.params.object.get("request").?.string;
                const idx = try std.fmt.parseInt(usize, req_id[2..], 10);
                received[idx] = true;
                try send_result(peer, call, "{\"seq\":1}");
                remaining -= 1;
            },
            .@"session/stats", .@"subagents/list" => try send_result(peer, call, "{}"),
            else => return error.UnexpectedRequest,
        }
    }
    try testing.expectEqual(@as(usize, 0), remaining);
    for (received) |seen| try testing.expect(seen);

    try send_raw(
        peer,
        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_created\"," ++
            "\"type\":\"turn.completed\",\"data\":{\"status\":\"completed\"}}}\n",
    );
    for (0..20) |_| {
        const call = try next_call(peer, arena);
        const method = std.meta.stringToEnum(ymir_client.wire.Method, call.method) orelse
            return error.UnexpectedRequest;
        switch (method) {
            .@"session/stats", .@"subagents/list" => try send_result(peer, call, "{}"),
            .@"session/unsubscribe" => {
                try send_result(peer, call, "{}");
                break;
            },
            else => return error.UnexpectedRequest,
        }
    } else return error.NoUnsubscribe;

    var closer = try io.concurrent(serve_close_within, .{ &listener, 3000 });
    defer closer.cancel(io) catch |err| std.log.debug("close responder: {t}", .{err});
    const exit = try run_task.await(io);
    try closer.await(io);
    try testing.expectEqual(Exit.done, exit);
}

const AsyncVoidCase = enum {
    respond_bad_message,
    respond_timeout,
    respond_remote_ignored,
    interrupt_bad_message,
    cancel_bad_message,
};

test "oneshot: async void RPCs ignore Remote and fail on Timeout or BadMessage" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try ymir_client.fixture.safe_root.create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("fixture: {t}", .{err});
    const path = try std.fs.path.join(arena, &.{ root, "wire.sock" });
    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    for (std.enums.values(AsyncVoidCase)) |case| {
        const timeout_ms: u32 = if (case == .respond_timeout) 100 else 3000;
        var client: Client = try .init(testing.allocator, io, .{ .timeout_ms = timeout_ms });
        defer client.deinit();
        try client.connect(path);
        const peer = try listener.accept(io);
        defer peer.close(io);

        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err_out.deinit();
        const opts: oneshot.Options = .{
            .prompt = "test",
            .format = .json,
            .max_cost = switch (case) {
                .interrupt_bad_message, .cancel_bad_message => 0.01,
                else => null,
            },
        };
        var run_task = try io.concurrent(
            run_mock_client,
            .{ &client, opts, &out.writer, &err_out.writer },
        );
        defer _ = run_task.cancel(io) catch null;

        try serve_handshake(peer, arena, ALL_MOCK_METHODS);
        const create = try next_call(peer, arena);
        try send_result(peer, create, "{\"session\":\"s_created\"}");
        const sub = try next_call(peer, arena);
        try send_result(peer, sub, "{\"last_seq\":0}");
        const turn = try next_call(peer, arena);

        switch (case) {
            .respond_bad_message, .respond_timeout, .respond_remote_ignored => {
                try send_raw(
                    peer,
                    "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
                        "\"session\":\"s_created\",\"type\":\"request.opened\"," ++
                        "\"data\":{\"request\":\"r1\",\"session\":\"s_created\"," ++
                        "\"kind\":\"tool\"}}}\n",
                );
                try send_result(peer, turn, "{\"item\":\"i\",\"queued\":false,\"seq\":1}");
                const req = blk: for (0..10) |_| {
                    const call = try next_call(peer, arena);
                    if (std.mem.eql(u8, call.method, "request/respond")) break :blk call;
                    try send_result(peer, call, "{}");
                } else return error.UnexpectedRequest;
                switch (case) {
                    .respond_bad_message => {
                        const bad = try std.fmt.allocPrint(
                            arena,
                            "{{\"jsonrpc\":\"2.0\",\"id\":{d}}}\n",
                            .{req.id},
                        );
                        try send_raw(peer, bad);
                    },
                    .respond_timeout => {},
                    .respond_remote_ignored => {
                        try send_error(peer, req, -32000, "already resolved");
                        try send_raw(
                            peer,
                            "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
                                "\"session\":\"s_created\",\"type\":\"turn.completed\"," ++
                                "\"data\":{\"status\":\"completed\"}}}\n",
                        );
                        for (0..20) |_| {
                            const call = try next_call(peer, arena);
                            if (std.mem.eql(u8, call.method, "session/unsubscribe")) {
                                try send_result(peer, call, "{}");
                                break;
                            }
                            try send_result(peer, call, "{}");
                        } else return error.NoUnsubscribe;
                    },
                    else => unreachable,
                }
            },
            .interrupt_bad_message => {
                try send_raw(
                    peer,
                    "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
                        "\"session\":\"s_created\",\"type\":\"turn.completed\"," ++
                        "\"data\":{\"status\":\"completed\"," ++
                        "\"usage\":{\"input\":1,\"output\":1,\"cost\":0.05}}}}\n",
                );
                try send_result(peer, turn, "{\"item\":\"i\",\"queued\":false,\"seq\":1}");
                for (0..10) |_| {
                    const call = try next_call(peer, arena);
                    if (std.mem.eql(u8, call.method, "turn/interrupt")) {
                        const bad = try std.fmt.allocPrint(
                            arena,
                            "{{\"jsonrpc\":\"2.0\",\"id\":{d}}}\n",
                            .{call.id},
                        );
                        try send_raw(peer, bad);
                        break;
                    }
                    try send_result(peer, call, "{}");
                } else return error.UnexpectedRequest;
            },
            .cancel_bad_message => {
                try send_raw(
                    peer,
                    "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
                        "\"session\":\"s_created\",\"type\":\"subagent.updated\"," ++
                        "\"data\":{\"session\":\"yw_1\",\"state\":\"running\"}}}\n" ++
                        "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{" ++
                        "\"session\":\"s_created\",\"type\":\"turn.completed\"," ++
                        "\"data\":{\"status\":\"completed\"," ++
                        "\"usage\":{\"input\":1,\"output\":1,\"cost\":0.05}}}}\n",
                );
                try send_result(peer, turn, "{\"item\":\"i\",\"queued\":false,\"seq\":1}");
                for (0..10) |_| {
                    const call = try next_call(peer, arena);
                    if (std.mem.eql(u8, call.method, "subagents/cancel")) {
                        const bad = try std.fmt.allocPrint(
                            arena,
                            "{{\"jsonrpc\":\"2.0\",\"id\":{d}}}\n",
                            .{call.id},
                        );
                        try send_raw(peer, bad);
                        break;
                    }
                    if (std.mem.eql(u8, call.method, "turn/interrupt")) {
                        try send_result(peer, call, "{\"seq\":1}");
                    } else if (std.mem.eql(u8, call.method, "subagents/list")) {
                        try send_result(
                            peer,
                            call,
                            "{\"subagents\":[{\"session\":\"yw_1\",\"state\":\"running\"}]}",
                        );
                    } else {
                        try send_result(peer, call, "{}");
                    }
                } else return error.UnexpectedRequest;
            },
        }

        const wait_ms: i32 = if (case == .respond_timeout) 600 else 1500;
        var closer = try io.concurrent(serve_close_within, .{ &listener, wait_ms });
        defer closer.cancel(io) catch |err| std.log.debug("close responder: {t}", .{err});
        try closer.await(io);
        const result = run_task.await(io);
        switch (case) {
            .respond_bad_message, .interrupt_bad_message, .cancel_bad_message => {
                try testing.expectError(error.BadMessage, result);
            },
            .respond_timeout => try testing.expectError(error.Timeout, result),
            .respond_remote_ignored => try testing.expectEqual(Exit.done, try result),
        }
    }
}

const ModelResolveCase = enum { not_served, host_error, ambiguous, unknown };

test "oneshot: resolve_model host failures exit 1 while unknown and ambiguous models exit 2" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const root = try ymir_client.fixture.safe_root.create_host_root(arena, io);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("fixture: {t}", .{err});
    const path = try std.fs.path.join(arena, &.{ root, "wire.sock" });
    const address = try std.Io.net.UnixAddress.init(path);
    var listener = try address.listen(io, .{});
    defer listener.deinit(io);

    for (std.enums.values(ModelResolveCase)) |case| {
        var client: Client = try .init(testing.allocator, io, .{ .timeout_ms = 3000 });
        defer client.deinit();
        try client.connect(path);
        const peer = try listener.accept(io);
        defer peer.close(io);

        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err_out.deinit();
        const query: []const u8 = if (case == .unknown) "nonexistent" else "sonnet";
        const opts: oneshot.Options = .{ .prompt = "test", .model = query };
        var run_task = try io.concurrent(
            run_mock_client,
            .{ &client, opts, &out.writer, &err_out.writer },
        );
        defer _ = run_task.cancel(io) catch null;

        const methods = if (case == .not_served)
            "\"session/create\",\"session/subscribe\",\"turn/start\""
        else
            ALL_MOCK_METHODS;
        try serve_handshake(peer, arena, methods);

        switch (case) {
            .not_served => {},
            .host_error => {
                const call = try next_call(peer, arena);
                try testing.expectEqualStrings("model/list", call.method);
                try send_error(peer, call, -32000, "catalog offline");
            },
            .ambiguous => {
                const call = try next_call(peer, arena);
                try testing.expectEqualStrings("model/list", call.method);
                try send_result(
                    peer,
                    call,
                    "{\"models\":[{\"provider\":\"anthropic\",\"id\":\"claude-sonnet-4\"}," ++
                        "{\"provider\":\"anthropic\",\"id\":\"claude-sonnet-4-5\"}]}",
                );
            },
            .unknown => {
                const call = try next_call(peer, arena);
                try testing.expectEqualStrings("model/list", call.method);
                try send_result(
                    peer,
                    call,
                    "{\"models\":[{\"provider\":\"anthropic\",\"id\":\"claude-sonnet-4\"}]}",
                );
            },
        }

        const exit = try run_task.await(io);
        switch (case) {
            .not_served, .host_error => {
                try testing.expectEqual(Exit.failed, exit);
                try testing.expect(std.mem.find(u8, err_out.written(), "model/list") != null);
            },
            .ambiguous => {
                try testing.expectEqual(Exit.usage, exit);
                try testing.expect(std.mem.find(u8, err_out.written(), "ambiguous") != null);
            },
            .unknown => {
                try testing.expectEqual(Exit.usage, exit);
                try testing.expect(std.mem.find(u8, err_out.written(), "unknown model") != null);
            },
        }
    }
}
