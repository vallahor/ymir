//! Compare resolved paint in complete cells. Submit every layer in paint order; invalidate
//! when the source frame is unavailable, a frame is skipped, or atlas pixels change in place.
const std = @import("std");
const Rect = @import("paint.zig").PixelRect;
const Area = @import("font.zig").Area;
const Rgba = @import("ymui").command.Rgba;

pub const CELL = 64;
const SIDE_MAX = 8192;
const CELLS_MAX = (SIDE_MAX / CELL) * (SIDE_MAX / CELL);
const COORDINATE_MAX = 1 << 24;

// Half-open bounds in cell indices: x in screen space, y in content space.
const Grid = struct {
    left: i32 = 0,
    top: i32 = 0,
    right: i32 = 0,
    bottom: i32 = 0,
    offset: i32 = 0,

    fn index(g: Grid, x: i32, y: i32) ?usize {
        if (x < g.left or x >= g.right or y < g.top or y >= g.bottom) return null;
        return @intCast((y - g.top) * (g.right - g.left) + (x - g.left));
    }
};

pub const Cache = struct {
    hashes: []u64,
    slot: u1 = 0,
    current: Grid = .{},
    previous: Grid = .{},
    phase: enum { empty, recording, ready } = .empty,
    /// Previous screen y minus current screen y for the same content pixel.
    dy: i32 = 0,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Cache {
        return .{ .hashes = try gpa.alloc(u64, 2 * CELLS_MAX) };
    }

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        gpa.free(c.hashes);
        c.* = undefined;
    }

    pub fn invalidate(c: *Cache) void {
        c.current = .{};
        c.previous = .{};
        c.phase = .empty;
        c.dy = 0;
    }

    fn bank(c: *const Cache, slot: u1) []u64 {
        return c.hashes[@as(usize, slot) * CELLS_MAX ..][0..CELLS_MAX];
    }

    /// False discards history. Bounds match the painter's coordinate range and keep all
    /// intermediate viewport and content edges representable in signed pixel coordinates.
    pub fn begin(c: *Cache, viewport: Rect, offset_y: i32, background: Rgba) bool {
        if (viewport.is_empty() or viewport.width > SIDE_MAX or viewport.height > SIDE_MAX or
            @abs(viewport.x) > COORDINATE_MAX or @abs(viewport.y) > COORDINATE_MAX or
            @abs(offset_y) > COORDINATE_MAX)
        {
            c.invalidate();
            return false;
        }
        const top = viewport.y + offset_y;
        const g: Grid = .{
            .left = @divCeil(viewport.x, CELL),
            .right = @divFloor(viewport.x + viewport.width, CELL),
            .top = @divCeil(top, CELL),
            .bottom = @divFloor(top + viewport.height, CELL),
            .offset = offset_y,
        };
        if (g.right <= g.left or g.bottom <= g.top) {
            c.invalidate();
            return false;
        }
        c.previous = if (c.phase == .ready) c.current else .{};
        c.current = g;
        c.slot ^= 1;
        c.dy = g.offset - c.previous.offset;
        c.phase = .recording;
        const count: usize = @intCast((g.right - g.left) * (g.bottom - g.top));
        @memset(c.bank(c.slot)[0..count], std.hash.Wyhash.hash(0, &.{ background.r, background.g, background.b, background.a }));
        return true;
    }

    pub fn add_fill(c: *Cache, ink: Rect, rgba: Rgba) void {
        c.add(ink, null, rgba);
    }

    /// Source starts at the atlas pixel for the top-left pixel of the already clipped ink.
    pub fn add_image(c: *Cache, ink: Rect, source: Area, rgba: Rgba) void {
        if (ink.width != source.width or ink.height != source.height) {
            c.invalidate();
            return;
        }
        c.add(ink, source, rgba);
    }

    fn add(c: *Cache, ink: Rect, source: ?Area, rgba: Rgba) void {
        if (c.phase != .recording or ink.is_empty()) return;
        const g = c.current;
        const left = @max(ink.x, g.left * CELL);
        const right = @min(ink.x +| ink.width, g.right * CELL);
        const top = @max(ink.y, g.top * CELL - g.offset);
        const bottom = @min(ink.y +| ink.height, g.bottom * CELL - g.offset);
        if (left >= right or top >= bottom) return;

        const hashes = c.bank(c.slot);
        var row = @divFloor(top + g.offset, CELL);
        while (row * CELL - g.offset < bottom) : (row += 1) {
            const y = row * CELL - g.offset;
            const y0 = @max(y, top);
            var col = @divFloor(left, CELL);
            while (col * CELL < right) : (col += 1) {
                const x = col * CELL;
                const x0 = @max(x, left);
                // An integer array has no padding. At 1:1, the intersection width and
                // height are also the cropped atlas width and height.
                const record = [_]i32{
                    x0 - x,                       y0 - y,                                    @min(x + CELL, right) - x0,                @min(y + CELL, bottom) - y0,
                    rgba.r,                       rgba.g,                                    rgba.b,                                    rgba.a,
                    @intFromBool(source != null), if (source) |s| (x0 - ink.x) + s.x else 0, if (source) |s| (y0 - ink.y) + s.y else 0,
                };
                const h = &hashes[g.index(col, row).?];
                h.* = std.hash.Wyhash.hash(h.*, std.mem.asBytes(&record));
            }
        }
    }

    pub fn finish(c: *Cache) bool {
        if (c.phase != .recording) return false;
        c.phase = .ready;
        if (c.dy == 0) return false;
        const left = @max(c.current.left, c.previous.left);
        const right = @min(c.current.right, c.previous.right);
        var row = @max(c.current.top, c.previous.top);
        while (row < @min(c.current.bottom, c.previous.bottom)) : (row += 1) {
            var col = left;
            while (col < right) : (col += 1) {
                if (c.source_at(col * CELL, row * CELL - c.current.offset) != null) return true;
            }
        }
        return false;
    }

    /// A hit covers the entire returned cell. Its destination origin is (source.x, source.y - dy).
    pub fn source_at(c: *const Cache, x: i32, y: i32) ?Rect {
        if (c.phase != .ready) return null;
        const col = @divFloor(x, CELL);
        const row = @divFloor(y +| c.current.offset, CELL);
        const dst = c.current.index(col, row) orelse return null;
        const src = c.previous.index(col, row) orelse return null;
        if (c.bank(c.slot)[dst] != c.bank(c.slot ^ 1)[src]) return null;
        return .{ .x = col * CELL, .y = row * CELL - c.previous.offset, .width = CELL, .height = CELL };
    }
};

const VIEW: Rect = .{ .x = 1, .y = 0, .width = 191, .height = 256 };
const WHITE: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

test "scroll maps interior pixels both ways and excludes partial or nonoverlapping cells" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    for ([_]i32{ -9, 17, -9, 512 }, 0..) |offset, frame| {
        try std.testing.expect(c.begin(VIEW, offset, .{}));
        // The first frame's wider image has the same atlas crop within column 1.
        const x: i32 = if (frame == 0) 44 else 64;
        const ink: Rect = .{ .x = x, .y = 64 - offset, .width = 152 - x, .height = 128 };
        c.add_image(ink, .{ .x = @intCast(x), .width = @intCast(ink.width), .height = 128 }, WHITE);
        try std.testing.expectEqual(frame == 1 or frame == 2, c.finish());
        const hit = c.source_at(127, 127 - offset);
        switch (frame) {
            0, 3 => try std.testing.expect(hit == null),
            1, 2 => {
                const src_y: i32 = if (frame == 1) 73 else 47;
                try std.testing.expectEqual(Rect{ .x = 64, .y = src_y, .width = CELL, .height = CELL }, hit.?);
                try std.testing.expectEqual(src_y - (64 - offset), c.dy);
                try std.testing.expect(c.source_at(63, 127 - offset) == null);
                try std.testing.expect(c.source_at(192, 127 - offset) == null);
                try std.testing.expect(c.source_at(127, 255 - offset) == null);
            },
            else => unreachable,
        }
    }
}

test "scroll compares stationary overlays, atlas pixels, underlay and paint order" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    for ([_]i32{ 0, 16 }) |offset| {
        try std.testing.expect(c.begin(VIEW, offset, .{}));
        c.add_fill(.{ .x = 64, .y = 72, .width = 8, .height = 4 }, WHITE);
        const image: Rect = .{ .x = 128, .y = 64 - offset, .width = 32, .height = 32 };
        c.add_image(image, .{ .x = @intCast(offset), .width = 32, .height = 32 }, WHITE);
        const box: Rect = .{ .x = 64, .y = 128 - offset, .width = 64, .height = 64 };
        c.add_fill(box, .{ .r = @intCast(offset), .a = 255 });
        c.add_fill(box, WHITE);
        const stack: Rect = .{ .x = 128, .y = box.y, .width = 64, .height = 64 };
        if (offset == 0) c.add_fill(stack, WHITE);
        c.add_fill(stack, .{ .a = 128 });
        if (offset != 0) c.add_fill(stack, WHITE);
        try std.testing.expectEqual(offset != 0, c.finish());
    }
    try std.testing.expect(c.source_at(66, 60) == null);
    try std.testing.expect(c.source_at(130, 60) == null);
    try std.testing.expect(c.source_at(66, 115) == null);
    try std.testing.expect(c.source_at(130, 115) == null);
    try std.testing.expect(c.source_at(66, 180) != null);
}

test "scroll rejects invalid frames and does not compare across a history gap" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    try std.testing.expect(c.begin(VIEW, 0, WHITE));
    try std.testing.expect(!c.finish());
    try std.testing.expect(c.begin(VIEW, 0, .{}));
    try std.testing.expect(!c.finish());
    try std.testing.expect(c.source_at(70, 70) == null);
    try std.testing.expect(!c.begin(VIEW, std.math.minInt(i32), .{}));
    var huge = VIEW;
    huge.width = std.math.maxInt(i32);
    try std.testing.expect(!c.begin(huge, 0, .{}));
    try std.testing.expect(c.begin(VIEW, 0, .{}));
    try std.testing.expect(!c.finish());
    try std.testing.expect(c.source_at(70, 70) == null);
}
