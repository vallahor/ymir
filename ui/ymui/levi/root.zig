//! Levi (L2): the pure layout engine of the UI (docs/design/levi.md). It imports only `std` and
//! `builtin`: no rendering, no events, no platform. The core (L1) and Titan (L3) import it; the
//! layer check (`zig build layer_check`) fails on any other import. WP5 adds the style model and
//! the solver behind this boundary.

const std = @import("std");

/// The version of the module boundary. WP5 increments it when the style model lands.
pub const VERSION: u32 = 0;

/// The input of one layout pass, in layout units (GUI logical pixels or TUI cells).
pub const LayoutEnv = struct {
    /// Physical pixels per layout unit; 1 for cells, so each edge snaps to a whole cell.
    scale_factor: f32 = 1.0,
    /// The size of one `rem` in layout units; 1 for cells.
    rem_px: f32 = 16.0,

    pub fn rem(env: LayoutEnv, value: f32) f32 {
        std.debug.assert(env.rem_px > 0);
        return value * env.rem_px;
    }
};

/// The solved geometry of one node: the border box and its insets (padding plus border).
pub const BoxRect = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    /// [left, top, right, bottom] in layout units.
    inset: [4]f32 = .{ 0, 0, 0, 0 },

    pub fn contains(box: BoxRect, x: f32, y: f32) bool {
        std.debug.assert(box.width >= 0);
        std.debug.assert(box.height >= 0);
        return x >= box.x and x < box.x + box.width and y >= box.y and y < box.y + box.height;
    }
};

comptime {
    std.debug.assert(@sizeOf(BoxRect) == 32);
}

test "levi: a box contains its top-left edge and not its bottom-right edge" {
    const box: BoxRect = .{ .x = 2, .y = 3, .width = 4, .height = 5 };
    try std.testing.expect(box.contains(2, 3));
    try std.testing.expect(box.contains(5.5, 7.5));
    try std.testing.expect(!box.contains(6, 3));
    try std.testing.expect(!box.contains(2, 8));
}

test "levi: rem resolves through the layout env" {
    const pixels: LayoutEnv = .{ .rem_px = 16.0 };
    const cells: LayoutEnv = .{ .rem_px = 1.0 };
    try std.testing.expectEqual(32.0, pixels.rem(2.0));
    try std.testing.expectEqual(2.0, cells.rem(2.0));
}
