//! A card anchored to an element from the last layout. The caller owns its open flag.

const std = @import("std");
const context = @import("context.zig");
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

pub const PopoverOptions = struct {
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

pub const HoverCardOptions = struct {
    card: PopoverOptions = .{},
    open_delay_ms: u32 = 500,
    close_delay_ms: u32 = 250,
};

const State = struct {
    card: Id = .none,
    deadline_ms: ?u64 = null,
    opening: bool = false,
    muted: bool = false,
    layer: layer.Layer = .menu,
    opener: Id = .none,
};

/// `anchor` is the id of a box or control. If `card` is non-null, call `popover_end`.
/// Call even when closed to get the result of a caller's close and to restore focus.
pub fn popover_begin(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    options: PopoverOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    return begin(ctx, src, anchor, open, options, id, state, false);
}

/// Update `open` after the pointer rests on the anchor, or leaves both the anchor and card.
pub fn hover_card_begin(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    options: HoverCardOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.card.key);
    const state = try ctx.state(State, id, 0, .{});
    if (options.card.disabled or !ctx.support_hover) {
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
        const delay = if (desired) options.open_delay_ms else options.close_delay_ms;
        const deadline = state.deadline_ms orelse ctx.now_ms +| delay;
        state.deadline_ms = deadline;
        if (ctx.now_ms >= deadline) {
            open.* = desired;
            state.deadline_ms = null;
            if (!desired) return finish(ctx, src, state, .hover_left);
        } else ctx.wake_at(deadline, src);
    } else state.deadline_ms = null;
    const result = try begin(ctx, src, anchor, open, options.card, id, state, true);
    if (result.closed) |cause| {
        state.deadline_ms = null;
        state.muted = cause == .escape or cause == .outside_press;
    }
    return result;
}

fn begin(
    ctx: *Context,
    src: SourceLocation,
    anchor: Id,
    open: *bool,
    options: PopoverOptions,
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
    const card = try layer.layer_begin(ctx, @src(), .{
        .layer = state.layer,
        .origin = position(frame, anchor_box, size, options.side),
        .shadow = true,
        .card = .{
            .key = .{ .number = @backingInt(id) },
            .tag = options.tag,
            .semantic = .group,
            .direction = .column,
            .width = .{ .fixed = size.width },
            .height = .{ .fixed = size.height },
            .padding = .sm,
            .gap = .sm,
            .fill = .raised,
            .border = .thin,
            .radius = .card,
            .clip_x = true,
            .clip_y = true,
        },
    });
    errdefer layer.layer_end(ctx);
    if (!hover) _ = try ctx.tab_stop(card, .field, options.tab_index);
    if (opened) {
        state.opener = if (hover) ctx.focus else anchor;
        if (!hover) ctx.focus = card;
        ctx.refresh(src);
    }
    state.card = card;
    return .{ .card = card, .opened = opened };
}

pub fn popover_end(ctx: *Context) void {
    layer.layer_end(ctx);
}

pub const hover_card_end = popover_end;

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
    options: PopoverOptions,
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
