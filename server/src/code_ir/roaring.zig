//! A compressed set of `FileId`s: a Roaring bitmap (Chambi, Lemire, Kaser and Godin, 2016).
//! The high 16 bits of an id pick a chunk. A chunk keeps its low 16 bits in a sorted `u16`
//! array while it holds at most `ARRAY_MAX` ids, else in an 8 KiB bitmap. `RepoIrIndex` keeps
//! one set per name and role (docs/architecture/code-ir-design.md §6.3).
pub const Roaring = @This();

const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const FileId = CodeIr.FileId;

/// A chunk with more ids than this is a bitmap; a chunk with this many or fewer is an array.
pub const ARRAY_MAX: u32 = 4096;
pub const BITMAP_WORDS: u32 = 1024;
const CHUNK_IDS: u32 = 1 << 16;

comptime {
    assert(BITMAP_WORDS * 64 == CHUNK_IDS);
    // At the limit, the array and the bitmap take the same bytes.
    assert(ARRAY_MAX * @sizeOf(u16) == BITMAP_WORDS * @sizeOf(u64));
}

pub const Bitmap = struct {
    words: *[BITMAP_WORDS]u64,
    count: u32,
};

/// The ids of one chunk. Never empty: a chunk with no ids is removed.
pub const Container = union(enum) {
    array: std.ArrayList(u16),
    bitmap: Bitmap,

    fn count(container: *const Container) u32 {
        return switch (container.*) {
            .array => |array| @intCast(array.items.len),
            .bitmap => |bitmap| bitmap.count,
        };
    }

    fn contains(container: *const Container, low: u16) bool {
        return switch (container.*) {
            .array => |array| array_find(array.items, low) != null,
            .bitmap => |bitmap| bit_test(bitmap.words, low),
        };
    }

    fn deinit(container: *Container, gpa: Allocator) void {
        switch (container.*) {
            .array => |*array| array.deinit(gpa),
            .bitmap => |bitmap| gpa.destroy(bitmap.words),
        }
        container.* = undefined;
    }

    fn clone(container: *const Container, gpa: Allocator) Allocator.Error!Container {
        switch (container.*) {
            .array => |array| {
                var copy: std.ArrayList(u16) = try .initCapacity(gpa, array.items.len);
                copy.appendSliceAssumeCapacity(array.items);
                return .{ .array = copy };
            },
            .bitmap => |bitmap| {
                const words = try gpa.create([BITMAP_WORDS]u64);
                words.* = bitmap.words.*;
                return .{ .bitmap = .{ .words = words, .count = bitmap.count } };
            },
        }
    }
};

/// Sorted chunk keys; `containers[i]` holds the ids of `keys[i]`.
keys: std.ArrayList(u16) = .empty,
containers: std.ArrayList(Container) = .empty,

pub const empty: Roaring = .{};

pub fn deinit(set: *Roaring, gpa: Allocator) void {
    for (set.containers.items) |*container| container.deinit(gpa);
    set.keys.deinit(gpa);
    set.containers.deinit(gpa);
    set.* = undefined;
}

/// Removes every id and keeps the chunk lists' capacity.
pub fn clear(set: *Roaring, gpa: Allocator) void {
    for (set.containers.items) |*container| container.deinit(gpa);
    set.keys.clearRetainingCapacity();
    set.containers.clearRetainingCapacity();
}

pub fn clone(set: *const Roaring, gpa: Allocator) Allocator.Error!Roaring {
    var copy: Roaring = .empty;
    errdefer copy.deinit(gpa);
    try copy.keys.ensureTotalCapacity(gpa, set.keys.items.len);
    try copy.containers.ensureTotalCapacity(gpa, set.containers.items.len);
    for (set.keys.items, set.containers.items) |key, *container| {
        const owned = try container.clone(gpa);
        copy.keys.appendAssumeCapacity(key);
        copy.containers.appendAssumeCapacity(owned);
    }
    return copy;
}

pub fn is_empty(set: *const Roaring) bool {
    return set.keys.items.len == 0;
}

pub fn count(set: *const Roaring) u32 {
    var total: u32 = 0;
    for (set.containers.items) |*container| total += container.count();
    return total;
}

pub fn contains(set: *const Roaring, id: FileId) bool {
    const key, const low = split(id);
    const index = set.chunk_of(key) orelse return false;
    return set.containers.items[index].contains(low);
}

/// True: `id` was not in the set.
pub fn add(set: *Roaring, gpa: Allocator, id: FileId) Allocator.Error!bool {
    const key, const low = split(id);
    const index = lower_bound(set.keys.items, key);
    const found = index < set.keys.items.len and set.keys.items[index] == key;
    if (!found) {
        try set.keys.ensureUnusedCapacity(gpa, 1);
        try set.containers.ensureUnusedCapacity(gpa, 1);
        var array: std.ArrayList(u16) = try .initCapacity(gpa, 1);
        errdefer comptime unreachable;
        array.appendAssumeCapacity(low);
        set.keys.insertAssumeCapacity(index, key);
        set.containers.insertAssumeCapacity(index, .{ .array = array });
        return true;
    }
    return container_add(gpa, &set.containers.items[index], low);
}

/// True: `id` was in the set. On an error the set is not changed.
pub fn remove(set: *Roaring, gpa: Allocator, id: FileId) Allocator.Error!bool {
    const key, const low = split(id);
    const index = set.chunk_of(key) orelse return false;
    const container = &set.containers.items[index];
    switch (container.*) {
        .array => |*array| {
            const at = array_find(array.items, low) orelse return false;
            _ = array.orderedRemove(at);
        },
        .bitmap => |*bitmap| {
            if (!bit_test(bitmap.words, low)) return false;
            if (bitmap.count == ARRAY_MAX + 1) {
                // Reserve the array first: the set does not change when the reserve fails.
                var array: std.ArrayList(u16) = try .initCapacity(gpa, ARRAY_MAX);
                errdefer comptime unreachable;
                bit_clear(bitmap.words, low);
                append_bits(&array, bitmap.words);
                assert(array.items.len == ARRAY_MAX);
                gpa.destroy(bitmap.words);
                container.* = .{ .array = array };
            } else {
                bit_clear(bitmap.words, low);
                bitmap.count -= 1;
            }
        },
    }
    if (container.count() == 0) {
        container.deinit(gpa);
        _ = set.keys.orderedRemove(index);
        _ = set.containers.orderedRemove(index);
    }
    return true;
}

/// Adds every id of `other`. On an error the set holds a subset of the union that holds
/// every id it held before.
pub fn union_with(set: *Roaring, gpa: Allocator, other: *const Roaring) Allocator.Error!void {
    assert(set != other);
    for (other.keys.items, other.containers.items) |key, *other_container| {
        const index = lower_bound(set.keys.items, key);
        const found = index < set.keys.items.len and set.keys.items[index] == key;
        if (!found) {
            try set.keys.ensureUnusedCapacity(gpa, 1);
            try set.containers.ensureUnusedCapacity(gpa, 1);
            const owned = try other_container.clone(gpa);
            set.keys.insertAssumeCapacity(index, key);
            set.containers.insertAssumeCapacity(index, owned);
            continue;
        }
        const container = &set.containers.items[index];
        switch (other_container.*) {
            .array => |other_array| {
                for (other_array.items) |low| _ = try container_add(gpa, container, low);
            },
            .bitmap => |other_bitmap| {
                if (container.* == .array) try to_bitmap(gpa, container);
                const bitmap = &container.bitmap;
                var total: u32 = 0;
                for (bitmap.words, other_bitmap.words) |*word, other_word| {
                    word.* |= other_word;
                    total += @popCount(word.*);
                }
                bitmap.count = total;
            },
        }
    }
}

/// Keeps only the ids that `other` holds. On an error the set holds a superset of the
/// intersection that holds no id it did not hold before.
pub fn intersect_with(set: *Roaring, gpa: Allocator, other: *const Roaring) Allocator.Error!void {
    assert(set != other);
    const len = set.keys.items.len;
    var write: usize = 0;
    var read: usize = 0;
    defer {
        // Move the chunks not read yet (an error) next to the kept ones.
        const rest = len - read;
        if (rest > 0 and write != read) {
            @memmove(set.keys.items[write..][0..rest], set.keys.items[read..len]);
            @memmove(set.containers.items[write..][0..rest], set.containers.items[read..len]);
        }
        set.keys.shrinkRetainingCapacity(write + rest);
        set.containers.shrinkRetainingCapacity(write + rest);
    }
    while (read < len) {
        const key = set.keys.items[read];
        const container = &set.containers.items[read];
        var keep = false;
        if (other.chunk_of(key)) |other_index| {
            try container_and(gpa, container, &other.containers.items[other_index]);
            keep = container.count() > 0;
        }
        if (keep) {
            set.keys.items[write] = key;
            set.containers.items[write] = container.*;
            write += 1;
        } else {
            container.deinit(gpa);
        }
        read += 1;
    }
}

pub fn iterator(set: *const Roaring) Iterator {
    return .{ .set = set };
}

/// Gives the ids in ascending order; the set must not change while it runs.
pub const Iterator = struct {
    set: *const Roaring,
    chunk: u32 = 0,
    /// The index in an array chunk, or the next bit of a bitmap chunk.
    position: u32 = 0,

    pub fn next(it: *Iterator) ?FileId {
        const set = it.set;
        while (it.chunk < set.keys.items.len) {
            const key = set.keys.items[it.chunk];
            switch (set.containers.items[it.chunk]) {
                .array => |array| {
                    if (it.position < array.items.len) {
                        const low = array.items[it.position];
                        it.position += 1;
                        return join(key, low);
                    }
                },
                .bitmap => |bitmap| {
                    while (it.position < CHUNK_IDS) {
                        const word_index = it.position >> 6;
                        const shift: u6 = @intCast(it.position & 63);
                        const word = bitmap.words[word_index] >> shift;
                        if (word == 0) {
                            it.position = (word_index + 1) * 64;
                            continue;
                        }
                        const bit = it.position + @ctz(word);
                        it.position = bit + 1;
                        return join(key, @intCast(bit));
                    }
                },
            }
            it.chunk += 1;
            it.position = 0;
        }
        return null;
    }
};

/// The container kind of the chunk of `id`; null: no chunk. For tests of the conversions.
pub fn container_kind(set: *const Roaring, id: FileId) ?std.meta.Tag(Container) {
    const key, _ = split(id);
    const index = set.chunk_of(key) orelse return null;
    return set.containers.items[index];
}

fn chunk_of(set: *const Roaring, key: u16) ?usize {
    const index = lower_bound(set.keys.items, key);
    if (index < set.keys.items.len and set.keys.items[index] == key) return index;
    return null;
}

fn split(id: FileId) struct { u16, u16 } {
    assert(id != .none);
    const value: u32 = @backingInt(id);
    return .{ @intCast(value >> 16), @truncate(value) };
}

fn join(key: u16, low: u16) FileId {
    const value = (@as(u32, key) << 16) | low;
    assert(value != @backingInt(FileId.none));
    return @fromBackingInt(value);
}

fn lower_bound(items: []const u16, value: u16) usize {
    var low: usize = 0;
    var high: usize = items.len;
    while (low < high) {
        const middle = low + (high - low) / 2;
        if (items[middle] < value) low = middle + 1 else high = middle;
    }
    return low;
}

fn array_find(items: []const u16, value: u16) ?usize {
    const at = lower_bound(items, value);
    if (at < items.len and items[at] == value) return at;
    return null;
}

fn bit_test(words: *const [BITMAP_WORDS]u64, low: u16) bool {
    const shift: u6 = @intCast(low & 63);
    return (words[low >> 6] >> shift) & 1 == 1;
}

fn bit_clear(words: *[BITMAP_WORDS]u64, low: u16) void {
    const shift: u6 = @intCast(low & 63);
    words[low >> 6] &= ~(@as(u64, 1) << shift);
}

fn bit_set(words: *[BITMAP_WORDS]u64, low: u16) void {
    const shift: u6 = @intCast(low & 63);
    words[low >> 6] |= @as(u64, 1) << shift;
}

fn append_bits(array: *std.ArrayList(u16), words: *const [BITMAP_WORDS]u64) void {
    for (words, 0..) |word, word_index| {
        var rest = word;
        while (rest != 0) {
            const bit: u32 = @ctz(rest);
            array.appendAssumeCapacity(@intCast(word_index * 64 + bit));
            rest &= rest - 1;
        }
    }
}

fn container_add(gpa: Allocator, container: *Container, low: u16) Allocator.Error!bool {
    if (container.* == .array) {
        const array = &container.array;
        const at = lower_bound(array.items, low);
        if (at < array.items.len and array.items[at] == low) return false;
        if (array.items.len < ARRAY_MAX) {
            try array.insert(gpa, at, low);
            return true;
        }
        try to_bitmap(gpa, container);
    }
    const bitmap = &container.bitmap;
    if (bit_test(bitmap.words, low)) return false;
    bit_set(bitmap.words, low);
    bitmap.count += 1;
    return true;
}

fn to_bitmap(gpa: Allocator, container: *Container) Allocator.Error!void {
    assert(container.* == .array);
    const words = try gpa.create([BITMAP_WORDS]u64);
    errdefer comptime unreachable;
    words.* = @splat(0);
    var array = container.array;
    for (array.items) |low| bit_set(words, low);
    const total: u32 = @intCast(array.items.len);
    array.deinit(gpa);
    container.* = .{ .bitmap = .{ .words = words, .count = total } };
}

/// Keeps the ids of `container` that `other` holds; on an error `container` is not changed.
fn container_and(
    gpa: Allocator,
    container: *Container,
    other: *const Container,
) Allocator.Error!void {
    switch (container.*) {
        .array => |*array| {
            var kept: usize = 0;
            for (array.items) |low| {
                if (other.contains(low)) {
                    array.items[kept] = low;
                    kept += 1;
                }
            }
            array.shrinkRetainingCapacity(kept);
        },
        .bitmap => |*bitmap| switch (other.*) {
            .array => |other_array| {
                var array: std.ArrayList(u16) = try .initCapacity(gpa, other_array.items.len);
                errdefer comptime unreachable;
                for (other_array.items) |low| {
                    if (bit_test(bitmap.words, low)) array.appendAssumeCapacity(low);
                }
                gpa.destroy(bitmap.words);
                container.* = .{ .array = array };
            },
            .bitmap => |other_bitmap| {
                var total: u32 = 0;
                for (bitmap.words, other_bitmap.words) |word, other_word| {
                    total += @popCount(word & other_word);
                }
                if (total > ARRAY_MAX) {
                    for (bitmap.words, other_bitmap.words) |*word, other_word| word.* &= other_word;
                    bitmap.count = total;
                    return;
                }
                var array: std.ArrayList(u16) = try .initCapacity(gpa, total);
                errdefer comptime unreachable;
                for (bitmap.words, other_bitmap.words) |*word, other_word| word.* &= other_word;
                append_bits(&array, bitmap.words);
                assert(array.items.len == total);
                gpa.destroy(bitmap.words);
                container.* = .{ .array = array };
            },
        },
    }
}

fn id_of(value: u32) FileId {
    return @fromBackingInt(value);
}

test "Roaring: a chunk turns into a bitmap past 4096 ids and back at 4096" {
    const gpa = std.testing.allocator;
    var set: Roaring = .empty;
    defer set.deinit(gpa);
    for (0..ARRAY_MAX) |i| try std.testing.expect(try set.add(gpa, id_of(@intCast(i * 2))));
    try std.testing.expectEqual(.array, set.container_kind(id_of(0)).?);
    try std.testing.expect(!try set.add(gpa, id_of(0)));
    try std.testing.expect(try set.add(gpa, id_of(1)));
    try std.testing.expectEqual(.bitmap, set.container_kind(id_of(0)).?);
    try std.testing.expectEqual(ARRAY_MAX + 1, set.count());
    try std.testing.expect(set.contains(id_of(1)));
    try std.testing.expect(!set.contains(id_of(3)));
    try std.testing.expect(try set.remove(gpa, id_of(1)));
    try std.testing.expectEqual(.array, set.container_kind(id_of(0)).?);
    try std.testing.expectEqual(ARRAY_MAX, set.count());
    try std.testing.expect(!try set.remove(gpa, id_of(1)));
    var it = set.iterator();
    var expected: u32 = 0;
    while (it.next()) |id| : (expected += 2) {
        try std.testing.expectEqual(expected, @backingInt(id));
    }
    try std.testing.expectEqual(ARRAY_MAX * 2, expected);
}

test "Roaring: ids across chunks past 65536 union, intersect and remove" {
    const gpa = std.testing.allocator;
    var a: Roaring = .empty;
    defer a.deinit(gpa);
    var b: Roaring = .empty;
    defer b.deinit(gpa);
    const ids_a = [_]u32{ 3, 70_000, 200_000, 1 << 20 };
    const ids_b = [_]u32{ 3, 65_536, 200_000, 9 };
    for (ids_a) |v| _ = try a.add(gpa, id_of(v));
    for (ids_b) |v| _ = try b.add(gpa, id_of(v));
    try std.testing.expectEqual(4, a.keys.items.len);
    var both = try a.clone(gpa);
    defer both.deinit(gpa);
    try both.intersect_with(gpa, &b);
    try std.testing.expectEqual(2, both.count());
    try std.testing.expect(both.contains(id_of(3)));
    try std.testing.expect(both.contains(id_of(200_000)));
    try std.testing.expect(!both.contains(id_of(70_000)));
    try a.union_with(gpa, &b);
    try std.testing.expectEqual(6, a.count());
    var it = a.iterator();
    const sorted = [_]u32{ 3, 9, 65_536, 70_000, 200_000, 1 << 20 };
    for (sorted) |v| try std.testing.expectEqual(v, @backingInt(it.next().?));
    try std.testing.expectEqual(null, it.next());
    for (sorted) |v| try std.testing.expect(try a.remove(gpa, id_of(v)));
    try std.testing.expect(a.is_empty());
    a.clear(gpa);
}

test "Roaring: bitmap union and intersection keep exact counts" {
    const gpa = std.testing.allocator;
    var a: Roaring = .empty;
    defer a.deinit(gpa);
    var b: Roaring = .empty;
    defer b.deinit(gpa);
    // a: even ids, b: ids divisible by 3, both past the array limit in one chunk.
    for (0..10_000) |i| {
        if (i % 2 == 0) _ = try a.add(gpa, id_of(@intCast(i)));
        if (i % 3 == 0) _ = try b.add(gpa, id_of(@intCast(i)));
    }
    try std.testing.expectEqual(.bitmap, a.container_kind(id_of(0)).?);
    var meet = try a.clone(gpa);
    defer meet.deinit(gpa);
    try meet.intersect_with(gpa, &b);
    try std.testing.expectEqual(1667, meet.count());
    try std.testing.expectEqual(.array, meet.container_kind(id_of(0)).?);
    try a.union_with(gpa, &b);
    try std.testing.expectEqual(6667, a.count());
    var small: Roaring = .empty;
    defer small.deinit(gpa);
    _ = try small.add(gpa, id_of(6));
    _ = try small.add(gpa, id_of(7));
    try a.intersect_with(gpa, &small);
    try std.testing.expectEqual(1, a.count());
    try std.testing.expect(a.contains(id_of(6)));
}

test "Roaring: union and intersect fail with no leak and keep a valid set" {
    const gpa = std.testing.allocator;
    try std.testing.checkAllAllocationFailures(gpa, fuzz_union_intersect, .{});
}

fn fuzz_union_intersect(gpa: Allocator) !void {
    var a: Roaring = .empty;
    defer a.deinit(gpa);
    var b: Roaring = .empty;
    defer b.deinit(gpa);
    for (0..5000) |i| _ = try a.add(gpa, id_of(@intCast(i)));
    _ = try b.add(gpa, id_of(70_000));
    _ = try b.add(gpa, id_of(4));
    try a.union_with(gpa, &b);
    try a.intersect_with(gpa, &b);
    try std.testing.expectEqual(2, a.count());
    _ = try a.remove(gpa, id_of(4));
}
