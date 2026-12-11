//! Coverage masks for canvas paths. Integrate horizontal spans exactly in x and sample them
//! eight times in y. Adjacent tiles use the same pixel grid and do not share pixels.

const std = @import("std");
const ymui = @import("ymui");
const assert = std.debug.assert;
const Point = ymui.metrics.Point;
const ShapePaint = ymui.command.ShapePaint;
const ShapeRow = ymui.renderer.ShapeRow;

pub const SIDE_MAX: u16 = 128;
pub const SAMPLES = 8;
pub const Pass = enum(u8) { fill, stroke };

pub const Tile = struct {
    /// The tile's top left, in physical pixels relative to the exact shape origin.
    origin: Point,
    width: u16,
    height: u16,
    density: f32 = 1,

    fn pixel_count(tile: Tile) usize {
        assert(tile.width > 0 and tile.width <= SIDE_MAX);
        assert(tile.height > 0 and tile.height <= SIDE_MAX);
        return @as(usize, tile.width) * tile.height;
    }
};

pub const Mask = [@as(usize, SIDE_MAX) * SIDE_MAX]u8;

/// Hash initialized geometry fields only. Tint and alpha do not change the coverage mask.
pub fn key(points: []const Point, paint: ShapePaint, pass: Pass, tile: Tile) u128 {
    assert(points.len <= ymui.Canvas.POINTS_MAX);
    var first: std.hash.Wyhash = .init(0x63a9);
    var second: std.hash.Wyhash = .init(0x135f);
    const fields = [_]u32{
        @bitCast(tile.origin.x),
        @bitCast(tile.origin.y),
        @bitCast(tile.density),
        tile.width,
        tile.height,
        @backingInt(pass),
        @bitCast(paint.width),
        @intFromBool(paint.closed),
        if (paint.dash) |dash| @bitCast(dash.on) else 0,
        if (paint.dash) |dash| @bitCast(dash.off) else 0,
    };
    for ([2]*std.hash.Wyhash{ &first, &second }) |hash| {
        hash.update(std.mem.sliceAsBytes(&fields));
        for (points) |point| {
            const coords = [_]f32{ point.x, point.y };
            hash.update(std.mem.sliceAsBytes(&coords));
        }
    }
    return (@as(u128, first.final()) << 64) | second.final();
}

pub fn coverage(
    mask: *Mask,
    scan: *ShapeRow,
    points: []const Point,
    paint: ShapePaint,
    pass: Pass,
    tile: Tile,
) []const u8 {
    assert(std.math.isFinite(tile.density) and tile.density > 0);
    const output = mask[0..tile.pixel_count()];
    const width: f32 = @floatFromInt(tile.width);
    const inverse = 1 / tile.density;
    const clip: ymui.renderer.Interval = .{
        .left = tile.origin.x * inverse,
        .right = (tile.origin.x + width) * inverse,
    };
    for (0..tile.height) |row| {
        var area: [SIDE_MAX]f32 = @splat(0);
        for (0..SAMPLES) |sample| {
            const fraction = (@as(f32, @floatFromInt(sample)) + 0.5) / SAMPLES;
            const y = (tile.origin.y + @as(f32, @floatFromInt(row)) + fraction) * inverse;
            const spans = switch (pass) {
                .fill => scan.fill(points, y, clip),
                .stroke => scan.stroke(points, paint, y, clip, inverse),
            };
            for (spans) |span| {
                const left = std.math.clamp(span.left * tile.density - tile.origin.x, 0, width);
                const right = std.math.clamp(span.right * tile.density - tile.origin.x, 0, width);
                add_span(area[0..tile.width], left, right);
            }
        }
        for (output[row * tile.width ..][0..tile.width], area[0..tile.width]) |*pixel, value| {
            pixel.* = @intFromFloat(@round(@min(value / SAMPLES, 1) * 255));
        }
    }
    return output;
}

fn add_span(row: []f32, left: f32, right: f32) void {
    if (left >= right) return;
    const start: usize = @intFromFloat(@floor(left));
    const end: usize = @intFromFloat(@ceil(right));
    for (start..end) |i| {
        const x: f32 = @floatFromInt(i);
        row[i] += @min(right, x + 1) - @max(left, x);
    }
}

test {
    _ = @import("raster_test.zig");
}
