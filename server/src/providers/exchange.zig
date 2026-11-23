//! One small HTTP exchange of the host (a token request, a model list): one request, the whole
//! answer up to a byte limit, a deadline on the whole exchange and no redirect.

const std = @import("std");
const assert = std.debug.assert;
const transport = @import("transport.zig");

const Allocator = std.mem.Allocator;

/// The HTTP client and its connect state that the exchange uses.
pub const Link = transport.Link;

pub const Reply = struct { status: u16, body: []const u8 };

/// The answer, or why there is none (no secret in the text).
pub const Answer = union(enum) { reply: Reply, failure: []const u8 };

pub const Request = struct {
    method: std.http.Method,
    url: []const u8,
    /// The content type of `body`; null with no body.
    content_type: ?[]const u8 = null,
    headers: []const std.http.Header = &.{},
    body: ?[]const u8 = null,
    bytes_max: u32,
    timeout_ms: u32,
};

/// The most bytes of a request body.
pub const BODY_BYTES_MAX: u32 = 64 << 10;

/// Sends `request` and reads the whole answer in `arena`.
pub fn send(link: Link, arena: Allocator, request: Request) Allocator.Error!Answer {
    assert(request.timeout_ms > 0);
    if (request.body) |body| assert(body.len <= BODY_BYTES_MAX);
    const io = link.client.io;
    var abort: transport.Abort = .{};
    var watch_future: ?std.Io.Future(void) =
        io.concurrent(watch, .{ io, &abort, request.timeout_ms }) catch |err| switch (err) {
            error.ConcurrencyUnavailable => null,
        };
    defer if (watch_future) |*future| future.cancel(io);
    return exchange(link, arena, request, &abort);
}

fn exchange(
    link: Link,
    arena: Allocator,
    request: Request,
    abort: *transport.Abort,
) Allocator.Error!Answer {
    const client = link.client;
    const io = client.io;
    const uri = std.Uri.parse(request.url) catch return .{ .failure = "the URL is not valid" };
    const result = transport.connect(
        client,
        link.detached,
        link.lookups,
        request.url,
        abort,
        @min(request.timeout_ms, transport.CONNECT_TIMEOUT_MS),
    );
    const connected = result catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return failed(arena, abort, @errorName(err)),
    };
    const connection = switch (connected) {
        .connection => |connection| connection,
        .cancelled => return .{ .failure = "no answer in time" },
        .failed => |err| return failed(arena, abort, @errorName(err)),
    };
    var sent = client.request(request.method, uri, .{
        .redirect_behavior = .not_allowed,
        .headers = .{
            .content_type = if (request.content_type) |value| .{ .override = value } else .omit,
            // Bypass the Zig 0.17.1 default writer, which corrupts an identity-only header.
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = request.headers,
        .connection = connection,
    }) catch |err| {
        client.connection_pool.release(connection, io);
        return failed(arena, abort, @errorName(err));
    };
    abort.attach(io, connection.stream_reader.stream);
    defer {
        abort.detach(io);
        if (abort.is_set()) connection.closing = true;
        sent.deinit();
    }
    sent.accept_encoding = @splat(false);
    sent.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
    if (request.body) |body| {
        sent.sendBodyComplete(try arena.dupe(u8, body)) catch |err|
            return failed(arena, abort, @errorName(err));
    } else {
        sent.sendBodiless() catch |err| return failed(arena, abort, @errorName(err));
    }
    var redirect_buffer: [0]u8 = undefined;
    var response = sent.receiveHead(&redirect_buffer) catch |err|
        return failed(arena, abort, @errorName(err));
    const status: u16 = @backingInt(response.head.status);
    var transfer_buffer: [transport.CHUNK_BYTES]u8 = undefined;
    const reader = response.reader(&transfer_buffer);
    const limit: std.Io.Limit = .limited(request.bytes_max);
    const body = reader.allocRemaining(arena, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .failure = "the answer is too large" },
        error.ReadFailed => return failed(arena, abort, @errorName(err)),
    };
    return .{ .reply = .{ .status = status, .body = body } };
}

fn failed(arena: Allocator, abort: *const transport.Abort, why: []const u8) Allocator.Error!Answer {
    if (abort.is_set()) return .{ .failure = "no answer in time" };
    return .{ .failure = try arena.print("cannot reach the server: {s}", .{why}) };
}

fn watch(io: std.Io, abort: *transport.Abort, timeout_ms: u32) void {
    io.sleep(.fromMilliseconds(timeout_ms), .awake) catch return;
    abort.set(io);
}
