//! The TUI renderer: the terminal device, the input parser, the cells, the diff, the paint
//! of the render commands and the frame loop.

const std = @import("std");

pub const cells = @import("cells.zig");
pub const diff = @import("diff.zig");
pub const paint = @import("paint.zig");
pub const renderer = @import("renderer.zig");
pub const input = @import("input.zig");
pub const tty = @import("tty.zig");
pub const oneshot = @import("oneshot.zig");
pub const usage_cli = @import("usage_cli.zig");
pub const App = @import("app.zig");
pub const Screen = @import("screen.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("cells_test.zig");
    _ = @import("paint_test.zig");
    _ = @import("app_screen_test.zig");
    _ = @import("oneshot_test.zig");
}
