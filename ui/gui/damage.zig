//! Damage in physical pixels. Compare the ordered paint stream on each tile, not command IDs.
//! The caller supplies clipped visible bounds and fingerprints all inputs that affect the pixels,
//! including geometry, clip, color and image content. Hash collisions can conceal a change.
const std = @import("std");
const paint = @import("paint.zig");
const Rgba = @import("ymui").command.Rgba;
const assert = std.debug.assert;

pub const tile_size: u32 = 64;
// 256 KiB for both frames. This includes an 8K display in either orientation.
const TILE_COUNT_MAX: u32 = 16 * 1024;

pub const Result = struct { dirty_count: u32, total_count: u32 };

pub const Grid = struct {
    hashes: []u64,
    current: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    phase: enum { invalid, recording, finished } = .invalid,
    all_dirty: bool = true,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Grid {
        return .{ .hashes = try gpa.alloc(u64, 2 * TILE_COUNT_MAX) };
    }

    pub fn deinit(self: *Grid, gpa: std.mem.Allocator) void {
        gpa.free(self.hashes);
        self.* = undefined;
    }

    /// Discard the comparison base, for example after the render target is lost.
    pub fn invalidate(self: *Grid) void {
        self.phase = .invalid;
    }

    /// False requests a full-render fallback. No add or finish is valid for that frame.
    pub fn begin(self: *Grid, width: u32, height: u32, background: Rgba, force: bool) bool {
        const columns = @divCeil(width, tile_size);
        const rows = @divCeil(height, tile_size);
        if (@as(u64, columns) * rows > TILE_COUNT_MAX or
            columns > TILE_COUNT_MAX or rows > TILE_COUNT_MAX)
        {
            self.invalidate();
            return false;
        }
        self.all_dirty = force or self.phase != .finished or self.width != width or self.height != height;
        self.phase = .recording;
        self.current = TILE_COUNT_MAX - self.current;
        self.width = width;
        self.height = height;
        self.columns = columns;
        self.rows = rows;
        const seed = std.hash.Wyhash.hash(0, &.{ background.r, background.g, background.b, background.a });
        @memset(self.hashes[self.current..][0 .. columns * rows], seed);
        return true;
    }

    pub fn add(self: *Grid, bounds: paint.PixelRect, fingerprint: u64) void {
        assert(self.phase == .recording);
        const x0 = @max(0, bounds.x);
        const y0 = @max(0, bounds.y);
        // Saturate before clamping: external coordinates can reach the signed integer limit.
        const x1 = @min(@as(i32, @intCast(self.width)), bounds.x +| bounds.width);
        const y1 = @min(@as(i32, @intCast(self.height)), bounds.y +| bounds.height);
        if (x1 <= x0 or y1 <= y0) return;
        const first = @as(u32, @intCast(x0)) / tile_size;
        const last = @divCeil(@as(u32, @intCast(x1)), tile_size);
        for (@as(u32, @intCast(y0)) / tile_size..@divCeil(@as(u32, @intCast(y1)), tile_size)) |y| {
            const row = self.current + y * self.columns;
            for (self.hashes[row + first .. row + last]) |*hash| {
                hash.* = std.hash.Wyhash.hash(hash.*, std.mem.asBytes(&fingerprint));
            }
        }
    }

    pub fn finish(self: *Grid) Result {
        assert(self.phase == .recording);
        self.phase = .finished;
        const count = self.columns * self.rows;
        if (self.all_dirty) return .{ .dirty_count = count, .total_count = count };
        const previous = TILE_COUNT_MAX - self.current;
        var dirty: u32 = 0;
        for (self.hashes[self.current..][0..count], self.hashes[previous..][0..count]) |a, b| {
            dirty += @intFromBool(a != b);
        }
        return .{ .dirty_count = dirty, .total_count = count };
    }

    pub fn is_dirty(self: *const Grid, tile_x: u32, tile_y: u32) bool {
        assert(self.phase == .finished);
        assert(tile_x < self.columns and tile_y < self.rows);
        const i = tile_y * self.columns + tile_x;
        return self.all_dirty or self.hashes[self.current + i] != self.hashes[TILE_COUNT_MAX - self.current + i];
    }

    pub fn tile_rect(self: *const Grid, x: u32, y: u32) paint.PixelRect {
        assert(x < self.columns and y < self.rows);
        const left = x * tile_size;
        const top = y * tile_size;
        return .{
            .x = @intCast(left),
            .y = @intCast(top),
            .width = @intCast(@min(tile_size, self.width - left)),
            .height = @intCast(@min(tile_size, self.height - top)),
        };
    }
};

test "damage follows old and new bounds on move and removal" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const left: paint.PixelRect = .{ .x = -3, .y = 0, .width = 67, .height = 1 };
    const right: paint.PixelRect = .{ .x = 128, .y = 0, .width = 1, .height = 1 };
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    grid.add(left, 1);
    try std.testing.expectEqual(Result{ .dirty_count = 6, .total_count = 6 }, grid.finish());
    try std.testing.expectEqual(paint.PixelRect{ .x = 128, .y = 64, .width = 1, .height = 1 }, grid.tile_rect(2, 1));
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    grid.add(right, 2);
    try std.testing.expectEqual(2, grid.finish().dirty_count);
    try std.testing.expect(grid.is_dirty(0, 0));
    try std.testing.expect(grid.is_dirty(2, 0));
    try std.testing.expect(!grid.is_dirty(1, 0));
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    try std.testing.expectEqual(1, grid.finish().dirty_count);
    try std.testing.expect(grid.is_dirty(2, 0));
}

test "damage preserves order on overlapping tiles" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const across: paint.PixelRect = .{ .x = 63, .y = 1, .width = 10, .height = 1 };
    const patch: paint.PixelRect = .{ .x = 64, .y = 0, .width = 5, .height = 5 };
    for (0..3) |frame| {
        try std.testing.expect(grid.begin(128, 64, .{}, false));
        if (frame == 2) grid.add(patch, 11);
        grid.add(across, 9);
        if (frame != 2) grid.add(patch, 11);
        const result = grid.finish();
        try std.testing.expectEqual(([_]u32{ 2, 0, 1 })[frame], result.dirty_count);
    }
    try std.testing.expect(!grid.is_dirty(0, 0));
    try std.testing.expect(grid.is_dirty(1, 0));
}

test "damage handles resize, background, force and explicit invalidation" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    for (0..7) |frame| {
        if (frame == 5) grid.invalidate();
        try std.testing.expect(grid.begin(if (frame == 0) 65 else 66, 64, .{
            .a = if (frame < 2) 0 else 1,
        }, frame == 3));
        const expected = [_]u32{ 2, 2, 2, 2, 0, 2, 0 };
        try std.testing.expectEqual(expected[frame], grid.finish().dirty_count);
        try std.testing.expectEqual(expected[frame] != 0, grid.is_dirty(0, 0));
    }
}

test "damage bounds capacity and invalidates after fallback" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const width = TILE_COUNT_MAX * tile_size;
    try std.testing.expect(grid.begin(width, 1, .{}, false));
    try std.testing.expectEqual(TILE_COUNT_MAX, grid.finish().dirty_count);
    try std.testing.expect(!grid.begin(width + 1, 1, .{}, false));
    try std.testing.expect(!grid.begin(std.math.maxInt(u32), std.math.maxInt(u32), .{}, false));
    try std.testing.expect(grid.begin(width, 1, .{}, false));
    try std.testing.expectEqual(TILE_COUNT_MAX, grid.finish().dirty_count);
    try std.testing.expect(grid.begin(0, 1, .{}, false));
    try std.testing.expectEqual(Result{ .dirty_count = 0, .total_count = 0 }, grid.finish());
}
