//! Month grid navigation, selection, and recorded layout.
const std = @import("std");
const calendar_file = @import("calendar.zig");
const context = @import("ymui").context;
const Rect = @import("ymui").metrics.Rect;
const Metrics = @import("ymui").metrics.Metrics;
const Testing = @import("ymui").testing.Testing;
const Date = calendar_file.Date;
const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expect_equal = std.testing.expectEqual;

const Probe = struct {
    ctx: *context.Context,
    testing: Testing,
    date: ?Date = .{ .year = 2024, .month = 1, .day = 31 },
    options: calendar_file.CalendarOptions = .{ .tag = "cal" },
    picked: ?Date = null,
    range_mode: bool = false,
    range: ?calendar_file.DateRange = null,

    fn init(frame: Metrics) error{OutOfMemory}!Probe {
        return .{ .ctx = try context.Context.create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    pub fn run(probe: *Probe, ctx: *context.Context) context.Error!void {
        if (probe.range_mode) {
            _ = try calendar_file.calendar_range(ctx, @src(), &probe.range, probe.options);
            return;
        }
        const result = try calendar_file.calendar(ctx, @src(), &probe.date, probe.options);
        if (result.picked) |date| probe.picked = date;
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

    fn box(probe: *Probe, tag: []const u8) error{TagNotFound}!Rect {
        const id = probe.ctx.find_tag(tag) orelse return error.TagNotFound;
        return probe.ctx.box_of(id) orelse error.TagNotFound;
    }
};

test "ymui wave7 calendar: leap day, month, week and year navigation" {
    var probe: Probe = try .init(.cells(40, 16));
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    try expect_equal(probe.ctx.find_tag("cal").?, probe.ctx.focus);
    try expect(probe.has("\"31\" underline"));
    try probe.key(.page_down);
    try expect(probe.has("February 2024"));
    try expect_equal(31, probe.date.?.day);
    try probe.key(.enter);
    try expect_equal(Date{ .year = 2024, .month = 2, .day = 29 }, probe.date.?);
    try probe.key(.right);
    try probe.key(.up);
    try probe.key(.enter);
    try expect_equal(Date{ .year = 2024, .month = 2, .day = 23 }, probe.date.?);
    try probe.testing.press_key(.page_down, .{ .shift = true });
    try probe.settle();
    try expect(probe.has("February 2025"));
    try expect_equal(2024, probe.date.?.year);
    try expect(!(Date{ .year = 1900, .month = 2, .day = 29 }).valid());
    try expect((Date{ .year = 2000, .month = 2, .day = 29 }).valid());
}

test "ymui wave7 calendar: pointer month buttons and date restrictions" {
    var probe: Probe = try .init(.cells(40, 16));
    defer probe.deinit();
    probe.options.weekdays_only = true;
    probe.options.maximum = .{ .year = 2024, .month = 2, .day = 29 };
    try probe.settle();
    try probe.click("cal.next");
    try expect(probe.has("February 2024"));
    try probe.click("cal.next");
    try expect(probe.has("February 2024"));
    try probe.click("cal.3");
    try expect_equal(null, probe.picked);
    try probe.click("cal.5");
    try expect_equal(Date{ .year = 2024, .month = 2, .day = 5 }, probe.picked.?);
    try expect(!probe.has("underline"));
    try probe.click("cal.prev");
    try expect(probe.has("January 2024"));
    probe.options.disabled = true;
    try probe.settle();
    try probe.click("cal.8");
    try probe.key(.tab);
    try probe.key(.enter);
    try expect_equal(@import("ymui").id.Id.none, probe.ctx.focus);
    try expect_equal(5, probe.date.?.day);
}

test "ymui wave7 calendar: seven columns and six weeks in cells and pixels" {
    const frames = [_]Metrics{ .cells(40, 16), .pixels(.{ .width = 400, .height = 320 }, 1) };
    for (frames, [_]f32{ 3, 28 }, [_]f32{ 1, 28 }) |frame, width, height| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        try probe.settle();
        try expect_equal(Rect{ .width = 7 * width, .height = 8 * height }, try probe.box("cal"));
        const first = try probe.box("cal.1");
        const second = try probe.box("cal.2");
        try expect_equal(Rect{ .y = 2 * height, .width = width, .height = height }, first);
        try expect_equal(first.x + width, second.x);
        try expect(probe.has("color=selection"));
        try expect(probe.has("\"Mo\""));
        try probe.key(.tab);
        if (frame.unit == .pixel) try expect(probe.has("kind=focus radius=inner width=2,2,2,2"));
        probe.date = .{ .year = 2024, .month = 9, .day = 3 };
        probe.options.size = .compact;
        try probe.settle();
        try expect(probe.has("Sep 2024"));
    }
}

test "ymui wave8 calendar: the chosen week start moves cells and keyboard boundaries" {
    for ([_]Metrics{ .cells(40, 16), .pixels(.{ .width = 300, .height = 320 }, 1) }) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.date = .{ .year = 2024, .month = 2, .day = 29 };
        probe.options.first_weekday = .sunday;
        try probe.settle();
        const grid = try probe.box("cal");
        const sunday = try probe.box("cal.4");
        const saturday = try probe.box("cal.3");
        try expect_equal(grid.x, sunday.x);
        try expect_equal(grid.x + grid.width, saturday.x + saturday.width);
        const record = probe.testing.recorded();
        try expect(std.mem.find(u8, record, "\"Su\"").? < std.mem.find(u8, record, "\"Mo\"").?);
        try probe.key(.tab);
        try probe.key(.home);
        try probe.key(.enter);
        try expect_equal(Date{ .year = 2024, .month = 2, .day = 25 }, probe.date.?);
        try probe.key(.end);
        try probe.key(.enter);
        try expect_equal(Date{ .year = 2024, .month = 3, .day = 2 }, probe.date.?);
        try probe.click("cal.3");
        try expect_equal(Date{ .year = 2024, .month = 3, .day = 3 }, probe.date.?);
    }
}

test "ymui wave8 calendar: a bounded multi-month viewport follows keyboard and pointer" {
    const frames = [_]Metrics{ .cells(60, 20), .pixels(.{ .width = 460, .height = 350 }, 1) };
    for (frames) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.options.months = .two;
        probe.options.maximum = .{ .year = 2024, .month = 3, .day = 8 };
        try probe.settle();
        try expect(probe.has("January 2024"));
        try expect(probe.has("February 2024"));
        const grid = calendar_file.grid_size(&frame, &probe.options);
        try expect_equal(Rect{ .width = grid.width, .height = grid.height }, try probe.box("cal"));
        try probe.key(.tab);
        try probe.key(.right);
        try probe.key(.home);
        try probe.key(.enter);
        try expect_equal(29, probe.date.?.day);
        try expect_equal(1, probe.date.?.month);
        try probe.click("cal.next");
        try expect(!probe.has("January 2024"));
        try expect(probe.has("March 2024"));
        try probe.click("cal.next");
        try expect(probe.has("February 2024"));
        try probe.click("cal.2024-03-09");
        try expect_equal(1, probe.date.?.month);
        try probe.click("cal.2024-03-08");
        try expect_equal(probe.options.maximum, probe.date.?);
    }
}

test "ymui wave8 calendar: ranges reject blocked days and cannot cross a blocked interval" {
    var probe: Probe = try .init(.cells(60, 20));
    defer probe.deinit();
    const start: Date = .{ .year = 2024, .month = 2, .day = 3 };
    const end: Date = .{ .year = 2024, .month = 2, .day = 5 };
    probe.range_mode = true;
    probe.options.initial_date = end;
    probe.options.disabled_intervals = &.{.{
        .start = .{ .year = 2024, .month = 2, .day = 1 },
        .end = .{ .year = 2024, .month = 2, .day = 2 },
    }};
    try probe.settle();
    try probe.click("cal.1");
    try expect_equal(null, probe.range);
    try probe.key(.tab);
    try probe.key(.enter);
    try expect_equal(null, probe.range);
    try probe.click("cal.prev");
    try probe.click("cal.31");
    try expect_equal(null, probe.range);
    try expect(!probe.options.allows_range(.ordered(
        .{ .year = 2024, .month = 1, .day = 31 },
        end,
    )));
    try probe.click("cal.next");
    try probe.click("cal.3");
    try expect_equal(calendar_file.DateRange.ordered(start, end), probe.range.?);
    try expect(probe.has("color=selection"));
}
