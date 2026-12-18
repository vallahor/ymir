//! Resizable edge docks around a center. The layout is a value, independent of the UI context.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const split = @import("split.zig");
const Tabs = @import("../containers/tabs.zig");
const Key = @import("ymui").id.Key;
const Size = @import("ymui").metrics.Size;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Region = enum { center, left, right, bottom };
pub const Edge = enum { left, right, bottom };
pub const PANELS_MAX = Tabs.ITEMS_MAX;

pub const EdgeLayout = struct {
    visible: bool = true,
    /// Share of the available split extent, excluding the divider.
    fraction: f32 = 0.25,
    active: u32 = 0,
};

pub const Layout = struct {
    center: u32 = 0,
    left: EdgeLayout = .{},
    right: EdgeLayout = .{},
    bottom: EdgeLayout = .{ .fraction = 0.3 },

    pub fn set_visible(layout: *Layout, edge: Edge, visible: bool) void {
        layout.edge_layout(edge).visible = visible;
    }

    fn edge_layout(layout: *Layout, edge: Edge) *EdgeLayout {
        return switch (edge) {
            .left => &layout.left,
            .right => &layout.right,
            .bottom => &layout.bottom,
        };
    }
};

pub const Panels = struct {
    center: []const []const u8 = &.{},
    left: []const []const u8 = &.{},
    right: []const []const u8 = &.{},
    bottom: []const []const u8 = &.{},
};

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    width: element.Sizing = .grow,
    height: element.Sizing = .grow,
    variant: Tabs.Variant = .underline,
};

/// Embed the interface in the caller's content. `disabled` applies to its controls too.
pub const Content = struct {
    draw: *const fn (*Content, *Context, Region, u32, bool) Error!void,
};

/// Draw the active panel, if any, in each visible region. An empty edge has no divider.
/// Left and right span the height; bottom shares the remaining width with center.
/// Returns true when the active tab or a fraction changes, including normalization on restore.
/// With a tag, regions use `TAG.REGION`, tabs `TAG.REGION.tabs` and handles `TAG.REGION.divider`.
pub fn dock(
    ctx: *Context,
    src: SourceLocation,
    layout: *Layout,
    panels: Panels,
    content: *Content,
    options: Options,
) Error!bool {
    assert(options.tag.len <= 80);
    const before = layout.*;
    normalize_tab(&layout.center, panels.center);
    normalize_edge(&layout.left, panels.left, 0.25);
    normalize_edge(&layout.right, panels.right, 0.25);
    normalize_edge(&layout.bottom, panels.bottom, 0.3);
    const root = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = options.width,
        .height = options.height,
        .direction = .column,
        .semantic = .group,
        .clip_x = true,
        .clip_y = true,
    });
    defer ctx.close();
    const extent = dock_extent(ctx, root, options);
    const old = try ctx.state(Size, root, 0, .{ .width = -1, .height = -1 });
    if (!std.meta.eql(old.*, extent)) {
        old.* = extent;
        ctx.refresh(src);
    }
    var frame: Draw = .{
        .layout = layout,
        .panels = panels,
        .content = content,
        .opts = options,
        .extent = extent,
    };
    if (layout.left.visible and panels.left.len != 0) {
        var bytes: TagBuffer = undefined;
        const pane = try frame.split_edge(ctx, .left, &bytes);
        defer ctx.close(); // Split root. `split_next` closes the first pane.
        {
            errdefer ctx.close();
            try frame.region(ctx, .left, panels.left, &layout.left.active);
        }
        try split.split_next(ctx, pane);
        defer ctx.close();
        frame.extent.width = remaining_width(ctx, extent.width, pane.thickness, layout.left);
        try frame.right(ctx);
    } else {
        try frame.right(ctx);
    }
    return !std.meta.eql(before, layout.*);
}

fn dock_extent(ctx: *Context, root: @import("ymui").id.Id, options: Options) Size {
    const box = ctx.box_of(root);
    return .{
        .width = switch (options.width) {
            .fixed => |width| width,
            else => if (box) |old| old.width else ctx.metrics.size.width,
        },
        .height = switch (options.height) {
            .fixed => |height| height,
            else => if (box) |old| old.height else ctx.metrics.size.height,
        },
    };
}

fn remaining_width(ctx: *const Context, width: f32, divider: f32, left: EdgeLayout) f32 {
    // Give the right split its current width, not the width from before a left-edge resize.
    // The left split uses equal minima, so it shares any shortfall evenly.
    const available = @max(0, width - divider);
    const cell = ctx.metrics.unit == .cell;
    const compact = ctx.metrics.control_height(.compact);
    const minimum = if (cell) @ceil(compact) else compact;
    const first = if (available < 2 * minimum)
        available * 0.5
    else
        std.math.clamp(left.fraction * available, minimum, available - minimum);
    return @max(0, available - if (cell) @round(first) else first);
}

const Draw = struct {
    layout: *Layout,
    panels: Panels,
    content: *Content,
    opts: Options,
    extent: Size,

    fn right(frame: *Draw, ctx: *Context) Error!void {
        const layout = frame.layout;
        if (layout.right.visible and frame.panels.right.len != 0) {
            var bytes: TagBuffer = undefined;
            const pane = try frame.split_edge(ctx, .right, &bytes);
            defer ctx.close();
            {
                errdefer ctx.close();
                try frame.bottom(ctx);
            }
            try split.split_next(ctx, pane);
            defer ctx.close();
            try frame.region(ctx, .right, frame.panels.right, &layout.right.active);
        } else {
            try frame.bottom(ctx);
        }
    }

    fn bottom(frame: *Draw, ctx: *Context) Error!void {
        const layout = frame.layout;
        if (layout.bottom.visible and frame.panels.bottom.len != 0) {
            var bytes: TagBuffer = undefined;
            const pane = try frame.split_edge(ctx, .bottom, &bytes);
            defer ctx.close();
            {
                errdefer ctx.close();
                try frame.region(ctx, .center, frame.panels.center, &layout.center);
            }
            try split.split_next(ctx, pane);
            defer ctx.close();
            try frame.region(ctx, .bottom, frame.panels.bottom, &layout.bottom.active);
        } else {
            try frame.region(ctx, .center, frame.panels.center, &layout.center);
        }
    }

    fn split_edge(frame: *Draw, ctx: *Context, edge: Edge, bytes: *TagBuffer) Error!split.Frame {
        const layout = frame.layout.edge_layout(edge);
        const first = edge == .left;
        var ratio = if (first) layout.fraction else 1 - layout.fraction;
        // Minima protect a tab-sized part of each pane when there is room for both.
        const minimum = ctx.metrics.control_height(.compact);
        const pane = try split.split_begin(ctx, @src(), &ratio, .{
            .key = .{ .number = @backingInt(edge) },
            .orientation = if (edge == .bottom) .vertical else .horizontal,
            .width = if (edge == .bottom) .grow else .{ .fixed = frame.extent.width },
            .height = if (edge == .bottom) .{ .fixed = frame.extent.height } else .grow,
            .first_min = minimum,
            .second_min = minimum,
            .reset_ratio = switch (edge) {
                .left => 0.25,
                .right => 0.75,
                .bottom => 0.7,
            },
            .divider_tag = tag(bytes, frame.opts.tag, @tagName(edge), ".divider"),
            .disabled = frame.opts.disabled,
            .tab_index = frame.opts.tab_index,
        });
        if (pane.changed) layout.fraction = if (first) ratio else 1 - ratio;
        return pane;
    }

    fn region(
        frame: *Draw,
        ctx: *Context,
        location: Region,
        labels: []const []const u8,
        active: *u32,
    ) Error!void {
        var bytes: TagBuffer = undefined;
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = @backingInt(location) },
            .tag = tag(&bytes, frame.opts.tag, @tagName(location), ""),
            .width = .grow,
            .height = .grow,
            .direction = .column,
            .semantic = .group,
            .fill = if (location == .center) .background else .surface,
            .clip_x = true,
            .clip_y = true,
        });
        defer ctx.close();
        if (labels.len == 0) return;
        _ = try Tabs.new(active, labels)
            .tag(tag(&bytes, frame.opts.tag, @tagName(location), ".tabs"))
            .disabled(frame.opts.disabled)
            .tab_index(frame.opts.tab_index)
            .variant(frame.opts.variant)
            .size(.compact)
            .show(ctx, @src());
        try frame.content.draw(frame.content, ctx, location, active.*, frame.opts.disabled);
    }
};

fn normalize_tab(active: *u32, labels: []const []const u8) void {
    assert(labels.len <= PANELS_MAX);
    if (active.* >= labels.len) active.* = 0;
}

fn normalize_edge(edge: *EdgeLayout, labels: []const []const u8, default: f32) void {
    normalize_tab(&edge.active, labels);
    edge.fraction = if (std.math.isFinite(edge.fraction))
        std.math.clamp(edge.fraction, 0, 1)
    else
        default;
}

const TagBuffer = [104]u8;

fn tag(bytes: *TagBuffer, prefix: []const u8, region: []const u8, suffix: []const u8) []const u8 {
    assert(prefix.len <= 80);
    assert(region.len + suffix.len <= 23);
    if (prefix.len == 0) return "";
    return std.mem.print(bytes, "{s}.{s}{s}", .{ prefix, region, suffix }) catch unreachable;
}
