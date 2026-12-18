//! Compare the two production paint paths on SDL's software renderer. Each pass owns SDL
//! from init through quit; only captured RGBA rows survive the first pass.
const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const titan = @import("titan");
const wire = @import("ymir_client").wire;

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

test "cache oracle: L1, L1+L2, and L1+L2+L3 caches match cold pass on app, settings, and gallery" {
    const profiles = titan.testing.oracle.CACHE_LAYER_PROFILES;

    for (profiles) |layers| {
        // 1. App frame sequence: idle, edit, settings open, theme switch, scale change.
        var cold_r: Renderer = undefined;
        try cold_r.init(gpa, testing.io, .{
            .target = .offscreen,
            .paint_mode = .full,
            .width = 1024,
            .height = 640,
            .display = .{ .font_scale_percent = 100, .reduce_motion = true },
        });
        defer cold_r.deinit();

        var warm_r: Renderer = undefined;
        try warm_r.init(gpa, testing.io, .{
            .target = .offscreen,
            .paint_mode = .full,
            .width = 1024,
            .height = 640,
            .display = .{ .font_scale_percent = 100, .reduce_motion = true },
        });
        defer warm_r.deinit();

        var cold_app: ymir_app.App = .init(gpa);
        defer cold_app.deinit();
        var warm_app: ymir_app.App = .init(gpa);
        defer warm_app.deinit();

        try cold_app.set_sessions(&.{
            .{ .id = "s_one", .title = "Oracle session one", .status = .idle },
            .{ .id = "s_two", .title = "Oracle session two", .status = .idle },
        });
        try cold_app.set_current("s_one");
        try warm_app.set_sessions(&.{
            .{ .id = "s_one", .title = "Oracle session one", .status = .idle },
            .{ .id = "s_two", .title = "Oracle session two", .status = .idle },
        });
        try warm_app.set_current("s_one");

        const cold_ctx = try ymui.Context.create(gpa, cold_r.display.context_options());
        defer cold_ctx.destroy(gpa);
        cold_ctx.set_cache_bypass(true);

        const warm_ctx = try ymui.Context.create(gpa, warm_r.display.context_options());
        defer warm_ctx.destroy(gpa);
        warm_ctx.set_cache_layers(layers);

        var diag: titan.testing.Diagnostics = .{};
        for (0..8) |step_i| {
            if (step_i == 2) {
                cold_app.focus = .composer;
                warm_app.focus = .composer;
                const key_x: ymui.event.Data = .{
                    .key = .{ .code = .codepoint, .codepoint = 'x' },
                };
                try cold_r.event_list.append(gpa, key_x);
                try warm_r.event_list.append(gpa, key_x);
            } else if (step_i == 4) {
                cold_app.settings_window.shown = true;
                warm_app.settings_window.shown = true;
            } else if (step_i == 6) {
                cold_app.settings_window.shown = false;
                warm_app.settings_window.shown = false;
                cold_ctx.options.theme = ymui.themes.theme(.github_light);
                warm_ctx.options.theme = ymui.themes.theme(.github_light);
            }

            var snap_arena: std.heap.ArenaAllocator = .init(gpa);
            defer snap_arena.deinit();

            try cold_r.begin_frame();
            try ymui.begin(cold_ctx, .{
                .metrics = cold_r.metrics(),
                .measure = .of(&cold_r),
                .events = cold_r.events(),
                .now_ms = 1000 + @as(u64, @intCast(step_i)) * 16,
                .support_hover = true,
            });
            try cold_app.run(cold_ctx);
            const cold_frame = try ymui.end(cold_ctx);
            const cold_snap = try titan.testing.query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &cold_frame,
                cold_ctx,
            );
            cold_r.event_list.clear();

            try warm_r.begin_frame();
            try ymui.begin(warm_ctx, .{
                .metrics = warm_r.metrics(),
                .measure = .of(&warm_r),
                .events = warm_r.events(),
                .now_ms = 1000 + @as(u64, @intCast(step_i)) * 16,
                .support_hover = true,
            });
            try warm_app.run(warm_ctx);
            const warm_frame = try ymui.end(warm_ctx);
            const warm_snap = try titan.testing.query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &warm_frame,
                warm_ctx,
            );
            warm_r.event_list.clear();

            errdefer std.debug.print(
                "gui cache oracle mismatch: layers=({},{},{}) step={} diag={s}\n",
                .{
                    layers.measure, layers.layout, layers.subtree, step_i,
                    diag.message(),
                },
            );
            try titan.testing.oracle.expect_equivalent(
                .{ .frame = &cold_frame, .ctx = cold_ctx, .snapshot = &cold_snap },
                .{ .frame = &warm_frame, .ctx = warm_ctx, .snapshot = &warm_snap },
                .{},
                &diag,
            );
        }

        // 2. Full Titan component gallery: cold vs warm across repeated frames.
        var cold_gallery: titan.gallery.Gallery = .{};
        var warm_gallery: titan.gallery.Gallery = .{};
        for (0..4) |step_i| {
            var snap_arena: std.heap.ArenaAllocator = .init(gpa);
            defer snap_arena.deinit();

            try ymui.begin(cold_ctx, .{
                .metrics = cold_r.metrics(),
                .measure = .of(&cold_r),
                .events = cold_r.events(),
                .now_ms = 2000 + @as(u64, @intCast(step_i)) * 16,
                .support_hover = true,
            });
            try cold_gallery.run(cold_ctx);
            const cold_frame = try ymui.end(cold_ctx);
            const cold_snap = try titan.testing.query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &cold_frame,
                cold_ctx,
            );

            try ymui.begin(warm_ctx, .{
                .metrics = warm_r.metrics(),
                .measure = .of(&warm_r),
                .events = warm_r.events(),
                .now_ms = 2000 + @as(u64, @intCast(step_i)) * 16,
                .support_hover = true,
            });
            try warm_gallery.run(warm_ctx);
            const warm_frame = try ymui.end(warm_ctx);
            const warm_snap = try titan.testing.query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &warm_frame,
                warm_ctx,
            );

            try titan.testing.oracle.expect_equivalent(
                .{ .frame = &cold_frame, .ctx = cold_ctx, .snapshot = &cold_snap },
                .{ .frame = &warm_frame, .ctx = warm_ctx, .snapshot = &warm_snap },
                .{},
                &diag,
            );
        }
    }
}
fn apply_wire_event(
    app: *ymir_app.App,
    arena: std.mem.Allocator,
    seq: i64,
    session: []const u8,
    kind: wire.EventType,
    json: []const u8,
) !void {
    const data = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const event: wire.Event = .{
        .session = session,
        .seq = seq,
        .type = kind,
        .data = data,
    };
    switch (try app.timeline.apply(arena, event)) {
        .applied => {},
        else => return error.EventNotApplied,
    }
}

test "cache oracle: timeline L3 cache, streaming, hover, and scroll match cold pass" {
    const profiles = titan.testing.oracle.CACHE_LAYER_PROFILES;

    var snap_buf: std.Io.Writer.Allocating = .init(gpa);
    defer snap_buf.deinit();
    const turns: u32 = 24;
    try snap_buf.writer.print(
        "{{\"snapshot_seq\":{d},\"session\":{{\"id\":\"s_one\",\"status\":\"idle\"," ++
            "\"last_seq\":{d}}},\"items\":[",
        .{ turns * 2, turns * 2 },
    );
    for (0..turns) |turn| {
        if (turn > 0) try snap_buf.writer.writeByte(',');
        try snap_buf.writer.print(
            "{{\"id\":\"u_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Question {d}: verify L3 turn cache equivalence.\"}}}}," ++
                "{{\"id\":\"a_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Answer {d} with markdown:" ++
                "\\n```zig\\nconst x = {d};\\n```\\nEnd.\"}}}}",
            .{ turn, turn, turn, turn, turn },
        );
    }
    try snap_buf.writer.writeAll("]}");
    const snapshot_json = snap_buf.written();

    for (profiles) |layers| {
        var cold_r: Renderer = undefined;
        try cold_r.init(gpa, testing.io, .{
            .target = .offscreen,
            .paint_mode = .full,
            .width = 1024,
            .height = 640,
            .display = .{ .font_scale_percent = 100, .reduce_motion = true },
        });
        defer cold_r.deinit();

        var warm_r: Renderer = undefined;
        try warm_r.init(gpa, testing.io, .{
            .target = .offscreen,
            .paint_mode = .full,
            .width = 1024,
            .height = 640,
            .display = .{ .font_scale_percent = 100, .reduce_motion = true },
        });
        defer warm_r.deinit();

        var cold_app: ymir_app.App = .init(gpa);
        defer cold_app.deinit();
        var warm_app: ymir_app.App = .init(gpa);
        defer warm_app.deinit();

        const sessions = [_]wire.SessionSummary{
            .{ .id = "s_one", .title = "Timeline oracle", .status = .idle },
            .{ .id = "s_two", .title = "Second session", .status = .idle },
        };
        try cold_app.set_sessions(&sessions);
        try cold_app.set_current("s_one");
        try warm_app.set_sessions(&sessions);
        try warm_app.set_current("s_one");

        var ev_arena: std.heap.ArenaAllocator = .init(gpa);
        defer ev_arena.deinit();
        var seq: i64 = turns * 2;
        const snap = try std.json.parseFromSliceLeaky(
            wire.Snapshot,
            ev_arena.allocator(),
            snapshot_json,
            .{ .ignore_unknown_fields = true },
        );
        try cold_app.load_current(ev_arena.allocator(), "s_one", &snap, .existing);
        try warm_app.load_current(ev_arena.allocator(), "s_one", &snap, .existing);

        const cold_ctx = try ymui.Context.create(gpa, cold_r.display.context_options());
        defer cold_ctx.destroy(gpa);
        cold_ctx.set_cache_bypass(true);

        const warm_ctx = try ymui.Context.create(gpa, warm_r.display.context_options());
        defer warm_ctx.destroy(gpa);
        warm_ctx.set_cache_layers(layers);

        var diag: titan.testing.Diagnostics = .{};
        var stream_off: usize = 0;

        for (0..14) |step_i| {
            if (step_i == 3) {
                seq += 1;
                const started =
                    \\{"id":"a_live","kind":"agent_message","status":"running","data":{"text":""}}
                ;
                const ev_alloc = ev_arena.allocator();
                try apply_wire_event(&cold_app, ev_alloc, seq, "s_one", .@"item.started", started);
                try apply_wire_event(&warm_app, ev_alloc, seq, "s_one", .@"item.started", started);
            } else if (step_i >= 4 and step_i <= 9) {
                seq += 1;
                var tok_buf: [32]u8 = undefined;
                const tok = try std.mem.print(&tok_buf, "tok{d} ", .{step_i});
                var delta_buf: [128]u8 = undefined;
                const delta = try std.mem.print(
                    &delta_buf,
                    "{{\"item\":\"a_live\",\"field\":\"text\",\"offset\":{d},\"text\":\"{s}\"}}",
                    .{ stream_off, tok },
                );
                stream_off += tok.len;
                const ev_alloc = ev_arena.allocator();
                try apply_wire_event(&cold_app, ev_alloc, seq, "s_one", .@"item.delta", delta);
                try apply_wire_event(&warm_app, ev_alloc, seq, "s_one", .@"item.delta", delta);
            } else if (step_i == 10) {
                const mv: ymui.event.Data = .{ .motion = .{ .position = .{ .x = 80, .y = 92 } } };
                try cold_r.event_list.append(gpa, mv);
                try warm_r.event_list.append(gpa, mv);
            } else if (step_i == 11 or step_i == 12) {
                const delta_y: f32 = if (step_i == 11) -6 else 3;
                if (cold_ctx.find_tag("timeline")) |tl_id| {
                    if (cold_ctx.box_of(tl_id)) |box| {
                        const ev: ymui.event.Data = .{ .wheel = .{
                            .position = .{ .x = box.x + 20, .y = box.y + 20 },
                            .delta = .{ .x = 0, .y = delta_y },
                        } };
                        try cold_r.event_list.append(gpa, ev);
                        try warm_r.event_list.append(gpa, ev);
                    }
                }
            }

            var snap_arena: std.heap.ArenaAllocator = .init(gpa);
            defer snap_arena.deinit();

            try cold_r.begin_frame();
            try ymui.begin(cold_ctx, .{
                .metrics = cold_r.metrics(),
                .measure = .of(&cold_r),
                .events = cold_r.events(),
                .now_ms = 3000 + @as(u64, @intCast(step_i)) * 16,
                .support_hover = true,
            });
            try cold_app.run(cold_ctx);
            const cold_frame = try ymui.end(cold_ctx);
            const cold_snap = try titan.testing.query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &cold_frame,
                cold_ctx,
            );
            cold_r.event_list.clear();

            try warm_r.begin_frame();
            try ymui.begin(warm_ctx, .{
                .metrics = warm_r.metrics(),
                .measure = .of(&warm_r),
                .events = warm_r.events(),
                .now_ms = 3000 + @as(u64, @intCast(step_i)) * 16,
                .support_hover = true,
            });
            try warm_app.run(warm_ctx);
            const warm_frame = try ymui.end(warm_ctx);
            const warm_snap = try titan.testing.query.FrameSnapshot.capture(
                snap_arena.allocator(),
                &warm_frame,
                warm_ctx,
            );
            warm_r.event_list.clear();

            try titan.testing.oracle.expect_equivalent(
                .{ .frame = &cold_frame, .ctx = cold_ctx, .snapshot = &cold_snap },
                .{ .frame = &warm_frame, .ctx = warm_ctx, .snapshot = &warm_snap },
                .{},
                &diag,
            );
        }

        if (layers.subtree) {
            try testing.expect(warm_ctx.subtree_cache_stats().hits > 0);
        }
    }
}
