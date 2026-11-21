//! The one error table of the wire: each kind with its JSON-RPC code. A reply error is
//! `{"code":N,"message":S,"data":{"kind":K,...}}`.

const std = @import("std");
const methods = @import("methods.zig");

pub const ErrorKind = enum(u8) {
    parse,
    invalid_request,
    method_not_found,
    invalid_params,
    internal,
    overloaded,
    not_initialized,
    forbidden,
    unsupported,
    cursor_gone,
    conflict,
    setting_scope,
    not_found,
    unauthorized,

    /// The JSON-RPC code of the kind. The codes from -32700 to -32603 are the JSON-RPC 2.0
    /// specification's; the others are the session API's own.
    pub fn code(kind: ErrorKind) i32 {
        return switch (kind) {
            .parse => -32700,
            .invalid_request => -32600,
            .method_not_found => -32601,
            .invalid_params => -32602,
            .internal => -32603,
            .overloaded => -32001,
            .not_initialized => -32002,
            .forbidden => -32003,
            .unsupported => -32004,
            .cursor_gone => -32005,
            .conflict => -32006,
            .setting_scope => -32007,
            .not_found => -32008,
            .unauthorized => -32009,
        };
    }

    /// The kind of a code; null for a code the table does not name.
    pub fn from_code(value: i64) ?ErrorKind {
        inline for (comptime std.enums.values(ErrorKind)) |kind| {
            if (kind.code() == value) return kind;
        }
        return null;
    }
};

/// conflict: why, for the methods that name it.
pub const ConflictReason = enum { busy, changed_outside };

/// `error.data`: the kind and the members some kinds add.
pub const ErrorData = struct {
    kind: ErrorKind,
    /// overloaded: when to try again.
    retry_after_ms: ?i64 = null,
    /// forbidden: the least level of the method.
    need: ?methods.Level = null,
    /// unsupported: what is missing.
    capability: ?[]const u8 = null,
    /// cursor_gone: the oldest seq the server keeps.
    last_seq: ?i64 = null,
    /// method_not_found: the method.
    method: ?[]const u8 = null,
    /// invalid_params: the member that failed, as `input.text`.
    path: ?[]const u8 = null,
    /// conflict: why (`files/undo`).
    reason: ?ConflictReason = null,
    /// conflict `changed_outside`: the paths.
    files: ?[]const []const u8 = null,
};

/// The `error` member of a reply.
pub const RpcError = struct {
    code: i64,
    message: []const u8,
    data: ?ErrorData = null,
};

/// An error of `kind` with its code and `data.kind` set. `message` is borrowed.
pub fn rpc_error(kind: ErrorKind, message: []const u8) RpcError {
    return .{ .code = kind.code(), .message = message, .data = .{ .kind = kind } };
}

test "errors: every code maps back to its kind" {
    const testing = std.testing;
    for (std.enums.values(ErrorKind)) |kind| {
        try testing.expectEqual(kind, ErrorKind.from_code(kind.code()).?);
    }
    try testing.expectEqual(@as(?ErrorKind, null), ErrorKind.from_code(-1));
    try testing.expectEqual(@as(i32, -32002), ErrorKind.not_initialized.code());
}
