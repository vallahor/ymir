//! A measured message viewport. Recycle an on-screen window, not the entire history.
const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const measured = @import("ymui").measured_list;
const scroll = @import("ymui").scroll;
const Button = @import("../controls/kit_button.zig");
const id_file = @import("ymui").id;
const Context = context.Context;
const SourceLocation = std.lang.SourceLocation;

pub const ROWS_MAX = 1_000_000;
pub const WINDOW_ROWS_MAX = 128;
const SCROLL_ROWS_MAX = 128;
pub const Cache = measured.LayoutCache(4 * WINDOW_ROWS_MAX + 2 * SCROLL_ROWS_MAX);
pub const Model = measured.Model;
pub const Error = context.Error || measured.Error || error{ TooManyMessages, InvalidHistory };

pub const ScrollerOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    width: f32,
    height: f32,
    /// Cumulative count of rows inserted at the front. Use a new key for a different log.
    prepended: u32 = 0,
    jump_tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
};

pub const Window = struct {
    first: u32,
    end: u32,
    following: bool,
    unread: u32,
    sideways: f32,
    heights: [WINDOW_ROWS_MAX]f32,

    pub fn row_height(window: *const Window, row: u32) f32 {
        std.debug.assert(row >= window.first);
        std.debug.assert(row < window.end);
        return window.heights[row - window.first];
    }
};

const Anchor = struct { row: u32 = 0, skip: f32 = 0 };
const State = struct {
    top: Anchor = .{},
    count: u32 = 0,
    prepended: u32 = 0,
    unread: u32 = 0,
    following: bool = true,
    remainder: f32 = 0,
};

const Tail = struct { top: Anchor, inset: f32 };
const Source = struct {
    cache: *Cache,
    model: *Model,
    width: f32,

    fn height(source: Source, row: u32) measured.Error!f32 {
        const key = source.model.key(source.model, row);
        if (source.cache.cached(key, source.width)) |value| return value;
        const value = source.model.measure(source.model, row, source.width);
        try source.cache.store(key, source.width, value);
        return value;
    }
};

/// Draw `[first, end)` in order at their measured heights, then call `message_scroller_end`.
/// Use one cache per viewport. This call ages it; callers must not call `end_frame` on it.
pub fn message_scroller_begin(
    ctx: *Context,
    src: SourceLocation,
    cache: *Cache,
    model: *Model,
    count: u32,
    options: ScrollerOptions,
) Error!Window {
    if (count > ROWS_MAX) return error.TooManyMessages;
    if (!std.math.isFinite(options.width) or options.width < 0) return error.InvalidWidth;
    if (!std.math.isFinite(options.height) or options.height <= 0) return error.InvalidHeight;
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    if (options.prepended < state.prepended) return error.InvalidHistory;
    const prepended = options.prepended - state.prepended;
    const source: Source = .{ .cache = cache, .model = model, .width = options.width };
    defer cache.end_frame();
    const tail = try tail_anchor(source, count, options.height);
    var next = state.*;
    const wheel = if (options.disabled) Wheel{} else read_wheel(ctx, id, &next.remainder);
    next.top.row = @min(next.top.row +| prepended, count -| 1);
    if (next.following and wheel.down >= 0) {
        next.top = tail.top;
    } else {
        if (next.following and next.count == 0) next.top = tail.top;
        next.top = try move(source, count, next.top, wheel.down);
    }
    next.following = compare(next.top, tail.top) != .lt;
    if (next.following) next.top = tail.top;
    const appended = count -| (next.count +| prepended);
    next.unread = if (next.following) 0 else next.unread +| appended;
    next.count = count;
    next.prepended = options.prepended;

    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .width = .{ .fixed = options.width },
        .height = .{ .fixed = options.height },
        .direction = .column,
        .clip_x = true,
        .clip_y = true,
    });
    errdefer ctx.close();
    if (!next.following and !options.disabled and try jump_button(ctx, options)) {
        next.top = tail.top;
        next.following = true;
        next.unread = 0;
        next.remainder = 0;
        ctx.refresh(src);
    }
    const inset = if (next.following) tail.inset else 0;
    var window: Window = .{
        .first = next.top.row,
        .end = next.top.row,
        .following = next.following,
        .unread = next.unread,
        .sideways = wheel.sideways,
        .heights = undefined,
    };
    const visible = try cache.visible(.{
        .count = count,
        .first = next.top.row,
        .width = options.width,
        .height = options.height + next.top.skip - inset,
    }, &window.heights, model);
    window.end = visible.end;
    var content = element.box_declaration(ctx, .{
        .direction = .column,
        .width = .{ .fixed = options.width },
    });
    content.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .pointer_capture_mode = .passthrough,
        .offset = .{ .y = inset - next.top.skip },
        .z_index = ctx.layer.z(),
    };
    try ctx.open(try ctx.make_id(@src(), .none), content, .{});
    state.* = next;
    return window;
}

pub fn message_scroller_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

fn tail_anchor(source: Source, count: u32, height: f32) measured.Error!Tail {
    var row = count;
    var available: f64 = height;
    for (0..WINDOW_ROWS_MAX) |_| {
        if (row == 0) break;
        row -= 1;
        available -= try source.height(row);
        if (available <= 0) {
            return .{ .top = .{ .row = row, .skip = @floatCast(-available) }, .inset = 0 };
        }
    }
    if (row != 0) return error.WindowFull;
    return .{ .top = .{}, .inset = @floatCast(available) };
}

fn move(source: Source, count: u32, top: Anchor, delta: f32) measured.Error!Anchor {
    if (count == 0) return .{};
    var row = top.row;
    var offset = @min(top.skip, try source.height(row)) + delta;
    for (0..SCROLL_ROWS_MAX) |_| {
        if (offset < 0) {
            if (row == 0) return .{};
            row -= 1;
            offset += try source.height(row);
        } else {
            const height = try source.height(row);
            if (offset < height) return .{ .row = row, .skip = offset };
            if (row + 1 == count) return .{ .row = row, .skip = height };
            row += 1;
            offset -= height;
        }
    }
    return .{ .row = row };
}

fn compare(a: Anchor, b: Anchor) std.math.Order {
    return if (a.row == b.row) std.math.order(a.skip, b.skip) else std.math.order(a.row, b.row);
}

const Wheel = struct { down: f32 = 0, sideways: f32 = 0 };

fn read_wheel(ctx: *Context, id: id_file.Id, remainder: *f32) Wheel {
    const target = ctx.target_of(id) orelse return .{};
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    var moved: Wheel = .{};
    for (events) |*event| {
        const wheel = switch (event.data) {
            .wheel => |wheel| wheel,
            else => continue,
        };
        if (ctx.match(event, target, @src()) != .yes) continue;
        ctx.handle(event, @src());
        const down, const right = scroll.wheel_axes(wheel);
        if (std.math.isFinite(right)) moved.sideways += right;
        if (std.math.isNan(down)) continue;
        moved.down += std.math.clamp(down, -scroll.WHEEL_ROWS_MAX, scroll.WHEEL_ROWS_MAX);
    }
    if (ctx.metrics.unit == .cell) {
        moved.down = @floatFromInt(scroll.wheel_rows(remainder, moved.down));
    } else {
        moved.down = std.math.clamp(moved.down, -scroll.WHEEL_ROWS_MAX, scroll.WHEEL_ROWS_MAX);
    }
    moved.down *= ctx.metrics.line;
    return moved;
}

fn jump_button(ctx: *Context, options: ScrollerOptions) context.Error!bool {
    const gap = ctx.metrics.gap(.sm);
    var decl = element.box_declaration(ctx, .{});
    decl.floating = .{
        .attach_to = .parent,
        .attach_points = .{ .element = .right_bottom, .parent = .right_bottom },
        .clip_to = .attached_parent,
        .offset = .{ .x = -gap, .y = -gap },
        .z_index = ctx.layer.z() + 1,
    };
    try ctx.open(try ctx.make_id(@src(), .none), decl, .{});
    defer ctx.close();
    return Button.draw(ctx, @src(), "Jump to latest", .{
        .tag = options.jump_tag,
        .size = .compact,
        .variant = .primary,
        .tab_index = options.tab_index,
        .icon = .chevron_down,
    });
}
