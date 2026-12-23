//! The lines with an identity (a session or the head of a group) that the last frame of the
//! session list showed. When a live update adds, removes or moves lines, the first of them that
//! did not move itself keeps its place on the screen: a line index alone would show other rows.

const std = @import("std");
const assert = std.debug.assert;

const Anchors = @This();

/// More lines than the updates of one frame move out of the view, so that one stays.
pub const COUNT_MAX: u32 = 8;

/// The hash of the identity of a line; `none`: the line has none.
pub const Key = enum(u64) {
    none = 0,
    _,

    pub const Kind = enum(u8) { session = 1, project, loose };

    pub fn of(kind: Kind, id: []const u8) Key {
        return @fromBackingInt(@max(1, std.hash.Wyhash.hash(@backingInt(kind), id)));
    }
};

/// The place that a line has in the list, and the lines with an identity next to it.
pub const Found = struct { row: u32, before: Key = .none, after: Key = .none };

/// The scroll place of the recorded frame: another one was set since then by the app.
first: u32 = 0,
first_px: f32 = 0,
count: u8 = 0,
/// The line with an identity before the first recorded one.
before: Key = .none,
keys: [COUNT_MAX]Key = @splat(.none),
rows: [COUNT_MAX]u32 = @splat(0),
/// The top of each line, from the top of the list.
tops: [COUNT_MAX]f32 = @splat(0),

pub fn add(anchors: *Anchors, key: Key, row: u32, top: f32) void {
    assert(key != .none);
    assert(anchors.count < COUNT_MAX);
    anchors.keys[anchors.count] = key;
    anchors.rows[anchors.count] = row;
    anchors.tops[anchors.count] = top;
    anchors.count += 1;
}

pub fn slot_of(anchors: *const Anchors, key: Key) ?usize {
    return std.mem.findScalar(Key, anchors.keys[0..anchors.count], key);
}

/// The first recorded line that kept a neighbor and did not go up past the others: a session
/// that became the newest one leaves the place to the next line. Null: none of them is left.
pub fn kept(anchors: *const Anchors, found: *const [COUNT_MAX]?Found) ?usize {
    var last_shift: i64 = 0;
    for (found[0..anchors.count], 0..) |place, slot| {
        if (place) |line| last_shift = @as(i64, line.row) - anchors.rows[slot];
    }
    for (found[0..anchors.count], 0..) |place, slot| {
        const line = place orelse continue;
        const before = if (slot == 0) anchors.before else anchors.keys[slot - 1];
        const after = if (slot + 1 < anchors.count) anchors.keys[slot + 1] else .none;
        const same_before = line.before == before;
        const same_after = after != .none and line.after == after;
        if (!same_before and !same_after) continue;
        const shift = @as(i64, line.row) - anchors.rows[slot];
        if (shift < 0 and shift + COUNT_MAX < last_shift) continue;
        return slot;
    }
    return null;
}

test "sidebar anchors: a line that went to the top leaves its place to the next one" {
    var anchors: Anchors = .{ .before = .of(.session, "p") };
    for ([_][]const u8{ "x", "y", "z" }, 0..) |id, at| {
        anchors.add(.of(.session, id), @intCast(100 + at), @floatFromInt(at));
    }
    const p: Key = .of(.session, "p");
    const x: Key = .of(.session, "x");
    const y: Key = .of(.session, "y");
    const z: Key = .of(.session, "z");
    var found: [COUNT_MAX]?Found = @splat(null);
    // x is the newest one now.
    found[0] = .{ .row = 1, .after = .of(.session, "a") };
    found[1] = .{ .row = 101, .before = p, .after = z };
    found[2] = .{ .row = 102, .before = y };
    try std.testing.expectEqual(1, anchors.kept(&found));
    // x and y went there together.
    found[0] = .{ .row = 1, .after = y };
    found[1] = .{ .row = 2, .before = x };
    found[2] = .{ .row = 102, .before = p, .after = .of(.session, "b") };
    anchors.add(.of(.session, "b"), 103, 3);
    found[3] = .{ .row = 103, .before = z };
    try std.testing.expectEqual(2, anchors.kept(&found));
    // 200 lines came after x.
    found[0] = .{ .row = 100, .before = p };
    found[1] = .{ .row = 301, .after = z };
    found[2] = .{ .row = 302, .before = y };
    found[3] = null;
    try std.testing.expectEqual(0, anchors.kept(&found));
}
