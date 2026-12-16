//! Keep one cache alive through reversals, jumps and content changes at rest.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Mode = @FieldType(gui.window.Options, "paint_mode");
const Image = gui.png.Image;
const Command = ymui.command.Command;
const Rect = ymui.metrics.Rect;
const Color = ymui.command.Rgba;
const WIDTH = 300;
const HEIGHT = 400;
const VIEW = rect(20, 30, 260, 320);
const OFFSETS = [_]u16{
    0, 37, 101, 165, 165, 140, 400, 401, 64, 384, 380, 0, 3,
} ++ [_]u16{
    200, 193, 186, 179, 172, 165, 158, 151,
} ++ [_]u16{
    150, 155, 160, 165, 170, 175, 180, 185, 190, 195,
};
const Captures = [OFFSETS.len]?Image;
const POP: Command = .{ .box = .{}, .kind = .scissor_end };

fn rect(x: f32, y: f32, width: f32, height: f32) Rect {
    return .{ .x = x, .y = y, .width = width, .height = height };
}

fn clip(box: Rect) Command {
    return .{ .box = box, .kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } } };
}

fn fill(box: Rect, color: Color, radius: f32) Command {
    return .{ .box = box, .kind = .{ .rectangle = .{ .color = color, .radius = radius } } };
}

fn stroke(box: Rect, color: Color, radius: f32) Command {
    return .{ .box = box, .kind = .{ .border = .{
        .color = color,
        .width = .{ .top = 1, .bottom = 1, .left = 1, .right = 1 },
        .radius = radius,
    } } };
}

fn draw(renderer: *Renderer, frame: usize, mode: Mode) !void {
    const offset: f32 = @floatFromInt(OFFSETS[frame]);
    // 40 rows, 20 borders, 8 nested clip/fill/pop groups and 7 commands around them.
    var storage: [40 + 20 + 8 * 3 + 7]Command = undefined;
    var scene: std.ArrayList(Command) = .initBuffer(&storage);
    scene.appendAssumeCapacity(fill(
        rect(0, 0, WIDTH, HEIGHT),
        .{ .r = 6, .g = 7, .b = 6, .a = 255 },
        0,
    ));
    scene.appendAssumeCapacity(fill(
        rect(10, 20, 280, 350),
        .{ .r = 15, .g = 21, .b = 22, .a = 255 },
        8,
    ));
    scene.appendAssumeCapacity(clip(VIEW));
    for (0..40) |i| {
        const y = VIEW.y - offset + @as(f32, @floatFromInt(i)) * 37.5;
        const box = rect(VIEW.x + 10 + @as(f32, @floatFromInt((i % 4) * 3)), y, 180, 30);
        const radius: f32 = @floatFromInt((i % 3) * 5);
        const color: Color = if (i == 9 and frame % 2 == 1) .{
            .r = 255,
            .g = 255,
            .a = 255,
        } else .{
            .r = @intCast(40 + i * 5),
            .g = @intCast(200 - i * 3),
            .b = 90,
            .a = if (i % 3 == 0) 140 else 255,
        };
        scene.appendAssumeCapacity(fill(box, color, radius));
        if (i % 2 == 0) scene.appendAssumeCapacity(stroke(
            box,
            .{ .r = 200, .g = 200, .b = 200, .a = 255 },
            radius,
        ));
        if (i % 5 == 0) {
            scene.appendAssumeCapacity(clip(rect(VIEW.x + 100, y, 60, 20)));
            scene.appendAssumeCapacity(fill(
                rect(VIEW.x + 90, y - 5, 80, 30),
                .{ .r = 250, .g = 80, .b = 80, .a = 200 },
                4,
            ));
            scene.appendAssumeCapacity(POP);
        }
    }
    // The sticky item belongs to the viewport; the stationary popup paints above it.
    scene.appendAssumeCapacity(fill(
        rect(VIEW.x + 200, VIEW.y + 100, 40, 40),
        .{ .r = 120, .g = 120, .b = 255, .a = 255 },
        6,
    ));
    scene.appendAssumeCapacity(POP);
    const popup = rect(150, 200, 120, 60);
    scene.appendAssumeCapacity(fill(popup, .{ .r = 30, .g = 30, .b = 30, .a = 220 }, 10));
    scene.appendAssumeCapacity(stroke(popup, .{ .r = 90, .g = 90, .b = 90, .a = 255 }, 10));
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = scene.items,
        .text = "",
        .data = &.{},
        .scroll_hints = if (mode == .cached)
            .single(.{ .box = VIEW, .offset_y = offset })
        else
            .{},
    });
}
fn pass(mode: Mode, reference: *Captures) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .width = WIDTH,
        .height = HEIGHT,
        .target = .offscreen,
        .paint_mode = mode,
    });
    defer renderer.deinit();
    var blit_frames: usize = 0;
    for (reference, OFFSETS, 0..) |*slot, offset, frame| {
        errdefer std.debug.print("scroll sequence: {t} frame {d}, offset {d}\n", .{
            mode,
            frame,
            offset,
        });
        try draw(&renderer, frame, mode);
        var image = try renderer.capture(gpa);
        if (mode == .full) {
            slot.* = image;
            continue;
        }
        defer image.deinit(gpa);
        try testing.expectEqual(WIDTH, image.width);
        try testing.expectEqual(HEIGHT, image.height);
        try testing.expectEqualSlices(u8, slot.*.?.pixels, image.pixels);
        const work = renderer.last_paint;
        if (frame == 0 or offset == OFFSETS[frame - 1] or
            @abs(@as(i32, offset) - OFFSETS[frame - 1]) >= 320)
            try testing.expectEqual(0, work.scroll_pixels);
        if (work.scroll_pixels > 0) {
            blit_frames += 1;
            try testing.expect(work.repaint_pixels < WIDTH * HEIGHT);
        }
    }
    if (mode == .cached) {
        std.debug.print("scroll sequence: {d}/{d} frames reused pixels\n", .{
            blit_frames, OFFSETS.len,
        });
        try testing.expect(blit_frames >= 5);
    }
}

test "cached SDL scroll sequence matches full paint through clips, overlays and reversals" {
    var reference: Captures = @splat(null);
    defer for (&reference) |*slot| {
        if (slot.*) |*image| image.deinit(gpa);
    };
    try pass(.full, &reference);
    try pass(.cached, &reference);
}
