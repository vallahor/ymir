//! The JSON-RPC 2.0 envelope of one wire line: a request (id and method), a notification
//! (method only), or a reply (id and one of result and error).
//!
//! The parser reads the top-level members without a parse tree: `params`, `result` and the id
//! stay the bytes that came, so a router forwards them as they are. `jsonrpc` is optional on
//! input; when present it must be "2.0". A line that is not JSON fails with `parse`; JSON that
//! is not a JSON-RPC message fails with `invalid_request`.

const std = @import("std");
const assert = std.debug.assert;
const scan = @import("scan.zig");
const members = @import("members.zig");
const codec = @import("codec.zig");
const errors = @import("errors.zig");

pub const Raw = codec.Raw;

/// The most top-level members of a message. A JSON-RPC message has five; more is not a
/// message this server reads.
pub const MEMBERS_MAX: u32 = 32;

pub const MessageKind = enum { request, notification, reply };

/// A parsed message. Its slices are views of the line or live in the arena.
pub const Message = struct {
    kind: MessageKind,
    /// The id as it came (a number or a string). Empty for a notification and for a reply
    /// whose id is null.
    id: Raw = .{},
    method: []const u8 = "",
    /// The params object as it came; empty when absent or null.
    params: Raw = .{},
    result: Raw = .{},
    @"error": ?errors.RpcError = null,
};

/// The error reply to a line that is not a message, and the id to send it with (empty: null).
pub const Failure = struct {
    id: Raw = .{},
    rpc_error: errors.RpcError,
};

pub const Parsed = union(enum) {
    message: Message,
    failure: Failure,
};

fn failure(kind: errors.ErrorKind, message: []const u8, id: Raw) Parsed {
    return .{ .failure = .{ .id = id, .rpc_error = errors.rpc_error(kind, message) } };
}

/// Parses one line (without its line end). Unescaped strings live in `arena`.
pub fn parse(line: []const u8, arena: std.mem.Allocator) error{OutOfMemory}!Parsed {
    var buffer: [MEMBERS_MAX]members.Member = undefined;
    const list = members.members(line, &buffer) catch |err| switch (err) {
        error.NotAnObject => {
            if (is_json(line)) return failure(.invalid_request, "not an object", .{});
            return failure(.parse, "not JSON", .{});
        },
        error.TooManyMembers => return failure(.invalid_request, "too many members", .{}),
        error.SyntaxError, error.TooDeep, error.TrailingData => return failure(
            .parse,
            "not JSON",
            .{},
        ),
    };
    assert(list.len <= buffer.len);
    if (members.find(list, "jsonrpc")) |version| {
        if (version.kind != .string or !std.mem.eql(u8, try string(version, arena), "2.0")) {
            return failure(.invalid_request, "jsonrpc is not \"2.0\"", .{});
        }
    }
    const id_member = members.find(list, "id");
    var id: Raw = .{};
    if (id_member) |member| switch (member.kind) {
        .number => {
            _ = members.integer(member) catch {
                return failure(.invalid_request, "id is not a string or an integer", .{});
            };
            id = .{ .json = member.value };
        },
        .string => id = .{ .json = member.value },
        .null => {},
        else => return failure(.invalid_request, "id is not a string or an integer", .{}),
    };
    if (members.find(list, "method")) |method_member| {
        if (method_member.kind != .string)
            return failure(.invalid_request, "method is not a string", id);
        const method = try string(method_member, arena);
        if (method.len == 0) return failure(.invalid_request, "method is not a string", id);
        if (id_member != null and id.json.len == 0)
            return failure(.invalid_request, "id is null", .{});
        var params: Raw = .{};
        if (members.find(list, "params")) |params_member| switch (params_member.kind) {
            .object => params = .{ .json = params_member.value },
            .null => {},
            else => return failure(.invalid_request, "params is not an object", id),
        };
        return .{ .message = .{
            .kind = if (id_member != null) .request else .notification,
            .id = id,
            .method = method,
            .params = params,
        } };
    }
    if (id_member == null) return failure(.invalid_request, "no method and no id", .{});
    const result = members.find(list, "result");
    const error_member = members.find(list, "error");
    if ((result == null) == (error_member == null)) {
        return failure(.invalid_request, "a reply needs one of result and error", id);
    }
    if (result) |member|
        return .{ .message = .{ .kind = .reply, .id = id, .result = .{ .json = member.value } } };
    assert(error_member != null);
    const rpc_error = try decode_rpc_error(error_member.?.value, arena) orelse {
        return failure(.invalid_request, "error is not {code, message}", id);
    };
    return .{ .message = .{ .kind = .reply, .id = id, .@"error" = rpc_error } };
}

fn is_json(text: []const u8) bool {
    const start = scan.skip_whitespace(text, 0);
    if (start >= text.len) return false;
    const end = scan.value_end(text, start) catch return false;
    return scan.skip_whitespace(text, end) == text.len;
}

fn string(member: members.Member, arena: std.mem.Allocator) error{OutOfMemory}![]const u8 {
    assert(member.kind == .string);
    return members.string(member, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.WrongKind => unreachable,
    };
}

/// An error object; null when it has no integer code and string message. A `data` that this
/// server cannot read (a kind it does not know) is dropped; code and message stay.
fn decode_rpc_error(
    text: []const u8,
    arena: std.mem.Allocator,
) error{OutOfMemory}!?errors.RpcError {
    const Head = struct { code: i64, message: []const u8, data: Raw = .{} };
    const head = codec.decode(Head, arena, text, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    var rpc_error: errors.RpcError = .{ .code = head.code, .message = head.message };
    if (head.data.json.len > 0) {
        rpc_error.data = codec.decode(
            errors.ErrorData,
            arena,
            head.data.json,
            null,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => null,
        };
    }
    return rpc_error;
}

pub fn ParamsOf(comptime T: type) type {
    return union(enum) {
        params: T,
        failure: errors.RpcError,
    };
}

/// Reads a message's params into a `T`. Absent params read as an empty object. A bad member
/// gives `invalid_params` with `data.path` naming it and the message "path: reason".
pub fn decode_params(
    comptime T: type,
    message: Message,
    arena: std.mem.Allocator,
) error{OutOfMemory}!ParamsOf(T) {
    const text = if (message.params.json.len == 0) "{}" else message.params.json;
    var diagnostic: codec.Diagnostic = .{};
    if (codec.decode(T, arena, text, &diagnostic)) |value| {
        return .{ .params = value };
    } else |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
    }
    const path = try arena.dupe(u8, diagnostic.path());
    var rpc_error = errors.rpc_error(
        .invalid_params,
        try arena.print("{s}: {s}", .{ path, diagnostic.reason }),
    );
    assert(rpc_error.data != null);
    rpc_error.data.?.path = path;
    return .{ .failure = rpc_error };
}

/// The error reply to a method the API does not name. `method` is borrowed.
pub fn method_not_found(method: []const u8) errors.RpcError {
    var rpc_error = errors.rpc_error(.method_not_found, "unknown method");
    rpc_error.data.?.method = method;
    return rpc_error;
}

const testing = std.testing;
const event = @import("event.zig");
const methods = @import("methods.zig");
const protocol = @import("protocol.zig");

fn expect_message(parsed: Parsed) !Message {
    return switch (parsed) {
        .message => |message| message,
        .failure => |value| {
            std.debug.print("unexpected failure: {s}\n", .{value.rpc_error.message});
            return error.TestUnexpectedResult;
        },
    };
}

test "envelope: requests, notifications and replies" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var message = try expect_message(try parse(
        "{\"id\":1,\"method\":\"turn/start\",\"params\":{\"session\":\"s\",\"input\":{\"text\":" ++
            "\"x\"}}}",
        arena,
    ));
    try testing.expectEqual(MessageKind.request, message.kind);
    try testing.expectEqualStrings("1", message.id.json);
    try testing.expectEqualStrings("turn/start", message.method);
    try testing.expectEqualStrings(
        "{\"session\":\"s\",\"input\":{\"text\":\"x\"}}",
        message.params.json,
    );
    message = try expect_message(
        try parse("{\"jsonrpc\":\"2.0\",\"method\":\"initialized\"}", arena),
    );
    try testing.expectEqual(MessageKind.notification, message.kind);
    try testing.expectEqual(@as(usize, 0), message.id.json.len);
    try testing.expectEqual(@as(usize, 0), message.params.json.len);
    message = try expect_message(try parse("{\"method\":\"x\",\"params\":null}", arena));
    try testing.expectEqual(@as(usize, 0), message.params.json.len);
    message = try expect_message(
        try parse("{\"id\":\"r_1\",\"result\":{\"decision\":\"once\"}}", arena),
    );
    try testing.expectEqual(MessageKind.reply, message.kind);
    try testing.expectEqualStrings("\"r_1\"", message.id.json);
    try testing.expectEqualStrings("{\"decision\":\"once\"}", message.result.json);
    message = try expect_message(try parse(
        "{\"id\":2,\"error\":{\"code\":-32005," ++
            "\"message\":\"gone\",\"data\":{\"kind\":\"cursor_gone\",\"last_seq\":9,\"new\":1}}}",
        arena,
    ));
    const gone = message.@"error".?;
    try testing.expectEqual(@as(i64, -32005), gone.code);
    try testing.expectEqualStrings("gone", gone.message);
    try testing.expectEqual(@as(i64, 9), gone.data.?.last_seq.?);
    // A data this server cannot read keeps the code and the message.
    message = try expect_message(try parse(
        "{\"id\":2,\"error\":{\"code\":-32050,\"message\":\"new\",\"data\":{\"kind\":\"from_v2\"" ++
            "}}}",
        arena,
    ));
    try testing.expect(message.@"error".?.data == null);
    try testing.expectEqualStrings("new", message.@"error".?.message);
    try testing.expect(errors.ErrorKind.from_code(message.@"error".?.code) == null);
}

test "envelope: bad lines" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { line: []const u8, kind: errors.ErrorKind, id: []const u8 = "" }{
        .{ .line = "{\"id\":1,\"method\":", .kind = .parse },
        .{ .line = "[1,", .kind = .parse },
        .{ .line = "{} x", .kind = .parse },
        .{ .line = "", .kind = .parse },
        .{ .line = "[1,2]", .kind = .invalid_request },
        .{ .line = "{\"jsonrpc\":\"1.0\",\"method\":\"x\"}", .kind = .invalid_request },
        .{ .line = "{\"jsonrpc\":2,\"method\":\"x\"}", .kind = .invalid_request },
        .{ .line = "{\"id\":true,\"method\":\"x\"}", .kind = .invalid_request },
        .{ .line = "{\"id\":1.5,\"method\":\"x\"}", .kind = .invalid_request },
        .{ .line = "{\"id\":null,\"method\":\"x\"}", .kind = .invalid_request },
        .{ .line = "{\"id\":1,\"method\":\"\"}", .kind = .invalid_request, .id = "1" },
        .{ .line = "{\"id\":1,\"method\":7}", .kind = .invalid_request, .id = "1" },
        .{
            .line = "{\"id\":1,\"method\":\"x\",\"params\":[1]}",
            .kind = .invalid_request,
            .id = "1",
        },
        .{
            .line = "{\"id\":1,\"result\":1,\"error\":{\"code\":1,\"message\":\"\"}}",
            .kind = .invalid_request,
            .id = "1",
        },
        .{ .line = "{\"id\":1}", .kind = .invalid_request, .id = "1" },
        .{
            .line = "{\"id\":\"a\",\"error\":{\"code\":\"x\",\"message\":\"\"}}",
            .kind = .invalid_request,
            .id = "\"a\"",
        },
        .{ .line = "{\"result\":1}", .kind = .invalid_request },
    };
    for (cases) |case| {
        const parsed = try parse(case.line, arena);
        switch (parsed) {
            .message => {
                std.debug.print("{s}: parsed as a message\n", .{case.line});
                return error.TestUnexpectedResult;
            },
            .failure => |value| {
                try testing.expectEqual(case.kind, value.rpc_error.data.?.kind);
                try testing.expectEqual(case.kind.code(), value.rpc_error.code);
                try testing.expectEqualStrings(case.id, value.id.json);
            },
        }
    }
}

test "envelope: unknown method, bad params and the request writer" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // An unknown method gets method_not_found with its name.
    const unknown = try expect_message(try parse("{\"id\":3,\"method\":\"nope/x\"}", arena));
    try testing.expect(methods.find(unknown.method) == null);
    try event.write_error(&out.writer, unknown.id, method_not_found(unknown.method));
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":3,"error":{"code":-32601,"message":"unknown method","data":{"kind":"method_not_found","method":"nope/x"}}}
    , out.written());
    // Bad params name the member.
    const bad = try expect_message(try parse(
        "{\"id\":4,\"method\":\"turn/start\",\"params\":{\"session\":\"s\",\"input\":{}}}",
        arena,
    ));
    switch (try decode_params(protocol.TurnStartParams, bad, arena)) {
        .params => return error.TestUnexpectedResult,
        .failure => |rpc_error| {
            try testing.expectEqual(@as(i64, -32602), rpc_error.code);
            try testing.expectEqualStrings("input.text", rpc_error.data.?.path.?);
            try testing.expectEqualStrings("input.text: missing", rpc_error.message);
        },
    }
    // Absent params read as an empty object.
    const empty = try expect_message(try parse("{\"id\":5,\"method\":\"initialized\"}", arena));
    switch (try decode_params(protocol.Empty, empty, arena)) {
        .params => {},
        .failure => return error.TestUnexpectedResult,
    }
    switch (try decode_params(protocol.SessionParams, empty, arena)) {
        .params => return error.TestUnexpectedResult,
        .failure => |rpc_error| try testing.expectEqualStrings("session", rpc_error.data.?.path.?),
    }
    const good = try expect_message(
        try parse("{\"id\":6,\"method\":\"session/read\",\"params\":{\"session\":\"s_1\"}}", arena),
    );
    switch (try decode_params(protocol.SessionParams, good, arena)) {
        .params => |params| try testing.expectEqualStrings("s_1", params.session),
        .failure => return error.TestUnexpectedResult,
    }
    out.clearRetainingCapacity();
    try event.write_request(&out.writer, 7, "request/approval", protocol.Request{
        .request = "rq",
        .session = "s",
        .kind = .command,
        .available_decisions = &.{ .once, .deny },
    });
    try testing.expectEqualStrings(
        \\{"jsonrpc":"2.0","id":7,"method":"request/approval","params":{"request":"rq","session":"s","kind":"command","available_decisions":["once","deny"]}}
    , out.written());
}
