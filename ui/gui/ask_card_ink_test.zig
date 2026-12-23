//! The ink of the option digits against their boxes in a real question card, from the pixels
//! that the window's renderer draws: each scale, normal and picked rows.

const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;

const App = ymir_app.App;
const Context = ymui.Context;
const Driver = ymui.testing.Driver(gui.window.Renderer);
const Image = gui.png.Image;
const Rect = ymui.metrics.Rect;
const gpa = std.testing.allocator;

const DIGIT_COUNT = 4;
/// Ink is a pixel with at least this part of the strongest contrast of its digit: the pale
/// edge of a round counts at the first value, only a half covered pixel at the second.
const INK_PERCENTS = [_]u32{ 20, 50 };
const WIDTH = 900;
/// The rows of the card start at other fractions of a pixel at each height.
const HEIGHTS = [_]f32{ 600, 601, 603 };

const CARD = "{\"seq\":1,\"session\":\"s_1\",\"type\":\"request.opened\",\"data\":{" ++
    "\"request\":\"r_four\",\"session\":\"s_1\",\"kind\":\"select\"," ++
    "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Which first?\\\"," ++
    "\\\"multi\\\":true,\\\"options\\\":[" ++
    "{\\\"label\\\":\\\"Auth\\\",\\\"description\\\":\\\"Sign in\\\"}," ++
    "{\\\"label\\\":\\\"Billing\\\"},{\\\"label\\\":\\\"Search\\\"}," ++
    "{\\\"label\\\":\\\"Export\\\"}]}]}\"," ++
    "\"options\":[\"Auth\",\"Billing\",\"Search\",\"Export\"]}}";

/// The physical pixels from a side of a box to the ink.
const Insets = struct { left: i32, right: i32, top: i32, bottom: i32 };

fn contrast(a: *const [4]u8, b: *const [4]u8) u32 {
    var most: u32 = 0;
    for (a[0..3], b[0..3]) |x, y| most = @max(most, @abs(@as(i32, x) - y));
    return most;
}

/// The first pixel from `start` to `end` that does not have the color at `start`.
fn edge(image: Image, start: [2]i32, step: [2]i32) ![2]i32 {
    const ground = image.pixel(@intCast(start[0]), @intCast(start[1]));
    var at = start;
    for (0..8) |_| {
        at = .{ at[0] + step[0], at[1] + step[1] };
        if (contrast(image.pixel(@intCast(at[0]), @intCast(at[1])), ground) > 0) return at;
    }
    return error.MissingEdge;
}

/// `box` is the layout box of the cap, `label` the one of its digit. The box edges come from
/// the pixels too: the first change from the row's fill, at the middle of each side.
fn insets_of(image: Image, box: Rect, label: Rect, density: f32, percent: u32) !Insets {
    const drawn = gui.paint.pixel_rect(box, density);
    const mid_x = drawn.x + @divFloor(drawn.width, 2);
    const mid_y = drawn.y + @divFloor(drawn.height, 2);
    const left = (try edge(image, .{ drawn.x - 3, mid_y }, .{ 1, 0 }))[0];
    const right = (try edge(image, .{ drawn.x + drawn.width + 2, mid_y }, .{ -1, 0 }))[0] + 1;
    const top = (try edge(image, .{ mid_x, drawn.y - 3 }, .{ 0, 1 }))[1];
    const bottom = (try edge(image, .{ mid_x, drawn.y + drawn.height + 2 }, .{ 0, -1 }))[1] + 1;

    // The border and its corners are not ink: look one line inside, over the digit's columns.
    const line: i32 = @intFromFloat(@ceil(density) + 1);
    const slot = gui.paint.pixel_rect(label, density);
    const x0 = @max(left + line, slot.x - 1);
    const x1 = @min(right - line, slot.x + slot.width + 1);
    const y0 = top + line;
    const y1 = bottom - line;
    const fill = image.pixel(@intCast(x0), @intCast(y0));
    var most: u32 = 0;
    for (@intCast(y0)..@intCast(y1)) |y| for (@intCast(x0)..@intCast(x1)) |x| {
        most = @max(most, contrast(image.pixel(@intCast(x), @intCast(y)), fill));
    };
    if (most == 0) return error.MissingInk;
    var ink: Insets = .{ .left = x1, .right = 0, .top = y1, .bottom = 0 };
    for (@intCast(y0)..@intCast(y1)) |y| for (@intCast(x0)..@intCast(x1)) |x| {
        const pixel = image.pixel(@intCast(x), @intCast(y));
        if (contrast(pixel, fill) * 100 < most * percent) continue;
        ink.left = @min(ink.left, @as(i32, @intCast(x)));
        ink.right = @max(ink.right, @as(i32, @intCast(x)) + 1);
        ink.top = @min(ink.top, @as(i32, @intCast(y)));
        ink.bottom = @max(ink.bottom, @as(i32, @intCast(y)) + 1);
    };
    return .{
        .left = ink.left - left,
        .right = right - ink.right,
        .top = ink.top - top,
        .bottom = bottom - ink.bottom,
    };
}

/// The label of `digit` in the card and the smallest filled box around it.
fn find_cap(ctx: *Context, frame: *const ymui.Frame, digit: u8) !struct { Rect, Rect } {
    const card = ctx.box_of(ctx.find_tag("card") orelse return error.MissingCard) orelse
        return error.MissingCard;
    for (frame.commands) |item| {
        if (item.kind != .text or !card.contains(item.box.center())) continue;
        const text = ctx.event_text(item.kind.text.text);
        if (text.len != 1 or text[0] != digit) continue;
        var cap: ?Rect = null;
        for (frame.commands) |other| {
            if (other.kind != .rectangle or !other.box.contains(item.box.center())) continue;
            if (cap == null or other.box.width < cap.?.width) cap = other.box;
        }
        return .{ cap orelse return error.MissingCap, item.box };
    }
    return error.MissingDigit;
}

fn expect_centered(
    ctx: *Context,
    frame: *const ymui.Frame,
    image: Image,
    density: f32,
    picked: bool,
) !void {
    for (INK_PERCENTS) |percent| {
        var baseline: ?i32 = null;
        for (0..DIGIT_COUNT) |index| {
            const digit: u8 = @intCast('1' + index);
            const cap, const label = try find_cap(ctx, frame, digit);
            const insets = try insets_of(image, cap, label, density, percent);
            errdefer std.debug.print("option {c} at {d}, picked {}, ink {d} %: {}\n", .{
                digit, density, picked, percent, insets,
            });
            try std.testing.expect(@abs(insets.left - insets.right) <= 1);
            try std.testing.expect(@abs(insets.top - insets.bottom) <= 1);
            // The pale edge of a round goes below the line of the flat digits.
            if (percent < 50) continue;
            try std.testing.expectEqual(baseline orelse insets.bottom, insets.bottom);
            baseline = insets.bottom;
        }
    }
}

test "ask card: the ink of each option digit is in the middle of its box at each scale" {
    for ([_]f32{ 1, 1.25, 1.5, 2 }) |density| for (HEIGHTS) |height| {
        var app: App = .init(gpa);
        defer app.deinit();
        app.focus = .composer;
        try app.set_sessions(&.{.{ .id = "s_1", .title = "One", .status = .idle }});
        try app.set_current("s_1");
        var driver: Driver = .{ .inner = undefined, .script = .{ .gpa = gpa } };
        try driver.inner.init(gpa, std.testing.io, .{
            .width = WIDTH,
            .height = @intFromFloat(height),
            .density = 2,
            .target = .offscreen,
        });
        defer driver.inner.deinit();
        defer driver.script.deinit();
        // The offscreen target takes whole densities; `capture_png` paints at any.
        driver.inner.scale.density = density;
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const scratch = arena.allocator();
        const event = try std.json.parseFromSliceLeaky(wire.Event, scratch, CARD, options);
        _ = try app.timeline.apply(scratch, event);
        _ = try driver.settle(ctx, &app);
        for ([_]bool{ false, true }) |picked| {
            if (picked) {
                for ("1234") |digit| {
                    try driver.script.type_char(digit);
                    _ = try driver.settle(ctx, &app);
                }
            }
            const frame = try ymui.renderer.run_frame(ctx, &driver, &app);
            const size: ymui.metrics.Size = .{ .width = WIDTH, .height = height };
            const ground = ctx.options.theme.rgba(.background);
            var image = try driver.inner.capture_png(&frame, size, ground);
            defer image.deinit(gpa);
            try expect_centered(ctx, &frame, image, density, picked);
        }
    };
}
