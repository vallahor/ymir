//! Physical-pixel paint operations for one frame. The atlas must remain valid until replay ends.
const std = @import("std");
const ymui = @import("ymui");
const Rgba = ymui.command.Rgba;
const paint = @import("paint.zig");
const Rect = paint.PixelRect;
const Area = @import("font.zig").Area;
const ScrollCache = @import("scroll.zig").Cache;
const Shadow = @import("toast_shadow.zig").Shape;

pub const OPS_MAX = 32 * 1024;
const EMPTY: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

const Primitive = union(enum) { fill, image: Area, shadow: Shadow, source: Source };

/// A decoded image of the image store, drawn whole into `target` under the clip of the hit.
/// The store never replaces the pixels of an id, so the id is the content revision in the
/// tile hash; a decode that fails later paints the fallback, which records other primitives.
pub const Source = struct { id: ymui.command.ImageId, crop: ymui.metrics.Rect, target: Rect };

/// Source images draw with their own pixels; the color only feeds the scroll cells.
const SOURCE_RGBA: Rgba = .{ .r = 255, .g = 255, .b = 255, .a = 255 };

comptime {
    // The tile hash reads the bytes of a source: it must have no padding.
    std.debug.assert(@sizeOf(Source) == 36);
}

// A region scan needs only the ink column until it finds a hit.
const Storage = struct {
    ink: [OPS_MAX]Rect,
    clip: [OPS_MAX]Rect,
    rgba: [OPS_MAX]Rgba,
    primitive: [OPS_MAX]Primitive,
};

pub const List = struct {
    gpa: std.mem.Allocator,
    storage: *Storage,
    previous: *Storage,
    previous_count: u32 = 0,
    view: Rect = EMPTY,
    clip: Rect = EMPTY,
    op_count: u32 = 0,
    overflow: bool = false,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!List {
        const storage = try gpa.create(Storage);
        errdefer gpa.destroy(storage);
        return .{ .gpa = gpa, .storage = storage, .previous = try gpa.create(Storage) };
    }

    pub fn deinit(list: *List) void {
        list.gpa.destroy(list.previous);
        list.gpa.destroy(list.storage);
        list.* = undefined;
    }

    pub fn reset(list: *List, view: Rect) void {
        std.mem.swap(*Storage, &list.previous, &list.storage);
        list.previous_count = list.op_count;
        list.view = view;
        list.clip = view;
        list.op_count = 0;
        list.overflow = false;
    }

    /// Painter resolves the nested clip stack; null restores the viewport.
    pub fn set_clip(list: *List, rect: ?Rect) void {
        list.clip = if (rect) |r| list.view.intersect(r) else list.view;
    }

    pub fn add_fill(list: *List, target: Rect, rgba: Rgba) void {
        list.append(target, rgba, .fill);
    }

    pub fn add_image(list: *List, source: Area, target: Rect, rgba: Rgba) void {
        std.debug.assert(source.width == target.width);
        std.debug.assert(source.height == target.height);
        list.append(target, rgba, .{ .image = source });
    }

    pub fn add_shadow(list: *List, shape: Shadow, target: Rect, rgba: Rgba) void {
        list.append(target, rgba, .{ .shadow = shape });
    }

    pub fn add_source(list: *List, source: Source) void {
        list.append(source.target, SOURCE_RGBA, .{ .source = source });
    }

    fn append(list: *List, target: Rect, rgba: Rgba, primitive: Primitive) void {
        if (list.overflow or rgba.a == 0) return;
        const ink = target.intersect(list.clip);
        if (ink.is_empty()) return;
        const i = list.op_count;
        if (i == OPS_MAX) {
            list.overflow = true;
            return;
        }
        list.storage.ink[i] = ink;
        list.storage.rgba[i] = rgba;
        list.storage.clip[i] = list.clip;
        list.storage.primitive[i] = switch (primitive) {
            .fill, .shadow, .source => primitive,
            .image => |source| .{ .image = crop(source, target, ink) },
        };
        list.op_count += 1;
    }

    pub fn same(list: *const List, new: u32, old: u32) bool {
        const a = list.storage;
        const b = list.previous;
        return std.meta.eql(a.ink[new], b.ink[old]) and std.meta.eql(a.clip[new], b.clip[old]) and
            std.meta.eql(a.rgba[new], b.rgba[old]) and
            std.meta.eql(a.primitive[new], b.primitive[old]);
    }

    /// [first, end) contains only primitives painted inside the hint's balanced clip.
    /// A uniform opaque base can move; a foreground fill cannot, even when opaque.
    pub fn scroll_cells(list: *const List, cells: *ScrollCache, first: u32, end: u32) void {
        std.debug.assert(!list.overflow);
        const s = list.storage;
        for (s.ink[0..list.op_count], 0..) |ink, i| {
            if (s.primitive[i] == .shadow or s.primitive[i] == .source) {
                // An analytic shadow or a source image is not an opaque base or a
                // scrollable atlas mask.
                cells.add_static(ink, s.rgba[i], false);
            } else if (i < first or i >= end) {
                cells.add_static(ink, s.rgba[i], i < first and s.primitive[i] == .fill);
            } else switch (s.primitive[i]) {
                .fill => cells.add_fill(ink, s.rgba[i]),
                .image => |source| cells.add_image(ink, source, s.rgba[i]),
                .shadow, .source => unreachable,
            }
        }
    }

    /// Grid.add(self, ink: Rect, fingerprint: u64) void folds entries in paint order.
    /// Call only on a complete list; on overflow the caller must paint the frame directly.
    pub fn fingerprint(list: *const List, grid: anytype) void {
        std.debug.assert(!list.overflow);
        var first: u32 = 0;
        var old = list.previous_count;
        var new = list.op_count;
        if (!grid.all_dirty) {
            while (first < @min(old, new) and list.same(first, first)) first += 1;
            if (first == old and first == new) {
                grid.reuse_hashes();
                return;
            }
            while (old > first and new > first and list.same(new - 1, old - 1)) {
                old -= 1;
                new -= 1;
            }
        }
        const s = list.storage;
        for (s.ink[0..list.op_count], 0..) |ink, i| {
            var hash = std.hash.Wyhash.init(0);
            std.hash.autoHash(&hash, ink);
            std.hash.autoHash(&hash, s.clip[i]);
            std.hash.autoHash(&hash, s.rgba[i]);
            const primitive = s.primitive[i];
            std.hash.autoHash(&hash, std.meta.activeTag(primitive));
            switch (primitive) {
                .fill => {},
                .image => |source| std.hash.autoHash(&hash, source),
                .shadow => |shape| hash.update(std.mem.asBytes(&shape)),
                .source => |source| hash.update(std.mem.asBytes(&source)),
            }
            grid.add(ink, hash.final());
        }
        if (grid.all_dirty) return;

        // Once equal ends are removed, compare only the middle projected onto each tile.
        // Push old indices backwards so the new stream consumes them in paint order.
        while (old > first) {
            old -= 1;
            grid.remember(list.previous.ink[old], old);
        }
        for (first..new) |i| grid.confirm(s.ink[i], @intCast(i), list);
    }
};

fn crop(source: Area, target: Rect, ink: Rect) Area {
    return .{
        .x = source.x + @as(u16, @intCast(ink.x - target.x)),
        .y = source.y + @as(u16, @intCast(ink.y - target.y)),
        .width = @intCast(ink.width),
        .height = @intCast(ink.height),
    };
}

pub const Stats = struct {
    replay_bounds: ?Rect = null,
    replay_fills: u32 = 0,
    replay_images: u32 = 0,
};

/// Replay fills, images, analytic shadows and source images. Stats accumulate across all regions of a frame.
/// Each backend call receives the exact intersection; no renderer clip state is needed.
pub fn replay(
    list: *const List,
    backend: anytype,
    region: Rect,
    stats: anytype,
) @TypeOf(backend.*).Error!void {
    std.debug.assert(!list.overflow);
    const s = list.storage;
    // Consecutive atlas images of one color (the glyphs of a text run) draw in one call.
    const batch = @hasDecl(@TypeOf(backend.*), "glyphs");
    var glyphs: [paint.GLYPH_BATCH_MAX]paint.Glyph = undefined;
    var glyph_count: u32 = 0;
    var glyph_rgba: Rgba = .{};
    for (s.ink[0..list.op_count], 0..) |ink, i| {
        const hit = ink.intersect(region);
        if (hit.is_empty()) continue;
        if (batch and glyph_count > 0) {
            const joins = s.primitive[i] == .image and std.meta.eql(s.rgba[i], glyph_rgba) and
                glyph_count < glyphs.len;
            if (!joins) {
                try backend.glyphs(glyphs[0..glyph_count], glyph_rgba);
                glyph_count = 0;
            }
        }
        switch (s.primitive[i]) {
            .fill => {
                try backend.fill(hit, s.rgba[i]);
                stats.replay_fills += 1;
            },
            .image => |source| {
                if (batch) {
                    glyphs[glyph_count] = .{ .area = crop(source, ink, hit), .target = hit };
                    glyph_count += 1;
                    glyph_rgba = s.rgba[i];
                } else try backend.image(crop(source, ink, hit), hit, s.rgba[i]);
                stats.replay_images += 1;
            },
            .shadow => |shape| {
                if (@hasDecl(@TypeOf(backend.*), "shadow")) {
                    try backend.shadow(shape, hit, s.rgba[i]);
                    stats.replay_fills += 1;
                } else unreachable;
            },
            .source => |source| {
                if (@hasDecl(@TypeOf(backend.*), "replay_source")) {
                    try backend.replay_source(source, hit);
                    stats.replay_images += 1;
                } else unreachable;
            },
        }
        stats.replay_bounds = if (stats.replay_bounds) |r| join(r, hit) else hit;
    }
    if (batch and glyph_count > 0) try backend.glyphs(glyphs[0..glyph_count], glyph_rgba);
}

fn join(a: Rect, b: Rect) Rect {
    const x = @min(a.x, b.x);
    const y = @min(a.y, b.y);
    return .{
        .x = x,
        .y = y,
        .width = @max(a.x + a.width, b.x + b.width) - x,
        .height = @max(a.y + a.height, b.y + b.height) - y,
    };
}

test "gui replay: crop an atlas image at the viewport, clip and dirty region" {
    const view: Rect = .{ .x = 0, .y = 0, .width = 20, .height = 20 };
    const region: Rect = .{ .x = 1, .y = 2, .width = 3, .height = 4 };
    const color: Rgba = .{ .a = 128 };
    const Backend = struct {
        pub const Error = error{TestExpectedEqual};
        calls: u32 = 0,

        pub fn fill(b: *@This(), rect: Rect, rgba: Rgba) Error!void {
            try std.testing.expectEqual(0, b.calls);
            try std.testing.expectEqual(region, rect);
            try std.testing.expectEqual(color, rgba);
            b.calls += 1;
        }

        pub fn image(b: *@This(), source: Area, rect: Rect, rgba: Rgba) Error!void {
            try std.testing.expectEqual(1, b.calls);
            try std.testing.expectEqual(Area{ .x = 14, .y = 25, .width = 2, .height = 4 }, source);
            try std.testing.expectEqual(Rect{ .x = 2, .y = 2, .width = 2, .height = 4 }, rect);
            try std.testing.expectEqual(color, rgba);
            b.calls += 1;
        }
    };
    var list = try List.init(std.testing.allocator);
    defer list.deinit();
    list.reset(view);
    list.add_fill(view, .{});
    list.add_fill(EMPTY, color);
    list.add_fill(view, color);
    list.set_clip(.{ .x = 2, .y = -10, .width = 30, .height = 30 });
    list.add_image(.{ .x = 10, .y = 20, .width = 10, .height = 10 }, .{
        .x = -2,
        .y = -3,
        .width = 10,
        .height = 10,
    }, color);
    list.add_fill(.{ .x = 4, .y = 2, .width = 1, .height = 1 }, color);
    try std.testing.expectEqual(3, list.op_count);
    var b: Backend = .{};
    var stats: Stats = .{};
    try replay(&list, &b, region, &stats);
    try std.testing.expectEqual(2, b.calls);
    try std.testing.expectEqual(Stats{
        .replay_bounds = region,
        .replay_fills = 1,
        .replay_images = 1,
    }, stats);
}
