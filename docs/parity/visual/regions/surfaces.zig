//! Compare the paint, not the corner setting on a hit target.
const std = @import("std");
const a = @import("inspect.zig");
const Image = @import("gui").png.Image;

// The rectangle painter can square off the lower corners. For a positive uniform
// radius the lower pair is decisive: it can never exceed the upper pair.
pub fn lower_radius(fill: anytype) f32 {
    if (@hasField(@TypeOf(fill), "square_bottom") and fill.square_bottom) return 0;
    return fill.radius;
}

// Use the last nontransparent fill of the bounded surface, not its larger parent.
pub fn radius(ctx: *const a.Context, b: a.Rect, comptime pair: enum { upper, lower }) ?f32 {
    var found: ?f32 = null;
    for (ctx.commands.items) |c| {
        if (c.z != 0 or c.kind != .rectangle or c.kind.rectangle.color.a == 0) continue;
        if (std.meta.eql(c.box, b)) {
            found = if (pair == .upper) c.kind.rectangle.radius else lower_radius(c.kind.rectangle);
        }
    }
    return found;
}

// Both strips must meet flush under the row, including the two outside edges.
pub fn card_join(image: Image) bool {
    if (image.width != 2800 or image.height != 1800) return false;
    const fill = pixel(image, 260, 144);
    for ([_]usize{ 20, 499 }) |x| {
        const outside: usize = if (x == 20) 19 else 500;
        for (207..209) |y| {
            if (!std.meta.eql(pixel(image, x, y), fill)) return false;
            if (std.meta.eql(pixel(image, outside, y), fill)) return false;
        }
    }
    return true;
}

pub fn unfilled(ctx: *const a.Context, tag: []const u8) bool {
    const b = a.bounds(ctx, tag) orelse return false;
    return radius(ctx, b, .upper) == null;
}

fn pixel(image: Image, x: usize, y: usize) [4]u8 {
    return image.pixels[(y * image.width + x) * 4 ..][0..4].*;
}

// A command has only one radius. Inspect the rendered silhouette for mixed corners.
// The box is in physical pixels of this 2x scene, with exclusive right and bottom.
pub fn corners(image: Image, edges: [4]usize, radius_pt: usize, bottom: bool, square: bool) bool {
    if (image.width != 2800 or image.height != 1800) return false;
    const l, const t, const r, const b = .{ edges[0], edges[1], edges[2], edges[3] };
    const radius_px = radius_pt * 2;
    const edge_y = if (bottom) b - 1 else t;
    const fill = pixel(image, (l + r) / 2, edge_y);
    // A solid patch of strip with no tab has square corners too. Require a painted body.
    if (square and std.meta.eql(pixel(image, (l + r) / 2, t - 1), fill)) return false;
    for (0..radius_px) |dy| {
        const y = if (bottom) b - 1 - dy else t + dy;
        for (0..radius_px) |dx| {
            // Beyond the outer half of both edge bands, the inset session can cover the card.
            if (dx >= radius_px / 2 and dy >= radius_px / 2) continue;
            const u = @as(f32, @floatFromInt(radius_px - dx)) - 0.5;
            const v = @as(f32, @floatFromInt(radius_px - dy)) - 0.5;
            const distance = @sqrt(u * u + v * v);
            const rad: f32 = @floatFromInt(radius_px);
            if (!square and @abs(distance - rad) <= 1) continue; // antialias fringe
            const inside = square or distance < rad;
            for ([_]usize{ l + dx, r - 1 - dx }) |x| {
                if (std.meta.eql(pixel(image, x, y), fill) != inside) return false;
            }
        }
    }
    return true;
}
