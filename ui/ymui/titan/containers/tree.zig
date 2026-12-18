//! A virtual tree over a flat preorder array. Node positions are the caller's stable indices.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const command = @import("ymui").command;
const id_file = @import("ymui").id;
const lists = @import("../layout/List.zig");
const Context = context.Context;
const assert = std.debug.assert;

pub const NODES_MAX = 4096;
pub const DEPTH_MAX = 24;
pub const Error = context.Error || error{ InvalidTree, TooManyNodes };
pub const Node = struct {
    parent: ?u32 = null,
    depth: u8 = 0,
    label: []const u8,
    tag: []const u8 = "",
    disclosure_tag: []const u8 = "",
    icon: command.Icon = .none,
    disabled: bool = false,
    /// Nonzero means the direct children are not in the array yet. Clear on load.
    lazy_children: u32 = 0,
};

pub const NodeIndex = enum(u32) { _ };
const NodeSet = std.bit_set.Static(NODES_MAX);

comptime {
    assert(NODES_MAX <= lists.ROWS_MAX);
}

pub const MultiSelection = struct {
    cursor: ?NodeIndex = null,
    anchor: ?NodeIndex = null,
    nodes: NodeSet = .empty,

    pub fn contains(selection: *const MultiSelection, index: NodeIndex) bool {
        const at = @backingInt(index);
        return at < NODES_MAX and selection.nodes.isSet(at);
    }
};

pub const State = struct {
    expanded: NodeSet = .empty,
    selected: ?u32 = null,
    multiple: MultiSelection = .{},
    pending_loads: NodeSet = .empty,

    /// Call after inserting nodes, before drawing. Update the model's parent indices too.
    pub fn insert_positions(state: *State, old_count: u32, first: u32, count: u32) void {
        assert(first <= old_count);
        assert(old_count <= NODES_MAX);
        assert(count <= NODES_MAX - old_count);
        for (0..old_count - first) |offset| {
            const source = old_count - 1 - offset;
            const target = source + count;
            state.expanded.setValue(target, state.expanded.isSet(source));
            state.multiple.nodes.setValue(target, state.multiple.nodes.isSet(source));
            state.pending_loads.setValue(target, state.pending_loads.isSet(source));
        }
        for (first..first + count) |at| {
            state.expanded.unset(at);
            state.multiple.nodes.unset(at);
            state.pending_loads.unset(at);
        }
        if (state.selected) |*at| {
            if (at.* >= first) at.* += count;
        }
        shift_position(&state.multiple.cursor, first, count);
        shift_position(&state.multiple.anchor, first, count);
    }

    /// Permit another request. A visible open branch retries on the next frame.
    pub fn retry_load(state: *State, index: NodeIndex) void {
        const at = @backingInt(index);
        assert(at < NODES_MAX);
        state.pending_loads.unset(at);
    }

    fn shift_position(position: *?NodeIndex, first: u32, count: u32) void {
        const at = @backingInt(position.* orelse return);
        if (at >= first) position.* = @fromBackingInt(at + count);
    }
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    rows: u16 = 6,
    guides: bool = true,
    /// In multiple mode, range and replacement actions apply to visible nodes only.
    mode: lists.Mode = .single,
};

pub const Load = struct { node: u32, count: u32 };
pub const Result = struct {
    changed: bool = false,
    toggled: ?u32 = null,
    load: ?Load = null,
    activated: ?u32 = null,
};

const Visible = struct {
    rows: [NODES_MAX]lists.Row = undefined,
    indices: [NODES_MAX]u32 = undefined,
    count: u32 = 0,

    fn build(visible: *Visible, nodes: []const Node, state: *const State) Error!void {
        if (nodes.len > NODES_MAX) return error.TooManyNodes;
        var ancestors: [DEPTH_MAX]u32 = undefined;
        var children_visible: [DEPTH_MAX]bool = undefined;
        var allowed_depth: u8 = 0;
        for (nodes, 0..) |node, index| {
            const depth = node.depth;
            if (depth >= DEPTH_MAX or depth > allowed_depth) return error.InvalidTree;
            const parent = if (depth == 0) null else ancestors[depth - 1];
            if (node.parent != parent) return error.InvalidTree;
            if (parent) |at| if (nodes[at].lazy_children != 0) return error.InvalidTree;
            allowed_depth = depth + 1;
            const at: u32 = @intCast(index);
            ancestors[depth] = at;
            const shown = depth == 0 or children_visible[depth - 1];
            children_visible[depth] = shown and state.expanded.isSet(index);
            if (!shown) continue;
            visible.indices[visible.count] = at;
            visible.rows[visible.count] = .{
                .label = node.label,
                .tag = node.tag,
                .disabled = node.disabled,
            };
            visible.count += 1;
        }
    }
};

fn project_selection(
    state: *const State,
    visible: *const Visible,
    mode: lists.Mode,
) lists.Selection {
    var result: lists.Selection = .{};
    for (visible.indices[0..visible.count], 0..) |index, row| {
        if (visible.rows[row].disabled) continue;
        const at: u32 = @intCast(row);
        switch (mode) {
            .single => if (state.selected == index) {
                result.select_only(at);
                break;
            },
            .multiple => {
                const node: NodeIndex = @fromBackingInt(index);
                if (state.multiple.cursor == node) result.cursor = at;
                if (state.multiple.anchor == node) result.anchor = at;
                if (state.multiple.contains(node)) result.selected.set(at);
            },
        }
    }
    return result;
}

fn save_selection(
    state: *State,
    visible: *const Visible,
    selection: *const lists.Selection,
    mode: lists.Mode,
) bool {
    const indices = visible.indices[0..visible.count];
    if (mode == .single) {
        const row = selection.cursor orelse return false;
        const before = state.selected;
        state.selected = indices[row];
        return before != state.selected;
    }
    const before = state.multiple.nodes;
    for (indices, 0..) |index, row| {
        state.multiple.nodes.setValue(index, selection.selected.isSet(row));
    }
    if (selection.cursor) |row| state.multiple.cursor = @fromBackingInt(indices[row]);
    if (selection.anchor) |row| state.multiple.anchor = @fromBackingInt(indices[row]);
    return !before.eql(state.multiple.nodes);
}

/// Caller owns expansion and selection. Remap both if positions change.
/// Right opens a branch or selects its first child; Left closes it or selects its parent.
pub fn tree(
    ctx: *Context,
    src: std.lang.SourceLocation,
    nodes: []const Node,
    state: *State,
    options: Options,
) Error!Result {
    var visible: Visible = .{};
    try visible.build(nodes, state);
    const rows = visible.rows[0..visible.count];
    const indices = visible.indices[0..visible.count];
    var selection = project_selection(state, &visible, options.mode);
    const list_options: lists.Options = .{
        .key = options.key,
        .tag = options.tag,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .width = options.width,
        .rows = options.rows,
        .mode = options.mode,
        .row_semantic = .tree_item,
    };
    const opened = lists.begin(ctx, src, rows, &selection, list_options);
    const window = opened catch |err| switch (err) {
        error.InvalidWidth, error.InvalidHeight, error.CacheFull, error.WindowFull => unreachable,
        else => |context_error| return context_error,
    };
    defer lists.end(ctx);
    var result: Result = .{
        .activated = if (window.result.activated) |at| indices[at] else null,
    };
    if (!options.disabled and ctx.focus == window.id) {
        read_arrows(ctx, nodes, indices, state, &selection, &result, options.mode);
    }
    for (window.first..window.end) |index| {
        const at: u32 = @intCast(index);
        const before_click = if (options.mode == .multiple) selection else undefined;
        const slot = try lists.row_begin(ctx, &window, rows, at, &selection, list_options);
        defer lists.row_end(ctx);
        const node_index = indices[index];
        const node = nodes[node_index];
        const branch = has_children(nodes, node_index);
        const disclosure = try draw_node(ctx, node, state, node_index, branch, slot.color, options);
        if (slot.click) |mouse| {
            if (branch) if (ctx.box_of(disclosure)) |box| {
                if (box.contains(mouse.position)) {
                    if (options.mode == .multiple) {
                        selection = before_click;
                        selection.cursor = at;
                    }
                    toggle(ctx, node_index, state, &result);
                }
            };
        }
    }
    if (!options.disabled) {
        result.changed = save_selection(state, &visible, &selection, options.mode);
        result.load = next_load(ctx, nodes, indices, state);
    }
    return result;
}

fn has_children(nodes: []const Node, index: u32) bool {
    assert(index < nodes.len);
    return nodes[index].lazy_children > 0 or
        (index + 1 < nodes.len and nodes[index + 1].parent == index);
}

fn read_arrows(
    ctx: *Context,
    nodes: []const Node,
    indices: []const u32,
    state: *State,
    selection: *lists.Selection,
    result: *Result,
    mode: lists.Mode,
) void {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*input| {
        if (input.handled or input.data != .key) continue;
        const key = input.data.key;
        if (!key.mods.is_none()) continue;
        if (key.code != .left and key.code != .right) continue;
        const at = selection.cursor orelse continue;
        const index = indices[at];
        const open = state.expanded.isSet(index);
        const node = nodes[index];
        ctx.handle(input, @src());
        if (key.code == .left) {
            if (open and has_children(nodes, index)) {
                toggle(ctx, index, state, result);
            } else if (node.parent) |parent| {
                if (!nodes[parent].disabled) {
                    const row = std.mem.findScalar(u32, indices[0..at], parent).?;
                    move(ctx, selection, @intCast(row), mode);
                }
            }
        } else if (!open and has_children(nodes, index)) {
            toggle(ctx, index, state, result);
        } else if (open) {
            for (indices[at + 1 ..], at + 1..) |child, row| {
                if (nodes[child].depth <= node.depth) break;
                if (nodes[child].parent != index or nodes[child].disabled) continue;
                move(ctx, selection, @intCast(row), mode);
                break;
            }
        }
        // A later frame has the new visible indices after an expansion or collapse.
        if (result.toggled != null) break;
    }
}

fn move(ctx: *Context, selection: *lists.Selection, row: u32, mode: lists.Mode) void {
    if (mode == .single) selection.select_only(row) else selection.cursor = row;
    ctx.refresh(@src());
}

fn toggle(ctx: *Context, index: u32, state: *State, result: *Result) void {
    state.expanded.toggle(index);
    result.toggled = index;
    ctx.refresh(@src());
}

fn next_load(ctx: *Context, nodes: []const Node, indices: []const u32, state: *State) ?Load {
    assert(nodes.len <= NODES_MAX);
    var request: ?Load = null;
    for (indices) |index| {
        const node = nodes[index];
        if (node.lazy_children == 0) {
            state.pending_loads.unset(index);
            continue;
        }
        if (node.disabled or !state.expanded.isSet(index) or state.pending_loads.isSet(index)) {
            continue;
        }
        if (request == null) {
            state.pending_loads.set(index);
            request = .{ .node = index, .count = node.lazy_children };
        } else ctx.refresh(@src());
    }
    return request;
}

fn draw_node(
    ctx: *Context,
    node: Node,
    state: *const State,
    index: u32,
    branch: bool,
    color: command.ColorToken,
    options: Options,
) context.Error!id_file.Id {
    assert(node.depth < DEPTH_MAX);
    const cells = ctx.metrics.unit == .cell;
    const indent: f32 = if (cells) 2 else @round(ctx.metrics.line * 0.8);
    for (0..node.depth) |level| {
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = level },
            .width = .{ .fixed = indent },
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
        });
        defer ctx.close();
        if (!options.guides) continue;
        if (cells) {
            _ = try element.label(ctx, @src(), "│", .{ .color = .border });
        } else {
            const line: f32 = @floatFromInt(ctx.metrics.border(.hairline));
            _ = try element.box_begin(ctx, @src(), .{
                .width = .{ .fixed = line },
                .height = .grow,
                .fill = .border,
            });
            ctx.close();
        }
    }
    const disclosure = try element.box_begin(ctx, @src(), .{
        .tag = node.disclosure_tag,
        .width = .{ .fixed = indent },
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
    });
    {
        defer ctx.close();
        if (branch) {
            const icon: command.Icon = if (state.expanded.isSet(index))
                .chevron_down
            else
                .chevron_right;
            _ = try element.label(ctx, @src(), icon.glyph(), .{ .icon = icon, .color = color });
        }
    }
    const mark = if (node.icon != .none)
        try element.label(ctx, @src(), node.icon.glyph(), .{ .icon = node.icon, .color = color })
    else
        null;
    const title = try element.label(ctx, @src(), node.label, .{ .color = color, .wrap = .none });
    if (mark) |icon| {
        if (node.label.len > 0) ctx.align_icon_to_label(icon, title);
    }
    return disclosure;
}

test {
    _ = @import("tree_test.zig");
}
