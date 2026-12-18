//! Verify the control in whole frames.
const std = @import("std");
const widget = @import("otp_input.zig");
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
    code: widget.Code = .{},
    options: widget.OtpOptions = .{ .tag = "otp", .group_size = 3, .masked = true },
    complete: bool = false,
    submissions: u32 = 0,

    fn init(frame: metrics.Metrics) error{OutOfMemory}!Probe {
        return .{ .ctx = try context.Context.create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    pub fn run(probe: *Probe, ctx: *context.Context) context.Error!void {
        const result = try widget.otp_input(ctx, @src(), &probe.code, probe.options);
        probe.complete = result.complete;
        probe.submissions += @intFromBool(result.submitted);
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

test "ymui wave7 OTP: paste filters, masks, caps and submits a complete code" {
    var probe: Probe = try .init(FRAMES[0]);
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    try expect_equal(probe.ctx.find_tag("otp").?, probe.ctx.focus);
    const typed = try probe.testing.script.events.append_text(gpa, "1");
    try probe.testing.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = '&',
        .text = typed,
        .mods = .{ .shift = true },
    } });
    try probe.settle();
    try probe.key(.enter);
    try expect_equal(0, probe.submissions);
    try probe.testing.paste("2–3 456789");
    try probe.settle();
    try expect(probe.complete);
    try std.testing.expectEqualStrings("123456", probe.code.text());
    try expect(probe.has("\"•\" underline"));
    try expect(!probe.has("\"1\""));
    try probe.key(.enter);
    try expect_equal(1, probe.submissions);
    try probe.key(.backspace);
    try expect(!probe.complete);
    try std.testing.expectEqualStrings("12345", probe.code.text());
}

test "ymui wave7 OTP: pointer moves the caret and disabled fields do not edit" {
    var probe: Probe = try .init(FRAMES[1]);
    defer probe.deinit();
    try probe.settle();
    try probe.click("otp.0");
    try probe.testing.paste("123456");
    try probe.settle();
    try probe.click("otp.2");
    try probe.testing.type_char('9');
    try probe.settle();
    try std.testing.expectEqualStrings("129456", probe.code.text());
    try expect(!probe.has("color=focus"));
    try probe.key(.delete);
    try std.testing.expectEqualStrings("12956", probe.code.text());
    probe.options.disabled = true;
    try probe.settle();
    try probe.click("otp.0");
    try probe.key(.tab);
    try probe.testing.paste("000000");
    try probe.settle();
    try std.testing.expectEqualStrings("12956", probe.code.text());
    try expect_equal(@import("ymui").id.Id.none, probe.ctx.focus);
}

test "ymui wave7 OTP: cells and the group gap in cells and pixels" {
    for (FRAMES, [_]f32{ 3, 28 }, [_]f32{ 1, 28 }, [_]f32{ 1, 12 }) |frame, w, h, gap| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        try probe.settle();
        const first = try probe.box("otp.0");
        const third = try probe.box("otp.2");
        const fourth = try probe.box("otp.3");
        try expect_equal(metrics.Rect{ .width = w, .height = h }, first);
        try expect_equal(third.x + w + gap, fourth.x);
        try expect_equal(first.y, fourth.y);
        try expect(probe.has("\"–\""));
    }
}
