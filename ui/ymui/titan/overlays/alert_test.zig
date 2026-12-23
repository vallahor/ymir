const std = @import("std");
const alert = @import("alert.zig");
const context = @import("ymui").context;
const metrics = @import("ymui").metrics;
const renderer = @import("ymui").renderer;
const Testing = @import("ymui").testing.Testing;
const gpa = std.testing.allocator;
const equal = std.testing.expectEqual;
const expect = std.testing.expect;
const PIXELS: metrics.Metrics = .pixels(.{ .width = 320, .height = 200 }, 1);

const Screen = struct {
    options: alert.Alert = alert.Alert.new(.info)
        .title("Status")
        .description("More information")
        .tag("alert")
        .action("Retry", "action")
        .dismissable("close"),
    action: u32 = 0,
    closed: u32 = 0,

    pub fn run(screen: *Screen, ctx: *context.Context) context.Error!void {
        const result = try screen.options.show(ctx, @src());
        if (result.action) screen.action += 1;
        if (result.closed) screen.closed += 1;
    }
};

fn box(ctx: *context.Context, tag: []const u8) metrics.Rect {
    return ctx.box_of(ctx.find_tag(tag).?).?;
}

// no reference test: the reference ymui has no alert widget:
//   git ls-tree -r --name-only a0301b53d src/ymui | grep -i alert finds no file.
test "ymui alert: four tones record their icon, title and description in cells" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, .cells(32, 12));
    defer recorder.deinit();
    var screen: Screen = .{};
    for ([_]alert.Tone{ .info, .success, .warning, .danger }) |tone| {
        screen.options = screen.options.tone(tone);
        _ = try recorder.settle(ctx, &screen);
        try equal(1, box(ctx, "close").y);
        try equal(5, box(ctx, "action").y);
        try expect(std.mem.find(u8, recorder.recorded(), @tagName(tone.color())) != null);
        try expect(std.mem.find(u8, recorder.recorded(), tone.icon().glyph()) != null);
        try expect(std.mem.find(u8, recorder.recorded(), "\"More information\"") != null);
    }
}

test "ymui alert: the action beside danger ink is underlined, not told apart by color alone" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    var screen: Screen = .{};
    for ([_]alert.Tone{ .info, .danger }) |tone| {
        screen.options = screen.options.tone(tone);
        _ = try recorder.settle(ctx, &screen);
        const frame = try renderer.run_frame(ctx, &recorder, &screen);
        const underlined = for (frame.commands) |item| {
            if (item.kind != .text) continue;
            if (!std.mem.eql(u8, frame.bytes(item.kind.text.text), "Retry")) continue;
            const data = frame.user_data(&item) orelse return error.NoActionStyle;
            break data.mods.underline;
        } else return error.MissingAction;
        try equal(tone == .danger, underlined);
    }
}

// no reference test: the reference ymui has no alert widget:
//   git ls-tree -r --name-only a0301b53d src/ymui | grep -i alert finds no file.
test "ymui alert: controls record in pixels; absent controls cannot take focus" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    var screen: Screen = .{};
    _ = try recorder.settle(ctx, &screen);
    try equal(8, box(ctx, "close").y);
    try equal(18, box(ctx, "close").width);
    try equal(28, box(ctx, "action").x);
    try equal(48, box(ctx, "action").y);
    try expect(std.mem.find(u8, recorder.recorded(), "radius=card") != null);
    screen.options = alert.Alert.new(.info)
        .title("Status")
        .description("More information")
        .tag("alert");
    _ = try recorder.settle(ctx, &screen);
    try expect(ctx.find_tag("close") == null);
    try expect(ctx.find_tag("action") == null);
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(.none, ctx.focus);
}

// no reference test: the reference ymui has no alert widget:
//   git ls-tree -r --name-only a0301b53d src/ymui | grep -i alert finds no file.
test "ymui alert: action and close fire on click and keyboard unless disabled" {
    const ctx = try context.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var recorder: Testing = .init(gpa, PIXELS);
    defer recorder.deinit();
    var screen: Screen = .{};
    _ = try recorder.settle(ctx, &screen);
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(ctx.find_tag("action").?, ctx.focus);
    try recorder.press_key(.enter, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(1, screen.action);
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(ctx.find_tag("close").?, ctx.focus);
    try recorder.type_char(' ');
    _ = try recorder.settle(ctx, &screen);
    try equal(1, screen.closed);
    try recorder.click_tag(ctx, "action");
    try recorder.click_tag(ctx, "close");
    _ = try recorder.settle(ctx, &screen);
    try equal(2, screen.action);
    try equal(2, screen.closed);
    screen.options = screen.options.disabled(true);
    try recorder.click_tag(ctx, "action");
    try recorder.click_tag(ctx, "close");
    try recorder.press_key(.tab, .{});
    _ = try recorder.settle(ctx, &screen);
    try equal(2, screen.action);
    try equal(2, screen.closed);
    try equal(.none, ctx.focus);
}
