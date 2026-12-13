//! Per-frame semantic accessibility tree built from `ymui.Frame` and deterministic frame-to-frame
//! diffing. Preserves parent/child hierarchy, bounding rects, closed roles, accessible names and
//! values, and stored semantic states (`on`, `selected`, `disabled`, `focused`, `expanded`,
//! `invalid`).

const std = @import("std");
const command = @import("command.zig");
const context = @import("context.zig");
const event = @import("event.zig");
const id_file = @import("id.zig");
const metrics = @import("metrics.zig");

const Allocator = std.mem.Allocator;
const Id = id_file.Id;
const Rect = metrics.Rect;
const Span = event.Span;

pub const Role = command.Semantic;
pub const State = command.SemanticState;

/// Index into `Tree.nodes`, or `.none` for root nodes with no semantic parent.
pub const NodeIndex = enum(u32) {
    none = std.math.maxInt(u32),
    _,
};

/// One semantic element in a frame's accessibility tree.
pub const Node = struct {
    id: Id,
    role: Role,
    parent: NodeIndex = .none,
    first_child: u32 = 0,
    child_count: u32 = 0,
    rect: Rect = .{},
    name: Span = .empty,
    value: Span = .empty,
    state: State = .{},
};

/// Owned accessibility snapshot of one frame. Valid after the next `ymui.begin()`.
pub const Tree = struct {
    nodes: []Node = &.{},
    children: []NodeIndex = &.{},
    roots: []NodeIndex = &.{},
    text: []u8 = &.{},
    focused: Id = .none,

    pub const empty: Tree = .{};

    pub fn deinit(tree: *Tree, gpa: Allocator) void {
        if (tree.nodes.len > 0) gpa.free(tree.nodes);
        if (tree.children.len > 0) gpa.free(tree.children);
        if (tree.roots.len > 0) gpa.free(tree.roots);
        if (tree.text.len > 0) gpa.free(tree.text);
        tree.* = .empty;
    }

    pub fn is_empty(tree: *const Tree) bool {
        return tree.nodes.len == 0;
    }

    pub fn node_at(tree: *const Tree, index: NodeIndex) *const Node {
        return &tree.nodes[@backingInt(index)];
    }

    pub fn name_of(tree: *const Tree, node: Node) []const u8 {
        if (node.name.len == 0) return "";
        return tree.text[node.name.start..][0..node.name.len];
    }

    pub fn value_of(tree: *const Tree, node: Node) []const u8 {
        if (node.value.len == 0) return "";
        return tree.text[node.value.start..][0..node.value.len];
    }

    pub fn children_of(tree: *const Tree, node: Node) []const NodeIndex {
        if (node.child_count == 0) return &.{};
        return tree.children[node.first_child..][0..node.child_count];
    }

    pub fn find(tree: *const Tree, id: Id) ?NodeIndex {
        if (id == .none) return null;
        for (tree.nodes, 0..) |node, i| {
            if (node.id == id) return @fromBackingInt(@as(u32, @intCast(i)));
        }
        return null;
    }
};

/// Closed set of change categories emitted by `diff`.
pub const EventKind = enum(u8) {
    added,
    removed,
    moved,
    name_changed,
    value_changed,
    state_changed,
    focus_changed,
    bounds_changed,
};

/// Minimal structural, property, bounds, or focus change between two accessibility trees.
pub const Event = union(EventKind) {
    added: struct {
        id: Id,
        parent: Id,
        role: Role,
        index: u32,
    },
    removed: struct {
        id: Id,
        parent: Id,
        role: Role,
    },
    moved: struct {
        id: Id,
        old_parent: Id,
        new_parent: Id,
        old_index: u32,
        new_index: u32,
    },
    name_changed: struct {
        id: Id,
        role: Role,
    },
    value_changed: struct {
        id: Id,
        role: Role,
    },
    state_changed: struct {
        id: Id,
        role: Role,
        old: State,
        new: State,
    },
    focus_changed: struct {
        old: Id,
        new: Id,
    },
    bounds_changed: struct {
        id: Id,
        old: Rect,
        new: Rect,
    },
};

/// Owned diff result from comparing two accessibility trees.
pub const Diff = struct {
    events: []Event = &.{},

    pub const empty: Diff = .{};

    pub fn deinit(d: *Diff, gpa: Allocator) void {
        if (d.events.len > 0) gpa.free(d.events);
        d.* = .empty;
    }

    pub fn is_empty(d: *const Diff) bool {
        return d.events.len == 0;
    }
};

/// Builds a semantic accessibility tree from a finished `ymui.Frame`.
pub fn build(gpa: Allocator, frame: *const command.Frame) Allocator.Error!Tree {
    return build_tree(gpa, frame, null);
}

/// Builds a semantic accessibility tree from a `ymui.Frame` enriched with its `Context` layout
/// hierarchy, bounding boxes, and active focus.
pub fn build_with_context(
    gpa: Allocator,
    frame: *const command.Frame,
    ctx: *const context.Context,
) Allocator.Error!Tree {
    return build_tree(gpa, frame, ctx);
}

fn build_tree(
    gpa: Allocator,
    frame: *const command.Frame,
    maybe_ctx: ?*const context.Context,
) Allocator.Error!Tree {
    var semantic_count: usize = 0;
    for (frame.data) |item| {
        if (item.semantic != .none) semantic_count += 1;
    }
    if (semantic_count == 0) return .empty;

    const data_len = frame.data.len;
    const rects = try gpa.alloc(Rect, data_len);
    defer gpa.free(rects);
    @memset(rects, .{});

    const has_rect = try gpa.alloc(bool, data_len);
    defer gpa.free(has_rect);
    @memset(has_rect, false);

    // 1. Collect bounding boxes from paint commands.
    for (frame.commands) |cmd| {
        if (cmd.data == .none) continue;
        switch (cmd.kind) {
            .scissor_end, .overlay_end => continue,
            else => {},
        }
        const idx = @backingInt(cmd.data);
        if (idx >= data_len) continue;
        if (has_rect[idx]) {
            rects[idx] = union_rect(rects[idx], cmd.box);
        } else {
            rects[idx] = cmd.box;
            has_rect[idx] = true;
        }
    }

    // 2. Index every UserData by id and resolve authoritative rects/parents from Context.
    var id_to_data: std.AutoHashMapUnmanaged(Id, u32) = .empty;
    defer id_to_data.deinit(gpa);
    try id_to_data.ensureTotalCapacity(gpa, @intCast(data_len));

    const parent_ids = try gpa.alloc(Id, data_len);
    defer gpa.free(parent_ids);

    for (frame.data, 0..) |item, i| {
        const idx: u32 = @intCast(i);
        if (item.id != .none) {
            const gop = id_to_data.getOrPutAssumeCapacity(item.id);
            if (!gop.found_existing) gop.value_ptr.* = idx;
        }
        var parent_id = item.parent;
        if (maybe_ctx) |ctx| {
            if (item.id != .none) {
                if (ctx.box_of(item.id)) |box| {
                    rects[i] = box;
                    has_rect[i] = true;
                }
                if (parent_id == .none) {
                    if (ctx.ids.getPtr(item.id)) |decl| parent_id = decl.parent;
                }
            }
        }
        parent_ids[i] = parent_id;
    }

    // 3. Propagate descendant rects upward to unpainted containers in a single reverse pass.
    const direct_rect = try gpa.dupe(bool, has_rect);
    defer gpa.free(direct_rect);
    var rev = data_len;
    while (rev > 0) {
        rev -= 1;
        if (!has_rect[rev]) continue;
        const pid = parent_ids[rev];
        if (pid == .none) continue;
        const p_idx = id_to_data.get(pid) orelse continue;
        if (p_idx == rev or direct_rect[p_idx]) continue;
        if (has_rect[p_idx]) {
            rects[p_idx] = union_rect(rects[p_idx], rects[rev]);
        } else {
            rects[p_idx] = rects[rev];
            has_rect[p_idx] = true;
        }
    }

    // 4. Map semantic UserData indices to contiguous NodeIndex values.
    const data_to_node = try gpa.alloc(NodeIndex, data_len);
    defer gpa.free(data_to_node);
    @memset(data_to_node, .none);

    var nodes = try gpa.alloc(Node, semantic_count);
    errdefer gpa.free(nodes);

    var text_buf: std.ArrayList(u8) = .empty;
    errdefer text_buf.deinit(gpa);

    var node_pos: u32 = 0;
    for (frame.data, 0..) |item, i| {
        if (item.semantic == .none) continue;
        data_to_node[i] = @fromBackingInt(node_pos);
        node_pos += 1;
    }

    const child_counts = try gpa.alloc(u32, semantic_count);
    defer gpa.free(child_counts);
    @memset(child_counts, 0);

    var root_count: usize = 0;
    var focused_id: Id = .none;

    for (frame.data, 0..) |item, i| {
        if (item.semantic == .none) continue;
        const n_idx = @backingInt(data_to_node[i]);
        const node_id: Id = if (item.id != .none)
            item.id
        else
            @fromBackingInt(@as(u64, i) + 1);

        const parent_node = resolve_semantic_parent(
            parent_ids,
            &id_to_data,
            data_to_node,
            i,
        );
        if (parent_node == .none) {
            root_count += 1;
        } else {
            child_counts[@backingInt(parent_node)] += 1;
        }

        const raw_name = resolve_name(frame, item);
        const name_span = try append_text(gpa, &text_buf, raw_name);

        const raw_value = resolve_value(frame, item);
        const value_span = try append_text(gpa, &text_buf, raw_value);

        const state = resolve_state(item, maybe_ctx);
        if (state.focused and focused_id == .none) focused_id = node_id;

        nodes[n_idx] = .{
            .id = node_id,
            .role = item.semantic,
            .parent = parent_node,
            .rect = rects[i],
            .name = name_span,
            .value = value_span,
            .state = state,
        };
    }

    // 5. Assign contiguous child ranges and populate `roots` and `children`.
    var total_children: usize = 0;
    for (nodes, child_counts) |*node, count| {
        node.first_child = @intCast(total_children);
        node.child_count = count;
        total_children += count;
    }

    const children: []NodeIndex = if (total_children > 0)
        try gpa.alloc(NodeIndex, total_children)
    else
        &.{};
    errdefer if (children.len > 0) gpa.free(children);

    const roots: []NodeIndex = if (root_count > 0)
        try gpa.alloc(NodeIndex, root_count)
    else
        &.{};
    errdefer if (roots.len > 0) gpa.free(roots);

    const write_cursor = try gpa.alloc(u32, semantic_count);
    defer gpa.free(write_cursor);
    for (nodes, 0..) |node, i| write_cursor[i] = node.first_child;

    var root_cursor: usize = 0;
    for (nodes, 0..) |node, i| {
        const self_index: NodeIndex = @fromBackingInt(@as(u32, @intCast(i)));
        if (node.parent == .none) {
            roots[root_cursor] = self_index;
            root_cursor += 1;
        } else {
            const p = @backingInt(node.parent);
            children[write_cursor[p]] = self_index;
            write_cursor[p] += 1;
        }
    }

    const owned_text = try text_buf.toOwnedSlice(gpa);
    return .{
        .nodes = nodes,
        .children = children,
        .roots = roots,
        .text = owned_text,
        .focused = focused_id,
    };
}

fn resolve_semantic_parent(
    parent_ids: []const Id,
    id_to_data: *const std.AutoHashMapUnmanaged(Id, u32),
    data_to_node: []const NodeIndex,
    start_data_idx: usize,
) NodeIndex {
    var cur = start_data_idx;
    var steps: usize = 0;
    while (steps < parent_ids.len) : (steps += 1) {
        const pid = parent_ids[cur];
        if (pid == .none) return .none;
        const p_idx = id_to_data.get(pid) orelse return .none;
        if (p_idx == cur) return .none;
        if (data_to_node[p_idx] != .none) return data_to_node[p_idx];
        cur = p_idx;
    }
    return .none;
}

fn resolve_name(frame: *const command.Frame, item: command.UserData) []const u8 {
    if (item.label.len > 0) return frame.bytes(item.label);
    if (item.contents.len > 0) return frame.bytes(item.contents);
    return "";
}

fn resolve_value(frame: *const command.Frame, item: command.UserData) []const u8 {
    if (item.value.len > 0) return frame.bytes(item.value);
    if (item.semantic == .link and item.link.len > 0) return frame.bytes(item.link);
    return "";
}

fn resolve_state(item: command.UserData, maybe_ctx: ?*const context.Context) State {
    var state = item.semantic_state;
    state.disabled = state.disabled or item.states.disabled;
    state.invalid = state.invalid or item.states.invalid;
    state.focused = state.focused or item.states.focus;
    if (maybe_ctx) |ctx| {
        if (item.id != .none and ctx.focus == item.id) state.focused = true;
    }
    if (item.states.on and !state.on and !state.selected) {
        switch (item.semantic) {
            .tab, .choice, .radio, .list_item, .menu_item, .tree_item, .row, .cell => {
                state.selected = true;
            },
            else => {
                state.on = true;
            },
        }
    }
    return state;
}

fn append_text(gpa: Allocator, buf: *std.ArrayList(u8), slice: []const u8) Allocator.Error!Span {
    if (slice.len == 0) return .empty;
    const start: u32 = @intCast(buf.items.len);
    try buf.appendSlice(gpa, slice);
    return .{ .start = start, .len = @intCast(slice.len) };
}

fn union_rect(a: Rect, b: Rect) Rect {
    const left = @min(a.x, b.x);
    const top = @min(a.y, b.y);
    const right = @max(a.x + a.width, b.x + b.width);
    const bottom = @max(a.y + a.height, b.y + b.height);
    return .{
        .x = left,
        .y = top,
        .width = right - left,
        .height = bottom - top,
    };
}

fn rect_eql(a: Rect, b: Rect) bool {
    return a.x == b.x and a.y == b.y and a.width == b.width and a.height == b.height;
}

fn non_focus_state(s: State) State {
    var copy = s;
    copy.focused = false;
    return copy;
}

fn parent_id_of(tree: *const Tree, node: Node) Id {
    return if (node.parent == .none) .none else tree.node_at(node.parent).id;
}

/// Computes a deterministic, minimal diff from `prev` to `next`.
pub fn diff(gpa: Allocator, prev: *const Tree, next: *const Tree) Allocator.Error!Diff {
    if (prev.is_empty() and next.is_empty()) return .empty;

    var prev_by_id: std.AutoHashMapUnmanaged(Id, NodeIndex) = .empty;
    defer prev_by_id.deinit(gpa);
    try prev_by_id.ensureTotalCapacity(gpa, @intCast(prev.nodes.len));
    for (prev.nodes, 0..) |node, i| {
        const gop = prev_by_id.getOrPutAssumeCapacity(node.id);
        if (!gop.found_existing) gop.value_ptr.* = @fromBackingInt(@as(u32, @intCast(i)));
    }

    var next_by_id: std.AutoHashMapUnmanaged(Id, NodeIndex) = .empty;
    defer next_by_id.deinit(gpa);
    try next_by_id.ensureTotalCapacity(gpa, @intCast(next.nodes.len));
    for (next.nodes, 0..) |node, i| {
        const gop = next_by_id.getOrPutAssumeCapacity(node.id);
        if (!gop.found_existing) gop.value_ptr.* = @fromBackingInt(@as(u32, @intCast(i)));
    }

    const prev_sibling_idx = try compute_sibling_indices(gpa, prev);
    defer gpa.free(prev_sibling_idx);
    const next_sibling_idx = try compute_sibling_indices(gpa, next);
    defer gpa.free(next_sibling_idx);

    // Precompute which surviving same-parent nodes genuinely reordered (minimal via LIS).
    const reordered = try compute_reordered_flags(gpa, prev, next, &prev_by_id);
    defer gpa.free(reordered);
    var events: std.ArrayList(Event) = .empty;
    errdefer events.deinit(gpa);

    // 1. Removals (reverse declaration order removes children before their parents).
    var rev = prev.nodes.len;
    while (rev > 0) {
        rev -= 1;
        const old = prev.nodes[rev];
        const kept = if (next_by_id.get(old.id)) |ni|
            next.node_at(ni).role == old.role
        else
            false;
        if (!kept) {
            try events.append(gpa, .{ .removed = .{
                .id = old.id,
                .parent = parent_id_of(prev, old),
                .role = old.role,
            } });
        }
    }

    // 2. Additions (forward declaration order adds parents before their children).
    for (next.nodes, 0..) |new, i| {
        const existed = if (prev_by_id.get(new.id)) |pi|
            prev.node_at(pi).role == new.role
        else
            false;
        if (!existed) {
            try events.append(gpa, .{ .added = .{
                .id = new.id,
                .parent = parent_id_of(next, new),
                .role = new.role,
                .index = next_sibling_idx[i],
            } });
        }
    }

    // 3. Moves and property updates on surviving nodes in deterministic declaration order.
    for (next.nodes, 0..) |new, i| {
        const pi = prev_by_id.get(new.id) orelse continue;
        const old = prev.node_at(pi).*;
        if (old.role != new.role) continue;

        const old_parent = parent_id_of(prev, old);
        const new_parent = parent_id_of(next, new);
        if (old_parent != new_parent or reordered[i]) {
            try events.append(gpa, .{ .moved = .{
                .id = new.id,
                .old_parent = old_parent,
                .new_parent = new_parent,
                .old_index = prev_sibling_idx[@backingInt(pi)],
                .new_index = next_sibling_idx[i],
            } });
        }

        if (!std.mem.eql(u8, prev.name_of(old), next.name_of(new))) {
            try events.append(gpa, .{ .name_changed = .{
                .id = new.id,
                .role = new.role,
            } });
        }

        if (!std.mem.eql(u8, prev.value_of(old), next.value_of(new))) {
            try events.append(gpa, .{ .value_changed = .{
                .id = new.id,
                .role = new.role,
            } });
        }

        if (non_focus_state(old.state) != non_focus_state(new.state)) {
            try events.append(gpa, .{ .state_changed = .{
                .id = new.id,
                .role = new.role,
                .old = old.state,
                .new = new.state,
            } });
        }

        if (!rect_eql(old.rect, new.rect)) {
            try events.append(gpa, .{ .bounds_changed = .{
                .id = new.id,
                .old = old.rect,
                .new = new.rect,
            } });
        }
    }

    // 4. Focus transition (single event per frame transition).
    if (prev.focused != next.focused) {
        try events.append(gpa, .{ .focus_changed = .{
            .old = prev.focused,
            .new = next.focused,
        } });
    }

    if (events.items.len == 0) return .empty;
    return .{ .events = try events.toOwnedSlice(gpa) };
}

fn compute_sibling_indices(gpa: Allocator, tree: *const Tree) Allocator.Error![]u32 {
    const indices = try gpa.alloc(u32, tree.nodes.len);
    @memset(indices, 0);
    for (tree.roots, 0..) |root, pos| {
        indices[@backingInt(root)] = @intCast(pos);
    }
    for (tree.nodes) |node| {
        for (tree.children_of(node), 0..) |child, pos| {
            indices[@backingInt(child)] = @intCast(pos);
        }
    }
    return indices;
}

fn compute_reordered_flags(
    gpa: Allocator,
    prev: *const Tree,
    next: *const Tree,
    prev_by_id: *const std.AutoHashMapUnmanaged(Id, NodeIndex),
) Allocator.Error![]bool {
    const flags = try gpa.alloc(bool, next.nodes.len);
    errdefer gpa.free(flags);
    @memset(flags, false);

    try mark_reordered_siblings(gpa, prev, next, prev.roots, next.roots, prev_by_id, flags);
    for (next.nodes) |new_parent| {
        const prev_parent_idx = prev_by_id.get(new_parent.id) orelse continue;
        const old_parent = prev.node_at(prev_parent_idx).*;
        if (old_parent.role != new_parent.role) continue;
        const old_children = prev.children_of(old_parent);
        const new_children = next.children_of(new_parent);
        if (old_children.len <= 1 or new_children.len <= 1) continue;
        try mark_reordered_siblings(gpa, prev, next, old_children, new_children, prev_by_id, flags);
    }
    return flags;
}

/// Marks the minimal set of surviving same-parent siblings whose relative order changed using
/// longest increasing subsequence over their old positions.
fn mark_reordered_siblings(
    gpa: Allocator,
    prev: *const Tree,
    next: *const Tree,
    old_list: []const NodeIndex,
    new_list: []const NodeIndex,
    prev_by_id: *const std.AutoHashMapUnmanaged(Id, NodeIndex),
    flags: []bool,
) Allocator.Error!void {
    if (old_list.len <= 1 or new_list.len <= 1) return;

    var old_pos: std.AutoHashMapUnmanaged(Id, u32) = .empty;
    defer old_pos.deinit(gpa);
    try old_pos.ensureTotalCapacity(gpa, @intCast(old_list.len));
    for (old_list, 0..) |idx, pos| {
        const node = prev.node_at(idx);
        old_pos.putAssumeCapacity(node.id, @intCast(pos));
    }

    const Surviving = struct {
        next_idx: u32,
        old_rank: u32,
    };
    var surviving: std.ArrayList(Surviving) = .empty;
    defer surviving.deinit(gpa);

    var strictly_increasing = true;
    var last_rank: u32 = 0;
    for (new_list) |idx| {
        const n_i = @backingInt(idx);
        const new_node = next.node_at(idx);
        const old_rank = old_pos.get(new_node.id) orelse continue;
        const pi = prev_by_id.get(new_node.id) orelse continue;
        if (prev.node_at(pi).role != new_node.role) continue;
        if (surviving.items.len > 0 and old_rank < last_rank) strictly_increasing = false;
        last_rank = old_rank;
        try surviving.append(gpa, .{ .next_idx = n_i, .old_rank = old_rank });
    }
    if (strictly_increasing or surviving.items.len <= 1) return;

    // Patience-style LIS to find the largest subset that stays in order.
    const count = surviving.items.len;
    const tails = try gpa.alloc(usize, count);
    defer gpa.free(tails);
    const prev_link = try gpa.alloc(usize, count);
    defer gpa.free(prev_link);
    const in_lis = try gpa.alloc(bool, count);
    defer gpa.free(in_lis);
    @memset(in_lis, false);

    const sentinel: usize = std.math.maxInt(usize);
    var lis_len: usize = 0;
    for (surviving.items, 0..) |item, i| {
        var lo: usize = 0;
        var hi: usize = lis_len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (surviving.items[tails[mid]].old_rank < item.old_rank) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        prev_link[i] = if (lo > 0) tails[lo - 1] else sentinel;
        tails[lo] = i;
        if (lo == lis_len) lis_len += 1;
    }

    var k = tails[lis_len - 1];
    while (k != sentinel) : (k = prev_link[k]) {
        in_lis[k] = true;
    }
    for (surviving.items, 0..) |item, i| {
        if (!in_lis[i]) flags[item.next_idx] = true;
    }
}
