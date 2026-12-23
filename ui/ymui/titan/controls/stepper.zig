//! Numbered steps with a current marker, optional icons, and optional navigation.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const metrics = @import("ymui").metrics;
const component = @import("ymui").component;
const Icon = @import("ymui").command.Icon;
const Key = @import("ymui").id.Key;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;

pub const STEPS_MAX = 16;

pub const Step = struct {
    label: []const u8,
    tag: []const u8 = "",
    icon: Icon = .none,
    disabled: bool = false,
};

pub const StepperOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    orientation: component.Orientation = .horizontal,
    size: metrics.ControlSize = .medium,
    interactive: bool = false,
};

/// Draw the steps. When interactive, Tab visits enabled steps and Enter or a click selects.
/// A `current` index outside the slice means no active or completed steps.
pub fn stepper(
    ctx: *Context,
    src: SourceLocation,
    current: *u32,
    steps: []const Step,
    options: StepperOptions,
) Error!bool {
    std.debug.assert(steps.len <= STEPS_MAX);
    const before = current.*;
    _ = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .semantic = .group,
        .accessible_label = "Steps",
        .direction = if (options.orientation == .horizontal) .row else .column,
        .gap = if (options.orientation == .horizontal) .md else .xs,
    });
    defer ctx.close();
    var hits: [STEPS_MAX]element.Interaction = undefined;
    for (steps, hits[0..steps.len], 0..) |step, *hit, index| {
        const id = try ctx.make_id(@src(), .{ .number = index });
        hit.* = try element.interact(ctx, src, id, .{
            .disabled = !options.interactive or options.disabled or step.disabled,
            .tab_index = options.tab_index,
        });
        if (hit.fired()) current.* = @intCast(index);
    }
    for (steps, hits[0..steps.len], 0..) |step, hit, index| {
        const status: Status = if (current.* >= steps.len)
            .pending
        else if (current.* == index)
            .current
        else if (index < current.*)
            .complete
        else
            .pending;
        try draw_step(ctx, step, hit, @intCast(index + 1), status, options);
    }
    return before != current.*;
}

const Status = enum { pending, current, complete };

fn draw_step(
    ctx: *Context,
    step: Step,
    hit: element.Interaction,
    number: u8,
    status: Status,
    options: StepperOptions,
) Error!void {
    const off = step.disabled or options.disabled;
    var look = element.resolve(ctx, .segment, .none, hit.states(status == .current, off));
    if (hit.ring and ctx.metrics.unit == .pixel) {
        look.border = .focus;
        look.look.border = .focus;
    }
    try element.styled_open(ctx, hit.id, look, .{
        .tag = step.tag,
        .semantic = if (options.interactive) .button else .text,
        .accessible_label = step.label,
        .align_y = .center,
        .gap = .sm,
        .padding_right = .sm,
        .overlay_border = true,
    });
    defer ctx.close();
    const icon: Icon = if (step.icon != .none) step.icon else switch (status) {
        .complete => .check,
        .current, .pending => .none,
    };
    // A step number has at most two digits (STEPS_MAX).
    var buffer: [2]u8 = undefined;
    const mark = if (icon != .none)
        icon.glyph()
    else
        std.mem.print(&buffer, "{d}", .{number}) catch unreachable;
    const side: element.Sizing = .{ .fixed = ctx.metrics.control_height(options.size) };
    {
        _ = try element.box_begin(ctx, @src(), .{
            .width = if (ctx.metrics.unit == .cell) .{ .fixed = 2 } else side,
            .height = side,
            .align_x = .center,
            .align_y = .center,
            .fill = if (!off and status == .current) .selection else .raised,
            .radius = .pill,
        });
        defer ctx.close();
        _ = try element.label(ctx, @src(), mark, .{
            .icon = icon,
            .color = if (off) .faint else if (status == .pending) .muted else .accent_text,
            .wrap = .none,
        });
    }
    _ = try element.label(ctx, @src(), step.label, .{
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
