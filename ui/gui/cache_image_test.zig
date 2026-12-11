//! A decoded image is a cached command: it keeps the tile cache on, repaints only the tiles
//! it touches, and its tiles change when the image content changes.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Mode = gui.window.PaintMode;
const Command = ymui.command.Command;
const ImageId = ymui.command.ImageId;

const WIDTH = 256;
const HEIGHT = 160;

const Step = struct { x: f32, id: ImageId };

/// Two banded PNGs of different content: the same size, other colors.
fn register(renderer: *Renderer, shift: u8) !ImageId {
    var sample: gui.png.Image = try .init(gpa, 30, 20);
    defer sample.deinit(gpa);
    for (0..20) |y| {
        for (0..30) |x| {
            const band: u8 = @intCast(@mod(@divFloor(x + 2 * y, 6), 3));
            sample.pixel(@intCast(x), @intCast(y)).* = .{ 60 * band + shift, 200 - shift, 90, 255 };
        }
    }
    var encoded: std.Io.Writer.Allocating = .init(gpa);
    defer encoded.deinit();
    try gui.png.encode(gpa, sample, &encoded.writer);
    return renderer.register_image(encoded.written());
}

fn draw(renderer: *Renderer, step: Step) !void {
    // The scissor cuts the image at its right edge, so a tile can hold a part of it.
    const commands = [_]Command{
        .{
            .box = .{ .x = 8, .y = 6, .width = 200, .height = 120 },
            .kind = .{ .rectangle = .{ .color = .{ .r = 30, .g = 40, .b = 50, .a = 255 } } },
        },
        .{
            .box = .{ .x = 0, .y = 0, .width = 150, .height = HEIGHT },
            .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } },
        },
        .{
            .box = .{ .x = step.x, .y = 50, .width = 60, .height = 40 },
            .kind = .{ .image = .{ .source = step.id } },
        },
        .{ .box = .{}, .kind = .scissor_end },
    };
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = &commands,
        .data = &.{},
        .text = "",
    });
}

const STEPS = 4;

fn sequence(mode: Mode, reference: *[STEPS]?gui.png.Image) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = WIDTH,
        .height = HEIGHT,
    });
    defer renderer.deinit();
    const first = try register(&renderer, 0);
    const second = try register(&renderer, 40);
    const steps = [STEPS]Step{
        .{ .x = 40, .id = first },
        .{ .x = 40, .id = first },
        .{ .x = 120, .id = first },
        .{ .x = 120, .id = second },
    };
    for (steps, reference, 0..) |step, *slot, index| {
        try draw(&renderer, step);
        var image = try renderer.capture(gpa);
        if (mode == .full) {
            slot.* = image;
            continue;
        }
        defer image.deinit(gpa);
        try testing.expectEqualSlices(u8, slot.*.?.pixels, image.pixels);
        const work = renderer.last_paint;
        try testing.expect(!work.fallback);
        switch (index) {
            0 => try testing.expectEqual(work.total_tiles, work.dirty_tiles),
            1 => try testing.expectEqual(0, work.dirty_tiles),
            else => {
                try testing.expect(work.dirty_tiles > 0);
                try testing.expect(work.dirty_tiles < work.total_tiles);
            },
        }
    }
}

test "cache image: a decoded image keeps the tile cache and repaints only its tiles" {
    var reference: [STEPS]?gui.png.Image = @splat(null);
    defer for (&reference) |*slot| if (slot.*) |*image| image.deinit(gpa);
    try sequence(.full, &reference);
    try sequence(.cached, &reference);
}
