//! The network proxy of the sandbox allowlist. It listens on 127.0.0.1 on two ports: HTTP
//! (CONNECT, and plain `http://` requests) and SOCKS5. The OS sandbox lets a sandboxed process
//! reach only these two ports; the proxy decides the host name (Seatbelt and bwrap filter
//! addresses and ports, not names).
//!
//! Each shell gets its own token, which it sends as the proxy password (`ymir:<token>`): the
//! token names the shell for the decision and its audit row, and a process outside the
//! sandbox cannot use the proxy without one. A name that resolves to an internal address is
//! refused (DNS rebinding); an entry that names an address literally reaches it.
//!
//! On Linux the proxy also listens on a Unix socket: bwrap binds it into the network
//! namespace, where `net-relay` forwards both ports to it.

const Proxy = @This();

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const IpAddress = Io.net.IpAddress;
const Stream = Io.net.Stream;
const net = @import("net.zig");
const NetMode = @import("profile.zig").NetMode;

/// The list and the mode, shared with the server's downloads and replaced by a live reload.
network: *net.Shared,
options: Options,
servers: [2]Io.net.Server,
/// The Unix socket of the relay (Linux); null: none.
unix: ?Io.net.Server = null,
http_port: u16,
socks_port: u16,
mutex: Io.Mutex = .init,
tokens: [TOKENS_MAX][TOKEN_LEN]u8 = undefined,
live: [TOKENS_MAX]bool = @splat(false),
connections: std.atomic.Value(u32) = .init(0),
/// One group per accept loop: each loop is the only one that adds to its group.
groups: [3]Io.Group = .{ .init, .init, .init },
accepting: [3]?Io.Future(void) = .{ null, null, null },

pub const TOKENS_MAX = 64;
/// Hex digits of a token (16 random bytes).
pub const TOKEN_LEN = 32;
pub const CONNECTIONS_MAX = 256;
const HEAD_LINES_MAX = 128;
const HEAD_MAX = 16 * 1024;
const LINE_MAX = 4096;
const BUFFER_SIZE = 16 * 1024;
/// The addresses one lookup may give (the lookup does not block at this capacity).
const LOOKUP_MAX = 16;
/// Bounds the relay loop; a connection is not expected to reach it.
const RELAY_CHUNKS_MAX: u64 = 1 << 40;
/// Bounds the accept loop; the proxy lives as long as the server.
const ACCEPTS_MAX: u64 = 1 << 40;
const USER = "ymir";

/// One connection the proxy decides.
pub const Request = struct {
    /// The token slot of the shell that asked.
    shell: u32,
    host: []const u8,
    port: u16,
};

/// The policy side of a decision: the `net` rules, the `ask` card and the audit row. A seam:
/// tests pass a fake.
pub const Decider = struct {
    context: *anyopaque,
    rule_fn: *const fn (context: *anyopaque, request: Request) net.RuleDecision,
    /// Blocks the connection until the user answers; true: allowed.
    ask_fn: *const fn (context: *anyopaque, request: Request) bool,
    record_fn: *const fn (context: *anyopaque, request: Request, verdict: net.Verdict) void,
};

pub const Options = struct {
    ask_mode: bool = false,
    decider: ?Decider = null,
};

const Kind = enum(u1) { http, socks };

/// Where a connection comes in: one of the two ports, or the Unix socket of the relay.
const Listener = enum(u2) { http, socks, unix };

/// The first byte of a SOCKS5 greeting; an HTTP request starts with a letter.
const SOCKS_VERSION: u8 = 5;

/// Listens on two free ports of 127.0.0.1. `network` must outlive the proxy.
pub fn init(io: Io, network: *net.Shared, options: Options) !Proxy {
    const address = try IpAddress.parseIp4("127.0.0.1", 0);
    var http = try address.listen(io, .{});
    errdefer http.deinit(io);
    var socks = try address.listen(io, .{});
    errdefer socks.deinit(io);
    return .{
        .network = network,
        .options = options,
        .servers = .{ http, socks },
        .http_port = http.socket.address.getPort(),
        .socks_port = socks.socket.address.getPort(),
    };
}

/// Also listens on a Unix socket at `path`, for the relay in a network namespace. The
/// first byte of a connection picks the protocol: SOCKS5 starts with its version, HTTP
/// with a letter. Call before `start`; the caller removes the file after `deinit`.
pub fn listen_unix(
    proxy: *Proxy,
    io: Io,
    path: []const u8,
) (Io.net.UnixAddress.InitError || Io.net.UnixAddress.ListenError)!void {
    assert(proxy.unix == null);
    assert(proxy.accepting[0] == null);
    const address = try Io.net.UnixAddress.init(path);
    proxy.unix = try address.listen(io, .{});
}

/// Starts the accept loops. The proxy must not move until `deinit`.
pub fn start(proxy: *Proxy, io: Io) Io.ConcurrentError!void {
    assert(proxy.accepting[0] == null);
    proxy.accepting[0] = try io.concurrent(accept_loop, .{ proxy, io, Listener.http });
    proxy.accepting[1] = try io.concurrent(accept_loop, .{ proxy, io, Listener.socks });
    if (proxy.unix != null) proxy.accepting[2] = try io.concurrent(
        accept_loop,
        .{ proxy, io, Listener.unix },
    );
}

/// Stops the loops, ends every open connection and closes the ports and the socket.
pub fn deinit(proxy: *Proxy, io: Io) void {
    for (&proxy.accepting) |*slot| {
        if (slot.*) |*future| future.cancel(io);
        slot.* = null;
    }
    for (&proxy.groups) |*group| group.cancel(io);
    for (&proxy.servers) |*server| server.deinit(io);
    if (proxy.unix) |*server| server.deinit(io);
    proxy.* = undefined;
}

/// A new shell token; the shell keeps the slot until `remove_token`. With no secure entropy
/// there is no token (fail closed): the caller keeps the shell's network closed.
pub fn add_token(
    proxy: *Proxy,
    io: Io,
) (error{TooManyTokens} || Io.RandomSecureError)!struct { shell: u32, token: [TOKEN_LEN]u8 } {
    var bytes: [TOKEN_LEN / 2]u8 = undefined;
    try io.randomSecure(&bytes);
    const token = std.fmt.bytesToHex(bytes, .lower);
    try proxy.mutex.lock(io);
    defer proxy.mutex.unlock(io);
    for (&proxy.live, 0..) |*live, slot| {
        if (live.*) continue;
        live.* = true;
        proxy.tokens[slot] = token;
        return .{ .shell = @intCast(slot), .token = token };
    }
    return error.TooManyTokens;
}

pub fn remove_token(proxy: *Proxy, io: Io, shell: u32) void {
    assert(shell < TOKENS_MAX);
    proxy.mutex.lockUncancelable(io);
    defer proxy.mutex.unlock(io);
    proxy.live[shell] = false;
}

fn shell_of(proxy: *Proxy, io: Io, password: []const u8) ?u32 {
    if (password.len != TOKEN_LEN) return null;
    proxy.mutex.lockUncancelable(io);
    defer proxy.mutex.unlock(io);
    for (proxy.live, 0..) |live, slot| {
        if (live and std.crypto.timing_safe.eql(
            [TOKEN_LEN]u8,
            proxy.tokens[slot],
            password[0..TOKEN_LEN].*,
        )) return @intCast(slot);
    }
    return null;
}

/// The decision for one connection: the rules, the list, the mode, then the card.
fn verdict(proxy: *Proxy, io: Io, request: Request) net.Verdict {
    const decider = proxy.options.decider;
    const rule: net.RuleDecision = if (decider) |d| d.rule_fn(d.context, request) else null;
    // The card below may block on the user: the list lock is not held across it.
    var result = proxy.network.verdict(
        io,
        .proxy,
        rule,
        proxy.options.ask_mode,
        request.host,
        request.port,
    );
    if (result.decision == .ask) {
        const yes = if (decider) |d| d.ask_fn(d.context, request) else false;
        result.decision = if (yes) .allow else .deny;
    }
    proxy.record(request, result);
    return result;
}

fn record(proxy: *Proxy, request: Request, result: net.Verdict) void {
    if (proxy.options.decider) |d| d.record_fn(d.context, request, result);
}

const Opened = union(enum) {
    stream: Stream,
    refused: net.Reason,
    failed,
};

/// Decides, resolves and connects.
fn open_upstream(proxy: *Proxy, io: Io, request: Request) Opened {
    const decided = proxy.verdict(io, request);
    if (decided.decision != .allow) return .{ .refused = decided.reason };
    const address = resolve(io, request.host, request.port) catch |err| switch (err) {
        error.Internal => {
            proxy.record(request, .{ .decision = .deny, .reason = .internal });
            return .{ .refused = .internal };
        },
        error.Failed => return .failed,
    };
    const stream = address.connect(io, .{ .mode = .stream }) catch return .failed;
    return .{ .stream = stream };
}

/// The address to connect to: a literal as it is, a name by lookup. A name with any internal
/// address is refused, so a mixed answer cannot reach the internal one.
fn resolve(io: Io, host: []const u8, port: u16) error{ Internal, Failed }!IpAddress {
    if (IpAddress.parse(host, port)) |literal| return literal else |_| {}
    const name = Io.net.HostName.init(host) catch return error.Failed;
    var results: [LOOKUP_MAX]Io.net.HostName.LookupResult = undefined;
    var queue: Io.Queue(Io.net.HostName.LookupResult) = .init(&results);
    name.lookup(io, &queue, .{ .port = port }) catch return error.Failed;
    var first: ?IpAddress = null;
    for (0..LOOKUP_MAX + 1) |_| {
        const result = queue.getOne(io) catch break;
        switch (result) {
            .address => |address| {
                if (net.is_internal(address)) return error.Internal;
                if (first == null) first = address;
            },
            .canonical_name => {},
        }
    }
    return first orelse error.Failed;
}

fn accept_loop(proxy: *Proxy, io: Io, listener: Listener) void {
    const index = @backingInt(listener);
    const server = switch (listener) {
        .http => &proxy.servers[0],
        .socks => &proxy.servers[1],
        .unix => &proxy.unix.?,
    };
    var accepted: u64 = 0;
    while (accepted < ACCEPTS_MAX) : (accepted += 1) {
        const stream = server.accept(io) catch |err| switch (err) {
            error.ConnectionAborted, error.WouldBlock => continue,
            error.SystemResources, error.ProcessFdQuotaExceeded, error.SystemFdQuotaExceeded => {
                // Out of descriptors: wait for connections to end instead of spinning.
                io.sleep(.fromMilliseconds(10), .awake) catch return;
                continue;
            },
            else => return,
        };
        if (proxy.connections.fetchAdd(1, .monotonic) >= CONNECTIONS_MAX) {
            _ = proxy.connections.fetchSub(1, .monotonic);
            stream.close(io);
            continue;
        }
        proxy.groups[index].concurrent(
            io,
            serve_connection,
            .{ proxy, io, stream, listener },
        ) catch {
            _ = proxy.connections.fetchSub(1, .monotonic);
            stream.close(io);
        };
    }
}

fn serve_connection(proxy: *Proxy, io: Io, client: Stream, listener: Listener) void {
    defer {
        client.close(io);
        _ = proxy.connections.fetchSub(1, .monotonic);
    }
    var in_buffer: [BUFFER_SIZE]u8 = undefined;
    var out_buffer: [BUFFER_SIZE]u8 = undefined;
    var reader = client.reader(io, &in_buffer);
    var writer = client.writer(io, &out_buffer);
    const kind: Kind = switch (listener) {
        .http => .http,
        .socks => .socks,
        .unix => if ((reader.interface.peekByte() catch return) == SOCKS_VERSION) .socks else .http,
    };
    const opened = switch (kind) {
        .http => http_open(proxy, io, &reader.interface, &writer.interface),
        .socks => socks_open(proxy, io, &reader.interface, &writer.interface),
    };
    // The client got its reply, or its connection failed: the connection ends.
    const upstream = opened catch |err| switch (err) {
        error.ReadFailed,
        error.EndOfStream,
        error.StreamTooLong,
        error.WriteFailed,
        error.Refused,
        => return,
    };
    defer upstream.close(io);
    relay(io, &reader.interface, &writer.interface, client, upstream);
}

const PumpEnd = enum { ended, failed };

/// Copies both ways until both sides end. The bytes the client sent after its request head
/// are still in its reader and go first.
pub fn relay(
    io: Io,
    client_reader: *Io.Reader,
    client_writer: *Io.Writer,
    client: Stream,
    upstream: Stream,
) void {
    var back = io.concurrent(pump_back, .{ io, upstream, client_writer, client }) catch return;
    var up_buffer: [BUFFER_SIZE]u8 = undefined;
    var up_writer = upstream.writer(io, &up_buffer);
    const end = pump(client_reader, &up_writer.interface);
    switch (end) {
        // The client finished sending: the upstream may still answer.
        .ended => {
            // The upstream may have closed already.
            upstream.shutdown(
                io,
                .send,
            ) catch |err| std.log.debug("sandbox proxy: upstream shutdown: {t}", .{err});
            back.await(io);
        },
        .failed => back.cancel(io),
    }
}

fn pump_back(io: Io, upstream: Stream, client_writer: *Io.Writer, client: Stream) void {
    var buffer: [BUFFER_SIZE]u8 = undefined;
    var up_reader = upstream.reader(io, &buffer);
    _ = pump(&up_reader.interface, client_writer);
    // The client may have closed already.
    client.shutdown(
        io,
        .send,
    ) catch |err| std.log.debug("sandbox proxy: client shutdown: {t}", .{err});
}

fn pump(reader: *Io.Reader, writer: *Io.Writer) PumpEnd {
    var chunks: u64 = 0;
    while (chunks < RELAY_CHUNKS_MAX) : (chunks += 1) {
        const data = reader.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => return .ended,
            error.ReadFailed => return .failed,
        };
        writer.writeAll(data) catch return .failed;
        writer.flush() catch return .failed;
        reader.toss(data.len);
    }
    return .failed;
}

fn trim_line(line: []const u8) []const u8 {
    return std.mem.trimEnd(u8, line, "\r\n");
}

const Authority = struct { host: []const u8, port: ?u16 };

/// `host`, `host:port`, `[v6]` or `[v6]:port`; the host without brackets.
fn split_authority(text: []const u8) ?Authority {
    if (text.len == 0) return null;
    if (text[0] == '[') {
        const close = std.mem.findScalar(u8, text, ']') orelse return null;
        const host = text[1..close];
        const rest = text[close + 1 ..];
        if (rest.len == 0) return .{ .host = host, .port = null };
        if (rest[0] != ':') return null;
        return .{ .host = host, .port = parse_port(rest[1..]) orelse return null };
    }
    const colon = std.mem.findScalarLast(
        u8,
        text,
        ':',
    ) orelse return .{ .host = text, .port = null };
    if (std.mem.findScalar(u8, text[0..colon], ':') != null) return null;
    if (colon == 0) return null;
    return .{ .host = text[0..colon], .port = parse_port(text[colon + 1 ..]) orelse return null };
}

fn parse_port(text: []const u8) ?u16 {
    const port = std.fmt.parseInt(u16, text, 10) catch return null;
    if (port == 0) return null;
    return port;
}

/// The password of `Basic base64(ymir:<token>)`.
fn basic_password(buffer: []u8, value: []const u8) ?[]const u8 {
    const prefix = "basic ";
    if (value.len <= prefix.len or !std.ascii.eqlIgnoreCase(value[0..prefix.len], prefix))
        return null;
    const encoded = std.mem.trim(u8, value[prefix.len..], " ");
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return null;
    if (size > buffer.len) return null;
    decoder.decode(buffer[0..size], encoded) catch return null;
    const text = buffer[0..size];
    const colon = std.mem.findScalar(u8, text, ':') orelse return null;
    if (!std.mem.eql(u8, text[0..colon], USER)) return null;
    return text[colon + 1 ..];
}

fn http_reply(writer: *Io.Writer, status: []const u8, extra: []const u8, body: []const u8) void {
    writer.print(
        "HTTP/1.1 {s}\r\n{s}Content-Type: text/plain\r\nContent-Length: {d}\r\nConnection: " ++
            "close\r\n\r\n{s}",
        .{ status, extra, body.len, body },
    ) catch return;
    writer.flush() catch return;
}

fn http_refuse(writer: *Io.Writer, host: []const u8, port: u16, reason: net.Reason) void {
    var body_buffer: [1024]u8 = undefined;
    var body: Io.Writer = .fixed(&body_buffer);
    net.write_refusal(&body, host, port, reason) catch |err| switch (err) {
        error.WriteFailed => {}, // A long name is cut; the status still refuses.
    };
    http_reply(writer, "403 Forbidden", "", body.buffered());
}

/// Why a client's request opened no upstream: its connection failed, or it got a refusal or
/// an error reply (`Refused`).
const OpenError = Io.Reader.DelimiterError || Io.Writer.Error || error{Refused};

/// Reads one HTTP request head; returns the upstream stream with the request sent (plain
/// HTTP) or the tunnel open (CONNECT).
fn http_open(proxy: *Proxy, io: Io, reader: *Io.Reader, writer: *Io.Writer) OpenError!Stream {
    var first_buffer: [LINE_MAX]u8 = undefined;
    const first_line = trim_line(try reader.takeDelimiterInclusive('\n'));
    if (first_line.len > first_buffer.len) return error.Refused;
    @memcpy(first_buffer[0..first_line.len], first_line);
    const first = first_buffer[0..first_line.len];
    var parts = std.mem.splitScalar(u8, first, ' ');
    const method = parts.next() orelse return error.Refused;
    const target = parts.next() orelse return error.Refused;
    const version = parts.next() orelse return error.Refused;

    var head_buffer: [HEAD_MAX]u8 = undefined;
    var head: Io.Writer = .fixed(&head_buffer);
    var shell: ?u32 = null;
    var lines: u32 = 0;
    while (lines < HEAD_LINES_MAX) : (lines += 1) {
        const line = trim_line(try reader.takeDelimiterInclusive('\n'));
        if (line.len == 0) break;
        const colon = std.mem.findScalar(u8, line, ':') orelse continue;
        const name = std.mem.trim(u8, line[0..colon], " ");
        const value = std.mem.trim(u8, line[colon + 1 ..], " ");
        if (std.ascii.eqlIgnoreCase(name, "proxy-authorization")) {
            var password_buffer: [256]u8 = undefined;
            if (basic_password(&password_buffer, value)) |password|
                shell = proxy.shell_of(io, password);
            continue;
        }
        // The proxy sends one request per connection: its own `Connection: close` replaces these.
        if (std.ascii.eqlIgnoreCase(name, "proxy-connection") or
            std.ascii.eqlIgnoreCase(name, "connection") or
            std.ascii.eqlIgnoreCase(name, "keep-alive")) continue;
        head.print("{s}\r\n", .{line}) catch {
            http_reply(writer, "431 Request Header Fields Too Large", "", "");
            return error.Refused;
        };
    } else {
        http_reply(writer, "431 Request Header Fields Too Large", "", "");
        return error.Refused;
    }
    const slot = shell orelse {
        http_reply(
            writer,
            "407 Proxy Authentication Required",
            "Proxy-Authenticate: Basic realm=\"ymir\"\r\n",
            "",
        );
        return error.Refused;
    };

    const connect = std.mem.eql(u8, method, "CONNECT");
    var authority_text = target;
    var path: []const u8 = "/";
    if (!connect) {
        const scheme = "http://";
        if (target.len <= scheme.len or !std.ascii.eqlIgnoreCase(target[0..scheme.len], scheme)) {
            http_reply(
                writer,
                "400 Bad Request",
                "",
                "ymir proxy: only CONNECT and http:// requests.\n",
            );
            return error.Refused;
        }
        const rest = target[scheme.len..];
        const slash = std.mem.findScalar(u8, rest, '/') orelse rest.len;
        authority_text = rest[0..slash];
        if (slash < rest.len) path = rest[slash..];
    }
    const authority = split_authority(authority_text) orelse {
        http_reply(writer, "400 Bad Request", "", "");
        return error.Refused;
    };
    const port = authority.port orelse if (connect) {
        http_reply(writer, "400 Bad Request", "", "");
        return error.Refused;
    } else 80;

    const opened = open_upstream(
        proxy,
        io,
        .{ .shell = slot, .host = authority.host, .port = port },
    );
    const upstream = switch (opened) {
        .stream => |stream| stream,
        .refused => |reason| {
            http_refuse(writer, authority.host, port, reason);
            return error.Refused;
        },
        .failed => {
            http_reply(
                writer,
                "502 Bad Gateway",
                "",
                "ymir proxy: the host could not be reached.\n",
            );
            return error.Refused;
        },
    };
    errdefer upstream.close(io);
    if (connect) {
        try writer.writeAll("HTTP/1.1 200 Connection established\r\n\r\n");
        try writer.flush();
        return upstream;
    }
    var up_buffer: [BUFFER_SIZE]u8 = undefined;
    var up_writer = upstream.writer(io, &up_buffer);
    const w = &up_writer.interface;
    try w.print(
        "{s} {s} {s}\r\n{s}Connection: close\r\n\r\n",
        .{ method, path, version, head.buffered() },
    );
    try w.flush();
    return upstream;
}

const SOCKS_SUCCEEDED = 0;
const SOCKS_FAILURE = 1;
const SOCKS_NOT_ALLOWED = 2;
const SOCKS_REFUSED = 5;
const SOCKS_COMMAND_UNSUPPORTED = 7;
const SOCKS_ADDRESS_UNSUPPORTED = 8;

fn socks_reply(writer: *Io.Writer, code: u8) Io.Writer.Error!void {
    try writer.writeAll(&.{ 5, code, 0, 1, 0, 0, 0, 0, 0, 0 });
    try writer.flush();
}

/// Sends a refusal reply; the request opens nothing.
fn socks_refuse(writer: *Io.Writer, code: u8) OpenError {
    try socks_reply(writer, code);
    return error.Refused;
}

/// The SOCKS5 handshake (RFC 1928) with the user and password method (RFC 1929): the
/// password is the shell's token. Only CONNECT.
fn socks_open(proxy: *Proxy, io: Io, reader: *Io.Reader, writer: *Io.Writer) OpenError!Stream {
    const version = try reader.takeByte();
    if (version != SOCKS_VERSION) return error.Refused;
    const count = try reader.takeByte();
    const methods = try reader.take(count);
    if (std.mem.findScalar(u8, methods, 2) == null) {
        try writer.writeAll(&.{ 5, 0xff });
        try writer.flush();
        return error.Refused;
    }
    try writer.writeAll(&.{ 5, 2 });
    try writer.flush();
    const sub_version = try reader.takeByte();
    if (sub_version != 1) return error.Refused;
    const user_len = try reader.takeByte();
    try reader.discardAll(user_len);
    const password_len = try reader.takeByte();
    const password = try reader.take(password_len);
    const slot = proxy.shell_of(io, password) orelse {
        try writer.writeAll(&.{ 1, 1 });
        try writer.flush();
        return error.Refused;
    };
    try writer.writeAll(&.{ 1, 0 });
    try writer.flush();

    const request = try reader.take(4);
    const command = request[1];
    const address_type = request[3];
    if (request[0] != 5) return error.Refused;
    var host_buffer: [net.HOST_MAX]u8 = undefined;
    const host: []const u8 = switch (address_type) {
        1 => blk: {
            const b = try reader.take(4);
            break :blk std.mem.print(
                &host_buffer,
                "{d}.{d}.{d}.{d}",
                .{ b[0], b[1], b[2], b[3] },
            ) catch unreachable;
        },
        3 => blk: {
            const len = try reader.takeByte();
            if (len == 0) return error.Refused;
            const name = try reader.take(len);
            @memcpy(host_buffer[0..len], name);
            break :blk host_buffer[0..len];
        },
        4 => blk: {
            const b = try reader.take(16);
            var w: Io.Writer = .fixed(&host_buffer);
            for (0..8) |group| {
                if (group > 0) w.writeByte(':') catch unreachable;
                w.print(
                    "{x}",
                    .{std.mem.readInt(u16, b[group * 2 ..][0..2], .big)},
                ) catch unreachable;
            }
            break :blk w.buffered();
        },
        else => return socks_refuse(writer, SOCKS_ADDRESS_UNSUPPORTED),
    };
    const port_bytes = try reader.take(2);
    const port = std.mem.readInt(u16, port_bytes[0..2], .big);
    if (command != 1) return socks_refuse(writer, SOCKS_COMMAND_UNSUPPORTED);
    if (port == 0) return socks_refuse(writer, SOCKS_FAILURE);
    switch (open_upstream(proxy, io, .{ .shell = slot, .host = host, .port = port })) {
        .stream => |stream| {
            errdefer stream.close(io);
            try socks_reply(writer, SOCKS_SUCCEEDED);
            return stream;
        },
        .refused => return socks_refuse(writer, SOCKS_NOT_ALLOWED),
        .failed => return socks_refuse(writer, SOCKS_REFUSED),
    }
}

const testing = std.testing;

const FakeDecider = struct {
    asked: u32 = 0,
    recorded: u32 = 0,
    last: ?net.Verdict = null,
    answer: bool = false,

    fn decider(fake: *FakeDecider) Decider {
        return .{ .context = fake, .rule_fn = rule_of, .ask_fn = ask, .record_fn = record_of };
    }
    fn rule_of(context: *anyopaque, request: Request) net.RuleDecision {
        _ = context;
        if (std.mem.eql(u8, request.host, "ruled.example")) return .deny;
        return null;
    }
    fn ask(context: *anyopaque, request: Request) bool {
        _ = request;
        const fake: *FakeDecider = @ptrCast(@alignCast(context));
        fake.asked += 1;
        return fake.answer;
    }
    fn record_of(context: *anyopaque, request: Request, result: net.Verdict) void {
        _ = request;
        const fake: *FakeDecider = @ptrCast(@alignCast(context));
        fake.recorded += 1;
        fake.last = result;
    }
};

/// Echoes each connection until it ends, `count` connections.
fn echo_serve(server: *Io.net.Server, io: Io, count: u32) void {
    for (0..count) |_| {
        const stream = server.accept(io) catch return;
        defer stream.close(io);
        var in_buffer: [1024]u8 = undefined;
        var out_buffer: [1024]u8 = undefined;
        var reader = stream.reader(io, &in_buffer);
        var writer = stream.writer(io, &out_buffer);
        _ = pump(&reader.interface, &writer.interface);
    }
}

const Client = struct {
    stream: Stream,
    in_buffer: [4096]u8 = undefined,
    out_buffer: [4096]u8 = undefined,
    reader: Stream.Reader = undefined,
    writer: Stream.Writer = undefined,

    fn open(client: *Client, io: Io, port: u16) !void {
        const address = try IpAddress.parseIp4("127.0.0.1", port);
        client.open_stream(io, try address.connect(io, .{ .mode = .stream }));
    }

    fn open_stream(client: *Client, io: Io, stream: Stream) void {
        client.stream = stream;
        client.reader = client.stream.reader(io, &client.in_buffer);
        client.writer = client.stream.writer(io, &client.out_buffer);
    }

    fn send(client: *Client, bytes: []const u8) !void {
        try client.writer.interface.writeAll(bytes);
        try client.writer.interface.flush();
    }

    fn line(client: *Client) ![]const u8 {
        return trim_line(try client.reader.interface.takeDelimiterInclusive('\n'));
    }

    /// The status line, the head skipped; the rest stays in the reader.
    fn status(client: *Client, buffer: []u8) ![]const u8 {
        const first = try client.line();
        @memcpy(buffer[0..first.len], first);
        for (0..HEAD_LINES_MAX) |_| {
            if ((try client.line()).len == 0) break;
        }
        return buffer[0..first.len];
    }

    fn close(client: *Client, io: Io) void {
        client.stream.close(io);
    }
};

fn authorization(buffer: []u8, token: []const u8) []const u8 {
    var plain_buffer: [64]u8 = undefined;
    const plain = std.mem.print(&plain_buffer, "ymir:{s}", .{token}) catch unreachable;
    const encoded = std.base64.standard.Encoder.encode(buffer, plain);
    return encoded;
}

test "sandbox proxy: CONNECT through the allowlist, refusals and the token" {
    const io = testing.io;
    const gpa = testing.allocator;
    var echo_address = try IpAddress.parseIp4("127.0.0.1", 0);
    var echo = try echo_address.listen(io, .{});
    defer echo.deinit(io);
    const echo_port = echo.socket.address.getPort();
    var echoing = try io.concurrent(echo_serve, .{ &echo, io, 1 });
    defer echoing.cancel(io);

    var list: net.Allowlist = .{};
    defer list.deinit(gpa);
    var entry_buffer: [32]u8 = undefined;
    try list.add_texts(
        gpa,
        &.{ try std.mem.print(&entry_buffer, "127.0.0.1:{d}", .{echo_port}), "localhost:*" },
    );
    var fake: FakeDecider = .{};
    var network: net.Shared = .{ .list = list };
    var proxy = try Proxy.init(io, &network, .{ .decider = fake.decider() });
    defer proxy.deinit(io);
    try proxy.start(io);
    const shell = try proxy.add_token(io);
    var auth_buffer: [128]u8 = undefined;
    const auth = authorization(&auth_buffer, &shell.token);
    var request_buffer: [512]u8 = undefined;
    var status_buffer: [256]u8 = undefined;

    // On the list: the tunnel echoes.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.http_port);
        defer client.close(io);
        try client.send(try std.mem.print(
            &request_buffer,
            "CONNECT 127.0.0.1:{d} HTTP/1.1\r\nHost: 127.0.0.1\r\nProxy-Authorization: Basic " ++
                "{s}\r\n\r\n",
            .{ echo_port, auth },
        ));
        try testing.expectEqualStrings(
            "HTTP/1.1 200 Connection established",
            try client.status(&status_buffer),
        );
        try client.send("ping\n");
        try testing.expectEqualStrings("ping", try client.line());
        try testing.expectEqual(net.Reason.on_list, fake.last.?.reason);
    }
    // Off the list: 403 with the line that names the host and net_allow.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.http_port);
        defer client.close(io);
        try client.send(try std.mem.print(
            &request_buffer,
            "CONNECT evil.example:443 HTTP/1.1\r\nProxy-Authorization: Basic {s}\r\n\r\n",
            .{auth},
        ));
        try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try client.status(&status_buffer));
        const body = trim_line(try client.reader.interface.takeDelimiterInclusive('\n'));
        try testing.expect(std.mem.find(u8, body, "evil.example:443") != null);
        try testing.expect(std.mem.find(u8, body, "net_allow") != null);
        try testing.expectEqual(net.Decision.deny, fake.last.?.decision);
        try testing.expectEqual(@as(u32, 0), fake.asked);
    }
    // A rule decides before the list.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.http_port);
        defer client.close(io);
        try client.send(try std.mem.print(
            &request_buffer,
            "CONNECT ruled.example:443 HTTP/1.1\r\nProxy-Authorization: Basic {s}\r\n\r\n",
            .{auth},
        ));
        try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try client.status(&status_buffer));
        try testing.expectEqual(net.Reason.rule, fake.last.?.reason);
    }
    // A name on the list that resolves to an internal address is refused.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.http_port);
        defer client.close(io);
        try client.send(try std.mem.print(
            &request_buffer,
            "CONNECT localhost:{d} HTTP/1.1\r\nProxy-Authorization: Basic {s}\r\n\r\n",
            .{ echo_port, auth },
        ));
        try testing.expectEqualStrings("HTTP/1.1 403 Forbidden", try client.status(&status_buffer));
        try testing.expectEqual(net.Reason.internal, fake.last.?.reason);
    }
    // No token, or a removed token: 407.
    const recorded = fake.recorded;
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.http_port);
        defer client.close(io);
        try client.send(
            try std.mem.print(
                &request_buffer,
                "CONNECT 127.0.0.1:{d} HTTP/1.1\r\n\r\n",
                .{echo_port},
            ),
        );
        try testing.expectEqualStrings(
            "HTTP/1.1 407 Proxy Authentication Required",
            try client.status(&status_buffer),
        );
    }
    proxy.remove_token(io, shell.shell);
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.http_port);
        defer client.close(io);
        try client.send(try std.mem.print(
            &request_buffer,
            "CONNECT 127.0.0.1:{d} HTTP/1.1\r\nProxy-Authorization: Basic {s}\r\n\r\n",
            .{ echo_port, auth },
        ));
        try testing.expectEqualStrings(
            "HTTP/1.1 407 Proxy Authentication Required",
            try client.status(&status_buffer),
        );
    }
    try testing.expectEqual(recorded, fake.recorded);
}

/// A fresh Unix socket path under /tmp: short enough for every system's limit (104 bytes on
/// macOS), which a test folder in the worktree can pass.
fn socket_path(io: Io, buffer: *[48]u8) []const u8 {
    var bytes: [8]u8 = undefined;
    io.random(&bytes);
    return std.mem.print(
        buffer,
        "/tmp/ymir-proxy-{s}.sock",
        .{std.fmt.bytesToHex(bytes, .lower)},
    ) catch unreachable;
}

test "sandbox proxy: the Unix socket serves HTTP and SOCKS5 by the first byte" {
    const io = testing.io;
    const gpa = testing.allocator;
    var echo_address = try IpAddress.parseIp4("127.0.0.1", 0);
    var echo = try echo_address.listen(io, .{});
    defer echo.deinit(io);
    const echo_port = echo.socket.address.getPort();
    var echoing = try io.concurrent(echo_serve, .{ &echo, io, 2 });
    defer echoing.cancel(io);

    var list: net.Allowlist = .{};
    defer list.deinit(gpa);
    var entry_buffer: [32]u8 = undefined;
    try list.add_texts(gpa, &.{try std.mem.print(&entry_buffer, "127.0.0.1:{d}", .{echo_port})});
    var network: net.Shared = .{ .list = list };
    var proxy = try Proxy.init(io, &network, .{});
    defer proxy.deinit(io);
    var path_buffer: [48]u8 = undefined;
    const path = socket_path(io, &path_buffer);
    try proxy.listen_unix(io, path);
    // The test owns the file; a failed removal leaves only a stale name in /tmp.
    defer std.Io.Dir.cwd().deleteFile(
        io,
        path,
    ) catch |err| std.log.debug("proxy test: remove {s}: {t}", .{ path, err });
    try proxy.start(io);
    const shell = try proxy.add_token(io);
    const address = try Io.net.UnixAddress.init(path);
    {
        var client: Client = .{ .stream = undefined };
        client.open_stream(io, try address.connect(io));
        defer client.close(io);
        var auth_buffer: [128]u8 = undefined;
        var request_buffer: [256]u8 = undefined;
        var status_buffer: [256]u8 = undefined;
        try client.send(try std.mem.print(
            &request_buffer,
            "CONNECT 127.0.0.1:{d} HTTP/1.1\r\nProxy-Authorization: Basic {s}\r\n\r\n",
            .{ echo_port, authorization(&auth_buffer, &shell.token) },
        ));
        try testing.expectEqualStrings(
            "HTTP/1.1 200 Connection established",
            try client.status(&status_buffer),
        );
        try client.send("ping\n");
        try testing.expectEqualStrings("ping", try client.line());
    }
    {
        var client: Client = .{ .stream = undefined };
        client.open_stream(io, try address.connect(io));
        defer client.close(io);
        const port_bytes: [2]u8 = @bitCast(std.mem.nativeToBig(u16, echo_port));
        try client.send(&.{ 5, 1, 2, 1, 4, 'y', 'm', 'i', 'r', TOKEN_LEN });
        try client.send(&shell.token);
        try testing.expectEqualSlices(u8, &.{ 5, 2, 1, 0 }, try client.reader.interface.take(4));
        try client.send(&.{ 5, 1, 0, 1, 127, 0, 0, 1, port_bytes[0], port_bytes[1] });
        try testing.expectEqual(
            @as(u8, SOCKS_SUCCEEDED),
            (try client.reader.interface.take(10))[1],
        );
        try client.send("pong\n");
        try testing.expectEqualStrings("pong", try client.line());
    }
}

test "sandbox proxy: SOCKS5 with the token, the ask mode and a closed network" {
    const io = testing.io;
    const gpa = testing.allocator;
    var echo_address = try IpAddress.parseIp4("127.0.0.1", 0);
    var echo = try echo_address.listen(io, .{});
    defer echo.deinit(io);
    const echo_port = echo.socket.address.getPort();
    var echoing = try io.concurrent(echo_serve, .{ &echo, io, 1 });
    defer echoing.cancel(io);

    var list: net.Allowlist = .{};
    defer list.deinit(gpa);
    var entry_buffer: [32]u8 = undefined;
    try list.add_texts(gpa, &.{try std.mem.print(&entry_buffer, "127.0.0.1:{d}", .{echo_port})});
    var fake: FakeDecider = .{};
    var network: net.Shared = .{ .list = list };
    var proxy = try Proxy.init(io, &network, .{ .decider = fake.decider(), .ask_mode = true });
    defer proxy.deinit(io);
    try proxy.start(io);
    const shell = try proxy.add_token(io);

    const port_bytes: [2]u8 = @bitCast(std.mem.nativeToBig(u16, echo_port));
    // IPv4 on the list: the tunnel echoes.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.socks_port);
        defer client.close(io);
        try client.send(&.{ 5, 1, 2 });
        try testing.expectEqualSlices(u8, &.{ 5, 2 }, try client.reader.interface.take(2));
        try client.send(&.{ 1, 4, 'y', 'm', 'i', 'r', TOKEN_LEN });
        try client.send(&shell.token);
        try testing.expectEqualSlices(u8, &.{ 1, 0 }, try client.reader.interface.take(2));
        try client.send(&.{ 5, 1, 0, 1, 127, 0, 0, 1, port_bytes[0], port_bytes[1] });
        try testing.expectEqual(
            @as(u8, SOCKS_SUCCEEDED),
            (try client.reader.interface.take(10))[1],
        );
        try client.send("pong\n");
        try testing.expectEqualStrings("pong", try client.line());
    }
    // A name off the list in ask mode: the card is asked; the answer is no.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.socks_port);
        defer client.close(io);
        try client.send(&.{ 5, 1, 2, 1, 4, 'y', 'm', 'i', 'r', TOKEN_LEN });
        try client.send(&shell.token);
        try client.send(&.{ 5, 1, 0, 3, 12 });
        try client.send("evil.example");
        try client.send(&.{ 1, 187 });
        try testing.expectEqualSlices(u8, &.{ 5, 2, 1, 0 }, try client.reader.interface.take(4));
        try testing.expectEqual(
            @as(u8, SOCKS_NOT_ALLOWED),
            (try client.reader.interface.take(10))[1],
        );
        try testing.expectEqual(@as(u32, 1), fake.asked);
        try testing.expectEqual(net.Reason.off_list, fake.last.?.reason);
    }
    // A wrong token is refused before any decision.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.socks_port);
        defer client.close(io);
        try client.send(&.{ 5, 1, 2, 1, 4, 'y', 'm', 'i', 'r', 3, 'b', 'a', 'd' });
        try testing.expectEqualSlices(u8, &.{ 5, 2, 1, 1 }, try client.reader.interface.take(4));
    }
    // No password method: no acceptable method.
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, proxy.socks_port);
        defer client.close(io);
        try client.send(&.{ 5, 1, 0 });
        try testing.expectEqualSlices(u8, &.{ 5, 0xff }, try client.reader.interface.take(2));
    }

    // A closed network (`localhost`): the proxy allows nothing, even on the list.
    var closed_network: net.Shared = .{ .list = list, .proxy_mode = .localhost };
    var closed = try Proxy.init(io, &closed_network, .{ .decider = fake.decider() });
    defer closed.deinit(io);
    try closed.start(io);
    const closed_shell = try closed.add_token(io);
    {
        var client: Client = .{ .stream = undefined };
        try client.open(io, closed.socks_port);
        defer client.close(io);
        try client.send(&.{ 5, 1, 2, 1, 4, 'y', 'm', 'i', 'r', TOKEN_LEN });
        try client.send(&closed_shell.token);
        try client.send(&.{ 5, 1, 0, 1, 127, 0, 0, 1, port_bytes[0], port_bytes[1] });
        try testing.expectEqualSlices(u8, &.{ 5, 2, 1, 0 }, try client.reader.interface.take(4));
        try testing.expectEqual(
            @as(u8, SOCKS_NOT_ALLOWED),
            (try client.reader.interface.take(10))[1],
        );
        try testing.expectEqual(net.Reason.closed, fake.last.?.reason);
    }
}

test "sandbox proxy: authorities and the basic password" {
    const a = split_authority("example.com:8080").?;
    try testing.expectEqualStrings("example.com", a.host);
    try testing.expectEqual(@as(?u16, 8080), a.port);
    try testing.expectEqual(@as(?u16, null), split_authority("example.com").?.port);
    const v6 = split_authority("[::1]:443").?;
    try testing.expectEqualStrings("::1", v6.host);
    try testing.expectEqual(@as(?u16, 443), v6.port);
    try testing.expect(split_authority("a:b:c") == null);
    try testing.expect(split_authority("h:0") == null);
    try testing.expect(split_authority("h:99999") == null);
    var buffer: [64]u8 = undefined;
    var encoded_buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("tok", basic_password(&buffer, try std.mem.print(
        &encoded_buffer,
        "Basic {s}",
        .{std.base64.standard.Encoder.encode(&buffer, "ymir:tok")},
    )).?);
    try testing.expect(basic_password(&buffer, "Basic Zm9vOmJhcg==") == null); // foo:bar
    try testing.expect(basic_password(&buffer, "Bearer x") == null);
}

test "sandbox proxy: a replaced list and mode hold from the next decision" {
    const io = testing.io;
    const gpa = testing.allocator;
    var network: net.Shared = .{};
    defer network.list.deinit(gpa);
    try network.list.add_texts(gpa, &.{"old.example"});
    var proxy = try Proxy.init(io, &network, .{});
    defer proxy.deinit(io);
    const old: Request = .{ .shell = 0, .host = "old.example", .port = 443 };
    const new: Request = .{ .shell = 0, .host = "new.example", .port = 443 };
    try testing.expectEqual(net.Decision.allow, proxy.verdict(io, old).decision);
    try testing.expectEqual(net.Decision.deny, proxy.verdict(io, new).decision);

    var next: net.Allowlist = .{};
    defer next.deinit(gpa);
    try next.add_texts(gpa, &.{"new.example"});
    network.replace(io, &next, .allowlist, .allowlist);
    try testing.expectEqual(net.Decision.deny, proxy.verdict(io, old).decision);
    try testing.expectEqual(net.Decision.allow, proxy.verdict(io, new).decision);
    // The caller gets the old list back to free.
    try testing.expect(next.allows("old.example", 443));

    // The sandbox off or an open network: the proxy refuses even a listed host, and the
    // downloads keep the session's mode.
    var closed: net.Allowlist = .{};
    defer closed.deinit(gpa);
    try closed.add_texts(gpa, &.{"new.example"});
    network.replace(io, &closed, .on, .off);
    const refused = proxy.verdict(io, new);
    try testing.expectEqual(net.Decision.deny, refused.decision);
    try testing.expectEqual(net.Reason.closed, refused.reason);
    const download = network.verdict(io, .download, null, false, "other.example", 443);
    try testing.expectEqual(net.Decision.allow, download.decision);

    // A failed reload closes both.
    network.close(io);
    const closed_download = network.verdict(io, .download, null, false, "new.example", 443);
    try testing.expectEqual(net.Decision.deny, closed_download.decision);
    try testing.expectEqual(net.Reason.closed, proxy.verdict(io, new).reason);
}
