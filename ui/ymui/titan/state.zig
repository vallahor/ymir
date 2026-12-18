//! Keyed retained state: per-element values that live across frames, keyed by
//! (element id, type id, tag). The store is a fixed-capacity slab taken once at init (a small
//! tier of 64-byte slots and a medium tier of 256-byte slots, both 16-byte aligned) with an
//! open-addressing index. A value unseen for more than `keep_frames` frames is evicted at
//! `end_frame`. No call after `init` allocates.

const std = @import("std");
const ymui = @import("ymui");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const Id = ymui.Id;

pub const SMALL_SLOT_BYTES: u32 = 64;
pub const MEDIUM_SLOT_BYTES: u32 = 256;
pub const SLOT_ALIGN: u32 = 16;
/// The most slots of both tiers together.
pub const STATE_SLOTS_MAX: u32 = 1 << 20;
/// The most keys one `begin_recording` .. `end_recording` span records (for `titan.cached`).
pub const RECORDED_KEYS_MAX: u32 = 64;

/// A unique number per type. The marker struct names `T` in a declaration, so the compiler
/// keeps one marker (and one `tag` global) per type, also for types of identical layout.
pub const TypeId = enum(usize) { _ };

pub fn type_id(comptime T: type) TypeId {
    const Marker = struct {
        pub const Target = T;
        var tag: u8 = 0;
    };
    comptime assert(Marker.Target == T);
    return @fromBackingInt(@intFromPtr(&Marker.tag));
}

pub const StateKey = struct {
    id: Id,
    type_id: TypeId,
    tag: u32 = 0,

    pub fn eql(a: StateKey, b: StateKey) bool {
        return a.id == b.id and a.type_id == b.type_id and a.tag == b.tag;
    }

    fn hash(key: StateKey) u64 {
        var h: std.hash.Wyhash = .init(0x7a17a);
        const id: u64 = @backingInt(key.id);
        const tid: usize = @backingInt(key.type_id);
        h.update(std.mem.asBytes(&id));
        h.update(std.mem.asBytes(&tid));
        h.update(std.mem.asBytes(&key.tag));
        return h.final();
    }
};

pub const SlabTier = enum(u8) { small, medium };

pub const StoreConfig = struct {
    small_slots_max: u32 = 256,
    medium_slots_max: u32 = 64,
    /// A value survives this many frames in which no code asked for it.
    keep_frames: u32 = 2,
};

pub const Error = error{ StateFull, TypeMismatch };

pub const StateInspectEntry = struct {
    key: StateKey,
    tier: SlabTier,
    type_name: []const u8,
    size_bytes: u16,
    last_frame: u64,
    age_frames: u64,
    kept_alive_by_cache: bool,
};

const SmallSlot = struct { bytes: [SMALL_SLOT_BYTES]u8 align(SLOT_ALIGN) };
const MediumSlot = struct { bytes: [MEDIUM_SLOT_BYTES]u8 align(SLOT_ALIGN) };

const Handle = struct {
    tier: SlabTier,
    index: u32,
};

const Meta = struct {
    key: StateKey,
    last_frame: u64,
    /// `@typeName` of the value: static text, shown by the inspector only.
    type_name: []const u8,
    size_bytes: u16,
    align_bytes: u8,
    /// The `deinit` of the value type, a comptime-known function.
    deinit_fn: ?*const fn (*anyopaque) void,
    live_index: u32,
    kept_alive_by_cache: bool,
};

const Entry = struct {
    used: bool = false,
    key: StateKey = undefined,
    handle: Handle = undefined,
};

pub const KeyedStateStore = struct {
    config: StoreConfig,
    frame: u64,
    small: []SmallSlot,
    medium: []MediumSlot,
    small_meta: []Meta,
    medium_meta: []Meta,
    small_free: []u32,
    small_free_len: u32,
    medium_free: []u32,
    medium_free_len: u32,
    live: []Handle,
    live_len: u32,
    table: []Entry,
    recorded: [RECORDED_KEYS_MAX]StateKey,
    recorded_len: u32,
    recording: bool,
    evictions: u32,

    pub fn init(gpa: Allocator, config: StoreConfig) Allocator.Error!KeyedStateStore {
        assert(config.small_slots_max > 0);
        assert(config.medium_slots_max > 0);
        assert(config.small_slots_max + config.medium_slots_max <= STATE_SLOTS_MAX);
        const total = config.small_slots_max + config.medium_slots_max;
        const small = try gpa.alloc(SmallSlot, config.small_slots_max);
        errdefer gpa.free(small);
        const medium = try gpa.alloc(MediumSlot, config.medium_slots_max);
        errdefer gpa.free(medium);
        const small_meta = try gpa.alloc(Meta, config.small_slots_max);
        errdefer gpa.free(small_meta);
        const medium_meta = try gpa.alloc(Meta, config.medium_slots_max);
        errdefer gpa.free(medium_meta);
        const small_free = try gpa.alloc(u32, config.small_slots_max);
        errdefer gpa.free(small_free);
        const medium_free = try gpa.alloc(u32, config.medium_slots_max);
        errdefer gpa.free(medium_free);
        const live = try gpa.alloc(Handle, total);
        errdefer gpa.free(live);
        const table = try gpa.alloc(Entry, std.math.ceilPowerOfTwoAssert(u32, total * 2));
        errdefer gpa.free(table);
        @memset(table, .{});
        for (small_free, 0..) |*slot, i| slot.* = @intCast(small_free.len - 1 - i);
        for (medium_free, 0..) |*slot, i| slot.* = @intCast(medium_free.len - 1 - i);
        return .{
            .config = config,
            .frame = 0,
            .small = small,
            .medium = medium,
            .small_meta = small_meta,
            .medium_meta = medium_meta,
            .small_free = small_free,
            .small_free_len = config.small_slots_max,
            .medium_free = medium_free,
            .medium_free_len = config.medium_slots_max,
            .live = live,
            .live_len = 0,
            .table = table,
            .recorded = undefined,
            .recorded_len = 0,
            .recording = false,
            .evictions = 0,
        };
    }

    pub fn deinit(store: *KeyedStateStore, gpa: Allocator) void {
        for (store.live[0..store.live_len]) |handle| store.run_deinit(handle);
        gpa.free(store.table);
        gpa.free(store.live);
        gpa.free(store.medium_free);
        gpa.free(store.small_free);
        gpa.free(store.medium_meta);
        gpa.free(store.small_meta);
        gpa.free(store.medium);
        gpa.free(store.small);
        store.* = undefined;
    }

    pub fn begin_frame(store: *KeyedStateStore) void {
        store.frame += 1;
    }

    /// Evicts each value unseen for more than `keep_frames` frames; returns the count.
    pub fn end_frame(store: *KeyedStateStore) u32 {
        var evicted: u32 = 0;
        var i: u32 = store.live_len;
        while (i > 0) {
            i -= 1;
            const meta = store.meta_of(store.live[i]);
            if (store.frame - meta.last_frame > store.config.keep_frames) {
                store.evict(i);
                evicted += 1;
            }
        }
        store.evictions += evicted;
        return evicted;
    }

    /// The value of `key`, made from `initial` the first time. A full tier (and, for a small
    /// value, a full medium tier too) is `error.StateFull`; no live slot changes then.
    pub fn get_or_init(
        store: *KeyedStateStore,
        comptime T: type,
        key: StateKey,
        initial: T,
    ) Error!*T {
        comptime check_type(T);
        if (key.type_id != type_id(T)) return error.TypeMismatch;
        if (store.find(key)) |entry| {
            const meta = store.meta_of_mut(entry.handle);
            try check_meta(T, meta, key);
            store.mark_seen(meta);
            return store.value_ptr(T, entry.handle);
        }
        const tier: SlabTier = if (@sizeOf(T) <= SMALL_SLOT_BYTES) .small else .medium;
        const handle = store.take_slot(tier) orelse return error.StateFull;
        assert(@sizeOf(T) <= tier_bytes(handle.tier));
        const meta = store.meta_of_mut(handle);
        meta.* = .{
            .key = key,
            .last_frame = store.frame,
            .type_name = @typeName(T),
            .size_bytes = @sizeOf(T),
            .align_bytes = @alignOf(T),
            .deinit_fn = deinit_of(T),
            .live_index = store.live_len,
            .kept_alive_by_cache = false,
        };
        store.live[store.live_len] = handle;
        store.live_len += 1;
        store.insert(key, handle);
        const ptr = store.value_ptr(T, handle);
        ptr.* = initial;
        if (store.recording) store.record(key);
        return ptr;
    }

    /// The value of `key` if it lives, without marking it seen.
    pub fn peek(store: *KeyedStateStore, comptime T: type, key: StateKey) Error!?*T {
        comptime check_type(T);
        if (key.type_id != type_id(T)) return error.TypeMismatch;
        const entry = store.find(key) orelse return null;
        try check_meta(T, store.meta_of(entry.handle), key);
        return store.value_ptr(T, entry.handle);
    }

    /// Marks `key` seen this frame; false when it does not live.
    pub fn touch(store: *KeyedStateStore, key: StateKey) bool {
        const entry = store.find(key) orelse return false;
        const meta = store.meta_of_mut(entry.handle);
        meta.last_frame = store.frame;
        return true;
    }

    /// Keeps the values of a skipped cached subtree alive; returns the count still live.
    pub fn touch_keys(store: *KeyedStateStore, keys: []const StateKey) u32 {
        var count: u32 = 0;
        for (keys) |key| {
            const entry = store.find(key) orelse continue;
            const meta = store.meta_of_mut(entry.handle);
            meta.last_frame = store.frame;
            meta.kept_alive_by_cache = true;
            count += 1;
        }
        return count;
    }

    pub fn begin_recording(store: *KeyedStateStore) void {
        assert(!store.recording);
        store.recording = true;
        store.recorded_len = 0;
    }

    /// The keys seen since `begin_recording`; valid until the next `begin_recording`.
    pub fn end_recording(store: *KeyedStateStore) []const StateKey {
        assert(store.recording);
        store.recording = false;
        return store.recorded[0..store.recorded_len];
    }

    pub fn live_count(store: *const KeyedStateStore) u32 {
        return store.live_len;
    }

    pub fn iter_live(store: *const KeyedStateStore) LiveIterator {
        return .{ .store = store, .index = 0 };
    }

    pub const LiveIterator = struct {
        store: *const KeyedStateStore,
        index: u32,

        pub fn next(it: *LiveIterator) ?StateInspectEntry {
            if (it.index >= it.store.live_len) return null;
            const handle = it.store.live[it.index];
            it.index += 1;
            const meta = it.store.meta_of(handle);
            return .{
                .key = meta.key,
                .tier = handle.tier,
                .type_name = meta.type_name,
                .size_bytes = meta.size_bytes,
                .last_frame = meta.last_frame,
                .age_frames = it.store.frame - meta.last_frame,
                .kept_alive_by_cache = meta.kept_alive_by_cache,
            };
        }
    };

    fn check_type(comptime T: type) void {
        if (@sizeOf(T) > MEDIUM_SLOT_BYTES) {
            @compileError("titan state: " ++ @typeName(T) ++ " is larger than a medium slot");
        }
        if (@alignOf(T) > SLOT_ALIGN) {
            @compileError("titan state: " ++ @typeName(T) ++ " needs more than 16-byte alignment");
        }
    }
    /// Checks the slot record against `T` in every build mode, so slot bytes are never read as
    /// a type they do not hold.
    fn check_meta(comptime T: type, meta: *const Meta, key: StateKey) Error!void {
        if (!meta.key.eql(key)) return error.TypeMismatch;
        if (meta.key.type_id != type_id(T)) return error.TypeMismatch;
        if (meta.size_bytes != @sizeOf(T)) return error.TypeMismatch;
        if (meta.align_bytes != @alignOf(T)) return error.TypeMismatch;
    }

    fn tier_bytes(tier: SlabTier) u32 {
        return switch (tier) {
            .small => SMALL_SLOT_BYTES,
            .medium => MEDIUM_SLOT_BYTES,
        };
    }

    fn deinit_of(comptime T: type) ?*const fn (*anyopaque) void {
        if (@typeInfo(T) != .@"struct" or !@hasDecl(T, "deinit")) return null;
        const Wrap = struct {
            fn call(ptr: *anyopaque) void {
                const value: *T = @ptrCast(@alignCast(ptr));
                value.deinit();
            }
        };
        return &Wrap.call;
    }

    fn mark_seen(store: *KeyedStateStore, meta: *Meta) void {
        meta.last_frame = store.frame;
        // A direct use again means a cached subtree no longer keeps the value alive.
        meta.kept_alive_by_cache = false;
        if (store.recording) store.record(meta.key);
    }

    fn record(store: *KeyedStateStore, key: StateKey) void {
        if (store.recorded_len >= RECORDED_KEYS_MAX) return;
        store.recorded[store.recorded_len] = key;
        store.recorded_len += 1;
    }

    fn value_ptr(store: *KeyedStateStore, comptime T: type, handle: Handle) *T {
        assert(@sizeOf(T) <= tier_bytes(handle.tier));
        const bytes: [*]align(SLOT_ALIGN) u8 = switch (handle.tier) {
            .small => &store.small[handle.index].bytes,
            .medium => &store.medium[handle.index].bytes,
        };
        return @ptrCast(bytes);
    }

    fn meta_of(store: *const KeyedStateStore, handle: Handle) *const Meta {
        return switch (handle.tier) {
            .small => &store.small_meta[handle.index],
            .medium => &store.medium_meta[handle.index],
        };
    }

    fn meta_of_mut(store: *KeyedStateStore, handle: Handle) *Meta {
        return switch (handle.tier) {
            .small => &store.small_meta[handle.index],
            .medium => &store.medium_meta[handle.index],
        };
    }

    /// A free slot of `tier`. A small value may take a medium slot when the small tier is
    /// full; the handle then names the medium tier.
    fn take_slot(store: *KeyedStateStore, tier: SlabTier) ?Handle {
        if (tier == .small and store.small_free_len > 0) {
            store.small_free_len -= 1;
            return .{ .tier = .small, .index = store.small_free[store.small_free_len] };
        }
        if (store.medium_free_len == 0) return null;
        store.medium_free_len -= 1;
        return .{ .tier = .medium, .index = store.medium_free[store.medium_free_len] };
    }

    fn run_deinit(store: *KeyedStateStore, handle: Handle) void {
        const meta = store.meta_of(handle);
        const deinit_fn = meta.deinit_fn orelse return;
        const bytes: *anyopaque = switch (handle.tier) {
            .small => @ptrCast(&store.small[handle.index].bytes),
            .medium => @ptrCast(&store.medium[handle.index].bytes),
        };
        deinit_fn(bytes);
    }

    fn evict(store: *KeyedStateStore, live_index: u32) void {
        assert(live_index < store.live_len);
        const handle = store.live[live_index];
        store.run_deinit(handle);
        store.remove(store.meta_of(handle).key);
        switch (handle.tier) {
            .small => {
                store.small_free[store.small_free_len] = handle.index;
                store.small_free_len += 1;
            },
            .medium => {
                store.medium_free[store.medium_free_len] = handle.index;
                store.medium_free_len += 1;
            },
        }
        const last = store.live_len - 1;
        if (live_index != last) {
            const moved = store.live[last];
            store.live[live_index] = moved;
            store.meta_of_mut(moved).live_index = live_index;
        }
        store.live_len = last;
    }

    fn mask(store: *const KeyedStateStore) usize {
        return store.table.len - 1;
    }

    fn find(store: *const KeyedStateStore, key: StateKey) ?*const Entry {
        var i: usize = @intCast(key.hash() & store.mask());
        for (0..store.table.len) |_| {
            const entry = &store.table[i];
            if (!entry.used) return null;
            if (entry.key.eql(key)) return entry;
            i = (i + 1) & store.mask();
        }
        return null;
    }

    fn insert(store: *KeyedStateStore, key: StateKey, handle: Handle) void {
        var i: usize = @intCast(key.hash() & store.mask());
        for (0..store.table.len) |_| {
            if (!store.table[i].used) {
                store.table[i] = .{ .used = true, .key = key, .handle = handle };
                return;
            }
            i = (i + 1) & store.mask();
        }
        // The table holds twice the slot count, so a free entry always exists.
        unreachable;
    }

    /// Removes `key` with backward-shift deletion (no tombstones).
    fn remove(store: *KeyedStateStore, key: StateKey) void {
        const m = store.mask();
        var hole: usize = @intCast(key.hash() & m);
        var found = false;
        for (0..store.table.len) |_| {
            if (!store.table[hole].used) break;
            if (store.table[hole].key.eql(key)) {
                found = true;
                break;
            }
            hole = (hole + 1) & m;
        }
        assert(found);
        var j = hole;
        for (0..store.table.len) |_| {
            j = (j + 1) & m;
            if (!store.table[j].used) break;
            const home: usize = @intCast(store.table[j].key.hash() & m);
            if (((j -% home) & m) >= ((j -% hole) & m)) {
                store.table[hole] = store.table[j];
                hole = j;
            }
        }
        store.table[hole] = .{};
    }
};

test "titan: type_id differs for types of identical layout" {
    const A = struct { x: u32 };
    const B = struct { x: u32 };
    const anon_a = @TypeOf(.{ .x = @as(u32, 1) });
    const anon_b = struct { x: u32 = 0 };
    try std.testing.expect(type_id(A) != type_id(B));
    try std.testing.expect(type_id(A) != type_id(anon_a));
    try std.testing.expect(type_id(anon_a) != type_id(anon_b));
    try std.testing.expect(type_id(u32) != type_id(i32));
    try std.testing.expectEqual(type_id(A), type_id(A));
}

test "titan: keyed state lives across frames and is evicted when unseen" {
    const Counter = struct { value: u32 };
    const Big = struct { bytes: [200]u8 };
    var store: KeyedStateStore = try .init(
        std.testing.allocator,
        .{ .small_slots_max = 4, .medium_slots_max = 2 },
    );
    defer store.deinit(std.testing.allocator);
    const id_a: Id = @fromBackingInt(11);
    const id_b: Id = @fromBackingInt(12);

    store.begin_frame();
    const a = try store.get_or_init(
        Counter,
        .{ .id = id_a, .type_id = type_id(Counter) },
        .{ .value = 1 },
    );
    a.value += 1;
    const big = try store.get_or_init(
        Big,
        .{ .id = id_b, .type_id = type_id(Big) },
        .{ .bytes = @splat(7) },
    );
    try std.testing.expectEqual(7, big.bytes[199]);
    try std.testing.expectEqual(0, store.end_frame());

    store.begin_frame();
    const again = try store.get_or_init(
        Counter,
        .{ .id = id_a, .type_id = type_id(Counter) },
        .{ .value = 1 },
    );
    try std.testing.expectEqual(2, again.value);
    try std.testing.expectEqual(2, store.live_count());
    var it = store.iter_live();
    var medium_seen: u32 = 0;
    while (it.next()) |entry| {
        if (entry.tier == .medium) medium_seen += 1;
    }
    try std.testing.expectEqual(1, medium_seen);
    _ = store.end_frame();

    // `Counter` stays seen; `Big` is unseen for keep_frames + 1 frames and goes.
    var evicted: u32 = 0;
    for (0..4) |_| {
        store.begin_frame();
        _ = try store.get_or_init(
            Counter,
            .{ .id = id_a, .type_id = type_id(Counter) },
            .{ .value = 1 },
        );
        evicted += store.end_frame();
    }
    try std.testing.expectEqual(1, evicted);
    try std.testing.expectEqual(1, store.live_count());
    try std.testing.expectEqual(
        null,
        try store.peek(Big, .{ .id = id_b, .type_id = type_id(Big) }),
    );
}

test "titan: keyed state reports a full slab and keeps touched keys" {
    var store: KeyedStateStore = try .init(
        std.testing.allocator,
        .{ .small_slots_max = 1, .medium_slots_max = 1 },
    );
    defer store.deinit(std.testing.allocator);
    store.begin_frame();
    store.begin_recording();
    _ = try store.get_or_init(u32, .{ .id = @fromBackingInt(1), .type_id = type_id(u32) }, 1);
    _ = try store.get_or_init(u32, .{ .id = @fromBackingInt(2), .type_id = type_id(u32) }, 2);
    const keys = store.end_recording();
    try std.testing.expectEqual(2, keys.len);
    try std.testing.expectError(
        error.StateFull,
        store.get_or_init(u32, .{ .id = @fromBackingInt(3), .type_id = type_id(u32) }, 3),
    );
    var copy: [2]StateKey = undefined;
    @memcpy(&copy, keys);
    for (0..5) |_| {
        store.begin_frame();
        try std.testing.expectEqual(2, store.touch_keys(&copy));
        try std.testing.expectEqual(0, store.end_frame());
    }
    var it = store.iter_live();
    try std.testing.expect(it.next().?.kept_alive_by_cache);
}

test "titan: keyed state does not allocate after init" {
    var failing: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    var store: KeyedStateStore = try .init(
        failing.allocator(),
        .{ .small_slots_max = 16, .medium_slots_max = 2 },
    );
    defer store.deinit(failing.allocator());
    failing.fail_index = failing.alloc_index;
    for (0..32) |frame| {
        store.begin_frame();
        for (0..4) |i| {
            const id: Id = @fromBackingInt(i + 1 + (frame % 3) * 4);
            const v = try store.get_or_init(u64, .{ .id = id, .type_id = type_id(u64) }, 0);
            v.* += 1;
        }
        _ = store.end_frame();
    }
    try std.testing.expect(!failing.has_induced_failure);
}
test "titan: keyed state keeps small values apart when they spill into the medium tier" {
    var store: KeyedStateStore = try .init(
        std.testing.allocator,
        .{ .small_slots_max = 1, .medium_slots_max = 4, .keep_frames = 1 },
    );
    defer store.deinit(std.testing.allocator);
    const COUNT = 5;
    store.begin_frame();
    for (0..COUNT) |i| {
        const key: StateKey = .{ .id = @fromBackingInt(i + 1), .type_id = type_id(u32) };
        const value = try store.get_or_init(u32, key, @intCast(100 + i));
        try std.testing.expectEqual(100 + i, value.*);
    }
    try std.testing.expectError(
        error.StateFull,
        store.get_or_init(u32, .{ .id = @fromBackingInt(99), .type_id = type_id(u32) }, 0),
    );
    // No value overwrote another.
    for (0..COUNT) |i| {
        const key: StateKey = .{ .id = @fromBackingInt(i + 1), .type_id = type_id(u32) };
        const value = (try store.peek(u32, key)).?;
        try std.testing.expectEqual(100 + i, value.*);
    }
    var medium_seen: u32 = 0;
    var it = store.iter_live();
    while (it.next()) |entry| {
        if (entry.tier == .medium) medium_seen += 1;
    }
    try std.testing.expectEqual(4, medium_seen);
    // Each slot goes back to its own tier: the store fills up again with no fault.
    for (0..3) |_| {
        store.begin_frame();
        _ = store.end_frame();
    }
    try std.testing.expectEqual(0, store.live_count());
    store.begin_frame();
    for (0..COUNT) |i| {
        const key: StateKey = .{ .id = @fromBackingInt(i + 10), .type_id = type_id(u32) };
        _ = try store.get_or_init(u32, key, 0);
    }
    try std.testing.expectEqual(COUNT, store.live_count());
}

test "titan: keyed state refuses a type that does not match the slot" {
    const A = struct { x: u32 };
    const B = struct { y: u32 };
    var store: KeyedStateStore = try .init(
        std.testing.allocator,
        .{ .small_slots_max = 2, .medium_slots_max = 1 },
    );
    defer store.deinit(std.testing.allocator);
    store.begin_frame();
    const key_b: StateKey = .{ .id = @fromBackingInt(7), .type_id = type_id(B) };
    _ = try store.get_or_init(B, key_b, .{ .y = 3 });
    // Same size and alignment, other type: refused in every build mode.
    try std.testing.expectError(error.TypeMismatch, store.peek(A, key_b));
    try std.testing.expectError(error.TypeMismatch, store.get_or_init(A, key_b, .{ .x = 0 }));
    try std.testing.expectEqual(3, (try store.peek(B, key_b)).?.y);
    try std.testing.expectEqual(1, store.live_count());
}
