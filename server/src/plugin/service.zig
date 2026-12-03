//! Host services v1 of plugin tools. A tool descriptor with `service_version: 1`, `base` (one
//! exact HTTP(S) origin) and `key_env` (the environment variable of a bearer credential) is a
//! service tool. After the policy gate, `tool.<id>` turns the final arguments into a request
//! envelope; the host checks the whole envelope before any I/O, adds the credential and sends
//! the requests to the origin in order; `tool.<id>.response` turns the responses into the tool
//! result. The plugin never sees the credential, and a raw plugin call (`command`, the plugin
//! check) never sends anything: only the gated tool path does.
//!
//! A WebSocket envelope runs one exchange on the origin with the same credential: it sends the
//! messages, receives `receive` text messages and closes. `tool.<id>.response` gets
//! `{"messages":[...],"closed":true}`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Plugin = @import("invoke.zig");
const provider_transport = @import("../providers/transport.zig");
const websocket = @import("websocket.zig");
const json = @import("../lua/support/json.zig");

pub const VERSION: i64 = 1;
pub const REQUESTS_MAX: u32 = 16;
/// The most bytes of one request or response body, and of all response bodies together.
pub const BODY_BYTES_MAX: u32 = 1 << 20;
/// The deadline of one model list request, a plugin's or the server's own: the reference's
/// catalog request runs with `max-time = 15` (odin/ymir a0301b53d,
/// src/provider_meta/catalog.odin:11).
pub const CATALOG_TIMEOUT_MS: u32 = 15_000;
pub const PATH_BYTES_MAX: u32 = 8192;
pub const HEADERS_MAX: u32 = 32;
/// The most bytes of one request's headers, counted as `name: value\r\n`.
pub const HEADER_BYTES_MAX: u32 = 8192;
pub const CREDENTIAL_BYTES_MAX: u32 = 8192;
pub const KEY_ENV_BYTES_MAX: u32 = 128;
pub const BASE_BYTES_MAX: u32 = 256;
pub const TIMEOUT_MS_DEFAULT: u32 = 10_000;
pub const TIMEOUT_MS_MAX: u32 = 60_000;
/// A Retry-After wait longer than this is clamped to one hour.
pub const RETRY_AFTER_MS_MAX: u32 = 3_600_000;
/// Most bytes of a trimmed Retry-After value accepted by the usage transport.
const RETRY_AFTER_BYTES_MAX: usize = 64;
/// The WebSocket envelope limits: messages to send, messages to receive, bytes per message.
pub const MESSAGES_MAX = 32;
pub const MESSAGE_BYTES_MAX = 256 << 10;
/// Why a service tool call fails. The tool result is the failure's fixed text: it never holds
/// the credential, its variable name, a callback's error text or a response.
pub const Failure = enum {
    /// `tool.<id>` failed, or its input or output is not bounded JSON.
    request_transform,
    /// The `key_env` variable is not set or is empty.
    no_credential,
    invalid_credential,
    /// The descriptor's base is not one exact HTTP(S) origin; nothing was sent.
    invalid_origin,
    /// The envelope failed a check; nothing was sent.
    invalid_request,
    cancelled,
    timeout,
    /// The transport could not build a request before any byte went out.
    transport_setup,
    transport,
    /// A response body, all bodies or the response callback input is over 1 MiB.
    response_limit,
    /// The WebSocket exchange could not start its deadline watch; nothing was sent.
    websocket_setup,
    /// The upgrade response has no Sec-WebSocket-Accept of the key.
    websocket_upgrade,
    websocket_send,
    /// A frame broke RFC 6455, or the connection ended.
    websocket_receive,
    /// The origin sent a binary message.
    websocket_expected_text,
    /// A message is over 256 KiB.
    websocket_message_limit,
    /// A frame is over 256 KiB, or the origin sent more than 256 frames.
    websocket_frame_limit,
    websocket_invalid_close,
    /// A text message is not UTF-8.
    websocket_invalid_text,
    /// `tool.<id>.response` failed, or its output is not bounded JSON.
    response_transform,

    pub fn text(failure: Failure) []const u8 {
        return switch (failure) {
            .request_transform => "plugin service request transform failed",
            .no_credential => "plugin service credential is not configured",
            .invalid_credential => "plugin service: invalid service credential",
            .invalid_origin => "plugin service: invalid service origin",
            .invalid_request => "plugin service: invalid service request",
            .cancelled => "plugin service: service cancelled",
            .timeout => "plugin service: service timeout",
            .transport_setup => "plugin service: service transport setup failed",
            .transport => "plugin service: service transport failed",
            .response_limit => "plugin service: service response limit exceeded",
            .websocket_setup => "plugin service: service websocket setup failed",
            .websocket_upgrade => "plugin service: service websocket upgrade failed",
            .websocket_send => "plugin service: service websocket send failed",
            .websocket_receive => "plugin service: service websocket receive failed",
            .websocket_expected_text => "plugin service: service websocket expected text",
            .websocket_message_limit => "plugin service: service websocket message limit exceeded",
            .websocket_frame_limit => "plugin service: service websocket frame limit exceeded",
            .websocket_invalid_close => "plugin service: service websocket invalid close",
            .websocket_invalid_text => "plugin service: service websocket invalid text",
            .response_transform => "plugin service response transform failed",
        };
    }
};

/// The service fields of a tool descriptor.
pub const Service = struct {
    /// `scheme://host[:port]`, with no trailing `/`.
    base: []const u8,
    key_env: []const u8,
};

pub const Method = enum { GET, POST, PUT, PATCH, DELETE };
pub const Kind = enum { http, websocket };

pub const Header = struct { name: []const u8, value: []const u8 };

pub const Request = struct {
    method: Method,
    path: []const u8,
    body: ?[]const u8 = null,
    headers: []const Header = &.{},
};

pub const Envelope = struct {
    requests: []const Request,
    timeout_ms: u32,
};

/// A checked WebSocket envelope.
pub const Exchange = struct {
    path: []const u8,
    messages: []const []const u8,
    receive: u32,
    timeout_ms: u32,
};

pub const Response = struct {
    status: u16,
    body: []const u8,
    retry_after_ms: ?u32 = null,
};

/// One request as the transport sends it.
pub const Send = struct {
    method: Method,
    /// The descriptor's origin: the transport connects there only.
    origin: []const u8,
    /// The origin and the path.
    url: []const u8,
    headers: []const Header,
    body: ?[]const u8,
    /// `Bearer <credential>` as the Authorization header, or empty to omit it.
    authorization: []const u8,
    timeout_ms: u32,
    /// When set, require a deadline watch, and read bodies only for status 200.
    usage_body_bytes_max: ?u32 = null,
};

/// One WebSocket exchange as the transport runs it.
pub const WebSocket = struct {
    /// The descriptor's origin: the transport connects there only.
    origin: []const u8,
    path: []const u8,
    /// `Bearer <credential>` as the Authorization header, or empty to omit it.
    authorization: []const u8,
    messages: []const []const u8,
    receive: u32,
    /// Bounds the whole exchange, the connect included.
    timeout_ms: u32,
    /// Set: the exchange ends with `error.Cancelled`.
    stop: ?*const std.atomic.Value(bool),
};

/// Sends one request and reads its whole response. A 3xx is a response: it is not followed.
/// `exchange_fn` runs one WebSocket exchange and gives the text messages received.
pub const Transport = struct {
    context: *anyopaque,
    send_fn: *const fn (context: *anyopaque, arena: Allocator, send: Send) Error!Response,
    exchange_fn: *const fn (
        context: *anyopaque,
        arena: Allocator,
        socket: WebSocket,
    ) WebSocketError![]const []const u8,

    pub const WebSocketError = websocket.Error;

    /// `Setup`: the request could not be built, before any byte went out.
    pub const Error = error{ OutOfMemory, Setup, Transport, Timeout, Limit };

    pub fn send(transport: Transport, arena: Allocator, request: Send) Error!Response {
        return transport.send_fn(transport.context, arena, request);
    }

    pub fn exchange(
        transport: Transport,
        arena: Allocator,
        socket: WebSocket,
    ) WebSocketError![]const []const u8 {
        return transport.exchange_fn(transport.context, arena, socket);
    }
};

/// Reads the credential of a `key_env` name; null when it is not set.
pub const Credentials = struct {
    context: *const anyopaque,
    get_fn: *const fn (context: *const anyopaque, name: []const u8) ?[]const u8,

    pub fn get(credentials: Credentials, name: []const u8) ?[]const u8 {
        return credentials.get_fn(credentials.context, name);
    }

    /// The credentials of a process environment; the map outlives the value.
    pub fn of_environ(map: *const std.process.Environ.Map) Credentials {
        return .{ .context = map, .get_fn = environ_get };
    }

    fn environ_get(context: *const anyopaque, name: []const u8) ?[]const u8 {
        const map: *const std.process.Environ.Map = @ptrCast(@alignCast(context));
        return map.get(name);
    }
};

/// What the host gives service tools.
pub const Services = struct {
    transport: Transport,
    credentials: Credentials,
};

/// The origin of `base` without a trailing `/`, or null when `base` is not one exact HTTP(S)
/// origin: a scheme, a host and a port number only, with no user, path, query or fragment.
pub fn origin_of(base: []const u8) ?[]const u8 {
    if (base.len == 0 or base.len > BASE_BYTES_MAX) return null;
    for (base) |byte| {
        if (byte <= 0x20 or byte >= 0x7f or byte == '\\') return null;
    }
    const origin = if (base[base.len - 1] == '/') base[0 .. base.len - 1] else base;
    const uri = std.Uri.parse(origin) catch return null;
    const http = std.ascii.eqlIgnoreCase(uri.scheme, "http");
    const https = std.ascii.eqlIgnoreCase(uri.scheme, "https");
    if (!http and !https) return null;
    if (uri.user != null or uri.password != null or uri.query != null or uri.fragment != null)
        return null;
    const host = uri.host orelse return null;
    if (component_text(host).len == 0) return null;
    if (component_text(uri.path).len > 0) return null;
    return origin;
}

fn component_text(component: std.Uri.Component) []const u8 {
    return switch (component) {
        inline else => |text| text,
    };
}

/// An environment variable name: 1 to 128 of `A-Z a-z 0-9 _`, not starting with a digit.
pub fn valid_key_env(name: []const u8) bool {
    if (name.len == 0 or name.len > KEY_ENV_BYTES_MAX) return false;
    if (std.ascii.isDigit(name[0])) return false;
    for (name) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_') return false;
    }
    return true;
}

pub const Parsed = union(enum) {
    envelope: Envelope,
    refused: []const u8,
    exchange: Exchange,
};

/// Checks the request envelope of `tool.<id>` whole, before any I/O. Strings live in `arena`.
pub fn parse_envelope(arena: Allocator, text: []const u8) Allocator.Error!Parsed {
    const root = std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        text,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return refuse(arena, "the request envelope is not JSON", .{}),
    };
    if (root != .object) return refuse(arena, "the request envelope is not a JSON object", .{});
    const Field = enum { kind, requests, timeout_ms, path, messages, receive };
    var it = root.object.iterator();
    while (it.next()) |member| {
        if (std.meta.stringToEnum(Field, member.key_ptr.*) == null)
            return refuse(arena, "the request envelope has no field \"{s}\"", .{member.key_ptr.*});
    }
    const kind_value = root.object.get("kind") orelse return refuse(
        arena,
        "the request envelope has no kind",
        .{},
    );
    const kind = if (kind_value == .string)
        std.meta.stringToEnum(Kind, kind_value.string)
    else
        null;
    const timeout_ms = switch (root.object.get(
        "timeout_ms",
    ) orelse std.json.Value{ .integer = 0 }) {
        .integer => |value| if (value == 0) TIMEOUT_MS_DEFAULT else if (value >= 1 and
            value <= TIMEOUT_MS_MAX) @as(u32, @intCast(value)) else null,
        else => null,
    } orelse return refuse(arena, "timeout_ms is not 0 to 60000", .{});
    switch (kind orelse return refuse(
        arena,
        "the request envelope kind is not \"http\" or \"websocket\"",
        .{},
    )) {
        // A WebSocket envelope is checked whole, so an invalid one is refused as a request.
        .websocket => return if (websocket_refusal(root.object)) |why|
            refuse(arena, "{s}", .{why})
        else
            .{ .exchange = try exchange_of(arena, root.object, timeout_ms) },
        .http => {},
    }
    // The WebSocket fields of an http envelope may only hold their empty values.
    if (root.object.get("path")) |path| {
        if (path != .string or path.string.len > 0)
            return refuse(arena, "an http envelope has a path", .{});
    }
    if (root.object.get("messages")) |messages| {
        if (messages != .array or messages.array.items.len > 0)
            return refuse(arena, "an http envelope has messages", .{});
    }
    if (root.object.get("receive")) |receive| {
        if (receive != .integer or receive.integer != 0)
            return refuse(arena, "an http envelope has a receive count", .{});
    }
    const requests_value = root.object.get("requests") orelse return refuse(
        arena,
        "the http envelope has no requests",
        .{},
    );
    if (requests_value != .array) return refuse(arena, "requests is not an array", .{});
    const items = requests_value.array.items;
    if (items.len == 0 or items.len > REQUESTS_MAX)
        return refuse(arena, "an http envelope has 1 to 16 requests, not {d}", .{items.len});
    const requests = try arena.alloc(Request, items.len);
    for (items, requests, 1..) |item, *request, number| {
        request.* = switch (try request_of(arena, item)) {
            .request => |value| value,
            .refused => |why| return refuse(arena, "request {d}: {s}", .{ number, why }),
        };
    }
    return .{ .envelope = .{ .requests = requests, .timeout_ms = timeout_ms } };
}

/// Why a WebSocket envelope is invalid, or null: no requests, a checked path, at most
/// `MESSAGES_MAX` UTF-8 text messages of `MESSAGE_BYTES_MAX` and a receive count of 0 to
/// `MESSAGES_MAX`.
fn websocket_refusal(object: std.json.ObjectMap) ?[]const u8 {
    if (object.get("requests")) |requests| {
        if (requests != .array or requests.array.items.len > 0)
            return "a websocket envelope has requests";
    }
    const path = object.get("path") orelse return "a websocket envelope has no path";
    if (path != .string) return "the websocket path is not text";
    check_path(path.string) catch return "the websocket path is invalid";
    if (object.get("messages")) |messages| {
        if (messages != .array) return "messages is not an array";
        if (messages.array.items.len > MESSAGES_MAX)
            return "a websocket envelope has too many messages";
        for (messages.array.items) |message| {
            if (message != .string) return "a websocket message is not text";
            if (message.string.len > MESSAGE_BYTES_MAX) return "a websocket message is too long";
            if (!std.unicode.utf8ValidateSlice(message.string))
                return "a websocket message is not UTF-8";
        }
    }
    if (object.get("receive")) |receive| {
        if (receive != .integer or receive.integer < 0 or receive.integer > MESSAGES_MAX)
            return "the receive count is not 0 to 32";
    }
    return null;
}

/// The exchange of a WebSocket envelope that `websocket_refusal` accepted.
fn exchange_of(
    arena: Allocator,
    object: std.json.ObjectMap,
    timeout_ms: u32,
) Allocator.Error!Exchange {
    const items = if (object.get("messages")) |messages| messages.array.items else &.{};
    assert(items.len <= MESSAGES_MAX);
    const messages = try arena.alloc([]const u8, items.len);
    for (items, messages) |item, *message| message.* = item.string;
    const receive: u32 = if (object.get("receive")) |receive| @intCast(receive.integer) else 0;
    assert(receive <= MESSAGES_MAX);
    return .{
        .path = object.get("path").?.string,
        .messages = messages,
        .receive = receive,
        .timeout_ms = timeout_ms,
    };
}

fn refuse(arena: Allocator, comptime format: []const u8, args: anytype) Allocator.Error!Parsed {
    return .{ .refused = try arena.print(format, args) };
}

const One = union(enum) { request: Request, refused: []const u8 };

fn request_of(arena: Allocator, item: std.json.Value) Allocator.Error!One {
    if (item != .object) return .{ .refused = "a request is not a JSON object" };
    const Field = enum { method, path, body, headers };
    var it = item.object.iterator();
    while (it.next()) |member| {
        if (std.meta.stringToEnum(Field, member.key_ptr.*) == null) {
            return .{ .refused = try arena.print(
                "a request has no field \"{s}\"",
                .{member.key_ptr.*},
            ) };
        }
    }
    const method_value = item.object.get(
        "method",
    ) orelse return .{ .refused = "the method is missing" };
    const method = (if (method_value == .string)
        std.meta.stringToEnum(Method, method_value.string)
    else
        null) orelse
        return .{ .refused = "the method is not GET, POST, PUT, PATCH or DELETE" };
    const path_value = item.object.get("path") orelse return .{ .refused = "the path is missing" };
    if (path_value != .string) return .{ .refused = "the path is not a string" };
    check_path(path_value.string) catch |err| return .{ .refused = describe(err) };
    var request: Request = .{ .method = method, .path = path_value.string };
    if (item.object.get("body")) |body| {
        if (body != .string) return .{ .refused = "the body is not text" };
        if (body.string.len > BODY_BYTES_MAX) return .{ .refused = "the body is over 1 MiB" };
        request.body = body.string;
    }
    if (item.object.get("headers")) |headers_value| {
        if (headers_value != .array) return .{ .refused = "headers is not an array" };
        const list = headers_value.array.items;
        if (list.len > HEADERS_MAX) return .{ .refused = "a request has at most 32 headers" };
        const headers = try arena.alloc(Header, list.len);
        var bytes: usize = 0;
        for (list, headers, 0..) |entry, *header, index| {
            if (entry != .object or entry.object.count() != 2)
                return .{ .refused = "a header is not {name, value}" };
            const name = entry.object.get(
                "name",
            ) orelse return .{ .refused = "a header is not {name, value}" };
            const value = entry.object.get(
                "value",
            ) orelse return .{ .refused = "a header is not {name, value}" };
            if (name != .string or value != .string)
                return .{ .refused = "a header is not {name, value}" };
            check_header(
                name.string,
                value.string,
            ) catch |err| return .{ .refused = describe(err) };
            for (headers[0..index]) |earlier| {
                if (std.ascii.eqlIgnoreCase(earlier.name, name.string))
                    return .{ .refused = "a header name is used twice" };
            }
            bytes += name.string.len + value.string.len + ": \r\n".len;
            header.* = .{ .name = name.string, .value = value.string };
        }
        if (bytes > HEADER_BYTES_MAX) return .{ .refused = "the headers are over 8192 bytes" };
        request.headers = headers;
    }
    return .{ .request = request };
}

/// Why a request path, a header or a credential is refused.
pub const PathError = error{
    PathLength,
    PathStart,
    PathDoubleSlash,
    PathNotPrintable,
    PathBackslash,
    PathFragment,
    PathDotSegment,
    PathBrokenEscape,
    PathEncodedControl,
    PathEncodedSeparator,
};
pub const HeaderError = error{
    HeaderNameEmpty,
    HeaderNameByte,
    HeaderValueControl,
    HeaderHostOwned,
};
pub const CredentialError = error{ CredentialLength, CredentialByte };
pub const RequestError = PathError || HeaderError || CredentialError;

/// The refusal line of a request error. The text never holds the credential.
pub fn describe(err: RequestError) []const u8 {
    return switch (err) {
        error.PathLength => "the path is not 1 to 8192 bytes",
        error.PathStart => "the path does not start with /",
        error.PathDoubleSlash => "the path starts with //",
        error.PathNotPrintable => "the path has a byte that is not printable ASCII",
        error.PathBackslash => "the path has a backslash",
        error.PathFragment => "the path has a fragment",
        error.PathDotSegment => "the path has a dot segment",
        error.PathBrokenEscape => "the path has a broken percent escape",
        error.PathEncodedControl => "the path has an encoded NUL, CR or LF",
        error.PathEncodedSeparator => "the path has an encoded slash, backslash or dot",
        error.HeaderNameEmpty => "a header name is empty",
        error.HeaderNameByte => "a header name has a byte that is not a token byte",
        error.HeaderValueControl => "a header value has a control byte",
        error.HeaderHostOwned => "a header the host owns is refused",
        error.CredentialLength => "the credential is not 1 to 8192 bytes",
        error.CredentialByte => "the credential has a space or a control byte",
    };
}

/// Refuses a `path` that could leave the origin or break the request line. `path` starts with
/// one `/`; it is printable ASCII; an encoded slash or backslash is refused before the query,
/// an encoded NUL, CR or LF anywhere; a dot segment and a fragment are refused.
pub fn check_path(path: []const u8) PathError!void {
    if (path.len == 0 or path.len > PATH_BYTES_MAX) return error.PathLength;
    if (path[0] != '/') return error.PathStart;
    if (path.len > 1 and path[1] == '/') return error.PathDoubleSlash;
    for (path) |byte| {
        if (byte <= 0x20 or byte >= 0x7f) return error.PathNotPrintable;
        if (byte == '\\') return error.PathBackslash;
        if (byte == '#') return error.PathFragment;
    }
    const query_at = std.mem.findScalar(u8, path, '?') orelse path.len;
    var segments = std.mem.splitScalar(u8, path[1..query_at], '/');
    while (segments.next()) |segment| {
        if (std.mem.eql(u8, segment, ".") or std.mem.eql(u8, segment, ".."))
            return error.PathDotSegment;
    }
    var at: usize = 0;
    while (std.mem.findScalarPos(u8, path, at, '%')) |percent| {
        if (percent + 2 >= path.len) return error.PathBrokenEscape;
        const code = std.fmt.parseInt(
            u8,
            path[percent + 1 .. percent + 3],
            16,
        ) catch |err| switch (err) {
            error.Overflow, error.InvalidCharacter => return error.PathBrokenEscape,
        };
        switch (code) {
            0, '\r', '\n' => return error.PathEncodedControl,
            '/', '\\', '.' => if (percent < query_at) return error.PathEncodedSeparator,
            else => {},
        }
        at = percent + 3;
    }
}

/// The headers the host owns: credentials, routing and transport.
const HOST_HEADERS = [_][]const u8{
    "authorization",     "cookie", "cookie2", "host", "connection", "upgrade", "content-length",
    "transfer-encoding", "expect", "trailer", "te",
};
const HOST_HEADER_PREFIXES = [_][]const u8{ "proxy-", "sec-websocket-" };

fn check_header(name: []const u8, value: []const u8) HeaderError!void {
    if (name.len == 0) return error.HeaderNameEmpty;
    for (name) |byte| {
        const token = std.ascii.isAlphanumeric(byte) or std.mem.findScalar(
            u8,
            "!#$%&'*+-.^_`|~",
            byte,
        ) != null;
        if (!token) return error.HeaderNameByte;
    }
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f) return error.HeaderValueControl;
    }
    for (HOST_HEADERS) |owned| {
        if (std.ascii.eqlIgnoreCase(name, owned)) return error.HeaderHostOwned;
    }
    for (HOST_HEADER_PREFIXES) |prefix| {
        if (name.len >= prefix.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix))
            return error.HeaderHostOwned;
    }
}

/// Refuses a credential that cannot go in a header.
pub fn check_credential(value: []const u8) CredentialError!void {
    if (value.len == 0 or value.len > CREDENTIAL_BYTES_MAX) return error.CredentialLength;
    for (value) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.CredentialByte;
    }
}

/// Runs the service tool `tool_id` of `plugin` on the final arguments: the request callback,
/// the credential, the checked envelope, the requests in order, then the response callback.
/// A failure stops the operation with its fixed text (`Failure`) and no partial result;
/// requests sent before it are not undone and are never sent again. `stop` set before or
/// during a request cancels the operation.
pub fn call(
    arena: Allocator,
    plugin: Plugin,
    tool_id: []const u8,
    service: Service,
    args_json: []const u8,
    services: Services,
    stop: ?*const std.atomic.Value(bool),
) Allocator.Error!Plugin.Outcome {
    const operation = try arena.print("tool.{s}", .{tool_id});
    const built = try transform(arena, plugin, operation, args_json) orelse
        return failed(.request_transform);
    const secret = services.credentials.get(service.key_env) orelse "";
    if (secret.len == 0) return failed(.no_credential);
    const origin = origin_of(service.base) orelse return failed(.invalid_origin);
    check_credential(secret) catch return failed(.invalid_credential);
    const parsed = try parse_envelope(arena, built.text);
    const authorization = try arena.print("Bearer {s}", .{secret});
    const envelope = switch (parsed) {
        .envelope => |envelope| envelope,
        .refused => return failed(.invalid_request),
        .exchange => |exchange| {
            if (stopped(stop)) return failed(.cancelled);
            const messages = services.transport.exchange(arena, .{
                .origin = origin,
                .path = exchange.path,
                .authorization = authorization,
                .messages = exchange.messages,
                .receive = exchange.receive,
                .timeout_ms = exchange.timeout_ms,
                .stop = stop,
            }) catch |err| return switch (err) {
                error.OutOfMemory => error.OutOfMemory,
                error.Setup => failed(.websocket_setup),
                error.Transport => failed(.transport),
                error.Timeout => failed(.timeout),
                error.Cancelled => failed(.cancelled),
                error.Limit => failed(.response_limit),
                error.Upgrade => failed(.websocket_upgrade),
                error.Send => failed(.websocket_send),
                error.Receive => failed(.websocket_receive),
                error.ExpectedText => failed(.websocket_expected_text),
                error.MessageLimit => failed(.websocket_message_limit),
                error.FrameLimit => failed(.websocket_frame_limit),
                error.InvalidClose => failed(.websocket_invalid_close),
                error.InvalidText => failed(.websocket_invalid_text),
            };
            const input = try exchange_result(arena, messages);
            if (input.len > BODY_BYTES_MAX) return failed(.response_limit);
            const response_operation = try arena.print("{s}.response", .{operation});
            return try transform(arena, plugin, response_operation, input) orelse
                failed(.response_transform);
        },
    };
    const responses = try arena.alloc(Response, envelope.requests.len);
    var bytes: usize = 0;
    for (envelope.requests, responses) |request, *response| {
        if (stopped(stop)) return failed(.cancelled);
        response.* = services.transport.send(arena, .{
            .method = request.method,
            .origin = origin,
            .url = try std.mem.concat(arena, u8, &.{ origin, request.path }),
            .headers = request.headers,
            .body = request.body,
            .authorization = authorization,
            .timeout_ms = envelope.timeout_ms,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Setup => return failed(.transport_setup),
            error.Transport => return failed(.transport),
            error.Timeout => return failed(.timeout),
            error.Limit => return failed(.response_limit),
        };
        // A cancel during the request makes its response uncertain: no partial result.
        if (stopped(stop)) return failed(.cancelled);
        bytes += response.body.len;
        if (bytes > BODY_BYTES_MAX) return failed(.response_limit);
    }
    const input = try std.json.Stringify.valueAlloc(arena, .{ .responses = responses }, .{
        .emit_null_optional_fields = false,
    });
    if (input.len > Plugin.PAYLOAD_BYTES_MAX) return failed(.response_limit);
    const response_operation = try arena.print("{s}.response", .{operation});
    return try transform(arena, plugin, response_operation, input) orelse
        failed(.response_transform);
}

/// `{"messages":[...],"closed":true}`. Each message is UTF-8, so only memory can fail.
fn exchange_result(arena: Allocator, messages: []const []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"messages\":[");
    for (messages, 0..) |message, index| {
        if (index > 0) try out.append(arena, ',');
        try json.write_string(arena, &out, message);
    }
    try out.appendSlice(arena, "],\"closed\":true}");
    return out.items;
}

/// The outcome of a callback whose input and output are bounded JSON; null when the
/// callback fails (a Lua error, a native error emit or non-zero return) or either is not.
fn transform(
    arena: Allocator,
    plugin: Plugin,
    operation: []const u8,
    input: []const u8,
) Allocator.Error!?Plugin.Outcome {
    if (!try Plugin.bounded_json(arena, input)) return null;
    const outcome = try plugin.invoke(arena, operation, input);
    if (outcome.is_error) return null;
    if (!try Plugin.bounded_json(arena, outcome.text)) return null;
    return outcome;
}

fn stopped(stop: ?*const std.atomic.Value(bool)) bool {
    const flag = stop orelse return false;
    return flag.load(.acquire);
}

fn failed(failure: Failure) Plugin.Outcome {
    return .{ .is_error = true, .text = failure.text() };
}

/// The production transport: one HTTP client for the process, no ambient proxy, no cookie
/// store, no redirect follow. `timeout_ms` bounds the connect and the whole exchange. Must not
/// move after the first send.
pub const HttpTransport = struct {
    client: std.http.Client,
    detached: Io.Group = .init,
    lookups: provider_transport.Lookups = .{},

    pub fn init(gpa: Allocator, io: Io) HttpTransport {
        return .{ .client = .{ .allocator = gpa, .io = io } };
    }

    pub fn deinit(http: *HttpTransport) void {
        http.detached.cancel(http.client.io);
        http.client.deinit();
        http.* = undefined;
    }

    pub fn transport(http: *HttpTransport) Transport {
        return .{ .context = http, .send_fn = send, .exchange_fn = exchange };
    }

    /// Connects, then runs the exchange on the connection. The connection never goes back to
    /// the pool: after the upgrade it speaks WebSocket.
    fn exchange(
        context: *anyopaque,
        arena: Allocator,
        socket: WebSocket,
    ) Transport.WebSocketError![]const []const u8 {
        const http: *HttpTransport = @ptrCast(@alignCast(context));
        const client = &http.client;
        const io = client.io;
        assert(socket.origin.len <= BASE_BYTES_MAX);
        var guard: websocket.Watch = .{ .stop = socket.stop, .timeout_ms = socket.timeout_ms };
        var watch_future = io.concurrent(
            websocket.Watch.run,
            .{ &guard, io },
        ) catch |err| switch (err) {
            error.ConcurrencyUnavailable => return error.Setup,
        };
        defer watch_future.cancel(io);
        const connection = switch (provider_transport.connect_bounded(
            client,
            &http.detached,
            &http.lookups,
            socket.origin,
            &guard.abort,
            socket.timeout_ms,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return guard.failure(error.Transport),
        }) {
            .connection => |connection| connection,
            .cancelled => return guard.failure(error.Timeout),
            .failed => |err| return switch (err) {
                error.Timeout => error.Timeout,
                error.ConcurrencyUnavailable => error.Setup,
                else => guard.failure(error.Transport),
            },
        };
        guard.abort.attach(io, connection.stream_reader.stream);
        defer {
            guard.abort.detach(io);
            connection.closing = true;
            client.connection_pool.release(connection, io);
        }
        return websocket.run(arena, io, connection, .{
            .host = websocket.host_of(socket.origin),
            .path = socket.path,
            .authorization = socket.authorization,
            .messages = socket.messages,
            .receive = socket.receive,
        }, &guard);
    }

    fn send(context: *anyopaque, arena: Allocator, request: Send) Transport.Error!Response {
        const http: *HttpTransport = @ptrCast(@alignCast(context));
        const client = &http.client;
        const io = client.io;
        assert(request.origin.len <= BASE_BYTES_MAX);
        var abort: provider_transport.Abort = .{};
        // The deadline of the whole exchange: the watch shuts the socket down.
        var watch_future: ?Io.Future(void) = io.concurrent(
            watch,
            .{ io, &abort, request.timeout_ms },
        ) catch |err| switch (err) {
            error.ConcurrencyUnavailable => if (request.usage_body_bytes_max == null)
                null
            else
                return error.Transport,
        };
        defer if (watch_future) |*future| future.cancel(io);
        const connect: *const @TypeOf(provider_transport.connect) =
            if (request.usage_body_bytes_max != null)
                provider_transport.connect_bounded
            else
                provider_transport.connect;
        const connection = switch (connect(
            client,
            &http.detached,
            &http.lookups,
            request.origin,
            &abort,
            request.timeout_ms,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Transport,
        }) {
            .connection => |connection| connection,
            .cancelled => return error.Timeout,
            .failed => |err| return if (err == error.Timeout) error.Timeout else error.Transport,
        };
        const uri = std.Uri.parse(request.url) catch {
            client.connection_pool.release(connection, io);
            return error.Setup;
        };
        var extra: [HEADERS_MAX]std.http.Header = undefined;
        assert(request.headers.len <= HEADERS_MAX);
        var has_user_agent = false;
        for (request.headers, extra[0..request.headers.len]) |header, *out| {
            out.* = .{ .name = header.name, .value = header.value };
            if (std.ascii.eqlIgnoreCase(header.name, "user-agent")) has_user_agent = true;
        }
        var sent = client.request(std.meta.stringToEnum(
            std.http.Method,
            @tagName(request.method),
        ).?, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = request.usage_body_bytes_max == null,
            .headers = .{
                .authorization = if (request.authorization.len == 0) .omit else .{
                    .override = request.authorization,
                },
                .user_agent = if (has_user_agent) .omit else .default,
                .content_type = .omit,
                // Do not add a second Accept-Encoding header if the plugin supplies one.
                .accept_encoding = .omit,
            },
            .extra_headers = extra[0..request.headers.len],
            .connection = connection,
        }) catch {
            // With a connection given, only the URI scheme or the CA bundle load can fail.
            client.connection_pool.release(connection, io);
            return error.Setup;
        };
        abort.attach(io, connection.stream_reader.stream);
        defer {
            abort.detach(io);
            if (abort.is_set() or request.usage_body_bytes_max != null) connection.closing = true;
            sent.deinit();
        }
        sent.accept_encoding = @splat(false);
        sent.accept_encoding[@backingInt(std.http.ContentEncoding.identity)] = true;
        if (request.body) |body| {
            sent.sendBodyComplete(try arena.dupe(u8, body)) catch return if (abort.is_set())
                error.Timeout
            else
                error.Transport;
        } else {
            sent.sendBodiless() catch return if (abort.is_set()) error.Timeout else error.Transport;
        }
        var redirect_buffer: [0]u8 = undefined;
        var response = sent.receiveHead(&redirect_buffer) catch return if (abort.is_set())
            error.Timeout
        else
            error.Transport;
        const status: u16 = @backingInt(response.head.status);
        if (request.usage_body_bytes_max != null and response.head.status != .ok) {
            const wait = switch (response.head.status) {
                .too_many_requests => retry_after(io, &response),
                else => null,
            };
            return .{ .status = status, .body = "", .retry_after_ms = wait };
        }
        var transfer_buffer: [provider_transport.CHUNK_BYTES]u8 = undefined;
        // Method has no HEAD; only HEAD gets std's const Reader.ending, which a read would write.
        const reader = response.reader(&transfer_buffer);
        const body = reader.allocRemaining(
            arena,
            .limited(request.usage_body_bytes_max orelse BODY_BYTES_MAX),
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.StreamTooLong => return error.Limit,
            error.ReadFailed => return if (abort.is_set()) error.Timeout else error.Transport,
        };
        return .{ .status = status, .body = body };
    }

    fn retry_after(io: Io, response: *const std.http.Client.Response) ?u32 {
        var headers = response.head.iterateHeaders();
        for (0..256) |_| {
            const header = headers.next() orelse return null;
            if (!std.ascii.eqlIgnoreCase(header.name, "retry-after")) continue;
            const now_ms: i64 = @intCast(@divFloor(
                Io.Clock.real.now(io).nanoseconds,
                std.time.ns_per_ms,
            ));
            const wait = retry_after_ms(header.value, now_ms);
            return if (wait > 0) wait else null;
        }
        return null;
    }

    fn watch(io: Io, abort: *provider_transport.Abort, timeout_ms: u32) void {
        io.sleep(.fromMilliseconds(timeout_ms), .awake) catch return;
        abort.set(io);
    }
};

const HttpMonth = enum(u4) {
    Jan = 1,
    Feb,
    Mar,
    Apr,
    May,
    Jun,
    Jul,
    Aug,
    Sep,
    Oct,
    Nov,
    Dec,
};

/// Parses a Retry-After header value (delay seconds or an IMF-fixdate) into milliseconds
/// from `now_ms`, clamped to `RETRY_AFTER_MS_MAX`. Returns 0 when empty, unreadable or past.
fn retry_after_ms(value: []const u8, now_ms: i64) u32 {
    const text = std.mem.trim(u8, value, " \t\r\n");
    if (text.len == 0 or text.len > RETRY_AFTER_BYTES_MAX) return 0;
    if (parse_signed_i64(text)) |seconds| {
        const max_seconds: i64 = RETRY_AFTER_MS_MAX / std.time.ms_per_s;
        const clamped = std.math.clamp(seconds, 0, max_seconds);
        return @intCast(clamped * std.time.ms_per_s);
    }
    // IMF-fixdate: day-name "," day month year hh:mm:ss "GMT"
    var fields: [6][]const u8 = undefined;
    var tokens = std.mem.tokenizeAny(u8, text, " \t\r\n");
    for (&fields) |*slot| {
        slot.* = tokens.next() orelse return 0;
    }
    if (tokens.next() != null) return 0;
    if (!std.mem.eql(u8, fields[5], "GMT")) return 0;
    const month = std.meta.stringToEnum(HttpMonth, fields[2]) orelse return 0;
    const day = parse_digits(u8, fields[1]) orelse return 0;
    const year = parse_digits(u16, fields[3]) orelse return 0;
    if (year < 1 or year > 9999) return 0;
    const days_in_month = std.time.epoch.getDaysInMonth(
        year,
        @fromBackingInt(@intCast(@backingInt(month))),
    );
    if (day < 1 or day > days_in_month) return 0;
    var hms: [3][]const u8 = undefined;
    var parts = std.mem.splitScalar(u8, fields[4], ':');
    for (&hms) |*slot| {
        slot.* = parts.next() orelse return 0;
    }
    if (parts.next() != null) return 0;
    const hour = parse_digits(u8, hms[0]) orelse return 0;
    const minute = parse_digits(u8, hms[1]) orelse return 0;
    const second = parse_digits(u8, hms[2]) orelse return 0;
    if (hour > 23 or minute > 59 or second > 59) return 0;
    const days = days_from_civil(year, @backingInt(month), day);
    const target_s: i64 = days * std.time.s_per_day +
        @as(i64, hour) * std.time.s_per_hour +
        @as(i64, minute) * std.time.s_per_min +
        @as(i64, second);
    const delta: i128 = @as(i128, target_s) * std.time.ms_per_s - @as(i128, now_ms);
    if (delta <= 0) return 0;
    if (delta >= RETRY_AFTER_MS_MAX) return RETRY_AFTER_MS_MAX;
    return @intCast(delta);
}

fn parse_signed_i64(text: []const u8) ?i64 {
    if (text.len == 0 or text.len > RETRY_AFTER_BYTES_MAX) return null;
    const digits = if (text[0] == '-' or text[0] == '+') text[1..] else text;
    if (digits.len == 0) return null;
    for (digits) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseInt(i64, text, 10) catch null;
}

fn parse_digits(comptime Int: type, text: []const u8) ?Int {
    if (text.len == 0 or text.len > RETRY_AFTER_BYTES_MAX) return null;
    for (text) |byte| {
        if (!std.ascii.isDigit(byte)) return null;
    }
    return std.fmt.parseUnsigned(Int, text, 10) catch null;
}

/// Days from 1970-01-01 to a proleptic Gregorian date. The algorithm is Howard Hinnant's
/// days_from_civil (https://howardhinnant.github.io/date_algorithms.html), chosen for its
/// exact integer math with no table.
fn days_from_civil(year_in: i64, month: i64, day: i64) i64 {
    const year = if (month <= 2) year_in - 1 else year_in;
    const era = @divFloor(year, 400);
    const year_of_era = year - era * 400;
    const month_index = if (month > 2) month - 3 else month + 9;
    const day_of_year = @divFloor(153 * month_index + 2, 5) + day - 1;
    const day_of_era = year_of_era * 365 + @divFloor(year_of_era, 4) -
        @divFloor(year_of_era, 100) + day_of_year;
    return era * 146097 + day_of_era - 719468;
}

const testing = std.testing;

fn parse_test(text: []const u8) !?[]const u8 {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    return switch (try parse_envelope(arena_state.allocator(), text)) {
        .envelope => null,
        .refused, .exchange => "refused",
    };
}

fn expect_refused(text: []const u8) !void {
    if (try parse_test(text) == null) {
        std.debug.print("expected a refusal of {s}\n", .{text});
        return error.TestUnexpectedResult;
    }
}

const GET = "{\"method\":\"GET\",\"path\":\"/a\"}";
/// `count` GET requests, comma separated.
fn gets(comptime count: u32) []const u8 {
    comptime var text: []const u8 = GET;
    inline for (1..count) |_| text = text ++ "," ++ GET;
    return text;
}

test "plugin service: an origin is a scheme, a host and a port number only" {
    try testing.expectEqualStrings("https://jira.example", origin_of("https://jira.example/").?);
    try testing.expectEqualStrings("http://127.0.0.1:8080", origin_of("http://127.0.0.1:8080").?);
    try testing.expectEqual(@as(?[]const u8, null), origin_of("https://jira.example/rest"));
    try testing.expectEqual(@as(?[]const u8, null), origin_of("https://user@jira.example"));
    try testing.expectEqual(@as(?[]const u8, null), origin_of("https://jira.example?q=1"));
    try testing.expectEqual(@as(?[]const u8, null), origin_of("https://jira.example#f"));
    try testing.expectEqual(@as(?[]const u8, null), origin_of("ftp://jira.example"));
    try testing.expectEqual(@as(?[]const u8, null), origin_of(""));
}

test "plugin service: key_env is an environment variable name" {
    try testing.expect(valid_key_env("YMIR_JIRA_PAT"));
    try testing.expect(!valid_key_env("1KEY"));
    try testing.expect(!valid_key_env("A-B"));
    try testing.expect(!valid_key_env(""));
}

test "plugin service: an http envelope with a batch, a body, headers and a timeout is accepted" {
    try testing.expectEqual(@as(?[]const u8, null), try parse_test(
        \\{"kind":"http","requests":[{"method":"GET","path":"/rest/api/2/search?jql=project%3DDEMO%2Fx"},
        \\{"method":"POST","path":"/rest/api/2/issue","body":"{}","headers":[{"name":"Content-Type","value":"application/json"}]}],"timeout_ms":10000}
    ));
}

test "plugin service: a path that could leave the origin is refused" {
    try expect_refused(
        "{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"https://evil.example/a" ++
            "\"}]}",
    );
    try expect_refused(
        "{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"//evil.example/a\"}]}",
    );
    try expect_refused(
        "{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a%2Fb\"}]}",
    );
    try expect_refused(
        "{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a%5cb\"}]}",
    );
    try expect_refused(
        "{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a/../b\"}]}",
    );
    try expect_refused(
        "{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a?q=%0a\"}]}",
    );
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a b\"}]}");
}

test "plugin service: a header the host owns or a repeated header is refused" {
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a\"," ++
        "\"headers\":[{\"name\":\"authorization\",\"value\":\"x\"}]}]}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a\"," ++
        "\"headers\":[{\"name\":\"Host\",\"value\":\"x\"}]}]}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a\"," ++
        "\"headers\":[{\"name\":\"Proxy-Authorization\",\"value\":\"x\"}]}]}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a\"," ++
        "\"headers\":[{\"name\":\"X-A\",\"value\":\"1\"},{\"name\":\"x-a\",\"value\":\"2\"}]}]" ++
        "}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"GET\",\"path\":\"/a\"," ++
        "\"headers\":[{\"name\":\"X-A\",\"value\":\"a\\r\\nb\"}]}]}");
}

test "plugin service: the batch size, the method and the timeout are checked" {
    try expect_refused("{\"kind\":\"http\",\"requests\":[]}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[" ++ comptime gets(17) ++ "]}");
    try testing.expectEqual(
        @as(?[]const u8, null),
        try parse_test("{\"kind\":\"http\",\"requests\":[" ++ comptime gets(16) ++ "]}"),
    );
    try expect_refused("{\"kind\":\"http\",\"requests\":[{\"method\":\"HEAD\",\"path\":\"/a\"}]}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[" ++ GET ++ "],\"timeout_ms\":60001}");
    try expect_refused("{\"kind\":\"http\",\"requests\":[" ++ GET ++ "],\"other\":1}");
}

test "plugin service: a WebSocket operation is refused" {
    try expect_refused(
        "{\"kind\":\"websocket\",\"path\":\"/events\",\"messages\":[],\"receive\":1}",
    );
}

test "plugin service: a base that is not one exact origin fails before any send" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: FakeService = .{ .envelope = TWO_GETS };
    var transport: FakeTransport = .{ .statuses = &.{ 200, 200 } };
    const credentials: FakeCredentials = .{ .value = "k1" };
    const outcome = try call(
        arena.allocator(),
        plugin.plugin(),
        "t",
        .{ .base = "ftp://h", .key_env = "KEY" },
        "{}",
        .{ .transport = transport.transport(), .credentials = credentials.credentials() },
        null,
    );
    try testing.expect(outcome.is_error and transport.sent == 0);
    try testing.expectEqualStrings("plugin service: invalid service origin", outcome.text);
}

test "plugin service: a credential with a space or a control byte is refused" {
    try check_credential("abc123");
    try testing.expectError(error.CredentialByte, check_credential("a b"));
    try testing.expectError(error.CredentialByte, check_credential("a\nb"));
    try testing.expectError(error.CredentialLength, check_credential(""));
}

/// A service plugin: `tool.t` returns `envelope`; `tool.t.response` keeps its input and
/// returns `result`.
const FakeService = struct {
    envelope: []const u8,
    result: []const u8 = "{\"ok\":true}",
    response_input: []const u8 = "",

    fn plugin(fake: *FakeService) Plugin {
        return .{ .context = fake, .invoke_fn = run };
    }

    fn run(
        context: *anyopaque,
        arena: Allocator,
        operation: []const u8,
        input: []const u8,
        _: Plugin.Payload,
    ) Allocator.Error!Plugin.Outcome {
        const fake: *FakeService = @ptrCast(@alignCast(context));
        if (std.mem.eql(u8, operation, "tool.t"))
            return .{ .is_error = false, .text = fake.envelope };
        fake.response_input = try arena.dupe(u8, input);
        return .{ .is_error = false, .text = fake.result };
    }
};

/// Answers each request with the next status of `statuses` and counts the sends.
const FakeTransport = struct {
    statuses: []const u16,
    sent: u32 = 0,

    fn transport(fake: *FakeTransport) Transport {
        return .{ .context = fake, .send_fn = send, .exchange_fn = exchange };
    }

    fn exchange(
        _: *anyopaque,
        _: Allocator,
        _: WebSocket,
    ) Transport.WebSocketError![]const []const u8 {
        return error.Transport;
    }

    fn send(context: *anyopaque, _: Allocator, _: Send) Transport.Error!Response {
        const fake: *FakeTransport = @ptrCast(@alignCast(context));
        defer fake.sent += 1;
        return .{ .status = fake.statuses[fake.sent], .body = "ok" };
    }
};

/// One credential, `KEY`, with `value`.
const FakeCredentials = struct {
    value: []const u8,

    fn credentials(fake: *const FakeCredentials) Credentials {
        return .{ .context = fake, .get_fn = get };
    }

    fn get(context: *const anyopaque, name: []const u8) ?[]const u8 {
        const fake: *const FakeCredentials = @ptrCast(@alignCast(context));
        return if (std.mem.eql(u8, name, "KEY")) fake.value else null;
    }
};

const TWO_GETS = "{\"kind\":\"http\",\"requests\":[" ++ GET ++ "," ++ GET ++ "]}";

fn call_test(
    arena: Allocator,
    plugin: *FakeService,
    transport: *FakeTransport,
    key_env: []const u8,
    value: []const u8,
) !Plugin.Outcome {
    const credentials: FakeCredentials = .{ .value = value };
    return call(
        arena,
        plugin.plugin(),
        "t",
        .{ .base = "https://h", .key_env = key_env },
        "{}",
        .{ .transport = transport.transport(), .credentials = credentials.credentials() },
        null,
    );
}

test "plugin service: credential: a key_env that is not set fails with the fixed text and sends nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: FakeService = .{ .envelope = TWO_GETS };
    var transport: FakeTransport = .{ .statuses = &.{ 200, 200 } };
    const outcome = try call_test(arena.allocator(), &plugin, &transport, "OTHER", "k1");
    try testing.expect(outcome.is_error and transport.sent == 0);
    try testing.expectEqualStrings(Failure.no_credential.text(), outcome.text);
}

test "plugin service: credential: an empty key_env value fails with the fixed text and sends nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: FakeService = .{ .envelope = TWO_GETS };
    var transport: FakeTransport = .{ .statuses = &.{ 200, 200 } };
    const outcome = try call_test(arena.allocator(), &plugin, &transport, "KEY", "");
    try testing.expect(outcome.is_error and transport.sent == 0);
    try testing.expectEqualStrings(Failure.no_credential.text(), outcome.text);
}

test "plugin service: responses: a non-2xx status is a response and the later requests still run" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: FakeService = .{ .envelope = TWO_GETS };
    var transport: FakeTransport = .{ .statuses = &.{ 500, 200 } };
    _ = try call_test(arena.allocator(), &plugin, &transport, "KEY", "k1");
    try testing.expectEqual(@as(u32, 2), transport.sent);
}

test "plugin service: responses: the response callback gets the statuses and bodies in order, never the credential" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: FakeService = .{ .envelope = TWO_GETS };
    var transport: FakeTransport = .{ .statuses = &.{ 500, 200 } };
    _ = try call_test(arena.allocator(), &plugin, &transport, "KEY", "k1");
    try testing.expectEqualStrings(
        "{\"responses\":[{\"status\":500,\"body\":\"ok\"},{\"status\":200,\"body\":\"ok\"}]}",
        plugin.response_input,
    );
}

test "plugin service: result: a final result over 1 MiB fails" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const big = try arena.allocator().alloc(u8, Plugin.PAYLOAD_BYTES_MAX + 1);
    @memset(big, ' ');
    var plugin: FakeService = .{ .envelope = TWO_GETS, .result = big };
    var transport: FakeTransport = .{ .statuses = &.{ 200, 200 } };
    const outcome = try call_test(arena.allocator(), &plugin, &transport, "KEY", "k1");
    try testing.expect(outcome.is_error);
    try testing.expectEqualStrings(Failure.response_transform.text(), outcome.text);
}

/// Answers one request and records its head.
const FakeServer = struct {
    listener: std.Io.net.Server,
    port: u16,
    status: std.http.Status = .found,
    body: []const u8 = "moved",
    header_name: []const u8 = "location",
    header_value: []const u8 = "http://127.0.0.1:1/x",
    head: [1024]u8 = undefined,
    head_len: u16 = 0,

    fn serve(fake: *FakeServer, io: Io) void {
        const connection = fake.listener.accept(io) catch return;
        defer connection.close(io);
        var in_buffer: [4096]u8 = undefined;
        var out_buffer: [4096]u8 = undefined;
        var reader = connection.reader(io, &in_buffer);
        var writer = connection.writer(io, &out_buffer);
        var server: std.http.Server = .init(&reader.interface, &writer.interface);
        var request = server.receiveHead() catch return;
        const head = request.head_buffer;
        fake.head_len = @intCast(@min(head.len, fake.head.len));
        @memcpy(fake.head[0..fake.head_len], head[0..fake.head_len]);
        request.respond(
            fake.body,
            .{
                .status = fake.status,
                .extra_headers = &.{.{ .name = fake.header_name, .value = fake.header_value }},
            },
        ) catch return;
    }
};

test "plugin service: the http transport adds the credential and does not follow a redirect" {
    const io = testing.io;
    var address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var fake: FakeServer = .{ .listener = try address.listen(
        io,
        .{ .reuse_address = true },
    ), .port = 0 };
    defer fake.listener.deinit(io);
    fake.port = fake.listener.socket.address.getPort();
    var serving = try io.concurrent(FakeServer.serve, .{ &fake, io });
    defer serving.cancel(io);
    var http: HttpTransport = .init(testing.allocator, io);
    defer http.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const origin = try arena.print("http://127.0.0.1:{d}", .{fake.port});
    const response = try http.transport().send(arena, .{
        .method = .GET,
        .origin = origin,
        .url = try arena.print("{s}/rest/search?q=a", .{origin}),
        .headers = &.{.{ .name = "X-Test", .value = "1" }},
        .body = null,
        .authorization = "Bearer k1",
        .timeout_ms = 5000,
    });
    serving.await(io);
    try testing.expectEqual(@as(u16, 302), response.status);
    try testing.expectEqualStrings("moved", response.body);
    const head = fake.head[0..fake.head_len];
    try testing.expect(std.mem.startsWith(u8, head, "GET /rest/search?q=a HTTP/1.1"));
    try testing.expect(std.mem.find(u8, head, "authorization: Bearer k1") != null);
    try testing.expect(std.mem.find(u8, head, "X-Test: 1") != null);
}

// reference: src/agent/usage_merge_test.odin:91 (test_usage_retry_after; std.http parses
// headers directly, so the curl usage_split cases are omitted and their value is tested).
test "plugin service: Retry-After accepts seconds and HTTP dates" {
    const now: i64 = 1445412480000; // Wed, 21 Oct 2015 07:28:00 GMT
    try testing.expectEqual(@as(u32, 120_000), retry_after_ms("120", now));
    try testing.expectEqual(@as(u32, 7_000), retry_after_ms(" 7 ", now));
    try testing.expectEqual(
        @as(u32, 90_000),
        retry_after_ms("Wed, 21 Oct 2015 07:29:30 GMT", now),
    );
    try testing.expectEqual(
        @as(u32, 0),
        retry_after_ms("Wed, 21 Oct 2015 07:20:00 GMT", now),
    ); // past
    try testing.expectEqual(@as(u32, 0), retry_after_ms("", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("soon", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("-5", now));
    // the 1 h cap, also for a number that would overflow once in ms, and for a far date
    try testing.expectEqual(RETRY_AFTER_MS_MAX, retry_after_ms("7200", now));
    try testing.expectEqual(RETRY_AFTER_MS_MAX, retry_after_ms("9223372036854775", now));
    try testing.expectEqual(
        RETRY_AFTER_MS_MAX,
        retry_after_ms("Thu, 22 Oct 2015 07:28:00 GMT", now),
    );
    try testing.expectEqual(@as(u32, 0), retry_after_ms("%header{retry-after}", now));
}

// reference: src/agent/usage_merge_test.odin:91 (live HttpTransport 429 Retry-After date
// using io wall clock; also checks invalid IMF-fixdate fields return 0).
test "plugin service: the http transport reads Retry-After HTTP dates on 429" {
    const now: i64 = 1445412480000; // Wed, 21 Oct 2015 07:28:00 GMT
    try testing.expectEqual(@as(u32, 0), retry_after_ms("Wed, 21 Oct 2015 07:29:30 UTC", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("Wed, 29 Feb 2015 07:29:30 GMT", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("Wed, 21 Foo 2015 07:29:30 GMT", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("Wed, 21 Oct 2015 24:00:00 GMT", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("Wed, 21 Oct 2015 07:29 GMT", now));
    try testing.expectEqual(@as(u32, 0), retry_after_ms("Wed, 21 Oct 2015 07:29:30 GMT x", now));

    const io = testing.io;
    const cases = [_]struct { value: []const u8, expected: ?u32 }{
        .{ .value = "Fri, 31 Dec 2099 23:59:59 GMT", .expected = RETRY_AFTER_MS_MAX },
        .{ .value = "Wed, 21 Oct 2015 07:20:00 GMT", .expected = null },
    };
    for (cases) |case| {
        var address = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
        var fake: FakeServer = .{
            .listener = try address.listen(io, .{ .reuse_address = true }),
            .port = 0,
            .status = .too_many_requests,
            .body = "",
            .header_name = "Retry-After",
            .header_value = case.value,
        };
        defer fake.listener.deinit(io);
        fake.port = fake.listener.socket.address.getPort();
        var serving = try io.concurrent(FakeServer.serve, .{ &fake, io });
        defer serving.cancel(io);
        var http: HttpTransport = .init(testing.allocator, io);
        defer http.deinit();
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const origin = try arena.print("http://127.0.0.1:{d}", .{fake.port});
        const response = try http.transport().send(arena, .{
            .method = .GET,
            .origin = origin,
            .url = try arena.print("{s}/usage", .{origin}),
            .headers = &.{},
            .body = null,
            .authorization = "Bearer k1",
            .timeout_ms = 5000,
            .usage_body_bytes_max = 4096,
        });
        serving.await(io);
        try testing.expectEqual(@as(u16, 429), response.status);
        try testing.expectEqual(case.expected, response.retry_after_ms);
    }
}
