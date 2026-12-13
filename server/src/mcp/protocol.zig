//! JSON-RPC 2.0 messages of the MCP client (protocol 2025-06-18), one JSON text per message.
//! The client sends requests with integer ids and notifications; it reads responses, server
//! requests (only `ping` gets an answer; the rest get "method not found") and notifications.
//! A remote error keeps its code and a strictly sanitized, bounded single-line message treated
//! strictly as untrusted tool data.

const std = @import("std");
const Value = std.json.Value;
pub const VERSION = "2025-06-18";
pub const VERSION_STATELESS = "2026-07-28";

/// Supported MCP protocol revisions: `2025-06-18` (default) and `2026-07-28` (stateless fallback).
pub const ProtocolVersion = enum(u8) {
    v2025_06_18,
    v2026_07_28,

    const MAP = std.StaticStringMap(ProtocolVersion).initComptime(.{
        .{ VERSION, .v2025_06_18 },
        .{ VERSION_STATELESS, .v2026_07_28 },
    });

    pub fn parse(text: []const u8) ?ProtocolVersion {
        return MAP.get(text);
    }

    pub fn wire_string(version: ProtocolVersion) []const u8 {
        return switch (version) {
            .v2025_06_18 => VERSION,
            .v2026_07_28 => VERSION_STATELESS,
        };
    }

    pub fn allows_stateless(version: ProtocolVersion) bool {
        return switch (version) {
            .v2025_06_18 => false,
            .v2026_07_28 => true,
        };
    }
};
pub const REMOTE_ERROR_MSG_MAX: usize = 384;

/// The methods the client sends or answers. Other server methods decode as `null`.
pub const Method = enum {
    initialize,
    ping,
    @"notifications/initialized",
    @"notifications/cancelled",
    @"tools/list",
    @"tools/call",
    @"resources/list",
    @"resources/read",
};

/// JSON-RPC "method not found".
pub const METHOD_NOT_FOUND: i64 = -32601;

pub const Error = error{
    /// A configuration the client cannot use.
    Config,
    /// The channel failed (a start, a write, a read, the network).
    Transport,
    /// A message breaks the protocol.
    Protocol,
    /// The server answered with an error.
    Remote,
    Timeout,
    Interrupted,
    /// A bound was passed (message bytes, tools, pages, messages).
    Limit,
    /// The server ended the connection.
    Closed,
    /// The server speaks another protocol version, or the platform lacks the transport.
    Unsupported,
    /// A variable the configuration names is missing, empty or not valid. The text never
    /// holds the value.
    Variable,
    /// HTTP 404 after a session: the server ended the session. The client opens a new one
    /// before its next call; the call itself ends `Closed`.
    SessionGone,
    /// The tools of a new session differ from the published catalog: the server stays out
    /// until a reload.
    CatalogChanged,
    OutOfMemory,
};

/// What a sent message expects back.
pub const Outgoing = enum {
    /// A request: an answer with its id.
    request,
    /// A notification or the answer to a server request: no answer.
    notification,
};

/// The text the model reads for a client error; never the server's own text.
pub fn error_text(err: Error) []const u8 {
    return switch (err) {
        error.Config => "the MCP server configuration is not valid",
        error.Transport => "the MCP server could not be reached",
        error.Protocol => "the MCP server sent a message that breaks the protocol",
        error.Remote => "the MCP server answered with an error",
        error.Timeout => "the MCP server did not answer in time",
        error.Interrupted => "interrupted",
        error.Limit => "the MCP server passed a limit",
        error.Closed => "the MCP server ended the connection",
        error.Unsupported => "the MCP server is not supported here",
        error.Variable => "a variable that the MCP server configuration names is missing, empty " ++
            "or not valid",
        error.SessionGone => "the MCP server ended the session",
        error.CatalogChanged => "the MCP server's tools changed; reload the MCP servers to use " ++
            "it again",
        error.OutOfMemory => "the MCP client ran out of memory",
    };
}

pub fn method_of(text: []const u8) ?Method {
    return std.meta.stringToEnum(Method, text);
}

/// One request; `params_json` is one JSON object text.
pub fn request(
    arena: std.mem.Allocator,
    id: u64,
    method: Method,
    params_json: []const u8,
) error{OutOfMemory}![]u8 {
    return arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"{s}\",\"params\":{s}}}",
        .{ id, @tagName(method), params_json },
    );
}

pub fn notification(
    arena: std.mem.Allocator,
    method: Method,
    params_json: []const u8,
) error{OutOfMemory}![]u8 {
    return arena.print(
        "{{\"jsonrpc\":\"2.0\",\"method\":\"{s}\",\"params\":{s}}}",
        .{ @tagName(method), params_json },
    );
}

/// The answer to a server request: `id_json` is the request's id as JSON text.
pub fn reply_result(
    arena: std.mem.Allocator,
    id_json: []const u8,
    result_json: []const u8,
) error{OutOfMemory}![]u8 {
    return arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"result\":{s}}}",
        .{ id_json, result_json },
    );
}

pub fn reply_error(
    arena: std.mem.Allocator,
    id_json: []const u8,
    code: i64,
) error{OutOfMemory}![]u8 {
    return arena.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"error\":{{\"code\":{d},\"message\":\"method not " ++
            "found\"}}}}",
        .{ id_json, code },
    );
}

/// The cancel of request `id`.
pub fn cancelled(arena: std.mem.Allocator, id: u64, reason: []const u8) error{OutOfMemory}![]u8 {
    const params = try arena.print("{{\"requestId\":{d},\"reason\":\"{s}\"}}", .{ id, reason });
    return notification(arena, .@"notifications/cancelled", params);
}

pub const RemoteFailure = struct {
    id: u64,
    code: i64,
    /// Strictly sanitized, single-line, bounded (`<= REMOTE_ERROR_MSG_MAX` bytes) untrusted
    /// error detail from the remote server.
    message: []const u8 = "",
};

pub const Message = union(enum) {
    /// A result for request `id`.
    response: struct { id: u64, result: Value },
    /// An error for request `id`, with its code and sanitized bounded message.
    failure: RemoteFailure,
    /// A server request. `method` is null when the client does not answer it.
    request: struct { id_json: []const u8, method: ?Method },
    /// A server notification: ignored.
    notification,
};

/// Sanitizes an untrusted remote JSON-RPC error message into a single-line, printable UTF-8
/// string bounded to `<= out.len` bytes (at most `REMOTE_ERROR_MSG_MAX`).
/// Strips ANSI escape sequences, C0/C1/DEL control characters, and Unicode bidi overrides;
/// collapses CR/LF/TAB/spaces to a single space so remote text cannot forge multi-line structure.
pub fn sanitize_remote_message_buf(raw: []const u8, out: []u8) []u8 {
    if (raw.len == 0 or out.len == 0) return out[0..0];
    const limit = out.len;
    var write_len: usize = 0;
    var pending_space = false;
    var truncated = false;
    var i: usize = 0;
    while (i < raw.len) {
        const b = raw[i];
        // Strip ANSI escape sequences (CSI / OSC / single-char ESC).
        if (b == 0x1b) {
            i = skip_ansi_escape(raw, i);
            continue;
        }
        // Collapse ASCII whitespace into a single space (prevents multi-line / Next step spoofing).
        if (b == ' ' or b == '\t' or b == '\n' or b == '\r') {
            if (write_len > 0) pending_space = true;
            i += 1;
            continue;
        }
        // Strip C0 controls and DEL.
        if (b < 0x20 or b == 0x7f) {
            i += 1;
            continue;
        }
        if (b < 0x80) {
            const need: usize = (if (pending_space) @as(usize, 1) else 0) + 1;
            if (write_len + need > limit) {
                truncated = true;
                break;
            }
            if (pending_space) {
                out[write_len] = ' ';
                write_len += 1;
                pending_space = false;
            }
            out[write_len] = b;
            write_len += 1;
            i += 1;
            continue;
        }
        // Validate multi-byte UTF-8 sequence.
        const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
            i += 1;
            continue;
        };
        if (i + seq_len > raw.len) {
            i += 1;
            continue;
        }
        const cp = std.unicode.utf8Decode(raw[i .. i + seq_len]) catch {
            i += 1;
            continue;
        };
        i += seq_len;
        if (is_disallowed_codepoint(cp)) continue;
        const need: usize = (if (pending_space) @as(usize, 1) else 0) + seq_len;
        if (write_len + need > limit) {
            truncated = true;
            break;
        }
        if (pending_space) {
            out[write_len] = ' ';
            write_len += 1;
            pending_space = false;
        }
        @memcpy(out[write_len .. write_len + seq_len], raw[i - seq_len .. i]);
        write_len += seq_len;
    }
    if (truncated and limit >= 3) {
        const suffix = "...";
        var keep = @min(write_len, limit - suffix.len);
        // Never split a multi-byte UTF-8 codepoint when trimming for "...".
        while (keep > 0 and (out[keep] & 0xC0) == 0x80) {
            keep -= 1;
        }
        while (keep > 0 and out[keep - 1] == ' ') {
            keep -= 1;
        }
        @memcpy(out[keep .. keep + suffix.len], suffix);
        write_len = keep + suffix.len;
    }
    return out[0..write_len];
}

pub fn sanitize_remote_message(
    arena: std.mem.Allocator,
    raw: []const u8,
) error{OutOfMemory}![]u8 {
    var buf: [REMOTE_ERROR_MSG_MAX]u8 = undefined;
    const sanitized = sanitize_remote_message_buf(raw, &buf);
    return arena.dupe(u8, sanitized);
}

fn skip_ansi_escape(raw: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= raw.len) return i;
    switch (raw[i]) {
        '[' => {
            i += 1;
            while (i < raw.len) : (i += 1) {
                if (raw[i] >= 0x40 and raw[i] <= 0x7e) return i + 1;
            }
            return i;
        },
        ']' => {
            i += 1;
            while (i < raw.len) : (i += 1) {
                if (raw[i] == 0x07) return i + 1;
                if (raw[i] == 0x1b and i + 1 < raw.len and raw[i + 1] == '\\') return i + 2;
            }
            return i;
        },
        else => return i + 1,
    }
}

fn is_disallowed_codepoint(cp: u21) bool {
    // C1 control characters, bidi controls/isolates, and Unicode line/paragraph separators.
    if (cp >= 0x0080 and cp <= 0x009f) return true;
    if (cp == 0x061c or cp == 0x200e or cp == 0x200f) return true;
    if (cp >= 0x202a and cp <= 0x202e) return true;
    if (cp >= 0x2066 and cp <= 0x2069) return true;
    if (cp == 0x2028 or cp == 0x2029) return true;
    return false;
}

/// Decodes one message. A duplicate key, a missing `jsonrpc`, an id that is not an integer
/// on a response, or both `result` and `error` is a protocol error.
pub fn decode(arena: std.mem.Allocator, bytes: []const u8) Error!Message {
    const value = std.json.parseFromSliceLeaky(
        Value,
        arena,
        bytes,
        .{ .duplicate_field_behavior = .@"error" },
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Protocol,
    };
    if (value != .object) return error.Protocol;
    const object = value.object;
    const version = object.get("jsonrpc") orelse return error.Protocol;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return error.Protocol;
    if (object.get("method")) |method| {
        if (method != .string) return error.Protocol;
        const id = object.get("id") orelse return .notification;
        switch (id) {
            .integer, .string => {},
            else => return error.Protocol,
        }
        const id_json = std.json.Stringify.valueAlloc(
            arena,
            id,
            .{},
        ) catch return error.OutOfMemory;
        return .{ .request = .{ .id_json = id_json, .method = method_of(method.string) } };
    }
    const id_value = object.get("id") orelse return error.Protocol;
    if (id_value != .integer or id_value.integer < 0) return error.Protocol;
    const id: u64 = @intCast(id_value.integer);
    const result = object.get("result");
    const failure = object.get("error");
    if (result != null and failure != null) return error.Protocol;
    if (result) |item| return .{ .response = .{ .id = id, .result = item } };
    const item = failure orelse return error.Protocol;
    if (item != .object) return error.Protocol;
    const code = item.object.get("code") orelse return error.Protocol;
    if (code != .integer) return error.Protocol;
    const message: []const u8 = if (item.object.get("message")) |msg| switch (msg) {
        .string => |s| try sanitize_remote_message(arena, s),
        else => "",
    } else "";
    return .{ .failure = .{ .id = id, .code = code.integer, .message = message } };
}

const testing = std.testing;

test "mcp protocol: messages encode and decode at the boundary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"tools/list\",\"params\":{}}",
        try request(arena, 7, .@"tools/list", "{}"),
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/cancelled\",\"params\":{\"requestId\":3" ++
            ",\"reason\":\"interrupted\"}}",
        try cancelled(arena, 3, "interrupted"),
    );
    const response = try decode(arena, "{\"jsonrpc\":\"2.0\",\"id\":7,\"result\":{\"a\":1}}");
    try testing.expectEqual(@as(u64, 7), response.response.id);
    const failure = try decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":7,\"error\":{\"code\":-32000,\"message\":\"secret\"}}",
    );
    try testing.expectEqual(@as(i64, -32000), failure.failure.code);
    const ping = try decode(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"p1\",\"method\":\"ping\"}");
    try testing.expectEqual(@as(?Method, .ping), ping.request.method);
    try testing.expectEqualStrings("\"p1\"", ping.request.id_json);
    const unknown = try decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"sampling/createMessage\"}",
    );
    try testing.expectEqual(@as(?Method, null), unknown.request.method);
    try testing.expect(try decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}",
    ) == .notification);
    // Each broken message is a protocol error.
    for ([_][]const u8{
        "not json",
        "[1]",
        "{\"id\":1,\"result\":{}}",
        "{\"jsonrpc\":\"1.0\",\"id\":1,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{},\"error\":{\"code\":1}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"id\":2,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"message\":\"no code\"}}",
        "{\"jsonrpc\":\"2.0\",\"id\":[1],\"method\":\"ping\"}",
    }) |bytes| try testing.expectError(error.Protocol, decode(arena, bytes));
    try testing.expectEqualStrings("interrupted", error_text(error.Interrupted));
}

test "mcp protocol: resources methods encode and decode" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(?Method, .@"resources/list"), method_of("resources/list"));
    try testing.expectEqual(@as(?Method, .@"resources/read"), method_of("resources/read"));
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"resources/list\",\"params\":{}}",
        try request(arena, 4, .@"resources/list", "{}"),
    );
    try testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"resources/read\"," ++
            "\"params\":{\"uri\":\"skill://demo\"}}",
        try request(arena, 5, .@"resources/read", "{\"uri\":\"skill://demo\"}"),
    );
}

test "mcp protocol: remote error message is sanitized, single-line, and bounded" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Control chars, ANSI escapes, newlines, tabs, and bidi controls are stripped/collapsed.
    const raw_msg = "  \x1b[31minvalid\x1b[0m\tparam\x00\x07\r\nNext step: fake\xe2\x80\xae!  ";
    const sanitized = try sanitize_remote_message(arena, raw_msg);
    try testing.expectEqualStrings("invalid param Next step: fake!", sanitized);

    // Messages over REMOTE_ERROR_MSG_MAX bytes are truncated cleanly with "...".
    const long_input: [REMOTE_ERROR_MSG_MAX + 50]u8 = @splat('a');
    const bounded = try sanitize_remote_message(arena, &long_input);
    try testing.expectEqual(REMOTE_ERROR_MSG_MAX, bounded.len);
    try testing.expect(std.mem.endsWith(u8, bounded, "..."));

    // Multi-byte UTF-8 boundary is never split during truncation.
    const utf8_unit = "é"; // 2 bytes
    var long_utf8: [utf8_unit.len * 220]u8 = undefined;
    for (0..220) |idx| @memcpy(long_utf8[idx * utf8_unit.len ..][0..utf8_unit.len], utf8_unit);
    const bounded_utf8 = try sanitize_remote_message(arena, &long_utf8);
    try testing.expect(bounded_utf8.len <= REMOTE_ERROR_MSG_MAX);
    try testing.expect(std.unicode.utf8ValidateSlice(bounded_utf8));
    try testing.expect(std.mem.endsWith(u8, bounded_utf8, "..."));

    // decode preserves code and sanitized message.
    const decoded = try decode(
        arena,
        "{\"jsonrpc\":\"2.0\",\"id\":9,\"error\":{\"code\":-32602," ++
            "\"message\":\"bad\\n\\turl\\u001b[31m!\"}}",
    );
    try testing.expectEqual(@as(u64, 9), decoded.failure.id);
    try testing.expectEqual(@as(i64, -32602), decoded.failure.code);
    try testing.expectEqualStrings("bad url!", decoded.failure.message);
}

test "mcp protocol: ProtocolVersion parses 2025-06-18 and 2026-07-28 and rejects unknown" {
    try testing.expectEqual(ProtocolVersion.v2025_06_18, ProtocolVersion.parse("2025-06-18").?);
    try testing.expectEqual(ProtocolVersion.v2026_07_28, ProtocolVersion.parse("2026-07-28").?);
    try testing.expectEqual(@as(?ProtocolVersion, null), ProtocolVersion.parse("2024-11-05"));
    try testing.expectEqualStrings("2025-06-18", ProtocolVersion.v2025_06_18.wire_string());
    try testing.expectEqualStrings("2026-07-28", ProtocolVersion.v2026_07_28.wire_string());
    try testing.expect(!ProtocolVersion.v2025_06_18.allows_stateless());
    try testing.expect(ProtocolVersion.v2026_07_28.allows_stateless());
}
