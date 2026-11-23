//! A date trigger and an anchored calendar. Escape closes the calendar without a selection.

const std = @import("std");
const calendar_file = @import("calendar.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const buttons = @import("buttons.zig");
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
    value: union(enum) { date: Date, range: DateRange },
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
    return picker(Date, ctx, src, value, options);
}

/// Commit the range and close the popup after the second pick.
pub fn date_picker_range(
    ctx: *Context,
    src: std.lang.SourceLocation,
    value: *?DateRange,
    options: DatePickerOptions,
) Error!Result {
    return picker(DateRange, ctx, src, value, options);
}

fn picker(
    comptime Value: type,
    ctx: *Context,
    src: std.lang.SourceLocation,
    value: *?Value,
    options: DatePickerOptions,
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
        display(Value, selected, options.format, &bytes)
    else
        null;
    try draw_trigger(ctx, hit, state.open, text, &options);

    const grid = calendar_file.grid_size(&ctx.metrics, &options.calendar);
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
        const picked = if (Value == DateRange)
            try calendar_file.calendar_range(ctx, @src(), value, settings)
        else
            try calendar_file.calendar(ctx, @src(), value, settings);
        result.changed = result.changed or picked.changed;
        if (preset) |chosen| {
            result.changed = result.changed or !std.meta.eql(value.*, @as(?Value, chosen));
            value.* = chosen;
        }
        if (picked.picked != null or preset != null) {
            state.open = false;
            ctx.focus = id;
            ctx.refresh(src);
        }
    }
    return result;
}

fn preset_value(comptime Value: type, preset: Preset) ?Value {
    if (Value == DateRange) return switch (preset.value) {
        .date => null,
        .range => |range| range,
    };
    return switch (preset.value) {
        .date => |date| date,
        .range => null,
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
    bytes: *[RANGE_BYTES]u8,
) ?[]const u8 {
    if (!value.valid()) return null;
    if (Value == Date) {
        bytes[0..10].* = date_text(value, format);
        return bytes[0..10];
    }
    bytes[0..10].* = date_text(value.start, format);
    bytes[10..13].* = " - ".*;
    bytes[13..23].* = date_text(value.end, format);
    return bytes;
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
