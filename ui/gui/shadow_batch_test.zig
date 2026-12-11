//! Toast shadows draw from masks kept across frames: a shadow adds no renderer flush and,
//! while its shape stays, no upload. Both paint modes keep the pixels of the other.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Mode = gui.window.PaintMode;
const Command = ymui.command.Command;
const Rgba = ymui.command.Rgba;
const Calls = gui.frame_stats.Calls;

const WIDTH = 320;
const HEIGHT = 240;
const TOAST_COUNT = 3;

fn fill(x: f32, y: f32, width: f32, height: f32, color: Rgba, z: i16) Command {
    return .{
        .box = .{ .x = x, .y = y, .width = width, .height = height },
        .z = z,
        .kind = .{ .rectangle = .{ .color = color } },
    };
}

/// A bar under every toast changes with `shade`; each toast casts one shadow when `shadows`.
fn draw(renderer: *Renderer, shade: u8, shadows: bool) !void {
    const toast = ymui.layer.Layer.toast.z();
    var commands: [1 + 2 * TOAST_COUNT]Command = undefined;
    var count: u32 = 0;
    commands[count] = fill(0, 0, 60, HEIGHT, .{ .r = shade, .g = 60, .b = 70, .a = 255 }, 0);
    count += 1;
    for (0..TOAST_COUNT) |index| {
        const y: f32 = @floatFromInt(20 + index * 70);
        const card: ymui.metrics.Rect = .{ .x = 30, .y = y, .width = 200, .height = 36 };
        if (shadows) {
            commands[count] = .{ .box = card, .z = toast, .kind = .{ .custom = .{
                .popup_shadow = .{ .color = .{ .a = 64 }, .blur = 4, .offset_y = 2, .radius = 8 },
            } } };
            count += 1;
        }
        commands[count] = fill(30, y, 200, 36, .{ .r = 210, .g = 220, .b = 230, .a = 255 }, toast);
        count += 1;
    }
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = commands[0..count],
        .data = &.{},
        .text = "",
    });
}

const Result = struct { image: gui.png.Image, calls: Calls };

fn run(mode: Mode, shadows: bool) !Result {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = WIDTH,
        .height = HEIGHT,
    });
    defer renderer.deinit();
    renderer.observing = true;
    try draw(&renderer, 30, shadows);
    renderer.sample = .{};
    try draw(&renderer, 140, shadows);
    try testing.expect(!renderer.last_paint.fallback);
    const calls = renderer.sample.calls;
    return .{ .image = try renderer.capture(gpa), .calls = calls };
}

test "shadow batch: toast shadows add no flush and reuse their masks in both paint modes" {
    var images: [2]gui.png.Image = undefined;
    for (std.enums.values(Mode), &images) |mode, *image| {
        var plain = try run(mode, false);
        plain.image.deinit(gpa);
        const shaded = try run(mode, true);
        image.* = shaded.image;
        try testing.expectEqual(plain.calls.flush, shaded.calls.flush);
        try testing.expectEqual(plain.calls.upload, shaded.calls.upload);
        try testing.expectEqual(plain.calls.texture + TOAST_COUNT, shaded.calls.texture);
    }
    defer for (&images) |*image| image.deinit(gpa);
    try testing.expectEqualSlices(u8, images[0].pixels, images[1].pixels);
}
