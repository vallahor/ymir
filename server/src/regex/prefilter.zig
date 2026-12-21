//! SIMD byte-set and multi-literal (Teddy-style) prefilters for the regex engine and grep.
//! Every fast path has a scalar fallback and is verified to return the exact same leftmost index.
const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

const ENDIAN = builtin.cpu.arch.endian();
const VECTOR_LANES = std.simd.suggestVectorLength(u8) orelse 0;
/// Vector lane masks map bit k to lane k (little-endian targets only).
const USE_VECTORS = VECTOR_LANES >= 8 and ENDIAN == .little;
const Lanes = @Vector(@max(VECTOR_LANES, 1), u8);
const LaneMask = @Int(.unsigned, @max(VECTOR_LANES, 1));

pub const RANGES_MAX = 4;
pub const BYTES_MAX = 16;
pub const SKIP_BYTES_MAX = 192;
pub const LITERALS_MAX = 16;
pub const BIG_LITERALS_MAX = 512;

/// Compiled first-byte prefilter over an arbitrary subset of `0..255`.
/// Selects the fastest exact strategy at compile time: single scalar, 1..4 SIMD ranges,
/// 2..16 SIMD byte splats, negated 1..4 ranges / 1..16 bytes, or scalar bitset fallback.
pub const ByteSet = struct {
    pub const Mode = enum(u8) {
        none,
        single,
        ranges,
        bytes,
        neg_ranges,
        neg_bytes,
        bitset,
    };

    on: bool = false,
    mode: Mode = .none,
    count: u8 = 0,
    /// Number of positive contiguous runs when `<= RANGES_MAX` (else 0); preserved for golden parity.
    ranges: u8 = 0,
    single_byte: u8 = 0,
    ranges_lo: [RANGES_MAX]u8 = @splat(0),
    ranges_width: [RANGES_MAX]u8 = @splat(0),
    neg_lo: [RANGES_MAX]u8 = @splat(0),
    neg_width: [RANGES_MAX]u8 = @splat(0),
    bytes: [BYTES_MAX]u8 = @splat(0),
    set: std.bit_set.Static(256) = .empty,

    /// Builds a `ByteSet` from `set`. Returns `.on = false` when the set is empty or too dense
    /// (`> max_density` bytes, where skipping rarely helps).
    pub fn init(set: std.bit_set.Static(256), max_density: usize) ByteSet {
        const n = set.count();
        if (n == 0 or n > max_density) return .{};
        var bs: ByteSet = .{ .on = true, .set = set };
        const pos_runs = fill_ranges(set, &bs.ranges_lo, &bs.ranges_width);
        bs.ranges = pos_runs orelse 0;
        if (n == 1) {
            bs.mode = .single;
            bs.single_byte = @intCast(set.findFirstSet().?);
            bs.count = 1;
            return bs;
        }
        if (pos_runs) |runs| {
            bs.mode = .ranges;
            bs.count = runs;
            return bs;
        }
        if (n <= BYTES_MAX) {
            bs.mode = .bytes;
            bs.count = fill_bytes(set, &bs.bytes);
            return bs;
        }
        var comp = set;
        comp.toggleAll();
        const cn = comp.count();
        if (fill_ranges(comp, &bs.neg_lo, &bs.neg_width)) |runs| {
            bs.mode = .neg_ranges;
            bs.count = runs;
            return bs;
        }
        if (cn > 0 and cn <= BYTES_MAX) {
            bs.mode = .neg_bytes;
            bs.count = fill_bytes(comp, &bs.bytes);
            return bs;
        }
        bs.mode = .bitset;
        return bs;
    }

    /// Returns the first index `>= from` whose byte is in the set, or `null`.
    pub fn find(bs: *const ByteSet, hay: []const u8, from: usize) ?usize {
        if (!bs.on or from >= hay.len) return null;
        if (bs.mode == .single) return std.mem.findScalarPos(u8, hay, from, bs.single_byte);
        var i = from;
        if (USE_VECTORS) {
            switch (bs.mode) {
                .ranges => {
                    const n: usize = bs.count;
                    // bounded: i grows by VECTOR_LANES each pass
                    while (i + VECTOR_LANES <= hay.len) : (i += VECTOR_LANES) {
                        const block: Lanes = hay[i..][0..VECTOR_LANES].*;
                        var mask: LaneMask = 0;
                        for (bs.ranges_lo[0..n], bs.ranges_width[0..n]) |lo, width| {
                            const off = block -% @as(Lanes, @splat(lo));
                            mask |= @bitCast(off <= @as(Lanes, @splat(width)));
                        }
                        if (mask != 0) return i + @ctz(mask);
                    }
                },
                .bytes => {
                    const n: usize = bs.count;
                    while (i + VECTOR_LANES <= hay.len) : (i += VECTOR_LANES) {
                        const block: Lanes = hay[i..][0..VECTOR_LANES].*;
                        var mask: LaneMask = 0;
                        for (bs.bytes[0..n]) |b| {
                            mask |= @bitCast(block == @as(Lanes, @splat(b)));
                        }
                        if (mask != 0) return i + @ctz(mask);
                    }
                },
                .neg_ranges => {
                    const n: usize = bs.count;
                    while (i + VECTOR_LANES <= hay.len) : (i += VECTOR_LANES) {
                        const block: Lanes = hay[i..][0..VECTOR_LANES].*;
                        var excluded: LaneMask = 0;
                        for (bs.neg_lo[0..n], bs.neg_width[0..n]) |lo, width| {
                            const off = block -% @as(Lanes, @splat(lo));
                            excluded |= @bitCast(off <= @as(Lanes, @splat(width)));
                        }
                        const mask = ~excluded;
                        if (mask != 0) return i + @ctz(mask);
                    }
                },
                .neg_bytes => {
                    const n: usize = bs.count;
                    while (i + VECTOR_LANES <= hay.len) : (i += VECTOR_LANES) {
                        const block: Lanes = hay[i..][0..VECTOR_LANES].*;
                        var excluded: LaneMask = 0;
                        for (bs.bytes[0..n]) |b| {
                            excluded |= @bitCast(block == @as(Lanes, @splat(b)));
                        }
                        const mask = ~excluded;
                        if (mask != 0) return i + @ctz(mask);
                    }
                },
                .bitset, .single, .none => {},
            }
        }
        return bs.find_scalar(hay, i);
    }

    pub fn find_scalar(bs: *const ByteSet, hay: []const u8, from: usize) ?usize {
        if (!bs.on or from >= hay.len) return null;
        var i = from;
        while (i < hay.len) : (i += 1) {
            if (bs.set.isSet(hay[i])) return i;
        }
        return null;
    }
};

fn fill_ranges(set: std.bit_set.Static(256), lo: *[RANGES_MAX]u8, width: *[RANGES_MAX]u8) ?u8 {
    var runs: usize = 0;
    var x: usize = 0;
    // bounded: x advances strictly toward 256
    while (x < 0x100) {
        if (!set.isSet(x)) {
            x += 1;
            continue;
        }
        var end = x;
        while (end + 1 < 0x100 and set.isSet(end + 1)) end += 1;
        if (runs < RANGES_MAX) {
            lo[runs] = @intCast(x);
            width[runs] = @intCast(end - x);
        }
        runs += 1;
        x = end + 1;
    }
    if (runs == 0 or runs > RANGES_MAX) return null;
    return @intCast(runs);
}

fn fill_bytes(set: std.bit_set.Static(256), out: *[BYTES_MAX]u8) u8 {
    var n: usize = 0;
    for (0..0x100) |x| {
        if (set.isSet(x)) {
            assert(n < BYTES_MAX);
            out[n] = @intCast(x);
            n += 1;
        }
    }
    return @intCast(n);
}

/// 2-byte bloom + CSR bucket prefilter for 17..`BIG_LITERALS_MAX` needles.
pub const BigMulti = struct {
    ignore_case: bool,
    use_pair: bool,
    min_len: usize,
    first_set: ByteSet,
    pair_bits: [64]u64,
    bucket_start: [257]u16,
    needles: []const []const u8,

    inline fn norm(b: u8, ignore_case: bool) u8 {
        return if (ignore_case) std.ascii.toLower(b) else b;
    }

    inline fn pair_hash(b0: u8, b1: u8, ignore_case: bool) u12 {
        const x: u16 = norm(b0, ignore_case);
        const y: u16 = norm(b1, ignore_case);
        return @truncate((x *% 131) ^ (y *% 17) ^ (x >> 3));
    }

    pub fn init(
        arena: std.mem.Allocator,
        literals: []const []const u8,
        ignore_case: bool,
    ) std.mem.Allocator.Error!?[]const BigMulti {
        if (literals.len == 0 or literals.len > BIG_LITERALS_MAX) return null;
        var min_len: usize = std.math.maxInt(usize);
        for (literals) |lit| {
            if (lit.len == 0) return null;
            if (lit.len < min_len) min_len = lit.len;
        }
        const use_pair = min_len >= 2;
        var counts: [256]u16 = @splat(0);
        var pair_bits: [64]u64 = @splat(0);
        var first_bits: std.bit_set.Static(256) = .empty;
        for (literals) |lit| {
            const b0 = lit[0];
            if (ignore_case) {
                first_bits.set(std.ascii.toLower(b0));
                first_bits.set(std.ascii.toUpper(b0));
            } else {
                first_bits.set(b0);
            }
            if (use_pair) {
                const h = pair_hash(lit[0], lit[1], ignore_case);
                pair_bits[h >> 6] |= @as(u64, 1) << @as(u6, @truncate(h));
                counts[h & 255] += 1;
            } else {
                counts[norm(b0, ignore_case)] += 1;
            }
        }
        var bucket_start: [257]u16 = undefined;
        var total: u16 = 0;
        for (0..256) |b| {
            bucket_start[b] = total;
            total += counts[b];
        }
        bucket_start[256] = total;
        const ordered = try arena.alloc([]const u8, literals.len);
        var write_pos: [256]u16 = bucket_start[0..256].*;
        for (literals) |lit| {
            const bucket: usize = if (use_pair)
                pair_hash(lit[0], lit[1], ignore_case) & 255
            else
                norm(lit[0], ignore_case);
            ordered[write_pos[bucket]] = lit;
            write_pos[bucket] += 1;
        }
        const out = try arena.alloc(BigMulti, 1);
        out[0] = .{
            .ignore_case = ignore_case,
            .use_pair = use_pair,
            .min_len = min_len,
            .first_set = ByteSet.init(first_bits, SKIP_BYTES_MAX),
            .pair_bits = pair_bits,
            .bucket_start = bucket_start,
            .needles = ordered,
        };
        return out;
    }

    pub fn find(bm: *const BigMulti, hay: []const u8, from: usize) ?usize {
        if (hay.len < bm.min_len) return null;
        const limit = hay.len - bm.min_len + 1;
        if (from >= limit) return null;
        if (!bm.use_pair) {
            if (bm.first_set.on) {
                var i = from;
                // bounded: i advances strictly each iteration
                while (bm.first_set.find(hay[0..limit], i)) |at| {
                    if (bm.match_bucket(hay, at, norm(hay[at], bm.ignore_case))) return at;
                    i = at + 1;
                }
                return null;
            }
            for (from..limit) |at| {
                if (bm.match_bucket(hay, at, norm(hay[at], bm.ignore_case))) return at;
            }
            return null;
        }
        if (bm.first_set.on and bm.first_set.count <= BYTES_MAX) {
            var i = from;
            // bounded: i advances strictly each iteration
            while (bm.first_set.find(hay[0..limit], i)) |at| {
                const h = pair_hash(hay[at], hay[at + 1], bm.ignore_case);
                if (((bm.pair_bits[h >> 6] >> @as(u6, @truncate(h))) & 1) != 0) {
                    if (bm.match_bucket(hay, at, h & 255)) return at;
                }
                i = at + 1;
            }
            return null;
        }
        if (bm.ignore_case) {
            for (from..limit) |at| {
                const h = pair_hash(hay[at], hay[at + 1], true);
                if (((bm.pair_bits[h >> 6] >> @as(u6, @truncate(h))) & 1) == 0) continue;
                if (bm.match_bucket(hay, at, h & 255)) return at;
            }
        } else {
            for (from..limit) |at| {
                const h = pair_hash(hay[at], hay[at + 1], false);
                if (((bm.pair_bits[h >> 6] >> @as(u6, @truncate(h))) & 1) == 0) continue;
                if (bm.match_bucket(hay, at, h & 255)) return at;
            }
        }
        return null;
    }

    inline fn match_bucket(bm: *const BigMulti, hay: []const u8, at: usize, bucket: usize) bool {
        const start = bm.bucket_start[bucket];
        const end = bm.bucket_start[bucket + 1];
        for (bm.needles[start..end]) |needle| {
            if (at + needle.len <= hay.len) {
                const matched = if (bm.ignore_case)
                    std.ascii.eqlIgnoreCase(hay[at .. at + needle.len], needle)
                else
                    std.mem.eql(u8, hay[at .. at + needle.len], needle);
                if (matched) return true;
            }
        }
        return false;
    }
};

/// SIMD multi-literal prefilter for up to `LITERALS_MAX` inline needles (zero alloc) or up to
/// `BIG_LITERALS_MAX` needles via `init_alloc` (2-byte bloom + CSR buckets).
pub const MultiLiteral = struct {
    enabled: bool = false,
    ignore_case: bool = false,
    count: u8 = 0,
    min_len: usize = 0,
    needles: [LITERALS_MAX][]const u8 = @splat(""),
    first_set: ByteSet = .{},
    by_first: [256]u16 = @splat(0),
    big: []const BigMulti = &.{},

    /// Builds a zero-alloc `MultiLiteral` for up to `LITERALS_MAX` needles.
    pub fn init(literals: []const []const u8, ignore_case: bool) MultiLiteral {
        if (literals.len == 0 or literals.len > LITERALS_MAX) return .{};
        var ml: MultiLiteral = .{
            .enabled = true,
            .ignore_case = ignore_case,
            .count = @intCast(literals.len),
            .min_len = std.math.maxInt(usize),
        };
        var first_bits: std.bit_set.Static(256) = .empty;
        for (literals, 0..) |lit, idx| {
            if (lit.len == 0) return .{};
            ml.needles[idx] = lit;
            if (lit.len < ml.min_len) ml.min_len = lit.len;
            const bit = @as(u16, 1) << @intCast(idx);
            const b0 = lit[0];
            if (ignore_case) {
                const lo = std.ascii.toLower(b0);
                const hi = std.ascii.toUpper(b0);
                first_bits.set(lo);
                first_bits.set(hi);
                ml.by_first[lo] |= bit;
                ml.by_first[hi] |= bit;
            } else {
                first_bits.set(b0);
                ml.by_first[b0] |= bit;
            }
        }
        ml.first_set = ByteSet.init(first_bits, SKIP_BYTES_MAX);
        if (!ml.first_set.on) return .{};
        return ml;
    }

    /// Builds a `MultiLiteral` for up to `BIG_LITERALS_MAX` needles (inline for `<= LITERALS_MAX`).
    pub fn init_alloc(
        arena: std.mem.Allocator,
        literals: []const []const u8,
        ignore_case: bool,
    ) std.mem.Allocator.Error!MultiLiteral {
        if (literals.len == 0 or literals.len > BIG_LITERALS_MAX) return .{};
        if (literals.len <= LITERALS_MAX) return init(literals, ignore_case);
        const bm = (try BigMulti.init(arena, literals, ignore_case)) orelse return .{};
        return .{
            .enabled = true,
            .ignore_case = ignore_case,
            .min_len = bm[0].min_len,
            .big = bm,
        };
    }

    /// Returns the leftmost index `>= from` in `hay` where any needle matches, or `null`.
    pub fn find(ml: *const MultiLiteral, hay: []const u8, from: usize) ?usize {
        if (!ml.enabled or hay.len < ml.min_len) return null;
        if (ml.big.len == 1) return ml.big[0].find(hay, from);
        const limit = hay.len - ml.min_len + 1;
        if (from >= limit) return null;
        var i = from;
        // bounded: i advances strictly each iteration
        while (ml.first_set.find(hay[0..limit], i)) |at| {
            var bits = ml.by_first[hay[at]];
            while (bits != 0) : (bits &= bits - 1) {
                const idx: usize = @ctz(bits);
                const needle = ml.needles[idx];
                if (at + needle.len <= hay.len) {
                    const matched = if (ml.ignore_case)
                        std.ascii.eqlIgnoreCase(hay[at + 1 .. at + needle.len], needle[1..])
                    else
                        std.mem.eql(u8, hay[at + 1 .. at + needle.len], needle[1..]);
                    if (matched) return at;
                }
            }
            i = at + 1;
        }
        return null;
    }

    pub fn contains_any(ml: *const MultiLiteral, hay: []const u8) bool {
        return ml.find(hay, 0) != null;
    }
};

const testing = std.testing;

test "prefilter: ByteSet SIMD matches scalar across all modes" {
    var prng: std.Random.DefaultPrng = .init(0xbeef_1337);
    const rng = prng.random();
    var hay: [137]u8 = undefined;
    rng.bytes(&hay);

    // 1. single, 2. ranges (digits), 3. bytes (case-insensitive vowels: 10 isolated bytes),
    // 4. neg_ranges (complement of 4 disjoint ranges), 5. neg_bytes (negated vowels), 6. bitset
    var sets: [6]std.bit_set.Static(256) = @splat(.empty);
    sets[0].set('q');
    sets[1].setRangeValue(.{ .start = '0', .end = '9' + 1 }, true);
    for ("aeiouAEIOU") |c| sets[2].set(c);
    sets[3].setRangeValue(.{ .start = 0, .end = 256 }, true);
    sets[3].setRangeValue(.{ .start = '0', .end = '9' + 1 }, false);
    sets[3].setRangeValue(.{ .start = 'A', .end = 'Z' + 1 }, false);
    sets[3].setRangeValue(.{ .start = 'a', .end = 'z' + 1 }, false);
    sets[3].setRangeValue(.{ .start = 0x80, .end = 0x90 }, false);
    sets[4].setRangeValue(.{ .start = 0, .end = 256 }, true);
    for ("aeiouAEIOU") |c| sets[4].unset(c);
    for (0..64) |k| sets[5].set(k * 3);

    const expected_modes = [_]ByteSet.Mode{
        .single,
        .ranges,
        .bytes,
        .neg_ranges,
        .neg_bytes,
        .bitset,
    };
    for (sets, expected_modes) |s, mode| {
        const bs = ByteSet.init(s, 255);
        try testing.expectEqual(mode, bs.mode);
        for (0..hay.len + 1) |from| {
            try testing.expectEqual(bs.find_scalar(&hay, from), bs.find(&hay, from));
        }
    }
}

test "prefilter: MultiLiteral finds leftmost needle in exact and ignore-case modes" {
    const needles = [_][]const u8{ "alpha", "beta", "gamma", "delta", "foo", "bar" };
    const ml = MultiLiteral.init(&needles, false);
    try testing.expect(ml.enabled);
    const s = "zzzzzzzzzzzzzzzzzz bar and alpha then gamma";
    try testing.expectEqual(@as(?usize, 19), ml.find(s, 0));
    try testing.expectEqual(@as(?usize, 27), ml.find(s, 20));
    try testing.expectEqual(@as(?usize, 38), ml.find(s, 28));
    try testing.expectEqual(@as(?usize, null), ml.find(s, 39));

    const ml_ci = MultiLiteral.init(&needles, true);
    try testing.expect(ml_ci.enabled);
    const s2 = "xxxxxxxxxxxxxxxxxx GAMMA and BeTa";
    try testing.expectEqual(@as(?usize, 19), ml_ci.find(s2, 0));
    try testing.expectEqual(@as(?usize, 29), ml_ci.find(s2, 20));
    try testing.expect(ml_ci.contains_any(s2));
    try testing.expect(!ml_ci.contains_any("no matches anywhere here at all 1234567890"));
}
test "prefilter: BigMulti matches scalar reference across 64 needles on seeded random input" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var needles: [64][]const u8 = undefined;
    for (0..64) |i| {
        needles[i] = try std.fmt.allocPrint(arena, "sym_{c}_{d:0>2}", .{ @as(u8, 'a' + @as(u8, @intCast(i % 26))), i });
    }
    const ml_exact = try MultiLiteral.init_alloc(arena, &needles, false);
    const ml_ci = try MultiLiteral.init_alloc(arena, &needles, true);
    try testing.expect(ml_exact.enabled and ml_exact.big.len == 1);
    try testing.expect(ml_ci.enabled and ml_ci.big.len == 1);

    var prng: std.Random.DefaultPrng = .init(0x51a7_cafe);
    const rng = prng.random();
    var hay_buf: std.ArrayList(u8) = .empty;
    for (0..400) |_| try hay_buf.append(arena, 'a' + rng.intRangeLessThan(u8, 0, 26));
    try hay_buf.appendSlice(arena, " SYM_Z_51 and sym_a_00 tail");
    const hay = hay_buf.items;

    for ([_]struct { ml: MultiLiteral, ic: bool }{
        .{ .ml = ml_exact, .ic = false },
        .{ .ml = ml_ci, .ic = true },
    }) |case| {
        var from: usize = 0;
        while (from <= hay.len) : (from += 1) {
            var expected: ?usize = null;
            for (from..hay.len) |pos| {
                for (&needles) |n| {
                    if (pos + n.len <= hay.len) {
                        const hit = if (case.ic)
                            std.ascii.eqlIgnoreCase(hay[pos .. pos + n.len], n)
                        else
                            std.mem.eql(u8, hay[pos .. pos + n.len], n);
                        if (hit) {
                            expected = pos;
                            break;
                        }
                    }
                }
                if (expected != null) break;
            }
            try testing.expectEqual(expected, case.ml.find(hay, from));
        }
    }
}
