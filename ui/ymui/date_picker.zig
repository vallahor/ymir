//! A date trigger and an anchored calendar. Escape closes the calendar without a selection.

const std = @import("std");
const calendar_file = @import("calendar.zig");
const context = @import("context.zig");
const element = @import("element.zig");
const popover = @import("popover.zig");
const metrics = @import("metrics.zig");
const id_file = @import("id.zig");
const Context = context.Context;
const Error = context.Error;
const Date = calendar_file.Date;

pub const DatePickerOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    popup_tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .medium,
    placeholder: []const u8 = "Pick a date",
    /// Delete or Backspace clears the value when the trigger has focus.
    cleanable: bool = false,
    side: popover.Side = .below,
    calendar: calendar_file.CalendarOptions = .{},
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
    try draw_trigger(ctx, hit, state.open, value.*, &options);

    const padding = element.box_padding(&ctx.metrics, .sm, .thin);
    const edges: f32 = @floatFromInt(2 * padding);
    const popup = try popover.popover_begin(ctx, @src(), id, &state.open, .{
        .key = .{ .number = @backingInt(id) },
        .tag = options.popup_tag,
        .side = options.side,
        .width = 7 * calendar_file.cell_width(&ctx.metrics, options.calendar.size) + edges,
        .height = 8 * ctx.metrics.control_height(options.calendar.size) + edges,
    });
    result.opened = popup.opened;
    result.closed = popup.closed != null;
    if (popup.card != null) {
        defer popover.popover_end(ctx);
        var settings = options.calendar;
        settings.focus_on_open = popup.opened;
        const picked = try calendar_file.calendar(ctx, @src(), value, settings);
        result.changed = picked.changed;
        if (picked.picked != null) {
            state.open = false;
            ctx.focus = id;
            ctx.refresh(src);
        }
    }
    return result;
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

fn draw_trigger(
    ctx: *Context,
    hit: element.Interaction,
    open: bool,
    value: ?Date,
    options: *const DatePickerOptions,
) Error!void {
    var bytes: [10]u8 = undefined;
    const date = if (value) |date| (if (date.valid()) date else null) else null;
    const text = if (date) |set| text: {
        bytes = set.iso_text();
        break :text &bytes;
    } else options.placeholder;
    const placeholder_width = ctx.text_advance(.mono, options.placeholder);
    const date_width = ctx.text_advance(.mono, "0000-00-00");
    const states = hit.states(open, options.disabled);
    const look = element.resolve(ctx, .input, .none, states);
    var face = look;
    if (ctx.metrics.unit == .cell) face.border = .none;
    try element.styled_open(ctx, hit.id, face, .{
        .tag = options.tag,
        .semantic = .button,
        .accessible_label = text,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
        .width_min = @max(date_width, placeholder_width) +
            ctx.text_advance(.ui, "▾") + @as(f32, @floatFromInt(3 * ctx.metrics.space(.sm))),
        .padding_x = .sm,
        .gap = .sm,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), text, .{
        .color = if (date == null and !options.disabled) .muted else face.text(),
        .mods = face.focus_mark(&ctx.metrics),
        .role = .mono,
        .wrap = .none,
    });
    _ = try element.label(ctx, @src(), "▾", .{ .color = face.text(), .wrap = .none });
}
