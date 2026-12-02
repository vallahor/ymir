const std = @import("std");
const dock = @import("dock.zig");

const testing = std.testing;
const Tree = dock.Tree;

fn leaf_items(tree: *const Tree, item: dock.Item) []const dock.Item {
    const place = tree.find(item);
    return tree.nodes[@backingInt(place.leaf)].leaf.slice();
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock: the default tree is sidebar, chat and views side by side" {
    const tree: Tree = .default;
    try testing.expect(tree.valid());
    try testing.expectEqual(5, tree.used());
    const sides = tree.sides();
    try testing.expectEqual(tree.find(.sidebar).leaf, sides.left);
    try testing.expectEqual(tree.find(.views).leaf, sides.right);
    try testing.expectEqual(tree.find(.chat).leaf, sides.center);
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock: a tab joins another stack at an index, then reorders in it" {
    var tree: Tree = .default;
    const views = tree.find(.views).leaf;
    try tree.move(.chat, views, 0);
    try testing.expect(tree.valid());
    // The chat leaf was empty: it closed and its split merged.
    try testing.expectEqual(3, tree.used());
    try testing.expectEqualSlices(dock.Item, &.{ .chat, .views }, leaf_items(&tree, .chat));
    try testing.expectEqual(0, tree.nodes[@backingInt(views)].leaf.active);
    // The stack with the chat is the center, not a side card.
    try testing.expectEqual(views, tree.sides().center);
    try testing.expectEqual(dock.Index.none, tree.sides().right);
    try tree.move(.views, views, 0);
    try testing.expectEqualSlices(dock.Item, &.{ .views, .chat }, leaf_items(&tree, .chat));
    try testing.expectError(error.Unchanged, tree.move(.views, views, 0));
    try testing.expectError(error.Unchanged, tree.move(.views, views, 1));
    // An index past the end puts the tab last.
    try tree.move(.views, views, 9);
    try testing.expectEqualSlices(dock.Item, &.{ .chat, .views }, leaf_items(&tree, .chat));
    try testing.expectEqual(1, tree.nodes[@backingInt(views)].leaf.active);
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock: a split puts the dragged tab on the side of the leaf" {
    var tree: Tree = .default;
    const chat = tree.find(.chat).leaf;
    try tree.split(.views, chat, .bottom);
    try testing.expect(tree.valid());
    try testing.expectEqual(5, tree.used());
    const below = tree.nodes[@backingInt(tree.parents[@backingInt(chat)])].split;
    try testing.expectEqual(.vertical, below.axis);
    try testing.expectEqual(chat, below.first);
    try testing.expectEqual(tree.find(.views).leaf, below.second);
    try testing.expectEqual(0.5, below.ratio);
    try tree.split(.sidebar, tree.find(.views).leaf, .right);
    try testing.expect(tree.valid());
    const beside = tree.nodes[@backingInt(tree.parents[@backingInt(tree.find(.sidebar).leaf)])];
    try testing.expectEqual(.horizontal, beside.split.axis);
    try testing.expectEqual(tree.find(.views).leaf, beside.split.first);
    try testing.expectEqual(tree.find(.sidebar).leaf, beside.split.second);
    // The sidebar left the root's first place: the frame has no left side now.
    try testing.expectEqual(dock.Index.none, tree.sides().left);
    try tree.split(.chat, tree.find(.views).leaf, .top);
    try tree.split(.views, tree.find(.chat).leaf, .left);
    try testing.expect(tree.valid());
    const left = tree.nodes[@backingInt(tree.parents[@backingInt(tree.find(.views).leaf)])];
    try testing.expectEqual(.horizontal, left.split.axis);
    try testing.expectEqual(tree.find(.views).leaf, left.split.first);
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock: closing an empty leaf merges its split, and the last leaf stays" {
    var tree: Tree = .default;
    const chat = tree.find(.chat).leaf;
    try testing.expectError(error.NotEmpty, tree.close(chat));
    try tree.move(.sidebar, chat, 1);
    try tree.move(.views, chat, 2);
    try testing.expect(tree.valid());
    try testing.expectEqual(1, tree.used());
    try testing.expectEqual(chat, tree.root);
    try testing.expectEqual(dock.Index.none, tree.parents[@backingInt(chat)]);
    try testing.expectEqualSlices(
        dock.Item,
        &.{ .chat, .sidebar, .views },
        leaf_items(&tree, .chat),
    );
    tree.nodes[@backingInt(chat)].leaf.len = 0;
    try testing.expectError(error.Last, tree.close(chat));
}

// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock: limits of the operations" {
    var tree: Tree = .default;
    // Every item in its own leaf fills the node array.
    try testing.expectEqual(dock.NODES_MAX, tree.used());
    const chat = tree.find(.chat).leaf;
    try testing.expectError(error.Unchanged, tree.split(.chat, chat, .left));
    const split = tree.parents[@backingInt(chat)];
    try testing.expectError(error.NotLeaf, tree.split(.views, split, .left));
    try testing.expectError(error.NotLeaf, tree.move(.views, split, 0));
    try testing.expectError(error.NotLeaf, tree.move(.views, .none, 0));
    try testing.expectError(error.NotLeaf, tree.close(split));
    // A tab split off its own stack of two makes a new leaf beside it.
    try tree.move(.views, chat, 1);
    try tree.split(.views, chat, .right);
    try testing.expect(tree.valid());
    try testing.expectEqual(dock.NODES_MAX, tree.used());
}

const state_file = @import("state.zig");
const gpa = std.testing.allocator;

/// The same nodes, stacks and ratios (the unused stack slots are not compared).
fn expect_same(expected: *const dock.Tree, actual: *const dock.Tree) !void {
    try std.testing.expectEqual(expected.root, actual.root);
    try std.testing.expectEqualSlices(dock.Index, &expected.parents, &actual.parents);
    for (expected.nodes, actual.nodes) |want, got| {
        try std.testing.expectEqual(std.meta.activeTag(want), std.meta.activeTag(got));
        switch (want) {
            .free => {},
            .leaf => |leaf| {
                try std.testing.expectEqualSlices(dock.Item, leaf.slice(), got.leaf.slice());
                try std.testing.expectEqual(leaf.active, got.leaf.active);
            },
            .split => |joint| try std.testing.expectEqual(joint, got.split),
        }
    }
}
// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock layouts: the last tree and a saved layout come back from the state file" {
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);
    var tree: dock.Tree = .default;
    try tree.split(.views, tree.find(.chat).leaf, .bottom);
    try tree.move(.sidebar, tree.find(.chat).leaf, 0);
    state.docks.last = tree;
    state.docks.saved[2] = .default;
    const text = try state_file.marshal(gpa, &state);
    defer gpa.free(text);
    var loaded = try state_file.parse(gpa, text, .{});
    defer loaded.deinit(gpa);
    try expect_same(&tree, &(loaded.docks.last orelse return error.NoTree));
    try expect_same(&dock.Tree.default, &(loaded.docks.saved[2] orelse return error.NoTree));
    for (loaded.docks.saved, 0..) |saved, slot| {
        if (slot != 2) try std.testing.expectEqual(null, saved);
    }
}
// no reference test: git grep -i -E 'dock|split_leaf|layout_save' a0301b53d -- src/gui
// in /Users/vallahor/projects/odin/ymir shows no dock tree (tabs reorder in one strip only).
test "dock layouts: an unknown version or a broken tree loads no tree and keeps the file" {
    const cases = [_][]const u8{
        \\{"version":1,"layout":{"sidebar_w":300},"dock":{"version":2,"tree":
        \\{"root":0,"nodes":[{"leaf":{"items":["sidebar","chat","views"],"active":0}}]}}}
        ,
        \\{"version":1,"layout":{"sidebar_w":300},"dock":{"version":1,"tree":
        \\{"root":0,"nodes":[{"leaf":{"items":["chat","chat","views"],"active":0}}]}}}
        ,
        \\{"version":1,"layout":{"sidebar_w":300},"dock":{"version":1,"tree":
        \\{"root":0,"nodes":[{"split":{"axis":"horizontal","ratio":0.5,"first":0,
        \\"second":1}},{"leaf":{"items":["sidebar","chat","views"],"active":0}}]}}}
        ,
        \\{"version":1,"layout":{"sidebar_w":300},"dock":{"version":1,"tree":
        \\{"root":0,"nodes":[{"leaf":{"items":["sidebar","chat","views"],"active":7}}]}}}
        ,
        \\{"version":1,"layout":{"sidebar_w":300},"dock":5}
        ,
        \\{"version":1,"layout":{"sidebar_w":300},"dock":{"version":1,"tree":"left",
        \\"saved":{"Mine":{"root":0,"nodes":[{"leaf":{"items":["sidebar","chat","views"],
        \\"active":0}}]},"Layout 1":[]}}}
    };
    for (cases) |case| {
        var state = try state_file.parse(gpa, case, .{});
        defer state.deinit(gpa);
        try std.testing.expectEqual(300, state.layout.sidebar_w);
        try std.testing.expectEqual(null, state.docks.last);
        for (state.docks.saved) |saved| try std.testing.expectEqual(null, saved);
    }
    // The same tree, whole, loads.
    var state = try state_file.parse(gpa,
        \\{"version":1,"dock":{"version":1,"tree":
        \\{"root":0,"nodes":[{"leaf":{"items":["sidebar","chat","views"],"active":1}}]}}}
    , .{});
    defer state.deinit(gpa);
    const tree = state.docks.last orelse return error.NoTree;
    const items = tree.nodes[0].leaf.slice();
    try std.testing.expectEqualSlices(dock.Item, &.{ .sidebar, .chat, .views }, items);
}
