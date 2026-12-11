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
const elements = @import("../elements.zig");
const Target = @import("../context.zig").Target;
const scroll_mod = @import("../scroll.zig");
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
pub fn wheel(bar: *OverlayBar, ctx: *Context, target: Target) void {
    for (ctx.frame_events()) |*event| {
        if (event.data != .wheel or ctx.match(event, target, @src()) != .yes) continue;
        const right = scroll_mod.wheel_axes(event.data.wheel)[1];
        if (right == 0 or !bar.needs_scrollbar()) continue;
        bar.clamp_offset(bar.offset + right * 2 * ctx.metrics.line);
        ctx.handle(event, @src());
        ctx.refresh(@src());
    }
}

/// The height of the band at the bottom of the box where the bar draws. A list ends its
/// rows above the band, so the bar never covers the text of its last row.
pub fn band_height(ctx: *const Context) f32 {
    return HBAR_H * ctx.metrics.line / 20;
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
            .thumb = @min(width, @max(
                width * scroll.view_width / scroll.content_width,
                32 * scale,
            )),
        };
    }

    /// The x of the thumb's left edge for `scroll`'s offset.
    fn thumb_x(track: SidewaysTrack, scroll: OverlayBar) f32 {
        const ratio = std.math.clamp(scroll.offset / scroll.max_offset(), 0, 1);
        return track.x + (track.width - track.thumb) * ratio;
    }
};

pub fn drag(
    grab: *f32,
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
    // The bar's own hover counts: a caller's area test can leave the bar out of its area.
    const over = if (ctx.target_of(id)) |target| ctx.hovered(target) else false;
    const fade = try ctx.state(Fade, id, 0, .{});
    const active = held or shown or over;
    if (active or fade.active or scroll.offset != fade.offset) fade.until = ctx.now_ms + FADE_MS;
    fade.active = active;
    fade.offset = scroll.offset;
    const left = fade.until -| ctx.now_ms;
    if (left == 0) return;
    const left_ms: u32 = @intCast(@min(left, FADE_MS));
    if (!active) ctx.refresh(@src());
    const scale = ctx.metrics.line / 20;
    const track = SidewaysTrack.of(ctx, box, scroll);
    const x = track.thumb_x(scroll);
    const lit = held or over;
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
    }, if (lit) .text else .focus, @intCast(left_ms * 255 / FADE_MS));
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

const TestHost = struct {
    bar: OverlayBar = .{ .view_width = 200, .content_width = 600 },
    with_bar: bool = true,
    /// What the caller's own area test answers; the bar adds its own hover and drag.
    shown: bool = true,
    grab: f32 = 0,

    pub fn run(host: *TestHost, ctx: *Context) Error!void {
        const id = try ctx.make_id(@src(), .none);
        const bar_id = try ctx.make_id(@src(), .none);
        const tree = try elements.open(ctx).begin_and_close(ctx, elements.div().with_id(id)
            .tag("host").flex_col().w(.{ .fixed = 200 })
            .child(elements.div().w(.{ .fixed = 200 }).h(.{ .fixed = 40 })));
        defer tree.end(ctx);
        const target = ctx.target_of(id) orelse return;
        host.bar.wheel(ctx, target);
        drag(&host.grab, ctx, bar_id, target.box, &host.bar);
        if (host.with_bar) try draw(ctx, bar_id, "bar", target.box, host.shown, host.bar);
    }
};

// no reference test: the bar is a kit part of this project (user request 2026-12-04)
test "kit overlay_bar: the bar takes no layout space and a sideways wheel moves it" {
    const gpa = std.testing.allocator;
    const Testing = @import("../testing.zig").Testing;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 200 }, 1));
    defer t.deinit();
    var host: TestHost = .{ .with_bar = false };
    _ = try t.settle(ctx, &host);
    const bare = ctx.box_of(ctx.find_tag("host").?).?;
    try std.testing.expect(ctx.find_tag("bar") == null);
    host.with_bar = true;
    _ = try t.settle(ctx, &host);
    const host_box = ctx.box_of(ctx.find_tag("host").?).?;
    try std.testing.expectEqual(bare, host_box);
    const bar = ctx.box_of(ctx.find_tag("bar") orelse return error.TagNotFound).?;
    try std.testing.expectEqual(host_box.y + host_box.height - HBAR_H, bar.y);
    try std.testing.expectEqual(host_box.y + host_box.height, bar.y + bar.height);

    const center = host_box.center();
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 1, .y = 0 } } });
    _ = try t.settle(ctx, &host);
    try std.testing.expectEqual(2 * ctx.metrics.line, host.bar.offset);
    try t.push(.{ .wheel = .{
        .position = center,
        .mods = .{ .shift = true },
        .delta = .{ .x = 0, .y = 1 },
    } });
    _ = try t.settle(ctx, &host);
    try std.testing.expectEqual(4 * ctx.metrics.line, host.bar.offset);
    try t.push(.{ .wheel = .{ .position = center, .delta = .{ .x = 100, .y = 0 } } });
    _ = try t.settle(ctx, &host);
    try std.testing.expectEqual(400, host.bar.offset);

    host.bar = .{ .view_width = 200, .content_width = 150 };
    _ = try t.settle(ctx, &host);
    try std.testing.expect(ctx.find_tag("bar") == null);
}

fn thumb_drawn(t: *@import("../testing.zig").Testing) bool {
    return std.mem.find(u8, t.recorded(), " tag=hbar_thumb\n") != null;
}

// no reference test: user report 2026-12-04 (the bar hid while the pointer was over it)
test "kit overlay_bar: the sideways bar stays drawn while hovered or dragged, then fades" {
    const gpa = std.testing.allocator;
    const Testing = @import("../testing.zig").Testing;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 400, .height = 200 }, 1));
    defer t.deinit();
    var host: TestHost = .{};
    // The first frame has no layout for the host; the second draws the bar.
    _ = try t.settle(ctx, &host);
    _ = try t.settle(ctx, &host);
    // The caller's area is hovered: the bar is drawn.
    try std.testing.expect(thumb_drawn(&t));
    // The pointer is over the bar, and the caller's area test leaves the bar out.
    const over_bar = try Testing.center_of(ctx, "bar");
    try t.push(.{ .motion = .{ .position = over_bar } });
    host.shown = false;
    _ = try t.settle(ctx, &host);
    try std.testing.expect(thumb_drawn(&t));
    // The pointer leaves: the bar fades out and is not drawn.
    try t.push(.{ .motion = .{ .position = .{ .x = 390, .y = 190 } } });
    _ = try t.settle(ctx, &host);
    try std.testing.expect(!thumb_drawn(&t));
    // A drag keeps it drawn while the pointer is away.
    host.shown = true;
    try t.push(.{ .motion = .{ .position = over_bar } });
    _ = try t.settle(ctx, &host);
    host.shown = false;
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = over_bar } });
    try t.push(.{ .motion = .{ .position = .{ .x = 390, .y = 190 } } });
    _ = try t.settle(ctx, &host);
    try std.testing.expect(thumb_drawn(&t));
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = 390, .y = 190 },
    } });
    _ = try t.settle(ctx, &host);
    try std.testing.expect(!thumb_drawn(&t));
}
