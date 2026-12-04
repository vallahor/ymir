//! Tab: one tab of a tab strip. A box as high as the strip row; inside it, below a small top
//! space, the pill: pad, the role icon, the pin, the icon, the label, the × and half a pad. The
//! hover fill is the pill, so it holds the icon, the label and the ×. The active tab fills its
//! box down to the strip bottom, its bottom corners square and joined to the pane below. Every
//! tab strip of the app draws its tabs here: the center strip, the dock strips, the panel strip,
//! the terminal tabs and the image tabs.
//! reference: src/gui/app_tabs.odin:262-330 (tab_strip_tab): pad, icon, label, ×, half a pad.

const Tab = @This();

const std = @import("std");
const command = @import("../command.zig");
const components = @import("../components.zig");
const context = @import("../context.zig");
const drag_file = @import("../drag.zig");
const element = @import("../element.zig");
const elements = @import("../elements.zig");
const id_file = @import("../id.zig");
const metrics = @import("../metrics.zig");
const Gap = @import("gap.zig");
const IconButton = @import("icon_button.zig");

const assert = std.debug.assert;
const ColorToken = command.ColorToken;
const Context = context.Context;
const Element = elements.Element;
const Error = context.Error;
const Icon = command.Icon;
const Id = id_file.Id;
const div = elements.div;

/// The tab's id, for the caller's drag, drop and menu.
id: Id,
/// The input of the whole tab box, read before it opens.
hit: element.Interaction,
/// True when the × took a click this frame.
closed: bool,
/// The open tab box; `end` closes it.
box: elements.Tree,
/// The axis a drag moves the tab on; null: a click selects it and it does not drag.
drag: ?drag_file.Axis,

/// The sizes of a tab, in the unit of the frame's metrics.
pub const Sizes = struct {
    /// The tab box, as high as the strip row.
    height: f32,
    /// The space before the first part of the pill; half of it after the ×.
    pad: f32,
    /// The space between the parts of the pill.
    gap: f32,
    /// The side of the × button.
    close: f32,
    /// The space above the pill and the pill's height.
    hover_top: f32,
    hover_height: f32,

    pub const PIXELS: Sizes = .{
        .height = 30,
        .pad = 10,
        .gap = 7,
        .close = 14,
        .hover_top = 2,
        .hover_height = 25,
    };

    pub const CELLS: Sizes = .{
        .height = 1,
        .pad = 1,
        .gap = 1,
        .close = 1,
        .hover_top = 0,
        .hover_height = 1,
    };

    /// The pixel sizes are for a line of this height; a taller line scales them.
    pub const PIXEL_LINE: f32 = 20;

    pub fn of(frame_metrics: *const metrics.Metrics) Sizes {
        return switch (frame_metrics.unit) {
            .cell => CELLS,
            .pixel => scaled(frame_metrics.line / PIXEL_LINE),
        };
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

pub const Options = struct {
    id: Id,
    tag: []const u8,
    label: []const u8,
    active: bool,
    /// The small icon before the label (a panel's kind); none: no icon.
    icon: Icon = .none,
    /// A role icon before everything (a supervisor's diamond) and its color; none: no icon.
    role_icon: Icon = .none,
    role_color: ColorToken = .muted,
    /// A pin icon after the role icon.
    pinned: bool = false,
    /// An accent line under the pill, at the strip bottom.
    underlined: bool = false,
    /// The tag of the × that closes the tab; empty: no ×.
    close_tag: []const u8 = "",
    /// How the active tab's square bottom meets the pane: the strip's first tab lies flush
    /// with the pane's left edge, the others curve into it.
    join: command.BottomJoin = .curved,
    /// The axis a drag moves the tab on; null: a click selects it and it does not drag.
    drag: ?drag_file.Axis = null,
    /// The Tab key stops on the tab (a panel tab that leads back from a detail).
    tab_stop: bool = false,
};

pub const Action = enum { none, select, close };

/// The theme draws the notebook outline: its `tab_outline` color has alpha.
pub fn outline(ctx: *const Context) bool {
    return ctx.metrics.unit == .pixel and ctx.options.theme.rgba(.tab_outline).a != 0;
}

/// The width of a tab with an icon and a × but no label: what a label leaves to the rest.
pub fn chrome(sizes: Sizes) f32 {
    // The icon is no wider than the × button.
    return sizes.pad + sizes.close + 2 * sizes.gap + sizes.close + sizes.pad / 2 + sizes.gap;
}

/// Opens the tab and draws its pill. The caller may add a floating part (a menu), then calls
/// `end`. The hit box stays the full height, even when its fill is the shorter hover pill.
pub fn begin(ctx: *Context, options: Options) Error!Tab {
    assert(options.tag.len > 0);
    const sizes: Sizes = .of(&ctx.metrics);
    const id = options.id;
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (options.tab_stop) .stop else null,
        .click = false,
    });
    const lined = options.active and outline(ctx);
    const pixels = ctx.metrics.unit == .pixel;
    var box_tree = elements.open(ctx);
    const box = try box_tree.begin_free(ctx, div().with_id(id).tag(options.tag).flex_col()
        .h(.{ .fixed = sizes.height })
        .bg(if (!options.active) .none else if (pixels) .tab_active else .surface)
        .rounded(if (lined) .none else .round).square_bottom()
        .join(if (!options.active or lined) .none else options.join)
        .border(if (lined) .hairline else .none).border_color(.tab_outline)
        .border_sides(.{ .bottom = false }).overlay_border());
    if (lined) try opening(ctx);
    var tree = elements.open(ctx);
    defer tree.close();
    try tree.lower(ctx, div().h(.{ .fixed = sizes.hover_top }));
    const ink: ColorToken = if (options.active) .text else .muted;
    const close = options.close_tag.len > 0;
    var pill = try tree.begin(ctx, div().flex_row().h(.{ .fixed = sizes.hover_height })
        .bg(if (!options.active and hit.hovered) .hover else .none).rounded(.inner).items_center()
        .child(Gap.w(sizes.pad))
        .child(icon_of(options.role_icon, options.role_color, .normal))
        .child(Gap.w(if (options.role_icon != .none) sizes.gap else 0))
        .child(icon_of(if (options.pinned) .oct_pin else .none, .muted, .normal))
        .child(Gap.w(if (options.pinned) sizes.gap else 0))
        .child(icon_of(options.icon, ink, .small))
        .child(Gap.w(if (options.icon != .none) sizes.gap else 0))
        .child(elements.text(options.label).text_role(.small).text_color(ink)
            .whitespace_nowrap())
        .child(Gap.w(if (close) sizes.gap else 0)));
    const closed = close and try IconButton.button(ctx, @src(), .close, .{
        .tag = options.close_tag,
        .shape = .fixed,
        .side = sizes.close,
        .tab = false,
    });
    try pill.lower(ctx, Gap.w(if (close) sizes.pad / 2 else sizes.pad));
    pill.end(ctx);
    if (options.underlined) {
        const thickness: f32 = @floatFromInt(ctx.metrics.border(.thin));
        const above = sizes.height - sizes.hover_top - sizes.hover_height - thickness;
        try tree.lower(ctx, div().h(.{ .fixed = above }));
        try tree.lower(ctx, div().tag("active_tab_line").w(.grow).h(.{ .fixed = thickness })
            .bg(.accent));
    }
    return .{ .id = id, .hit = hit, .closed = closed, .box = box, .drag = options.drag };
}

/// Closes the tab box. The close comes first, so its events do not also select the tab.
pub fn end(tab: *const Tab, ctx: *Context) Action {
    tab.box.end(ctx);
    if (tab.closed) return .close;
    const target = tab.hit.target orelse return .none;
    const selected = if (tab.drag) |axis|
        drag_file.source(ctx, @src(), target, .tab, axis)
    else
        element.clicked(ctx, @src(), target);
    return if (selected) .select else .none;
}

/// A tab's icon; none for no icon.
fn icon_of(icon: Icon, ink: ColorToken, size: command.IconSize) Element {
    if (icon == .none) return .none;
    return components.Icon.new(icon).icon_size(size).text_color(ink);
}

/// Opens the active tab at the bottom. Clay paints a border after the children, so the strip
/// line lies over the tab; a floating box paints after it. Its fill covers the line between
/// the two sides, and its own side borders keep the corners where the sides meet the line.
fn opening(ctx: *Context) Error!void {
    const id = try ctx.make_id(@src(), .none);
    var declaration = element.box_declaration(ctx, .{
        .width = .grow,
        .height = .{ .fixed = 1 / ctx.metrics.density },
        .fill = .tab_active,
        .border = .hairline,
        .border_color = .tab_outline,
        .border_sides = .{ .top = false, .bottom = false },
        .overlay_border = true,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .attach_points = .{ .element = .left_bottom, .parent = .left_bottom },
        .pointer_capture_mode = .passthrough,
        .z_index = ctx.layer.z(),
    };
    try ctx.open(id, declaration, .{
        .color = .tab_active,
        .border = .hairline,
        .border_color = .tab_outline,
    });
    ctx.close();
}
