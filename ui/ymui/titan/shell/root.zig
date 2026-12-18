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

pub const kit_dock = @import("kit_dock.zig");
pub const split = @import("split.zig");
pub const sidebar = @import("sidebar.zig");
pub const side_row = @import("side_row.zig");
pub const title_bar = @import("title_bar.zig");
pub const status_bar = @import("status_bar.zig");
pub const toolbar = @import("toolbar.zig");
pub const command_palette = @import("command_palette.zig");
pub const breadcrumbs = @import("breadcrumbs.zig");
pub const settings_page = @import("settings_page.zig");
pub const settings_row = @import("settings_row.zig");

test {
    std.testing.refAllDecls(@This());
    _ = dock;
    _ = nav_stack;
    _ = @import("breadcrumbs_test.zig");
    _ = @import("command_palette_test.zig");
    _ = @import("dock_test.zig");
    _ = @import("settings_kit_test.zig");
    _ = @import("settings_page_test.zig");
    _ = @import("sidebar_test.zig");
    _ = @import("split_test.zig");
    _ = @import("status_bar_test.zig");
    _ = @import("title_bar_test.zig");
    _ = @import("toolbar_test.zig");
}
