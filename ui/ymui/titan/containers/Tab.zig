//! Tab: one tab of a tab strip. A box as high as the strip row; inside it, below a small top
//! space, the pill: pad, the role icon, the pin, the icon, the label, the × and half a pad. The
//! hover fill is the pill, so it holds the icon, the label and the ×. The active tab fills its
//! box down to the strip bottom, its bottom corners square and joined to the pane below. Every
//! tab strip of the app draws its tabs here: the center strip, the dock strips, the panel strip,
//! the terminal tabs and the image tabs.

const std = @import("std");
const command = @import("ymui").command;
const components = @import("../components.zig");
const context = @import("ymui").context;
const drag_file = @import("ymui").drag;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const Gap = @import("../controls/gap.zig");
const IconButton = @import("../controls/icon_button.zig");

const assert = std.debug.assert;
const ColorToken = command.ColorToken;
const Context = context.Context;
const Element = elements.Element;
const Error = context.Error;
const Icon = command.Icon;
const Id = id_file.Id;
const Window = elements.Window;
const div = elements.div;

const STATE_ACTION: u32 = 1;
const RecordedAction = struct {
    frame: u64 = std.math.maxInt(u64),
    action: Action = .none,
};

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
    active: bool = false,
    /// The small icon before the label (a panel's kind); none: no icon.
    icon: Icon = .none,
    /// Optional file-type icon before the label; overrides `icon` when non-null.
    file_icon: ?command.FileIcon = null,
    /// A role icon before everything (a orchestrator's diamond) and its color; none: no icon.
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

/// Builds one tab element. Chain `.with_id` / `.id` / `.key` / `.at`, `.tag`, `.selected`,
/// `.icon`, `.on_click`, `.on_close` and `.child`.
pub fn new(label: []const u8, options: Options) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(Options, options) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index }).label(label);
}

/// The action recorded for `id` in the current frame (`elements.open` / `Tree` callers).
pub fn action(ctx: *const Context, id: Id) Action {
    const entry = ctx.store.peek(RecordedAction, .{ .id = id, .slot = STATE_ACTION }) orelse
        return .none;
    return if (entry.frame == ctx.frame_index) entry.action else .none;
}

/// The theme draws the notebook outline: its `tab_outline` color has alpha.
pub fn outline(ctx: *const Context) bool {
    return ctx.metrics.unit == .pixel and ctx.options.theme.rgba(.tab_outline).a != 0;
}

/// The width of a tab with an icon and a × but no label: what a label leaves to the rest.
pub fn chrome(sizes: Sizes) f32 {
    // The icon is no wider than the × button.
    return sizes.pad + sizes.close + 2 * sizes.gap + sizes.close + sizes.pad / 2 + sizes.gap;
}

fn lower(ctx: *Context, window: *Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    const options = window.get_slot(Options, window.widget_of(node).data).*;
    const active = options.active or meta.selected;
    const icon = if (meta.icon != .none) meta.icon else options.icon;
    const sizes: Sizes = .of(&ctx.metrics);
    const hit = try element.interact(ctx, @src(), id, .{
        .tab = if (options.tab_stop) .stop else null,
        .click = false,
    });
    const lined = active and outline(ctx);
    const pixels = ctx.metrics.unit == .pixel;
    var tree = elements.open(ctx);
    defer tree.close();
    var box = try tree.begin(ctx, div().with_id(id).tag(meta.tag).flex_col()
        .h(.{ .fixed = sizes.height })
        .bg(if (!active) .none else if (pixels) .tab_active else .surface)
        .rounded(if (lined) .none else .round).square_bottom()
        .join(if (!active or lined) .none else options.join)
        .border(if (lined) .hairline else .none).border_color(.tab_outline)
        .border_sides(.{ .bottom = false }).overlay_border());
    const closed = blk: {
        errdefer box.end(ctx);
        if (lined) try opening(ctx);
        try box.lower(ctx, div().h(.{ .fixed = sizes.hover_top }));
        const ink: ColorToken = if (active) .text else .muted;
        const close = options.close_tag.len > 0;
        const has_icon = options.file_icon != null or icon != .none;
        const tab_icon = if (options.file_icon) |file_icon|
            components.Icon.file(file_icon).icon_size(.small).text_color(ink)
        else
            icon_of(icon, ink, .small);
        var pill = try box.begin(ctx, div().flex_row().h(.{ .fixed = sizes.hover_height })
            .bg(if (!active and hit.hovered) .hover else .none).rounded(.inner).items_center()
            .child(Gap.w(sizes.pad))
            .child(icon_of(options.role_icon, options.role_color, .normal))
            .child(Gap.w(if (options.role_icon != .none) sizes.gap else 0))
            .child(icon_of(if (options.pinned) .oct_pin else .none, .muted, .normal))
            .child(Gap.w(if (options.pinned) sizes.gap else 0))
            .child(tab_icon)
            .child(Gap.w(if (has_icon) sizes.gap else 0))
            .child(elements.text(meta.label).text_role(.small).text_color(ink)
                .whitespace_nowrap())
            .child(Gap.w(if (close) sizes.gap else 0)));
        const close_clicked = pill_blk: {
            errdefer pill.end(ctx);
            const clicked = close and try IconButton.button(ctx, @src(), .close, .{
                .tag = options.close_tag,
                .accessible_label = "Close tab",
                .shape = .fixed,
                .side = sizes.close,
                .tab = false,
            });
            try pill.lower(ctx, Gap.w(if (close) sizes.pad / 2 else sizes.pad));
            break :pill_blk clicked;
        };
        pill.end(ctx);
        if (options.underlined) {
            const thickness: f32 = @floatFromInt(ctx.metrics.border(.thin));
            const above = sizes.height - sizes.hover_top - sizes.hover_height - thickness;
            try box.lower(ctx, div().h(.{ .fixed = above }));
            try box.lower(ctx, div().tag("active_tab_line").w(.grow).h(.{ .fixed = thickness })
                .bg(.accent));
        }
        var child = window.first_child(node);
        while (child != .none) : (child = window.next_of(child)) {
            try box.lower(ctx, child);
        }
        break :blk close_clicked;
    };
    box.end(ctx);

    // The close comes first, so its events do not also select the tab.
    const act: Action = act_blk: {
        if (closed) break :act_blk .close;
        const target = hit.target orelse break :act_blk .none;
        const selected = if (options.drag) |axis|
            drag_file.source(ctx, @src(), target, .tab, axis)
        else
            element.clicked(ctx, @src(), target);
        break :act_blk if (selected) .select else .none;
    };
    if (act != .none) {
        const entry = try ctx.store.get(
            RecordedAction,
            .{ .id = id, .slot = STATE_ACTION },
            .{},
        );
        entry.* = .{ .frame = ctx.frame_index, .action = act };
        switch (act) {
            .none => {},
            .select => if (meta.click != .none) try window.queue(meta.click, .{ .click = .{} }),
            .close => if (meta.close != .none) try window.queue(meta.close, .{ .closed = null }),
        }
    }
}

/// A tab's icon; none for no icon.
fn icon_of(icon: Icon, ink: ColorToken, size: command.IconSize) Element {
    if (icon == .none) return .none;
    return components.Icon.new(icon).icon_size(size).text_color(ink);
}

/// Opens the active tab at the bottom. Levi paints a border after the children, so the strip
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
