//! A date trigger and an anchored calendar. Escape closes the calendar without a selection.

const std = @import("std");
const calendar_file = @import("calendar.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const buttons = @import("buttons.zig");
const time_field = @import("time_field.zig");
const popover = @import("popover.zig");
const metrics = @import("metrics.zig");
const id_file = @import("id.zig");
const Context = context.Context;
const Error = context.Error;
const Date = calendar_file.Date;
const DateRange = calendar_file.DateRange;

pub const DateFormat = enum { iso, month_first, day_first };

pub const PRESETS_MAX = 6;

pub const Preset = struct {
    label: []const u8,
    tag: []const u8 = "",
    value: union(enum) { date: Date, range: DateRange, date_time: DateTime },
};

pub const DatePickerOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    popup_tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .medium,
    placeholder: []const u8 = "Pick a date",
    format: DateFormat = .iso,
    /// Delete or Backspace clears the value when the trigger has focus.
    cleanable: bool = false,
    side: popover.Side = .below,
    calendar: calendar_file.CalendarOptions = .{},
    /// Only presets that match the picker kind appear. At most PRESETS_MAX entries.
    presets: []const Preset = &.{},
};

pub const DateTime = struct {
    date: Date,
    time: time_field.Time,

    pub fn valid(value: DateTime) bool {
        return value.date.valid() and value.time.valid();
    }
};

pub const TimeOptions = struct {
    tag: []const u8 = "",
    format: time_field.Format = .hour_24,
    seconds: bool = false,
    default_time: time_field.Time = .{},

    fn truncate(options: TimeOptions, value: time_field.Time) time_field.Time {
        return .{
            .hour = value.hour,
            .minute = value.minute,
            .second = if (options.seconds) value.second else 0,
        };
    }
};

pub const DateTimePickerOptions = struct {
    date: DatePickerOptions = .{},
    time: TimeOptions = .{},
};

pub const Result = struct {
    changed: bool = false,
    opened: bool = false,
    closed: bool = false,
};

const State = struct { open: bool = false };

pub fn date_picker(
    ctx: *Context,
    src: std.lang.SourceLocation,
    value: *?Date,
    options: DatePickerOptions,
) Error!Result {
    return picker(Date, ctx, src, value, options, .{});
}

/// Commit the range and close the popup after the second pick.
pub fn date_picker_range(
    ctx: *Context,
    src: std.lang.SourceLocation,
    value: *?DateRange,
    options: DatePickerOptions,
) Error!Result {
    return picker(DateRange, ctx, src, value, options, .{});
}

/// Picking a day keeps the popup open for time edits. Picking the selected day closes it.
/// Date and time changes go to the caller as they happen; closing does not undo them.
pub fn date_time_picker(
    ctx: *Context,
    src: std.lang.SourceLocation,
    value: *?DateTime,
    options: DateTimePickerOptions,
) Error!Result {
    std.debug.assert(options.time.default_time.valid());
    return picker(DateTime, ctx, src, value, options.date, options.time);
}

fn picker(
    comptime Value: type,
    ctx: *Context,
    src: std.lang.SourceLocation,
    value: *?Value,
    options: DatePickerOptions,
    time: TimeOptions,
) Error!Result {
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    const hit = try element.interact(ctx, src, id, .{
        .tab_index = options.tab_index,
        .disabled = options.disabled,
    });
    var result: Result = .{};
    if (options.disabled) state.open = false;
    if (hit.fired()) state.open = !state.open;
    if (hit.focused and options.cleanable) {
        if (try_clear(ctx, src)) {
            result.changed = value.* != null;
            value.* = null;
            state.open = false;
        }
    }
    var bytes: [RANGE_BYTES]u8 = undefined;
    const text = if (value.*) |selected|
        display(Value, selected, options.format, time, &bytes)
    else
        null;
    try draw_trigger(ctx, hit, state.open, text, &options);

    var grid = calendar_file.grid_size(&ctx.metrics, &options.calendar);
    if (Value == DateTime) {
        grid.height += ctx.metrics.gap(.sm) + ctx.metrics.control_height(options.size);
    }
    const padding = element.box_padding(&ctx.metrics, .sm, .thin);
    const edges: f32 = @floatFromInt(2 * padding);
    const layout = preset_layout(Value, ctx, grid, edges, options.presets);
    const popup = try popover.popover_begin(ctx, @src(), id, &state.open, .{
        .key = .{ .number = @backingInt(id) },
        .tag = options.popup_tag,
        .side = options.side,
        .width = layout.size.width + edges,
        .height = layout.size.height + edges,
    });
    result.opened = popup.opened;
    result.closed = popup.closed != null;
    if (popup.card != null) {
        defer popover.popover_end(ctx);
        if (layout.show) _ = try element.box_begin(ctx, @src(), .{
            .direction = if (layout.beside) .row else .column,
            .gap = .sm,
        });
        defer if (layout.show) ctx.close();
        const preset = try draw_presets(Value, ctx, &options);
        var settings = options.calendar;
        settings.focus_on_open = popup.opened;
        const picked = try draw_calendar(Value, ctx, value, settings, time, options.size);
        result.changed = result.changed or picked.changed;
        if (preset) |selection| {
            var chosen = selection;
            if (Value == DateTime) chosen.time = time.truncate(chosen.time);
            result.changed = result.changed or !std.meta.eql(value.*, @as(?Value, chosen));
            value.* = chosen;
        }
        if (picked.close or preset != null) {
            state.open = false;
            ctx.focus = id;
        }
        // The trigger was drawn before the calendar and time field handled input.
        if (result.changed or picked.close or preset != null) ctx.refresh(src);
    }
    return result;
}

const CalendarPick = struct { changed: bool, close: bool };

fn draw_calendar(
    comptime Value: type,
    ctx: *Context,
    value: *?Value,
    settings: calendar_file.CalendarOptions,
    time: TimeOptions,
    size: metrics.ControlSize,
) Error!CalendarPick {
    if (Value == DateTime) return draw_date_time(ctx, value, settings, time, size);
    const picked = if (Value == DateRange)
        try calendar_file.calendar_range(ctx, @src(), value, settings)
    else
        try calendar_file.calendar(ctx, @src(), value, settings);
    return .{ .changed = picked.changed, .close = picked.picked != null };
}

fn draw_date_time(
    ctx: *Context,
    value: *?DateTime,
    settings: calendar_file.CalendarOptions,
    options: TimeOptions,
    size: metrics.ControlSize,
) Error!CalendarPick {
    _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .sm });
    defer ctx.close();
    var date: ?Date = if (value.*) |selected| selected.date else null;
    const picked = try calendar_file.calendar(ctx, @src(), &date, settings);
    var time = if (value.*) |selected| selected.time else options.default_time;
    if (!time.valid()) time = options.default_time;
    if (value.* == null or picked.changed) time = options.truncate(time);
    const edited = try time_field.time_field(ctx, @src(), &time, .{
        .tag = options.tag,
        .size = size,
        .format = options.format,
        .seconds = options.seconds,
        .disabled = settings.disabled or date == null,
    });
    if (date) |day| {
        if (picked.changed or edited) value.* = .{ .date = day, .time = options.truncate(time) };
    }
    return .{
        .changed = picked.changed or edited,
        .close = picked.picked != null and !picked.changed,
    };
}

fn preset_value(comptime Value: type, preset: Preset) ?Value {
    if (Value == DateRange) return switch (preset.value) {
        .date, .date_time => null,
        .range => |range| range,
    };
    if (Value == DateTime) return switch (preset.value) {
        .date, .range => null,
        .date_time => |date_time| date_time,
    };
    return switch (preset.value) {
        .date => |date| date,
        .range, .date_time => null,
    };
}

const PresetLayout = struct { size: metrics.Size, show: bool, beside: bool };

fn preset_layout(
    comptime Value: type,
    ctx: *Context,
    grid: metrics.Size,
    edges: f32,
    presets: []const Preset,
) PresetLayout {
    std.debug.assert(presets.len <= PRESETS_MAX);
    var width: f32 = 0;
    var count: u32 = 0;
    for (presets) |preset| {
        if (preset_value(Value, preset) == null) continue;
        std.debug.assert(preset.label.len > 0);
        width = @max(width, ctx.text_advance(.ui, preset.label));
        count += 1;
    }
    if (count == 0) return .{ .size = grid, .show = false, .beside = false };
    const gap = ctx.metrics.gap(.sm);
    width += 2 * gap;
    const height = @as(f32, @floatFromInt(count)) * ctx.metrics.control_height(.compact) +
        @as(f32, @floatFromInt(count - 1)) * ctx.metrics.gap(.xs);
    const beside = grid.width + gap + width + edges <= ctx.metrics.size.width;
    return .{
        .size = if (beside)
            .{ .width = grid.width + gap + width, .height = @max(grid.height, height) }
        else
            .{ .width = @max(grid.width, width), .height = grid.height + gap + height },
        .show = true,
        .beside = beside,
    };
}

fn draw_presets(
    comptime Value: type,
    ctx: *Context,
    options: *const DatePickerOptions,
) Error!?Value {
    var chosen: ?Value = null;
    // Do not add a layout item when no preset applies to this picker.
    var column = false;
    defer if (column) ctx.close();
    for (options.presets, 0..) |preset, index| {
        const value = preset_value(Value, preset) orelse continue;
        if (!column) {
            _ = try element.box_begin(ctx, @src(), .{ .direction = .column, .gap = .xs });
            column = true;
        }
        const allowed = if (Value == DateRange)
            options.calendar.allows_range(value)
        else if (Value == DateTime)
            value.valid() and options.calendar.allows(value.date)
        else
            options.calendar.allows(value);
        if (try buttons.button(ctx, @src(), preset.label, .{
            .key = .{ .number = index },
            .tag = preset.tag,
            .variant = .subtle,
            .size = .compact,
            .full_width = true,
            .disabled = options.calendar.disabled or !allowed,
        })) chosen = value;
    }
    return chosen;
}

fn try_clear(ctx: *Context, src: std.lang.SourceLocation) bool {
    const events = ctx.frame_events();
    std.debug.assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (!key.mods.is_none()) continue;
        switch (key.code) {
            .delete, .backspace => {
                ctx.handle(event, src);
                return true;
            },
            else => continue,
        }
    }
    return false;
}

const RANGE_BYTES = 23;

fn display(
    comptime Value: type,
    value: Value,
    format: DateFormat,
    time: TimeOptions,
    bytes: *[RANGE_BYTES]u8,
) ?[]const u8 {
    if (!value.valid()) return null;
    if (Value == Date) {
        bytes[0..10].* = date_text(value, format);
        return bytes[0..10];
    }
    if (Value == DateTime) {
        bytes[0..10].* = date_text(value.date, format);
        return display_time(value.time, time, bytes);
    }
    bytes[0..10].* = date_text(value.start, format);
    bytes[10..13].* = " - ".*;
    bytes[13..23].* = date_text(value.end, format);
    return bytes;
}

fn display_time(
    value: time_field.Time,
    options: TimeOptions,
    bytes: *[RANGE_BYTES]u8,
) []const u8 {
    const twelve = options.format == .hour_12;
    const hour = if (twelve) (value.hour + 11) % 12 + 1 else value.hour;
    bytes[10] = ' ';
    _ = std.mem.print(bytes[11..16], "{d:0>2}:{d:0>2}", .{
        hour, value.minute,
    }) catch unreachable; // The display fields are two digits each.
    var length: u8 = 16;
    if (options.seconds) {
        _ = std.mem.print(bytes[16..19], ":{d:0>2}", .{value.second}) catch unreachable;
        length = 19;
    }
    if (twelve) {
        bytes[length..][0..3].* = if (value.hour < 12) " AM".* else " PM".*;
        length += 3;
    }
    return bytes[0..length];
}

fn date_text(date: Date, format: DateFormat) [10]u8 {
    if (format == .iso) return date.iso_text();
    const first = if (format == .day_first) date.day else date.month;
    const second = if (format == .day_first) date.month else date.day;
    var bytes: [10]u8 = undefined;
    // A valid date fits in ten bytes.
    _ = std.mem.print(&bytes, "{d:0>2}/{d:0>2}/{d:0>4}", .{
        first, second, date.year,
    }) catch unreachable;
    return bytes;
}

fn draw_trigger(
    ctx: *Context,
    hit: element.Interaction,
    open: bool,
    value: ?[]const u8,
    options: *const DatePickerOptions,
) Error!void {
    const text = value orelse options.placeholder;
    const states = hit.states(open, options.disabled);
    const look = element.resolve(ctx, .input, .none, states);
    var face = look;
    if (ctx.metrics.unit == .cell) face.border = .none;
    try element.styled_open(ctx, hit.id, face, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = text,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
        .padding_x = .sm,
        .gap = .sm,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), text, .{
        .color = if (value == null and !options.disabled) .muted else face.text(),
        .mods = face.focus_mark(&ctx.metrics),
        .role = .mono,
        .wrap = .none,
    });
    _ = try element.label(ctx, @src(), "▾", .{ .color = face.text(), .wrap = .none });
}
