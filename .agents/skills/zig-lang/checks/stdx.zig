//! Compile-verified examples for SKILL.md (Zig 0.17.1): std containers, text into memory,
//! builtins and names.
//! Run: zig test checks/stdx.zig  (also with -OReleaseFast)
const std = @import("std");

// 1. Containers. Each one starts as `.empty` and takes the allocator per call.
fn order_u32(_: void, a: u32, b: u32) std.math.Order {
    return std.math.order(a, b);
}

test "array hash map, bit set, priority queue, deque" {
    const gpa = std.testing.allocator;

    var by_id: std.array_hash_map.Auto(u32, []const u8) = .empty;
    defer by_id.deinit(gpa);
    try by_id.put(gpa, 7, "seven");
    try by_id.put(gpa, 3, "three");
    try std.testing.expectEqualSlices(u32, &.{ 7, 3 }, by_id.keys()); // insertion order

    var seen: std.bit_set.Static(64) = .empty;
    seen.set(9);
    try std.testing.expectEqual(1, seen.count());

    var queue: std.PriorityQueue(u32, void, order_u32) = .empty; // the least item first
    defer queue.deinit(gpa);
    try queue.push(gpa, 5);
    try queue.push(gpa, 2);
    try std.testing.expectEqual(2, queue.pop());

    var deque: std.Deque(u32) = .empty;
    defer deque.deinit(gpa);
    try deque.pushBack(gpa, 1);
    try deque.pushFront(gpa, 0);
    try std.testing.expectEqual(0, deque.popFront());
}

// 2. Text into memory: a list, an allocation, a fixed buffer, a sentinel.
test "print into a list, an allocation and a buffer" {
    const gpa = std.testing.allocator;

    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    try text.print(gpa, "{d}-{s}", .{ 1, "a" });
    try std.testing.expectEqualStrings("1-a", text.items);

    const owned = try gpa.print("{t}:{d}", .{ std.math.Order.lt, 2 });
    defer gpa.free(owned);
    try std.testing.expectEqualStrings("lt:2", owned);

    var small: [8]u8 = undefined;
    try std.testing.expectEqualStrings("5", try std.mem.print(&small, "{d}", .{5}));
    try std.testing.expectError(error.NoSpaceLeft, std.mem.print(&small, "{d}", .{123456789}));
    const z = try std.mem.printSentinel(&small, "{s}", .{"abc"}, 0);
    try std.testing.expectEqual(0, z[z.len]);

    const copy = try gpa.dupeSentinel(u8, "abc", 0);
    defer gpa.free(copy);
    try std.testing.expectEqual([:0]u8, @TypeOf(copy));
}

// 3. Builtins and names: `@memmove` for regions that overlap, `@divCeil`, `std.lang` for the
// types of the language, `refAllDecls` to reach the tests of a file.
test "memmove, divCeil, std.lang, refAllDecls" {
    var moved = [_]u8{ 1, 2, 3, 4 };
    @memmove(moved[1..4], moved[0..3]);
    try std.testing.expectEqualSlices(u8, &.{ 1, 1, 2, 3 }, &moved);
    var count: u32 = 5;
    _ = &count;
    try std.testing.expectEqual(2, @divCeil(count, 3));
    try std.testing.expectEqual(std.lang.Type.Struct, @TypeOf(@typeInfo(struct {}).@"struct"));
    std.testing.refAllDecls(@This());
}

// 4. An untyped constant is a `comptime_int`: it takes its type from the result type.
const flag = 1;

test "untyped constant with runtime values" {
    var bits: c_int = 2;
    bits |= flag;
    var enabled = true;
    _ = &enabled;
    const chosen: c_int = if (enabled) flag else 4;
    try std.testing.expectEqual(3, bits);
    try std.testing.expectEqual(1, chosen);
}
