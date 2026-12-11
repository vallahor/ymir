//! Damage in physical pixels. Compare the ordered paint stream on each tile, not command IDs.
//! Fingerprints can reject a tile, but equality also requires an exact ordered stream match.
const std = @import("std");
const paint = @import("paint.zig");
const Rgba = @import("ymui").command.Rgba;
const assert = std.debug.assert;

pub const TILE_SIZE: u32 = 64;
// 256 KiB for both frames. This includes an 8K display in either orientation.
const TILE_COUNT_MAX: u32 = 16 * 1024;

// One scratch pool for candidate clean tiles, shared across all unmatched operations.
// A tile that exhausts the pool repaints; other tiles can still prove an exact match.
const MEMBER_COUNT_MAX = 64 * 1024;
const DIRTY = std.math.maxInt(u32);
const Member = struct { op: u32, next: u32 };

pub const Result = struct { dirty_count: u32, total_count: u32 };

pub const Grid = struct {
    hashes: []u64,
    heads: []u32,
    members: []Member,
    member_count: u32 = 0,
    background: Rgba = .{},
    current: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    columns: u32 = 0,
    rows: u32 = 0,
    phase: enum { invalid, recording, pending, finished } = .invalid,
    all_dirty: bool = true,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Grid {
        const hashes = try gpa.alloc(u64, 2 * TILE_COUNT_MAX);
        errdefer gpa.free(hashes);
        const heads = try gpa.alloc(u32, TILE_COUNT_MAX);
        errdefer gpa.free(heads);
        return .{
            .hashes = hashes,
            .heads = heads,
            .members = try gpa.alloc(Member, MEMBER_COUNT_MAX),
        };
    }

    pub fn deinit(self: *Grid, gpa: std.mem.Allocator) void {
        gpa.free(self.members);
        gpa.free(self.heads);
        gpa.free(self.hashes);
        self.* = undefined;
    }

    /// Discard the comparison base, for example after the render target is lost.
    pub fn invalidate(self: *Grid) void {
        self.phase = .invalid;
    }

    /// False requests a full-render fallback. No add or finish is valid for that frame.
    pub fn begin(self: *Grid, width: u32, height: u32, background: Rgba, force: bool) bool {
        const columns = @divCeil(width, TILE_SIZE);
        const rows = @divCeil(height, TILE_SIZE);
        if (@as(u64, columns) * rows > TILE_COUNT_MAX or
            columns > TILE_COUNT_MAX or rows > TILE_COUNT_MAX)
        {
            self.invalidate();
            return false;
        }
        self.all_dirty = force or self.phase != .finished or self.width != width or
            self.height != height or !std.meta.eql(self.background, background);
        self.member_count = 0;
        @memset(self.heads[0 .. columns * rows], 0);
        self.background = background;
        self.phase = .recording;
        self.current = TILE_COUNT_MAX - self.current;
        self.width = width;
        self.height = height;
        self.columns = columns;
        self.rows = rows;
        @memset(self.hashes[self.current..][0 .. columns * rows], 0);
        return true;
    }

    pub fn reuse_hashes(self: *Grid) void {
        assert(self.phase == .recording);
        assert(!self.all_dirty);
        const previous = TILE_COUNT_MAX - self.current;
        const count = self.columns * self.rows;
        @memcpy(self.hashes[self.current..][0..count], self.hashes[previous..][0..count]);
    }

    pub fn add(self: *Grid, bounds: paint.PixelRect, fingerprint: u64) void {
        self.visit(bounds, .hash, fingerprint, {});
    }

    pub fn remember(self: *Grid, bounds: paint.PixelRect, op: u32) void {
        self.visit(bounds, .push, op, {});
    }

    pub fn confirm(self: *Grid, bounds: paint.PixelRect, op: u32, list: anytype) void {
        self.visit(bounds, .pop, op, list);
    }

    const Action = enum { hash, push, pop };

    fn visit(
        self: *Grid,
        bounds: paint.PixelRect,
        comptime action: Action,
        value: anytype,
        list: anytype,
    ) void {
        assert(self.phase == .recording);
        const x0 = @max(0, bounds.x);
        const y0 = @max(0, bounds.y);
        // Saturate before clamping: external coordinates can reach the signed integer limit.
        const x1 = @min(@as(i32, @intCast(self.width)), bounds.x +| bounds.width);
        const y1 = @min(@as(i32, @intCast(self.height)), bounds.y +| bounds.height);
        if (x1 <= x0 or y1 <= y0) return;
        const first = @as(u32, @intCast(x0)) / TILE_SIZE;
        const last = @divCeil(@as(u32, @intCast(x1)), TILE_SIZE);
        for (@as(u32, @intCast(y0)) / TILE_SIZE..@divCeil(@as(u32, @intCast(y1)), TILE_SIZE)) |y| {
            const row = y * self.columns;
            for (row + first..row + last) |i| {
                const hash = &self.hashes[self.current + i];
                if (action == .hash) {
                    hash.* = std.hash.Wyhash.hash(hash.*, std.mem.asBytes(&value));
                    continue;
                }
                const head = &self.heads[i];
                if (head.* == DIRTY or hash.* != self.hashes[TILE_COUNT_MAX - self.current + i])
                    continue;
                if (action == .push) {
                    if (self.member_count == MEMBER_COUNT_MAX) {
                        head.* = DIRTY;
                        continue;
                    }
                    self.members[self.member_count] = .{ .op = value, .next = head.* };
                    self.member_count += 1;
                    head.* = self.member_count;
                } else if (head.* == 0) {
                    head.* = DIRTY;
                } else {
                    const member = self.members[head.* - 1];
                    head.* = if (list.same(value, member.op)) member.next else DIRTY;
                }
            }
        }
    }

    /// Compute damage before the target commands have reached the driver.
    pub fn finish(self: *Grid) Result {
        assert(self.phase == .recording);
        self.phase = .pending;
        const count = self.columns * self.rows;
        if (self.all_dirty) return .{ .dirty_count = count, .total_count = count };
        const previous = TILE_COUNT_MAX - self.current;
        var dirty: u32 = 0;
        const current = self.hashes[self.current..][0..count];
        for (current, self.hashes[previous..][0..count], 0..) |a, b, i| {
            dirty += @intFromBool(a != b or self.heads[i] != 0);
        }
        return .{ .dirty_count = dirty, .total_count = count };
    }

    /// A target switch may drain the queue without reporting a submission failure.
    /// Check the active target first. Only publish damage after restoring the output.
    pub fn submit(self: *Grid, result: Result, b: anytype) @TypeOf(b.*).Error!void {
        assert(self.phase == .pending);
        errdefer self.invalidate();
        if (result.dirty_count != 0) {
            try b.flush();
            try b.restore_output();
        }
        try b.clip(null);
        self.commit();
    }

    fn commit(self: *Grid) void {
        assert(self.phase == .pending);
        self.phase = .finished;
    }

    pub fn is_dirty(self: *const Grid, tile_x: u32, tile_y: u32) bool {
        assert(self.phase == .pending or self.phase == .finished);
        assert(tile_x < self.columns and tile_y < self.rows);
        const i = tile_y * self.columns + tile_x;
        const previous = TILE_COUNT_MAX - self.current;
        return self.all_dirty or self.heads[i] != 0 or
            self.hashes[self.current + i] != self.hashes[previous + i];
    }

    pub fn tile_rect(self: *const Grid, x: u32, y: u32) paint.PixelRect {
        assert(x < self.columns and y < self.rows);
        const left = x * TILE_SIZE;
        const top = y * TILE_SIZE;
        return .{
            .x = @intCast(left),
            .y = @intCast(top),
            .width = @intCast(@min(TILE_SIZE, self.width - left)),
            .height = @intCast(@min(TILE_SIZE, self.height - top)),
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
    grid.commit();
    const corner: paint.PixelRect = .{ .x = 128, .y = 64, .width = 1, .height = 1 };
    try std.testing.expectEqual(corner, grid.tile_rect(2, 1));
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    grid.add(right, 2);
    try std.testing.expectEqual(2, grid.finish().dirty_count);
    try std.testing.expect(grid.is_dirty(0, 0));
    try std.testing.expect(grid.is_dirty(2, 0));
    try std.testing.expect(!grid.is_dirty(1, 0));
    grid.commit();
    try std.testing.expect(grid.begin(129, 65, .{}, false));
    try std.testing.expectEqual(1, grid.finish().dirty_count);
    try std.testing.expect(grid.is_dirty(2, 0));
}

test "cache submission publishes damage only after checked flush and target restoration" {
    const Driver = struct {
        const Error = error{ FlushFailed, RestoreFailed, WrongOrder };
        const Event = enum { flush, restore, clip };
        events: [3]Event = undefined,
        count: usize = 0,
        fail: ?Event,
        grid: *const Grid,

        fn record(d: *@This(), event: Event) Error!void {
            if (d.grid.phase != .pending or d.count == d.events.len) return error.WrongOrder;
            d.events[d.count] = event;
            d.count += 1;
        }
        fn flush(d: *@This()) Error!void {
            try d.record(.flush);
            if (d.fail == .flush) return error.FlushFailed;
        }
        fn restore_output(d: *@This()) Error!void {
            try d.record(.restore);
            if (d.fail == .restore) return error.RestoreFailed;
        }
        fn clip(d: *@This(), _: ?paint.PixelRect) Error!void {
            try d.record(.clip);
        }
    };
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const events = [_]Driver.Event{ .flush, .restore, .clip };
    for ([_]?Driver.Event{ .flush, .restore, null }, 1..) |fail, calls| {
        try std.testing.expect(grid.begin(128, 64, .{}, false));
        const result = grid.finish();
        try std.testing.expectEqual(2, result.dirty_count);
        var driver: Driver = .{ .grid = &grid, .fail = fail };
        const submission = grid.submit(result, &driver);
        if (fail == .flush) {
            try std.testing.expectError(error.FlushFailed, submission);
        } else if (fail == .restore) {
            try std.testing.expectError(error.RestoreFailed, submission);
        } else try submission;
        try std.testing.expectEqualSlices(
            Driver.Event,
            events[0..calls],
            driver.events[0..driver.count],
        );
        const expected_phase: @TypeOf(grid.phase) = if (fail == null) .finished else .invalid;
        try std.testing.expectEqual(expected_phase, grid.phase);
    }
    try std.testing.expect(grid.begin(128, 64, .{}, false));
    try std.testing.expectEqual(0, grid.finish().dirty_count);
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
        grid.commit();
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
        grid.commit();
    }
}

test "damage bounds capacity and invalidates after fallback" {
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    const width = TILE_COUNT_MAX * TILE_SIZE;
    try std.testing.expect(grid.begin(width, 1, .{}, false));
    try std.testing.expectEqual(TILE_COUNT_MAX, grid.finish().dirty_count);
    try std.testing.expect(!grid.begin(width + 1, 1, .{}, false));
    try std.testing.expect(!grid.begin(std.math.maxInt(u32), std.math.maxInt(u32), .{}, false));
    try std.testing.expect(grid.begin(width, 1, .{}, false));
    try std.testing.expectEqual(TILE_COUNT_MAX, grid.finish().dirty_count);
    try std.testing.expect(grid.begin(0, 1, .{}, false));
    try std.testing.expectEqual(Result{ .dirty_count = 0, .total_count = 0 }, grid.finish());
}

test "gui damage: a tile hash collision cannot hide changed paint" {
    const List = @import("replay.zig").List;
    const view: paint.PixelRect = .{ .x = 0, .y = 0, .width = 128, .height = 64 };
    const patch: paint.PixelRect = .{ .x = 4, .y = 7, .width = 16, .height = 16 };
    const neighbor: paint.PixelRect = .{ .x = 96, .y = 7, .width = 16, .height = 16 };
    var grid = try Grid.init(std.testing.allocator);
    defer grid.deinit(std.testing.allocator);
    var list = try List.init(std.testing.allocator);
    defer list.deinit();
    var collision: u64 = 0;
    for ([_]u8{ 1, 0, 1 }, 0..) |red, frame| {
        try std.testing.expect(grid.begin(128, 64, .{}, false));
        list.reset(view);
        list.add_fill(view, .{ .a = 255 });
        list.add_fill(patch, .{ .r = red, .a = 127 });
        list.add_fill(neighbor, .{ .b = 72, .a = 255 });
        list.add_fill(patch, .{ .r = 1 - red, .a = 127 });
        list.fingerprint(&grid);
        _ = grid.finish();
        grid.commit();
        if (frame == 0) collision = grid.hashes[grid.current];
        // Give the cached tile the next frame's hash before any comparisons begin.
        if (frame == 1) grid.hashes[grid.current] = collision;
    }
    try std.testing.expect(grid.is_dirty(0, 0));
    try std.testing.expect(!grid.is_dirty(1, 0));
}
