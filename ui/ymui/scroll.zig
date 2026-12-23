//! A scroll list with a virtual window: the caller gives the count of rows, and draws only the
//! rows of the window that the list answers. Every row has the same height (one text line by
//! default), so the window comes from the offset alone. The offset is in rows and lives in the
//! retained store; the wheel over the list moves it, and `reveal` keeps a row in view (a
//! selection that moves with the keys). After the wheel moved the list, `reveal` waits until
//! its row or the rows in view change: the wheel can take the view away from the row.
//! The list does not move sideways: it returns the sideways wheel over it (a horizontal wheel,
//! a trackpad swipe, or the vertical wheel with Shift) and the caller moves its rows.

const std = @import("std");
const metrics = @import("metrics.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const event_file = @import("event.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

/// The most rows one wheel event moves: a bigger delta (a fast trackpad, a bad value) clamps.
pub const WHEEL_ROWS_MAX: f32 = 1024;

/// The offset and the part of a row that the wheel moved but that made no whole row yet: a
/// pixel renderer and a trackpad give fractional deltas.
const ScrollState = struct {
    offset: u32 = 0,
    remainder: f32 = 0,
    /// Drag anchor along the vertical scrollbar thumb.
    grab: f32 = 0,
    /// The wheel moved the list since `reveal` or `rows` last changed: `reveal` waits.
    wheeled: bool = false,
    /// The `reveal` and the `rows` of the last frame.
    revealed: ?u32 = null,
    /// With row heights: the pixels of the first row above the view.
    top_px: f32 = 0,
    rows: u16 = 0,
};

const VBAR_W: f32 = 12;
const VBAR_THUMB: f32 = 6;
const VBAR_INSET: f32 = 4;
const VBAR_RIGHT_INSET: f32 = 3;
const VBAR_THUMB_MIN: f32 = 24;
const VBAR_GAP: f32 = 4;
const VBAR_SRC = vbar_src();

fn vbar_src() SourceLocation {
    return @src();
}

/// Thin vertical scrollbar for pixel frames. Draws at the right edge of its parent box; views
/// reserve `gutter_width` / `gutter_px` on the right so content never runs under the thumb.
pub const VerticalBar = struct {
    offset: f32 = 0,
    view_height: f32 = 0,
    content_height: f32 = 0,

    /// Integer pixel width reserved on the right for the bar and its gap from content.
    /// Returns 0 in cell frames where no pixel scrollbar is drawn.
    pub fn gutter_px(ctx: *const Context) u16 {
        if (ctx.metrics.unit != .pixel) return 0;
        const scale = ctx.metrics.line / 20;
        return @intFromFloat(@ceil((VBAR_W + VBAR_GAP) * scale));
    }

    /// Logical width reserved on the right for the bar and its gap, matching `gutter_px`.
    /// Returns 0 in cell frames where no pixel scrollbar is drawn.
    pub fn gutter_width(ctx: *const Context) f32 {
        return @floatFromInt(gutter_px(ctx));
    }

    pub fn max_offset(bar: VerticalBar) f32 {
        return @max(0, bar.content_height - bar.view_height);
    }

    pub fn needs_scrollbar(bar: VerticalBar) bool {
        return bar.view_height > 0 and bar.content_height > bar.view_height + 0.5;
    }

    pub fn clamp_offset(bar: *VerticalBar, next: f32) void {
        bar.offset = std.math.clamp(next, 0, bar.max_offset());
    }

    const Track = struct {
        y: f32,
        height: f32,
        thumb: f32,

        fn of(ctx: *const Context, box: metrics.Rect, bar: VerticalBar) Track {
            const scale = ctx.metrics.line / 20;
            const inset = VBAR_INSET * scale;
            const height = @max(0, box.height - 2 * inset);
            return .{
                .y = inset,
                .height = height,
                .thumb = @min(height, @max(
                    height * bar.view_height / bar.content_height,
                    VBAR_THUMB_MIN * scale,
                )),
            };
        }

        fn thumb_y(track: Track, bar: VerticalBar) f32 {
            const ratio = std.math.clamp(bar.offset / bar.max_offset(), 0, 1);
            return track.y + (track.height - track.thumb) * ratio;
        }
    };

    /// Handle left-button drag on the thumb hit box `id`. Returns true when `bar.offset` moved.
    pub fn drag(
        grab: *f32,
        ctx: *Context,
        id: Id,
        box: metrics.Rect,
        bar: *VerticalBar,
    ) bool {
        if (ctx.metrics.unit != .pixel or !bar.needs_scrollbar()) return false;
        const target = ctx.target_of(id) orelse return false;
        const track = Track.of(ctx, box, bar.*);
        const scale = ctx.metrics.line / 20;
        const grab_w = @min(VBAR_W * scale, box.width);
        var track_target = target;
        track_target.box = .{
            .x = box.x + @max(0, box.width - grab_w),
            .y = box.y,
            .width = grab_w,
            .height = box.height,
        };
        const events = ctx.frame_events();
        assert(events.len <= ctx.options.events_max);
        var moved = false;
        for (events) |*event| {
            if (ctx.match(event, track_target, @src()) != .yes) continue;
            const y = switch (event.data) {
                .mouse => |mouse| mouse: {
                    if (mouse.button != .left) continue;
                    switch (mouse.action) {
                        .press => {
                            ctx.capture_set(id);
                            grab.* = if (target.box.contains(mouse.position))
                                mouse.position.y - target.box.y
                            else
                                track.thumb / 2;
                        },
                        .release => {
                            if (ctx.capture != id) continue;
                            ctx.capture_release(id);
                        },
                    }
                    break :mouse mouse.position.y;
                },
                .motion => |motion| if (ctx.capture == id) motion.position.y else continue,
                else => continue,
            };
            ctx.handle(event, @src());
            const thumb_y = y - grab.* - box.y;
            const travel = @max(track.height - track.thumb, 1);
            bar.clamp_offset((thumb_y - track.y) / travel * bar.max_offset());
            ctx.refresh(@src());
            moved = true;
        }
        return moved;
    }

    /// Draw the floating vertical thumb at the right edge of `box` inside the current parent.
    pub fn draw(
        ctx: *Context,
        id: Id,
        tag: []const u8,
        box: metrics.Rect,
        bar: VerticalBar,
    ) Error!void {
        return draw_in(ctx, id, tag, box, 0, box.height, bar);
    }

    /// Draw the vertical thumb at the right edge of `parent_box`, aligned to `track_top..+height`.
    pub fn draw_in(
        ctx: *Context,
        id: Id,
        tag: []const u8,
        parent_box: metrics.Rect,
        track_top: f32,
        track_height: f32,
        bar: VerticalBar,
    ) Error!void {
        if (ctx.metrics.unit != .pixel or !bar.needs_scrollbar()) return;
        if (parent_box.width <= 0 or track_height <= 0) return;
        const held = ctx.capture == id;
        const over = if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
        const lit = held or over;
        const scale = ctx.metrics.line / 20;
        const track_box: metrics.Rect = .{
            .x = parent_box.x,
            .y = parent_box.y + track_top,
            .width = parent_box.width,
            .height = track_height,
        };
        const track = Track.of(ctx, track_box, bar);
        if (track.thumb <= 0) return;
        const y = track_top + track.thumb_y(bar);
        const grab_w = @min(VBAR_W * scale, parent_box.width);
        var grab_decl = element.box_declaration(ctx, .{
            .width = .{ .fixed = grab_w },
            .height = .{ .fixed = track.thumb },
        });
        grab_decl.floating = .{
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .offset = .{ .x = @max(0, parent_box.width - grab_w), .y = y },
        };
        try ctx.open(id, grab_decl, .{ .tag = try ctx.add_tag(id, tag) });
        ctx.close();
        const thumb_id = try ctx.make_id(@src(), .{ .number = @backingInt(id) });
        const color: @import("command.zig").ColorToken = if (lit) .text else .muted;
        const alpha: u8 = if (lit) 220 else 150;
        const thumb_w = @min(VBAR_THUMB * scale, parent_box.width);
        var decl = element.box_declaration(ctx, .{
            .width = .{ .fixed = thumb_w },
            .height = .{ .fixed = track.thumb },
            .fill = color,
            .radius = .pill,
        });
        decl.floating = .{
            .attach_to = .parent,
            .clip_to = .attached_parent,
            .offset = .{
                .x = @max(0, parent_box.width - (VBAR_THUMB + VBAR_RIGHT_INSET) * scale),
                .y = y,
            },
            .pointer_capture_mode = .passthrough,
        };
        var fill = ctx.options.theme.rgba(color);
        fill.a = @intCast(@as(u16, fill.a) * alpha / 255);
        try ctx.open(thumb_id, decl, .{
            .color = color,
            .fill_override = fill,
            .radius = .pill,
            .tag = try ctx.add_tag(thumb_id, "vbar_thumb"),
        });
        ctx.close();
    }
};

/// Save the offset and its wheel/reveal policy as one bookmark. The next layout clamps
/// restored offsets against the current row count and measurements as usual.
pub const ScrollBookmark = struct {
    state: ScrollState,

    pub fn save(ctx: *Context, id: Id) Error!ScrollBookmark {
        return .{ .state = (try ctx.state(ScrollState, id, 0, .{})).* };
    }

    pub fn save_if_present(ctx: *Context, id: Id) Error!?ScrollBookmark {
        if (ctx.store.peek(ScrollState, .{ .id = id, .slot = 0 }) == null) return null;
        return try save(ctx, id);
    }

    pub fn restore(bookmark: ScrollBookmark, ctx: *Context, id: Id) Error!void {
        (try ctx.state(ScrollState, id, 0, .{})).* = bookmark.state;
    }
};

/// The whole rows of a wheel `delta` plus `remainder`; the fraction stays in `remainder`. The
/// delta clamps to `WHEEL_ROWS_MAX`, and a NaN moves nothing.
pub fn wheel_rows(remainder: *f32, delta: f32) i64 {
    assert(@abs(remainder.*) < 1);
    if (std.math.isNan(delta)) return 0;
    const total = remainder.* + std.math.clamp(delta, -WHEEL_ROWS_MAX, WHEEL_ROWS_MAX);
    const whole = @trunc(total);
    remainder.* = total - whole;
    assert(@abs(whole) <= WHEEL_ROWS_MAX + 1);
    return @intFromFloat(whole);
}

/// Snaps a logical scroll offset to the nearest physical pixel at `density`.
/// A non-positive or non-finite density returns `offset` unchanged; non-finite offsets become 0.
pub fn snap_pixel(offset: f32, density: f32) f32 {
    if (!std.math.isFinite(offset)) return 0;
    if (!(density > 0) or !std.math.isFinite(density)) return offset;
    const snapped = @round(offset * density) / density;
    return if (snapped == 0) 0 else snapped;
}

/// Advances a continuous pixel scroll `offset` by `delta` wheel units multiplied by `step`
/// (logical pixels per wheel unit), clamping to `[0, max_offset]`. Extreme deltas clamp to
/// `WHEEL_ROWS_MAX` units and non-finite inputs move nothing. Returns true when `offset` changed.
pub fn wheel_pixels(offset: *f32, delta: f32, step: f32, max_offset: f32) bool {
    if (!std.math.isFinite(delta) or delta == 0) return false;
    if (!std.math.isFinite(step) or step <= 0) return false;
    const limit = @max(@as(f32, 0), if (std.math.isFinite(max_offset)) max_offset else 0);
    const clamped = std.math.clamp(delta, -WHEEL_ROWS_MAX, WHEEL_ROWS_MAX);
    const current = if (std.math.isFinite(offset.*)) offset.* else 0;
    const next = std.math.clamp(current + clamped * step, 0, limit);
    if (next == current) return false;
    offset.* = next;
    return true;
}
/// One wheel step of a view with a pixel offset: continuous in pixels, whole lines in cells.
/// Returns true when the offset moved or the step was kept for the next line.
pub fn wheel_offset(
    m: metrics.Metrics,
    offset: *f32,
    remainder: *f32,
    delta: f32,
    limit: f32,
) bool {
    if (m.unit == .pixel) {
        remainder.* = 0;
        return wheel_pixels(offset, delta, m.line, limit);
    }
    if (!std.math.isFinite(delta) or delta == 0 or limit <= 0) return false;
    if ((delta < 0 and offset.* <= 0) or (delta > 0 and offset.* >= limit)) {
        remainder.* = 0;
        return false;
    }
    const rows: f32 = @floatFromInt(wheel_rows(remainder, delta));
    const next = offset.* + rows * m.line;
    offset.* = std.math.clamp(@round(next), 0, limit);
    if (offset.* != @round(next)) remainder.* = 0;
    return true;
}

/// Scroll axis state supporting continuous pixel offsets in `.pixel` mode (snapped to the
/// nearest physical pixel at draw time) and discrete row/column stepping in `.cell` mode.
pub const Axis = struct {
    offset: f32 = 0,
    remainder: f32 = 0,

    pub fn drawn(axis: Axis, unit: metrics.Unit, density: f32) f32 {
        return switch (unit) {
            .cell => @trunc(if (std.math.isFinite(axis.offset)) axis.offset else 0),
            .pixel => snap_pixel(axis.offset, density),
        };
    }

    pub fn wheel(
        axis: *Axis,
        unit: metrics.Unit,
        delta: f32,
        unit_size: f32,
        max_offset: f32,
    ) bool {
        const limit = @max(@as(f32, 0), if (std.math.isFinite(max_offset)) max_offset else 0);
        return switch (unit) {
            .pixel => {
                axis.remainder = 0;
                return wheel_pixels(&axis.offset, delta, unit_size, limit);
            },
            .cell => {
                if (std.math.isNan(delta) or delta == 0) return false;
                const current: i64 = @intFromFloat(
                    @trunc(std.math.clamp(
                        if (std.math.isFinite(axis.offset)) axis.offset else 0,
                        0,
                        limit,
                    )),
                );
                const max_i: i64 = @intFromFloat(@trunc(limit));
                const moved = wheel_rows(&axis.remainder, delta);
                const next = std.math.clamp(current + moved, 0, max_i);
                if (next != current + moved) axis.remainder = 0;
                const next_f: f32 = @floatFromInt(next);
                if (next_f == axis.offset) return false;
                axis.offset = next_f;
                return true;
            },
        };
    }

    pub fn clamp(axis: *Axis, unit: metrics.Unit, max_offset: f32) void {
        const limit = @max(@as(f32, 0), if (std.math.isFinite(max_offset)) max_offset else 0);
        const current = if (std.math.isFinite(axis.offset)) axis.offset else 0;
        axis.offset = switch (unit) {
            .pixel => std.math.clamp(current, 0, limit),
            .cell => @trunc(std.math.clamp(current, 0, limit)),
        };
    }
};
/// The first row of a list and the pixels of it that are above the view.
pub const Top = struct { row: u32 = 0, px: f32 = 0 };

/// The heights of the rows of a list, for one call.
pub const RowHeights = struct {
    context: *const anyopaque,
    height_of: *const fn (context: *const anyopaque, ctx: *const Context, row: u32) f32,

    /// `from` moved by `delta` pixels, between the start of the list and `end`.
    pub fn moved(h: RowHeights, ctx: *const Context, from: Top, delta: f32, end: Top) Top {
        var top: Top = .{ .row = from.row, .px = from.px + delta };
        while (top.px < 0 and top.row > 0) {
            top.row -= 1;
            top.px += h.height_of(h.context, ctx, top.row);
        }
        top.px = @max(top.px, 0);
        while (top.row < end.row) {
            const height = h.height_of(h.context, ctx, top.row);
            if (top.px < height) return top;
            top.px -= height;
            top.row += 1;
        }
        return .{ .row = end.row, .px = @min(top.px, end.px) };
    }

    /// `top` as a count of rows with a fraction, for the scroll bar.
    pub fn rows(h: RowHeights, ctx: *const Context, top: Top) f32 {
        const whole: f32 = @floatFromInt(top.row);
        if (top.px <= 0) return whole;
        const height = h.height_of(h.context, ctx, top.row);
        return if (height > 0) whole + @min(1, top.px / height) else whole;
    }

    /// The position of a count of rows from the scroll bar: the inverse of `rows`.
    pub fn at_rows(h: RowHeights, ctx: *const Context, count: f32) Top {
        const whole = @floor(@max(0, count));
        const row: u32 = @intFromFloat(whole);
        const part = count - whole;
        if (part <= 0) return .{ .row = row };
        return .{ .row = row, .px = part * h.height_of(h.context, ctx, row) };
    }
};
pub const ScrollListOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    /// The rows in view: the height of the list.
    rows: u16,
    /// The height of a row in the frame's unit; null: one line of the metrics.
    row_height: ?f32 = null,
    width: element.Sizing = .grow,
    gap: metrics.Space = .none,
    /// Scroll so that this row is in view.
    reveal: ?u32 = null,
    force_reveal: bool = false,
    /// For unequal row heights the caller measures the visible span. These are the first
    /// rows of windows that end at the last row and at the reveal row, respectively.
    measured: ?struct {
        last_first: u32,
        reveal_first: u32,
        /// With `heights`: the pixels of row `last_first` above the view at the end.
        last_px: f32 = 0,
        /// The reveal goes to the end of the list, not only to its row.
        reveal_end: bool = false,
        /// The pixels of row `reveal_first` above the view, when the reveal puts it at the top.
        reveal_px: f32 = 0,
    } = null,
    /// The row heights of a measured list: the wheel then moves it by pixels, not by rows.
    heights: ?RowHeights = null,
    /// The element whose box takes the wheel for the list, when the list sits in a wider pane
    /// (side margins, a top pad); none: the list's own box.
    wheel_area: Id = .none,
    /// Outer pane box whose right edge hosts the scrollbar via `scroll_list_draw_vbar`;
    /// none: draw the scrollbar inside the list box itself.
    vbar_area: Id = .none,
    /// Rows to move this frame beside the wheel (a selection dragged past an edge).
    nudge: f32 = 0,
    /// Offset used only when no retained `ScrollState` exists yet for this list.
    initial_offset: u32 = 0,
};

/// The rows to draw: `first` up to `end` (not included).
pub const Window = struct {
    id: Id,
    first: u32,
    end: u32,
    /// The sideways wheel over the list in this frame, in wheel units, positive to the right.
    sideways: f32 = 0,
    /// Rows that the user asked to move in this frame before clamping, negative to the top.
    moved_rows: i64 = 0,
    /// With `heights`: the pixels of row `first` above the view, and the pixels that the wheel
    /// asked to move in this frame, negative to the top.
    top_px: f32 = 0,
    moved_px: f32 = 0,
    vbar: VerticalBar = .{},
};

/// The vertical and the sideways part of a wheel event: with Shift the vertical wheel goes
/// sideways, as a wheel with no horizontal axis does in most programs.
pub fn wheel_axes(wheel: event_file.Wheel) struct { f32, f32 } {
    if (wheel.mods.shift) return .{ 0, wheel.delta.x + wheel.delta.y };
    return .{ wheel.delta.y, wheel.delta.x };
}

/// The offset of a list with `count` rows and `rows` in view, from `offset` moved by `delta`
/// rows and kept so that `reveal` is in view.
pub fn clamp_offset(offset: i64, count: u32, rows: u16, reveal: ?u32) u32 {
    const last: i64 = @max(0, @as(i64, count) - rows);
    var result = std.math.clamp(offset, 0, last);
    if (reveal) |row| {
        assert(row < count);
        if (row < result) result = row;
        if (row >= result + rows) result = @as(i64, row) + 1 - rows;
    }
    return @intCast(result);
}

/// Opens the list; draw the rows of the window, then call `scroll_list_end`.
pub fn scroll_list_begin(ctx: *Context, src: SourceLocation, count: u32, options: ScrollListOptions) Error!Window {
    assert(options.rows > 0);
    const id = try ctx.make_id(src, options.key);
    const scroll = try ctx.state(ScrollState, id, 0, .{ .offset = options.initial_offset });
    const max_offset: u32 = if (options.measured) |bounds|
        bounds.last_first
    else
        count -| options.rows;
    const start: i64 = @min(scroll.offset, max_offset);
    var moved: i64 = start;
    const heights = if (ctx.metrics.unit == .pixel) options.heights else null;
    const tail_px: f32 = if (options.measured) |bounds| bounds.last_px else 0;
    var top: Top = .{ .row = @intCast(start), .px = scroll.top_px };
    if (scroll.offset > max_offset or (top.row == max_offset and top.px > tail_px)) {
        top.px = tail_px;
    }
    var moved_px: f32 = 0;
    const changed = options.reveal != scroll.revealed or options.rows != scroll.rows;
    if (options.force_reveal or changed) scroll.wheeled = false;
    scroll.revealed = options.reveal;
    scroll.rows = options.rows;
    var sideways: f32 = 0;
    const wheel_id = if (options.wheel_area == .none) id else options.wheel_area;
    if (ctx.target_of(wheel_id)) |target| {
        const events = ctx.frame_events();
        assert(events.len <= ctx.options.events_max);
        for (events) |*event| {
            const wheel = switch (event.data) {
                .wheel => |wheel| wheel,
                else => continue,
            };
            if (ctx.match(event, target, @src()) != .yes) continue;
            const down, const right = wheel_axes(wheel);
            // Chain each axis on its own: the sideways drift of a swipe over an inner box that
            // can still move sideways must not keep the vertical part from this list.
            const has_right = std.math.isFinite(right) and right != 0 and
                !ctx.wheel_claimed_by_child(event, id, 0, right);
            const has_down = std.math.isFinite(down) and down != 0 and
                !ctx.wheel_claimed_by_child(event, id, down, 0);
            const can_down = has_down and if (heights == null)
                ((down < 0 and moved > 0) or (down > 0 and moved < max_offset))
            else
                ((down < 0 and (top.row > 0 or top.px > 0)) or
                    (down > 0 and (top.row < max_offset or top.px < tail_px)));
            if (!can_down and !has_right) continue;
            ctx.handle(event, src);
            // A NaN or an infinite delta moves nothing sideways; `wheel_rows` clamps it.
            if (has_right) sideways += right;
            if (!can_down) continue;
            ctx.latch_wheel(id, wheel.position);
            // At most maxInt(u32) events of WHEEL_ROWS_MAX + 1 rows each: far inside i64.
            if (heights) |h| {
                const delta = std.math.clamp(down, -WHEEL_ROWS_MAX, WHEEL_ROWS_MAX) *
                    ctx.metrics.line;
                top = h.moved(ctx, top, delta, .{ .row = max_offset, .px = tail_px });
                moved = top.row;
                moved_px += delta;
            } else moved += wheel_rows(&scroll.remainder, down);
            const following_tail = !scroll.wheeled and options.reveal != null and
                options.reveal.? >= max_offset;
            if (!(down > 0 and following_tail)) scroll.wheeled = true;
        }
    }
    if (options.nudge != 0) {
        if (heights) |h| {
            const delta = std.math.clamp(options.nudge, -WHEEL_ROWS_MAX, WHEEL_ROWS_MAX);
            const last: Top = .{ .row = max_offset, .px = tail_px };
            top = h.moved(ctx, top, delta * ctx.metrics.line, last);
            moved = top.row;
        } else moved += wheel_rows(&scroll.remainder, options.nudge);
        scroll.wheeled = true;
    }
    const vbar_id = id_file.make(id, VBAR_SRC, .none);
    const list_box = ctx.box_of(id);
    const drag_box: ?metrics.Rect = if (options.vbar_area != .none) blk: {
        const area = ctx.box_of(options.vbar_area) orelse break :blk null;
        const lbox = list_box orelse break :blk null;
        break :blk .{ .x = area.x, .y = lbox.y, .width = area.width, .height = lbox.height };
    } else list_box;
    const view_rows_f: f32 = @floatFromInt(options.rows);
    const content_rows_f: f32 = view_rows_f + @as(f32, @floatFromInt(max_offset));
    if (ctx.metrics.unit == .pixel and max_offset > 0) {
        if (drag_box) |box| {
            var vbar: VerticalBar = .{
                .offset = @floatFromInt(scroll.offset),
                .view_height = view_rows_f,
                .content_height = content_rows_f,
            };
            if (VerticalBar.drag(&scroll.grab, ctx, vbar_id, box, &vbar)) {
                moved = @intFromFloat(@round(vbar.offset));
                scroll.wheeled = true;
                scroll.remainder = 0;
            }
        }
    }
    const at_end = if (heights == null) moved >= max_offset else at_end: {
        // The bar or the caller can move the row; the part of it above the view goes with it.
        if (moved != top.row) top = .{ .row = @intCast(std.math.clamp(moved, 0, max_offset)) };
        if (top.row == max_offset) top.px = @min(top.px, tail_px);
        break :at_end top.row == max_offset and top.px >= tail_px;
    };
    if (scroll.wheeled and at_end) {
        if (options.reveal) |row| {
            if (row >= max_offset) scroll.wheeled = false;
        }
    }
    const reveal = if (scroll.wheeled) null else options.reveal;
    if (options.measured) |bounds| {
        scroll.offset = @intCast(std.math.clamp(moved, 0, bounds.last_first));
        scroll.top_px = top.px;
        if (reveal) |row| {
            const before = scroll.offset;
            const hi = @min(row, bounds.last_first);
            const lo = @min(bounds.reveal_first, hi);
            scroll.offset = std.math.clamp(scroll.offset, lo, hi);
            if (bounds.reveal_end or bounds.reveal_first > bounds.last_first) {
                scroll.offset = bounds.last_first;
                scroll.top_px = tail_px;
            } else if (scroll.offset != before or options.force_reveal or row == scroll.offset) {
                scroll.top_px = if (scroll.offset != bounds.reveal_first)
                    0
                else if (scroll.offset == bounds.last_first)
                    @min(bounds.reveal_px, tail_px)
                else
                    bounds.reveal_px;
            }
        }
    } else scroll.offset = clamp_offset(moved, count, options.rows, reveal);
    // At an edge the rest of a row does not wait for the next event.
    if (scroll.offset != moved) scroll.remainder = 0;
    const row_height = options.row_height orelse ctx.metrics.line;
    const rows: f32 = @floatFromInt(options.rows);
    const gap: f32 = @floatFromInt(ctx.metrics.space(options.gap));
    const has_vbar = ctx.metrics.unit == .pixel and max_offset > 0;
    const inline_vbar = has_vbar and options.vbar_area == .none;
    const vbar_state: VerticalBar = .{
        .offset = @floatFromInt(scroll.offset),
        .view_height = view_rows_f,
        .content_height = content_rows_f,
    };
    try element.box_open_exact(ctx, id, .{
        .tag = options.tag,
        .direction = .column,
        .width = options.width,
        .height = .{ .fixed = rows * row_height + (rows - 1) * gap },
        .gap = options.gap,
        .clip_x = true,
        .clip_y = true,
    }, .{
        .right = if (inline_vbar) VerticalBar.gutter_px(ctx) else null,
    });
    ctx.record_scroll(.{
        .id = id,
        .wheel_id = wheel_id,
        .can_up = scroll.offset > 0 or (heights != null and scroll.top_px > 0),
        .can_down = scroll.offset < max_offset or (heights != null and scroll.top_px < tail_px),
    });
    if (inline_vbar) {
        if (list_box) |box| {
            try VerticalBar.draw(ctx, try ctx.make_id(VBAR_SRC, .none), "", box, vbar_state);
        } else ctx.refresh(src);
    }
    return .{
        .id = id,
        .first = scroll.offset,
        .end = @min(count, scroll.offset + options.rows),
        .sideways = sideways,
        .moved_rows = moved - start,
        .top_px = if (heights == null) 0 else scroll.top_px,
        .moved_px = moved_px,
        .vbar = if (has_vbar) vbar_state else .{},
    };
}

pub fn scroll_list_end(ctx: *Context) void {
    ctx.close();
}

/// Draw the vertical scrollbar of a list opened with `.vbar_area = area_id` on `area_id`'s right
/// edge. Call inside `area_id` after `scroll_list_end`.
pub fn scroll_list_draw_vbar(ctx: *Context, window: Window, area_id: Id) Error!void {
    if (ctx.metrics.unit != .pixel or !window.vbar.needs_scrollbar()) return;
    const area_box = ctx.box_of(area_id) orelse {
        ctx.refresh(@src());
        return;
    };
    const list_box = ctx.box_of(window.id) orelse {
        ctx.refresh(@src());
        return;
    };
    const vbar_id = id_file.make(window.id, VBAR_SRC, .none);
    try VerticalBar.draw_in(
        ctx,
        vbar_id,
        "",
        area_box,
        list_box.y - area_box.y,
        list_box.height,
        window.vbar,
    );
}

test "ymui scroll: fractional wheel deltas add up to rows and a huge delta clamps" {
    var remainder: f32 = 0;
    // Four quarter rows make one row; the rest waits for the next event.
    try std.testing.expectEqual(0, wheel_rows(&remainder, 0.25));
    try std.testing.expectEqual(0, wheel_rows(&remainder, 0.25));
    try std.testing.expectEqual(0, wheel_rows(&remainder, 0.25));
    try std.testing.expectEqual(1, wheel_rows(&remainder, 0.25));
    try std.testing.expectEqual(0, remainder);
    try std.testing.expectEqual(0, wheel_rows(&remainder, -0.5));
    try std.testing.expectEqual(-1, wheel_rows(&remainder, -0.75));
    try std.testing.expectEqual(-0.25, remainder);
    remainder = 0;
    try std.testing.expectEqual(1024, wheel_rows(&remainder, 1e30));
    try std.testing.expectEqual(-1024, wheel_rows(&remainder, -std.math.inf(f32)));
    try std.testing.expectEqual(0, wheel_rows(&remainder, std.math.nan(f32)));
    try std.testing.expectEqual(0, remainder);
}

const ScrollProbe = struct {
    count: u32,
    first: *u32,
    reveal: ?u32 = null,

    pub fn run(probe: ScrollProbe, ctx: *Context) Error!void {
        const options: ScrollListOptions = .{ .tag = "list", .rows = 4, .reveal = probe.reveal };
        const window = try scroll_list_begin(ctx, @src(), probe.count, options);
        probe.first.* = window.first;
        scroll_list_end(ctx);
    }
};

test "ymui scroll: the list keeps the rest of a row between frames and clamps a huge delta" {
    const gpa = std.testing.allocator;
    const Testing = @import("testing.zig").Testing;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var first: u32 = 0;
    const probe: ScrollProbe = .{ .count = std.math.maxInt(u32), .first = &first };
    _ = try t.settle(ctx, probe);
    const center = try Testing.center_of(ctx, "list");
    for (0..3) |_| {
        try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = 0.25 } } });
        _ = try t.settle(ctx, probe);
        try std.testing.expectEqual(0, first);
    }
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = 0.25 } } });
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(1, first);
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = 1e30 } } });
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(1 + 1024, first);
}

test "ymui scroll: the wheel takes the view from the revealed row until the row changes" {
    const gpa = std.testing.allocator;
    const Testing = @import("testing.zig").Testing;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var first: u32 = 0;
    var probe: ScrollProbe = .{ .count = 20, .first = &first, .reveal = 0 };
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(0, first);
    const center = try Testing.center_of(ctx, "list");
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = 3 } } });
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(3, first);
    // The same row in the next frames does not take the view back.
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(3, first);
    // A new row comes into view again.
    probe.reveal = 1;
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(1, first);
    probe.reveal = 12;
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(9, first);
}

test "ymui scroll: the offset stays in range and follows the revealed row" {
    try std.testing.expectEqual(0, clamp_offset(-3, 10, 4, null));
    try std.testing.expectEqual(6, clamp_offset(9, 10, 4, null));
    try std.testing.expectEqual(0, clamp_offset(2, 3, 4, null));
    try std.testing.expectEqual(5, clamp_offset(0, 10, 4, 8));
    try std.testing.expectEqual(1, clamp_offset(6, 10, 4, 1));
    try std.testing.expectEqual(3, clamp_offset(3, 10, 4, 5));
}

const MeasuredProbe = struct {
    count: u32,
    first: *u32,
    reveal: ?u32 = null,
    force_reveal: bool = false,
    last_first: u32,
    reveal_first: u32,

    pub fn run(probe: MeasuredProbe, ctx: *Context) Error!void {
        const window = try scroll_list_begin(ctx, @src(), probe.count, .{
            .tag = "mlist",
            .rows = 4,
            .reveal = probe.reveal,
            .force_reveal = probe.force_reveal,
            .measured = .{
                .last_first = probe.last_first,
                .reveal_first = probe.reveal_first,
            },
        });
        probe.first.* = window.first;
        scroll_list_end(ctx);
    }
};

test "ymui scroll: measured reveal caps at last_first and down-wheel at end keeps follow" {
    const gpa = std.testing.allocator;
    const Testing = @import("testing.zig").Testing;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(20, 5));
    defer t.deinit();
    var first: u32 = 0;

    // A reveal_first past last_first must clamp to last_first (no blank gap at end).
    var probe: MeasuredProbe = .{
        .count = 20,
        .first = &first,
        .reveal = 19,
        .force_reveal = true,
        .last_first = 12,
        .reveal_first = 17,
    };
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(@as(u32, 12), first);

    // Following the end, wheeling down against the bottom edge keeps follow active
    // even if last_first grows while count (and reveal) stay unchanged.
    probe.force_reveal = false;
    probe.reveal_first = 12;
    _ = try t.settle(ctx, probe);
    const center = try Testing.center_of(ctx, "mlist");
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 0, .y = 5 } } });
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(@as(u32, 12), first);
    probe.last_first = 15;
    probe.reveal_first = 15;
    _ = try t.settle(ctx, probe);
    try std.testing.expectEqual(@as(u32, 15), first);
}

test "ymui scroll: pixel scroll_list draws a vertical thumb when overflowing and drags" {
    const gpa = std.testing.allocator;
    const Testing = @import("testing.zig").Testing;
    const PixelProbe = struct {
        count: u32,
        first: *u32,

        pub fn run(self: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
            defer ctx.close();
            const window = try scroll_list_begin(ctx, @src(), self.count, .{
                .tag = "plist",
                .rows = 4,
                .width = .{ .fixed = 200 },
            });
            self.first.* = window.first;
            scroll_list_end(ctx);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 120 }, 1));
    defer t.deinit();
    var first: u32 = 0;
    const probe: PixelProbe = .{ .count = 20, .first = &first };
    _ = try t.settle(ctx, probe);
    try std.testing.expect(std.mem.find(u8, t.recorded(), " tag=vbar_thumb\n") != null);
    const thumb_box = ctx.box_of(ctx.find_tag("vbar_thumb").?).?;
    try std.testing.expect(thumb_box.height > 0);
    // Dragging the thumb down scrolls the list.
    const start = thumb_box.center();
    const down: metrics.Point = .{ .x = start.x, .y = start.y + 40 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try t.push(.{ .motion = .{ .position = down } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = down } });
    _ = try t.settle(ctx, probe);
    try std.testing.expect(first > 0);
    // No thumb when all rows fit.
    const fits: PixelProbe = .{ .count = 3, .first = &first };
    _ = try t.settle(ctx, fits);
    try std.testing.expect(std.mem.find(u8, t.recorded(), " tag=vbar_thumb\n") == null);
}

test "ymui scroll: pixel scroll_list reserves right gutter for vertical bar" {
    const gpa = std.testing.allocator;
    const Testing = @import("testing.zig").Testing;
    const RowProbe = struct {
        count: u32,

        pub fn run(self: @This(), ctx: *Context) Error!void {
            _ = try element.box_begin(ctx, @src(), .{ .width = .grow, .height = .grow });
            defer ctx.close();
            const window = try scroll_list_begin(ctx, @src(), self.count, .{
                .tag = "plist",
                .rows = 4,
                .width = .{ .fixed = 200 },
            });
            for (window.first..window.end) |row| {
                _ = try element.box_begin(ctx, @src(), .{
                    .key = .{ .number = row },
                    .tag = if (row == window.first) "first_row" else "",
                    .width = .grow,
                    .height = .{ .fixed = ctx.metrics.line },
                });
                ctx.close();
            }
            scroll_list_end(ctx);
        }
    };
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 240, .height = 120 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, RowProbe{ .count = 20 });
    const list_box = ctx.box_of(ctx.find_tag("plist").?).?;
    const row_box = ctx.box_of(ctx.find_tag("first_row").?).?;
    const thumb_box = ctx.box_of(ctx.find_tag("vbar_thumb").?).?;
    const grab_left = list_box.x + list_box.width - VBAR_W;
    try std.testing.expect(row_box.x + row_box.width <= grab_left);
    try std.testing.expect(row_box.x + row_box.width < thumb_box.x);
    // When rows fit, no scrollbar gutter is reserved and the row fills the list.
    _ = try t.settle(ctx, RowProbe{ .count = 3 });
    const full_list = ctx.box_of(ctx.find_tag("plist").?).?;
    const full_row = ctx.box_of(ctx.find_tag("first_row").?).?;
    try std.testing.expectEqual(full_list.width, full_row.width);
}

test "ymui scroll: continuous pixel axis snaps to physical pixels while cell mode stays discrete" {
    try std.testing.expectEqual(@as(f32, 0), snap_pixel(0, 2));
    try std.testing.expectEqual(@as(f32, 0), snap_pixel(-0.0, 2));
    try std.testing.expectEqual(@as(f32, 12.5), snap_pixel(12.3, 2));
    try std.testing.expectEqual(@as(f32, 12), snap_pixel(12.3, 1));
    try std.testing.expectEqual(@as(f32, 12.3), snap_pixel(12.3, 0));
    try std.testing.expectEqual(@as(f32, 0), snap_pixel(std.math.nan(f32), 2));

    var pixel_axis: Axis = .{};
    try std.testing.expect(pixel_axis.wheel(.pixel, 0.25, 17, 200));
    try std.testing.expectApproxEqAbs(@as(f32, 4.25), pixel_axis.offset, 1e-5);
    try std.testing.expectEqual(@as(f32, 4), pixel_axis.drawn(.pixel, 1));
    try std.testing.expectEqual(@as(f32, 4.5), pixel_axis.drawn(.pixel, 2));
    try std.testing.expect(!pixel_axis.wheel(.pixel, std.math.nan(f32), 17, 200));
    try std.testing.expect(pixel_axis.wheel(.pixel, 100, 17, 200));
    try std.testing.expectEqual(@as(f32, 200), pixel_axis.offset);
    try std.testing.expect(!pixel_axis.wheel(.pixel, 1, 17, 200));

    var cell_axis: Axis = .{};
    try std.testing.expect(!cell_axis.wheel(.cell, 0.25, 1, 20));
    try std.testing.expectEqual(@as(f32, 0), cell_axis.offset);
    try std.testing.expect(!cell_axis.wheel(.cell, 0.25, 1, 20));
    try std.testing.expect(!cell_axis.wheel(.cell, 0.25, 1, 20));
    try std.testing.expect(cell_axis.wheel(.cell, 0.25, 1, 20));
    try std.testing.expectEqual(@as(f32, 1), cell_axis.drawn(.cell, 1));
    cell_axis.clamp(.cell, 0);
    try std.testing.expectEqual(@as(f32, 0), cell_axis.offset);
}

test "scroll gesture: the view that began it keeps the wheel until a pause or a pointer move" {
    const ctx = try Context.create(std.testing.allocator, .{});
    defer ctx.destroy(std.testing.allocator);
    const inner = id_file.make(.none, @src(), .{ .number = 1 });
    const outer = id_file.make(.none, @src(), .{ .number = 2 });
    const at: metrics.Point = .{ .x = 40, .y = 40 };
    ctx.now_ms = 1000;
    ctx.latch_wheel(inner, at);
    ctx.now_ms += Context.WHEEL_LATCH_MS;
    try std.testing.expect(ctx.wheel_latched(inner, at));
    try std.testing.expect(ctx.wheel_latched_elsewhere(outer, at));
    // The step above renewed the gesture.
    ctx.now_ms += Context.WHEEL_LATCH_MS;
    try std.testing.expect(ctx.wheel_latched(inner, at));
    try std.testing.expect(!ctx.wheel_latched(inner, .{ .x = 60, .y = 40 }));
    ctx.now_ms += Context.WHEEL_LATCH_MS + 1;
    try std.testing.expect(!ctx.wheel_latched(inner, at));
    try std.testing.expect(!ctx.wheel_latched_elsewhere(outer, at));
}

test "scroll wheel: a fraction of a line moves a pixel view and waits in a cell view" {
    var offset: f32 = 0;
    var remainder: f32 = 0;
    const pixel: metrics.Metrics = .pixels(.{ .width = 400, .height = 300 }, 1);
    try std.testing.expect(wheel_offset(pixel, &offset, &remainder, 0.25, 500));
    try std.testing.expectEqual(0.25 * pixel.line, offset);
    offset = 0;
    const cell: metrics.Metrics = .cells(80, 24);
    try std.testing.expect(wheel_offset(cell, &offset, &remainder, 0.25, 500));
    try std.testing.expectEqual(0, offset);
}
