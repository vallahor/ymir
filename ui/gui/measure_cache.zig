//! One window's exact text run sizes, in logical pixels. No glyphs or atlas state.
const std = @import("std");
const metrics = @import("ymui").metrics;
const font = @import("gui").font;
const paint = @import("gui").paint;

// Short runs dominate the observed layout callbacks. Bound memory and miss cost even
// when a stream supplies a different line on every frame.
pub const SLOTS = 64;
pub const RUN_BYTES_MAX = 64;
const EMPTY = RUN_BYTES_MAX + 1;

pub const Result = struct {
    size: metrics.Size,
    evicted: bool = false,
    outcome: enum { hit, miss, bypass },
};

pub const Cache = struct {
    generation: u32 = 0,
    lengths: [SLOTS]u8 = @splat(EMPTY),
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
            cache.lengths = @splat(EMPTY);
            cache.generation = state.generation;
        }
        if (text.len > RUN_BYTES_MAX) return .{
            .size = paint.measure_label(fonts, label, text, scale),
            .outcome = .bypass,
        };

        const seed = @as(u64, @backingInt(label.role)) << 2 | @backingInt(label.style);
        const slot = std.hash.Wyhash.hash(seed, text) % SLOTS;
        if (cache.lengths[slot] == text.len and std.meta.eql(cache.labels[slot], label) and
            std.mem.eql(u8, cache.bytes[slot][0..text.len], text))
            return .{ .size = cache.sizes[slot], .outcome = .hit };

        const size = paint.measure_label(fonts, label, text, scale);
        const evicted = cache.lengths[slot] != EMPTY;
        @memcpy(cache.bytes[slot][0..text.len], text);
        cache.labels[slot] = label;
        cache.sizes[slot] = size;
        cache.lengths[slot] = @intCast(text.len);
        return .{ .size = size, .outcome = .miss, .evicted = evicted };
    }
};
