//! One window's exact text run sizes, in logical pixels. No glyphs or atlas state.
const std = @import("std");
const ymui = @import("ymui");
const metrics = ymui.metrics;
const font = @import("font.zig");
const paint = @import("paint.zig");

// Fixed-capacity open-addressing cache with FIFO ring eviction and backward-shift deletion.
// Holds up to SLOTS distinct runs with zero collisions/thrashing and zero heap allocations.
pub const SLOTS = 4096;
const TABLE_SLOTS = 8192;
const TABLE_MASK: usize = TABLE_SLOTS - 1;
pub const RUN_BYTES_MAX = 256;
pub const PARA_SHAPE_MAX = ymui.text_wrap.PARA_SHAPE_MAX;
const EMPTY: u16 = RUN_BYTES_MAX + 1;
const EMPTY_SLOT: u16 = std.math.maxInt(u16);

comptime {
    std.debug.assert(std.math.isPowerOfTwo(SLOTS));
    std.debug.assert(std.math.isPowerOfTwo(TABLE_SLOTS));
    std.debug.assert(SLOTS < TABLE_SLOTS);
    std.debug.assert(SLOTS < EMPTY_SLOT);
}

pub const Result = struct {
    size: metrics.Size,
    evicted: bool = false,
    outcome: enum { hit, miss, bypass },
};

pub const Cache = struct {
    generation: u32 = 0,
    next_victim: u16 = 0,
    table: [TABLE_SLOTS]u16 = @splat(EMPTY_SLOT),
    lengths: [SLOTS]u16 = @splat(EMPTY),
    homes: [SLOTS]u16 = @splat(0),
    hashes: [SLOTS]u32 = @splat(0),
    labels: [SLOTS]metrics.LabelType = undefined,
    bytes: [SLOTS][RUN_BYTES_MAX]u8 = undefined,
    sizes: [SLOTS]metrics.Size = undefined,

    /// Evicts every cached run measurement without heap allocation.
    pub fn clear(cache: *Cache) void {
        cache.table = @splat(EMPTY_SLOT);
        cache.lengths = @splat(EMPTY);
        cache.next_victim = 0;
    }

    /// Supply the window's MeasureState after its frame update. A resize alone retains entries.
    pub fn measure(
        cache: *Cache,
        state: *const paint.MeasureState,
        fonts: *const font.Fonts,
        label: metrics.LabelType,
        text: []const u8,
        scale: paint.Scale,
    ) Result {
        if (cache.generation != state.generation) {
            cache.clear();
            cache.generation = state.generation;
        }
        if (text.len > RUN_BYTES_MAX) return .{
            .size = paint.measure_label(fonts, label, text, scale),
            .outcome = .bypass,
        };

        const seed = (@as(u64, @backingInt(label.role)) << 8) | @backingInt(label.style);
        const hash = std.hash.Wyhash.hash(seed, text);
        const tag: u32 = @truncate(hash >> 32);
        const home: usize = @intCast(hash & TABLE_MASK);
        const text_len: u16 = @intCast(text.len);

        var idx = home;
        while (true) {
            const slot = cache.table[idx];
            if (slot == EMPTY_SLOT) break;
            if (cache.lengths[slot] == text_len and cache.hashes[slot] == tag and
                std.meta.eql(cache.labels[slot], label) and
                std.mem.eql(u8, cache.bytes[slot][0..text.len], text))
            {
                return .{ .size = cache.sizes[slot], .outcome = .hit };
            }
            idx = (idx + 1) & TABLE_MASK;
        }

        const size = paint.measure_label(fonts, label, text, scale);
        const slot = cache.next_victim;
        cache.next_victim = (slot + 1) & (SLOTS - 1);
        const evicted = cache.lengths[slot] != EMPTY;
        if (evicted) cache.remove_from_table(slot);

        @memcpy(cache.bytes[slot][0..text.len], text);
        cache.homes[slot] = @intCast(home);
        cache.hashes[slot] = tag;
        cache.labels[slot] = label;
        cache.sizes[slot] = size;
        cache.lengths[slot] = text_len;
        cache.insert_into_table(home, slot);
        return .{ .size = size, .outcome = .miss, .evicted = evicted };
    }

    fn insert_into_table(cache: *Cache, home: usize, slot: u16) void {
        var idx = home;
        while (cache.table[idx] != EMPTY_SLOT) {
            idx = (idx + 1) & TABLE_MASK;
        }
        cache.table[idx] = slot;
    }

    fn remove_from_table(cache: *Cache, slot: u16) void {
        var hole: usize = cache.homes[slot];
        while (cache.table[hole] != slot) {
            hole = (hole + 1) & TABLE_MASK;
        }
        var scan = (hole + 1) & TABLE_MASK;
        while (cache.table[scan] != EMPTY_SLOT) {
            const entry = cache.table[scan];
            const entry_home: usize = cache.homes[entry];
            if (((hole -% entry_home) & TABLE_MASK) < ((scan -% entry_home) & TABLE_MASK)) {
                cache.table[hole] = entry;
                hole = scan;
            }
            scan = (scan + 1) & TABLE_MASK;
        }
        cache.table[hole] = EMPTY_SLOT;
    }
};

pub const ParaOutcome = enum { hit, miss, bypass };

pub const ParaResult = struct {
    fit: ymui.context.FitResult,
    evicted: bool = false,
    outcome: ParaOutcome,
};

/// Bounded whole-paragraph cumulative advance cache for O(n) line re-breaking across width
/// changes. Fixed heap pools allocated once at `init` with circular FIFO eviction and zero
/// per-frame allocations.
pub const ParaCache = struct {
    pub const PARA_SLOTS: usize = 512;
    const PARA_TABLE_SLOTS: usize = 1024;
    const PARA_TABLE_MASK: usize = PARA_TABLE_SLOTS - 1;
    pub const PARA_BYTES_MAX: usize = 256 * 1024;
    const PARA_EMPTY: u16 = std.math.maxInt(u16);

    comptime {
        std.debug.assert(std.math.isPowerOfTwo(PARA_SLOTS));
        std.debug.assert(std.math.isPowerOfTwo(PARA_TABLE_SLOTS));
        std.debug.assert(PARA_SLOTS < PARA_TABLE_SLOTS);
        std.debug.assert(PARA_SLOTS < PARA_EMPTY);
        std.debug.assert(PARA_SHAPE_MAX < PARA_BYTES_MAX);
    }

    const Entry = struct {
        home: u16 = 0,
        len: u16 = 0,
        hash: u32 = 0,
        offset: u32 = 0,
        label: metrics.LabelType = .{},
    };

    generation: u32 = 0,
    density: f32 = 0,
    ui: f32 = 0,
    head: u16 = 0,
    tail: u16 = 0,
    count: u16 = 0,
    write_pos: u32 = 0,
    table: []u16,
    entries: []Entry,
    bytes: []u8,
    xs: []f32,

    pub fn init(gpa: std.mem.Allocator) std.mem.Allocator.Error!ParaCache {
        const table = try gpa.alloc(u16, PARA_TABLE_SLOTS);
        errdefer gpa.free(table);
        const entries = try gpa.alloc(Entry, PARA_SLOTS);
        errdefer gpa.free(entries);
        const bytes = try gpa.alloc(u8, PARA_BYTES_MAX);
        errdefer gpa.free(bytes);
        const xs = try gpa.alloc(f32, PARA_BYTES_MAX);
        @memset(table, PARA_EMPTY);
        return .{
            .table = table,
            .entries = entries,
            .bytes = bytes,
            .xs = xs,
        };
    }

    pub fn deinit(cache: *ParaCache, gpa: std.mem.Allocator) void {
        gpa.free(cache.xs);
        gpa.free(cache.bytes);
        gpa.free(cache.entries);
        gpa.free(cache.table);
        cache.* = undefined;
    }

    pub fn clear(cache: *ParaCache) void {
        @memset(cache.table, PARA_EMPTY);
        cache.head = 0;
        cache.tail = 0;
        cache.count = 0;
        cache.write_pos = 0;
    }

    pub const AdvancesResult = struct {
        xs: ?[]const f32,
        evicted: bool = false,
        outcome: ParaOutcome,
    };

    /// Returns cached per-byte cumulative advances for `text` (shaping once on miss).
    /// Returns `null` when `text` is empty or exceeds `PARA_SHAPE_MAX`.
    pub fn advances(
        cache: *ParaCache,
        state: *const paint.MeasureState,
        fonts: *const font.Fonts,
        label: metrics.LabelType,
        text: []const u8,
        scale: paint.Scale,
    ) AdvancesResult {
        if (cache.generation != state.generation or
            cache.density != scale.density or
            cache.ui != scale.ui)
        {
            cache.clear();
            cache.generation = state.generation;
            cache.density = scale.density;
            cache.ui = scale.ui;
        }
        if (text.len == 0 or text.len > PARA_SHAPE_MAX) {
            return .{ .xs = null, .outcome = .bypass };
        }

        const seed = (@as(u64, @backingInt(label.role)) << 8) | @backingInt(label.style);
        const hash = std.hash.Wyhash.hash(seed, text);
        const tag: u32 = @truncate(hash >> 32);
        const home: usize = @intCast(hash & PARA_TABLE_MASK);
        const text_len: u16 = @intCast(text.len);

        var idx = home;
        while (true) {
            const slot = cache.table[idx];
            if (slot == PARA_EMPTY) break;
            const entry = &cache.entries[slot];
            if (entry.len == text_len and entry.hash == tag and
                std.meta.eql(entry.label, label) and
                std.mem.eql(u8, cache.bytes[entry.offset..][0..entry.len], text))
            {
                return .{
                    .xs = cache.xs[entry.offset..][0..entry.len],
                    .outcome = .hit,
                };
            }
            idx = (idx + 1) & PARA_TABLE_MASK;
        }

        const len_u32: u32 = @intCast(text.len);
        var evicted = false;
        if (cache.count == PARA_SLOTS) {
            cache.evict_head();
            evicted = true;
        }
        if (cache.write_pos + len_u32 > PARA_BYTES_MAX) {
            while (cache.count > 0 and cache.entries[cache.head].offset >= cache.write_pos) {
                cache.evict_head();
                evicted = true;
            }
            cache.write_pos = 0;
        }
        const offset = cache.write_pos;
        const end = offset + len_u32;
        while (cache.count > 0 and
            cache.entries[cache.head].offset >= offset and
            cache.entries[cache.head].offset < end)
        {
            cache.evict_head();
            evicted = true;
        }

        const slot = cache.tail;
        cache.tail = (slot + 1) & @as(u16, PARA_SLOTS - 1);
        cache.count += 1;
        cache.write_pos = end;

        @memcpy(cache.bytes[offset..][0..text.len], text);
        const xs_slice = cache.xs[offset..][0..text.len];
        paint.shape_advances(fonts, label, text, scale, xs_slice);
        cache.entries[slot] = .{
            .home = @intCast(home),
            .len = text_len,
            .hash = tag,
            .offset = offset,
            .label = label,
        };
        cache.insert_into_table(home, slot);
        return .{
            .xs = xs_slice,
            .evicted = evicted,
            .outcome = .miss,
        };
    }

    /// Supply the window's MeasureState after its frame update. A resize alone retains entries.
    pub fn fit_from(
        cache: *ParaCache,
        state: *const paint.MeasureState,
        fonts: *const font.Fonts,
        label: metrics.LabelType,
        text: []const u8,
        from_byte: usize,
        max_width: f32,
        scale: paint.Scale,
    ) ParaResult {
        if (text.len == 0 or from_byte >= text.len or max_width < 0) {
            return .{ .fit = .{ .len = 0, .width = 0 }, .outcome = .bypass };
        }
        if (text.len > PARA_SHAPE_MAX) {
            return .{
                .fit = paint.fit_from_uncached(fonts, label, text, from_byte, max_width, scale),
                .outcome = .bypass,
            };
        }
        const adv = cache.advances(state, fonts, label, text, scale);
        const xs_slice = adv.xs orelse return .{
            .fit = paint.fit_from_uncached(fonts, label, text, from_byte, max_width, scale),
            .outcome = .bypass,
        };
        return .{
            .fit = fit_from_xs(text, xs_slice, from_byte, max_width),
            .evicted = adv.evicted,
            .outcome = adv.outcome,
        };
    }

    fn evict_head(cache: *ParaCache) void {
        std.debug.assert(cache.count > 0);
        const slot = cache.head;
        cache.remove_from_table(slot);
        cache.head = (slot + 1) & @as(u16, PARA_SLOTS - 1);
        cache.count -= 1;
    }

    fn insert_into_table(cache: *ParaCache, home: usize, slot: u16) void {
        var idx = home;
        while (cache.table[idx] != PARA_EMPTY) {
            idx = (idx + 1) & PARA_TABLE_MASK;
        }
        cache.table[idx] = slot;
    }

    fn remove_from_table(cache: *ParaCache, slot: u16) void {
        var hole: usize = cache.entries[slot].home;
        while (cache.table[hole] != slot) {
            hole = (hole + 1) & PARA_TABLE_MASK;
        }
        var scan = (hole + 1) & PARA_TABLE_MASK;
        while (cache.table[scan] != PARA_EMPTY) {
            const entry = cache.table[scan];
            const entry_home: usize = cache.entries[entry].home;
            const hole_dist = (hole -% entry_home) & PARA_TABLE_MASK;
            const scan_dist = (scan -% entry_home) & PARA_TABLE_MASK;
            if (hole_dist < scan_dist) {
                cache.table[hole] = entry;
                hole = scan;
            }
            scan = (scan + 1) & PARA_TABLE_MASK;
        }
        cache.table[hole] = PARA_EMPTY;
    }
};

fn fit_from_xs(
    text: []const u8,
    xs: []const f32,
    from_byte: usize,
    max_width: f32,
) ymui.context.FitResult {
    std.debug.assert(xs.len == text.len);
    if (from_byte >= text.len or max_width < 0) return .{ .len = 0, .width = 0 };
    const x0: f32 = if (from_byte == 0) 0 else xs[from_byte - 1];
    const total_w = xs[text.len - 1] - x0;
    if (total_w <= max_width) {
        return .{ .len = text.len - from_byte, .width = @max(0, total_w) };
    }
    var best_len: usize = 0;
    var best_w: f32 = 0;
    var i: usize = from_byte;
    while (i < text.len) {
        _, const step = font.decode(text[i..]);
        const next_i = i + step;
        const w = xs[next_i - 1] - x0;
        if (w > max_width) break;
        best_len = next_i - from_byte;
        best_w = @max(0, w);
        i = next_i;
    }
    return .{ .len = best_len, .width = best_w };
}
