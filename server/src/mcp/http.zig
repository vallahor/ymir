//! The MCP HTTP transport: each message is one POST to the server's endpoint over the
//! provider transport (its DNS lookups, connect timeout and abort). The answer is a JSON
//! message, an event stream of messages, or 202 with none. The session id of the
//! `initialize` answer goes on every later request; another id, or an id that first comes
//! later, is a protocol error. Requests after `initialize` carry the protocol version. A
//! notification gets 202 with no body. A 404 after a session means the server ended it: the
//! request ends `SessionGone` and the next `initialize` opens a new session. `close` ends the
//! session with a DELETE (200, 202 or 405). A request runs as its own concurrent Io task so that a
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
/// The most bytes of the body of a 202 answer read to check that it is empty.
const EMPTY_BODY_READ_MAX = 64;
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
    /// `initialize` has its answer: later requests carry the protocol version, and no new
    /// session id may come.
    opened: bool = false,
    /// What the message in flight expects back, and its method (POST, or the closing DELETE).
    kind: protocol.Outgoing = .request,
    method: std.http.Method = .POST,
    /// The request in flight; its result is the outcome of the POST.
    request: ?std.Io.Future(Error!void) = null,
    body: []u8 = &.{},
    abort: transport.Abort = .{},
    /// Set when the request in flight ends.
    finished: std.Io.Event = .unset,
    /// Messages of the last answers, owned by `gpa`; `inbox_next` is the next one to read.
    inbox: std.ArrayList([]u8) = .empty,
    inbox_next: u32 = 0,

    pub fn init(
        web: *Web,
        url: []const u8,
        headers: []const config.Header,
        message_bytes: u32,
    ) Error!Channel {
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
        return .{
            .web = web,
            .gpa = gpa,
            .url = owned_url,
            .uri = uri,
            .headers = owned,
            .message_bytes = message_bytes,
        };
    }

    pub fn deinit(channel_state: *Channel) void {
        if (channel_state.request) |*request| {
            const io = channel_state.web.client.io;
            channel_state.abort.set(io);
            // The channel ends: the outcome of the aborted request has no reader.
            request.await(io) catch |err| std.log.debug("mcp http: aborted request: {t}", .{err});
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

    fn send(
        context: *anyopaque,
        bytes: []const u8,
        kind: protocol.Outgoing,
        deadline_ns: u64,
    ) Error!void {
        const channel_state: *Channel = @ptrCast(@alignCast(context));
        try channel_state.finish(deadline_ns, null);
        const gpa = channel_state.gpa;
        const body = try gpa.dupe(u8, bytes);
        gpa.free(channel_state.body);
        channel_state.body = body;
        channel_state.kind = kind;
        channel_state.method = .POST;
        try channel_state.start_request();
    }

    /// Ends the session with a DELETE; 200, 202 or 405 is a success. Without a session id
    /// nothing is sent.
    pub fn close(channel_state: *Channel, timeout_ms: u32) Error!void {
        const deadline_ns = now_ns(channel_state.web.client.io) +| @as(
            u64,
            timeout_ms,
        ) * std.time.ns_per_ms;
        // The request in flight ends first; its outcome has no reader.
        channel_state.finish(
            deadline_ns,
            null,
        ) catch |err| std.log.debug("mcp http: close: {t}", .{err});
        if (channel_state.session_id_len == 0) return;
        channel_state.gpa.free(channel_state.body);
        channel_state.body = &.{};
        channel_state.kind = .notification;
        channel_state.method = .DELETE;
        try channel_state.start_request();
        defer channel_state.session_id_len = 0;
        try channel_state.finish(deadline_ns, null);
    }

    fn start_request(channel_state: *Channel) Error!void {
        channel_state.abort = .{};
        channel_state.finished = .unset;
        channel_state.request = channel_state.web.client.io.concurrent(
            post,
            .{channel_state},
        ) catch return error.Transport;
    }

    fn receive(
        context: *anyopaque,
        arena: std.mem.Allocator,
        deadline_ns: u64,
        stop: *const std.atomic.Value(bool),
    ) Error![]const u8 {
        const channel_state: *Channel = @ptrCast(@alignCast(context));
        if (channel_state.inbox_next == channel_state.inbox.items.len)
            try channel_state.finish(deadline_ns, stop);
        if (channel_state.inbox_next == channel_state.inbox.items.len) return error.Closed;
        const message = channel_state.inbox.items[channel_state.inbox_next];
        channel_state.inbox_next += 1;
        return arena.dupe(u8, message);
    }

    /// Waits for the POST in flight; a stop or the deadline aborts it.
    fn finish(
        channel_state: *Channel,
        deadline_ns: u64,
        stop: ?*const std.atomic.Value(bool),
    ) Error!void {
        var request = channel_state.request orelse return;
        const io = channel_state.web.client.io;
        var ended: ?Error = null;
        // With a stop flag, each pass waits up to POLL_MS to look at it; the deadline bounds
        // the passes. With none, one wait runs to the deadline.
        while (true) {
            const until_ns = if (stop == null) deadline_ns else @min(
                deadline_ns,
                now_ns(io) +| @as(u64, POLL_MS) * std.time.ns_per_ms,
            );
            const until: std.Io.Timeout = .{ .deadline = .{ .raw = .fromNanoseconds(
                until_ns,
            ), .clock = .awake } };
            // The flag and the deadline below decide; the wait only blocks.
            channel_state.finished.waitTimeout(io, until) catch |err| switch (err) {
                error.Timeout, error.Canceled => {},
            };
            if (channel_state.finished.isSet()) break;
            // The deadline comes before the stop: at the startup deadline the start of the
            // servers also sets the stop, and a late pass must read a timeout.
            if (now_ns(io) >= deadline_ns) {
                ended = error.Timeout;
            } else if (stop) |flag| {
                if (flag.load(.acquire)) ended = error.Interrupted;
            }
            if (ended != null) {
                channel_state.abort.set(io);
                break;
            }
        }
        const outcome = request.await(io);
        channel_state.request = null;
        if (ended) |err| return err;
        return outcome;
    }

    fn post(channel_state: *Channel) Error!void {
        defer channel_state.finished.set(channel_state.web.client.io);
        return channel_state.post_once();
    }

    fn post_once(channel_state: *Channel) Error!void {
        const web = channel_state.web;
        const client = &web.client;
        const io = client.io;
        var arena_state: std.heap.ArenaAllocator = .init(channel_state.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const connection = switch (transport.connect(
            client,
            &web.detached,
            &web.lookups,
            channel_state.url,
            &channel_state.abort,
            transport.CONNECT_TIMEOUT_MS,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Transport,
        }) {
            .connection => |connection| connection,
            .cancelled => return error.Interrupted,
            .failed => return error.Transport,
        };
        assert(channel_state.method == .POST or channel_state.method == .DELETE);
        const deleting = channel_state.method == .DELETE;
        const initializing = !channel_state.opened and !deleting and channel_state.kind == .request;
        var headers: [HEADERS_MAX]std.http.Header = undefined;
        var count: usize = 0;
        for (channel_state.headers) |header| {
            headers[count] = header;
            count += 1;
        }
        headers[count] = .{ .name = "accept", .value = ACCEPT };
        count += 1;
        if (channel_state.opened) {
            headers[count] = .{ .name = "mcp-protocol-version", .value = protocol.VERSION };
            count += 1;
        }
        if (channel_state.session_id_len > 0) {
            headers[count] = .{
                .name = "mcp-session-id",
                .value = channel_state.session_id[0..channel_state.session_id_len],
            };
            count += 1;
        }
        var request = client.request(channel_state.method, channel_state.uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .content_type = if (deleting) .omit else .{ .override = "application/json" },
                .accept_encoding = .{ .override = "identity" },
            },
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
        if (deleting) {
            request.sendBodiless() catch return error.Transport;
        } else {
            request.sendBodyComplete(channel_state.body) catch return error.Transport;
        }
        var redirect_buffer: [0]u8 = undefined;
        var response = request.receiveHead(&redirect_buffer) catch return error.Transport;
        const status = response.head.status;
        if (deleting) return switch (status) {
            .ok, .accepted, .method_not_allowed => {},
            else => error.Transport,
        };
        var event_stream = false;
        if (response.head.content_type) |kind|
            event_stream = std.ascii.startsWithIgnoreCase(kind, "text/event-stream");
        var headers_seen = response.head.iterateHeaders();
        var session: []const u8 = "";
        while (headers_seen.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) session = header.value;
        }
        // The server ended the session: the request is not sent again (a write may have run).
        if (status == .not_found and channel_state.session_id_len > 0 and !initializing) {
            channel_state.session_id_len = 0;
            channel_state.opened = false;
            return error.SessionGone;
        }
        if (session.len > 0) {
            if (initializing) {
                if (session.len > SESSION_ID_BYTES_MAX) return error.Protocol;
                for (session) |byte| if (byte < 0x21 or byte > 0x7e) return error.Protocol;
                @memcpy(channel_state.session_id[0..session.len], session);
                channel_state.session_id_len = @intCast(session.len);
            } else if (!std.mem.eql(
                u8,
                session,
                channel_state.session_id[0..channel_state.session_id_len],
            )) {
                return error.Protocol;
            }
        }
        var transfer_buffer: [transport.CHUNK_BYTES]u8 = undefined;
        switch (channel_state.kind) {
            .notification => {
                if (status != .accepted) return error.Protocol;
                const reader = response.reader(&transfer_buffer);
                const rest = reader.allocRemaining(
                    arena,
                    .limited(EMPTY_BODY_READ_MAX),
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return error.Protocol,
                    error.ReadFailed => return error.Transport,
                };
                if (rest.len > 0) return error.Protocol;
                return;
            },
            .request => switch (status) {
                .ok => {},
                .accepted => return error.Protocol,
                else => return error.Transport,
            },
        }
        if (initializing) channel_state.opened = true;
        const reader = response.reader(&transfer_buffer);
        const limit = @as(usize, channel_state.message_bytes) * 2;
        const body = reader.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.Limit,
            error.ReadFailed => return if (channel_state.abort.is_set())
                error.Interrupted
            else
                error.Transport,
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

const fake_provider = @import("../providers/fake.zig");
const testing = std.testing;
const Client = client_module.Client;
const net = std.Io.net;
const SystemClock = @import("../clock.zig").SystemClock;

/// A local MCP server over HTTP. `initialize` opens session "s-<n>" (JSON answer), a
/// notification gets 202, `tools/list` an event stream, `tools/call` JSON; every other
/// request needs the current session id. The DELETE of the close gets 405. `mode` breaks one
/// rule for a test.
const FakeHttp = struct {
    listener: net.Server,
    port: u16,
    mode: Mode = .normal,
    /// Sessions opened so far.
    sessions: u32 = 0,
    session_seen: u32 = 0,
    calls: u32 = 0,
    deletes: u32 = 0,
    /// Requests after `initialize` with the protocol version header.
    versioned: u32 = 0,
    version_on_initialize: bool = false,

    const Mode = enum {
        normal,
        /// `tools/call` reads until the client goes.
        hang_call,
        /// The first `tools/call` gets 404.
        gone_once,
        /// As `gone_once`, and the next session lists another tool.
        gone_changed,
        /// `tools/call` answers with another session id.
        other_id,
        /// `initialize` gives no session id; `tools/list` gives one.
        late_id,
        /// A notification gets 200 with a body.
        notification_body,
    };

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
                var session_buffer: [16]u8 = undefined;
                var session: []const u8 = "";
                var versioned = false;
                var headers = request.iterateHeaders();
                while (headers.next()) |header| {
                    if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id") and
                        header.value.len <= session_buffer.len)
                    {
                        @memcpy(session_buffer[0..header.value.len], header.value);
                        session = session_buffer[0..header.value.len];
                    }
                    if (std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version"))
                        versioned = true;
                }
                const method = request.head.method;
                var body_buffer: [4096]u8 = undefined;
                var body_storage: [8192]u8 = undefined;
                const length = if (fake_provider.body_reader(&request, &body_buffer)) |input|
                    input.readSliceShort(&body_storage) catch break
                else
                    0;
                served += 1;
                fake.respond(
                    &request,
                    method,
                    body_storage[0..length],
                    session,
                    versioned,
                ) catch break;
            }
        }
    }

    fn has(text: []const u8, needle: []const u8) bool {
        return std.mem.find(u8, text, needle) != null;
    }

    /// The request id of `body` as JSON text.
    fn id_of(body: []const u8) []const u8 {
        const at = (std.mem.find(u8, body, "\"id\":") orelse return "0") + "\"id\":".len;
        var end = at;
        while (end < body.len and std.ascii.isDigit(body[end])) end += 1;
        return body[at..end];
    }

    fn respond(
        fake: *FakeHttp,
        request: *std.http.Server.Request,
        method: std.http.Method,
        body: []const u8,
        session: []const u8,
        versioned: bool,
    ) !void {
        var text_buffer: [512]u8 = undefined;
        const json: std.http.Header = .{ .name = "content-type", .value = "application/json" };
        const initialize = has(body, "\"method\":\"initialize\"");
        if (versioned) {
            if (initialize) fake.version_on_initialize = true else fake.versioned += 1;
        }
        if (method == .DELETE) {
            fake.deletes += 1;
            return request.respond("", .{ .status = .method_not_allowed });
        }
        if (initialize) {
            fake.sessions += 1;
            var id_buffer: [8]u8 = undefined;
            const id = try std.mem.print(&id_buffer, "s-{d}", .{fake.sessions});
            const answer = try std.mem.print(&text_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
                "\"result\":{{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{{\"tools\":" ++
                "{{}}}},\"serverInfo\":{{\"name\":\"web\",\"version\":\"1\"}}}}}}", .{id_of(body)});
            if (fake.mode == .late_id)
                return request.respond(answer, .{ .extra_headers = &.{json} });
            return request.respond(
                answer,
                .{ .extra_headers = &.{ json, .{ .name = "mcp-session-id", .value = id } } },
            );
        }
        var current_buffer: [8]u8 = undefined;
        const current = try std.mem.print(&current_buffer, "s-{d}", .{fake.sessions});
        const matches = std.mem.eql(u8, session, current);
        if (matches) fake.session_seen += 1;
        if (!has(body, "\"id\":")) {
            if (fake.mode == .notification_body)
                return request.respond("{}", .{ .extra_headers = &.{json} });
            return request.respond("", .{ .status = .accepted });
        }
        if (!matches and fake.mode != .late_id)
            return request.respond("", .{ .status = .bad_request });
        if (has(body, "\"method\":\"tools/list\"")) {
            const name = if (fake.mode == .gone_changed and fake.sessions > 1)
                "fetch2"
            else
                "fetch";
            const events = try std.mem.print(&text_buffer, "event: message\ndata: " ++
                "{{\"jsonrpc\":\"2.0\",\"id\":{s},\ndata: \"result\":{{\"tools\":[{{\"name\":" ++
                "\"{s}\",\"inputSchema\":{{\"type\":\"object\"}}}}]}}}}\n\n", .{
                id_of(body),
                name,
            });
            const stream: std.http.Header = .{
                .name = "content-type",
                .value = "text/event-stream",
            };
            if (fake.mode == .late_id) return request.respond(
                events,
                .{ .extra_headers = &.{ stream, .{ .name = "mcp-session-id", .value = "s-1" } } },
            );
            return request.respond(events, .{ .extra_headers = &.{stream} });
        }
        fake.calls += 1;
        switch (fake.mode) {
            .hang_call => {
                // Reads until the client closes the connection.
                _ = request.server.reader.in.discardRemaining() catch |err| switch (err) {
                    error.ReadFailed => return,
                };
                return;
            },
            .gone_once, .gone_changed => if (fake.calls == 1)
                return request.respond("", .{ .status = .not_found }),
            else => {},
        }
        const answer = try std.mem.print(&text_buffer, "{{\"jsonrpc\":\"2.0\",\"id\":{s}," ++
            "\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"fetched\"}}]}}}}", .{id_of(
            body,
        )});
        if (fake.mode == .other_id) return request.respond(
            answer,
            .{ .extra_headers = &.{ json, .{ .name = "mcp-session-id", .value = "s-9" } } },
        );
        return request.respond(answer, .{ .extra_headers = &.{json} });
    }
};

/// A client on a `FakeHttp` that serves `requests` requests. Must not move after `init`.
const HttpFixture = struct {
    fake: FakeHttp,
    serving: std.Io.Future(void),
    web: Web,
    channel_state: Channel,
    system: SystemClock,
    client: Client,
    arena_state: std.heap.ArenaAllocator,
    stop: std.atomic.Value(bool),

    fn init(fixture: *HttpFixture, mode: FakeHttp.Mode, requests: u32, timeout_ms: u32) !void {
        const io = testing.io;
        fixture.fake = try FakeHttp.init(io);
        fixture.fake.mode = mode;
        fixture.serving = io.concurrent(
            FakeHttp.serve,
            .{ &fixture.fake, io, requests },
        ) catch |err| {
            fixture.fake.listener.deinit(io);
            return err;
        };
        fixture.web = .init(testing.allocator, io);
        var url_buffer: [64]u8 = undefined;
        const url = std.mem.print(
            &url_buffer,
            "http://127.0.0.1:{d}/mcp",
            .{fixture.fake.port},
        ) catch unreachable;
        fixture.channel_state = Channel.init(
            &fixture.web,
            url,
            &.{.{ .name = "Authorization", .value = "Bearer t" }},
            client_module.MESSAGE_BYTES_DEFAULT,
        ) catch unreachable;
        fixture.system = .init(io);
        fixture.client = .init(
            io,
            fixture.system.clock(),
            fixture.channel_state.channel(),
            .{ .timeout_ms = timeout_ms },
        );
        fixture.arena_state = .init(testing.allocator);
        fixture.stop = .init(false);
    }

    /// The client's connections close first, so the server's reads end.
    fn deinit(fixture: *HttpFixture) void {
        const io = testing.io;
        fixture.channel_state.deinit();
        fixture.web.deinit();
        fixture.serving.cancel(io);
        fixture.fake.listener.deinit(io);
        fixture.arena_state.deinit();
    }

    fn open(fixture: *HttpFixture) !void {
        const arena = fixture.arena_state.allocator();
        try fixture.client.handshake(arena, &fixture.stop);
        fixture.client.published = try fixture.client.list_tools(arena, &fixture.stop);
    }

    fn call(fixture: *HttpFixture) !client_module.CallResult {
        return fixture.client.call(fixture.arena_state.allocator(), "fetch", "{}", &fixture.stop);
    }
};

test "fake HTTP servers: GET and DELETE without body framing" {
    const io = testing.io;
    const gpa = testing.allocator;
    var mcp = try FakeHttp.init(io);
    defer mcp.listener.deinit(io);
    var serving_mcp = try io.concurrent(FakeHttp.serve, .{ &mcp, io, 2 });
    defer serving_mcp.cancel(io);
    const ok: fake_provider.Reply = .{ .status = .{ .code = 200, .body = "" } };
    var provider = try fake_provider.Server.init(io, 0, &.{ ok, ok });
    defer provider.deinit(io, gpa);
    var serving_provider = try io.concurrent(fake_provider.Server.serve, .{ &provider, io, gpa });
    errdefer serving_provider.cancel(io) catch |err| std.debug.print("fake: {t}\n", .{err});
    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    for ([_]u16{ mcp.port, provider.port }) |port| {
        var storage: [64]u8 = undefined;
        const url = try std.mem.print(&storage, "http://127.0.0.1:{d}/", .{port});
        for ([_]std.http.Method{ .GET, .DELETE }) |method| {
            const result = try client.fetch(.{ .location = .{ .url = url }, .method = method });
            const expected: std.http.Status = if (port == provider.port) .ok else switch (method) {
                .GET => .accepted,
                .DELETE => .method_not_allowed,
                else => unreachable,
            };
            try testing.expectEqual(expected, result.status);
        }
    }
    try serving_provider.await(io);
    try testing.expectEqual(2, provider.bodies.items.len);
    for (provider.bodies.items) |body| try testing.expectEqual(0, body.len);
}

test "mcp http: handshake, an event stream listing and a call with the session id" {
    var fixture: HttpFixture = undefined;
    try fixture.init(.normal, 4, 5_000);
    defer fixture.deinit();
    try fixture.open();
    try testing.expectEqual(@as(usize, 1), fixture.client.published.len);
    try testing.expectEqualStrings("fetch", fixture.client.published[0].name);
    try testing.expectEqualStrings("fetched", (try fixture.call()).text);
    // initialized, tools/list and tools/call carried the session id.
    try testing.expectEqual(@as(u32, 3), fixture.fake.session_seen);
}

test "mcp http: the session id rules, 202 for notifications, the closing DELETE and a new session after 404" {
    // A 404 ends the call Closed and the call is not sent again; the next call opens a new
    // session (initialize without the old id, then tools/list) and runs.
    {
        var fixture: HttpFixture = undefined;
        try fixture.init(.gone_once, 9, 5_000);
        defer fixture.deinit();
        try fixture.open();
        try testing.expectError(error.Closed, fixture.call());
        try testing.expectEqual(@as(u32, 1), fixture.fake.calls);
        try testing.expectEqualStrings("fetched", (try fixture.call()).text);
        try testing.expectEqual(@as(u32, 2), fixture.fake.sessions);
        try testing.expectEqual(@as(u32, 2), fixture.fake.calls);
        // The close is a DELETE; its 405 is a success.
        try fixture.channel_state.close(5_000);
        try testing.expectEqual(@as(u32, 1), fixture.fake.deletes);
        // initialize never carries the protocol version; the 7 other requests do.
        try testing.expect(!fixture.fake.version_on_initialize);
        try testing.expectEqual(@as(u32, 7), fixture.fake.versioned);
    }
    // The new session lists another tool: the server stays out, with no request, until a reload.
    {
        var fixture: HttpFixture = undefined;
        try fixture.init(.gone_changed, 8, 5_000);
        defer fixture.deinit();
        try fixture.open();
        try testing.expectError(error.Closed, fixture.call());
        try testing.expectError(error.CatalogChanged, fixture.call());
        try testing.expectError(error.CatalogChanged, fixture.call());
        try testing.expectEqual(@as(u32, 2), fixture.fake.sessions);
        try testing.expectEqual(@as(u32, 1), fixture.fake.calls);
        try fixture.channel_state.close(5_000);
    }
    // Another session id on a later answer is a protocol error.
    {
        var fixture: HttpFixture = undefined;
        try fixture.init(.other_id, 5, 5_000);
        defer fixture.deinit();
        try fixture.open();
        try testing.expectError(error.Protocol, fixture.call());
        try fixture.channel_state.close(5_000);
    }
    // A session id that first comes after initialize is a protocol error; with no session,
    // the close sends nothing.
    {
        var fixture: HttpFixture = undefined;
        try fixture.init(.late_id, 3, 5_000);
        defer fixture.deinit();
        try testing.expectError(error.Protocol, fixture.open());
        try fixture.channel_state.close(5_000);
        try testing.expectEqual(@as(u32, 0), fixture.fake.deletes);
    }
    // A notification answered with 200 and a body is a protocol error (seen at the next send).
    {
        var fixture: HttpFixture = undefined;
        try fixture.init(.notification_body, 3, 5_000);
        defer fixture.deinit();
        try testing.expectError(error.Protocol, fixture.open());
        try fixture.channel_state.close(5_000);
        try testing.expectEqual(@as(u32, 1), fixture.fake.deletes);
    }
}

test "mcp http: a hung call ends at the deadline and aborts the POST" {
    var fixture: HttpFixture = undefined;
    try fixture.init(.hang_call, 3, 300);
    defer fixture.deinit();
    try fixture.client.handshake(fixture.arena_state.allocator(), &fixture.stop);
    const started = fixture.system.clock().monotonic_ns();
    try testing.expectError(error.Timeout, fixture.call());
    try testing.expect(fixture.system.clock().monotonic_ns() - started < 3 * std.time.ns_per_s);
}
