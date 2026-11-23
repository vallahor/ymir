//! Month grid navigation, selection, and recorded layout.
const std = @import("std");
const calendar_file = @import("calendar.zig");
const context = @import("context.zig");
const Rect = @import("metrics.zig").Rect;
const Metrics = @import("metrics.zig").Metrics;
const Testing = @import("testing.zig").Testing;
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

    fn init(frame: Metrics) error{OutOfMemory}!Probe {
        return .{ .ctx = try context.Context.create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    pub fn run(probe: *Probe, ctx: *context.Context) context.Error!void {
        const result = try calendar_file.calendar(ctx, @src(), &probe.date, probe.options);
        if (result.picked) |date| probe.picked = date;
    }

    fn settle(probe: *Probe) !void {
        _ = try probe.testing.settle(probe.ctx, probe);
    }

    fn key(probe: *Probe, code: @import("event.zig").KeyCode) !void {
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
    try expect_equal(@import("id.zig").Id.none, probe.ctx.focus);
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
