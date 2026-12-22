//! Titan base: headless behaviors with no look and no style coupling. Each takes plain input
//! values and returns closed enums or tagged unions; components add the look.

const std = @import("std");

pub const press = @import("press.zig");
pub const toggle = @import("toggle.zig");
pub const selection = @import("selection.zig");
pub const list_nav = @import("list_nav.zig");
pub const keymap = @import("keymap.zig");
pub const grid_nav = @import("grid_nav.zig");
pub const focus_trap = @import("focus_trap.zig");
pub const dismiss = @import("dismiss.zig");
pub const drag = @import("drag.zig");
pub const positioner = @import("positioner.zig");
pub const reduce_motion = @import("reduce_motion.zig");
pub const motion = @import("motion.zig");
pub const overscroll = @import("overscroll.zig");
pub const live_region = @import("live_region.zig");
pub const LiveRegion = live_region.LiveRegion;
pub const Politeness = live_region.Politeness;
pub const undo_history = @import("undo_history.zig");
pub const UndoHistory = undo_history.UndoHistory;

test {
    std.testing.refAllDecls(@This());
    _ = @import("press.zig");
    _ = @import("toggle.zig");
    _ = @import("selection.zig");
    _ = @import("list_nav.zig");
    _ = @import("keymap.zig");
    _ = @import("grid_nav.zig");
    _ = @import("focus_trap.zig");
    _ = @import("dismiss.zig");
    _ = @import("drag.zig");
    _ = @import("positioner.zig");
    _ = @import("reduce_motion.zig");
    _ = @import("motion.zig");
    _ = @import("overscroll.zig");
    _ = @import("live_region.zig");
    _ = @import("undo_history.zig");
}
