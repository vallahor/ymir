//! The column of a Settings page: at most `max_width` wide, centered in the space that is left,
//! with the reference margins. The wheel scrolls it, and `reveal` scrolls a row into view;
//! `scrolls(false)` leaves the scroll to a parent scroll area.
//! `PageColumn.new().tag("settings_rows").begin(ctx, @src())`, the rows, `PageColumn.end(ctx)`.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const scroll = @import("ymui").scroll;
const SettingsRow = @import("../shell/settings_row.zig");

const PageColumn = @This();
const assert = std.debug.assert;
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const Source = std.lang.SourceLocation;

/// The lines of one wheel step in a cell frame.
const WHEEL_LINES: f32 = 3;

options: Options,

const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    content_tag: []const u8 = "",
    max_width: ?f32 = SettingsRow.PAGE_WIDTH_MAX,
    align_x: element.Align = .center,
    reveal: ?Id = null,
    scrolls: bool = true,
};

const Scroll = struct {
    offset: f32 = 0,
    remainder: f32 = 0,
    grab: f32 = 0,
};

pub fn new() PageColumn {
    return .{ .options = .{} };
}

pub fn key(column: PageColumn, value: Key) PageColumn {
    var next = column;
    next.options.key = value;
    return next;
}

pub fn tag(column: PageColumn, value: []const u8) PageColumn {
    var next = column;
    next.options.tag = value;
    return next;
}

pub fn content_tag(column: PageColumn, value: []const u8) PageColumn {
    var next = column;
    next.options.content_tag = value;
    return next;
}

/// The widest column in logical pixels, margins included; null fills the available width.
pub fn max_width(column: PageColumn, value: ?f32) PageColumn {
    if (value) |limit| assert(limit > 0);
    var next = column;
    next.options.max_width = value;
    return next;
}

/// Scroll so that this element (a row) is in view, from the last layout.
pub fn reveal(column: PageColumn, value: ?Id) PageColumn {
    var next = column;
    next.options.reveal = value;
    return next;
}

/// Horizontal alignment of the column when the viewport is wider than `max_width`.
pub fn align_x(column: PageColumn, value: element.Align) PageColumn {
    var next = column;
    next.options.align_x = value;
    return next;
}

/// False: the column takes the height of its rows and a parent scroll area scrolls it.
pub fn scrolls(column: PageColumn, value: bool) PageColumn {
    var next = column;
    next.options.scrolls = value;
    return next;
}

fn content_src() Source {
    return @src();
}

fn bar_src() Source {
    return @src();
}

/// Opens the viewport and the content column; returns the viewport's id. Close with `end`.
pub fn begin(column: PageColumn, ctx: *Context, src: Source) Error!Id {
    const options = column.options;
    const m = &ctx.metrics;
    const viewport = try ctx.make_id(src, options.key);
    const state = try ctx.state(Scroll, viewport, 0, .{});
    if (!options.scrolls) state.offset = 0;
    const content = id_file.make(viewport, content_src(), .none);
    const bar_id = id_file.make(viewport, bar_src(), .none);
    const view = ctx.box_of(viewport);
    const content_box = ctx.box_of(content);
    if (options.scrolls and (view == null or content_box == null)) ctx.refresh(src);
    const view_height = if (view) |box| box.height else m.size.height;
    const content_height = if (content_box) |box| box.height else 0;
    if (options.scrolls) if (view) |box| {
        var vbar: scroll.VerticalBar = .{
            .offset = state.offset,
            .view_height = view_height,
            .content_height = content_height,
        };
        if (scroll.VerticalBar.drag(&state.grab, ctx, bar_id, box, &vbar)) {
            state.offset = vbar.offset;
            state.remainder = 0;
        }
    };
    const max_offset: f32 = @max(0, content_height - view_height);
    state.offset = std.math.clamp(state.offset, 0, max_offset);
    if (options.scrolls) if (ctx.target_of(viewport)) |target| for (ctx.frame_events()) |*event| {
        const wheel = switch (event.data) {
            .wheel => |wheel| wheel,
            else => continue,
        };
        if (event.handled or ctx.match(event, target, @src()) != .yes) continue;
        const down, _ = scroll.wheel_axes(wheel);
        if (down == 0 or !std.math.isFinite(down)) continue;
        if (ctx.wheel_claimed_by_child(event, viewport, down, 0)) continue;
        if (max_offset <= 0 or (down < 0 and state.offset <= 0) or
            (down > 0 and state.offset >= max_offset))
        {
            state.remainder = 0;
            continue;
        }
        ctx.handle(event, src);
        const rows = scroll.wheel_rows(&state.remainder, down);
        // Settings has a continuous page in the GUI. Keep the row step for cell layouts.
        const lines = if (m.unit == .pixel) 1 else WHEEL_LINES;
        const next = state.offset + @as(f32, @floatFromInt(rows)) * lines * m.line;
        state.offset = std.math.clamp(next, 0, max_offset);
        if (state.offset != next) state.remainder = 0;
    };
    if (options.reveal) |row_id| {
        if (ctx.box_of(row_id)) |row| if (content_box) |page| {
            const top = row.y - page.y;
            if (top < state.offset) state.offset = top;
            if (top + row.height > state.offset + view_height)
                state.offset = top + row.height - view_height;
        };
    }
    const margin = m.px_u16(24, 1);
    state.offset = std.math.clamp(state.offset, 0, max_offset);
    const vbar: scroll.VerticalBar = .{
        .offset = state.offset,
        .view_height = view_height,
        .content_height = content_height,
    };
    const right_margin = if (options.scrolls and m.unit == .pixel and vbar.needs_scrollbar())
        @max(margin, scroll.VerticalBar.gutter_px(ctx))
    else
        margin;
    try element.box_open_exact(ctx, viewport, .{
        .tag = options.tag,
        .direction = .column,
        .width = .grow,
        .height = if (options.scrolls) .grow else .fit,
        .align_x = options.align_x,
        // No clip on x: Levi would size the grow column to the unwrapped text.
        .clip_y = options.scrolls,
    }, .{ .left = margin, .right = right_margin, .offset_y = -state.offset });
    if (options.scrolls) {
        ctx.record_scroll(.{
            .id = viewport,
            .wheel_id = viewport,
            .can_up = state.offset > 0,
            .can_down = state.offset < max_offset,
        });
    }
    errdefer ctx.close();
    if (options.scrolls) if (view) |box| {
        try scroll.VerticalBar.draw(ctx, try ctx.make_id(bar_src(), .none), "page_vbar", box, vbar);
    };
    // Levi sizes the column in this frame: a width from the last layout would lag a resize.
    const made = try ctx.make_id(content_src(), .none);
    assert(made == content);
    const width_max: f32 = if (options.max_width) |limit|
        @max(0, m.px(limit, limit) - @as(f32, @floatFromInt(margin + right_margin)))
    else
        0;
    try element.box_open_exact(ctx, made, .{
        .tag = options.content_tag,
        .direction = .column,
        .width = .grow,
        .width_max = width_max,
    }, .{
        .top = m.px_u16(20, 0),
        .bottom = m.px_u16(32, 1),
    });
    return viewport;
}

/// Closes the content column and the viewport.
pub fn end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}
