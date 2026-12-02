//! The dock tree of the frame. A leaf holds a stack of panels (its tabs; one shows); a split
//! holds two nodes side by side or one over the other. Every panel is in exactly one stack,
//! so a drag moves a panel and never copies or loses it. Nodes live in a fixed array and name
//! each other by index: a tree is a plain value that a saved layout stores, and a subtree
//! keeps its meaning when a later floating window owns it.

const std = @import("std");
const assert = std.debug.assert;

/// The panels of the frame. The sidebar is a panel like the others.
pub const Item = enum(u8) { sidebar, chat, views };
pub const ITEMS_MAX: u32 = std.enums.values(Item).len;
/// A full binary tree with one panel per leaf: no operation needs more nodes.
pub const NODES_MAX: u32 = 2 * ITEMS_MAX - 1;

/// The saved layouts a user keeps, by name: "Layout 1" to "Layout 9".
pub const LAYOUTS_MAX: u32 = 9;
pub const LAYOUT_NAMES: [LAYOUTS_MAX][]const u8 = names: {
    var names: [LAYOUTS_MAX][]const u8 = undefined;
    for (&names, 1..) |*name, number| name.* = std.fmt.comptimePrint("Layout {d}", .{number});
    break :names names;
};

pub const Index = enum(u32) {
    none = std.math.maxInt(u32),
    _,

    pub fn at(number: u32) Index {
        assert(number < NODES_MAX);
        return @fromBackingInt(number);
    }
};

pub const Axis = enum(u8) { horizontal, vertical };
/// Where a dragged tab goes beside a leaf.
pub const Side = enum(u8) { left, right, top, bottom };

pub const Leaf = struct {
    items: [ITEMS_MAX]Item = undefined,
    len: u8 = 0,
    /// The stack slot that shows.
    active: u8 = 0,

    pub fn of(item: Item) Leaf {
        var leaf: Leaf = .{ .len = 1 };
        leaf.items[0] = item;
        return leaf;
    }

    pub fn slice(leaf: *const Leaf) []const Item {
        return leaf.items[0..leaf.len];
    }

    pub fn shown(leaf: *const Leaf) Item {
        assert(leaf.active < leaf.len);
        return leaf.items[leaf.active];
    }

    fn insert(leaf: *Leaf, slot: u32, item: Item) void {
        assert(leaf.len < ITEMS_MAX);
        assert(slot <= leaf.len);
        const len = leaf.len;
        @memmove(leaf.items[slot + 1 .. len + 1], leaf.items[slot..len]);
        leaf.items[slot] = item;
        leaf.len += 1;
        leaf.active = @intCast(slot);
    }

    fn remove(leaf: *Leaf, slot: u32) void {
        assert(slot < leaf.len);
        const len = leaf.len;
        @memmove(leaf.items[slot .. len - 1], leaf.items[slot + 1 .. len]);
        leaf.len -= 1;
        if (slot < leaf.active) leaf.active -= 1;
        if (leaf.active >= leaf.len and leaf.len > 0) leaf.active = leaf.len - 1;
    }
};

pub const Split = struct {
    axis: Axis,
    /// The first child's share of the extent.
    ratio: f32,
    first: Index,
    second: Index,
};

pub const Node = union(enum) { free, leaf: Leaf, split: Split };

pub const Place = struct { leaf: Index, slot: u32 };

/// The frame's side cards: the leaf at the left edge of a horizontal root and the leaf at the
/// right edge of what remains, when they do not hold the chat. They keep the side cards'
/// widths and toggles. The center is the node between them.
pub const Sides = struct { left: Index = .none, right: Index = .none, center: Index = .none };

pub const Error = error{ NotLeaf, NotEmpty, Unchanged, Last };

pub const Tree = struct {
    nodes: [NODES_MAX]Node = @splat(.free),
    parents: [NODES_MAX]Index = @splat(.none),
    root: Index = .none,

    /// The frame as it was before docking: the sidebar, the chat, the views, side by side.
    pub const default: Tree = make_default();

    fn make_default() Tree {
        var tree: Tree = .{ .root = .at(0) };
        tree.nodes[0] = .{ .split = .{
            .axis = .horizontal,
            .ratio = 0.2,
            .first = .at(1),
            .second = .at(2),
        } };
        tree.nodes[1] = .{ .leaf = .of(.sidebar) };
        tree.nodes[2] = .{ .split = .{
            .axis = .horizontal,
            .ratio = 0.6,
            .first = .at(3),
            .second = .at(4),
        } };
        tree.nodes[3] = .{ .leaf = .of(.chat) };
        tree.nodes[4] = .{ .leaf = .of(.views) };
        tree.parents[1] = .at(0);
        tree.parents[2] = .at(0);
        tree.parents[3] = .at(2);
        tree.parents[4] = .at(2);
        return tree;
    }

    pub fn used(tree: *const Tree) u32 {
        var count: u32 = 0;
        for (tree.nodes) |node| {
            if (node != .free) count += 1;
        }
        return count;
    }

    /// The stack that holds `item`; a valid tree holds each item once.
    pub fn find(tree: *const Tree, item: Item) Place {
        for (tree.nodes, 0..) |node, number| {
            if (node != .leaf) continue;
            const slot = std.mem.findScalar(Item, node.leaf.slice(), item) orelse continue;
            return .{ .leaf = .at(@intCast(number)), .slot = @intCast(slot) };
        }
        unreachable; // Every operation keeps each item in one stack; `valid` admits a load.
    }

    pub fn leaf(tree: *Tree, index: Index) ?*Leaf {
        if (index == .none or @backingInt(index) >= NODES_MAX) return null;
        return switch (tree.nodes[@backingInt(index)]) {
            .leaf => |*each| each,
            else => null,
        };
    }

    pub fn split_of(tree: *const Tree, index: Index) ?Split {
        if (index == .none or @backingInt(index) >= NODES_MAX) return null;
        return switch (tree.nodes[@backingInt(index)]) {
            .split => |each| each,
            else => null,
        };
    }

    /// Shows `item` in its stack.
    pub fn show(tree: *Tree, item: Item) void {
        const place = tree.find(item);
        tree.leaf(place.leaf).?.active = @intCast(place.slot);
    }

    pub fn sides(tree: *const Tree) Sides {
        var result: Sides = .{};
        var node = tree.root;
        if (tree.split_of(node)) |split_node| {
            if (split_node.axis == .horizontal and tree.side_leaf(split_node.first)) {
                result.left = split_node.first;
                node = split_node.second;
            }
        }
        if (tree.split_of(node)) |split_node| {
            if (split_node.axis == .horizontal and tree.side_leaf(split_node.second)) {
                result.right = split_node.second;
                node = split_node.first;
            }
        }
        result.center = node;
        return result;
    }

    fn side_leaf(tree: *const Tree, index: Index) bool {
        return switch (tree.nodes[@backingInt(index)]) {
            .leaf => |each| std.mem.findScalar(Item, each.slice(), .chat) == null,
            else => false,
        };
    }

    /// Puts `item` into the stack `target` before `slot` (past the end: last) and shows it.
    /// The stack it leaves closes when it empties.
    pub fn move(tree: *Tree, item: Item, target: Index, slot: u32) Error!void {
        const stack = tree.leaf(target) orelse return error.NotLeaf;
        const from = tree.find(item);
        if (from.leaf == target) {
            var dest = @min(slot, stack.len);
            if (dest > from.slot) dest -= 1;
            if (dest == from.slot) return error.Unchanged;
            stack.remove(from.slot);
            stack.insert(dest, item);
            return;
        }
        tree.take(from);
        stack.insert(@min(slot, stack.len), item);
    }

    /// Puts `item` in a new leaf on `side` of the leaf `target`; they share a new split.
    pub fn split(tree: *Tree, item: Item, target: Index, side: Side) Error!void {
        const stack = tree.leaf(target) orelse return error.NotLeaf;
        const from = tree.find(item);
        if (from.leaf == target and stack.len == 1) return error.Unchanged;
        // The source closes first, so the new nodes always fit.
        tree.take(from);
        const fresh = tree.alloc();
        tree.nodes[@backingInt(fresh)] = .{ .leaf = .of(item) };
        const joint = tree.alloc();
        const parent = tree.parents[@backingInt(target)];
        tree.replace(parent, target, joint);
        const before = side == .left or side == .top;
        tree.nodes[@backingInt(joint)] = .{ .split = .{
            .axis = if (side == .left or side == .right) .horizontal else .vertical,
            .ratio = 0.5,
            .first = if (before) fresh else target,
            .second = if (before) target else fresh,
        } };
        tree.parents[@backingInt(joint)] = parent;
        tree.parents[@backingInt(target)] = joint;
        tree.parents[@backingInt(fresh)] = joint;
    }

    /// Closes the empty leaf `target`: its sibling takes the place of their split.
    pub fn close(tree: *Tree, target: Index) Error!void {
        const stack = tree.leaf(target) orelse return error.NotLeaf;
        if (stack.len != 0) return error.NotEmpty;
        const parent = tree.parents[@backingInt(target)];
        if (parent == .none) return error.Last;
        const joint = tree.split_of(parent).?;
        const sibling = if (joint.first == target) joint.second else joint.first;
        const grand = tree.parents[@backingInt(parent)];
        tree.replace(grand, parent, sibling);
        tree.parents[@backingInt(sibling)] = grand;
        for ([_]Index{ target, parent }) |gone| {
            tree.nodes[@backingInt(gone)] = .free;
            tree.parents[@backingInt(gone)] = .none;
        }
    }

    /// Removes the item at `from`; an emptied leaf closes. The caller has another leaf for
    /// it, so the emptied leaf is never the last.
    fn take(tree: *Tree, from: Place) void {
        const stack = tree.leaf(from.leaf).?;
        stack.remove(from.slot);
        if (stack.len == 0) tree.close(from.leaf) catch unreachable;
    }

    fn alloc(tree: *Tree) Index {
        for (tree.nodes, 0..) |node, number| {
            if (node == .free) return .at(@intCast(number));
        }
        unreachable; // A leaf per item at most: NODES_MAX holds the full tree.
    }

    fn replace(tree: *Tree, parent: Index, old: Index, new: Index) void {
        if (parent == .none) {
            assert(tree.root == old);
            tree.root = new;
            return;
        }
        const joint = &tree.nodes[@backingInt(parent)].split;
        if (joint.first == old) {
            joint.first = new;
        } else {
            assert(joint.second == old);
            joint.second = new;
        }
    }

    /// The tree is whole: every node reached once from the root, each item in one non-empty
    /// stack, ratios inside (0, 1). A saved tree loads only when it is valid.
    pub fn valid(tree: *const Tree) bool {
        if (tree.root == .none or @backingInt(tree.root) >= NODES_MAX) return false;
        if (tree.parents[@backingInt(tree.root)] != .none) return false;
        var seen: [NODES_MAX]bool = @splat(false);
        var counts: [ITEMS_MAX]u8 = @splat(0);
        var stack: [NODES_MAX]Index = undefined;
        stack[0] = tree.root;
        var top: u32 = 1;
        while (top > 0) {
            top -= 1;
            const index = stack[top];
            const number = @backingInt(index);
            if (seen[number]) return false;
            seen[number] = true;
            switch (tree.nodes[number]) {
                .free => return false,
                .leaf => |each| {
                    if (each.len == 0 or each.len > ITEMS_MAX) return false;
                    if (each.active >= each.len) return false;
                    for (each.slice()) |item| counts[@backingInt(item)] += 1;
                },
                .split => |each| {
                    if (!(each.ratio > 0 and each.ratio < 1)) return false;
                    for ([_]Index{ each.first, each.second }) |child| {
                        if (child == .none or @backingInt(child) >= NODES_MAX) return false;
                        if (tree.parents[@backingInt(child)] != index) return false;
                        if (top >= NODES_MAX) return false;
                        stack[top] = child;
                        top += 1;
                    }
                },
            }
        }
        for (counts) |count| {
            if (count != 1) return false;
        }
        for (tree.nodes, seen) |node, reached| {
            if (!reached and node != .free) return false;
        }
        return true;
    }
};
