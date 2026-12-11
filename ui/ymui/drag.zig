//! One pointer, one named payload. Sources take the events before the strip tests its
//! drop zones. A release remains available until the end of this frame, in either direction.
const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const Id = @import("id.zig").Id;
const Context = context.Context;
const Point = @import("event.zig").Point;
const Rect = @import("metrics.zig").Rect;

const Source = std.lang.SourceLocation;
const Step = enum { started, matched, dropped };

fn trace(ctx: *const Context, src: Source, step: Step, target: Id) void {
    if (!ctx.options.log_drag) return;
    std.log.scoped(.ymui_drag).info("{t} {t} source={x} target={x} at {s}:{d}:{d}", .{
        ctx.drag.name, step,     @backingInt(ctx.drag.owner), @backingInt(target),
        src.file,      src.line, src.column,
    });
}

pub const Name = enum { tab, splitter };
pub const Axis = enum { horizontal, vertical, both };
pub const State = struct {
    phase: enum { idle, armed, moving, released } = .idle,
    name: Name = .tab,
    owner: Id = .none,
    origin: Point = .{ .x = 0, .y = 0 },
    position: Point = .{ .x = 0, .y = 0 },

    fn update(state: *State, position: Point, axis: Axis, threshold: f32) void {
        state.position = position;
        const dx = @abs(position.x - state.origin.x);
        const dy = @abs(position.y - state.origin.y);
        const distance = switch (axis) {
            .horizontal => dx,
            .vertical => dy,
            .both => @max(dx, dy),
        };
        if (distance > threshold) state.phase = .moving;
    }
};

/// True for a click, never for the release of a drag. The payload is the source's stable id.
pub fn source(ctx: *Context, src: Source, target: context.Target, name: Name, axis: Axis) bool {
    const state = &ctx.drag;
    var clicked = false;
    const threshold = switch (ctx.metrics.unit) {
        .cell => 0,
        .pixel => ctx.metrics.line / 5,
    };
    for (ctx.frame_events()) |*event| {
        if (event.data == .focus_lost and state.owner == target.id) {
            ctx.capture_release(target.id);
            state.* = .{};
            continue;
        }
        if (ctx.match(event, target, src) != .yes) continue;
        const armed = state.phase == .armed;
        switch (event.data) {
            .mouse => |mouse| {
                if (mouse.button != .left) continue;
                switch (mouse.action) {
                    .press => {
                        ctx.capture_set(target.id);
                        state.* = .{
                            .owner = target.id,
                            .name = name,
                            .phase = .armed,
                            .origin = mouse.position,
                            .position = mouse.position,
                        };
                    },
                    .release => {
                        if (ctx.capture != target.id or state.owner != target.id) continue;
                        state.update(mouse.position, axis, threshold);
                        ctx.capture_release(target.id);
                        if (state.phase == .moving) {
                            state.phase = .released;
                        } else {
                            clicked = ctx.match_point(mouse.position, target) == .yes;
                            state.* = .{};
                        }
                    },
                }
            },
            .motion => |motion| {
                if (ctx.capture != target.id or state.owner != target.id) continue;
                state.update(motion.position, axis, threshold);
            },
            else => continue,
        }
        if (armed and (state.phase == .moving or state.phase == .released)) {
            trace(ctx, src, .started, target.id);
        }
        ctx.handle(event, src);
        ctx.refresh(src);
    }
    return clicked;
}

/// A preview and a drop use the same payload test, visible bounds and layer routing.
pub fn over(ctx: *const Context, src: Source, target: context.Target, name: Name) bool {
    const state = &ctx.drag;
    if (state.phase != .moving and state.phase != .released) return false;
    if (state.name != name or ctx.match_point(state.position, target) != .yes) return false;
    trace(ctx, src, .matched, target.id);
    return true;
}

pub fn take(ctx: *Context, src: Source, target: context.Target, name: Name) ?Id {
    if (ctx.drag.phase != .released or !over(ctx, src, target, name)) return null;
    trace(ctx, src, .dropped, target.id);
    const owner = ctx.drag.owner;
    ctx.drag = .{};
    return owner;
}

/// Paint the drag feedback above every popup, without registering an input occluder.
pub fn preview(
    ctx: *Context,
    src: std.lang.SourceLocation,
    box: Rect,
    options: element.BoxOptions,
) context.Error!void {
    if (ctx.drag.phase != .moving) return;
    try overlay(ctx, src, box, options);
}

/// Paint drag feedback for a drag that another context owns (a drag from another window).
pub fn overlay(
    ctx: *Context,
    src: std.lang.SourceLocation,
    box: Rect,
    options: element.BoxOptions,
) context.Error!void {
    const id = try ctx.make_id(src, options.key);
    var decl = element.box_declaration(ctx, options);
    decl.layout.sizing = .{
        .width = element.sizing_axis(.{ .fixed = box.width }),
        .height = element.sizing_axis(.{ .fixed = box.height }),
    };
    decl.floating = .{
        .attach_to = .root,
        .offset = .{ .x = box.x, .y = box.y },
        .pointer_capture_mode = .passthrough,
        .z_index = @import("layer.zig").Layer.drag_preview.z(),
    };
    const tag = try ctx.add_tag(id, options.tag);
    try ctx.open(id, decl, .{ .color = options.fill, .radius = options.radius, .tag = tag });
    ctx.close();
}
