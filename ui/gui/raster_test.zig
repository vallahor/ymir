const std = @import("std");
const raster = @import("raster.zig");
const ymui = @import("ymui");
const font = @import("font.zig");
const paint_gui = @import("paint.zig");
const Point = ymui.metrics.Point;
const ShapeRow = ymui.renderer.ShapeRow;

fn area(mask: []const u8) f32 {
    std.debug.assert(mask.len <= @as(usize, raster.SIDE_MAX) * raster.SIDE_MAX);
    var sum: u32 = 0;
    for (mask) |value| sum += value;
    return @as(f32, @floatFromInt(sum)) / 255;
}

test "gui raster: square has full interior coverage and fractional edge coverage" {
    var mask: raster.Mask = undefined;
    var scan: ShapeRow = .{};
    const square = [_]Point{
        .{ .x = 0.5, .y = 0.5 }, .{ .x = 4.5, .y = 0.5 },
        .{ .x = 4.5, .y = 4.5 }, .{ .x = 0.5, .y = 4.5 },
    };
    const pixels = raster.coverage(&mask, &scan, &square, .{}, .fill, .{
        .origin = .{ .x = 0, .y = 0 },
        .width = 6,
        .height = 6,
    });
    try std.testing.expectEqual(255, pixels[2 * 6 + 2]);
    try std.testing.expectEqual(128, pixels[2 * 6]);
    try std.testing.expectEqual(64, pixels[0]);
    try std.testing.expectEqual(0, pixels[5 * 6 + 5]);
    try std.testing.expectApproxEqAbs(16, area(pixels), 0.05);
}

test "gui raster: diagonal stroke is antialiased with butt caps" {
    var mask: raster.Mask = undefined;
    var scan: ShapeRow = .{};
    const diagonal = [_]Point{ .{ .x = 3, .y = 3 }, .{ .x = 11, .y = 11 } };
    const pixels = raster.coverage(&mask, &scan, &diagonal, .{ .width = 2 }, .stroke, .{
        .origin = .{ .x = 0, .y = 0 },
        .width = 14,
        .height = 14,
    });
    try std.testing.expectEqual(255, pixels[6 * 14 + 6]);
    try std.testing.expect(pixels[6 * 14 + 7] > 0 and pixels[6 * 14 + 7] < 255);
    try std.testing.expectEqual(0, pixels[2 * 14 + 2]);
    try std.testing.expectApproxEqAbs(2 * @sqrt(@as(f32, 128)), area(pixels), 0.25);
}

test "gui raster: a twice-wound polygon still fills its interior" {
    const ring = [_]Point{
        .{ .x = 1, .y = 1 }, .{ .x = 3, .y = 1 },
        .{ .x = 3, .y = 3 }, .{ .x = 1, .y = 3 },
    };
    var mask: raster.Mask = undefined;
    var scan: ShapeRow = .{};
    const pixels = raster.coverage(&mask, &scan, &(ring ++ ring), .{}, .fill, .{
        .origin = .{ .x = 0, .y = 0 },
        .width = 4,
        .height = 4,
    });
    try std.testing.expectEqual(255, pixels[5]);
    try std.testing.expectEqual(4, area(pixels));
}

test "gui raster: the outside of a stroke join is round" {
    const points = [_]Point{
        .{ .x = 1, .y = 4 }, .{ .x = 4, .y = 4 }, .{ .x = 4, .y = 1 },
    };
    var mask: raster.Mask = undefined;
    var scan: ShapeRow = .{};
    const pixels = raster.coverage(&mask, &scan, &points, .{ .width = 4 }, .stroke, .{
        .origin = .{ .x = 0, .y = 0 },
        .width = 7,
        .height = 7,
    });
    try std.testing.expectEqual(255, pixels[4 * 7 + 4]);
    try std.testing.expect(pixels[5 * 7 + 5] > 0 and pixels[5 * 7 + 5] < 255);
}

test "gui raster: filled circle area is within two percent" {
    var points: [96]Point = undefined;
    const radius: f32 = 20.25;
    for (&points, 0..) |*point, i| {
        const angle = @as(f32, @floatFromInt(i)) * (@as(f32, std.math.tau) / points.len);
        point.* = .{ .x = 22 + radius * @cos(angle), .y = 22 + radius * @sin(angle) };
    }
    var mask: raster.Mask = undefined;
    var scan: ShapeRow = .{};
    const tile: raster.Tile = .{ .origin = .{ .x = 0, .y = 0 }, .width = 44, .height = 44 };
    const pixels = raster.coverage(&mask, &scan, &points, .{}, .fill, tile);
    const expected = std.math.pi * radius * radius;
    try std.testing.expectApproxEqRel(expected, area(pixels), 0.02);
}

test "gui raster: dashes leave gaps and the cache key includes density and tile origin" {
    var mask: raster.Mask = undefined;
    var scan: ShapeRow = .{};
    const points = [_]Point{ .{ .x = 0, .y = 1 }, .{ .x = 12, .y = 1 } };
    const paint: ymui.command.ShapePaint = .{ .width = 2, .dash = .{ .on = 3, .off = 2 } };
    const tile: raster.Tile = .{ .origin = .{ .x = 0, .y = 0 }, .width = 12, .height = 2 };
    const pixels = raster.coverage(&mask, &scan, &points, paint, .stroke, tile);
    try std.testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0, 0, 255 }, pixels[0..6]);
    const key = raster.key(&points, paint, .stroke, tile);
    var changed = tile;
    changed.density = 2;
    try std.testing.expect(key != raster.key(&points, paint, .stroke, changed));
    changed = tile;
    changed.origin.x = 1;
    try std.testing.expect(key != raster.key(&points, paint, .stroke, changed));
}
const TileProbe = struct {
    const Rect = paint_gui.PixelRect;
    images: u32 = 0,
    uploads: u32 = 0,
    columns: u32 = 0,
    contiguous: bool = true,

    pub const Error = error{};

    pub fn fill(_: *TileProbe, _: Rect, _: ymui.command.Rgba) Error!void {}
    pub fn clip(_: *TileProbe, _: ?Rect) Error!void {}
    pub fn flush(_: *TileProbe) Error!void {}
    pub fn upload(probe: *TileProbe, _: *const font.Atlas, _: font.Area) Error!void {
        probe.uploads += 1;
    }
    pub fn image(probe: *TileProbe, src: font.Area, dest: Rect, _: ymui.command.Rgba) Error!void {
        probe.contiguous = probe.contiguous and src.width == dest.width and dest.x == probe.columns;
        probe.images += 1;
        probe.columns += src.width;
    }
};

test "gui raster: the painter tiles a path and reuses its atlas entries" {
    const gpa = std.testing.allocator;
    var atlas: font.Atlas = try .init(gpa);
    defer atlas.deinit(gpa);
    var fonts: font.Fonts = try .init();
    defer fonts.deinit();
    const size: ymui.metrics.Size = .{ .width = 300, .height = 32 };
    const frame: ymui.Frame = .{
        .metrics = .pixels(size, 1),
        .commands = &.{.{
            .box = .{ .width = 260, .height = 20 },
            .kind = .{ .shape = @fromBackingInt(0) },
        }},
        .shapes = &.{.{
            .kind = .polygon,
            .points = .{ .start = 0, .len = 4 },
            .paint = .{ .fill = .accent, .closed = true },
            .fill = .{ .r = 255, .a = 255 },
            .stroke = .{},
        }},
        .shape_points = &.{
            .{ .x = 0, .y = 0 },    .{ .x = 260, .y = 0 },
            .{ .x = 260, .y = 20 }, .{ .x = 0, .y = 20 },
        },
        .data = &.{},
        .text = "",
    };
    const resources: paint_gui.Resources = .{ .atlas = &atlas, .fonts = &fonts };
    var probe: TileProbe = .{};
    try paint_gui.paint(&frame, &probe, resources, .{ .logical = size }, .{});
    try std.testing.expectEqual(3, probe.images);
    try std.testing.expectEqual(3, probe.uploads);
    try std.testing.expectEqual(260, probe.columns);
    try std.testing.expect(probe.contiguous);
    try std.testing.expectEqual(3, atlas.misses);
    probe = .{};
    try paint_gui.paint(&frame, &probe, resources, .{ .logical = size }, .{});
    try std.testing.expectEqual(3, probe.images);
    try std.testing.expectEqual(0, probe.uploads);
    try std.testing.expectEqual(3, atlas.misses);
}
