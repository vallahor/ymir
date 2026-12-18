//! Positioner: places a floating box next to an anchor inside a viewport, with flip (to the
//! other side), shift (along the side) and a final clamp. No look.

const std = @import("std");

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
};

pub const Size = struct {
    w: f32,
    h: f32,
};

pub const Side = enum(u8) {
    top,
    bottom,
    left,
    right,

    pub fn opposite(side: Side) Side {
        return switch (side) {
            .top => .bottom,
            .bottom => .top,
            .left => .right,
            .right => .left,
        };
    }
};

pub const Align = enum(u8) { start, center, end };

pub const Options = struct {
    side: Side = .bottom,
    @"align": Align = .start,
    /// Space between the anchor and the box.
    offset: f32 = 4,
    /// Space kept from the viewport edges.
    padding: f32 = 4,
    flip: bool = true,
    shift: bool = true,
};

pub const Placement = struct {
    rect: Rect,
    side: Side,
    flipped: bool,
    shifted: bool,
};

pub fn place(anchor: Rect, size: Size, viewport: Rect, options: Options) Placement {
    std.debug.assert(size.w >= 0 and size.h >= 0);
    var side = options.side;
    var flipped = false;
    const here = overflow(along(anchor, size, side, options), viewport, options.padding);
    if (options.flip and here > 0) {
        const other = side.opposite();
        const there = overflow(along(anchor, size, other, options), viewport, options.padding);
        if (there < here) {
            side = other;
            flipped = true;
        }
    }
    var rect = along(anchor, size, side, options);
    var shifted = false;
    const min_x = viewport.x + options.padding;
    const min_y = viewport.y + options.padding;
    const max_x = viewport.x + viewport.w - options.padding;
    const max_y = viewport.y + viewport.h - options.padding;
    if (options.shift) {
        const before = rect;
        switch (side) {
            .top, .bottom => rect.x = clamp(rect.x, min_x, max_x - rect.w),
            .left, .right => rect.y = clamp(rect.y, min_y, max_y - rect.h),
        }
        shifted = before.x != rect.x or before.y != rect.y;
    }
    rect.x = clamp(rect.x, min_x, max_x - rect.w);
    rect.y = clamp(rect.y, min_y, max_y - rect.h);
    return .{ .rect = rect, .side = side, .flipped = flipped, .shifted = shifted };
}

fn along(anchor: Rect, size: Size, side: Side, options: Options) Rect {
    var rect: Rect = .{ .w = size.w, .h = size.h };
    switch (side) {
        .top, .bottom => {
            rect.y = if (side == .bottom)
                anchor.y + anchor.h + options.offset
            else
                anchor.y - options.offset - size.h;
            rect.x = switch (options.@"align") {
                .start => anchor.x,
                .center => anchor.x + (anchor.w - size.w) / 2,
                .end => anchor.x + anchor.w - size.w,
            };
        },
        .left, .right => {
            rect.x = if (side == .right)
                anchor.x + anchor.w + options.offset
            else
                anchor.x - options.offset - size.w;
            rect.y = switch (options.@"align") {
                .start => anchor.y,
                .center => anchor.y + (anchor.h - size.h) / 2,
                .end => anchor.y + anchor.h - size.h,
            };
        },
    }
    return rect;
}

/// The area of `rect` outside the padded viewport, as a sum of edge overflows.
fn overflow(rect: Rect, viewport: Rect, padding: f32) f32 {
    const left = @max(0, viewport.x + padding - rect.x);
    const top = @max(0, viewport.y + padding - rect.y);
    const right = @max(0, rect.x + rect.w - (viewport.x + viewport.w - padding));
    const bottom = @max(0, rect.y + rect.h - (viewport.y + viewport.h - padding));
    return left + top + right + bottom;
}

/// Clamps to [low, high]; when the box is larger than the room, `low` wins.
fn clamp(value: f32, low: f32, high: f32) f32 {
    return @max(low, @min(value, high));
}

test "titan: base positioner flips, shifts and clamps" {
    const viewport: Rect = .{ .w = 200, .h = 100 };
    const below = place(
        .{ .x = 10, .y = 10, .w = 40, .h = 10 },
        .{ .w = 60, .h = 30 },
        viewport,
        .{},
    );
    try std.testing.expectEqual(Side.bottom, below.side);
    try std.testing.expectEqual(24, below.rect.y);
    const flipped = place(
        .{ .x = 10, .y = 80, .w = 40, .h = 10 },
        .{ .w = 60, .h = 30 },
        viewport,
        .{},
    );
    try std.testing.expect(flipped.flipped);
    try std.testing.expectEqual(Side.top, flipped.side);
    try std.testing.expectEqual(46, flipped.rect.y);
    const shifted = place(
        .{ .x = 180, .y = 10, .w = 10, .h = 10 },
        .{ .w = 60, .h = 30 },
        viewport,
        .{},
    );
    try std.testing.expect(shifted.shifted);
    try std.testing.expectEqual(136, shifted.rect.x);
}
