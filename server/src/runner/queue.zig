//! The prompts queued while a turn runs. Each entry keeps the id of its user item (the id that
//! `turn/start` answered), its author, its text, its mode and its time. A `steer` entry goes into
//! the running turn at the agent's next message boundary; a `queue` entry starts the next turn.

const std = @import("std");
const assert = std.debug.assert;
const protocol = @import("../wire/protocol.zig");

/// The most queued prompts of one session; over it `turn/start` answers `overloaded`.
pub const QUEUE_MAX: u32 = protocol.QUEUE_MAX;

pub const Entry = struct {
    /// One allocation that holds every string of the entry.
    bytes: []u8,
    id: []const u8,
    text: []const u8,
    at: []const u8,
    author: protocol.Author,
    mode: protocol.TurnMode,

    pub fn deinit(entry: *Entry, gpa: std.mem.Allocator) void {
        gpa.free(entry.bytes);
        entry.* = undefined;
    }

    pub fn view(entry: *const Entry) protocol.QueueEntry {
        return .{ .id = entry.id, .author = entry.author, .text = entry.text, .mode = entry.mode, .at = entry.at };
    }
};

pub const Queue = struct {
    entries: std.ArrayList(Entry) = .empty,

    pub fn deinit(queue: *Queue, gpa: std.mem.Allocator) void {
        for (queue.entries.items) |*entry| entry.deinit(gpa);
        queue.entries.deinit(gpa);
        queue.* = undefined;
    }

    pub fn len(queue: *const Queue) u32 {
        return @intCast(queue.entries.items.len);
    }

    pub fn full(queue: *const Queue) bool {
        return queue.entries.items.len >= QUEUE_MAX;
    }

    /// Adds an entry at the end; the strings are copied. The caller checks `full` first.
    pub fn push(
        queue: *Queue,
        gpa: std.mem.Allocator,
        id: []const u8,
        author: protocol.Author,
        text: []const u8,
        mode: protocol.TurnMode,
        at: []const u8,
    ) error{OutOfMemory}!void {
        assert(!queue.full());
        try queue.entries.ensureUnusedCapacity(gpa, 1);
        const parts = [_][]const u8{ id, text, at, author.id, author.name, author.via };
        var total: usize = 0;
        for (parts) |part| total += part.len;
        const bytes = try gpa.alloc(u8, total);
        var slices: [parts.len][]const u8 = undefined;
        var offset: usize = 0;
        for (parts, 0..) |part, index| {
            @memcpy(bytes[offset..][0..part.len], part);
            slices[index] = bytes[offset..][0..part.len];
            offset += part.len;
        }
        queue.entries.appendAssumeCapacity(.{
            .bytes = bytes,
            .id = slices[0],
            .text = slices[1],
            .at = slices[2],
            .author = .{ .id = slices[3], .name = slices[4], .via = slices[5] },
            .mode = mode,
        });
    }

    pub fn find(queue: *const Queue, id: []const u8) ?usize {
        for (queue.entries.items, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.id, id)) return index;
        }
        return null;
    }

    /// Removes the entry at `index` and frees it.
    pub fn remove(queue: *Queue, gpa: std.mem.Allocator, index: usize) void {
        var entry = queue.entries.orderedRemove(index);
        entry.deinit(gpa);
    }

    /// Takes the first entry of `mode` (null: of any mode) out of the queue. The caller frees it.
    pub fn take(queue: *Queue, mode: ?protocol.TurnMode) ?Entry {
        for (queue.entries.items, 0..) |entry, index| {
            if (mode == null or entry.mode == mode.?) return queue.entries.orderedRemove(index);
        }
        return null;
    }

    /// The queue as the API shows it; the strings are views of the entries.
    pub fn view(queue: *const Queue, arena: std.mem.Allocator) error{OutOfMemory}![]const protocol.QueueEntry {
        const out = try arena.alloc(protocol.QueueEntry, queue.entries.items.len);
        for (queue.entries.items, out) |*entry, *item| item.* = entry.view();
        return out;
    }
};

const testing = std.testing;

test "runner queue: push, find, take by mode, remove" {
    const gpa = testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit(gpa);
    const author: protocol.Author = .{ .id = "u1", .name = "Ana", .via = "local" };
    try queue.push(gpa, "q1", author, "later", .queue, "T");
    try queue.push(gpa, "q2", author, "now", .steer, "T");
    try testing.expectEqual(@as(u32, 2), queue.len());
    try testing.expectEqual(@as(?usize, 1), queue.find("q2"));
    var steer = queue.take(.steer).?;
    defer steer.deinit(gpa);
    try testing.expectEqualStrings("now", steer.text);
    try testing.expectEqualStrings("Ana", steer.author.name);
    try testing.expect(queue.take(.steer) == null);
    queue.remove(gpa, queue.find("q1").?);
    try testing.expectEqual(@as(u32, 0), queue.len());
}

test "runner queue: full at QUEUE_MAX" {
    const gpa = testing.allocator;
    var queue: Queue = .{};
    defer queue.deinit(gpa);
    const author: protocol.Author = .{ .id = "u1", .name = "", .via = "local" };
    var index: u32 = 0;
    while (index < QUEUE_MAX) : (index += 1) {
        try testing.expect(!queue.full());
        try queue.push(gpa, "q", author, "t", .queue, "T");
    }
    try testing.expect(queue.full());
}
