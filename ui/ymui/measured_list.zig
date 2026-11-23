//! Measure a window starting at a row boundary. A list owns one cache; scrolling does not
//! need the heights, keys, or contents of the rows before that boundary.
const std = @import("std");
const Id = @import("id.zig").Id;

pub const RowKey = struct {
    view_id: Id,
    row_id: u64,
    /// Include every height-changing input other than width (including font metrics).
    generation: u64,
};

pub const Error = error{ CacheFull, WindowFull, InvalidWidth, InvalidHeight };

/// Keep this frame's rows and, when space permits, the previous frame's rows. A cache
/// never evicts a row touched in the current frame. No frame or row allocations.
pub fn LayoutCache(comptime capacity: u32) type {
    if (capacity == 0) @compileError("a layout cache needs at least one row");
    return struct {
        const Self = @This();
        const Age = enum { empty, previous, current };

        ages: [capacity]Age = @splat(.empty),
        view_ids: [capacity]Id = undefined,
        row_ids: [capacity]u64 = undefined,
        generations: [capacity]u64 = undefined,
        widths: [capacity]f32 = undefined,
        heights: [capacity]f32 = undefined,
        hits: u32 = 0,
        measures: u32 = 0,
        last_hits: u32 = 0,
        last_measures: u32 = 0,

        pub fn cached(self: *Self, key: RowKey, width: f32) ?f32 {
            for (self.ages, 0..) |age, i| {
                if (age == .empty) continue;
                if (self.view_ids[i] != key.view_id or self.row_ids[i] != key.row_id) continue;
                if (self.generations[i] != key.generation or self.widths[i] != width) return null;
                self.ages[i] = .current;
                self.hits +|= 1;
                return self.heights[i];
            }
            return null;
        }

        pub fn store(self: *Self, key: RowKey, width: f32, height: f32) Error!void {
            if (!std.math.isFinite(width) or width < 0) return error.InvalidWidth;
            if (!std.math.isFinite(height) or height <= 0) return error.InvalidHeight;
            var empty: ?usize = null;
            var previous: ?usize = null;
            const i = for (self.ages, 0..) |age, i| {
                if (age != .empty and self.view_ids[i] == key.view_id and
                    self.row_ids[i] == key.row_id) break i;
                switch (age) {
                    .empty => empty = i,
                    .previous => previous = i,
                    .current => {},
                }
            } else empty orelse previous orelse return error.CacheFull;
            self.ages[i] = .current;
            self.view_ids[i] = key.view_id;
            self.row_ids[i] = key.row_id;
            self.generations[i] = key.generation;
            self.widths[i] = width;
            self.heights[i] = height;
            self.measures +|= 1;
        }

        /// Fill `heights` in display order; the viewport clips the last row. On error, completed
        /// measurements remain valid. Call end_frame once after all uses of this cache in a frame.
        pub fn visible(cache: *Self, options: Options, heights: []f32, model: *Model) Error!Window {
            if (!std.math.isFinite(options.width) or options.width < 0) return error.InvalidWidth;
            if (!std.math.isFinite(options.height) or options.height < 0) {
                return error.InvalidHeight;
            }
            const first = if (options.count == 0) 0 else @min(options.first, options.count - 1);
            var end = first;
            var y: f64 = 0;
            while (end < options.count and y < options.height) : (end += 1) {
                if (end - first == heights.len) return error.WindowFull;
                const key = model.key(model, end);
                const height = cache.cached(key, options.width) orelse height: {
                    const h = model.measure(model, end, options.width);
                    try cache.store(key, options.width, h);
                    break :height h;
                };
                heights[end - first] = height;
                y += height;
            }
            return .{ .first = first, .end = end };
        }

        pub fn end_frame(self: *Self) void {
            for (&self.ages) |*age| age.* = switch (age.*) {
                .current => .previous,
                .previous, .empty => .empty,
            };
            self.last_measures = self.measures;
            self.last_hits = self.hits;
            self.measures = 0;
            self.hits = 0;
        }
    };
}

pub const Options = struct { count: u32, first: u32, width: f32, height: f32 };
pub const Window = struct { first: u32, end: u32 };

/// Embed this interface in the row source. Only visible indices and cache misses call it.
pub const Model = struct {
    key: *const fn (*Model, u32) RowKey,
    measure: *const fn (*Model, u32, f32) f32,
};

const Probe = struct {
    rows: Model = .{ .key = key, .measure = measure },
    generation: u64 = 0,
    keys: u32 = 0,
    measures: u32 = 0,

    fn key(rows: *Model, i: u32) RowKey {
        const self: *Probe = @fieldParentPtr("rows", rows);
        self.keys += 1;
        return .{
            .view_id = @fromBackingInt(1),
            .row_id = i,
            .generation = if (i == 101) self.generation else 0,
        };
    }

    fn measure(rows: *Model, i: u32, width: f32) f32 {
        const self: *Probe = @fieldParentPtr("rows", rows);
        self.measures += 1;
        return if (i % 2 == 0) 1 else width;
    }
};

test "measured list: scroll measures only new visible rows and reuses the overlap" {
    var cache: LayoutCache(3) = .{};
    var model: Probe = .{};
    var heights: [3]f32 = undefined;
    var options: Options = .{ .count = 1000000, .first = 100, .height = 4, .width = 2 };
    try std.testing.expectEqual(
        Window{ .first = 100, .end = 103 },
        try cache.visible(options, &heights, &model.rows),
    );
    try std.testing.expectEqualSlices(f32, &.{ 1, 2, 1 }, &heights);
    cache.end_frame();
    try std.testing.expectEqual(3, model.keys);
    try std.testing.expectEqual(3, cache.last_measures);

    options.first += 1;
    try std.testing.expectEqual(
        Window{ .first = 101, .end = 104 },
        try cache.visible(options, &heights, &model.rows),
    );
    cache.end_frame();
    try std.testing.expectEqual(6, model.keys);
    try std.testing.expectEqual(4, model.measures);
    try std.testing.expectEqual(1, cache.last_measures);
    try std.testing.expectEqual(2, cache.last_hits);

    model.generation += 1;
    _ = try cache.visible(options, &heights, &model.rows);
    cache.end_frame();
    try std.testing.expectEqual(1, cache.last_measures);
    try std.testing.expectEqual(2, cache.last_hits);
    options.width = 4;
    try std.testing.expectEqual(102, (try cache.visible(options, &heights, &model.rows)).end);
    cache.end_frame();
    try std.testing.expectEqual(1, cache.last_measures);
    try std.testing.expectEqual(0, cache.last_hits);
    _ = try cache.visible(options, &heights, &model.rows);
    cache.end_frame();
    try std.testing.expectEqual(0, cache.last_measures);
    try std.testing.expectEqual(1, cache.last_hits);
    cache.end_frame();
    const expired: RowKey = .{ .view_id = @fromBackingInt(1), .row_id = 101, .generation = 1 };
    try std.testing.expectEqual(null, cache.cached(expired, 4));
}

test "measured list: equal row ids in two views keep separate heights" {
    var cache: LayoutCache(2) = .{};
    const left: RowKey = .{ .view_id = @fromBackingInt(1), .row_id = 7, .generation = 0 };
    const right: RowKey = .{ .view_id = @fromBackingInt(2), .row_id = 7, .generation = 0 };
    try cache.store(left, 40, 2);
    try std.testing.expectEqual(null, cache.cached(right, 40));
    try cache.store(right, 40, 5);
    cache.end_frame();
    try std.testing.expectEqual(@as(?f32, 2), cache.cached(left, 40));
    try std.testing.expectEqual(@as(?f32, 5), cache.cached(right, 40));
}

test "measured list: capacity and dimension limits do not publish an invalid height" {
    var cache: LayoutCache(1) = .{};
    var model: Probe = .{};
    var heights: [2]f32 = undefined;
    var options: Options = .{ .count = 2, .first = 0, .width = 2, .height = 3 };
    try std.testing.expectError(
        error.WindowFull,
        cache.visible(options, heights[0..1], &model.rows),
    );
    try std.testing.expectError(error.CacheFull, cache.visible(options, &heights, &model.rows));
    cache.end_frame();
    options.first = 99;
    options.width = 0;
    try std.testing.expectError(error.InvalidHeight, cache.visible(options, &heights, &model.rows));
    options.width = 2;
    try std.testing.expectEqual(
        Window{ .first = 1, .end = 2 },
        try cache.visible(options, &heights, &model.rows),
    );
    options.height = 0;
    try std.testing.expectEqual(1, (try cache.visible(options, &.{}, &model.rows)).end);
    options.count = 0;
    options.height = 1;
    try std.testing.expectEqual(0, (try cache.visible(options, &.{}, &model.rows)).end);
    options.height = std.math.nan(f32);
    try std.testing.expectError(error.InvalidHeight, cache.visible(options, &heights, &model.rows));
    options.width = std.math.inf(f32);
    try std.testing.expectError(error.InvalidWidth, cache.visible(options, &heights, &model.rows));
}
