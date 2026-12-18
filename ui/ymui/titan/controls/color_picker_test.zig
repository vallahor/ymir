//! Verify the control in whole frames.
const std = @import("std");
const widget = @import("color_picker.zig");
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

const Rgba = @import("ymui").command.Rgba;
const PALETTE = [_]Rgba{
    .{ .r = 255, .a = 255 }, .{ .g = 255, .a = 255 }, .{ .b = 255, .a = 128 },
};

const Probe = struct {
    ctx: *context.Context,
    testing: Testing,
    color: Rgba = PALETTE[0],
    options: widget.ColorPickerOptions = .{
        .tag = "color",
        .popup_tag = "popup",
        .palette_tag = "palette",
        .hex_tag = "hex",
        .palette = &PALETTE,
    },
    changes: u32 = 0,

    fn init(frame: metrics.Metrics) error{OutOfMemory}!Probe {
        return .{ .ctx = try context.Context.create(gpa, .{}), .testing = .init(gpa, frame) };
    }

    fn deinit(probe: *Probe) void {
        probe.testing.deinit();
        probe.ctx.destroy(gpa);
    }

    pub fn run(probe: *Probe, ctx: *context.Context) context.Error!void {
        const result = try widget.color_picker(ctx, @src(), &probe.color, probe.options);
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

test "ymui wave7 color picker: arrows, pointer selection and focus return" {
    var probe: Probe = try .init(FRAMES[0]);
    defer probe.deinit();
    try probe.settle();
    try probe.key(.tab);
    try probe.key(.enter);
    try expect_equal(probe.ctx.find_tag("palette").?, probe.ctx.focus);
    try probe.key(.right);
    try expect_equal(PALETTE[0], probe.color);
    try probe.key(.enter);
    try expect_equal(PALETTE[1], probe.color);
    try expect_equal(probe.ctx.find_tag("color").?, probe.ctx.focus);
    try probe.click("color");
    try probe.click("palette.2");
    try expect_equal(PALETTE[2], probe.color);
    try expect(probe.has("#0000FF80"));
    try expect_equal(2, probe.changes);
    probe.options.disabled = true;
    try probe.settle();
    try probe.click("color");
    try probe.key(.tab);
    try probe.key(.enter);
    try expect_equal(null, probe.ctx.find_tag("popup"));
    try expect_equal(@import("ymui").id.Id.none, probe.ctx.focus);
}

test "ymui wave7 color picker: invalid hex does not commit and Escape cancels" {
    var probe: Probe = try .init(FRAMES[1]);
    defer probe.deinit();
    try probe.settle();
    try probe.click("color");
    try probe.key(.tab);
    try expect_equal(probe.ctx.find_tag("hex").?, probe.ctx.focus);
    try probe.key(.backspace);
    try probe.key(.enter);
    try expect(probe.has("color=danger"));
    try expect_equal(PALETTE[0], probe.color);
    try probe.key(.escape);
    try expect_equal(probe.ctx.find_tag("color").?, probe.ctx.focus);
    try probe.click("color");
    try probe.key(.tab);
    for (0..7) |_| try probe.testing.press_key(.backspace, .{});
    try probe.testing.paste("1020307f");
    try probe.settle();
    try probe.key(.enter);
    try expect_equal(Rgba{ .r = 16, .g = 32, .b = 48, .a = 127 }, probe.color);
    try expect_equal(1, probe.changes);
    try expectError(error.InvalidHexColor, widget.parse_hex("#0G0000"));
    try expect_equal(PALETTE[1], try widget.parse_hex("#00ff00"));
}

test "ymui color picker: the featured palette has its own keyboard group" {
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.options.featured = &.{ PALETTE[0], PALETTE[2] };
        probe.options.featured_tag = "featured";
        try probe.settle();
        try probe.click("color");
        const featured = probe.ctx.find_tag("featured").?;
        try expect_equal(featured, probe.ctx.focus);
        const first = try probe.box("featured.0");
        const main = try probe.box("palette.0");
        try expect(first.y + first.height <= main.y);
        try probe.key(.right);
        try expect_equal(PALETTE[0], probe.color);
        try probe.key(.enter);
        try expect_equal(PALETTE[2], probe.color);
        try expect_equal(probe.ctx.find_tag("color").?, probe.ctx.focus);
    }
}

test "ymui color picker: RGB and HSL edits update hex and preserve independent alpha" {
    for (FRAMES) |frame| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        probe.options.channel_controls = true;
        probe.options.mode_tag = "mode";
        probe.options.channel_tag = "channel";
        try probe.settle();
        try probe.click("color");
        try probe.testing.press_key(.tab, .{ .shift = true });
        try probe.settle();
        try expect_equal(probe.ctx.find_tag("mode").?, probe.ctx.focus);
        try probe.key(.right);
        try expect_equal(0, probe.changes);
        try probe.key(.tab);
        try expect_equal(probe.ctx.find_tag("channel.red").?, probe.ctx.focus);
        try probe.key(.tab);
        try probe.key(.tab);
        try probe.key(.end);
        try expect_equal(Rgba{ .r = 255, .b = 255, .a = 255 }, probe.color);
        try expect(probe.has("#FF00FF"));
        try probe.key(.tab);
        try expect_equal(probe.ctx.find_tag("channel.alpha").?, probe.ctx.focus);
        try probe.key(.left);
        try expect_equal(Rgba{ .r = 255, .b = 255, .a = 254 }, probe.color);
        try expect(probe.has("#FF00FFFE"));
        for (0..4) |_| {
            try probe.testing.press_key(.tab, .{ .shift = true });
            try probe.settle();
        }
        try expect_equal(probe.ctx.find_tag("mode").?, probe.ctx.focus);
        try probe.key(.right);
        try expect_equal(2, probe.changes);
        try probe.key(.tab);
        try expect_equal(probe.ctx.find_tag("channel.hue").?, probe.ctx.focus);
        try probe.key(.home);
        try expect_equal(Rgba{ .r = 255, .a = 254 }, probe.color);
        try probe.key(.tab);
        try probe.key(.home);
        try expect_equal(Rgba{ .r = 128, .g = 128, .b = 128, .a = 254 }, probe.color);
        try expect(probe.has("#808080FE"));
        try probe.key(.escape);
        try expect_equal(probe.ctx.find_tag("color").?, probe.ctx.focus);
        try expect_equal(4, probe.changes);
    }
}

const expectError = std.testing.expectError;

test "ymui wave7 color picker: palette and hex field geometry in cells and pixels" {
    for (FRAMES, [_]f32{ 4, 28 }, [_]f32{ 1, 28 }, [_]f32{ 3, 28 }) |frame, w, h, hex_h| {
        var probe: Probe = try .init(frame);
        defer probe.deinit();
        try probe.settle();
        try probe.click("color");
        const swatch = try probe.box("palette.0");
        const next = try probe.box("palette.1");
        const hex = try probe.box("hex");
        try expect_equal(w, swatch.width);
        try expect_equal(h, swatch.height);
        try expect_equal(swatch.x + w, next.x);
        try expect_equal(swatch.y + h + @as(f32, @floatFromInt(frame.space(.sm))), hex.y);
        try expect_equal(hex_h, hex.height);
        try expect(probe.has("color=surface radius=checkbox"));
    }
}
test "ymui wave7 color picker gallery: draw at the body origin" {
    const Page = @import("../gallery/Wave7Fields.zig");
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
        try expect(ctx.find_tag("wave7_otp_input") != null);
        try expect(ctx.find_tag("wave7_color_picker") != null);
    }
}
