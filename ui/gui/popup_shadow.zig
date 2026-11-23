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

/// The toast's blur is Gaussian sigma, not the extent of a linear fade. Sample the
/// Gaussian edge coverage at the center of each band, including inside the offset card.
pub fn toast_bands(
    box: ymui.metrics.Rect,
    shadow: ymui.command.PopupShadow,
    out: *ymui.command.PaintBands,
) []const ymui.command.PaintBand {
    const samples = [_]struct { distance: f32, coverage: u8 }{
        .{ .distance = 2.50, .coverage = 2 },
        .{ .distance = 1.85, .coverage = 5 },
        .{ .distance = 1.35, .coverage = 13 },
        .{ .distance = 0.90, .coverage = 24 },
        .{ .distance = 0.50, .coverage = 37 },
        .{ .distance = 0.15, .coverage = 51 },
        .{ .distance = -0.18, .coverage = 63 },
        .{ .distance = -0.50, .coverage = 75 },
        .{ .distance = -0.83, .coverage = 84 },
    };
    comptime std.debug.assert(samples.len == out.len);
    var previous: u32 = 0;
    var count: usize = 0;
    for (samples) |sample| {
        const spread = shadow.blur * sample.distance;
        const width = box.width + 2 * spread;
        const height = box.height + 2 * spread;
        if (width <= 0 or height <= 0) break;
        const target = @divFloor(@as(u32, shadow.color.a) * sample.coverage + 50, 100);
        if (target == previous) continue;
        var color = shadow.color;
        // Alpha over the earlier bands must reach the sampled coverage, not add to it.
        const remaining = 255 - previous;
        const numerator = (target - previous) * 255 + @divFloor(remaining, 2);
        color.a = @intCast(@divFloor(numerator, remaining));
        previous = target;
        out[count] = .{ .fill = .{
            .box = .{
                .x = box.x - spread,
                .y = box.y + shadow.offset_y - spread,
                .width = width,
                .height = height,
            },
            .ink = .{ .color = color, .radius = @max(0, shadow.radius + spread) },
        } };
        count += 1;
    }
    return out[0..count];
}

test "toast shadow: Gaussian coverage falls off below the offset edge" {
    var storage: ymui.command.PaintBands = undefined;
    const box: ymui.metrics.Rect = .{ .x = 40, .y = 40, .width = 380, .height = 36 };
    const shadow: ymui.command.PopupShadow = .{
        .color = .{ .a = 110 },
        .radius = 8,
        .blur = 12,
        .offset_y = 6,
    };
    const bands_out = toast_bands(box, shadow, &storage);
    // At the shifted edge and one and two sigmas away, coverage is 50%, 16% and 2.3%.
    for ([_]f32{ 0, 12, 24, 32 }, [_]f32{ 55, 17.5, 2.5, 0 }) |distance, expected| {
        const y = box.y + box.height + shadow.offset_y + distance;
        var alpha: f32 = 0;
        for (bands_out) |band| {
            const fill = band.fill;
            if (y >= fill.box.y + fill.box.height) continue;
            const top: f32 = @floatFromInt(fill.ink.color.a);
            alpha += (255 - alpha) * top / 255;
        }
        // The software painter quantizes the continuous falloff into a fixed band count.
        try std.testing.expectApproxEqAbs(expected, alpha, 4);
    }
}
