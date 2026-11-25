//! The one call shape of every plugin, Lua or native: an operation name, its JSON input, and
//! one outcome back. Callers (the registration, the custom wire, the plugin check) reach a
//! plugin only through `Plugin`, so a test passes a fake.

const Plugin = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;

context: *anyopaque,
invoke_fn: *const fn (
    context: *anyopaque,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Payload,
) Allocator.Error!Outcome,

/// The most bytes of one operation's input or output.
pub const PAYLOAD_BYTES_MAX: u32 = 1 << 20;
/// The most bytes of a provider request body that a request hook gets or returns: the request
/// size limit of the Anthropic Messages API.
pub const REQUEST_BODY_BYTES_MAX: u32 = 32 << 20;
/// The most bytes of a provider hook's input or output on a built wire. Escaping as a JSON
/// string at most doubles a JSON body; the url, headers, model and credential fit in
/// `PAYLOAD_BYTES_MAX`.
pub const PROVIDER_CALL_BYTES_MAX: u32 = 2 * REQUEST_BODY_BYTES_MAX + PAYLOAD_BYTES_MAX;

/// The size class of one call's input and output.
pub const Payload = enum {
    /// Every operation but a provider request hook.
    standard,
    /// A provider hook on a built wire: the request hook holds the whole request body of a
    /// call, the response hook the answer and the request's tools.
    provider_call,

    pub fn bytes_max(payload: Payload) u32 {
        return switch (payload) {
            .standard => PAYLOAD_BYTES_MAX,
            .provider_call => PROVIDER_CALL_BYTES_MAX,
        };
    }

    /// The limit in words, as "1 MiB".
    pub fn limit_text(payload: Payload) []const u8 {
        return switch (payload) {
            inline else => |tag| std.fmt.comptimePrint("{d} MiB", .{
                @divExact(comptime tag.bytes_max(), 1 << 20),
            }),
        };
    }

    /// The refusal of an input over the limit.
    pub fn input_refusal(payload: Payload) []const u8 {
        return switch (payload) {
            inline else => |tag| "the input is over " ++ comptime tag.limit_text(),
        };
    }
};
/// The most bytes a Lua plugin's print and console lines keep for the call's log.
pub const LOG_BYTES_MAX: u32 = 64 * 1024;

/// What one call gave: its JSON text, or the error text when `is_error`.
pub const Outcome = struct {
    is_error: bool,
    text: []const u8,
    /// A Lua plugin's printed lines ("" for none).
    log: []const u8 = "",
};

/// Calls `operation` with `input`; the outcome's text lives in `arena`.
pub fn invoke(
    plugin: Plugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
) Allocator.Error!Outcome {
    return plugin.invoke_payload(arena, operation, input, .standard);
}

/// `invoke` with the input and output limits of `payload`.
pub fn invoke_payload(
    plugin: Plugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Payload,
) Allocator.Error!Outcome {
    if (input.len > payload.bytes_max()) {
        return .{ .is_error = true, .text = payload.input_refusal() };
    }
    return plugin.invoke_fn(plugin.context, arena, operation, input, payload);
}

/// The deepest nesting of a plugin's JSON input or output.
pub const JSON_DEPTH_MAX = 64;

/// True when `bytes` is one JSON value of at most 1 MiB and at most `JSON_DEPTH_MAX` deep.
pub fn bounded_json(scratch: Allocator, bytes: []const u8) Allocator.Error!bool {
    if (bytes.len > PAYLOAD_BYTES_MAX) return false;
    var scanner: std.json.Scanner = .initCompleteInput(scratch, bytes);
    defer scanner.deinit();
    while (true) {
        const token = scanner.next() catch |err| switch (err) {
            error.SyntaxError, error.UnexpectedEndOfInput => return false,
            error.OutOfMemory => return error.OutOfMemory,
            error.BufferUnderrun => unreachable, // Complete input, not a stream.
        };
        if (scanner.stackHeight() > JSON_DEPTH_MAX) return false;
        if (token == .end_of_document) return true;
    }
}
