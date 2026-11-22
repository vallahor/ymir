//! The TUI renderer: the terminal device and the input parser.

const std = @import("std");

pub const input = @import("input.zig");
pub const tty = @import("tty.zig");

test {
    std.testing.refAllDecls(@This());
}
