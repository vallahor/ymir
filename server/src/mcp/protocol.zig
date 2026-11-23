//! JSON-RPC 2.0 messages of the MCP client (protocol 2025-06-18), one JSON text per message.
//! The client sends requests with integer ids and notifications; it reads responses, server
//! requests (only `ping` gets an answer; the rest get "method not found") and notifications.
//! A remote error keeps only its code: its text never reaches the model.

const std = @import("std");
const Value = std.json.Value;

pub const VERSION = "2025-06-18";

/// The methods the client sends or answers. Other server methods decode as `null`.
pub const Method = enum {
    initialize,
    ping,
    @"notifications/initialized",
    @"notifications/cancelled",
    @"tools/list",
    @"tools/call",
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

pub const Message = union(enum) {
    /// A result for request `id`.
    response: struct { id: u64, result: Value },
    /// An error for request `id`; only the code is kept.
    failure: struct { id: u64, code: i64 },
    /// A server request; `method` is null for a method the client does not know.
    request: struct { id_json: []const u8, method: ?Method },
    notification,
};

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
    return .{ .failure = .{ .id = id, .code = code.integer } };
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
