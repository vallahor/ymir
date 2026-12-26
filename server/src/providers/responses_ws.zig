//! Persistent WebSocket v2 transport for the OpenAI Responses wire.
//!
//! Keeps one upgraded RFC 6455 connection per session (`Session`), chains turns with
//! `previous_response_id` and incremental `input` slices, supports `generate: false` prewarm,
//! resets chain state automatically on fold/rewind/model change or 60-minute connection limit,
//! recovers from `previous_response_not_found` by replaying full input, and falls back cleanly
//! to HTTP SSE on upgrade refusal (such as HTTP 426).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Connection = std.http.Client.Connection;

const types = @import("types.zig");
const descriptor_mod = @import("descriptor.zig");
const adapter = @import("adapter.zig");
const recover = @import("recover.zig");
const responses = @import("responses.zig");
const stream_mod = @import("stream.zig");
const transport = @import("transport.zig");
const Document = @import("../wire/document.zig");

const Descriptor = descriptor_mod.Descriptor;
const Request = types.Request;
const Event = types.Event;

pub const WS_BETA_HEADER = "responses_websockets=2026-02-06";
/// OpenAI closes WebSocket connections at 60 minutes; reconnect slightly ahead of the limit.
pub const CONNECTION_MAX_NS: i96 = 58 * 60 * std.time.ns_per_s;
pub const FRAME_BYTES_MAX: u32 = 4 << 20;
pub const HEAD_BYTES_MAX: u32 = 64 << 10;
pub const FRAMES_PER_TURN_MAX: u32 = 1_048_576;
const CONTROL_BYTES_MAX: usize = 125;
const LINE_BYTES_MAX: usize = 512;
const KEY_BYTES: usize = 16;
const KEY_TEXT_BYTES: usize = 24;
const ACCEPT_TEXT_BYTES: usize = 28;
const ACCEPT_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
const CLOSE_NORMAL = [2]u8{ 0x03, 0xe8 };
const MASK_CHUNK_BYTES: usize = 4096;

comptime {
    assert(std.base64.standard.Encoder.calcSize(KEY_BYTES) == KEY_TEXT_BYTES);
    assert(std.base64.standard.Encoder.calcSize(20) == ACCEPT_TEXT_BYTES);
    assert(MASK_CHUNK_BYTES % 4 == 0);
}

pub const WsError = error{
    OutOfMemory,
    UrlTooLong,
    /// Server rejected WebSocket upgrade (e.g. HTTP 426/404/405/501): caller falls back to HTTP.
    UpgradeFallback,
    ConnectFailed,
    Protocol,
    SendFailed,
    ReceiveFailed,
    FrameTooLarge,
    Cancelled,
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

/// Persistent per-session WebSocket state for OpenAI Responses v2.
pub const Session = struct {
    conn: ?*Connection = null,
    connected_at_ns: i96 = 0,
    auth_digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = @splat(0),
    has_auth_digest: bool = false,
    url_buf: [adapter.URL_BYTES_MAX]u8 = undefined,
    url_len: usize = 0,
    model_buf: [256]u8 = undefined,
    model_len: usize = 0,
    prev_id_buf: [256]u8 = undefined,
    prev_id_len: usize = 0,
    stream_id_buf: [128]u8 = undefined,
    stream_id_len: usize = 0,
    sticky_name_buf: [64]u8 = undefined,
    sticky_name_len: usize = 0,
    sticky_val_buf: [256]u8 = undefined,
    sticky_val_len: usize = 0,
    sent_messages: u32 = 0,
    sent_prefix_digest: u64 = 0,
    /// Set after upgrade rejection (HTTP 426/404/405/501) so the session uses HTTP SSE
    /// without retry churn.
    fallback_http: bool = false,

    pub fn previous_response_id(session: *const Session) []const u8 {
        return session.prev_id_buf[0..session.prev_id_len];
    }

    pub fn model(session: *const Session) []const u8 {
        return session.model_buf[0..session.model_len];
    }

    pub fn url(session: *const Session) []const u8 {
        return session.url_buf[0..session.url_len];
    }

    /// Drops `previous_response_id` chaining state
    /// (called on fold, rewind, model change, or error).
    pub fn reset_chain(session: *Session) void {
        session.prev_id_len = 0;
        session.sent_messages = 0;
        session.sent_prefix_digest = 0;
    }

    /// Closes any open WebSocket connection and resets chain state.
    /// Callers with an active `abort.attach` MUST call `detach_and_close` instead.
    pub fn close(session: *Session, client: *std.http.Client, io: Io) void {
        if (session.conn) |conn| {
            send_frame(io, conn, .close, &CLOSE_NORMAL) catch |err| {
                std.log.debug("responses_ws close frame failed: {}", .{err});
            };
            conn.closing = true;
            client.connection_pool.release(conn, io);
            session.conn = null;
        }
        session.connected_at_ns = 0;
        session.has_auth_digest = false;
        session.url_len = 0;
        session.reset_chain();
    }

    fn set_prev_id(session: *Session, id: []const u8) void {
        if (id.len == 0 or id.len > session.prev_id_buf.len) {
            session.prev_id_len = 0;
            return;
        }
        @memcpy(session.prev_id_buf[0..id.len], id);
        session.prev_id_len = id.len;
    }

    fn set_model(session: *Session, m: []const u8) void {
        const n = @min(m.len, session.model_buf.len);
        @memcpy(session.model_buf[0..n], m[0..n]);
        session.model_len = n;
    }

    fn set_url(session: *Session, u: []const u8) void {
        const n = @min(u.len, session.url_buf.len);
        @memcpy(session.url_buf[0..n], u[0..n]);
        session.url_len = n;
    }

    fn set_sticky(session: *Session, name: []const u8, value: []const u8) void {
        if (name.len == 0 or name.len > session.sticky_name_buf.len) return;
        if (value.len == 0 or value.len > session.sticky_val_buf.len) return;
        @memcpy(session.sticky_name_buf[0..name.len], name);
        session.sticky_name_len = name.len;
        @memcpy(session.sticky_val_buf[0..value.len], value);
        session.sticky_val_len = value.len;
    }

    fn stream_id_for(session: *Session, cache_key: []const u8) []const u8 {
        if (session.stream_id_len > 0) return session.stream_id_buf[0..session.stream_id_len];
        var n: usize = 0;
        for (cache_key) |c| {
            if (n >= session.stream_id_buf.len) break;
            if (std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.') {
                session.stream_id_buf[n] = c;
                n += 1;
            }
        }
        if (n == 0) {
            const def = "main";
            @memcpy(session.stream_id_buf[0..def.len], def);
            n = def.len;
        }
        session.stream_id_len = n;
        return session.stream_id_buf[0..n];
    }
};

/// FNV-1a digest of the request prefix through `message_count` messages so any fold, rewind,
/// system/tool change, or history edit reliably invalidates `previous_response_id` chaining.
pub fn prefix_digest(request: *const Request, message_count: usize) u64 {
    var h: u64 = 0xcbf29ce484222325;
    h = fnv_bytes(h, request.model);
    h = fnv_bytes(h, request.system.head);
    h = fnv_bytes(h, request.system.tail);
    h = fnv_u64(h, request.tools.len);
    for (request.tools) |tool| {
        h = fnv_bytes(h, tool.name);
        h = fnv_bytes(h, tool.description);
        h = fnv_bytes(h, tool.schema);
    }
    const count = @min(message_count, request.messages.len);
    h = fnv_u64(h, count);
    for (request.messages[0..count]) |msg| {
        h = fnv_u64(h, @backingInt(msg.role));
        h = fnv_u64(h, @intFromBool(msg.mid_system));
        h = fnv_u64(h, msg.blocks.len);
        for (msg.blocks) |blk| {
            h = fnv_u64(h, @backingInt(std.meta.activeTag(blk)));
            switch (blk) {
                .text => |t| h = fnv_bytes(h, t),
                .skill_text => |s| h = fnv_bytes(h, s.text),
                .thinking => |th| {
                    h = fnv_bytes(h, th.text);
                    h = fnv_bytes(h, th.signature);
                },
                .redacted_thinking => |d| h = fnv_bytes(h, d),
                .tool_call => |c| {
                    h = fnv_bytes(h, c.id);
                    h = fnv_bytes(h, c.name);
                    h = fnv_bytes(h, c.args_json);
                },
                .tool_result => |r| {
                    h = fnv_bytes(h, r.call_id);
                    for (r.parts) |p| switch (p) {
                        .text => |t| h = fnv_bytes(h, t),
                        .image => |img| {
                            h = fnv_bytes(h, img.media_type);
                            h = fnv_bytes(h, img.data);
                            if (img.label.len > 0) h = fnv_bytes(h, img.label);
                        },
                    };
                },
                .image => |img| {
                    h = fnv_bytes(h, img.media_type);
                    h = fnv_bytes(h, img.data);
                    if (img.label.len > 0) h = fnv_bytes(h, img.label);
                },
                .tool_addition => |t| {
                    h = fnv_bytes(h, t.name);
                    h = fnv_bytes(h, t.schema);
                },
                .tool_removal => |name| h = fnv_bytes(h, name),
                .compaction => |comp| {
                    h = fnv_bytes(h, comp.content);
                    h = fnv_bytes(h, comp.signature);
                },
            }
        }
    }
    return h;
}

fn fnv_u64(seed: u64, val: u64) u64 {
    return (seed ^ val) *% 0x100000001b3;
}

fn fnv_bytes(seed: u64, bytes: []const u8) u64 {
    var h = fnv_u64(seed, bytes.len);
    for (bytes) |b| h = (h ^ b) *% 0x100000001b3;
    return h;
}

/// Sends a warmup `response.create` with `"generate":false` to prepare connection-local state
/// and capture a `previous_response_id` for the upcoming turn.
fn detach_and_close(
    session: *Session,
    abort: *transport.Abort,
    attached: *bool,
    client: *std.http.Client,
    io: Io,
) void {
    if (attached.*) {
        abort.detach(io);
        attached.* = false;
    }
    session.close(client, io);
}

fn secret_digest(secret: []const u8) [std.crypto.hash.sha2.Sha256.digest_length]u8 {
    var out: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(secret, &out, .{});
    return out;
}

pub fn prewarm(
    session: *Session,
    client: *std.http.Client,
    detached: *Io.Group,
    lookups: *transport.Lookups,
    gpa: Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    abort: *transport.Abort,
    base_url_override: ?[]const u8,
) WsError!void {
    if (session.fallback_http) return error.UpgradeFallback;
    const timeouts: transport.Timeouts = .{};
    var target = descriptor.*;
    if (base_url_override) |base| target.base_url = base;
    try ensure_connected(
        session,
        client,
        detached,
        lookups,
        gpa,
        request,
        &target,
        credential,
        abort,
        timeouts,
    );

    const conn = session.conn.?;
    const io = client.io;
    var payload_out: Io.Writer.Allocating = .init(gpa);
    defer payload_out.deinit();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const stream_id = session.stream_id_for(request.cache_key);
    responses.build_ws_create_body(
        &payload_out.writer,
        scratch.allocator(),
        request,
        &target,
        .{
            .stream_id = stream_id,
            .previous_response_id = "",
            .input_from = 0,
            .generate = false,
        },
    ) catch return error.OutOfMemory;

    var attached = true;
    abort.attach(io, conn.stream_reader.stream);
    var in_flight = false;
    errdefer if (in_flight) detach_and_close(session, abort, &attached, client, io);
    defer if (attached) abort.detach(io);

    var watch: transport.Watch = .{
        .abort = abort,
        .timeouts = timeouts,
        .start = Io.Timestamp.now(io, .awake),
    };
    var watch_future = io.concurrent(transport.Watch.run, .{ &watch, io }) catch
        return error.OutOfMemory;
    defer watch.stop(io, &watch_future);

    in_flight = true;
    send_frame(io, conn, .text, payload_out.written()) catch {
        detach_and_close(session, abort, &attached, client, io);
        return if (abort.is_set()) error.Cancelled else error.SendFailed;
    };
    watch.sent.set(io);

    const msg_buf = try gpa.alloc(u8, FRAME_BYTES_MAX);
    defer gpa.free(msg_buf);
    var response_id_buf: [256]u8 = undefined;
    var response_id_len: usize = 0;
    var got_first = false;

    for (0..FRAMES_PER_TURN_MAX) |_| {
        if (abort.is_set()) {
            detach_and_close(session, abort, &attached, client, io);
            return error.Cancelled;
        }
        const frame = read_text_message(io, conn, msg_buf) catch |err| {
            detach_and_close(session, abort, &attached, client, io);
            return if (abort.is_set()) error.Cancelled else err;
        };
        if (!got_first) {
            got_first = true;
            watch.answered.set(io);
        }
        watch.progress(io);
        _ = scratch.reset(.retain_capacity);
        const meta = inspect_frame(scratch.allocator(), frame);
        if (meta.response_id.len > 0 and meta.response_id.len <= response_id_buf.len) {
            @memcpy(response_id_buf[0..meta.response_id.len], meta.response_id);
            response_id_len = meta.response_id.len;
        }
        if (meta.terminal) {
            in_flight = false;
            if (meta.ok and response_id_len > 0) {
                session.set_model(request.model);
                session.set_prev_id(response_id_buf[0..response_id_len]);
                session.sent_messages = @intCast(request.messages.len);
                session.sent_prefix_digest = prefix_digest(request, request.messages.len);
            }
            return;
        }
    }
    detach_and_close(session, abort, &attached, client, io);
    return error.Protocol;
}

/// Runs one Responses turn over the persistent WebSocket connection, streaming normalized events
/// to `sink`. Chains incremental `input` when prefix matches (skipping the assistant output
/// already held by `previous_response_id`), retries once on `previous_response_not_found` or
/// connection limit, returns an error ONLY before emitting any events to `sink` so the caller can
/// fall back to HTTP SSE, and returns a failed `Outcome` if a fault occurs after events started.
pub fn call_turn(
    session: *Session,
    client: *std.http.Client,
    detached: *Io.Group,
    lookups: *transport.Lookups,
    gpa: Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    refused: recover.Features,
    abort: *transport.Abort,
    timeouts: transport.Timeouts,
    sink: transport.Sink,
    base_url_override: ?[]const u8,
) WsError!transport.Outcome {
    if (session.fallback_http) return error.UpgradeFallback;
    var target = descriptor.*;
    if (base_url_override) |base| target.base_url = base;
    if (refused.contains(.prompt_cache_key)) target.quirks.no_cache_key = true;
    if (refused.contains(.fast_mode)) target.quirks.no_fast_mode = true;
    if (refused.contains(.context_management)) target.quirks.no_context_management = true;

    const io = client.io;
    const entered = Io.Timestamp.now(io, .awake);

    // At most 2 tries: initial (possibly chained) and 1 full-input recovery after
    // `previous_response_not_found` or `websocket_connection_limit_reached`.
    var attempt: u32 = 0;
    while (attempt < 2) : (attempt += 1) {
        try ensure_connected(
            session,
            client,
            detached,
            lookups,
            gpa,
            request,
            &target,
            credential,
            abort,
            timeouts,
        );
        const conn = session.conn.?;

        const can_chain = attempt == 0 and
            session.previous_response_id().len > 0 and
            std.mem.eql(u8, session.model(), request.model) and
            session.sent_messages <= request.messages.len and
            prefix_digest(request, session.sent_messages) == session.sent_prefix_digest;
        if (!can_chain) session.reset_chain();

        const prev_id = if (can_chain) session.previous_response_id() else "";
        var input_from: usize = if (can_chain) session.sent_messages else 0;
        // Skip the assistant output produced by `previous_response_id`:
        // the server already holds it.
        if (can_chain) {
            while (input_from < request.messages.len and
                request.messages[input_from].role == .assistant and
                !request.messages[input_from].mid_system)
            {
                input_from += 1;
            }
        }
        const stream_id = session.stream_id_for(request.cache_key);

        var payload_out: Io.Writer.Allocating = .init(gpa);
        defer payload_out.deinit();
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        responses.build_ws_create_body(
            &payload_out.writer,
            scratch.allocator(),
            request,
            &target,
            .{
                .stream_id = stream_id,
                .previous_response_id = prev_id,
                .input_from = input_from,
                .generate = true,
            },
        ) catch return error.OutOfMemory;

        var attached = true;
        abort.attach(io, conn.stream_reader.stream);
        var in_flight = false;
        errdefer if (in_flight) detach_and_close(session, abort, &attached, client, io);
        defer if (attached) abort.detach(io);

        var watch: transport.Watch = .{
            .abort = abort,
            .timeouts = timeouts,
            .start = Io.Timestamp.now(io, .awake),
        };
        var watch_future = io.concurrent(transport.Watch.run, .{ &watch, io }) catch
            return error.OutOfMemory;
        defer watch.stop(io, &watch_future);

        in_flight = true;
        send_frame(io, conn, .text, payload_out.written()) catch {
            detach_and_close(session, abort, &attached, client, io);
            if (abort.is_set()) return error.Cancelled;
            if (attempt == 0) continue;
            return error.SendFailed;
        };
        watch.sent.set(io);

        var parser: stream_mod.State = .init(gpa);
        defer parser.deinit();
        const msg_buf = try gpa.alloc(u8, FRAME_BYTES_MAX);
        defer gpa.free(msg_buf);

        var emitted = false;
        var first_frame_ns: u64 = 0;
        var first_delta_ns: u64 = 0;
        var response_id_buf: [256]u8 = undefined;
        var response_id_len: usize = 0;
        var retry_full = false;
        var reconnect_and_retry = false;

        for (0..FRAMES_PER_TURN_MAX) |_| {
            if (abort.is_set()) {
                detach_and_close(session, abort, &attached, client, io);
                if (!emitted) return error.Cancelled;
                sink.send(.{ .stop = .cancelled });
                return .{
                    .attempts = attempt + 1,
                    .cancelled = true,
                    .status = 101,
                    .body_bytes = @intCast(payload_out.written().len),
                    .first_frame_ns = first_frame_ns,
                    .first_delta_ns = first_delta_ns,
                    .first_data_ns = first_delta_ns,
                    .total_ns = elapsed_ns(io, entered),
                };
            }
            const frame = read_text_message(io, conn, msg_buf) catch |err| {
                detach_and_close(session, abort, &attached, client, io);
                if (abort.is_set()) {
                    if (!emitted) return error.Cancelled;
                    sink.send(.{ .stop = .cancelled });
                    return .{
                        .attempts = attempt + 1,
                        .cancelled = true,
                        .status = 101,
                        .body_bytes = @intCast(payload_out.written().len),
                        .first_frame_ns = first_frame_ns,
                        .first_delta_ns = first_delta_ns,
                        .first_data_ns = first_delta_ns,
                        .total_ns = elapsed_ns(io, entered),
                    };
                }
                if (!emitted) {
                    if (attempt == 0 and watch.fired() == .none) {
                        reconnect_and_retry = true;
                        break;
                    }
                    return err;
                }
                const err_msg: []const u8 = if (watch.fired() != .none)
                    "WebSocket stream timed out mid-response"
                else
                    "WebSocket connection closed mid-response";
                sink.send(.{ .@"error" = .{
                    .class = .transient,
                    .message = err_msg,
                    .status = 101,
                } });
                return .{
                    .attempts = attempt + 1,
                    .failed = true,
                    .status = 101,
                    .body_bytes = @intCast(payload_out.written().len),
                    .first_frame_ns = first_frame_ns,
                    .first_delta_ns = first_delta_ns,
                    .first_data_ns = first_delta_ns,
                    .total_ns = elapsed_ns(io, entered),
                };
            };
            if (first_frame_ns == 0) {
                first_frame_ns = elapsed_ns(io, entered);
                watch.answered.set(io);
            }
            watch.progress(io);

            _ = scratch.reset(.retain_capacity);
            const meta = inspect_frame(scratch.allocator(), frame);
            if (meta.response_id.len > 0 and meta.response_id.len <= response_id_buf.len) {
                @memcpy(response_id_buf[0..meta.response_id.len], meta.response_id);
                response_id_len = meta.response_id.len;
            }
            if (!emitted and attempt == 0) {
                if (meta.prev_not_found and can_chain) {
                    in_flight = false;
                    session.reset_chain();
                    retry_full = true;
                    break;
                }
                if (meta.conn_limit_reached) {
                    detach_and_close(session, abort, &attached, client, io);
                    in_flight = false;
                    reconnect_and_retry = true;
                    break;
                }
            }
            // Pre-content error/failed frame: fall back to HTTP SSE so recover.Series,
            // refusal_of (e.g. service_tier/context_management), and rotation run normally.
            if (!emitted and meta.terminal and !meta.ok) {
                in_flight = false;
                session.reset_chain();
                return error.Protocol;
            }

            try parser.begin();
            responses.parse(&parser, frame) catch {
                detach_and_close(session, abort, &attached, client, io);
                if (!emitted) return error.Protocol;
                sink.send(.{ .@"error" = .{
                    .class = .transient,
                    .message = "WebSocket protocol parse error mid-response",
                    .status = 101,
                } });
                return .{
                    .attempts = attempt + 1,
                    .failed = true,
                    .status = 101,
                    .body_bytes = @intCast(payload_out.written().len),
                    .first_frame_ns = first_frame_ns,
                    .first_delta_ns = first_delta_ns,
                    .first_data_ns = first_delta_ns,
                    .total_ns = elapsed_ns(io, entered),
                };
            };
            var ended = false;
            var failed = false;
            for (parser.events.items) |ev| {
                if (ev.is_content() and first_delta_ns == 0) {
                    first_delta_ns = elapsed_ns(io, entered);
                }
                emitted = true;
                sink.send(ev);
                switch (ev) {
                    .stop => ended = true,
                    .@"error" => {
                        ended = true;
                        failed = true;
                    },
                    else => {},
                }
            }
            if (ended) {
                in_flight = false;
                if (!failed and response_id_len > 0) {
                    session.set_model(request.model);
                    session.set_prev_id(response_id_buf[0..response_id_len]);
                    session.sent_messages = @intCast(request.messages.len);
                    session.sent_prefix_digest = prefix_digest(request, request.messages.len);
                } else if (failed) {
                    session.reset_chain();
                }
                return .{
                    .attempts = attempt + 1,
                    .failed = failed,
                    .status = 101,
                    .body_bytes = @intCast(payload_out.written().len),
                    .first_frame_ns = first_frame_ns,
                    .first_delta_ns = first_delta_ns,
                    .first_data_ns = first_delta_ns,
                    .total_ns = elapsed_ns(io, entered),
                };
            }
        }
        if (retry_full or reconnect_and_retry) continue;
        detach_and_close(session, abort, &attached, client, io);
        if (!emitted) return error.Protocol;
        sink.send(.{ .@"error" = .{
            .class = .transient,
            .message = "WebSocket frame limit reached mid-response",
            .status = 101,
        } });
        return .{
            .attempts = attempt + 1,
            .failed = true,
            .status = 101,
            .body_bytes = @intCast(payload_out.written().len),
            .first_frame_ns = first_frame_ns,
            .first_delta_ns = first_delta_ns,
            .first_data_ns = first_delta_ns,
            .total_ns = elapsed_ns(io, entered),
        };
    }
    return error.ReceiveFailed;
}

const FrameMeta = struct {
    response_id: []const u8 = "",
    terminal: bool = false,
    ok: bool = false,
    prev_not_found: bool = false,
    conn_limit_reached: bool = false,
};

const FrameEventKind = enum {
    @"response.completed",
    @"response.failed",
    @"response.incomplete",
    @"error",
};

const WsErrCode = enum {
    previous_response_not_found,
    websocket_connection_limit_reached,
};

fn inspect_frame(arena: Allocator, frame: []const u8) FrameMeta {
    var doc = Document.parse(arena, std.mem.trim(u8, frame, " \t\r\n")) catch return .{};
    defer doc.deinit(arena);
    if (doc.tag(.root) != .object) return .{};
    const kind_str = stream_mod.string(&doc, stream_mod.get(&doc, .root, "type"));
    var meta: FrameMeta = .{};
    if (stream_mod.get(&doc, .root, "response")) |resp| {
        const rid = stream_mod.string(&doc, stream_mod.get(&doc, resp, "id"));
        if (rid.len > 0) meta.response_id = arena.dupe(u8, rid) catch "";
    }
    const kind = std.meta.stringToEnum(FrameEventKind, kind_str) orelse return meta;
    switch (kind) {
        .@"response.completed" => {
            meta.terminal = true;
            meta.ok = true;
        },
        .@"response.failed", .@"response.incomplete" => {
            meta.terminal = true;
            meta.ok = false;
        },
        .@"error" => {
            meta.terminal = true;
            meta.ok = false;
            const err_obj = stream_mod.get(&doc, .root, "error");
            const code_str = stream_mod.string(&doc, stream_mod.get(&doc, err_obj, "code"));
            if (std.meta.stringToEnum(WsErrCode, code_str)) |code| switch (code) {
                .previous_response_not_found => meta.prev_not_found = true,
                .websocket_connection_limit_reached => meta.conn_limit_reached = true,
            };
        },
    }
    return meta;
}

fn ensure_connected(
    session: *Session,
    client: *std.http.Client,
    detached: *Io.Group,
    lookups: *transport.Lookups,
    gpa: Allocator,
    request: *const Request,
    descriptor: *const Descriptor,
    credential: adapter.Credential,
    abort: *transport.Abort,
    timeouts: transport.Timeouts,
) WsError!void {
    const io = client.io;
    var url_buf: [adapter.URL_BYTES_MAX]u8 = undefined;
    const endpoint = adapter.url(&url_buf, descriptor) catch return error.UrlTooLong;
    const now_ns = Io.Timestamp.now(io, .awake).nanoseconds;
    const digest = secret_digest(credential.secret);
    if (session.conn != null) {
        const same_url = std.mem.eql(u8, session.url(), endpoint);
        const same_auth = session.has_auth_digest and
            std.mem.eql(u8, &session.auth_digest, &digest);
        const expired = now_ns - session.connected_at_ns >= CONNECTION_MAX_NS;
        if (same_url and same_auth and !expired) return;
        session.close(client, io);
    }

    const connected = transport.connect(
        client,
        detached,
        lookups,
        endpoint,
        abort,
        transport.CONNECT_TIMEOUT_MS,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Cancelled,
        else => return error.ConnectFailed,
    };
    const conn: *Connection = switch (connected) {
        .connection => |c| c,
        .cancelled => return error.Cancelled,
        .failed => return error.ConnectFailed,
    };
    var attached = false;
    errdefer {
        if (attached) abort.detach(io);
        conn.closing = true;
        client.connection_pool.release(conn, io);
    }

    const uri = std.Uri.parse(endpoint) catch return error.UrlTooLong;
    var host_buf: [256]u8 = undefined;
    const host_hdr = host_header_of(&host_buf, uri) catch return error.UrlTooLong;
    const path = if (uri.path.percent_encoded.len > 0) uri.path.percent_encoded else "/responses";

    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var hdr_buf: [adapter.HEADERS_MAX]adapter.Header = undefined;
    const base_hdrs = adapter.headers(
        scratch.allocator(),
        &hdr_buf,
        request,
        descriptor,
        credential,
    ) catch
        return error.OutOfMemory;

    var key_bytes: [KEY_BYTES]u8 = undefined;
    io.random(&key_bytes);
    var key: [KEY_TEXT_BYTES]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &key_bytes);

    abort.attach(io, conn.stream_reader.stream);
    attached = true;
    defer if (attached) {
        abort.detach(io);
        attached = false;
    };

    var watch: transport.Watch = .{
        .abort = abort,
        .timeouts = timeouts,
        .start = Io.Timestamp.now(io, .awake),
    };
    var watch_future = io.concurrent(transport.Watch.run, .{ &watch, io }) catch
        return error.OutOfMemory;
    defer watch.stop(io, &watch_future);

    write_upgrade(conn.writer(), host_hdr, path, &key, base_hdrs, session) catch
        return if (abort.is_set()) error.Cancelled else error.ConnectFailed;
    conn.flush() catch
        return if (abort.is_set()) error.Cancelled else error.ConnectFailed;
    watch.sent.set(io);

    const expected_accept = accept_of(&key);
    read_upgrade(conn.reader(), &expected_accept, session) catch |err| switch (err) {
        error.UpgradeFallback => {
            session.fallback_http = true;
            return error.UpgradeFallback;
        },
        else => return if (abort.is_set()) error.Cancelled else error.ConnectFailed,
    };
    watch.answered.set(io);

    session.conn = conn;
    session.connected_at_ns = now_ns;
    session.auth_digest = digest;
    session.has_auth_digest = true;
    session.set_url(endpoint);
}

fn host_header_of(buf: []u8, uri: std.Uri) error{UrlTooLong}![]const u8 {
    const raw_host = if (uri.host) |h| h.percent_encoded else return error.UrlTooLong;
    const tls = std.ascii.eqlIgnoreCase(uri.scheme, "https") or
        std.ascii.eqlIgnoreCase(uri.scheme, "wss");
    const default_port: u16 = if (tls) 443 else 80;
    if (uri.port) |p| {
        if (p != default_port) {
            return std.mem.print(buf, "{s}:{d}", .{ raw_host, p }) catch error.UrlTooLong;
        }
    }
    return raw_host;
}

fn write_upgrade(
    w: *Io.Writer,
    host: []const u8,
    path: []const u8,
    key: *const [KEY_TEXT_BYTES]u8,
    headers: []const adapter.Header,
    session: *const Session,
) Io.Writer.Error!void {
    try w.print(
        "GET {s} HTTP/1.1\r\nHost: {s}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
            "Sec-WebSocket-Version: 13\r\nSec-WebSocket-Key: {s}\r\n",
        .{ path, host, key },
    );
    var wrote_beta = false;
    for (headers) |h| {
        if (std.ascii.eqlIgnoreCase(h.name, "openai-beta")) {
            try w.print("OpenAI-Beta: {s},{s}\r\n", .{ h.value, WS_BETA_HEADER });
            wrote_beta = true;
        } else {
            try w.print("{s}: {s}\r\n", .{ h.name, h.value });
        }
    }
    if (!wrote_beta) {
        try w.print("OpenAI-Beta: {s}\r\n", .{WS_BETA_HEADER});
    }
    if (session.sticky_name_len > 0 and session.sticky_val_len > 0) {
        try w.print("{s}: {s}\r\n", .{
            session.sticky_name_buf[0..session.sticky_name_len],
            session.sticky_val_buf[0..session.sticky_val_len],
        });
    }
    try w.writeAll("\r\n");
}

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

const UpgradeReadError = error{
    ReadFailed,
    EndOfStream,
    HeadLimit,
    UpgradeFallback,
    BadStatus,
    BadAccept,
};

fn read_upgrade(
    reader: *Io.Reader,
    expected_accept: *const [ACCEPT_TEXT_BYTES]u8,
    session: *Session,
) UpgradeReadError!void {
    var line: [LINE_BYTES_MAX]u8 = undefined;
    var line_len: usize = 0;
    var line_no: u32 = 0;
    var status_code: u16 = 0;
    var accepted = false;
    for (0..HEAD_BYTES_MAX) |_| {
        const byte = try reader.takeByte();
        if (byte != '\n') {
            if (line_len < line.len) line[line_len] = byte;
            line_len += 1;
            continue;
        }
        const text = std.mem.trimEnd(u8, line[0..@min(line_len, line.len)], "\r");
        line_len = 0;
        line_no += 1;
        if (line_no == 1) {
            status_code = parse_status_code(text);
            continue;
        }
        if (text.len == 0) {
            if (status_code == 426 or status_code == 404 or
                status_code == 405 or status_code == 501)
            {
                return error.UpgradeFallback;
            }
            if (status_code != 101) return error.BadStatus;
            if (!accepted) return error.BadAccept;
            return;
        }
        if (std.mem.cutScalar(u8, text, ':')) |kv| {
            const name = std.mem.trim(u8, kv[0], " \t");
            const value = std.mem.trim(u8, kv[1], " \t");
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-accept")) {
                if (std.mem.eql(u8, value, expected_accept)) accepted = true;
            } else if (std.ascii.eqlIgnoreCase(name, "x-openai-routing-key") or
                std.ascii.eqlIgnoreCase(name, "x-codex-turn-state"))
            {
                session.set_sticky(name, value);
            }
        }
    }
    return error.HeadLimit;
}

fn parse_status_code(line: []const u8) u16 {
    const sp = std.mem.findScalar(u8, line, ' ') orelse return 0;
    const rest = std.mem.trimStart(u8, line[sp + 1 ..], " ");
    if (rest.len < 3) return 0;
    return std.fmt.parseUnsigned(u16, rest[0..3], 10) catch 0;
}

const FrameHead = struct { fin: bool, opcode: Opcode, length: u64 };

fn read_head(
    reader: *Io.Reader,
    fragmented: bool,
) error{ ReadFailed, EndOfStream, Protocol }!FrameHead {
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

fn read_text_message(io: Io, conn: *Connection, buf: []u8) WsError![]const u8 {
    const reader = conn.reader();
    var msg_len: usize = 0;
    var fragmented = false;
    for (0..FRAMES_PER_TURN_MAX) |_| {
        const head = read_head(reader, fragmented) catch |err| switch (err) {
            error.Protocol => return error.Protocol,
            else => return error.ReceiveFailed,
        };
        if (head.length > buf.len) return error.FrameTooLarge;
        const length: usize = @intCast(head.length);
        if (head.opcode.control()) {
            var ctrl: [CONTROL_BYTES_MAX]u8 = undefined;
            reader.readSliceAll(ctrl[0..length]) catch return error.ReceiveFailed;
            switch (head.opcode) {
                .ping => try send_frame(io, conn, .pong, ctrl[0..length]),
                .pong => {},
                .close => {
                    send_frame(io, conn, .close, &CLOSE_NORMAL) catch |err| {
                        std.log.debug("responses_ws close ack failed: {}", .{err});
                    };
                    return error.ReceiveFailed;
                },
                else => unreachable,
            }
            continue;
        }
        if (head.opcode == .binary) return error.Protocol;
        if (length > buf.len - msg_len) return error.FrameTooLarge;
        reader.readSliceAll(buf[msg_len..][0..length]) catch return error.ReceiveFailed;
        msg_len += length;
        fragmented = !head.fin;
        if (head.fin) return buf[0..msg_len];
    }
    return error.Protocol;
}

fn send_frame(io: Io, conn: *Connection, opcode: Opcode, payload: []const u8) WsError!void {
    var mask: [4]u8 = undefined;
    io.random(&mask);
    var head_buf: [14]u8 = undefined;
    const head = frame_head(&head_buf, opcode, payload.len, mask);
    write_masked(conn.writer(), head, payload, mask) catch return error.SendFailed;
    conn.flush() catch return error.SendFailed;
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
    w: *Io.Writer,
    head: []const u8,
    payload: []const u8,
    mask: [4]u8,
) Io.Writer.Error!void {
    try w.writeAll(head);
    var chunk: [MASK_CHUNK_BYTES]u8 = undefined;
    var at: usize = 0;
    while (at < payload.len) {
        const part = payload[at..][0..@min(chunk.len, payload.len - at)];
        for (part, chunk[0..part.len], 0..) |byte, *out, i| out.* = byte ^ mask[i % 4];
        try w.writeAll(chunk[0..part.len]);
        at += part.len;
    }
}

fn elapsed_ns(io: Io, start: Io.Timestamp) u64 {
    return @intCast(@max(0, start.untilNow(io, .awake).toNanoseconds()));
}

// =============================================================================
// Local mock RFC 6455 WebSocket server tests
// =============================================================================

const testing = std.testing;

const MockWsServer = struct {
    gpa: Allocator,
    io: Io,
    listener: Io.net.Server,
    port: u16,
    mode: Mode,
    received: std.ArrayList([]u8) = .empty,
    connections: std.atomic.Value(u32) = .init(0),
    thread: ?std.Thread = null,

    const Mode = enum {
        /// Persistent multi-turn WS: turn 1 -> resp_1, turn 2 -> resp_2, turn 3 -> resp_3.
        multi_turn,
        /// Prewarm (generate=false -> resp_warm) followed by turn 1 chaining resp_warm.
        prewarm_then_turn,
        /// First chained turn fails with previous_response_not_found;
        /// retry without prev_id succeeds.
        prev_not_found_recovery,
        /// Returns HTTP 426 Upgrade Required on GET upgrade, then HTTP 200 SSE on POST fallback.
        http_426_fallback,
    };

    fn start(gpa: Allocator, io: Io, mode: Mode) !*MockWsServer {
        const self = try gpa.create(MockWsServer);
        errdefer gpa.destroy(self);
        const addr = Io.net.IpAddress.parseIp4("127.0.0.1", 0) catch unreachable;
        const listener = try addr.listen(io, .{ .reuse_address = true });
        self.* = .{
            .gpa = gpa,
            .io = io,
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .mode = mode,
        };
        self.thread = try std.Thread.spawn(.{}, serve, .{self});
        return self;
    }

    fn stop(self: *MockWsServer) void {
        self.listener.deinit(self.io);
        if (self.thread) |t| t.join();
        for (self.received.items) |item| self.gpa.free(item);
        self.received.deinit(self.gpa);
        self.gpa.destroy(self);
    }

    fn serve(self: *MockWsServer) void {
        const expected_conns: u32 = if (self.mode == .http_426_fallback) 2 else 1;
        var handled: u32 = 0;
        while (handled < expected_conns) : (handled += 1) {
            var stream = self.listener.accept(self.io) catch return;
            defer stream.close(self.io);
            _ = self.connections.fetchAdd(1, .acq_rel);
            self.handle_conn(&stream) catch return;
        }
    }

    fn handle_conn(self: *MockWsServer, stream: *Io.net.Stream) !void {
        var rbuf: [8192]u8 = undefined;
        var wbuf: [8192]u8 = undefined;
        var sr = stream.reader(self.io, &rbuf);
        var sw = stream.writer(self.io, &wbuf);
        const reader = &sr.interface;
        const writer = &sw.interface;

        // Read HTTP request head.
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(self.gpa);
        while (head.items.len < 8192) {
            const b = reader.takeByte() catch return;
            try head.append(self.gpa, b);
            if (head.items.len >= 4 and
                std.mem.eql(u8, head.items[head.items.len - 4 ..], "\r\n\r\n")) break;
        }

        if (std.mem.startsWith(u8, head.items, "POST ")) {
            // HTTP SSE fallback after 426.
            var content_len: usize = 0;
            var it = std.mem.splitSequence(u8, head.items, "\r\n");
            while (it.next()) |ln| {
                if (std.ascii.startsWithIgnoreCase(ln, "content-length:")) {
                    content_len = std.fmt.parseUnsigned(
                        usize,
                        std.mem.trim(u8, ln["content-length:".len..], " \t"),
                        10,
                    ) catch 0;
                }
            }
            const body = try self.gpa.alloc(u8, content_len);
            errdefer self.gpa.free(body);
            try reader.readSliceAll(body);
            try self.received.append(self.gpa, body);

            const sse =
                "data: {\"type\":\"response.output_text.delta\",\"delta\":\"from-http\"}\n\n" ++
                "data: {\"type\":\"response.completed\",\"response\":" ++
                "{\"id\":\"resp_http\",\"status\":\"completed\"," ++
                "\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}}\n\n";
            try writer.print(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\n" ++
                    "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ sse.len, sse },
            );
            try writer.flush();
            return;
        }

        if (self.mode == .http_426_fallback) {
            const msg = "Upgrade Required";
            try writer.print(
                "HTTP/1.1 426 Upgrade Required\r\n" ++
                    "Content-Length: {d}\r\nConnection: close\r\n\r\n{s}",
                .{ msg.len, msg },
            );
            try writer.flush();
            return;
        }

        // Extract Sec-WebSocket-Key and reply HTTP 101.
        var key: [KEY_TEXT_BYTES]u8 = undefined;
        var found_key = false;
        var it = std.mem.splitSequence(u8, head.items, "\r\n");
        while (it.next()) |ln| {
            if (std.ascii.startsWithIgnoreCase(ln, "sec-websocket-key:")) {
                const v = std.mem.trim(u8, ln["sec-websocket-key:".len..], " \t");
                if (v.len == KEY_TEXT_BYTES) {
                    @memcpy(&key, v);
                    found_key = true;
                }
            }
        }
        if (!found_key) return;
        const accept = accept_of(&key);
        try writer.print(
            "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n" ++
                "Sec-WebSocket-Accept: {s}\r\nx-openai-routing-key: sticky-42\r\n\r\n",
            .{accept},
        );
        try writer.flush();

        // Loop reading client masked frames until close.
        var turn: u32 = 0;
        while (turn < 8) {
            const b = reader.takeArray(2) catch return;
            const opcode = b[0] & 0x0f;
            const masked = (b[1] & 0x80) != 0;
            var len: u64 = b[1] & 0x7f;
            if (len == 126) {
                len = try reader.takeInt(u16, .big);
            } else if (len == 127) {
                len = try reader.takeInt(u64, .big);
            }
            var mask: [4]u8 = .{ 0, 0, 0, 0 };
            if (masked) mask = (try reader.takeArray(4)).*;
            const payload = try self.gpa.alloc(u8, @intCast(len));
            errdefer self.gpa.free(payload);
            try reader.readSliceAll(payload);
            if (masked) for (payload, 0..) |*byte, i| {
                byte.* ^= mask[i % 4];
            };
            if (opcode == 0x8) {
                self.gpa.free(payload);
                try write_server_frame(writer, 0x8, &CLOSE_NORMAL);
                try writer.flush();
                return;
            }
            if (opcode != 0x1) {
                self.gpa.free(payload);
                continue;
            }
            try self.received.append(self.gpa, payload);
            turn += 1;

            if (self.mode == .prewarm_then_turn and turn == 1) {
                try write_server_frame(
                    writer,
                    0x1,
                    "{\"type\":\"response.completed\"," ++
                        "\"response\":{\"id\":\"resp_warm\",\"status\":\"completed\"}}",
                );
                try writer.flush();
                continue;
            }

            if (self.mode == .prev_not_found_recovery and turn == 2) {
                try write_server_frame(
                    writer,
                    0x1,
                    "{\"type\":\"error\",\"status\":400,\"error\":" ++
                        "{\"type\":\"invalid_request_error\"," ++
                        "\"code\":\"previous_response_not_found\",\"message\":\"not found\"}}",
                );
                try writer.flush();
                continue;
            }

            var id_buf: [32]u8 = undefined;
            const resp_id = std.fmt.bufPrint(&id_buf, "resp_{d}", .{turn}) catch "resp_x";
            var ev1_buf: [128]u8 = undefined;
            const ev1 = std.fmt.bufPrint(
                &ev1_buf,
                "{{\"type\":\"response.output_text.delta\",\"delta\":\"turn-{d}\"}}",
                .{turn},
            ) catch unreachable;
            var ev2_buf: [256]u8 = undefined;
            const ev2 = std.fmt.bufPrint(
                &ev2_buf,
                "{{\"type\":\"response.completed\",\"response\":" ++
                    "{{\"id\":\"{s}\",\"status\":\"completed\"," ++
                    "\"usage\":{{\"input_tokens\":10,\"output_tokens\":3}}}}}}",
                .{resp_id},
            ) catch unreachable;
            try write_server_frame(writer, 0x1, ev1);
            try write_server_frame(writer, 0x1, ev2);
            try writer.flush();
        }
    }
};

fn write_server_frame(w: *Io.Writer, opcode: u8, payload: []const u8) !void {
    try w.writeByte(0x80 | opcode);
    if (payload.len < 126) {
        try w.writeByte(@intCast(payload.len));
    } else {
        try w.writeByte(126);
        try w.writeInt(u16, @intCast(payload.len), .big);
    }
    try w.writeAll(payload);
}

const TestCollector = struct {
    text: std.ArrayList(u8) = .empty,
    gpa: Allocator,
    oom: bool = false,

    fn sink(self: *TestCollector) transport.Sink {
        return .{ .context = self, .function = take };
    }

    fn take(ctx: *anyopaque, ev: Event) void {
        const self: *TestCollector = @ptrCast(@alignCast(ctx));
        if (ev == .text_delta) {
            self.text.appendSlice(self.gpa, ev.text_delta) catch {
                self.oom = true;
            };
        }
    }
};

test "responses_ws: persistent socket chains previous_response_id and resets on fold" {
    const gpa = testing.allocator;
    const io = testing.io;
    const srv = try MockWsServer.start(gpa, io, .multi_turn);
    defer srv.stop();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var abort: transport.Abort = .{};
    var session: Session = .{};
    defer session.close(&client, io);

    var base_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{srv.port});
    const desc: Descriptor = .{
        .id = "openai",
        .base_url = base_url,
        .auth = .bearer,
        .wire = .responses,
        .flags = .{ .responses_websocket = true },
    };

    // Turn 1: full input, no previous_response_id, no "stream".
    const msgs1 = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = "first question" }} }};
    const req1: Request = .{ .model = "gpt-6.3-astra", .messages = &msgs1, .cache_key = "sess_1" };
    var col1: TestCollector = .{ .gpa = gpa };
    defer col1.text.deinit(gpa);
    const out1 = try call_turn(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &req1,
        &desc,
        .{ .secret = "k" },
        .empty,
        &abort,
        .{},
        col1.sink(),
        null,
    );
    try testing.expect(!out1.failed);
    try testing.expectEqualStrings("turn-1", col1.text.items);
    try testing.expectEqualStrings("resp_1", session.previous_response_id());
    try testing.expectEqualStrings("sticky-42", session.sticky_val_buf[0..session.sticky_val_len]);

    // Turn 2: appends assistant + user -> sends ONLY new messages +
    // previous_response_id:"resp_1" over SAME socket!
    const msgs2 = [_]types.Message{
        msgs1[0],
        .{ .role = .assistant, .blocks = &.{.{ .text = "turn-1" }} },
        .{ .role = .user, .blocks = &.{.{ .text = "second question" }} },
    };
    const req2: Request = .{ .model = "gpt-6.3-astra", .messages = &msgs2, .cache_key = "sess_1" };
    var col2: TestCollector = .{ .gpa = gpa };
    defer col2.text.deinit(gpa);
    const out2 = try call_turn(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &req2,
        &desc,
        .{ .secret = "k" },
        .empty,
        &abort,
        .{},
        col2.sink(),
        null,
    );
    try testing.expect(!out2.failed);
    try testing.expectEqualStrings("turn-2", col2.text.items);
    try testing.expectEqualStrings("resp_2", session.previous_response_id());

    // Turn 3: simulate fold (message 0 changed) -> drops previous_response_id and sends full input!
    const msgs3 = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = "folded summary" }} }};
    const req3: Request = .{ .model = "gpt-6.3-astra", .messages = &msgs3, .cache_key = "sess_1" };
    var col3: TestCollector = .{ .gpa = gpa };
    defer col3.text.deinit(gpa);
    const out3 = try call_turn(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &req3,
        &desc,
        .{ .secret = "k" },
        .empty,
        &abort,
        .{},
        col3.sink(),
        null,
    );
    try testing.expect(!out3.failed);
    try testing.expectEqualStrings("turn-3", col3.text.items);

    session.close(&client, io);
    try testing.expectEqual(@as(u32, 1), srv.connections.load(.acquire));
    try testing.expectEqual(@as(usize, 3), srv.received.items.len);
    // Verify wire payloads:
    try testing.expect(
        std.mem.find(u8, srv.received.items[0], "\"type\":\"response.create\"") != null,
    );
    try testing.expect(std.mem.find(u8, srv.received.items[0], "\"stream\"") == null);
    try testing.expect(std.mem.find(u8, srv.received.items[0], "previous_response_id") == null);
    try testing.expect(
        std.mem.find(u8, srv.received.items[1], "\"previous_response_id\":\"resp_1\"") != null,
    );
    try testing.expect(std.mem.find(u8, srv.received.items[1], "first question") == null);
    try testing.expect(std.mem.find(u8, srv.received.items[1], "turn-1") == null);
    try testing.expect(std.mem.find(u8, srv.received.items[1], "second question") != null);
    try testing.expect(std.mem.find(u8, srv.received.items[2], "previous_response_id") == null);
    try testing.expect(std.mem.find(u8, srv.received.items[2], "folded summary") != null);
}

test "responses_ws: prewarm generate=false chains into turn 1" {
    const gpa = testing.allocator;
    const io = testing.io;
    const srv = try MockWsServer.start(gpa, io, .prewarm_then_turn);
    defer srv.stop();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var abort: transport.Abort = .{};
    var session: Session = .{};
    defer session.close(&client, io);

    var base_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{srv.port});
    const desc: Descriptor = .{
        .id = "openai",
        .base_url = base_url,
        .auth = .bearer,
        .wire = .responses,
        .flags = .{ .responses_websocket = true },
    };

    const warm_req: Request = .{
        .model = "gpt-6.3-astra",
        .system = .{ .head = "System." },
        .cache_key = "s_warm",
    };
    try prewarm(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &warm_req,
        &desc,
        .{ .secret = "k" },
        &abort,
        null,
    );
    try testing.expectEqualStrings("resp_warm", session.previous_response_id());

    const msgs = [_]types.Message{
        .{ .role = .user, .blocks = &.{.{ .text = "hello after warmup" }} },
    };
    const req1: Request = .{
        .model = "gpt-6.3-astra",
        .system = .{ .head = "System." },
        .messages = &msgs,
        .cache_key = "s_warm",
    };
    var col: TestCollector = .{ .gpa = gpa };
    defer col.text.deinit(gpa);
    const out = try call_turn(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &req1,
        &desc,
        .{ .secret = "k" },
        .empty,
        &abort,
        .{},
        col.sink(),
        null,
    );
    try testing.expect(!out.failed);
    session.close(&client, io);

    try testing.expectEqual(@as(usize, 2), srv.received.items.len);
    try testing.expect(std.mem.find(u8, srv.received.items[0], "\"generate\":false") != null);
    try testing.expect(
        std.mem.find(u8, srv.received.items[1], "\"previous_response_id\":\"resp_warm\"") != null,
    );
    try testing.expect(std.mem.find(u8, srv.received.items[1], "hello after warmup") != null);
}

test "responses_ws: previous_response_not_found resets chain and replays full input" {
    const gpa = testing.allocator;
    const io = testing.io;
    const srv = try MockWsServer.start(gpa, io, .prev_not_found_recovery);
    defer srv.stop();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var abort: transport.Abort = .{};
    var session: Session = .{};
    defer session.close(&client, io);

    var base_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{srv.port});
    const desc: Descriptor = .{
        .id = "openai",
        .base_url = base_url,
        .auth = .bearer,
        .wire = .responses,
        .flags = .{ .responses_websocket = true },
    };

    const msgs1 = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = "msg-1" }} }};
    const req1: Request = .{ .model = "gpt-6.3-astra", .messages = &msgs1, .cache_key = "s_rec" };
    var col1: TestCollector = .{ .gpa = gpa };
    defer col1.text.deinit(gpa);
    _ = try call_turn(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &req1,
        &desc,
        .{ .secret = "k" },
        .empty,
        &abort,
        .{},
        col1.sink(),
        null,
    );

    const msgs2 = [_]types.Message{
        msgs1[0],
        .{ .role = .user, .blocks = &.{.{ .text = "msg-2" }} },
    };
    const req2: Request = .{ .model = "gpt-6.3-astra", .messages = &msgs2, .cache_key = "s_rec" };
    var col2: TestCollector = .{ .gpa = gpa };
    defer col2.text.deinit(gpa);
    const out2 = try call_turn(
        &session,
        &client,
        &detached,
        &lookups,
        gpa,
        &req2,
        &desc,
        .{ .secret = "k" },
        .empty,
        &abort,
        .{},
        col2.sink(),
        null,
    );
    try testing.expect(!out2.failed);
    try testing.expectEqualStrings("turn-3", col2.text.items);
    session.close(&client, io);

    try testing.expectEqual(@as(usize, 3), srv.received.items.len);
    try testing.expect(
        std.mem.find(u8, srv.received.items[1], "\"previous_response_id\":\"resp_1\"") != null,
    );
    try testing.expect(std.mem.find(u8, srv.received.items[2], "previous_response_id") == null);
    try testing.expect(std.mem.find(u8, srv.received.items[2], "msg-1") != null);
    try testing.expect(std.mem.find(u8, srv.received.items[2], "msg-2") != null);
}

test "responses_ws: HTTP 426 Upgrade Required falls back cleanly to HTTP SSE in transport.call" {
    const gpa = testing.allocator;
    const io = testing.io;
    const srv = try MockWsServer.start(gpa, io, .http_426_fallback);
    defer srv.stop();

    var client: std.http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    var detached: Io.Group = .init;
    defer detached.cancel(io);
    var lookups: transport.Lookups = .{};
    var abort: transport.Abort = .{};
    var session: Session = .{};
    defer session.close(&client, io);

    var base_buf: [64]u8 = undefined;
    const base_url = try std.fmt.bufPrint(&base_buf, "http://127.0.0.1:{d}/v1", .{srv.port});
    const desc: Descriptor = .{
        .id = "openai",
        .base_url = base_url,
        .auth = .bearer,
        .wire = .responses,
        .flags = .{ .responses_websocket = true },
    };

    const msgs = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .text = "fallback test" }} }};
    const req: Request = .{ .model = "gpt-6.3-astra", .messages = &msgs, .cache_key = "s_426" };
    var col: TestCollector = .{ .gpa = gpa };
    defer col.text.deinit(gpa);

    const out = try transport.call(
        &client,
        &detached,
        &lookups,
        gpa,
        &req,
        &desc,
        .{ .secret = "k" },
        &abort,
        col.sink(),
        .{ .responses_ws = &session },
    );
    try testing.expect(!out.failed);
    try testing.expect(session.fallback_http);
    try testing.expectEqualStrings("from-http", col.text.items);
}

test "responses_ws prefix_digest: changes when image label, media_type, or data changes" {
    const p1 = [_]types.ResultPart{
        .{ .text = "ok" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA", .label = "REF" } },
    };
    const p2 = [_]types.ResultPart{
        .{ .text = "ok" },
        .{ .image = .{ .media_type = "image/png", .data = "AAAA", .label = "ACTUAL" } },
    };
    const p3 = [_]types.ResultPart{
        .{ .text = "ok" },
        .{ .image = .{ .media_type = "image/jpeg", .data = "AAAA", .label = "REF" } },
    };
    const m1 = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = &p1 } }} }};
    const m2 = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = &p2 } }} }};
    const m3 = [_]types.Message{.{ .role = .user, .blocks = &.{.{ .tool_result = .{ .call_id = "c1", .parts = &p3 } }} }};
    const r1: Request = .{ .model = "gpt-6.3-astra", .messages = &m1 };
    const r2: Request = .{ .model = "gpt-6.3-astra", .messages = &m2 };
    const r3: Request = .{ .model = "gpt-6.3-astra", .messages = &m3 };
    try testing.expect(prefix_digest(&r1, 1) != prefix_digest(&r2, 1));
    try testing.expect(prefix_digest(&r1, 1) != prefix_digest(&r3, 1));
}
