//! A Gregorian month grid. Arrows move the cursor; Enter, Space or a click picks a date.

const std = @import("std");
const context = @import("context.zig");
const element = @import("element.zig");
const id_file = @import("id.zig");
const metrics = @import("metrics.zig");
const Context = context.Context;
const Error = context.Error;
const Id = id_file.Id;
const SourceLocation = std.lang.SourceLocation;
const assert = std.debug.assert;

const MONTH_NAMES = [_][]const u8{
    "January",   "February", "March",    "April",    "May", "June", "July", "August",
    "September", "October",  "November", "December",
};
const WEEKDAYS = [_][]const u8{ "Mo", "Tu", "We", "Th", "Fr", "Sa", "Su" };
const WEEK_COUNT = 6;
const DAY_SLOTS = WEEK_COUNT * WEEKDAYS.len;
const TAG_BYTES_MAX = 96;

pub const Date = struct {
    year: u16,
    month: u8,
    day: u8,

    pub const first: Date = .{ .year = 1, .month = 1, .day = 1 };
    pub const last: Date = .{ .year = 9999, .month = 12, .day = 31 };

    pub fn valid(date: Date) bool {
        if (date.year < 1 or date.year > 9999) return false;
        if (date.month < 1 or date.month > 12) return false;
        return date.day >= 1 and date.day <= days_in_month(date.year, date.month);
    }

    /// Monday is zero, Sunday is six. The date must be valid.
    pub fn weekday(date: Date) u8 {
        assert(date.valid());
        const years: u32 = date.year - 1;
        var days = years * 365 + years / 4 - years / 100 + years / 400;
        for (1..date.month) |month| days += days_in_month(date.year, @intCast(month));
        return @intCast((days + date.day - 1) % 7);
    }

    pub fn iso_text(date: Date) [10]u8 {
        assert(date.valid());
        var bytes: [10]u8 = undefined;
        _ = std.mem.print(&bytes, "{d:0>4}-{d:0>2}-{d:0>2}", .{
            date.year, date.month, date.day,
        }) catch unreachable; // Four year digits and two digits each for the month and day.
        return bytes;
    }

    fn order_key(date: Date) u32 {
        return @as(u32, date.year) * 512 + @as(u32, date.month) * 32 + date.day;
    }

    fn month_key(date: Date) i32 {
        return (@as(i32, date.year) - 1) * 12 + date.month - 1;
    }

    fn shift_month(date: Date, delta: i32) Date {
        const month = std.math.clamp(date.month_key() + delta, 0, 9999 * 12 - 1);
        const year: u16 = @intCast(@divTrunc(month, 12) + 1);
        const index: u8 = @intCast(@mod(month, 12) + 1);
        return .{ .year = year, .month = index, .day = @min(date.day, days_in_month(year, index)) };
    }

    fn shift_days(date: Date, delta: i8) Date {
        assert(delta >= -7);
        assert(delta <= 7);
        const day = @as(i16, date.day) + delta;
        if (day < 1) {
            var previous = date.shift_month(-1);
            if (previous.month == date.month) return .first;
            previous.day = @intCast(days_in_month(previous.year, previous.month) + day);
            return previous;
        }
        const count = days_in_month(date.year, date.month);
        if (day > count) {
            var next = date.shift_month(1);
            if (next.month == date.month) return .last;
            next.day = @intCast(day - count);
            return next;
        }
        return .{ .year = date.year, .month = date.month, .day = @intCast(day) };
    }
};

fn days_in_month(year: u16, month: u8) u8 {
    return switch (month) {
        2 => if (year % 4 == 0 and (year % 100 != 0 or year % 400 == 0)) 29 else 28,
        4, 6, 9, 11 => 30,
        else => 31,
    };
}

pub const CalendarOptions = struct {
    key: id_file.Key = .none,
    tag: []const u8 = "",
    disabled: bool = false,
    tab_index: u16 = 0,
    size: metrics.ControlSize = .medium,
    /// A date to show when the caller has no selection. No system clock is needed.
    initial_date: Date = .{ .year = 2000, .month = 1, .day = 1 },
    minimum: Date = .first,
    maximum: Date = .last,
    weekdays_only: bool = false,
    /// Set for one frame to focus the grid and start at the current selection.
    focus_on_open: bool = false,

    fn clamp(options: *const CalendarOptions, date: Date) Date {
        if (date.order_key() < options.minimum.order_key()) return options.minimum;
        if (date.order_key() > options.maximum.order_key()) return options.maximum;
        return date;
    }

    pub fn allows(options: *const CalendarOptions, date: Date) bool {
        if (!date.valid()) return false;
        if (options.clamp(date).order_key() != date.order_key()) return false;
        return !options.weekdays_only or date.weekday() < 5;
    }
};

pub const Result = struct {
    changed: bool = false,
    /// Set on explicit selection, even when the date did not change.
    picked: ?Date = null,
};

const State = struct { cursor: ?Date = null, seen: ?Date = null };
const Hit = element.Interaction;
const Hits = struct {
    previous: Hit = .{ .id = .none },
    next: Hit = .{ .id = .none },
    days: [DAY_SLOTS]Hit = @splat(.{ .id = .none }),
};

pub fn cell_width(frame: *const metrics.Metrics, size: metrics.ControlSize) f32 {
    return if (frame.unit == .cell) 3 else frame.control_height(size);
}

/// The grid is seven columns and eight rows, including the month and weekday headers.
/// All option dates must be valid and ordered. An invalid caller selection is not drawn.
pub fn calendar(
    ctx: *Context,
    src: SourceLocation,
    selected: *?Date,
    options: CalendarOptions,
) Error!Result {
    assert(options.initial_date.valid());
    assert(options.minimum.valid());
    assert(options.maximum.valid());
    assert(options.minimum.order_key() <= options.maximum.order_key());
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    const current = selected.*;
    const start = if (current != null and current.?.valid()) current.? else options.initial_date;
    var cursor = state.cursor orelse start;
    if (!std.meta.eql(current, state.seen) or options.focus_on_open) cursor = start;
    cursor = options.clamp(cursor);

    if (options.focus_on_open and !options.disabled) ctx.focus = id;
    const hit = try element.interact(ctx, src, id, .{
        .tab = .field,
        .tab_index = options.tab_index,
        .disabled = options.disabled,
        .click = false,
    });
    const shown = cursor;
    var hits: Hits = .{};
    var picked = try pointer(ctx, src, id, &cursor, &hits, &options);
    if (hit.focused) {
        if (navigate(ctx, src, &cursor, &options)) |date| picked = date;
    }
    const value: ?Date = if (picked) |date| date else current;
    const visible_hits: Hits = if (shown.month_key() == cursor.month_key()) hits else .{};
    try draw_grid(ctx, id, cursor, value, &visible_hits, hit.ring, &options);

    state.cursor = cursor;
    state.seen = value;
    selected.* = value;
    return .{ .changed = !std.meta.eql(value, current), .picked = picked };
}

fn navigate(
    ctx: *Context,
    src: SourceLocation,
    cursor: *Date,
    options: *const CalendarOptions,
) ?Date {
    var picked: ?Date = null;
    const events = ctx.frame_events();
    assert(events.len <= ctx.options.events_max);
    for (events) |*event| {
        if (event.handled) continue;
        const key = switch (event.data) {
            .key => |key| key,
            else => continue,
        };
        if (key.mods.ctrl or key.mods.alt or key.mods.super) continue;
        if (key.mods.shift and key.code != .page_up and key.code != .page_down) continue;
        const moved: Date = switch (key.code) {
            .left => cursor.shift_days(-1),
            .right => cursor.shift_days(1),
            .up => cursor.shift_days(-7),
            .down => cursor.shift_days(7),
            .page_up => cursor.shift_month(if (key.mods.shift) -12 else -1),
            .page_down => cursor.shift_month(if (key.mods.shift) 12 else 1),
            .enter, .codepoint => saved: {
                if (key.code == .codepoint and key.codepoint != ' ') continue;
                if (options.allows(cursor.*)) picked = cursor.*;
                break :saved cursor.*;
            },
            else => continue,
        };
        cursor.* = options.clamp(moved);
        ctx.handle(event, src);
    }
    return picked;
}

const HeaderButton = enum { previous, next };

// Address the old layout before registering the new grid with the same source and keys.
fn part_source() SourceLocation {
    return @src();
}

fn nav_key(button: HeaderButton) id_file.Key {
    return .{ .number = @backingInt(button) };
}

fn nav_id(parent: Id, button: HeaderButton) Id {
    const header = id_file.make(parent, part_source(), .none);
    return id_file.make(header, part_source(), nav_key(button));
}

fn day_id(parent: Id, slot: usize, date: Date) Id {
    const week = id_file.make(parent, part_source(), .{ .number = slot / WEEKDAYS.len });
    return id_file.make(week, part_source(), .{ .number = date.order_key() });
}

fn day_at(month: Date, slot: usize) ?Date {
    assert(slot < DAY_SLOTS);
    var date: Date = .{ .year = month.year, .month = month.month, .day = 1 };
    const offset = date.weekday();
    if (slot < offset) return null;
    const day = slot - offset + 1;
    if (day > days_in_month(date.year, date.month)) return null;
    date.day = @intCast(day);
    return date;
}

fn nav_off(options: *const CalendarOptions, date: Date, button: HeaderButton) bool {
    return options.disabled or switch (button) {
        .previous => date.month_key() <= options.minimum.month_key(),
        .next => date.month_key() >= options.maximum.month_key(),
    };
}

fn pointer(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    cursor: *Date,
    hits: *Hits,
    options: *const CalendarOptions,
) Error!?Date {
    if (options.disabled) return null;
    const shown = cursor.*;
    hits.previous = try element.interact(ctx, src, nav_id(id, .previous), .{
        .tab = null,
        .disabled = nav_off(options, shown, .previous),
    });
    hits.next = try element.interact(ctx, src, nav_id(id, .next), .{
        .tab = null,
        .disabled = nav_off(options, shown, .next),
    });
    if (hits.previous.clicked) cursor.* = options.clamp(shown.shift_month(-1));
    if (hits.next.clicked) cursor.* = options.clamp(shown.shift_month(1));
    var picked: ?Date = null;
    for (&hits.days, 0..) |*hit, slot| {
        const date = day_at(shown, slot) orelse continue;
        hit.* = try element.interact(ctx, src, day_id(id, slot, date), .{
            .tab = null,
            .disabled = !options.allows(date),
        });
        if (hit.clicked) {
            picked = date;
            cursor.* = date;
        }
    }
    return picked;
}

fn draw_grid(
    ctx: *Context,
    id: Id,
    cursor: Date,
    value: ?Date,
    hits: *const Hits,
    ring: bool,
    options: *const CalendarOptions,
) Error!void {
    const width = cell_width(&ctx.metrics, options.size);
    const height = ctx.metrics.control_height(options.size);
    try element.box_open(ctx, id, .{
        .tag = options.tag,
        .direction = .column,
        .width = .{ .fixed = width * WEEKDAYS.len },
        .semantic = .group,
        .accessible_label = "Calendar",
    });
    defer ctx.close();
    try draw_header(ctx, cursor, hits, options);
    _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = height } });
    for (WEEKDAYS, 0..) |day, index| {
        _ = try element.box_begin(ctx, @src(), .{
            .key = .{ .number = index },
            .width = .{ .fixed = width },
            .height = .grow,
            .align_x = .center,
            .align_y = .center,
        });
        _ = try element.label(ctx, @src(), day, .{ .color = .muted, .wrap = .none });
        ctx.close();
    }
    ctx.close();
    for (0..WEEK_COUNT) |week| {
        _ = try element.box_begin(ctx, part_source(), .{
            .key = .{ .number = week },
            .height = .{ .fixed = height },
        });
        defer ctx.close();
        for (0..WEEKDAYS.len) |column| {
            const slot = week * WEEKDAYS.len + column;
            if (day_at(cursor, slot)) |date| {
                var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
                var bytes: [2]u8 = undefined;
                const number = std.mem.print(&bytes, "{d}", .{date.day}) catch unreachable;
                const tag = child_tag(&tag_bytes, options.tag, number);
                const off = options.disabled or !options.allows(date);
                var states = hits.days[slot].states(std.meta.eql(value, @as(?Date, date)), off);
                states.focus = ring and cursor.day == date.day;
                const iso = date.iso_text();
                const day = try ctx.make_id(part_source(), .{ .number = date.order_key() });
                try draw_cell(ctx, day, number, tag, &iso, width, states);
            } else {
                _ = try element.box_begin(ctx, @src(), .{
                    .key = .{ .number = column },
                    .width = .{ .fixed = width },
                });
                ctx.close();
            }
        }
    }
}

fn child_tag(bytes: *[TAG_BYTES_MAX]u8, parent: []const u8, part: []const u8) []const u8 {
    return if (parent.len == 0) "" else std.mem.print(bytes, "{s}.{s}", .{ parent, part }) catch "";
}

fn draw_header(
    ctx: *Context,
    cursor: Date,
    hits: *const Hits,
    options: *const CalendarOptions,
) Error!void {
    const width = cell_width(&ctx.metrics, options.size);
    _ = try element.box_begin(ctx, part_source(), .{
        .width = .grow,
        .height = .{ .fixed = ctx.metrics.control_height(options.size) },
    });
    defer ctx.close();
    var tags: [TAG_BYTES_MAX]u8 = undefined;
    const previous = hits.previous.states(false, nav_off(options, cursor, .previous));
    const next = hits.next.states(false, nav_off(options, cursor, .next));
    const prev_id = try ctx.make_id(part_source(), nav_key(.previous));
    const prev_tag = child_tag(&tags, options.tag, "prev");
    try draw_cell(ctx, prev_id, "‹", prev_tag, "Previous month", width, previous);
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
    });
    var bytes: [14]u8 = undefined; // September and four year digits fit.
    const name = MONTH_NAMES[cursor.month - 1];
    const month = if (options.size == .compact or options.size == .default) name[0..3] else name;
    const label = std.mem.print(&bytes, "{s} {d}", .{ month, cursor.year }) catch unreachable;
    _ = try element.label(ctx, @src(), label, .{
        .wrap = .none,
        .color = if (options.disabled) .faint else .strong,
    });
    ctx.close();
    const next_id = try ctx.make_id(part_source(), nav_key(.next));
    const next_tag = child_tag(&tags, options.tag, "next");
    try draw_cell(ctx, next_id, "›", next_tag, "Next month", width, next);
}

fn draw_cell(
    ctx: *Context,
    id: Id,
    label: []const u8,
    tag: []const u8,
    accessible: []const u8,
    width: f32,
    states: @import("style.zig").States,
) Error!void {
    var look = element.resolve(ctx, .segment, .none, states);
    if (states.focus and ctx.metrics.unit == .pixel) look.border = .focus;
    try element.styled_open(ctx, id, look, .{
        .tag = tag,
        .semantic = .button,
        .accessible_label = accessible,
        .width = .{ .fixed = width },
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
        .overlay_border = true,
    });
    defer ctx.close();
    _ = try element.label(ctx, @src(), label, .{
        .color = look.text(),
        .mods = look.focus_mark(&ctx.metrics),
        .wrap = .none,
    });
}
