//! Adds glyphs that the bundled Lucide icon font (ui/gui/icons/lucide.ttf) lacks.
//!
//!   lucide_glyphs FONT
//!
//! The outlines come from the Lucide icon data (ISC licence, ui/gui/icons/LICENSE): each icon is
//! drawn on a 24-unit grid with a round stroke 2 units wide. A font glyph is a filled outline, so
//! this program turns each stroke into filled TrueType contours: a ring (an outer contour and a
//! reversed inner one) for a circle or a rounded rectangle, and for a path a bar per segment and a
//! disc per point. The pieces of one stroke overlap with the same winding, so the rasterizer fills
//! their union. A codepoint the font already maps stays as it is, so a second run changes
//! nothing. The new glyphs go after the last glyph; the other tables keep their glyph ids.
//! `zig build lucide_glyphs` rewrites the font in place. Exit 0 on success, 1 on an error.
const std = @import("std");
const assert = std.debug.assert;

/// The largest font this program reads.
const FONT_BYTES_MAX = 1 << 20;
/// The most tables of the font.
const TABLES_MAX = 32;
/// The most codepoint mappings of the font's cmap.
const MAPPINGS_MAX = 4096;
/// Font units per grid unit: the em (1000) over the 24-unit icon grid.
const UNITS_PER_GRID: f64 = 1000.0 / 24.0;
/// Half the stroke width, in grid units.
const HALF_STROKE: f64 = 1;
/// Quadratic segments of a ring's circle, and of a joint's disc.
const RING_SEGMENTS = 8;
const DISC_SEGMENTS = 4;
/// Straight pieces of a flattened arc or cubic.
const CURVE_PIECES = 8;

/// A point on the 24-unit icon grid, y down as in the icon data.
const Point = struct { x: f64, y: f64 };

const Shape = union(enum) {
    circle: struct { center: Point, radius: f64 },
    rounded_rect: struct { x: f64, y: f64, width: f64, height: f64, radius: f64 },
    /// The points of an open path; arcs and cubics come flattened.
    path: []const Point,
};

const NewGlyph = struct {
    /// A codepoint of this program, not of the Lucide font: the subset keeps the Lucide
    /// codepoints of its other glyphs, and a later full font may give these others.
    codepoint: u16,
    shapes: []const Shape,
};

/// The glyphs to add, from the icon data of @lucide/svelte 1.47.0.
fn new_glyphs(arena: std.mem.Allocator) error{OutOfMemory}![]const NewGlyph {
    // workflow: rect 3,3 8x8 rx 2; path "M7 11v4a2 2 0 0 0 2 2h4"; rect 13,13 8x8 rx 2.
    var workflow_path: std.ArrayList(Point) = .empty;
    try workflow_path.append(arena, .{ .x = 7, .y = 11 });
    try arc(arena, &workflow_path, .{ .x = 9, .y = 15 }, 2, std.math.pi, std.math.pi / 2.0);
    try workflow_path.append(arena, .{ .x = 13, .y = 17 });
    // glasses: circles at 6,15 and 18,15 with radius 4; the bridge
    // "M14 15a2 2 0 0 0-2-2 2 2 0 0 0-2 2"; the arms "M2.5 13 5 7c.7-1.3 1.4-2 3-2" and
    // "M21.5 13 19 7c-.7-1.3-1.5-2-3-2".
    var bridge: std.ArrayList(Point) = .empty;
    try arc(arena, &bridge, .{ .x = 12, .y = 15 }, 2, 0, -std.math.pi);
    var left_arm: std.ArrayList(Point) = .empty;
    try left_arm.append(arena, .{ .x = 2.5, .y = 13 });
    try cubic(arena, &left_arm, .{
        .{ .x = 5, .y = 7 }, .{ .x = 5.7, .y = 5.7 }, .{ .x = 6.4, .y = 5 }, .{ .x = 8, .y = 5 },
    });
    var right_arm: std.ArrayList(Point) = .empty;
    try right_arm.append(arena, .{ .x = 21.5, .y = 13 });
    try cubic(arena, &right_arm, .{
        .{ .x = 19, .y = 7 },   .{ .x = 18.3, .y = 5.7 },
        .{ .x = 17.5, .y = 5 }, .{ .x = 16, .y = 5 },
    });
    const workflow = try arena.dupe(Shape, &.{
        .{ .rounded_rect = .{ .x = 3, .y = 3, .width = 8, .height = 8, .radius = 2 } },
        .{ .path = workflow_path.items },
        .{ .rounded_rect = .{ .x = 13, .y = 13, .width = 8, .height = 8, .radius = 2 } },
    });
    const glasses = try arena.dupe(Shape, &.{
        .{ .circle = .{ .center = .{ .x = 6, .y = 15 }, .radius = 4 } },
        .{ .circle = .{ .center = .{ .x = 18, .y = 15 }, .radius = 4 } },
        .{ .path = bridge.items },
        .{ .path = left_arm.items },
        .{ .path = right_arm.items },
    });
    return arena.dupe(NewGlyph, &.{
        .{ .codepoint = 0xe900, .shapes = workflow },
        .{ .codepoint = 0xe901, .shapes = glasses },
    });
}

/// Appends the points after the start of an arc from angle `from` to angle `to` (radians,
/// y down); the caller has its start point.
fn arc(
    arena: std.mem.Allocator,
    points: *std.ArrayList(Point),
    center: Point,
    radius: f64,
    from: f64,
    to: f64,
) error{OutOfMemory}!void {
    for (1..CURVE_PIECES + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) / CURVE_PIECES;
        const angle = from + (to - from) * t;
        try points.append(arena, .{
            .x = center.x + radius * @cos(angle),
            .y = center.y + radius * @sin(angle),
        });
    }
}

/// Appends a line to `c[0]`, then the points after it of the cubic `c`.
fn cubic(
    arena: std.mem.Allocator,
    points: *std.ArrayList(Point),
    c: [4]Point,
) error{OutOfMemory}!void {
    try points.append(arena, c[0]);
    for (1..CURVE_PIECES + 1) |i| {
        const t = @as(f64, @floatFromInt(i)) / CURVE_PIECES;
        const u = 1 - t;
        const w0 = u * u * u;
        const w1 = 3 * u * u * t;
        const w2 = 3 * u * t * t;
        const w3 = t * t * t;
        try points.append(arena, .{
            .x = w0 * c[0].x + w1 * c[1].x + w2 * c[2].x + w3 * c[3].x,
            .y = w0 * c[0].y + w1 * c[1].y + w2 * c[2].y + w3 * c[3].y,
        });
    }
}

/// A point in font units, y up.
const FontPoint = struct { x: f64, y: f64, on: bool };
const Contour = []const FontPoint;

fn to_font(p: Point) [2]f64 {
    return .{ p.x * UNITS_PER_GRID, (24 - p.y) * UNITS_PER_GRID };
}

/// A clockwise circle of quadratic segments (in font units, y up): an on-curve point at each
/// segment end and an off-curve point between, on the tangents' crossing.
fn circle_contour(
    arena: std.mem.Allocator,
    cx: f64,
    cy: f64,
    radius: f64,
    segments: u32,
) error{OutOfMemory}!std.ArrayList(FontPoint) {
    var points: std.ArrayList(FontPoint) = .empty;
    const step = 2 * std.math.pi / @as(f64, @floatFromInt(segments));
    const control = radius / @cos(step / 2);
    for (0..segments) |i| {
        const angle = -step * @as(f64, @floatFromInt(i));
        try points.append(arena, .{
            .x = cx + radius * @cos(angle),
            .y = cy + radius * @sin(angle),
            .on = true,
        });
        const mid = angle - step / 2;
        try points.append(arena, .{
            .x = cx + control * @cos(mid),
            .y = cy + control * @sin(mid),
            .on = false,
        });
    }
    return points;
}

/// A clockwise rounded rectangle from (x0, y0) to (x1, y1) in font units, y up; each corner is
/// two quadratic segments.
fn rounded_rect_contour(
    arena: std.mem.Allocator,
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,
    radius: f64,
) error{OutOfMemory}!std.ArrayList(FontPoint) {
    assert(x1 - x0 >= 2 * radius and y1 - y0 >= 2 * radius);
    var points: std.ArrayList(FontPoint) = .empty;
    const half_pi = std.math.pi / 2.0;
    // The corners clockwise from the top right, each from its start angle down by 90 degrees.
    const corners = [_][3]f64{
        .{ x1 - radius, y1 - radius, half_pi },
        .{ x1 - radius, y0 + radius, 0 },
        .{ x0 + radius, y0 + radius, -half_pi },
        .{ x0 + radius, y1 - radius, std.math.pi },
    };
    const control = radius / @cos(std.math.pi / 8.0);
    for (corners) |corner| {
        const cx, const cy, const start = corner;
        for (0..4) |k| {
            const angle = start - std.math.pi / 8.0 * @as(f64, @floatFromInt(k));
            const on = k % 2 == 0;
            const r = if (on) radius else control;
            try points.append(arena, .{
                .x = cx + r * @cos(angle),
                .y = cy + r * @sin(angle),
                .on = on,
            });
        }
        try points.append(arena, .{
            .x = cx + radius * @cos(start - half_pi),
            .y = cy + radius * @sin(start - half_pi),
            .on = true,
        });
    }
    return points;
}

/// Twice the signed area of a contour's on-curve polygon: negative when it runs clockwise (y up).
fn signed_area(points: []const FontPoint) f64 {
    var sum: f64 = 0;
    for (points, 0..) |p, i| {
        const q = points[(i + 1) % points.len];
        sum += p.x * q.y - q.x * p.y;
    }
    return sum;
}

/// The filled contours of one shape's stroke: clockwise solids, counterclockwise holes.
fn stroke(
    arena: std.mem.Allocator,
    contours: *std.ArrayList(Contour),
    shape: Shape,
) error{OutOfMemory}!void {
    const h = HALF_STROKE * UNITS_PER_GRID;
    switch (shape) {
        .circle => |c| {
            const center = to_font(c.center);
            const r = c.radius * UNITS_PER_GRID;
            const outer = try circle_contour(arena, center[0], center[1], r + h, RING_SEGMENTS);
            const inner = try circle_contour(arena, center[0], center[1], r - h, RING_SEGMENTS);
            std.mem.reverse(FontPoint, inner.items);
            try contours.append(arena, outer.items);
            try contours.append(arena, inner.items);
        },
        .rounded_rect => |rect| {
            const low = to_font(.{ .x = rect.x, .y = rect.y + rect.height });
            const high = to_font(.{ .x = rect.x + rect.width, .y = rect.y });
            const r = rect.radius * UNITS_PER_GRID;
            const outer = try rounded_rect_contour(
                arena,
                low[0] - h,
                low[1] - h,
                high[0] + h,
                high[1] + h,
                r + h,
            );
            const inner = try rounded_rect_contour(
                arena,
                low[0] + h,
                low[1] + h,
                high[0] - h,
                high[1] - h,
                r - h,
            );
            std.mem.reverse(FontPoint, inner.items);
            try contours.append(arena, outer.items);
            try contours.append(arena, inner.items);
        },
        .path => |points| {
            for (points, 0..) |point, i| {
                const p = to_font(point);
                const disc = try circle_contour(arena, p[0], p[1], h, DISC_SEGMENTS);
                try contours.append(arena, disc.items);
                if (i + 1 == points.len) break;
                const q = to_font(points[i + 1]);
                const dx = q[0] - p[0];
                const dy = q[1] - p[1];
                const length = @sqrt(dx * dx + dy * dy);
                if (length == 0) continue;
                const nx = -dy / length * h;
                const ny = dx / length * h;
                const bar = try arena.dupe(FontPoint, &.{
                    .{ .x = p[0] + nx, .y = p[1] + ny, .on = true },
                    .{ .x = q[0] + nx, .y = q[1] + ny, .on = true },
                    .{ .x = q[0] - nx, .y = q[1] - ny, .on = true },
                    .{ .x = p[0] - nx, .y = p[1] - ny, .on = true },
                });
                if (signed_area(bar) > 0) std.mem.reverse(FontPoint, bar);
                try contours.append(arena, bar);
            }
        },
    }
}

const Box = struct { x_min: i16, y_min: i16, x_max: i16, y_max: i16 };

const Encoded = struct { bytes: []const u8, box: Box, points: u16, contours: u16 };

fn unit(value: f64) i16 {
    return @intFromFloat(@round(value));
}

/// A simple TrueType glyph: every coordinate a 16-bit delta, no instructions, padded to an
/// even length for the short loca format.
fn encode(
    arena: std.mem.Allocator,
    contours: []const Contour,
) error{ OutOfMemory, TooBig }!Encoded {
    var count: usize = 0;
    for (contours) |c| count += c.len;
    if (count > std.math.maxInt(u16) or contours.len > std.math.maxInt(i16)) return error.TooBig;
    var box: Box = .{
        .x_min = std.math.maxInt(i16),
        .y_min = std.math.maxInt(i16),
        .x_max = std.math.minInt(i16),
        .y_max = std.math.minInt(i16),
    };
    for (contours) |c| for (c) |p| {
        box.x_min = @min(box.x_min, unit(p.x));
        box.y_min = @min(box.y_min, unit(p.y));
        box.x_max = @max(box.x_max, unit(p.x));
        box.y_max = @max(box.y_max, unit(p.y));
    };
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try put(w, i16, @intCast(contours.len));
    try put(w, i16, box.x_min);
    try put(w, i16, box.y_min);
    try put(w, i16, box.x_max);
    try put(w, i16, box.y_max);
    var end: usize = 0;
    for (contours) |c| {
        end += c.len;
        try put(w, u16, @intCast(end - 1));
    }
    try put(w, u16, 0);
    for (contours) |c| for (c) |p| try put(w, u8, @intFromBool(p.on));
    var last: i16 = 0;
    for (contours) |c| for (c) |p| {
        try put(w, i16, unit(p.x) - last);
        last = unit(p.x);
    };
    last = 0;
    for (contours) |c| for (c) |p| {
        try put(w, i16, unit(p.y) - last);
        last = unit(p.y);
    };
    if (out.written().len % 2 == 1) try put(w, u8, 0);
    return .{
        .bytes = out.written(),
        .box = box,
        .points = @intCast(count),
        .contours = @intCast(contours.len),
    };
}

fn put(w: *std.Io.Writer, comptime T: type, value: T) error{OutOfMemory}!void {
    w.writeInt(T, value, .big) catch return error.OutOfMemory;
}

fn get(comptime T: type, bytes: []const u8, at: usize) error{Malformed}!T {
    if (at + @sizeOf(T) > bytes.len) return error.Malformed;
    return std.mem.readInt(T, bytes[at..][0..@sizeOf(T)], .big);
}

const Table = struct { tag: [4]u8, data: []const u8 };

const Mapping = struct { codepoint: u16, glyph: u16 };

/// The codepoint mappings of the font's first format 4 cmap subtable.
fn read_cmap(
    arena: std.mem.Allocator,
    cmap: []const u8,
) error{ OutOfMemory, Malformed, TooBig }!std.ArrayList(Mapping) {
    const count = try get(u16, cmap, 2);
    var mappings: std.ArrayList(Mapping) = .empty;
    for (0..count) |i| {
        const offset = try get(u32, cmap, 4 + 8 * i + 4);
        const sub = cmap[@min(offset, cmap.len)..];
        if (try get(u16, sub, 0) != 4) continue;
        const seg_x2 = try get(u16, sub, 6);
        const ends = 14;
        const starts = ends + seg_x2 + 2;
        const deltas = starts + seg_x2;
        const ranges = deltas + seg_x2;
        for (0..seg_x2 / 2) |k| {
            const last = try get(u16, sub, ends + 2 * k);
            const first = try get(u16, sub, starts + 2 * k);
            const delta = try get(u16, sub, deltas + 2 * k);
            const range = try get(u16, sub, ranges + 2 * k);
            if (first > last) return error.Malformed;
            var codepoint: u32 = first;
            while (codepoint <= last and codepoint != 0xffff) : (codepoint += 1) {
                var glyph: u16 = if (range == 0)
                    @truncate(codepoint +% delta)
                else
                    try get(u16, sub, ranges + 2 * k + range + 2 * (codepoint - first));
                if (range != 0 and glyph != 0) glyph +%= delta;
                if (glyph == 0) continue;
                if (mappings.items.len == MAPPINGS_MAX) return error.TooBig;
                try mappings.append(arena, .{ .codepoint = @intCast(codepoint), .glyph = glyph });
            }
        }
        return mappings;
    }
    return error.Malformed;
}

/// A cmap with one format 4 subtable, a segment per codepoint, for Unicode (0, 3) and
/// Windows (3, 1).
fn write_cmap(arena: std.mem.Allocator, mappings: []const Mapping) error{OutOfMemory}![]const u8 {
    const segments: u16 = @intCast(mappings.len + 1);
    const selector = std.math.log2_int(u16, segments);
    const search: u16 = @as(u16, 2) << selector;
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    try put(w, u16, 0);
    try put(w, u16, 2);
    for ([_][2]u16{ .{ 0, 3 }, .{ 3, 1 } }) |record| {
        try put(w, u16, record[0]);
        try put(w, u16, record[1]);
        try put(w, u32, 20);
    }
    try put(w, u16, 4);
    try put(w, u16, 16 + 8 * segments);
    try put(w, u16, 0);
    try put(w, u16, 2 * segments);
    try put(w, u16, search);
    try put(w, u16, selector);
    try put(w, u16, 2 * segments - search);
    for (mappings) |m| try put(w, u16, m.codepoint);
    try put(w, u16, 0xffff);
    try put(w, u16, 0);
    for (mappings) |m| try put(w, u16, m.codepoint);
    try put(w, u16, 0xffff);
    for (mappings) |m| try put(w, u16, m.glyph -% m.codepoint);
    try put(w, u16, 1);
    for (0..segments) |_| try put(w, u16, 0);
    return out.written();
}

fn checksum(data: []const u8) u32 {
    var sum: u32 = 0;
    var i: usize = 0;
    while (i < data.len) : (i += 4) {
        var word: [4]u8 = @splat(0);
        const n = @min(4, data.len - i);
        @memcpy(word[0..n], data[i..][0..n]);
        sum +%= std.mem.readInt(u32, &word, .big);
    }
    return sum;
}

fn find(tables: []const Table, tag: *const [4]u8) error{Malformed}!usize {
    for (tables, 0..) |t, i| {
        if (std.mem.eql(u8, &t.tag, tag)) return i;
    }
    return error.Malformed;
}

const Error = error{ OutOfMemory, Malformed, TooBig };

/// The font with the new glyphs; `added` counts them.
fn add_glyphs(
    arena: std.mem.Allocator,
    font: []const u8,
    glyphs: []const NewGlyph,
    added: *u32,
) Error![]const u8 {
    const count = try get(u16, font, 4);
    if (count > TABLES_MAX) return error.TooBig;
    var tables: [TABLES_MAX]Table = undefined;
    for (0..count) |i| {
        const record = 12 + 16 * i;
        const offset = try get(u32, font, record + 8);
        const length = try get(u32, font, record + 12);
        if (offset + length > font.len) return error.Malformed;
        tables[i] = .{ .tag = font[record..][0..4].*, .data = font[offset..][0..length] };
    }
    const all = tables[0..count];
    const head = try arena.dupe(u8, all[try find(all, "head")].data);
    const maxp = try arena.dupe(u8, all[try find(all, "maxp")].data);
    const hhea = all[try find(all, "hhea")].data;
    const old_loca = all[try find(all, "loca")].data;
    const old_glyf = all[try find(all, "glyf")].data;
    const old_hmtx = all[try find(all, "hmtx")].data;
    // Short offsets (half the byte offset) only.
    if (try get(i16, head, 50) != 0) return error.Malformed;
    const glyph_count = try get(u16, maxp, 4);
    const metrics = try get(u16, hhea, 34);
    const hmtx_bytes = 4 * @as(usize, metrics) + 2 * @as(usize, glyph_count - metrics);
    if (old_hmtx.len != hmtx_bytes) return error.Malformed;
    if (old_loca.len < 2 * (@as(usize, glyph_count) + 1)) return error.Malformed;
    var mappings = try read_cmap(arena, all[try find(all, "cmap")].data);

    var glyf: std.ArrayList(u8) = .empty;
    const glyf_end = 2 * @as(usize, try get(u16, old_loca, 2 * glyph_count));
    if (glyf_end > old_glyf.len) return error.Malformed;
    try glyf.appendSlice(arena, old_glyf[0..glyf_end]);
    var loca: std.ArrayList(u8) = .empty;
    try loca.appendSlice(arena, old_loca[0 .. 2 * @as(usize, glyph_count)]);
    var hmtx: std.ArrayList(u8) = .empty;
    try hmtx.appendSlice(arena, old_hmtx);
    var points_max = try get(u16, maxp, 6);
    var contours_max = try get(u16, maxp, 8);
    var next = glyph_count;
    var box: Box = .{
        .x_min = try get(i16, head, 36),
        .y_min = try get(i16, head, 38),
        .x_max = try get(i16, head, 40),
        .y_max = try get(i16, head, 42),
    };
    var last_codepoint: u16 = 0;
    added.* = 0;
    for (glyphs) |glyph| {
        const mapped = for (mappings.items) |m| {
            if (m.codepoint == glyph.codepoint) break true;
        } else false;
        if (mapped) continue;
        var contours: std.ArrayList(Contour) = .empty;
        for (glyph.shapes) |shape| try stroke(arena, &contours, shape);
        const encoded = try encode(arena, contours.items);
        var at: [2]u8 = undefined;
        std.mem.writeInt(u16, &at, @intCast(glyf.items.len / 2), .big);
        try loca.appendSlice(arena, &at);
        try glyf.appendSlice(arena, encoded.bytes);
        std.mem.writeInt(i16, &at, encoded.box.x_min, .big);
        try hmtx.appendSlice(arena, &at);
        points_max = @max(points_max, encoded.points);
        contours_max = @max(contours_max, encoded.contours);
        box = .{
            .x_min = @min(box.x_min, encoded.box.x_min),
            .y_min = @min(box.y_min, encoded.box.y_min),
            .x_max = @max(box.x_max, encoded.box.x_max),
            .y_max = @max(box.y_max, encoded.box.y_max),
        };
        if (mappings.items.len == MAPPINGS_MAX) return error.TooBig;
        try mappings.append(arena, .{ .codepoint = glyph.codepoint, .glyph = next });
        last_codepoint = @max(last_codepoint, glyph.codepoint);
        next += 1;
        added.* += 1;
    }
    if (added.* == 0) return font;
    if (glyf.items.len / 2 > std.math.maxInt(u16)) return error.TooBig;
    var end: [2]u8 = undefined;
    std.mem.writeInt(u16, &end, @intCast(glyf.items.len / 2), .big);
    try loca.appendSlice(arena, &end);
    std.mem.writeInt(u16, maxp[4..6], next, .big);
    std.mem.writeInt(u16, maxp[6..8], points_max, .big);
    std.mem.writeInt(u16, maxp[8..10], contours_max, .big);
    std.mem.writeInt(i16, head[36..38], box.x_min, .big);
    std.mem.writeInt(i16, head[38..40], box.y_min, .big);
    std.mem.writeInt(i16, head[40..42], box.x_max, .big);
    std.mem.writeInt(i16, head[42..44], box.y_max, .big);
    std.mem.writeInt(u32, head[8..12], 0, .big);
    std.mem.sort(Mapping, mappings.items, {}, struct {
        fn less(_: void, a: Mapping, b: Mapping) bool {
            return a.codepoint < b.codepoint;
        }
    }.less);
    const os2_index = try find(all, "OS/2");
    const os2 = try arena.dupe(u8, all[os2_index].data);
    if (try get(u16, os2, 66) < last_codepoint) {
        std.mem.writeInt(u16, os2[66..68], last_codepoint, .big);
    }
    all[os2_index].data = os2;
    all[try find(all, "head")].data = head;
    all[try find(all, "maxp")].data = maxp;
    all[try find(all, "glyf")].data = glyf.items;
    all[try find(all, "loca")].data = loca.items;
    all[try find(all, "hmtx")].data = hmtx.items;
    all[try find(all, "cmap")].data = try write_cmap(arena, mappings.items);

    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, font[0..12]);
    var offset: usize = 12 + 16 * @as(usize, count);
    for (all) |t| {
        var record: [16]u8 = undefined;
        @memcpy(record[0..4], &t.tag);
        std.mem.writeInt(u32, record[4..8], checksum(t.data), .big);
        std.mem.writeInt(u32, record[8..12], @intCast(offset), .big);
        std.mem.writeInt(u32, record[12..16], @intCast(t.data.len), .big);
        try out.appendSlice(arena, &record);
        offset += std.mem.alignForward(usize, t.data.len, 4);
    }
    var head_at: usize = 0;
    for (all) |t| {
        if (std.mem.eql(u8, &t.tag, "head")) head_at = out.items.len;
        try out.appendSlice(arena, t.data);
        try out.appendNTimes(arena, 0, std.mem.alignForward(usize, t.data.len, 4) - t.data.len);
    }
    const adjust = 0xB1B0AFBA -% checksum(out.items);
    std.mem.writeInt(u32, out.items[head_at + 8 ..][0..4], adjust, .big);
    return out.items;
}

pub fn main(init: std.process.Init) u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = init.minimal.args.toSlice(arena) catch return 1;
    if (args.len != 2) {
        std.debug.print("usage: lucide_glyphs FONT\n", .{});
        return 1;
    }
    const path = args[1];
    const cwd = std.Io.Dir.cwd();
    const font = cwd.readFileAlloc(io, path, arena, .limited(FONT_BYTES_MAX)) catch |err| {
        std.debug.print("lucide_glyphs: read {s}: {t}\n", .{ path, err });
        return 1;
    };
    const glyphs = new_glyphs(arena) catch return 1;
    var added: u32 = 0;
    const result = add_glyphs(arena, font, glyphs, &added) catch |err| {
        std.debug.print("lucide_glyphs: {s}: {t}\n", .{ path, err });
        return 1;
    };
    if (added == 0) {
        std.debug.print("lucide_glyphs: {s} has every glyph\n", .{path});
        return 0;
    }
    cwd.writeFile(io, .{ .sub_path = path, .data = result }) catch |err| {
        std.debug.print("lucide_glyphs: write {s}: {t}\n", .{ path, err });
        return 1;
    };
    std.debug.print("lucide_glyphs: {s}: {d} glyphs added\n", .{ path, added });
    return 0;
}
