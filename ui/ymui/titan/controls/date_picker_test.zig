//! Verify the control in whole frames.
const std = @import("std");
const widget = @import("date_picker.zig");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;
const FRAMES = [_]metrics.Metrics{
    .cells(50, 20),
    .pixels(.{ .width = 400, .height = 350 }, 1),
};

const Date = @import("calendar.zig").Date;
const DateRange = @import("calendar.zig").DateRange;
const INITIAL_DATE: Date = .{ .year = 2024, .month = 2, .day = 28 };

const Probe = struct {
    ctx: *context.Context,
    testing: Testing,
    date: ?Date = null,
    range_mode: bool = false,
    time_mode: bool = false,
    date_time: ?widget.DateTime = null,
    time: widget.TimeOptions = .{ .tag = "clock" },
    time_range_mode: bool = false,
    time_range: ?widget.DateTimeRange = null,
    range_time: widget.RangeTimeOptions = .{
        .start = .{ .tag = "arrival", .default_time = .{ .hour = 9, .second = 12 } },
        .end_tag = "departure",
        .default_end = .{ .hour = 17, .second = 23 },
    },
    range: ?DateRange = null,
    options: widget.DatePickerOptions = .{
        .tag = "date",
        .popup_tag = "popup",
        .cleanable = true,
        .calendar = .{ .tag = "grid", .initial_date = INITIAL_DATE },
    },
    opens: u32 = 0,
    closes: u32 = 0,
    changes: u32 = 0,

    fn init(frame: metrics.Metrics) error{OutOfMemory}!Probe {
        return .{ .ctx = try context.Context.create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    pub fn run(probe: *Probe, ctx: *context.Context) context.Error!void {
        const result = if (probe.time_range_mode)
            try widget.date_time_picker_range(ctx, @src(), &probe.time_range, .{
                .date = probe.options,
                .time = probe.range_time,
            })
        else if (probe.time_mode)
            try widget.date_time_picker(ctx, @src(), &probe.date_time, .{
                .date = probe.options,
                .time = probe.time,
            })
        else if (probe.range_mode)
            try widget.date_picker_range(ctx, @src(), &probe.range, probe.options)
        else
            try widget.date_picker(ctx, @src(), &probe.date, probe.options);
        probe.opens += @intFromBool(result.opened);
        probe.closes += @intFromBool(result.closed);
        probe.changes += @intFromBool(result.changed);
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.testing.settle(probe.ctx, probe);
    }

    fn key(probe: *Probe, code: @import("ymui").event.KeyCode) !void {
        try probe.testing.press_key(code, .{});
        try probe.settle();
    }

    fn click(probe: *Probe, tag: []const u8) !void {
        try probe.testing.click_tag(probe.ctx, tag);
        try probe.settle();
    }

    fn has(probe: *Probe, text: []const u8) bool {
        return std.mem.find(u8, probe.testing.recorded(), text) != null;
    }

    fn box(probe: *Probe, tag: []const u8) error{TagNotFound}!metrics.Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.TagNotFound;
    }
};

test "ymui wave7 date picker: keyboard picks, returns focus and clears" {
    var probe: Probe = try .init(FRAMES[0]);
    defer probe.deinit();
    try probe.settle();
    try expect(probe.has("Pick a date"));
    try probe.key(.tab);
    const trigger = probe.ctx.find_tag("date").?;
    try expect_equal(trigger, probe.ctx.focus);
    try probe.key(.enter);
    try expect_equal(1, probe.opens);
    try expect_equal(probe.ctx.find_tag("grid").?, probe.ctx.focus);
    try probe.key(.right);
    try expect_equal(null, probe.date);
    try probe.key(.enter);
    try expect_equal(Date{ .year = 2024, .month = 2, .day = 29 }, probe.date.?);
    try expect_equal(trigger, probe.ctx.focus);
    try expect_equal(1, probe.closes);
    try expect(probe.has("2024-02-29"));
    try probe.key(.delete);
    try expect_equal(null, probe.date);
    try expect_equal(2, probe.changes);
}

test "ymui wave7 date picker: Escape and outside press preserve the value" {
    var probe: Probe = try .init(FRAMES[0]);
    defer probe.deinit();
    probe.date = INITIAL_DATE;
    try probe.settle();
    try probe.click("date");
    try probe.key(.page_down);
    try expect(probe.has("March 2024"));
    try probe.key(.escape);
    try expect_equal(INITIAL_DATE, probe.date.?);
    try expect_equal(probe.ctx.find_tag("date").?, probe.ctx.focus);
    try probe.click("date");
    try expect(probe.has("February 2024"));
    try probe.testing.click(.{ .x = 48, .y = 18 });
    try probe.settle();
    try expect_equal(2, probe.closes);
    try expect_equal(INITIAL_DATE, probe.date.?);
    try expect_equal(0, probe.changes);
    probe.options.disabled = true;
    try probe.settle();
    try probe.click("date");
    try probe.key(.tab);
    try probe.key(.enter);
    try expect_equal(2, probe.opens);
    try expect_equal(@import("ymui").id.Id.none, probe.ctx.focus);
}

test "ymui wave7 date picker: popup fits the grid in cells and pixels" {
    for (FRAMES, [_]f32{ 1, 4 }, [_]f32{ 1, 28 }) |frame, inset, row| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        try probe.settle();
        const trigger = try probe.box("date");
        try probe.click("date");
        const popup = try probe.box("popup");
        const grid = try probe.box("grid");
        try expect_equal(row, trigger.height);
        try expect_equal(trigger.y + trigger.height, popup.y);
        try expect_equal(popup.x + inset, grid.x);
        try expect_equal(popup.y + inset, grid.y);
        try expect_equal(grid.width + 2 * inset, popup.width);
        try expect_equal(grid.height + 2 * inset, popup.height);
        try expect(probe.has("February 2024"));
        try probe.click("grid.7");
        try expect_equal(7, probe.date.?.day);
    }
}
test "ymui wave7 date picker gallery: draw at the body origin" {
    const Page = @import("../gallery/Wave7Dates.zig");
    const Screen = struct {
        page: Page = .{},

        pub fn run(screen: *@This(), ctx: *context.Context) context.Error!void {
            try screen.page.draw(ctx);
        }
    };
    for (FRAMES) |frame| {
        const ctx = try context.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var testing: Testing = .init(gpa, frame);
        defer testing.deinit();
        var screen: Screen = .{};
        _ = try testing.settle(ctx, &screen);
        try expect(ctx.find_tag("wave7_calendar") != null);
        try expect(ctx.find_tag("wave7_date_picker") != null);
        try expect(ctx.find_tag("wave7_time_field") != null);
    }
}

test "ymui wave8 date picker: multi-month range commits only after both picks" {
    var probe: Probe = try .init(.cells(60, 20));
    defer probe.deinit();
    probe.range_mode = true;
    probe.options.calendar.months = .two;
    try probe.settle();
    try probe.click("date");
    try expect_equal(45, (try probe.box("popup")).width);
    try probe.click("grid.2024-03-02");
    try expect_equal(null, probe.range);
    try probe.key(.escape);
    try expect_equal(null, probe.range);
    try expect_equal(probe.ctx.find_tag("date").?, probe.ctx.focus);
    try probe.click("date");
    try probe.key(.enter);
    try expect_equal(null, probe.range);
    try probe.click("grid.2024-03-03");
    try expect_equal(1, probe.changes);
    try expect_equal(INITIAL_DATE, probe.range.?.start);
    try expect_equal(Date{ .year = 2024, .month = 3, .day = 3 }, probe.range.?.end);
    try expect(probe.has("2024-02-28 - 2024-03-03"));
    try expect_equal(probe.ctx.find_tag("date").?, probe.ctx.focus);
    try probe.key(.delete);
    try expect_equal(null, probe.range);
}

test "ymui wave8 date picker: display formats apply to a day and to both range endpoints" {
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.date = .{ .year = 2024, .month = 2, .day = 29 };
        try probe.settle();
        try expect(probe.has("2024-02-29"));
        probe.options.format = .month_first;
        try probe.settle();
        try expect(probe.has("02/29/2024"));
        try expect(!probe.has("2024-02-29"));
        probe.range_mode = true;
        probe.range = .{ .start = probe.date.?, .end = .{ .year = 2024, .month = 3, .day = 6 } };
        probe.options.format = .day_first;
        try probe.settle();
        try expect(probe.has("29/02/2024 - 06/03/2024"));
        try expect_equal(0, probe.changes);
    }
}
test "ymui date picker: custom patterns render both endpoints without changing the value" {
    const pattern = try widget.DatePattern.parse("%a %e %b %Y · %I:%M:%S %p %%");
    for ([_]metrics.Metrics{
        .cells(90, 20), .pixels(.{ .width = 800, .height = 350 }, 1),
    }) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.time_range_mode = true;
        probe.options.format = .{ .pattern = &pattern };
        probe.time_range = .{
            .start = .{ .date = INITIAL_DATE, .time = .{ .hour = 0, .second = 35 } },
            .end = .{ .date = .{ .year = 2024, .month = 3, .day = 1 }, .time = .{ .hour = 13 } },
        };
        try probe.settle();
        const expected = "Wed 28 Feb 2024 · 12:00:00 AM % - Fri  1 Mar 2024 · 01:00:00 PM %";
        try expect(probe.has(expected));
        try expect_equal(35, probe.time_range.?.start.time.second);
        try expect_equal(0, probe.changes);
    }
    try std.testing.expectError(error.InvalidPattern, widget.DatePattern.parse("%"));
    try std.testing.expectError(error.InvalidPattern, widget.DatePattern.parse("%Z"));
    try std.testing.expectError(error.InvalidPattern, widget.DatePattern.parse("x\ny"));
    const excessive: [widget.DatePattern.SOURCE_BYTES_MAX + 1]u8 = @splat('X');
    try std.testing.expectError(error.PatternTooLong, widget.DatePattern.parse(&excessive));
    const long = "%B%B%B%B%B%B%B%B%B%B%B%B%B%B%B";
    try std.testing.expectError(error.DisplayTooLong, widget.DatePattern.parse(long));
}

test "ymui date picker: its width fits the visible value or placeholder" {
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.options.placeholder = "Appointment date";
        try probe.settle();
        const empty = try probe.box("date");
        probe.date = INITIAL_DATE;
        try probe.settle();
        const single = try probe.box("date");
        try expect(single.width < empty.width);
        probe.range_mode = true;
        probe.options.placeholder = "Trip dates";
        try probe.settle();
        const prompt = try probe.box("date");
        try expect(prompt.width < empty.width);
        probe.range = .{ .start = INITIAL_DATE, .end = INITIAL_DATE };
        try probe.settle();
        try expect((try probe.box("date")).width > prompt.width);
    }
}
test "ymui wave8 date picker: presets obey restrictions and commit only on activation" {
    const leap: Date = .{ .year = 2024, .month = 2, .day = 29 };
    const march: Date = .{ .year = 2024, .month = 3, .day = 1 };
    const allowed: DateRange = .{ .start = leap, .end = march };
    const presets: []const widget.Preset = &.{
        .{ .label = "Leap day", .tag = "leap", .value = .{ .date = leap } },
        .{ .label = "Too early", .tag = "early", .value = .{ .date = Date.first } },
        .{ .label = "Short trip", .tag = "trip", .value = .{ .range = allowed } },
        .{ .label = "Crosses closure", .tag = "crosses", .value = .{ .range = .{
            .start = .{ .year = 2024, .month = 2, .day = 27 },
            .end = march,
        } } },
    };
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.options.presets = presets;
        probe.options.calendar.minimum = .{ .year = 2024, .month = 2, .day = 27 };
        probe.options.calendar.disabled_intervals = &.{.{
            .start = INITIAL_DATE,
            .end = INITIAL_DATE,
        }};
        try probe.settle();
        try probe.click("date");
        try expect(probe.ctx.find_tag("trip") == null);
        try probe.click("early");
        try expect_equal(null, probe.date);
        try probe.key(.escape);
        try expect_equal(0, probe.changes);
        try probe.click("date");
        try probe.click("leap");
        try expect_equal(leap, probe.date.?);
        try expect_equal(probe.ctx.find_tag("date").?, probe.ctx.focus);
        try expect(probe.ctx.find_tag("popup") == null);
        probe.range_mode = true;
        try probe.settle();
        try probe.click("date");
        try expect(probe.ctx.find_tag("leap") == null);
        try probe.click("crosses");
        try expect_equal(null, probe.range);
        try probe.click("trip");
        try expect_equal(allowed, probe.range.?);
        try expect_equal(2, probe.changes);
    }
}

test "ymui wave8 date picker: edit the time without closing the calendar" {
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.time_mode = true;
        probe.time.format = .hour_12;
        probe.time.default_time = .{ .hour = 14, .minute = 30, .second = 21 };
        try probe.settle();
        try probe.click("date");
        try probe.click("clock.hour");
        try probe.key(.up);
        try expect_equal(null, probe.date_time);
        try probe.click("grid.28");
        try expect(probe.ctx.find_tag("popup") != null);
        try expect_equal(INITIAL_DATE, probe.date_time.?.date);
        try expect_equal(0, probe.date_time.?.time.second);
        try expect(probe.has("2024-02-28 02:30 PM"));
        try probe.click("clock.hour");
        try probe.key(.up);
        try expect_equal(15, probe.date_time.?.time.hour);
        try expect(probe.has("2024-02-28 03:30 PM"));
        try probe.key(.escape);
        try expect_equal(15, probe.date_time.?.time.hour);
        try expect_equal(probe.ctx.find_tag("date").?, probe.ctx.focus);
        try probe.click("date");
        try probe.click("grid.28");
        try expect(probe.ctx.find_tag("popup") == null);
        try expect_equal(2, probe.changes);
        try probe.key(.delete);
        try expect_equal(null, probe.date_time);
    }
}

test "ymui wave8 date picker: commit a date and time preset with seconds" {
    var probe: Probe = try .init(FRAMES[1]);
    defer probe.deinit();
    probe.time_mode = true;
    probe.time.seconds = true;
    const chosen: widget.DateTime = .{
        .date = INITIAL_DATE,
        .time = .{ .hour = 6, .minute = 7, .second = 8 },
    };
    probe.options.presets = &.{.{
        .label = "Early meeting",
        .tag = "early",
        .value = .{ .date_time = chosen },
    }};
    try probe.settle();
    try probe.click("date");
    try probe.click("early");
    try expect_equal(chosen, probe.date_time.?);
    try expect_equal(1, probe.changes);
    try expect(probe.has("2024-02-28 06:07:08"));
    try expect(probe.ctx.find_tag("popup") == null);
}

test "ymui wave8 date picker: range clocks commit only after two dates and edit independently" {
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.time_range_mode = true;
        try probe.settle();
        try probe.click("date");
        try probe.click("grid.29");
        try probe.click("arrival.hour");
        try probe.key(.up);
        try expect_equal(null, probe.time_range);
        try probe.key(.escape);
        try expect_equal(null, probe.time_range);
        try expect_equal(0, probe.changes);
        try probe.click("date");
        try probe.click("grid.29");
        try probe.click("grid.28");
        try expect_equal(INITIAL_DATE, probe.time_range.?.start.date);
        try expect_equal(29, probe.time_range.?.end.date.day);
        try expect_equal(0, probe.time_range.?.start.time.second);
        try expect_equal(0, probe.time_range.?.end.time.second);
        try expect(probe.ctx.find_tag("popup") != null);
        try probe.click("arrival.hour");
        try probe.key(.up);
        try expect_equal(10, probe.time_range.?.start.time.hour);
        try expect_equal(17, probe.time_range.?.end.time.hour);
        try probe.click("departure.hour");
        try probe.key(.down);
        try expect_equal(10, probe.time_range.?.start.time.hour);
        try expect_equal(16, probe.time_range.?.end.time.hour);
        try expect(probe.has("2024-02-28 10:00 - 2024-02-29 16:00"));
        try probe.key(.escape);
        try expect_equal(3, probe.changes);
        try expect_equal(16, probe.time_range.?.end.time.hour);
        try expect_equal(probe.ctx.find_tag("date").?, probe.ctx.focus);
        try probe.click("date");
        try probe.click("grid.28");
        try probe.click("grid.29");
        try expect(probe.ctx.find_tag("popup") == null);
        try expect_equal(3, probe.changes);
        try probe.key(.delete);
        try expect_equal(null, probe.time_range);
    }
}

test "ymui wave8 date picker: same-day times stay ordered and presets respect date bounds" {
    var probe: Probe = try .init(FRAMES[1]);
    defer probe.deinit();
    probe.time_range_mode = true;
    probe.range_time.start.format = .hour_12;
    probe.range_time.start.seconds = true;
    probe.range_time.default_end = .{ .hour = 8 };
    const allowed: widget.DateTimeRange = .{
        .start = .{ .date = INITIAL_DATE, .time = .{ .hour = 7, .second = 1 } },
        .end = .{ .date = INITIAL_DATE, .time = .{ .hour = 8, .second = 2 } },
    };
    const blocked: widget.DateTimeRange = .{
        .start = .{ .date = Date.first, .time = .{} },
        .end = allowed.end,
    };
    const inverted: widget.DateTimeRange = .{ .start = allowed.end, .end = allowed.start };
    try expect(!inverted.valid());
    probe.options.calendar.minimum = INITIAL_DATE;
    probe.options.presets = &.{
        .{ .label = "Allowed", .tag = "allowed", .value = .{ .date_time_range = allowed } },
        .{ .label = "Blocked", .tag = "blocked", .value = .{ .date_time_range = blocked } },
        .{ .label = "Inverted", .tag = "inverted", .value = .{ .date_time_range = inverted } },
    };
    try probe.settle();
    try probe.click("date");
    try probe.click("blocked");
    try probe.click("inverted");
    try expect_equal(null, probe.time_range);
    try probe.click("grid.28");
    try probe.click("grid.28");
    try expect_equal(probe.time_range.?.start.time, probe.time_range.?.end.time);
    try probe.click("arrival.hour");
    try probe.key(.up);
    try expect_equal(10, probe.time_range.?.start.time.hour);
    try expect_equal(probe.time_range.?.start.time, probe.time_range.?.end.time);
    try probe.click("departure.hour");
    try probe.key(.down);
    try expect_equal(9, probe.time_range.?.end.time.hour);
    try expect_equal(probe.time_range.?.end.time, probe.time_range.?.start.time);
    try probe.click("allowed");
    try expect_equal(allowed, probe.time_range.?);
    try expect(probe.has("2024-02-28 07:00:01 AM - 2024-02-28 08:00:02 AM"));
    try expect(probe.ctx.find_tag("popup") == null);
}
