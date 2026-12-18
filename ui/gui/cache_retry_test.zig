//! Exercise a real SDL replay failure after the destination was cleared. A subsequent
//! retry must not take the partially painted target as its comparison base.
const std = @import("std");
const ymui = @import("ymui");
const gui = @import("gui");
const sdl = @import("sdl");
const Renderer = gui.window.Renderer;
const testing = std.testing;
const gpa = testing.allocator;

fn text_frame(r: *Renderer, red: u8) !void {
    const commands = [_]ymui.command.Command{.{
        .box = .{ .x = 10, .y = 5, .width = 80, .height = 40 },
        .kind = .{ .text = .{
            .color = .{ .r = red, .a = 255 },
            .text = .{ .start = 0, .len = 3 },
        } },
    }};
    try r.begin_frame();
    try r.end_frame(&.{
        .commands = &commands,
        .text = "ink",
        .data = &.{},
        .metrics = r.metrics(),
    });
}

test "cache recovery: failed image submission after clear restores target and invalidates history" {
    var expected = blk: {
        var full: Renderer = undefined;
        try full.init(gpa, testing.io, .{
            .width = 192,
            .height = 100,
            .target = .offscreen,
            .paint_mode = .full,
        });
        defer full.deinit();
        try text_frame(&full, 240);
        break :blk try full.capture(gpa);
    };
    defer expected.deinit(gpa);
    var r: Renderer = undefined;
    try r.init(gpa, testing.io, .{ .width = 192, .height = 100, .target = .offscreen });
    defer r.deinit();
    try text_frame(&r, 100);
    // SDL rejects textures from a different renderer. Keep both resources valid and
    // replace the original atlas before testing the retry. No dangling SDL handles.
    const surface = sdl.SDL_CreateSurface(8, 8, sdl.SDL_PIXELFORMAT_RGBA32) orelse
        return error.Surface;
    defer sdl.SDL_DestroySurface(surface);
    const other = sdl.SDL_CreateSoftwareRenderer(surface) orelse return error.Renderer;
    defer sdl.SDL_DestroyRenderer(other);
    const foreign = sdl.SDL_CreateTexture(
        other,
        sdl.SDL_PIXELFORMAT_RGBA32,
        sdl.SDL_TEXTUREACCESS_STATIC,
        8,
        8,
    ) orelse return error.Texture;
    defer sdl.SDL_DestroyTexture(foreign);
    {
        const owned = r.atlas_textures[0];
        r.atlas_textures[0] = foreign;
        defer r.atlas_textures[0] = owned;
        r.observing = true;
        defer r.observing = false;
        try testing.expectError(error.SdlFailed, text_frame(&r, 240));
        try testing.expect(r.sample.calls.fill != 0); // the dirty tile was already cleared
    }
    try testing.expect(sdl.SDL_GetRenderTarget(r.sdl_renderer) == null);
    try text_frame(&r, 240);
    try testing.expectEqual(6, r.last_paint.dirty_tiles);
    var actual = try r.capture(gpa);
    defer actual.deinit(gpa);
    try testing.expectEqualSlices(u8, expected.pixels, actual.pixels);
}
