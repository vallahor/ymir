//! The diff of two frame captures: a pixel changed when one of its channels differs by more
//! than the tolerance. The diff image shows the changed pixels in red over a dim copy of the
//! first image, so a person sees where they are.

const std = @import("std");
const png = @import("png.zig");

const assert = std.debug.assert;
const Image = png.Image;

pub const Result = struct {
    changed: u64,
    total: u64,
    /// The largest channel difference over all pixels.
    channel_max: u8,
};

pub const CHANGED: [4]u8 = .{ 0xff, 0x20, 0x20, 0xff };

/// Compares `a` and `b` (the same size) and, when `out` is given (the same size too), draws
/// the diff image into it.
pub fn diff(a: Image, b: Image, tolerance: u8, out: ?Image) error{SizeMismatch}!Result {
    if (a.width != b.width or a.height != b.height) return error.SizeMismatch;
    if (out) |image| assert(image.width == a.width and image.height == a.height);
    var result: Result = .{ .changed = 0, .total = @as(u64, a.width) * a.height, .channel_max = 0 };
    for (0..result.total) |index| {
        const left = a.pixels[index * 4 ..][0..4];
        const right = b.pixels[index * 4 ..][0..4];
        var largest: u8 = 0;
        for (left, right) |x, y| largest = @max(largest, if (x > y) x - y else y - x);
        result.channel_max = @max(result.channel_max, largest);
        const changed = largest > tolerance;
        if (changed) result.changed += 1;
        if (out) |image| {
            const target = image.pixels[index * 4 ..][0..4];
            if (changed) {
                target.* = CHANGED;
            } else {
                // A quarter of the light, toward gray: the layout shows, the red stands out.
                for (target[0..3], left[0..3]) |*channel, value| channel.* = 48 + value / 4;
                target[3] = 0xff;
            }
        }
    }
    return result;
}

const testing = std.testing;

test "gui frame diff: the tolerance, the count, the largest difference and the image" {
    const gpa = testing.allocator;
    var a: Image = try .init(gpa, 4, 2);
    defer a.deinit(gpa);
    var b: Image = try .init(gpa, 4, 2);
    defer b.deinit(gpa);
    @memset(a.pixels, 100);
    @memset(b.pixels, 100);
    b.pixel(1, 0)[0] = 102;
    b.pixel(3, 1)[2] = 90;
    var out: Image = try .init(gpa, 4, 2);
    defer out.deinit(gpa);

    const exact = try diff(a, b, 0, out);
    try testing.expectEqual(2, exact.changed);
    try testing.expectEqual(8, exact.total);
    try testing.expectEqual(10, exact.channel_max);
    try testing.expectEqual(CHANGED, out.pixel(1, 0).*);
    try testing.expectEqual(CHANGED, out.pixel(3, 1).*);
    try testing.expectEqual([4]u8{ 73, 73, 73, 0xff }, out.pixel(0, 0).*);

    // A difference equal to the tolerance is not a change.
    try testing.expectEqual(1, (try diff(a, b, 2, null)).changed);
    try testing.expectEqual(0, (try diff(a, b, 10, null)).changed);
    try testing.expectEqual(0, (try diff(a, a, 0, null)).changed);

    var small: Image = try .init(gpa, 2, 2);
    defer small.deinit(gpa);
    try testing.expectError(error.SizeMismatch, diff(a, small, 0, null));
}
