//! Grid navigation: a 2D active cell moved by arrows, row and grid ends and page keys. No look.

const std = @import("std");

pub const GridKey = enum(u8) {
    up,
    down,
    left,
    right,
    row_start,
    row_end,
    grid_start,
    grid_end,
    page_up,
    page_down,
};
pub const NavEvent = enum(u8) { none, moved };

pub const Cell = struct {
    row: u32 = 0,
    col: u32 = 0,
};

pub const GridNav = struct {
    rows: u32,
    cols: u32,
    active: Cell = .{},
    /// Left at the first column goes to the end of the row above (and right the other way).
    wrap_rows: bool = false,
    page_rows: u32 = 10,

    pub fn handle(nav: *GridNav, key: GridKey) NavEvent {
        if (nav.rows == 0 or nav.cols == 0) return .none;
        const last_row = nav.rows - 1;
        const last_col = nav.cols - 1;
        var next = nav.active;
        switch (key) {
            .up => next.row -|= 1,
            .down => next.row = @min(last_row, next.row + 1),
            .left => {
                if (next.col > 0) {
                    next.col -= 1;
                } else if (nav.wrap_rows and next.row > 0) {
                    next.row -= 1;
                    next.col = last_col;
                }
            },
            .right => {
                if (next.col < last_col) {
                    next.col += 1;
                } else if (nav.wrap_rows and next.row < last_row) {
                    next.row += 1;
                    next.col = 0;
                }
            },
            .row_start => next.col = 0,
            .row_end => next.col = last_col,
            .grid_start => next = .{},
            .grid_end => next = .{ .row = last_row, .col = last_col },
            .page_up => next.row -|= nav.page_rows,
            .page_down => next.row = @min(last_row, next.row +| nav.page_rows),
        }
        if (std.meta.eql(next, nav.active)) return .none;
        nav.active = next;
        return .moved;
    }
};

test "titan: base grid nav moves in two dimensions and clamps" {
    var nav: GridNav = .{ .rows = 3, .cols = 4 };
    try std.testing.expectEqual(NavEvent.none, nav.handle(.up));
    _ = nav.handle(.right);
    _ = nav.handle(.down);
    try std.testing.expectEqual(Cell{ .row = 1, .col = 1 }, nav.active);
    _ = nav.handle(.grid_end);
    try std.testing.expectEqual(Cell{ .row = 2, .col = 3 }, nav.active);
    try std.testing.expectEqual(NavEvent.none, nav.handle(.right));
    nav.wrap_rows = true;
    _ = nav.handle(.row_start);
    _ = nav.handle(.left);
    try std.testing.expectEqual(Cell{ .row = 1, .col = 3 }, nav.active);
    _ = nav.handle(.page_up);
    try std.testing.expectEqual(0, nav.active.row);
}
