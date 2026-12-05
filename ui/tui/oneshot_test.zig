//! The one-shot run against a real host (`ymir_client.fixture`) with the fake provider: the
//! exit code of a pass, a failed turn, the spend cap and a denied approval, the three output
//! formats, and `ymir-tui -p -` as a program. The command line has its own tests, with no host.

const std = @import("std");
const builtin = @import("builtin");
const ymir_client = @import("ymir_client");
const test_options = @import("test_options");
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
                    .@"session/stats", .@"workers/list" => try send_result(peer, call, "{}"),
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

test "one-shot session close: no task for the close skips it and makes no connection" {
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
    // The client's Io starts no concurrent task, so the close task cannot be made.
    var threaded: std.Io.Threaded = .init(testing.allocator, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var client: Client = try .init(testing.allocator, threaded.io(), .{ .timeout_ms = 10_000 });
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
    peer.close(io);
    open = false;
    try testing.expectEqual(Exit.failed, try run.await(io));
    // No close connection waits in the listen queue.
    try testing.expect(!ready(listener.socket.handle, 0));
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

test "oneshot: past --max-cost the run cancels each live worker of its session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    // Each model call starts a worker through codemode and costs US$ 0.6. A worker's model calls
    // get the same stream, so a worker never ends by itself: only a cancel ends it.
    const call =
        \\{\"code\":\"start{task=\\\"wait\\\",name=\\\"w\\\",scout_skip=\\\"a test\\\"}\"}
    ;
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
        .prompt = "start workers",
        .format = .@"stream-json",
        .mode = .full,
        .max_cost = 1.0,
    };
    var ran = try run_in(&fixture, options);
    defer ran.deinit();
    try testing.expectEqual(Exit.capped, ran.exit);

    // The session's workers, as the host sent them: each one ended by its cancel. An ended
    // worker leaves `workers/list`, so its last `worker.updated` event holds its end state.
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
        if (!std.mem.eql(u8, kind.string, "worker.updated")) continue;
        const data = (event.object.get("data") orelse return error.NoData).object;
        const id = (data.get("session") orelse return error.NoWorker).string;
        const state = (data.get("state") orelse return error.NoState).string;
        for (seen.items) |*worker| {
            if (std.mem.eql(u8, worker.id, id)) {
                worker.state = state;
                break;
            }
        } else try seen.append(arena, .{ .id = id, .state = state });
    } else return error.TooManyLines;
    try testing.expect(seen.items.len > 0);
    for (seen.items) |worker| try testing.expectEqualStrings("cancelled", worker.state);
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
        .data = "{\"tools_mode\":\"all\",\"sandbox_bash\":\"ask\"}",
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
    var environ_map: std.process.Environ.Map = .init(gpa);
    defer environ_map.deinit();
    var path_buffer: [PATH_BYTES_MAX]u8 = undefined;
    try environ_map.put("PATH", "/usr/bin:/bin");
    try environ_map.put("HOME", try std.mem.print(&path_buffer, "{s}/h", .{fixture.root()}));
    try environ_map.put("YMIR_STATE_DIR", fixture.state_dir());
    try environ_map.put("TMPDIR", fixture.root());
    try environ_map.put(ymir_client.fixture.HARNESS_ENV, try std.mem.print(&path_buffer, "{d}", .{ymir_client.fixture.self_pid()}));
    var socket_buffer: [PATH_BYTES_MAX]u8 = undefined;
    const socket = try ymir_client.discover.default_socket_path(&socket_buffer, &environ_map);
    const paths: []const []const u8 = &.{ environ_map.get("HOME").?, fixture.state_dir(), socket, fixture.root() };
    try ymir_client.fixture.safe_root.require(gpa, io, .{ .root = fixture.root(), .project = fixture.project(), .paths = paths });
    var child = try std.process.spawn(io, .{
        .argv = &.{ tui_buffer[0..tui_len], "-p", "-" },
        .environ_map = &environ_map,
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
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", try std.fs.path.join(arena, &.{ fixture.root(), "h" }));
    try env.put("YMIR_STATE_DIR", fixture.state_dir());
    try env.put("TMPDIR", fixture.root());
    try env.put("PATH", "/usr/bin:/bin");
    const result = try std.process.run(arena, io, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .cwd = .{ .path = project },
        .environ_map = &env,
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
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", try std.fs.path.join(arena, &.{ fixture.root(), "h" }));
    try env.put("YMIR_STATE_DIR", fixture.state_dir());
    try env.put("TMPDIR", fixture.root());
    try env.put("PATH", "/usr/bin:/bin");
    const args: []const []const u8 = &.{ fixture.server_path(), "-p", "hello", "." };
    const result = try std.process.run(arena, io, .{
        .argv = if (case == .explicit) args else args[0..3],
        .cwd = .{ .path = sub },
        .environ_map = &env,
        .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    });
    if (!result.term.success()) std.log.err("print: {s}", .{result.stderr});
    try testing.expect(result.term.success());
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

test "one-shot invocation trust: cold and warm print load instructions only with the flag" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var fixture: Fixture = .{ .capture_body = true };
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "ok" });
    const cwd = std.Io.Dir.cwd();
    const project = try cwd.realPathFileAlloc(io, fixture.project(), arena);
    const marker = "project instructions 318721";
    try cwd.writeFile(
        io,
        .{ .sub_path = try arena.print("{s}/AGENTS.md", .{project}), .data = marker },
    );
    const body_path = try arena.print("{s}/" ++ Fixture.BODY_FILE, .{fixture.root()});
    const cold_state = try arena.print("{s}/cold", .{fixture.root()});
    const home = try arena.print("{s}/h", .{fixture.root()});
    try ymir_client.fixture.safe_root.require(arena, io, .{
        .root = fixture.root(),
        .project = project,
        .paths = &.{ home, cold_state, body_path },
    });
    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("TMPDIR", fixture.root());
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("YMIR_CALL_BODY", body_path);
    try env.put("YMIR_PROVIDER_FAKE_MODELS", "m");
    try env.put("YMIR_MODEL", "fake/m");
    try env.put("YMIR_STATE_DIR", cold_state);
    // The detached cold host's lifeline is the private provider. End both on every return.
    var provider = try std.process.spawn(io, .{
        .argv = &.{ fixture.server_path(), "fake-provider", "--text", "ok" },
        .environ_map = &env,
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer provider.kill(io);
    var line: [ymir_client.discover.LINE_BYTES_MAX]u8 = undefined;
    const url = try ymir_client.discover.wait_line(
        io,
        provider.stdout.?,
        "listening on ",
        &line,
        ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    );
    try env.put("YMIR_PROVIDER_FAKE_URL", url);
    try env.put(ymir_client.fixture.HARNESS_ENV, try arena.print("{d}", .{provider.id.?}));
    for ([_][]const u8{ cold_state, fixture.state_dir() }) |state| {
        try env.put("YMIR_STATE_DIR", state);
        for ([_]bool{ true, false }) |trusted| {
            const cmd = try std.process.run(arena, io, .{
                .argv = if (trusted) &.{
                    fixture.server_path(),
                    "--trust",
                    project,
                    "-p",
                    "hello",
                } else &.{ fixture.server_path(), "-p", "hello" },
                .environ_map = &env,
                .cwd = .{ .path = project },
                .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
            });
            if (!cmd.term.success()) std.log.err("print: {s}", .{cmd.stderr});
            try testing.expect(cmd.term.success());
            const body = try cwd.readFileAlloc(io, body_path, arena, .limited(4 * 1024 * 1024));
            try testing.expectEqual(trusted, std.mem.find(u8, body, marker) != null);
            try cwd.deleteFile(io, body_path);
            try testing.expectError(
                error.FileNotFound,
                cwd.access(io, try arena.print("{s}/trust.db", .{state}), .{}),
            );
        }
    }
}

test "one-shot invocation trust: only the matching new session is trusted; the key never leaks" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const io = testing.io;
    var fixture: Fixture = .{};
    defer fixture.stop(io);
    try fixture.start(arena, io, &.{ "--text", "ok" });
    var client: Client = try .init(testing.allocator, io, .{ .name = "scope-test" });
    defer client.deinit();
    try client.connect(fixture.host.?.socket_path());
    _ = try client.handshake(arena);
    const project = try std.Io.Dir.cwd().realPathFileAlloc(io, fixture.project(), arena);
    const key = "x-ymir/invocation-trust-root";
    try testing.expectError(error.Remote, client.call(arena, .@"session/create", .{
        .root = project,
        .settings = .{ .@"x-ymir/invocation-trust-root" = fixture.root() },
    }));
    try testing.expectEqual(@as(i64, -32602), client.last_error.code);
    for ([_]bool{ true, false }) |trusted| {
        const created = try client.call(arena, .@"session/create", .{
            .root = project,
            .settings = if (trusted) .{ .@"x-ymir/invocation-trust-root" = project } else null,
        });
        const session = created.session.id;
        const read = try client.call(arena, .@"session/read", .{ .session = session });
        for (read.settings) |setting| try testing.expect(!std.mem.eql(u8, setting.key, key));
        const state = for (read.settings) |setting| {
            if (std.mem.eql(u8, setting.key, "x-ymir/state")) break setting.value;
        } else return error.MissingState;
        const trust = state.object.get("workspaceTrust") orelse return error.MissingTrust;
        try testing.expectEqual(
            trusted,
            (trust.object.get("trusted") orelse return error.MissingTrust).bool,
        );
        try testing.expectEqualStrings(
            project,
            (trust.object.get("root") orelse return error.MissingTrust).string,
        );
        try testing.expectError(error.Remote, client.call(arena, .@"settings/write", .{
            .session = session,
            .scope = .session,
            .key = key,
            .value = .{ .string = project },
        }));
        _ = try client.call(arena, .@"session/close", .{ .session = session, .force = false });
    }
    const store = try std.fs.path.join(arena, &.{ fixture.state_dir(), "trust.db" });
    try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, store, .{}));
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

    const options = try oneshot.parse(&.{ "-p", "-", "--output-format", "stream-json", "--mode", "read-only", "--model", "fake/m", "--max-cost", "0.5", "work" });
    try testing.expectEqualStrings("-", options.prompt);
    try testing.expectEqual(oneshot.OutputFormat.@"stream-json", options.format);
    try testing.expectEqual(@as(?oneshot.Mode, .@"read-only"), options.mode);
    try testing.expectEqualStrings("fake/m", options.model.?);
    try testing.expectEqual(@as(?f64, 0.5), options.max_cost);
    try testing.expectEqualStrings("work", options.dir.?);

    const defaults = try oneshot.parse(&.{ "-p", "hi" });
    try testing.expectEqual(oneshot.OutputFormat.text, defaults.format);
    try testing.expectEqual(null, defaults.mode);
    try testing.expectEqual(null, defaults.model);
    try testing.expectEqual(null, defaults.max_cost);
    try testing.expectEqual(null, defaults.dir);
    try testing.expect((try oneshot.parse(&.{"--help"})).help);
    try testing.expect((try oneshot.parse(&.{ "--bad", "-p", "hi", "--help" })).help);
    try testing.expect(!(try oneshot.parse(&.{ "-p", "--help" })).help);
    // After `--` a word that starts with a dash is the dir.
    const escaped = try oneshot.parse(&.{ "-p", "hi", "--", "-dir" });
    try testing.expectEqualStrings("-dir", escaped.dir.?);

    try testing.expectError(error.MissingValue, oneshot.parse(&.{"-p"}));
    try testing.expectError(error.TwoPrompts, oneshot.parse(&.{ "-p", "a", "--print", "b" }));
    try testing.expectError(error.BadFormat, oneshot.parse(&.{ "-p", "a", "--output-format", "yaml" }));
    try testing.expectError(error.BadMode, oneshot.parse(&.{ "-p", "a", "--mode", "yolo" }));
    try testing.expectError(error.BadModel, oneshot.parse(&.{ "-p", "a", "--model", "m" }));
    try testing.expectError(error.BadModel, oneshot.parse(&.{ "-p", "a", "--model", "/m" }));
    try testing.expectError(error.BadModel, oneshot.parse(&.{ "-p", "a", "--model", "fake/" }));
    try testing.expectError(error.BadCost, oneshot.parse(&.{ "-p", "a", "--max-cost", "0" }));
    try testing.expectError(error.BadCost, oneshot.parse(&.{ "-p", "a", "--max-cost", "x" }));
    try testing.expectError(error.BadCost, oneshot.parse(&.{ "-p", "a", "--max-cost", "2000000" }));
    try testing.expectError(error.UnknownFlag, oneshot.parse(&.{ "-p", "a", "--fast" }));
    try testing.expectError(error.TwoDirs, oneshot.parse(&.{ "-p", "a", "x", "y" }));
    try testing.expectError(error.NoPrompt, oneshot.parse(&.{"x"}));
    try testing.expectError(error.EmptyPrompt, oneshot.parse(&.{ "-p", " \t" }));
    try testing.expect(std.mem.eql(u8, "-", (try oneshot.parse(&.{ "-p", "-" })).prompt));
    // The full check finds an error that a help flag hides.
    try testing.expect((try oneshot.parse(&.{ "-p", "hi", "-h", "--bogus" })).help);
    try testing.expectError(
        error.UnknownFlag,
        oneshot.parse_all(&.{ "-p", "hi", "-h", "--bogus" }),
    );
}

const HOST_PROBE_POLLS_MAX: u32 = 200;
const HOST_PROBE_STEP_MS: u32 = 25;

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
    if (!pid_alive(pid)) return true;
    if (comptime builtin.os.tag.isDarwin()) {
        const kq = std.c.kqueue();
        if (kq >= 0) {
            defer _ = std.c.close(kq);
            const change: std.c.Kevent = .{
                .ident = @intCast(pid),
                .filter = std.c.EVFILT.PROC,
                .flags = std.c.EV.ADD | std.c.EV.ONESHOT,
                .fflags = std.c.NOTE.EXIT,
                .data = 0,
                .udata = 0,
            };
            var out: [1]std.c.Kevent = undefined;
            const total_ms: u64 = HOST_PROBE_POLLS_MAX * HOST_PROBE_STEP_MS;
            const ts: std.c.timespec = .{
                .sec = @intCast(total_ms / 1000),
                .nsec = @intCast((total_ms % 1000) * 1_000_000),
            };
            const rc = std.c.kevent(kq, (&change)[0..1], 1, &out, 1, &ts);
            if (rc > 0 and (out[0].fflags & std.c.NOTE.EXIT) != 0) return true;
            if (rc < 0 and std.posix.errno(rc) == .SRCH) return true;
            return !pid_alive(pid);
        }
    }
    for (0..HOST_PROBE_POLLS_MAX) |_| {
        if (!pid_alive(pid)) return true;
        io.sleep(.fromMilliseconds(HOST_PROBE_STEP_MS), .awake) catch return !pid_alive(pid);
    }
    return !pid_alive(pid);
}

fn accept_bounded(
    server: *std.Io.net.Server,
    io: std.Io,
    timeout_ms: c_int,
) !std.Io.net.Stream {
    var pfd = [1]std.c.pollfd{.{
        .fd = server.socket.handle,
        .events = std.c.POLL.IN,
        .revents = 0,
    }};
    if (std.c.poll(&pfd, 1, timeout_ms) <= 0) return error.SlowProviderTimeout;
    return try server.accept(io);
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

    var env: std.process.Environ.Map = .init(arena);
    defer env.deinit();
    try env.put("HOME", home);
    try env.put("TMPDIR", fixture.root());
    try env.put("PATH", "/usr/bin:/bin");
    try env.put("YMIR_PROVIDER_FAKE_MODELS", "m");
    try env.put("YMIR_MODEL", "fake/m");

    var fast_provider = try std.process.spawn(io, .{
        .argv = &.{ fixture.server_path(), "fake-provider", "--text", "ok" },
        .environ_map = &env,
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
    try env.put("YMIR_PROVIDER_FAKE_URL", fast_url);

    // 1) Normal cold exit (no HARNESS_ENV): host started by -p must not stay alive.
    const cold_ok = try arena.print("{s}/c_ok", .{fixture.root()});
    const cold_ok_sock = try arena.print("{s}/run/host/server.sock", .{cold_ok});
    try env.put("YMIR_STATE_DIR", cold_ok);
    const ok_result = try std.process.run(arena, io, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .environ_map = &env,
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
    try env.put("YMIR_STATE_DIR", fixture.state_dir());
    const warm_result = try std.process.run(arena, io, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .environ_map = &env,
        .cwd = .{ .path = project },
        .timeout = ymir_client.discover.timeout_of(io, TIMEOUT_MS),
    });
    try testing.expectEqual(std.process.Child.Term{ .exited = 0 }, warm_result.term);
    try testing.expectEqual(warm_pid, probe_host_pid(gpa, io, fixture.host.?.socket_path()).?);

    // 3) Loopback listener holds provider requests open without sleeping or polling.
    const slow_addr = std.Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
    var slow_server = try slow_addr.listen(io, .{});
    defer slow_server.deinit(io);
    const slow_url = try arena.print(
        "http://127.0.0.1:{d}",
        .{slow_server.socket.address.getPort()},
    );
    try env.put("YMIR_PROVIDER_FAKE_URL", slow_url);

    for ([_]std.posix.SIG{ .INT, .TERM, .KILL }, 0..) |sig, index| {
        const cold_sig = try arena.print("{s}/c_s{d}", .{ fixture.root(), index });
        const cold_sock = try arena.print("{s}/run/host/server.sock", .{cold_sig});
        try env.put("YMIR_STATE_DIR", cold_sig);
        var child = try std.process.spawn(io, .{
            .argv = &.{ fixture.server_path(), "-p", "hello" },
            .environ_map = &env,
            .cwd = .{ .path = project },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        // Accepting the provider request proves the cold host and runner are live.
        const req_conn = try accept_bounded(&slow_server, io, @intCast(TIMEOUT_MS));
        defer req_conn.close(io);
        const host_pid = probe_host_pid(gpa, io, cold_sock) orelse
            return error.ColdHostNeverStarted;
        defer cleanup_leaked_host(io, host_pid);
        try std.posix.kill(child.id.?, sig);
        _ = try child.wait(io);
        try testing.expect(wait_pid_gone(io, host_pid));
        try testing.expectError(error.FileNotFound, cwd.access(io, cold_sock, .{}));
    }

    // 4) Warm host stays alive when an in-flight -p run that reused it receives SIGINT.
    const warm_sig = try arena.print("{s}/w_sig", .{fixture.root()});
    try env.put("YMIR_STATE_DIR", warm_sig);
    var warm_host = try ymir_client.discover.start_host(io, .{
        .server_path = fixture.server_path(),
        .args = &.{ "--state", warm_sig, "--project", project },
        .environ_map = &env,
        .cwd = project,
        .timeout_ms = TIMEOUT_MS,
    });
    defer _ = warm_host.stop(io) catch |err|
        std.log.warn("oneshot test: stop warm host: {t}", .{err});
    const warm_sig_pid = probe_host_pid(gpa, io, warm_host.socket_path()) orelse
        return error.NoWarmHost;
    var warm_child = try std.process.spawn(io, .{
        .argv = &.{ fixture.server_path(), "-p", "hello" },
        .environ_map = &env,
        .cwd = .{ .path = project },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    defer warm_child.kill(io);
    const warm_conn = try accept_bounded(&slow_server, io, @intCast(TIMEOUT_MS));
    defer warm_conn.close(io);
    try std.posix.kill(warm_child.id.?, .INT);
    _ = try warm_child.wait(io);
    try testing.expectEqual(warm_sig_pid, probe_host_pid(gpa, io, warm_host.socket_path()).?);
}
