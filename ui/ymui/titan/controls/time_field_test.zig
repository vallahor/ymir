//! Verify the control in whole frames.
const std = @import("std");
const widget = @import("time_field.zig");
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

const Probe = struct {
    ctx: *context.Context,
    testing: Testing,
    value: widget.Time = .{ .hour = 23, .minute = 59, .second = 58 },
    options: widget.TimeFieldOptions = .{ .tag = "time", .seconds = true },
    changes: u32 = 0,

    fn init(frame: metrics.Metrics) error{OutOfMemory}!Probe {
        return .{ .ctx = try context.Context.create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    pub fn run(probe: *Probe, ctx: *context.Context) context.Error!void {
        if (try widget.time_field(ctx, @src(), &probe.value, probe.options)) probe.changes += 1;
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

test "ymui wave7 time field: arrows wrap and typed digits advance" {
    var probe: Probe = try .init(FRAMES[0]);
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    try expect_equal(probe.ctx.find_tag("time").?, probe.ctx.focus);
    try expect(probe.has("\"23\" underline"));
    try probe.key(.up);
    try expect_equal(0, probe.value.hour);
    try probe.key(.right);
    try probe.key(.up);
    try expect_equal(0, probe.value.minute);
    try probe.testing.type_char('1');
    const typed = try probe.testing.script.events.append_text(gpa, "7");
    try probe.testing.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = '&',
        .text = typed,
        .mods = .{ .shift = true },
    } });
    try probe.settle();
    try expect_equal(17, probe.value.minute);
    try probe.key(.down);
    try expect_equal(57, probe.value.second);
    try expect_equal(4, probe.changes);
}

test "ymui wave7 time field: period click, invalid value and disabled input" {
    var probe: Probe = try .init(FRAMES[1]);
    defer probe.deinit();
    probe.options.format = .hour_12;
    try probe.settle();
    try expect(probe.has("\"PM\""));
    try probe.click("time.period");
    try probe.testing.type_char('a');
    try probe.settle();
    try expect_equal(11, probe.value.hour);
    try expect(!probe.has("color=focus"));
    probe.value.hour = 70;
    try probe.settle();
    try expect(probe.has("color=danger \"--\""));
    try probe.key(.home);
    try probe.key(.up);
    try expect(probe.value.valid());
    probe.options.disabled = true;
    try probe.settle();
    try probe.click("time.minute");
    try probe.key(.tab);
    try probe.key(.up);
    try expect_equal(0, probe.value.minute);
    try expect_equal(@import("ymui").id.Id.none, probe.ctx.focus);
}

test "ymui wave7 time field: segment bounds in cells and pixels" {
    for (FRAMES, [_]f32{ 4, 24 }, [_]f32{ 1, 28 }, [_]f32{ 1, 8 }) |frame, w, h, gap| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        try probe.settle();
        const first = try probe.box("time.hour");
        const second = try probe.box("time.minute");
        try expect_equal(metrics.Rect{ .width = w, .height = h }, first);
        try expect_equal(first.x + w + gap, second.x);
        try expect_equal(first.y, second.y);
        try expect(probe.has("\"23\""));
        try expect(probe.has("\":\""));
    }
}
