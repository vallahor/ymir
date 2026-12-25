//! The frame's regions and the rules that place them: the title strip over the whole width,
//! then the sidebar, the center and the right pane, each a card on the canvas with a gap
//! around it. A narrow frame hides the right pane first, then the sidebar; a toggle shows a
//! side the width hides for the moment, else it flips the saved choice. The later screens draw
//! into the regions; this file only sizes and opens them.

const std = @import("std");
const titan = @import("titan");
const dock = @import("dock.zig");

const elements = titan.elements;
const div = elements.div;
const kit = titan.components;
const Context = titan.Context;
const Metrics = titan.Metrics;
const ColorToken = titan.command.ColorToken;
const Rect = titan.metrics.Rect;
const assert = std.debug.assert;

pub const Error = titan.context.Error;

/// A side card that a toggle shows or hides.
pub const Side = enum(u8) { left, right };

/// The regions of the frame. Their test tags are their names.
pub const Region = enum(u8) { title, sidebar, center, right };

/// The line height of the pixel metrics at the ui scale 1: the metrics give the scale by it.
pub const PIXEL_LINE: f32 = 20;

/// The sizes of the frame in the unit of its metrics.
pub const Sizes = struct {
    /// The height of the title strip.
    title: f32,
    /// The space around the cards and between them (the `.xs` spacing).
    gap: f32,
    /// The sidebar's width, and the narrowest it gets beside the center.
    sidebar: f32,
    sidebar_min: f32,
    /// The center's width that the sidebar leaves at least.
    center_min: f32,
    /// The center's width below which a side card gives way (the right one first).
    center_narrow: f32,
    /// The center's width that the right pane leaves at least.
    center_keep: f32,
    /// The right pane's width and the narrowest it gets; it grows until the center keeps
    /// `center_keep`.
    right: f32,
    right_min: f32,
    /// The title strip's inner space at its left and its right edge.
    title_pad_left: f32,
    title_pad_right: f32,
    /// The height of a breadcrumb part and of the toggles' pill.
    chip: f32,
    /// The width of a toggle button in the pill.
    toggle: f32,
    /// A breadcrumb part's widest extent, the separator's width, the minimum frame width for
    /// showing the active project's branch beside its name, and the minimum width left for that
    /// secondary label before hiding it.
    crumb_max: f32,
    crumb_separator: f32,
    crumb_branch_min_width: f32,
    crumb_secondary_min: f32,

    /// The sizes in logical pixels at the ui scale 1.
    const PIXELS: Sizes = .{
        .title = 40,
        .gap = 0,
        .sidebar = 256,
        .sidebar_min = 208,
        .center_min = 640,
        .center_narrow = 420,
        .center_keep = 300,
        .right = 540,
        .right_min = 360,
        .title_pad_left = 8,
        .title_pad_right = 3,
        .chip = 24,
        .toggle = titan.IconButton.DEFAULT_SIDE,
        .crumb_max = 320,
        .crumb_separator = 12,
        .crumb_branch_min_width = 680,
        .crumb_secondary_min = 24,
    };

    /// The sizes in cells: a terminal keeps the sidebar of 28 cells from 100 columns on, and
    /// the right pane from 145 columns on.
    const CELLS: Sizes = .{
        .title = 1,
        .gap = 0,
        .sidebar = 28,
        .sidebar_min = 28,
        .center_min = 72,
        .center_narrow = 72,
        .center_keep = 37,
        .right = 45,
        .right_min = 45,
        .title_pad_left = 1,
        .title_pad_right = 1,
        .chip = 1,
        .toggle = 1,
        .crumb_max = 40,
        .crumb_separator = 3,
        .crumb_branch_min_width = 0,
        .crumb_secondary_min = 4,
    };

    pub fn of(frame_metrics: *const Metrics) Sizes {
        var sizes = switch (frame_metrics.unit) {
            .cell => CELLS,
            .pixel => scaled(frame_metrics.line / PIXEL_LINE),
        };
        sizes.gap = if (frame_metrics.unit == .pixel)
            0
        else
            @floatFromInt(frame_metrics.space(.xs));
        return sizes;
    }

    fn scaled(scale: f32) Sizes {
        assert(scale > 0);
        var sizes = PIXELS;
        inline for (@typeInfo(Sizes).@"struct".field_names) |name| {
            @field(sizes, name) = @field(PIXELS, name) * scale;
        }
        return sizes;
    }
};

/// Which side cards show: the saved choice, and what the frame's width does to it now.
pub const Panels = struct {
    sidebar_w: f32 = Sizes.PIXELS.sidebar,
    right_w: f32 = Sizes.PIXELS.right,

    /// The saved choice: the side stays hidden at any width.
    hidden: std.EnumArray(Side, bool) = .initFill(false),
    /// The frame is too narrow for the side now.
    narrow: std.EnumArray(Side, bool) = .initFill(false),
    /// Shown anyway: toggled on while the width hides it; cleared once it fits.
    forced: std.EnumArray(Side, bool) = .initFill(false),
    /// The side that the user showed last: it stays when the width cannot hold both.
    latest: Side = .right,

    grab_width: f32 = 0,
    /// The right pane is expanded over the chat area (not persisted across restarts).
    maxed: bool = false,
    /// The dock tree has no leaf at the side this frame (not saved): its card does not draw.
    absent: std.EnumArray(Side, bool) = .initFill(false),

    /// The GUI has a six-point grip centered on each gap. Cells keep fixed-width panels.
    pub fn splitters(panels: *Panels, ctx: *Context, sizes: *Sizes, enabled: bool) Error!void {
        if (ctx.metrics.unit != .pixel) return;
        const scale = ctx.metrics.line / PIXEL_LINE;
        const window = ctx.metrics.size;
        if (!enabled) return;
        const live = widths(sizes.*, panels, window.width);
        for (std.enums.values(Side)) |side| {
            const box = panel_splitter_rect(side, sizes.*, live, window, scale) orelse continue;
            const current = if (side == .left) live.sidebar else live.right;
            const id = try ctx.make_id(@src(), .{ .number = @backingInt(side) });
            const target: titan.context.Target = .{ .id = id, .box = box };
            const captured = ctx.capture == id;
            _ = titan.drag.source(ctx, @src(), target, .splitter, .horizontal);
            if (ctx.hovered(target) or ctx.capture == id) ctx.extras.pointer = .resize_horizontal;
            if (ctx.drag.owner != id) continue;
            if (!captured) panels.grab_width = current;
            if (ctx.drag.phase == .armed) continue;
            const delta = ctx.drag.position.x - ctx.drag.origin.x;
            switch (side) {
                .left => sizes.sidebar = panels.grab_width + delta,
                .right => sizes.right = panels.grab_width - delta,
            }
            const actual = widths(sizes.*, panels, window.width);
            const extent = if (side == .left) actual.sidebar else actual.right;
            switch (side) {
                .left => panels.sidebar_w = extent / scale,
                .right => panels.right_w = extent / scale,
            }
        }
    }

    pub fn sizes_for(panels: *const Panels, metrics: *const Metrics) Sizes {
        var sizes = Sizes.of(metrics);
        if (metrics.unit == .pixel) {
            const scale = metrics.line / PIXEL_LINE;
            sizes.sidebar = panels.sidebar_w * scale;
            sizes.right = panels.right_w * scale;
        }
        return sizes;
    }

    /// Sets the sides the frame's `width` is too narrow for: the right pane goes when the
    /// center would get less than `center_narrow` beside it and the narrowest sidebar, the
    /// sidebar when the center would beside it alone. Two sides that the width cannot hold
    /// together do not share it: the side that the user showed last stays.
    pub fn fit(panels: *Panels, sizes: Sizes, width: f32) void {
        const left_room = sizes.sidebar_min + sizes.center_narrow + 4 * sizes.gap;
        panels.narrow.set(.left, !panels.hidden.get(.left) and width < left_room);
        const side = if (panels.drawn(.left)) sizes.sidebar_min else 0;
        const right_room = side + sizes.right_min + sizes.center_narrow + 5 * sizes.gap;
        panels.narrow.set(.right, !panels.hidden.get(.right) and width < right_room);
        for (std.enums.values(Side)) |each| {
            if (!panels.narrow.get(each)) panels.forced.set(each, false);
        }
        const both = sizes.sidebar_min + sizes.center_keep + sizes.right_min + 5 * sizes.gap;
        if (width < both and panels.drawn(.left) and panels.drawn(.right)) {
            const yields: Side = if (panels.latest == .left) .right else .left;
            panels.narrow.set(yields, true);
            panels.forced.set(yields, false);
        }
    }

    pub fn shown(panels: *const Panels, side: Side) bool {
        if (panels.hidden.get(side)) return false;
        if (panels.narrow.get(side)) return panels.forced.get(side);
        return true;
    }

    /// The side's card draws: it shows and the dock tree has a leaf there.
    pub fn drawn(panels: *const Panels, side: Side) bool {
        return !panels.absent.get(side) and panels.shown(side);
    }

    /// The toggle of a side (its title strip button, Cmd+B or Cmd+D): a side the width hides
    /// shows or hides again for now; otherwise the saved choice flips.
    pub fn toggle(panels: *Panels, side: Side) void {
        const before = panels.shown(side);
        if (panels.narrow.get(side)) {
            panels.forced.set(side, !panels.forced.get(side));
        } else {
            panels.hidden.set(side, !panels.hidden.get(side));
            panels.forced.set(side, !panels.hidden.get(side));
        }
        if (!before) panels.latest = side;
        assert(panels.shown(side) != before);
    }

    /// Shows the right pane even in a narrow window; returns true if the saved state changed.
    pub fn panel_show(panels: *Panels) bool {
        const changed = panels.hidden.get(.right);
        if (changed) panels.hidden.set(.right, false);
        panels.forced.set(.right, true);
        panels.latest = .right;
        return changed;
    }

    /// Whether the right pane is currently expanded over the center (Settings takes the center).
    pub fn panel_maxed(panels: *const Panels, settings_open: bool) bool {
        return panels.maxed and panels.shown(.right) and !settings_open;
    }

    /// Expands the right pane (showing it first when hidden or narrow) or restores the layout.
    pub fn panel_max_toggle(panels: *Panels) bool {
        var changed = false;
        if (!panels.maxed) changed = panels.panel_show();
        panels.maxed = !panels.maxed;
        return changed;
    }

    /// Header toggle / Cmd+B / Cmd+D: restores an expanded right pane first, else toggles `side`.
    pub fn panel_toggle(panels: *Panels, side: Side, settings_open: bool) bool {
        if (panels.panel_maxed(settings_open)) {
            return panels.panel_max_toggle();
        }
        panels.maxed = false;
        const was_narrow = panels.narrow.get(side);
        panels.toggle(side);
        return !was_narrow;
    }
};

/// The widths of the cards in a frame; 0: the card does not show.
pub const Widths = struct {
    sidebar: f32 = 0,
    center: f32 = 0,
    right: f32 = 0,
};

/// The cards' widths in a frame of `width`: a side that shows is at least `sidebar_min` or
/// `right_min` wide, and it gives way above that so that the center keeps `center_min`. When
/// the center would get less than `center_keep` beside a side, that side takes its place.
pub fn widths(sizes: Sizes, panels: *const Panels, width: f32) Widths {
    const gap = sizes.gap;
    const area = @max(0, width - 2 * gap);
    const show_right = panels.drawn(.right);
    var result: Widths = .{};
    var body_x = gap;
    var body_width = area;
    if (panels.drawn(.left)) {
        const keep = sizes.center_keep + if (show_right) sizes.right_min else 0;
        const side_max = @max(
            sizes.sidebar_min,
            @min(width - sizes.center_min, area - 2 * gap - keep),
        );
        result.sidebar = std.math.clamp(sizes.sidebar, sizes.sidebar_min, side_max);
        if (!show_right and area - result.sidebar - gap < sizes.center_keep) {
            result.sidebar = area;
        }
        body_x += result.sidebar + gap;
        body_width = @max(0, body_width - result.sidebar - gap);
    }
    result.center = body_width;
    if (show_right and body_width < sizes.center_keep + sizes.right_min + gap) {
        result.right = body_width;
        result.center = 0;
    } else if (show_right) {
        const right_edge = body_x + body_width;
        const wanted = @max(sizes.right, sizes.right_min);
        const low = body_x + sizes.center_keep;
        const high = @max(low, right_edge - sizes.right_min - gap);
        const start = std.math.clamp(right_edge - wanted - gap, low, high);
        result.right = @max(0, right_edge - gap - start);
        result.center = @max(0, start - body_x);
    }
    return result;
}

/// The area of each node of the dock tree in the frame: the side leaves take the side cards'
/// widths, the center node the rest, and a split divides its area by its ratio.
pub const Placed = struct {
    rects: [dock.NODES_MAX]Rect = @splat(.{}),
    shown: [dock.NODES_MAX]bool = @splat(false),
    sides: dock.Sides = .{},
    cards: Widths = .{},
    /// The right side alone fills the row (the expanded right pane).
    maxed: bool = false,
    /// The bottom edge of the cards row.
    bottom: f32 = 0,

    /// The area of `item`'s card: zero when its leaf does not draw or another tab of the
    /// stack shows. A stack of more than one tab gives `strip` of its height to its tabs.
    pub fn item_rect(
        placed: *const Placed,
        tree: *const dock.Tree,
        item: dock.Item,
        strip: f32,
    ) Rect {
        const found = tree.find_opt(item) orelse return .{};
        const number = @backingInt(found.leaf);
        if (!placed.shown[number]) return .{};
        const leaf = &tree.nodes[number].leaf;
        if (leaf.active != found.slot) return .{};
        var rect = placed.rects[number];
        if (leaf.len > 1) {
            rect.y += strip;
            rect.height = @max(0, rect.height - strip);
        }
        return rect;
    }
};

/// Places `tree` in a frame of `size`. `panels` has its `absent` sides set from the tree.
pub fn place(
    tree: *const dock.Tree,
    sizes: Sizes,
    panels: *const Panels,
    size: titan.metrics.Size,
    maxed: bool,
) Placed {
    const gap = sizes.gap;
    var placed: Placed = .{ .sides = tree.sides() };
    placed.maxed = maxed and placed.sides.right != .none;
    placed.cards = if (placed.maxed)
        .{ .right = size.width - 2 * gap }
    else
        widths(sizes, panels, size.width);
    const inline_hdr = sizes.title > 1 and placed.cards.center > 0;
    const top = if (inline_hdr) gap else gap + sizes.title;
    const height = if (inline_hdr)
        @max(0, size.height - 2 * gap)
    else
        @max(0, size.height - sizes.title - 2 * gap);
    placed.bottom = top + height;
    var x = gap;
    const cards = placed.cards;
    for ([_]dock.Index{ placed.sides.left, placed.sides.center, placed.sides.right }, [_]f32{
        cards.sidebar, cards.center, cards.right,
    }) |node, width| {
        if (node == .none or width <= 0) continue;
        placed.rects[@backingInt(node)] = .{ .x = x, .y = top, .width = width, .height = height };
        placed.shown[@backingInt(node)] = true;
        x += width + gap;
    }
    const center = placed.sides.center;
    if (center == .none or !placed.shown[@backingInt(center)]) return placed;
    place_splits(tree, &placed, center, gap);
    return placed;
}

/// Places the subtree of a floating window's `root` in its window of `size`: the root takes
/// the whole window less the gap around it.
pub fn place_float(
    tree: *const dock.Tree,
    root: dock.Index,
    sizes: Sizes,
    size: titan.metrics.Size,
) Placed {
    const gap = sizes.gap;
    var placed: Placed = .{ .sides = .{ .center = root } };
    placed.bottom = @max(gap, size.height - gap);
    placed.rects[@backingInt(root)] = .{
        .x = gap,
        .y = gap,
        .width = @max(0, size.width - 2 * gap),
        .height = @max(0, size.height - 2 * gap),
    };
    placed.shown[@backingInt(root)] = true;
    place_splits(tree, &placed, root, gap);
    return placed;
}

/// Divides the area of `start` among the nodes under it by the ratios of their splits.
fn place_splits(tree: *const dock.Tree, placed: *Placed, start: dock.Index, gap: f32) void {
    var stack: [dock.NODES_MAX]dock.Index = undefined;
    stack[0] = start;
    var depth: u32 = 1;
    while (depth > 0) {
        depth -= 1;
        const node = stack[depth];
        const joint = tree.split_of(node) orelse continue;
        const area = placed.rects[@backingInt(node)];
        var first = area;
        var second = area;
        switch (joint.axis) {
            .horizontal => {
                const room = @max(0, area.width - gap);
                first.width = @round(joint.ratio * room);
                second.width = room - first.width;
                second.x = area.x + first.width + gap;
            },
            .vertical => {
                const room = @max(0, area.height - gap);
                first.height = @round(joint.ratio * room);
                second.height = room - first.height;
                second.y = area.y + first.height + gap;
            },
        }
        for ([_]dock.Index{ joint.first, joint.second }, [_]Rect{ first, second }) |child, rect| {
            assert(depth < dock.NODES_MAX);
            placed.rects[@backingInt(child)] = rect;
            placed.shown[@backingInt(child)] = true;
            stack[depth] = child;
            depth += 1;
        }
    }
}

/// Draggable dividers for every split under `placed.sides.center`. Returns true when a split
/// ratio changed so the caller can re-place and save the tree.
pub fn dock_splitters(
    tree: *dock.Tree,
    placed: *const Placed,
    ctx: *Context,
    sizes: Sizes,
    grab_ratio: *f32,
    enabled: bool,
) Error!bool {
    if (ctx.metrics.unit != .pixel or !enabled) return false;
    const center = placed.sides.center;
    if (center == .none or !placed.shown[@backingInt(center)]) return false;
    const grip = splitter_grip(ctx.metrics.line / PIXEL_LINE);
    var stack: [dock.NODES_MAX]dock.Index = undefined;
    stack[0] = center;
    var depth: u32 = 1;
    var changed = false;
    while (depth > 0) {
        depth -= 1;
        const node = stack[depth];
        const number = @backingInt(node);
        const joint = switch (tree.nodes[number]) {
            .split => |*split| split,
            else => continue,
        };
        assert(depth + 2 <= dock.NODES_MAX);
        stack[depth] = joint.second;
        stack[depth + 1] = joint.first;
        depth += 2;
        const area = placed.rects[number];
        const first = placed.rects[@backingInt(joint.first)];
        const room = switch (joint.axis) {
            .horizontal => area.width - sizes.gap,
            .vertical => area.height - sizes.gap,
        };
        if (room <= 1) continue;
        const id = try ctx.make_id(@src(), .{ .number = number });
        const box = dock_splitter_rect(joint.axis, area, first, sizes.gap, grip);
        const target: titan.context.Target = .{ .id = id, .box = box };
        const captured = ctx.capture == id;
        const drag_axis: titan.drag.Axis = if (joint.axis == .horizontal)
            .horizontal
        else
            .vertical;
        _ = titan.drag.source(ctx, @src(), target, .splitter, drag_axis);
        if (ctx.hovered(target) or ctx.capture == id) {
            ctx.extras.pointer = if (joint.axis == .horizontal)
                .resize_horizontal
            else
                .resize_vertical;
        }
        if (ctx.drag.owner != id) continue;
        if (!captured) grab_ratio.* = joint.ratio;
        if (ctx.drag.phase == .armed) continue;
        const delta = switch (joint.axis) {
            .horizontal => (ctx.drag.position.x - ctx.drag.origin.x) / room,
            .vertical => (ctx.drag.position.y - ctx.drag.origin.y) / room,
        };
        const next = std.math.clamp(grab_ratio.* + delta, 0.1, 0.9);
        if (next != joint.ratio) {
            joint.ratio = next;
            changed = true;
        }
    }
    return changed;
}

pub const SPLITTER_RECTS_MAX = 2 + dock.NODES_MAX;

fn splitter_grip(scale: f32) f32 {
    return 6 * scale;
}

fn panel_splitter_rect(
    side: Side,
    sizes: Sizes,
    live: Widths,
    window: titan.metrics.Size,
    scale: f32,
) ?Rect {
    const current = if (side == .left) live.sidebar else live.right;
    if (current <= 0 or live.center <= 0) return null;
    const edge = if (side == .left)
        current + 1.5 * sizes.gap
    else
        window.width - current - 1.5 * sizes.gap;
    const grip = splitter_grip(scale);
    return .{
        .x = edge - grip / 2,
        .width = grip,
        .y = sizes.title + sizes.gap,
        .height = @max(0, window.height - sizes.title - sizes.gap),
    };
}

fn dock_splitter_rect(axis: dock.Axis, area: Rect, first: Rect, gap: f32, grip: f32) Rect {
    return switch (axis) {
        .horizontal => .{
            .x = first.x + first.width + gap / 2 - grip / 2,
            .y = area.y,
            .width = grip,
            .height = area.height,
        },
        .vertical => .{
            .x = area.x,
            .y = first.y + first.height + gap / 2 - grip / 2,
            .width = area.width,
            .height = grip,
        },
    };
}

/// Active panel and dock splitter grips for the current frame, for input consumers that run
/// before `splitters` and `dock_splitters`.
pub fn splitter_rects(
    panels: *const Panels,
    tree: *const dock.Tree,
    placed: *const Placed,
    frame_metrics: *const Metrics,
    sizes: Sizes,
    out: *[SPLITTER_RECTS_MAX]Rect,
) []const Rect {
    if (frame_metrics.unit != .pixel) return out[0..0];
    const scale = frame_metrics.line / PIXEL_LINE;
    const window = frame_metrics.size;
    var count: usize = 0;
    const live = widths(sizes, panels, window.width);
    for (std.enums.values(Side)) |side| {
        if (panel_splitter_rect(side, sizes, live, window, scale)) |box| {
            out[count] = box;
            count += 1;
        }
    }
    const center = placed.sides.center;
    if (center == .none or !placed.shown[@backingInt(center)]) return out[0..count];
    const grip = splitter_grip(scale);
    var stack: [dock.NODES_MAX]dock.Index = undefined;
    stack[0] = center;
    var depth: u32 = 1;
    while (depth > 0) {
        depth -= 1;
        const node = stack[depth];
        const number = @backingInt(node);
        const joint = switch (tree.nodes[number]) {
            .split => |split| split,
            else => continue,
        };
        assert(depth + 2 <= dock.NODES_MAX);
        stack[depth] = joint.second;
        stack[depth + 1] = joint.first;
        depth += 2;
        const area = placed.rects[number];
        const first = placed.rects[@backingInt(joint.first)];
        const room = switch (joint.axis) {
            .horizontal => area.width - sizes.gap,
            .vertical => area.height - sizes.gap,
        };
        if (room <= 1) continue;
        out[count] = dock_splitter_rect(joint.axis, area, first, sizes.gap, grip);
        count += 1;
    }
    return out[0..count];
}

/// Where a dragged tab lands on a leaf: the center joins its stack, an edge splits it, the
/// window hint opens a new window for it.
pub const Drop = enum(u8) { center, left, right, top, bottom, window };

/// The drop hints over `rect`: a cross of five at its center, the New window hint under the
/// cross. A hint is a square of 32 logical pixels (3 cells), 4 pixels apart.
pub fn drop_hints(frame_metrics: *const Metrics, rect: Rect) std.EnumArray(Drop, Rect) {
    const pixels = frame_metrics.unit == .pixel;
    const scale = frame_metrics.line / PIXEL_LINE;
    const hint: f32 = if (pixels) 32 * scale else 3;
    const gap: f32 = if (pixels) 4 * scale else 0;
    const mid = rect.center();
    const step = hint + gap;
    var hints: std.EnumArray(Drop, Rect) = undefined;
    for (std.enums.values(Drop)) |drop| {
        const dx: f32, const dy: f32 = switch (drop) {
            .center => .{ 0, 0 },
            .left => .{ -step, 0 },
            .right => .{ step, 0 },
            .top => .{ 0, -step },
            .bottom => .{ 0, step },
            .window => .{ 0, 2 * step },
        };
        hints.set(drop, .{
            .x = mid.x + dx - hint / 2,
            .y = mid.y + dy - hint / 2,
            .width = hint,
            .height = hint,
        });
    }
    return hints;
}

/// Edge drop zone for a pointer inside `rect` outside the center hint cross.
/// The outer quarter on each side picks the nearest edge; the neutral interior returns null.
pub fn edge_drop(rect: Rect, point: titan.event.Point) ?Drop {
    if (!rect.contains(point) or rect.width <= 0 or rect.height <= 0) return null;
    const edges = [_]struct { drop: Drop, frac: f32 }{
        .{ .drop = .left, .frac = (point.x - rect.x) / rect.width },
        .{ .drop = .right, .frac = (rect.x + rect.width - point.x) / rect.width },
        .{ .drop = .top, .frac = (point.y - rect.y) / rect.height },
        .{ .drop = .bottom, .frac = (rect.y + rect.height - point.y) / rect.height },
    };
    var best: ?Drop = null;
    var best_frac: f32 = 0.25;
    for (edges) |edge| {
        if (edge.frac <= best_frac) {
            best_frac = edge.frac;
            best = edge.drop;
        }
    }
    return best;
}

/// The part of `rect` that a dropped tab takes: all of it for the center, else the half on
/// the side of the drop.
pub fn drop_area(rect: Rect, drop: Drop) Rect {
    var area = rect;
    switch (drop) {
        .center, .window => {},
        .left => area.width = rect.width / 2,
        .right => {
            area.width = rect.width / 2;
            area.x = rect.x + rect.width - area.width;
        },
        .top => area.height = rect.height / 2,
        .bottom => {
            area.height = rect.height / 2;
            area.y = rect.y + rect.height - area.height;
        },
    }
    return area;
}

/// Opens the frame: a column with the gap around it. `frame_end` closes it. The gutters take
/// the tab strip color: the window background outside the panes is one surface.
pub fn frame_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    _ = try titan.column_begin(ctx, src, .{
        .tag = "app",
        .width = .grow,
        .height = .grow,
        .padding = if (pixels) .none else .xs,
        .fill = if (pixels) .background else .tab_bar,
    });
}

pub fn frame_end(ctx: *Context) void {
    titan.column_end(ctx);
}

/// Opens the row of the cards under the title strip. `cards_end` closes it.
pub fn cards_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    _ = try titan.row_begin(ctx, src, .{
        .tag = "cards",
        .width = .grow,
        .height = .grow,
        .gap = if (pixels) .none else .xs,
    });
}

pub fn cards_end(ctx: *Context) void {
    titan.row_end(ctx);
}

/// Opens the card of `region` (the sidebar, the center or the right pane), `width` wide (the
/// center grows). In pixels a card is a rounded panel; in cells the side cards have a line
/// toward the center. `card_end` closes it.
pub fn card_begin(
    ctx: *Context,
    src: std.lang.SourceLocation,
    region: Region,
    width: f32,
) Error!void {
    assert(region != .title);
    const cells = ctx.metrics.unit == .cell;
    const has_pane_border = ctx.options.theme.rgba(.pane_border).a != 0;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    var options: titan.element.BoxOptions = .{
        .key = .{ .number = @backingInt(region) },
        .tag = switch (region) {
            inline else => |each| @tagName(each) ++ "_card",
        },
        .direction = .column,
        .width = if (region == .center) .grow else .{ .fixed = width },
        .height = .grow,
        .fill = if (cells) .surface else .none,
        .clip_x = true,
    };
    if (cells) switch (region) {
        .title => unreachable,
        .sidebar => {
            options.border = .thin;
            options.border_sides = .{ .left = false, .top = false, .bottom = false };
        },
        .center => options.fill = .none,
        .right => {
            options.border = .thin;
            options.border_sides = .{ .right = false, .top = false, .bottom = false };
        },
    } else if (region == .right and !has_pane_border) {
        options.border = .thin;
        options.border_color = .border_variant;
        options.border_override = tokens.border_soft;
        options.border_sides = .{ .left = true, .right = false, .top = false, .bottom = false };
        options.overlay_border = true;
    }
    _ = try titan.box_begin(ctx, src, options);
}

/// The painted body starts below the tab strip, or just below the title for the sidebar.
pub fn body_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    try pane_body_begin(ctx, src, true);
}

/// Sidebar panel body: grounded panel surface (`.surface`) with optional `pane_border`.
pub fn sidebar_body_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    const has_pane_border = ctx.options.theme.rgba(.pane_border).a != 0;
    const pixels = ctx.metrics.unit == .pixel;
    const tokens = titan.themes.tokens_of(&ctx.options.theme);
    _ = try titan.column_begin(ctx, src, .{
        .width = .grow,
        .height = .grow,
        .fill = .surface,
        .fill_override = if (pixels and !has_pane_border) tokens.sidebar_bg else null,
        .radius = if (pixels and !has_pane_border) .none else .card,
        .border = if (has_pane_border or pixels) .thin else .none,
        .border_color = if (has_pane_border) .pane_border else .border_variant,
        .border_override = if (pixels and !has_pane_border) tokens.border_soft else null,
        .border_sides = if (has_pane_border)
            .all
        else
            .{ .left = false, .top = false, .bottom = false, .right = true },
        .overlay_border = true,
    });
}

pub fn pane_body_begin(ctx: *Context, src: std.lang.SourceLocation, top_edge: bool) Error!void {
    const pixels = ctx.metrics.unit == .pixel;
    const has_pane_border = ctx.options.theme.rgba(.pane_border).a != 0;
    _ = try titan.column_begin(ctx, src, .{
        .width = .grow,
        .height = .grow,
        .fill = if (pixels) ctx.options.theme.panel_fill else .surface,
        .radius = if (pixels and !has_pane_border) .none else .card,
        // Pane outlines are optional. Do not move the tab strip or the body contents.
        .border = if (has_pane_border) .thin else .none,
        .border_color = .pane_border,
        .border_sides = .{ .top = top_edge },
        .overlay_border = true,
    });
}

pub fn card_end(ctx: *Context) void {
    titan.box_end(ctx);
}

/// The card outer outline configuration for themes that define `pane_border`.
pub const CardOutline = struct {
    enabled: bool = false,
    width: u16 = 0,
    color: ColorToken = .pane_border,
};

/// The cards' padding for `card_outline`: 0 when `pane_border` is transparent, else round(scale).
pub fn card_inset(ctx: *const Context) u16 {
    if (ctx.options.theme.rgba(.pane_border).a == 0) return 0;
    const scale = if (ctx.metrics.unit == .pixel)
        ctx.metrics.line / PIXEL_LINE
    else
        1;
    return @intFromFloat(@max(@round(scale), 1));
}

/// The sidebar, center, and right pane outer outline from the theme's `pane_border`.
pub fn card_outline(ctx: *const Context) CardOutline {
    const width = card_inset(ctx);
    if (width == 0) return .{};
    return .{ .enabled = true, .width = width, .color = .pane_border };
}

/// Redraw reason buckets counted for the F1 debug overlay (`YMIR_FRAMES`).
pub const RedrawReason = enum(u8) {
    input,
    ymir,
    timer,
    motion,
    resize,
    other,
};

/// Renderer tile-cache and redraw counters shown by the F1 debug overlay.
pub const DebugStats = struct {
    tiles_dirty: u32 = 0,
    tiles_total: u32 = 0,
    frame_ms: f32 = 0,
    build_ms: f32 = 0,
    items: usize = 0,
    measured: usize = 0,
    drawn: usize = 0,
    cache_enabled: bool = true,
    frames: std.EnumArray(RedrawReason, u64) = .initFill(0),
    wakeups: u64 = 0,
};

/// Formats the frame-reason breakdown line for the F1 debug overlay.
pub fn frames_text(stats: *const DebugStats, buf: []u8) []const u8 {
    return std.fmt.bufPrint(
        buf,
        "frames: input {d}  agent {d}  timer {d}  motion {d}" ++
            "  resize {d}  other {d}   (wakeups {d})",
        .{
            stats.frames.get(.input),
            stats.frames.get(.ymir),
            stats.frames.get(.timer),
            stats.frames.get(.motion),
            stats.frames.get(.resize),
            stats.frames.get(.other),
            stats.wakeups,
        },
    ) catch buf[0..0];
}

/// Formats the tile-cache and build timing summary line for the F1 debug overlay.
pub fn tiles_text(stats: *const DebugStats, buf: []u8) []const u8 {
    const suffix: []const u8 = if (stats.cache_enabled) "" else "   [cache off]";
    return std.fmt.bufPrint(
        buf,
        "tiles {d}/{d}   {d:.1} ms   build {d:.1} ms   items {d} (measured {d}, drawn {d}){s}",
        .{
            stats.tiles_dirty,
            stats.tiles_total,
            stats.frame_ms,
            stats.build_ms,
            stats.items,
            stats.measured,
            stats.drawn,
            suffix,
        },
    ) catch buf[0..0];
}

/// Outlines `pane` while the keyboard has it: a pane has no widget that shows the focus.
pub fn draw_focus_ring(ctx: *Context, pane: titan.Id) Error!void {
    const box = ctx.box_of(pane) orelse return;
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().at(@src()).tag("pane_focus").anchored().pointer_passthrough()
        .left(box.x).top(box.y).w(.{ .fixed = box.width }).h(.{ .fixed = box.height })
        .border(if (ctx.metrics.unit == .pixel) .thin else .none).border_color(.border_focus)
        .overlay_border().rounded(.card));
}

/// Draws the F1 debug overlay with tile-cache stats and frame-reason breakdown.
pub fn draw_debug(ctx: *Context, stats: *const DebugStats) Error!void {
    var fbuf: [256]u8 = undefined;
    var tbuf: [256]u8 = undefined;
    const fline = frames_text(stats, &fbuf);
    const tline = tiles_text(stats, &tbuf);
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().at(@src()).tag("debug_overlay").flex_col().items_end().p(.xs)
        .child(kit.Label.small(fline).text_color(.faint).whitespace_nowrap())
        .child(kit.Label.small(tline).text_color(.faint).whitespace_nowrap()));
}

test "frame layout: a narrow frame hides the right pane first, then the sidebar" {
    const sizes = Sizes.PIXELS;
    var panels: Panels = .{};
    panels.fit(sizes, 1400);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(panels.shown(.right));
    // The right pane needs 208 + 360 + 420 + 5 gaps beside the narrowest sidebar.
    const both_min = sizes.sidebar_min + sizes.right_min + sizes.center_narrow + 5 * sizes.gap;
    panels.fit(sizes, both_min - 1);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(!panels.shown(.right));
    panels.fit(sizes, both_min);
    try std.testing.expect(panels.shown(.right));
    // The sidebar needs 208 + 420 + 4 gaps.
    const left_min = sizes.sidebar_min + sizes.center_narrow + 4 * sizes.gap;
    panels.fit(sizes, left_min - 1);
    try std.testing.expect(!panels.shown(.left));
    try std.testing.expect(!panels.shown(.right));
    panels.fit(sizes, left_min);
    try std.testing.expect(panels.shown(.left));
}

test "frame layout: a toggle shows a side the width hides for now, else flips the saved choice" {
    const sizes = Sizes.PIXELS;
    var panels: Panels = .{};
    panels.fit(sizes, 820);
    try std.testing.expect(!panels.shown(.right));
    panels.toggle(.right);
    try std.testing.expect(panels.shown(.right));
    try std.testing.expect(!panels.hidden.get(.right));
    // Wide again: the side fits, and the toggle saves its choice.
    panels.fit(sizes, 1400);
    try std.testing.expect(!panels.forced.get(.right));
    panels.toggle(.left);
    try std.testing.expect(panels.hidden.get(.left));
    panels.fit(sizes, 1400);
    try std.testing.expect(!panels.shown(.left));
    // A hidden side is not narrow: a smaller frame does not show it.
    panels.fit(sizes, 600);
    try std.testing.expect(!panels.shown(.left));
    panels.toggle(.left);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(!panels.hidden.get(.left));
}

test "frame layout: the cards' widths at 1400 and at 820 pixels" {
    const sizes = Sizes.PIXELS;
    var panels: Panels = .{};
    panels.fit(sizes, 1400);
    const wide = widths(sizes, &panels, 1400);
    try std.testing.expectEqual(256, wide.sidebar);
    try std.testing.expectEqual(540, wide.right);
    try std.testing.expectEqual(1400 - 4 * sizes.gap - 256 - 540, wide.center);
    panels.fit(sizes, 820);
    const narrow = widths(sizes, &panels, 820);
    // The sidebar gives way for the center, and stops at its least width.
    try std.testing.expectEqual(208, narrow.sidebar);
    try std.testing.expectEqual(0, narrow.right);
    try std.testing.expectEqual(820 - 3 * sizes.gap - 208, narrow.center);
}

test "frame layout: a side that shows has its least width at every window width" {
    const sizes = Sizes.PIXELS;
    for ([_]Side{ .left, .right }) |side| {
        var width: f32 = 380;
        while (width <= 1400) : (width += 5) {
            var panels: Panels = .{};
            panels.fit(sizes, width);
            if (!panels.shown(side)) panels.toggle(side);
            const cards = widths(sizes, &panels, width);
            const shown = if (side == .left) cards.sidebar else cards.right;
            const least = if (side == .left) sizes.sidebar_min else sizes.right_min;
            try std.testing.expect(shown >= least);
            try std.testing.expect(cards.center == 0 or cards.center >= sizes.center_keep);
        }
    }
}

test "frame layout: the cell sizes keep the sidebar from 100 columns and the right pane from 145" {
    const sizes = Sizes.of(&Metrics.cells(99, 24));
    var panels: Panels = .{};
    panels.fit(sizes, 99);
    try std.testing.expect(!panels.shown(.left));
    panels.fit(sizes, 100);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(!panels.shown(.right));
    panels.fit(sizes, 145);
    try std.testing.expect(panels.shown(.right));
    const cards = widths(sizes, &panels, 145);
    try std.testing.expectEqual(28, cards.sidebar);
    try std.testing.expectEqual(45, cards.right);
    try std.testing.expectEqual(72, cards.center);
}
// reference: src/gui/app_layout.odin:32 (card_outline and card_inset follow pane_border alpha)
test "frame layout: card_outline and card_inset depend on pane_border alpha and scale" {
    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    ctx.metrics = Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
    ctx.options.theme.colors.set(.pane_border, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    try std.testing.expectEqual(@as(u16, 0), card_inset(ctx));
    try std.testing.expect(!card_outline(ctx).enabled);

    ctx.options.theme.colors.set(.pane_border, .{ .r = 80, .g = 80, .b = 80, .a = 255 });
    try std.testing.expectEqual(@as(u16, 1), card_inset(ctx));
    try std.testing.expect(card_outline(ctx).enabled);
    try std.testing.expectEqual(@as(u16, 1), card_outline(ctx).width);

    ctx.metrics = Metrics.pixels(.{ .width = 1400, .height = 900 }, 2);
    try std.testing.expectEqual(@as(u16, 2), card_inset(ctx));
}

// reference: src/gui/app_layout.odin:255 (panel_toggle, panel_max_toggle, panel_maxed, panel_show)
test "frame layout: panel_show, panel_maxed, panel_max_toggle and panel_toggle" {
    const sizes = Sizes.PIXELS;
    var panels: Panels = .{};
    panels.hidden.set(.right, true);
    panels.fit(sizes, 820);
    try std.testing.expect(!panels.shown(.right));

    // panel_max_toggle shows the hidden/narrow right pane first, then maximizes.
    try std.testing.expect(panels.panel_max_toggle());
    try std.testing.expect(panels.shown(.right));
    try std.testing.expect(panels.panel_maxed(false));
    // Settings open takes the center: panel_maxed is false while settings is open.
    try std.testing.expect(!panels.panel_maxed(true));

    // panel_toggle while maxed restores the usual layout first without hiding the sidebar.
    _ = panels.panel_toggle(.left, false);
    try std.testing.expect(!panels.maxed);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(panels.shown(.right));
}

// reference: src/gui/app_layout.odin:1165 (draw_debug and frames_text formatting)
test "frame layout: frames_text, tiles_text, dot and draw_debug" {
    var stats: DebugStats = .{
        .tiles_dirty = 3,
        .tiles_total = 12,
        .frame_ms = 4.2,
        .build_ms = 1.5,
        .items = 42,
        .measured = 10,
        .drawn = 8,
        .cache_enabled = false,
        .wakeups = 9,
    };
    stats.frames.set(.input, 1);
    stats.frames.set(.ymir, 2);
    stats.frames.set(.timer, 3);
    stats.frames.set(.motion, 4);
    stats.frames.set(.resize, 5);
    stats.frames.set(.other, 6);

    var fbuf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "frames: input 1  agent 2  timer 3  motion 4  resize 5  other 6   (wakeups 9)",
        frames_text(&stats, &fbuf),
    );
    var tbuf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "tiles 3/12   4.2 ms   build 1.5 ms   items 42 (measured 10, drawn 8)   [cache off]",
        tiles_text(&stats, &tbuf),
    );

    const gpa = std.testing.allocator;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 800, .height = 600 }, 1));
    defer t.deinit();
    var harness = struct {
        stats: *const DebugStats,
        pub fn run(self: *@This(), c: *Context) Error!void {
            try draw_debug(c, self.stats);
        }
    }{ .stats = &stats };
    _ = try t.settle(ctx, &harness);
    try std.testing.expect(ctx.find_tag("debug_overlay") != null);
}
