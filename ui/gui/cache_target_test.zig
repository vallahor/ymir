//! Keep the target alive across frames. Compare its contents after loss or a window resize
//! with the direct software painter. Never read a window backbuffer after a present.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const sdl = @import("sdl");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Image = gui.png.Image;

fn draw(renderer: *Renderer) !void {
    // A partially transparent strip crosses the old right edge and the new bottom edge.
    const commands = [_]ymui.command.Command{.{
        .box = .{ .x = 43, .y = 34, .width = 180, .height = 109 },
        .kind = .{ .rectangle = .{ .color = .{ .r = 11, .g = 210, .b = 173, .a = 127 } } },
    }};
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = &commands,
        .data = &.{},
        .text = "",
    });
}

test "cache submission flushes dirty target work but not an unchanged target" {
    var r: Renderer = undefined;
    try r.init(gpa, testing.io, .{ .target = .offscreen, .width = 160, .height = 100 });
    defer r.deinit();
    r.observing = true;
    try draw(&r);
    try testing.expectEqual(6, r.last_paint.dirty_tiles);
    try testing.expectEqual(1, r.sample.calls.flush);
    r.sample = .{};
    try draw(&r);
    try testing.expectEqual(0, r.last_paint.dirty_tiles);
    try testing.expectEqual(0, r.sample.calls.flush);
}

fn reference(width: u16, height: u16) !Image {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = .full,
        .width = width,
        .height = height,
    });
    defer renderer.deinit();
    try draw(&renderer);
    return renderer.capture(gpa);
}

test "cache recovery: a rejected target paints directly and retries on a later frame" {
    var expected = try reference(160, 100);
    defer expected.deinit(gpa);
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{ .target = .offscreen, .width = 160, .height = 100 });
    defer renderer.deinit();
    // SDL validates every texture allocation against the device's declared side limit.
    // The atlas is already allocated. Only the new persistent target exceeds the limit.
    const props = sdl.SDL_GetRendererProperties(renderer.sdl_renderer);
    const key = sdl.SDL_PROP_RENDERER_MAX_TEXTURE_SIZE_NUMBER;
    const limit = sdl.SDL_GetNumberProperty(props, key, 0);
    try testing.expect(sdl.SDL_SetNumberProperty(props, key, 80));
    try draw(&renderer);
    try testing.expect(renderer.last_paint.fallback);
    try testing.expectEqual(0, renderer.last_paint.composites);
    var actual = try renderer.capture(gpa);
    defer actual.deinit(gpa);
    try testing.expectEqualSlices(u8, expected.pixels, actual.pixels);
    try testing.expect(sdl.SDL_SetNumberProperty(props, key, limit));
    try draw(&renderer);
    try testing.expect(!renderer.last_paint.fallback);
    try testing.expectEqual(6, renderer.last_paint.dirty_tiles);
}

test "recreate a lost target and paint its contents again" {
    var expected = try reference(160, 100);
    defer expected.deinit(gpa);
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{ .target = .offscreen, .width = 160, .height = 100 });
    defer renderer.deinit();
    try draw(&renderer);
    try draw(&renderer);
    try testing.expectEqual(0, renderer.last_paint.dirty_tiles);
    renderer.invalidate_target();
    try testing.expect(renderer.target_texture == null);
    try draw(&renderer);
    try testing.expect(renderer.target_texture != null);
    try testing.expectEqual(6, renderer.last_paint.dirty_tiles);
    try testing.expectEqual(1, renderer.last_paint.composites);
    var actual = try renderer.capture(gpa);
    defer actual.deinit(gpa);
    try testing.expectEqualSlices(u8, expected.pixels, actual.pixels);
}

fn event_window(renderer: *Renderer) !void {
    try testing.expect(sdl.SDL_SetHintWithPriority(
        sdl.SDL_HINT_VIDEO_DRIVER,
        "dummy",
        sdl.SDL_HINT_OVERRIDE,
    ));
    try testing.expect(sdl.SDL_SetHintWithPriority(
        sdl.SDL_HINT_RENDER_DRIVER,
        "software",
        sdl.SDL_HINT_OVERRIDE,
    ));
    try renderer.init(gpa, testing.io, .{ .width = 160, .height = 100 });
}

fn push_only(renderer: *Renderer, kind: u32) !void {
    // Remove startup and focus events. Only the event under test may wake the frame loop.
    sdl.SDL_PumpEvents();
    sdl.SDL_FlushEvents(sdl.SDL_EVENT_FIRST, sdl.SDL_EVENT_LAST);
    var event = std.mem.zeroes(sdl.SDL_Event);
    event.type = kind;
    if (kind == sdl.SDL_EVENT_WINDOW_EXPOSED) {
        event.window.windowID = sdl.SDL_GetWindowID(renderer.window);
    } else {
        event.render.windowID = sdl.SDL_GetWindowID(renderer.window);
    }
    try testing.expect(sdl.SDL_PushEvent(&event));
}

test "SDL window event: expose presents the cached target without building a frame" {
    var renderer: Renderer = undefined;
    try event_window(&renderer);
    defer renderer.deinit();
    try draw(&renderer);
    const presents = renderer.presents;
    renderer.last_paint = .{};
    try push_only(&renderer, sdl.SDL_EVENT_WINDOW_EXPOSED);
    const wake = try renderer.wait(50, &.{});
    try testing.expectEqual(presents + 1, renderer.presents);
    try testing.expectEqual(1, renderer.last_paint.composites);
    try testing.expectEqual(0, renderer.last_paint.replay_fills);
    try testing.expectEqual(0, renderer.last_paint.replay_images);
    try testing.expect(wake == .timeout);
    try testing.expectEqual(0, renderer.events().events.items.len);
}

test "SDL window event: expose requests a redraw without a cached target" {
    var renderer: Renderer = undefined;
    try event_window(&renderer);
    defer renderer.deinit();
    try push_only(&renderer, sdl.SDL_EVENT_WINDOW_EXPOSED);
    try testing.expect(try renderer.wait(50, &.{}) == .input);
    try testing.expectEqual(0, renderer.presents);
    try testing.expectEqual(0, renderer.last_paint.composites);
}

/// Counts the frames that the live resize watch builds.
const Counted = struct {
    frames: u32 = 0,

    pub fn run(screen: *Counted, ctx: *ymui.Context) !void {
        screen.frames += 1;
        _ = try ymui.box_begin(ctx, @src(), .{ .width = .grow, .height = .grow, .fill = .surface });
        ymui.box_end(ctx);
    }
};

fn push_expose(renderer: *Renderer, live: bool) !void {
    var event = std.mem.zeroes(sdl.SDL_Event);
    event.type = sdl.SDL_EVENT_WINDOW_EXPOSED;
    event.window.windowID = sdl.SDL_GetWindowID(renderer.window);
    event.window.data1 = @intFromBool(live);
    try testing.expect(sdl.SDL_PushEvent(&event));
}

// reference: src/gui/app_live_resize.odin:24 (live_resize_watch: only an expose with data1 = 1
// draws, from the watch, a frame at the new size; a frame never starts inside that frame).
test "SDL window event: a live resize expose draws a frame at the new size from the watch" {
    var renderer: Renderer = undefined;
    try event_window(&renderer);
    defer renderer.deinit();
    try draw(&renderer);
    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var screen: Counted = .{};
    var live: gui.window.LiveResize(Counted) = .{
        .renderer = &renderer,
        .ctx = ctx,
        .screen = &screen,
    };
    try testing.expect(sdl.SDL_AddEventWatch(live.filter(), &live));
    defer sdl.SDL_RemoveEventWatch(live.filter(), &live);
    try testing.expect(sdl.SDL_SetWindowSize(renderer.window, 218, 133));
    sdl.SDL_PumpEvents();
    const presents = renderer.presents;
    try push_expose(&renderer, false);
    try testing.expectEqual(0, screen.frames);
    try testing.expectEqual(presents, renderer.presents);
    try push_expose(&renderer, true);
    try testing.expectEqual(1, screen.frames);
    try testing.expectEqual(presents + 1, renderer.presents);
    try testing.expectEqual(218, renderer.target_width);
    try testing.expectEqual(133, renderer.target_height);
    live.drawing = true;
    try push_expose(&renderer, true);
    try testing.expectEqual(1, screen.frames);
}

test "SDL window event: device loss reports an error" {
    var renderer: Renderer = undefined;
    try event_window(&renderer);
    defer renderer.deinit();
    try push_only(&renderer, sdl.SDL_EVENT_RENDER_DEVICE_LOST);
    try testing.expectError(error.RenderDeviceLost, renderer.wait(50, &.{}));
}

test "resize the software window and paint the new target including its exposed edge" {
    var expected = try reference(218, 133);
    defer expected.deinit(gpa);
    // The dummy video driver supplies real resize events without opening a desktop window.
    try testing.expect(sdl.SDL_SetHintWithPriority(
        sdl.SDL_HINT_VIDEO_DRIVER,
        "dummy",
        sdl.SDL_HINT_OVERRIDE,
    ));
    try testing.expect(sdl.SDL_SetHintWithPriority(
        sdl.SDL_HINT_RENDER_DRIVER,
        "software",
        sdl.SDL_HINT_OVERRIDE,
    ));
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{ .width = 160, .height = 100 });
    defer renderer.deinit();
    try draw(&renderer);
    try draw(&renderer);
    try testing.expectEqual(0, renderer.last_paint.dirty_tiles);
    try testing.expect(sdl.SDL_SetWindowSize(renderer.window, 218, 133));
    _ = try renderer.wait(50, &.{});
    try draw(&renderer);
    try testing.expectEqual(218, renderer.target_width);
    try testing.expectEqual(133, renderer.target_height);
    try testing.expectEqual(12, renderer.last_paint.dirty_tiles);
    try testing.expectEqual(1, renderer.last_paint.composites);
    // Read the persistent texture itself, not the unspecified post-present backbuffer.
    try testing.expect(sdl.SDL_SetRenderTarget(renderer.sdl_renderer, renderer.target_texture));
    const snapshot = sdl.SDL_RenderReadPixels(renderer.sdl_renderer, null) orelse
        return error.ReadPixels;
    defer sdl.SDL_DestroySurface(snapshot);
    try testing.expect(sdl.SDL_SetRenderTarget(renderer.sdl_renderer, null));
    const rgba: *sdl.SDL_Surface = sdl.SDL_ConvertSurface(
        snapshot,
        sdl.SDL_PIXELFORMAT_RGBA32,
    ) orelse return error.ConvertPixels;
    defer sdl.SDL_DestroySurface(rgba);
    try testing.expectEqual(@as(i32, @intCast(expected.width)), rgba.w);
    try testing.expectEqual(@as(i32, @intCast(expected.height)), rgba.h);
    try testing.expect(sdl.SDL_LockSurface(rgba));
    defer sdl.SDL_UnlockSurface(rgba);
    const pixels: [*]const u8 = @ptrCast(rgba.pixels orelse return error.NoPixels);
    const stride: usize = @intCast(rgba.pitch);
    const bytes = expected.width * 4;
    for (0..expected.height) |row| {
        try testing.expectEqualSlices(
            u8,
            expected.pixels[row * bytes ..][0..bytes],
            pixels[row * stride ..][0..bytes],
        );
    }
}
