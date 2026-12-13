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
