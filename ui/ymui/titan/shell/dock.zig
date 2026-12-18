//! Dock: panels in tab groups (areas) inside a tree of horizontal and vertical splits.
//!
//! `DockState` is the caller's fixed-capacity tree: split nodes with a ratio, tab nodes with
//! ordered panel ids and an active tab, and a zoomed area that fills the dock while it is set.
//! Zoom only changes what draws, so the split tree comes back exactly when it is cleared. A tab
//! dragged onto a tab bar moves there; dragged onto the body of an area it splits that area at
//! the nearest edge (or joins it at the center). An area that loses its last tab goes, and its
//! sibling takes the place of the split. `serialize_layout` writes a canonical JSON text and
//! `deserialize_layout` reads one back with strict checks, so a layout lives across sessions.
//!
//! `Dock(Spec)` draws the state with the design-system recipe and reports what happened as a
//! `Response`. Steady frames do not allocate.

const std = @import("std");
const assert = std.debug.assert;
const ymui = @import("ymui");
const tokens = @import("../tokens/tokens.zig");
const recipe = @import("../recipe.zig");
const parts = @import("../parts.zig");
const ds = @import("../ds.zig");
const catalog = @import("../controls/catalog.zig");
const drag = @import("../base/drag.zig");

pub const Error = parts.Error || error{CapacityExceeded};

/// The most nodes (splits and areas) of one dock.
pub const AREAS_MAX: u32 = 32;
/// The most tabs of one area.
pub const TABS_MAX: u32 = 16;
/// The largest saved layout `deserialize_layout` reads.
pub const LAYOUT_BYTES_MAX: u32 = 16 * 1024;
/// The smallest share of a split side; a ratio stays in `[RATIO_MIN, 1 - RATIO_MIN]`.
pub const RATIO_MIN: f32 = 0.05;
pub const LAYOUT_VERSION: u32 = 1;
/// The share of an area body near an edge where a drop splits instead of joining.
pub const EDGE_ZONE: f32 = 0.25;

comptime {
    assert(AREAS_MAX < std.math.maxInt(u8));
    assert(TABS_MAX <= std.math.maxInt(u8));
}

/// A node of the dock tree: an index into `DockState.nodes`.
pub const AreaId = enum(u8) {
    none = std.math.maxInt(u8),
    _,

    pub fn of(slot: u32) AreaId {
        assert(slot < AREAS_MAX);
        return @fromBackingInt(@as(u8, @intCast(slot)));
    }

    pub fn index(area: AreaId) u32 {
        assert(area != .none);
        return @backingInt(area);
    }
};

/// A panel the caller owns; the dock only orders and shows it.
pub const PanelId = enum(u16) {
    _,

    pub fn of(number: u16) PanelId {
        return @fromBackingInt(number);
    }

    pub fn value(panel: PanelId) u16 {
        return @backingInt(panel);
    }
};

/// `horizontal` puts the sides left and right, `vertical` top and bottom.
pub const Axis = enum(u8) { horizontal, vertical };

/// Where a dropped tab goes in an area: a new area on one side, or the area itself.
pub const Edge = enum(u8) { left, right, top, bottom, center };

pub const Split = struct {
    axis: Axis,
    ratio: f32,
    first: AreaId,
    second: AreaId,
};

pub const Tabs = struct {
    count: u8 = 0,
    active: u8 = 0,
    /// The unused slots stay zero so two equal states compare equal.
    panels: [TABS_MAX]PanelId = @splat(.of(0)),

    pub fn items(tabs: *const Tabs) []const PanelId {
        return tabs.panels[0..tabs.count];
    }

    pub fn active_panel(tabs: *const Tabs) ?PanelId {
        if (tabs.count == 0) return null;
        return tabs.panels[tabs.active];
    }

    pub fn find(tabs: *const Tabs, panel: PanelId) ?u32 {
        for (tabs.items(), 0..) |item, i| {
            if (item == panel) return @intCast(i);
        }
        return null;
    }

    fn insert(tabs: *Tabs, at: u32, panel: PanelId) void {
        assert(tabs.count < TABS_MAX);
        assert(at <= tabs.count);
        var i: u32 = tabs.count;
        while (i > at) : (i -= 1) tabs.panels[i] = tabs.panels[i - 1];
        tabs.panels[at] = panel;
        tabs.count += 1;
        tabs.active = @intCast(at);
    }

    fn remove(tabs: *Tabs, at: u32) void {
        assert(at < tabs.count);
        var i: u32 = at;
        while (i + 1 < tabs.count) : (i += 1) tabs.panels[i] = tabs.panels[i + 1];
        tabs.count -= 1;
        tabs.panels[tabs.count] = .of(0);
        if (tabs.active > at or tabs.active >= tabs.count) {
            tabs.active = if (tabs.active == 0) 0 else tabs.active - 1;
        }
        if (tabs.count == 0) tabs.active = 0;
        assert(tabs.count == 0 or tabs.active < tabs.count);
    }
};

pub const Node = union(enum) {
    free,
    split: Split,
    tabs: Tabs,
};

pub const Location = struct {
    area: AreaId,
    index: u32,
};

pub const Rect = struct {
    x: f32 = 0,
    y: f32 = 0,
    width: f32 = 0,
    height: f32 = 0,
};

pub const EditError = error{
    CapacityExceeded,
    UnknownPanel,
    DuplicatePanel,
    NotTabs,
    NotSplit,
    InvalidIndex,
    InvalidDrop,
    InvalidRatio,
};

pub const DockState = struct {
    nodes: [AREAS_MAX]Node = @splat(.free),
    parents: [AREAS_MAX]AreaId = @splat(.none),
    root: AreaId = .of(0),
    zoomed: ?AreaId = null,

    /// One empty area.
    pub fn init() DockState {
        var state: DockState = .{};
        state.nodes[0] = .{ .tabs = .{} };
        return state;
    }

    pub fn node(state: *const DockState, area: AreaId) *const Node {
        return &state.nodes[area.index()];
    }

    pub fn tabs_of(state: *const DockState, area: AreaId) ?*const Tabs {
        if (area == .none or area.index() >= AREAS_MAX) return null;
        return switch (state.nodes[area.index()]) {
            .tabs => |*tabs| tabs,
            .free, .split => null,
        };
    }

    pub fn find_panel(state: *const DockState, panel: PanelId) ?Location {
        for (&state.nodes, 0..) |*item, i| {
            switch (item.*) {
                .tabs => |*tabs| if (tabs.find(panel)) |at| {
                    return .{ .area = .of(@intCast(i)), .index = at };
                },
                .free, .split => {},
            }
        }
        return null;
    }

    pub fn area_count(state: *const DockState) u32 {
        var count: u32 = 0;
        for (state.nodes) |item| count += @intFromBool(item == .tabs);
        return count;
    }

    pub fn node_count(state: *const DockState) u32 {
        var count: u32 = 0;
        for (state.nodes) |item| count += @intFromBool(item != .free);
        return count;
    }

    /// Appends `panel` to the tabs of `area` and makes it active.
    pub fn add_panel(state: *DockState, area: AreaId, panel: PanelId) EditError!void {
        const tabs = try state.tabs_mut(area);
        if (state.find_panel(panel) != null) return error.DuplicatePanel;
        if (tabs.count == TABS_MAX) return error.CapacityExceeded;
        tabs.insert(tabs.count, panel);
    }

    pub fn activate(state: *DockState, area: AreaId, index: u32) EditError!void {
        const tabs = try state.tabs_mut(area);
        if (index >= tabs.count) return error.InvalidIndex;
        tabs.active = @intCast(index);
    }

    /// Removes `panel`; an area left empty goes (the root area stays, empty).
    pub fn close_panel(state: *DockState, panel: PanelId) EditError!void {
        const location = state.find_panel(panel) orelse return error.UnknownPanel;
        const tabs = state.tabs_ptr(location.area);
        tabs.remove(location.index);
        if (tabs.count == 0) state.prune(location.area);
    }

    /// Moves `panel` to place `index` (clamped) of the tabs of `area`: a reorder inside one area,
    /// or a move between two areas. The panel becomes active there.
    pub fn move_tab(state: *DockState, panel: PanelId, area: AreaId, index: u32) EditError!void {
        const location = state.find_panel(panel) orelse return error.UnknownPanel;
        const target = try state.tabs_mut(area);
        if (location.area == area) {
            target.remove(location.index);
            const at = if (index > location.index) index - 1 else index;
            target.insert(@min(at, target.count), panel);
            return;
        }
        if (target.count == TABS_MAX) return error.CapacityExceeded;
        const source = state.tabs_ptr(location.area);
        source.remove(location.index);
        target.insert(@min(index, target.count), panel);
        if (source.count == 0) state.prune(location.area);
    }

    /// Drops `panel` on `edge` of `area`. `center` joins the tabs of `area`; a side makes a new
    /// area with the panel next to `area`, half of its size. Returns the area that holds the
    /// panel. Splitting an area off its only tab is `error.InvalidDrop`.
    pub fn split_with(
        state: *DockState,
        panel: PanelId,
        area: AreaId,
        edge: Edge,
    ) EditError!AreaId {
        const location = state.find_panel(panel) orelse return error.UnknownPanel;
        const target = try state.tabs_mut(area);
        const axis: Axis = switch (edge) {
            .center => {
                try state.move_tab(panel, area, target.count);
                return area;
            },
            .left, .right => .horizontal,
            .top, .bottom => .vertical,
        };
        if (location.area == area and target.count == 1) return error.InvalidDrop;
        // Count the whole need before the first write: a split node and a tabs node.
        const split_area = state.free_slot(.none) orelse return error.CapacityExceeded;
        const new_area = state.free_slot(split_area) orelse return error.CapacityExceeded;

        state.tabs_ptr(location.area).remove(location.index);
        var tabs: Tabs = .{};
        tabs.insert(0, panel);
        state.nodes[new_area.index()] = .{ .tabs = tabs };
        const new_first = edge == .left or edge == .top;
        state.nodes[split_area.index()] = .{ .split = .{
            .axis = axis,
            .ratio = 0.5,
            .first = if (new_first) new_area else area,
            .second = if (new_first) area else new_area,
        } };
        state.replace_child(area, split_area);
        state.parents[area.index()] = split_area;
        state.parents[new_area.index()] = split_area;
        if (location.area != area and state.tabs_ptr(location.area).count == 0) {
            state.prune(location.area);
        }
        return new_area;
    }

    /// Sets the ratio of the split `area`, clamped to `[RATIO_MIN, 1 - RATIO_MIN]`.
    pub fn resize(state: *DockState, area: AreaId, ratio: f32) EditError!f32 {
        if (!std.math.isFinite(ratio)) return error.InvalidRatio;
        if (area == .none or area.index() >= AREAS_MAX) return error.NotSplit;
        switch (state.nodes[area.index()]) {
            .split => |*split| {
                split.ratio = std.math.clamp(ratio, RATIO_MIN, 1 - RATIO_MIN);
                return split.ratio;
            },
            .free, .tabs => return error.NotSplit,
        }
    }

    /// Zooms `area` to fill the dock, or clears the zoom when `area` is zoomed. The tree does
    /// not change. Returns the zoomed area after the call.
    pub fn toggle_zoom(state: *DockState, area: AreaId) EditError!?AreaId {
        _ = try state.tabs_mut(area);
        state.zoomed = if (state.zoomed == area) null else area;
        return state.zoomed;
    }

    /// The rect of each node inside `bounds`; a split gives `divider` to its handle. Free nodes
    /// keep their old rect.
    pub fn layout(
        state: *const DockState,
        bounds: Rect,
        divider: f32,
        out: *[AREAS_MAX]Rect,
    ) void {
        var stack: [AREAS_MAX]AreaId = undefined;
        var len: u32 = 1;
        stack[0] = state.root;
        out[state.root.index()] = bounds;
        while (len > 0) {
            len -= 1;
            const area = stack[len];
            const split = switch (state.nodes[area.index()]) {
                .split => |split| split,
                .free, .tabs => continue,
            };
            const sides = split_rects(out[area.index()], split, divider);
            out[split.first.index()] = sides[0];
            out[split.second.index()] = sides[1];
            assert(len + 2 <= AREAS_MAX);
            stack[len] = split.second;
            stack[len + 1] = split.first;
            len += 2;
        }
    }

    fn tabs_mut(state: *DockState, area: AreaId) EditError!*Tabs {
        if (area == .none or area.index() >= AREAS_MAX) return error.NotTabs;
        return switch (state.nodes[area.index()]) {
            .tabs => |*tabs| tabs,
            .free, .split => error.NotTabs,
        };
    }

    fn tabs_ptr(state: *DockState, area: AreaId) *Tabs {
        return &state.nodes[area.index()].tabs;
    }

    fn free_slot(state: *const DockState, skip: AreaId) ?AreaId {
        for (state.nodes, 0..) |item, i| {
            const area: AreaId = .of(@intCast(i));
            if (item == .free and area != skip) return area;
        }
        return null;
    }

    /// Puts `next` where `old` hangs in the tree (the parent split, or the root).
    fn replace_child(state: *DockState, old: AreaId, next: AreaId) void {
        const parent = state.parents[old.index()];
        state.parents[next.index()] = parent;
        if (parent == .none) {
            assert(state.root == old);
            state.root = next;
            return;
        }
        const split = &state.nodes[parent.index()].split;
        if (split.first == old) {
            split.first = next;
        } else {
            assert(split.second == old);
            split.second = next;
        }
    }

    /// Removes the empty area `area`; the sibling takes the place of the parent split.
    fn prune(state: *DockState, area: AreaId) void {
        assert(state.tabs_ptr(area).count == 0);
        if (area == state.root) return;
        const parent = state.parents[area.index()];
        const split = state.nodes[parent.index()].split;
        const sibling = if (split.first == area) split.second else split.first;
        state.replace_child(parent, sibling);
        state.nodes[area.index()] = .free;
        state.nodes[parent.index()] = .free;
        state.parents[area.index()] = .none;
        state.parents[parent.index()] = .none;
        if (state.zoomed == area) state.zoomed = null;
    }
};

/// The two side rects of `split` inside `rect`.
pub fn split_rects(rect: Rect, split: Split, divider: f32) [2]Rect {
    const along = switch (split.axis) {
        .horizontal => rect.width,
        .vertical => rect.height,
    };
    const room = @max(along - divider, 0);
    const first_len = room * split.ratio;
    const second_len = room - first_len;
    return switch (split.axis) {
        .horizontal => .{
            .{ .x = rect.x, .y = rect.y, .width = first_len, .height = rect.height },
            .{
                .x = rect.x + first_len + divider,
                .y = rect.y,
                .width = second_len,
                .height = rect.height,
            },
        },
        .vertical => .{
            .{ .x = rect.x, .y = rect.y, .width = rect.width, .height = first_len },
            .{
                .x = rect.x,
                .y = rect.y + first_len + divider,
                .width = rect.width,
                .height = second_len,
            },
        },
    };
}

/// The drop edge of `point` over an area body `rect`: the nearest side inside `EDGE_ZONE`,
/// else the center.
pub fn drop_edge(rect: Rect, point: drag.Point) Edge {
    if (!(rect.width > 0) or !(rect.height > 0)) return .center;
    const fx = (point.x - rect.x) / rect.width;
    const fy = (point.y - rect.y) / rect.height;
    const distances = [_]f32{ fx, 1 - fx, fy, 1 - fy };
    const edges = [_]Edge{ .left, .right, .top, .bottom };
    var best: u32 = 0;
    for (distances, 0..) |distance, i| {
        if (distance < distances[best]) best = @intCast(i);
    }
    if (distances[best] < EDGE_ZONE) return edges[best];
    return .center;
}

// Saved layout ------------------------------------------------------------------------------

pub const LoadError = error{
    TooLarge,
    Malformed,
    UnsupportedVersion,
    CapacityExceeded,
    IndexOutOfRange,
    Cycle,
    Unreachable,
    InvalidRatio,
    DuplicatePanel,
    EmptyArea,
    InvalidZoom,
    OutOfMemory,
};

const SavedSplit = struct { axis: Axis, ratio: f32, first: u32, second: u32 };
const SavedTabs = struct { active: u32, panels: []const u16 };
const SavedNode = union(enum) { split: SavedSplit, tabs: SavedTabs };
const SavedLayout = struct {
    version: u32,
    root: u32,
    zoomed: ?u32,
    areas: []const SavedNode,
};

/// Writes `state` as canonical JSON: nodes in pre-order from the root (first side first), so
/// equal trees give equal bytes whatever their slots.
pub fn serialize_layout(
    state: *const DockState,
    writer: *std.Io.Writer,
) std.Io.Writer.Error!void {
    var order: [AREAS_MAX]AreaId = undefined;
    var renumber: [AREAS_MAX]u8 = @splat(0);
    const count = preorder(state, &order, &renumber);
    try writer.print("{{\"version\":{d},\"root\":0,\"zoomed\":", .{LAYOUT_VERSION});
    if (state.zoomed) |zoomed| {
        try writer.print("{d}", .{renumber[zoomed.index()]});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"areas\":[");
    for (order[0..count], 0..) |area, i| {
        if (i > 0) try writer.writeByte(',');
        switch (state.nodes[area.index()]) {
            .free => unreachable,
            .split => |split| try writer.print(
                "{{\"split\":{{\"axis\":\"{t}\",\"ratio\":{d},\"first\":{d},\"second\":{d}}}}}",
                .{
                    split.axis,
                    split.ratio,
                    renumber[split.first.index()],
                    renumber[split.second.index()],
                },
            ),
            .tabs => |*tabs| {
                try writer.print("{{\"tabs\":{{\"active\":{d},\"panels\":[", .{tabs.active});
                for (tabs.items(), 0..) |panel, j| {
                    if (j > 0) try writer.writeByte(',');
                    try writer.print("{d}", .{panel.value()});
                }
                try writer.writeAll("]}}");
            },
        }
    }
    try writer.writeAll("]}");
}

/// The nodes reached from the root in pre-order, and the new number of each.
fn preorder(state: *const DockState, order: *[AREAS_MAX]AreaId, renumber: *[AREAS_MAX]u8) u32 {
    var stack: [AREAS_MAX]AreaId = undefined;
    var len: u32 = 1;
    stack[0] = state.root;
    var count: u32 = 0;
    while (len > 0) {
        len -= 1;
        const area = stack[len];
        assert(count < AREAS_MAX);
        order[count] = area;
        renumber[area.index()] = @intCast(count);
        count += 1;
        switch (state.nodes[area.index()]) {
            .split => |split| {
                assert(len + 2 <= AREAS_MAX);
                stack[len] = split.second;
                stack[len + 1] = split.first;
                len += 2;
            },
            .free, .tabs => {},
        }
    }
    return count;
}

/// Reads a layout `serialize_layout` wrote. `arena` holds the parse and is freed in bulk by the
/// caller. Rejects oversized input, unknown fields and enum names, a wrong version, indices out
/// of range, cycles, shared or unreachable nodes, ratios outside the limits, duplicate panels,
/// an empty area other than a lone root, and a zoom on a split.
pub fn deserialize_layout(arena: std.mem.Allocator, bytes: []const u8) LoadError!DockState {
    if (bytes.len > LAYOUT_BYTES_MAX) return error.TooLarge;
    const saved = std.json.parseFromSliceLeaky(SavedLayout, arena, bytes, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Malformed,
        };
    if (saved.version != LAYOUT_VERSION) return error.UnsupportedVersion;
    if (saved.areas.len == 0) return error.Malformed;
    if (saved.areas.len > AREAS_MAX) return error.CapacityExceeded;
    const count: u32 = @intCast(saved.areas.len);
    if (saved.root >= count) return error.IndexOutOfRange;

    var state: DockState = .{ .root = .of(saved.root) };
    var panels: [AREAS_MAX * TABS_MAX]u16 = undefined;
    var panel_count: u32 = 0;
    for (saved.areas, 0..) |saved_node, i| {
        state.nodes[i] = switch (saved_node) {
            .split => |split| blk: {
                if (split.first >= count or split.second >= count) return error.IndexOutOfRange;
                if (!std.math.isFinite(split.ratio)) return error.InvalidRatio;
                if (split.ratio < RATIO_MIN or split.ratio > 1 - RATIO_MIN) {
                    return error.InvalidRatio;
                }
                break :blk .{ .split = .{
                    .axis = split.axis,
                    .ratio = split.ratio,
                    .first = .of(split.first),
                    .second = .of(split.second),
                } };
            },
            .tabs => |saved_tabs| blk: {
                if (saved_tabs.panels.len > TABS_MAX) return error.CapacityExceeded;
                if (saved_tabs.panels.len == 0 and count > 1) return error.EmptyArea;
                if (saved_tabs.active >= @max(saved_tabs.panels.len, 1)) {
                    return error.IndexOutOfRange;
                }
                var tabs: Tabs = .{};
                for (saved_tabs.panels, 0..) |panel, j| {
                    tabs.panels[j] = .of(panel);
                    panels[panel_count] = panel;
                    panel_count += 1;
                }
                tabs.count = @intCast(saved_tabs.panels.len);
                tabs.active = @intCast(saved_tabs.active);
                break :blk .{ .tabs = tabs };
            },
        };
    }
    try link_parents(&state, count);
    const sorted = panels[0..panel_count];
    std.mem.sort(u16, sorted, {}, std.sort.asc(u16));
    if (sorted.len > 1) {
        for (sorted[1..], sorted[0 .. sorted.len - 1]) |panel, previous| {
            if (panel == previous) return error.DuplicatePanel;
        }
    }
    if (saved.zoomed) |zoomed| {
        if (zoomed >= count) return error.IndexOutOfRange;
        if (state.nodes[zoomed] != .tabs) return error.InvalidZoom;
        state.zoomed = .of(zoomed);
    }
    return state;
}

/// Walks the tree from the root, sets each parent, and checks that each of the `count` nodes is
/// reached exactly once.
fn link_parents(state: *DockState, count: u32) LoadError!void {
    var seen: [AREAS_MAX]bool = @splat(false);
    var stack: [AREAS_MAX]AreaId = undefined;
    var len: u32 = 1;
    stack[0] = state.root;
    seen[state.root.index()] = true;
    while (len > 0) {
        len -= 1;
        const area = stack[len];
        const split = switch (state.nodes[area.index()]) {
            .split => |split| split,
            .free, .tabs => continue,
        };
        for ([_]AreaId{ split.first, split.second }) |child| {
            if (seen[child.index()]) return error.Cycle;
            seen[child.index()] = true;
            state.parents[child.index()] = area;
            // Each node enters the stack once, so `len` stays under `count`.
            assert(len < AREAS_MAX);
            stack[len] = child;
            len += 1;
        }
    }
    for (seen[0..count]) |reached| {
        if (!reached) return error.Unreachable;
    }
}

// Component ---------------------------------------------------------------------------------

const TabKey = enum { previous, next, close };

pub fn Dock(comptime Spec: type) type {
    return struct {
        pub const Part = catalog.DockPart;
        pub const Variant = catalog.DockVariant;
        pub const Cx = ds.DsContext(Spec);
        pub const Overrides = parts.PartOverrides(Spec.ExtraColorRole, Part);
        pub const Slots = parts.PartSlots(Cx, Part);
        /// The ymui semantic set has no tab list or region role yet; both draw as a group.
        pub const a11y_role: ymui.command.Semantic = .group;
        pub const tab_list_role: ymui.command.Semantic = .group;
        pub const tab_role: ymui.command.Semantic = .tab;
        pub const region_role: ymui.command.Semantic = .group;
        pub const zoom_role: ymui.command.Semantic = .button;
        pub const component_name = "dock";

        pub const Activated = struct { area: AreaId, panel: PanelId };
        pub const Moved = struct { panel: PanelId, area: AreaId, index: u32 };
        pub const SplitDone = struct { panel: PanelId, area: AreaId, edge: Edge };
        pub const Resized = struct { area: AreaId, ratio: f32 };

        /// What happened this frame; the state already holds the change.
        pub const Response = union(enum) {
            none,
            activated: Activated,
            moved: Moved,
            split: SplitDone,
            closed: PanelId,
            zoomed: ?AreaId,
            resized: Resized,
        };

        /// The kept state of one dock between frames.
        pub const Memory = struct {
            tab_drag: drag.Drag = .{},
            dragged: ?PanelId = null,
            resize: drag.Drag = .{},
            resize_area: AreaId = .none,
            resize_ratio: f32 = 0.5,
            resize_room: f32 = 0,
        };

        /// The title and content of a panel; only read during the `show` call that receives it.
        pub const PanelSource = struct {
            context: *const anyopaque,
            title: *const fn (context: *const anyopaque, panel: PanelId) []const u8,
            draw: ?*const fn (context: *const anyopaque, cx: *Cx, panel: PanelId) Error!void = null,
        };

        pub const Options = struct {
            /// The accessible name of the dock.
            label: []const u8,
            state: *DockState,
            panels: PanelSource,
            width: f32 = 640,
            height: f32 = 400,
            divider_px: f32 = 4,
            tab_bar_px: f32 = 28,
            zoom_label: []const u8 = "Zoom",
            restore_label: []const u8 = "Restore",
            key: ymui.id.Key = .none,
            tag: []const u8 = "",
            variant: ?Variant = null,
            size: ?tokens.ControlSize = null,
            disabled: bool = false,
            overrides: Overrides = .{},
            slots: Slots = .{},
        };

        /// One change found while drawing; applied after the tree is drawn.
        const Plan = union(enum) {
            none,
            activate: Location,
            move: Moved,
            drop: SplitDone,
            close: PanelId,
            zoom: AreaId,
            resize: Resized,
        };

        /// The shared values of one `show` call.
        const Frame = struct {
            cx: *Cx,
            options: *const Options,
            memory: *Memory,
            size: tokens.ControlSize,
            variant: Variant,
            disabled: bool,
            rects: *const [AREAS_MAX]Rect,
            /// The pointer released a dragged tab this frame.
            dropping: bool,
        };

        const Work = union(enum) {
            open: AreaId,
            divider: AreaId,
            close,
        };

        pub fn show(cx: *Cx, src: std.builtin.SourceLocation, options: Options) Error!Response {
            assert(std.math.isFinite(options.width) and options.width >= 0);
            assert(std.math.isFinite(options.height) and options.height >= 0);
            assert(options.divider_px >= 0 and options.tab_bar_px >= 0);
            const ui = cx.core.ui;
            const state = options.state;
            const size = cx.control_size(options.size);
            const variant = options.variant orelse .standard;
            const disabled = options.disabled or cx.scope_disabled();
            const id = try cx.core.make_id(src, options.key);
            const memory = try cx.core.state_at(Memory, id, 0, .{});

            var dropping = false;
            if (memory.dragged) |panel| {
                const gone = state.find_panel(panel) == null;
                if (disabled or gone or memory.tab_drag.phase == .idle) {
                    memory.tab_drag = .{};
                    memory.dragged = null;
                } else {
                    switch (memory.tab_drag.update(pointer_input(ui))) {
                        .none, .start, .move => {},
                        .end => dropping = true,
                        .cancel => memory.dragged = null,
                    }
                }
            }
            // A divider drag ends when its split is not drawn: zoomed, disabled or gone.
            if (memory.resize.phase != .idle) {
                const area = memory.resize_area;
                const live = area != .none and state.nodes[area.index()] == .split;
                if (disabled or state.zoomed != null or !live) {
                    memory.resize = .{};
                    memory.resize_area = .none;
                }
            }

            var rects: [AREAS_MAX]Rect = @splat(.{});
            const bounds: Rect = .{ .width = options.width, .height = options.height };
            state.layout(bounds, options.divider_px, &rects);
            if (state.zoomed) |zoomed| rects[zoomed.index()] = bounds;

            const interaction: recipe.InteractionState = .{ .disabled = disabled };
            var root = resolve(cx, variant, size, interaction, .root, &options.overrides);
            root.layout.width = .{ .px = options.width };
            root.height = .{ .px = options.height };
            var plan: Plan = .none;
            {
                try cx.core.open_box(id, &root, .{
                    .semantic = a11y_role,
                    .accessible_label = options.label,
                    .tag = options.tag,
                    .state = interaction,
                });
                defer cx.core.close_box();
                cx.record(id, component_name, @tagName(variant), size, interaction, "root", &root);
                try cx.core.push_element_scope(id);
                defer cx.core.pop_element_scope(id);
                const frame: Frame = .{
                    .cx = cx,
                    .options = &options,
                    .memory = memory,
                    .size = size,
                    .variant = variant,
                    .disabled = disabled,
                    .rects = &rects,
                    .dropping = dropping,
                };
                if (state.zoomed) |zoomed| {
                    try show_area(&frame, zoomed, &plan);
                } else {
                    try show_tree(&frame, &plan);
                }
            }
            if (dropping) memory.dragged = null;
            const response = apply(state, plan);
            if (response != .none) ui.refresh(@src());
            return response;
        }

        fn pointer_input(ui: *ymui.Context) drag.DragInput {
            return .{
                .down = ui.pointer_down,
                .position = .{ .x = ui.pointer_position.x, .y = ui.pointer_position.y },
            };
        }

        /// Draws the split tree with an explicit work stack: a split opens a row or a column,
        /// then its first side, its divider, its second side, then closes.
        fn show_tree(frame: *const Frame, plan: *Plan) Error!void {
            const cx = frame.cx;
            const state = frame.options.state;
            // Each split adds four entries and removes one; each area removes one.
            var stack: [AREAS_MAX * 3]Work = undefined;
            var len: u32 = 1;
            stack[0] = .{ .open = state.root };
            var open_splits: u32 = 0;
            errdefer while (open_splits > 0) : (open_splits -= 1) cx.core.close_box();
            while (len > 0) {
                len -= 1;
                switch (stack[len]) {
                    .close => {
                        assert(open_splits > 0);
                        cx.core.close_box();
                        open_splits -= 1;
                    },
                    .divider => |area| try show_divider(frame, area, plan),
                    .open => |area| switch (state.nodes[area.index()]) {
                        .free => unreachable,
                        .tabs => try show_area(frame, area, plan),
                        .split => |split| {
                            try open_split(frame, area, split);
                            open_splits += 1;
                            assert(len + 4 <= stack.len);
                            stack[len] = .close;
                            stack[len + 1] = .{ .open = split.second };
                            stack[len + 2] = .{ .divider = area };
                            stack[len + 3] = .{ .open = split.first };
                            len += 4;
                        },
                    },
                }
            }
            assert(open_splits == 0);
        }

        fn open_split(frame: *const Frame, area: AreaId, split: Split) Error!void {
            const cx = frame.cx;
            const base: recipe.InteractionState = .{ .disabled = frame.disabled };
            const rect = frame.rects[area.index()];
            const overrides = &frame.options.overrides;
            var style = resolve(cx, frame.variant, frame.size, base, .split, overrides);
            style.layout.direction = switch (split.axis) {
                .horizontal => .row,
                .vertical => .column,
            };
            style.layout.width = .{ .px = rect.width };
            style.height = .{ .px = rect.height };
            const split_id = try cx.core.make_id(@src(), .{ .number = area.index() });
            try cx.core.open_box(split_id, &style, .{ .state = base });
            record(frame, split_id, base, "split", &style);
        }

        fn show_divider(frame: *const Frame, area: AreaId, plan: *Plan) Error!void {
            const cx = frame.cx;
            const ui = cx.core.ui;
            const memory = frame.memory;
            const split = frame.options.state.nodes[area.index()].split;
            const rect = frame.rects[area.index()];
            const divider_id = try cx.core.make_id(@src(), .{ .number = area.index() });
            const status = try cx.core.interact(@src(), divider_id, frame.disabled);
            const owns_drag = memory.resize.phase != .idle and memory.resize_area == area;
            if (frame.disabled) {
                if (owns_drag) {
                    memory.resize = .{};
                    memory.resize_area = .none;
                }
            } else if (owns_drag or (status.active and memory.resize.phase == .idle)) {
                if (memory.resize.phase == .idle) {
                    memory.resize_area = area;
                    memory.resize_ratio = split.ratio;
                    const along = switch (split.axis) {
                        .horizontal => rect.width,
                        .vertical => rect.height,
                    };
                    memory.resize_room = @max(along - frame.options.divider_px, 0);
                }
                switch (memory.resize.update(pointer_input(ui))) {
                    // `start` holds the press point, not an offset: the ratio moves on `move`.
                    .none, .cancel, .start => {},
                    .move, .end => |offset| if (memory.resize_room > 0) {
                        const shift = switch (split.axis) {
                            .horizontal => offset.x,
                            .vertical => offset.y,
                        };
                        plan.* = .{ .resize = .{
                            .area = area,
                            .ratio = memory.resize_ratio + shift / memory.resize_room,
                        } };
                    },
                }
                if (memory.resize.phase == .idle) memory.resize_area = .none;
            }
            const dragging = memory.resize.phase == .dragging and memory.resize_area == area;
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active or dragging,
                .disabled = frame.disabled,
            };
            const overrides = &frame.options.overrides;
            var style = resolve(cx, frame.variant, frame.size, state, .divider, overrides);
            switch (split.axis) {
                .horizontal => {
                    style.layout.width = .{ .px = frame.options.divider_px };
                    style.height = .{ .px = rect.height };
                },
                .vertical => {
                    style.layout.width = .{ .px = rect.width };
                    style.height = .{ .px = frame.options.divider_px };
                },
            }
            try cx.core.open_box(divider_id, &style, .{ .state = state });
            defer cx.core.close_box();
            record(frame, divider_id, state, "divider", &style);
            if (parts.slot_of(Cx, Part, &frame.options.slots, .divider)) |slot| {
                try slot.invoke(cx, .{ .part = .divider, .style = &style, .state = state });
            }
        }

        /// One area: its tab bar (tabs, then the zoom button) over its body.
        fn show_area(frame: *const Frame, area: AreaId, plan: *Plan) Error!void {
            const cx = frame.cx;
            const ui = cx.core.ui;
            const options = frame.options;
            const tabs = options.state.tabs_of(area).?;
            const rect = frame.rects[area.index()];
            const base: recipe.InteractionState = .{ .disabled = frame.disabled };
            var style = resolve(cx, frame.variant, frame.size, base, .area, &options.overrides);
            style.layout.width = .{ .px = rect.width };
            style.height = .{ .px = rect.height };
            const area_id = try cx.core.make_id(@src(), .{ .number = area.index() });
            const active_title = if (tabs.active_panel()) |panel| title_of(options, panel) else "";
            try cx.core.open_box(area_id, &style, .{
                .semantic = region_role,
                .accessible_label = active_title,
                .state = base,
            });
            defer cx.core.close_box();
            record(frame, area_id, base, "area", &style);
            try cx.core.push_element_scope(area_id);
            defer cx.core.pop_element_scope(area_id);

            var bar = resolve(cx, frame.variant, frame.size, base, .tab_bar, &options.overrides);
            bar.layout.width = .{ .px = rect.width };
            bar.height = .{ .px = options.tab_bar_px };
            const bar_id = try cx.core.make_id(@src(), .none);
            const over_bar = frame.dropping and box_has_pointer(ui, bar_id);
            {
                try cx.core.open_box(bar_id, &bar, .{
                    .semantic = tab_list_role,
                    .state = base,
                });
                defer cx.core.close_box();
                record(frame, bar_id, base, "tab_bar", &bar);
                // The drop place: the count of tabs whose middle is left of the pointer.
                var drop_index: u32 = 0;
                for (tabs.items(), 0..) |panel, i| {
                    const tab_id = try id_of_tab(cx, panel);
                    if (over_bar) {
                        if (ui.box_of(tab_id)) |box| {
                            if (box.x + box.width / 2 < ui.pointer_position.x) drop_index += 1;
                        }
                    }
                    try show_tab(frame, area, tabs, @intCast(i), tab_id, plan);
                }
                try show_zoom(frame, area, plan);
                if (over_bar) {
                    if (frame.memory.dragged) |panel| plan.* = .{ .move = .{
                        .panel = panel,
                        .area = area,
                        .index = drop_index,
                    } };
                }
            }

            var body = resolve(cx, frame.variant, frame.size, base, .body, &options.overrides);
            body.layout.width = .{ .px = rect.width };
            body.height = .{ .px = @max(rect.height - options.tab_bar_px, 0) };
            const body_id = try cx.core.make_id(@src(), .none);
            if (frame.dropping and !over_bar) {
                if (frame.memory.dragged) |panel| {
                    if (ui.box_of(body_id)) |box| {
                        if (ui.pointer_in(box)) {
                            const body_rect: Rect = .{
                                .x = box.x,
                                .y = box.y,
                                .width = box.width,
                                .height = box.height,
                            };
                            const point: drag.Point = .{
                                .x = ui.pointer_position.x,
                                .y = ui.pointer_position.y,
                            };
                            plan.* = .{ .drop = .{
                                .panel = panel,
                                .area = area,
                                .edge = drop_edge(body_rect, point),
                            } };
                        }
                    }
                }
            }
            try cx.core.open_box(body_id, &body, .{ .state = base });
            defer cx.core.close_box();
            record(frame, body_id, base, "body", &body);
            if (parts.slot_of(Cx, Part, &options.slots, .body)) |slot| {
                try slot.invoke(cx, .{ .part = .body, .style = &body, .state = base });
            } else if (tabs.active_panel()) |panel| {
                if (options.panels.draw) |draw| try draw(options.panels.context, cx, panel);
            }
        }

        fn show_tab(
            frame: *const Frame,
            area: AreaId,
            tabs: *const Tabs,
            index: u32,
            tab_id: ymui.Id,
            plan: *Plan,
        ) Error!void {
            const cx = frame.cx;
            const ui = cx.core.ui;
            const memory = frame.memory;
            const panel = tabs.panels[index];
            const status = try cx.core.interact(@src(), tab_id, frame.disabled);
            if (!frame.disabled) {
                if (status.pressed()) plan.* = .{ .activate = .{ .area = area, .index = index } };
                if (status.active and memory.tab_drag.phase == .idle and memory.dragged == null) {
                    _ = memory.tab_drag.update(pointer_input(ui));
                    // A press and a release in one frame leave the drag idle: a plain click.
                    if (memory.tab_drag.phase != .idle) memory.dragged = panel;
                }
                if (status.focused) {
                    if (take_tab_key(ui)) |tab_key| switch (tab_key) {
                        .previous => if (index > 0) {
                            plan.* = .{ .activate = .{ .area = area, .index = index - 1 } };
                            const target = known_tab_id(ui, tabs.panels[index - 1]);
                            ui.focus_from_keyboard(target, @src());
                        },
                        .next => if (index + 1 < tabs.count) {
                            plan.* = .{ .activate = .{ .area = area, .index = index + 1 } };
                            const target = known_tab_id(ui, tabs.panels[index + 1]);
                            ui.focus_from_keyboard(target, @src());
                        },
                        .close => plan.* = .{ .close = panel },
                    };
                }
            }
            const dragging = memory.tab_drag.phase == .dragging and memory.dragged == panel;
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active or dragging,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .selected = index == tabs.active,
                .disabled = frame.disabled,
            };
            const options = frame.options;
            const title = title_of(options, panel);
            const style = resolve(cx, frame.variant, frame.size, state, .tab, &options.overrides);
            try cx.core.open_box(tab_id, &style, .{
                .semantic = tab_role,
                .accessible_label = title,
                .state = state,
            });
            defer cx.core.close_box();
            record(frame, tab_id, state, "tab", &style);
            if (parts.slot_of(Cx, Part, &options.slots, .tab)) |slot| {
                try slot.invoke(cx, .{ .part = .tab, .style = &style, .state = state });
            } else {
                _ = try cx.core.text(@src(), .{ .number = panel.value() }, title, &style);
            }
        }

        fn show_zoom(frame: *const Frame, area: AreaId, plan: *Plan) Error!void {
            const cx = frame.cx;
            const options = frame.options;
            const zoom_id = try cx.core.make_id(@src(), .none);
            const status = try cx.core.interact(@src(), zoom_id, frame.disabled);
            if (status.pressed() and !frame.disabled) plan.* = .{ .zoom = area };
            const zoomed = options.state.zoomed == area;
            const state: recipe.InteractionState = .{
                .hovered = status.hovered,
                .active = status.active,
                .focused = status.focused,
                .focus_visible = status.focus_visible,
                .selected = zoomed,
                .disabled = frame.disabled,
            };
            const label = if (zoomed) options.restore_label else options.zoom_label;
            const style = resolve(cx, frame.variant, frame.size, state, .zoom, &options.overrides);
            try cx.core.open_box(zoom_id, &style, .{
                .semantic = zoom_role,
                .accessible_label = label,
                .state = state,
            });
            defer cx.core.close_box();
            record(frame, zoom_id, state, "zoom", &style);
            if (parts.slot_of(Cx, Part, &options.slots, .zoom)) |slot| {
                try slot.invoke(cx, .{ .part = .zoom, .style = &style, .state = state });
            } else {
                _ = try cx.core.text(@src(), .none, label, &style);
            }
        }

        /// Applies the change of this frame to the state.
        fn apply(state: *DockState, plan: Plan) Response {
            switch (plan) {
                .none => return .none,
                .activate => |at| {
                    state.activate(at.area, at.index) catch return .none;
                    const panel = state.tabs_of(at.area).?.panels[at.index];
                    return .{ .activated = .{ .area = at.area, .panel = panel } };
                },
                .move => |move| {
                    state.move_tab(move.panel, move.area, move.index) catch return .none;
                    const location = state.find_panel(move.panel).?;
                    return .{ .moved = .{
                        .panel = move.panel,
                        .area = location.area,
                        .index = location.index,
                    } };
                },
                .drop => |drop| {
                    // A drop that does not fit (a full area or tree, the only tab onto its own
                    // side) does nothing.
                    const area = state.split_with(drop.panel, drop.area, drop.edge) catch
                        return .none;
                    if (drop.edge == .center) {
                        const location = state.find_panel(drop.panel).?;
                        return .{ .moved = .{
                            .panel = drop.panel,
                            .area = location.area,
                            .index = location.index,
                        } };
                    }
                    return .{ .split = .{ .panel = drop.panel, .area = area, .edge = drop.edge } };
                },
                .close => |panel| {
                    state.close_panel(panel) catch return .none;
                    return .{ .closed = panel };
                },
                .zoom => |area| {
                    const zoomed = state.toggle_zoom(area) catch return .none;
                    return .{ .zoomed = zoomed };
                },
                .resize => |resized| {
                    const ratio = state.resize(resized.area, resized.ratio) catch return .none;
                    return .{ .resized = .{ .area = resized.area, .ratio = ratio } };
                },
            }
        }

        fn record(
            frame: *const Frame,
            id: ymui.Id,
            state: recipe.InteractionState,
            part_name: []const u8,
            style: *const recipe.ResolvedStyle,
        ) void {
            const variant_name = @tagName(frame.variant);
            frame.cx.record(id, component_name, variant_name, frame.size, state, part_name, style);
        }

        fn title_of(options: *const Options, panel: PanelId) []const u8 {
            return options.panels.title(options.panels.context, panel);
        }

        /// The one source of every tab id, so `known_tab_id` finds the id again.
        fn tab_source() std.builtin.SourceLocation {
            return @src();
        }

        /// Adds the id of the tab of `panel` in the element scope of its area.
        fn id_of_tab(cx: *Cx, panel: PanelId) Error!ymui.Id {
            return cx.core.make_id(tab_source(), .{ .number = panel.value() });
        }

        /// The id of the tab of `panel` in the current scope, not added: a tab drawn earlier
        /// in this frame keeps its id (a second `make_id` gives a new one).
        fn known_tab_id(ui: *const ymui.Context, panel: PanelId) ymui.Id {
            const scope = ui.scope.items;
            assert(scope.len > 0);
            const key: ymui.id.Key = .{ .number = panel.value() };
            return ymui.id.make(scope[scope.len - 1], tab_source(), key);
        }

        fn box_has_pointer(ui: *ymui.Context, id: ymui.Id) bool {
            const box = ui.box_of(id) orelse return false;
            return ui.pointer_in(box);
        }

        /// Left or Right moves to the next tab; Delete closes the focused tab.
        fn take_tab_key(ui: *ymui.Context) ?TabKey {
            for (ui.frame_events()) |*event| {
                if (event.handled) continue;
                const key = switch (event.data) {
                    .key => |key| key,
                    else => continue,
                };
                const tab_key: TabKey = switch (key.code) {
                    .left => .previous,
                    .right => .next,
                    .delete => .close,
                    else => continue,
                };
                ui.handle(event, @src());
                return tab_key;
            }
            return null;
        }

        fn resolve(
            cx: *Cx,
            variant: Variant,
            size: tokens.ControlSize,
            interaction: recipe.InteractionState,
            part: Part,
            overrides: *const Overrides,
        ) recipe.ResolvedStyle {
            const caller = parts.patch_of(Spec.ExtraColorRole, Part, overrides, part);
            return cx.resolve(
                Spec.DockRecipe,
                &cx.theme.dock,
                &cx.theme.recipes.dock,
                variant,
                size,
                interaction,
                part,
                caller,
            );
        }
    };
}

// Tests of the state ------------------------------------------------------------------------

fn panel_id(number: u16) PanelId {
    return .of(number);
}

fn test_state() !DockState {
    var state: DockState = .init();
    try state.add_panel(state.root, panel_id(1));
    try state.add_panel(state.root, panel_id(2));
    try state.add_panel(state.root, panel_id(3));
    return state;
}

test "titan: dock state moves tabs, splits areas and prunes empty areas" {
    var state = try test_state();
    const root = state.root;
    try std.testing.expectEqual(2, state.tabs_of(root).?.active);
    try state.move_tab(panel_id(3), root, 0);
    try std.testing.expectEqualSlices(
        PanelId,
        &.{ panel_id(3), panel_id(1), panel_id(2) },
        state.tabs_of(root).?.items(),
    );
    const right = try state.split_with(panel_id(1), root, .right);
    try std.testing.expectEqual(3, state.node_count());
    try std.testing.expectEqual(Axis.horizontal, state.node(state.root).split.axis);
    try std.testing.expectEqual(right, state.node(state.root).split.second);
    try std.testing.expectEqual(right, state.find_panel(panel_id(1)).?.area);
    try std.testing.expectError(error.InvalidDrop, state.split_with(panel_id(1), right, .left));
    try std.testing.expectError(error.DuplicatePanel, state.add_panel(right, panel_id(2)));

    // Moving the last tab out prunes its area; the sibling takes the root.
    try state.move_tab(panel_id(1), root, 1);
    try std.testing.expectEqual(1, state.node_count());
    try std.testing.expectEqual(root, state.root);
    try std.testing.expectEqual(AreaId.none, state.parents[root.index()]);

    const bottom = try state.split_with(panel_id(2), root, .bottom);
    _ = try state.toggle_zoom(bottom);
    try state.close_panel(panel_id(2));
    try std.testing.expectEqual(null, state.zoomed);
    try std.testing.expectEqual(1, state.node_count());
    try std.testing.expectError(error.UnknownPanel, state.close_panel(panel_id(2)));
    _ = try state.split_with(panel_id(1), root, .top);
    try std.testing.expectEqual(1 - RATIO_MIN, try state.resize(state.root, 2));
    try std.testing.expectError(error.InvalidRatio, state.resize(state.root, std.math.nan(f32)));
    try std.testing.expectError(error.NotSplit, state.resize(root, 0.5));
}

test "titan: dock split edges and the drop edge of a point" {
    const rect: Rect = .{ .x = 0, .y = 0, .width = 100, .height = 100 };
    try std.testing.expectEqual(Edge.left, drop_edge(rect, .{ .x = 5, .y = 50 }));
    try std.testing.expectEqual(Edge.right, drop_edge(rect, .{ .x = 95, .y = 40 }));
    try std.testing.expectEqual(Edge.top, drop_edge(rect, .{ .x = 50, .y = 10 }));
    try std.testing.expectEqual(Edge.bottom, drop_edge(rect, .{ .x = 60, .y = 90 }));
    try std.testing.expectEqual(Edge.center, drop_edge(rect, .{ .x = 50, .y = 50 }));
    const sides = split_rects(
        .{ .width = 104, .height = 50 },
        .{ .axis = .horizontal, .ratio = 0.25, .first = .of(1), .second = .of(2) },
        4,
    );
    try std.testing.expectEqual(25, sides[0].width);
    try std.testing.expectEqual(29, sides[1].x);
    try std.testing.expectEqual(75, sides[1].width);
}

test "titan: dock layout round-trips through JSON and rejects malformed layouts" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var state = try test_state();
    const left = try state.split_with(panel_id(1), state.root, .left);
    _ = try state.split_with(panel_id(2), left, .bottom);
    _ = try state.resize(state.root, 0.3);
    _ = try state.toggle_zoom(left);

    var buffer: [1024]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buffer);
    try serialize_layout(&state, &writer);
    const saved = writer.buffered();
    const loaded = try deserialize_layout(arena.allocator(), saved);
    var again_buffer: [1024]u8 = undefined;
    var again: std.Io.Writer = .fixed(&again_buffer);
    try serialize_layout(&loaded, &again);
    try std.testing.expectEqualStrings(saved, again.buffered());
    try std.testing.expectEqual(state.area_count(), loaded.area_count());
    try std.testing.expectEqual(0.3, loaded.node(loaded.root).split.ratio);
    try std.testing.expect(loaded.tabs_of(loaded.zoomed.?).?.find(panel_id(1)) != null);

    const head = "{\"version\":1,\"root\":0,\"zoomed\":null,\"areas\":[";
    const one = "{\"tabs\":{\"active\":0,\"panels\":[1]}}";
    const two = "{\"tabs\":{\"active\":0,\"panels\":[2]}}";
    const none = "{\"tabs\":{\"active\":0,\"panels\":[]}}";
    const split = "{\"split\":{\"axis\":\"vertical\",\"ratio\":0.5,\"first\":1,\"second\":2}}";
    // The base fixture loads; each case below has one fault.
    const valid = try deserialize_layout(arena.allocator(), head ++ split ++ "," ++ one ++
        "," ++ two ++ "]}");
    try std.testing.expectEqual(2, valid.area_count());
    const cases = [_]struct { LoadError, []const u8 }{
        .{ error.Malformed, "{" },
        .{ error.Malformed, head ++ none ++ "],\"x\":1}" },
        .{ error.Malformed, head ++ "{\"split\":{\"axis\":\"diagonal\",\"ratio\":0.5," ++
            "\"first\":1,\"second\":2}}," ++ one ++ "," ++ two ++ "]}" },
        .{ error.Malformed, head ++ "{\"stack\":{}}]}" },
        .{ error.UnsupportedVersion, "{\"version\":2,\"root\":0,\"zoomed\":null,\"areas\":[" ++
            none ++ "]}" },
        .{ error.IndexOutOfRange, "{\"version\":1,\"root\":3,\"zoomed\":null,\"areas\":[" ++
            none ++ "]}" },
        .{ error.Cycle, head ++ "{\"split\":{\"axis\":\"vertical\",\"ratio\":0.5," ++
            "\"first\":1,\"second\":0}}," ++ one ++ "]}" },
        .{ error.Unreachable, "{\"version\":1,\"root\":1,\"zoomed\":null,\"areas\":[" ++
            two ++ "," ++ one ++ "]}" },
        .{ error.InvalidRatio, head ++ "{\"split\":{\"axis\":\"vertical\",\"ratio\":1.5," ++
            "\"first\":1,\"second\":2}}," ++ one ++ "," ++ two ++ "]}" },
        .{ error.DuplicatePanel, head ++ split ++ "," ++ one ++ "," ++ one ++ "]}" },
        .{ error.EmptyArea, head ++ split ++ "," ++ one ++ "," ++ none ++ "]}" },
        .{ error.IndexOutOfRange, head ++ "{\"tabs\":{\"active\":4,\"panels\":[1]}}]}" },
        .{ error.IndexOutOfRange, head ++ split ++ "," ++ one ++ "]}" },
        .{ error.InvalidZoom, "{\"version\":1,\"root\":0,\"zoomed\":0,\"areas\":[" ++
            split ++ "," ++ one ++ "," ++ two ++ "]}" },
    };
    for (cases) |case| {
        try std.testing.expectError(case[0], deserialize_layout(arena.allocator(), case[1]));
    }
    const oversized: [LAYOUT_BYTES_MAX + 1]u8 = @splat(' ');
    try std.testing.expectError(error.TooLarge, deserialize_layout(arena.allocator(), &oversized));
}
