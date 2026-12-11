//! The link threads of the client against a fake host: requests to a host that does not read,
//! and lines that come while the frame loop does not poll. No real host runs here.

const std = @import("std");
const builtin = @import("builtin");
const client_module = @import("client.zig");
const Wake = @import("Wake.zig");
const Link = @import("Link.zig");

const testing = std.testing;
const Io = std.Io;
const Client = client_module.Client;
const Error = client_module.Error;

/// The longest wait for the other side of a local socket.
const WAIT_MS = 2000;
const TIMEOUT_MS: u32 = 10_000;
/// The bytes of one large request: more than a local socket buffer holds.
const REQUEST_BYTES = 1024 * 1024;
const REQUESTS = 3;
/// The events of a burst and the text bytes of each: 4 MiB in all.
const EVENTS = 4096;
const EVENT_TEXT_BYTES = 1000;

/// A unix socket in the test directory that a test accepts on.
const FakeHost = struct {
    dir: testing.TmpDir,
    path_buffer: [64]u8,
    path_len: u8,
    server: Io.net.Server,

    fn init(io: Io) !FakeHost {
        var host: FakeHost = undefined;
        host.dir = testing.tmpDir(.{});
        errdefer host.dir.cleanup();
        const name = try std.mem.print(&host.path_buffer, "{s}/{s}/host", .{
            testing.TmpDir.parent_dir_path, &host.dir.sub_path,
        });
        host.path_len = @intCast(name.len);
        const address: Io.net.UnixAddress = try .init(name);
        host.server = try address.listen(io, .{});
        return host;
    }

    fn path(host: *const FakeHost) []const u8 {
        return host.path_buffer[0..host.path_len];
    }

    fn deinit(host: *FakeHost, io: Io) void {
        host.server.deinit(io);
        host.dir.cleanup();
    }
};

fn wait_for(io: Io, event: *Io.Event) !void {
    try event.waitTimeout(io, .{ .duration = .{
        .raw = .fromMilliseconds(WAIT_MS),
        .clock = .awake,
    } });
}

fn send_requests(client: *Client, session: []const u8, sent: *Io.Event) Error!void {
    defer sent.set(client.io);
    for (0..REQUESTS) |_| try client.begin_catalog(session);
}

test "client link: requests to a host that does not read leave the caller at once" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);

    const session = try gpa.alloc(u8, REQUEST_BYTES);
    defer gpa.free(session);
    @memset(session, 's');
    // The host reads nothing until the sends return: a send on the caller's thread waits.
    var sent: Io.Event = .unset;
    var task = try io.concurrent(send_requests, .{ &client, session, &sent });
    defer task.cancel(io) catch |err| std.log.debug("link test: send task: {t}", .{err});
    try wait_for(io, &sent);
    try task.await(io);

    // The host gets each request, whole and in order.
    var read_buffer: [64 * 1024]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    var line: std.Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    for (0..REQUESTS) |index| {
        line.clearRetainingCapacity();
        _ = try reader.interface.streamDelimiter(&line.writer, '\n');
        reader.interface.toss(1);
        const Request = struct { id: i64, method: []const u8 };
        const request = try std.json.parseFromSlice(Request, gpa, line.written(), .{
            .ignore_unknown_fields = true,
        });
        defer request.deinit();
        try testing.expectEqual(@as(i64, @intCast(index + 1)), request.value.id);
        try testing.expectEqualStrings("model/list", request.value.method);
        try testing.expect(line.written().len > REQUEST_BYTES);
    }
}

test "client link: a close sends the requests that wait for the writer" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);
    for (0..REQUESTS) |_| try client.begin_catalog("s_1");
    client.close_link();
    var read_buffer: [4096]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    for (0..REQUESTS) |_| {
        const line = (try reader.interface.takeDelimiter('\n')) orelse
            return error.TestUnexpectedResult;
        try testing.expect(std.mem.find(u8, line, "\"model/list\"") != null);
    }
    try testing.expectEqual(null, try reader.interface.takeDelimiter('\n'));
}

test "client link: an Io with no concurrent task refuses the link and keeps no connection" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var threaded: Io.Threaded = .init(gpa, .{ .concurrent_limit = .nothing });
    defer threaded.deinit();
    var client: Client = try .init(gpa, threaded.io(), .{ .name = "link-test" });
    defer client.deinit();
    try testing.expectError(error.ConcurrencyUnavailable, client.connect(host.path()));
    try testing.expectEqual(null, client.wait_handle());
    // The refused link closed its socket: the host reads its end at once.
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var buffer: [16]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    try testing.expectError(error.EndOfStream, reader.interface.takeByte());
}

test "client link: an async subscribe keeps the session when its reply comes" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);

    const id = try client.begin_subscribe(.{ .session = "s_1", .snapshot = .full });
    try testing.expectEqual(null, client.delivered_seq("s_1"));
    // The reply, the event at the snapshot's seq (sent twice) and the next event, in one pass.
    const event = "{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{{\"session\":\"s_1\"," ++
        "\"seq\":{d},\"type\":\"turn.started\",\"at\":\"t\",\"data\":{{}}}}}}\n";
    var writer = peer.writer(io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"last_seq\":10," ++
        "\"snapshot\":{{\"snapshot_seq\":10,\"session\":{{\"id\":\"s_1\",\"status\":\"idle\"," ++
        "\"last_seq\":10}},\"items\":[]}}}}}}\n" ++ event ++ event, .{ id, 10, 11 });
    const handle = client.wait_handle() orelse return error.NoHandle;
    try testing.expect(try Wake.wait_ready(handle, WAIT_MS));
    const message = try client.next_message(arena);
    try testing.expectEqual(11, message.event.seq.?);
    try testing.expectEqual(11, client.delivered_seq("s_1").?);
    const subscribed = try client.take_async(arena, id, .@"session/subscribe");
    try testing.expectEqual(10, subscribed.snapshot.?.snapshot_seq);
}

test "client link: an unsubscribe does not wait for its reply" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);

    // The host never answers; the request still goes out.
    const timer = Io.Timestamp.now(io, .awake);
    _ = try client.unsubscribe("s_1");
    try testing.expect(timer.untilNow(io, .awake).toMilliseconds() < TIMEOUT_MS);
    var buffer: [256]u8 = undefined;
    var reader = peer.reader(io, &buffer);
    const line = (try reader.interface.takeDelimiter('\n')) orelse return error.NoRequest;
    try testing.expect(std.mem.find(u8, line, "\"method\":\"session/unsubscribe\"") != null);
}

test "client link: a refused async subscribe keeps no session" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);

    const id = try client.begin_subscribe(.{ .session = "s_1", .snapshot = .full });
    var writer = peer.writer(io, &.{});
    try writer.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"error\":{{\"code\":-32001," ++
        "\"message\":\"no such session\"}}}}\n", .{id});
    const handle = client.wait_handle() orelse return error.NoHandle;
    try testing.expect(try Wake.wait_ready(handle, WAIT_MS));
    try client.poll_async_ready();
    try testing.expectError(error.Remote, client.take_async(arena, id, .@"session/subscribe"));
    try testing.expectEqual(null, client.delivered_seq("s_1"));
}

fn write_events(io: Io, peer: Io.net.Stream, written: *Io.Event) !void {
    defer written.set(io);
    const head = "{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":{\"session\":\"s_1\"," ++
        "\"type\":\"item.delta\",\"at\":\"t\",\"data\":{\"text\":\"";
    const tail = "\"}}}\n";
    var line: [head.len + EVENT_TEXT_BYTES + tail.len]u8 = undefined;
    @memcpy(line[0..head.len], head);
    @memset(line[head.len..][0..EVENT_TEXT_BYTES], 'd');
    @memcpy(line[head.len + EVENT_TEXT_BYTES ..], tail);
    var writer = peer.writer(io, &.{});
    for (0..EVENTS) |_| try writer.interface.writeAll(&line);
}

/// Reads `count` lines from `peer` and sets `got` after each one.
fn read_lines(io: Io, peer: Io.net.Stream, count: u32, got: *Io.Event) !void {
    var read_buffer: [256]u8 = undefined;
    var reader = peer.reader(io, &read_buffer);
    for (0..count) |_| {
        _ = (try reader.interface.takeDelimiter('\n')) orelse return error.EndOfStream;
        got.set(io);
    }
}

const WAKE_ROUNDS: u32 = 2000;

test "client link: a poll with no wait takes no wake from the writer" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    const address: Io.net.UnixAddress = try .init(host.path());
    const stream = try address.connect(io);
    const link = Link.open(gpa, io, .{ .socket = stream }) catch |err| {
        stream.close(io);
        return err;
    };
    defer link.close();
    var peer = try host.server.accept(io);
    defer peer.close(io);
    var got: Io.Event = .unset;
    var task = try io.concurrent(read_lines, .{ io, peer, WAKE_ROUNDS, &got });
    defer task.cancel(io) catch |err| std.log.debug("link test: read task: {t}", .{err});
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    // Each round: a request wakes the writer, and the frame polls the link at once. The poll
    // must not take the writer's wake, or the request never leaves.
    for (0..WAKE_ROUNDS) |_| {
        got.reset();
        try link.send("{}\n");
        const now: Io.Timeout = .{ .duration = .{ .raw = .zero, .clock = .awake } };
        try testing.expectEqual(.empty, try link.take(&line, now.toDeadline(io)));
        try wait_for(io, &got);
    }
}

test "client link: lines that come while the frame does not poll leave the socket" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var host: FakeHost = try .init(io);
    defer host.deinit(io);
    var client: Client = try .init(gpa, io, .{ .name = "link-test", .timeout_ms = TIMEOUT_MS });
    defer client.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try client.connect(host.path());
    var peer = try host.server.accept(io);
    defer peer.close(io);

    // The burst is more than a local socket buffer holds; the frame does not poll meanwhile.
    var written: Io.Event = .unset;
    var task = try io.concurrent(write_events, .{ io, peer, &written });
    defer task.cancel(io) catch |err| std.log.debug("link test: write task: {t}", .{err});
    try wait_for(io, &written);
    try task.await(io);

    // The frame loop's handle wakes it, and the frame takes every line.
    const handle = client.wait_handle() orelse return error.NoHandle;
    try testing.expect(try Wake.wait_ready(handle, WAIT_MS));
    for (0..EVENTS) |_| {
        const message = try client.next_message(arena);
        try testing.expectEqual(.@"item.delta", message.event.type);
        _ = arena_state.reset(.retain_capacity);
    }
    try testing.expectEqual(null, try client.poll_message(arena));
    // Nothing waits: the handle does not wake the loop.
    try testing.expect(!try Wake.wait_ready(handle, 0));
}
