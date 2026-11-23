//! The rules of a renderer in cells that do not depend on the terminal: the rounding of the
//! boxes and the corner glyphs of a border. The padding rule for borders is in the elements
//! (`element.box_padding`).

const std = @import("std");
const metrics = @import("metrics.zig");

/// A box on the cell grid.
pub const CellRect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

/// Clay splits space in floats (10 cells for 3 children give 3.33 each). The edges round, not
/// the widths, so neighbours neither overlap nor leave a gap: a box is from `round(x)` to
/// `round(x + width)`.
pub fn round_edges(rect: metrics.Rect) CellRect {
    const left: i32 = @intFromFloat(@round(rect.x));
    const top: i32 = @intFromFloat(@round(rect.y));
    const right: i32 = @intFromFloat(@round(rect.x + rect.width));
    const bottom: i32 = @intFromFloat(@round(rect.y + rect.height));
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

pub const Corners = struct {
    top_left: u21,
    top_right: u21,
    bottom_left: u21,
    bottom_right: u21,
};

/// The corners of a border: round (╭ ╮ ╰ ╯) for a radius, heavy (┏ ┓ ┗ ┛) for a square focus
/// ring, else light (┌ ┐ └ ┘).
pub fn corners(radius: metrics.Radius, border: metrics.BorderKind) Corners {
    return switch (radius) {
        .round, .card, .group, .inner, .pill, .bubble, .chip, .checkbox, .field => .{
            .top_left = '╭',
            .top_right = '╮',
            .bottom_left = '╰',
            .bottom_right = '╯',
        },
        .none => switch (border) {
            .focus => .{ .top_left = '┏', .top_right = '┓', .bottom_left = '┗', .bottom_right = '┛' },
            .none, .thin, .hairline => .{
                .top_left = '┌',
                .top_right = '┐',
                .bottom_left = '└',
                .bottom_right = '┘',
            },
        },
    };
}

test "ymui cells: edges round, widths follow" {
    const third: f32 = 10.0 / 3.0;
    const boxes = [_]metrics.Rect{
        .{ .x = 0, .width = third, .height = 1 },
        .{ .x = third, .width = third, .height = 1 },
        .{ .x = 2 * third, .width = third, .height = 1 },
    };
    var next_x: i32 = 0;
    var total: i32 = 0;
    for (boxes) |box| {
        const cell = round_edges(box);
        try std.testing.expectEqual(next_x, cell.x);
        next_x = cell.x + cell.width;
        total += cell.width;
    }
    try std.testing.expectEqual(10, total);
    try std.testing.expectEqual(4, round_edges(boxes[1]).width);
}

test "ymui cells: corners follow the radius and the focus" {
    try std.testing.expectEqual('╭', corners(.round, .thin).top_left);
    try std.testing.expectEqual('╯', corners(.round, .focus).bottom_right);
    try std.testing.expectEqual('┌', corners(.none, .thin).top_left);
    try std.testing.expectEqual('┛', corners(.none, .focus).bottom_right);
}
