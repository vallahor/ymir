//! Compare resolved paint within visible cells. Submit every layer in paint order; invalidate
//! when the source frame is unavailable, a frame is skipped, or atlas pixels change in place.
const std = @import("std");
const Rect = @import("paint.zig").PixelRect;
const Area = @import("font.zig").Area;
const Rgba = @import("ymui").command.Rgba;

pub const CELL = 64;
const SIDE_MAX = 8192;
const CELLS_MAX = (SIDE_MAX / CELL) * (SIDE_MAX / CELL + 1);
const COORDINATE_MAX = 1 << 24;

// Half-open bounds in cell indices: x relative to the viewport, y in content space.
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

// Each frame shares a pool across all cells. A head points to its last paint operation;
// comparing both lists backwards preserves paint order without a tail pointer per cell.
const RECORDS_MAX = 32 * 1024;
const END: u16 = RECORDS_MAX;
const OVERFLOW: u16 = END + 1;
const Crop = bitpack struct(u64) {
    x: u6,
    y: u6,
    width_minus_one: u6,
    height_minus_one: u6,
    // Adding a crop displacement to a u16 atlas origin can require a 17th bit.
    source_x: u17,
    source_y: u17,
    image: bool,
    color: bool = false,
    command: bool = false,
    page: u3 = 0,
};

const Bank = struct {
    blocked: [CELLS_MAX]bool,
    underlay: [CELLS_MAX]u32,
    heads: [CELLS_MAX]u16,
    links: [RECORDS_MAX]u16,
    crops: [RECORDS_MAX]u64,
    hashes: [RECORDS_MAX]u64,
    count: u16,
    // Consume the next operation that paints [lo, hi) within this column. A prior
    // operation entirely outside the retained rows has no effect there. OVERFLOW is
    // never an empty stream, even when every available record projects to nothing.
    fn next(b: *const Bank, cursor: *u16, lo: i32, hi: i32) ?Crop {
        while (cursor.* < END) {
            const i = cursor.*;
            var crop: Crop = @bitCast(b.crops[i]);
            const top = @max(lo, crop.y);
            const bottom = @min(hi, @as(i32, crop.y) + crop.height_minus_one + 1);
            if (top < bottom) {
                if (crop.image) crop.source_y += @intCast(top - crop.y);
                crop.y = @intCast(top);
                crop.height_minus_one = @intCast(bottom - top - 1);
                return crop;
            }
            cursor.* = b.links[i];
        }
        return null;
    }

    fn equal(a: *const Bank, dst: usize, b: *const Bank, src: usize, lo: i32, hi: i32) bool {
        if (a.blocked[dst] or b.blocked[src] or a.underlay[dst] != b.underlay[src]) return false;
        var i = a.heads[dst];
        var j = b.heads[src];
        while (true) {
            const x = a.next(&i, lo, hi);
            const y = b.next(&j, lo, hi);
            if (x == null or y == null) return i == END and j == END;
            if (a.hashes[i] != b.hashes[j]) return false;
            if (@as(u64, @bitCast(x.?)) != @as(u64, @bitCast(y.?))) return false;
            i = a.links[i];
            j = b.links[j];
        }
    }
};

const Storage = struct { banks: [2]Bank, reusable: [CELLS_MAX]bool };

pub const Cache = struct {
    storage: *Storage,
    viewport: Rect = undefined,
    background: Rgba = undefined,
    visits: usize = 0,
    slot: u1 = 0,
    current: Grid = .{},
    previous: Grid = .{},
    phase: enum { empty, recording, ready } = .empty,
    /// Previous screen y minus current screen y for the same content pixel.
    dy: i32 = 0,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Cache {
        return .{ .storage = try gpa.create(Storage) };
    }

    pub fn deinit(c: *Cache, gpa: std.mem.Allocator) void {
        gpa.destroy(c.storage);
        c.* = undefined;
    }

    pub fn invalidate(c: *Cache) void {
        c.current = .{};
        c.previous = .{};
        c.phase = .empty;
        c.dy = 0;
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
            .left = 0,
            .right = @divCeil(viewport.width, CELL),
            .top = @divFloor(top, CELL),
            .bottom = @divCeil(top + viewport.height, CELL),
            .offset = offset_y,
        };
        if (g.right <= g.left or g.bottom <= g.top) {
            c.invalidate();
            return false;
        }
        const comparable = c.phase == .ready and std.meta.eql(c.viewport, viewport) and
            std.meta.eql(c.background, background);
        c.previous = if (comparable) c.current else .{};
        c.viewport = viewport;
        c.background = background;
        c.current = g;
        c.slot ^= 1;
        c.dy = g.offset - c.previous.offset;
        c.phase = .recording;
        const count: usize = @intCast((g.right - g.left) * (g.bottom - g.top));
        const bank = &c.storage.banks[c.slot];
        c.visits = 0;
        bank.count = 0;
        @memset(bank.blocked[0..count], false);
        const rgba = [4]u8{ background.r, background.g, background.b, background.a };
        @memset(bank.underlay[0..count], @bitCast(rgba));
        @memset(bank.heads[0..count], END);
        @memset(c.storage.reusable[0..count], false);
        return true;
    }

    fn pack_rgba(rgba: Rgba) u32 {
        return @bitCast([4]u8{ rgba.r, rgba.g, rgba.b, rgba.a });
    }

    pub fn add_fill(c: *Cache, ink: Rect, rgba: Rgba) void {
        c.add(ink, null, rgba, pack_rgba(rgba), false, .content);
    }

    /// Source starts at the atlas pixel for the top-left pixel of the already clipped ink.
    pub fn add_image(c: *Cache, ink: Rect, source: Area, rgba: Rgba) void {
        if (ink.width != source.width or ink.height != source.height) {
            c.invalidate();
            return;
        }
        c.add(ink, source, rgba, pack_rgba(rgba), false, .content);
    }

    /// Record a high-level command's content-space hash in the cells its clipped `ink` covers.
    pub fn add_command(c: *Cache, ink: Rect, content_hash: u64) void {
        c.add(ink, null, .{}, content_hash, true, .content);
    }

    pub fn add_static(c: *Cache, ink: Rect, rgba: Rgba, opaque_underlay: bool) void {
        c.add(ink, null, rgba, pack_rgba(rgba), false, if (opaque_underlay) .underlay else .mask);
    }

    fn add(
        c: *Cache,
        ink: Rect,
        source: ?Area,
        rgba: Rgba,
        content_hash: u64,
        is_command: bool,
        layer: enum { content, underlay, mask },
    ) void {
        if (c.phase != .recording or ink.is_empty()) return;
        const g = c.current;
        const left = @max(ink.x, c.viewport.x);
        const right = @min(ink.x +| ink.width, c.viewport.x + c.viewport.width);
        const top = @max(ink.y, c.viewport.y);
        const bottom = @min(ink.y +| ink.height, c.viewport.y + c.viewport.height);
        if (left >= right or top >= bottom) return;
        const bank = &c.storage.banks[c.slot];
        const color: u32 = @bitCast([4]u8{ rgba.r, rgba.g, rgba.b, rgba.a });
        var row = @divFloor(top + g.offset, CELL);
        while (row * CELL - g.offset < bottom) : (row += 1) {
            const y = row * CELL - g.offset;
            const y0 = @max(y, top);
            var col = @divFloor(left - c.viewport.x, CELL);
            while (c.viewport.x + col * CELL < right) : (col += 1) {
                const x = c.viewport.x + col * CELL;
                const x0 = @max(x, left);
                // Bound repeated full-viewport ink even after the record pool fills.
                if (c.visits == 4 * RECORDS_MAX) return c.invalidate();
                c.visits += 1;
                const cell = g.index(col, row).?;
                if (layer != .content) {
                    const visible = c.visible_cell(col, row);
                    if (layer == .underlay and rgba.a == 255 and
                        std.meta.eql(visible, visible.intersect(ink)))
                    {
                        bank.underlay[cell] = color;
                        bank.blocked[cell] = false;
                    } else bank.blocked[cell] = true;
                    continue;
                }
                const head = &bank.heads[cell];
                if (bank.count == RECORDS_MAX) {
                    head.* = OVERFLOW;
                    continue;
                }
                const crop: Crop = .{
                    .x = @intCast(x0 - x),
                    .y = @intCast(y0 - y),
                    .width_minus_one = @intCast(@min(x + CELL, right) - x0 - 1),
                    .height_minus_one = @intCast(@min(y + CELL, bottom) - y0 - 1),
                    .source_x = if (source) |s| @intCast((x0 - ink.x) + s.x) else 0,
                    .source_y = if (source) |s| @intCast((y0 - ink.y) + s.y) else 0,
                    .image = source != null,
                    .color = if (source) |s| s.kind == .color else false,
                    .command = is_command,
                    .page = if (source) |s| @intCast(s.page) else 0,
                };
                const i = bank.count;
                bank.crops[i] = @bitCast(crop);
                bank.hashes[i] = content_hash;
                bank.links[i] = head.*;
                head.* = i;
                bank.count += 1;
            }
        }
    }
    pub fn finish(c: *Cache) bool {
        if (c.phase != .recording) return false;
        c.phase = .ready;
        var any = false;
        const left = @max(c.current.left, c.previous.left);
        const right = @min(c.current.right, c.previous.right);
        var row = @max(c.current.top, c.previous.top);
        while (row < @min(c.current.bottom, c.previous.bottom)) : (row += 1) {
            const base = row * CELL;
            const top = c.viewport.y + c.current.offset;
            const lo = @max(0, top - base);
            const hi = @min(CELL, top + c.viewport.height - base);
            const prior_top = c.viewport.y + c.previous.offset;
            if (base + lo < prior_top or base + hi > prior_top + c.viewport.height) continue;
            var col = left;
            while (col < right) : (col += 1) {
                const dst = c.current.index(col, row).?;
                const src = c.previous.index(col, row).?;
                if (c.storage.banks[c.slot].equal(dst, &c.storage.banks[c.slot ^ 1], src, lo, hi)) {
                    c.storage.reusable[dst] = true;
                    any = true;
                }
            }
        }
        return any and c.dy != 0;
    }

    fn visible_cell(c: *const Cache, col: i32, row: i32) Rect {
        const full: Rect = .{
            .x = c.viewport.x + col * CELL,
            .y = row * CELL - c.current.offset,
            .width = CELL,
            .height = CELL,
        };
        return full.intersect(c.viewport);
    }

    // End the span at a viewport edge or the next cell boundary, never past limit.
    pub fn row_end(c: *const Cache, y: i32, limit: i32) i32 {
        const v = c.viewport;
        if (y < v.y) return @min(limit, v.y);
        if (y >= v.y + v.height) return limit;
        return @min(limit, v.y + v.height, y + CELL - @mod(y + c.current.offset, CELL));
    }

    pub fn column_end(c: *const Cache, x: i32, limit: i32) i32 {
        const v = c.viewport;
        if (x < v.x) return @min(limit, v.x);
        if (x >= v.x + v.width) return limit;
        return @min(limit, v.x + v.width, x + CELL - @mod(x - v.x, CELL));
    }

    /// A hit covers the entire returned cell. Its destination origin is (source.x, source.y - dy).
    pub fn source_at(c: *const Cache, x: i32, y: i32) ?Rect {
        if (c.phase != .ready) return null;
        const v = c.viewport;
        if (x < v.x or x >= v.x + v.width or y < v.y or y >= v.y + v.height) return null;
        const col = @divFloor(x - v.x, CELL);
        const row = @divFloor(y +| c.current.offset, CELL);
        const dst = c.current.index(col, row) orelse return null;
        if (!c.storage.reusable[dst]) return null;
        var source = c.visible_cell(col, row);
        source.y += c.dy;
        return source;
    }
};

const VIEW: Rect = .{ .x = 1, .y = 0, .width = 191, .height = 256 };
const WHITE: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

test "scroll maps interior pixels both ways and excludes changed or unavailable cells" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    for ([_]i32{ -9, 17, -9, 512, -512 }, 0..) |offset, frame| {
        try std.testing.expect(c.begin(VIEW, offset, .{}));
        // The first frame's wider image has the same atlas crop within column 1.
        const x: i32 = if (frame == 0) 44 else 64;
        const ink: Rect = .{ .x = x, .y = 64 - offset, .width = 152 - x, .height = 128 };
        c.add_image(ink, .{ .x = @intCast(x), .width = @intCast(ink.width), .height = 128 }, WHITE);
        try std.testing.expectEqual(frame == 1 or frame == 2, c.finish());
        const hit = c.source_at(127, 127 - offset);
        switch (frame) {
            0, 3, 4 => try std.testing.expect(c.source_at(127, 127) == null),
            1, 2 => {
                const src_y: i32 = if (frame == 1) 73 else 47;
                try std.testing.expectEqual(
                    Rect{
                        .x = 65,
                        .y = src_y,
                        .width = CELL,
                        .height = CELL,
                    },
                    hit.?,
                );
                try std.testing.expectEqual(src_y - (64 - offset), c.dy);
                try std.testing.expectEqual(frame == 2, c.source_at(63, 127 - offset) != null);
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

test "retained interval projects atlas crops and rejects missing ink on either side" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    for ([_]i32{ 0, 12 }) |off| {
        try std.testing.expect(c.begin(VIEW, off, .{}));
        const image: Rect = .{ .x = VIEW.x, .y = 0, .width = VIEW.width, .height = 64 - off };
        c.add_image(image, .{
            .y = @intCast(20 + off),
            .width = 191,
            .height = @intCast(image.height),
        }, WHITE);
        // Above the new visible interval, the old frame had one more operation.
        if (off == 0) c.add_fill(.{ .x = 1, .y = 2, .width = 191, .height = 1 }, WHITE);
        // Inside the retained interval, a missing operation is not a match.
        const x: i32 = if (off == 0) 65 else 129;
        c.add_fill(.{ .x = x, .y = 20 - off, .width = 1, .height = 1 }, WHITE);
        try std.testing.expectEqual(off != 0, c.finish());
    }
    const retained: Rect = .{ .x = 1, .y = 12, .width = 64, .height = 52 };
    try std.testing.expectEqual(retained, c.source_at(1, 0).?);
    try std.testing.expect(c.source_at(65, 0) == null);
    try std.testing.expect(c.source_at(129, 0) == null);
}

test "static ink blocks either endpoint and uniform underlays must match" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    for ([_]i32{ 0, 12 }) |off| {
        try std.testing.expect(c.begin(VIEW, off, .{}));
        c.add_static(VIEW, WHITE, true);
        const x: i32 = if (off == 0) 1 else 65;
        c.add_static(.{ .x = x, .y = 80, .width = 1, .height = 1 }, WHITE, false);
        const fill: Rect = .{ .x = 129, .y = 64 - off, .width = 63, .height = 64 };
        c.add_static(fill, .{ .r = @intCast(off), .a = 255 }, true);
        try std.testing.expectEqual(off != 0, c.finish());
    }
    try std.testing.expect(c.source_at(1, 80) == null);
    try std.testing.expect(c.source_at(65, 80) == null);
    try std.testing.expect(c.source_at(129, 80) == null);
    try std.testing.expect(c.source_at(129, 130) != null);
}

test "changed viewport rejects translation even with the same complete columns" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    try std.testing.expect(c.begin(VIEW, 0, .{}));
    try std.testing.expect(!c.finish());
    var shifted = VIEW;
    shifted.x += 1;
    try std.testing.expect(c.begin(shifted, 1, .{}));
    try std.testing.expect(!c.finish());
    try std.testing.expect(c.source_at(65, 65) == null);
    try std.testing.expect(c.begin(shifted, -1, .{}));
    try std.testing.expect(c.finish());
}

test "pool overflow rejects the affected cell in either frame but not its neighbor" {
    var c = try Cache.init(std.testing.allocator);
    defer c.deinit(std.testing.allocator);
    for ([_]i32{ 0, 5, -5, 5, 0 }, 0..) |offset, frame| {
        try std.testing.expect(c.begin(VIEW, offset, .{}));
        const ink: Rect = .{ .x = 65, .y = 65 - offset, .width = 1, .height = 1 };
        for (0..RECORDS_MAX) |_| c.add_fill(ink, WHITE);
        if (frame == 1 or frame == 2) c.add_fill(ink, WHITE);
        try std.testing.expectEqual(frame != 0, c.finish());
        try std.testing.expectEqual(frame == 4, c.source_at(66, 66 - offset) != null);
        try std.testing.expectEqual(frame != 0, c.source_at(130, 66 - offset) != null);
    }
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
