//! The WebSocket client of service tools against a local server in the test process: the
//! upgrade request and the frames on the wire, ping and pong, fragments, both close orders,
//! the limits, the timeout, the cancel and each failure.
const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const service = @import("service.zig");
const websocket = @import("websocket.zig");

const testing = std.testing;
const Failure = service.Transport.WebSocketError;

/// The client frames the server keeps, and the payload bytes it keeps of each.
const FRAMES_KEPT = 8;
const PAYLOAD_KEPT = 512;
const HEAD_KEPT = 1024;
/// The most client frames the server reads before it ends: more than the pongs of the
/// frame limit cases, so the client never writes to a closed socket there.
const FRAMES_READ_MAX = 512;
const HEAD_LINES_MAX = 64;
const ACCEPT_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

/// A WebSocket server for one connection: it answers the upgrade as set, sends `script`, then
/// keeps the frames the client sends until the client ends the connection.
pub const Server = struct {
    listener: Io.net.Server,
    status_line: []const u8 = "HTTP/1.1 101 Switching Protocols",
    accept: Accept = .key,
    /// More response header lines, each with its CRLF.
    extra: []const u8 = "",
    /// The bytes after the response head.
    script: []const u8 = "",
    /// End the connection after the script.
    hangup: bool = false,
    /// Answer the client's close with an empty close.
    reply_close: bool = false,
    /// Set after the script went out.
    stop: ?*std.atomic.Value(bool) = null,
    head: [HEAD_KEPT]u8 = undefined,
    head_len: u32 = 0,
    frames: [FRAMES_KEPT]Frame = undefined,
    frame_count: u32 = 0,

    pub const Accept = enum { key, wrong, none };

    /// A client frame, unmasked.
    pub const Frame = struct {
        first: u8,
        masked: bool,
        len: u32,
        payload: [PAYLOAD_KEPT]u8 = undefined,

        pub fn kept(frame: *const Frame) []const u8 {
            return frame.payload[0..@min(frame.len, PAYLOAD_KEPT)];
        }
    };

    pub fn init(io: Io) !Server {
        var address = try Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        return .{ .listener = try address.listen(io, .{ .reuse_address = true }) };
    }

    pub fn deinit(server: *Server, io: Io) void {
        server.listener.deinit(io);
        server.* = undefined;
    }

    pub fn origin(server: *const Server, arena: Allocator) ![]const u8 {
        return arena.print("http://127.0.0.1:{d}", .{server.listener.socket.address.getPort()});
    }

    pub fn serve(server: *Server, io: Io) void {
        const stream = server.listener.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        server.answer(&reader.interface, &writer.interface) catch return;
        if (server.stop) |stop| stop.store(true, .release);
        if (server.hangup) return;
        for (0..FRAMES_READ_MAX) |_| {
            const frame = read_frame(&reader.interface) catch return;
            if (server.frame_count < FRAMES_KEPT) {
                server.frames[server.frame_count] = frame;
                server.frame_count += 1;
            }
            if (frame.first == 0x88 and server.reply_close) {
                writer.interface.writeAll(&.{ 0x88, 0x00 }) catch return;
                writer.interface.flush() catch return;
            }
        }
    }

    fn answer(server: *Server, reader: *Io.Reader, writer: *Io.Writer) !void {
        var key_buffer: [64]u8 = undefined;
        var key_len: usize = 0;
        for (0..HEAD_LINES_MAX) |_| {
            const line = try reader.takeDelimiterInclusive('\n');
            const room = server.head.len - server.head_len;
            const part = line[0..@min(line.len, room)];
            @memcpy(server.head[server.head_len..][0..part.len], part);
            server.head_len += @intCast(part.len);
            if (std.mem.eql(u8, line, "\r\n")) break;
            if (std.mem.cutPrefix(u8, line, "Sec-WebSocket-Key: ")) |rest| {
                const key = std.mem.trimEnd(u8, rest, "\r\n");
                key_len = @min(key.len, key_buffer.len);
                @memcpy(key_buffer[0..key_len], key[0..key_len]);
            }
        } else return error.HeadTooLong;
        try writer.print("{s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n", .{
            server.status_line,
        });
        switch (server.accept) {
            .key => {
                var hash: [20]u8 = undefined;
                var sha1: std.crypto.hash.Sha1 = .init(.{});
                sha1.update(key_buffer[0..key_len]);
                sha1.update(ACCEPT_GUID);
                sha1.final(&hash);
                var accept: [28]u8 = undefined;
                _ = std.base64.standard.Encoder.encode(&accept, &hash);
                try writer.print("Sec-WebSocket-Accept: {s}\r\n", .{&accept});
            },
            .wrong => try writer.writeAll(
                "Sec-WebSocket-Accept: AAAAAAAAAAAAAAAAAAAAAAAAAAA=\r\n",
            ),
            .none => {},
        }
        try writer.writeAll(server.extra);
        try writer.writeAll("\r\n");
        try writer.writeAll(server.script);
        try writer.flush();
    }

    fn read_frame(reader: *Io.Reader) !Frame {
        const bytes = (try reader.takeArray(2)).*;
        const length: u64 = switch (bytes[1] & 0x7f) {
            126 => try reader.takeInt(u16, .big),
            127 => try reader.takeInt(u64, .big),
            else => |short| short,
        };
        if (length > websocket.RESPONSE_BYTES_MAX) return error.FrameTooLong;
        const masked = bytes[1] & 0x80 != 0;
        const mask: [4]u8 = if (masked) (try reader.takeArray(4)).* else @splat(0);
        var frame: Frame = .{ .first = bytes[0], .masked = masked, .len = @intCast(length) };
        const kept = frame.payload[0..@min(frame.len, PAYLOAD_KEPT)];
        try reader.readSliceAll(kept);
        for (kept, 0..) |*byte, index| byte.* ^= mask[index % 4];
        try reader.discardAll(frame.len - kept.len);
        return frame;
    }

    /// Checks client frame `index`: its first byte, its mask bit and its payload.
    pub fn expect_frame(
        server: *const Server,
        index: u32,
        first: u8,
        payload: []const u8,
    ) !void {
        try testing.expect(index < server.frame_count);
        const frame = &server.frames[index];
        try testing.expectEqual(first, frame.first);
        try testing.expect(frame.masked);
        try testing.expectEqualSlices(u8, payload, frame.kept());
    }
};

const Options = struct {
    messages: []const []const u8 = &.{},
    receive: u32 = 1,
    timeout_ms: u32 = 2000,
    stop: ?*const std.atomic.Value(bool) = null,
};

const Outcome = union(enum) {
    messages: []const []const u8,
    failed: Failure,
};

/// Runs one exchange of the production transport against `server`.
fn run(arena: Allocator, server: *Server, options: Options) !Outcome {
    const io = testing.io;
    var serving = try io.concurrent(Server.serve, .{ server, io });
    defer serving.cancel(io);
    var http: service.HttpTransport = .init(testing.allocator, io);
    defer http.deinit();
    const result = http.transport().exchange(arena, .{
        .origin = try server.origin(arena),
        .path = "/socket",
        .authorization = "Bearer tok",
        .messages = options.messages,
        .receive = options.receive,
        .timeout_ms = options.timeout_ms,
        .stop = options.stop,
    });
    serving.await(io);
    return if (result) |messages| .{ .messages = messages } else |err| .{ .failed = err };
}

fn expect_messages(expected: []const []const u8, outcome: Outcome) !void {
    switch (outcome) {
        .messages => |messages| {
            try testing.expectEqual(expected.len, messages.len);
            for (expected, messages) |want, got| try testing.expectEqualStrings(want, got);
        },
        .failed => |err| {
            std.debug.print("expected messages, got {t}\n", .{err});
            return error.TestUnexpectedResult;
        },
    }
}

const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    server: Server,

    fn init(fixture: *Fixture) !void {
        fixture.* = .{ .arena_state = .init(testing.allocator), .server = try .init(testing.io) };
    }

    fn deinit(fixture: *Fixture) void {
        fixture.server.deinit(testing.io);
        fixture.arena_state.deinit();
    }

    fn arena(fixture: *Fixture) Allocator {
        return fixture.arena_state.allocator();
    }
};

const CLOSE_NORMAL: []const u8 = &.{ 0x03, 0xe8 };

test "websocket: the upgrade request, a text message each way and the close handshake" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    server.script = &.{ 0x81, 5, 'w', 'o', 'r', 'l', 'd' };
    server.reply_close = true;
    const medium = try arena.alloc(u8, 300);
    @memset(medium, 'm');
    const long = try arena.alloc(u8, 70_000);
    @memset(long, 'l');
    try expect_messages(&.{"world"}, try run(arena, server, .{
        .messages = &.{ "hello", medium, long },
    }));
    const head = server.head[0..server.head_len];
    const key_at = (std.mem.find(u8, head, "Sec-WebSocket-Key: ") orelse
        return error.TestUnexpectedResult) + "Sec-WebSocket-Key: ".len;
    const key = head[key_at..][0..24];
    var key_bytes: [16]u8 = undefined;
    try std.base64.standard.Decoder.decode(&key_bytes, key);
    const expected = try arena.print("GET /socket HTTP/1.1\r\nHost: {s}\r\nAccept: */*\r\n" ++
        "Upgrade: websocket\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n" ++
        "Authorization: Bearer tok\r\nConnection: Upgrade\r\n\r\n", .{
        (try server.origin(arena))["http://".len..],
        key,
    });
    try testing.expectEqualStrings(expected, head);
    try testing.expectEqual(4, server.frame_count);
    try server.expect_frame(0, 0x81, "hello");
    try server.expect_frame(1, 0x81, medium);
    try testing.expectEqual(70_000, server.frames[2].len);
    try server.expect_frame(2, 0x81, long[0..PAYLOAD_KEPT]);
    try server.expect_frame(3, 0x88, CLOSE_NORMAL);
}

test "websocket: a ping gets a pong with its payload, also after the close was sent" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    var ping: [125]u8 = undefined;
    for (&ping, 0..) |*byte, index| byte.* = @intCast(index);
    server.script = try std.mem.concat(arena, u8, &.{
        &.{ 0x89, 125 }, &ping, &.{ 0x81, 1, 'a', 0x89, 1, 'p', 0x8A, 1, 'q', 0x88, 0 },
    });
    try expect_messages(&.{"a"}, try run(arena, server, .{}));
    try testing.expectEqual(3, server.frame_count);
    try server.expect_frame(0, 0x8A, &ping);
    try server.expect_frame(1, 0x88, CLOSE_NORMAL);
    try server.expect_frame(2, 0x8A, "p");
}

test "websocket: a close of the peer first is echoed and ends with the messages so far" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    server.script = &.{ 0x81, 1, 'a', 0x88, 4, 0x0f, 0xa0, 'h', 'i' };
    try expect_messages(&.{"a"}, try run(arena, server, .{ .receive = 3 }));
    try testing.expectEqual(1, server.frame_count);
    try server.expect_frame(0, 0x88, &.{ 0x0f, 0xa0, 'h', 'i' });
}

test "websocket: fragments with a ping between them are one message" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    // The fragments split one UTF-8 character: the check is on the whole message.
    server.script = &.{ 0x01, 3, 'a', 'b', 0xc3, 0x89, 1, 'p', 0x80, 1, 0xa9 };
    server.reply_close = true;
    try expect_messages(&.{"ab\u{e9}"}, try run(arena, server, .{}));
    try server.expect_frame(0, 0x8A, "p");
    try server.expect_frame(1, 0x88, CLOSE_NORMAL);
}

test "websocket: text after the close was sent is dropped; empty and long-form texts count" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    server.script = &.{
        0x81, 0,   0x81, 127, 0,   0,    0, 0, 0, 0, 0, 1, 'z',
        0x81, 126, 0,    1,   'y', 0x88, 0,
    };
    try expect_messages(&.{ "", "z" }, try run(arena, server, .{ .receive = 2 }));
    try testing.expectEqual(1, server.frame_count);
    try server.expect_frame(0, 0x88, CLOSE_NORMAL);
}

test "websocket: receive 0 sends the messages, then the close" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    server.reply_close = true;
    try expect_messages(&.{}, try run(arena, server, .{ .messages = &.{"hi"}, .receive = 0 }));
    try testing.expectEqual(2, server.frame_count);
    try server.expect_frame(0, 0x81, "hi");
    try server.expect_frame(1, 0x88, CLOSE_NORMAL);
}

test "websocket: a text of exactly 256 KiB is a message" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const server = &fixture.server;
    const text = try arena.alloc(u8, websocket.FRAME_BYTES_MAX);
    @memset(text, 't');
    server.script = try std.mem.concat(arena, u8, &.{
        &.{ 0x81, 127, 0, 0, 0, 0, 0, 0x04, 0, 0 }, text, &.{ 0x88, 0 },
    });
    try expect_messages(&.{text}, try run(arena, server, .{}));
}

test "websocket: a connect that the origin refuses is a transport failure" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var server: Server = try .init(testing.io);
    const origin = try server.origin(arena);
    server.deinit(testing.io);
    var http: service.HttpTransport = .init(testing.allocator, testing.io);
    defer http.deinit();
    try testing.expectError(error.Transport, http.transport().exchange(arena, .{
        .origin = origin,
        .path = "/socket",
        .authorization = "",
        .messages = &.{},
        .receive = 1,
        .timeout_ms = 2000,
        .stop = null,
    }));
}

test "websocket: a stop during the exchange cancels it" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    var stop: std.atomic.Value(bool) = .init(false);
    fixture.server.stop = &stop;
    const outcome = try run(fixture.arena(), &fixture.server, .{ .stop = &stop });
    try testing.expectEqual(Outcome{ .failed = error.Cancelled }, outcome);
}

test "websocket: no close of the peer before the deadline is a timeout" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var fixture: Fixture = undefined;
    try fixture.init();
    defer fixture.deinit();
    fixture.server.script = &.{ 0x81, 1, 'a' };
    const start: Io.Timestamp = .now(testing.io, .awake);
    const outcome = try run(fixture.arena(), &fixture.server, .{ .timeout_ms = 300 });
    const elapsed_ms = start.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expectEqual(Outcome{ .failed = error.Timeout }, outcome);
    try testing.expect(elapsed_ms >= 300 and elapsed_ms < 2000);
    try fixture.server.expect_frame(0, 0x88, CLOSE_NORMAL);
}

const Case = struct {
    name: []const u8,
    status_line: []const u8 = "HTTP/1.1 101 Switching Protocols",
    accept: Server.Accept = .key,
    extra: []const u8 = "",
    script: []const u8 = "",
    hangup: bool = false,
    receive: u32 = 1,
    failed: Failure,
};

fn repeat(arena: Allocator, part: []const u8, count: usize) ![]const u8 {
    const out = try arena.alloc(u8, part.len * count);
    for (0..count) |index| @memcpy(out[index * part.len ..][0..part.len], part);
    return out;
}

/// A text frame head of `length` bytes in the 64-bit form, then `length` bytes of `t`.
fn long_frame(arena: Allocator, first: u8, length: u32) ![]const u8 {
    const out = try arena.alloc(u8, 10 + length);
    out[0] = first;
    out[1] = 127;
    std.mem.writeInt(u64, out[2..10], length, .big);
    @memset(out[10..], 't');
    return out;
}

/// A case whose upgrade succeeds and whose server sends `script`.
fn scripted(name: []const u8, script: []const u8, failed: Failure) Case {
    return .{ .name = name, .script = script, .failed = failed };
}

fn failure_cases(arena: Allocator) ![]const Case {
    const quarter = websocket.FRAME_BYTES_MAX;
    const half = quarter / 2;
    const text_close: []const u8 = &.{ 0x81, 1, 'a', 0x88, 0 };
    const big_ping = try std.mem.concat(arena, u8, &.{
        &.{ 0x89, 126, 0, 126 },
        try repeat(arena, "p", 126),
    });
    const pings_text_close = try std.mem.concat(arena, u8, &.{
        try repeat(arena, &.{ 0x89, 0 }, 255),
        text_close,
    });
    const two_fragments = try std.mem.concat(arena, u8, &.{
        try long_frame(arena, 0x01, half),
        try long_frame(arena, 0x80, half + 1),
    });
    const big_head = try std.mem.concat(arena, u8, &.{
        "X-Big: ",
        try repeat(arena, "x", websocket.HEAD_BYTES_MAX),
        "\r\n",
    });
    return arena.dupe(Case, &.{
        .{
            .name = "a 404",
            .status_line = "HTTP/1.1 404 Not Found",
            .accept = .none,
            .extra = "Content-Length: 0\r\n",
            .failed = error.Transport,
        },
        .{ .name = "a 200", .status_line = "HTTP/1.1 200 OK", .failed = error.Transport },
        .{
            .name = "a wrong accept",
            .accept = .wrong,
            .script = text_close,
            .failed = error.Upgrade,
        },
        .{ .name = "no accept", .accept = .none, .script = text_close, .failed = error.Upgrade },
        .{ .name = "a head over 64 KiB", .extra = big_head, .failed = error.Limit },
        scripted("a binary frame", &.{ 0x82, 1, 'b' }, error.ExpectedText),
        scripted("a binary start", &.{ 0x02, 1, 'b', 0x80, 1, 'c' }, error.ExpectedText),
        scripted("a text that is not UTF-8", &.{ 0x81, 1, 0xff, 0x88, 0 }, error.InvalidText),
        scripted("a 1-byte close", &.{ 0x88, 1, 3 }, error.InvalidClose),
        scripted("close 1005", &.{ 0x88, 2, 0x03, 0xed }, error.InvalidClose),
        scripted("close 999", &.{ 0x88, 2, 0x03, 0xe7 }, error.InvalidClose),
        scripted("close 2999", &.{ 0x88, 2, 0x0b, 0xb7 }, error.InvalidClose),
        scripted("close 5000", &.{ 0x88, 2, 0x13, 0x88 }, error.InvalidClose),
        scripted(
            "a close reason that is not UTF-8",
            &.{ 0x88, 3, 0x03, 0xe8, 0xff },
            error.InvalidClose,
        ),
        scripted("a ping over 125 bytes", big_ping, error.Receive),
        scripted("a fragmented ping", &.{ 0x09, 1, 'p' }, error.Receive),
        scripted("RSV1", &.{ 0xC1, 1, 'a' }, error.Receive),
        scripted("RSV2", &.{ 0xA1, 1, 'a' }, error.Receive),
        scripted("a masked server frame", &.{ 0x81, 0x81, 0, 0, 0, 0, 'a' }, error.Receive),
        scripted("opcode 3", &.{ 0x83, 0 }, error.Receive),
        scripted("control opcode 0xB", &.{ 0x8B, 0 }, error.Receive),
        scripted("a continuation with no start", &.{ 0x80, 1, 'a' }, error.Receive),
        scripted(
            "a text inside a fragmented text",
            &.{ 0x01, 1, 'a', 0x81, 1, 'b', 0x88, 0 },
            error.Receive,
        ),
        scripted(
            "a length with its top bit set",
            &.{ 0x81, 127, 0x80, 0, 0, 0, 0, 0, 0, 1 },
            error.Receive,
        ),
        .{ .name = "a TCP close", .hangup = true, .failed = error.Receive },
        .{
            .name = "a TCP close inside a frame",
            .script = &.{ 0x81, 5, 'a' },
            .hangup = true,
            .failed = error.Receive,
        },
        scripted(
            "a frame over 256 KiB",
            &.{ 0x81, 127, 0, 0, 0, 0, 0, 0x04, 0, 1 },
            error.FrameLimit,
        ),
        scripted("257 pings", try repeat(arena, &.{ 0x89, 0 }, 257), error.FrameLimit),
        scripted("255 pings, a text and a close", pings_text_close, error.FrameLimit),
        scripted("a message over 256 KiB in two fragments", two_fragments, error.MessageLimit),
        .{
            .name = "five texts of 256 KiB",
            .receive = 32,
            .script = try repeat(arena, try long_frame(arena, 0x81, quarter), 5),
            .failed = error.Limit,
        },
    });
}

test "websocket: each failure of the exchange" {
    // skip: requires POSIX (not supported on Windows).
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var mismatches: u32 = 0;
    for (try failure_cases(arena_state.allocator())) |case| {
        var fixture: Fixture = undefined;
        try fixture.init();
        defer fixture.deinit();
        const server = &fixture.server;
        server.status_line = case.status_line;
        server.accept = case.accept;
        server.extra = case.extra;
        server.script = case.script;
        server.hangup = case.hangup;
        const outcome = try run(fixture.arena(), server, .{ .receive = case.receive });
        const matched = switch (outcome) {
            .messages => false,
            .failed => |err| err == case.failed,
        };
        if (!matched) {
            mismatches += 1;
            std.debug.print("{s}: expected {t}, got {any}\n", .{ case.name, case.failed, outcome });
        }
    }
    try testing.expectEqual(0, mismatches);
}
