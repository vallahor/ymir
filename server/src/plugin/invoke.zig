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
