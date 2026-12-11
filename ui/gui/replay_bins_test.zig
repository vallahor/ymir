//! Dirty tiles merge into rectangles in both directions, and each rectangle replays only
//! the paint operations that touch it, not the whole list.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Mode = gui.window.PaintMode;
const Command = ymui.command.Command;
const Rgba = ymui.command.Rgba;

const SIDE = 256;
/// The side of a damage tile, in physical pixels at density 1.
const TILE = 64;
const COLUMNS = SIDE / TILE;

fn fill(x: f32, y: f32, width: f32, height: f32, color: Rgba) Command {
    return .{
        .box = .{ .x = x, .y = y, .width = width, .height = height },
        .kind = .{ .rectangle = .{ .color = color } },
    };
}

/// A block over the 2 x 2 top-left tiles, a mark inside each tile and a mark in the
/// bottom-right tile that changes with the block.
fn draw(renderer: *Renderer, shade: u8) !void {
    var commands: [2 + COLUMNS * COLUMNS]Command = undefined;
    commands[0] = fill(0, 0, 2 * TILE, 2 * TILE, .{ .r = shade, .g = 40, .b = 50, .a = 255 });
    for (0..COLUMNS) |row| {
        for (0..COLUMNS) |column| {
            const x: f32 = @floatFromInt(column * TILE + 20);
            const y: f32 = @floatFromInt(row * TILE + 20);
            commands[1 + row * COLUMNS + column] =
                fill(x, y, 10, 10, .{ .r = 200, .g = 200, .b = 90, .a = 255 });
        }
    }
    const corner: f32 = @floatFromInt(3 * TILE + 40);
    commands[commands.len - 1] = fill(corner, corner, 8, 8, .{ .g = shade, .a = 255 });
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = &commands,
        .data = &.{},
        .text = "",
    });
}

fn run(mode: Mode) !gui.png.Image {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = SIDE,
        .height = SIDE,
    });
    defer renderer.deinit();
    try draw(&renderer, 30);
    try draw(&renderer, 140);
    if (mode == .cached) {
        const work = renderer.last_paint;
        try testing.expect(!work.fallback);
        try testing.expectEqual(5, work.dirty_tiles);
        // The 2 x 2 block is one rectangle; the bottom-right tile is the other.
        try testing.expectEqual(2, work.replay_regions);
        // The block, its 4 marks, then the bottom-right mark and the changed corner.
        try testing.expectEqual(7, work.replay_visits);
    }
    return renderer.capture(gpa);
}

test "replay bins: dirty tiles merge in 2D and replay only the operations they touch" {
    var full = try run(.full);
    defer full.deinit(gpa);
    var cached = try run(.cached);
    defer cached.deinit(gpa);
    try testing.expectEqualSlices(u8, full.pixels, cached.pixels);
}
