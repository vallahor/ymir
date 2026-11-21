//! Timers of one loop: a slot table with generations and a binary min-heap of slot indices.
//! The loop never arms a kernel timer object: the earliest deadline becomes the timeout of the
//! next kernel wait. A cancel only frees a slot, so a cancel during dispatch, or of a timer
//! that already fired, can never free memory that the kernel still uses.

const std = @import("std");
const assert = std.debug.assert;

pub const TimerId = packed struct(u64) {
    index: u32,
    generation: u32,
};

pub const Due = struct {
    token: u64,
    deadline_ns: u64,
};

const HEAP_NONE: u32 = std.math.maxInt(u32);

const Slot = struct {
    deadline_ns: u64,
    token: u64,
    generation: u32,
    /// Position in `heap`, or HEAP_NONE when the slot is free.
    heap_index: u32,
};

pub const Timers = struct {
    slots: std.ArrayList(Slot) = .empty,
    free: std.ArrayList(u32) = .empty,
    heap: std.ArrayList(u32) = .empty,
    count_max: u32,

    pub fn init(count_max: u32) Timers {
        assert(count_max > 0);
        return .{ .count_max = count_max };
    }

    pub fn deinit(self: *Timers, gpa: std.mem.Allocator) void {
        self.slots.deinit(gpa);
        self.free.deinit(gpa);
        self.heap.deinit(gpa);
        self.* = undefined;
    }

    pub fn count(self: *const Timers) u32 {
        return @intCast(self.heap.items.len);
    }

    pub fn add(
        self: *Timers,
        gpa: std.mem.Allocator,
        deadline_ns: u64,
        token: u64,
    ) error{ OutOfMemory, TooManyTimers }!TimerId {
        if (self.heap.items.len >= self.count_max) return error.TooManyTimers;
        try self.heap.ensureUnusedCapacity(gpa, 1);
        const index: u32 = if (self.free.pop()) |reused| reused else blk: {
            try self.slots.ensureUnusedCapacity(gpa, 1);
            try self.free.ensureTotalCapacity(gpa, self.slots.items.len + 1);
            const fresh: u32 = @intCast(self.slots.items.len);
            self.slots.appendAssumeCapacity(.{
                .deadline_ns = 0,
                .token = 0,
                .generation = 0,
                .heap_index = HEAP_NONE,
            });
            break :blk fresh;
        };
        errdefer comptime unreachable;
        const slot = &self.slots.items[index];
        assert(slot.heap_index == HEAP_NONE);
        slot.deadline_ns = deadline_ns;
        slot.token = token;
        slot.heap_index = @intCast(self.heap.items.len);
        self.heap.appendAssumeCapacity(index);
        self.sift_up(slot.heap_index);
        return .{ .index = index, .generation = slot.generation };
    }

    /// Returns false when the timer already fired or was cancelled.
    pub fn cancel(self: *Timers, id: TimerId) bool {
        if (id.index >= self.slots.items.len) return false;
        const slot = self.slots.items[id.index];
        if (slot.generation != id.generation) return false;
        if (slot.heap_index == HEAP_NONE) return false;
        self.remove_at(slot.heap_index);
        return true;
    }

    pub fn next_deadline(self: *const Timers) ?u64 {
        if (self.heap.items.len == 0) return null;
        return self.slots.items[self.heap.items[0]].deadline_ns;
    }

    /// Removes and returns the earliest timer when its deadline is at or before `limit_ns`.
    pub fn pop_due(self: *Timers, limit_ns: u64) ?Due {
        if (self.heap.items.len == 0) return null;
        const slot = self.slots.items[self.heap.items[0]];
        if (slot.deadline_ns > limit_ns) return null;
        const due: Due = .{ .token = slot.token, .deadline_ns = slot.deadline_ns };
        self.remove_at(0);
        return due;
    }

    fn remove_at(self: *Timers, position: u32) void {
        const index = self.heap.items[position];
        const last = self.heap.items.len - 1;
        if (position != last) {
            self.heap.items[position] = self.heap.items[last];
            self.slots.items[self.heap.items[position]].heap_index = position;
        }
        self.heap.items.len = last;
        if (position < last) {
            self.sift_down(position);
            self.sift_up(position);
        }
        const slot = &self.slots.items[index];
        slot.heap_index = HEAP_NONE;
        slot.generation +%= 1;
        // Capacity for every slot index was reserved when the slot was made.
        self.free.appendAssumeCapacity(index);
    }

    fn less(self: *const Timers, a: u32, b: u32) bool {
        return self.slots.items[self.heap.items[a]].deadline_ns <
            self.slots.items[self.heap.items[b]].deadline_ns;
    }

    fn swap(self: *Timers, a: u32, b: u32) void {
        const items = self.heap.items;
        std.mem.swap(u32, &items[a], &items[b]);
        self.slots.items[items[a]].heap_index = a;
        self.slots.items[items[b]].heap_index = b;
    }

    fn sift_up(self: *Timers, start: u32) void {
        var position = start;
        while (position > 0) {
            const parent = (position - 1) / 2;
            if (!self.less(position, parent)) break;
            self.swap(position, parent);
            position = parent;
        }
    }

    fn sift_down(self: *Timers, start: u32) void {
        const len: u32 = @intCast(self.heap.items.len);
        var position = start;
        while (true) {
            const left = position * 2 + 1;
            if (left >= len) break;
            var child = left;
            if (left + 1 < len and self.less(left + 1, left)) child = left + 1;
            if (!self.less(child, position)) break;
            self.swap(position, child);
            position = child;
        }
    }
};

test "loop timers: due timers come out in deadline order" {
    const gpa = std.testing.allocator;
    var timers: Timers = .init(16);
    defer timers.deinit(gpa);
    _ = try timers.add(gpa, 30, 3);
    _ = try timers.add(gpa, 10, 1);
    _ = try timers.add(gpa, 20, 2);
    try std.testing.expectEqual(@as(?u64, 10), timers.next_deadline());
    try std.testing.expectEqual(@as(?Due, null), timers.pop_due(9));
    try std.testing.expectEqual(@as(u64, 1), timers.pop_due(25).?.token);
    try std.testing.expectEqual(@as(u64, 2), timers.pop_due(25).?.token);
    try std.testing.expectEqual(@as(?Due, null), timers.pop_due(25));
    try std.testing.expectEqual(@as(u64, 3), timers.pop_due(30).?.token);
    try std.testing.expectEqual(@as(u32, 0), timers.count());
}

test "loop timers: a cancel after the timer fired is a no-op" {
    const gpa = std.testing.allocator;
    var timers: Timers = .init(16);
    defer timers.deinit(gpa);
    const first = try timers.add(gpa, 10, 1);
    try std.testing.expectEqual(@as(u64, 1), timers.pop_due(10).?.token);
    // The slot is reused by a new timer; the old id must not cancel it.
    const second = try timers.add(gpa, 20, 2);
    try std.testing.expectEqual(first.index, second.index);
    try std.testing.expect(!timers.cancel(first));
    try std.testing.expect(timers.cancel(second));
    try std.testing.expect(!timers.cancel(second));
    try std.testing.expectEqual(@as(?u64, null), timers.next_deadline());
}

test "loop timers: cancel in the middle keeps the heap order" {
    const gpa = std.testing.allocator;
    var timers: Timers = .init(64);
    defer timers.deinit(gpa);
    var ids: [40]TimerId = undefined;
    var prng: std.Random.DefaultPrng = .init(7);
    const random = prng.random();
    for (&ids, 0..) |*id, i| id.* = try timers.add(gpa, random.uintLessThan(u64, 1000), i);
    for (ids, 0..) |id, i| {
        if (i % 3 == 0) try std.testing.expect(timers.cancel(id));
    }
    var last: u64 = 0;
    var popped: u32 = 0;
    while (timers.pop_due(std.math.maxInt(u64))) |due| {
        try std.testing.expect(due.deadline_ns >= last);
        try std.testing.expect(due.token % 3 != 0);
        last = due.deadline_ns;
        popped += 1;
    }
    try std.testing.expectEqual(@as(u32, 26), popped);
}

test "loop timers: the count limit returns an error" {
    const gpa = std.testing.allocator;
    var timers: Timers = .init(2);
    defer timers.deinit(gpa);
    _ = try timers.add(gpa, 1, 1);
    _ = try timers.add(gpa, 2, 2);
    try std.testing.expectError(error.TooManyTimers, timers.add(gpa, 3, 3));
}
