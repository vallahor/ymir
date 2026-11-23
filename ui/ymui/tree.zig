//! A virtual tree over a flat preorder array. Node positions are the caller's stable indices.
const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const command = @import("command.zig");
const id_file = @import("id.zig");
const lists = @import("list.zig");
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

pub const State = struct {
    expanded: std.bit_set.Static(NODES_MAX) = .empty,
    selected: ?u32 = null,
};

pub const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    rows: u16 = 6,
    guides: bool = true,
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
    cursor: ?u32 = null,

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
            if (state.selected == at and !node.disabled) visible.cursor = visible.count;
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

/// Caller owns the branch and selection state. If positions change, remap the state as well.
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
    const before = state.selected;
    var selection: lists.Selection = .{};
    if (visible.cursor) |cursor| selection.select_only(cursor);
    const list_options: lists.Options = .{
        .key = options.key,
        .tag = options.tag,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .width = options.width,
        .rows = options.rows,
        .row_semantic = .tree_item,
    };
    const opened = lists.list_begin(ctx, src, rows, &selection, list_options);
    const window = opened catch |err| switch (err) {
        error.InvalidWidth, error.InvalidHeight, error.CacheFull, error.WindowFull => unreachable,
        else => |context_error| return context_error,
    };
    defer lists.list_end(ctx);
    var result: Result = .{
        .activated = if (window.result.activated) |at| indices[at] else null,
    };
    if (selection.cursor) |index| state.selected = indices[index];
    if (!options.disabled and ctx.focus == window.id) {
        read_arrows(ctx, nodes, indices, state, &selection, &result);
    }
    for (window.first..window.end) |index| {
        const at: u32 = @intCast(index);
        const slot = try lists.row_begin(ctx, &window, rows, at, &selection, list_options);
        defer lists.row_end(ctx);
        const node_index = indices[index];
        const node = nodes[node_index];
        const branch = has_children(nodes, node_index);
        const disclosure = try draw_node(ctx, node, state, node_index, branch, slot.color, options);
        if (slot.click) |mouse| {
            state.selected = node_index;
            if (branch) if (ctx.box_of(disclosure)) |box| {
                if (box.contains(mouse.position)) toggle(ctx, node, node_index, state, &result);
            };
        }
    }
    result.changed = before != state.selected;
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
                toggle(ctx, node, index, state, result);
            } else if (node.parent) |parent| {
                if (!nodes[parent].disabled) {
                    const row = std.mem.findScalar(u32, indices[0..at], parent).?;
                    move(ctx, state, selection, @intCast(row), parent);
                }
            }
        } else if (!open and has_children(nodes, index)) {
            toggle(ctx, node, index, state, result);
        } else if (open) {
            for (indices[at + 1 ..], at + 1..) |child, row| {
                if (nodes[child].depth <= node.depth) break;
                if (nodes[child].parent != index or nodes[child].disabled) continue;
                move(ctx, state, selection, @intCast(row), child);
                break;
            }
        }
        // A later frame has the new visible indices after an expansion or collapse.
        if (result.toggled != null) break;
    }
}

fn move(ctx: *Context, state: *State, selection: *lists.Selection, row: u32, index: u32) void {
    state.selected = index;
    selection.select_only(row);
    ctx.refresh(@src());
}

fn toggle(ctx: *Context, node: Node, index: u32, state: *State, result: *Result) void {
    state.expanded.toggle(index);
    result.toggled = index;
    if (state.expanded.isSet(index) and node.lazy_children > 0) {
        result.load = .{ .node = index, .count = node.lazy_children };
    }
    ctx.refresh(@src());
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
    if (node.icon != .none) {
        _ = try element.label(ctx, @src(), node.icon.glyph(), .{
            .icon = node.icon,
            .color = color,
        });
    }
    _ = try element.label(ctx, @src(), node.label, .{ .color = color, .wrap = .none });
    return disclosure;
}

test {
    _ = @import("tree_test.zig");
}
