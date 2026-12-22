//! A row of commands with one Tab stop. Left and Right move between enabled commands.

const std = @import("std");
const Button = @import("../controls/kit_button.zig");
const IconButton = @import("../controls/icon_button.zig");
const cut_label = @import("../content/cut_label.zig");
const component = @import("ymui").component;
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const radio = @import("../controls/radio.zig");
const tooltip = @import("../overlays/tooltip.zig");
const Icon = @import("ymui").command.Icon;

const Context = context.Context;
const Error = context.Error;
const Key = id_file.Key;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const COMMANDS_MAX = radio.items_max;

pub const Kind = enum {
    command,
    /// A passive label in small muted text. It takes the free space, so the commands after it
    /// move to the right edge, and it is cut first in a narrow bar. No label: only the space.
    text,
};

pub const Command = struct {
    kind: Kind = .command,
    /// A command needs an icon, a label or both.
    icon: Icon = .none,
    /// Displayed after the icon. Empty: draw only the icon and use the hint as its name.
    label: []const u8 = "",
    /// The look of a command with a label.
    variant: Button.Variant = .subtle,
    tooltip_text: []const u8 = "",
    tag: []const u8 = "",
    on: bool = false,
    disabled: bool = false,
    /// Start a new group with a vertical separator, except on the first command.
    separator_before: bool = false,
};

pub const ToolbarOptions = struct {
    key: Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    accessible_label: []const u8 = "",
    size: metrics.ControlSize = .default,
    width: element.Sizing = .grow,
    commands: []const Command = &.{},
};

const State = struct { current: u32 = 0 };

/// Draws up to COMMANDS_MAX commands and leaves the row open. Pair with `toolbar_end`.
/// Returns the index of the last command activated in this frame, if any. Keep command
/// indices stable across frames. An empty or fully disabled toolbar has no Tab stop.
pub fn toolbar_begin(ctx: *Context, src: SourceLocation, options: ToolbarOptions) Error!?u32 {
    const commands = options.commands;
    assert(commands.len <= COMMANDS_MAX);
    const count: u32 = @intCast(commands.len);
    const id = try element.box_begin(ctx, src, .{
        .key = options.key,
        .tag = options.tag,
        .width = options.width,
        .semantic = .group,
        .accessible_label = options.accessible_label,
        .height = if (ctx.metrics.unit == .pixel)
            .{ .fixed = ctx.metrics.control_height(options.size) }
        else
            .fit,
        .padding_x = .toolbar_pad,
        .gap = .toolbar_pad,
        .align_y = .center,
    });
    errdefer ctx.close();
    if (count == 0) return null;

    var off: [COMMANDS_MAX]bool = undefined;
    var hits: [COMMANDS_MAX]element.Interaction = undefined;
    var pressed: ?u32 = null;
    var activated: ?u32 = null;
    for (commands, 0..) |command, index| {
        assert(command.kind == .text or command.icon != .none or command.label.len > 0);
        off[index] = options.disabled or command.disabled or command.kind == .text;
        const item = try ctx.make_id(@src(), .{ .number = index });
        const hit = try element.interact(ctx, src, item, .{ .tab = null, .disabled = off[index] });
        hits[index] = hit;
        if (hit.focused) pressed = @intCast(index);
        if (hit.clicked) activated = @intCast(index);
    }

    var ring: ?u32 = null;
    if (radio.step_to(count, count, .next, off[0..count])) |first| {
        const state = try ctx.state(State, id, 0, .{ .current = first });
        if (state.current >= count or off[state.current]) state.current = first;
        if (pressed) |index| {
            state.current = index;
            ctx.focus = id;
        }
        const hit = try ctx.tab_stop(id, .field, options.tab_index);
        if (hit.focused) {
            if (read_keys(ctx, src, state, off[0..count])) |index| activated = index;
        }
        if (hit.ring) ring = state.current;
    }

    for (commands, hits[0..count], 0..) |command, hit, index| {
        if (index > 0 and command.separator_before) {
            try component.divider(ctx, @src(), .{
                .key = .{ .number = index },
                .orientation = .vertical,
            });
        }
        if (command.kind == .text) {
            try cut_label.show(ctx, @src(), command.label, .{
                .key = .{ .number = index },
                .tag = command.tag,
                .role = .small,
                .color = .muted,
            });
            continue;
        }
        var face = hit;
        face.ring = ring == @as(u32, @intCast(index));
        try draw_command(ctx, src, command, face, off[index], options.size);
    }
    return activated;
}

pub const toolbar_end = element.box_end;

fn read_keys(ctx: *Context, src: SourceLocation, state: *State, off: []const bool) ?u32 {
    assert(off.len <= COMMANDS_MAX);
    const count: u32 = @intCast(off.len);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    var fired: ?u32 = null;
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        switch (key.code) {
            .left => state.current = radio.step_to(state.current, count, .previous, off).?,
            .right => state.current = radio.step_to(state.current, count, .next, off).?,
            .home => state.current = radio.step_to(count, count, .next, off).?,
            .end => state.current = radio.step_to(count, count, .previous, off).?,
            .enter => fired = state.current,
            .codepoint => if (key.codepoint == ' ') {
                fired = state.current;
            } else continue,
            else => continue,
        }
        ctx.handle(event, src);
    }
    return fired;
}

fn draw_command(
    ctx: *Context,
    src: SourceLocation,
    command: Command,
    hit: element.Interaction,
    disabled: bool,
    size: metrics.ControlSize,
) Error!void {
    if (command.label.len > 0) {
        _ = try Button.draw(ctx, src, command.label, .{
            .tag = command.tag,
            .variant = command.variant,
            .size = size,
            .icon = command.icon,
            .on = command.on,
            .disabled = disabled,
            .interaction = hit,
        });
        try tooltip.Tooltip.new(hit.id).text(command.tooltip_text).side(.below).show(ctx);
    } else {
        _ = try IconButton.button(ctx, src, command.icon, .{
            .tag = command.tag,
            .size = size,
            .accessible_label = command.tooltip_text,
            .tooltip_text = command.tooltip_text,
            .on = command.on,
            .disabled = disabled,
            .interaction = hit,
        });
    }
}
