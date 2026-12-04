//! Horizontal overlay scrollbar. The parent owns the content and the scroll offset.
const OverlayBar = @This();
const std = @import("std");
const assert = std.debug.assert;
const Context = @import("../context.zig").Context;
const Error = @import("../context.zig").Error;
const Id = @import("../id.zig").Id;
const Rect = @import("../metrics.zig").Rect;
const ColorToken = @import("../command.zig").ColorToken;
const element = @import("../element.zig");
const Fade = struct { until: u64 = 0, offset: f32 = 0, active: bool = false };
const FADE_MS = 200;
const HBAR_H: f32 = 12;
const HBAR_THUMB: f32 = 6;

offset: f32 = 0,
view_width: f32 = 0,
content_width: f32 = 0,

fn max_offset(bar: OverlayBar) f32 {
    return @max(0, bar.content_width - bar.view_width);
}

fn needs_scrollbar(bar: OverlayBar) bool {
    return bar.view_width > 0 and bar.content_width > bar.view_width;
}

/// Read sideways wheel events before the containing vertical list reads them.
 pub fn wheel(bar: *OverlayBar, ctx: *Context, target: @import("../context.zig").Target) void {
    for (ctx.frame_events()) |*event| {
        if (event.data != .wheel or ctx.match(event, target, @src()) != .yes) continue;
        const _, const right = @import("../scroll.zig").wheel_axes(event.data.wheel);
        if (right == 0 or !bar.needs_scrollbar()) continue;
        bar.clamp_offset(bar.offset + right * 2 * ctx.metrics.line);
        ctx.handle(event, @src());
        ctx.refresh(@src());
    }
}

pub fn clamp_offset(bar: *OverlayBar, next: f32) void {
    bar.offset = std.math.clamp(next, 0, bar.max_offset());
}

const SidewaysTrack = struct {
    x: f32,
    width: f32,
    thumb: f32,

    fn of(ctx: *const Context, box: Rect, scroll: OverlayBar) SidewaysTrack {
        const scale = ctx.metrics.line / 20;
        const width = @max(0, box.width - 16 * scale);
        return .{
            .x = 4 * scale,
            .width = width,
            .thumb = @min(width, @max(width * scroll.view_width / scroll.content_width, 32 * scale)),
        };
    }

    /// The x of the thumb's left edge for `scroll`'s offset.
    fn thumb_x(track: SidewaysTrack, scroll: OverlayBar) f32 {
        const ratio = std.math.clamp(scroll.offset / scroll.max_offset(), 0, 1);
        return track.x + (track.width - track.thumb) * ratio;
    }
};

pub fn drag( grab: *f32,
    ctx: *Context,
    id: Id,
    box: Rect,
    scroll: *OverlayBar,
) void {
    if (!scroll.needs_scrollbar()) return;
    const target = ctx.target_of(id) orelse return;
    const track = SidewaysTrack.of(ctx, box, scroll.*);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (ctx.match(event, target, @src()) != .yes) continue;
        const x = switch (event.data) {
            .mouse => |mouse| mouse: {
                if (mouse.button != .left) continue;
                switch (mouse.action) {
                    .press => {
                        ctx.capture_set(id);
                        grab.* = mouse.position.x - target.box.x;
                    },
                    .release => {
                        if (ctx.capture != id) continue;
                        ctx.capture_release(id);
                    },
                }
                break :mouse mouse.position.x;
            },
            .motion => |motion| if (ctx.capture == id) motion.position.x else continue,
            else => continue,
        };
        ctx.handle(event, @src());
        const thumb_x = x - grab.* - box.x;
        const travel = @max(track.width - track.thumb, 1);
        scroll.clamp_offset((thumb_x - track.x) / travel * scroll.max_offset());
        ctx.refresh(@src());
    }
}

pub fn draw(
    ctx: *Context,
    id: Id,
    tag: []const u8,
    box: Rect,
    shown: bool,
    scroll: OverlayBar,
) Error!void {
    if (!scroll.needs_scrollbar()) return;
    const held = ctx.capture == id;
    const fade = try ctx.state(Fade, id, 0, .{});
    const active = held or shown;
    if (active or fade.active or scroll.offset != fade.offset) fade.until = ctx.now_ms + FADE_MS;
    fade.active = active;
    fade.offset = scroll.offset;
    const left = fade.until -| ctx.now_ms;
    if (left == 0) return;
    if (!active) ctx.refresh(@src());
    const scale = ctx.metrics.line / 20;
    const track = SidewaysTrack.of(ctx, box, scroll);
    const x = track.thumb_x(scroll);
    const lit = held or if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
    var grab = element.box_declaration(ctx, .{
        .width = .{ .fixed = track.thumb },
        .height = .{ .fixed = HBAR_H * scale },
    });
    grab.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .offset = .{ .x = x, .y = box.height - HBAR_H * scale },
    };
    try ctx.open(id, grab, .{ .tag = try ctx.add_tag(id, tag) });
    ctx.close();
    const thumb_id = try ctx.make_id(@src(), .{ .number = @backingInt(id) });
    try thumb(ctx, thumb_id, "hbar_thumb", .{
        .x = x,
        .y = box.height - HBAR_H * scale + (HBAR_H - HBAR_THUMB) / 2 * scale,
        .width = track.thumb,
        .height = HBAR_THUMB * scale,
    }, if (lit) .text else .focus, @intCast(@min(left, FADE_MS) * 255 / FADE_MS));
}

/// A thumb in `color` at `place` inside the output box, over its lines.
fn thumb(
    ctx: *Context,
    id: Id,
    tag: []const u8,
    place: Rect,
    color: ColorToken,
    alpha: u8,
) Error!void {
    var declaration = element.box_declaration(ctx, .{
        .width = .{ .fixed = place.width },
        .height = .{ .fixed = place.height },
        .fill = color,
        .radius = .pill,
    });
    declaration.floating = .{
        .attach_to = .parent,
        .clip_to = .attached_parent,
        .offset = .{ .x = place.x, .y = place.y },
        .pointer_capture_mode = .passthrough,
    };
    var fill = ctx.options.theme.rgba(color);
    fill.a = @intCast(@as(u16, fill.a) * alpha / 255);
    try ctx.open(id, declaration, .{
        .color = color,
        .fill_override = if (alpha == 255) null else fill,
        .tag = try ctx.add_tag(id, tag),
    });
    ctx.close();
}

