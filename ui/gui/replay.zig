//! Physical-pixel paint operations for one frame. The atlas must remain valid until replay ends.
const std = @import("std");
const ymui = @import("ymui");
const Rgba = ymui.command.Rgba;
const paint = @import("paint.zig");
const Rect = paint.PixelRect;
const Area = @import("font.zig").Area;
const ScrollCache = @import("scroll.zig").Cache;
const Shadow = @import("toast_shadow.zig").Shape;
const gpu_shapes = @import("gpu_shapes.zig");

pub const OPS_MAX = 32 * 1024;
const EMPTY: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };

pub const GpuOp = struct {
    slot: u32,
    source: ?ymui.command.ImageId = null,
};

const Primitive = union(enum) {
    fill,
    image: Area,
    shadow: Shadow,
    source: Source,
    gpu_shape: GpuOp,
    fade_start: u8,
    fade_end,
};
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
    gpu_cmds: std.ArrayList(gpu_shapes.Cmd) = .empty,
    previous_gpu_cmds: std.ArrayList(gpu_shapes.Cmd) = .empty,
    previous_count: u32 = 0,
    view: Rect = EMPTY,
    clip: Rect = EMPTY,
    op_count: u32 = 0,
    overflow: bool = false,
    fade_depth: u32 = 0,
    fade_start_op: ?u32 = null,
    fade_alpha: u8 = 255,
    fade_bounds: Rect = EMPTY,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!List {
        const storage = try gpa.create(Storage);
        errdefer gpa.destroy(storage);
        return .{ .gpa = gpa, .storage = storage, .previous = try gpa.create(Storage) };
    }

    pub fn deinit(list: *List) void {
        list.previous_gpu_cmds.deinit(list.gpa);
        list.gpu_cmds.deinit(list.gpa);
        list.gpa.destroy(list.previous);
        list.gpa.destroy(list.storage);
        list.* = undefined;
    }

    pub fn reset(list: *List, view: Rect) void {
        std.mem.swap(*Storage, &list.previous, &list.storage);
        std.mem.swap(std.ArrayList(gpu_shapes.Cmd), &list.previous_gpu_cmds, &list.gpu_cmds);
        list.gpu_cmds.clearRetainingCapacity();
        list.previous_count = list.op_count;
        list.view = view;
        list.clip = view;
        list.op_count = 0;
        list.overflow = false;
        list.fade_depth = 0;
        list.fade_start_op = null;
        list.fade_alpha = 255;
        list.fade_bounds = EMPTY;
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

    pub fn add_gpu_shape(
        list: *List,
        cmd: gpu_shapes.Cmd,
        target: Rect,
        source: ?ymui.command.ImageId,
    ) void {
        if (list.overflow) return;
        const ink = target.intersect(list.clip);
        if (ink.is_empty()) return;
        const i = list.op_count;
        if (i == OPS_MAX) {
            list.overflow = true;
            return;
        }
        list.gpu_cmds.append(list.gpa, cmd) catch {
            list.overflow = true;
            return;
        };
        const slot: u32 = @intCast(list.gpu_cmds.items.len - 1);
        list.storage.ink[i] = ink;
        list.storage.rgba[i] = SOURCE_RGBA;
        list.storage.clip[i] = list.clip;
        list.storage.primitive[i] = .{ .gpu_shape = .{ .slot = slot, .source = source } };
        list.op_count += 1;
        list.note_fade_ink(ink);
    }

    pub fn begin_fade(list: *List, region: Rect, alpha: u8) void {
        list.fade_depth += 1;
        if (list.fade_depth > 1 or alpha == 255 or list.overflow) return;
        const i = list.op_count;
        if (i == OPS_MAX) {
            list.overflow = true;
            return;
        }
        list.storage.ink[i] = region.intersect(list.clip);
        list.storage.rgba[i] = .{ .r = 255, .g = 255, .b = 255, .a = alpha };
        list.storage.clip[i] = list.clip;
        list.storage.primitive[i] = .{ .fade_start = alpha };
        list.fade_start_op = i;
        list.fade_alpha = alpha;
        list.fade_bounds = EMPTY;
        list.op_count += 1;
    }

    pub fn end_fade(list: *List) void {
        if (list.fade_depth == 0) return;
        list.fade_depth -= 1;
        if (list.fade_depth > 0) return;
        const start = list.fade_start_op orelse return;
        list.fade_start_op = null;
        if (list.fade_bounds.is_empty()) {
            if (list.op_count == start + 1) list.op_count = start;
            return;
        }
        list.storage.ink[start] = list.fade_bounds;
        const i = list.op_count;
        if (i == OPS_MAX) {
            list.overflow = true;
            return;
        }
        list.storage.ink[i] = list.fade_bounds;
        list.storage.rgba[i] = .{ .r = 255, .g = 255, .b = 255, .a = list.fade_alpha };
        list.storage.clip[i] = list.clip;
        list.storage.primitive[i] = .fade_end;
        list.op_count += 1;
    }

    pub fn reset_fade(list: *List) void {
        if (list.fade_depth == 0) return;
        list.fade_depth = 1;
        list.end_fade();
    }

    fn note_fade_ink(list: *List, ink: Rect) void {
        if (list.fade_start_op == null or ink.is_empty()) return;
        list.fade_bounds = if (list.fade_bounds.is_empty()) ink else join(list.fade_bounds, ink);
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
            .fill, .shadow, .source, .gpu_shape, .fade_start, .fade_end => primitive,
            .image => |source| .{ .image = crop(source, target, ink) },
        };
        list.op_count += 1;
        list.note_fade_ink(ink);
    }

    pub fn same(list: *const List, new: u32, old: u32) bool {
        const a = list.storage;
        const b = list.previous;
        if (!std.meta.eql(a.ink[new], b.ink[old]) or
            !std.meta.eql(a.clip[new], b.clip[old]) or
            !std.meta.eql(a.rgba[new], b.rgba[old])) return false;
        return switch (a.primitive[new]) {
            .gpu_shape => |new_op| switch (b.primitive[old]) {
                .gpu_shape => |old_op| new_op.source == old_op.source and
                    gpu_shapes.Cmd.eql_bytes(
                        list.gpu_cmds.items[new_op.slot .. new_op.slot + 1],
                        list.previous_gpu_cmds.items[old_op.slot .. old_op.slot + 1],
                    ),
                else => false,
            },
            else => std.meta.eql(a.primitive[new], b.primitive[old]),
        };
    }

    /// [first, end) contains only primitives painted inside the hint's balanced clip.
    /// A uniform opaque base can move; a foreground fill cannot, even when opaque.
    pub fn scroll_cells(list: *const List, cells: *ScrollCache, first: u32, end: u32) void {
        std.debug.assert(!list.overflow);
        const s = list.storage;
        for (s.ink[0..list.op_count], 0..) |ink, i| {
            switch (s.primitive[i]) {
                .shadow, .source, .gpu_shape, .fade_start, .fade_end => {
                    // Analytic shadows, source images, GPU shapes, and fade boundaries are not
                    // opaque bases or scrollable atlas masks.
                    cells.add_static(ink, s.rgba[i], false);
                },
                .fill => {
                    if (i < first or i >= end) {
                        cells.add_static(ink, s.rgba[i], i < first);
                    } else cells.add_fill(ink, s.rgba[i]);
                },
                .image => |source| {
                    if (i < first or i >= end) {
                        cells.add_static(ink, s.rgba[i], false);
                    } else cells.add_image(ink, source, s.rgba[i]);
                },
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
                .fill, .fade_end => {},
                .image => |source| std.hash.autoHash(&hash, source),
                .shadow => |shape| hash.update(std.mem.asBytes(&shape)),
                .source => |source| hash.update(std.mem.asBytes(&source)),
                .gpu_shape => |op| {
                    std.hash.autoHash(&hash, op.source);
                    hash.update(std.mem.asBytes(&list.gpu_cmds.items[op.slot]));
                },
                .fade_start => |alpha| std.hash.autoHash(&hash, alpha),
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
        .kind = source.kind,
        .page = source.page,
    };
}

/// The most dirty rectangles of one frame.
pub const REGION_COUNT_MAX = 4 * 1024;
/// The most (rectangle, operation) pairs of one frame.
pub const ENTRY_COUNT_MAX = 128 * 1024;
/// The most (band, rectangle) links of one frame.
const LINK_COUNT_MAX = 16 * 1024;
/// The most bands of one view: 64 Ki pixels high with 64 pixel bands.
const BAND_COUNT_MAX = 1024;
const NONE = std.math.maxInt(u32);

const Link = struct { region: u32, next: u32 };

const BinStorage = struct {
    regions: [REGION_COUNT_MAX]Rect,
    /// The first entry of each rectangle; the last item ends the entries of the last one.
    starts: [REGION_COUNT_MAX + 1]u32,
    /// The last operation that was counted or placed for each rectangle.
    marks: [REGION_COUNT_MAX]u32,
    cursors: [REGION_COUNT_MAX]u32,
    entries: [ENTRY_COUNT_MAX]u32,
    links: [LINK_COUNT_MAX]Link,
    heads: [BAND_COUNT_MAX]u32,
};

/// Disjoint dirty rectangles and, for each one, the operations of a list that touch it,
/// in paint order. A rectangle that continues the columns of the rectangle just above it
/// joins it. Each band of rows lists the rectangles in it, so an operation only tests the
/// rectangles of its own bands.
pub const Bins = struct {
    storage: *BinStorage,
    band: u32 = 1,
    band_count: u32 = 0,
    region_count: u32 = 0,
    link_count: u32 = 0,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!Bins {
        return .{ .storage = try gpa.create(BinStorage) };
    }

    pub fn deinit(bins: *Bins, gpa: std.mem.Allocator) void {
        gpa.destroy(bins.storage);
        bins.* = undefined;
    }

    /// False when the view has more bands than the limit.
    pub fn reset(bins: *Bins, height: u32, band: u32) bool {
        std.debug.assert(band > 0);
        const band_count = @divFloor(height + band - 1, band);
        if (band_count > BAND_COUNT_MAX) return false;
        bins.band = band;
        bins.band_count = band_count;
        bins.region_count = 0;
        bins.link_count = 0;
        @memset(bins.storage.heads[0..band_count], NONE);
        return true;
    }

    /// False at the limit of rectangles or links.
    pub fn add(bins: *Bins, rect: Rect) bool {
        std.debug.assert(!rect.is_empty());
        std.debug.assert(rect.y >= 0);
        const s = bins.storage;
        const top: u32 = @intCast(rect.y);
        const last = bins.band_of(top + @as(u32, @intCast(rect.height)) - 1);
        var first = bins.band_of(top);
        const joined: ?u32 = if (top == 0) null else bins.above(rect);
        const region = joined orelse region: {
            if (bins.region_count == REGION_COUNT_MAX) return false;
            const index = bins.region_count;
            s.regions[index] = rect;
            bins.region_count += 1;
            break :region index;
        };
        if (joined) |index| {
            s.regions[index].height += rect.height;
            // The band of the row above already lists the joined rectangle.
            if (bins.band_of(top - 1) == first) first += 1;
        }
        var band = first;
        while (band <= last) : (band += 1) {
            if (bins.link_count == LINK_COUNT_MAX) return false;
            s.links[bins.link_count] = .{ .region = region, .next = s.heads[band] };
            s.heads[band] = bins.link_count;
            bins.link_count += 1;
        }
        return true;
    }

    /// The rectangle with the columns of `rect` that ends on the row above it.
    fn above(bins: *const Bins, rect: Rect) ?u32 {
        const s = bins.storage;
        var link = s.heads[bins.band_of(@as(u32, @intCast(rect.y)) - 1)];
        while (link != NONE) : (link = s.links[link].next) {
            const other = s.regions[s.links[link].region];
            if (other.x == rect.x and other.width == rect.width and
                other.y + other.height == rect.y) return s.links[link].region;
        }
        return null;
    }

    fn band_of(bins: *const Bins, y: u32) u32 {
        const band = @divFloor(y, bins.band);
        std.debug.assert(band < bins.band_count);
        return band;
    }

    /// Place each operation of `list` in the rectangles it touches. False at the limit of
    /// entries.
    pub fn fill(bins: *Bins, list: *const List) bool {
        return bins.fill_bounds(list.storage.ink[0..list.op_count]);
    }

    /// Place each indexed item whose `bounds` is non-empty in the dirty rectangles it touches.
    /// False at the limit of entries.
    pub fn fill_bounds(bins: *Bins, bounds: []const Rect) bool {
        const s = bins.storage;
        const count = bins.region_count;
        @memset(s.marks[0..count], NONE);
        @memset(s.starts[0 .. count + 1], 0);
        bins.place_bounds(bounds, .count);
        var total: u32 = 0;
        for (s.starts[0 .. count + 1], 0..) |*start, index| {
            const size = start.*;
            start.* = total;
            if (index < count) s.cursors[index] = total;
            total += size;
            if (total > ENTRY_COUNT_MAX) return false;
        }
        @memset(s.marks[0..count], NONE);
        bins.place_bounds(bounds, .write);
        return true;
    }

    const Pass = enum { count, write };

    fn place_bounds(bins: *Bins, bounds: []const Rect, comptime pass: Pass) void {
        const s = bins.storage;
        for (bounds, 0..) |ink, index| {
            if (ink.is_empty() or ink.y < 0) continue;
            const op: u32 = @intCast(index);
            const top: u32 = @intCast(ink.y);
            const bottom = @min(top + @as(u32, @intCast(ink.height)), bins.band_count * bins.band);
            if (top >= bottom) continue;
            for (bins.band_of(top)..bins.band_of(bottom - 1) + 1) |band| {
                var link = s.heads[band];
                while (link != NONE) : (link = s.links[link].next) {
                    const region = s.links[link].region;
                    if (s.marks[region] == op) continue;
                    if (ink.intersect(s.regions[region]).is_empty()) continue;
                    s.marks[region] = op;
                    switch (pass) {
                        .count => s.starts[region] += 1,
                        .write => {
                            s.entries[s.cursors[region]] = op;
                            s.cursors[region] += 1;
                        },
                    }
                }
            }
        }
    }
    pub fn regions(bins: *const Bins) []const Rect {
        return bins.storage.regions[0..bins.region_count];
    }

    /// The operations that touch rectangle `index`, in paint order; valid after `fill`.
    pub fn ops(bins: *const Bins, index: u32) []const u32 {
        std.debug.assert(index < bins.region_count);
        const s = bins.storage;
        return s.entries[s.starts[index]..s.starts[index + 1]];
    }
};

pub const Stats = struct {
    replay_bounds: ?Rect = null,
    replay_fills: u32 = 0,
    replay_images: u32 = 0,
    replay_regions: u32 = 0,
    replay_visits: u64 = 0,
};

/// Replay fills, images, analytic shadows and source images. Stats accumulate across all
/// regions of a frame. `ops` are the operations that touch `region`, in paint order (`Bins`).
/// Each backend call receives the exact intersection; no renderer clip state is needed.
pub fn replay(
    list: *const List,
    backend: anytype,
    region: Rect,
    ops: []const u32,
    stats: anytype,
) @TypeOf(backend.*).Error!void {
    std.debug.assert(!list.overflow);
    const s = list.storage;
    stats.replay_regions += 1;
    stats.replay_visits += ops.len;
    // Consecutive atlas images of one color (the glyphs of a text run) draw in one call.
    const batch = @hasDecl(@TypeOf(backend.*), "glyphs");
    var glyphs: [paint.GLYPH_BATCH_MAX]paint.Glyph = undefined;
    var glyph_count: u32 = 0;
    var glyph_rgba: Rgba = .{};
    for (ops) |i| {
        const ink = s.ink[i];
        const hit = ink.intersect(region);
        std.debug.assert(!hit.is_empty());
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
            .gpu_shape => |op| {
                if (@hasDecl(@TypeOf(backend.*), "replay_gpu_shape")) {
                    try backend.replay_gpu_shape(op, hit);
                    stats.replay_fills += 1;
                } else unreachable;
            },
            .fade_start => |alpha| {
                if (@hasDecl(@TypeOf(backend.*), "replay_fade_start")) {
                    try backend.replay_fade_start(hit, alpha);
                } else unreachable;
            },
            .fade_end => {
                if (@hasDecl(@TypeOf(backend.*), "replay_fade_end")) {
                    try backend.replay_fade_end();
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
    var bins: Bins = try .init(std.testing.allocator);
    defer bins.deinit(std.testing.allocator);
    try std.testing.expect(bins.reset(20, 8));
    try std.testing.expect(bins.add(region));
    try std.testing.expect(bins.fill(&list));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, bins.ops(0));
    var b: Backend = .{};
    var stats: Stats = .{};
    try replay(&list, &b, region, bins.ops(0), &stats);
    try std.testing.expectEqual(2, b.calls);
    try std.testing.expectEqual(Stats{
        .replay_bounds = region,
        .replay_fills = 1,
        .replay_images = 1,
        .replay_regions = 1,
        .replay_visits = 2,
    }, stats);
}

test "gui replay: bins join a rectangle to the one above and list each operation once" {
    const view: Rect = .{ .x = 0, .y = 0, .width = 40, .height = 40 };
    var list = try List.init(std.testing.allocator);
    defer list.deinit();
    list.reset(view);
    list.add_fill(view, .{ .a = 255 });
    list.add_fill(.{ .x = 30, .y = 30, .width = 4, .height = 4 }, .{ .a = 255 });
    list.add_fill(.{ .x = 2, .y = 2, .width = 4, .height = 20 }, .{ .a = 255 });
    var bins: Bins = try .init(std.testing.allocator);
    defer bins.deinit(std.testing.allocator);
    try std.testing.expect(bins.reset(40, 10));
    // Two rows of the same columns join; the band of the second row is linked once.
    try std.testing.expect(bins.add(.{ .x = 0, .y = 0, .width = 10, .height = 10 }));
    try std.testing.expect(bins.add(.{ .x = 0, .y = 10, .width = 10, .height = 5 }));
    try std.testing.expect(bins.add(.{ .x = 0, .y = 15, .width = 10, .height = 5 }));
    try std.testing.expect(bins.add(.{ .x = 30, .y = 30, .width = 10, .height = 10 }));
    try std.testing.expectEqual(2, bins.regions().len);
    const joined: Rect = .{ .x = 0, .y = 0, .width = 10, .height = 20 };
    try std.testing.expectEqual(joined, bins.regions()[0]);
    try std.testing.expect(bins.fill(&list));
    try std.testing.expectEqualSlices(u32, &.{ 0, 2 }, bins.ops(0));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, bins.ops(1));
}
