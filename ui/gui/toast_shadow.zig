//! Analytic coverage for a Gaussian-blurred rounded box in physical pixels.
const std = @import("std");
const ymui = @import("ymui");
const paint = @import("paint.zig");
const Rect = paint.PixelRect;

pub const Shape = extern struct {
    center_x: f32,
    center_y: f32,
    half_width: f32,
    half_height: f32,
    radius: f32,
    sigma: f32,

    pub fn from(box: Rect, shadow: ymui.command.PopupShadow, density: f32) ?Shape {
        if (box.is_empty() or !(shadow.blur > 0) or shadow.color.a == 0) return null;
        const half_width = @as(f32, @floatFromInt(box.width)) / 2;
        const half_height = @as(f32, @floatFromInt(box.height)) / 2;
        return .{
            .center_x = @as(f32, @floatFromInt(box.x)) + half_width,
            .center_y = @as(f32, @floatFromInt(box.y)) + half_height + shadow.offset_y * density,
            .half_width = half_width,
            .half_height = half_height,
            .radius = std.math.clamp(shadow.radius * density, 0, @min(half_width, half_height)),
            .sigma = shadow.blur * density,
        };
    }

    pub fn bounds(shape: Shape) Rect {
        // At three sigmas the coverage is below half an alpha step, even at full opacity.
        const x = shape.half_width + 3 * shape.sigma;
        const y = shape.half_height + 3 * shape.sigma;
        const left: i32 = @intFromFloat(@floor(shape.center_x - x));
        const top: i32 = @intFromFloat(@floor(shape.center_y - y));
        const right: i32 = @intFromFloat(@ceil(shape.center_x + x));
        const bottom: i32 = @intFromFloat(@ceil(shape.center_y + y));
        return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
    }

    /// Match the fragment shader at the center of each physical pixel.
    pub fn alpha(shape: Shape, x: f32, y: f32, opacity: u8) u8 {
        const dx = @abs(x - shape.center_x) - shape.half_width + shape.radius;
        const dy = @abs(y - shape.center_y) - shape.half_height + shape.radius;
        const ox = @max(dx, 0);
        const oy = @max(dy, 0);
        const distance = @sqrt(ox * ox + oy * oy) + @min(@max(dx, dy), 0) - shape.radius;
        const tail = gaussian_tail(distance, shape.sigma);
        return @intFromFloat(@round(tail * @as(f32, @floatFromInt(opacity))));
    }
};

comptime {
    std.debug.assert(@sizeOf(Shape) == 6 * @sizeOf(f32));
}

// Gaussian CDF along the rounded box's signed distance (exact at a straight, isolated edge).
// Abramowitz and Stegun 7.1.26 approximates erfc; keep the same formula in toast_shadow.metal.
fn gaussian_tail(distance: f32, sigma: f32) f32 {
    const z = distance * (-std.math.sqrt1_2 / sigma);
    const a = @abs(z);
    const t = 1 / (1 + 0.3275911 * a);
    const polynomial = ((((1.061405429 * t - 1.453152027) * t + 1.421413741) * t -
        0.284496736) * t + 0.254829592) * t;
    const tail = 0.5 * polynomial * @exp(-a * a);
    return if (z < 0) tail else 1 - tail;
}

test "toast shadow: smooth Gaussian profile, rounded corners and bounded support" {
    const shape = Shape.from(.{ .x = 20, .y = 20, .width = 100, .height = 36 }, .{
        .blur = 4,
        .offset_y = 2,
        .radius = 8,
        .color = .{ .a = 64 },
    }, 1).?;
    const bounds: Rect = .{ .x = 8, .y = 10, .width = 124, .height = 60 };
    try std.testing.expectEqual(bounds, shape.bounds());
    const profile = [_]u8{ 29, 23, 17, 12, 8, 5, 3, 2, 1, 1, 0, 0 };
    for (profile, 0..) |expected, i| {
        const y = 58.5 + @as(f32, @floatFromInt(i));
        try std.testing.expectEqual(expected, shape.alpha(70.5, y, 64));
    }
    try std.testing.expect(shape.alpha(20.5, 57.5, 64) < shape.alpha(70.5, 57.5, 64));
    try std.testing.expectEqual(shape.alpha(20.5, 57.5, 64), shape.alpha(119.5, 57.5, 64));
    try std.testing.expectEqual(64, shape.alpha(70.5, 39.5, 64));
}
