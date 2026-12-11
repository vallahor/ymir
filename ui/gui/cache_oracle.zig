//! Compare the two production paint paths on SDL's software renderer. Each pass owns SDL
//! from init through quit; only captured RGBA rows survive the first pass.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");

const testing = std.testing;
const gpa = testing.allocator;
const Command = ymui.command.Command;
const Rect = ymui.metrics.Rect;
const Renderer = gui.window.Renderer;
const Mode = @FieldType(gui.window.Options, "paint_mode");
const Stage = enum { initial, settle, ready, edit, show, move, dismiss, invalidate, stable };
const stages = std.enums.values(Stage);
const Captures = [stages.len]?gui.png.Image;

test {
    _ = @import("cache_retry_test.zig");
    _ = @import("cache_measure_app_test.zig");
    _ = gui.measure_cache;
    _ = @import("cache_scroll_test.zig");
    _ = @import("cache_scroll_sequence_test.zig");
    _ = @import("cache_timeline_wheel_test.zig");
    _ = @import("cache_target_test.zig");
    _ = @import("cache_image_test.zig");
    _ = @import("glyph_batch_test.zig");
    _ = @import("replay_bins_test.zig");
    _ = @import("shadow_batch_test.zig");
    _ = @import("cache_coverage_test.zig");
    _ = @import("cache_mutations.zig");
    _ = @import("window_test.zig");
}

fn rect(x: f32, y: f32, width: f32, height: f32) Rect {
    return .{ .x = x, .y = y, .width = width, .height = height };
}

// Append an overlay to the app frame. The second fill extends outside the inner clip
// after its pop, but the outer clip still cuts it. Both fills cross tile edges.
fn overlay(x: f32) [7]Command {
    const clip: Command.Kind = .{ .scissor_start = .{ .horizontal = true, .vertical = true } };
    return .{
        .{ .box = rect(x, 87, 107, 83), .kind = clip },
        .{ .box = rect(x - 7, 100, 79, 81), .kind = clip },
        .{ .box = rect(x - 9, 92, 134, 101), .kind = .{ .rectangle = .{
            .color = .{ .r = 214, .g = 32, .b = 65, .a = 124 },
        } } },
        .{ .box = .{}, .kind = .scissor_end },
        .{
            .box = rect(x + 33, 77, 92, 76),
            .z = ymui.layer.Layer.toast.z(),
            .kind = .{ .custom = .{ .popup_shadow = .{
                .color = .{ .a = 64 },
                .blur = 4,
                .offset_y = 2,
                .radius = 8,
            } } },
        },
        .{ .box = rect(x + 33, 77, 92, 76), .kind = .{ .rectangle = .{
            .color = .{ .r = 40, .g = 92, .b = 232, .a = 176 },
        } } },
        .{ .box = .{}, .kind = .scissor_end },
    };
}

fn check_work(renderer: *const Renderer, ctx: *const ymui.Context, stage: Stage) !void {
    const work = renderer.last_paint;
    try testing.expect(!work.fallback);
    try testing.expect(work.total_tiles > 1);
    // A frame with no dirty tile leaves the output as it is: no composite, no flush.
    const delivered = work.dirty_tiles > 0;
    try testing.expectEqual(@intFromBool(delivered), work.composites);
    try testing.expectEqual(delivered, work.output != .none);
    switch (stage) {
        .initial, .invalidate => try testing.expectEqual(work.total_tiles, work.dirty_tiles),
        .edit, .show, .move, .dismiss => {
            try testing.expect(work.dirty_tiles > 0);
            try testing.expect(work.dirty_tiles < work.total_tiles);
            if (stage == .edit) {
                try testing.expect(work.replay_images > 0);
                const painted = work.replay_bounds orelse return error.MissingReplay;
                const left = try tag_box(ctx, "sidebar_card");
                const right = try tag_box(ctx, "right_card");
                _ = try tag_box(ctx, "diff_view");
                var sidebar_tiles: u32 = 0;
                var diff_tiles: u32 = 0;
                std.debug.print("composer edit: dirty={d}/{d} tiles=", .{
                    work.dirty_tiles, work.total_tiles,
                });
                for (0..renderer.grid.rows) |row| {
                    for (0..renderer.grid.columns) |column| {
                        const x: u32 = @intCast(column);
                        const y: u32 = @intCast(row);
                        if (!renderer.grid.is_dirty(x, y)) continue;
                        std.debug.print("({d},{d})", .{ x, y });
                        const tile = renderer.grid.tile_rect(x, y);
                        const counts = [_]*u32{ &sidebar_tiles, &diff_tiles };
                        for ([_]Rect{ left, right }, counts) |pane, n| {
                            const x0: f32 = @floatFromInt(tile.x);
                            const y0: f32 = @floatFromInt(tile.y);
                            const x1: f32 = @floatFromInt(tile.x + tile.width);
                            const y1: f32 = @floatFromInt(tile.y + tile.height);
                            if (x1 > pane.x and x0 < pane.x + pane.width and
                                y1 > pane.y and y0 < pane.y + pane.height) n.* += 1;
                        }
                    }
                }
                std.debug.print(" sidebar_tiles={d} diff_card_tiles={d} replay_fills={d}" ++
                    " replay_images={d} composites={d}\n", .{
                    sidebar_tiles,
                    diff_tiles,
                    work.replay_fills,
                    work.replay_images,
                    work.composites,
                });
                try testing.expectEqual(0, sidebar_tiles);
                try testing.expectEqual(0, diff_tiles);
                // Density is one: card edges and effective replay destinations share units.
                try testing.expect(@as(f32, @floatFromInt(painted.x)) >= left.x + left.width);
                try testing.expect(@as(f32, @floatFromInt(painted.x + painted.width)) <= right.x);
            }
        },
        .stable => {
            try testing.expectEqual(0, work.dirty_tiles);
            try testing.expectEqual(0, work.replay_fills);
            try testing.expectEqual(0, work.replay_images);
            try testing.expect(work.replay_bounds == null);
        },
        .settle, .ready => {},
    }
}

fn tag_box(ctx: *const ymui.Context, name: []const u8) !Rect {
    const id = ctx.find_tag(name) orelse return error.MissingPane;
    return ctx.box_of(id) orelse error.MissingPane;
}

fn sequence(mode: Mode, reference: *Captures) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = 1280,
        .height = 360,
        // Leave the left edge of the prompt's tile outside the sidebar card.
        .display = .{ .font_scale_percent = 98, .reduce_motion = true },
    });
    defer renderer.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s_cache", .title = "Paint the frame", .status = .idle }});
    try app.set_current("s_cache");
    app.focus = .composer;
    app.composer.set_text("Cache");
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);
    var commands: std.ArrayList(Command) = .empty;
    defer commands.deinit(gpa);

    for (stages, 0..) |stage, i| {
        errdefer std.debug.print("cache oracle: {t}, frame {t}\n", .{ mode, stage });
        if (stage == .edit) try renderer.event_list.append(gpa, .{ .key = .{
            .code = .codepoint,
            .codepoint = 's',
            .text = try renderer.event_list.append_text(gpa, "s"),
        } });
        if (stage == .invalidate) renderer.invalidate_target();
        try renderer.begin_frame();
        var frame = try ymir_app.frame(&app, ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(&renderer),
            .events = renderer.events(),
            .now_ms = 1000,
        });
        if (stage == .edit) try testing.expectEqualStrings("Caches", app.composer.text());
        if (stage == .show or stage == .move) {
            commands.clearRetainingCapacity();
            try commands.appendSlice(gpa, frame.commands);
            try commands.appendSlice(gpa, &overlay(if (stage == .show) 375 else 509));
            frame.commands = commands.items;
        }
        try renderer.end_frame(&frame);
        if (mode == .cached) try check_work(&renderer, ctx, stage);
        var image = try renderer.capture(gpa);
        if (mode == .full) {
            reference[i] = image;
        } else {
            defer image.deinit(gpa);
            const expected = reference[i].?;
            try testing.expectEqual(expected.width, image.width);
            try testing.expectEqual(expected.height, image.height);
            try testing.expectEqualSlices(u8, expected.pixels, image.pixels);
        }
    }
}

test "cached SDL frames match full paint through edits, overlays and target loss" {
    var reference: Captures = @splat(null);
    defer for (&reference) |*entry| {
        if (entry.*) |*image| image.deinit(gpa);
    };
    try sequence(.full, &reference);
    // A blank or stale reference cannot establish equivalence. Check the transitions too.
    for ([_]Stage{ .edit, .show, .move, .dismiss }) |stage| {
        const i = @backingInt(stage);
        try testing.expect(!std.mem.eql(u8, reference[i - 1].?.pixels, reference[i].?.pixels));
    }
    const edited = reference[@backingInt(Stage.edit)].?.pixels;
    for ([_]Stage{ .dismiss, .invalidate, .stable }) |stage| {
        try testing.expectEqualSlices(u8, edited, reference[@backingInt(stage)].?.pixels);
    }
    try sequence(.cached, &reference);
}

// Opt in on a Mac with a display: SDL_RENDER_DRIVER=metal and -Dfilter="Metal toast".
test "Metal toast shadow matches the software capture after a clipped repaint" {
    // skip: macOS-only test.
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    // skip: SDL Metal render driver not selected.
    const driver = sdl.SDL_GetHint(sdl.SDL_HINT_RENDER_DRIVER) orelse return error.SkipZigTest;
    // skip: SDL Metal render driver not selected.
    if (!std.mem.eql(u8, std.mem.span(driver), "metal")) return error.SkipZigTest;
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{ .width = 480, .height = 360 });
    defer renderer.deinit();
    try testing.expect(sdl.SDL_GetRenderMetalLayer(renderer.sdl_renderer) != null);

    const background = renderer.theme.rgba(.background);
    const size = renderer.scale.logical;
    for ([_]f32{ 133, 149 }, 0..) |x, index| {
        const card = rect(x, 100, 240, 36);
        const shadow: Command = .{
            .box = card,
            .z = ymui.layer.Layer.toast.z(),
            .kind = .{ .custom = .{ .popup_shadow = .{
                .color = .{ .a = 64 },
                .blur = 4,
                .offset_y = 2,
                .radius = 8,
            } } },
        };
        const commands = [_]Command{
            .{ .box = rect(100, 96, 320, 64), .kind = .{
                .scissor_start = .{ .horizontal = true, .vertical = true },
            } },
            shadow,
            .{ .box = card, .kind = .{ .rectangle = .{
                .color = .{ .r = 210, .g = 220, .b = 230, .a = 255 },
            } } },
            .{ .box = .{}, .kind = .scissor_end },
        };
        const frame: ymui.Frame = .{
            .commands = &commands,
            .data = &.{},
            .text = "",
            .metrics = renderer.metrics(),
        };
        try renderer.begin_frame();
        try renderer.end_frame(&frame);
        try testing.expect(!renderer.last_paint.fallback);
        if (index != 0) {
            try testing.expect(renderer.last_paint.dirty_tiles > 0);
            try testing.expect(renderer.last_paint.dirty_tiles < renderer.last_paint.total_tiles);
        }
        var expected = try renderer.capture_png(&frame, size, background);
        defer expected.deinit(gpa);
        const density = renderer.scale.density;
        const sample_x: u32 = @intFromFloat((x + 120) * density);
        const sample_y: u32 = @intFromFloat(137 * density);
        try testing.expect(expected.pixel(sample_x, sample_y)[0] < background.r);
        try expect_metal_pixels(&renderer, expected);
    }
}

fn expect_metal_pixels(renderer: *Renderer, expected: gui.png.Image) !void {
    const native = renderer.sdl_renderer;
    try testing.expect(sdl.SDL_SetRenderTarget(native, renderer.target_texture));
    const snapshot = sdl.SDL_RenderReadPixels(native, null) orelse return error.ReadPixels;
    defer sdl.SDL_DestroySurface(snapshot);
    try testing.expect(sdl.SDL_SetRenderTarget(native, null));
    const rgba: *sdl.SDL_Surface = sdl.SDL_ConvertSurface(
        snapshot,
        sdl.SDL_PIXELFORMAT_RGBA32,
    ) orelse return error.ConvertPixels;
    defer sdl.SDL_DestroySurface(rgba);
    try testing.expectEqual(expected.width, @as(u32, @intCast(rgba.w)));
    try testing.expectEqual(expected.height, @as(u32, @intCast(rgba.h)));
    try testing.expect(sdl.SDL_LockSurface(rgba));
    defer sdl.SDL_UnlockSurface(rgba);
    const pixels: [*]const u8 = @ptrCast(rgba.pixels orelse return error.NoPixels);
    const stride: usize = @intCast(rgba.pitch);
    const width = expected.width * 4;
    var largest: u8 = 0;
    for (0..expected.height) |row| {
        for (expected.pixels[row * width ..][0..width], pixels[row * stride ..][0..width]) |a, b| {
            largest = @max(largest, @max(a, b) - @min(a, b));
        }
    }
    // SDL software blending and Metal UNORM blending can round differently by one step.
    std.debug.print("Metal toast: largest Metal/software channel difference {d}\n", .{largest});
    try testing.expect(largest <= 1);
}
