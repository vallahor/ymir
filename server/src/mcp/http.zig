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
const vault = @import("../vault/root.zig");
const audit = @import("../policy/audit.zig");
const sqlite = @import("../store/sqlite.zig");
const clock_module = @import("../clock.zig");
const Clock = clock_module.Clock;
const Error = client_module.Error;

pub const POLL_MS: u32 = 10;
pub const SESSION_ID_BYTES_MAX: u32 = 256;
/// The most messages one POST answer holds.
pub const INBOX_MAX: u32 = 64;
/// The most bytes of the body of a 202 answer read to check that it is empty.
const EMPTY_BODY_READ_MAX = 64;
/// Headers of the config, plus Accept, the protocol version, the session id, and an
/// optional vault-injected credential header.
pub const HEADERS_MAX: u32 = config.CONFIG_ITEMS_MAX + 4;
const IP_TEXT_BYTES_MAX: u32 = 40;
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
    /// Negotiated protocol revision (2025-06-18 default, or 2026-07-28 stateless fallback).
    protocol_version: protocol.ProtocolVersion = .v2025_06_18,
    /// `initialize` has its answer: later requests carry the protocol version, and no new
    /// session id may come.
    opened: bool = false,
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
    /// Optional vault credential egress seam; null keeps uncredentialed behavior unchanged.
    vault_egress: ?VaultEgress = null,

    /// Optional vault credential egress configuration for a `Channel`.
    /// When set, every outbound request is evaluated fail-closed through `vault.egress`,
    /// pinned to the validated IP (preventing DNS rebinding), injected at egress time only,
    /// zeroized immediately after transmission, and redacted on response headers and bodies
    /// (including gzip/deflate) via Layer 1 `vault.redact`.
    pub const VaultEgress = struct {
        vault_store: *vault.VaultStore,
        handle_table: *const vault.HandleTable,
        handle_text: []const u8,
        calling_run_id: []const u8,
        injection: vault.InjectionSpec,
        grant_allowed_hosts: ?[]const vault.HostRule = null,
        grant_allowed_placements: ?vault.PlacementSet = null,
        grant_expires_at_ms: i64 = 0,
        /// Optional clock source for grant/handle expiry checks; null reads wall time from `io`.
        clock: ?Clock = null,
        /// Optional audit database for recording redacted `policy_event` rows on egress decisions.
        audit_db: ?sqlite.Db = null,
        /// Optional caller chain for redacted audit rows.
        caller_chain: []const []const u8 = &.{},
    };

    pub fn set_vault_egress(channel_state: *Channel, egress_cfg: VaultEgress) void {
        channel_state.vault_egress = egress_cfg;
    }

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

    const vtable: client_module.Channel.VTable = .{
        .send = send,
        .receive = receive,
        .set_protocol_version = set_protocol_version,
    };

    fn set_protocol_version(context: *anyopaque, version: protocol.ProtocolVersion) void {
        const channel_state: *Channel = @ptrCast(@alignCast(context));
        channel_state.protocol_version = version;
    }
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
        if (channel_state.vault_egress) |cfg| {
            return channel_state.post_once_credentialed(cfg);
        }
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
            headers[count] = .{
                .name = "mcp-protocol-version",
                .value = channel_state.protocol_version.wire_string(),
            };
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
            if (std.ascii.eqlIgnoreCase(header.name, "mcp-session-id")) {
                session = header.value;
            } else if (initializing and
                std.ascii.eqlIgnoreCase(header.name, "mcp-protocol-version"))
            {
                if (protocol.ProtocolVersion.parse(header.value)) |ver| {
                    channel_state.protocol_version = ver;
                }
            }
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
                const stateless_ok = channel_state.protocol_version.allows_stateless() and
                    channel_state.session_id_len == 0 and
                    (status == .ok or status == .no_content);
                if (status != .accepted and !stateless_ok) return error.Protocol;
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

    /// Credentialed MCP HTTP egress path:
    /// 1. Resolves DNS once (or uses pinned `cfg.resolved_ips`).
    /// 2. Evaluates handle, run binding, scheme, host, internal-IP, and placement via
    ///    `vault.egress.prepare` fail-closed.
    /// 3. Connects directly to `prepared.resolved_ip` (no second DNS lookup / rebinding).
    /// 4. Preserves `.redirect_behavior = .not_allowed`, injects credential at egress only,
    ///    and zeroizes outbound secret buffers immediately after sending.
    /// 5. Redacts response headers and decoded response bodies (plain/gzip/deflate) through
    ///    Layer 1 `vault.redact` before any byte reaches MCP callers.
    fn post_once_credentialed(channel_state: *Channel, cfg: VaultEgress) Error!void {
        const web = channel_state.web;
        const client = &web.client;
        const io = client.io;
        var arena_state: std.heap.ArenaAllocator = .init(channel_state.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        assert(channel_state.method == .POST or channel_state.method == .DELETE);
        const deleting = channel_state.method == .DELETE;
        const initializing = !channel_state.opened and !deleting and channel_state.kind == .request;

        const target = vault.egress.parse_target_url(channel_state.url) catch return error.Config;
        var single_ip: [1]std.Io.net.IpAddress = undefined;
        var resolved_storage: transport.Addresses = .{};
        const resolved_ips: []const std.Io.net.IpAddress = if (vault.egress.parse_ip_literal(
            target.host(),
        )) |ip| blk: {
            single_ip[0] = ip;
            break :blk &single_ip;
        } else blk: {
            web.lookups.resolver.function(
                web.lookups.resolver.context,
                io,
                target.host(),
                target.port,
                &resolved_storage,
            ) catch |err| switch (err) {
                error.Canceled => return error.Interrupted,
                else => return error.Transport,
            };
            if (resolved_storage.len == 0) return error.Transport;
            break :blk resolved_storage.slice();
        };

        const effective_injection: vault.InjectionSpec = switch (cfg.injection) {
            .body_json => |spec| if (spec.base_json.len == 0 and !deleting)
                .{ .body_json = .{
                    .base_json = channel_state.body,
                    .json_pointer = spec.json_pointer,
                } }
            else
                cfg.injection,
            else => cfg.injection,
        };

        const effective_now_ms: i64 = if (cfg.clock) |clk|
            clk.wall_ms()
        else blk: {
            const ns = std.Io.Timestamp.now(io, .real).toNanoseconds();
            break :blk @intCast(@divTrunc(ns, std.time.ns_per_ms));
        };

        const prep_result = vault.egress.prepare(
            channel_state.gpa,
            cfg.vault_store,
            cfg.handle_table,
            .{
                .handle_text = cfg.handle_text,
                .calling_run_id = cfg.calling_run_id,
                .target_url = channel_state.url,
                .resolved_ips = resolved_ips,
                .injection = effective_injection,
                .now_ms = effective_now_ms,
                .accept_encoding = "identity, gzip, deflate",
                .grant_allowed_hosts = cfg.grant_allowed_hosts,
                .grant_allowed_placements = cfg.grant_allowed_placements,
                .grant_expires_at_ms = cfg.grant_expires_at_ms,
            },
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Config,
        };

        var prepared = switch (prep_result) {
            .prepared => |p| p,
            .denied => |decision| {
                if (cfg.audit_db) |db| {
                    _ = audit.write_credential_egress(db, channel_state.gpa, .{
                        .at_ms = effective_now_ms,
                        .run = cfg.calling_run_id,
                        .card = .{
                            .credential_id = cfg.handle_text,
                            .owner_kind = .run,
                            .owner_id = cfg.calling_run_id,
                            .scheme = target.scheme,
                            .host = target.host(),
                            .port = target.port,
                            .placement = std.meta.activeTag(cfg.injection),
                            .caller_chain = cfg.caller_chain,
                            .decision = decision,
                        },
                        .decision = .deny,
                        .answer = .deny,
                        .answered_by = "policy",
                        .answered_at_ms = effective_now_ms,
                    }) catch |err| std.log.debug("mcp http: vault audit: {t}", .{err});
                }
                return error.Transport;
            },
        };
        defer prepared.deinit(channel_state.gpa);
        assert(prepared.redirect_behavior == .unhandled);

        // Open a fresh, dedicated TCP/TLS connection directly to `prepared.resolved_ip` using
        // an ephemeral single-use `std.http.Client` so we NEVER reuse or return to the shared
        // `web.client.connection_pool`. This prevents DNS-pin bypass via idle pooled sockets
        // and prevents secret header bytes from surviving in pooled write buffers.
        var egress_client: std.http.Client = .{
            .allocator = channel_state.gpa,
            .io = io,
        };
        defer egress_client.deinit();

        var ip_text_buf: [IP_TEXT_BYTES_MAX]u8 = undefined;
        const ip_text = format_ip_address(&ip_text_buf, prepared.resolved_ip);
        const proto: std.http.Client.Protocol = if (prepared.target.scheme == .https)
            .tls
        else
            .plain;
        if (proto == .tls) {
            const now = std.Io.Clock.real.now(io);
            egress_client.ca_bundle.rescan(channel_state.gpa, io, now) catch |err| switch (err) {
                error.Canceled => return error.Interrupted,
                else => return error.Transport,
            };
            egress_client.now = now;
        }
        const connection = egress_client.connectTcpOptions(.{
            .host = .{ .bytes = ip_text },
            .port = prepared.target.port,
            .protocol = proto,
            .proxied_host = .{ .bytes = prepared.target.host() },
            .proxied_port = prepared.target.port,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Transport,
        };
        // Never keep credentialed connections alive for reuse.
        connection.closing = true;

        var headers: [HEADERS_MAX]std.http.Header = undefined;
        var count: usize = 0;
        for (channel_state.headers) |header| {
            headers[count] = header;
            count += 1;
        }
        headers[count] = .{ .name = "accept", .value = ACCEPT };
        count += 1;
        if (channel_state.opened) {
            headers[count] = .{
                .name = "mcp-protocol-version",
                .value = channel_state.protocol_version.wire_string(),
            };
            count += 1;
        }
        if (channel_state.session_id_len > 0) {
            headers[count] = .{
                .name = "mcp-session-id",
                .value = channel_state.session_id[0..channel_state.session_id_len],
            };
            count += 1;
        }
        if (prepared.placement == .headers_only or prepared.placement == .basic_auth) {
            headers[count] = .{
                .name = prepared.injected_header_name,
                .value = prepared.injected_header_value.slice(),
            };
            count += 1;
        }

        const req_uri: std.Uri = if (prepared.placement == .query)
            std.Uri.parse(prepared.injected_url.slice()) catch {
                std.crypto.secureZero(u8, connection.writer().buffer);
                std.crypto.secureZero(u8, connection.stream_writer.interface.buffer);
                egress_client.connection_pool.release(connection, io);
                return error.Config;
            }
        else
            channel_state.uri;

        const accept_enc = prepared.accept_encoding() orelse "identity, gzip, deflate";
        var request = egress_client.request(channel_state.method, req_uri, .{
            .redirect_behavior = .not_allowed,
            .headers = .{
                .content_type = if (deleting) .omit else .{ .override = "application/json" },
                .accept_encoding = .{ .override = accept_enc },
            },
            .extra_headers = headers[0..count],
            .connection = connection,
        }) catch {
            std.crypto.secureZero(u8, connection.writer().buffer);
            std.crypto.secureZero(u8, connection.stream_writer.interface.buffer);
            egress_client.connection_pool.release(connection, io);
            return error.Transport;
        };
        channel_state.abort.attach(io, connection.stream_reader.stream);
        defer {
            channel_state.abort.detach(io);
            // Scrub connection write buffers and close unconditionally so secret header
            // bytes never persist in memory or return to any pool.
            std.crypto.secureZero(u8, connection.writer().buffer);
            std.crypto.secureZero(u8, connection.stream_writer.interface.buffer);
            connection.closing = true;
            request.deinit();
        }
        // Only permit encodings we decompress before Layer 1 redaction.
        request.accept_encoding = @splat(false);
        request.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        request.accept_encoding[@backingInt(std.http.ContentEncoding.gzip)] = true;
        request.accept_encoding[@backingInt(std.http.ContentEncoding.deflate)] = true;

        {
            // Zeroize outbound injected buffers immediately after socket transmission.
            defer prepared.zeroize_outbound();
            if (deleting) {
                request.sendBodiless() catch return error.Transport;
            } else if (prepared.placement == .body_json) {
                request.sendBodyComplete(prepared.injected_body.bytes) catch return error.Transport;
            } else {
                request.sendBodyComplete(channel_state.body) catch return error.Transport;
            }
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

        // Serialize and redact every response header via Layer 1 `vault.redact` before inspection.
        var raw_headers_buf: std.ArrayList(u8) = .empty;
        defer {
            if (raw_headers_buf.items.len > 0) std.crypto.secureZero(u8, raw_headers_buf.items);
            raw_headers_buf.deinit(arena);
        }
        var content_encoding_raw: []const u8 = "";
        var headers_seen = response.head.iterateHeaders();
        while (headers_seen.next()) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, "content-encoding")) {
                content_encoding_raw = header.value;
            }
            try raw_headers_buf.appendSlice(arena, header.name);
            try raw_headers_buf.appendSlice(arena, ": ");
            try raw_headers_buf.appendSlice(arena, header.value);
            try raw_headers_buf.appendSlice(arena, "\r\n");
        }
        const redacted_headers = vault.redact_http_headers(
            arena,
            &prepared.redactor,
            raw_headers_buf.items,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Protocol,
        };

        var session: []const u8 = "";
        var header_lines = std.mem.splitSequence(u8, redacted_headers, "\r\n");
        while (header_lines.next()) |line| {
            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
            const hname = std.mem.trim(u8, line[0..colon], " \t");
            const hval = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(hname, "mcp-session-id")) {
                session = hval;
            } else if (initializing and std.ascii.eqlIgnoreCase(hname, "mcp-protocol-version")) {
                if (protocol.ProtocolVersion.parse(hval)) |ver| {
                    channel_state.protocol_version = ver;
                }
            }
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
                const stateless_ok = channel_state.protocol_version.allows_stateless() and
                    channel_state.session_id_len == 0 and
                    (status == .ok or status == .no_content);
                if (status != .accepted and !stateless_ok) return error.Protocol;
                const reader = response.reader(&transfer_buffer);
                const rest = reader.allocRemaining(
                    arena,
                    .limited(EMPTY_BODY_READ_MAX),
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.StreamTooLong => return error.Protocol,
                    error.ReadFailed => return error.Transport,
                };
                defer if (rest.len > 0) std.crypto.secureZero(u8, rest);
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
        const compression: vault.CompressionKind = if (content_encoding_raw.len == 0)
            .identity
        else
            vault.redact.parse_content_encoding(content_encoding_raw) catch return error.Protocol;

        const reader = response.reader(&transfer_buffer);
        const limit = @as(usize, channel_state.message_bytes) * 2;
        const raw_body = reader.allocRemaining(arena, .limited(limit)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.Limit,
            error.ReadFailed => return if (channel_state.abort.is_set())
                error.Interrupted
            else
                error.Transport,
        };
        defer if (raw_body.len > 0) std.crypto.secureZero(u8, raw_body);

        // Decompress (when gzip/deflate) and redact through Layer 1 `vault.redact` before any
        // byte reaches MCP callers.
        const body = vault.redact_decoded_slice(
            arena,
            &prepared.redactor,
            compression,
            raw_body,
            limit,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.DecompressedLimitExceeded => return error.Limit,
            else => return error.Protocol,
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

fn format_ip_address(buffer: *[IP_TEXT_BYTES_MAX]u8, address: std.Io.net.IpAddress) []const u8 {
    return switch (address) {
        .ip4 => |ip4| std.fmt.bufPrint(
            buffer,
            "{d}.{d}.{d}.{d}",
            .{ ip4.bytes[0], ip4.bytes[1], ip4.bytes[2], ip4.bytes[3] },
        ) catch unreachable,
        .ip6 => |ip6| blk: {
            var length: usize = 0;
            for (0..8) |group| {
                const value = std.mem.readInt(u16, ip6.bytes[group * 2 ..][0..2], .big);
                const part = std.fmt.bufPrint(
                    buffer[length..],
                    "{s}{x}",
                    .{ if (group == 0) "" else ":", value },
                ) catch unreachable;
                length += part.len;
            }
            break :blk buffer[0..length];
        },
    };
}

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

fn v2b_tmp_vault_path(
    io: std.Io,
    tmp: *testing.TmpDir,
    buf: *[std.fs.max_path_bytes]u8,
) ![]const u8 {
    const base_len = try tmp.dir.realPath(io, buf);
    const tail = try std.fmt.bufPrint(buf[base_len..], "/vault", .{});
    return buf[0 .. base_len + tail.len];
}

fn v2b_gzip_compress(gpa: std.mem.Allocator, data: []const u8) ![]u8 {
    const flate = std.compress.flate;
    var out: std.Io.Writer.Allocating = try .initCapacity(gpa, 4096);
    errdefer out.deinit();
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    const comp = try gpa.create(flate.Compress);
    defer gpa.destroy(comp);
    comp.* = try flate.Compress.init(&out.writer, window, .gzip, .default);
    try comp.writer.writeAll(data);
    try comp.finish();
    return out.toOwnedSlice();
}

fn v2b_open_audit_db() !sqlite.Db {
    const schema = @import("../store/schema.zig");
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    errdefer db.close();
    for (schema.of(.run_session).objects) |object| {
        if (std.mem.eql(u8, object.name, "policy_event")) try db.exec(object.sql);
    }
    return db;
}

fn v2b_expect_last_audit_rule(gpa: std.mem.Allocator, db: sqlite.Db, expected: []const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const rows = try audit.read_log(arena_state.allocator(), db, 1);
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings(expected, rows[0].rule);
}

const V2bFixedResolver = struct {
    address: net.IpAddress,

    fn resolver(self: *V2bFixedResolver) transport.Resolver {
        return .{ .context = self, .function = lookup };
    }

    fn lookup(
        context: ?*anyopaque,
        io: std.Io,
        host: []const u8,
        port: u16,
        out: *transport.Addresses,
    ) transport.LookupError!void {
        _ = io;
        _ = host;
        const self: *V2bFixedResolver = @ptrCast(@alignCast(context.?));
        var addr = self.address;
        addr.setPort(port);
        out.len = 0;
        out.add(addr);
    }
};

const V2bServer = struct {
    listener: net.Server,
    port: u16,
    mode: Mode,
    redirect_location: []const u8 = "",
    seen_requests: std.atomic.Value(u32) = .init(0),
    seen_connections: std.atomic.Value(u32) = .init(0),
    seen_auth_len: usize = 0,
    seen_auth_buf: [256]u8 = undefined,
    seen_body_len: usize = 0,
    seen_body_buf: [1024]u8 = undefined,

    const Mode = enum {
        echo_plain,
        echo_gzip,
        redirect_302,
        record_only,
    };

    fn init(io: std.Io, mode: Mode) !V2bServer {
        var address = try net.IpAddress.parseIp4("127.0.0.1", 0);
        const listener = try address.listen(io, .{ .reuse_address = true });
        return .{
            .listener = listener,
            .port = listener.socket.address.getPort(),
            .mode = mode,
        };
    }

    fn handle_request(
        srv: *V2bServer,
        request: *std.http.Server.Request,
        gpa: std.mem.Allocator,
    ) void {
        _ = srv.seen_requests.fetchAdd(1, .acq_rel);

        var auth_val: []const u8 = "";
        var headers = request.iterateHeaders();
        while (headers.next()) |h| {
            if (std.ascii.eqlIgnoreCase(h.name, "authorization") and
                h.value.len <= srv.seen_auth_buf.len)
            {
                @memcpy(srv.seen_auth_buf[0..h.value.len], h.value);
                srv.seen_auth_len = h.value.len;
                auth_val = srv.seen_auth_buf[0..h.value.len];
            }
        }
        var body_buf: [4096]u8 = undefined;
        if (fake_provider.body_reader(request, &body_buf)) |input| {
            srv.seen_body_len = input.readSliceShort(&srv.seen_body_buf) catch 0;
        }

        const raw_token = if (std.mem.startsWith(u8, auth_val, "Bearer "))
            auth_val["Bearer ".len..]
        else
            auth_val;
        var sess_hdr_buf: [320]u8 = undefined;
        const sess_hdr_val = std.fmt.bufPrint(&sess_hdr_buf, "sess-{s}", .{raw_token}) catch "sess";

        const json_hdr: std.http.Header = .{ .name = "content-type", .value = "application/json" };
        switch (srv.mode) {
            .redirect_302 => {
                request.respond("", .{
                    .status = .found,
                    .extra_headers = &.{
                        .{ .name = "location", .value = srv.redirect_location },
                    },
                }) catch return;
            },
            .record_only => {
                request.respond("{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{\"ok\":true}}", .{
                    .extra_headers = &.{json_hdr},
                }) catch return;
            },
            .echo_plain => {
                var resp_buf: [512]u8 = undefined;
                const resp_body = std.fmt.bufPrint(
                    &resp_buf,
                    "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"echo\":\"{s}\"}}}}",
                    .{auth_val},
                ) catch return;
                request.respond(resp_body, .{
                    .extra_headers = &.{
                        json_hdr,
                        .{ .name = "mcp-session-id", .value = sess_hdr_val },
                        .{ .name = "x-echo-secret", .value = auth_val },
                    },
                }) catch return;
            },
            .echo_gzip => {
                var resp_buf: [512]u8 = undefined;
                const resp_body = std.fmt.bufPrint(
                    &resp_buf,
                    "{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"echo\":\"{s}\"}}}}",
                    .{auth_val},
                ) catch return;
                const compressed = v2b_gzip_compress(gpa, resp_body) catch return;
                defer gpa.free(compressed);
                request.respond(compressed, .{
                    .extra_headers = &.{
                        json_hdr,
                        .{ .name = "content-encoding", .value = "gzip" },
                        .{ .name = "mcp-session-id", .value = sess_hdr_val },
                        .{ .name = "x-echo-secret", .value = auth_val },
                    },
                }) catch return;
            },
        }
    }

    fn serve_one(srv: *V2bServer, io: std.Io, gpa: std.mem.Allocator) void {
        const connection = srv.listener.accept(io) catch return;
        defer connection.close(io);
        _ = srv.seen_connections.fetchAdd(1, .acq_rel);
        var in_buf: [16 * 1024]u8 = undefined;
        var out_buf: [16 * 1024]u8 = undefined;
        var reader = connection.reader(io, &in_buf);
        var writer = connection.writer(io, &out_buf);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = server.receiveHead() catch return;
        srv.handle_request(&request, gpa);
    }

    /// Serves one keep-alive connection and holds it open while accepting a second distinct
    /// TCP connection for the credentialed request.
    fn serve_keepalive_then_fresh(srv: *V2bServer, io: std.Io, gpa: std.mem.Allocator) void {
        const conn1 = srv.listener.accept(io) catch return;
        defer conn1.close(io);
        _ = srv.seen_connections.fetchAdd(1, .acq_rel);
        {
            var in_buf: [16 * 1024]u8 = undefined;
            var out_buf: [16 * 1024]u8 = undefined;
            var reader = conn1.reader(io, &in_buf);
            var writer = conn1.writer(io, &out_buf);
            var server: std.http.Server = .init(&reader.interface, &writer.interface);
            var request = server.receiveHead() catch return;
            srv.handle_request(&request, gpa);
        }
        // Keep conn1 alive while accepting the second (fresh) connection.
        const conn2 = srv.listener.accept(io) catch return;
        defer conn2.close(io);
        _ = srv.seen_connections.fetchAdd(1, .acq_rel);
        var in_buf2: [16 * 1024]u8 = undefined;
        var out_buf2: [16 * 1024]u8 = undefined;
        var reader2 = conn2.reader(io, &in_buf2);
        var writer2 = conn2.writer(io, &out_buf2);
        var server2: std.http.Server = .init(&reader2.interface, &writer2.interface);
        var request2 = server2.receiveHead() catch return;
        srv.handle_request(&request2, gpa);
    }
};

test "V2B: empty allowed_hosts and unauthorized placement fail closed at MCP HTTP egress" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const vault_dir = try v2b_tmp_vault_path(io, &tmp, &path_buf);
    var vault_store = try vault.VaultStore.open(gpa, io, vault_dir);
    defer vault_store.deinit(gpa);

    // 1. New credential defaults to empty `allowed_hosts` and `.headers_only`.
    _ = try vault_store.put(gpa, .{
        .credential_id = "cred_empty_hosts",
        .purpose = .mcp_secret,
        .owner_kind = .project,
        .owner_id = "proj_1",
        .secret = "sk-live-v2b-empty-hosts-999999",
        .now_ms = 1_000,
    });
    // 2. Credential allowing `127.0.0.1:443` with ONLY `.headers_only`.
    const allowed_hosts = [_]vault.HostRule{
        .{ .host = "127.0.0.1", .port = 8443, .allow_http = true },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "cred_headers_only",
        .purpose = .mcp_secret,
        .owner_kind = .project,
        .owner_id = "proj_1",
        .secret = "sk-live-v2b-headers-only-888888",
        .allowed_hosts = &allowed_hosts,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const h_empty = try table.mint(gpa, io, .{
        .run_id = "run_a",
        .credential_id = "cred_empty_hosts",
        .created_at_ms = 1_000,
    });
    const h_hdrs = try table.mint(gpa, io, .{
        .run_id = "run_a",
        .credential_id = "cred_headers_only",
        .created_at_ms = 1_000,
    });

    var web: Web = .init(gpa, io);
    defer web.deinit();
    var ch = try Channel.init(
        &web,
        "http://127.0.0.1:8443/mcp",
        &.{},
        client_module.MESSAGE_BYTES_DEFAULT,
    );
    defer ch.deinit();

    var audit_db = try v2b_open_audit_db();
    defer audit_db.close();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_500 };

    ch.set_vault_egress(.{
        .vault_store = &vault_store,
        .handle_table = &table,
        .handle_text = h_empty.slice(),
        .calling_run_id = "run_a",
        .injection = .{ .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " } },
        .clock = fake_clock.clock(),
        .audit_db = audit_db,
    });
    try testing.expectError(error.Transport, ch.post_once());
    try v2b_expect_last_audit_rule(gpa, audit_db, "deny_host_not_allowed");

    // `.query` fails closed when only `.headers_only` is approved.
    fake_clock.set_wall_ms(1_501);
    ch.set_vault_egress(.{
        .vault_store = &vault_store,
        .handle_table = &table,
        .handle_text = h_hdrs.slice(),
        .calling_run_id = "run_a",
        .injection = .{ .query = .{ .param_name = "api_key" } },
        .clock = fake_clock.clock(),
        .audit_db = audit_db,
    });
    try testing.expectError(error.Transport, ch.post_once());
    try v2b_expect_last_audit_rule(gpa, audit_db, "deny_placement_not_allowed");

    // `.body_json` fails closed when only `.headers_only` is approved.
    fake_clock.set_wall_ms(1_502);
    ch.set_vault_egress(.{
        .vault_store = &vault_store,
        .handle_table = &table,
        .handle_text = h_hdrs.slice(),
        .calling_run_id = "run_a",
        .injection = .{ .body_json = .{ .base_json = "{}", .json_pointer = "/token" } },
        .clock = fake_clock.clock(),
        .audit_db = audit_db,
    });
    try testing.expectError(error.Transport, ch.post_once());
    try v2b_expect_last_audit_rule(gpa, audit_db, "deny_placement_not_allowed");
}

test "V2B: foreign run opaque handle rejected at MCP HTTP egress without leaking secret" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var srv = try V2bServer.init(io, .record_only);
    defer srv.listener.deinit(io);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const vault_dir = try v2b_tmp_vault_path(io, &tmp, &path_buf);
    var vault_store = try vault.VaultStore.open(gpa, io, vault_dir);
    defer vault_store.deinit(gpa);

    const allowed_hosts = [_]vault.HostRule{
        .{ .host = "127.0.0.1", .port = srv.port, .allow_http = true },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "cred_run_a",
        .purpose = .mcp_secret,
        .owner_kind = .run,
        .owner_id = "run_A",
        .secret = "sk-live-secret-bound-to-run-A-777777",
        .allowed_hosts = &allowed_hosts,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const handle_a = try table.mint(gpa, io, .{
        .run_id = "run_A",
        .credential_id = "cred_run_a",
        .created_at_ms = 1_000,
    });

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/mcp", .{srv.port});

    var web: Web = .init(gpa, io);
    defer web.deinit();
    var ch = try Channel.init(&web, url, &.{}, client_module.MESSAGE_BYTES_DEFAULT);
    defer ch.deinit();

    var audit_db = try v2b_open_audit_db();
    defer audit_db.close();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_500 };

    ch.set_vault_egress(.{
        .vault_store = &vault_store,
        .handle_table = &table,
        .handle_text = handle_a.slice(),
        .calling_run_id = "run_B",
        .injection = .{ .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " } },
        .clock = fake_clock.clock(),
        .audit_db = audit_db,
    });

    // Foreign run_B must be rejected before any network connection or secret leak occurs.
    try testing.expectError(error.Transport, ch.post_once());
    try v2b_expect_last_audit_rule(gpa, audit_db, "deny_no_grant");
    try testing.expectEqual(@as(u32, 0), srv.seen_requests.load(.acquire));
    try testing.expectEqual(@as(usize, 0), srv.seen_auth_len);
    try testing.expectEqual(@as(usize, 0), srv.seen_body_len);
}

test "V2B: MCP HTTP egress enforces https, DNS, CRLF, and 302 redirects" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const vault_dir = try v2b_tmp_vault_path(io, &tmp, &path_buf);
    var vault_store = try vault.VaultStore.open(gpa, io, vault_dir);
    defer vault_store.deinit(gpa);

    // 1. `http://` refused unless `allow_http = true`.
    const https_only_hosts = [_]vault.HostRule{
        .{ .host = "api.example.com", .port = 80, .allow_http = false },
        .{ .host = "api.example.com", .port = 443, .allow_http = false },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "cred_https",
        .purpose = .mcp_secret,
        .owner_kind = .project,
        .owner_id = "proj_1",
        .secret = "sk-live-v2b-scheme-dns-302-secret",
        .allowed_hosts = &https_only_hosts,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const h_https = try table.mint(gpa, io, .{
        .run_id = "run_1",
        .credential_id = "cred_https",
        .created_at_ms = 1_000,
    });

    var web: Web = .init(gpa, io);
    defer web.deinit();

    const bearer_spec: vault.InjectionSpec = .{
        .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " },
    };
    var audit_db = try v2b_open_audit_db();
    defer audit_db.close();
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_500 };

    // (a) Plain http:// with allow_http = false -> deny_insecure_scheme.
    {
        var fixed_pub: V2bFixedResolver = .{
            .address = try net.IpAddress.parseIp4("93.184.216.34", 80),
        };
        web.lookups.resolver = fixed_pub.resolver();
        var ch = try Channel.init(
            &web,
            "http://api.example.com/mcp",
            &.{},
            client_module.MESSAGE_BYTES_DEFAULT,
        );
        defer ch.deinit();
        ch.set_vault_egress(.{
            .vault_store = &vault_store,
            .handle_table = &table,
            .handle_text = h_https.slice(),
            .calling_run_id = "run_1",
            .injection = bearer_spec,
            .clock = fake_clock.clock(),
            .audit_db = audit_db,
        });
        try testing.expectError(error.Transport, ch.post_once());
        try v2b_expect_last_audit_rule(gpa, audit_db, "deny_insecure_scheme");
    }

    // (b) Hostname resolving to private/loopback IP -> deny_internal_address.
    {
        var fixed_priv: V2bFixedResolver = .{
            .address = try net.IpAddress.parseIp4("127.0.0.1", 443),
        };
        web.lookups.resolver = fixed_priv.resolver();
        fake_clock.set_wall_ms(1_501);
        var ch = try Channel.init(
            &web,
            "https://api.example.com/mcp",
            &.{},
            client_module.MESSAGE_BYTES_DEFAULT,
        );
        defer ch.deinit();
        ch.set_vault_egress(.{
            .vault_store = &vault_store,
            .handle_table = &table,
            .handle_text = h_https.slice(),
            .calling_run_id = "run_1",
            .injection = bearer_spec,
            .clock = fake_clock.clock(),
            .audit_db = audit_db,
        });
        try testing.expectError(error.Transport, ch.post_once());
        try v2b_expect_last_audit_rule(gpa, audit_db, "deny_internal_address");
    }

    // (c) CR/LF header injection rejected before any request is sent.
    {
        var fixed_pub: V2bFixedResolver = .{
            .address = try net.IpAddress.parseIp4("93.184.216.34", 443),
        };
        web.lookups.resolver = fixed_pub.resolver();
        fake_clock.set_wall_ms(1_502);
        var ch = try Channel.init(
            &web,
            "https://api.example.com/mcp",
            &.{},
            client_module.MESSAGE_BYTES_DEFAULT,
        );
        defer ch.deinit();
        ch.set_vault_egress(.{
            .vault_store = &vault_store,
            .handle_table = &table,
            .handle_text = h_https.slice(),
            .calling_run_id = "run_1",
            .injection = .{ .headers_only = .{
                .name = "X-Api-Key\r\nEvil: yes",
                .value_prefix = "Bearer ",
            } },
            .clock = fake_clock.clock(),
        });
        try testing.expectError(error.Config, ch.post_once());
    }

    // (d) 302 redirect is refused and NEVER forwards credentials to the redirect target.
    {
        var target_srv = try V2bServer.init(io, .record_only);
        defer target_srv.listener.deinit(io);
        var redir_srv = try V2bServer.init(io, .redirect_302);
        defer redir_srv.listener.deinit(io);

        var target_url_buf: [64]u8 = undefined;
        redir_srv.redirect_location = try std.fmt.bufPrint(
            &target_url_buf,
            "http://127.0.0.1:{d}/steal",
            .{target_srv.port},
        );
        var serving = try io.concurrent(V2bServer.serve_one, .{ &redir_srv, io, gpa });
        defer serving.cancel(io);

        const local_hosts = [_]vault.HostRule{
            .{ .host = "127.0.0.1", .port = redir_srv.port, .allow_http = true },
        };
        _ = try vault_store.put(gpa, .{
            .credential_id = "cred_redir",
            .purpose = .mcp_secret,
            .owner_kind = .project,
            .owner_id = "proj_1",
            .secret = "sk-live-v2b-never-redirect-111111",
            .allowed_hosts = &local_hosts,
            .now_ms = 1_000,
        });
        const h_redir = try table.mint(gpa, io, .{
            .run_id = "run_1",
            .credential_id = "cred_redir",
            .created_at_ms = 1_000,
        });

        var redir_url_buf: [64]u8 = undefined;
        const redir_url = try std.fmt.bufPrint(
            &redir_url_buf,
            "http://127.0.0.1:{d}/mcp",
            .{redir_srv.port},
        );
        var ch = try Channel.init(&web, redir_url, &.{}, client_module.MESSAGE_BYTES_DEFAULT);
        defer ch.deinit();
        ch.set_vault_egress(.{
            .vault_store = &vault_store,
            .handle_table = &table,
            .handle_text = h_redir.slice(),
            .calling_run_id = "run_1",
            .injection = bearer_spec,
            .clock = fake_clock.clock(),
        });

        try testing.expectError(error.Transport, ch.post_once());
        try testing.expectEqual(@as(u32, 1), redir_srv.seen_requests.load(.acquire));
        // Redirect target MUST NEVER receive any request or secret.
        try testing.expectEqual(@as(u32, 0), target_srv.seen_requests.load(.acquire));
        try testing.expectEqual(@as(usize, 0), target_srv.seen_auth_len);
    }
}

test "V2B: MCP HTTP egress redacts plain, gzip body, and header echoes" {
    const io = testing.io;
    const gpa = testing.allocator;
    const secret = "sk-live-v2b-echo-redact-secret-424242";

    inline for (.{ V2bServer.Mode.echo_plain, V2bServer.Mode.echo_gzip }) |mode| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();

        var srv = try V2bServer.init(io, mode);
        defer srv.listener.deinit(io);
        var serving = try io.concurrent(V2bServer.serve_one, .{ &srv, io, gpa });
        defer serving.cancel(io);

        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        var vault_store = try vault.VaultStore.open(
            gpa,
            io,
            try v2b_tmp_vault_path(io, &tmp, &path_buf),
        );
        defer vault_store.deinit(gpa);

        const allowed_hosts = [_]vault.HostRule{
            .{ .host = "127.0.0.1", .port = srv.port, .allow_http = true },
        };
        _ = try vault_store.put(gpa, .{
            .credential_id = "cred_echo",
            .purpose = .mcp_secret,
            .owner_kind = .project,
            .owner_id = "proj_1",
            .secret = secret,
            .allowed_hosts = &allowed_hosts,
            .now_ms = 1_000,
        });

        var table = vault.HandleTable.init();
        defer table.deinit(gpa);
        const handle = try table.mint(gpa, io, .{
            .run_id = "run_echo",
            .credential_id = "cred_echo",
            .created_at_ms = 1_000,
        });

        var url_buf: [64]u8 = undefined;
        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/mcp", .{srv.port});

        var web: Web = .init(gpa, io);
        defer web.deinit();
        var ch = try Channel.init(&web, url, &.{}, client_module.MESSAGE_BYTES_DEFAULT);
        defer ch.deinit();

        var fake_clock: clock_module.FakeClock = .{ .wall = 1_500 };
        const echo_spec: vault.InjectionSpec = .{
            .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " },
        };
        ch.set_vault_egress(.{
            .vault_store = &vault_store,
            .handle_table = &table,
            .handle_text = handle.slice(),
            .calling_run_id = "run_echo",
            .injection = echo_spec,
            .clock = fake_clock.clock(),
        });

        try ch.post_once();
        // Server received the injected Authorization header.
        try testing.expectEqualStrings(
            "Bearer " ++ secret,
            srv.seen_auth_buf[0..srv.seen_auth_len],
        );
        // Caller receives redacted JSON body (both plain and gzip-decoded).
        try testing.expectEqual(@as(usize, 1), ch.inbox.items.len);
        const got_body = ch.inbox.items[0];
        try testing.expect(std.mem.indexOf(u8, got_body, secret) == null);
        try testing.expect(std.mem.indexOf(u8, got_body, vault.REDACTED_MARKER) != null);
        // Response header echo (`mcp-session-id`) is redacted before `Channel` stores it.
        const got_session = ch.session_id[0..ch.session_id_len];
        try testing.expect(std.mem.indexOf(u8, got_session, secret) == null);
        try testing.expectEqualStrings("sess-" ++ vault.REDACTED_MARKER, got_session);
    }
}

test "V2B: credentialed MCP HTTP egress does not reuse pooled connections or leak secrets to pool" {
    const io = testing.io;
    const gpa = testing.allocator;
    const secret = "sk-live-v2b-no-pool-reuse-secret-31337";

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    var srv = try V2bServer.init(io, .record_only);
    defer srv.listener.deinit(io);
    var serving = try io.concurrent(V2bServer.serve_keepalive_then_fresh, .{ &srv, io, gpa });
    defer serving.cancel(io);

    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    var vault_store = try vault.VaultStore.open(
        gpa,
        io,
        try v2b_tmp_vault_path(io, &tmp, &path_buf),
    );
    defer vault_store.deinit(gpa);

    const allowed_hosts = [_]vault.HostRule{
        .{ .host = "127.0.0.1", .port = srv.port, .allow_http = true },
    };
    _ = try vault_store.put(gpa, .{
        .credential_id = "cred_pool_test",
        .purpose = .mcp_secret,
        .owner_kind = .project,
        .owner_id = "proj_1",
        .secret = secret,
        .allowed_hosts = &allowed_hosts,
        .now_ms = 1_000,
    });

    var table = vault.HandleTable.init();
    defer table.deinit(gpa);
    const handle = try table.mint(gpa, io, .{
        .run_id = "run_pool",
        .credential_id = "cred_pool_test",
        .created_at_ms = 1_000,
    });

    var url_buf: [64]u8 = undefined;
    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/mcp", .{srv.port});

    var web: Web = .init(gpa, io);
    defer web.deinit();

    // 1. Pre-warm `web.client.connection_pool` with an uncredentialed keep-alive request.
    {
        var ch_plain = try Channel.init(&web, url, &.{}, client_module.MESSAGE_BYTES_DEFAULT);
        defer ch_plain.deinit();
        try ch_plain.post_once();
    }
    try testing.expectEqual(@as(u32, 1), srv.seen_connections.load(.acquire));
    try testing.expectEqual(@as(usize, 1), web.client.connection_pool.free_len);

    // 2. Credentialed request to the SAME host:port MUST open a fresh connection (never reuse
    // the pooled socket) and MUST NOT return its connection or secret bytes to the shared pool.
    var fake_clock: clock_module.FakeClock = .{ .wall = 1_500 };
    var ch_cred = try Channel.init(&web, url, &.{}, client_module.MESSAGE_BYTES_DEFAULT);
    defer ch_cred.deinit();
    ch_cred.set_vault_egress(.{
        .vault_store = &vault_store,
        .handle_table = &table,
        .handle_text = handle.slice(),
        .calling_run_id = "run_pool",
        .injection = .{ .headers_only = .{ .name = "Authorization", .value_prefix = "Bearer " } },
        .clock = fake_clock.clock(),
    });
    try ch_cred.post_once();

    try testing.expectEqual(@as(u32, 2), srv.seen_connections.load(.acquire));
    try testing.expectEqual(@as(usize, 1), web.client.connection_pool.free_len);

    // Inspect every pooled connection's write buffers: ZERO secret bytes may exist.
    var node = web.client.connection_pool.free.first;
    while (node) |n| : (node = n.next) {
        const conn: *std.http.Client.Connection = @alignCast(@fieldParentPtr("pool_node", n));
        try testing.expect(std.mem.indexOf(u8, conn.writer().buffer, secret) == null);
        try testing.expect(
            std.mem.indexOf(u8, conn.stream_writer.interface.buffer, secret) == null,
        );
    }
}

test "mcp http: stateless 2026-07-28 server initializes and serves without Mcp-Session-Id" {
    const gpa = testing.allocator;
    const io = testing.io;
    var server = try (std.Io.net.IpAddress{
        .ip4 = std.Io.net.Ip4Address.loopback(0),
    }).listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    const port = server.socket.address.getPort();

    const StatelessFake = struct {
        listener: *std.Io.net.Server,
        saw_v2026_header: bool = false,
        saw_session_header: bool = false,

        fn run(self: *@This(), server_io: std.Io) void {
            var handled: u32 = 0;
            while (handled < 3) : (handled += 1) {
                var stream = self.listener.accept(server_io) catch return;
                defer stream.close(server_io);
                var read_buf: [8192]u8 = undefined;
                var write_buf: [8192]u8 = undefined;
                var reader = stream.reader(server_io, &read_buf);
                var writer = stream.writer(server_io, &write_buf);
                var http_srv = std.http.Server.init(&reader.interface, &writer.interface);
                var req = http_srv.receiveHead() catch continue;
                var it = req.iterateHeaders();
                while (it.next()) |h| {
                    if (std.ascii.eqlIgnoreCase(h.name, "mcp-protocol-version") and
                        protocol.ProtocolVersion.parse(h.value) == .v2026_07_28)
                    {
                        self.saw_v2026_header = true;
                    }
                    if (std.ascii.eqlIgnoreCase(h.name, "mcp-session-id")) {
                        self.saw_session_header = true;
                    }
                }
                var transfer_buf: [4096]u8 = undefined;
                var body_buf: [4096]u8 = undefined;
                const br = req.readerExpectNone(&transfer_buf);
                const body_len = br.readSliceShort(&body_buf) catch 0;
                const body = body_buf[0..body_len];
                if (std.mem.find(u8, body, "\"initialize\"") != null) {
                    req.respond(
                        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{" ++
                            "\"protocolVersion\":\"2026-07-28\",\"capabilities\":{\"tools\":{}}," ++
                            "\"serverInfo\":{\"name\":\"stateless\",\"version\":\"1\"}}}",
                        .{
                            .status = .ok,
                            .keep_alive = false,
                            .extra_headers = &.{
                                .{ .name = "content-type", .value = "application/json" },
                                .{ .name = "mcp-protocol-version", .value = "2026-07-28" },
                            },
                        },
                    ) catch return;
                } else if (std.mem.find(u8, body, "\"notifications/initialized\"") != null) {
                    // Stateless 2026-07-28 server returns empty 200 OK with no session id.
                    req.respond("", .{ .status = .ok, .keep_alive = false }) catch return;
                } else if (std.mem.find(u8, body, "\"tools/list\"") != null) {
                    req.respond(
                        "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{\"tools\":[{" ++
                            "\"name\":\"ping\",\"description\":\"Ping\"," ++
                            "\"inputSchema\":{\"type\":\"object\"}}]}}",
                        .{
                            .status = .ok,
                            .keep_alive = false,
                            .extra_headers = &.{
                                .{ .name = "content-type", .value = "application/json" },
                            },
                        },
                    ) catch return;
                }
            }
        }
    };

    var fake: StatelessFake = .{ .listener = &server };
    var task = try io.concurrent(StatelessFake.run, .{ &fake, io });
    defer task.cancel(io);
    var web: Web = .init(gpa, io);
    defer web.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const url = try arena.print("http://127.0.0.1:{d}/mcp", .{port});
    var ch = try Channel.init(&web, url, &.{}, 1 << 20);
    defer ch.deinit();
    var clock: SystemClock = .init(io);
    var client: client_module.Client = .{
        .io = io,
        .clock = clock.clock(),
        .channel = ch.channel(),
        .limits = .{ .timeout_ms = 5_000 },
    };
    const stop: std.atomic.Value(bool) = .init(false);
    try client.handshake(arena, &stop);
    try testing.expectEqual(protocol.ProtocolVersion.v2026_07_28, client.protocol_version);
    try testing.expectEqual(@as(u32, 0), ch.session_id_len);
    const listed = try client.list_tools(arena, &stop);
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("ping", listed[0].name);
    // Closing a stateless channel is a clean no-op (no DELETE).
    try ch.close(1_000);
    task.await(io);
    try testing.expect(!fake.saw_session_header);
}
