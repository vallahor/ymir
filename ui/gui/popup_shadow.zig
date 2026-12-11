//! Composite a soft, rounded card shadow with the painter's normal clipped fills.
const std = @import("std");
const ymui = @import("ymui");

pub fn bands(
    box: ymui.metrics.Rect,
    shadow: ymui.command.PopupShadow,
    out: *ymui.command.PaintBands,
) []const ymui.command.PaintBand {
    // The nested bands approximate a soft edge without an offscreen texture.
    const count = 8;
    comptime @import("std").debug.assert(count <= out.len);
    for (out[0..count], 0..) |*band, i| {
        const spread = shadow.blur * @as(f32, @floatFromInt(count - 1 - i)) / count;
        var extent = box;
        extent.x -= spread;
        extent.y += shadow.offset_y - spread;
        extent.width += 2 * spread;
        extent.height += 2 * spread;
        var color = shadow.color;
        // Each layer adds an equal share of final opacity over the preceding ones.
        const alpha: u32 = color.a;
        color.a = @intCast(@divTrunc(255 * alpha, 255 * count - @as(u32, @intCast(i)) * alpha));
        band.* = .{ .fill = .{ .box = extent, .ink = .{
            .color = color,
            .radius = shadow.radius + spread,
        } } };
    }
    return out[0..count];
}
