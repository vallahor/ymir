//! Pre-allocated phase-aligned SoA LayoutStore, FixedPools, Layer 1 MeasureCache,
//! Layer 2 NodeCache, ScopeTable, and SolverScratch.
//! Steady-state frame methods take NO `std.mem.Allocator` (0 allocations/frame).
//! Pure L2: imports only `std` and `style.zig`.

const std = @import("std");
const st = @import("style.zig");

pub const LayoutEnv = st.LayoutEnv;
pub const Style = st.Style;
pub const HotStyle = st.HotStyle;
pub const BoxCold = st.BoxCold;
pub const GridCold = st.GridCold;
pub const OverflowSizes = st.OverflowSizes;
pub const DecodedStyle = st.DecodedStyle;
pub const ColdIndex = st.ColdIndex;
pub const GridIndex = st.GridIndex;
pub const OverflowIndex = st.OverflowIndex;

pub const INITIAL_WORK_STACK_CAP: usize = 256;
pub const MAX_WORK_STACK_CAP: usize = 4096;

pub const StoreError = error{
    CapacityExceeded,
};

pub const SlotId = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub inline fn idx(self: SlotId) usize {
        return @backingInt(self);
    }

    pub inline fn from_u32(v: u32) SlotId {
        return @fromBackingInt(@intCast(v));
    }
};

/// 8-byte hot topology and dirty flags (8 nodes per 64-byte cache line).
pub const SlotMeta = extern struct {
    child_start: u32 = 0,
    /// Bits 0..26: child_len; Bit 27: HAS_ESCAPING_OOF; Bit 28: HAS_MEASURE;
    /// Bit 29: DIRTY; Bit 30: MUTATED_THIS_FRAME; Bit 31: DISPLAY_NONE.
    len_and_flags: u32 = 0,

    pub const LEN_MASK: u32 = 0x03FF_FFFF;
    pub const FLAG_DESCENDANT_DIRTY: u32 = 1 << 26;
    pub const FLAG_ESCAPING_OOF: u32 = 1 << 27;
    pub const FLAG_HAS_MEASURE: u32 = 1 << 28;
    pub const FLAG_DIRTY: u32 = 1 << 29;
    pub const FLAG_MUTATED: u32 = 1 << 30;
    pub const FLAG_DISPLAY_NONE: u32 = 1 << 31;
    pub inline fn child_len(self: SlotMeta) u32 {
        return self.len_and_flags & LEN_MASK;
    }

    pub inline fn set_child_len(self: *SlotMeta, n: u32) void {
        std.debug.assert(n <= LEN_MASK);
        self.len_and_flags = (self.len_and_flags & ~LEN_MASK) | n;
    }

    pub inline fn has_flag(self: SlotMeta, flag: u32) bool {
        return (self.len_and_flags & flag) != 0;
    }

    pub inline fn set_flag(self: *SlotMeta, flag: u32, on: bool) void {
        if (on) {
            self.len_and_flags |= flag;
        } else {
            self.len_and_flags &= ~flag;
        }
    }

    pub inline fn is_dirty(self: SlotMeta) bool {
        return self.has_flag(FLAG_DIRTY);
    }

    pub inline fn has_descendant_dirty(self: SlotMeta) bool {
        return self.has_flag(FLAG_DESCENDANT_DIRTY);
    }

    pub inline fn is_mutated(self: SlotMeta) bool {
        return self.has_flag(FLAG_MUTATED);
    }

    pub inline fn is_display_none(self: SlotMeta) bool {
        return self.has_flag(FLAG_DISPLAY_NONE);
    }

    pub inline fn has_measure(self: SlotMeta) bool {
        return self.has_flag(FLAG_HAS_MEASURE);
    }

    pub inline fn has_escaping_oof(self: SlotMeta) bool {
        return self.has_flag(FLAG_ESCAPING_OOF);
    }
};

comptime {
    std.debug.assert(@sizeOf(SlotMeta) == 8);
}

/// 32-byte hot resolved geometry (2 nodes per 64-byte cache line).
pub const BoxRect = extern struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
    /// [left, top, right, bottom] = padding + border (in layout units).
    inset: [4]f32 = .{ 0, 0, 0, 0 },

    pub fn contains(box: BoxRect, px: f32, py: f32) bool {
        std.debug.assert(box.width >= 0);
        std.debug.assert(box.height >= 0);
        return px >= box.x and px < box.x + box.width and
            py >= box.y and py < box.y + box.height;
    }
};

comptime {
    std.debug.assert(@sizeOf(BoxRect) == 32);
}

/// 16-byte auxiliary output (read only for scroll containers, baseline, and snapping).
pub const BoxExtra = extern struct {
    content_width: f32 = 0,
    content_height: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    flags: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(BoxExtra) == 16);
}

// --- Solver I/O & Leaf Measure Contract ---

pub const RunMode = enum(u1) { compute_size, perform_layout };

pub const AvailableSpace = union(enum(u2)) {
    definite: f32,
    min_content,
    max_content,

    pub fn into_option(self: AvailableSpace) ?f32 {
        return switch (self) {
            .definite => |v| v,
            .min_content, .max_content => null,
        };
    }

    pub fn sub_or_zero(self: AvailableSpace, delta: f32) AvailableSpace {
        return switch (self) {
            .definite => |v| .{ .definite = @max(0, v - delta) },
            .min_content => .min_content,
            .max_content => .max_content,
        };
    }
};

/// Definite sizing constraints passed to Layer 3 subtree cache keys (docs/design/levi.md §5.3).
pub const Constraints = struct {
    avail_width: AvailableSpace = .max_content,
    avail_height: AvailableSpace = .max_content,
    known_width: ?f32 = null,
    known_height: ?f32 = null,

    pub fn eql(a: Constraints, b: Constraints) bool {
        return avail_eql(a.avail_width, b.avail_width) and
            avail_eql(a.avail_height, b.avail_height) and
            opt_f32_eql(a.known_width, b.known_width) and
            opt_f32_eql(a.known_height, b.known_height);
    }

    fn avail_eql(a: AvailableSpace, b: AvailableSpace) bool {
        return switch (a) {
            .min_content => b == .min_content,
            .max_content => b == .max_content,
            .definite => |va| switch (b) {
                .definite => |vb| canonical_f32_bits(va) == canonical_f32_bits(vb),
                else => false,
            },
        };
    }

    fn opt_f32_eql(a: ?f32, b: ?f32) bool {
        if (a) |va| {
            const vb = b orelse return false;
            return canonical_f32_bits(va) == canonical_f32_bits(vb);
        }
        return b == null;
    }
    inline fn canonical_f32_bits(v: f32) u32 {
        return if (v == 0.0) 0 else @bitCast(v);
    }
};

pub const LayoutInput = struct {
    known_width: ?f32 = null,
    known_height: ?f32 = null,
    parent_width: ?f32 = null,
    parent_height: ?f32 = null,
    avail_width: AvailableSpace = .max_content,
    avail_height: AvailableSpace = .max_content,
    run_mode: RunMode = .perform_layout,
};

pub const LayoutOutput = struct {
    width: f32 = 0,
    height: f32 = 0,
    content_width: f32 = 0,
    content_height: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
};

pub const MeasureKey = extern struct {
    id: u64 = 0,
    content_version: u64 = 0,
    font_key: u32 = 0,
    _pad: u32 = 0,

    pub fn is_active(self: MeasureKey) bool {
        return self.id != 0 or self.content_version != 0 or self.font_key != 0;
    }

    pub fn eql(a: MeasureKey, b: MeasureKey) bool {
        return a.id == b.id and a.content_version == b.content_version and
            a.font_key == b.font_key;
    }
};

comptime {
    std.debug.assert(@sizeOf(MeasureKey) == 24);
}

pub const MeasureRequest = struct {
    key: MeasureKey,
    known_width: ?f32,
    known_height: ?f32,
    avail_width: AvailableSpace,
    avail_height: AvailableSpace,
    run_mode: RunMode,
};

pub const MeasureInput = MeasureRequest;

pub const MeasureResult = extern struct {
    width: f32 = 0,
    height: f32 = 0,
    min_content_width: f32 = 0,
    max_content_width: f32 = 0,
    /// Distance from content-box top to first text baseline; NaN when non-textual.
    first_baseline: f32 = std.math.nan(f32),
};

comptime {
    std.debug.assert(@sizeOf(MeasureResult) == 20);
}

pub const MeasureFn = *const fn (ptr: *anyopaque, req: MeasureRequest) MeasureResult;

pub const MeasureCtx = struct {
    ptr: *anyopaque,
    measure_fn: MeasureFn,

    pub inline fn call(self: MeasureCtx, req: MeasureRequest) MeasureResult {
        return self.measure_fn(self.ptr, req);
    }
};

// --- FixedPool: Pre-Allocated Pool with LIFO Freelist (0 allocs/frame) ---

pub fn FixedPool(comptime T: type) type {
    return struct {
        items: []T,
        free_list: []u32,
        next_fresh: u32 = 0,
        free_len: u32 = 0,

        pub fn init(gpa: std.mem.Allocator, cap: u32) std.mem.Allocator.Error!@This() {
            const items = try gpa.alloc(T, cap);
            errdefer gpa.free(items);
            const free_list = try gpa.alloc(u32, cap);
            return .{ .items = items, .free_list = free_list };
        }

        pub fn deinit(self: *@This(), gpa: std.mem.Allocator) void {
            gpa.free(self.items);
            gpa.free(self.free_list);
            self.* = undefined;
        }

        pub fn acquire(self: *@This()) StoreError!u32 {
            if (self.free_len > 0) {
                self.free_len -= 1;
                return self.free_list[self.free_len];
            }
            if (self.next_fresh >= self.items.len) return error.CapacityExceeded;
            const id = self.next_fresh;
            self.next_fresh += 1;
            return id;
        }

        pub fn release(self: *@This(), id: u32) void {
            std.debug.assert(id < self.next_fresh);
            std.debug.assert(self.free_len < self.free_list.len);
            self.free_list[self.free_len] = id;
            self.free_len += 1;
        }

        pub fn reset(self: *@This()) void {
            self.next_fresh = 0;
            self.free_len = 0;
        }

        pub fn active_count(self: *const @This()) u32 {
            return self.next_fresh - self.free_len;
        }

        pub fn memory_bytes(self: *const @This()) usize {
            return self.items.len * @sizeOf(T) + self.free_list.len * @sizeOf(u32);
        }
    };
}

// --- Layer 1: Keyed Measure Cache ---

pub const MeasureCacheKey = extern struct {
    id: u64 = 0,
    content_version: u64 = 0,
    known_width_bits: u32 = 0,
    known_height_bits: u32 = 0,
    avail_width_bits: u32 = 0,
    font_key: u32 = 0,
    scale_bits: u32 = 0,
    avail_kind_flags: u32 = 0,

    pub fn make(req: MeasureRequest, scale_factor: f32) MeasureCacheKey {
        const kw_bits: u32 = if (req.known_width) |v| f32_canon_bits(v) else 0;
        const kh_bits: u32 = if (req.known_height) |v| f32_canon_bits(v) else 0;
        const aw_bits: u32 = switch (req.avail_width) {
            .definite => |v| f32_canon_bits(v),
            .min_content, .max_content => 0,
        };
        const aw_tag: u32 = @backingInt(req.avail_width);
        const ah_tag: u32 = @backingInt(req.avail_height);
        const kw_flag: u32 = if (req.known_width != null) 1 else 0;
        const kh_flag: u32 = if (req.known_height != null) 1 else 0;
        const rm_flag: u32 = @backingInt(req.run_mode);
        const flags: u32 = 1 | (kw_flag << 1) | (kh_flag << 2) |
            (aw_tag << 3) | (ah_tag << 5) | (rm_flag << 7);
        return .{
            .id = req.key.id,
            .content_version = req.key.content_version,
            .known_width_bits = kw_bits,
            .known_height_bits = kh_bits,
            .avail_width_bits = aw_bits,
            .font_key = req.key.font_key,
            .scale_bits = f32_canon_bits(scale_factor),
            .avail_kind_flags = flags,
        };
    }

    pub fn hash(self: MeasureCacheKey) u64 {
        return std.hash.Wyhash.hash(0, std.mem.asBytes(&self));
    }

    pub fn eql(a: MeasureCacheKey, b: MeasureCacheKey) bool {
        return a.id == b.id and
            a.content_version == b.content_version and
            a.known_width_bits == b.known_width_bits and
            a.known_height_bits == b.known_height_bits and
            a.avail_width_bits == b.avail_width_bits and
            a.font_key == b.font_key and
            a.scale_bits == b.scale_bits and
            a.avail_kind_flags == b.avail_kind_flags;
    }
};

comptime {
    std.debug.assert(@sizeOf(MeasureCacheKey) == 40);
}

pub inline fn f32_canon_bits(v: f32) u32 {
    if (v == 0) return 0;
    return @bitCast(v);
}

pub const MeasureCache = struct {
    keys: []MeasureCacheKey,
    vals: []MeasureResult,
    index: []u16,
    mask: usize,
    ring_head: u32 = 0,
    count: u32 = 0,
    hits: u64 = 0,
    misses: u64 = 0,

    const EMPTY: u16 = std.math.maxInt(u16);

    pub fn init(gpa: std.mem.Allocator, cap_pow2: u16) std.mem.Allocator.Error!MeasureCache {
        std.debug.assert(cap_pow2 > 0 and std.math.isPowerOfTwo(cap_pow2));
        std.debug.assert(cap_pow2 < EMPTY);
        const table_len: usize = @as(usize, cap_pow2) * 2;
        const keys = try gpa.alloc(MeasureCacheKey, cap_pow2);
        errdefer gpa.free(keys);
        const vals = try gpa.alloc(MeasureResult, cap_pow2);
        errdefer gpa.free(vals);
        const index = try gpa.alloc(u16, table_len);
        @memset(index, EMPTY);
        return .{
            .keys = keys,
            .vals = vals,
            .index = index,
            .mask = table_len - 1,
        };
    }

    pub fn deinit(self: *MeasureCache, gpa: std.mem.Allocator) void {
        gpa.free(self.keys);
        gpa.free(self.vals);
        gpa.free(self.index);
        self.* = undefined;
    }

    pub fn clear(self: *MeasureCache) void {
        @memset(self.index, EMPTY);
        self.ring_head = 0;
        self.count = 0;
    }

    pub fn lookup(self: *MeasureCache, key: MeasureCacheKey) ?MeasureResult {
        if (self.count == 0) {
            self.misses += 1;
            return null;
        }
        const h = key.hash();
        var pos: usize = @intCast(h & self.mask);
        while (true) {
            const slot = self.index[pos];
            if (slot == EMPTY) {
                self.misses += 1;
                return null;
            }
            if (self.keys[slot].eql(key)) {
                self.hits += 1;
                return self.vals[slot];
            }
            pos = (pos + 1) & self.mask;
        }
    }

    pub fn insert(self: *MeasureCache, key: MeasureCacheKey, val: MeasureResult) void {
        const cap: u32 = @intCast(self.keys.len);
        const ring_slot: u16 = @intCast(self.ring_head);
        if (self.count == cap) {
            self.remove_entry(ring_slot);
        } else {
            self.count += 1;
        }
        self.keys[ring_slot] = key;
        self.vals[ring_slot] = val;
        self.ring_head = (self.ring_head + 1) & (cap - 1);

        var pos: usize = @intCast(key.hash() & self.mask);
        while (self.index[pos] != EMPTY) {
            pos = (pos + 1) & self.mask;
        }
        self.index[pos] = ring_slot;
    }

    fn remove_entry(self: *MeasureCache, target_slot: u16) void {
        const old_key = self.keys[target_slot];
        var pos: usize = @intCast(old_key.hash() & self.mask);
        while (true) {
            const cur = self.index[pos];
            if (cur == EMPTY) return;
            if (cur == target_slot) break;
            pos = (pos + 1) & self.mask;
        }
        // Backward-shift deletion preserving linear-probe invariants.
        var hole = pos;
        var scan = (pos + 1) & self.mask;
        while (true) {
            const next_slot = self.index[scan];
            if (next_slot == EMPTY) {
                self.index[hole] = EMPTY;
                return;
            }
            const home: usize = @intCast(self.keys[next_slot].hash() & self.mask);
            const dist_scan = (scan -% home) & self.mask;
            const dist_hole = (hole -% home) & self.mask;
            if (dist_hole < dist_scan) {
                self.index[hole] = next_slot;
                hole = scan;
            }
            scan = (scan + 1) & self.mask;
        }
    }

    pub fn memory_bytes(self: *const MeasureCache) usize {
        return self.keys.len * @sizeOf(MeasureCacheKey) +
            self.vals.len * @sizeOf(MeasureResult) +
            self.index.len * @sizeOf(u16);
    }
};

// --- Layer 2: Per-Node Layout Cache (56 bytes inline + overflow pool) ---

pub const CacheBucketKey = extern struct {
    known_w_bits: u32 = 0,
    known_h_bits: u32 = 0,
    avail_w_bits: u32 = 0,
    avail_h_bits: u32 = 0,
    parent_w_bits: u32 = 0,
    parent_h_bits: u32 = 0,
    flags: u32 = 0,

    pub fn make(input: LayoutInput) CacheBucketKey {
        const aw_bits: u32 = switch (input.avail_width) {
            .definite => |v| f32_canon_bits(v),
            .min_content, .max_content => 0,
        };
        const ah_bits: u32 = switch (input.avail_height) {
            .definite => |v| f32_canon_bits(v),
            .min_content, .max_content => 0,
        };
        const kw_f: u32 = if (input.known_width != null) 1 else 0;
        const kh_f: u32 = if (input.known_height != null) 1 else 0;
        const pw_f: u32 = if (input.parent_width != null) 1 else 0;
        const ph_f: u32 = if (input.parent_height != null) 1 else 0;
        const aw_t: u32 = @backingInt(input.avail_width);
        const ah_t: u32 = @backingInt(input.avail_height);
        const rm_f: u32 = @backingInt(input.run_mode);
        const flags: u32 = 1 | (kw_f << 1) | (kh_f << 2) | (pw_f << 3) | (ph_f << 4) |
            (aw_t << 5) | (ah_t << 7) | (rm_f << 9);
        return .{
            .known_w_bits = if (input.known_width) |v| f32_canon_bits(v) else 0,
            .known_h_bits = if (input.known_height) |v| f32_canon_bits(v) else 0,
            .avail_w_bits = aw_bits,
            .avail_h_bits = ah_bits,
            .parent_w_bits = if (input.parent_width) |v| f32_canon_bits(v) else 0,
            .parent_h_bits = if (input.parent_height) |v| f32_canon_bits(v) else 0,
            .flags = flags,
        };
    }

    pub fn eql(a: CacheBucketKey, b: CacheBucketKey) bool {
        return a.known_w_bits == b.known_w_bits and
            a.known_h_bits == b.known_h_bits and
            a.avail_w_bits == b.avail_w_bits and
            a.avail_h_bits == b.avail_h_bits and
            a.parent_w_bits == b.parent_w_bits and
            a.parent_h_bits == b.parent_h_bits and
            a.flags == b.flags;
    }

    pub inline fn hash64(self: CacheBucketKey) u64 {
        const a: u64 = (@as(u64, self.known_w_bits) << 32) | self.known_h_bits;
        const b: u64 = (@as(u64, self.avail_w_bits) << 32) | self.avail_h_bits;
        const c: u64 = (@as(u64, self.parent_w_bits) << 32) | self.parent_h_bits;
        var h: u64 = 0x9e37_79b9_7f4a_7c15 ^ @as(u64, self.flags);
        h = (h ^ a) *% 0xbf58_476d_1ce4_e5b9;
        h = (h ^ (h >> 30) ^ b) *% 0x94d0_49bb_1331_11eb;
        h = (h ^ (h >> 27) ^ c) *% 0x9e37_79b9_7f4a_7c15;
        return h ^ (h >> 31);
    }
};

comptime {
    std.debug.assert(@sizeOf(CacheBucketKey) == 28);
}
pub const CompactEntry = extern struct {
    key_hash: u64 = 0,
    width: f32 = 0,
    height: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    flags: u32 = 0,
};

comptime {
    std.debug.assert(@sizeOf(CompactEntry) == 24);
}

/// 56-byte inline per-node layout cache: 1 final_layout entry + 1 inline measure entry +
/// optional overflow slab index for up to 8 additional measure buckets.
pub const NodeCache = extern struct {
    final_entry: CompactEntry = .{},
    m0: CompactEntry = .{},
    overflow_idx: u32 = NONE,
    _pad: u32 = 0,

    pub const NONE: u32 = std.math.maxInt(u32);
    pub const VALID: u32 = 1;
};

comptime {
    std.debug.assert(@sizeOf(NodeCache) == 56);
}

pub const CacheOverflowEntry = extern struct {
    key: CacheBucketKey = .{},
    width: f32 = 0,
    height: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    valid: u32 = 0,
};

pub const CacheOverflowSlab = extern struct {
    entries: [8]CacheOverflowEntry = @splat(.{}),
    next_evict: u8 = 0,
    _pad: [3]u8 = .{ 0, 0, 0 },
};

// --- ScopeTable: Id-path -> SlotId reuse across frames ---

pub const ScopeEntry = struct {
    id_path: u64 = 0,
    requested: u16 = 0,
    count: u16 = 0,
    inline_slots: [4]SlotId = .{ .none, .none, .none, .none },
    spill_start: u32 = 0,
    spill_cap: u16 = 0,
    active_idx: u32 = 0,
};

pub const ScopeTable = struct {
    entries: []ScopeEntry,
    occupied_bits: []u64,
    mask: usize,
    active_scopes: []u32,
    active_len: u32 = 0,
    spill_bufs: [2][]SlotId,
    spill_active: u1 = 0,
    spill_len: u32 = 0,

    pub inline fn is_occupied(self: *const ScopeTable, pos: usize) bool {
        return ((self.occupied_bits[pos >> 6] >> @as(u6, @truncate(pos))) & 1) != 0;
    }

    inline fn set_occupied(self: *ScopeTable, pos: usize, val: bool) void {
        const bit = @as(u64, 1) << @as(u6, @truncate(pos));
        if (val) {
            self.occupied_bits[pos >> 6] |= bit;
        } else {
            self.occupied_bits[pos >> 6] &= ~bit;
        }
    }

    pub fn init(gpa: std.mem.Allocator, slot_cap: u32) std.mem.Allocator.Error!ScopeTable {
        const min_cap = @max(@as(usize, 64), @as(usize, slot_cap) * 2);
        const cap_pow2 = std.math.ceilPowerOfTwo(usize, min_cap) catch
            return error.OutOfMemory;
        const entries = try gpa.alloc(ScopeEntry, cap_pow2);
        errdefer gpa.free(entries);
        const words = (cap_pow2 + 63) / 64;
        const occupied_bits = try gpa.alloc(u64, words);
        errdefer gpa.free(occupied_bits);
        const active_scopes = try gpa.alloc(u32, slot_cap);
        errdefer gpa.free(active_scopes);
        const spill_a = try gpa.alloc(SlotId, slot_cap);
        errdefer gpa.free(spill_a);
        const spill_b = try gpa.alloc(SlotId, slot_cap);
        @memset(occupied_bits, 0);
        return .{
            .entries = entries,
            .occupied_bits = occupied_bits,
            .mask = cap_pow2 - 1,
            .active_scopes = active_scopes,
            .spill_bufs = .{ spill_a, spill_b },
        };
    }

    pub fn deinit(self: *ScopeTable, gpa: std.mem.Allocator) void {
        gpa.free(self.entries);
        gpa.free(self.occupied_bits);
        gpa.free(self.active_scopes);
        gpa.free(self.spill_bufs[0]);
        gpa.free(self.spill_bufs[1]);
        self.* = undefined;
    }

    pub fn reset_frame_cursors(self: *ScopeTable) void {
        for (self.active_scopes[0..self.active_len]) |idx| {
            self.entries[idx].requested = 0;
        }
    }

    pub fn get_or_create(self: *ScopeTable, id_path: u64) StoreError!*ScopeEntry {
        const start: usize = @intCast(mix_u64(id_path) & self.mask);
        var pos = start;
        var probes: usize = 0;
        while (probes <= self.mask) : (probes += 1) {
            if (!self.is_occupied(pos)) {
                if (self.active_len >= self.active_scopes.len) return error.CapacityExceeded;
                const a_idx = self.active_len;
                const e = &self.entries[pos];
                e.* = .{ .id_path = id_path, .active_idx = a_idx };
                self.set_occupied(pos, true);
                self.active_scopes[a_idx] = @intCast(pos);
                self.active_len += 1;
                return e;
            }
            const e = &self.entries[pos];
            if (e.id_path == id_path) return e;
            pos = (pos + 1) & self.mask;
        }
        return error.CapacityExceeded;
    }

    /// Removes the occupied scope at `del_pos` via swap-remove from `active_scopes` and
    /// backward-shift deletion in `entries`, keeping all open-addressing probe chains intact.
    pub fn remove_at(self: *ScopeTable, del_pos: u32) void {
        const del_usize: usize = del_pos;
        std.debug.assert(self.is_occupied(del_usize));
        const a_idx = self.entries[del_usize].active_idx;
        self.active_len -= 1;
        if (a_idx < self.active_len) {
            const moved_pos = self.active_scopes[self.active_len];
            self.active_scopes[a_idx] = moved_pos;
            self.entries[moved_pos].active_idx = a_idx;
        }

        var hole: usize = del_usize;
        var cur: usize = (hole + 1) & self.mask;
        while (self.is_occupied(cur)) {
            const home: usize = @intCast(mix_u64(self.entries[cur].id_path) & self.mask);
            const dist_cur = (cur -% home) & self.mask;
            const dist_hole = (cur -% hole) & self.mask;
            if (dist_cur >= dist_hole) {
                self.entries[hole] = self.entries[cur];
                self.active_scopes[self.entries[hole].active_idx] = @intCast(hole);
                hole = cur;
            }
            cur = (cur + 1) & self.mask;
        }
        self.set_occupied(hole, false);
    }

    pub fn slot_at(self: *const ScopeTable, entry: *const ScopeEntry, ordinal: u16) SlotId {
        if (ordinal < 4) return entry.inline_slots[ordinal];
        return self.spill_bufs[self.spill_active][entry.spill_start + (ordinal - 4)];
    }

    fn compact_spills_for_grow(
        self: *ScopeTable,
        target: *ScopeEntry,
        desired_cap: u16,
    ) StoreError!void {
        const cur_buf = self.spill_bufs[self.spill_active];
        const next_active: u1 = self.spill_active ^ 1;
        const dst_buf = self.spill_bufs[next_active];

        // Pre-flight capacity check before mutating any entry so CapacityExceeded leaves
        // every live scope pointing at cur_buf intact.
        const target_live: u16 = if (target.count > 4) target.count - 4 else 0;
        var needed: u32 = @as(u32, target_live) + 1;
        for (self.active_scopes[0..self.active_len]) |entry_idx| {
            const e = &self.entries[entry_idx];
            if (e == target or e.count <= 4) continue;
            needed += @as(u32, e.count - 4);
        }
        if (needed > dst_buf.len) return error.CapacityExceeded;

        var dst: u32 = 0;
        for (self.active_scopes[0..self.active_len]) |entry_idx| {
            const e = &self.entries[entry_idx];
            if (e == target) continue;
            if (e.count <= 4) {
                e.spill_start = 0;
                e.spill_cap = 0;
                continue;
            }
            const live_spill: u16 = e.count - 4;
            @memcpy(
                dst_buf[dst .. dst + live_spill],
                cur_buf[e.spill_start .. e.spill_start + live_spill],
            );
            e.spill_start = dst;
            e.spill_cap = live_spill;
            dst += live_spill;
        }

        const remaining: u32 = @intCast(dst_buf.len - dst);
        std.debug.assert(remaining > target_live);
        const new_cap: u16 = @intCast(@min(@as(u32, desired_cap), remaining));
        if (target_live > 0) {
            @memcpy(
                dst_buf[dst .. dst + target_live],
                cur_buf[target.spill_start .. target.spill_start + target_live],
            );
        }
        target.spill_start = dst;
        target.spill_cap = new_cap;
        self.spill_active = next_active;
        self.spill_len = dst + new_cap;
    }

    pub fn push_slot(self: *ScopeTable, entry: *ScopeEntry, slot: SlotId) StoreError!void {
        if (entry.count == std.math.maxInt(u16)) return error.CapacityExceeded;
        const ord = entry.count;
        if (ord < 4) {
            entry.inline_slots[ord] = slot;
            entry.count += 1;
            return;
        }
        const spill_idx = ord - 4;
        if (spill_idx >= entry.spill_cap) {
            const desired_cap: u16 = if (entry.spill_cap == 0)
                8
            else
                @intCast(@min(@as(u32, entry.spill_cap) * 2, std.math.maxInt(u16)));
            const cur_buf = self.spill_bufs[self.spill_active];
            if (self.spill_len + desired_cap <= cur_buf.len) {
                const new_start = self.spill_len;
                self.spill_len += desired_cap;
                const live_spill: u16 = entry.count - 4;
                if (live_spill > 0) {
                    @memcpy(
                        cur_buf[new_start .. new_start + live_spill],
                        cur_buf[entry.spill_start .. entry.spill_start + live_spill],
                    );
                }
                entry.spill_start = new_start;
                entry.spill_cap = desired_cap;
            } else {
                try self.compact_spills_for_grow(entry, desired_cap);
            }
        }
        self.spill_bufs[self.spill_active][entry.spill_start + spill_idx] = slot;
        entry.count += 1;
    }

    pub fn memory_bytes(self: *const ScopeTable) usize {
        return self.entries.len * @sizeOf(ScopeEntry) +
            self.occupied_bits.len * @sizeOf(u64) +
            self.active_scopes.len * @sizeOf(u32) +
            (self.spill_bufs[0].len + self.spill_bufs[1].len) * @sizeOf(SlotId);
    }
};

inline fn mix_u64(x_in: u64) u64 {
    var x = x_in ^ 0x9e3779b97f4a7c15;
    x = (x ^ (x >> 30)) *% 0xbf58476d1ce4e5b9;
    x = (x ^ (x >> 27)) *% 0x94d049bb133111eb;
    return x ^ (x >> 31);
}

// --- Solver Scratch Data Structures (Explicit Iterative Stack, Zero Recursion) ---

pub const FlexItem = struct {
    slot: SlotId = .none,
    order: i16 = 0,
    align_self: st.AlignItems = .stretch,
    overflow_main: st.Overflow = .visible,
    overflow_cross: st.Overflow = .visible,
    main_auto_start: bool = false,
    main_auto_end: bool = false,
    cross_auto_start: bool = false,
    cross_auto_end: bool = false,
    cross_is_auto: bool = true,
    frozen: bool = false,
    needs_base_measure: bool = false,
    needs_min_content: bool = false,
    needs_cross_measure: bool = false,
    is_empty_leaf: bool = false,
    basis_is_min_content: bool = false,
    did_perform_in_base: bool = false,
    margin_main_start: f32 = 0,
    margin_main_end: f32 = 0,
    margin_cross_start: f32 = 0,
    margin_cross_end: f32 = 0,
    flex_grow: f32 = 0,
    flex_shrink: f32 = 1,
    flex_base_size: f32 = 0,
    hyp_main_size: f32 = 0,
    target_main_size: f32 = 0,
    min_main: f32 = 0,
    max_main: f32 = std.math.inf(f32),
    min_cross: f32 = 0,
    max_cross: f32 = std.math.inf(f32),
    definite_cross: ?f32 = null,
    hyp_cross_size: f32 = 0,
    target_cross_size: f32 = 0,
    main_inset: f32 = 0,
    cross_inset: f32 = 0,
    aspect_ratio: ?f32 = null,
    box_sizing: st.BoxSizing = .border_box,
    first_baseline: f32 = std.math.nan(f32),
    pos_x: f32 = 0,
    pos_y: f32 = 0,
};

pub const FlexLine = struct {
    start: u32 = 0,
    end: u32 = 0,
    cross_size: f32 = 0,
    cross_offset: f32 = 0,
    max_ascent: f32 = 0,
    max_descent: f32 = 0,
};

pub const OofPending = struct {
    slot: SlotId = .none,
    parent_offset_x: f32 = 0,
    parent_offset_y: f32 = 0,
    static_local_x: f32 = 0,
    static_local_y: f32 = 0,
    has_cb_override: bool = false,
    cb_x: f32 = 0,
    cb_y: f32 = 0,
    cb_w: f32 = 0,
    cb_h: f32 = 0,
};

pub const FlexStage = enum(u8) {
    measure_base,
    measure_min_content,
    measure_cross,
    perform_children,
};

pub const FlexState = struct {
    stage: FlexStage = .measure_base,
    item_cursor: u32 = 0,
    items_start: u32 = 0,
    items_end: u32 = 0,
    lines_start: u32 = 0,
    lines_end: u32 = 0,
    is_row: bool = true,
    is_reverse: bool = false,
    is_wrap: bool = false,
    is_wrap_reverse: bool = false,
    inset: [4]f32 = .{ 0, 0, 0, 0 },
    border: [4]f32 = .{ 0, 0, 0, 0 },
    gap_main: f32 = 0,
    gap_cross: f32 = 0,
    definite_main: ?f32 = null,
    definite_cross: ?f32 = null,
    min_main: f32 = 0,
    max_main: f32 = std.math.inf(f32),
    min_cross: f32 = 0,
    max_cross: f32 = std.math.inf(f32),
    avail_main: AvailableSpace = .max_content,
    avail_cross: AvailableSpace = .max_content,
    container_inner_main: f32 = 0,
    container_inner_cross: f32 = 0,
    final_w: f32 = 0,
    final_h: f32 = 0,
    content_w: f32 = 0,
    content_h: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    justify_content: st.JustifyContent = .flex_start,
    align_items: st.AlignItems = .stretch,
    align_content: st.AlignContent = .stretch,
    child_oof_base: u32 = 0,
    contain_size: bool = false,
    style_main_is_min: bool = false,
    style_main_is_max: bool = false,
    has_abs_children: bool = false,
};

pub const BlockStage = enum(u8) {
    measure_children,
    layout_children,
};

pub const BlockState = struct {
    stage: BlockStage = .layout_children,
    child_cursor: u32 = 0,
    inset: [4]f32 = .{ 0, 0, 0, 0 },
    border: [4]f32 = .{ 0, 0, 0, 0 },
    definite_w: ?f32 = null,
    definite_h: ?f32 = null,
    min_w: f32 = 0,
    max_w: f32 = std.math.inf(f32),
    min_h: f32 = 0,
    max_h: f32 = std.math.inf(f32),
    avail_inner_w: AvailableSpace = .max_content,
    avail_inner_h: AvailableSpace = .max_content,
    resolved_inner_w: f32 = 0,
    inner_w_definite: bool = false,
    cursor_y: f32 = 0,
    prev_margin_bottom: f32 = 0,
    has_prev_flow: bool = false,
    max_child_w: f32 = 0,
    content_w: f32 = 0,
    content_h: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    pending_x: f32 = 0,
    pending_y: f32 = 0,
    pending_margin_bottom: f32 = 0,
    pending_margin_l: f32 = 0,
    pending_margin_r: f32 = 0,
    pending_auto_l: bool = false,
    pending_auto_r: bool = false,
    pending_overflow_x: st.Overflow = .visible,
    pending_overflow_y: st.Overflow = .visible,
    child_oof_base: u32 = 0,
    contain_size: bool = false,
};

pub const OofStage = enum(u8) {
    next_item,
    measure_item,
    layout_item,
};

pub const OofState = struct {
    stage: OofStage = .next_item,
    cursor: u32 = 0,
    oof_end: u32 = 0,
    cb_x: f32 = 0,
    cb_y: f32 = 0,
    cb_w: f32 = 0,
    cb_h: f32 = 0,
    resolved_x: f32 = 0,
    resolved_y: f32 = 0,
    resolved_w: ?f32 = null,
    resolved_h: ?f32 = null,
    own_output: LayoutOutput = .{},
};

pub const GridStage = enum(u8) {
    measure_col_min,
    measure_col_max,
    measure_row_min,
    measure_row_max,
    layout_items,
};

pub const GridSolvedTrack = struct {
    spec: st.GridTrack = .{},
    base_size: f32 = 0,
    growth_limit: f32 = std.math.inf(f32),
    planned_increase: f32 = 0,
    item_incurred_increase: f32 = 0,
    infinitely_growable: bool = false,
    is_auto_fit: bool = false,
    has_items: bool = false,
    collapsed: bool = false,
    inflexible: bool = false,
    offset: f32 = 0,
    size: f32 = 0,
};

pub const GridItem = struct {
    slot: SlotId = .none,
    order: i16 = 0,
    col_start: u16 = 0,
    col_end: u16 = 1,
    row_start: u16 = 0,
    row_end: u16 = 1,
    raw_col: st.GridLine = .{},
    raw_row: st.GridLine = .{},
    justify_self: st.AlignItems = .stretch,
    align_self: st.AlignItems = .stretch,
    margin_left: f32 = 0,
    margin_right: f32 = 0,
    margin_top: f32 = 0,
    margin_bottom: f32 = 0,
    margin_auto_l: bool = false,
    margin_auto_r: bool = false,
    margin_auto_t: bool = false,
    margin_auto_b: bool = false,
    overflow_x: st.Overflow = .visible,
    overflow_y: st.Overflow = .visible,
    width_is_auto: bool = true,
    height_is_auto: bool = true,
    has_aspect_ratio: bool = false,
    needs_col_min: bool = false,
    needs_col_max: bool = false,
    needs_row_min: bool = false,
    needs_row_max: bool = false,
    min_content_w: f32 = 0,
    max_content_w: f32 = 0,
    min_w_contrib: f32 = 0,
    min_content_h: f32 = 0,
    max_content_h: f32 = 0,
    min_h_contrib: f32 = 0,
    final_w: f32 = 0,
    final_h: f32 = 0,
    first_baseline: f32 = std.math.nan(f32),
    pos_x: f32 = 0,
    pos_y: f32 = 0,
    oof_start: u32 = 0,
    oof_end: u32 = 0,
};

pub const GridState = struct {
    stage: GridStage = .measure_col_min,
    item_cursor: u32 = 0,
    items_start: u32 = 0,
    items_end: u32 = 0,
    cols_start: u32 = 0,
    cols_end: u32 = 0,
    rows_start: u32 = 0,
    rows_end: u32 = 0,
    explicit_col_offset: u16 = 0,
    explicit_col_count: u16 = 0,
    explicit_row_offset: u16 = 0,
    explicit_row_count: u16 = 0,
    inset: [4]f32 = .{ 0, 0, 0, 0 },
    border: [4]f32 = .{ 0, 0, 0, 0 },
    col_gap: f32 = 0,
    row_gap: f32 = 0,
    definite_w: ?f32 = null,
    definite_h: ?f32 = null,
    inner_w: ?f32 = null,
    inner_h: ?f32 = null,
    min_w: f32 = 0,
    max_w: f32 = std.math.inf(f32),
    min_h: f32 = 0,
    max_h: f32 = std.math.inf(f32),
    avail_w: AvailableSpace = .max_content,
    avail_h: AvailableSpace = .max_content,
    resolved_inner_w: f32 = 0,
    resolved_inner_h: f32 = 0,
    total_cols_w: f32 = 0,
    total_rows_h: f32 = 0,
    col_extra_gap: f32 = 0,
    row_extra_gap: f32 = 0,
    justify_content: st.JustifyContent = .flex_start,
    align_content: st.AlignContent = .stretch,
    justify_items: st.AlignItems = .stretch,
    align_items: st.AlignItems = .stretch,
    box_sizing: st.BoxSizing = .border_box,
    aspect_ratio: ?f32 = null,
    contain_size: bool = false,
    is_containing_block: bool = false,
};

pub const DecodedGrid = struct {
    template_col_tracks: []const st.GridTrack = &.{},
    template_row_tracks: []const st.GridTrack = &.{},
    template_col_repeats: []const st.RepeatSpan = &.{},
    template_row_repeats: []const st.RepeatSpan = &.{},
    auto_cols: []const st.GridTrack = &.{},
    auto_rows: []const st.GridTrack = &.{},
    auto_flow: st.GridAutoFlow = .row,
};

pub const FramePhase = union(enum) {
    flex: FlexState,
    block: BlockState,
    grid: GridState,
    oof_resolve: OofState,
};

pub const SolveFrame = struct {
    slot: SlotId,
    input: LayoutInput,
    is_containing_block: bool,
    items_base: u32,
    lines_base: u32,
    grid_items_base: u32,
    grid_tracks_base: u32,
    oof_base: u32,
    phase: FramePhase,
};

pub const RoundFrame = struct {
    slot: SlotId,
    parent_abs_x: f32,
    parent_abs_y: f32,
};

pub const SolverScratch = struct {
    work_stack: []SolveFrame,
    work_len: usize = 0,
    flex_items: []FlexItem,
    flex_items_len: u32 = 0,
    flex_lines: []FlexLine,
    flex_lines_len: u32 = 0,
    grid_items: []GridItem,
    grid_items_len: u32 = 0,
    grid_tracks: []GridSolvedTrack,
    grid_tracks_len: u32 = 0,
    grid_occ_bits: []u64,
    oof_queue: []OofPending,
    oof_len: u32 = 0,
    round_stack: []RoundFrame,
    round_len: usize = 0,

    pub fn init(gpa: std.mem.Allocator, cfg: StoreConfig) std.mem.Allocator.Error!SolverScratch {
        const work_stack = try gpa.alloc(SolveFrame, cfg.work_stack_cap);
        errdefer gpa.free(work_stack);
        const flex_items = try gpa.alloc(FlexItem, cfg.flex_items_cap);
        errdefer gpa.free(flex_items);
        const flex_lines = try gpa.alloc(FlexLine, cfg.flex_lines_cap);
        errdefer gpa.free(flex_lines);
        const grid_items = try gpa.alloc(GridItem, cfg.grid_items_cap);
        errdefer gpa.free(grid_items);
        const grid_tracks = try gpa.alloc(GridSolvedTrack, cfg.grid_tracks_scratch_cap);
        errdefer gpa.free(grid_tracks);
        const grid_occ_bits = try gpa.alloc(u64, cfg.grid_occ_words_cap);
        errdefer gpa.free(grid_occ_bits);
        const oof_queue = try gpa.alloc(OofPending, cfg.oof_queue_cap);
        errdefer gpa.free(oof_queue);
        const round_stack = try gpa.alloc(RoundFrame, cfg.round_stack_cap);
        return .{
            .work_stack = work_stack,
            .flex_items = flex_items,
            .flex_lines = flex_lines,
            .grid_items = grid_items,
            .grid_tracks = grid_tracks,
            .grid_occ_bits = grid_occ_bits,
            .oof_queue = oof_queue,
            .round_stack = round_stack,
        };
    }

    pub fn deinit(self: *SolverScratch, gpa: std.mem.Allocator) void {
        gpa.free(self.work_stack);
        gpa.free(self.flex_items);
        gpa.free(self.flex_lines);
        gpa.free(self.grid_items);
        gpa.free(self.grid_tracks);
        gpa.free(self.grid_occ_bits);
        gpa.free(self.oof_queue);
        gpa.free(self.round_stack);
        self.* = undefined;
    }

    pub fn reset(self: *SolverScratch) void {
        self.work_len = 0;
        self.flex_items_len = 0;
        self.flex_lines_len = 0;
        self.grid_items_len = 0;
        self.grid_tracks_len = 0;
        self.oof_len = 0;
        self.round_len = 0;
    }

    pub fn memory_bytes(self: *const SolverScratch) usize {
        return self.work_stack.len * @sizeOf(SolveFrame) +
            self.flex_items.len * @sizeOf(FlexItem) +
            self.flex_lines.len * @sizeOf(FlexLine) +
            self.grid_items.len * @sizeOf(GridItem) +
            self.grid_tracks.len * @sizeOf(GridSolvedTrack) +
            self.grid_occ_bits.len * @sizeOf(u64) +
            self.oof_queue.len * @sizeOf(OofPending) +
            self.round_stack.len * @sizeOf(RoundFrame);
    }
};

// --- Store Configuration & Stats ---

pub const StoreConfig = struct {
    slot_capacity: u32 = 4096,
    children_capacity: u32 = 8192,
    box_cold_capacity: u32 = 1024,
    grid_cold_capacity: u32 = 256,
    grid_track_pool_capacity: u32 = 2048,
    grid_repeat_pool_capacity: u32 = 1024,
    overflow_sizes_capacity: u32 = 512,
    cache_overflow_capacity: u32 = 512,
    measure_cache_capacity: u16 = 4096,
    work_stack_cap: usize = INITIAL_WORK_STACK_CAP,
    round_stack_cap: usize = 512,
    flex_items_cap: u32 = 4096,
    flex_lines_cap: u32 = 512,
    grid_items_cap: u32 = 2048,
    grid_tracks_scratch_cap: u32 = 2048,
    grid_occ_words_cap: u32 = 256,
    oof_queue_cap: u32 = 256,
};

pub const StoreStats = struct {
    live_nodes: u32,
    slot_capacity: u32,
    box_cold_active: u32,
    grid_cold_active: u32,
    overflow_sizes_active: u32,
    hot_bytes: usize,
    cold_bytes: usize,
    scratch_bytes: usize,
    measure_cache_bytes: usize,
    total_bytes: usize,
    solved_nodes_last_frame: u32,
    l1_hits: u64,
    l1_misses: u64,
    l2_hits: u64,
    l2_misses: u64,
};

// --- LayoutStore ---

pub const LayoutStore = struct {
    meta: []SlotMeta,
    styles: []HotStyle,
    caches: []NodeCache,
    boxes: []BoxRect,
    box_extras: []BoxExtra,
    unrounded_pos: [][2]f32,
    unrounded_size: [][2]f32,
    unrounded_inset: [][4]f32,
    slot_ids: []u64,
    last_frame: []u32,
    measure_keys: []MeasureKey,
    subtree_hashes: []u64,

    slot_count: u32 = 0,
    slot_capacity: u32 = 0,

    prev_children: []SlotId,
    curr_children: []SlotId,
    curr_children_len: u32 = 0,

    scopes: ScopeTable,
    free_slots: []SlotId,
    free_len: u32 = 0,

    box_cold_pool: FixedPool(BoxCold),
    grid_cold_pool: FixedPool(GridCold),
    grid_tracks_bufs: [2][]st.GridTrack,
    grid_tracks_active: u1 = 0,
    grid_tracks_len: u32 = 0,
    grid_repeats_bufs: [2][]st.RepeatSpan,
    grid_repeats_active: u1 = 0,
    grid_repeats_len: u32 = 0,
    overflow_sizes_pool: FixedPool(OverflowSizes),
    cache_overflow_pool: FixedPool(CacheOverflowSlab),

    measure_cache: MeasureCache,
    scratch: SolverScratch,

    frame_gen: u32 = 0,
    last_scale_factor: f32 = 0,
    last_rem_px: f32 = 0,
    last_measure_gen: u32 = 0,

    cache_enabled: bool = true,
    l1_cache_enabled: bool = true,
    l2_cache_enabled: bool = true,
    solved_nodes_last_frame: u32 = 0,
    l2_hits: u64 = 0,
    l2_misses: u64 = 0,
    dirty_boundaries: [16]SlotId = @splat(.none),
    dirty_boundary_len: u8 = 0,
    dirty_boundary_overflow: bool = false,

    pub fn init(gpa: std.mem.Allocator, cfg: StoreConfig) std.mem.Allocator.Error!LayoutStore {
        const cap = cfg.slot_capacity;
        const meta = try gpa.alloc(SlotMeta, cap);
        errdefer gpa.free(meta);
        const styles = try gpa.alloc(HotStyle, cap);
        errdefer gpa.free(styles);
        const caches = try gpa.alloc(NodeCache, cap);
        errdefer gpa.free(caches);
        const boxes = try gpa.alloc(BoxRect, cap);
        errdefer gpa.free(boxes);
        const box_extras = try gpa.alloc(BoxExtra, cap);
        errdefer gpa.free(box_extras);
        const unrounded_pos = try gpa.alloc([2]f32, cap);
        errdefer gpa.free(unrounded_pos);
        const unrounded_size = try gpa.alloc([2]f32, cap);
        errdefer gpa.free(unrounded_size);
        const unrounded_inset = try gpa.alloc([4]f32, cap);
        errdefer gpa.free(unrounded_inset);
        const slot_ids = try gpa.alloc(u64, cap);
        errdefer gpa.free(slot_ids);
        const last_frame = try gpa.alloc(u32, cap);
        errdefer gpa.free(last_frame);
        const measure_keys = try gpa.alloc(MeasureKey, cap);
        errdefer gpa.free(measure_keys);
        const subtree_hashes = try gpa.alloc(u64, cap);
        errdefer gpa.free(subtree_hashes);

        const prev_children = try gpa.alloc(SlotId, cfg.children_capacity);
        errdefer gpa.free(prev_children);
        const curr_children = try gpa.alloc(SlotId, cfg.children_capacity);
        errdefer gpa.free(curr_children);
        const free_slots = try gpa.alloc(SlotId, cap);
        errdefer gpa.free(free_slots);

        var scopes = try ScopeTable.init(gpa, cap);
        errdefer scopes.deinit(gpa);
        var box_cold_pool = try FixedPool(BoxCold).init(gpa, cfg.box_cold_capacity);
        errdefer box_cold_pool.deinit(gpa);
        var grid_cold_pool = try FixedPool(GridCold).init(gpa, cfg.grid_cold_capacity);
        errdefer grid_cold_pool.deinit(gpa);
        const grid_tracks_a = try gpa.alloc(st.GridTrack, cfg.grid_track_pool_capacity);
        errdefer gpa.free(grid_tracks_a);
        const grid_tracks_b = try gpa.alloc(st.GridTrack, cfg.grid_track_pool_capacity);
        errdefer gpa.free(grid_tracks_b);
        const grid_repeats_a = try gpa.alloc(st.RepeatSpan, cfg.grid_repeat_pool_capacity);
        errdefer gpa.free(grid_repeats_a);
        const grid_repeats_b = try gpa.alloc(st.RepeatSpan, cfg.grid_repeat_pool_capacity);
        errdefer gpa.free(grid_repeats_b);
        var overflow_sizes_pool = try FixedPool(OverflowSizes).init(
            gpa,
            cfg.overflow_sizes_capacity,
        );
        errdefer overflow_sizes_pool.deinit(gpa);
        var cache_overflow_pool = try FixedPool(CacheOverflowSlab).init(
            gpa,
            cfg.cache_overflow_capacity,
        );
        errdefer cache_overflow_pool.deinit(gpa);
        var measure_cache = try MeasureCache.init(gpa, cfg.measure_cache_capacity);
        errdefer measure_cache.deinit(gpa);
        const scratch = try SolverScratch.init(gpa, cfg);

        // Slots are initialized lazily in `alloc_slot()` as `slot_count` grows,
        // avoiding upfront page faults across unused capacity.
        return .{
            .meta = meta,
            .styles = styles,
            .caches = caches,
            .boxes = boxes,
            .box_extras = box_extras,
            .unrounded_pos = unrounded_pos,
            .unrounded_size = unrounded_size,
            .unrounded_inset = unrounded_inset,
            .slot_ids = slot_ids,
            .last_frame = last_frame,
            .measure_keys = measure_keys,
            .subtree_hashes = subtree_hashes,
            .slot_capacity = cap,
            .prev_children = prev_children,
            .curr_children = curr_children,
            .scopes = scopes,
            .free_slots = free_slots,
            .box_cold_pool = box_cold_pool,
            .grid_cold_pool = grid_cold_pool,
            .grid_tracks_bufs = .{ grid_tracks_a, grid_tracks_b },
            .grid_repeats_bufs = .{ grid_repeats_a, grid_repeats_b },
            .overflow_sizes_pool = overflow_sizes_pool,
            .cache_overflow_pool = cache_overflow_pool,
            .measure_cache = measure_cache,
            .scratch = scratch,
        };
    }

    pub fn deinit(self: *LayoutStore, gpa: std.mem.Allocator) void {
        gpa.free(self.meta);
        gpa.free(self.styles);
        gpa.free(self.caches);
        gpa.free(self.boxes);
        gpa.free(self.box_extras);
        gpa.free(self.unrounded_pos);
        gpa.free(self.unrounded_size);
        gpa.free(self.unrounded_inset);
        gpa.free(self.slot_ids);
        gpa.free(self.last_frame);
        gpa.free(self.measure_keys);
        gpa.free(self.subtree_hashes);
        gpa.free(self.prev_children);
        gpa.free(self.curr_children);
        gpa.free(self.free_slots);
        self.scopes.deinit(gpa);
        self.box_cold_pool.deinit(gpa);
        self.grid_cold_pool.deinit(gpa);
        gpa.free(self.grid_tracks_bufs[0]);
        gpa.free(self.grid_tracks_bufs[1]);
        gpa.free(self.grid_repeats_bufs[0]);
        gpa.free(self.grid_repeats_bufs[1]);
        self.overflow_sizes_pool.deinit(gpa);
        self.cache_overflow_pool.deinit(gpa);
        self.measure_cache.deinit(gpa);
        self.scratch.deinit(gpa);
        self.* = undefined;
    }

    pub fn set_cache_enabled(self: *LayoutStore, enabled: bool) void {
        self.cache_enabled = enabled;
        self.l1_cache_enabled = enabled;
        self.l2_cache_enabled = enabled;
    }

    /// Independently toggles Layer 1 (MeasureCache) and Layer 2 (NodeCache) for oracle testing.
    pub fn set_cache_layers(self: *LayoutStore, l1: bool, l2: bool) void {
        self.l1_cache_enabled = l1;
        self.l2_cache_enabled = l2;
        self.cache_enabled = l1 and l2;
    }

    /// Starts a new frame with ZERO allocations.
    pub fn begin_frame(self: *LayoutStore, env: LayoutEnv, measure_gen: u32) void {
        self.frame_gen +%= 1;
        if (self.frame_gen == 0) self.frame_gen = 1;

        const env_changed = self.last_scale_factor != env.scale_factor or
            self.last_rem_px != env.rem_px or
            self.last_measure_gen != measure_gen;
        if (env_changed or !self.l1_cache_enabled) {
            self.measure_cache.clear();
        }
        if (env_changed or !self.l2_cache_enabled) {
            self.invalidate_all_node_caches();
        }
        if (env_changed) {
            self.last_scale_factor = env.scale_factor;
            self.last_rem_px = env.rem_px;
            self.last_measure_gen = measure_gen;
        }
        const tmp = self.prev_children;
        self.prev_children = self.curr_children;
        self.curr_children = tmp;
        self.curr_children_len = 0;

        self.scopes.reset_frame_cursors();
        self.scratch.reset();
        self.solved_nodes_last_frame = 0;
        self.dirty_boundary_len = 0;
        self.dirty_boundary_overflow = false;
    }

    pub fn invalidate_all_node_caches(self: *LayoutStore) void {
        @memset(self.caches[0..self.slot_count], .{});
        self.cache_overflow_pool.reset();
        for (self.meta[0..self.slot_count]) |*m| {
            m.set_flag(SlotMeta.FLAG_DIRTY, true);
        }
    }

    /// Acquires or reuses a container slot for `id_path` with `style` and `children`.
    pub fn acquire_node(
        self: *LayoutStore,
        id_path: u64,
        style: Style,
        children: []const SlotId,
    ) StoreError!SlotId {
        return self.acquire_impl(id_path, style, children, .{});
    }

    /// Acquires or reuses a leaf slot for `id_path` with `style` and optional `measure_key`.
    pub fn acquire_leaf(
        self: *LayoutStore,
        id_path: u64,
        style: Style,
        measure_key: MeasureKey,
    ) StoreError!SlotId {
        return self.acquire_impl(id_path, style, &.{}, measure_key);
    }

    fn acquire_impl(
        self: *LayoutStore,
        id_path: u64,
        style: Style,
        children: []const SlotId,
        measure_key: MeasureKey,
    ) StoreError!SlotId {
        const child_len_u32: u32 = @intCast(children.len);
        if (self.curr_children_len + child_len_u32 > self.curr_children.len) {
            return error.CapacityExceeded;
        }

        const scope = try self.scopes.get_or_create(id_path);
        const ordinal = scope.requested;

        var is_new = false;
        var slot: SlotId = undefined;
        if (ordinal < scope.count) {
            slot = self.scopes.slot_at(scope, ordinal);
        } else {
            slot = try self.alloc_slot();
            self.scopes.push_slot(scope, slot) catch |err| {
                self.free_slots[self.free_len] = slot;
                self.free_len += 1;
                return err;
            };
            is_new = true;
        }
        scope.requested += 1;

        const s_idx = slot.idx();
        self.slot_ids[s_idx] = id_path;
        self.last_frame[s_idx] = self.frame_gen;

        const new_child_start = self.curr_children_len;
        if (children.len > 0) {
            @memcpy(
                self.curr_children[new_child_start .. new_child_start + child_len_u32],
                children,
            );
            self.curr_children_len += child_len_u32;
        }

        const packed_s = st.pack(style);
        var own_mutated = is_new;

        if (!is_new) {
            const old_meta = self.meta[s_idx];
            const old_len = old_meta.child_len();
            if (old_len != child_len_u32) {
                own_mutated = true;
            } else if (child_len_u32 > 0) {
                const os = old_meta.child_start;
                const old_slice = self.prev_children[os .. os + old_len];
                if (!std.mem.eql(SlotId, old_slice, children)) {
                    own_mutated = true;
                }
            }
            if (!own_mutated and !self.measure_keys[s_idx].eql(measure_key)) {
                own_mutated = true;
            }
            if (!own_mutated and !self.style_matches(s_idx, packed_s, style)) {
                own_mutated = true;
            }
        }

        // Propagate child mutations, contained descendant-dirty marks, and escaping OOF flags.
        var child_mutated = false;
        var child_desc_dirty = false;
        var escaping_oof = false;
        const is_static = style.position == .static;
        for (children) |child| {
            const c_idx = child.idx();
            const c_meta = self.meta[c_idx];
            if (c_meta.is_mutated()) child_mutated = true;
            if (c_meta.has_descendant_dirty()) child_desc_dirty = true;
            if (is_static and !c_meta.is_display_none()) {
                const c_pos = self.styles[c_idx].box_flags.position;
                if (c_pos == .absolute or (c_pos == .static and c_meta.has_escaping_oof())) {
                    escaping_oof = true;
                }
            }
        }

        const has_valid_final = !is_new and self.l2_cache_enabled and
            self.caches[s_idx].final_entry.flags == NodeCache.VALID;
        const contained_boundary = !own_mutated and child_mutated and !escaping_oof and
            has_valid_final and is_fixed_size_boundary(style);
        const clean_ancestor = !own_mutated and !child_mutated and child_desc_dirty and
            !escaping_oof and has_valid_final and can_pass_descendant_dirty(style);

        const mutated = own_mutated or
            (child_mutated and !contained_boundary) or
            (child_desc_dirty and !clean_ancestor and !contained_boundary);
        const desc_dirty = contained_boundary or clean_ancestor;

        if (mutated) {
            try self.write_style(s_idx, packed_s, style);
            self.measure_keys[s_idx] = measure_key;
            self.clear_node_cache(s_idx);
        } else if (contained_boundary) {
            const c = &self.caches[s_idx];
            if (c.overflow_idx != NodeCache.NONE) {
                self.cache_overflow_pool.release(c.overflow_idx);
                c.overflow_idx = NodeCache.NONE;
            }
            c.m0 = .{};
            if (self.dirty_boundary_len < self.dirty_boundaries.len) {
                self.dirty_boundaries[self.dirty_boundary_len] = slot;
                self.dirty_boundary_len += 1;
            } else {
                self.dirty_boundary_overflow = true;
            }
        }

        var m = self.meta[s_idx];
        m.child_start = new_child_start;
        m.set_child_len(child_len_u32);
        m.set_flag(SlotMeta.FLAG_DISPLAY_NONE, style.display == .none);
        m.set_flag(SlotMeta.FLAG_HAS_MEASURE, measure_key.is_active());
        m.set_flag(SlotMeta.FLAG_ESCAPING_OOF, escaping_oof);
        m.set_flag(SlotMeta.FLAG_MUTATED, mutated);
        m.set_flag(SlotMeta.FLAG_DESCENDANT_DIRTY, desc_dirty);
        if (mutated or contained_boundary) m.set_flag(SlotMeta.FLAG_DIRTY, true);
        self.meta[s_idx] = m;

        return slot;
    }

    inline fn is_absolute_dim(dim: st.Dimension) bool {
        return switch (dim) {
            .px, .rem => true,
            else => false,
        };
    }

    inline fn is_fixed_size_boundary(style: Style) bool {
        return (style.display == .flex or style.display == .block) and
            style.position == .static and
            style.aspect_ratio == null and
            style.align_items != .baseline and
            style.align_self != .baseline and
            style.overflow_x != .scroll and
            style.overflow_y != .scroll and
            style.flex_shrink == 0 and
            (style.flex_basis == .auto or is_absolute_dim(style.flex_basis)) and
            !style.min_width.is_intrinsic() and
            !style.max_width.is_intrinsic() and
            !style.min_height.is_intrinsic() and
            !style.max_height.is_intrinsic() and
            is_absolute_dim(style.width) and
            is_absolute_dim(style.height);
    }

    inline fn can_pass_descendant_dirty(style: Style) bool {
        return (style.display == .flex or style.display == .block) and
            style.align_items != .baseline and
            style.overflow_x != .scroll and
            style.overflow_y != .scroll;
    }

    fn alloc_slot(self: *LayoutStore) StoreError!SlotId {
        if (self.free_len > 0) {
            self.free_len -= 1;
            const slot = self.free_slots[self.free_len];
            const s_idx = slot.idx();
            self.meta[s_idx] = .{};
            self.styles[s_idx] = .{};
            self.caches[s_idx] = .{};
            self.boxes[s_idx] = .{};
            self.box_extras[s_idx] = .{};
            self.unrounded_pos[s_idx] = .{ 0, 0 };
            self.unrounded_size[s_idx] = .{ 0, 0 };
            self.unrounded_inset[s_idx] = .{ 0, 0, 0, 0 };
            self.measure_keys[s_idx] = .{};
            return slot;
        }
        if (self.slot_count >= self.slot_capacity) return error.CapacityExceeded;
        const id = self.slot_count;
        self.slot_count += 1;
        const s_idx: usize = id;
        self.meta[s_idx] = .{};
        self.styles[s_idx] = .{};
        self.caches[s_idx] = .{};
        self.boxes[s_idx] = .{};
        self.box_extras[s_idx] = .{};
        self.unrounded_pos[s_idx] = .{ 0, 0 };
        self.unrounded_size[s_idx] = .{ 0, 0 };
        self.unrounded_inset[s_idx] = .{ 0, 0, 0, 0 };
        self.slot_ids[s_idx] = 0;
        self.last_frame[s_idx] = 0;
        self.measure_keys[s_idx] = .{};
        self.subtree_hashes[s_idx] = 0;
        return SlotId.from_u32(id);
    }

    fn needs_grid_cold(style: Style) bool {
        if (style.display != .grid) return false;
        return style.grid_template_cols.len > 0 or
            style.grid_template_rows.len > 0 or
            style.grid_auto_cols.len > 0 or
            style.grid_auto_rows.len > 0 or
            style.grid_auto_flow != .row;
    }

    fn template_tracks_equal(
        self: *const LayoutStore,
        track_start: u32,
        track_len: u16,
        rep_start: u32,
        rep_len: u16,
        comps: []const st.TrackComponent,
    ) bool {
        if (rep_len != comps.len) return false;
        const tracks_buf = self.grid_tracks_bufs[self.grid_tracks_active];
        const reps_buf = self.grid_repeats_bufs[self.grid_repeats_active];
        const stored_tracks = tracks_buf[track_start .. track_start + track_len];
        const stored_reps = reps_buf[rep_start .. rep_start + rep_len];
        var expected_track_count: usize = 0;
        for (comps, 0..) |comp, i| {
            const rep = stored_reps[i];
            switch (comp) {
                .single => |t| {
                    if (rep.kind != .count or rep.count != 1 or rep.track_len != 1) return false;
                    if (rep.track_start >= stored_tracks.len) return false;
                    if (!stored_tracks[rep.track_start].eql(t)) return false;
                    expected_track_count += 1;
                },
                .repeat => |r| {
                    if (rep.kind != r.kind or rep.count != r.count or
                        rep.track_len != r.tracks.len)
                    {
                        return false;
                    }
                    if (rep.track_start + rep.track_len > stored_tracks.len) return false;
                    for (r.tracks, 0..) |t, j| {
                        if (!stored_tracks[rep.track_start + j].eql(t)) return false;
                    }
                    expected_track_count += r.tracks.len;
                },
            }
        }
        return expected_track_count == track_len;
    }

    fn auto_tracks_equal(
        self: *const LayoutStore,
        track_start: u32,
        track_len: u16,
        expected: []const st.GridTrack,
    ) bool {
        if (track_len != expected.len) return false;
        const tracks_buf = self.grid_tracks_bufs[self.grid_tracks_active];
        const stored = tracks_buf[track_start .. track_start + track_len];
        for (expected, 0..) |t, i| {
            if (!stored[i].eql(t)) return false;
        }
        return true;
    }

    fn style_matches(self: *const LayoutStore, s_idx: usize, p: st.PackedStyle, style: Style) bool {
        const cur_hot = self.styles[s_idx];
        if (!cur_hot.hot_eql(p.hot)) return false;

        if (p.cold) |new_cold| {
            if (cur_hot.cold_index == .none) return false;
            const cur_cold = self.box_cold_pool.items[@backingInt(cur_hot.cold_index)];
            if (!cur_cold.eql(new_cold)) return false;
            if (p.overflow) |new_ov| {
                if (cur_cold.overflow_index == .none) return false;
                const cur_ov = self.overflow_sizes_pool.items[@backingInt(cur_cold.overflow_index)];
                if (!cur_ov.eql(new_ov)) return false;
            } else if (cur_cold.overflow_index != .none) {
                return false;
            }
        } else if (cur_hot.cold_index != .none) {
            return false;
        }

        if (needs_grid_cold(style)) {
            if (cur_hot.grid_index == .none) return false;
            const gc = self.grid_cold_pool.items[@backingInt(cur_hot.grid_index)];
            if (gc.auto_flow.auto_flow != style.grid_auto_flow) return false;
            if (!self.template_tracks_equal(
                gc.template_cols_start,
                gc.template_cols_len,
                gc.repeat_cols_start,
                gc.repeat_cols_len,
                style.grid_template_cols,
            )) return false;
            if (!self.template_tracks_equal(
                gc.template_rows_start,
                gc.template_rows_len,
                gc.repeat_rows_start,
                gc.repeat_rows_len,
                style.grid_template_rows,
            )) return false;
            if (!self.auto_tracks_equal(
                gc.auto_cols_start,
                gc.auto_cols_len,
                style.grid_auto_cols,
            )) {
                return false;
            }
            if (!self.auto_tracks_equal(
                gc.auto_rows_start,
                gc.auto_rows_len,
                style.grid_auto_rows,
            )) {
                return false;
            }
        } else if (cur_hot.grid_index != .none) {
            return false;
        }
        return true;
    }

    fn release_style_cold(self: *LayoutStore, s_idx: usize) void {
        const cur = &self.styles[s_idx];
        if (cur.cold_index != .none) {
            const c_idx = @backingInt(cur.cold_index);
            const ov_idx = self.box_cold_pool.items[c_idx].overflow_index;
            if (ov_idx != .none) {
                self.overflow_sizes_pool.release(@backingInt(ov_idx));
            }
            self.box_cold_pool.release(c_idx);
            cur.cold_index = .none;
        }
        if (cur.grid_index != .none) {
            self.grid_cold_pool.release(@backingInt(cur.grid_index));
            cur.grid_index = .none;
        }
    }

    fn count_template_tracks(comps: []const st.TrackComponent) u32 {
        var total: u32 = 0;
        for (comps) |comp| {
            total += switch (comp) {
                .single => 1,
                .repeat => |r| @intCast(r.tracks.len),
            };
        }
        return total;
    }

    fn compact_grid_pools(self: *LayoutStore) void {
        const src_tracks = self.grid_tracks_bufs[self.grid_tracks_active];
        const dst_tracks_idx: u1 = self.grid_tracks_active ^ 1;
        const dst_tracks = self.grid_tracks_bufs[dst_tracks_idx];
        var new_t_len: u32 = 0;

        const src_reps = self.grid_repeats_bufs[self.grid_repeats_active];
        const dst_reps_idx: u1 = self.grid_repeats_active ^ 1;
        const dst_reps = self.grid_repeats_bufs[dst_reps_idx];
        var new_r_len: u32 = 0;

        for (self.styles[0..self.slot_count]) |hot| {
            if (hot.grid_index == .none) continue;
            const gc = &self.grid_cold_pool.items[@backingInt(hot.grid_index)];
            if (gc.template_cols_len > 0) {
                const len: u32 = gc.template_cols_len;
                @memcpy(
                    dst_tracks[new_t_len .. new_t_len + len],
                    src_tracks[gc.template_cols_start .. gc.template_cols_start + len],
                );
                gc.template_cols_start = new_t_len;
                new_t_len += len;
            }
            if (gc.template_rows_len > 0) {
                const len: u32 = gc.template_rows_len;
                @memcpy(
                    dst_tracks[new_t_len .. new_t_len + len],
                    src_tracks[gc.template_rows_start .. gc.template_rows_start + len],
                );
                gc.template_rows_start = new_t_len;
                new_t_len += len;
            }
            if (gc.auto_cols_len > 0) {
                const len: u32 = gc.auto_cols_len;
                @memcpy(
                    dst_tracks[new_t_len .. new_t_len + len],
                    src_tracks[gc.auto_cols_start .. gc.auto_cols_start + len],
                );
                gc.auto_cols_start = new_t_len;
                new_t_len += len;
            }
            if (gc.auto_rows_len > 0) {
                const len: u32 = gc.auto_rows_len;
                @memcpy(
                    dst_tracks[new_t_len .. new_t_len + len],
                    src_tracks[gc.auto_rows_start .. gc.auto_rows_start + len],
                );
                gc.auto_rows_start = new_t_len;
                new_t_len += len;
            }
            if (gc.repeat_cols_len > 0) {
                const len: u32 = gc.repeat_cols_len;
                @memcpy(
                    dst_reps[new_r_len .. new_r_len + len],
                    src_reps[gc.repeat_cols_start .. gc.repeat_cols_start + len],
                );
                gc.repeat_cols_start = new_r_len;
                new_r_len += len;
            }
            if (gc.repeat_rows_len > 0) {
                const len: u32 = gc.repeat_rows_len;
                @memcpy(
                    dst_reps[new_r_len .. new_r_len + len],
                    src_reps[gc.repeat_rows_start .. gc.repeat_rows_start + len],
                );
                gc.repeat_rows_start = new_r_len;
                new_r_len += len;
            }
        }

        self.grid_tracks_active = dst_tracks_idx;
        self.grid_tracks_len = new_t_len;
        self.grid_repeats_active = dst_reps_idx;
        self.grid_repeats_len = new_r_len;
    }

    fn append_template_list(
        self: *LayoutStore,
        comps: []const st.TrackComponent,
        out_track_start: *u32,
        out_track_len: *u16,
        out_rep_start: *u32,
        out_rep_len: *u16,
    ) void {
        const t_base = self.grid_tracks_len;
        const r_base = self.grid_repeats_len;
        const t_buf = self.grid_tracks_bufs[self.grid_tracks_active];
        const r_buf = self.grid_repeats_bufs[self.grid_repeats_active];
        var rel_t: u32 = 0;

        for (comps, 0..) |comp, i| {
            switch (comp) {
                .single => |t| {
                    t_buf[t_base + rel_t] = t.canonical();
                    r_buf[r_base + i] = .{
                        .track_start = rel_t,
                        .track_len = 1,
                        .count = 1,
                        .kind = .count,
                    };
                    rel_t += 1;
                },
                .repeat => |r| {
                    for (r.tracks, 0..) |t, j| {
                        t_buf[t_base + rel_t + j] = t.canonical();
                    }
                    r_buf[r_base + i] = .{
                        .track_start = rel_t,
                        .track_len = @intCast(r.tracks.len),
                        .count = r.count,
                        .kind = r.kind,
                    };
                    rel_t += @intCast(r.tracks.len);
                },
            }
        }

        self.grid_tracks_len = t_base + rel_t;
        self.grid_repeats_len = r_base + @as(u32, @intCast(comps.len));
        out_track_start.* = t_base;
        out_track_len.* = @intCast(rel_t);
        out_rep_start.* = r_base;
        out_rep_len.* = @intCast(comps.len);
    }

    fn write_style(
        self: *LayoutStore,
        s_idx: usize,
        p: st.PackedStyle,
        style: Style,
    ) StoreError!void {
        const want_grid = needs_grid_cold(style);
        var need_tracks: u32 = 0;
        var need_reps: u32 = 0;
        if (want_grid) {
            const col_t = count_template_tracks(style.grid_template_cols);
            const row_t = count_template_tracks(style.grid_template_rows);
            const auto_c: u32 = @intCast(style.grid_auto_cols.len);
            const auto_r: u32 = @intCast(style.grid_auto_rows.len);
            if (col_t > std.math.maxInt(u16) or row_t > std.math.maxInt(u16) or
                auto_c > std.math.maxInt(u16) or auto_r > std.math.maxInt(u16) or
                style.grid_template_cols.len > std.math.maxInt(u16) or
                style.grid_template_rows.len > std.math.maxInt(u16))
            {
                return error.CapacityExceeded;
            }
            need_tracks = col_t + row_t + auto_c + auto_r;
            need_reps = @intCast(style.grid_template_cols.len + style.grid_template_rows.len);

            // Pre-check grid cold & track/repeat pool capacity before releasing existing data.
            const has_existing_grid = self.styles[s_idx].grid_index != .none;
            if (!has_existing_grid and
                self.grid_cold_pool.active_count() >= self.grid_cold_pool.items.len)
            {
                return error.CapacityExceeded;
            }
            if (self.grid_tracks_len + need_tracks > self.grid_tracks_bufs[0].len or
                self.grid_repeats_len + need_reps > self.grid_repeats_bufs[0].len)
            {
                var live_t: u32 = 0;
                var live_r: u32 = 0;
                for (self.styles[0..self.slot_count], 0..) |hot, i| {
                    if (i == s_idx or hot.grid_index == .none) continue;
                    const gc = self.grid_cold_pool.items[@backingInt(hot.grid_index)];
                    live_t += @as(u32, gc.template_cols_len) + gc.template_rows_len +
                        gc.auto_cols_len + gc.auto_rows_len;
                    live_r += @as(u32, gc.repeat_cols_len) + gc.repeat_rows_len;
                }
                if (live_t + need_tracks > self.grid_tracks_bufs[0].len or
                    live_r + need_reps > self.grid_repeats_bufs[0].len)
                {
                    return error.CapacityExceeded;
                }
            }
        }

        self.release_style_cold(s_idx);
        var hot = p.hot;
        if (p.cold) |cold_val| {
            var cold = cold_val;
            if (p.overflow) |ov_val| {
                const ov_id = try self.overflow_sizes_pool.acquire();
                self.overflow_sizes_pool.items[ov_id] = ov_val;
                cold.overflow_index = @fromBackingInt(@intCast(ov_id));
            }
            const cold_id = self.box_cold_pool.acquire() catch |err| {
                if (cold.overflow_index != .none) {
                    self.overflow_sizes_pool.release(@backingInt(cold.overflow_index));
                }
                return err;
            };
            self.box_cold_pool.items[cold_id] = cold;
            hot.cold_index = @fromBackingInt(@intCast(cold_id));
        }

        if (want_grid) {
            if (self.grid_tracks_len + need_tracks > self.grid_tracks_bufs[0].len or
                self.grid_repeats_len + need_reps > self.grid_repeats_bufs[0].len)
            {
                self.compact_grid_pools();
            }
            const g_id = self.grid_cold_pool.acquire() catch |err| {
                if (hot.cold_index != .none) {
                    const c_idx = @backingInt(hot.cold_index);
                    const ov_idx = self.box_cold_pool.items[c_idx].overflow_index;
                    if (ov_idx != .none) self.overflow_sizes_pool.release(@backingInt(ov_idx));
                    self.box_cold_pool.release(c_idx);
                }
                return err;
            };
            var gc: GridCold = .{
                .auto_flow = .{ .auto_flow = style.grid_auto_flow },
            };
            if (style.grid_template_cols.len > 0) {
                self.append_template_list(
                    style.grid_template_cols,
                    &gc.template_cols_start,
                    &gc.template_cols_len,
                    &gc.repeat_cols_start,
                    &gc.repeat_cols_len,
                );
            }
            if (style.grid_template_rows.len > 0) {
                self.append_template_list(
                    style.grid_template_rows,
                    &gc.template_rows_start,
                    &gc.template_rows_len,
                    &gc.repeat_rows_start,
                    &gc.repeat_rows_len,
                );
            }
            if (style.grid_auto_cols.len > 0) {
                const start = self.grid_tracks_len;
                const t_buf = self.grid_tracks_bufs[self.grid_tracks_active];
                for (style.grid_auto_cols, 0..) |t, j| {
                    t_buf[start + j] = t.canonical();
                }
                self.grid_tracks_len = start + @as(u32, @intCast(style.grid_auto_cols.len));
                gc.auto_cols_start = start;
                gc.auto_cols_len = @intCast(style.grid_auto_cols.len);
            }
            if (style.grid_auto_rows.len > 0) {
                const start = self.grid_tracks_len;
                const t_buf = self.grid_tracks_bufs[self.grid_tracks_active];
                for (style.grid_auto_rows, 0..) |t, j| {
                    t_buf[start + j] = t.canonical();
                }
                self.grid_tracks_len = start + @as(u32, @intCast(style.grid_auto_rows.len));
                gc.auto_rows_start = start;
                gc.auto_rows_len = @intCast(style.grid_auto_rows.len);
            }
            self.grid_cold_pool.items[g_id] = gc;
            hot.grid_index = @fromBackingInt(@intCast(g_id));
        }

        self.styles[s_idx] = hot;
    }

    pub fn clear_node_cache(self: *LayoutStore, s_idx: usize) void {
        const c = &self.caches[s_idx];
        if (c.overflow_idx != NodeCache.NONE) {
            self.cache_overflow_pool.release(c.overflow_idx);
            c.overflow_idx = NodeCache.NONE;
        }
        c.final_entry = .{};
        c.m0 = .{};
    }

    /// Reclaims slots not acquired during the current frame and removes empty scopes
    /// from `ScopeTable` (zero allocations; docs/design/levi.md §5.2).
    pub fn end_frame(self: *LayoutStore) void {
        var i: u32 = 0;
        var any_spill = false;
        while (i < self.scopes.active_len) {
            const entry_idx = self.scopes.active_scopes[i];
            const entry = &self.scopes.entries[entry_idx];
            if (entry.requested < entry.count) {
                var ord: u16 = entry.requested;
                while (ord < entry.count) : (ord += 1) {
                    const slot = self.scopes.slot_at(entry, ord);
                    if (slot != .none) {
                        const s_idx = slot.idx();
                        self.release_style_cold(s_idx);
                        self.clear_node_cache(s_idx);
                        self.free_slots[self.free_len] = slot;
                        self.free_len += 1;
                    }
                }
                entry.count = entry.requested;
                if (entry.count <= 4) {
                    entry.spill_start = 0;
                    entry.spill_cap = 0;
                }
            }
            if (entry.count == 0) {
                self.scopes.remove_at(entry_idx);
                continue;
            }
            if (entry.spill_cap > 0) any_spill = true;
            i += 1;
        }
        if (!any_spill) {
            self.scopes.spill_len = 0;
        }
        if (self.grid_cold_pool.active_count() == 0) {
            self.grid_tracks_len = 0;
            self.grid_repeats_len = 0;
        }
    }

    /// Looks up the first slot currently registered for `id_path`, if any.
    pub inline fn lookup_slot(self: *const LayoutStore, id_path: u64) ?SlotId {
        var pos: usize = @intCast(mix_u64(id_path) & self.scopes.mask);
        var probes: usize = 0;
        while (probes <= self.scopes.mask) : (probes += 1) {
            if (!self.scopes.is_occupied(pos)) return null;
            const e = self.scopes.entries[pos];
            if (e.id_path == id_path) {
                if (e.count == 0) return null;
                return e.inline_slots[0];
            }
            pos = (pos + 1) & self.scopes.mask;
        }
        return null;
    }

    /// True when `id_path` already has a clean slot whose `measure_key` matches `key`.
    pub inline fn leaf_measure_unchanged(
        self: *const LayoutStore,
        id_path: u64,
        key: MeasureKey,
    ) bool {
        if (!self.l2_cache_enabled) return false;
        const slot = self.lookup_slot(id_path) orelse return false;
        const s_idx = slot.idx();
        if (self.meta[s_idx].is_dirty()) return false;
        return self.measure_keys[s_idx].eql(key);
    }

    pub inline fn children_of(self: *const LayoutStore, slot: SlotId) []const SlotId {
        const m = self.meta[slot.idx()];
        const len = m.child_len();
        if (len == 0) return &.{};
        return self.curr_children[m.child_start .. m.child_start + len];
    }

    pub inline fn decode_style(self: *const LayoutStore, slot: SlotId) DecodedStyle {
        const hot = self.styles[slot.idx()];
        if (hot.cold_index == .none) {
            return st.unpack(hot, null, null);
        }
        const cold = &self.box_cold_pool.items[@backingInt(hot.cold_index)];
        const ov: ?*const OverflowSizes = if (cold.overflow_index != .none)
            &self.overflow_sizes_pool.items[@backingInt(cold.overflow_index)]
        else
            null;
        return st.unpack(hot, cold, ov);
    }

    pub fn decode_grid(self: *const LayoutStore, slot: SlotId) DecodedGrid {
        const hot = self.styles[slot.idx()];
        if (hot.grid_index == .none) return .{};
        const gc = self.grid_cold_pool.items[@backingInt(hot.grid_index)];
        const tracks = self.grid_tracks_bufs[self.grid_tracks_active];
        const reps = self.grid_repeats_bufs[self.grid_repeats_active];
        return .{
            .template_col_tracks = if (gc.template_cols_len > 0)
                tracks[gc.template_cols_start .. gc.template_cols_start + gc.template_cols_len]
            else
                &.{},
            .template_row_tracks = if (gc.template_rows_len > 0)
                tracks[gc.template_rows_start .. gc.template_rows_start + gc.template_rows_len]
            else
                &.{},
            .template_col_repeats = if (gc.repeat_cols_len > 0)
                reps[gc.repeat_cols_start .. gc.repeat_cols_start + gc.repeat_cols_len]
            else
                &.{},
            .template_row_repeats = if (gc.repeat_rows_len > 0)
                reps[gc.repeat_rows_start .. gc.repeat_rows_start + gc.repeat_rows_len]
            else
                &.{},
            .auto_cols = if (gc.auto_cols_len > 0)
                tracks[gc.auto_cols_start .. gc.auto_cols_start + gc.auto_cols_len]
            else
                &.{},
            .auto_rows = if (gc.auto_rows_len > 0)
                tracks[gc.auto_rows_start .. gc.auto_rows_start + gc.auto_rows_len]
            else
                &.{},
            .auto_flow = gc.auto_flow.auto_flow,
        };
    }

    pub inline fn box(self: *const LayoutStore, slot: SlotId) BoxRect {
        return self.boxes[slot.idx()];
    }

    pub inline fn extra(self: *const LayoutStore, slot: SlotId) BoxExtra {
        return self.box_extras[slot.idx()];
    }

    pub inline fn unrounded_local_rect(self: *const LayoutStore, slot: SlotId) BoxRect {
        const i = slot.idx();
        return .{
            .x = self.unrounded_pos[i][0],
            .y = self.unrounded_pos[i][1],
            .width = self.unrounded_size[i][0],
            .height = self.unrounded_size[i][1],
            .inset = self.unrounded_inset[i],
        };
    }

    // --- Layer 2 NodeCache lookup & store ---

    pub inline fn probe_node_cache(
        self: *LayoutStore,
        slot: SlotId,
        input: LayoutInput,
    ) ?LayoutOutput {
        if (!self.l2_cache_enabled) {
            self.l2_misses += 1;
            return null;
        }
        const s_idx = slot.idx();
        const c = &self.caches[s_idx];
        if (input.run_mode == .perform_layout) {
            if (c.final_entry.flags != NodeCache.VALID or self.meta[s_idx].has_escaping_oof() or
                self.meta[s_idx].is_dirty() or self.meta[s_idx].has_descendant_dirty())
            {
                self.l2_misses += 1;
                return null;
            }
            const kh = CacheBucketKey.make(input).hash64();
            if (c.final_entry.key_hash == kh) {
                self.l2_hits += 1;
                const ex = self.box_extras[s_idx];
                return .{
                    .width = c.final_entry.width,
                    .height = c.final_entry.height,
                    .content_width = ex.content_width,
                    .content_height = ex.content_height,
                    .first_baseline = c.final_entry.first_baseline,
                };
            }
            self.l2_misses += 1;
            return null;
        }
        // compute_size
        if (c.m0.flags != NodeCache.VALID and c.overflow_idx == NodeCache.NONE) {
            self.l2_misses += 1;
            return null;
        }
        const key = CacheBucketKey.make(input);
        const kh = key.hash64();
        if (c.m0.flags == NodeCache.VALID and c.m0.key_hash == kh) {
            self.l2_hits += 1;
            return .{
                .width = c.m0.width,
                .height = c.m0.height,
                .content_width = c.m0.width,
                .content_height = c.m0.height,
                .first_baseline = c.m0.first_baseline,
            };
        }
        if (c.overflow_idx != NodeCache.NONE) {
            const slab = &self.cache_overflow_pool.items[c.overflow_idx];
            for (slab.entries) |e| {
                if (e.valid == NodeCache.VALID and e.key.eql(key)) {
                    self.l2_hits += 1;
                    return .{
                        .width = e.width,
                        .height = e.height,
                        .content_width = e.width,
                        .content_height = e.height,
                        .first_baseline = e.first_baseline,
                    };
                }
            }
        }
        self.l2_misses += 1;
        return null;
    }

    /// Probes `final_entry` for the root fast path even when `FLAG_DESCENDANT_DIRTY` is set.
    pub inline fn probe_root_descendant_cache(
        self: *LayoutStore,
        slot: SlotId,
        input: LayoutInput,
    ) ?LayoutOutput {
        if (!self.l2_cache_enabled) return null;
        const s_idx = slot.idx();
        const c = &self.caches[s_idx];
        if (c.final_entry.flags != NodeCache.VALID or self.meta[s_idx].has_escaping_oof()) {
            return null;
        }
        const kh = CacheBucketKey.make(input).hash64();
        if (c.final_entry.key_hash != kh) return null;
        self.l2_hits += 1;
        const ex = self.box_extras[s_idx];
        return .{
            .width = c.final_entry.width,
            .height = c.final_entry.height,
            .content_width = ex.content_width,
            .content_height = ex.content_height,
            .first_baseline = c.final_entry.first_baseline,
        };
    }

    pub fn store_node_cache(
        self: *LayoutStore,
        slot: SlotId,
        input: LayoutInput,
        out: LayoutOutput,
    ) void {
        if (!self.l2_cache_enabled) return;
        const s_idx = slot.idx();
        const key = CacheBucketKey.make(input);
        const kh = key.hash64();
        const c = &self.caches[s_idx];
        if (input.run_mode == .perform_layout) {
            c.final_entry = .{
                .key_hash = kh,
                .width = out.width,
                .height = out.height,
                .first_baseline = out.first_baseline,
                .flags = NodeCache.VALID,
            };
            self.meta[s_idx].set_flag(SlotMeta.FLAG_DIRTY, false);
            return;
        }
        if (c.m0.flags != NodeCache.VALID or c.m0.key_hash == kh) {
            c.m0 = .{
                .key_hash = kh,
                .width = out.width,
                .height = out.height,
                .first_baseline = out.first_baseline,
                .flags = NodeCache.VALID,
            };
            return;
        }
        if (c.overflow_idx == NodeCache.NONE) {
            const slab_id = self.cache_overflow_pool.acquire() catch return;
            self.cache_overflow_pool.items[slab_id] = .{};
            c.overflow_idx = slab_id;
        }
        const slab = &self.cache_overflow_pool.items[c.overflow_idx];
        for (&slab.entries) |*e| {
            if (e.valid != NodeCache.VALID or e.key.eql(key)) {
                e.* = .{
                    .key = key,
                    .width = out.width,
                    .height = out.height,
                    .first_baseline = out.first_baseline,
                    .valid = NodeCache.VALID,
                };
                return;
            }
        }
        const victim = slab.next_evict & 7;
        slab.next_evict +%= 1;
        slab.entries[victim] = .{
            .key = key,
            .width = out.width,
            .height = out.height,
            .first_baseline = out.first_baseline,
            .valid = NodeCache.VALID,
        };
    }

    pub fn stats(self: *const LayoutStore) StoreStats {
        const cap: usize = self.slot_capacity;
        const hot_per_slot = @sizeOf(SlotMeta) + @sizeOf(HotStyle) + @sizeOf(NodeCache) +
            @sizeOf(BoxRect) + @sizeOf(BoxExtra) + @sizeOf([2]f32) * 2 +
            @sizeOf([4]f32) + @sizeOf(u64) * 2 + @sizeOf(u32) + @sizeOf(MeasureKey);
        const hot_bytes = cap * hot_per_slot +
            (self.prev_children.len + self.curr_children.len + self.free_slots.len) *
                @sizeOf(SlotId) +
            self.scopes.memory_bytes();
        const cold_bytes = self.box_cold_pool.memory_bytes() +
            self.grid_cold_pool.memory_bytes() +
            (self.grid_tracks_bufs[0].len * 2) * @sizeOf(st.GridTrack) +
            (self.grid_repeats_bufs[0].len * 2) * @sizeOf(st.RepeatSpan) +
            self.overflow_sizes_pool.memory_bytes() +
            self.cache_overflow_pool.memory_bytes();
        const scratch_bytes = self.scratch.memory_bytes();
        const measure_bytes = self.measure_cache.memory_bytes();
        return .{
            .live_nodes = self.slot_count - self.free_len,
            .slot_capacity = self.slot_capacity,
            .box_cold_active = self.box_cold_pool.active_count(),
            .grid_cold_active = self.grid_cold_pool.active_count(),
            .overflow_sizes_active = self.overflow_sizes_pool.active_count(),
            .hot_bytes = hot_bytes,
            .cold_bytes = cold_bytes,
            .scratch_bytes = scratch_bytes,
            .measure_cache_bytes = measure_bytes,
            .total_bytes = hot_bytes + cold_bytes + scratch_bytes + measure_bytes,
            .solved_nodes_last_frame = self.solved_nodes_last_frame,
            .l1_hits = self.measure_cache.hits,
            .l1_misses = self.measure_cache.misses,
            .l2_hits = self.l2_hits,
            .l2_misses = self.l2_misses,
        };
    }
    /// Runs the iterative layout solver + cumulative device-pixel snapping (0 allocations).
    pub fn solve(
        self: *LayoutStore,
        root: SlotId,
        viewport_w: f32,
        viewport_h: f32,
        env: LayoutEnv,
        measure_ctx: ?MeasureCtx,
    ) StoreError!LayoutOutput {
        return @import("solver.zig").solve(self, root, viewport_w, viewport_h, env, measure_ctx);
    }

    /// Runs the iterative layout solver without snapping (0 allocations).
    pub fn solve_unrounded(
        self: *LayoutStore,
        root: SlotId,
        viewport_w: f32,
        viewport_h: f32,
        env: LayoutEnv,
        measure_ctx: ?MeasureCtx,
    ) StoreError!LayoutOutput {
        return @import("solver.zig").solve_unrounded(
            self,
            root,
            viewport_w,
            viewport_h,
            env,
            measure_ctx,
        );
    }

    /// Runs the iterative cumulative device-pixel snapping pass (0 allocations).
    pub fn round_tree(self: *LayoutStore, root: SlotId, env: LayoutEnv) StoreError!void {
        return @import("snap.zig").round_tree(self, root, env);
    }
};
test "levi: ScopeTable spill exhaustion preserves prior live scopes" {
    const testing = std.testing;
    var table = try ScopeTable.init(testing.allocator, 16);
    defer table.deinit(testing.allocator);

    // Fill scope A with 4 inline + 12 spilled slots so spill buffer is partially occupied.
    const scope_a = try table.get_or_create(1001);
    var i: u32 = 0;
    while (i < 16) : (i += 1) {
        try table.push_slot(scope_a, @fromBackingInt(@intCast(i + 1)));
    }
    const spill_cap: usize = table.spill_bufs[0].len;

    // Fill scope B until CapacityExceeded triggers compact_spills_for_grow failure.
    const scope_b = try table.get_or_create(2002);
    var hit_cap = false;
    var j: u32 = 0;
    while (j < spill_cap + 16) : (j += 1) {
        table.push_slot(scope_b, @fromBackingInt(@intCast(1000 + j))) catch |err| {
            try testing.expectEqual(error.CapacityExceeded, err);
            hit_cap = true;
            break;
        };
    }
    try testing.expect(hit_cap);

    // Scope A must still resolve every original slot intact after the failed compaction.
    const found_a = try table.get_or_create(1001);
    i = 0;
    while (i < 16) : (i += 1) {
        try testing.expectEqual(
            @as(SlotId, @fromBackingInt(@intCast(i + 1))),
            table.slot_at(found_a, @intCast(i)),
        );
    }
}
test "levi: percent and shrinkable nodes are not treated as fixed-size boundaries" {
    const testing = std.testing;
    const env: LayoutEnv = .{};

    // Case 1: percent-sized child inside auto-sized parent resolves to content size.
    var warm = try LayoutStore.init(testing.allocator, .{ .slot_capacity = 64 });
    defer warm.deinit(testing.allocator);
    var cold = try LayoutStore.init(testing.allocator, .{ .slot_capacity = 64 });
    defer cold.deinit(testing.allocator);
    cold.set_cache_enabled(false);

    const build_pct = struct {
        fn run(s: *LayoutStore, leaf_w: f32, leaf_h: f32) !SlotId {
            s.begin_frame(env, 0);
            const leaf_s = Style.flex_row().w_px(leaf_w).h_px(leaf_h);
            const leaf = try s.acquire_leaf(1, leaf_s, .{});
            var pct_style = Style.flex_col();
            pct_style.width = .from_percent(1.0);
            pct_style.height = .from_percent(1.0);
            pct_style.flex_shrink = 0;
            const mid = try s.acquire_node(2, pct_style, &.{leaf});
            const root = try s.acquire_node(3, Style.flex_col(), &.{mid});
            _ = try s.solve(root, 400, 400, env, null);
            s.end_frame();
            return root;
        }
    }.run;

    _ = try build_pct(&warm, 40, 20);
    const warm_root = try build_pct(&warm, 120, 60);
    const cold_root = try build_pct(&cold, 120, 60);
    try testing.expectEqual(cold.boxes[cold_root.idx()], warm.boxes[warm_root.idx()]);

    // Case 2: shrinkable fixed item whose child grows above container width.
    const build_shrink = struct {
        fn run(s: *LayoutStore, leaf_w: f32) !SlotId {
            s.begin_frame(env, 0);
            const leaf_s = Style.flex_row().w_px(leaf_w).h_px(20);
            const leaf = try s.acquire_leaf(10, leaf_s, .{});
            var item_style = Style.flex_row().w_px(100).h_px(40);
            item_style.flex_shrink = 1;
            const item = try s.acquire_node(11, item_style, &.{leaf});
            const peer_s = Style.flex_row().w_px(100).h_px(40);
            const peer = try s.acquire_leaf(12, peer_s, .{});
            const root_s = Style.flex_row().w_px(120).h_px(40);
            const root = try s.acquire_node(13, root_s, &.{ item, peer });
            _ = try s.solve(root, 120, 40, env, null);
            s.end_frame();
            return item;
        }
    }.run;

    _ = try build_shrink(&warm, 20);
    const warm_item = try build_shrink(&warm, 90);
    const cold_item = try build_shrink(&cold, 90);
    try testing.expectEqual(cold.boxes[cold_item.idx()], warm.boxes[warm_item.idx()]);
}

test "levi: deep dirty-descendant chain falls back cleanly past 64-slot stack" {
    const testing = std.testing;
    const env: LayoutEnv = .{};

    var warm = try LayoutStore.init(testing.allocator, .{ .slot_capacity = 256 });
    defer warm.deinit(testing.allocator);
    var cold = try LayoutStore.init(testing.allocator, .{ .slot_capacity = 256 });
    defer cold.deinit(testing.allocator);
    cold.set_cache_enabled(false);

    const build_deep = struct {
        fn run(s: *LayoutStore, leaf_h: f32) !struct { root: SlotId, leaf: SlotId } {
            s.begin_frame(env, 0);
            const leaf_s = Style.flex_row().w_px(30).h_px(leaf_h);
            const leaf = try s.acquire_leaf(1, leaf_s, .{});
            var box_s = Style.flex_col().w_px(100).h_px(100);
            box_s.flex_shrink = 0;
            var cur = try s.acquire_node(2, box_s, &.{leaf});
            var d: u32 = 3;
            while (d < 74) : (d += 1) {
                const sib = try s.acquire_leaf(d * 100 + 1, box_s, .{});
                const parent_s = Style.flex_col().w_px(200).h_px(200);
                cur = try s.acquire_node(d, parent_s, &.{ cur, sib });
            }
            _ = try s.solve(cur, 200, 200, env, null);
            s.end_frame();
            return .{ .root = cur, .leaf = leaf };
        }
    }.run;
    _ = try build_deep(&warm, 10);
    const w_res = try build_deep(&warm, 45);
    const c_res = try build_deep(&cold, 45);
    try testing.expectEqual(cold.boxes[c_res.root.idx()], warm.boxes[w_res.root.idx()]);
    try testing.expectEqual(cold.boxes[c_res.leaf.idx()], warm.boxes[w_res.leaf.idx()]);
}
