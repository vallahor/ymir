//! One window's exact text run sizes, in logical pixels. No glyphs or atlas state.
const std = @import("std");
const metrics = @import("ymui").metrics;
const font = @import("font.zig");
const paint = @import("paint.zig");

// Fixed-capacity open-addressing cache with FIFO ring eviction and backward-shift deletion.
// Holds up to SLOTS distinct runs with zero collisions/thrashing and zero heap allocations.
pub const SLOTS = 1024;
const TABLE_SLOTS = 2048;
const TABLE_MASK: usize = TABLE_SLOTS - 1;
pub const RUN_BYTES_MAX = 256;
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
            cache.table = @splat(EMPTY_SLOT);
            cache.lengths = @splat(EMPTY);
            cache.next_victim = 0;
            cache.generation = state.generation;
        }
        if (text.len > RUN_BYTES_MAX) return .{
            .size = paint.measure_label(fonts, label, text, scale),
            .outcome = .bypass,
        };

        const seed = @as(u64, @backingInt(label.role)) << 8 | @backingInt(label.style);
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
