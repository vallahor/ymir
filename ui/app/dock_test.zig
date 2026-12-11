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
    try testing.expectEqualStrings("Subagent", dock.Item.subagent.label());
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
    // Default tree has 3 panels (5 nodes); putting every panel in its own leaf fills NODES_MAX.
    try testing.expectEqual(@as(u32, 5), tree.used());
    var full = tree;
    for (std.enums.values(dock.Item)) |item| {
        if (!item.optional()) continue;
        try full.open(item, full.find(.views).leaf);
        try full.split(item, full.find(.views).leaf, .right);
    }
    try testing.expectEqual(dock.NODES_MAX, full.used());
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
    try testing.expectEqual(@as(u32, 5), tree.used());
}

/// The tree under `node` as text: "h0.20(sidebar,v0.50(chat,views))", a stack "[chat|views]".
fn shape(tree: *const Tree, node: dock.Index, w: *std.Io.Writer) !void {
    switch (tree.nodes[@backingInt(node)]) {
        .free => try w.writeAll("free"),
        .leaf => |leaf| {
            if (leaf.len > 1) try w.writeByte('[');
            for (leaf.slice(), 0..) |item, slot| {
                if (slot > 0) try w.writeByte('|');
                try w.writeAll(@tagName(item));
            }
            if (leaf.len > 1) try w.writeByte(']');
        },
        .split => |joint| {
            const axis: u8 = if (joint.axis == .horizontal) 'h' else 'v';
            try w.print("{c}{d:.2}(", .{ axis, joint.ratio });
            try shape(tree, joint.first, w);
            try w.writeByte(',');
            try shape(tree, joint.second, w);
            try w.writeByte(')');
        },
    }
}

fn expect_shape(expected: []const u8, tree: *const Tree, node: dock.Index) !void {
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try shape(tree, node, &w);
    try testing.expectEqualStrings(expected, w.buffered());
}

const RECT: dock.WindowRect = .{ .x = 1600, .y = 120, .width = 400, .height = 500 };

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock floats: a panel floats in its own window and comes back where it was" {
    var tree: Tree = .default;
    const slot = try tree.float(.sidebar, RECT);
    try testing.expect(tree.valid());
    const float = tree.floats[slot];
    try testing.expectEqual(RECT, float.rect);
    try testing.expectEqual(.sidebar, float.panel);
    try expect_shape("sidebar", &tree, float.root);
    try testing.expectEqual(slot, tree.float_of(tree.find(.sidebar).leaf));
    try testing.expectEqual(null, tree.float_of(tree.find(.chat).leaf));
    try expect_shape("h0.60(chat,views)", &tree, tree.root);
    try testing.expectEqual(dock.Index.none, tree.sides().left);
    tree.unfloat(slot);
    try testing.expect(tree.valid());
    try testing.expectEqual(dock.Index.none, tree.floats[slot].root);
    try expect_shape("h0.20(sidebar,h0.60(chat,views))", &tree, tree.root);
    try testing.expectEqual(dock.Tree.default.sides().left != .none, tree.sides().left != .none);
    // A panel that left a stack comes back into it, at its slot.
    try tree.move(.views, tree.find(.chat).leaf, 0);
    const views = try tree.float(.views, RECT);
    try expect_shape("h0.20(sidebar,chat)", &tree, tree.root);
    tree.unfloat(views);
    try expect_shape("h0.20(sidebar,[views|chat])", &tree, tree.root);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock floats: a split leaf comes back beside the node it was beside" {
    var tree: Tree = .default;
    try tree.split(.views, tree.find(.chat).leaf, .bottom);
    try expect_shape("h0.20(sidebar,v0.50(chat,views))", &tree, tree.root);
    const slot = try tree.float(.sidebar, RECT);
    try expect_shape("v0.50(chat,views)", &tree, tree.root);
    tree.unfloat(slot);
    try expect_shape("h0.20(sidebar,v0.50(chat,views))", &tree, tree.root);
    const views = try tree.float(.views, RECT);
    tree.unfloat(views);
    try expect_shape("h0.20(sidebar,v0.50(chat,views))", &tree, tree.root);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock floats: a panel joins a floating window, and all come back when it closes" {
    var tree: Tree = .default;
    const slot = try tree.float(.views, RECT);
    try tree.move(.sidebar, tree.floats[slot].root, 9);
    try testing.expect(tree.valid());
    try expect_shape("chat", &tree, tree.root);
    try expect_shape("[views|sidebar]", &tree, tree.floats[slot].root);
    // A split inside the floating window.
    try tree.split(.sidebar, tree.find(.views).leaf, .left);
    try expect_shape("h0.50(sidebar,views)", &tree, tree.floats[slot].root);
    try testing.expect(tree.valid());
    tree.unfloat(slot);
    try testing.expect(tree.valid());
    try expect_shape("h0.60(chat,[views|sidebar])", &tree, tree.root);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock floats: a home that floats too gives the default place" {
    var tree: Tree = .default;
    try tree.split(.sidebar, tree.find(.views).leaf, .right);
    const sidebar = try tree.float(.sidebar, RECT);
    const views = try tree.float(.views, RECT);
    try testing.expect(sidebar != views);
    try expect_shape("chat", &tree, tree.root);
    tree.unfloat(sidebar);
    try expect_shape("h0.20(sidebar,chat)", &tree, tree.root);
    tree.unfloat(views);
    try expect_shape("h0.20(sidebar,h0.60(chat,views))", &tree, tree.root);
    try testing.expect(tree.valid());
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock floats: chat floats too; last main panel stays; limits and broken floats" {
    var tree: Tree = .default;
    const chat_slot = try tree.float(.chat, RECT);
    try testing.expectEqual(chat_slot, tree.float_of(tree.find(.chat).leaf));
    try testing.expect(tree.valid());
    tree.unfloat(chat_slot);
    try testing.expectEqual(null, tree.float_of(tree.find(.chat).leaf));
    try testing.expect(tree.valid());
    const slot = try tree.float(.views, RECT);
    const root = tree.floats[slot].root;
    try tree.move(.chat, root, 0);
    try testing.expectEqual(slot, tree.float_of(tree.find(.chat).leaf));
    try testing.expect(tree.valid());
    // The last remaining panel in the main window cannot float or move into a float.
    try testing.expectError(error.Last, tree.float(.sidebar, RECT));
    try testing.expectError(error.Last, tree.move(.sidebar, root, 0));
    try testing.expectError(error.Last, tree.split(.sidebar, root, .left));
    // A panel of a window with two panels floats in a second window.
    const second = try tree.float(.chat, RECT);
    try testing.expect(second != slot);
    try testing.expect(tree.valid());
    // A panel alone in its window does not float again.
    try testing.expectError(error.Unchanged, tree.float(.views, RECT));
    var broken = tree;
    broken.floats[second].rect.width = 0;
    try testing.expect(!broken.valid());
    broken = tree;
    broken.floats[second].root = tree.root;
    try testing.expect(!broken.valid());
    broken = tree;
    broken.floats[second].root = .none;
    try testing.expect(!broken.valid());
    // The last panel of a window moved out closes the window.
    try tree.move(.chat, tree.root, 0);
    try testing.expectEqual(dock.Index.none, tree.floats[second].root);
    try testing.expect(tree.valid());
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
    for (expected.floats, actual.floats) |want, got| {
        try std.testing.expectEqual(want.root, got.root);
        if (want.root == .none) continue;
        try std.testing.expectEqual(want.rect, got.rect);
        try std.testing.expectEqual(want.panel, got.panel);
        try std.testing.expectEqual(want.home, got.home);
    }
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock layouts: floating windows save and load with their place in version 2" {
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);
    var tree: dock.Tree = .default;
    try tree.split(.views, tree.find(.chat).leaf, .bottom);
    _ = try tree.float(.sidebar, .{ .x = -40, .y = 30, .width = 420, .height = 610 });
    var joined: dock.Tree = .default;
    try joined.move(.views, joined.find(.chat).leaf, 1);
    _ = try joined.float(.views, .{ .x = 5, .y = 6, .width = 700, .height = 800 });
    try std.testing.expect(joined.floats[0].home == .join);
    state.docks.last = tree;
    state.docks.saved[4] = joined;
    const text = try state_file.marshal(gpa, &state);
    defer gpa.free(text);
    try std.testing.expect(std.mem.find(u8, text, "\"dock\": {\n\t\t\"version\": 2,\n") != null);
    var loaded = try state_file.parse(gpa, text, .{});
    defer loaded.deinit(gpa);
    try expect_same(&tree, &(loaded.docks.last orelse return error.NoTree));
    try expect_same(&joined, &(loaded.docks.saved[4] orelse return error.NoTree));
    // A floating window that is not whole drops the tree.
    const broken =
        \\{"version":1,"dock":{"version":2,"tree":{"root":0,"nodes":[{"leaf":{"items":
        \\["chat","views"],"active":0}},{"leaf":{"items":["sidebar"],"active":0}}],
        \\"floats":[{"root":1,"x":0,"y":0,"width":0,"height":300,"panel":"sidebar",
        \\"home":{"default":{}}}]}}}
    ;
    var dropped = try state_file.parse(gpa, broken, .{});
    defer dropped.deinit(gpa);
    try std.testing.expectEqual(null, dropped.docks.last);
}

// no reference test: git grep -n -i "SDL_CreateWindow" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows one window only (no floating windows).
test "dock layouts: a version 1 tree loads unchanged, with no floating window" {
    var state = try state_file.parse(gpa,
        \\{"version":1,"dock":{"version":1,"tree":{"root":0,"nodes":[
        \\{"split":{"axis":"horizontal","ratio":0.2,"first":1,"second":2}},
        \\{"leaf":{"items":["sidebar"],"active":0}},
        \\{"split":{"axis":"horizontal","ratio":0.6,"first":3,"second":4}},
        \\{"leaf":{"items":["chat"],"active":0}},{"leaf":{"items":["views"],"active":0}}]},
        \\"saved":{"Layout 2":{"root":0,"nodes":[{"leaf":{"items":["chat","sidebar","views"],
        \\"active":2}}]}}}}
    , .{});
    defer state.deinit(gpa);
    try expect_same(&dock.Tree.default, &(state.docks.last orelse return error.NoTree));
    const saved = state.docks.saved[1] orelse return error.NoTree;
    try std.testing.expectEqual(.views, saved.nodes[0].leaf.shown());
    for (saved.floats) |float| try std.testing.expectEqual(dock.Index.none, float.root);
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
        \\{"version":1,"layout":{"sidebar_w":300},"dock":{"version":3,"tree":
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

// no reference test: git grep -n -i "dock_open" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows no dockable tab kinds (fixed right panel only).
test "dock panels: every tab kind opens, moves, splits, floats, closes, reopens and persists" {
    const kinds = [_]dock.Item{ .files, .file, .plan, .subagent, .settings };
    for (kinds) |kind| {
        var tree: Tree = .default;
        try testing.expect(!tree.contains(kind));
        try tree.open(kind, tree.find(.views).leaf);
        try testing.expect(tree.contains(kind));
        try testing.expect(tree.valid());
        try tree.move(kind, tree.find(.chat).leaf, 0);
        try testing.expectEqual(tree.find(.chat).leaf, tree.find(kind).leaf);
        try tree.split(kind, tree.find(.chat).leaf, .bottom);
        try testing.expect(tree.valid());
        const slot = try tree.float(kind, RECT);
        try testing.expectEqual(slot, tree.float_of(tree.find(kind).leaf));
        try testing.expect(tree.valid());
        var state = state_file.defaults(.{});
        defer state.deinit(gpa);
        state.docks.last = tree;
        const json = try state_file.marshal(gpa, &state);
        defer gpa.free(json);
        var loaded = try state_file.parse(gpa, json, .{});
        defer loaded.deinit(gpa);
        try expect_same(&tree, &(loaded.docks.last orelse return error.NoTree));
        tree.unfloat(slot);
        try testing.expectEqual(null, tree.float_of(tree.find(kind).leaf));
        try testing.expect(tree.valid());
        try tree.close_item(kind);
        try testing.expect(!tree.contains(kind));
        try testing.expect(tree.valid());
        try tree.open(kind, tree.find(.views).leaf);
        try testing.expect(tree.contains(kind));
        try testing.expect(tree.valid());
    }
}

// no reference test: git grep -n -i "layout_save" a0301b53d -- src/gui in
// /Users/vallahor/projects/odin/ymir shows no saved dock layouts.
test "dock layouts: custom named layouts save, load and preserve their names" {
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);
    var coding: dock.Tree = .default;
    try coding.open(.files, coding.find(.views).leaf);
    try coding.split(.files, coding.find(.chat).leaf, .bottom);
    state.docks.saved[0] = coding;
    state.docks.names[0] = .from("Coding");
    const json = try state_file.marshal(gpa, &state);
    defer gpa.free(json);
    try testing.expect(std.mem.find(u8, json, "\"Coding\"") != null);
    var loaded = try state_file.parse(gpa, json, .{});
    defer loaded.deinit(gpa);
    var found = false;
    for (loaded.docks.saved, 0..) |saved, slot| {
        const tree = saved orelse continue;
        if (std.mem.eql(u8, loaded.docks.name_of(slot), "Coding")) {
            try expect_same(&coding, &tree);
            found = true;
        }
    }
    try testing.expect(found);
}
