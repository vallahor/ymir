//! A text run draws its glyphs as one geometry draw from the atlas, in both paint modes,
//! with the pixels of the other mode.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Mode = gui.window.PaintMode;
const Command = ymui.command.Command;

const TEXT = "Glyphs of one run";

fn draw(renderer: *Renderer) !void {
    const commands = [_]Command{.{
        .box = .{ .x = 6, .y = 8, .width = 180, .height = 24 },
        .kind = .{ .text = .{
            .text = .{ .start = 0, .len = TEXT.len },
            .color = .{ .r = 230, .g = 120, .b = 40, .a = 200 },
        } },
    }};
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = &commands,
        .data = &.{},
        .text = TEXT,
    });
}

fn run(mode: Mode) !gui.png.Image {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = 200,
        .height = 40,
    });
    defer renderer.deinit();
    renderer.observing = true;
    try draw(&renderer);
    const calls = renderer.sample.calls;
    try testing.expectEqual(1, calls.geometry);
    try testing.expectEqual(0, calls.texture);
    return renderer.capture(gpa);
}

test "glyph batch: a text run is one geometry draw in full and cached paint" {
    var full = try run(.full);
    defer full.deinit(gpa);
    var cached = try run(.cached);
    defer cached.deinit(gpa);
    try testing.expectEqualSlices(u8, full.pixels, cached.pixels);
}
