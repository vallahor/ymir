//! A paged viewport for caller-drawn slides. The caller owns the first slide index.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const ids = @import("id.zig");
const command = @import("command.zig");
const Orientation = @import("component.zig").Orientation;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const SLIDES_MAX = 64;
pub const PER_VIEW_MAX = 8;
const DOTS_MAX = 7;

pub const Options = struct {
    key: ids.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    orientation: Orientation = .horizontal,
    per_view: u8 = 1,
    loop: bool = false,
    dots: bool = true,
    size: metrics.ControlSize = .default,
    width: element.Sizing = .grow,
    height: element.Sizing = .fit,
    accessible_label: []const u8 = "Carousel",
};

pub const View = struct { start: u32, end: u32, changed: bool };

/// Opens the slide row or column below the controls. Draw `start..end` and call `carousel_end`.
/// The view aligns to page boundaries of `per_view` slides. Input writes the new page start;
/// no input leaves the caller's index alone. On the final page there can be fewer slides.
pub fn carousel_begin(
    ctx: *Context,
    src: SourceLocation,
    index: *u32,
    count: u32,
    options: Options,
) Error!View {
    std.debug.assert(count <= SLIDES_MAX);
    std.debug.assert(options.per_view > 0);
    std.debug.assert(options.per_view <= PER_VIEW_MAX);
    const before = index.*;
    const pages = @divFloor(count + options.per_view - 1, options.per_view);
    const last = pages -| 1;
    const current = @min(last, @divFloor(index.*, options.per_view));
    const id = try ctx.make_id(src, options.key);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .direction = .column,
        .gap = .sm,
        .width = options.width,
    });
    errdefer ctx.close();
    var active = current;
    if (pages > 1) active = try controls(ctx, src, current, last, options);
    if (active != current) index.* = active * options.per_view;
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = options.height,
        .direction = if (options.orientation == .horizontal) .row else .column,
        .gap = .sm,
        .clip_x = true,
        .clip_y = true,
    });
    const start = active * options.per_view;
    return .{
        .start = start,
        .end = @min(start + options.per_view, count),
        .changed = index.* != before,
    };
}

pub fn carousel_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

fn controls(
    ctx: *Context,
    src: SourceLocation,
    current: u32,
    last: u32,
    options: Options,
) Error!u32 {
    const id = try ctx.make_id(@src(), .none);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .tab = .field,
        .click = false,
    });
    try element.box_open(ctx, id, .{
        .semantic = .group,
        .accessible_label = "Slide navigation",
        .align_y = .center,
        .gap = .xs,
    });
    defer ctx.close();
    const horizontal = options.orientation == .horizontal;
    const previous_icon: command.Icon = if (horizontal) .chevron_left else .chevron_up;
    const next_icon: command.Icon = if (horizontal) .chevron_right else .chevron_down;
    const back_off = options.disabled or (current == 0 and !options.loop);
    const next_off = options.disabled or (current == last and !options.loop);
    const back = try control_hit(ctx, src, try ctx.make_id(@src(), .none), back_off);
    const next = try control_hit(ctx, src, try ctx.make_id(@src(), .none), next_off);
    var active = current;
    if (back.clicked) active = advance(active, last, .previous, options.loop);
    if (next.clicked) active = advance(active, last, .next, options.loop);
    const count = if (options.dots) @min(last + 1, DOTS_MAX) else 0;
    const first = @min(current -| @divFloor(count, 2), last + 1 - count);
    var dots: [DOTS_MAX]element.Interaction = undefined;
    for (first..first + count, dots[0..count]) |page, *dot| {
        const dot_id = try ctx.make_id(@src(), .{ .number = page });
        dot.* = try control_hit(ctx, src, dot_id, options.disabled);
        if (dot.clicked) active = @intCast(page);
    }
    if (hit.focused) active = read_keys(ctx, src, active, last, options);
    try draw_control(ctx, back, "Previous slide page", previous_icon, .{
        .disabled = options.disabled or (active == 0 and !options.loop),
        .focus = hit.ring and !options.dots,
    }, options.size);
    for (first..first + count, dots[0..count]) |page, dot| {
        var buffer: [8]u8 = undefined; // "Page " and up to two digits.
        const caption = std.mem.print(&buffer, "Page {d}", .{page + 1}) catch unreachable;
        try draw_control(ctx, dot, caption, if (page == active) .circle_dot else .circle, .{
            .on = page == active,
            .focus = hit.ring and page == active,
            .disabled = options.disabled,
        }, options.size);
    }
    try draw_control(ctx, next, "Next slide page", next_icon, .{
        .disabled = options.disabled or (active == last and !options.loop),
    }, options.size);
    if (active != current) ctx.refresh(src);
    return active;
}

const Direction = enum { previous, next };

fn advance(page: u32, last: u32, direction: Direction, loop: bool) u32 {
    return switch (direction) {
        .previous => if (loop and page == 0) last else page -| 1,
        .next => if (loop and page == last) 0 else @min(page + 1, last),
    };
}

fn read_keys(ctx: *Context, src: SourceLocation, page: u32, last: u32, options: Options) u32 {
    var active = page;
    const horizontal = options.orientation == .horizontal;
    const previous: @import("event.zig").KeyCode = if (horizontal) .left else .up;
    const next: @import("event.zig").KeyCode = if (horizontal) .right else .down;
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        active = switch (key.code) {
            .home => 0,
            .end => last,
            else => if (key.code == previous)
                advance(active, last, .previous, options.loop)
            else if (key.code == next)
                advance(active, last, .next, options.loop)
            else
                continue,
        };
        ctx.handle(event, src);
    }
    return active;
}

fn control_hit(
    ctx: *Context,
    src: SourceLocation,
    id: ids.Id,
    off: bool,
) Error!element.Interaction {
    return element.interact(ctx, src, id, .{ .disabled = off, .tab = null });
}

fn draw_control(
    ctx: *Context,
    hit: element.Interaction,
    caption: []const u8,
    icon: command.Icon,
    style: @import("style.zig").States,
    size: metrics.ControlSize,
) Error!void {
    var states = style;
    states.hover = hit.hovered and !states.disabled;
    states.active = hit.pressed and !states.disabled;
    var look = element.resolve(ctx, .segment, .none, states);
    if (states.focus and ctx.metrics.unit == .pixel) {
        look.border = .focus;
        look.look.border = .focus;
    }
    const side: element.Sizing = .{ .fixed = ctx.metrics.control_height(size) };
    try element.styled_open(ctx, hit.id, look, .{
        .semantic = .button,
        .accessible_label = caption,
        .width = if (ctx.metrics.unit == .cell) .{ .fixed = 2 } else side,
        .height = side,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), icon.glyph(), .{
        .icon = icon,
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
