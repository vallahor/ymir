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
    set: std.StaticBitSet(256) = .empty,

    /// Builds a `ByteSet` from `set`. Returns `.on = false` when the set is empty or too dense
    /// (`> max_density` bytes, where skipping rarely helps).
    pub fn init(set: std.StaticBitSet(256), max_density: usize) ByteSet {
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

fn fill_ranges(set: std.StaticBitSet(256), lo: *[RANGES_MAX]u8, width: *[RANGES_MAX]u8) ?u8 {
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

fn fill_bytes(set: std.StaticBitSet(256), out: *[BYTES_MAX]u8) u8 {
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

/// SIMD multi-literal prefilter for up to `LITERALS_MAX` non-empty needles (exact or ASCII
/// case-insensitive). Uses a SIMD `ByteSet` on all candidate first bytes plus a per-byte bitmask
/// to verify only the needles that start with the matched byte.
pub const MultiLiteral = struct {
    enabled: bool = false,
    ignore_case: bool = false,
    count: u8 = 0,
    min_len: usize = 0,
    needles: [LITERALS_MAX][]const u8 = @splat(""),
    first_set: ByteSet = .{},
    by_first: [256]u16 = @splat(0),

    /// Builds a `MultiLiteral` over `literals`. Caller retains ownership of the slice bytes.
    pub fn init(literals: []const []const u8, ignore_case: bool) MultiLiteral {
        if (literals.len == 0 or literals.len > LITERALS_MAX) return .{};
        var ml: MultiLiteral = .{
            .enabled = true,
            .ignore_case = ignore_case,
            .count = @intCast(literals.len),
            .min_len = std.math.maxInt(usize),
        };
        var first_bits: std.StaticBitSet(256) = .empty;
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

    /// Returns the leftmost index `>= from` in `hay` where any needle matches, or `null`.
    pub fn find(ml: *const MultiLiteral, hay: []const u8, from: usize) ?usize {
        if (!ml.enabled or hay.len < ml.min_len) return null;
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
    var sets: [6]std.StaticBitSet(256) = @splat(.empty);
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
