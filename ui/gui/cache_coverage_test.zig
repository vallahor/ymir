const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const Renderer = gui.window.Renderer;
const testing = std.testing;

fn draw(r: *Renderer) !void {
    const commands = [_]ymui.command.Command{.{
        .box = .{ .x = 8, .y = 8, .width = 40, .height = 20 },
        .kind = .{ .rectangle = .{ .color = .{ .r = 255, .a = 255 }, .radius = 6 } },
    }};
    try r.begin_frame();
    try r.end_frame(&.{ .metrics = r.metrics(), .commands = &commands, .data = &.{}, .text = "" });
}

test "cached SDL: changed coverage at the same source rectangle" {
    const gpa = testing.allocator;
    var r: Renderer = undefined;
    try r.init(gpa, testing.io, .{ .target = .offscreen, .width = 160, .height = 80 });
    defer r.deinit();
    const area = r.atlas.disc(6).area;
    try draw(&r);
    var before = try r.capture(gpa);
    defer before.deinit(gpa);

    _ = r.atlas.disc(7);
    try draw(&r);
    try testing.expectEqual(0, r.last_paint.dirty_tiles);

    // The top left corner is transparent. Make that mask pixel opaque without moving it.
    const index = @as(usize, area.y) * gui.font.ATLAS_SIDE + area.x;
    try testing.expectEqual(0, r.atlas.pixels[index]);
    r.atlas.pixels[index] = 255;
    r.atlas.mark_all_dirty();
    try draw(&r);
    var after = try r.capture(gpa);
    defer after.deinit(gpa);
    try testing.expect(before.pixel(8, 8)[0] != 255);
    try testing.expectEqual(255, after.pixel(8, 8)[0]);
    try testing.expect(r.last_paint.dirty_tiles > 0);
    try draw(&r);
    try testing.expectEqual(0, r.last_paint.dirty_tiles);
}
