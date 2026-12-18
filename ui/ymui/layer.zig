//! Deferred layers: a toast, a menu or a modal is declared next to its opener, where its state
//! lives, and draws after the page, in the order of the layers' priority (Levi floats it with
//! the layer's z). Its box occludes the layers under it from the next frame: nothing there
//! takes hover, clicks or the wheel. A modal is a trap for Tab and can have a backdrop that
//! covers the whole frame.

const std = @import("std");
const layout_types = @import("layout_types.zig");
const context = @import("context.zig");
const metrics = @import("metrics.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

/// The layers from the page up. A higher layer draws later and occludes the lower ones.
pub const Layer = enum(u8) {
    page,
    /// Notifications: over the page, under the menus that a user opened.
    toast,
    /// Menus, dropdowns and popovers.
    menu,
    /// Modal cards: over the menus.
    modal,
    /// Over everything.
    tooltip,
    drag_preview,

    pub fn z(layer: Layer) i16 {
        return switch (layer) {
            .page => 0,
            .toast => 5,
            .menu => 10,
            .modal => 20,
            .tooltip => 30,
            .drag_preview => 40,
        };
    }
};

/// Where a layer's card goes: on the frame (the first five), or next to its opener (the box
/// open around `Overlay.begin`).
pub const Placement = enum(u8) {
    center,
    top,
    bottom,
    top_right,
    bottom_right,
    below,
    below_right,
    above,
    parent_bottom,
};

/// A layer's card, chained: `Overlay.new().placement(.below).card(.{ ... }).begin(ctx, @src())`,
/// then the card's elements, then `Overlay.end(ctx)`. `begin` returns the card's id.
pub const Overlay = struct {
    /// The settings. A caller that places the card from measured boxes may set
    /// `spec.origin` and `spec.card` after the chain.
    spec: Spec = .{},

    pub fn new() Overlay {
        return .{};
    }

    /// The priority; the default is `.menu`.
    pub fn layer(overlay: Overlay, value: Layer) Overlay {
        var next = overlay;
        next.spec.layer = value;
        return next;
    }

    pub fn placement(overlay: Overlay, value: Placement) Overlay {
        var next = overlay;
        next.spec.placement = value;
        return next;
    }

    /// A dim box over the whole frame under the card; it occludes the whole page.
    pub fn backdrop(overlay: Overlay) Overlay {
        var next = overlay;
        next.spec.backdrop = true;
        return next;
    }

    /// Absolute origin of a floating card, for popovers tied to a text caret.
    pub fn origin(overlay: Overlay, value: ?metrics.Point) Overlay {
        var next = overlay;
        next.spec.origin = value;
        return next;
    }

    pub fn occlusion(overlay: Overlay, value: context.Occlusion) Overlay {
        var next = overlay;
        next.spec.occlusion = value;
        return next;
    }

    pub fn shadow(overlay: Overlay, value: bool) Overlay {
        var next = overlay;
        next.spec.shadow = value;
        return next;
    }

    pub fn trap(overlay: Overlay, value: bool) Overlay {
        var next = overlay;
        next.spec.trap = value;
        return next;
    }

    /// The card: its key, tag, direction, padding and look.
    pub fn card(overlay: Overlay, value: element.BoxOptions) Overlay {
        var next = overlay;
        next.spec.card = value;
        return next;
    }

    /// Opens the layer; the elements until `end` are in its card. Returns the card's id.
    pub fn begin(overlay: Overlay, ctx: *Context, src: SourceLocation) Error!Id {
        var spec = overlay.spec;
        if (spec.layer == .menu) ctx.menu_open_now = true;
        if (spec.layer == .menu and ctx.layer == .modal) spec.layer = .tooltip;
        return open_layer(ctx, src, spec);
    }

    pub fn end(ctx: *Context) void {
        ctx.layer_pop();
    }
};

pub const Spec = struct {
    layer: Layer = .menu,
    placement: Placement = .below,
    /// A dim box over the whole frame under the card; it occludes the whole page.
    backdrop: bool = false,
    /// Absolute origin of a floating card, for popovers tied to a text caret.
    origin: ?@import("metrics.zig").Point = null,
    occlusion: context.Occlusion = .block,
    /// Null selects a shadow for menu and modal cards.
    shadow: ?bool = null,
    /// Tab stays in the layer; null: a modal traps, the others do not.
    trap: ?bool = null,
    /// The card: its key, tag, direction, padding and look.
    card: element.BoxOptions = .{
        .direction = .column,
        .padding = .menu_hover_inset,
        .fill = .raised,
        .border = .thin,
        .border_color = .border_focus,
        .radius = .card,
    },
};

fn attach_points(placement: Placement) layout_types.FloatingAttachPoints {
    return switch (placement) {
        .center => .{ .element = .center_center, .parent = .center_center },
        .top => .{ .element = .center_top, .parent = .center_top },
        .bottom, .parent_bottom => .{ .element = .center_bottom, .parent = .center_bottom },
        .top_right => .{ .element = .right_top, .parent = .right_top },
        .bottom_right => .{ .element = .right_bottom, .parent = .right_bottom },
        .below => .{ .element = .left_top, .parent = .left_bottom },
        .below_right => .{ .element = .right_top, .parent = .right_bottom },
        .above => .{ .element = .left_bottom, .parent = .left_top },
    };
}

fn on_frame(placement: Placement) bool {
    return switch (placement) {
        .center, .top, .bottom, .top_right, .bottom_right => true,
        .below, .below_right, .above, .parent_bottom => false,
    };
}

/// Prefer the requested edge. Flip if the other edge fits, else keep the nearest
/// position that shows the whole card. Work in layout units, before rounding.
fn anchor_offset(
    placement: Placement,
    parent: metrics.Rect,
    card: metrics.Size,
    window: metrics.Size,
) layout_types.Vector2 {
    const x = if (placement == .below_right) parent.x + parent.width - card.width else parent.x;
    const above = parent.y - card.height;
    const below = parent.y + parent.height;
    const prefer_up = placement == .above;
    const wanted = if (prefer_up) above else below;
    const other = if (prefer_up) below else above;
    const y = if ((wanted < 0 or wanted + card.height > window.height) and
        other >= 0 and other + card.height <= window.height) other else wanted;
    return .{
        .x = std.math.clamp(x, 0, @max(0, window.width - card.width)) - x,
        .y = std.math.clamp(y, 0, @max(0, window.height - card.height)) - wanted,
    };
}

pub const Anchor = struct {
    id: Id,
    placement: Placement,
    offset: layout_types.Vector2,

    /// A resized or moved opener may change the best offset after Levi solves this frame.
    pub fn settle(anchor: Anchor, ctx: *Context, card: metrics.Rect) void {
        const parent = ctx.box_of(anchor.id) orelse return;
        const size: metrics.Size = .{ .width = card.width, .height = card.height };
        const next = anchor_offset(anchor.placement, parent, size, ctx.metrics.size);
        if (@abs(next.x - anchor.offset.x) > 0.01 or @abs(next.y - anchor.offset.y) > 0.01) {
            ctx.refresh(@src());
        }
    }
};

fn cap_axis(axis: *layout_types.SizingAxis, extent: f32) void {
    switch (axis.type) {
        .percent => {}, // Relative to the opener.
        .fit, .grow, .fixed => {
            const range = &axis.size.min_max;
            range.min = @min(range.min, extent);
            range.max = if (range.max > 0) @min(range.max, extent) else extent;
        },
    }
}

fn open_layer(ctx: *Context, src: SourceLocation, options: Spec) Error!Id {
    if (options.backdrop) assert(on_frame(options.placement));
    const shadow = options.shadow orelse
        (options.card.popup_shadow or options.layer == .menu or options.layer == .modal);
    const trap = options.trap orelse (options.layer == .modal);
    var floating: layout_types.FloatingElementConfig = .{
        .z_index = options.layer.z(),
        .attach_points = if (options.backdrop) .{} else attach_points(options.placement),
        .attach_to = if (on_frame(options.placement)) .root else .parent,
    };
    if (options.origin) |point| {
        assert(!options.backdrop);
        floating.attach_to = .root;
        floating.attach_points = .{ .element = .left_top, .parent = .left_top };
        floating.offset = .{ .x = point.x, .y = point.y };
    }
    if (!options.backdrop) {
        const id = try ctx.make_id(src, options.card.key);
        var declaration = element.box_declaration(ctx, options.card);
        declaration.floating = floating;
        // A caret origin is already in window coordinates, not relative to the opener.
        const anchored = options.origin == null and switch (options.placement) {
            .above, .below, .below_right => ctx.scope.items.len != 0,
            else => false,
        };
        const parent_id: Id = if (anchored) ctx.scope.items[ctx.scope.items.len - 1] else .none;
        if (anchored) {
            const window = ctx.metrics.size;
            cap_axis(&declaration.layout.sizing.width, window.width);
            cap_axis(&declaration.layout.sizing.height, window.height);
            const parent = ctx.box_of(parent_id);
            const prior = ctx.box_of(id);
            if (parent) |anchor| {
                const size: metrics.Size = .{
                    .width = @min(window.width, switch (options.card.width) {
                        .fixed => |w| w,
                        else => if (prior) |r| r.width else 0,
                    }),
                    .height = @min(window.height, switch (options.card.height) {
                        .fixed => |h| h,
                        else => if (prior) |r| r.height else 0,
                    }),
                };
                declaration.floating.offset = anchor_offset(
                    options.placement,
                    anchor,
                    size,
                    window,
                );
            }
            // A fit-sized popup first needs its Levi measure. Settle on its corrected edge.
            if (prior == null or parent == null) ctx.refresh(@src());
        }
        const tag = try ctx.add_tag(id, options.card.tag);
        const label = try ctx.add_text(options.card.accessible_label);
        try ctx.open(id, declaration, card_data(options.card, tag, shadow, label));
        errdefer ctx.close();
        try ctx.layer_push(options.layer, id, 1, trap, options.occlusion);
        if (anchored) ctx.layer_ids.items[ctx.layer_ids.items.len - 1].anchor = .{
            .id = parent_id,
            .placement = options.placement,
            .offset = declaration.floating.offset,
        };
        return id;
    }
    const size = ctx.metrics.size;
    const backdrop_options: element.BoxOptions = .{
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
        .fill = .scrim,
        .align_x = switch (options.placement) {
            .top_right, .bottom_right => .end,
            else => .center,
        },
        .align_y = switch (options.placement) {
            .top, .top_right => .start,
            .bottom, .bottom_right => .end,
            else => .center,
        },
    };
    const backdrop = try ctx.make_id(src, .{ .text = "backdrop" });
    var declaration = element.box_declaration(ctx, backdrop_options);
    declaration.floating = floating;
    try ctx.open(backdrop, declaration, .{ .color = .scrim });
    errdefer ctx.close();
    const id = try ctx.make_id(src, options.card.key);
    const tag = try ctx.add_tag(id, options.card.tag);
    const card = element.box_declaration(ctx, options.card);
    const label = try ctx.add_text(options.card.accessible_label);
    try ctx.open(id, card, card_data(options.card, tag, shadow, label));
    errdefer ctx.close();
    try ctx.layer_push(options.layer, backdrop, 2, trap, options.occlusion);
    return id;
}

fn card_data(
    options: element.BoxOptions,
    tag: @import("event.zig").Span,
    shadow: bool,
    label: @import("event.zig").Span,
) @import("command.zig").UserData {
    return .{
        .popup_shadow = shadow,
        .color = options.fill,
        .border_color = options.border_color,
        .border_override = options.border_override,
        .border = options.border,
        .radius = options.radius,
        .tag = tag,
        .semantic = options.semantic,
        .states = options.states,
        .label = label,
    };
}
