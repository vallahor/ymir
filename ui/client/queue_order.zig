//! The order in which the agent gets the queued messages. `queue.updated` gives the places in the
//! queue; every steer goes before every message for a later turn.

const std = @import("std");
const assert = std.debug.assert;
const wire = @import("wire.zig");

/// Fills `order` with the indices of `entries`: the steers, then the messages for later turns, each
/// group in the order of the queue. Draw the queue in this order.
pub fn delivery_order(entries: []const wire.QueueEntry, order: []u32) []const u32 {
    assert(order.len >= entries.len);
    var count: usize = 0;
    for ([_]wire.TurnMode{ .steer, .queue }) |mode| {
        for (entries, 0..) |entry, index| {
            if (entry.mode != mode) continue;
            order[count] = @intCast(index);
            count += 1;
        }
    }
    assert(count == entries.len);
    return order[0..count];
}

test "delivery_order: the steers go first, each group in queue order" {
    const Case = struct { modes: []const wire.TurnMode, order: []const u32 };
    for ([_]Case{
        .{ .modes = &.{}, .order = &.{} },
        .{ .modes = &.{ .queue, .steer, .queue }, .order = &.{ 1, 0, 2 } },
        .{ .modes = &.{ .steer, .queue, .steer }, .order = &.{ 0, 2, 1 } },
        .{ .modes = &.{ .queue, .queue }, .order = &.{ 0, 1 } },
    }) |case| {
        var entries: [3]wire.QueueEntry = undefined;
        for (case.modes, entries[0..case.modes.len]) |mode, *entry| {
            entry.* = .{ .id = "q", .text = "", .mode = mode };
        }
        var order: [3]u32 = undefined;
        try std.testing.expectEqualSlices(
            u32,
            case.order,
            delivery_order(entries[0..case.modes.len], &order),
        );
    }
}
