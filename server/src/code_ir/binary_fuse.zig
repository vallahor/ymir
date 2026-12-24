//! A Binary Fuse filter with 8-bit fingerprints over the name hashes of one file (Graf and
//! Lemire, "Binary Fuse Filters: Fast and Smaller Than Xor Filters", 2022). It answers "maybe"
//! or "no" for a name with no false negative and about 0.4% false positives. A set of at most
//! `SMALL_SET_MAX` keys is kept as an exact sorted list instead; a set that does not build in
//! `SEED_ATTEMPTS_MAX` seeds is kept as "always maybe", so a lookup never misses.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;

pub const SMALL_SET_MAX: u32 = 16;
pub const SEED_ATTEMPTS_MAX: u32 = 8;
pub const KEYS_MAX: u32 = 1 << 24;
pub const HEADER_BYTES: u32 = 32;
const ARITY: u32 = 3;
const SEGMENT_LENGTH_MAX: u32 = 262_144;

pub const Kind = enum(u32) {
    /// No key: every lookup is "no".
    empty = 0,
    /// The low 32 bits of each key, sorted.
    small = 1,
    fuse = 2,
    /// The filter did not build: every lookup is "maybe".
    always_maybe = 3,
};

/// The first `HEADER_BYTES` of a serialized filter.
pub const Header = extern struct {
    kind: u32,
    count: u32,
    seed: u64 = 0,
    segment_length: u32 = 0,
    segment_count_length: u32 = 0,
    array_length: u32 = 0,
    reserved: u32 = 0,
};

comptime {
    assert(@sizeOf(Header) == HEADER_BYTES);
}

pub fn hash_key(bytes: []const u8) u64 {
    return std.hash.Wyhash.hash(0, bytes);
}

/// Appends the filter of `keys` to `out`. Sorts `keys` and drops duplicates in place.
pub fn build(gpa: Allocator, keys: []u64, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(out.items.len % 8 == 0);
    std.sort.pdq(u64, keys, {}, std.sort.asc(u64));
    const unique = dedupe(keys);
    if (unique.len == 0) {
        return append_header(gpa, out, .{ .kind = @backingInt(Kind.empty), .count = 0 });
    }
    if (unique.len > KEYS_MAX) return append_always_maybe(gpa, out, unique.len);
    if (unique.len <= SMALL_SET_MAX) {
        var low: [SMALL_SET_MAX]u32 = undefined;
        for (unique, 0..) |key, i| low[i] = @truncate(key);
        const small = low[0..unique.len];
        std.sort.pdq(u32, small, {}, std.sort.asc(u32));
        try append_header(gpa, out, .{
            .kind = @backingInt(Kind.small),
            .count = @intCast(small.len),
        });
        try out.appendSlice(gpa, std.mem.sliceAsBytes(small));
        pad8(gpa, out) catch |err| return err;
        return;
    }
    var shape: Shape = .init(@intCast(unique.len));
    const fingerprints = try gpa.alloc(u8, shape.array_length);
    defer gpa.free(fingerprints);
    const seed = populate(gpa, unique, &shape, fingerprints) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoSeed => return append_always_maybe(gpa, out, unique.len),
    };
    try append_header(gpa, out, .{
        .kind = @backingInt(Kind.fuse),
        .count = @intCast(unique.len),
        .seed = seed,
        .segment_length = shape.segment_length,
        .segment_count_length = shape.segment_count_length,
        .array_length = shape.array_length,
    });
    try out.appendSlice(gpa, fingerprints);
    try pad8(gpa, out);
}

/// "No" only when the key was not in the set.
pub fn maybe_contains(filter: []const u8, key: u64) bool {
    if (filter.len < HEADER_BYTES) return true;
    const header = read_header(filter);
    const kind = std.enums.fromInt(Kind, header.kind) orelse return true;
    switch (kind) {
        .empty => return false,
        .always_maybe => return true,
        .small => {
            const low: u32 = @truncate(key);
            var index: u32 = 0;
            while (index < header.count) : (index += 1) {
                const at = HEADER_BYTES + index * 4;
                if (std.mem.readInt(u32, filter[at..][0..4], .little) == low) return true;
            }
            return false;
        },
        .fuse => {
            const shape: Shape = .of_header(header);
            const fingerprints = filter[HEADER_BYTES..][0..shape.array_length];
            const hash = mix_split(key, header.seed);
            var f: u8 = @truncate(fingerprint(hash));
            const h = shape.hash_batch(hash);
            f ^= fingerprints[h[0]] ^ fingerprints[h[1]] ^ fingerprints[h[2]];
            return f == 0;
        },
    }
}

pub const ValidateError = error{InvalidFilter};

/// Checks the shape of an untrusted filter, so `maybe_contains` reads only inside it.
pub fn validate(filter: []const u8) ValidateError!void {
    if (filter.len < HEADER_BYTES) return error.InvalidFilter;
    if (filter.len % 8 != 0) return error.InvalidFilter;
    const header = read_header(filter);
    const kind = std.enums.fromInt(Kind, header.kind) orelse return error.InvalidFilter;
    const body: u64 = filter.len - HEADER_BYTES;
    switch (kind) {
        .empty, .always_maybe => if (body != 0) return error.InvalidFilter,
        .small => {
            if (header.count == 0 or header.count > SMALL_SET_MAX) return error.InvalidFilter;
            if (body != std.mem.alignForward(u64, @as(u64, header.count) * 4, 8)) {
                return error.InvalidFilter;
            }
        },
        .fuse => {
            if (header.count <= SMALL_SET_MAX) return error.InvalidFilter;
            if (header.count > KEYS_MAX) return error.InvalidFilter;
            const expected: Shape = .init(header.count);
            if (header.segment_length != expected.segment_length) return error.InvalidFilter;
            if (header.segment_count_length != expected.segment_count_length) {
                return error.InvalidFilter;
            }
            if (header.array_length != expected.array_length) return error.InvalidFilter;
            const body_expected = std.mem.alignForward(u64, header.array_length, 8);
            if (body != body_expected) return error.InvalidFilter;
        },
    }
}

fn read_header(filter: []const u8) Header {
    var header: Header = undefined;
    @memcpy(std.mem.asBytes(&header), filter[0..HEADER_BYTES]);
    return header;
}

fn append_header(gpa: Allocator, out: *std.ArrayList(u8), header: Header) Allocator.Error!void {
    try out.appendSlice(gpa, std.mem.asBytes(&header));
}

fn append_always_maybe(gpa: Allocator, out: *std.ArrayList(u8), count: usize) Allocator.Error!void {
    const clamped: u32 = @intCast(@min(count, std.math.maxInt(u32)));
    try append_header(gpa, out, .{ .kind = @backingInt(Kind.always_maybe), .count = clamped });
}

fn pad8(gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    const padded = std.mem.alignForward(usize, out.items.len, 8);
    try out.appendNTimes(gpa, 0, padded - out.items.len);
}

fn dedupe(keys: []u64) []u64 {
    if (keys.len == 0) return keys;
    var write: usize = 1;
    for (keys[1..]) |key| {
        if (key == keys[write - 1]) continue;
        keys[write] = key;
        write += 1;
    }
    return keys[0..write];
}

/// The sizes of the fingerprint array for a key count (the paper's 3-wise layout).
const Shape = struct {
    segment_length: u32,
    segment_length_mask: u32,
    segment_count: u32,
    segment_count_length: u32,
    array_length: u32,

    fn init(size: u32) Shape {
        assert(size > 1);
        const size_f: f64 = @floatFromInt(size);
        const exponent = @floor(@log(size_f) / @log(3.33) + 2.25);
        var segment_length: u32 = @as(u32, 1) << @intFromFloat(@max(exponent, 0));
        segment_length = @min(segment_length, SEGMENT_LENGTH_MAX);
        const factor = @max(1.125, 0.875 + 0.25 * @log(1_000_000.0) / @log(size_f));
        const capacity: u32 = @intFromFloat(@round(size_f * factor));
        const segments_ceil = @divFloor(capacity + segment_length - 1, segment_length);
        const initial_segments = segments_ceil -| (ARITY - 1);
        var array_length = (initial_segments + ARITY - 1) * segment_length;
        var segment_count = @divFloor(array_length + segment_length - 1, segment_length);
        segment_count = if (segment_count <= ARITY - 1) 1 else segment_count - (ARITY - 1);
        array_length = (segment_count + ARITY - 1) * segment_length;
        return .{
            .segment_length = segment_length,
            .segment_length_mask = segment_length - 1,
            .segment_count = segment_count,
            .segment_count_length = segment_count * segment_length,
            .array_length = array_length,
        };
    }

    fn of_header(header: Header) Shape {
        return .{
            .segment_length = header.segment_length,
            .segment_length_mask = header.segment_length - 1,
            .segment_count = @divExact(header.segment_count_length, header.segment_length),
            .segment_count_length = header.segment_count_length,
            .array_length = header.array_length,
        };
    }

    fn hash_index(shape: Shape, index: u32, hash: u64) u32 {
        var h: u64 = mulhi(hash, shape.segment_count_length);
        h += @as(u64, index) * shape.segment_length;
        const hh = hash & ((@as(u64, 1) << 36) - 1);
        const shift: u6 = @intCast(36 - 18 * index);
        h ^= (hh >> shift) & shape.segment_length_mask;
        return @intCast(h);
    }

    fn hash_batch(shape: Shape, hash: u64) [3]u32 {
        return .{ shape.hash_index(0, hash), shape.hash_index(1, hash), shape.hash_index(2, hash) };
    }
};

fn mulhi(a: u64, b: u64) u64 {
    return @truncate((@as(u128, a) * b) >> 64);
}

fn murmur64(input: u64) u64 {
    var h = input;
    h ^= h >> 33;
    h *%= 0xff51afd7ed558ccd;
    h ^= h >> 33;
    h *%= 0xc4ceb9fe1a85ec53;
    h ^= h >> 33;
    return h;
}

/// The build marks a free slot with hash 0, so no key may hash to 0: 0 becomes 1 in the build
/// and in the probe alike.
fn mix_split(key: u64, seed: u64) u64 {
    const hash = murmur64(key +% seed);
    return if (hash == 0) 1 else hash;
}

fn fingerprint(hash: u64) u64 {
    return hash ^ (hash >> 32);
}

fn splitmix64(state: *u64) u64 {
    state.* +%= 0x9E3779B97F4A7C15;
    var z = state.*;
    z = (z ^ (z >> 30)) *% 0xBF58476D1CE4E5B9;
    z = (z ^ (z >> 27)) *% 0x94D049BB133111EB;
    return z ^ (z >> 31);
}

fn mod3(x: u8) u8 {
    return if (x > 2) x - 3 else x;
}

/// Fills `fingerprints`; returns the seed, or `error.NoSeed` after `SEED_ATTEMPTS_MAX` seeds.
fn populate(
    gpa: Allocator,
    keys: []const u64,
    shape: *const Shape,
    fingerprints: []u8,
) (Allocator.Error || error{NoSeed})!u64 {
    const size: u32 = @intCast(keys.len);
    const array_length = shape.array_length;
    assert(fingerprints.len == array_length);
    @memset(fingerprints, 0);
    const reverse_order = try gpa.alloc(u64, size + 1);
    defer gpa.free(reverse_order);
    const reverse_h = try gpa.alloc(u8, size);
    defer gpa.free(reverse_h);
    const alone = try gpa.alloc(u32, array_length);
    defer gpa.free(alone);
    const t2count = try gpa.alloc(u8, array_length);
    defer gpa.free(t2count);
    const t2hash = try gpa.alloc(u64, array_length);
    defer gpa.free(t2hash);
    var block_bits: u5 = 1;
    while ((@as(u32, 1) << block_bits) < shape.segment_count) block_bits += 1;
    const block: u32 = @as(u32, 1) << block_bits;
    const start_pos = try gpa.alloc(u32, block);
    defer gpa.free(start_pos);

    var rng: u64 = 0x726b2b9d438b9d4d;
    var seed = splitmix64(&rng);
    var duplicates: u32 = 0;
    var attempt: u32 = 0;
    var stack_size: u32 = 0;
    while (true) : (attempt += 1) {
        if (attempt >= SEED_ATTEMPTS_MAX) return error.NoSeed;
        @memset(reverse_order, 0);
        reverse_order[size] = 1;
        @memset(t2count, 0);
        @memset(t2hash, 0);
        for (start_pos, 0..) |*pos, i| pos.* = @intCast((@as(u64, i) * size) >> block_bits);
        const mask_block = block - 1;
        for (keys) |key| {
            const hash = mix_split(key, seed);
            var segment_index: u32 = @intCast(hash >> @intCast(@as(u7, 64) - block_bits));
            while (reverse_order[start_pos[segment_index]] != 0) {
                segment_index = (segment_index + 1) & mask_block;
            }
            reverse_order[start_pos[segment_index]] = hash;
            start_pos[segment_index] += 1;
        }
        var failed = false;
        duplicates = 0;
        for (reverse_order[0..size]) |hash| {
            const h = shape.hash_batch(hash);
            t2count[h[0]] +%= 4;
            t2hash[h[0]] ^= hash;
            t2count[h[1]] +%= 4;
            t2count[h[1]] ^= 1;
            t2hash[h[1]] ^= hash;
            t2count[h[2]] +%= 4;
            t2hash[h[2]] ^= hash;
            t2count[h[2]] ^= 2;
            if ((t2hash[h[0]] & t2hash[h[1]] & t2hash[h[2]]) == 0) {
                const dup = (t2hash[h[0]] == 0 and t2count[h[0]] == 8) or
                    (t2hash[h[1]] == 0 and t2count[h[1]] == 8) or
                    (t2hash[h[2]] == 0 and t2count[h[2]] == 8);
                if (dup) {
                    duplicates += 1;
                    t2count[h[0]] -%= 4;
                    t2hash[h[0]] ^= hash;
                    t2count[h[1]] -%= 4;
                    t2count[h[1]] ^= 1;
                    t2hash[h[1]] ^= hash;
                    t2count[h[2]] -%= 4;
                    t2count[h[2]] ^= 2;
                    t2hash[h[2]] ^= hash;
                }
            }
            if (t2count[h[0]] < 4 or t2count[h[1]] < 4 or t2count[h[2]] < 4) failed = true;
        }
        if (failed) {
            seed = splitmix64(&rng);
            continue;
        }
        var queue_size: u32 = 0;
        for (0..array_length) |i| {
            alone[queue_size] = @intCast(i);
            if ((t2count[i] >> 2) == 1) queue_size += 1;
        }
        stack_size = 0;
        while (queue_size > 0) {
            queue_size -= 1;
            const index = alone[queue_size];
            if ((t2count[index] >> 2) != 1) continue;
            const hash = t2hash[index];
            const found: u8 = t2count[index] & 3;
            reverse_h[stack_size] = found;
            reverse_order[stack_size] = hash;
            stack_size += 1;
            const h = shape.hash_batch(hash);
            const h012 = [5]u32{ h[0], h[1], h[2], h[0], h[1] };
            const other1 = h012[found + 1];
            alone[queue_size] = other1;
            if ((t2count[other1] >> 2) == 2) queue_size += 1;
            t2count[other1] -%= 4;
            t2count[other1] ^= mod3(found + 1);
            t2hash[other1] ^= hash;
            const other2 = h012[found + 2];
            alone[queue_size] = other2;
            if ((t2count[other2] >> 2) == 2) queue_size += 1;
            t2count[other2] -%= 4;
            t2count[other2] ^= mod3(found + 2);
            t2hash[other2] ^= hash;
        }
        if (stack_size + duplicates == size) break;
        seed = splitmix64(&rng);
    }
    var i: u32 = stack_size;
    while (i > 0) {
        i -= 1;
        const hash = reverse_order[i];
        const xor2: u8 = @truncate(fingerprint(hash));
        const found = reverse_h[i];
        const h = shape.hash_batch(hash);
        const h012 = [5]u32{ h[0], h[1], h[2], h[0], h[1] };
        const other = fingerprints[h012[found + 1]] ^ fingerprints[h012[found + 2]];
        fingerprints[h012[found]] = xor2 ^ other;
    }
    return seed;
}
