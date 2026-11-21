//! The MCP HTTP transport: each message is one POST to the server's endpoint over the
//! provider transport (its DNS lookups, connect timeout and abort). The answer is a JSON
//! message, an event stream of messages, or 202 with none. The session id of the
//! `initialize` answer goes on every later POST. A POST runs on its own thread so that a
//! stop or the deadline can abort it; the stream of one POST is read to its end.

const std = @import("std");
const assert = std.debug.assert;
const transport = @import("../providers/transport.zig");
const adapter = @import("../providers/adapter.zig");
const protocol = @import("protocol.zig");
const client_module = @import("client.zig");
const config = @import("config.zig");
const Error = client_module.Error;

pub const POLL_MS: u32 = 10;
pub const SESSION_ID_BYTES_MAX: u32 = 256;
/// The most messages one POST answer holds.
pub const INBOX_MAX: u32 = 64;
/// Headers of the config, plus Accept, the protocol version and the session id.
pub const HEADERS_MAX: u32 = config.CONFIG_ITEMS_MAX + 3;
const ACCEPT = "application/json, text/event-stream";

/// The HTTP client the HTTP servers of one session share. Must not move after the first POST.
pub const Web = struct {
    client: std.http.Client,
    detached: std.Io.Group = .init,
    lookups: transport.Lookups = .{},

    pub fn init(gpa: std.mem.Allocator, io: std.Io) Web {
        return .{ .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(web: *Web) void {
        web.detached.cancel(web.client.io);
        web.client.deinit();
        web.* = undefined;
    }
};

pub const Channel = struct {
    web: *Web,
    gpa: std.mem.Allocator,
    url: []u8,
    uri: std.Uri,
    headers: []std.http.Header,
    message_bytes: u32,
    session_id: [SESSION_ID_BYTES_MAX]u8 = undefined,
    session_id_len: u32 = 0,
    /// The POST in flight.
    thread: ?std.Thread = null,
    body: []u8 = &.{},
    abort: transport.Abort = .{},
    finished: std.Io.Event = .unset,
    outcome: Error!void = {},
    /// Messages of the last answers, owned by `gpa`; `inbox_next` is the next one to read.
    inbox: std.ArrayList([]u8) = .empty,
    inbox_next: u32 = 0,

    pub fn init(web: *Web, url: []const u8, headers: []const config.Header, message_bytes: u32) Error!Channel {
        if (url.len > adapter.URL_BYTES_MAX or headers.len + 3 > HEADERS_MAX) return error.Config;
        const gpa = web.client.allocator;
        const owned_url = try gpa.dupe(u8, url);
        errdefer gpa.free(owned_url);
        const uri = std.Uri.parse(owned_url) catch return error.Config;
        const owned = try gpa.alloc(std.http.Header, headers.len);
        var done: usize = 0;
        errdefer {
            for (owned[0..done]) |header| {
                gpa.free(header.name);
                gpa.free(header.value);
            }
            gpa.free(owned);
        }
        for (headers, owned) |header, *slot| {
            const name = try gpa.dupe(u8, header.name);
            const value = gpa.dupe(u8, header.value) catch |err| {
                gpa.free(name);
                return err;
            };
            slot.* = .{ .name = name, .value = value };
            done += 1;
        }
        return .{ .web = web, .gpa = gpa, .url = owned_url, .uri = uri, .headers = owned, .message_bytes = message_bytes };
    }

    pub fn deinit(channel_state: *Channel) void {
        if (channel_state.thread) |thread| {
            channel_state.abort.set(channel_state.web.client.io);
            thread.join();
        }
        const gpa = channel_state.gpa;
        gpa.free(channel_state.body);
        channel_state.clear_inbox();
        channel_state.inbox.deinit(gpa);
        for (channel_state.headers) |header| {
            gpa.free(header.name);
            gpa.free(header.value);
        }
        gpa.free(channel_state.headers);
        gpa.free(channel_state.url);
        channel_state.* = undefined;
    }

    pub fn channel(channel_state: *Channel) client_module.Channel {
        return .{ .context = channel_state, .vtable = &vtable };
    }

    const vtable: client_module.Channel.VTable = .{ .send = send, .receive = receive };

    fn clear_inbox(channel_state: *Channel) void {
        for (channel_state.inbox.items) |message| channel_state.gpa.free(message);
        channel_state.inbox.clearRetainingCapacity();
        channel_state.inbox_next = 0;
    }

    fn send(context: *anyopaque, bytes: []const u8, deadline_ns: u64) Error!void {
        const channel_state: *Channel = @ptrCast(@alignCast(context));
        try channel_state.finish(deadline_ns, null);
        const gpa = channel_state.gpa;
        const body = try gpa.dupe(u8, bytes);
        gpa.free(channel_state.body);
        channel_state.body = body;
        channel_state.abort = .{};
        channel_state.finished = .unset;
        channel_state.outcome = {};
        channel_state.thread = std.Thread.spawn(.{}, post, .{channel_state}) catch return error.Transport;
    }

    fn receive(context: *anyopaque, arena: std.mem.Allocator, deadline_ns: u64, stop: *const std.atomic.Value(bool)) Error![]const u8 {
        const channel_state: *Channel = @ptrCast(@alignCast(context));
        if (channel_state.inbox_next == channel_state.inbox.items.len) try channel_state.finish(deadline_ns, stop);
        if (channel_state.inbox_next == channel_state.inbox.items.len) return error.Closed;
        const message = channel_state.inbox.items[channel_state.inbox_next];
        channel_state.inbox_next += 1;
        return arena.dupe(u8, message);
    }

    /// Waits for the POST in flight; a stop or the deadline aborts it.
    fn finish(channel_state: *Channel, deadline_ns: u64, stop: ?*const std.atomic.Value(bool)) Error!void {
        const thread = channel_state.thread orelse return;
        const io = channel_state.web.client.io;
        var ended: ?Error = null;
        // Each pass waits up to POLL_MS; the deadline bounds the passes.
        while (true) {
            channel_state.finished.waitTimeout(io, .{ .duration = .{ .raw = .fromMilliseconds(POLL_MS), .clock = .awake } }) catch {};
            if (channel_state.finished.isSet()) break;
            if (stop) |flag| if (flag.load(.acquire)) {
                ended = error.Interrupted;
            };
            if (ended == null and now_ns(io) >= deadline_ns) ended = error.Timeout;
            if (ended != null) {
                channel_state.abort.set(io);
                break;
            }
        }
        thread.join();
        channel_state.thread = null;
        if (ended) |err| return err;
        return channel_state.outcome;
    }

    fn post(channel_state: *Channel) void {
        channel_state.outcome = channel_state.post_once();
        channel_state.finished.set(channel_state.web.client.io);
    }

    fn post_once(channel_state: *Channel) Error!void {
        const web = channel_state.web;
        const client = &web.client;
        const io = client.io;
        var arena_state: std.heap.ArenaAllocator = .init(channel_state.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const connection = switch (transport.connect(client, &web.detached, &web.lookups, channel_state.url, &channel_state.abort, transport.CONNECT_TIMEOUT_MS) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Transport,
        }) {
            .connection => |connection| connection,
            .cancelled => return error.Interrupted,
            .failed => return error.Transport,
        };
        var headers: [HEADERS_MAX]std.http.Header = undefined;
        var count: usize = 0;
        for (channel_state.headers) |header| {
            headers[count] = header;
            count += 1;
        }
        headers[count] = .{ .name = "accept", .value = ACCEPT };
        headers[count + 1] = .{ .name = "mcp-protocol-version", .value = protocol.VERSION };
        count += 2;
        if (channel_state.session_id_len > 0) {
            headers[count] = .{ .name = "mcp-session-id", .value = channel_state.session_id[0..channel_state.session_id_len] };
            count += 1;
        }
        var request = client.request(.POST, channel_state.uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{ .content_type = .{ .override = "application/json" } },
            .extra_headers = headers[0..count],
            .connection = connection,
        }) catch {
            client.connection_pool.release(connection, io);
            return error.Transport;
        };
        channel_state.abort.attach(io, connection.stream_reader.stream);
        defer {
            channel_state.abort.detach(io);
            if (channel_state.abort.is_set()) connection.closing = true;
            request.deinit();
        }
        request.accept_encoding = @splat(false);
        request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        request.sendBodyComplete(channel_state.body) catch return error.Transport;
        var redirect_buffer: [0]u8 = undefined;
        var response = request.receiveHead(&redirect_buffer) catch return error.Transport;
        const status: u16 = @backingInt(response.head.status);
        var event_stream = false;
        if (response.head.content_type) |kind| event_stream = std.ascii.startsWithIgnoreCase(kind, "text/event-stream");
        var headers_seen = response.head.iterateHeaders();
        var session: []const u8 = "";
        while (headers_seen.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) session = header.value;
        }
        if (session.len > 0) {
            if (session.len > SESSION_ID_BYTES_MAX) return error.Protocol;
            for (session) |byte| if (byte < 0x21 or byte > 0x7e) return error.Protocol;
            @memcpy(channel_state.session_id[0..session.len], session);
            channel_state.session_id_len = @intCast(session.len);
        }
        switch (status) {
            202 => return,
            200 => {},
            // The server ended the session.
            404 => return if (channel_state.session_id_len > 0) error.Closed else error.Transport,
            else => return error.Transport,
        }
        var transfer_buffer: [transport.CHUNK_BYTES]u8 = undefined;
        const reader = response.reader(&transfer_buffer);
        const limit = @as(usize, channel_state.message_bytes) * 2;
        const body = reader.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.Limit,
            error.ReadFailed => return if (channel_state.abort.is_set()) error.Interrupted else error.Transport,
        };
        channel_state.clear_inbox();
        if (!event_stream) return channel_state.keep(body);
        try channel_state.keep_events(arena, body);
    }

    fn keep(channel_state: *Channel, message: []const u8) Error!void {
        const text = std.mem.trim(u8, message, " \t\r\n");
        if (text.len == 0) return;
        // One JSON-RPC message per item; a batch array is not part of this protocol version.
        if (text[0] != '{') return error.Protocol;
        if (text.len > channel_state.message_bytes) return error.Limit;
        if (channel_state.inbox.items.len >= INBOX_MAX) return error.Limit;
        const copy = try channel_state.gpa.dupe(u8, text);
        channel_state.inbox.append(channel_state.gpa, copy) catch {
            channel_state.gpa.free(copy);
            return error.OutOfMemory;
        };
    }

    /// Server-sent events: the `data` lines of one event, joined by a line feed, are one
    /// message; a blank line ends the event. Other fields are ignored.
    fn keep_events(channel_state: *Channel, arena: std.mem.Allocator, body: []const u8) Error!void {
        var data: std.ArrayList(u8) = .empty;
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trimEnd(u8, raw, "\r");
            if (line.len == 0) {
                try channel_state.keep(data.items);
                data.clearRetainingCapacity();
                continue;
            }
            if (!std.mem.startsWith(u8, line, "data:")) continue;
            var value = line["data:".len..];
            if (value.len > 0 and value[0] == ' ') value = value[1..];
            if (data.items.len > 0) try data.append(arena, '\n');
            try data.appendSlice(arena, value);
        }
        try channel_state.keep(data.items);
    }
};

fn now_ns(io: std.Io) u64 {
    const now = std.Io.Timestamp.now(io, .awake);
    return @intCast(@max(0, now.toNanoseconds()));
}

const testing = std.testing;
const Client = client_module.Client;
const net = std.Io.net;

/// A local MCP server over HTTP: initialize answers JSON with a session id, a notification
/// gets 202, tools/list an event stream, tools/call JSON (only with the session id), and
/// `hang` reads until the client goes.
const FakeHttp = struct {
    listener: net.Server,
    port: u16,
    hang_call: bool = false,
    session_seen: u32 = 0,

    fn init(io: std.Io) !FakeHttp {
        var address = try net.IpAddress.parseIp4("127.0.0.1", 0);
        const listener = try address.listen(io, .{ .reuse_address = true });
        return .{ .listener = listener, .port = listener.socket.address.getPort() };
    }

    fn serve(fake: *FakeHttp, io: std.Io, requests: u32) void {
        var served: u32 = 0;
        while (served < requests) {
            const connection = fake.listener.accept(io) catch return;
            defer connection.close(io);
            var in_buffer: [16 * 1024]u8 = undefined;
            var out_buffer: [16 * 1024]u8 = undefined;
            var reader = connection.reader(io, &in_buffer);
            var writer = connection.writer(io, &out_buffer);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            while (served < requests) {
                var request = server.receiveHead() catch break;
                var session = false;
                var headers = request.iterateHeaders();
                while (headers.next()) |header| {
                    if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id") and std.mem.eql(u8, header.value, "s-1")) session = true;
                }
                if (session) fake.session_seen += 1;
                var body_buffer: [4096]u8 = undefined;
                const body_reader = request.readerExpectNone(&body_buffer);
                var body_storage: [8192]u8 = undefined;
                const length = body_reader.readSliceShort(&body_storage) catch break;
                const body = body_storage[0..length];
                served += 1;
                fake.respond(io, &request, body, session) catch break;
            }
        }
    }

    fn respond(fake: *FakeHttp, io: std.Io, request: *std.http.Server.Request, body: []const u8, session: bool) !void {
        _ = io;
        const has = struct {
            fn has(text: []const u8, needle: []const u8) bool {
                return std.mem.find(u8, text, needle) != null;
            }
        }.has;
        if (has(body, "\"method\":\"initialize\"")) {
            return request.respond("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{\"tools\":{}},\"serverInfo\":{\"name\":\"web\",\"version\":\"1\"}}}", .{
                .extra_headers = &.{ .{ .name = "content-type", .value = "application/json" }, .{ .name = "mcp-session-id", .value = "s-1" } },
            });
        }
        if (!has(body, "\"id\":")) return request.respond("", .{ .status = .accepted });
        if (!session) return request.respond("", .{ .status = .bad_request });
        if (has(body, "\"method\":\"tools/list\"")) {
            return request.respond("event: message\ndata: {\"jsonrpc\":\"2.0\",\"id\":2,\ndata: \"result\":{\"tools\":[{\"name\":\"fetch\",\"inputSchema\":{\"type\":\"object\"}}]}}\n\n", .{
                .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
            });
        }
        if (fake.hang_call) {
            _ = request.server.reader.in.discardRemaining() catch {};
            return;
        }
        return request.respond("{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"fetched\"}]}}", .{
            .extra_headers = &.{.{ .name = "content-type", .value = "application/json" }},
        });
    }
};

const SystemClock = @import("../clock.zig").SystemClock;

test "mcp http: handshake, an event stream listing and a call with the session id" {
    const io = testing.io;

    var fake = try FakeHttp.init(io);
    errdefer fake.listener.deinit(io);
    var serving = try io.concurrent(FakeHttp.serve, .{ &fake, io, 4 });
    // On a failure: the client closes its connections first, so the server's read ends.
    defer serving.cancel(io);
    defer fake.listener.deinit(io);
    var web: Web = .init(testing.allocator, io);
    defer web.deinit();
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{fake.port});
    var channel_state = try Channel.init(&web, url, &.{.{ .name = "authorization", .value = "Bearer t" }}, client_module.MESSAGE_BYTES_DEFAULT);
    defer channel_state.deinit();
    var system: SystemClock = .init(io);
    var client: Client = .init(io, system.clock(), channel_state.channel(), .{ .timeout_ms = 5_000 });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    try client.handshake(arena, &stop);
    const tools = try client.list_tools(arena, &stop);
    try testing.expectEqual(@as(usize, 1), tools.len);
    try testing.expectEqualStrings("fetch", tools[0].name);
    const result = try client.call(arena, "fetch", "{}", &stop);
    try testing.expectEqualStrings("fetched", result.text);
    // initialized, tools/list and tools/call carried the session id.
    try testing.expectEqual(@as(u32, 3), fake.session_seen);
}

test "mcp http: a hung call ends at the deadline and the stop aborts the POST" {
    const io = testing.io;
    var fake = try FakeHttp.init(io);
    defer fake.listener.deinit(io);
    fake.hang_call = true;
    var serving = try io.concurrent(FakeHttp.serve, .{ &fake, io, 5 });
    var web: Web = .init(testing.allocator, io);
    var url_buffer: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buffer, "http://127.0.0.1:{d}/mcp", .{fake.port});
    var channel_state = try Channel.init(&web, url, &.{}, client_module.MESSAGE_BYTES_DEFAULT);
    var system: SystemClock = .init(io);
    var client: Client = .init(io, system.clock(), channel_state.channel(), .{ .timeout_ms = 300 });
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stop: std.atomic.Value(bool) = .init(false);
    try client.handshake(arena, &stop);
    const started = system.clock().monotonic_ns();
    try testing.expectError(error.Timeout, client.call(arena, "fetch", "{}", &stop));
    const waited = system.clock().monotonic_ns() - started;
    try testing.expect(waited < 3 * std.time.ns_per_s);
    channel_state.deinit();
    web.deinit();
    fake.listener.deinit(io);
    fake.listener = (try net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{}) catch unreachable;
    serving.cancel(io);
}
