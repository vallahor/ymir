const std = @import("std");
const state_file = @import("state.zig");
const tabs = @import("tabs.zig");

const testing = std.testing;
const gpa = testing.allocator;

fn expect_ids(expected: [4][]const u8, got: []const tabs.Tab) !void {
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |id, tab| try testing.expectEqualStrings(id, tab.id);
}

test "state tabs: the user's order, the pinned first" {
    // Saved: c pinned, then b; a and d came later.
    const got = try tabs.sorted(gpa, &.{ "a", "b", "c", "d" }, &.{ "b", "*c", "gone" });
    defer gpa.free(got);
    try expect_ids(.{ "c", "b", "a", "d" }, got);
    try testing.expect(got[0].pinned and !got[1].pinned);

    // A drag past the pinned group stops at its edge: d goes before b, not before the pinned c.
    try testing.expect(tabs.move(got, 3, 0));
    try expect_ids(.{ "c", "d", "b", "a" }, got);
    try testing.expect(!tabs.move(got, 1, 1)); // in place
    try testing.expect(tabs.move(got, 1, 4)); // d: to the end
    try expect_ids(.{ "c", "b", "a", "d" }, got);

    tabs.pin(got, 2, true); // a: after c
    try expect_ids(.{ "c", "a", "b", "d" }, got);
    tabs.pin(got, 0, false); // c: first of the others
    try expect_ids(.{ "a", "c", "b", "d" }, got);

    var s = state_file.defaults(.{});
    defer s.deinit(gpa);
    try testing.expect(try tabs.order_set(gpa, &s, "center|/s", got));
    try testing.expect(!try tabs.order_set(gpa, &s, "center|/s", got));
    try testing.expectEqualStrings("*a", s.tab_orders.get("center|/s").?.items[0]);
    const data = try state_file.marshal(gpa, &s);
    defer gpa.free(data);
    var back = try state_file.parse(gpa, data, .{});
    defer back.deinit(gpa);
    try testing.expectEqual(4, back.tab_orders.get("center|/s").?.items.len);
}
