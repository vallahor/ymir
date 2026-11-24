//! The WebSocket client (RFC 6455) of service tools. It upgrades one HTTP(S) connection of the
//! service transport, sends the text messages, receives text messages until it has enough,
//! then closes. Every exchange has limits: frames, bytes per frame and per message, received
//! bytes and response head bytes. A watch ends the exchange at its deadline or at a cancel:
//! it shuts the socket down, so a blocked read or write ends too.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Connection = std.http.Client.Connection;
const provider_transport = @import("../providers/transport.zig");

/// The most frames one exchange receives, control frames included.
pub const FRAMES_MAX: u32 = 256;
/// The most payload bytes of one received frame, and of one received message.
pub const FRAME_BYTES_MAX: u32 = 256 << 10;
/// The most payload bytes one exchange receives.
pub const RESPONSE_BYTES_MAX: u32 = 1 << 20;
/// The most bytes of the upgrade response head, its status line and empty line included.
pub const HEAD_BYTES_MAX: u32 = 64 << 10;
/// How often the watch reads the stop flag.
pub const POLL_MS: u32 = 10;
const CONTROL_BYTES_MAX = 125;
/// The bytes of a header line the head check keeps; longer lines match no check.
const LINE_BYTES_MAX = 256;
const KEY_BYTES = 16;
const KEY_TEXT_BYTES = 24;
const ACCEPT_TEXT_BYTES = 28;
/// RFC 6455, section 1.3: the GUID that the accept hash appends to the key.
const ACCEPT_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
/// Close code 1000, normal closure.
const CLOSE_NORMAL = [2]u8{ 0x03, 0xe8 };
const MASK_CHUNK_BYTES = 4096;

comptime {
    assert(std.base64.standard.Encoder.calcSize(KEY_BYTES) == KEY_TEXT_BYTES);
    assert(std.base64.standard.Encoder.calcSize(20) == ACCEPT_TEXT_BYTES);
    assert(FRAME_BYTES_MAX <= RESPONSE_BYTES_MAX);
    assert(MASK_CHUNK_BYTES % 4 == 0);
}

pub const Error = error{
    OutOfMemory,
    /// The watch could not start: nothing was sent.
    Setup,
    /// The connect, the upgrade request or its response failed, or the status is not 101.
    Transport,
    Timeout,
    Cancelled,
    /// The upgrade response head, or all received payloads, passed the limit.
    Limit,
    /// The upgrade response has no Sec-WebSocket-Accept of the key.
    Upgrade,
    Send,
    /// A frame broke the protocol, or the connection ended.
    Receive,
    ExpectedText,
    MessageLimit,
    FrameLimit,
    InvalidClose,
    InvalidText,
};

/// One exchange on one connection.
pub const Exchange = struct {
    /// The Host header: `host[:port]`, without the default port of the scheme.
    host: []const u8,
    path: []const u8,
    /// `Bearer <credential>`, or empty to omit the header.
    authorization: []const u8,
    messages: []const []const u8,
    /// The text messages to receive before the close.
    receive: u32,
};

const Opcode = enum {
    continuation,
    text,
    binary,
    close,
    ping,
    pong,

    fn code(opcode: Opcode) u8 {
        return switch (opcode) {
            .continuation => 0x0,
            .text => 0x1,
            .binary => 0x2,
            .close => 0x8,
            .ping => 0x9,
            .pong => 0xA,
        };
    }

    fn control(opcode: Opcode) bool {
        return switch (opcode) {
            .close, .ping, .pong => true,
            .continuation, .text, .binary => false,
        };
    }
};

/// Ends an exchange at its deadline or when `stop` is set: it records why, then shuts the
/// socket down through `abort`. Must not move while `run` runs.
pub const Watch = struct {
    abort: provider_transport.Abort = .{},
    stop: ?*const std.atomic.Value(bool),
    timeout_ms: u32,
    ended: std.atomic.Value(End) = .init(.running),

    pub const End = enum(u8) { running, timeout, cancelled };

    /// Reads `stop` each `POLL_MS` until the deadline. A cancel of the task ends it quietly.
    pub fn run(watch: *Watch, io: Io) void {
        const start: Io.Timestamp = .now(io, .awake);
        const polls_max = watch.timeout_ms / POLL_MS + 2;
        for (0..polls_max) |_| {
            if (watch.stop) |stop| {
                if (stop.load(.acquire)) return watch.end(io, .cancelled);
            }
            const elapsed_ms = start.untilNow(io, .awake).toMilliseconds();
            if (elapsed_ms >= watch.timeout_ms) return watch.end(io, .timeout);
            const left_ms: u32 = @intCast(watch.timeout_ms - elapsed_ms);
            io.sleep(.fromMilliseconds(@min(POLL_MS, left_ms)), .awake) catch return;
        }
        watch.end(io, .timeout);
    }

    fn end(watch: *Watch, io: Io, why: End) void {
        assert(why != .running);
        watch.ended.store(why, .release);
        watch.abort.set(io);
    }

    /// The error of the end, or `otherwise` while the watch runs.
    pub fn failure(watch: *const Watch, otherwise: Error) Error {
        return switch (watch.ended.load(.acquire)) {
            .running => otherwise,
            .timeout => error.Timeout,
            .cancelled => error.Cancelled,
        };
    }

    fn check(watch: *const Watch) Error!void {
        switch (watch.ended.load(.acquire)) {
            .running => {},
            .timeout => return error.Timeout,
            .cancelled => return error.Cancelled,
        }
    }
};

/// The Host header of an origin that `service.origin_of` accepted.
pub fn host_of(origin: []const u8) []const u8 {
    const authority_at = std.mem.find(u8, origin, "://").? + "://".len;
    const authority = origin[authority_at..];
    const secure = std.ascii.eqlIgnoreCase(origin[0 .. authority_at - "://".len], "https");
    const default_port = if (secure) ":443" else ":80";
    return std.mem.cutSuffix(u8, authority, default_port) orelse authority;
}

/// Upgrades `connection`, sends the messages, receives text messages until `receive` have
/// come, closes and waits for the peer's close. A close of the peer ends the exchange early
/// with the messages so far. Messages that come after the close was sent are checked and
/// dropped. The strings live in `arena`.
pub fn run(
    arena: Allocator,
    io: Io,
    connection: *Connection,
    exchange: Exchange,
    watch: *const Watch,
) Error![]const []const u8 {
    assert(exchange.receive <= 32);
    try handshake(io, connection, exchange, watch);
    for (exchange.messages) |message| {
        try watch.check();
        try send_frame(io, connection, .text, message, watch);
    }
    var received: std.ArrayList([]const u8) = try .initCapacity(arena, exchange.receive);
    const message = try arena.alloc(u8, FRAME_BYTES_MAX);
    var message_len: u32 = 0;
    var fragmented = false;
    var close_sent = false;
    var frames: u32 = 0;
    var received_bytes: u32 = 0;
    const reader = connection.reader();
    // Each pass reads one frame, and the frame count stops the exchange at FRAMES_MAX + 1.
    for (0..FRAMES_MAX + 1) |_| {
        try watch.check();
        if (received.items.len >= exchange.receive and !close_sent) {
            try send_frame(io, connection, .close, &CLOSE_NORMAL, watch);
            close_sent = true;
        }
        const head = read_head(reader, fragmented) catch return watch.failure(error.Receive);
        frames += 1;
        if (frames > FRAMES_MAX) return error.FrameLimit;
        if (head.length > FRAME_BYTES_MAX) return error.FrameLimit;
        const length: u32 = @intCast(head.length);
        if (length > RESPONSE_BYTES_MAX - received_bytes) return error.Limit;
        received_bytes += length;
        if (head.opcode.control()) {
            var control: [CONTROL_BYTES_MAX]u8 = undefined;
            const payload = control[0..length];
            reader.readSliceAll(payload) catch return watch.failure(error.Receive);
            switch (head.opcode) {
                .ping => try send_frame(io, connection, .pong, payload, watch),
                .pong => {},
                .close => {
                    if (!valid_close(payload)) return error.InvalidClose;
                    if (!close_sent) try send_frame(io, connection, .close, payload, watch);
                    return received.items;
                },
                .continuation, .text, .binary => unreachable,
            }
            continue;
        }
        if (head.opcode == .binary) return error.ExpectedText;
        if (length > FRAME_BYTES_MAX - message_len) return error.MessageLimit;
        reader.readSliceAll(message[message_len..][0..length]) catch
            return watch.failure(error.Receive);
        message_len += length;
        fragmented = !head.fin;
        if (head.fin) {
            const text = message[0..message_len];
            if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidText;
            if (!close_sent) received.appendAssumeCapacity(try arena.dupe(u8, text));
            message_len = 0;
        }
    }
    unreachable;
}

fn handshake(io: Io, connection: *Connection, exchange: Exchange, watch: *const Watch) Error!void {
    var key_bytes: [KEY_BYTES]u8 = undefined;
    io.random(&key_bytes);
    var key: [KEY_TEXT_BYTES]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &key_bytes);
    write_upgrade(connection.writer(), exchange, &key) catch return watch.failure(error.Transport);
    connection.flush() catch return watch.failure(error.Transport);
    const accept = accept_of(&key);
    read_upgrade(connection.reader(), &accept) catch |err| switch (err) {
        error.ReadFailed, error.EndOfStream => return watch.failure(error.Transport),
        error.HeadLimit => return error.Limit,
        error.Status => return error.Transport,
        error.Accept => return error.Upgrade,
    };
}

/// The upgrade request, with its headers in the order of the reference client.
fn write_upgrade(
    writer: *Io.Writer,
    exchange: Exchange,
    key: *const [KEY_TEXT_BYTES]u8,
) Io.Writer.Error!void {
    try writer.print("GET {s} HTTP/1.1\r\nHost: {s}\r\nAccept: */*\r\nUpgrade: websocket\r\n" ++
        "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n", .{
        exchange.path,
        exchange.host,
        key,
    });
    if (exchange.authorization.len > 0)
        try writer.print("Authorization: {s}\r\n", .{exchange.authorization});
    try writer.writeAll("Connection: Upgrade\r\n\r\n");
}

/// RFC 6455, section 4.2.2: base64 of the SHA-1 of the key and the GUID.
fn accept_of(key: *const [KEY_TEXT_BYTES]u8) [ACCEPT_TEXT_BYTES]u8 {
    var hash: [std.crypto.hash.Sha1.digest_length]u8 = undefined;
    var sha1: std.crypto.hash.Sha1 = .init(.{});
    sha1.update(key);
    sha1.update(ACCEPT_GUID);
    sha1.final(&hash);
    var accept: [ACCEPT_TEXT_BYTES]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept, &hash);
    return accept;
}

const UpgradeError = error{ ReadFailed, EndOfStream, HeadLimit, Status, Accept };

/// Reads the response head: at most `HEAD_BYTES_MAX` bytes, a status of 101 and the accept of
/// the key. The bytes after the head stay in `reader`: they are frames.
fn read_upgrade(reader: *Io.Reader, accept: *const [ACCEPT_TEXT_BYTES]u8) UpgradeError!void {
    var line: [LINE_BYTES_MAX]u8 = undefined;
    var line_bytes: u32 = 0;
    var lines: u32 = 0;
    var switching = false;
    var accepted = false;
    for (0..HEAD_BYTES_MAX) |_| {
        const byte = try reader.takeByte();
        if (byte != '\n') {
            if (line_bytes < line.len) line[line_bytes] = byte;
            line_bytes += 1;
            continue;
        }
        const kept = line_bytes <= line.len;
        const text = std.mem.trimEnd(u8, line[0..@min(line_bytes, line.len)], "\r");
        line_bytes = 0;
        lines += 1;
        if (lines == 1) {
            switching = kept and status_switching(text);
            continue;
        }
        if (text.len == 0 and kept) {
            if (!switching) return error.Status;
            if (!accepted) return error.Accept;
            return;
        }
        if (kept) accepted = accepted or accept_matches(text, accept);
    }
    return error.HeadLimit;
}

fn status_switching(line: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, line, "HTTP/1.1 101") orelse return false;
    return rest.len == 0 or rest[0] == ' ';
}

fn accept_matches(line: []const u8, accept: *const [ACCEPT_TEXT_BYTES]u8) bool {
    const name, const value = std.mem.cutScalar(u8, line, ':') orelse return false;
    if (!std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) return false;
    return std.mem.eql(u8, std.mem.trim(u8, value, " \t"), accept);
}

const FrameHead = struct { fin: bool, opcode: Opcode, length: u64 };
const HeadError = Io.Reader.Error || error{Protocol};

/// Reads a frame head and refuses what breaks RFC 6455 for a client: a reserved bit or
/// opcode, a masked frame, a control frame that is fragmented or over 125 bytes, a length
/// with its top bit set, a continuation with no message, and a new message inside one.
fn read_head(reader: *Io.Reader, fragmented: bool) HeadError!FrameHead {
    const bytes = (try reader.takeArray(2)).*;
    if (bytes[0] & 0x70 != 0) return error.Protocol;
    if (bytes[1] & 0x80 != 0) return error.Protocol;
    const opcode: Opcode = switch (bytes[0] & 0x0f) {
        0x0 => .continuation,
        0x1 => .text,
        0x2 => .binary,
        0x8 => .close,
        0x9 => .ping,
        0xA => .pong,
        else => return error.Protocol,
    };
    const fin = bytes[0] & 0x80 != 0;
    const length: u64 = switch (bytes[1] & 0x7f) {
        126 => try reader.takeInt(u16, .big),
        127 => try reader.takeInt(u64, .big),
        else => |short| short,
    };
    if (length >> 63 != 0) return error.Protocol;
    switch (opcode) {
        .close, .ping, .pong => if (!fin or length > CONTROL_BYTES_MAX) return error.Protocol,
        .continuation => if (!fragmented) return error.Protocol,
        .text, .binary => if (fragmented) return error.Protocol,
    }
    return .{ .fin = fin, .opcode = opcode, .length = length };
}

/// A close payload is empty, or a code that may go on the wire and UTF-8 text.
fn valid_close(payload: []const u8) bool {
    if (payload.len == 0) return true;
    if (payload.len == 1) return false;
    if (!std.unicode.utf8ValidateSlice(payload[2..])) return false;
    // RFC 6455, section 7.4: 1004, 1005, 1006 and 1015 never go on the wire; 1016 to 2999
    // are reserved; 3000 to 4999 are for libraries and applications.
    return switch (std.mem.readInt(u16, payload[0..2], .big)) {
        1000...1003, 1007...1014, 3000...4999 => true,
        else => false,
    };
}

/// One masked frame with FIN, flushed.
fn send_frame(
    io: Io,
    connection: *Connection,
    opcode: Opcode,
    payload: []const u8,
    watch: *const Watch,
) Error!void {
    if (opcode.control()) assert(payload.len <= CONTROL_BYTES_MAX);
    var mask: [4]u8 = undefined;
    io.random(&mask);
    var head_buffer: [14]u8 = undefined;
    const head = frame_head(&head_buffer, opcode, payload.len, mask);
    write_masked(connection.writer(), head, payload, mask) catch
        return watch.failure(error.Send);
    connection.flush() catch return watch.failure(error.Send);
}

fn frame_head(buffer: *[14]u8, opcode: Opcode, length: usize, mask: [4]u8) []const u8 {
    buffer[0] = 0x80 | opcode.code();
    var at: usize = 2;
    if (length < 126) {
        buffer[1] = 0x80 | @as(u8, @intCast(length));
    } else if (length <= std.math.maxInt(u16)) {
        buffer[1] = 0x80 | 126;
        std.mem.writeInt(u16, buffer[2..4], @intCast(length), .big);
        at = 4;
    } else {
        buffer[1] = 0x80 | 127;
        std.mem.writeInt(u64, buffer[2..10], length, .big);
        at = 10;
    }
    buffer[at..][0..4].* = mask;
    return buffer[0 .. at + 4];
}

fn write_masked(
    writer: *Io.Writer,
    head: []const u8,
    payload: []const u8,
    mask: [4]u8,
) Io.Writer.Error!void {
    try writer.writeAll(head);
    var chunk: [MASK_CHUNK_BYTES]u8 = undefined;
    var at: usize = 0;
    while (at < payload.len) {
        const part = payload[at..][0..@min(chunk.len, payload.len - at)];
        for (part, chunk[0..part.len], 0..) |byte, *out, index| out.* = byte ^ mask[index % 4];
        try writer.writeAll(chunk[0..part.len]);
        at += part.len;
    }
}

const testing = std.testing;

test "websocket: the accept of the RFC 6455 sample key" {
    const accept = accept_of("dGhlIHNhbXBsZSBub25jZQ==");
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept);
}

test "websocket: the Host header drops only the default port of the scheme" {
    try testing.expectEqualStrings("127.0.0.1:8080", host_of("http://127.0.0.1:8080"));
    try testing.expectEqualStrings("h.example", host_of("http://h.example:80"));
    try testing.expectEqualStrings("h.example", host_of("HTTPS://h.example:443"));
    try testing.expectEqualStrings("h.example:80", host_of("https://h.example:80"));
}

test "websocket: a close code that may not go on the wire is invalid" {
    try testing.expect(valid_close(""));
    try testing.expect(valid_close(&.{ 0x03, 0xe8 }));
    try testing.expect(valid_close(&.{ 0x13, 0x87 }));
    try testing.expect(!valid_close(&.{0x03}));
    try testing.expect(!valid_close(&.{ 0x03, 0xed }));
    try testing.expect(!valid_close(&.{ 0x03, 0xe7 }));
    try testing.expect(!valid_close(&.{ 0x0b, 0xb7 }));
    try testing.expect(!valid_close(&.{ 0x13, 0x88 }));
    try testing.expect(!valid_close(&.{ 0x03, 0xe8, 0xff }));
}

test "websocket: a frame head takes the shortest length form" {
    var buffer: [14]u8 = undefined;
    const mask: [4]u8 = .{ 1, 2, 3, 4 };
    try testing.expectEqualSlices(
        u8,
        &.{ 0x81, 0x85, 1, 2, 3, 4 },
        frame_head(&buffer, .text, 5, mask),
    );
    try testing.expectEqualSlices(
        u8,
        &.{ 0x81, 0xfe, 0x01, 0x00, 1, 2, 3, 4 },
        frame_head(&buffer, .text, 256, mask),
    );
    try testing.expectEqualSlices(
        u8,
        &.{ 0x81, 0xff, 0, 0, 0, 0, 0, 1, 0, 0, 1, 2, 3, 4 },
        frame_head(&buffer, .text, 1 << 16, mask),
    );
}
