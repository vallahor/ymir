//! Titan shell: the window frame: title bar, sidebar, status bar, toolbar, the dock and the
//! navigation stack.
//! It imports only `std`, `ymui`, `levi` and other Titan files (`zig build layer_check`).

const std = @import("std");

pub const dock = @import("dock.zig");
pub const Dock = dock.Dock;
pub const DockState = dock.DockState;
pub const nav_stack = @import("nav_stack.zig");
pub const NavStack = nav_stack.NavStack;
pub const PageCache = nav_stack.PageCache;
pub const Presentation = nav_stack.Presentation;

test {
    std.testing.refAllDecls(@This());
    _ = dock;
    _ = nav_stack;
}
