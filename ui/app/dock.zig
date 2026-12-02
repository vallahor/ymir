//! The dock tree of the frame. A leaf holds a stack of panels (its tabs; one shows); a split
//! holds two nodes side by side or one over the other. Every panel is in exactly one stack,
//! so a drag moves a panel and never copies or loses it. Nodes live in a fixed array and name
//! each other by index: a tree is a plain value that a saved layout stores, and a subtree
//! keeps its meaning when a floating window owns it. A floating window is a second root: its
//! subtree draws in its own OS window, and the window keeps where its panel came from.

const std = @import("std");
const assert = std.debug.assert;

/// The panels of the frame. The sidebar and every tab kind are dockable panels.
pub const Item = enum(u8) {
    sidebar,
    chat,
    views,
    files,
    file,
    terminal,
    nets,
    plan,
    worker,
    settings,

    pub fn optional(item: Item) bool {
        return switch (item) {
            .sidebar, .chat, .views => false,
            .files, .file, .terminal, .nets, .plan, .worker, .settings => true,
        };
    }

    pub fn label(item: Item) []const u8 {
        return switch (item) {
            .sidebar => "Explorer",
            .chat => "Chat",
            .views => "Views",
            .files => "Files",
            .file => "File",
            .terminal => "Terminal",
            .nets => "Nets",
            .plan => "Plan",
            .worker => "Worker",
            .settings => "Settings",
        };
    }
};
pub const ITEMS_MAX: u32 = std.enums.values(Item).len;
/// A full binary tree with one panel per leaf: no operation needs more nodes.
pub const NODES_MAX: u32 = 2 * ITEMS_MAX - 1;

/// The saved layouts a user keeps, with default names "Layout 1" to "Layout 9" or custom names.
pub const LAYOUTS_MAX: u32 = 9;
pub const LAYOUT_NAME_BYTES_MAX: usize = 32;
pub const LAYOUT_NAMES: [LAYOUTS_MAX][]const u8 = names: {
    var names: [LAYOUTS_MAX][]const u8 = undefined;
    for (&names, 1..) |*name, number| name.* = std.fmt.comptimePrint("Layout {d}", .{number});
    break :names names;
};

pub const LayoutName = struct {
    bytes: [LAYOUT_NAME_BYTES_MAX]u8 = @splat(0),
    len: u8 = 0,

    pub fn slice(name: *const LayoutName) []const u8 {
        return name.bytes[0..name.len];
    }

    pub fn from(text: []const u8) LayoutName {
        var out: LayoutName = .{};
        const n: u8 = @intCast(@min(text.len, LAYOUT_NAME_BYTES_MAX));
        @memcpy(out.bytes[0..n], text[0..n]);
        out.len = n;
        return out;
    }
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

/// A floating window's place on the desktop, in logical pixels.
pub const WindowRect = struct { x: i32 = 0, y: i32 = 0, width: i32 = 0, height: i32 = 0 };

/// Where a floating panel docks when its window closes.
pub const Home = union(enum) {
    /// Beside the main root: the sidebar on the left, the views on the right.
    default,
    /// Into the stack that holds `anchor`, before `slot`.
    join: struct { anchor: Item, slot: u8 },
    /// On `side` of the node `levels` splits above the leaf of `anchor`, with the old ratio.
    split: struct { anchor: Item, levels: u8, side: Side, ratio: f32 },
};

/// A floating window: the root of its subtree (none: the slot is free), its place, and the
/// panel it was made for with that panel's place in the main tree.
pub const Float = struct {
    root: Index = .none,
    rect: WindowRect = .{},
    panel: Item = .sidebar,
    home: Home = .default,
};

/// At least one panel stays in the main window: the others float, one window each at most.
pub const FLOATS_MAX: u32 = ITEMS_MAX - 1;

pub const Place = struct { leaf: Index, slot: u32 };

/// The frame's side cards: the leaf at the left edge of a horizontal root and the leaf at the
/// right edge of what remains, when they do not hold the chat. They keep the side cards'
/// widths and toggles. The center is the node between them.
pub const Sides = struct { left: Index = .none, right: Index = .none, center: Index = .none };

pub const Error = error{ NotLeaf, NotEmpty, Unchanged, Last, Pinned };

pub const Tree = struct {
    nodes: [NODES_MAX]Node = @splat(.free),
    parents: [NODES_MAX]Index = @splat(.none),
    root: Index = .none,
    floats: [FLOATS_MAX]Float = @splat(.{}),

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

    /// The stack that holds `item`, or null when an optional panel is closed.
    pub fn find_opt(tree: *const Tree, item: Item) ?Place {
        for (tree.nodes, 0..) |node, number| {
            if (node != .leaf) continue;
            const slot = std.mem.findScalar(Item, node.leaf.slice(), item) orelse continue;
            return .{ .leaf = .at(@intCast(number)), .slot = @intCast(slot) };
        }
        return null;
    }

    /// True when `item` is currently docked or floating in `tree`.
    pub fn contains(tree: *const Tree, item: Item) bool {
        return tree.find_opt(item) != null;
    }

    /// The stack that holds `item`; asserts that `item` is in `tree`.
    pub fn find(tree: *const Tree, item: Item) Place {
        return tree.find_opt(item) orelse unreachable;
    }

    /// The first leaf of the main window's tree.
    pub fn first_leaf(tree: *const Tree) Index {
        var node = tree.root;
        while (tree.split_of(node)) |s| node = s.first;
        return node;
    }

    /// Opens `item` into leaf `target` (or activates it when already present).
    pub fn open(tree: *Tree, item: Item, target: Index) Error!void {
        if (tree.find_opt(item) != null) {
            tree.show(item);
            return;
        }
        const stack = tree.leaf(target) orelse return error.NotLeaf;
        stack.insert(stack.len, item);
    }

    /// Closes optional panel `item`, removing it from its stack and collapsing empty leaves.
    pub fn close_item(tree: *Tree, item: Item) Error!void {
        if (!item.optional()) return error.Pinned;
        const from = tree.find_opt(item) orelse return error.Unchanged;
        if (tree.is_last_in_main(from)) return error.Last;
        tree.take(from);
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

    /// The floating window whose subtree holds `index`; null: the main tree.
    pub fn float_of(tree: *const Tree, index: Index) ?u32 {
        assert(index != .none);
        var node = index;
        for (0..NODES_MAX) |_| {
            const parent = tree.parents[@backingInt(node)];
            if (parent == .none) break;
            node = parent;
        }
        return tree.float_rooted(node);
    }

    fn float_rooted(tree: *const Tree, root: Index) ?u32 {
        for (tree.floats, 0..) |each, slot| {
            if (each.root == root) return @intCast(slot);
        }
        return null;
    }

    fn is_last_in_main(tree: *const Tree, from: Place) bool {
        return tree.float_of(from.leaf) == null and
            tree.nodes[@backingInt(from.leaf)].leaf.len == 1 and
            tree.parents[@backingInt(from.leaf)] == .none;
    }

    /// Moves `item` into a new floating window at `rect` and returns the window's slot. A
    /// panel from the main tree keeps its place there as the window's home.
    pub fn float(tree: *Tree, item: Item, rect: WindowRect) Error!u32 {
        const from = tree.find(item);
        const owner = tree.float_of(from.leaf);
        const alone = tree.nodes[@backingInt(from.leaf)].leaf.len == 1 and
            tree.parents[@backingInt(from.leaf)] == .none;
        if (owner != null and alone) return error.Unchanged;
        if (owner == null and alone) return error.Last;
        const home: Home = if (owner == null) tree.home_of(from) else .default;
        tree.take(from);
        // At least one panel stays in the main window, so a slot is always free.
        const slot = tree.float_rooted(.none).?;
        const fresh = tree.alloc();
        tree.nodes[@backingInt(fresh)] = .{ .leaf = .of(item) };
        tree.parents[@backingInt(fresh)] = .none;
        tree.floats[slot] = .{ .root = fresh, .rect = rect, .panel = item, .home = home };
        return slot;
    }

    /// The place of the panel at `from` in the main tree: the stack it shares, or the side
    /// of the node beside it.
    fn home_of(tree: *const Tree, from: Place) Home {
        const stack = &tree.nodes[@backingInt(from.leaf)].leaf;
        if (stack.len > 1) {
            const other: u32 = if (from.slot == 0) 1 else 0;
            return .{ .join = .{ .anchor = stack.items[other], .slot = @intCast(from.slot) } };
        }
        const joint = tree.split_of(tree.parents[@backingInt(from.leaf)]) orelse return .default;
        const first = joint.first == from.leaf;
        const side: Side = switch (joint.axis) {
            .horizontal => if (first) .left else .right,
            .vertical => if (first) .top else .bottom,
        };
        // The leaf at the near edge of the sibling, and the splits down to it.
        var node = if (first) joint.second else joint.first;
        var levels: u8 = 0;
        for (0..NODES_MAX) |_| {
            const inner = tree.split_of(node) orelse break;
            node = if (first) inner.first else inner.second;
            levels += 1;
        }
        const anchor = tree.nodes[@backingInt(node)].leaf.items[0];
        return .{ .split = .{
            .anchor = anchor,
            .levels = levels,
            .side = side,
            .ratio = joint.ratio,
        } };
    }

    /// Closes the floating window `slot`: its panel docks at its home (or its default place
    /// when the home is gone), the other panels of the window join the panel's stack.
    pub fn unfloat(tree: *Tree, slot: u32) void {
        const window = tree.floats[slot];
        assert(window.root != .none);
        var items: [ITEMS_MAX]Item = undefined;
        var count: u32 = 0;
        var stack: [NODES_MAX]Index = undefined;
        stack[0] = window.root;
        var top: u32 = 1;
        while (top > 0) {
            top -= 1;
            switch (tree.nodes[@backingInt(stack[top])]) {
                .free => unreachable,
                .leaf => |each| for (each.slice()) |item| {
                    items[count] = item;
                    count += 1;
                },
                .split => |joint| {
                    assert(top + 2 <= NODES_MAX);
                    stack[top] = joint.second;
                    stack[top + 1] = joint.first;
                    top += 2;
                },
            }
        }
        assert(count > 0);
        const kept = std.mem.findScalar(Item, items[0..count], window.panel) != null;
        const first = if (kept) window.panel else items[0];
        tree.take(tree.find(first));
        tree.dock_home(first, if (kept) window.home else .default);
        for (items[0..count]) |item| {
            if (item == first) continue;
            tree.take(tree.find(item));
            const target = tree.leaf(tree.find(first).leaf).?;
            target.insert(target.len, item);
        }
        tree.show(first);
        assert(tree.floats[slot].root == .none);
    }

    /// Puts `item`, which no stack holds, at `home` in the main tree, else at its default
    /// place beside the main root.
    fn dock_home(tree: *Tree, item: Item, home: Home) void {
        switch (home) {
            .default => {},
            .join => |at| if (tree.find_opt(at.anchor)) |place| {
                if (tree.float_of(place.leaf) == null) {
                    const stack = tree.leaf(place.leaf).?;
                    stack.insert(@min(at.slot, stack.len), item);
                    return;
                }
            },
            .split => |at| if (tree.find_opt(at.anchor)) |place| {
                if (tree.float_of(place.leaf) == null) {
                    var node = place.leaf;
                    for (0..at.levels) |_| {
                        const parent = tree.parents[@backingInt(node)];
                        if (parent == .none) break;
                        node = parent;
                    }
                    tree.insert_split(item, node, at.side, at.ratio);
                    return;
                }
            },
        }
        const side: Side = if (item == .sidebar) .left else .right;
        tree.insert_split(item, tree.root, side, if (item == .sidebar) 0.2 else 0.6);
    }

    /// Puts `item` into the stack `target` before `slot` (past the end: last) and shows it.
    /// The stack it leaves closes when it empties.
    pub fn move(tree: *Tree, item: Item, target: Index, slot: u32) Error!void {
        const stack = tree.leaf(target) orelse return error.NotLeaf;
        const from = tree.find(item);
        if (tree.is_last_in_main(from) and tree.float_of(target) != null) return error.Last;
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
        if (tree.is_last_in_main(from) and tree.float_of(target) != null) return error.Last;
        if (from.leaf == target and stack.len == 1) return error.Unchanged;
        // The source closes first, so the new nodes always fit.
        tree.take(from);
        tree.insert_split(item, target, side, 0.5);
    }

    /// Puts `item`, which no stack holds, in a new leaf on `side` of the node `target`.
    fn insert_split(tree: *Tree, item: Item, target: Index, side: Side, ratio: f32) void {
        assert(ratio > 0 and ratio < 1);
        const fresh = tree.alloc();
        tree.nodes[@backingInt(fresh)] = .{ .leaf = .of(item) };
        const joint = tree.alloc();
        const parent = tree.parents[@backingInt(target)];
        tree.replace(parent, target, joint);
        const before = side == .left or side == .top;
        tree.nodes[@backingInt(joint)] = .{ .split = .{
            .axis = if (side == .left or side == .right) .horizontal else .vertical,
            .ratio = ratio,
            .first = if (before) fresh else target,
            .second = if (before) target else fresh,
        } };
        tree.parents[@backingInt(joint)] = parent;
        tree.parents[@backingInt(target)] = joint;
        tree.parents[@backingInt(fresh)] = joint;
    }

    /// Closes the empty leaf `target`: its sibling takes the place of their split. The root
    /// leaf of a floating window closes the window.
    pub fn close(tree: *Tree, target: Index) Error!void {
        const stack = tree.leaf(target) orelse return error.NotLeaf;
        if (stack.len != 0) return error.NotEmpty;
        const parent = tree.parents[@backingInt(target)];
        if (parent == .none) {
            const slot = tree.float_rooted(target) orelse return error.Last;
            tree.nodes[@backingInt(target)] = .free;
            tree.floats[slot] = .{};
            return;
        }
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
            if (tree.root == old) {
                tree.root = new;
            } else {
                tree.floats[tree.float_rooted(old).?].root = new;
            }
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

    /// The tree is whole: every node reached once from the main root or a floating window's
    /// root, each item in one non-empty stack, ratios inside (0, 1), each window with a size,
    /// and the chat in the main tree. A saved tree loads only when it is valid.
    pub fn valid(tree: *const Tree) bool {
        var seen: [NODES_MAX]bool = @splat(false);
        var counts: [ITEMS_MAX]u8 = @splat(0);
        var stack: [NODES_MAX]Index = undefined;
        var top: u32 = 0;
        var roots: [FLOATS_MAX + 1]Index = undefined;
        roots[0] = tree.root;
        var roots_count: u32 = 1;
        for (tree.floats) |each| {
            if (each.root == .none) continue;
            if (each.rect.width <= 0 or each.rect.height <= 0) return false;
            roots[roots_count] = each.root;
            roots_count += 1;
        }
        for (roots[0..roots_count]) |root| {
            if (root == .none or @backingInt(root) >= NODES_MAX) return false;
            if (tree.parents[@backingInt(root)] != .none) return false;
            if (top >= NODES_MAX) return false;
            stack[top] = root;
            top += 1;
        }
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
        for (std.enums.values(Item)) |item| {
            const count = counts[@backingInt(item)];
            if (item.optional()) {
                if (count > 1) return false;
            } else {
                if (count != 1) return false;
            }
        }
        for (tree.nodes, seen) |node, reached| {
            if (!reached and node != .free) return false;
        }
        return true;
    }
};
