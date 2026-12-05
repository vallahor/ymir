//! The fake provider: an OpenAI-compatible endpoint on 127.0.0.1 that answers with a scripted
//! chat stream or replays recorded streams, so tests, probes and benchmarks need no network.

const std = @import("std");
const assert = std.debug.assert;
const codec = @import("../wire/codec.zig");
const net = std.Io.net;
const Writer = std.Io.Writer;

/// What a scripted answer streams.
pub const Script = struct {
    /// The text deltas of a text answer.
    deltas: u32 = 1,
    text: []const u8 = "ok",
    /// Not empty: a request with no tool result in it gets one call of `tool_name` whose one
    /// argument `tool_arg` is this text (a `bash` command by default).
    tool: []const u8 = "",
    tool_name: []const u8 = "bash",
    tool_arg: []const u8 = "command",
    /// Not empty: the whole arguments JSON of the call, in place of `{tool_arg: tool}`.
    tool_args: []const u8 = "",
    /// The answer's cost in US$ in the usage (as OpenRouter reports it).
    cost: ?f64 = null,
    prompt_tokens: u32 = 100,
    cached_tokens: u32 = 0,
};

/// The most deltas of one scripted answer.
pub const DELTAS_MAX: u32 = 100_000;
/// The most bytes of a scripted tool command.
pub const TOOL_BYTES_MAX: u32 = 4096;
/// The longest scripted tool name or argument name.
pub const TOOL_NAME_MAX: u32 = 64;

/// Writes the scripted chat stream, in the shape of OpenAI's chunks.
pub fn write_script(w: *Writer, script: Script, has_tool_result: bool) Writer.Error!void {
    assert(script.deltas <= DELTAS_MAX);
    assert(script.tool.len <= TOOL_BYTES_MAX);
    assert(script.tool_args.len <= TOOL_BYTES_MAX);
    assert(script.tool_name.len <= TOOL_NAME_MAX and script.tool_arg.len <= TOOL_NAME_MAX);
    try w.writeAll("data: {\"id\":\"chatcmpl-fake\",\"object\":\"chat.completion.chunk\"," ++
        "\"created\":0,\"model\":\"m\"," ++
        "\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"}," ++
        "\"finish_reason\":null}]}\n\n");
    var completion: u32 = 0;
    var finish: []const u8 = "stop";
    if ((script.tool.len > 0 or script.tool_args.len > 0) and !has_tool_result) {
        try w.writeAll("data: {\"id\":\"chatcmpl-fake\",\"object\":\"chat.completion.chunk\"," ++
            "\"created\":0,\"model\":\"m\"," ++
            "\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0," ++
            "\"id\":\"call_fake_1\",\"type\":\"function\"," ++
            "\"function\":{\"name\":");
        try codec.write_string(w, script.tool_name);
        try w.writeAll(",\"arguments\":\"\"}}]},\"finish_reason\":null}]}\n\n");
        // The arguments are JSON text inside a JSON string: the text is escaped twice.
        var args_buffer: [(TOOL_BYTES_MAX + TOOL_NAME_MAX) * 6 + 16]u8 = undefined;
        var args: Writer = .fixed(&args_buffer);
        args.writeByte('{') catch unreachable;
        codec.write_string(&args, script.tool_arg) catch unreachable;
        args.writeByte(':') catch unreachable;
        codec.write_string(&args, script.tool) catch unreachable;
        args.writeByte('}') catch unreachable;
        const args_json = if (script.tool_args.len > 0) script.tool_args else args.buffered();
        try w.writeAll("data: {\"id\":\"chatcmpl-fake\",\"object\":\"chat.completion.chunk\"," ++
            "\"created\":0,\"model\":\"m\"," ++
            "\"choices\":[{\"index\":0,\"delta\":{\"tool_calls\":[{\"index\":0," ++
            "\"function\":{\"arguments\":");
        try codec.write_string(w, args_json);
        try w.writeAll("}}]},\"finish_reason\":null}]}\n\n");
        completion = 12;
        finish = "tool_calls";
    } else {
        for (0..script.deltas) |_| {
            try w.writeAll("data: {\"id\":\"chatcmpl-fake\",\"object\":\"chat.completion.chunk\"" ++
                ",\"created\":0,\"model\":\"m\"," ++
                "\"choices\":[{\"index\":0,\"delta\":{\"content\":");
            try codec.write_string(w, script.text);
            try w.writeAll("},\"finish_reason\":null}]}\n\n");
            completion += 1;
        }
    }
    try w.print("data: {{\"id\":\"chatcmpl-fake\",\"object\":\"chat.completion.chunk\"," ++
        "\"created\":0,\"model\":\"m\"," ++
        "\"choices\":[{{\"index\":0,\"delta\":{{}},\"finish_reason\":\"{s}\"}}]}}\n\n", .{finish});
    try w.print("data: {{\"id\":\"chatcmpl-fake\",\"object\":\"chat.completion.chunk\"," ++
        "\"created\":0,\"model\":\"m\"," ++
        "\"choices\":[],\"usage\":{{\"prompt_tokens\":{d},\"completion_tokens\":{d}," ++
        "\"total_tokens\":{d}," ++
        "\"prompt_tokens_details\":{{\"cached_tokens\":{d}}}", .{
        script.prompt_tokens, completion, script.prompt_tokens + completion, script.cached_tokens,
    });
    if (script.cost) |cost| try w.print(",\"cost\":{d}", .{cost});
    try w.writeAll("}}\n\ndata: [DONE]\n\n");
}

/// One answer of the server, in order.
pub const Reply = union(enum) {
    /// The scripted chat stream.
    script: Script,
    /// Recorded stream bytes, sent as they are.
    recorded: []const u8,
    /// The frames before the connection closes without the final HTTP chunk.
    disconnect: []const u8,
    /// The frames before the server waits for the client to close the connection.
    stall: []const u8,
    /// A failure: the status, its body and its headers (`retry-after`, a usage window).
    status: struct {
        code: u16,
        body: []const u8,
        headers: []const std.http.Header = &.{},
    },
    /// No answer: the server reads the request, sets `hanging` and reads until the client
    /// closes the connection (a blocked read on the client, for cancel tests).
    hang,
    /// No answer: the server reads the request and closes the connection (a server that
    /// closed a kept-alive connection while the request was on the way).
    close,
};

/// The most headers of a failure reply.
pub const STATUS_HEADERS_MAX: u32 = 7;

/// The most bytes of a request body that the server reads.
pub const REQUEST_BYTES_MAX: u32 = 64 * 1024 * 1024;

/// Only a framed body has a mutable reader. For an unframed request (or HEAD), Zig
/// returns Reader.ending, a shared const instance whose cursor must not be advanced.
pub fn body_reader(request: *std.http.Server.Request, buffer: []u8) ?*std.Io.Reader {
    if (request.head.method == .HEAD) return null;
    if (request.head.transfer_encoding == .none and (request.head.content_length orelse 0) == 0)
        return null;
    // The provider transport sends `Expect: 100-continue` before a body over 1 MiB and then
    // sends the body without a wait, so the fake reads the body with no interim answer.
    request.head.expect = null;
    return request.readerExpectNone(buffer);
}

/// The most connections the server serves at once; it closes one more at once.
pub const CONNECTIONS_MAX: u32 = 16;
/// A finite script must get all its requests within this time.
const SERVE_TIMEOUT_MS_MAX: u32 = 30_000;

/// What one connection's task can fail with.
const ConnectionError = std.http.Server.ReceiveHeadError ||
    std.Io.Reader.LimitedAllocError ||
    std.http.Server.Request.ExpectContinueError ||
    std.http.BodyWriter.Error ||
    std.Io.Writer.Error ||
    std.Io.Cancelable;

/// The first failure of the server's tasks: the accept loop's or a connection's.
pub const Failure = net.Server.AcceptError || std.Io.ConcurrentError || ConnectionError;

pub const Server = struct {
    listener: net.Server,
    port: u16,
    replies: []const Reply,
    /// Sleep between frames (a model's pace, for cancel tests).
    frame_delay_ms: u32 = 0,
    /// Pause after flushing the first frame until `first_frame_release` is set.
    hold_first_frame: bool = false,
    first_frame_sent: std.Io.Event = .unset,
    first_frame_release: std.Io.Event = .unset,
    /// Set once the first reply finishes sending.
    first_reply_done: std.Io.Event = .unset,
    /// Serve the replies again from the first one, until the process ends (the command line).
    forever: bool = false,
    /// False: the server closes each connection after its reply (an idle keep-alive timeout).
    keep_alive: bool = true,
    /// The bodies of the requests served, in order (owned by `gpa`).
    bodies: std.ArrayList([]u8) = .empty,
    /// The authorization and session headers for the same captured requests.
    routes: std.ArrayList(Route) = .empty,
    served: u32 = 0,
    /// The connections accepted (each one is a TCP connect of the client).
    accepted: u32 = 0,
    /// Set when the server got a `hang` request and sends nothing.
    hanging: std.Io.Event = .unset,
    /// Guards `served`, `bodies`, `accepted`, `open`, `responding` and `failure`: each
    /// connection runs on its own task.
    mutex: std.Io.Mutex = .init,
    /// The connections that a task serves now.
    open: u32 = 0,
    /// The replies that a task writes now.
    responding: u32 = 0,
    /// The first failure of a task; `serve` returns it.
    failure: ?Failure = null,
    /// Set when every reply went out or a task failed: `serve` ends the connections.
    finished: std.Io.Event = .unset,

    pub const Route = struct {
        authorization: []const u8,
        session: []const u8,
        /// The request's target: its path and query.
        target: []const u8,
        /// Every header but authorization, as `name: value` lines in the order sent.
        others: []const u8,

        fn from(
            gpa: std.mem.Allocator,
            request: *const std.http.Server.Request,
        ) error{OutOfMemory}!Route {
            var route: Route = .{
                .authorization = "",
                .session = "",
                .target = request.head.target,
                .others = "",
            };
            var others: std.Io.Writer.Allocating = .init(gpa);
            defer others.deinit();
            var headers = request.iterateHeaders();
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "authorization")) {
                    route.authorization = header.value;
                } else {
                    others.writer.print("{s}: {s}\n", .{ header.name, header.value }) catch
                        return error.OutOfMemory;
                }
                if (std.ascii.eqlIgnoreCase(header.name, "session_id")) {
                    route.session = header.value;
                }
            }
            route.authorization = try gpa.dupe(u8, route.authorization);
            errdefer gpa.free(route.authorization);
            route.session = try gpa.dupe(u8, route.session);
            errdefer gpa.free(route.session);
            route.target = try gpa.dupe(u8, route.target);
            errdefer gpa.free(route.target);
            route.others = try others.toOwnedSlice();
            return route;
        }

        fn deinit(route: Route, gpa: std.mem.Allocator) void {
            gpa.free(route.authorization);
            gpa.free(route.session);
            gpa.free(route.target);
            gpa.free(route.others);
        }
    };

    /// Listens on 127.0.0.1 (port 0: any free port).
    pub fn init(io: std.Io, port: u16, replies: []const Reply) !Server {
        var address = try net.IpAddress.parseIp4("127.0.0.1", port);
        var listener = try address.listen(io, .{ .reuse_address = true });
        errdefer listener.deinit(io);
        const bound = listener.socket.address.getPort();
        return .{ .listener = listener, .port = bound, .replies = replies };
    }

    pub fn deinit(server: *Server, io: std.Io, gpa: std.mem.Allocator) void {
        for (server.bodies.items) |body| gpa.free(body);
        server.bodies.deinit(gpa);
        for (server.routes.items) |route| route.deinit(gpa);
        server.routes.deinit(gpa);
        server.listener.deinit(io);
        server.* = undefined;
    }

    pub fn url(server: *const Server, buffer: []u8) []const u8 {
        return std.mem.print(buffer, "http://127.0.0.1:{d}/v1", .{server.port}) catch unreachable;
    }

    /// Serves every reply once, then returns. Each connection runs on its own task (at most
    /// `CONNECTIONS_MAX` at once), so clients that each keep a connection open all get their
    /// replies. A connection serves requests until the client closes it or the replies end.
    pub fn serve(server: *Server, io: std.Io, gpa: std.mem.Allocator) ServeError!void {
        const timeout: std.Io.Timeout = if (server.forever) .none else .{
            .duration = .{ .raw = .fromMilliseconds(SERVE_TIMEOUT_MS_MAX), .clock = .awake },
        };
        return server.serve_until(io, gpa, timeout);
    }

    pub const ServeError = Failure || error{ Timeout, MissingRequests };

    fn serve_until(
        server: *Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        timeout: std.Io.Timeout,
    ) ServeError!void {
        if (!server.more()) return;
        const result = wait: {
            var connections: std.Io.Group = .init;
            defer connections.cancel(io);
            // Stop the accept loop before the connections so it cannot add another task.
            var accepting = try io.concurrent(accept_loop, .{ server, io, gpa, &connections });
            defer accepting.cancel(io);
            break :wait server.finished.waitTimeout(io, timeout.toDeadline(io));
        };
        const timed_out = if (result) |_| false else |err| switch (err) {
            error.Timeout => true,
            error.Canceled => return error.Canceled,
        };
        if (server.failure) |err| return err;
        const expected = server.replies.len;
        const missing = expected -| server.served;
        if (timed_out or missing > 0) {
            std.debug.print("fake provider: {s}; {d} request(s) missing ({d} of {d} received)\n", .{
                if (timed_out) "timed out" else "connection limit reached",
                missing,
                server.served,
                expected,
            });
            return if (timed_out) error.Timeout else error.MissingRequests;
        }
    }

    fn accept_loop(
        server: *Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        connections: *std.Io.Group,
    ) void {
        // Each connection serves at least one reply or ends; the reply count bounds them.
        var count: u32 = 0;
        while (server.forever or count <= server.replies.len * 2) : (count += 1) {
            const connection = server.listener.accept(io) catch |err| switch (err) {
                error.Canceled => return,
                else => |other| return server.fail(io, other),
            };
            server.mutex.lockUncancelable(io);
            server.accepted += 1;
            const room = server.open < CONNECTIONS_MAX;
            if (room) server.open += 1;
            server.mutex.unlock(io);
            if (!room) {
                connection.close(io);
                continue;
            }
            connections.concurrent(io, serve_task, .{ server, io, gpa, connection }) catch |err| {
                server.close_connection(io, connection);
                return server.fail(io, err);
            };
        }
        server.finished.set(io);
    }

    fn serve_task(
        server: *Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        connection: net.Stream,
    ) void {
        defer server.close_connection(io, connection);
        // A client that stops reading (a cancel) ends its connection, not the server.
        server.serve_connection(io, gpa, connection) catch |err| switch (err) {
            error.WriteFailed, error.Canceled => {},
            else => |other| server.fail(io, other),
        };
    }

    fn close_connection(server: *Server, io: std.Io, connection: net.Stream) void {
        connection.close(io);
        server.mutex.lockUncancelable(io);
        defer server.mutex.unlock(io);
        assert(server.open > 0);
        server.open -= 1;
    }

    fn serve_connection(
        server: *Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        connection: net.Stream,
    ) ConnectionError!void {
        var in_buffer: [16 * 1024]u8 = undefined;
        var out_buffer: [16 * 1024]u8 = undefined;
        var reader = connection.reader(io, &in_buffer);
        var writer = connection.writer(io, &out_buffer);
        var http: std.http.Server = .init(&reader.interface, &writer.interface);
        while (server.more_now(io)) {
            var request = http.receiveHead() catch |err| switch (err) {
                error.HttpConnectionClosing => return,
                error.ReadFailed => return,
                else => |other| return other,
            };
            var body_buffer: [4096]u8 = undefined;
            var route = if (server.forever) null else try Route.from(gpa, &request);
            defer if (route) |captured| captured.deinit(gpa);
            const body = if (body_reader(&request, &body_buffer)) |input|
                try input.allocRemaining(gpa, .limited(REQUEST_BYTES_MAX))
            else
                try gpa.alloc(u8, 0);
            const has_result = std.mem.find(u8, body, "\"role\":\"tool\"") != null;
            const index = (try server.claim(io, gpa, body, &route)) orelse return;
            defer server.responded(io);
            const reply = server.replies[index];
            try server.respond(io, gpa, &request, reply, has_result);
            if (reply == .disconnect or reply == .stall or reply == .close) return;
            if (!server.keep_alive) return;
        }
    }

    /// Takes the next reply for a request with this body, which the server keeps (a server that
    /// runs forever keeps none). Null when another connection took the last reply.
    fn claim(
        server: *Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        body: []u8,
        route: *?Route,
    ) error{OutOfMemory}!?u32 {
        server.mutex.lockUncancelable(io);
        defer server.mutex.unlock(io);
        errdefer gpa.free(body);
        if (!server.more()) {
            gpa.free(body);
            return null;
        }
        if (route.*) |captured| {
            try server.routes.ensureUnusedCapacity(gpa, 1);
            try server.bodies.append(gpa, body);
            server.routes.appendAssumeCapacity(captured);
            route.* = null;
        } else {
            gpa.free(body);
        }
        const index: u32 = @intCast(server.served % server.replies.len);
        server.served +%= 1;
        server.responding += 1;
        return index;
    }

    /// A reply went out or failed: the last one finishes the server.
    fn responded(server: *Server, io: std.Io) void {
        server.mutex.lockUncancelable(io);
        defer server.mutex.unlock(io);
        assert(server.responding > 0);
        server.responding -= 1;
        server.first_reply_done.set(io);
        if (!server.more() and server.responding == 0) server.finished.set(io);
    }

    fn fail(server: *Server, io: std.Io, err: Failure) void {
        server.mutex.lockUncancelable(io);
        if (server.failure == null) server.failure = err;
        server.mutex.unlock(io);
        server.finished.set(io);
    }

    fn more_now(server: *Server, io: std.Io) bool {
        server.mutex.lockUncancelable(io);
        defer server.mutex.unlock(io);
        return server.more();
    }

    fn more(server: *const Server) bool {
        return server.forever or server.served < server.replies.len;
    }

    fn respond(
        server: *Server,
        io: std.Io,
        gpa: std.mem.Allocator,
        request: *std.http.Server.Request,
        reply: Reply,
        has_result: bool,
    ) ConnectionError!void {
        switch (reply) {
            .status => |status| {
                assert(status.headers.len <= STATUS_HEADERS_MAX);
                var headers: [STATUS_HEADERS_MAX + 1]std.http.Header = undefined;
                headers[0] = .{ .name = "content-type", .value = "application/json" };
                @memcpy(headers[1..][0..status.headers.len], status.headers);
                try request.respond(status.body, .{
                    .status = @fromBackingInt(@intCast(status.code)),
                    .extra_headers = headers[0 .. status.headers.len + 1],
                });
            },
            .hang => {
                server.hanging.set(io);
                wait_for_close(request);
            },
            // The caller closes the connection.
            .close => {},
            .script, .recorded, .disconnect, .stall => {
                var stream_bytes: std.Io.Writer.Allocating = .init(gpa);
                defer stream_bytes.deinit();
                const bytes = switch (reply) {
                    .recorded, .disconnect, .stall => |recorded| recorded,
                    .script => |script| blk: {
                        try write_script(&stream_bytes.writer, script, has_result);
                        break :blk stream_bytes.written();
                    },
                    .status, .hang, .close => unreachable,
                };
                var send_buffer: [4096]u8 = undefined;
                var out = try request.respondStreaming(&send_buffer, .{ .respond_options = .{
                    .extra_headers = &.{.{ .name = "content-type", .value = "text/event-stream" }},
                } });
                // One frame per write, flushed, so the client sees a stream.
                var rest = bytes;
                var frames: usize = 0;
                while (rest.len > 0 and frames <= bytes.len) : (frames += 1) {
                    const end = if (std.mem.find(u8, rest, "\n\n")) |at| at + 2 else rest.len;
                    try out.writer.writeAll(rest[0..end]);
                    // The body writer's buffer first (one chunk), then the connection's.
                    try out.writer.flush();
                    try out.flush();
                    rest = rest[end..];
                    if (server.hold_first_frame and frames == 0 and rest.len > 0 and
                        !server.first_frame_sent.isSet())
                    {
                        server.first_frame_sent.set(io);
                        server.first_frame_release.waitTimeout(
                            io,
                            .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
                        ) catch |err| switch (err) {
                            error.Timeout => {},
                            error.Canceled => return error.Canceled,
                        };
                    }
                    if (server.frame_delay_ms > 0 and rest.len > 0) {
                        try io.sleep(.fromMilliseconds(server.frame_delay_ms), .awake);
                    }
                }
                if (reply == .disconnect or reply == .stall) {
                    // Flush the head even when the reply had no frames.
                    try out.flush();
                    if (reply == .stall) wait_for_close(request);
                    return;
                }
                try out.end();
                try request.server.out.flush();
            },
        }
    }

    fn wait_for_close(request: *std.http.Server.Request) void {
        // The end of the stream or a read failure: the client closed or shut down.
        _ = request.server.reader.in.discardRemaining() catch |err| switch (err) {
            error.ReadFailed => {},
        };
    }
};

test "fake provider: a missing request ends the server at its deadline" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var server = try Server.init(io, 0, &.{.{ .script = .{} }});
    defer server.deinit(io, gpa);
    try std.testing.expectError(error.Timeout, server.serve_until(io, gpa, .{
        .duration = .{ .raw = .fromMilliseconds(1), .clock = .awake },
    }));
    try std.testing.expectEqual(0, server.bodies.items.len);
}

// reference: src/agent_core/native_fixture_test.odin:369
test "fake provider: missing or incomplete requests are finite" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    const deadline_ms = 100;
    const elapsed_ms_max = 2000;
    for ([_]bool{ false, true }) |partial| {
        var server = try Server.init(io, 0, &.{.{ .script = .{} }});
        defer server.deinit(io, gpa);
        const start = std.Io.Timestamp.now(io, .awake);
        var serving = try io.concurrent(Server.serve_until, .{ &server, io, gpa, std.Io.Timeout{
            .duration = .{ .raw = .fromMilliseconds(deadline_ms), .clock = .awake },
        } });
        defer if (serving.cancel(io)) |_| {} else |err| std.log.debug("fake server: {t}", .{err});
        var client: ?net.Stream = null;
        defer if (client) |connection| connection.close(io);
        if (partial) {
            const address = try net.IpAddress.parseIp4("127.0.0.1", server.port);
            const connection = try address.connect(io, .{ .mode = .stream });
            client = connection;
            var buffer: [128]u8 = undefined;
            var output = connection.writer(io, &buffer);
            try output.interface.writeAll(
                "POST /v1/chat/completions HTTP/1.1\r\nContent-Length: 9\r\n\r\nx",
            );
            try output.interface.flush();
        }
        // Await before closing the client. EOF must not release the incomplete read.
        const result = serving.await(io);
        try testing.expect(start.untilNow(io, .awake).toMilliseconds() < elapsed_ms_max);
        try testing.expectEqual(@as(u32, if (partial) 1 else 0), server.accepted);
        try testing.expectEqual(0, server.bodies.items.len);
        try testing.expectEqual(partial, server.failure != null);
        try testing.expectError(server.failure orelse error.Timeout, result);
    }
}
