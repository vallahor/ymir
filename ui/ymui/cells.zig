//! The rules of a renderer in cells that do not depend on the terminal: the rounding of the
//! boxes and the corner glyphs of a border. The padding rule for borders is in the elements
//! (`element.box_padding`).

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const renderer = @import("renderer.zig");

/// A box on the cell grid.
pub const CellRect = struct {
    x: i32,
    y: i32,
    width: i32,
    height: i32,
};

/// Clay splits space in floats (10 cells for 3 children give 3.33 each). The edges round, not
/// the widths, so neighbours neither overlap nor leave a gap: a box is from `round(x)` to
/// `round(x + width)`.
pub fn round_edges(rect: metrics.Rect) CellRect {
    const left: i32 = @intFromFloat(@round(rect.x));
    const top: i32 = @intFromFloat(@round(rect.y));
    const right: i32 = @intFromFloat(@round(rect.x + rect.width));
    const bottom: i32 = @intFromFloat(@round(rect.y + rect.height));
    return .{ .x = left, .y = top, .width = right - left, .height = bottom - top };
}

/// Center the caption on a single cell row. Long captions start at the left and clip.
pub fn image_caption_box(view: metrics.Rect, size: metrics.Size) metrics.Rect {
    const rect = round_edges(view);
    const width: i32 = @intFromFloat(@round(@min(size.width, view.width)));
    return .{
        .x = @floatFromInt(rect.x + @divFloor(@max(0, rect.width - width), 2)),
        .y = @floatFromInt(rect.y + @divFloor(@max(0, rect.height - 1), 2)),
        .width = @floatFromInt(width),
        .height = 1,
    };
}

pub const Corners = struct {
    top_left: u21,
    top_right: u21,
    bottom_left: u21,
    bottom_right: u21,
};

/// The corners of a border: round (╭ ╮ ╰ ╯) for a radius, heavy (┏ ┓ ┗ ┛) for a square focus
/// ring, else light (┌ ┐ └ ┘).
pub fn corners(radius: metrics.Radius, border: metrics.BorderKind) Corners {
    return switch (radius) {
        .round, .card, .group, .inner, .pill, .bubble, .chip, .checkbox, .field => .{
            .top_left = '╭',
            .top_right = '╮',
            .bottom_left = '╰',
            .bottom_right = '╯',
        },
        .none => switch (border) {
            .focus => .{ .top_left = '┏', .top_right = '┓', .bottom_left = '┗', .bottom_right = '┛' },
            .none, .thin, .hairline => .{
                .top_left = '┌',
                .top_right = '┐',
                .bottom_left = '└',
                .bottom_right = '┘',
            },
        },
    };
}

const COLUMNS_MAX = 512;
const ROWS_MAX = 256;
const CLIP_DEPTH_MAX = 64;
const SHAPE_WORK_MAX = 8 * 1024 * 1024;
const DOT_BIT = [4][2]u3{ .{ 0, 3 }, .{ 1, 4 }, .{ 2, 5 }, .{ 6, 7 } };

const Edges = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,

    fn intersect(a: Edges, b: Edges) Edges {
        return .{
            .left = @max(a.left, b.left),
            .top = @max(a.top, b.top),
            .right = @min(a.right, b.right),
            .bottom = @min(a.bottom, b.bottom),
        };
    }

    fn occupied(box: Edges) bool {
        return box.left < box.right and box.top < box.bottom;
    }

    fn unite(a: Edges, b: Edges) Edges {
        if (!a.occupied()) return b;
        if (!b.occupied()) return a;
        return .{
            .left = @min(a.left, b.left),
            .top = @min(a.top, b.top),
            .right = @max(a.right, b.right),
            .bottom = @max(a.bottom, b.bottom),
        };
    }
};

pub const ShapeClips = struct {
    stack: [CLIP_DEPTH_MAX]Edges = undefined,
    depth: u32 = 0,
    work: u32 = 0,

    pub fn push(clips: *ShapeClips, box: metrics.Rect) void {
        if (clips.depth < CLIP_DEPTH_MAX) {
            const rect = round_edges(box);
            const edges: Edges = .{
                .left = rect.x,
                .top = rect.y,
                .right = rect.x + rect.width,
                .bottom = rect.y + rect.height,
            };
            clips.stack[clips.depth] = edges.intersect(clips.bounds());
        }
        clips.depth += 1;
    }

    pub fn pop(clips: *ShapeClips) void {
        clips.depth -|= 1;
    }

    fn bounds(clips: *const ShapeClips) Edges {
        if (clips.depth > CLIP_DEPTH_MAX) return .{};
        if (clips.depth > 0) return clips.stack[clips.depth - 1];
        return .{ .right = COLUMNS_MAX, .bottom = ROWS_MAX };
    }
};

const DotCell = [8]command.Rgba;

pub const Braille = struct {
    const Glyph = struct { point: metrics.Point, codepoint: u21, color: command.Rgba };

    dots: [COLUMNS_MAX]DotCell = undefined,
    scan: renderer.ShapeRow = .{},
    box: Edges,
    x: i32,
    y: i32,
    through: usize,

    /// Consecutive shapes share their dots. A non-shape command is a paint-order boundary.
    pub fn init(frame: *const command.Frame, first: usize, clips: *const ShapeClips) Braille {
        const size = frame.metrics.size;
        const viewport = clips.bounds().intersect(.{
            .right = @intFromFloat(@round(@min(size.width, COLUMNS_MAX))),
            .bottom = @intFromFloat(@round(@min(size.height, ROWS_MAX))),
        });
        var box: Edges = .{};
        var through = first;
        for (frame.commands[first..]) |item| {
            if (item.kind != .shape) break;
            box = box.unite(shape_edges(item.box).intersect(viewport));
            through += 1;
        }
        return .{ .box = box, .x = box.right, .y = box.top - 1, .through = through };
    }

    pub const GLYPHS_MAX = ROWS_MAX * COLUMNS_MAX;

    pub fn next(
        run: *Braille,
        frame: *const command.Frame,
        first: usize,
        clips: *ShapeClips,
    ) ?Glyph {
        if (!run.box.occupied()) return null;
        for (0..GLYPHS_MAX) |_| {
            if (run.x == run.box.right) {
                run.y += 1;
                if (run.y == run.box.bottom or clips.work == SHAPE_WORK_MAX) return null;
                run.x = run.box.left;
                run.fill_row(frame, first, clips);
            }
            const x = run.x;
            run.x += 1;
            const dots = run.dots[@intCast(x)];
            var bits: u8 = 0;
            for (dots, 0..) |ink, i| {
                if (ink.a > 0) bits |= @as(u8, 1) << @as(u3, @intCast(i));
            }
            if (bits != 0) return .{
                .point = .{ .x = @floatFromInt(x), .y = @floatFromInt(run.y) },
                .codepoint = 0x2800 + @as(u21, bits),
                .color = dominant(dots),
            };
        }
        return null;
    }

    fn fill_row(run: *Braille, frame: *const command.Frame, first: usize, clips: *ShapeClips) void {
        const left: usize = @intCast(run.box.left);
        const right: usize = @intCast(run.box.right);
        @memset(run.dots[left..right], @splat(.{}));
        for (frame.commands[first..run.through]) |item| {
            const bounds = shape_edges(item.box);
            if (run.y < bounds.top or run.y >= bounds.bottom) continue;
            const shape = frame.shape(item.kind.shape);
            const cost = 8 * shape.points.len + 1;
            if (cost > SHAPE_WORK_MAX - clips.work) {
                clips.work = SHAPE_WORK_MAX;
                return;
            }
            clips.work += cost;
            run.paint_row(frame.points(shape.points), item.box, bounds, shape);
        }
    }

    fn paint_row(
        run: *Braille,
        points: []const metrics.Point,
        box: metrics.Rect,
        bounds: Edges,
        shape: command.Shape,
    ) void {
        const origin = box.x;
        const clip: renderer.Interval = .{
            .left = @as(f32, @floatFromInt(@max(bounds.left, run.box.left))) - origin,
            .right = @as(f32, @floatFromInt(@min(bounds.right, run.box.right))) - origin,
        };
        for (DOT_BIT, 0..) |bits, dot_y| {
            const fraction = (@as(f32, @floatFromInt(dot_y)) + 0.5) / 4;
            const y = @as(f32, @floatFromInt(run.y)) + fraction - box.y;
            if (shape.fill.a > 0) {
                const spans = run.scan.fill(points, y, clip);
                paint_dots(&run.dots, spans, origin, bits, shape.fill);
            }
            if (shape.stroke.a > 0) {
                const spans = run.scan.stroke(points, shape.paint, y, clip, 0.5);
                paint_dots(&run.dots, spans, origin, bits, shape.stroke);
            }
        }
    }
};

fn shape_edges(box: metrics.Rect) Edges {
    return .{
        .left = @intFromFloat(@floor(box.x)),
        .top = @intFromFloat(@floor(box.y)),
        .right = @intFromFloat(@ceil(box.x + box.width)),
        .bottom = @intFromFloat(@ceil(box.y + box.height)),
    };
}

fn paint_dots(
    dots: *[COLUMNS_MAX]DotCell,
    spans: []const renderer.Interval,
    origin: f32,
    bits: [2]u3,
    ink: command.Rgba,
) void {
    for (spans) |span| {
        const start = dot_edge(span.left + origin);
        const end = dot_edge(span.right + origin);
        for (start..end) |x| dots[x / 2][bits[x % 2]] = ink;
    }
}

fn dot_edge(x: f32) usize {
    return @intFromFloat(std.math.clamp(@ceil(2 * x - 0.5), 0, 2 * COLUMNS_MAX));
}

fn dominant(dots: DotCell) command.Rgba {
    var best: command.Rgba = .{};
    var best_count: u4 = 0;
    for (dots) |ink| {
        if (ink.a == 0) continue;
        var count: u4 = 0;
        for (dots) |other| {
            if (std.meta.eql(ink, other)) count += 1;
        }
        if (count > best_count) {
            best = ink;
            best_count = count;
        }
    }
    return best;
}

test "ymui cells: edges round, widths follow" {
    const third: f32 = 10.0 / 3.0;
    const boxes = [_]metrics.Rect{
        .{ .x = 0, .width = third, .height = 1 },
        .{ .x = third, .width = third, .height = 1 },
        .{ .x = 2 * third, .width = third, .height = 1 },
    };
    var next_x: i32 = 0;
    var total: i32 = 0;
    for (boxes) |box| {
        const cell = round_edges(box);
        try std.testing.expectEqual(next_x, cell.x);
        next_x = cell.x + cell.width;
        total += cell.width;
    }
    try std.testing.expectEqual(10, total);
    try std.testing.expectEqual(4, round_edges(boxes[1]).width);
}

test "ymui cells: corners follow the radius and the focus" {
    try std.testing.expectEqual('╭', corners(.round, .thin).top_left);
    try std.testing.expectEqual('╯', corners(.round, .focus).bottom_right);
    try std.testing.expectEqual('┌', corners(.none, .thin).top_left);
    try std.testing.expectEqual('┛', corners(.none, .focus).bottom_right);
}
