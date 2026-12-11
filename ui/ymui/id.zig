//! Element ids from the call site. An id mixes the parent id (the id scope), the file, the line
//! and the column of the call and an optional key from the data. Two calls on two lines get
//! two ids; a call in a loop needs a key, or its ids repeat (the context counts and logs that).

const std = @import("std");
const clay = @import("clay.zig");

pub const Id = enum(u64) {
    none = 0,
    _,

    /// Clay's 32-bit element id: the two halves folded.
    pub fn clay_id(id: Id) clay.ElementId {
        const value = @backingInt(id);
        const folded: u32 = @truncate(value ^ (value >> 32));
        return .{ .id = if (folded == 0) 1 else folded };
    }
};

/// What tells apart the calls of one call site: a number or a text from the data.
pub const Key = union(enum) {
    none,
    number: u64,
    text: []const u8,
};

pub fn make(parent: Id, src: std.lang.SourceLocation, key: Key) Id {
    var hasher: std.hash.Wyhash = .init(@backingInt(parent));
    hasher.update(src.file);
    hasher.update(std.mem.asBytes(&src.line));
    hasher.update(std.mem.asBytes(&src.column));
    switch (key) {
        .none => {},
        .number => |number| {
            hasher.update(&.{1});
            hasher.update(std.mem.asBytes(&number));
        },
        .text => |text| {
            hasher.update(&.{2});
            hasher.update(text);
        },
    }
    const value = hasher.final();
    return @fromBackingInt(if (value == 0) 1 else value);
}

test "ymui id: two lines, two keys and two parents give two ids" {
    const first = make(.none, @src(), .none);
    const second = make(.none, @src(), .none);
    try std.testing.expect(first != second);
    const src = @src();
    try std.testing.expect(make(.none, src, .{ .number = 1 }) != make(.none, src, .{ .number = 2 }));
    try std.testing.expect(make(.none, src, .{ .text = "a" }) != make(.none, src, .{ .text = "b" }));
    try std.testing.expect(make(first, src, .none) != make(second, src, .none));
    try std.testing.expectEqual(make(first, src, .none), make(first, src, .none));
    try std.testing.expect(make(.none, src, .none).clay_id().id != 0);
}
