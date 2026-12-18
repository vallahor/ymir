//! Draw in local coordinates, in cells or logical pixels. The last layout supplies the
//! size; the new layout places and clips the recorded drawing in Clay paint order.

const std = @import("std");
const clay = @import("clay.zig");
const command = @import("command.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const metrics = @import("metrics.zig");
const Id = @import("id.zig").Id;
const Key = @import("id.zig").Key;
const assert = std.debug.assert;
const Context = context.Context;
const Command = command.Command;
const Canvas = @This();

pub const Point = metrics.Point;
pub const Rect = metrics.Rect;
pub const Dash = command.Dash;
pub const Error = context.Error || error{ OutOfMemory, CanvasFull, InvalidGeometry };
pub const POINTS_MAX = 4096;
pub const OPS_MAX = 512;
pub const DEPTH_MAX = 8;
const CURVE_STEPS_MAX = 256;
const FRAME_POINTS_MAX = 64 * POINTS_MAX;
const COORDINATE_MAX = 1 << 20;
const MARKER = 0xCA40;

pub const CanvasOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    width: element.Sizing = .grow,
    height: element.Sizing = .grow,
    label: []const u8 = "",
};

pub const AreaOptions = struct {
    fill: command.ColorToken = .none,
    stroke: command.ColorToken = .none,
    fill_rgba: ?command.Rgba = null,
    stroke_rgba: ?command.Rgba = null,
    alpha: f32 = 1,
    stroke_width: f32 = 1,
};

pub const RectOptions = struct {
    fill: command.ColorToken = .none,
    stroke: command.ColorToken = .none,
    fill_rgba: ?command.Rgba = null,
    stroke_rgba: ?command.Rgba = null,
    alpha: f32 = 1,
    stroke_width: f32 = 1,
    radius: f32 = 0,
};

pub const LineOptions = struct {
    color: command.ColorToken = .text,
    color_rgba: ?command.Rgba = null,
    width: f32 = 1,
    dash: ?Dash = null,
};

pub const Anchor = enum { start, middle, end };
pub const Baseline = enum { top, middle, alphabetic, bottom };
pub const TextOptions = struct {
    role: metrics.TextRole = .ui,
    color: command.ColorToken = .text,
    anchor: Anchor = .start,
    baseline: Baseline = .top,
};

// The handle borrows the context only between begin and end. Keep it as a local value.
ctx: *Context,
id: Id,
last_box: ?Rect,

const Transform = struct {
    x: f32 = 0,
    y: f32 = 0,
    sx: f32 = 1,
    sy: f32 = 1,

    fn point(transform: Transform, p: Point) Point {
        return .{ .x = p.x * transform.sx + transform.x, .y = p.y * transform.sy + transform.y };
    }

    fn box(transform: Transform, bounds: Rect) Rect {
        const a = transform.point(.{ .x = bounds.x, .y = bounds.y });
        const b = transform.point(.{ .x = bounds.x + bounds.width, .y = bounds.y + bounds.height });
        return .{
            .x = @min(a.x, b.x),
            .y = @min(a.y, b.y),
            .width = @abs(b.x - a.x),
            .height = @abs(b.y - a.y),
        };
    }
};

const Active = struct {
    id: Id,
    first: u32,
    ops: u16 = 0,
    points: u16 = 0,
    transforms: [DEPTH_MAX + 1]Transform = undefined,
    depth: u8 = 0,
    clips: u8 = 0,
};

const Recording = struct { first: u32, end: u32, previous: ?Rect, src: std.lang.SourceLocation };

pub const FrameStorage = struct {
    gpa: std.mem.Allocator,
    ops: std.ArrayList(Command) = .empty,
    shapes: std.ArrayList(command.Shape) = .empty,
    points: std.ArrayList(Point) = .empty,
    recordings: std.ArrayList(Recording) = .empty,
    active: ?Active = null,

    pub fn reset(storage: *FrameStorage) void {
        storage.ops.clearRetainingCapacity();
        storage.shapes.clearRetainingCapacity();
        storage.points.clearRetainingCapacity();
        storage.recordings.clearRetainingCapacity();
        storage.active = null;
    }

    pub fn deinit(storage: *FrameStorage) void {
        storage.ops.deinit(storage.gpa);
        storage.shapes.deinit(storage.gpa);
        storage.points.deinit(storage.gpa);
        storage.recordings.deinit(storage.gpa);
    }
};

/// Opens a canvas leaf. Draw only with the returned handle, then call canvas_end.
pub fn canvas_begin(
    ctx: *Context,
    src: std.lang.SourceLocation,
    options: CanvasOptions,
) Error!Canvas {
    const storage = &ctx.canvas;
    assert(storage.active == null);
    if (storage.recordings.items.len >= ctx.options.elements_max) return error.CanvasFull;
    try storage.recordings.ensureUnusedCapacity(storage.gpa, 1);
    const id = try ctx.make_id(src, options.key);
    const previous = ctx.box_of(id);
    if (previous == null) ctx.refresh(src);
    // Retained views cannot replay references to a previous frame's point table.
    ctx.views.mark_live();
    const token = MARKER + storage.recordings.items.len;
    const first: u32 = @intCast(storage.ops.items.len);
    const data: command.UserData = .{
        .semantic = .image,
        .label = try ctx.add_text(options.label),
        .tag = try ctx.add_tag(id, options.tag),
    };
    try ctx.open(id, .{
        .layout = .{ .sizing = .{
            .width = element.sizing_axis(options.width),
            .height = element.sizing_axis(options.height),
        } },
        .custom = .{ .custom_data = @ptrFromInt(token) },
    }, data);
    storage.recordings.appendAssumeCapacity(.{
        .first = first,
        .end = first,
        .previous = previous,
        .src = src,
    });
    storage.active = .{ .id = id, .first = first };
    storage.active.?.transforms[0] = .{};
    return .{ .ctx = ctx, .id = id, .last_box = previous };
}

pub fn canvas_end(ctx: *Context) void {
    const storage = &ctx.canvas;
    const active = active_of(ctx, ctx.scope.getLast());
    assert(active.depth == 0);
    assert(active.clips == 0);
    const recording = &storage.recordings.items[storage.recordings.items.len - 1];
    assert(recording.first == active.first);
    recording.end = @intCast(storage.ops.items.len);
    storage.active = null;
    ctx.close();
}

/// Screen-space box from the last layout. Use its width and height for local drawing.
pub fn rect(canvas: Canvas) ?Rect {
    return canvas.last_box;
}

fn active_of(ctx: *Context, id: Id) *Active {
    assert(ctx.in_frame);
    const active = &ctx.canvas.active.?;
    assert(active.id == id);
    return active;
}

fn reserve(canvas: Canvas, commands: u16, pending_clips: u8, points: usize) Error!void {
    const active = active_of(canvas.ctx, canvas.id);
    if (1 + pending_clips > OPS_MAX - active.ops or points > POINTS_MAX - active.points)
        return error.CanvasFull;
    if (canvas.last_box == null) return;
    const storage = &canvas.ctx.canvas;
    const needed = @as(usize, commands) + pending_clips;
    if (storage.ops.items.len + needed > canvas.ctx.options.commands_max or
        storage.points.items.len + points > FRAME_POINTS_MAX) return error.CanvasFull;
    try storage.ops.ensureUnusedCapacity(storage.gpa, needed);
    try storage.points.ensureUnusedCapacity(storage.gpa, points);
}

fn count(canvas: Canvas, points: usize) void {
    const active = active_of(canvas.ctx, canvas.id);
    active.ops += 1;
    active.points += @intCast(points);
    assert(active.ops <= OPS_MAX);
    assert(active.points <= POINTS_MAX);
}

fn transform_of(canvas: Canvas) Transform {
    const active = active_of(canvas.ctx, canvas.id);
    return active.transforms[active.depth];
}

pub fn transform_push(canvas: Canvas) Error!void {
    const active = active_of(canvas.ctx, canvas.id);
    if (active.depth == DEPTH_MAX) return error.CanvasFull;
    try canvas.reserve_draw(0, 0);
    active.transforms[active.depth + 1] = active.transforms[active.depth];
    active.depth += 1;
    canvas.count(0);
}

pub fn transform_pop(canvas: Canvas) void {
    const active = active_of(canvas.ctx, canvas.id);
    assert(active.depth > 0);
    active.depth -= 1;
}

pub fn translate(canvas: Canvas, x: f32, y: f32) Error!void {
    const active = active_of(canvas.ctx, canvas.id);
    const transform = &active.transforms[active.depth];
    const origin = transform.point(.{ .x = x, .y = y });
    if (!valid_point(origin)) return error.InvalidGeometry;
    try canvas.reserve_draw(0, 0);
    transform.x = origin.x;
    transform.y = origin.y;
    canvas.count(0);
}

pub fn scale(canvas: Canvas, x: f32, y: f32) Error!void {
    const active = active_of(canvas.ctx, canvas.id);
    const transform = &active.transforms[active.depth];
    const sx = transform.sx * x;
    const sy = transform.sy * y;
    if (!valid_point(.{ .x = sx, .y = sy }) or sx == 0 or sy == 0) return error.InvalidGeometry;
    try canvas.reserve_draw(0, 0);
    transform.sx = sx;
    transform.sy = sy;
    canvas.count(0);
}

pub fn clip_push(canvas: Canvas, bounds: Rect) Error!void {
    const active = active_of(canvas.ctx, canvas.id);
    if (active.clips == DEPTH_MAX) return error.CanvasFull;
    if (!valid_rect(bounds)) return error.InvalidGeometry;
    const box = canvas.transform_of().box(bounds);
    if (!valid_rect(box)) return error.InvalidGeometry;
    // Reserve each pop with its push so a full canvas can always close its clips.
    try canvas.reserve(1, active.clips + 1, 0);
    active.clips += 1;
    canvas.count(0);
    if (canvas.last_box == null) return;
    canvas.ctx.canvas.ops.appendAssumeCapacity(scissor(box));
}

pub fn clip_pop(canvas: Canvas) void {
    const active = active_of(canvas.ctx, canvas.id);
    assert(active.clips > 0);
    active.clips -= 1;
    canvas.count(0);
    if (canvas.last_box == null) return;
    canvas.ctx.canvas.ops.appendAssumeCapacity(.{ .box = .{}, .kind = .scissor_end });
}

fn scissor(box: Rect) Command {
    return .{ .box = box, .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } } };
}

fn reserve_draw(canvas: Canvas, ops: u16, points: usize) Error!void {
    return canvas.reserve(ops, active_of(canvas.ctx, canvas.id).clips, points);
}

pub fn line(canvas: Canvas, a: Point, b: Point, options: LineOptions) Error!void {
    return canvas.path(.line, &.{ a, b }, line_paint(options));
}

pub fn polyline(canvas: Canvas, points: []const Point, options: LineOptions) Error!void {
    return canvas.path(.polyline, points, line_paint(options));
}

pub fn polygon(canvas: Canvas, points: []const Point, options: AreaOptions) Error!void {
    return canvas.path(.polygon, points, area_paint(options));
}

pub fn circle(canvas: Canvas, center: Point, radius: f32, options: AreaOptions) Error!void {
    return canvas.curve(.circle, center, radius, 0, std.math.tau, area_paint(options));
}

/// Angles in radians, starting at the right and increasing clockwise. At most one turn.
pub fn arc(
    canvas: Canvas,
    center: Point,
    radius: f32,
    start: f32,
    sweep: f32,
    options: LineOptions,
) Error!void {
    var paint = line_paint(options);
    paint.closed = @abs(sweep) >= std.math.tau;
    return canvas.curve(.arc, center, radius, start, sweep, paint);
}

fn curve(
    canvas: Canvas,
    kind: command.ShapeKind,
    center: Point,
    radius: f32,
    start: f32,
    sweep: f32,
    paint: command.ShapePaint,
) Error!void {
    if (!valid_point(center) or !positive(radius) or !std.math.isFinite(start) or
        !std.math.isFinite(sweep)) return error.InvalidGeometry;
    if (radius == 0 or sweep == 0) return;
    const turn = std.math.clamp(sweep, -std.math.tau, std.math.tau);
    const steps = curve_steps(canvas, radius, turn);
    const len = if (paint.closed) steps else steps + 1;
    var points: [CURVE_STEPS_MAX + 1]Point = undefined;
    for (points[0..len], 0..) |*point, index| {
        const part = @as(f32, @floatFromInt(index)) / @as(f32, @floatFromInt(steps));
        point.* = radial(center, radius, @mod(start, std.math.tau) + turn * part);
    }
    return canvas.path(kind, points[0..len], paint);
}

fn curve_steps(canvas: Canvas, radius: f32, sweep: f32) usize {
    const transform = canvas.transform_of();
    const size = radius * @max(@abs(transform.sx), @abs(transform.sy));
    return @intFromFloat(std.math.clamp(@ceil(@abs(sweep) * @sqrt(size)), 8, CURVE_STEPS_MAX));
}

fn radial(center: Point, radius: f32, angle: f32) Point {
    return .{ .x = center.x + radius * @cos(angle), .y = center.y + radius * @sin(angle) };
}

/// Draws a rectangle. `rect()` without arguments is the last layout query.
pub fn draw_rect(canvas: Canvas, bounds: Rect, options: RectOptions) Error!void {
    if (!valid_rect(bounds) or !positive(options.radius)) return error.InvalidGeometry;
    if (bounds.width == 0 or bounds.height == 0) return;
    const paint = area_paint(.{
        .fill = options.fill,
        .stroke = options.stroke,
        .fill_rgba = options.fill_rgba,
        .stroke_rgba = options.stroke_rgba,
        .alpha = options.alpha,
        .stroke_width = options.stroke_width,
    });
    const radius = @min(options.radius, @min(bounds.width, bounds.height) / 2);
    const transform = canvas.transform_of();
    const has_stroke = paint.stroke != .none or paint.stroke_rgba != null;
    if (std.meta.eql(transform, Transform{}) and
        (!has_stroke or (paint.width == @floor(paint.width) and paint.width <= 65535)))
        return canvas.native_rect(bounds, radius, paint);

    const x = bounds.x;
    const y = bounds.y;
    const right = x + bounds.width;
    const bottom = y + bounds.height;
    if (radius == 0) return canvas.path(.rect, &.{
        .{ .x = x, .y = y },          .{ .x = right, .y = y },
        .{ .x = right, .y = bottom }, .{ .x = x, .y = bottom },
    }, paint);
    const centers = [_]Point{
        .{ .x = right - radius, .y = y + radius },
        .{ .x = right - radius, .y = bottom - radius },
        .{ .x = x + radius, .y = bottom - radius },
        .{ .x = x + radius, .y = y + radius },
    };
    const quarter: f32 = std.math.tau / 4.0;
    const steps = @divFloor(curve_steps(canvas, radius, quarter), 4);
    var points: [CURVE_STEPS_MAX + 4]Point = undefined;
    for (centers, 0..) |center, corner| {
        for (0..steps + 1) |step| {
            const part = @as(f32, @floatFromInt(step)) / @as(f32, @floatFromInt(steps));
            const angle = (@as(f32, @floatFromInt(corner)) + part - 1) * quarter;
            points[corner * (steps + 1) + step] = radial(center, radius, angle);
        }
    }
    return canvas.path(.rect, points[0 .. 4 * (steps + 1)], paint);
}

fn native_rect(canvas: Canvas, box: Rect, radius: f32, paint: command.ShapePaint) Error!void {
    if (!valid_paint(paint)) return error.InvalidGeometry;
    const fill = (paint.fill != .none or paint.fill_rgba != null) and paint.alpha > 0;
    const stroke = (paint.stroke != .none or paint.stroke_rgba != null) and paint.width > 0;
    try canvas.reserve_draw(@as(u16, @intFromBool(fill)) + @intFromBool(stroke), 0);
    if (canvas.last_box != null and (fill or stroke)) {
        const data = try canvas.paint_data(.{ .color = paint.fill, .border_color = paint.stroke });
        const storage = &canvas.ctx.canvas;
        if (fill) storage.ops.appendAssumeCapacity(.{ .box = box, .data = data, .kind = .{
            .rectangle = .{ .color = canvas.fill_color(paint), .radius = radius },
        } });
        if (stroke) {
            const w: u16 = @intFromFloat(paint.width);
            storage.ops.appendAssumeCapacity(.{ .box = box, .data = data, .kind = .{ .border = .{
                .color = canvas.stroke_color(paint),
                .width = .{ .left = w, .right = w, .top = w, .bottom = w },
                .radius = radius,
            } } });
        }
    }
    canvas.count(0);
}

pub fn text(canvas: Canvas, point: Point, bytes: []const u8, options: TextOptions) Error!void {
    const anchor = canvas.transform_of().point(point);
    if (!valid_point(anchor)) return error.InvalidGeometry;
    try canvas.reserve_draw(1, 0);
    if (canvas.last_box != null and bytes.len > 0 and options.color != .none) {
        const span = try canvas.ctx.add_text(bytes);
        const size = canvas.ctx.text_size(options.role, bytes);
        const data = try canvas.paint_data(.{ .role = options.role, .color = options.color });
        const box: Rect = .{
            .x = anchor.x - switch (options.anchor) {
                .start => @as(f32, 0),
                .middle => size.width / 2,
                .end => size.width,
            },
            .y = anchor.y - switch (options.baseline) {
                .top => @as(f32, 0),
                .middle => size.height / 2,
                .alphabetic => if (canvas.ctx.metrics.unit == .cell) 0 else baseline_of(
                    canvas.ctx,
                    options.role,
                    size.height,
                ),
                .bottom => size.height,
            },
            .width = size.width,
            .height = size.height,
        };
        canvas.ctx.canvas.ops.appendAssumeCapacity(.{
            .box = box,
            .data = data,
            .kind = .{ .text = .{
                .text = span,
                .color = canvas.ctx.options.theme.rgba(options.color),
            } },
        });
    }
    canvas.count(0);
}

fn baseline_of(ctx: *const Context, role: metrics.TextRole, height: f32) f32 {
    const cap = ctx.cap_ink(role, .{ .height = height }) orelse return height * 0.8;
    return cap.bottom;
}

fn paint_data(canvas: Canvas, data: command.UserData) Error!command.DataIndex {
    const ctx = canvas.ctx;
    if (ctx.data.items.len == ctx.options.elements_max) return error.ElementsFull;
    const index: u32 = @intCast(ctx.data.items.len);
    ctx.data.appendAssumeCapacity(data);
    return @fromBackingInt(index);
}

fn path(
    canvas: Canvas,
    kind: command.ShapeKind,
    points: []const Point,
    input: command.ShapePaint,
) Error!void {
    try canvas.reserve_draw(1, points.len);
    const transform = canvas.transform_of();
    var paint = input;
    // Scale pen and dash lengths with the geometric mean of the two axes.
    const pen_scale = @sqrt(@abs(transform.sx * transform.sy));
    paint.width *= pen_scale;
    if (paint.dash) |*dash| {
        dash.on *= pen_scale;
        dash.off *= pen_scale;
    }
    if (!valid_paint(paint)) return error.InvalidGeometry;
    const visible = canvas.last_box != null and points.len >= 2 and
        (paint.fill != .none or paint.stroke != .none);
    if (!visible) {
        canvas.count(points.len);
        return;
    }
    const storage = &canvas.ctx.canvas;
    const first: u32 = @intCast(storage.points.items.len);
    var lo: Point = .{ .x = COORDINATE_MAX, .y = COORDINATE_MAX };
    var hi: Point = .{ .x = -COORDINATE_MAX, .y = -COORDINATE_MAX };
    // Validate before changing the length; an error never leaves a partial path.
    const transformed = storage.points.allocatedSlice()[first..][0..points.len];
    for (points, transformed) |point, *out| {
        out.* = transform.point(point);
        if (!valid_point(out.*)) return error.InvalidGeometry;
        lo = .{ .x = @min(lo.x, out.x), .y = @min(lo.y, out.y) };
        hi = .{ .x = @max(hi.x, out.x), .y = @max(hi.y, out.y) };
    }
    const pad = if (paint.stroke == .none and paint.stroke_rgba == null) 0 else paint.width / 2;
    const box: Rect = .{
        .x = lo.x - pad,
        .y = lo.y - pad,
        .width = hi.x - lo.x + 2 * pad,
        .height = hi.y - lo.y + 2 * pad,
    };
    try storage.shapes.ensureUnusedCapacity(storage.gpa, 1);
    for (transformed) |*point| {
        point.x -= box.x;
        point.y -= box.y;
    }
    storage.points.items.len += points.len;
    const index: u32 = @intCast(storage.shapes.items.len);
    storage.shapes.appendAssumeCapacity(.{
        .kind = kind,
        .points = .{ .start = first, .len = @intCast(points.len) },
        .paint = paint,
        .fill = canvas.fill_color(paint),
        .stroke = canvas.stroke_color(paint),
    });
    storage.ops.appendAssumeCapacity(.{ .box = box, .kind = .{ .shape = @fromBackingInt(index) } });
    canvas.count(points.len);
}

fn fill_color(canvas: Canvas, paint: command.ShapePaint) command.Rgba {
    var fill = paint.fill_rgba orelse canvas.ctx.options.theme.rgba(paint.fill);
    fill.a = @intFromFloat(@round(@as(f32, @floatFromInt(fill.a)) * paint.alpha));
    return fill;
}

fn stroke_color(canvas: Canvas, paint: command.ShapePaint) command.Rgba {
    return paint.stroke_rgba orelse canvas.ctx.options.theme.rgba(paint.stroke);
}

fn area_paint(options: AreaOptions) command.ShapePaint {
    return .{
        .fill = options.fill,
        .stroke = options.stroke,
        .fill_rgba = options.fill_rgba,
        .stroke_rgba = options.stroke_rgba,
        .alpha = options.alpha,
        .width = options.stroke_width,
        .closed = true,
    };
}

fn line_paint(options: LineOptions) command.ShapePaint {
    return .{
        .stroke = options.color,
        .stroke_rgba = options.color_rgba,
        .width = options.width,
        .dash = options.dash,
    };
}

fn positive(value: f32) bool {
    return value >= 0 and value <= COORDINATE_MAX;
}

fn valid_point(p: Point) bool {
    return positive(@abs(p.x)) and positive(@abs(p.y));
}

fn valid_rect(box: Rect) bool {
    return positive(box.width) and positive(box.height) and
        valid_point(.{ .x = box.x, .y = box.y }) and
        valid_point(.{ .x = box.x + box.width, .y = box.y + box.height });
}

fn valid_paint(paint: command.ShapePaint) bool {
    if (!positive(paint.width) or !(paint.alpha >= 0 and paint.alpha <= 1)) return false;
    if (paint.dash) |dash| {
        if (!positive(dash.on) or !positive(dash.off)) return false;
        if (dash.on == 0 or dash.off == 0) return false;
    }
    return true;
}

/// Expand in layout order, using the new placement and keeping the parent's scissor active.
pub fn draw_marker(ctx: *Context, source: *const clay.RenderCommand) context.Error!bool {
    if (source.command_type != .custom or source.user_data == null) return false;
    const bounds = source.bounding_box;
    const box: Rect = .{
        .x = bounds.x,
        .y = bounds.y,
        .width = bounds.width,
        .height = bounds.height,
    };
    return draw_marker_box(ctx, source.render_data.custom.custom_data, box, source.z_index);
}

/// Expand recorded canvas ops directly for a custom marker at `box` and `z` (Clay or Levi).
pub fn draw_marker_box(
    ctx: *Context,
    custom_data: ?*anyopaque,
    box: Rect,
    z: i16,
) context.Error!bool {
    const token = @intFromPtr(custom_data);
    if (token < MARKER or token - MARKER >= ctx.canvas.recordings.items.len) return false;
    const record = ctx.canvas.recordings.items[token - MARKER];
    if (record.previous) |old| {
        if (old.width != box.width or old.height != box.height) ctx.refresh(record.src);
    }
    if (record.first == record.end) return true;
    const count_ops = record.end - record.first;
    if (ctx.commands.items.len + count_ops + 2 > ctx.options.commands_max)
        return error.CommandsFull;
    var clip = scissor(box);
    clip.z = z;
    ctx.commands.appendAssumeCapacity(clip);
    for (ctx.canvas.ops.items[record.first..record.end]) |op| {
        var item = op;
        item.z = clip.z;
        if (item.kind != .scissor_end) {
            item.box.x += box.x;
            item.box.y += box.y;
        }
        ctx.commands.appendAssumeCapacity(item);
    }
    ctx.commands.appendAssumeCapacity(.{ .box = .{}, .z = clip.z, .kind = .scissor_end });
    return true;
}
