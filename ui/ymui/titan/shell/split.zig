//! Two panes with a focusable divider. The caller keeps the preferred split ratio.

const std = @import("std");
const component = @import("ymui").component;
const context = @import("ymui").context;
const drag = @import("ymui").drag;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const command = @import("ymui").command;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const Key = id_file.Key;
const Id = id_file.Id;
const Orientation = component.Orientation;
const assert = std.debug.assert;

pub const Options = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    /// Horizontal places the panes side by side; vertical stacks them.
    orientation: Orientation = .horizontal,
    width: element.Sizing = .grow,
    height: element.Sizing = .grow,
    /// Minimum widths (horizontal) or heights (vertical), in the current frame unit.
    first_min: f32 = 0,
    second_min: f32 = 0,
    reset_ratio: f32 = 0.5,
    divider_tag: []const u8 = "",
    first_tag: []const u8 = "",
    second_tag: []const u8 = "",
};

pub const Frame = struct {
    changed: bool,
    orientation: Orientation,
    thickness: f32,
    divider: Id,
    hit: element.Interaction,
    disabled: bool,
    divider_tag: []const u8,
    second_tag: []const u8,
};

const Bounds = struct {
    available: f32,
    low: f32,
    high: f32,

    fn init(available: f32, options: Options, cell: bool) Bounds {
        const first = if (cell) @ceil(options.first_min) else options.first_min;
        const second = if (cell) @ceil(options.second_min) else options.second_min;
        if (first + second > available) {
            // When neither minimum can be met, share the shortfall proportionally.
            const share = available * (first / (first + second));
            const seam = if (cell) @round(share) else share;
            return .{ .available = available, .low = seam, .high = seam };
        }
        return .{ .available = available, .low = first, .high = available - second };
    }

    fn clamp(bounds: Bounds, position: f32) f32 {
        return std.math.clamp(position, bounds.low, bounds.high);
    }
};

const DragState = struct { grab: f32 = 0 };

/// Opens the first pane. Call `split_next` with the returned frame, then `split_end`.
/// Arrows along the split axis resize it. Home/End go to the two limits; Enter or a
/// double press returns to `reset_ratio`. With no input the preferred ratio is unchanged.
pub fn split_begin(ctx: *Context, src: SourceLocation, ratio: *f32, options: Options) Error!Frame {
    assert(ratio.* >= 0 and ratio.* <= 1);
    assert(options.reset_ratio >= 0 and options.reset_ratio <= 1);
    assert(std.math.isFinite(options.first_min) and options.first_min >= 0);
    assert(std.math.isFinite(options.second_min) and options.second_min >= 0);
    const id = try ctx.make_id(src, options.key);
    const horizontal = options.orientation == .horizontal;
    const cell = ctx.metrics.unit == .cell;
    const old = ctx.box_of(id);
    const sizing = if (horizontal) options.width else options.height;
    const frame_size = if (horizontal) ctx.metrics.size.width else ctx.metrics.size.height;
    const available = switch (sizing) {
        .fixed => |size| size,
        else => if (old) |box| if (horizontal) box.width else box.height else frame_size,
    };
    if (old == null) ctx.refresh(src);
    const thickness = @min(@max(0, available), if (cell) 1 else @max(1, 8 * ctx.metrics.line / 20));
    const bounds = Bounds.init(@max(0, available - thickness), options, cell);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .group,
        .direction = if (horizontal) .row else .column,
        .width = options.width,
        .height = options.height,
        .clip_x = horizontal,
        .clip_y = !horizontal,
    });
    const divider = try ctx.make_id(@src(), .none);
    const inert = options.disabled or bounds.low == bounds.high;
    const hit = try element.interact(ctx, src, divider, .{
        .tab_index = options.tab_index,
        .tab = .field,
        .disabled = inert,
        .click = false,
    });
    const before = ratio.*;
    if (hit.focused) read_keys(ctx, src, ratio, bounds, options);
    if (hit.target) |target| {
        if (old) |box| try read_drag(ctx, src, ratio, bounds, options, box, target);
    }
    const position = bounds.clamp(bounds.available * ratio.*);
    const first: element.Sizing = .{ .fixed = if (cell) @round(position) else position };
    _ = try element.box_begin(ctx, @src(), .{
        .tag = options.first_tag,
        .direction = .column,
        .width = if (horizontal) first else .grow,
        .height = if (horizontal) .grow else first,
        .clip_x = true,
        .clip_y = true,
    });
    return .{
        .changed = before != ratio.*,
        .orientation = options.orientation,
        .thickness = thickness,
        .divider = divider,
        .hit = hit,
        .disabled = inert,
        .divider_tag = options.divider_tag,
        .second_tag = options.second_tag,
    };
}

/// Closes the first pane, draws the divider and opens the second pane.
pub fn split_next(ctx: *Context, frame: Frame) Error!void {
    ctx.close();
    const horizontal = frame.orientation == .horizontal;
    const cell = ctx.metrics.unit == .cell;
    const size: element.Sizing = .{ .fixed = frame.thickness };
    const dragging = ctx.drag.owner == frame.divider and ctx.drag.phase == .moving;
    const emphasized = frame.hit.ring or dragging;
    if (!frame.disabled and (frame.hit.hovered or dragging)) {
        ctx.extras.pointer = if (horizontal) .resize_horizontal else .resize_vertical;
    }
    const rule_px: f32 = if (cell)
        frame.thickness
    else if (emphasized or frame.hit.hovered)
        @min(frame.thickness, @max(1, @round(2 * ctx.metrics.line / 20)))
    else
        @min(frame.thickness, @max(1, @round(ctx.metrics.line / 20)));
    const rule_color: command.ColorToken = if (emphasized)
        .focus
    else if (frame.hit.hovered)
        .muted
    else
        .splitter;
    try element.box_open(ctx, frame.divider, .{
        .tag = frame.divider_tag,
        .semantic = .slider,
        .accessible_label = "Resize panes",
        .states = frame.hit.states(false, frame.disabled),
        .width = if (horizontal) size else .grow,
        .height = if (horizontal) .grow else size,
        .align_x = .center,
        .align_y = .center,
        .fill = if (cell) rule_color else .none,
    });
    if (!cell) {
        const rule_size: element.Sizing = .{ .fixed = rule_px };
        _ = try element.box_begin(ctx, @src(), .{
            .width = if (horizontal) rule_size else .grow,
            .height = if (horizontal) .grow else rule_size,
            .fill = rule_color,
        });
        ctx.close();
    }
    ctx.close();
    _ = try element.box_begin(ctx, @src(), .{
        .tag = frame.second_tag,
        .direction = .column,
        .width = .grow,
        .height = .grow,
        .clip_x = true,
        .clip_y = true,
    });
}

pub fn split_end(ctx: *Context) void {
    ctx.close();
    ctx.close();
}

fn read_keys(
    ctx: *Context,
    src: SourceLocation,
    ratio: *f32,
    bounds: Bounds,
    options: Options,
) void {
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    const horizontal = options.orientation == .horizontal;
    const step: f32 = if (ctx.metrics.unit == .cell) 1 else @floatFromInt(ctx.metrics.space(.md));
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        const position = bounds.clamp(bounds.available * ratio.*);
        const wanted = switch (key.code) {
            .left => if (horizontal) position - step else continue,
            .right => if (horizontal) position + step else continue,
            .up => if (!horizontal) position - step else continue,
            .down => if (!horizontal) position + step else continue,
            .home => bounds.low,
            .end => bounds.high,
            .enter => bounds.available * options.reset_ratio,
            else => continue,
        };
        ratio.* = bounds.clamp(wanted) / bounds.available;
        ctx.handle(event, src);
    }
}

fn read_drag(
    ctx: *Context,
    src: SourceLocation,
    ratio: *f32,
    bounds: Bounds,
    options: Options,
    box: metrics.Rect,
    target: context.Target,
) Error!void {
    const state = try ctx.state(DragState, target.id, 0, .{});
    const horizontal = options.orientation == .horizontal;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    var reset = false;
    for (events) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target, src) != .yes) continue;
        state.grab = if (horizontal)
            mouse.position.x - target.box.x
        else
            mouse.position.y - target.box.y;
        reset = mouse.clicks == 2;
    }
    const axis: drag.Axis = if (horizontal) .horizontal else .vertical;
    _ = drag.source(ctx, src, target, .splitter, axis);
    if (reset) {
        ratio.* = bounds.clamp(bounds.available * options.reset_ratio) / bounds.available;
    } else if (ctx.drag.owner == target.id) {
        if (ctx.drag.phase == .moving or ctx.drag.phase == .released) {
            const point = ctx.drag.position;
            const offset = if (horizontal) point.x - box.x else point.y - box.y;
            ratio.* = bounds.clamp(offset - state.grab) / bounds.available;
        }
    }
}
