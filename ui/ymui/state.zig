//! The retained element state: a value of any small type by (element id, slot), kept from
//! frame to frame. A value that no frame reads for `keep_frames` frames is dropped at the end
//! of a frame. A read with another type than the stored one is an error (`TypeMismatch`), in
//! every build mode: the check costs one compare.
//!
//! The values live in fixed slots taken at init, so the store does not allocate after init and
//! a pointer from `get` stays valid until the next `sweep` or `deinit`.

const std = @import("std");
const Id = @import("id.zig").Id;

const assert = std.debug.assert;

/// The largest value a slot holds. A larger state belongs in the app's own data.
pub const value_bytes_max = 64;
pub const value_align_max = 16;

pub const Key = struct {
    id: Id,
    /// Tells apart the states of one element (for example its scroll and its animation).
    slot: u32 = 0,
};

const SlotIndex = enum(u32) { none = std.math.maxInt(u32), _ };

const Slot = struct {
    bytes: [value_bytes_max]u8 align(value_align_max),
    type_hash: u64,
    key: Key,
    last_frame: u64,
    in_use: bool,
    next_free: SlotIndex,
    value_len: u8 = 0,
};

pub const Error = error{ StateFull, TypeMismatch };

pub const Store = struct {
    slots: []Slot,
    map: std.AutoHashMapUnmanaged(Key, u32),
    free: SlotIndex,
    used: u32,
    keep_frames: u32,
    frame: u64 = 0,

    pub fn init(gpa: std.mem.Allocator, slots_max: u32, keep_frames: u32) error{OutOfMemory}!Store {
        assert(slots_max > 0);
        const slots = try gpa.alloc(Slot, slots_max);
        errdefer gpa.free(slots);
        var map: std.AutoHashMapUnmanaged(Key, u32) = .empty;
        try map.ensureTotalCapacity(gpa, slots_max);
        for (slots, 0..) |*slot, index| {
            const next: u32 = @intCast(index + 1);
            slot.next_free = if (next < slots_max) @fromBackingInt(next) else .none;
            slot.in_use = false;
        }
        return .{
            .slots = slots,
            .map = map,
            .free = @fromBackingInt(0),
            .used = 0,
            .keep_frames = keep_frames,
        };
    }

    pub fn deinit(store: *Store, gpa: std.mem.Allocator) void {
        store.map.deinit(gpa);
        gpa.free(store.slots);
        store.* = undefined;
    }

    pub fn count(store: *const Store) u32 {
        return store.used;
    }

    /// Reads an existing value of `T` at `key` without taking a slot or touching its lifetime.
    pub fn peek(store: *const Store, comptime T: type, key: Key) ?*const T {
        comptime assert(@sizeOf(T) <= value_bytes_max);
        comptime assert(@alignOf(T) <= value_align_max);
        const type_hash = comptime std.hash.Wyhash.hash(0, @typeName(T));
        const index = store.map.get(key) orelse return null;
        const slot = &store.slots[index];
        if (slot.type_hash != type_hash) return null;
        return @ptrCast(&slot.bytes);
    }

    /// The value of `T` at `key`; `initial` when the key holds none. The read marks it used.
    pub fn get(store: *Store, comptime T: type, key: Key, initial: T) Error!*T {
        comptime assert(@sizeOf(T) <= value_bytes_max);
        comptime assert(@alignOf(T) <= value_align_max);
        const type_hash = comptime std.hash.Wyhash.hash(0, @typeName(T));
        if (store.map.get(key)) |index| {
            const slot = &store.slots[index];
            if (slot.type_hash != type_hash) return error.TypeMismatch;
            slot.last_frame = store.frame;
            return @ptrCast(&slot.bytes);
        }
        if (store.free == .none) return error.StateFull;
        const index = @backingInt(store.free);
        const slot = &store.slots[index];
        store.free = slot.next_free;
        slot.* = .{
            .bytes = undefined,
            .type_hash = type_hash,
            .key = key,
            .last_frame = store.frame,
            .in_use = true,
            .next_free = .none,
            .value_len = @intCast(@sizeOf(T)),
        };
        store.map.putAssumeCapacityNoClobber(key, index);
        store.used += 1;
        const value: *T = @ptrCast(&slot.bytes);
        value.* = initial;
        return value;
    }

    /// The value of `T` at `key`, or null when the key holds none. The read marks it used.
    pub fn find(store: *Store, comptime T: type, key: Key) Error!?*T {
        const type_hash = comptime std.hash.Wyhash.hash(0, @typeName(T));
        const index = store.map.get(key) orelse return null;
        const slot = &store.slots[index];
        if (slot.type_hash != type_hash) return error.TypeMismatch;
        slot.last_frame = store.frame;
        return @ptrCast(&slot.bytes);
    }

    /// Marks `key` as accessed in the current frame so `sweep()` retains it across cached replays.
    pub fn touch(store: *Store, key: Key) bool {
        const index = store.map.get(key) orelse return false;
        const slot = &store.slots[index];
        if (!slot.in_use) return false;
        slot.last_frame = store.frame;
        return true;
    }

    /// Computes a deterministic hash of the stored bytes and type at `key`, or null if absent.
    pub fn value_hash(store: *const Store, key: Key) ?u64 {
        const index = store.map.get(key) orelse return null;
        const slot = &store.slots[index];
        if (!slot.in_use) return null;
        var hasher = std.hash.Wyhash.init(slot.type_hash);
        hasher.update(slot.bytes[0..slot.value_len]);
        return hasher.final();
    }

    /// Ends a frame: drops the values that no frame read in the last `keep_frames + 1` frames.
    pub fn sweep(store: *Store) void {
        for (store.slots, 0..) |*slot, index| {
            if (!slot.in_use) continue;
            if (slot.last_frame + store.keep_frames >= store.frame) continue;
            assert(store.map.remove(slot.key));
            slot.in_use = false;
            slot.next_free = store.free;
            store.free = @fromBackingInt(@as(u32, @intCast(index)));
            store.used -= 1;
        }
        store.frame += 1;
    }
};

test "ymui state: a value stays while frames read it and goes when they stop" {
    var store: Store = try .init(std.testing.allocator, 4, 0);
    defer store.deinit(std.testing.allocator);
    const key: Key = .{ .id = @fromBackingInt(7) };
    const scroll = try store.get(f32, key, 0);
    scroll.* = 12;
    store.sweep();
    try std.testing.expectEqual(12, (try store.get(f32, key, 0)).*);
    store.sweep();
    try std.testing.expectEqual(1, store.count());
    // No read in this frame: the value goes at its end.
    store.sweep();
    try std.testing.expectEqual(0, store.count());
    try std.testing.expectEqual(0, (try store.get(f32, key, 0)).*);
}

test "ymui state: keep_frames keeps an unread value longer" {
    var store: Store = try .init(std.testing.allocator, 4, 2);
    defer store.deinit(std.testing.allocator);
    const key: Key = .{ .id = @fromBackingInt(7) };
    (try store.get(u32, key, 0)).* = 5;
    store.sweep();
    store.sweep();
    store.sweep();
    try std.testing.expectEqual(1, store.count());
    store.sweep();
    try std.testing.expectEqual(0, store.count());
}

test "ymui state: a read with another type fails" {
    var store: Store = try .init(std.testing.allocator, 4, 0);
    defer store.deinit(std.testing.allocator);
    const key: Key = .{ .id = @fromBackingInt(7) };
    _ = try store.get(u32, key, 1);
    try std.testing.expectError(error.TypeMismatch, store.get(i32, key, 1));
    try std.testing.expectError(error.TypeMismatch, store.find(i32, key));
    try std.testing.expectEqual(1, (try store.find(u32, key)).?.*);
    // Another slot of the same element is another value.
    _ = try store.get(i32, .{ .id = key.id, .slot = 1 }, 1);
}

test "ymui state: the store has a limit" {
    var store: Store = try .init(std.testing.allocator, 2, 0);
    defer store.deinit(std.testing.allocator);
    _ = try store.get(u8, .{ .id = @fromBackingInt(1) }, 0);
    _ = try store.get(u8, .{ .id = @fromBackingInt(2) }, 0);
    try std.testing.expectError(error.StateFull, store.get(u8, .{ .id = @fromBackingInt(3) }, 0));
    // A dropped value frees its slot.
    store.sweep();
    store.sweep();
    _ = try store.get(u8, .{ .id = @fromBackingInt(3) }, 0);
}
