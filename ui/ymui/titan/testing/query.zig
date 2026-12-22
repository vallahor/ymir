//! Frame snapshots and node queries. `FrameSnapshot.capture` copies what a test reads of one
//! frame (the painted elements with their semantics, the tagged layout elements, focus and tab
//! stops) into an arena, so a query never reads the context's buffers after the next frame.

const std = @import("std");
const ymui = @import("ymui");
const diagnostics = @import("diagnostics.zig");

const Allocator = std.mem.Allocator;
const Id = ymui.Id;
const Rect = ymui.metrics.Rect;
const Point = ymui.metrics.Point;
const Role = ymui.a11y.Role;
const State = ymui.command.SemanticState;
const Frame = ymui.Frame;
const Context = ymui.Context;
const Diagnostics = diagnostics.Diagnostics;

pub const NODES_MAX: u32 = 8192;
pub const CLIP_DEPTH_MAX: u32 = 64;
pub const PATH_DEPTH_MAX: u32 = 64;

pub const NodeIndex = enum(u32) { none = std.math.maxInt(u32), _ };
/// A range of `FrameSnapshot.text`.
pub const Span = struct { start: u32 = 0, len: u32 = 0 };

/// Where a node came from: a painted element with user data, an accessibility node with no
/// paint, or a layout tag alone.
pub const Provenance = enum(u8) { painted, semantic, tagged };

pub const Node = struct {
    id: Id,
    parent_id: Id,
    parent: NodeIndex = .none,
    role: Role,
    state: State,
    provenance: Provenance,
    /// The union of the element's command boxes, or its layout box.
    rect: Rect,
    /// The scissor in force at the element's first command.
    clip: Rect,
    z: i16,
    paint_order: u32,
    tab_index: ?u32 = null,
    focused: bool = false,
    tag: Span = .{},
    name: Span = .{},
    value: Span = .{},
    id_path: Span = .{},
};

/// A node with its text resolved; valid while its snapshot lives.
pub const NodeView = struct {
    index: NodeIndex,
    id: Id,
    role: Role,
    state: State,
    provenance: Provenance,
    rect: Rect,
    clip: Rect,
    z: i16,
    paint_order: u32,
    tab_index: ?u32,
    focused: bool,
    visible: bool,
    clipped: bool,
    tag: []const u8,
    name: []const u8,
    value: []const u8,
    id_path: []const u8,

    pub fn center(view: NodeView) Point {
        const box = intersect(view.rect, view.clip) orelse view.rect;
        return .{ .x = box.x + box.width / 2, .y = box.y + box.height / 2 };
    }
};

/// A conjunction of node properties; null fields match anything. Text fields match exactly.
pub const Query = struct {
    id_path: ?[]const u8 = null,
    /// Whole trailing segments of `id_path`: "check" matches "column/check".
    path_suffix: ?[]const u8 = null,
    tag: ?[]const u8 = null,
    role: ?Role = null,
    name: ?[]const u8 = null,
    visible: ?bool = null,
    clipped: ?bool = null,
    focused: ?bool = null,
    z_min: ?i16 = null,
    provenance: ?Provenance = null,

    pub fn by_tag(tag: []const u8) Query {
        return .{ .tag = tag };
    }

    pub fn by_role(role: Role, name: []const u8) Query {
        return .{ .role = role, .name = name };
    }

    pub fn matches(q: Query, view: NodeView) bool {
        if (q.id_path) |p| if (!std.mem.eql(u8, view.id_path, p)) return false;
        if (q.path_suffix) |p| if (!suffix_matches(view.id_path, p)) return false;
        if (q.tag) |t| if (!std.mem.eql(u8, view.tag, t)) return false;
        if (q.role) |r| if (view.role != r) return false;
        if (q.name) |n| if (!std.mem.eql(u8, view.name, n)) return false;
        if (q.visible) |v| if (view.visible != v) return false;
        if (q.clipped) |c| if (view.clipped != c) return false;
        if (q.focused) |f| if (view.focused != f) return false;
        if (q.z_min) |z| if (view.z < z) return false;
        if (q.provenance) |p| if (view.provenance != p) return false;
        return true;
    }

    /// A short label for a diagnostic.
    fn label(q: Query) []const u8 {
        return q.id_path orelse q.path_suffix orelse q.tag orelse q.name orelse
            if (q.role) |r| @tagName(r) else "<query>";
    }
};

/// The expected properties of one node; null fields are not checked.
pub const NodeExpectation = struct {
    role: ?Role = null,
    name: ?[]const u8 = null,
    value: ?[]const u8 = null,
    visible: ?bool = null,
    focused: ?bool = null,
    on: ?bool = null,
    selected: ?bool = null,
    disabled: ?bool = null,
    expanded: ?bool = null,
    tab_index: ?u32 = null,
    provenance: ?Provenance = null,
};

pub const CaptureError = Allocator.Error || error{ NodesFull, ClipDepthExceeded, PathTooDeep };
pub const FindError = error{ NodeNotFound, NodeAmbiguous };
pub const ExpectError = FindError || error{ExpectationFailed};

pub const FrameSnapshot = struct {
    nodes: []const Node = &.{},
    text: []const u8 = &.{},
    tab_stops: []const Id = &.{},
    focus: Id = .none,
    command_count: u32 = 0,
    refresh: bool = false,
    wake_at_ms: ?u64 = null,

    pub const empty: FrameSnapshot = .{};

    pub fn capture(
        arena: Allocator,
        frame: *const Frame,
        ctx: *const Context,
    ) CaptureError!FrameSnapshot {
        var nodes: std.ArrayList(Node) = .empty;
        var text: std.ArrayList(u8) = .empty;
        var index_of: std.hash_map.Auto(Id, NodeIndex) = .empty;
        const everything: Rect = .{ .x = -1e9, .y = -1e9, .width = 2e9, .height = 2e9 };
        var clips: [CLIP_DEPTH_MAX]Rect = undefined;
        var clip_depth: u32 = 0;
        var clip = everything;
        for (frame.commands, 0..) |*item, order| {
            switch (item.kind) {
                .scissor_start => {
                    if (clip_depth >= CLIP_DEPTH_MAX) return error.ClipDepthExceeded;
                    clips[clip_depth] = clip;
                    clip_depth += 1;
                    clip = intersect(clip, item.box) orelse zero_at(item.box);
                },
                .scissor_end => if (clip_depth > 0) {
                    clip_depth -= 1;
                    clip = clips[clip_depth];
                },
                else => {},
            }
            const data = frame.user_data(item) orelse continue;
            if (data.id == .none) continue;
            const slot = try index_of.getOrPut(arena, data.id);
            if (slot.found_existing) {
                const node = &nodes.items[@backingInt(slot.value_ptr.*)];
                node.rect = merge(node.rect, item.box);
                if (node.role == .none) node.role = data.semantic;
                if (node.name.len == 0) node.name = try add(arena, &text, frame.bytes(data.label));
                continue;
            }
            if (nodes.items.len >= NODES_MAX) return error.NodesFull;
            slot.value_ptr.* = @fromBackingInt(@as(u32, @intCast(nodes.items.len)));
            try nodes.append(arena, .{
                .id = data.id,
                .parent_id = data.parent,
                .role = data.semantic,
                .state = data.semantic_state,
                .provenance = .painted,
                .rect = item.box,
                .clip = clip,
                .z = item.z,
                .paint_order = @intCast(order),
                .tag = try add(arena, &text, frame.bytes(data.tag)),
                .name = try add(arena, &text, frame.bytes(data.label)),
                .value = try add(arena, &text, frame.bytes(data.value)),
            });
        }
        // The accessibility tree is the authority on roles, names, states and parents.
        const tree = try ymui.a11y.build_with_context(arena, frame, ctx);
        for (tree.nodes) |item| {
            if (item.id == .none) continue;
            const slot = try index_of.getOrPut(arena, item.id);
            if (!slot.found_existing) {
                if (nodes.items.len >= NODES_MAX) return error.NodesFull;
                slot.value_ptr.* = @fromBackingInt(@as(u32, @intCast(nodes.items.len)));
                try nodes.append(arena, .{
                    .id = item.id,
                    .parent_id = .none,
                    .role = item.role,
                    .state = item.state,
                    .provenance = .semantic,
                    .rect = item.rect,
                    .clip = clip_of(ctx, item.id),
                    .z = 0,
                    .paint_order = std.math.maxInt(u32),
                });
            }
            const node = &nodes.items[@backingInt(slot.value_ptr.*)];
            node.role = item.role;
            node.state = item.state;
            node.rect = item.rect;
            if (item.parent != .none) node.parent_id = tree.nodes[@backingInt(item.parent)].id;
            if (item.name.len > 0) node.name = try add(arena, &text, tree.name_of(item));
            if (item.value.len > 0) node.value = try add(arena, &text, tree.value_of(item));
        }
        for (ctx.tags.items) |tagged| {
            const tag = ctx.tag_of(tagged.id) orelse continue;
            if (index_of.get(tagged.id)) |index| {
                const node = &nodes.items[@backingInt(index)];
                if (node.tag.len == 0) node.tag = try add(arena, &text, tag);
                continue;
            }
            if (nodes.items.len >= NODES_MAX) return error.NodesFull;
            const index: NodeIndex = @fromBackingInt(@as(u32, @intCast(nodes.items.len)));
            try index_of.put(arena, tagged.id, index);
            const box = ctx.box_of(tagged.id) orelse Rect{};
            try nodes.append(arena, .{
                .id = tagged.id,
                .parent_id = .none,
                .role = .none,
                .state = .{},
                .provenance = .tagged,
                .rect = box,
                .clip = clip_of(ctx, tagged.id),
                .z = 0,
                .paint_order = std.math.maxInt(u32),
                .tag = try add(arena, &text, tag),
            });
        }
        const stops = try arena.alloc(Id, ctx.tabs.stops.items.len);
        for (stops, ctx.tabs.stops.items) |*out, stop| out.* = stop.id;
        for (nodes.items) |*node| {
            node.parent = index_of.get(node.parent_id) orelse .none;
            node.focused = node.id != .none and node.id == ctx.focus;
            for (stops, 0..) |stop, index| {
                if (stop == node.id) node.tab_index = @intCast(index);
            }
        }
        for (nodes.items) |*node| node.id_path = try add_path(arena, &text, nodes.items, node);
        return .{
            .nodes = nodes.items,
            .text = text.items,
            .tab_stops = stops,
            .focus = ctx.focus,
            .command_count = @intCast(frame.commands.len),
            .refresh = frame.refresh != null,
            .wake_at_ms = frame.wake_at_ms,
        };
    }

    /// The clip of an element that paints nothing: the window, cut by each clip around it.
    fn clip_of(ctx: *const ymui.Context, id: Id) Rect {
        const size = ctx.metrics.size;
        var clip: Rect = .{ .width = size.width, .height = size.height };
        var at = (ctx.ids.get(id) orelse return clip).clip_parent;
        for (0..CLIP_DEPTH_MAX) |_| {
            const declared = ctx.ids.get(at) orelse break;
            if (ctx.box_of(at)) |box| {
                const cut: Rect = .{
                    .x = if (declared.clip_x) box.x else clip.x,
                    .y = if (declared.clip_y) box.y else clip.y,
                    .width = if (declared.clip_x) box.width else clip.width,
                    .height = if (declared.clip_y) box.height else clip.height,
                };
                clip = intersect(clip, cut) orelse return .{ .x = clip.x, .y = clip.y };
            }
            at = declared.clip_parent;
        }
        return clip;
    }

    pub fn view(s: *const FrameSnapshot, index: NodeIndex) NodeView {
        const node = s.nodes[@backingInt(index)];
        const shown = intersect(node.rect, node.clip);
        const area = node.rect.width > 0 and node.rect.height > 0;
        return .{
            .index = index,
            .id = node.id,
            .role = node.role,
            .state = node.state,
            .provenance = node.provenance,
            .rect = node.rect,
            .clip = node.clip,
            .z = node.z,
            .paint_order = node.paint_order,
            .tab_index = node.tab_index,
            .focused = node.focused,
            .visible = area and shown != null,
            .clipped = if (shown) |box| !std.meta.eql(box, node.rect) else area,
            .tag = s.slice(node.tag),
            .name = s.slice(node.name),
            .value = s.slice(node.value),
            .id_path = s.slice(node.id_path),
        };
    }

    pub fn count(s: *const FrameSnapshot, q: Query) u32 {
        var total: u32 = 0;
        for (0..s.nodes.len) |index| {
            if (q.matches(s.view(@fromBackingInt(@as(u32, @intCast(index)))))) total += 1;
        }
        return total;
    }

    pub fn find_first(s: *const FrameSnapshot, q: Query) ?NodeView {
        for (0..s.nodes.len) |index| {
            const v = s.view(@fromBackingInt(@as(u32, @intCast(index))));
            if (q.matches(v)) return v;
        }
        return null;
    }

    /// Writes the matches into `out` and returns their count (it may exceed `out.len`).
    pub fn find_all(s: *const FrameSnapshot, q: Query, out: []NodeIndex) u32 {
        var total: u32 = 0;
        for (0..s.nodes.len) |index| {
            const node_index: NodeIndex = @fromBackingInt(@as(u32, @intCast(index)));
            if (!q.matches(s.view(node_index))) continue;
            if (total < out.len) out[total] = node_index;
            total += 1;
        }
        return total;
    }

    /// The one node of the query.
    pub fn find_one(s: *const FrameSnapshot, q: Query, diag: ?*Diagnostics) FindError!NodeView {
        const total = s.count(q);
        if (total == 1) return s.find_first(q).?;
        if (diag) |d| d.mismatch(q.label(), .query, .{ .integer = 1 }, .{ .integer = total });
        return if (total == 0) error.NodeNotFound else error.NodeAmbiguous;
    }

    /// The visible node on top at `point`: the highest z, then the last painted.
    pub fn topmost_at(s: *const FrameSnapshot, point: Point) ?NodeView {
        var best: ?NodeView = null;
        for (0..s.nodes.len) |index| {
            const v = s.view(@fromBackingInt(@as(u32, @intCast(index))));
            if (!v.visible or v.provenance != .painted) continue;
            const box = intersect(v.rect, v.clip) orelse continue;
            if (!contains(box, point)) continue;
            if (best) |b| {
                if (v.z < b.z) continue;
                if (v.z == b.z and v.paint_order < b.paint_order) continue;
            }
            best = v;
        }
        return best;
    }

    pub fn expect(
        s: *const FrameSnapshot,
        q: Query,
        e: NodeExpectation,
        diag: ?*Diagnostics,
    ) ExpectError!void {
        var local: Diagnostics = .{};
        const d = diag orelse &local;
        defer if (diag == null) local.report();
        const v = try s.find_one(q, d);
        if (check_node(v, e, d)) return;
        return error.ExpectationFailed;
    }

    fn slice(s: *const FrameSnapshot, span: Span) []const u8 {
        return s.text[span.start..][0..span.len];
    }
};

/// Checks `e` against `v`; writes the first mismatch into `d`.
fn check_node(v: NodeView, e: NodeExpectation, d: *Diagnostics) bool {
    const p = v.id_path;
    if (e.role) |r| if (v.role != r) {
        d.mismatch(p, .role, .{ .role = r }, .{ .role = v.role });
        return false;
    };
    if (e.name) |n| if (!std.mem.eql(u8, v.name, n)) {
        d.mismatch(p, .name, .{ .text = n }, .{ .text = v.name });
        return false;
    };
    if (e.value) |n| if (!std.mem.eql(u8, v.value, n)) {
        d.mismatch(p, .value, .{ .text = n }, .{ .text = v.value });
        return false;
    };
    const flags = [_]struct { diagnostics.Field, ?bool, bool }{
        .{ .visible, e.visible, v.visible },
        .{ .focused, e.focused, v.focused },
        .{ .on, e.on, v.state.on },
        .{ .selected, e.selected, v.state.selected },
        .{ .disabled, e.disabled, v.state.disabled },
        .{ .expanded, e.expanded, v.state.expanded },
    };
    for (flags) |flag| {
        const field, const expected, const actual = flag;
        if (expected) |want| if (want != actual) {
            d.mismatch(p, field, .{ .boolean = want }, .{ .boolean = actual });
            return false;
        };
    }
    if (e.tab_index) |want| if (v.tab_index != want) {
        const actual: diagnostics.Value = if (v.tab_index) |t| .{ .integer = t } else .none;
        d.mismatch(p, .tab_index, .{ .integer = want }, actual);
        return false;
    };
    if (e.provenance) |want| if (v.provenance != want) {
        const actual: diagnostics.Value = .{ .text = @tagName(v.provenance) };
        d.mismatch(p, .provenance, .{ .text = @tagName(want) }, actual);
        return false;
    };
    return true;
}

fn add(arena: Allocator, text: *std.ArrayList(u8), bytes: []const u8) Allocator.Error!Span {
    const start: u32 = @intCast(text.items.len);
    try text.appendSlice(arena, bytes);
    return .{ .start = start, .len = @intCast(bytes.len) };
}

fn segment_of(text: []const u8, node: *const Node) []const u8 {
    if (node.tag.len > 0) return text[node.tag.start..][0..node.tag.len];
    if (node.role != .none) return @tagName(node.role);
    return "_";
}

/// The node's path from its root: the tag of each node, or its role, joined by '/'.
fn add_path(
    arena: Allocator,
    text: *std.ArrayList(u8),
    nodes: []const Node,
    node: *const Node,
) CaptureError!Span {
    var chain: [PATH_DEPTH_MAX]*const Node = undefined;
    var depth: u32 = 0;
    var at: ?*const Node = node;
    while (at) |current| {
        if (depth >= PATH_DEPTH_MAX) return error.PathTooDeep;
        chain[depth] = current;
        depth += 1;
        at = if (current.parent == .none) null else &nodes[@backingInt(current.parent)];
    }
    const start: u32 = @intCast(text.items.len);
    var index = depth;
    while (index > 0) {
        index -= 1;
        const part = segment_of(text.items, chain[index]);
        // `part` may point into `text`: copy it before the append can move the buffer.
        var buffer: [256]u8 = undefined;
        const len = @min(part.len, buffer.len);
        @memcpy(buffer[0..len], part[0..len]);
        try text.appendSlice(arena, buffer[0..len]);
        if (index > 0) try text.append(arena, '/');
    }
    return .{ .start = start, .len = @as(u32, @intCast(text.items.len)) - start };
}

fn suffix_matches(path: []const u8, suffix: []const u8) bool {
    if (!std.mem.endsWith(u8, path, suffix)) return false;
    if (path.len == suffix.len) return true;
    return path[path.len - suffix.len - 1] == '/';
}

pub fn intersect(a: Rect, b: Rect) ?Rect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.width, b.x + b.width);
    const y1 = @min(a.y + a.height, b.y + b.height);
    if (x1 <= x0 or y1 <= y0) return null;
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

fn merge(a: Rect, b: Rect) Rect {
    if (a.width <= 0 or a.height <= 0) return b;
    if (b.width <= 0 or b.height <= 0) return a;
    const x0 = @min(a.x, b.x);
    const y0 = @min(a.y, b.y);
    const x1 = @max(a.x + a.width, b.x + b.width);
    const y1 = @max(a.y + a.height, b.y + b.height);
    return .{ .x = x0, .y = y0, .width = x1 - x0, .height = y1 - y0 };
}

fn zero_at(box: Rect) Rect {
    return .{ .x = box.x, .y = box.y, .width = 0, .height = 0 };
}

fn contains(box: Rect, point: Point) bool {
    return point.x >= box.x and point.y >= box.y and point.x < box.x + box.width and
        point.y < box.y + box.height;
}

test "Query: path suffix matches whole segments" {
    try std.testing.expect(suffix_matches("column/check", "check"));
    try std.testing.expect(suffix_matches("check", "check"));
    try std.testing.expect(!suffix_matches("column/recheck", "check"));
}
