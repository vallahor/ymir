//! Adds custom and Geist geometric glyphs to the bundled icon font (ui/gui/icons/lucide.ttf).
//!
//!   icon_glyphs FONT
//!
//! Each icon is drawn on a 24-unit grid with a round stroke 2 units wide. A font glyph is a filled
//! outline, so this program turns each stroke into filled TrueType contours: a ring (an outer
//! contour and a reversed inner one) for a circle, and for a path a bar per segment and a
//! disc per point. The pieces of one stroke overlap with the same winding, so the rasterizer fills
//! their union. A codepoint the font already maps stays as it is, so a second run changes
//! nothing. The new glyphs go after the last glyph; the other tables keep their glyph ids.
//! `zig build icon_glyphs` rewrites the font in place. Exit 0 on success, 1 on an error.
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
    // triangle: "M13.73 4a2 2 0 0 0-3.46 0l-8 14A2 2 0 0 0 4 21h16a2 2 0 0 0 1.73-3Z", a
    // closed path whose three corners are arcs of radius 2.
    const top: Point = .{ .x = 12 + @sqrt(3.0), .y = 4 };
    var outline: std.ArrayList(Point) = .empty;
    try outline.append(arena, top);
    try arc(arena, &outline, .{ .x = 12, .y = 5 }, 2, -std.math.pi / 6.0, -5 * std.math.pi / 6.0);
    try outline.append(arena, .{ .x = 4 - @sqrt(3.0), .y = 18 });
    try arc(arena, &outline, .{ .x = 4, .y = 19 }, 2, 7 * std.math.pi / 6.0, std.math.pi / 2.0);
    try outline.append(arena, .{ .x = 20, .y = 21 });
    try arc(arena, &outline, .{ .x = 20, .y = 19 }, 2, std.math.pi / 2.0, -std.math.pi / 6.0);
    try outline.append(arena, top);
    const triangle = try arena.dupe(Shape, &.{.{ .path = outline.items }});
    // dot: Lucide `<circle cx="12" cy="12" r="1"/>` with stroke width 2 (a solid disc of radius 2
    // on the 24-unit grid, matching the inner dot of `circle-dot`).
    const dot = try arena.dupe(Shape, &.{
        .{ .circle = .{ .center = .{ .x = 12, .y = 12 }, .radius = 1 } },
    });
    // chart-no-axes-column: "M5 21v-6", "M12 21V3", "M19 21V9" on the 24-unit grid.
    const left_bar = try arena.dupe(Point, &.{ .{ .x = 5, .y = 21 }, .{ .x = 5, .y = 15 } });
    const mid_bar = try arena.dupe(Point, &.{ .{ .x = 12, .y = 21 }, .{ .x = 12, .y = 3 } });
    const right_bar = try arena.dupe(Point, &.{ .{ .x = 19, .y = 21 }, .{ .x = 19, .y = 9 } });
    const chart_no_axes_column = try arena.dupe(Shape, &.{
        .{ .path = left_bar },
        .{ .path = mid_bar },
        .{ .path = right_bar },
    });

    // Geist geometric hierarchy icons (24-unit grid, uniform stroke):
    // 0xe905 layers_2: two stacked isometric planes (top diamond + lower V).
    const layers_top = try arena.dupe(Point, &.{
        .{ .x = 12, .y = 3.75 },
        .{ .x = 21.3, .y = 9.15 },
        .{ .x = 12, .y = 14.55 },
        .{ .x = 2.7, .y = 9.15 },
        .{ .x = 12, .y = 3.75 },
    });
    const layers_bottom = try arena.dupe(Point, &.{
        .{ .x = 2.7, .y = 14.55 },
        .{ .x = 12, .y = 19.95 },
        .{ .x = 21.3, .y = 14.55 },
    });
    const layers_2 = try arena.dupe(Shape, &.{
        .{ .path = layers_top },
        .{ .path = layers_bottom },
    });

    // 0xe906 pyramid: 3D isometric pyramid with vertical center ridge.
    const pyramid_outer = try arena.dupe(Point, &.{
        .{ .x = 12, .y = 3.0 },
        .{ .x = 21.0, .y = 17.1 },
        .{ .x = 12, .y = 21.3 },
        .{ .x = 3.0, .y = 17.1 },
        .{ .x = 12, .y = 3.0 },
    });
    const pyramid_ridge = try arena.dupe(Point, &.{
        .{ .x = 12, .y = 3.0 },
        .{ .x = 12, .y = 21.3 },
    });
    const geist_pyramid = try arena.dupe(Shape, &.{
        .{ .path = pyramid_outer },
        .{ .path = pyramid_ridge },
    });

    // 0xe907 diamond: crisp geometric diamond.
    const diamond_pts = try arena.dupe(Point, &.{
        .{ .x = 12, .y = 2.7 },
        .{ .x = 21.3, .y = 12.0 },
        .{ .x = 12, .y = 21.3 },
        .{ .x = 2.7, .y = 12.0 },
        .{ .x = 12, .y = 2.7 },
    });
    const geist_diamond = try arena.dupe(Shape, &.{
        .{ .path = diamond_pts },
    });

    // 0xe908 square: rounded square centered at (12, 12), x=3.75..20.25, y=3.75..20.25, r=2.4.
    var sq_pts: std.ArrayList(Point) = .empty;
    const sq_r: f64 = 2.4;
    const sq_lo: f64 = 3.75;
    const sq_hi: f64 = 20.25;
    try sq_pts.append(arena, .{ .x = sq_lo + sq_r, .y = sq_lo });
    try sq_pts.append(arena, .{ .x = sq_hi - sq_r, .y = sq_lo });
    try arc(arena, &sq_pts, .{ .x = sq_hi - sq_r, .y = sq_lo + sq_r }, sq_r, -std.math.pi / 2.0, 0);
    try sq_pts.append(arena, .{ .x = sq_hi, .y = sq_hi - sq_r });
    try arc(arena, &sq_pts, .{ .x = sq_hi - sq_r, .y = sq_hi - sq_r }, sq_r, 0, std.math.pi / 2.0);
    try sq_pts.append(arena, .{ .x = sq_lo + sq_r, .y = sq_hi });
    try arc(
        arena,
        &sq_pts,
        .{ .x = sq_lo + sq_r, .y = sq_hi - sq_r },
        sq_r,
        std.math.pi / 2.0,
        std.math.pi,
    );
    try sq_pts.append(arena, .{ .x = sq_lo, .y = sq_lo + sq_r });
    try arc(
        arena,
        &sq_pts,
        .{ .x = sq_lo + sq_r, .y = sq_lo + sq_r },
        sq_r,
        std.math.pi,
        3.0 * std.math.pi / 2.0,
    );
    const geist_square = try arena.dupe(Shape, &.{
        .{ .path = sq_pts.items },
    });

    // 0xe909 circle: crisp geometric circle centered at (12, 12), r=8.55.
    const geist_circle = try arena.dupe(Shape, &.{
        .{ .circle = .{ .center = .{ .x = 12, .y = 12 }, .radius = 8.55 } },
    });

    // 0xe90a triangle: crisp equilateral triangle with subtle rounded stroke joins.
    const tri_pts = try arena.dupe(Point, &.{
        .{ .x = 12, .y = 3.45 },
        .{ .x = 21.3, .y = 19.95 },
        .{ .x = 2.7, .y = 19.95 },
        .{ .x = 12, .y = 3.45 },
    });
    const geist_triangle = try arena.dupe(Shape, &.{
        .{ .path = tri_pts },
    });

    // 0xe90b minus: the horizontal stroke of `plus`.
    const minus = try arena.dupe(Shape, &.{
        .{ .path = try arena.dupe(Point, &.{ .{ .x = 5, .y = 12 }, .{ .x = 19, .y = 12 } }) },
    });

    return arena.dupe(NewGlyph, &.{
        .{ .codepoint = 0xe902, .shapes = triangle },
        .{ .codepoint = 0xe903, .shapes = dot },
        .{ .codepoint = 0xe904, .shapes = chart_no_axes_column },
        .{ .codepoint = 0xe905, .shapes = layers_2 },
        .{ .codepoint = 0xe906, .shapes = geist_pyramid },
        .{ .codepoint = 0xe907, .shapes = geist_diamond },
        .{ .codepoint = 0xe908, .shapes = geist_square },
        .{ .codepoint = 0xe909, .shapes = geist_circle },
        .{ .codepoint = 0xe90a, .shapes = geist_triangle },
        .{ .codepoint = 0xe90b, .shapes = minus },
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
            try contours.append(arena, outer.items);
            if (r > h) {
                const inner = try circle_contour(
                    arena,
                    center[0],
                    center[1],
                    r - h,
                    RING_SEGMENTS,
                );
                std.mem.reverse(FontPoint, inner.items);
                try contours.append(arena, inner.items);
            }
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
        std.debug.print("usage: icon_glyphs FONT\n", .{});
        return 1;
    }
    const path = args[1];
    const cwd = std.Io.Dir.cwd();
    const font = cwd.readFileAlloc(io, path, arena, .limited(FONT_BYTES_MAX)) catch |err| {
        std.debug.print("icon_glyphs: read {s}: {t}\n", .{ path, err });
        return 1;
    };
    const glyphs = new_glyphs(arena) catch return 1;
    var added: u32 = 0;
    const result = add_glyphs(arena, font, glyphs, &added) catch |err| {
        std.debug.print("icon_glyphs: {s}: {t}\n", .{ path, err });
        return 1;
    };
    if (added == 0) {
        std.debug.print("icon_glyphs: {s} has every glyph\n", .{path});
        return 0;
    }
    cwd.writeFile(io, .{ .sub_path = path, .data = result }) catch |err| {
        std.debug.print("icon_glyphs: write {s}: {t}\n", .{ path, err });
        return 1;
    };
    std.debug.print("icon_glyphs: {s}: {d} glyphs added\n", .{ path, added });
    return 0;
}
