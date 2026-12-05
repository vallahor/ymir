//! A card anchored to an element from the last layout. The caller owns its open flag.

const std = @import("std");
const context = @import("context.zig");
const elements = @import("elements.zig");
const id_file = @import("id.zig");
const layer = @import("layer.zig");
const metrics = @import("metrics.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Side = enum { below, above, right, left };
pub const CloseCause = enum { escape, outside_press, focus_lost, hover_left, programmatic };
pub const Result = struct {
    card: ?Id = null,
    closed: ?CloseCause = null,
    opened: bool = false,
};

/// A card anchored to a box, chained: `Popover.new().side(.above).tag("card")`, then
/// `begin(ctx, @src(), anchor, &open)`; if the result has a card, its elements, then
/// `Popover.end(ctx)`. `hover_card()` opens and closes it on hover. `element` puts it in a
/// view tree.
pub const Popover = struct {
    options: Options = .{},
    /// Non-null: a hover card with these delays.
    hover: ?HoverDelays = null,

    pub const HoverDelays = struct {
        open_ms: u32 = 500,
        close_ms: u32 = 250,
    };

    pub fn new() Popover {
        return .{};
    }

    pub fn key(popover: Popover, value: id_file.Key) Popover {
        var next = popover;
        next.options.key = value;
        return next;
    }

    pub fn tag(popover: Popover, value: []const u8) Popover {
        var next = popover;
        next.options.tag = value;
        return next;
    }

    pub fn disabled(popover: Popover, value: bool) Popover {
        var next = popover;
        next.options.disabled = value;
        return next;
    }

    pub fn tab_index(popover: Popover, value: u16) Popover {
        var next = popover;
        next.options.tab_index = value;
        return next;
    }

    pub fn side(popover: Popover, value: Side) Popover {
        var next = popover;
        next.options.side = value;
        return next;
    }

    /// In frame units. Null: 12 lines wide (28 cells).
    pub fn width(popover: Popover, value: ?f32) Popover {
        var next = popover;
        next.options.width = value;
        return next;
    }

    /// In frame units. Null: 5 lines tall.
    pub fn height(popover: Popover, value: ?f32) Popover {
        var next = popover;
        next.options.height = value;
        return next;
    }

    pub fn close_on_escape(popover: Popover, value: bool) Popover {
        var next = popover;
        next.options.close_on_escape = value;
        return next;
    }

    pub fn close_on_outside_press(popover: Popover, value: bool) Popover {
        var next = popover;
        next.options.close_on_outside_press = value;
        return next;
    }

    /// Open after the pointer rests on the anchor; close after it leaves the anchor and card.
    pub fn hover_card(popover: Popover, delays: HoverDelays) Popover {
        var next = popover;
        next.hover = delays;
        return next;
    }

    /// `anchor` is the id of a box or control. If `card` is non-null, call `end`.
    /// Call even when closed to get the result of a caller's close and to restore focus.
    pub fn begin(
        popover: Popover,
        ctx: *Context,
        src: SourceLocation,
        anchor: Id,
        open: *bool,
    ) Error!Result {
        const id = try ctx.make_id(src, popover.options.key);
        const state = try ctx.state(State, id, 0, .{});
        if (popover.hover) |delays| {
            return hover_begin(ctx, src, anchor, open, popover.options, delays, id, state);
        }
        return place(ctx, src, anchor, open, popover.options, id, state, false);
    }

    pub fn end(ctx: *Context) void {
        layer.Overlay.end(ctx);
    }

    /// The popover as a view element named `name`, opened by `trigger_el`. Its children are
    /// the card's body.
    pub fn element(
        popover: Popover,
        name: []const u8,
        open: *bool,
        trigger_el: elements.Element,
    ) elements.Element {
        const window = elements.active_window();
        const open_ref = window.add_ref(open) orelse return .none;
        const index = window.alloc_slot(Slot, .{
            .open_ref = open_ref,
            .trigger = trigger_el,
            .popover = popover,
        }) orelse return .none;
        return elements.widget(.{ .lower = lower, .data = index }).id(name);
    }

    const Slot = struct {
        open_ref: elements.ViewIndex,
        trigger: elements.Element,
        popover: Popover,
    };

    fn lower(
        ctx: *Context,
        window: *elements.Window,
        id: Id,
        node: elements.Element,
    ) Error!void {
        const meta = window.meta_of(node);
        const data = window.get_slot(Slot, window.widget_of(node).data);
        const open = window.ref_of(bool, data.open_ref);
        const anchor = if (data.trigger != .none) try window.lower(data.trigger) else id;
        var popover = data.popover.key(.{ .number = @backingInt(id) });
        if (meta.tag.len > 0) popover.options.tag = meta.tag;
        popover.options.disabled = popover.options.disabled or meta.disabled;
        const res = try popover.begin(ctx, @src(), anchor, open);
        if (res.card != null) {
            defer end(ctx);
            var child_el = window.first_child(node);
            while (child_el != .none) : (child_el = window.next_of(child_el)) {
                _ = try window.lower(child_el);
            }
        }
        if (res.closed != null and meta.close != .none) {
            try window.queue(meta.close, .{ .closed = null });
        }
    }
};

const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    side: Side = .below,
    /// In frame units. Null: 12 lines wide (28 cells), 5 lines tall.
    width: ?f32 = null,
    height: ?f32 = null,
    close_on_escape: bool = true,
    close_on_outside_press: bool = true,
};

const State = struct {
    card: Id = .none,
    deadline_ms: ?u64 = null,
    opening: bool = false,
    muted: bool = false,
    layer: layer.Layer = .menu,
    opener: Id = .none,
};

/// Update `open` after the pointer rests on the anchor, or leaves both the anchor and card.
fn hover_begin(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    options: Options,
    delays: Popover.HoverDelays,
    id: Id,
    state: *State,
) Error!Result {
    if (options.disabled or !ctx.support_hover) {
        state.deadline_ms = null;
        return finish(ctx, src, state, .programmatic);
    }
    const over_anchor = if (ctx.target_of(anchor)) |target| ctx.hovered(target) else false;
    const over_card = if (state.card != .none and open.*) blk: {
        var target = ctx.target_of(state.card) orelse break :blk false;
        target.layer = state.layer;
        break :blk ctx.hovered(target);
    } else false;
    const hovering = ctx.window_focused and (over_anchor or over_card);
    if (!hovering) state.muted = false;
    const desired = hovering and !state.muted;
    if (desired != open.*) {
        if (state.opening != desired) state.deadline_ms = null;
        state.opening = desired;
        const delay = if (desired) delays.open_ms else delays.close_ms;
        const deadline = state.deadline_ms orelse ctx.now_ms +| delay;
        state.deadline_ms = deadline;
        if (ctx.now_ms >= deadline) {
            open.* = desired;
            state.deadline_ms = null;
            if (!desired) return finish(ctx, src, state, .hover_left);
        } else ctx.wake_at(deadline, src);
    } else state.deadline_ms = null;
    const result = try place(ctx, src, anchor, open, options, id, state, true);
    if (result.closed) |cause| {
        state.deadline_ms = null;
        state.muted = cause == .escape or cause == .outside_press;
    }
    return result;
}

fn place(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    options: Options,
    id: Id,
    state: *State,
    hover: bool,
) Error!Result {
    if (!open.* or options.disabled) return finish(ctx, src, state, .programmatic);
    const anchor_box = ctx.box_of(anchor) orelse {
        ctx.refresh(src);
        return finish(ctx, src, state, .programmatic);
    };
    const opened = state.card == .none;
    if (!opened) {
        if (dismiss(ctx, src, state, anchor_box, options, hover)) |cause| {
            open.* = false;
            return finish(ctx, src, state, cause);
        }
    }
    const frame = ctx.metrics.size;
    const width = options.width orelse
        if (ctx.metrics.unit == .pixel) 12 * ctx.metrics.line else 28;
    const height = options.height orelse 5 * ctx.metrics.line;
    assert(std.math.isFinite(width) and width > 0);
    assert(std.math.isFinite(height) and height > 0);
    if (frame.width <= 0 or frame.height <= 0) return .{};
    const size: metrics.Size = .{
        .width = @min(width, frame.width),
        .height = @min(height, frame.height),
    };
    state.layer = popup_layer(ctx);
    const card = try layer.Overlay.new()
        .layer(state.layer)
        .origin(position(frame, anchor_box, size, options.side))
        .shadow(true)
        .card(.{
            .key = .{ .number = @backingInt(id) },
            .tag = options.tag,
            .semantic = .group,
            .direction = .column,
            .width = .{ .fixed = size.width },
            .height = .{ .fixed = size.height },
            .padding = .menu_hover_inset,
            .gap = .sm,
            .fill = .raised,
            .border = .thin,
            .radius = .card,
            .clip_x = true,
            .clip_y = true,
        })
        .begin(ctx, @src());
    errdefer layer.Overlay.end(ctx);
    if (!hover) _ = try ctx.tab_stop(card, .field, options.tab_index);
    if (opened) {
        state.opener = if (hover) ctx.focus else anchor;
        if (!hover) ctx.focus = card;
        ctx.refresh(src);
    }
    state.card = card;
    return .{ .card = card, .opened = opened };
}

fn finish(ctx: *Context, src: SourceLocation, state: *State, cause: CloseCause) Result {
    if (state.card == .none) return .{};
    if (ctx.focus == state.card or (ctx.focus != .none and !ctx.ids.contains(ctx.focus))) {
        ctx.focus = state.opener;
    }
    state.card = .none;
    state.opener = .none;
    ctx.refresh(src);
    return .{ .closed = cause };
}

fn dismiss(
    ctx: *Context,
    src: SourceLocation,
    state: *const State,
    anchor: metrics.Rect,
    options: Options,
    hover: bool,
) ?CloseCause {
    const card = ctx.box_of(state.card);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key| {
                if (hover and !has_focus(ctx, state.card, card) and !anchor.contains(ctx.pointer)) {
                    continue;
                }
                if (!options.close_on_escape or key.code != .escape) continue;
                if (!key.mods.is_none()) continue;
                ctx.handle(event, src);
                return .escape;
            },
            .mouse => |mouse| {
                if (!options.close_on_outside_press or mouse.action != .press) continue;
                if (anchor.contains(mouse.position)) continue;
                if (card) |bounds| {
                    if (bounds.contains(mouse.position)) continue;
                }
                if (!hover) ctx.drop_presses(src);
                return .outside_press;
            },
            .focus_lost => return .focus_lost,
            else => {},
        }
    }
    return null;
}

fn has_focus(ctx: *const Context, id: Id, card: ?metrics.Rect) bool {
    if (ctx.focus == id) return true;
    if (ctx.focus == .none) return false;
    const focused = ctx.box_of(ctx.focus) orelse return false;
    return if (card) |rect| rect.contains(focused.center()) else false;
}

/// The next existing layer over a modal is the tooltip priority. Use it to keep an anchored
/// card interactive there; the modal scrim would otherwise occlude its pointer targets.
pub fn popup_layer(ctx: *const Context) layer.Layer {
    return if (ctx.layer.z() >= layer.Layer.modal.z()) .tooltip else .menu;
}

/// Place a known-size card at a box. Flip when the other side fits, then clamp to the frame.
pub fn position(
    frame: metrics.Size,
    anchor: metrics.Rect,
    size: metrics.Size,
    side: Side,
) metrics.Point {
    const vertical = side == .below or side == .above;
    const forward = side == .below or side == .right;
    const start = if (vertical) anchor.y else anchor.x;
    const end = start + if (vertical) anchor.height else anchor.width;
    const card = if (vertical) size.height else size.width;
    const extent = if (vertical) frame.height else frame.width;
    const before = start - card;
    const after = end;
    const wanted = if (forward) after else before;
    const other = if (forward) before else after;
    const max = @max(0, extent - card);
    const along = if ((wanted < 0 or wanted > max) and other >= 0 and other <= max)
        other
    else
        std.math.clamp(wanted, 0, max);
    const x = std.math.clamp(anchor.x, 0, @max(0, frame.width - size.width));
    const y = std.math.clamp(anchor.y, 0, @max(0, frame.height - size.height));
    return .{ .x = if (vertical) x else along, .y = if (vertical) along else y };
}
