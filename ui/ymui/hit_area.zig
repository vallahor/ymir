//! The hit area of a small control. A control keeps its drawn box; the pointer reaches it over
//! at least `SIDE_MIN` points where the space beside it is free. Two areas never overlap: a
//! control takes at most half of the gap to a neighbor that also grows, and at most the whole
//! gap to one that does not. A side with less space passes its rest to the opposite side.

const std = @import("std");
const metrics = @import("metrics.zig");
const Id = @import("id.zig").Id;
const Layer = @import("layer.zig").Layer;

const Rect = metrics.Rect;

/// WCAG 2.2, success criterion 2.5.8 (Target Size, Minimum), in points.
pub const SIDE_MIN: f32 = 24;
/// The most that one side grows: a 12-point control reaches `SIDE_MIN`.
pub const GROW_MAX: f32 = 6;
/// The controls of one frame that can grow or limit a neighbor. A frame with more keeps the
/// drawn boxes as hit areas.
pub const AREAS_MAX: u32 = 1024;

/// How far the hit area passes the drawn box on each side.
pub const Grow = struct {
    left: f32 = 0,
    right: f32 = 0,
    top: f32 = 0,
    bottom: f32 = 0,

    pub const none: Grow = .{};

    pub fn apply(grow: Grow, box: Rect) Rect {
        return .{
            .x = box.x - grow.left,
            .y = box.y - grow.top,
            .width = box.width + grow.left + grow.right,
            .height = box.height + grow.top + grow.bottom,
        };
    }

    /// The hit area of `box` inside `clip`. A side that the clip cuts does not grow.
    pub fn reach(grow: Grow, box: Rect, clip: Rect) Rect {
        const x = @max(box.x, clip.x);
        const y = @max(box.y, clip.y);
        const visible: Rect = .{
            .x = x,
            .y = y,
            .width = @max(0, @min(box.x + box.width, clip.x + clip.width) - x),
            .height = @max(0, @min(box.y + box.height, clip.y + clip.height) - y),
        };
        if (visible.width <= 0 or visible.height <= 0) return visible;
        const cut: Grow = .{
            .left = if (visible.x > box.x) 0 else grow.left,
            .right = if (visible.x + visible.width < box.x + box.width) 0 else grow.right,
            .top = if (visible.y > box.y) 0 else grow.top,
            .bottom = if (visible.y + visible.height < box.y + box.height) 0 else grow.bottom,
        };
        return cut.apply(visible);
    }
};

pub const Area = struct {
    id: Id,
    layer: Layer,
    box: Rect,
    /// False for a box that only limits its neighbors.
    grows: bool,
};

/// The box that a pointer can hit from outside: the cached views compare the pointer with it.
/// A cell never grows.
pub fn near(unit: metrics.Unit, box: Rect) Rect {
    if (unit == .cell) return box;
    return in_window(box, .{
        .left = GROW_MAX,
        .right = GROW_MAX,
        .top = GROW_MAX,
        .bottom = GROW_MAX,
    }).apply(box);
}

/// An area does not pass the origin of the window: a pointer outside the window is at -1,-1.
fn in_window(box: Rect, grow: Grow) Grow {
    var result = grow;
    result.left = std.math.clamp(box.x, 0, grow.left);
    result.top = std.math.clamp(box.y, 0, grow.top);
    return result;
}

/// The most that `area` can grow with free space around it. An axis that is large enough stays.
pub fn most(area: Area) Grow {
    if (!area.grows or area.box.width <= 0 or area.box.height <= 0) return .none;
    const x: f32 = if (area.box.width < SIDE_MIN) GROW_MAX else 0;
    const y: f32 = if (area.box.height < SIDE_MIN) GROW_MAX else 0;
    return in_window(area.box, .{ .left = x, .right = x, .top = y, .bottom = y });
}

/// The part of the free space `free` that `box` needs to reach `SIDE_MIN`, the same on two
/// opposite sides where both have the space.
pub fn needed(box: Rect, free: Grow) Grow {
    const left, const right = share_out(SIDE_MIN - box.width, free.left, free.right);
    const top, const bottom = share_out(SIDE_MIN - box.height, free.top, free.bottom);
    return .{ .left = left, .right = right, .top = top, .bottom = bottom };
}

fn share_out(missing: f32, first: f32, second: f32) struct { f32, f32 } {
    const total = @max(missing, 0);
    const half = total / 2;
    const before = @min(first, @max(half, total - second));
    return .{ before, @min(second, total - before) };
}

/// Limits `grow` of `area` so that it does not enter the area of `other`. The answer does not
/// depend on the order of the two.
pub fn limit(grow: *Grow, area: Area, other: Area) void {
    if (area.id == other.id or area.layer != other.layer) return;
    const a = area.box;
    const b = other.box;
    if (b.width <= 0 or b.height <= 0) return;
    const gap_x = @max(b.x - (a.x + a.width), a.x - (b.x + b.width));
    const gap_y = @max(b.y - (a.y + a.height), a.y - (b.y + b.height));
    // One box holds or covers the other: a row and its action.
    if (gap_x < 0 and gap_y < 0) return;
    const theirs = most(other);
    if (gap_x >= gap_y) {
        const share = if (theirs.left + theirs.right > 0) gap_x / 2 else gap_x;
        const side = if (b.x > a.x) &grow.right else &grow.left;
        side.* = @min(side.*, share);
    } else {
        const share = if (theirs.top + theirs.bottom > 0) gap_y / 2 else gap_y;
        const side = if (b.y > a.y) &grow.bottom else &grow.top;
        side.* = @min(side.*, share);
    }
}

fn test_area(id: u64, x: f32, y: f32, width: f32, height: f32) Area {
    return .{
        .id = @fromBackingInt(id),
        .layer = .page,
        .box = .{ .x = x, .y = y, .width = width, .height = height },
        .grows = true,
    };
}

/// The growth of `area` between `others`.
fn grown(area: Area, others: []const Area) Grow {
    var free = most(area);
    for (others) |other| limit(&free, area, other);
    return needed(area.box, free);
}

test "a small control grows to the minimum, a large one does not" {
    const small = grown(test_area(1, 10, 10, 20, 30), &.{});
    try std.testing.expectEqual(Grow{ .left = 2, .right = 2 }, small);
    try std.testing.expectEqual(Grow.none, grown(test_area(1, 0, 0, 24, 24), &.{}));
}

test "menu rows of 22 points with a gap of 2 meet and do not overlap" {
    const rows = [_]Area{ test_area(1, 0, 8, 100, 22), test_area(2, 0, 32, 100, 22) };
    const a = grown(rows[0], &rows).apply(rows[0].box);
    const b = grown(rows[1], &rows).apply(rows[1].box);
    try std.testing.expectEqual(SIDE_MIN, a.height);
    try std.testing.expectEqual(SIDE_MIN, b.height);
    try std.testing.expectEqual(b.y, a.y + a.height);
}

test "two buttons of 20 points with a gap of 2 grow away from each other" {
    const pair = [_]Area{ test_area(1, 10, 10, 20, 20), test_area(2, 32, 10, 20, 20) };
    const a = grown(pair[0], &pair).apply(pair[0].box);
    const b = grown(pair[1], &pair).apply(pair[1].box);
    try std.testing.expectEqual(SIDE_MIN, a.width);
    try std.testing.expectEqual(SIDE_MIN, b.width);
    try std.testing.expectEqual(b.x, a.x + a.width);
}

test "a neighbor that does not grow keeps its whole box" {
    const small = test_area(1, 0, 0, 14, 14);
    const large = test_area(2, 17, 0, 40, 40);
    const grow = grown(small, &.{large});
    try std.testing.expectEqual(3, grow.right);
    try std.testing.expectEqual(0, grow.left);
}

test "a control at the origin does not take the pointer that left the window" {
    const corner = test_area(1, 0, 0, 14, 14);
    const outside: metrics.Point = .{ .x = -1, .y = -1 };
    try std.testing.expect(!grown(corner, &.{}).apply(corner.box).contains(outside));
    try std.testing.expect(!near(.pixel, corner.box).contains(outside));
}

test "a clip that cuts a side stops its growth" {
    const box: Rect = .{ .x = 0, .y = 0, .width = 20, .height = 20 };
    const grow: Grow = .{ .left = 2, .right = 2, .top = 2, .bottom = 2 };
    const cut: Rect = .{ .x = 0, .y = 8, .width = 20, .height = 12 };
    const expected: Rect = .{ .x = -2, .y = 8, .width = 24, .height = 14 };
    try std.testing.expectEqual(expected, grow.reach(box, cut));
    // A clip that is larger than the box adds nothing to it.
    const list: Rect = .{ .x = 0, .y = 0, .width = 300, .height = 300 };
    try std.testing.expectEqual(box, Grow.none.reach(box, list));
}
