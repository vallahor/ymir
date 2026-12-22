//! Two-axis scroll viewport with tracks that appear only on overflowing axes.
//! Element form: `ScrollArea.new(.{ .content_size = size }).tag("x").child(content)`.
//! Begin/end form: `ScrollArea.begin(ctx, @src(), options)`, the contents, `ScrollArea.end(ctx)`.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const elements = @import("ymui").elements;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const scroll = @import("ymui").scroll;
const Context = context.Context;
const Element = elements.Element;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const Key = id_file.Key;
const Id = id_file.Id;
const assert = std.debug.assert;

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    accessible_label: []const u8 = "",
    width: element.Sizing = .grow,
    height: element.Sizing = .grow,
    /// Size of the content plane in the current frame unit. Children lay out in this plane.
    content_size: metrics.Size,
    horizontal_tag: []const u8 = "",
    vertical_tag: []const u8 = "",
};

pub const Viewport = struct {
    changed: bool,
    offset: metrics.Point,
    /// The clip from the last layout, if available. Custom hit targets can use it as a clip.
    clip: ?metrics.Rect,
};

const Axis = enum(u8) { horizontal, vertical };
const Bars = struct { Bar, Bar };
const AxisState = struct {
    offset: f32 = 0,
    remainder: f32 = 0,
    grab: f32 = 0,
};
const State = struct {
    horizontal: AxisState = .{},
    vertical: AxisState = .{},
    last_size: metrics.Size = .{ .width = -1, .height = -1 },
    last_viewport: metrics.Size = .{ .width = -1, .height = -1 },
};
const Bar = struct {
    axis: Axis,
    track: f32,
    thumb: f32,
    limit: f32,

    fn init(axis: Axis, view: f32, content: f32, size: f32) Bar {
        const limit = @max(0, content - view);
        const thumb = if (content > 0) @min(view, @max(size, view * (view / content))) else view;
        return .{ .axis = axis, .track = view, .thumb = thumb, .limit = limit };
    }

    fn start(bar: Bar, offset: f32) f32 {
        if (bar.limit == 0) return 0;
        return (offset / bar.limit) * (bar.track - bar.thumb);
    }
};

/// The element form. Its children lay out in the content plane; `tag`, `disabled`,
/// `tab_index` and the accessible label of the chain fill the options left empty.
pub fn new(options: Options) Element {
    const window = elements.active_window();
    const index = window.alloc_slot(Options, options) orelse return .none;
    return elements.widget(.{ .lower = lower, .data = index });
}

fn lower(ctx: *Context, window: *elements.Window, id: Id, node: Element) Error!void {
    const meta = window.meta_of(node);
    var options = window.get_slot(Options, window.widget_of(node).data).*;
    if (options.tag.len == 0) options.tag = meta.tag;
    if (options.accessible_label.len == 0) options.accessible_label = meta.label;
    if (options.tab_index == 0) options.tab_index = meta.tab_index;
    if (meta.width != .fit) options.width = meta.width;
    if (meta.height != .fit) options.height = meta.height;
    options.disabled = options.disabled or meta.disabled;
    _ = try open(ctx, @src(), id, options);
    defer end(ctx);
    var position: u32 = 0;
    var child = window.first_child(node);
    while (child != .none) : (child = window.next_of(child)) {
        _ = try window.lower_at(child, position);
        position += 1;
    }
}

/// Opens a clipped column with a caller-sized content plane. Wheel, Shift + wheel,
/// scrollbars, arrows, PageUp/PageDown and Home/End scroll in the frame unit.
/// Call `end` after drawing the contents.
/// Width of the vertical scrollbar track (and height of the horizontal track) in frame units.
pub fn bar_thickness(ctx: *const Context) f32 {
    return if (ctx.metrics.unit == .cell) 1 else @round(6 * ctx.metrics.line / 20);
}

pub fn begin(ctx: *Context, src: SourceLocation, options: Options) Error!Viewport {
    const id = try ctx.make_id(src, options.key);
    return open(ctx, src, id, options);
}

fn open(ctx: *Context, src: SourceLocation, id: Id, options: Options) Error!Viewport {
    const size = options.content_size;
    assert(std.math.isFinite(size.width) and size.width >= 0);
    assert(std.math.isFinite(size.height) and size.height >= 0);
    const state = try ctx.state(State, id, 0, .{});
    const old = ctx.box_of(id);
    const width = span(options.width, old, .horizontal, ctx.metrics.size.width, size.width);
    const height = span(options.height, old, .vertical, ctx.metrics.size.height, size.height);
    const cell = ctx.metrics.unit == .cell;
    const thickness = bar_thickness(ctx);
    const need_horizontal = size.width > width;
    const need_vertical = size.height > height;
    const horizontal = need_horizontal or (need_vertical and size.width > width - thickness);
    const vertical = need_vertical or (need_horizontal and size.height > height - thickness);
    const v_thickness = if (vertical) @min(thickness, width) else 0;
    const h_thickness = if (horizontal) @min(thickness, height) else 0;
    const view_width = @max(0, width - v_thickness);
    const view_height = @max(0, height - h_thickness);
    const bars: Bars = .{
        Bar.init(.horizontal, view_width, size.width, thickness),
        Bar.init(.vertical, view_height, size.height, thickness),
    };
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled or (!horizontal and !vertical),
        .tab = .field,
        .click = false,
        .tab_index = options.tab_index,
    });
    const viewport = ctx.metrics.size;
    if (old == null or
        old.?.width != state.last_size.width or
        old.?.height != state.last_size.height or
        viewport.width != state.last_viewport.width or
        viewport.height != state.last_viewport.height)
    {
        state.last_size = if (old) |box|
            .{ .width = box.width, .height = box.height }
        else
            .{ .width = width, .height = height };
        state.last_viewport = viewport;
        ctx.refresh(src);
    }
    const before: metrics.Point = .{ .x = state.horizontal.offset, .y = state.vertical.offset };
    clamp_axis(&state.horizontal, bars[0].limit, cell);
    clamp_axis(&state.vertical, bars[1].limit, cell);
    if (hit.target) |target| read_events(ctx, src, id, state, bars, target, hit.focused);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .width = if (options.width == .fit) .{ .fixed = width } else options.width,
        .height = if (options.height == .fit) .{ .fixed = height } else options.height,
        .clip_x = true,
        .clip_y = true,
        .border = if (hit.ring and !cell) .focus else .none,
        .border_color = .focus,
        .overlay_border = true,
    });
    if (!options.disabled) {
        ctx.record_scroll(.{
            .id = id,
            .wheel_id = id,
            .can_up = state.vertical.offset > 0,
            .can_down = state.vertical.offset < bars[1].limit,
            .can_left = state.horizontal.offset > 0,
            .can_right = state.horizontal.offset < bars[0].limit,
        });
    }

    // Make the track targets in the outer id scope, and consume drag input before the content.
    const horizontal_id = try ctx.make_id(@src(), .none);
    const vertical_id = try ctx.make_id(@src(), .none);
    if (!options.disabled) {
        if (horizontal) read_track(ctx, src, horizontal_id, &state.horizontal, bars[0]);
        if (vertical) read_track(ctx, src, vertical_id, &state.vertical, bars[1]);
    }
    // Tracks attach to the edges, outside the content clip.
    if (vertical) try draw_track(ctx, vertical_id, bars[1], state.vertical, .{
        .tag = options.vertical_tag,
        .thickness = v_thickness,
        .ring = hit.ring,
    });
    if (horizontal) try draw_track(ctx, horizontal_id, bars[0], state.horizontal, .{
        .tag = options.horizontal_tag,
        .thickness = h_thickness,
        .ring = hit.ring,
    });
    const clip_id = try ctx.make_id(@src(), .none);
    const offset: metrics.Point = .{ .x = state.horizontal.offset, .y = state.vertical.offset };
    var clip = element.box_declaration(ctx, .{
        .width = .{ .fixed = view_width },
        .height = .{ .fixed = view_height },
        .clip_x = true,
        .clip_y = true,
    });
    clip.clip.child_offset = .{ .x = -offset.x, .y = -offset.y };
    try ctx.open(clip_id, clip, .{});
    _ = try element.box_begin(ctx, @src(), .{
        .direction = .column,
        .width = .{ .fixed = size.width },
        .height = .{ .fixed = size.height },
    });
    return .{
        .offset = offset,
        .changed = offset.x != before.x or offset.y != before.y,
        .clip = ctx.box_of(clip_id),
    };
}

pub fn end(ctx: *Context) void {
    ctx.close();
    ctx.close();
    ctx.close();
}

fn span(
    sizing: element.Sizing,
    old: ?metrics.Rect,
    axis: Axis,
    viewport: f32,
    content: f32,
) f32 {
    return switch (sizing) {
        .fixed => |value| value,
        .grow => if (old) |box| axis_size(box, axis) else viewport,
        .fit => @min(viewport, content),
        .percent => |part| if (old) |box| axis_size(box, axis) else viewport * part,
    };
}

fn axis_size(box: metrics.Rect, axis: Axis) f32 {
    return switch (axis) {
        .horizontal => box.width,
        .vertical => box.height,
    };
}

fn along(point: metrics.Point, axis: Axis) f32 {
    return switch (axis) {
        .horizontal => point.x,
        .vertical => point.y,
    };
}

fn clamp_axis(state: *AxisState, limit: f32, cell: bool) void {
    const position = if (cell) @round(state.offset) else state.offset;
    state.offset = std.math.clamp(position, 0, limit);
}

fn read_events(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    state: *State,
    bars: Bars,
    target: context.Target,
    focused: bool,
) void {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    const line = ctx.metrics.line;
    const cell = ctx.metrics.unit == .cell;
    for (events) |*event| {
        if (event.handled) continue;
        switch (event.data) {
            .wheel => |wheel| {
                if (ctx.match(event, target, src) != .yes) continue;
                const down, const right = scroll.wheel_axes(wheel);
                const x = !ctx.wheel_claimed_by_child(event, id, 0, right) and
                    wheel_axis(&state.horizontal, bars[0].limit, right, line, cell);
                const y = !ctx.wheel_claimed_by_child(event, id, down, 0) and
                    wheel_axis(&state.vertical, bars[1].limit, down, line, cell);
                if (y) ctx.latch_wheel(id, wheel.position);
                if (x or y) ctx.handle(event, src);
            },
            .key => |key| {
                if (!focused or !key.mods.is_none()) continue;
                switch (key.code) {
                    .left => state.horizontal.offset -= line,
                    .right => state.horizontal.offset += line,
                    .up => state.vertical.offset -= line,
                    .down => state.vertical.offset += line,
                    .page_up => state.vertical.offset -= bars[1].track,
                    .page_down => state.vertical.offset += bars[1].track,
                    .home => state.vertical.offset = 0,
                    .end => state.vertical.offset = bars[1].limit,
                    else => continue,
                }
                clamp_axis(&state.horizontal, bars[0].limit, cell);
                clamp_axis(&state.vertical, bars[1].limit, cell);
                ctx.handle(event, src);
            },
            else => {},
        }
    }
}
fn wheel_axis(state: *AxisState, limit: f32, delta: f32, line: f32, cell: bool) bool {
    if (!std.math.isFinite(delta) or delta == 0) return false;
    if (limit <= 0 or (delta < 0 and state.offset <= 0) or (delta > 0 and state.offset >= limit)) {
        state.remainder = 0;
        return false;
    }
    if (!cell) {
        state.remainder = 0;
        return scroll.wheel_pixels(&state.offset, delta, line, limit);
    }
    const rows: f32 = @floatFromInt(scroll.wheel_rows(&state.remainder, delta));
    state.offset += line * rows;
    const position = state.offset;
    clamp_axis(state, limit, cell);
    if (position != state.offset) state.remainder = 0;
    return true;
}

fn read_track(ctx: *Context, src: SourceLocation, id: Id, state: *AxisState, bar: Bar) void {
    const target = ctx.target_of(id) orelse return;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    const travel = bar.track - bar.thumb;
    if (travel <= 0) return;
    const origin = along(.{ .x = target.box.x, .y = target.box.y }, bar.axis);
    for (events) |*event| {
        if (ctx.match(event, target, src) != .yes) continue;
        const position = switch (event.data) {
            .mouse => |mouse| mouse: {
                if (mouse.button != .left) continue;
                const local = along(mouse.position, bar.axis) - origin;
                switch (mouse.action) {
                    .press => {
                        ctx.capture_set(id);
                        const start = bar.start(state.offset);
                        state.grab = if (local >= start and local < start + bar.thumb)
                            local - start
                        else
                            bar.thumb / 2;
                    },
                    .release => {
                        if (ctx.capture != id) continue;
                        ctx.capture_release(id);
                    },
                }
                break :mouse local;
            },
            .motion => |motion| if (ctx.capture == id)
                along(motion.position, bar.axis) - origin
            else
                continue,
            else => continue,
        };
        state.offset = (position - state.grab) / travel * bar.limit;
        clamp_axis(state, bar.limit, ctx.metrics.unit == .cell);
        ctx.handle(event, src);
    }
}

const TrackOptions = struct {
    tag: []const u8,
    thickness: f32,
    ring: bool,
};

fn draw_track(
    ctx: *Context,
    id: Id,
    bar: Bar,
    state: AxisState,
    options: TrackOptions,
) Error!void {
    const vertical = bar.axis == .vertical;
    const cell = ctx.metrics.unit == .cell;
    const layout: element.BoxOptions = .{
        .width = .{ .fixed = if (vertical) options.thickness else bar.track },
        .height = .{ .fixed = if (vertical) bar.track else options.thickness },
        .direction = if (vertical) .column else .row,
        .fill = .surface,
        .clip_x = true,
        .clip_y = true,
    };
    var decl = element.box_declaration(ctx, layout);
    decl.floating = .{
        .attach_to = .parent,
        .attach_points = if (vertical)
            .{ .element = .right_top, .parent = .right_top }
        else
            .{ .element = .left_bottom, .parent = .left_bottom },
        .pointer_capture_mode = .passthrough,
        .clip_to = .attached_parent,
    };
    const tag = try ctx.add_tag(id, options.tag);
    try ctx.open(id, decl, .{ .color = .surface, .tag = tag });
    defer ctx.close();
    const raw_thumb = if (cell) @round(bar.thumb) else bar.thumb;
    const thumb = std.math.clamp(raw_thumb, 0, bar.track);
    const raw_start = if (cell) @round(bar.start(state.offset)) else bar.start(state.offset);
    const start = std.math.clamp(raw_start, 0, @max(0, bar.track - thumb));
    _ = try element.box_begin(ctx, @src(), .{
        .width = if (vertical) .grow else .{ .fixed = start },
        .height = if (vertical) .{ .fixed = start } else .grow,
    });
    ctx.close();
    _ = try element.box_begin(ctx, @src(), .{
        .width = if (vertical) .grow else .{ .fixed = thumb },
        .height = if (vertical) .{ .fixed = thumb } else .grow,
        .fill = if (options.ring) .focus else .muted,
        .radius = .pill,
    });
    ctx.close();
}
