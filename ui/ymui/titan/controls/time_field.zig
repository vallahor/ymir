//! A segmented time field. It stores a 24-hour time in the caller in either display format.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
const Context = context.Context;
const Error = context.Error;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

pub const Time = struct {
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,

    pub fn valid(value: Time) bool {
        return value.hour < 24 and value.minute < 60 and value.second < 60;
    }

    pub fn order(left: Time, right: Time) std.math.Order {
        const hours = std.math.order(left.hour, right.hour);
        if (hours != .eq) return hours;
        const minutes = std.math.order(left.minute, right.minute);
        if (minutes != .eq) return minutes;
        return std.math.order(left.second, right.second);
    }
};

pub const Format = enum { hour_24, hour_12 };

pub const TimeFieldOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .medium,
    format: Format = .hour_24,
    seconds: bool = false,
    invalid: bool = false,
};

const Segment = enum {
    hour,
    minute,
    second,
    period,

    fn label(segment: Segment) []const u8 {
        return switch (segment) {
            .hour => "Hours",
            .minute => "Minutes",
            .second => "Seconds",
            .period => "AM or PM",
        };
    }
};

const SEGMENTS_MAX = 4;
const State = struct { index: u8 = 0, digit: ?u8 = null };

/// Left and Right select a segment. Up and Down step it without changing adjacent segments.
/// Type two digits to fill a numeric segment and advance to the next one.
pub fn time_field(
    ctx: *Context,
    src: SourceLocation,
    value: *Time,
    options: TimeFieldOptions,
) Error!bool {
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    const group = try element.interact(ctx, src, id, .{
        .tab = .field,
        .tab_index = options.tab_index,
        .click = false,
        .disabled = options.disabled,
    });
    var segments: [SEGMENTS_MAX]Segment = .{ .hour, .minute, .second, .period };
    const count: u8 = if (options.seconds) 3 else 2;
    segments[count] = .period;
    const visible = segments[0 .. count + @intFromBool(options.format == .hour_12)];
    if (state.index >= visible.len or !group.focused) state.* = .{};
    var faces: [SEGMENTS_MAX]element.Interaction = undefined;
    for (visible, faces[0..visible.len], 0..) |segment, *face, index| {
        const child = id_file.make(id, segment_source(), segment_key(segment));
        face.* = try element.interact(ctx, src, child, .{
            .tab = null,
            .disabled = options.disabled,
        });
        if (face.clicked) state.* = .{ .index = @intCast(index) };
    }
    var next = value.*;
    if (group.focused) edit(ctx, src, &next, state, visible, options.format);

    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
        .align_y = .center,
        .semantic = .group,
        .accessible_label = "Time",
    });
    defer ctx.close();
    for (visible, faces[0..visible.len], 0..) |segment, face, index| {
        if (index > 0 and segment != .period) {
            _ = try element.label(ctx, @src(), ":", .{
                .key = .{ .number = index },
                .color = if (options.disabled) .faint else .muted,
                .wrap = .none,
            });
        }
        var states = face.states(group.focused and state.index == index, options.disabled);
        states.focus = group.ring and states.on;
        states.invalid = options.invalid or !next.valid();
        try draw_segment(ctx, next, segment, states, &options);
    }
    const changed = !std.meta.eql(next, value.*);
    value.* = next;
    return changed;
}

fn segment_source() SourceLocation {
    return @src();
}

fn segment_key(segment: Segment) id_file.Key {
    return .{ .number = @backingInt(segment) };
}

fn edit(
    ctx: *Context,
    src: SourceLocation,
    value: *Time,
    state: *State,
    segments: []const Segment,
    format: Format,
) void {
    assert(segments.len <= SEGMENTS_MAX);
    const last: u8 = @intCast(segments.len - 1);
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
        if (key.mods.shift and key.code != .codepoint) continue;
        const segment = segments[state.index];
        switch (key.code) {
            .left => state.* = .{ .index = state.index -| 1 },
            .right, .enter => state.* = .{ .index = @min(state.index + 1, last) },
            .home => state.* = .{},
            .end => state.* = .{ .index = last },
            .up, .down => {
                state.digit = null;
                step(value, segment, key.code == .up, format);
            },
            .codepoint => {
                const text = ctx.event_text(key.text);
                if (text.len > 1 or (key.mods.shift and text.len == 0)) continue;
                const typed = if (text.len == 1) text[0] else key.codepoint;
                if (segment == .period) {
                    const pm: u8 = switch (typed) {
                        'a', 'A' => 0,
                        'p', 'P' => 12,
                        else => continue,
                    };
                    if (!value.valid()) value.* = .{};
                    value.hour = value.hour % 12 + pm;
                } else {
                    if (typed < '0' or typed > '9') continue;
                    const digit: u8 = @intCast(typed - '0');
                    type_digit(value, state, segment, format, digit, last);
                }
            },
            else => continue,
        }
        ctx.handle(event, src);
    }
}

const Range = struct { min: u8, max: u8 };

fn range(segment: Segment, format: Format) Range {
    return switch (segment) {
        .hour => if (format == .hour_12) .{ .min = 1, .max = 12 } else .{ .min = 0, .max = 23 },
        .minute, .second => .{ .min = 0, .max = 59 },
        .period => .{ .min = 0, .max = 1 },
    };
}

fn number(value: Time, segment: Segment, format: Format) u8 {
    return switch (segment) {
        .hour => if (format == .hour_12) ((value.hour + 11) % 12) + 1 else value.hour,
        .minute => value.minute,
        .second => value.second,
        .period => value.hour / 12,
    };
}

fn set_number(value: *Time, segment: Segment, format: Format, next: u8) void {
    assert(next <= range(segment, format).max);
    assert(next >= range(segment, format).min);
    if (!value.valid()) value.* = .{};
    switch (segment) {
        .hour => value.hour = if (format == .hour_12) (value.hour / 12) * 12 + next % 12 else next,
        .minute => value.minute = next,
        .second => value.second = next,
        .period => value.hour = next * 12 + value.hour % 12,
    }
}

fn step(value: *Time, segment: Segment, up: bool, format: Format) void {
    const limits = range(segment, format);
    const display = if (value.valid()) number(value.*, segment, format) else limits.min;
    const next = if (up)
        (if (display == limits.max) limits.min else display + 1)
    else
        (if (display == limits.min) limits.max else display - 1);
    set_number(value, segment, format, next);
}

fn type_digit(
    value: *Time,
    state: *State,
    segment: Segment,
    format: Format,
    digit: u8,
    last: u8,
) void {
    assert(digit < 10);
    const limits = range(segment, format);
    if (state.digit) |first| {
        state.digit = null;
        const next = first * 10 + digit;
        if (next >= limits.min and next <= limits.max) {
            set_number(value, segment, format, next);
            state.index = @min(state.index + 1, last);
        }
    } else {
        if (digit >= limits.min) set_number(value, segment, format, digit);
        if (digit * 10 > limits.max) {
            state.index = @min(state.index + 1, last);
        } else {
            state.digit = digit;
        }
    }
}

fn segment_width(ctx: *const Context, text: []const u8) f32 {
    return ctx.text_advance(.mono, text) + 2 * ctx.metrics.gap(.sm);
}

/// Width to reserve when a parent clips its content, including the longest period label.
pub fn minimum_width(ctx: *const Context, format: Format, seconds: bool) f32 {
    const count: f32 = if (seconds) 3 else 2;
    const digits = count * segment_width(ctx, "00");
    const separators = (count - 1) * ctx.text_advance(.ui, ":");
    const period = if (format == .hour_12)
        @max(segment_width(ctx, "AM"), segment_width(ctx, "PM"))
    else
        0;
    return digits + separators + period;
}

fn draw_segment(
    ctx: *Context,
    value: Time,
    segment: Segment,
    states: @import("ymui").style.States,
    options: *const TimeFieldOptions,
) Error!void {
    var bytes: [2]u8 = undefined;
    const display = if (!value.valid()) "--" else if (segment == .period)
        (if (value.hour < 12) "AM" else "PM")
    else
        std.mem.print(&bytes, "{d:0>2}", .{
            number(value, segment, options.format),
        }) catch unreachable;
    var tag_bytes: [96]u8 = undefined;
    const tag = if (options.tag.len == 0) "" else std.mem.print(&tag_bytes, "{s}.{t}", .{
        options.tag, segment,
    }) catch "";
    const id = try ctx.make_id(segment_source(), segment_key(segment));
    var look = element.resolve(ctx, .input, .none, states);
    if (states.on) look.look.fill = .selection;
    if (ctx.metrics.unit == .cell) look.border = .none;
    try element.styled_open(ctx, id, look, .{
        .tag = tag,
        .semantic = .text_field,
        .accessible_label = segment.label(),
        .width_min = segment_width(ctx, "00"),
        .padding_x = .sm,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), display, .{
        .role = .mono,
        .color = if (states.invalid and !states.disabled) .danger else look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
