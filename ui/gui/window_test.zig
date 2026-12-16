//! Window options that SDL reads from hints at init.
const std = @import("std");
const gui = @import("gui");
const sdl = @import("sdl");

const testing = std.testing;
const Renderer = gui.window.Renderer;

test "window: the first click on an inactive window reaches the app" {
    // A tiling window manager with focus that follows the mouse (OmniWM) often leaves the
    // window inactive at the click; macOS then only activates it unless the view accepts
    // the first mouse, which SDL answers from this hint.
    var r: Renderer = undefined;
    try r.init(testing.allocator, testing.io, .{ .target = .offscreen, .width = 64, .height = 32 });
    defer r.deinit();
    const value = sdl.SDL_GetHint(sdl.SDL_HINT_MOUSE_FOCUS_CLICKTHROUGH) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings("1", std.mem.span(value));
}

test "window: offscreen software renderer reports GPU shapes unavailable and skips fade alloc" {
    var r: Renderer = undefined;
    try r.init(testing.allocator, testing.io, .{
        .target = .offscreen,
        .width = 64,
        .height = 32,
    });
    defer r.deinit();
    try testing.expectEqual(gui.gpu_shapes.Status.unavailable, r.gpu_shapes.status);
    try testing.expect(!r.gpu_shapes.is_ready());
    try testing.expect(r.gpu_shapes.fade_layer == null);
}

test "window: overlay_start and overlay_end composite group opacity identically in both modes" {
    const ymui = @import("ymui");
    const gpa = testing.allocator;
    const Command = ymui.command.Command;
    const Rgba = ymui.command.Rgba;

    const commands = [_]Command{
        // Opaque dark background.
        .{
            .box = .{ .x = 0, .y = 0, .width = 80, .height = 60 },
            .kind = .{ .rectangle = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
        },
        // Group opacity fade at ~50% containing two overlapping opaque shapes.
        .{
            .box = .{ .x = 0, .y = 0, .width = 80, .height = 60 },
            .kind = .{ .overlay_start = .{
                .color = .{ .r = 255, .g = 255, .b = 255, .a = 128 },
            } },
        },
        .{
            .box = .{ .x = 10, .y = 10, .width = 40, .height = 40 },
            .kind = .{ .rectangle = .{ .color = .{ .r = 255, .g = 0, .b = 0, .a = 255 } } },
        },
        .{
            .box = .{ .x = 25, .y = 10, .width = 40, .height = 40 },
            .kind = .{ .rectangle = .{ .color = .{ .r = 0, .g = 0, .b = 255, .a = 255 } } },
        },
        .{ .box = .{}, .kind = .overlay_end },
    };

    var captures: [2]gui.png.Image = undefined;
    for ([_]gui.window.PaintMode{ .full, .cached }, &captures) |mode, *out| {
        var r: Renderer = undefined;
        try r.init(gpa, testing.io, .{
            .target = .offscreen,
            .paint_mode = mode,
            .width = 80,
            .height = 60,
        });
        defer r.deinit();
        try testing.expect(r.gpu_shapes.fade_layer == null);
        try r.begin_frame();
        try r.end_frame(&.{
            .metrics = r.metrics(),
            .commands = &commands,
            .data = &.{},
            .text = "",
        });
        // Fade layer was lazily allocated by overlay_start.
        try testing.expect(r.gpu_shapes.fade_layer != null);
        out.* = try r.capture(gpa);
        r.invalidate_target();
        try testing.expect(r.gpu_shapes.fade_layer == null);
    }
    defer for (&captures) |*img| img.deinit(gpa);

    // Cached and full modes produce identical pixels.
    try testing.expectEqualSlices(u8, captures[0].pixels, captures[1].pixels);

    // At overlap pixel (30, 20): opaque blue fully occluded opaque red inside the fade layer,
    // so compositing at alpha 128 yields pure half-intensity blue with zero red bleed-through.
    const idx = (20 * 80 + 30) * 4;
    const pixel: Rgba = .{
        .r = captures[0].pixels[idx],
        .g = captures[0].pixels[idx + 1],
        .b = captures[0].pixels[idx + 2],
        .a = captures[0].pixels[idx + 3],
    };
    try testing.expectEqual(@as(u8, 0), pixel.r);
    try testing.expectEqual(@as(u8, 0), pixel.g);
    try testing.expect(pixel.b >= 125 and pixel.b <= 130);
    try testing.expectEqual(@as(u8, 255), pixel.a);

    // At red-only pixel (15, 20): pure half-intensity red.
    const red_idx = (20 * 80 + 15) * 4;
    try testing.expect(captures[0].pixels[red_idx] >= 125 and captures[0].pixels[red_idx] <= 130);
    try testing.expectEqual(@as(u8, 0), captures[0].pixels[red_idx + 2]);
}

test "window: color emoji draws full RGB in full, cached, capture_png, and after trim_caches" {
    // skip: OS system font fallback unavailable on this platform.
    if (!gui.system_font.available) return error.SkipZigTest;
    const ymui = @import("ymui");
    const gpa = testing.allocator;
    const Command = ymui.command.Command;
    const sample_text = "Hi 😀!";
    // Blue text color: monochrome glyphs tint blue, while color emoji keep their own yellow RGB.
    const commands = [_]Command{
        .{
            .box = .{ .x = 0, .y = 0, .width = 160, .height = 48 },
            .kind = .{ .rectangle = .{ .color = .{ .r = 0, .g = 0, .b = 0, .a = 255 } } },
        },
        .{
            .box = .{ .x = 8, .y = 8, .width = 144, .height = 32 },
            .kind = .{ .text = .{
                .text = .{ .start = 0, .len = sample_text.len },
                .color = .{ .r = 0, .g = 0, .b = 200, .a = 255 },
            } },
        },
    };

    var captures: [2]gui.png.Image = undefined;
    for ([_]gui.window.PaintMode{ .full, .cached }, &captures) |mode, *out| {
        var r: Renderer = undefined;
        try r.init(gpa, testing.io, .{
            .target = .offscreen,
            .paint_mode = mode,
            .width = 160,
            .height = 48,
        });
        defer r.deinit();

        const frame: ymui.Frame = .{
            .metrics = r.metrics(),
            .commands = &commands,
            .data = &.{},
            .text = sample_text,
        };
        try r.begin_frame();
        try r.end_frame(&frame);
        try testing.expect(r.color_atlas_texture != null);
        out.* = try r.capture(gpa);

        // Software capture_png path also draws color emoji without leaking its color texture.
        var png_capture = try r.capture_png(
            &frame,
            .{ .width = 160, .height = 48 },
            .{ .r = 0, .g = 0, .b = 0, .a = 255 },
        );
        defer png_capture.deinit(gpa);
        try testing.expectEqualSlices(u8, out.pixels, png_capture.pixels);

        // Memory pressure trim frees the color atlas texture and backing buffer, then recovers.
        const trimmed = r.trim_caches(.warn);
        try testing.expect(trimmed.texture_bytes_freed >=
            @as(u64, gui.font.COLOR_ATLAS_SIDE) * gui.font.COLOR_ATLAS_SIDE * 4);
        try testing.expect(r.color_atlas_texture == null);
        try testing.expect(r.atlas.color_pixels == null);

        try r.begin_frame();
        try r.end_frame(&frame);
        try testing.expect(r.color_atlas_texture != null);
        var after_trim = try r.capture(gpa);
        defer after_trim.deinit(gpa);
        try testing.expectEqualSlices(u8, out.pixels, after_trim.pixels);
    }
    defer for (&captures) |*img| img.deinit(gpa);

    try testing.expectEqualSlices(u8, captures[0].pixels, captures[1].pixels);

    // Verify both monochrome blue text pixels and warm yellow emoji pixels (R>150, G>120, B<100).
    var blue_text_pixels: u32 = 0;
    var yellow_emoji_pixels: u32 = 0;
    var i: usize = 0;
    while (i + 3 < captures[0].pixels.len) : (i += 4) {
        const red = captures[0].pixels[i];
        const green = captures[0].pixels[i + 1];
        const blue = captures[0].pixels[i + 2];
        if (blue > 120 and red < 20 and green < 20) blue_text_pixels += 1;
        if (red > 150 and green > 120 and blue < 100) yellow_emoji_pixels += 1;
    }
    try testing.expect(blue_text_pixels > 10);
    try testing.expect(yellow_emoji_pixels > 10);
}
fn push_motion(window: *sdl.SDL_Window, x: f32, y: f32, state: sdl.SDL_MouseButtonFlags) !void {
    sdl.SDL_PumpEvents();
    sdl.SDL_FlushEvents(sdl.SDL_EVENT_FIRST, sdl.SDL_EVENT_LAST);
    var ev = std.mem.zeroes(sdl.SDL_Event);
    ev.type = sdl.SDL_EVENT_MOUSE_MOTION;
    ev.motion.windowID = sdl.SDL_GetWindowID(window);
    ev.motion.x = x;
    ev.motion.y = y;
    ev.motion.state = state;
    try testing.expect(sdl.SDL_PushEvent(&ev));
}

test "window: hover-rect filter drops background wake and wakes on crossings, drag, or menu" {
    const ymui = @import("ymui");
    const gpa = testing.allocator;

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

    var r: Renderer = undefined;
    try r.init(gpa, testing.io, .{ .width = 320, .height = 200 });
    defer r.deinit();

    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);

    const Screen = struct {
        menu: bool = false,
        hover_box: ymui.metrics.Rect = .{},
        pub fn run(self: *@This(), c: *ymui.Context) ymui.context.Error!void {
            if (self.menu) c.menu_open_now = true;
            _ = try ymui.box_begin(c, @src(), .{
                .width = .grow,
                .height = .grow,
            });
            const btn = try ymui.box_begin(c, @src(), .{
                .width = .{ .fixed = 80 },
                .height = .{ .fixed = 40 },
                .fill = .surface,
            });
            if (c.target_of(btn)) |target| {
                self.hover_box = target.box;
                _ = c.hovered(target);
            }
            ymui.box_end(c);
            ymui.box_end(c);
        }
    };

    var screen: Screen = .{};
    // Two frames settle element IDs and hover probes so `motion_all` becomes false.
    _ = try ymui.renderer.run_frame(ctx, &r, &screen);
    _ = try ymui.renderer.run_frame(ctx, &r, &screen);
    try testing.expect(!ctx.motion_all());
    try testing.expect(ctx.hover_rects().len > 0);
    try testing.expect(screen.hover_box.width >= 79);

    // Move mouse inside static background (far from button at 40..120, 40..80):
    // pointer coords update, but `wait` does NOT wake with `.input`.
    try push_motion(r.window, 250, 160, 0);
    const bg1 = try r.wait(15, &.{});
    try testing.expectEqual(ymui.renderer.Wake.timeout, bg1);
    try testing.expectEqual(0, r.events().events.items.len);
    try testing.expectEqual(ymui.metrics.Point{ .x = 250, .y = 160 }, r.latest_pointer().?);

    // Second move still in static background also stays asleep.
    try push_motion(r.window, 260, 170, 0);
    const bg2 = try r.wait(15, &.{});
    try testing.expectEqual(ymui.renderer.Wake.timeout, bg2);
    try testing.expectEqual(0, r.events().events.items.len);
    try testing.expectEqual(ymui.metrics.Point{ .x = 260, .y = 170 }, r.latest_pointer().?);

    // Crossing into the button hover rect wakes immediately with `.input`.
    const inside_x = screen.hover_box.x + screen.hover_box.width / 2;
    const inside_y = screen.hover_box.y + screen.hover_box.height / 2;
    try push_motion(r.window, inside_x, inside_y, 0);
    const enter = try r.wait(50, &.{});
    try testing.expectEqual(ymui.renderer.Wake.input, enter);
    try testing.expectEqual(1, r.events().events.items.len);
    _ = try ymui.renderer.run_frame(ctx, &r, &screen);

    // Crossing back out into background wakes immediately with `.input`.
    try push_motion(r.window, 250, 160, 0);
    const leave = try r.wait(50, &.{});
    try testing.expectEqual(ymui.renderer.Wake.input, leave);
    _ = try ymui.renderer.run_frame(ctx, &r, &screen);

    // Holding left mouse button (drag) wakes even in static background.
    try push_motion(r.window, 255, 165, sdl.SDL_BUTTON_LMASK);
    const drag_wake = try r.wait(50, &.{});
    try testing.expectEqual(ymui.renderer.Wake.input, drag_wake);
    _ = try ymui.renderer.run_frame(ctx, &r, &screen);

    // Open menu sets `motion_all` so background motion wakes immediately.
    screen.menu = true;
    _ = try ymui.renderer.run_frame(ctx, &r, &screen);
    try testing.expect(ctx.motion_all());
    try push_motion(r.window, 270, 175, 0);
    const menu_wake = try r.wait(50, &.{});
    try testing.expectEqual(ymui.renderer.Wake.input, menu_wake);
}

test "window: dense 40K-glyph frame hashes tiles without OPS_MAX fallback and skips clean" {
    const ymui = @import("ymui");
    const gpa = testing.allocator;
    const Command = ymui.command.Command;
    const LINE_COUNT: usize = 2000;
    const LINE_CHARS: usize = 20;
    // 2000 commands * 20 glyphs = 40,000 glyphs (exceeds legacy 32K OPS_MAX primitive buffer).
    comptime std.debug.assert(LINE_COUNT * LINE_CHARS == 40_000);
    const line_a: [LINE_CHARS]u8 = @splat('A');
    const line_b = "BBBB";
    const text_buf = line_a ++ line_b.*;
    const span_a: ymui.event.Span = .{ .start = 0, .len = LINE_CHARS };
    const span_b: ymui.event.Span = .{ .start = LINE_CHARS, .len = line_b.len };

    var r: Renderer = undefined;
    try r.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = .cached,
        .width = 640,
        .height = 640,
    });
    defer r.deinit();

    const size_a = r.measure_text(.ui, &line_a);
    const size_b = r.measure_text(.ui, line_b);

    const commands = try gpa.alloc(Command, LINE_COUNT);
    defer gpa.free(commands);
    for (commands, 0..) |*cmd, i| {
        const col: f32 = @floatFromInt((i % 2) * 320);
        const row: f32 = @floatFromInt(((i / 2) % 300) * 2);
        cmd.* = .{
            .box = .{ .x = col + 4, .y = row + 4, .width = size_a.width, .height = size_a.height },
            .kind = .{ .text = .{
                .text = span_a,
                .color = .{ .r = 220, .g = 220, .b = 220, .a = 255 },
            } },
        };
    }
    // Frame 0: cold full paint of all 40K glyphs must NOT hit fallback.
    try r.begin_frame();
    try r.end_frame(&.{
        .metrics = r.metrics(),
        .commands = commands,
        .data = &.{},
        .text = &text_buf,
    });
    try testing.expect(!r.last_paint.fallback);
    try testing.expectEqual(@as(u32, 100), r.last_paint.total_tiles);
    try testing.expectEqual(@as(u32, 100), r.last_paint.dirty_tiles);
    // Frame 1: identical 40K-glyph frame has 0 dirty tiles and skips paint and present.
    try r.begin_frame();
    try r.end_frame(&.{
        .metrics = r.metrics(),
        .commands = commands,
        .data = &.{},
        .text = &text_buf,
    });
    try testing.expect(!r.last_paint.fallback);
    try testing.expectEqual(@as(u32, 0), r.last_paint.dirty_tiles);
    try testing.expectEqual(@as(u32, 0), r.last_paint.replay_images);
    try testing.expectEqual(@as(u32, 0), r.last_paint.replay_fills);
    try testing.expectEqual(gui.window.PaintStats.Output.none, r.last_paint.output);

    // Frame 2: edit a single line at the bottom-right tile only; clean tiles are skipped.
    commands[LINE_COUNT - 1] = .{
        .box = .{ .x = 580, .y = 580, .width = size_b.width, .height = size_b.height },
        .kind = .{ .text = .{
            .text = span_b,
            .color = .{ .r = 80, .g = 240, .b = 120, .a = 255 },
        } },
    };
    try r.end_frame(&.{
        .metrics = r.metrics(),
        .commands = commands,
        .data = &.{},
        .text = &text_buf,
    });
    try testing.expect(!r.last_paint.fallback);
    try testing.expect(r.last_paint.dirty_tiles > 0);
    try testing.expect(r.last_paint.dirty_tiles < 16);
    try testing.expect(r.last_paint.replay_visits < LINE_COUNT / 2);

    var cached_img = try r.capture(gpa);
    defer cached_img.deinit(gpa);

    var full: Renderer = undefined;
    try full.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = .full,
        .width = 640,
        .height = 640,
    });
    defer full.deinit();
    try full.begin_frame();
    try full.end_frame(&.{
        .metrics = full.metrics(),
        .commands = commands,
        .data = &.{},
        .text = &text_buf,
    });
    var full_img = try full.capture(gpa);
    defer full_img.deinit(gpa);
    try testing.expectEqualSlices(u8, full_img.pixels, cached_img.pixels);
}
