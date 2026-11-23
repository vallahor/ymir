//! Growth of the run's std lists through the raw allocator calls. `Allocator.alloc`, `free`
//! and `ArrayList.shrinkRetainingCapacity` fill new, freed and dropped memory with `undefined`
//! (0xaa) in safe builds: on the evaluator's hot lists (the byte store, tables, frames, slots,
//! value lists) that is one or two more passes over memory at each call
//! (design.md 3.10). The capacities of these lists and the bytes the run's guard counts stay those
//! of std (the byte store doubles instead, value.zig).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// `n` items of T from the arena, not filled.
pub inline fn alloc(comptime T: type, arena: Allocator, n: usize) Allocator.Error![]T {
    if (n == 0) return &.{};
    const bytes = std.math.mul(usize, @sizeOf(T), n) catch return error.OutOfMemory;
    const p = arena.rawAlloc(bytes, .of(T), @returnAddress()) orelse return error.OutOfMemory;
    const items: [*]T = @ptrCast(@alignCast(p));
    return items[0..n];
}

/// Sets `list`'s capacity to `capacity` (at least its length): in place when the arena can,
/// else a new buffer, a copy of the items and the old buffer given back.
pub fn list_capacity(
    comptime T: type,
    list: *std.ArrayList(T),
    arena: Allocator,
    capacity: usize,
) Allocator.Error!void {
    @branchHint(.unlikely);
    assert(capacity >= list.items.len);
    const ret = @returnAddress();
    const old: []u8 = @ptrCast(list.allocatedSlice());
    const bytes = std.math.mul(usize, @sizeOf(T), capacity) catch return error.OutOfMemory;
    const in_place = if (old.len > 0) arena.rawRemap(old, .of(T), bytes, ret) else null;
    const p = in_place orelse fresh: {
        const q = arena.rawAlloc(bytes, .of(T), ret) orelse return error.OutOfMemory;
        @memcpy(q[0 .. list.items.len * @sizeOf(T)], @as([]const u8, @ptrCast(list.items)));
        if (old.len > 0) arena.rawFree(old, .of(T), ret);
        break :fresh q;
    };
    list.items.ptr = @ptrCast(@alignCast(p));
    list.capacity = capacity;
}

/// Room for `n` more items, with ArrayList's growth.
pub inline fn list_unused(
    comptime T: type,
    list: *std.ArrayList(T),
    arena: Allocator,
    n: usize,
) Allocator.Error!void {
    const need = list.items.len + n;
    if (need > list.capacity) return list_capacity(
        T,
        list,
        arena,
        std.ArrayList(T).growCapacity(need),
    );
}

/// Room for one more item in a MultiArrayList, with its growth (MultiArrayList.setCapacity
/// through the raw calls).
pub inline fn multi_one(
    comptime T: type,
    list: *std.MultiArrayList(T),
    arena: Allocator,
) Allocator.Error!void {
    if (list.len < list.capacity) return;
    return multi_capacity(T, list, arena, std.MultiArrayList(T).growCapacity(list.len + 1));
}

fn multi_capacity(
    comptime T: type,
    list: *std.MultiArrayList(T),
    arena: Allocator,
    capacity: usize,
) Allocator.Error!void {
    @branchHint(.unlikely);
    const L = std.MultiArrayList(T);
    assert(capacity > list.len);
    const ret = @returnAddress();
    const p = arena.rawAlloc(
        L.capacityInBytes(capacity),
        .of(T),
        ret,
    ) orelse return error.OutOfMemory;
    const other: L = .{ .bytes = p, .len = list.len, .capacity = capacity };
    const from = list.slice();
    const to = other.slice();
    inline for (@typeInfo(T).@"struct".field_names, 0..) |name, i| {
        if (@sizeOf(@FieldType(T, name)) != 0) {
            const field: L.Field = @fromBackingInt(@intCast(i));
            @memcpy(to.items(field), from.items(field));
        }
    }
    if (list.capacity > 0) arena.rawFree(
        list.bytes[0..L.capacityInBytes(list.capacity)],
        .of(T),
        ret,
    );
    list.* = other;
}
