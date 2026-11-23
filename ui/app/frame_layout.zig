//! The frame's regions and the rules that place them: the title strip over the whole width,
//! then the sidebar, the center and the right pane, each a card on the canvas with a gap
//! around it. A narrow frame hides the right pane first, then the sidebar; a toggle shows a
//! side the width hides for the moment, else it flips the saved choice. The later screens draw
//! into the regions; this file only sizes and opens them.

const std = @import("std");
const ymui = @import("ymui");

const Context = ymui.Context;
const Metrics = ymui.Metrics;
const assert = std.debug.assert;

pub const Error = ymui.context.Error;

/// A side card that a toggle shows or hides.
pub const Side = enum(u8) { left, right };

/// The regions of the frame. Their test tags are their names.
pub const Region = enum(u8) { title, sidebar, center, right };

/// The line height of the pixel metrics at the ui scale 1: the metrics give the scale by it.
const PIXEL_LINE: f32 = 20;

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
    /// The right pane's width and its limits.
    right: f32,
    right_min: f32,
    right_max: f32,
    /// The title strip's inner space at its left and its right edge.
    title_pad_left: f32,
    title_pad_right: f32,
    /// The height of a breadcrumb part and of the toggles' pill.
    chip: f32,
    /// The width of a toggle button in the pill.
    toggle: f32,
    /// A breadcrumb part's width beyond its text, its widest, and the separator's width.
    crumb_extra: f32,
    crumb_max: f32,
    crumb_separator: f32,

    /// The sizes in logical pixels at the ui scale 1.
    const PIXELS: Sizes = .{
        .title = 30,
        .gap = 2,
        .sidebar = 256,
        .sidebar_min = 208,
        .center_min = 640,
        .center_narrow = 420,
        .center_keep = 300,
        .right = 540,
        .right_min = 360,
        .right_max = 800,
        .title_pad_left = 8,
        .title_pad_right = 3,
        .chip = 24,
        .toggle = 20,
        .crumb_extra = 2 + 2 * 4,
        .crumb_max = 320,
        .crumb_separator = 12 + 2 * 4,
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
        .right_max = 100,
        .title_pad_left = 1,
        .title_pad_right = 1,
        .chip = 1,
        .toggle = 1,
        .crumb_extra = 2,
        .crumb_max = 40,
        .crumb_separator = 3,
    };

    pub fn of(frame_metrics: *const Metrics) Sizes {
        var sizes = switch (frame_metrics.unit) {
            .cell => CELLS,
            .pixel => scaled(frame_metrics.line / PIXEL_LINE),
        };
        sizes.gap = @floatFromInt(frame_metrics.space(.xs));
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

    grab_width: f32 = 0,

    /// The GUI has a six-point grip centered on each gap. Cells keep fixed-width panels.
    pub fn splitters(panels: *Panels, ctx: *Context, sizes: *Sizes, enabled: bool) Error!void {
        if (ctx.metrics.unit != .pixel) return;
        const scale = ctx.metrics.line / PIXEL_LINE;
        const window = ctx.metrics.size;
        if (!enabled) return;
        const live = widths(sizes.*, panels, window.width);
        for (std.enums.values(Side)) |side| {
            const current = if (side == .left) live.sidebar else live.right;
            if (current <= 0 or live.center <= 0) continue;
            const id = try ctx.make_id(@src(), .{ .number = @backingInt(side) });
            const edge = if (side == .left)
                current + 1.5 * sizes.gap
            else
                window.width - current - 1.5 * sizes.gap;
            const target: ymui.context.Target = .{ .id = id, .box = .{
                .x = edge - 3 * scale,
                .width = 6 * scale,
                .y = sizes.title + sizes.gap,
                .height = @max(0, window.height - sizes.title - sizes.gap),
            } };
            const captured = ctx.capture == id;
            _ = ymui.drag.source(ctx, @src(), target, .splitter, .horizontal);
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
    /// sidebar when the center would beside it alone.
    pub fn fit(panels: *Panels, sizes: Sizes, width: f32) void {
        const left_room = sizes.sidebar_min + sizes.center_narrow + 4 * sizes.gap;
        panels.narrow.set(.left, !panels.hidden.get(.left) and width < left_room);
        const side = if (panels.shown(.left)) sizes.sidebar_min else 0;
        const right_room = side + sizes.right_min + sizes.center_narrow + 5 * sizes.gap;
        panels.narrow.set(.right, !panels.hidden.get(.right) and width < right_room);
        for (std.enums.values(Side)) |each| {
            if (!panels.narrow.get(each)) panels.forced.set(each, false);
        }
    }

    pub fn shown(panels: *const Panels, side: Side) bool {
        if (panels.hidden.get(side)) return false;
        if (panels.narrow.get(side)) return panels.forced.get(side);
        return true;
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
        assert(panels.shown(side) != before);
    }
};

/// The widths of the cards in a frame; 0: the card does not show.
pub const Widths = struct {
    sidebar: f32 = 0,
    center: f32 = 0,
    right: f32 = 0,
};

/// The cards' widths in a frame of `width`: the sidebar gives way so that the center keeps
/// `center_min` and `center_keep` beside the right pane; the right pane stays between its
/// limits and leaves the center `center_keep`.
pub fn widths(sizes: Sizes, panels: *const Panels, width: f32) Widths {
    const gap = sizes.gap;
    const area = @max(0, width - 2 * gap);
    const show_right = panels.shown(.right);
    var result: Widths = .{};
    var body_x = gap;
    var body_width = area;
    if (panels.shown(.left)) {
        const keep = sizes.center_keep + if (show_right) sizes.right_min else 0;
        const side_max = @max(0, @min(width - sizes.center_min, area - 2 * gap - keep));
        const side_min = @min(sizes.sidebar_min, side_max);
        result.sidebar = std.math.clamp(sizes.sidebar, side_min, side_max);
        body_x += result.sidebar + gap;
        body_width = @max(0, body_width - result.sidebar - gap);
    }
    result.center = body_width;
    if (show_right) {
        const right_edge = body_x + body_width;
        const wanted = std.math.clamp(sizes.right, sizes.right_min, sizes.right_max);
        const low = @max(right_edge - sizes.right_max - gap, body_x + sizes.center_keep);
        const high = @max(low, right_edge - sizes.right_min - gap);
        const start = std.math.clamp(right_edge - wanted - gap, low, high);
        result.right = @max(0, right_edge - gap - start);
        result.center = @max(0, start - body_x);
    }
    return result;
}

/// Opens the frame: a column on the canvas with the gap around it. `frame_end` closes it.
pub fn frame_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    _ = try ymui.column_begin(ctx, src, .{
        .tag = "app",
        .width = .grow,
        .height = .grow,
        .padding = .xs,
        .fill = .background,
    });
}

pub fn frame_end(ctx: *Context) void {
    ymui.column_end(ctx);
}

/// Opens the row of the cards under the title strip. `cards_end` closes it.
pub fn cards_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    _ = try ymui.row_begin(ctx, src, .{
        .tag = "cards",
        .width = .grow,
        .height = .grow,
        .gap = .xs,
    });
}

pub fn cards_end(ctx: *Context) void {
    ymui.row_end(ctx);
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
    var options: ymui.element.BoxOptions = .{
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
    };
    _ = try ymui.box_begin(ctx, src, options);
}

/// The painted body starts below the tab strip, or just below the title for the sidebar.
pub fn body_begin(ctx: *Context, src: std.lang.SourceLocation) Error!void {
    try pane_body_begin(ctx, src, true);
}

pub fn pane_body_begin(ctx: *Context, src: std.lang.SourceLocation, top_edge: bool) Error!void {
    _ = try ymui.column_begin(ctx, src, .{
        .width = .grow,
        .height = .grow,
        .fill = if (ctx.metrics.unit == .pixel) ctx.options.theme.panel_fill else .surface,
        .radius = .card,
        // Pane outlines are optional. Do not move the tab strip or the body contents.
        .border = if (ctx.options.theme.rgba(.pane_border).a != 0) .thin else .none,
        .border_color = .pane_border,
        .border_sides = .{ .top = top_edge },
        .overlay_border = true,
    });
}

pub fn card_end(ctx: *Context) void {
    ymui.box_end(ctx);
}

test "frame layout: a narrow frame hides the right pane first, then the sidebar" {
    const sizes = Sizes.PIXELS;
    var panels: Panels = .{};
    panels.fit(sizes, 1400);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(panels.shown(.right));
    // The right pane needs 208 + 360 + 420 + 5 gaps beside the narrowest sidebar.
    panels.fit(sizes, 997);
    try std.testing.expect(panels.shown(.left));
    try std.testing.expect(!panels.shown(.right));
    panels.fit(sizes, 998);
    try std.testing.expect(panels.shown(.right));
    // The sidebar needs 208 + 420 + 4 gaps.
    panels.fit(sizes, 635);
    try std.testing.expect(!panels.shown(.left));
    try std.testing.expect(!panels.shown(.right));
    panels.fit(sizes, 636);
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
    try std.testing.expectEqual(1400 - 4 * 2 - 256 - 540, wide.center);
    panels.fit(sizes, 820);
    const narrow = widths(sizes, &panels, 820);
    // The sidebar gives way to keep the center 640 wide.
    try std.testing.expectEqual(820 - 640, narrow.sidebar);
    try std.testing.expectEqual(0, narrow.right);
    try std.testing.expectEqual(820 - 3 * 2 - 180, narrow.center);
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
