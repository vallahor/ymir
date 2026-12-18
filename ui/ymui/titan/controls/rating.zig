//! A whole-star rating. The caller stores zero for no rating.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const command = @import("ymui").command;
const Key = @import("ymui").id.Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const STARS_MAX = 16;

pub const RatingOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    max: u8 = 5,
    size: metrics.ControlSize = .default,
    color: command.ColorToken = .warning,
    read_only: bool = false,
    clear_on_repeat: bool = true,
    accessible_label: []const u8 = "Rating",
};

/// One tab stop. Arrows change the value; Home clears and End selects all stars.
/// A repeated click on the selected star clears when `clear_on_repeat` is set.
pub fn rating(
    ctx: *Context,
    src: SourceLocation,
    value: *u8,
    options: RatingOptions,
) Error!bool {
    std.debug.assert(options.max > 0);
    std.debug.assert(options.max <= STARS_MAX);
    const before = value.*;
    const off = options.disabled or options.read_only;
    const id = try ctx.make_id(src, options.key);
    const group = try element.interact(ctx, src, id, .{
        .disabled = off,
        .tab_index = options.tab_index,
        .tab = .field,
        .click = false,
    });
    if (group.focused) read_keys(ctx, src, value, options.max);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .semantic = .slider,
        .accessible_label = options.accessible_label,
    });
    defer ctx.close();
    var stars: [STARS_MAX]element.Interaction = undefined;
    for (1..@as(usize, options.max) + 1, stars[0..options.max]) |number, *star| {
        const star_id = try ctx.make_id(@src(), .{ .number = number });
        star.* = try element.interact(ctx, src, star_id, .{ .tab = null, .disabled = off });
        if (star.clicked) {
            value.* = if (options.clear_on_repeat and number == value.*) 0 else @intCast(number);
        }
    }
    const selected = @min(value.*, options.max);
    for (1..@as(usize, options.max) + 1, stars[0..options.max]) |number, star| {
        const on = number <= selected;
        var states = star.states(on, options.disabled);
        states.focus = group.ring and number == @max(1, selected);
        var look = element.resolve(ctx, .subtle, .none, states);
        if (states.focus and ctx.metrics.unit == .pixel) {
            look.border = .focus;
            look.look.border = .focus;
        }
        const size: element.Sizing = .{ .fixed = ctx.metrics.control_height(options.size) };
        try element.styled_open(ctx, star.id, look, .{
            .width = if (ctx.metrics.unit == .cell) .{ .fixed = 2 } else size,
            .height = size,
            .align_x = .center,
            .align_y = .center,
            .overlay_border = true,
        });
        defer ctx.close();
        const color = if (options.disabled) .faint else if (on) options.color else .muted;
        _ = try element.label(ctx, @src(), if (on) "★" else "☆", .{
            .color = color,
            .mods = look.focus_mark(&ctx.metrics),
            .wrap = .none,
        });
    }
    return value.* != before;
}

fn read_keys(ctx: *Context, src: SourceLocation, value: *u8, max: u8) void {
    for (ctx.frame_events()) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        const current = @min(value.*, max);
        value.* = switch (key.code) {
            .left, .down => current -| 1,
            .right, .up => @min(max, current + 1),
            .home => 0,
            .end => max,
            else => continue,
        };
        ctx.handle(event, src);
    }
}
