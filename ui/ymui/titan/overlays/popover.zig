//! A card anchored to a trigger rect, built on the chained element API.
//! Supports outside press and Escape dismissal (`dismiss_outside`), Tab trapping and focus return
//! (`trap`), edge flipping (`below`/`above`, `right`/`left`, `start`/`end`), and hover cards.

const std = @import("std");
const context = @import("ymui").context;
const element_file = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const layer = @import("ymui").layer;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;
pub const Popover = @This();

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Side = enum(u8) { below, above, right, left };
pub const Align = enum(u8) { start, end };
pub const CloseCause = enum(u8) { escape, outside_press, focus_lost, hover_left, programmatic };
pub const HoverDelays = struct {
    open_ms: u32 = 500,
    close_ms: u32 = 250,
};

pub const Result = struct {
    card: ?Id = null,
    closed: ?CloseCause = null,
    opened: bool = false,
    tree: elements.Tree = .{ .outer = false },
    state_id: Id = .none,
    anchor: Id = .none,
    hover: bool = false,
    tab_index: u16 = 0,
    stops_start: u32 = 0,
    uses_dismiss_outside: bool = false,
    close_on_escape: bool = true,
    close_on_outside_press: bool = true,
    body_open: bool = false,

    /// Closes the card element opened by `begin`, completes focus handling, and records any
    /// dismissal for the immediate redo frame.
    pub fn end(result: Result, ctx: *Context) void {
        const card_id = result.card orelse return;
        const state = ctx.state(State, result.state_id, 0, .{}) catch unreachable;
        if (result.body_open) {
            ctx.close();
            ctx.close();
        }
        if (!result.hover) {
            finalize_focus(ctx, state, card_id, result.stops_start);
        }
        result.tree.end(ctx);
        const cause = detect_dismiss(
            ctx,
            @src(),
            card_id,
            result.anchor,
            result.hover,
            result.uses_dismiss_outside,
            result.close_on_escape,
            result.close_on_outside_press,
        );
        if (cause) |reason| {
            state.pending_close = reason;
            ctx.redo_frame(@src());
        }
    }
};

options: Options = .{},
/// Non-null: a hover card with these open/close delays.
hover: ?HoverDelays = null,

const Options = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    side: Side = .below,
    align_to: Align = .start,
    /// In frame units. Null: 12 lines wide (28 cells).
    width: ?f32 = null,
    /// In frame units. Null: 5 lines tall.
    height: ?f32 = null,
    close_on_escape: bool = true,
    close_on_outside_press: bool = true,
    scrollable: bool = false,
};

const State = struct {
    card: Id = .none,
    deadline_ms: ?u64 = null,
    opening: bool = false,
    muted: bool = false,
    layer: layer.Layer = .menu,
    opener: Id = .none,
    pending_close: ?CloseCause = null,
    scroll_y: f32 = 0,
    scroll_rem: f32 = 0,
    vbar_grab: f32 = 0,
    /// The Tab stop of the popover that had the focus in the last frame.
    inner_focus: Id = .none,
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

pub fn align_to(popover: Popover, value: Align) Popover {
    var next = popover;
    next.options.align_to = value;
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

/// Enable vertical overflow scrolling with a scrollbar inside the popover body.
pub fn scrollable(popover: Popover, value: bool) Popover {
    var next = popover;
    next.options.scrollable = value;
    return next;
}

/// Open after the pointer rests on the anchor; close after it leaves the anchor and card.
pub fn hover_card(popover: Popover, delays: HoverDelays) Popover {
    var next = popover;
    next.hover = delays;
    return next;
}

/// `anchor` is the id of a box or control. If `result.card` is non-null, call `result.end(ctx)`.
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
    if (state.pending_close) |cause| {
        state.pending_close = null;
        open.* = false;
        if (popover.hover != null) {
            state.deadline_ms = null;
            state.muted = cause == .escape or cause == .outside_press;
        }
        return finish(ctx, src, state, cause);
    }
    if (popover.hover) |delays| {
        return hover_begin(ctx, src, anchor, open, popover.options, delays, id, state);
    }
    return place(ctx, src, anchor, open, popover.options, id, state, false);
}

/// The popover as a view element named `name`, anchored to `trigger_el`. Its children are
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

    const state_id = try ctx.make_id(@src(), popover.options.key);
    const state = try ctx.state(State, state_id, 0, .{});
    const res = if (popover.hover) |delays|
        try hover_begin(ctx, @src(), anchor, open, popover.options, delays, state_id, state)
    else
        try place(ctx, @src(), anchor, open, popover.options, state_id, state, false);

    if (res.card) |card_id| {
        var child_el = window.first_child(node);
        while (child_el != .none) : (child_el = window.next_of(child_el)) {
            _ = try window.lower(child_el);
        }
        if (res.body_open) {
            ctx.close();
            ctx.close();
        }
        if (!res.hover) {
            finalize_focus(ctx, state, card_id, res.stops_start);
        }
        res.tree.end(ctx);
        const cause = detect_dismiss(
            ctx,
            @src(),
            card_id,
            anchor,
            res.hover,
            res.uses_dismiss_outside,
            res.close_on_escape,
            res.close_on_outside_press,
        );
        if (cause) |reason| {
            open.* = false;
            if (res.hover) {
                state.deadline_ms = null;
                state.muted = reason == .escape or reason == .outside_press;
            }
            if (focus_in_popover(ctx, state.card, res.stops_start)) {
                ctx.focus = state.opener;
            }
            state.card = .none;
            state.opener = .none;
            if (meta.close != .none) try window.queue(meta.close, .{ .closed = null });
            ctx.redo_frame(@src());
        }
        return;
    }
    if (res.closed != null and meta.close != .none) {
        try window.queue(meta.close, .{ .closed = null });
    }
}

/// Update `open` after the pointer rests on the anchor, or leaves both the anchor and card.
fn hover_begin(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    options: Options,
    delays: HoverDelays,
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
        const deadline = state.deadline_ms orelse (ctx.now_ms +| delay);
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
    if (!opened and has_focus_lost(ctx)) {
        open.* = false;
        return finish(ctx, src, state, .focus_lost);
    }
    const frame = ctx.metrics.size;
    const card_w = options.width orelse
        if (ctx.metrics.unit == .pixel) 12 * ctx.metrics.line else 28;
    const card_h = options.height orelse (5 * ctx.metrics.line);
    assert(std.math.isFinite(card_w) and card_w > 0);
    assert(std.math.isFinite(card_h) and card_h > 0);
    if (frame.width <= 0 or frame.height <= 0) return .{};
    const size: metrics.Size = .{
        .width = @min(card_w, frame.width),
        .height = @min(card_h, frame.height),
    };
    const origin = position_aligned(frame, anchor_box, size, options.side, options.align_to);
    state.layer = popup_layer(ctx);
    const uses_dismiss_outside = !opened and !hover and
        options.close_on_escape and options.close_on_outside_press;

    const stops_start: u32 = @intCast(ctx.tabs.stops.items.len);
    var outer = elements.open(ctx);
    var card_el = elements.div()
        .key(@backingInt(id))
        .anchored()
        .left(origin.x)
        .top(origin.y)
        .layer(state.layer)
        .popup_shadow()
        .semantic(.group)
        .flex_col()
        .w(.{ .fixed = size.width })
        .h(.{ .fixed = size.height })
        .p(.menu_hover_inset)
        .gap(.sm)
        .bg(.raised)
        .border_1()
        .rounded(.card)
        .overflow_hidden();
    if (options.tag.len > 0) card_el = card_el.tag(options.tag);
    if (!hover) card_el = card_el.trap();
    if (uses_dismiss_outside) card_el = card_el.dismiss_outside();

    const card_tree = try outer.begin_free(ctx, card_el);
    errdefer card_tree.end(ctx);
    const card = card_tree.id;
    if (!hover) _ = try ctx.tab_stop(card, .field, options.tab_index);
    if (opened) {
        state.opener = if (hover) ctx.focus else anchor;
        if (!hover) ctx.focus = card;
        ctx.refresh(src);
    }
    if (options.scrollable) {
        const pad: f32 = @floatFromInt(ctx.metrics.space(.menu_hover_inset));
        const border: f32 = @floatFromInt(ctx.metrics.border(.thin));
        const body_max_h = @max(ctx.metrics.line, size.height - 2 * (pad + border));
        try open_popover_body(ctx, src, card, state, body_max_h);
    }
    state.card = card;
    return .{
        .card = card,
        .opened = opened,
        .tree = card_tree,
        .state_id = id,
        .anchor = anchor,
        .hover = hover,
        .tab_index = options.tab_index,
        .stops_start = stops_start,
        .uses_dismiss_outside = uses_dismiss_outside,
        .close_on_escape = options.close_on_escape,
        .close_on_outside_press = options.close_on_outside_press,
        .body_open = options.scrollable,
    };
}

const BODY_CLIP_SRC = body_clip_src();
const BODY_CONTENT_SRC = body_content_src();
const BODY_VBAR_SRC = body_vbar_src();

fn body_clip_src() SourceLocation {
    return @src();
}

fn body_content_src() SourceLocation {
    return @src();
}

fn body_vbar_src() SourceLocation {
    return @src();
}

fn open_popover_body(
    ctx: *Context,
    src: SourceLocation,
    card: Id,
    state: *State,
    max_height: f32,
) Error!void {
    const clip_id = try ctx.make_id(BODY_CLIP_SRC, .none);
    const content_id = id_file.make(clip_id, BODY_CONTENT_SRC, .none);
    const bar_id = id_file.make(clip_id, BODY_VBAR_SRC, .none);
    const outer_box = ctx.box_of(clip_id);
    const inner_box = ctx.box_of(content_id);
    if (outer_box == null or inner_box == null) ctx.refresh(src);
    const view_height = if (outer_box) |box| box.height else 0;
    const content_height = if (inner_box) |box| box.height else 0;
    const limit: f32 = @max(0, content_height - view_height);
    var vbar: scroll.VerticalBar = .{
        .offset = state.scroll_y,
        .view_height = view_height,
        .content_height = content_height,
    };
    if (outer_box) |box| {
        if (scroll.VerticalBar.drag(&state.vbar_grab, ctx, bar_id, box, &vbar)) {
            state.scroll_y = vbar.offset;
            state.scroll_rem = 0;
        }
    }
    state.scroll_y = std.math.clamp(state.scroll_y, 0, limit);
    if (limit > 0.5) {
        if (ctx.target_of(clip_id)) |target| {
            for (ctx.frame_events()) |*event| {
                if (event.handled) continue;
                switch (event.data) {
                    .wheel => |wheel| {
                        if (ctx.match(event, target, @src()) != .yes) continue;
                        const down, _ = scroll.wheel_axes(wheel);
                        if (down == 0 or !std.math.isFinite(down)) continue;
                        if (ctx.wheel_claimed_by_child(event, clip_id, down, 0)) continue;
                        if (!scroll.wheel_offset(
                            ctx.metrics,
                            &state.scroll_y,
                            &state.scroll_rem,
                            down,
                            limit,
                        )) continue;
                        ctx.latch_wheel(clip_id, wheel.position);
                        ctx.handle(event, @src());
                    },
                    .key => |key_ev| {
                        if (ctx.focus != card or !key_ev.mods.is_none()) continue;
                        const step = ctx.metrics.line;
                        const next: f32 = switch (key_ev.code) {
                            .up => state.scroll_y - step,
                            .down => state.scroll_y + step,
                            .page_up => state.scroll_y - view_height,
                            .page_down => state.scroll_y + view_height,
                            .home => 0,
                            .end => limit,
                            else => continue,
                        };
                        state.scroll_y = std.math.clamp(next, 0, limit);
                        state.scroll_rem = 0;
                        ctx.handle(event, @src());
                    },
                    else => {},
                }
            }
        }
    } else {
        state.scroll_y = 0;
        state.scroll_rem = 0;
    }
    state.scroll_y = std.math.clamp(state.scroll_y, 0, limit);
    vbar.offset = state.scroll_y;

    var outer = element_file.box_declaration(ctx, .{
        .direction = .column,
        .width = .grow,
        .height = .fit,
        .height_max = max_height,
        .clip_y = true,
    });
    outer.clip.child_offset = .{ .x = 0, .y = -state.scroll_y };
    if (ctx.metrics.unit == .pixel and vbar.needs_scrollbar()) {
        outer.layout.padding.right +|= scroll.VerticalBar.gutter_px(ctx);
    }
    try ctx.open(clip_id, outer, .{});
    if (limit > 0.5) {
        ctx.record_scroll(.{
            .id = clip_id,
            .wheel_id = clip_id,
            .can_up = state.scroll_y > 0,
            .can_down = state.scroll_y < limit,
        });
        if (outer_box) |box| {
            const draw_id = try ctx.make_id(BODY_VBAR_SRC, .none);
            try scroll.VerticalBar.draw(ctx, draw_id, "popover_vbar", box, vbar);
        }
    }
    try element_file.box_open(ctx, try ctx.make_id(BODY_CONTENT_SRC, .none), .{
        .direction = .column,
        .width = .grow,
        .height = .fit,
        .gap = .sm,
    });
}

/// Keeps the card stop only when no child stop exists; moves focus to the first child on open.
/// Focus on the card itself moves to its first child stop, also when the children come later.
/// Focus on a child that is gone (the last item, a Retry button) returns to the card.
fn finalize_focus(ctx: *Context, state: *State, card_id: Id, stops_start: u32) void {
    // A press on the card that no element in it took: the focus stays where it is.
    const before = ctx.focus;
    if (ctx.target_of(card_id)) |target| {
        if (ctx.take_focus(target)) ctx.focus = before;
    }
    if (ctx.focus != .none and ctx.focus == state.inner_focus and !ctx.ids.contains(ctx.focus)) {
        ctx.focus = card_id;
        ctx.refresh(@src());
    }
    if (ctx.tabs.stops.items.len > stops_start + 1) {
        assert(ctx.tabs.stops.items[stops_start].id == card_id);
        _ = ctx.tabs.stops.orderedRemove(stops_start);
        if (ctx.focus == card_id) ctx.focus = ctx.tabs.stops.items[stops_start].id;
    }
    state.inner_focus = .none;
    for (ctx.tabs.stops.items[stops_start..]) |stop| {
        if (stop.id == ctx.focus) state.inner_focus = stop.id;
    }
}

fn focus_in_popover(ctx: *const Context, card_id: Id, stops_start: u32) bool {
    if (ctx.focus == .none) return false;
    if (ctx.focus == card_id or !ctx.ids.contains(ctx.focus)) return true;
    const stops = ctx.tabs.stops.items;
    if (stops_start <= stops.len) {
        for (stops[stops_start..]) |stop| {
            if (stop.id == ctx.focus) return true;
        }
    }
    return false;
}

fn finish(ctx: *Context, src: SourceLocation, state: *State, cause: CloseCause) Result {
    if (state.card == .none) return .{};
    if (ctx.focus == state.card or (ctx.focus != .none and !ctx.ids.contains(ctx.focus))) {
        ctx.focus = state.opener;
    }
    state.card = .none;
    state.opener = .none;
    state.scroll_y = 0;
    state.scroll_rem = 0;
    state.vbar_grab = 0;
    ctx.refresh(src);
    return .{ .closed = cause };
}

fn has_focus_lost(ctx: *Context) bool {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |event| {
        if (!event.handled and event.data == .focus_lost) return true;
    }
    return false;
}

fn detect_dismiss(
    ctx: *Context,
    src: SourceLocation,
    card_id: Id,
    anchor: Id,
    hover: bool,
    uses_dismiss_outside: bool,
    allow_escape: bool,
    allow_outside: bool,
) ?CloseCause {
    if (uses_dismiss_outside) {
        return switch (elements.dismiss_cause(ctx, card_id) orelse return null) {
            .escape => .escape,
            .outside_press => .outside_press,
        };
    }
    if (!allow_escape and !allow_outside) return null;
    const card_box = ctx.box_of(card_id);
    const anchor_box = ctx.box_of(anchor);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .key => |key_ev| {
                if (!allow_escape or key_ev.code != .escape or !key_ev.mods.is_none()) continue;
                if (hover and !has_focus(ctx, card_id, card_box) and
                    (anchor_box == null or !ctx.pointer_in(anchor_box.?)))
                {
                    continue;
                }
                ctx.handle(event, src);
                return .escape;
            },
            .mouse => |mouse| {
                if (!allow_outside or mouse.action != .press) continue;
                if (anchor_box) |box| {
                    if (box.contains(mouse.position)) continue;
                }
                if (card_box) |bounds| {
                    if (bounds.contains(mouse.position)) continue;
                } else continue;
                if (!hover) ctx.drop_presses(src);
                return .outside_press;
            },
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
    preferred: Side,
) metrics.Point {
    return position_aligned(frame, anchor, size, preferred, .start);
}

/// Place a known-size card at a box with cross-axis alignment (`start` or `end`).
/// Flips the main side (`below`<->`above`, `right`<->`left`) and cross alignment (`start`<->`end`)
/// when the preferred placement overflows the frame and the opposite fits; otherwise clamps.
pub fn position_aligned(
    frame: metrics.Size,
    anchor: metrics.Rect,
    size: metrics.Size,
    preferred: Side,
    alignment: Align,
) metrics.Point {
    const vertical = preferred == .below or preferred == .above;
    const forward = preferred == .below or preferred == .right;
    const main_start = if (vertical) anchor.y else anchor.x;
    const main_end = main_start + if (vertical) anchor.height else anchor.width;
    const main_card = if (vertical) size.height else size.width;
    const main_extent = if (vertical) frame.height else frame.width;
    const main_max = @max(0, main_extent - main_card);
    const main_wanted = if (forward) main_end else main_start - main_card;
    const main_other = if (forward) main_start - main_card else main_end;
    const along = if ((main_wanted < 0 or main_wanted > main_max) and
        main_other >= 0 and main_other <= main_max)
        main_other
    else
        std.math.clamp(main_wanted, 0, main_max);

    const cross_start = if (vertical) anchor.x else anchor.y;
    const cross_end = cross_start + if (vertical) anchor.width else anchor.height;
    const cross_card = if (vertical) size.width else size.height;
    const cross_extent = if (vertical) frame.width else frame.height;
    const cross_max = @max(0, cross_extent - cross_card);
    const cross_wanted = if (alignment == .start) cross_start else cross_end - cross_card;
    const cross_other = if (alignment == .start) cross_end - cross_card else cross_start;
    const cross = if ((cross_wanted < 0 or cross_wanted > cross_max) and
        cross_other >= 0 and cross_other <= cross_max)
        cross_other
    else
        std.math.clamp(cross_wanted, 0, cross_max);

    return .{
        .x = if (vertical) cross else along,
        .y = if (vertical) along else cross,
    };
}
