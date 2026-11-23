//! The golden captures under `testdata`: `ymir --capture` wrote them, the smoke run compares new
//! captures with them. These tests need no display: they check that each golden decodes at
//! its size, holds a drawn screen (not one flat color) and that scale 2 draws the same screen
//! with four times the pixels.
//!
//! A change of the fonts, the theme or the layout changes the captures, and the smoke run
//! fails. Then write the goldens again from the repository root (no display is needed), look
//! at them, and commit them with the change:
//!
//!     zig build gui -Dgui
//!     D=ui/gui/testdata F=$D/app_fixture.json
//!     for s in 1 2; do
//!       ./zig-out/bin/ymir --gallery --capture $D/gallery_1280x800_s$s.png --scale $s
//!       ./zig-out/bin/ymir --fixture $F --capture $D/app_1280x800_s$s.png --scale $s
//!     done
//!
//! If a capture exceeds the file budget, compress it losslessly as 8-bit RGB. Verify that
//! `ymir --diff` reports zero changed pixels before replacing the file.
//! The goldens come from macOS on aarch64; another platform can need `--diff --tolerance N`.

const std = @import("std");
const png = @import("png.zig");
const frame_diff = @import("frame_diff.zig");

const testing = std.testing;
const gpa = testing.allocator;

const Golden = struct {
    bytes: []const u8,
    density: u32,
};

const gallery = [_]Golden{
    .{ .bytes = @embedFile("testdata/gallery_1280x800_s1.png"), .density = 1 },
    .{ .bytes = @embedFile("testdata/gallery_1280x800_s2.png"), .density = 2 },
};
const app = [_]Golden{
    .{ .bytes = @embedFile("testdata/app_1280x800_s1.png"), .density = 1 },
    .{ .bytes = @embedFile("testdata/app_1280x800_s2.png"), .density = 2 },
};

/// Keep room for the scale 2 app capture with both side panes visible.
const GOLDEN_BYTES_MAX = 192 << 10;

/// A point, in pixels at scale 1, whose color is the screen's ground: the window's background
/// for the gallery, a card's surface for the app screen, whose cards fill the window.
const Ground = struct { x: u32, y_from_bottom: u32 };

/// The pixels with another color than the ground's.
fn drawn(image: png.Image, ground: Ground, density: u32) u64 {
    const ground_y = image.height - 1 - ground.y_from_bottom * density;
    const background = image.pixel(ground.x * density, ground_y).*;
    var count: u64 = 0;
    for (0..image.height) |y| {
        for (0..image.width) |x| {
            const color = image.pixel(@intCast(x), @intCast(y)).*;
            if (!std.mem.eql(u8, &color, &background)) count += 1;
        }
    }
    return count;
}

fn check_screen(goldens: []const Golden, ground: Ground) ![2]u64 {
    var counts: [2]u64 = undefined;
    for (goldens, &counts) |golden, *count| {
        try testing.expect(golden.bytes.len <= GOLDEN_BYTES_MAX);
        var image = try png.decode(gpa, golden.bytes);
        defer image.deinit(gpa);
        try testing.expectEqual(1280 * golden.density, image.width);
        try testing.expectEqual(800 * golden.density, image.height);
        count.* = drawn(image, ground, golden.density);
        const total = @as(u64, image.width) * image.height;
        // A drawn screen: more than 1 % and less than 90 % of the pixels are not background.
        try testing.expect(count.* * 100 > total);
        try testing.expect(count.* * 10 < total * 9);
    }
    // Scale 2 draws the same screen: about four times the drawn pixels of scale 1.
    try testing.expect(counts[1] > counts[0] * 3);
    try testing.expect(counts[1] < counts[0] * 5);
    return counts;
}

test "gui goldens: the gallery at 1280x800 is a drawn screen at scale 1 and scale 2" {
    _ = try check_screen(&gallery, .{ .x = 0, .y_from_bottom = 799 });
}

test "gui goldens: the app screen at 1280x800 is a drawn screen at scale 1 and scale 2" {
    // Sample the empty footer surface, not the antialiased settings icon on its left.
    _ = try check_screen(&app, .{ .x = 120, .y_from_bottom = 20 });
}

test "gui goldens: the gallery and the app screen differ" {
    var first = try png.decode(gpa, gallery[0].bytes);
    defer first.deinit(gpa);
    var second = try png.decode(gpa, app[0].bytes);
    defer second.deinit(gpa);
    const result = try frame_diff.diff(first, second, 0, null);
    try testing.expect(result.changed > result.total / 100);
}
