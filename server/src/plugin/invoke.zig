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
) Allocator.Error!Outcome,

/// The most bytes of one operation's input or output.
pub const PAYLOAD_BYTES_MAX: u32 = 1 << 20;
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
    if (input.len > PAYLOAD_BYTES_MAX) {
        return .{ .is_error = true, .text = "the input is over 1 MiB" };
    }
    return plugin.invoke_fn(plugin.context, arena, operation, input);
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
