//! Opt-in accounting at one allocator boundary. Bytes are requested lengths, not RSS or
//! child allocator capacity. Pass the child directly when metrics are off.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

pub const Snapshot = struct {
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    /// Successful allocations, including remaps to a new address. Never decremented.
    allocations: u64 = 0,
};

/// Keep this value at a stable address until all users of allocator() finish.
/// The mutex orders child operations and snapshots, including address reuse after free.
pub const CountingAllocator = struct {
    child: Allocator,
    io: std.Io,
    mutex: std.Io.Mutex = .init,
    stats: Snapshot = .{},

    pub fn init(io: std.Io, child: Allocator) CountingAllocator {
        return .{ .io = io, .child = child };
    }

    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    pub fn snapshot(self: *CountingAllocator) Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.stats;
    }

    fn replace_bytes(self: *CountingAllocator, old: usize, new: usize) void {
        self.stats.live_bytes = self.stats.live_bytes - old + new;
        self.stats.peak_bytes = @max(self.stats.peak_bytes, self.stats.live_bytes);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const ptr = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.replace_bytes(0, len);
        self.stats.allocations += 1;
        return ptr;
    }

    fn resize(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!self.child.rawResize(buf, alignment, len, ra)) return false;
        self.replace_bytes(buf.len, len);
        return true;
    }

    fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const old_addr = @intFromPtr(buf.ptr);
        const ptr = self.child.rawRemap(buf, alignment, len, ra) orelse return null;
        self.replace_bytes(buf.len, len);
        if (@intFromPtr(ptr) != old_addr) self.stats.allocations += 1;
        return ptr;
    }

    fn free(ctx: *anyopaque, buf: []u8, alignment: Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.child.rawFree(buf, alignment, ra);
        self.replace_bytes(buf.len, 0);
    }
};

fn expect_stats(counter: *CountingAllocator, live: usize, peak: usize, allocations: u64) !void {
    try std.testing.expectEqual(Snapshot{
        .live_bytes = live,
        .peak_bytes = peak,
        .allocations = allocations,
    }, counter.snapshot());
}

test "requested bytes follow successful changes only" {
    var storage: [32]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var counter = CountingAllocator.init(std.testing.io, fixed.allocator());
    const gpa = counter.allocator();
    try expect_stats(&counter, 0, 0, 0);
    const first = try gpa.alloc(u8, 3);
    var last = try gpa.alloc(u8, 5);
    try expect_stats(&counter, 8, 8, 2);
    try std.testing.expectError(error.OutOfMemory, gpa.alloc(u8, 64));
    try std.testing.expect(!gpa.resize(first, 7));
    try std.testing.expect(gpa.remap(first, 7) == null);
    try expect_stats(&counter, 8, 8, 2);
    try std.testing.expect(gpa.resize(last, 9));
    last = last.ptr[0..9];
    try expect_stats(&counter, 12, 12, 2);
    last = gpa.remap(last, 2) orelse return error.TestUnexpectedResult;
    try expect_stats(&counter, 5, 12, 2);
    gpa.free(last);
    gpa.free(first);
    try expect_stats(&counter, 0, 12, 2);
}

test "moved remap counts one allocation but only replaces requested bytes" {
    const Fixed = std.heap.FixedBufferAllocator;
    const Moving = struct {
        fn remap(ctx: *anyopaque, buf: []u8, alignment: Alignment, len: usize, ra: usize) ?[*]u8 {
            const ptr = Fixed.alloc(ctx, len, alignment, ra) orelse return null;
            const keep = @min(len, buf.len);
            @memcpy(ptr[0..keep], buf[0..keep]);
            Fixed.free(ctx, buf, alignment, ra);
            return ptr;
        }
    };
    var storage: [32]u8 = undefined;
    var fixed = Fixed.init(&storage);
    var child = fixed.allocator();
    var vtable = child.vtable.*;
    vtable.remap = Moving.remap;
    child.vtable = &vtable;
    var counter = CountingAllocator.init(std.testing.io, child);
    const gpa = counter.allocator();
    const original = try gpa.alloc(u8, 4);
    original[0] = 42;
    const old_addr = @intFromPtr(original.ptr);
    const moved = gpa.remap(original, 8) orelse return error.TestUnexpectedResult;
    try std.testing.expect(@intFromPtr(moved.ptr) != old_addr);
    try std.testing.expectEqual(42, moved[0]);
    try expect_stats(&counter, 8, 8, 2);
    gpa.free(moved);
    try expect_stats(&counter, 0, 8, 2);
}

test "concurrent requests contribute to the same peak" {
    const Batch = struct {
        fn fill(gpa: Allocator, slots: *[64][]u8) Allocator.Error!void {
            for (slots) |*slot| slot.* = try gpa.alloc(u8, 3);
        }
    };
    const io = std.testing.io;
    var storage: [384]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    var counter = CountingAllocator.init(io, fixed.allocator());
    const gpa = counter.allocator();
    var left: [64][]u8 = undefined;
    var right: [64][]u8 = undefined;
    // skip: Io runtime does not support concurrent tasks.
    var worker = io.concurrent(Batch.fill, .{ gpa, &left }) catch return error.SkipZigTest;
    const right_result = Batch.fill(gpa, &right);
    try worker.await(io);
    try right_result;
    try expect_stats(&counter, 384, 384, 128);
    for (left, right) |a, b| {
        gpa.free(a);
        gpa.free(b);
    }
    try expect_stats(&counter, 0, 384, 128);
}
