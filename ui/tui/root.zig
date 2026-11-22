//! The TUI renderer: the terminal device and the input parser.

const std = @import("std");

pub const cells = @import("cells.zig");
pub const diff = @import("diff.zig");
pub const input = @import("input.zig");
pub const tty = @import("tty.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("cells_test.zig");
}
