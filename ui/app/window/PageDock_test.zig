const std = @import("std");
const testing = std.testing;
const dock = @import("../layouts/shell/dock.zig");
const PageDock = @import("PageDock.zig");

/// Reads a page as the router does: from a parsed value.
fn read_page(arena: std.mem.Allocator, text: []const u8) !PageDock {
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    return std.json.parseFromValueLeaky(PageDock, arena, value, .{});
}

/// The page after a trip through the file.
fn reread(arena: std.mem.Allocator, page: *const PageDock) !PageDock {
    return read_page(arena, try std.json.Stringify.valueAlloc(arena, page, .{}));
}

test "page dock: a page keeps the first dock that it got" {
    var first: dock.Tree = .default;
    _ = try first.float(.sidebar, .{ .x = 5, .y = 6, .width = 300, .height = 200 });
    var page: PageDock = .{};
    try testing.expectEqual(first, page.arranged(&first).*);
    try testing.expectEqual(first, page.arranged(&.default).*);
}

test "page dock: the tree, a floating window and the maximized panel return from the file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var page: PageDock = .{ .maxed = true, .undo = .default };
    const tree = page.arranged(&.default);
    _ = try tree.float(.views, .{ .x = -40, .y = 20, .width = 640, .height = 480 });
    const again = try reread(arena.allocator(), &page);
    try testing.expect(again.maxed);
    try testing.expectEqual(@as(?dock.Tree, null), again.undo);
    try testing.expectEqualSlices(dock.Float, &tree.floats, &again.tree.?.floats);
    try testing.expect(again.tree.?.valid());

    const empty = try reread(arena.allocator(), &.{});
    try testing.expectEqual(PageDock{}, empty);
}

test "page dock: a record that is not a dock is refused" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { text: []const u8, err: anyerror }{
        .{ .text = "[]", .err = error.UnexpectedToken },
        .{ .text = "{\"maxed\":1}", .err = error.UnexpectedToken },
        .{ .text = "{\"tree\":{}}", .err = error.MissingField },
        .{ .text = "{\"version\":99,\"tree\":{}}", .err = error.InvalidEnumTag },
        .{ .text = "{\"version\":2,\"tree\":{}}", .err = error.UnexpectedToken },
    };
    for (cases) |case|
        try testing.expectError(case.err, read_page(arena.allocator(), case.text));
}
