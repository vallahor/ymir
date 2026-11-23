//! Value sliders: one value on a track (`slider`, `slider_int`) and a range with two thumbs
//! (`range_slider`). A press on the track jumps the value and takes the capture, a drag moves
//! it, and the release ends it; the keys step the value while a thumb holds the focus. The look
//! follows the reference slider: a 4 px track in a 20 px box, a 16 px round knob, the part
//! before the knob filled. In cells the track is a line of ─ with a ● knob and ━ for the
//! filled part.

const std = @import("std");
const metrics = @import("metrics.zig");
const command = @import("command.zig");
const event_file = @import("event.zig");
const id_file = @import("id.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const style_file = @import("style.zig");

const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const Key = id_file.Key;
const ColorToken = command.ColorToken;
const States = style_file.States;
const SourceLocation = std.lang.SourceLocation;

const assert = std.debug.assert;

/// The sizes in logical pixels at scale 1 (a line of 20); they scale with `metrics.line`.
const box_points: f32 = 20;
const track_points: f32 = 4;
const knob_points: f32 = 16;
const width_points: f32 = 160;
/// The default width in cells.
const width_columns: f32 = 16;
/// The widest line in cells: the line is built in a buffer of this many glyphs.
const columns_max = 256;
/// The bytes of one line glyph (─ and ━).
const glyph_bytes = 3;
/// A key on a continuous slider moves this part of the range.
const continuous_steps: f64 = 100;
/// PageUp and PageDown move this many steps.
const page_steps: f64 = 10;

pub const SliderOptions = struct {
    accessible_label: []const u8 = "",
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    min: f32 = 0,
    max: f32 = 1,
    /// 0: continuous.
    step: f32 = 0,
    /// Null: 160 px at scale 1, 16 columns in cells.
    width: ?element.Sizing = null,
};

pub const SliderIntOptions = struct {
    accessible_label: []const u8 = "",
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    min: i32 = 0,
    max: i32 = 100,
    step: i32 = 1,
    width: ?element.Sizing = null,
};

pub const RangeSliderOptions = struct {
    accessible_label: []const u8 = "",
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    min: f32 = 0,
    max: f32 = 1,
    /// 0: continuous.
    step: f32 = 0,
    width: ?element.Sizing = null,
};

/// The options that every slider shares.
const Common = struct {
    accessible_label: []const u8,
    key: Key,
    tag: []const u8,
    disabled: bool,
    tab_index: u16,
    width: ?element.Sizing,
};

/// The values a slider takes: from `min` to `max`, on the steps of `step` (0: continuous).
const Range = struct {
    min: f64,
    max: f64,
    step: f64,

    fn init(min: f64, max: f64, step: f64) Range {
        assert(max > min);
        assert(step >= 0);
        return .{ .min = min, .max = max, .step = step };
    }

    /// The value in the range, on a step.
    fn fit(range: Range, value: f64) f64 {
        if (std.math.isNan(value)) return range.min;
        var result = std.math.clamp(value, range.min, range.max);
        if (range.step > 0) {
            const steps = @round((result - range.min) / range.step);
            result = @min(range.min + steps * range.step, range.max);
        }
        assert(result >= range.min);
        assert(result <= range.max);
        return result;
    }

    /// Where `value` is on the track: 0 at `min`, 1 at `max`.
    fn part_of(range: Range, value: f64) f32 {
        return @floatCast((range.fit(value) - range.min) / (range.max - range.min));
    }

    fn at_part(range: Range, part: f64) f64 {
        return range.fit(range.min + std.math.clamp(part, 0, 1) * (range.max - range.min));
    }

    fn key_step(range: Range) f64 {
        return if (range.step > 0) range.step else (range.max - range.min) / continuous_steps;
    }

    fn moved(range: Range, value: f64, move: Move) f64 {
        const step = range.key_step();
        return range.fit(switch (move) {
            .less => value - step,
            .more => value + step,
            .page_less => value - step * page_steps,
            .page_more => value + step * page_steps,
            .first => range.min,
            .last => range.max,
        });
    }
};

/// What a key does to the value of a focused thumb.
const Move = enum(u8) { less, more, page_less, page_more, first, last };

/// The move of an unused key with no modifiers; the key is then taken.
fn take_key(ctx: *Context, src: SourceLocation, event: *event_file.Event) ?Move {
    if (event.handled) return null;
    const key = switch (event.data) {
        .key => |key| key,
        else => return null,
    };
    if (!key.mods.is_none()) return null;
    const move: Move = switch (key.code) {
        .left, .down => .less,
        .right, .up => .more,
        .page_down => .page_less,
        .page_up => .page_more,
        .home => .first,
        .end => .last,
        else => return null,
    };
    ctx.handle(event, src);
    return move;
}

/// What a pointer event does to the slider that `target` is.
const PointerStep = union(enum) {
    /// The value goes to the pointer x.
    to: f32,
    release,
};

/// The left presses on the slider, the left releases and the drags of its capture; the event is
/// then taken. A press takes the capture; a release ends it.
fn take_pointer(
    ctx: *Context,
    src: SourceLocation,
    event: *event_file.Event,
    target: context.Target,
) ?PointerStep {
    switch (event.data) {
        .mouse => |mouse| {
            if (mouse.button != .left) return null;
            if (mouse.action == .release and ctx.capture != target.id) return null;
            if (ctx.match(event, target, @src()) != .yes) return null;
            ctx.handle(event, src);
            switch (mouse.action) {
                .press => {
                    ctx.capture_set(target.id);
                    return .{ .to = mouse.position.x };
                },
                .release => {
                    ctx.capture_release(target.id);
                    return .release;
                },
            }
        },
        .motion => |motion| {
            if (ctx.capture != target.id) return null;
            if (ctx.match(event, target, @src()) != .yes) return null;
            ctx.handle(event, src);
            return .{ .to = motion.position.x };
        },
        else => return null,
    }
}

/// The sizes of a slider in the frame's unit.
const Geometry = struct {
    width: f32,
    height: f32,
    track: f32,
    knob: f32,

    /// The way of one knob: the width less the knobs.
    fn travel(geometry: Geometry, knobs: f32) f32 {
        return @max(0, geometry.width - knobs * geometry.knob);
    }

    /// The part of the way at the pointer x; the knob center follows the pointer.
    fn part_at(geometry: Geometry, x: f32, start: f32, knobs: f32) f64 {
        const way = geometry.travel(knobs);
        if (way <= 0) return 0;
        return std.math.clamp((x - start - geometry.knob / 2) / way, 0, 1);
    }

    /// The length of the way to `part`, on whole units in cells and pixels.
    fn offset(geometry: Geometry, part: f32, knobs: f32) f32 {
        return @round(part * geometry.travel(knobs));
    }
};

fn geometry_of(ctx: *const Context, id: Id, width: ?element.Sizing) Geometry {
    const pixel = ctx.metrics.unit == .pixel;
    const scale = ctx.metrics.line / 20;
    const fallback = if (pixel) width_points * scale else width_columns;
    const sizing = width orelse element.Sizing{ .fixed = fallback };
    var whole = switch (sizing) {
        .fixed => |fixed| fixed,
        else => if (ctx.box_of(id)) |box| box.width else fallback,
    };
    if (!pixel) whole = std.math.clamp(@floor(whole), 1, columns_max);
    assert(whole >= 0);
    return .{
        .width = whole,
        .height = if (pixel) box_points * scale else ctx.metrics.line,
        .track = if (pixel) track_points * scale else ctx.metrics.line,
        .knob = if (pixel) knob_points * scale else 1,
    };
}

/// The colors of a slider from its style: the track, the filled part, the knob and the ring.
const Paint = struct {
    track: ColorToken,
    filled: ColorToken,
    thumb: ColorToken,
    ring: ColorToken,

    fn of(ctx: *const Context, states: States) Paint {
        const style = ctx.options.theme.style_of(.slider);
        const base: States = .{ .disabled = states.disabled };
        var on = base;
        on.on = true;
        var focused = base;
        focused.focus = true;
        const hot = (states.hover or states.active) and !states.disabled;
        const ring = style.resolve(focused).border;
        return .{
            .track = style.resolve(base).fill,
            .filled = if (hot) .accent else style.resolve(on).fill,
            .thumb = style.resolve(base).text,
            .ring = if (ring == .none) .focus else ring,
        };
    }
};

/// One part of the line: a track piece of `length`, or a knob.
const Part = union(enum) {
    line: struct { length: f32, color: ColorToken, filled: bool = false },
    /// A null id: the knob takes one in the scope of the slider box.
    knob: struct { id: ?Id, color: ColorToken, ring: ?ColorToken, box: element.BoxOptions },
};

/// The slider box and its parts, from left to right.
fn draw(
    ctx: *Context,
    id: Id,
    geometry: Geometry,
    sizing: ?element.Sizing,
    box: element.BoxOptions,
    parts: []const Part,
) Error!void {
    assert(parts.len <= 5);
    var options = box;
    options.width = sizing orelse .{ .fixed = geometry.width };
    options.height = .{ .fixed = geometry.height };
    options.align_y = .center;
    try element.box_open(ctx, id, options);
    for (parts, 0..) |part, index| {
        switch (part) {
            .line => |line| try draw_line(ctx, geometry, line, index),
            .knob => |knob| {
                const knob_id = knob.id orelse try ctx.make_id(@src(), .none);
                try draw_knob(ctx, geometry, knob_id, knob.color, knob.ring, knob.box);
            },
        }
    }
    ctx.close();
}

fn draw_line(
    ctx: *Context,
    geometry: Geometry,
    line: @FieldType(Part, "line"),
    index: usize,
) Error!void {
    const length = line.length;
    const color = line.color;
    if (length <= 0) return;
    const key: Key = .{ .number = index };
    if (ctx.metrics.unit == .pixel) {
        _ = try element.box_begin(ctx, @src(), .{
            .key = key,
            .width = .{ .fixed = length },
            .height = .{ .fixed = geometry.track },
            .radius = .pill,
            .fill = color,
        });
        element.box_end(ctx);
        return;
    }
    const count: usize = @intFromFloat(@min(length, columns_max));
    assert(count <= columns_max);
    const glyph = if (line.filled) "━" else "─";
    var bytes: [columns_max * glyph_bytes]u8 = undefined;
    for (0..count) |at| @memcpy(bytes[at * glyph_bytes ..][0..glyph_bytes], glyph);
    _ = try element.label(ctx, @src(), bytes[0 .. count * glyph_bytes], .{
        .key = key,
        .color = color,
        .wrap = .none,
    });
}

fn draw_knob(
    ctx: *Context,
    geometry: Geometry,
    id: Id,
    color: ColorToken,
    ring: ?ColorToken,
    box: element.BoxOptions,
) Error!void {
    var options = box;
    if (ctx.metrics.unit == .pixel) {
        options.width = .{ .fixed = geometry.knob };
        options.height = .{ .fixed = geometry.knob };
        options.radius = .pill;
        options.fill = color;
        options.overlay_border = true;
        if (ring) |ring_color| {
            options.border = .focus;
            options.border_color = ring_color;
        }
        try element.box_open(ctx, id, options);
        ctx.close();
        return;
    }
    try element.box_open(ctx, id, options);
    _ = try element.label(ctx, @src(), "●", .{ .color = ring orelse color, .wrap = .none });
    ctx.close();
}

/// One value on a track: a press jumps it, a drag moves it; Left/Down and Right/Up step it,
/// PageDown and PageUp move 10 steps, Home and End go to `min` and `max`. The value stays in
/// the range, on a step. True when the value changed.
pub fn slider(ctx: *Context, src: SourceLocation, value: *f32, options: SliderOptions) Error!bool {
    var wide: f64 = value.*;
    const range: Range = .init(options.min, options.max, options.step);
    const changed = try slider_value(ctx, src, &wide, range, .{
        .accessible_label = options.accessible_label,
        .key = options.key,
        .tag = options.tag,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .width = options.width,
    });
    value.* = @floatCast(wide);
    return changed;
}

/// A slider of whole numbers; `step` is at least 1.
pub fn slider_int(
    ctx: *Context,
    src: SourceLocation,
    value: *i32,
    options: SliderIntOptions,
) Error!bool {
    assert(options.step >= 1);
    var wide: f64 = @floatFromInt(value.*);
    const range: Range = .init(
        @floatFromInt(options.min),
        @floatFromInt(options.max),
        @floatFromInt(options.step),
    );
    const changed = try slider_value(ctx, src, &wide, range, .{
        .accessible_label = options.accessible_label,
        .key = options.key,
        .tag = options.tag,
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .width = options.width,
    });
    value.* = @intFromFloat(@round(wide));
    return changed;
}

fn slider_value(
    ctx: *Context,
    src: SourceLocation,
    value: *f64,
    range: Range,
    options: Common,
) Error!bool {
    const before = value.*;
    value.* = range.fit(value.*);
    const id = try ctx.make_id(src, options.key);
    const hit = try element.interact(ctx, src, id, .{
        .disabled = options.disabled,
        .tab_index = options.tab_index,
        .click = false,
    });
    const geometry = geometry_of(ctx, id, options.width);
    if (hit.target) |target| {
        for (ctx.frame_events()) |*event| {
            if (take_pointer(ctx, src, event, target)) |step| switch (step) {
                .to => |x| value.* = range.at_part(geometry.part_at(x, target.box.x, 1)),
                .release => {},
            };
        }
    }
    if (hit.focused) {
        for (ctx.frame_events()) |*event| {
            if (take_key(ctx, src, event)) |move| value.* = range.moved(value.*, move);
        }
    }
    const states: States = .{
        .hover = hit.hovered,
        .active = ctx.capture == id and ctx.pointer_down,
        .focus = hit.ring,
        .disabled = options.disabled,
    };
    const paint: Paint = .of(ctx, states);
    const filled = geometry.offset(range.part_of(value.*), 1);
    const parts = [_]Part{
        .{ .line = .{ .length = filled, .color = paint.filled, .filled = true } },
        .{ .knob = .{
            .id = null,
            .color = paint.thumb,
            .ring = if (hit.ring) paint.ring else null,
            .box = .{},
        } },
        .{ .line = .{ .length = geometry.travel(1) - filled, .color = paint.track } },
    };
    try draw(ctx, id, geometry, options.width, .{
        .tag = options.tag,
        .semantic = .slider,
        .accessible_label = options.accessible_label,
        .states = states,
    }, &parts);
    if (hit.target == null and options.width != null and options.width.? != .fixed) {
        // The first frame has no width yet: the next one places the knob.
        ctx.refresh(src);
    }
    return value.* != before;
}

/// The thumb that a press or a drag moves.
const Thumb = enum(u8) { low, high };

const RangeState = struct {
    dragged: Thumb = .low,
};

/// Two values on one track: each thumb is a tab stop with the keys of `slider`, and the thumbs
/// never cross. A press moves the nearer thumb and takes the capture; a drag moves it. True
/// when a value changed.
pub fn range_slider(
    ctx: *Context,
    src: SourceLocation,
    low: *f32,
    high: *f32,
    options: RangeSliderOptions,
) Error!bool {
    const range: Range = .init(options.min, options.max, options.step);
    const before_low = low.*;
    const before_high = high.*;
    var low_value = range.fit(low.*);
    var high_value = @max(low_value, range.fit(high.*));
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(RangeState, id, 0, .{});
    const geometry = geometry_of(ctx, id, options.width);
    const target = if (options.disabled) null else ctx.target_of(id);
    const hovered = if (target) |box| ctx.hovered(box) else false;
    // The thumbs take their ids in the scope of the slider box: open it first.
    const box: element.BoxOptions = .{
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .states = .{ .hover = hovered, .disabled = options.disabled },
        .width = options.width orelse .{ .fixed = geometry.width },
        .height = .{ .fixed = geometry.height },
        .align_y = .center,
    };
    try element.box_open(ctx, id, box);
    const low_id = try ctx.make_id(@src(), .none);
    const high_id = try ctx.make_id(@src(), .none);
    var low_ring = false;
    var high_ring = false;
    if (!options.disabled) {
        low_ring = (try ctx.tab_stop(low_id, .stop, options.tab_index)).ring;
        high_ring = (try ctx.tab_stop(high_id, .stop, options.tab_index)).ring;
    }
    if (target) |slider_box| {
        if (first_press(ctx, slider_box)) |x| {
            const low_center = slider_box.box.x + geometry.offset(range.part_of(low_value), 2) +
                geometry.knob / 2;
            const high_center = slider_box.box.x + geometry.knob +
                geometry.offset(range.part_of(high_value), 2) + geometry.knob / 2;
            state.dragged = if (x >= (low_center + high_center) / 2) .high else .low;
            const thumb_id = switch (state.dragged) {
                .low => low_id,
                .high => high_id,
            };
            if (ctx.take_focus(.{
                .id = thumb_id,
                .box = slider_box.box,
                .clip = slider_box.clip,
                .layer = slider_box.layer,
            })) {
                low_ring = false;
                high_ring = false;
            }
        }
        for (ctx.frame_events()) |*event| {
            const x = switch (take_pointer(ctx, src, event, slider_box) orelse continue) {
                .to => |x| x,
                .release => continue,
            };
            switch (state.dragged) {
                .low => {
                    const part = geometry.part_at(x, slider_box.box.x, 2);
                    low_value = @min(range.at_part(part), high_value);
                },
                .high => {
                    const part = geometry.part_at(x, slider_box.box.x + geometry.knob, 2);
                    high_value = @max(range.at_part(part), low_value);
                },
            }
        }
    }
    if (!options.disabled) {
        for (ctx.frame_events()) |*event| {
            if (ctx.focus == low_id) {
                const move = take_key(ctx, src, event) orelse continue;
                low_value = @min(range.moved(low_value, move), high_value);
            } else if (ctx.focus == high_id) {
                const move = take_key(ctx, src, event) orelse continue;
                high_value = @max(range.moved(high_value, move), low_value);
            }
        }
    }
    const states: States = .{
        .hover = hovered,
        .active = ctx.capture == id and ctx.pointer_down,
        .disabled = options.disabled,
    };
    const paint: Paint = .of(ctx, states);
    const before = geometry.offset(range.part_of(low_value), 2);
    const between = geometry.offset(range.part_of(high_value), 2) - before;
    const thumb: element.BoxOptions = .{
        .semantic = .slider,
        .accessible_label = options.accessible_label,
        .states = .{ .disabled = options.disabled },
    };
    var low_box = thumb;
    low_box.states.focus = low_ring;
    var high_box = thumb;
    high_box.states.focus = high_ring;
    const parts = [_]Part{
        .{ .line = .{ .length = before, .color = paint.track } },
        .{ .knob = .{
            .id = low_id,
            .color = paint.thumb,
            .ring = if (low_ring) paint.ring else null,
            .box = low_box,
        } },
        .{ .line = .{ .length = between, .color = paint.filled, .filled = true } },
        .{ .knob = .{
            .id = high_id,
            .color = paint.thumb,
            .ring = if (high_ring) paint.ring else null,
            .box = high_box,
        } },
        .{ .line = .{
            .length = geometry.travel(2) - before - between,
            .color = paint.track,
        } },
    };
    for (parts, 0..) |part, index| {
        switch (part) {
            .line => |line| try draw_line(ctx, geometry, line, index),
            .knob => |knob| {
                try draw_knob(ctx, geometry, knob.id.?, knob.color, knob.ring, knob.box);
            },
        }
    }
    ctx.close();
    low.* = @floatCast(low_value);
    high.* = @floatCast(high_value);
    return low.* != before_low or high.* != before_high;
}

/// The x of the first unused left press on `target`; the event stays for the pointer loop.
fn first_press(ctx: *Context, target: context.Target) ?f32 {
    for (ctx.frame_events()) |*event| {
        const mouse = switch (event.data) {
            .mouse => |mouse| mouse,
            else => continue,
        };
        if (mouse.button != .left or mouse.action != .press) continue;
        if (ctx.match(event, target, @src()) != .yes) continue;
        return mouse.position.x;
    }
    return null;
}
