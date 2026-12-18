//! A Gregorian month grid. Arrows move the cursor; Enter, Space or a click picks a date.

const std = @import("std");
const context = @import("ymui").context;
const element = @import("ymui").element;
const id_file = @import("ymui").id;
const metrics = @import("ymui").metrics;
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

pub const DateRange = struct {
    start: Date,
    end: Date,

    pub fn ordered(first: Date, second: Date) DateRange {
        return if (first.order_key() <= second.order_key())
            .{ .start = first, .end = second }
        else
            .{ .start = second, .end = first };
    }

    pub fn valid(range: DateRange) bool {
        return range.start.valid() and range.end.valid() and
            range.start.order_key() <= range.end.order_key();
    }

    fn contains(range: DateRange, date: Date) bool {
        return date.order_key() >= range.start.order_key() and
            date.order_key() <= range.end.order_key();
    }
};

pub const DISABLED_INTERVALS_MAX = 32;

pub const Weekday = enum(u8) {
    monday,
    tuesday,
    wednesday,
    thursday,
    friday,
    saturday,
    sunday,

    fn column(first: Weekday, date: Date) u8 {
        const count: u8 = WEEKDAYS.len;
        return (date.weekday() + count - @backingInt(first)) % count;
    }
};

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
    first_weekday: Weekday = .monday,
    /// The view shows at most this many months within the date bounds.
    /// Multi-month views use tag.YYYY-MM-DD for day tags, rather than tag.D.
    months: Months = .one,
    /// Inclusive, ordered intervals. A completed range must not cross any of them.
    disabled_intervals: []const DateRange = &.{},
    /// Set for one frame to focus the grid and restart from the current selection.
    focus_on_open: bool = false,

    pub const Months = enum(u8) { one = 1, two, three };

    fn clamp(options: *const CalendarOptions, date: Date) Date {
        if (date.order_key() < options.minimum.order_key()) return options.minimum;
        if (date.order_key() > options.maximum.order_key()) return options.maximum;
        return date;
    }

    pub fn allows(options: *const CalendarOptions, date: Date) bool {
        if (!date.valid()) return false;
        if (options.clamp(date).order_key() != date.order_key()) return false;
        if (options.weekdays_only and date.weekday() >= 5) return false;
        assert(options.disabled_intervals.len <= DISABLED_INTERVALS_MAX);
        for (options.disabled_intervals) |interval| {
            if (interval.contains(date)) return false;
        }
        return true;
    }

    /// Weekday restrictions apply to the endpoints, not the days in between.
    pub fn allows_range(options: *const CalendarOptions, range: DateRange) bool {
        if (!range.valid()) return false;
        if (!options.allows(range.start) or !options.allows(range.end)) return false;
        assert(options.disabled_intervals.len <= DISABLED_INTERVALS_MAX);
        for (options.disabled_intervals) |interval| {
            if (range.contains(interval.start)) return false;
        }
        return true;
    }

    fn month_count(options: *const CalendarOptions) u8 {
        const span = options.maximum.month_key() - options.minimum.month_key() + 1;
        assert(span > 0);
        return @intCast(@min(span, @backingInt(options.months)));
    }
};

pub const Result = struct {
    changed: bool = false,
    /// Set on explicit selection, even when the date did not change.
    picked: ?Date = null,
};

pub const RangeResult = struct {
    changed: bool = false,
    /// Set on the second pick, even when the range did not change.
    picked: ?DateRange = null,
};

const Selection = union(enum) {
    single: ?Date,
    range: ?DateRange,

    fn start(selection: Selection) ?Date {
        return switch (selection) {
            .single => |date| if (date) |value| (if (value.valid()) value else null) else null,
            .range => |range| if (range) |value| blk: {
                break :blk if (value.valid()) value.start else null;
            } else null,
        };
    }

    fn contains(selection: Selection, date: Date) bool {
        return switch (selection) {
            .single => |value| std.meta.eql(value, @as(?Date, date)),
            .range => |value| if (value) |range| range.valid() and range.contains(date) else false,
        };
    }
};

const View = struct {
    cursor: Date,
    first: Date,
    count: u8,

    fn follow(view: *View, options: *const CalendarOptions) void {
        view.cursor = options.clamp(view.cursor);
        const delta = view.cursor.month_key() - view.first.month_key();
        if (delta < 0) view.first = view.cursor;
        if (delta >= view.count) view.first = view.cursor.shift_month(1 - @as(i32, view.count));
        const last_start = options.maximum.shift_month(1 - @as(i32, view.count));
        if (view.first.month_key() > last_start.month_key()) view.first = last_start;
        if (view.first.month_key() < options.minimum.month_key()) view.first = options.minimum;
    }
};

const State = struct {
    view: ?View = null,
    seen: ?Selection = null,
    anchor: ?Date = null,
};
const Hit = element.Interaction;
const Hits = struct {
    previous: Hit = .{ .id = .none },
    next: Hit = .{ .id = .none },
    days: [DAY_SLOTS]Hit = @splat(.{ .id = .none }),
};
const MONTHS_MAX = @backingInt(CalendarOptions.Months.three);

pub fn cell_width(frame: *const metrics.Metrics, size: metrics.ControlSize) f32 {
    return if (frame.unit == .cell) 3 else frame.control_height(size);
}

pub fn grid_size(frame: *const metrics.Metrics, options: *const CalendarOptions) metrics.Size {
    const count: f32 = @floatFromInt(options.month_count());
    const gap: f32 = @floatFromInt(frame.space(.sm));
    return .{
        .width = count * WEEKDAYS.len * cell_width(frame, options.size) + (count - 1) * gap,
        .height = (WEEK_COUNT + 2) * frame.control_height(options.size),
    };
}

/// All option dates and intervals must be valid and ordered.
/// An invalid caller selection is not drawn.
pub fn calendar(
    ctx: *Context,
    src: SourceLocation,
    selected: *?Date,
    options: CalendarOptions,
) Error!Result {
    const picked = (try run(ctx, src, .{ .single = selected.* }, &options)).single;
    const value = picked orelse return .{};
    const changed = !std.meta.eql(selected.*, @as(?Date, value));
    selected.* = value;
    return .{ .changed = changed, .picked = value };
}

/// The first pick starts a range. The next allowed pick orders and commits both endpoints.
/// `focus_on_open` and external changes to the selection cancel an unfinished range.
pub fn calendar_range(
    ctx: *Context,
    src: SourceLocation,
    selected: *?DateRange,
    options: CalendarOptions,
) Error!RangeResult {
    const picked = (try run(ctx, src, .{ .range = selected.* }, &options)).range;
    const value = picked orelse return .{};
    const changed = !std.meta.eql(selected.*, @as(?DateRange, value));
    selected.* = value;
    return .{ .changed = changed, .picked = value };
}

fn run(
    ctx: *Context,
    src: SourceLocation,
    selection: Selection,
    options: *const CalendarOptions,
) Error!Selection {
    assert(options.initial_date.valid());
    assert(options.minimum.valid());
    assert(options.maximum.valid());
    assert(options.minimum.order_key() <= options.maximum.order_key());
    assert(options.disabled_intervals.len <= DISABLED_INTERVALS_MAX);
    for (options.disabled_intervals) |interval| assert(interval.valid());
    const id = try ctx.make_id(src, options.key);
    const state = try ctx.state(State, id, 0, .{});
    const start = selection.start() orelse options.initial_date;
    const initial: View = .{ .first = start, .cursor = start, .count = options.month_count() };
    var view = state.view orelse initial;
    if (!std.meta.eql(state.seen, @as(?Selection, selection)) or options.focus_on_open) {
        view = initial;
        state.anchor = null;
    }
    view.count = initial.count;
    view.follow(options);
    if (state.anchor) |anchor| {
        if (!options.allows(anchor)) state.anchor = null;
    }

    if (options.focus_on_open and !options.disabled) ctx.focus = id;
    const hit = try element.interact(ctx, src, id, .{
        .tab = .field,
        .tab_index = options.tab_index,
        .disabled = options.disabled,
        .click = false,
    });
    const shown = view.first;
    var hits: [MONTHS_MAX]Hits = @splat(.{});
    var pick = try pointer(ctx, src, id, &view, &hits, options, state.anchor);
    if (hit.focused) {
        if (navigate(ctx, src, &view.cursor, options, state.anchor)) |date| pick = date;
    }
    var picked: Selection = switch (selection) {
        .single => .{ .single = pick },
        .range => .{ .range = null },
    };
    if (selection == .range) if (pick) |date| {
        if (state.anchor) |anchor| {
            picked.range = .ordered(anchor, date);
            state.anchor = null;
        } else {
            state.anchor = date;
        }
    };
    const value = if (picked.start() != null) picked else selection;
    view.follow(options);
    if (shown.month_key() != view.first.month_key()) hits = @splat(.{});
    try draw_view(ctx, id, &view, .{
        .value = value,
        .anchor = state.anchor,
        .ring = hit.ring,
    }, &hits, options);

    state.view = view;
    state.seen = value;
    return picked;
}

fn can_pick(options: *const CalendarOptions, date: Date, anchor: ?Date) bool {
    if (anchor) |start| return options.allows_range(.ordered(start, date));
    return options.allows(date);
}

fn navigate(
    ctx: *Context,
    src: SourceLocation,
    cursor: *Date,
    options: *const CalendarOptions,
    anchor: ?Date,
) ?Date {
    var picked: ?Date = null;
    const first = options.first_weekday;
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
            .home => cursor.shift_days(-@as(i8, @intCast(first.column(cursor.*)))),
            .end => cursor.shift_days(6 - @as(i8, @intCast(first.column(cursor.*)))),
            .page_up => cursor.shift_month(if (key.mods.shift) -12 else -1),
            .page_down => cursor.shift_month(if (key.mods.shift) 12 else 1),
            .enter, .codepoint => saved: {
                if (key.code == .codepoint and key.codepoint != ' ') continue;
                if (can_pick(options, cursor.*, anchor)) picked = cursor.*;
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

fn day_at(month: Date, slot: usize, first: Weekday) ?Date {
    assert(slot < DAY_SLOTS);
    var date: Date = .{ .year = month.year, .month = month.month, .day = 1 };
    const offset = first.column(date);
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

fn month_id(id: Id, index: usize, options: *const CalendarOptions) Id {
    if (options.months == .one) return id;
    return id_file.make(id, @src(), .{ .number = index });
}

fn pointer(
    ctx: *Context,
    src: SourceLocation,
    id: Id,
    view: *View,
    hits: *[MONTHS_MAX]Hits,
    options: *const CalendarOptions,
    anchor: ?Date,
) Error!?Date {
    if (options.disabled) return null;
    assert(view.count <= MONTHS_MAX);
    const first = view.first;
    var picked: ?Date = null;
    for (hits[0..view.count], 0..) |*panel, index| {
        const month = first.shift_month(@intCast(index));
        const panel_id = month_id(id, index, options);
        if (index == 0) {
            panel.previous = try element.interact(ctx, src, nav_id(panel_id, .previous), .{
                .tab = null,
                .disabled = nav_off(options, month, .previous),
            });
        }
        if (index + 1 == view.count) {
            panel.next = try element.interact(ctx, src, nav_id(panel_id, .next), .{
                .tab = null,
                .disabled = nav_off(options, month, .next),
            });
        }
        const step: i32 = if (panel.previous.clicked) -1 else if (panel.next.clicked) 1 else 0;
        if (step != 0) {
            view.first = first.shift_month(step);
            view.cursor = view.cursor.shift_month(step);
        }
        for (&panel.days, 0..) |*hit, slot| {
            const date = day_at(month, slot, options.first_weekday) orelse continue;
            hit.* = try element.interact(ctx, src, day_id(panel_id, slot, date), .{
                .tab = null,
                .disabled = !can_pick(options, date, anchor),
            });
            if (hit.clicked) {
                picked = date;
                view.cursor = date;
            }
        }
    }
    return picked;
}

const Paint = struct { value: Selection, anchor: ?Date, ring: bool };

fn draw_view(
    ctx: *Context,
    id: Id,
    view: *const View,
    paint: Paint,
    hits: *const [MONTHS_MAX]Hits,
    options: *const CalendarOptions,
) Error!void {
    assert(view.count <= MONTHS_MAX);
    if (options.months != .one) {
        try element.box_open(ctx, id, .{
            .tag = options.tag,
            .width = .{ .fixed = grid_size(&ctx.metrics, options).width },
            .semantic = .group,
            .accessible_label = "Calendar",
            .gap = .sm,
        });
    }
    defer if (options.months != .one) ctx.close();
    for (hits[0..view.count], 0..) |*panel, index| {
        const month = view.first.shift_month(@intCast(index));
        try draw_grid(ctx, month_id(id, index, options), .{
            .month = month,
            .cursor = view.cursor,
            .previous = index == 0,
            .next = index + 1 == view.count,
        }, paint, panel, options);
    }
}

const Panel = struct { month: Date, cursor: Date, previous: bool, next: bool };

fn draw_grid(
    ctx: *Context,
    id: Id,
    panel: Panel,
    paint: Paint,
    hits: *const Hits,
    options: *const CalendarOptions,
) Error!void {
    const width = cell_width(&ctx.metrics, options.size);
    const height = ctx.metrics.control_height(options.size);
    try element.box_open(ctx, id, .{
        .tag = if (options.months == .one) options.tag else "",
        .direction = .column,
        .width = .{ .fixed = width * WEEKDAYS.len },
        .semantic = .group,
        .accessible_label = "Calendar",
    });
    defer ctx.close();
    try draw_header(ctx, panel, hits, options);
    _ = try element.box_begin(ctx, @src(), .{ .height = .{ .fixed = height } });
    for (0..WEEKDAYS.len) |index| {
        const day = WEEKDAYS[(index + @backingInt(options.first_weekday)) % WEEKDAYS.len];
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
            if (day_at(panel.month, slot, options.first_weekday)) |date| {
                var tag_bytes: [TAG_BYTES_MAX]u8 = undefined;
                var bytes: [2]u8 = undefined;
                const number = std.mem.print(&bytes, "{d}", .{date.day}) catch unreachable;
                const iso = date.iso_text();
                const tag = child_tag(&tag_bytes, options.tag, if (options.months == .one)
                    number
                else
                    &iso);
                const off = options.disabled or !can_pick(options, date, paint.anchor);
                const on = if (paint.anchor) |anchor|
                    std.meta.eql(anchor, date)
                else
                    paint.value.contains(date);
                var states = hits.days[slot].states(on, off);
                states.focus = paint.ring and std.meta.eql(panel.cursor, date);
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
    panel: Panel,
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
    if (panel.previous) {
        const previous = hits.previous.states(false, nav_off(options, panel.month, .previous));
        const prev_id = try ctx.make_id(part_source(), nav_key(.previous));
        const prev_tag = child_tag(&tags, options.tag, "prev");
        try draw_cell(ctx, prev_id, "‹", prev_tag, "Previous month", width, previous);
    }
    _ = try element.box_begin(ctx, @src(), .{
        .width = .grow,
        .height = .grow,
        .align_x = .center,
        .align_y = .center,
    });
    var bytes: [14]u8 = undefined; // September and four year digits fit.
    const name = MONTH_NAMES[panel.month.month - 1];
    const month = if (options.size == .compact or options.size == .default) name[0..3] else name;
    const label = std.mem.print(&bytes, "{s} {d}", .{ month, panel.month.year }) catch unreachable;
    _ = try element.label(ctx, @src(), label, .{
        .wrap = .none,
        .color = if (options.disabled) .faint else .strong,
    });
    ctx.close();
    if (panel.next) {
        const next = hits.next.states(false, nav_off(options, panel.month, .next));
        const next_id = try ctx.make_id(part_source(), nav_key(.next));
        const next_tag = child_tag(&tags, options.tag, "next");
        try draw_cell(ctx, next_id, "›", next_tag, "Next month", width, next);
    }
}

fn draw_cell(
    ctx: *Context,
    id: Id,
    label: []const u8,
    tag: []const u8,
    accessible: []const u8,
    width: f32,
    states: @import("ymui").style.States,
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
