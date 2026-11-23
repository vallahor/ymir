//! Compile-verified examples for references/std-patterns.md (Zig 0.17.1): the std patterns
//! that no other check file compiles.
//! Run: zig test checks/idiom.zig
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

// 1. An iterator is a struct that holds the position, with `next() ?T`. Null is the end, so
// the caller writes `while (it.next()) |item|`. An item is a slice of the input: it is valid
// as long as the input, and nothing is allocated. A test that is named by a declaration, with
// no string, is the documented example of that declaration.
const FieldIterator = struct {
    text: []const u8,
    /// The start of the next field. It is one past `text.len` after the last field.
    offset: u32 = 0,

    fn init(text: []const u8) FieldIterator {
        assert(text.len < std.math.maxInt(u32)); // `offset` is a `u32`
        return .{ .text = text };
    }

    fn next(it: *FieldIterator) ?[]const u8 {
        if (it.offset > it.text.len) return null;
        const rest = it.text[it.offset..];
        const len = std.mem.findScalar(u8, rest, ',') orelse rest.len;
        it.offset += @intCast(len + 1);
        return rest[0..len];
    }
};

test FieldIterator {
    const text = "a,,bc";
    var it: FieldIterator = .init(text);
    var count: u32 = 0;
    var bytes: u32 = 0;
    while (it.next()) |field| {
        try std.testing.expect(count <= text.len); // the limit: a call consumes a separator
        count += 1;
        bytes += @intCast(field.len);
    }
    try std.testing.expectEqual(3, count);
    try std.testing.expectEqual(3, bytes);
    try std.testing.expectEqual(null, it.next()); // the end repeats
}

// 2. `init` returns the value and `deinit` frees it. Each acquire in `init` has its `errdefer`
// on the next line, so a later failure frees it. `deinit` ends with `table.* = undefined;`: a
// use after `deinit` is then a use of an undefined value, not of slices that still look valid.
const Table = struct {
    keys: []u32,
    values: []u64,

    fn init(gpa: Allocator, capacity: u32) Allocator.Error!Table {
        const keys = try gpa.alloc(u32, capacity);
        errdefer gpa.free(keys);
        const values = try gpa.alloc(u64, capacity);
        return .{ .keys = keys, .values = values };
    }

    fn deinit(table: *Table, gpa: Allocator) void {
        gpa.free(table.values);
        gpa.free(table.keys);
        table.* = undefined;
    }
};

fn table_round_trip(gpa: Allocator) !void {
    var table: Table = try .init(gpa, 8);
    defer table.deinit(gpa);
    try std.testing.expectEqual(8, table.keys.len);
    try std.testing.expectEqual(table.keys.len, table.values.len);
}

test "init frees the first allocation when the second fails, and deinit frees both" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, table_round_trip, .{});
}
