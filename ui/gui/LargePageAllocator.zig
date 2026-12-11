//! Routes an allocation of `LARGE_BYTES_MIN` or more to `std.heap.page_allocator`, and the
//! rest to `small` (the process gpa). macOS malloc keeps freed multi-MB blocks resident:
//! after a large session was left for a small one, the bench (`bench_memory`) showed the
//! live bytes drop by 24 MiB and the resident bytes not at all. Pages go back to the system
//! when they are freed.
const std = @import("std");
const LargePageAllocator = @This();
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;

/// The smallest allocation that gets its own pages: a few pages of waste at most, and the
/// map and unmap calls are rare next to the work that fills 1 MiB.
pub const LARGE_BYTES_MIN: usize = 1024 * 1024;

/// The allocator that serves an allocation of a given length.
pub const Backing = enum { small, pages };

small: Allocator,

const vtable: Allocator.VTable = .{
    .alloc = alloc,
    .resize = resize,
    .remap = remap,
    .free = free,
};

pub fn init(small: Allocator) LargePageAllocator {
    return .{ .small = small };
}

pub fn allocator(large: *LargePageAllocator) Allocator {
    return .{ .ptr = large, .vtable = &vtable };
}

pub fn backing(len: usize) Backing {
    return if (len < LARGE_BYTES_MIN) .small else .pages;
}

fn backing_allocator(large: *const LargePageAllocator, len: usize) Allocator {
    return switch (backing(len)) {
        .small => large.small,
        .pages => std.heap.page_allocator,
    };
}

fn alloc(context: *anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8 {
    const large: *LargePageAllocator = @ptrCast(@alignCast(context));
    return large.backing_allocator(len).rawAlloc(len, alignment, ret_addr);
}

/// A resize across `LARGE_BYTES_MIN` fails: the caller then allocates, copies and frees, and
/// each block stays with the allocator that made it.
fn resize(
    context: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    const large: *LargePageAllocator = @ptrCast(@alignCast(context));
    if (backing(memory.len) != backing(new_len)) return false;
    return large.backing_allocator(memory.len).rawResize(memory, alignment, new_len, ret_addr);
}

fn remap(
    context: *anyopaque,
    memory: []u8,
    alignment: Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    const large: *LargePageAllocator = @ptrCast(@alignCast(context));
    if (backing(memory.len) != backing(new_len)) return null;
    return large.backing_allocator(memory.len).rawRemap(memory, alignment, new_len, ret_addr);
}

fn free(context: *anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void {
    const large: *LargePageAllocator = @ptrCast(@alignCast(context));
    large.backing_allocator(memory.len).rawFree(memory, alignment, ret_addr);
}

test "LargePageAllocator: 1 MiB and more go to pages, the rest to the small allocator" {
    try std.testing.expectEqual(.small, backing(LARGE_BYTES_MIN - 1));
    try std.testing.expectEqual(.pages, backing(LARGE_BYTES_MIN));
    // The small allocator holds 64 KiB: a block of 2 MiB fits only in pages.
    var buffer: [64 * 1024]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buffer);
    var large: LargePageAllocator = .init(fixed.allocator());
    const gpa = large.allocator();
    var bytes = try gpa.alloc(u8, 1024);
    try std.testing.expectEqual(1024, fixed.end_index);
    @memset(bytes, 7);
    // A growth past the limit moves the block to pages and frees the small one.
    bytes = try gpa.realloc(bytes, 2 * LARGE_BYTES_MIN);
    try std.testing.expectEqual(0, fixed.end_index);
    try std.testing.expect(std.mem.allEqual(u8, bytes[0..1024], 7));
    bytes = try gpa.realloc(bytes, 3 * LARGE_BYTES_MIN);
    try std.testing.expectEqual(0, fixed.end_index);
    try std.testing.expect(std.mem.allEqual(u8, bytes[0..1024], 7));
    // A shrink below it moves the block back.
    bytes = try gpa.realloc(bytes, 512);
    try std.testing.expectEqual(512, fixed.end_index);
    try std.testing.expect(std.mem.allEqual(u8, bytes, 7));
    gpa.free(bytes);
    try std.testing.expectEqual(0, fixed.end_index);
}
