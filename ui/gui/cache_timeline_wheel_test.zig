//! Exercise the production timeline wheel on the offscreen SDL software renderer.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const wire = @import("ymir_client").wire;

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Mode = @FieldType(gui.window.Options, "paint_mode");
const Captures = [2]?gui.png.Image;

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .running },
    .{ .id = "s_beta", .status = .idle },
};

/// A user message, an agent message with a code block, a tool call with output and a nested
/// call, and a notice.
const snapshot_json =
    \\{"snapshot_seq":9,"session":{"id":"s_beta","status":"idle","last_seq":9},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed",
    \\   "data":{"text":"Run the tests\nand fix them"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed",
    \\   "data":{"text":"I run them:\n```zig\nzig build test\n```\nDone."}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed",
    \\   "data":{"tool":"bash","args":{"command":"ls"},
    \\    "output":"two\nlines","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"failed",
    \\   "data":{"tool":"bash","args":{"command":"false"},
    \\    "parent":"i_3","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_5","kind":"notice","status":"completed",
    \\   "data":{"level":"info","text":"Context folded"}}
    \\ ]}
;
const Scene = enum { narrow, window_warm };

const Effects = enum { plain, mixed };

/// Keep the app's geometry, input, and hint. Only add paint commands to the captured frames.
fn add_effects(frame: *ymui.Frame, arena: std.mem.Allocator) !void {
    const view = (frame.scroll_hints.first() orelse return error.MissingTimelineHint).box;
    const push = for (frame.commands, 0..) |cmd, i| {
        if (cmd.kind == .scissor_start and std.meta.eql(view, cmd.box)) break i;
    } else return error.MissingTimelineScissor;

    // Draw a second, highlighted pass of a visible app label before the viewport opens.
    // Its slices issue clip callbacks without adding scissor commands to the frame.
    const screen: ymui.metrics.Rect = .{
        .width = frame.metrics.size.width,
        .height = frame.metrics.size.height,
    };
    const label = for (frame.commands[0..push], 0..) |cmd, i| {
        if (cmd.kind != .text or !screen.contains(cmd.box.center())) continue;
        if (frame.user_data(&cmd)) |data| if (data.icon != .none) continue;
        const text = cmd.kind.text;
        if (text.color.a != 0 and std.mem.trim(u8, frame.bytes(text.text), " \n\t").len != 0)
            break i;
    } else return error.MissingShimmerLabel;
    var shine = frame.commands[label];
    const ink = shine.kind.text;
    shine.kind = .{ .custom = .{ .shimmer = .{
        .sweep = .{ .width = shine.box.width, .phase = 0.5 },
        .text = ink.text,
        .base = ink.color,
        .peak = .{ .r = 255, .g = 220, .b = 80, .a = 255 },
    } } };

    const commands = try arena.alloc(ymui.Command, frame.commands.len + 2);
    @memcpy(commands[0 .. label + 1], frame.commands[0 .. label + 1]);
    commands[label + 1] = shine;
    @memcpy(commands[label + 2 .. commands.len - 1], frame.commands[label + 1 ..]);
    // Composite the stationary shadow last, over only part of the moving content.
    commands[commands.len - 1] = .{
        .box = .{
            .x = view.x + 16,
            .y = view.y + view.height / 3,
            .width = view.width / 5,
            .height = view.height / 5,
        },
        .kind = .{ .custom = .{ .popup_shadow = .{
            .color = .{ .a = 110 },
            .offset_y = 6,
            .blur = 12,
            .radius = 4,
        } } },
    };
    frame.commands = commands;
}

fn pass(scene: Scene, effects: Effects, mode: Mode, reference: *Captures) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = 1200,
        .height = if (scene == .narrow) 380 else 680,
        .density = if (scene == .narrow) 2 else 1,
        .display = .{
            .reduce_motion = true,
            .font_scale_percent = if (scene == .narrow) 100 else 200,
        },
    });
    defer renderer.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const alloc = arena.allocator();
    switch (scene) {
        .narrow => {
            try app.set_sessions(&sessions);
            try app.set_current("s_beta");
            const snapshot = try std.json.parseFromSliceLeaky(
                wire.Snapshot,
                alloc,
                snapshot_json,
                options,
            );
            try app.timeline.load(alloc, snapshot);
        },
        .window_warm => {
            const Fixture = struct {
                sessions: []const wire.SessionSummary,
                current: []const u8,
                snapshot: wire.Snapshot,
            };
            const bytes = @embedFile("testdata/app_fixture.json");
            const fixture = try std.json.parseFromSliceLeaky(Fixture, alloc, bytes, options);
            try app.set_sessions(fixture.sessions);
            try app.set_current(fixture.current);
            try app.timeline.load(alloc, fixture.snapshot);
            app.focus = .composer;
        },
    }
    renderer.observing = true;
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);

    const Stage = enum { initial, settle, select_top, warm_down, warm_up, ready, wheel };
    var previous_y: f32 = 0;
    var previous_offset: f32 = 0;
    for (std.enums.values(Stage)) |stage| {
        if (stage == .select_top) app.view.cursor = 0;
        const warm = stage == .warm_down or stage == .warm_up;
        if (warm and scene == .narrow) continue;
        if (stage == .wheel or warm) {
            const id = ctx.find_tag("timeline") orelse return error.MissingTimeline;
            const list = ctx.box_of(id) orelse return error.MissingTimeline;
            // Hit exposed list content, not the floating scroll-to-end button.
            try renderer.event_list.append(gpa, .{ .wheel = .{
                .position = .{ .x = list.x + 2, .y = list.y + 2 },
                .delta = .{ .x = 0, .y = if (stage == .warm_up) -1 else 1 },
            } });
        }
        try renderer.begin_frame();
        renderer.sample = .{};
        var frame = try ymir_app.frame(&app, ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(&renderer),
            .events = renderer.events(),
            .now_ms = 1000,
        });
        if (effects == .mixed and (stage == .ready or stage == .wheel))
            try add_effects(&frame, alloc);
        try renderer.end_frame(&frame);
        const slot = switch (stage) {
            .ready => &reference[0],
            .wheel => &reference[1],
            else => continue,
        };
        const hint = frame.scroll_hints.first() orelse return error.MissingTimelineHint;
        const anchor = if (scene == .narrow) "I run them:" else "and fix them";
        const label_y = for (frame.commands) |cmd| {
            if (cmd.kind == .text and std.mem.eql(u8, frame.bytes(cmd.kind.text.text), anchor))
                break cmd.box.y;
        } else return error.MissingAnchor;
        if (stage == .ready) {
            previous_y = label_y;
            previous_offset = hint.offset_y;
        } else {
            const sample = renderer.sample;
            std.debug.print("wheel {t} {t}: commands={d} measure_calls={d} measure_bytes={d} " ++
                "sdl_fill={d} texture={d} flush={d} atlas_rgba_bytes={d} movement={d}\n", .{
                scene,
                mode,
                frame.commands.len,
                sample.measure_calls,
                sample.measure_bytes,
                sample.calls.fill,
                sample.calls.texture,
                sample.calls.flush,
                sample.calls.upload_rgba_bytes,
                previous_y - label_y,
            });
            try testing.expect(label_y < previous_y);
            try testing.expectEqual(previous_y - label_y, hint.offset_y - previous_offset);
        }
        var image = try renderer.capture(gpa);
        if (mode == .full) {
            slot.* = image;
            continue;
        }
        defer image.deinit(gpa);
        const expected = slot.*.?;
        try testing.expectEqual(expected.width, image.width);
        try testing.expectEqual(expected.height, image.height);
        try testing.expectEqualSlices(u8, expected.pixels, image.pixels);
        if (stage == .wheel) try check_reuse(&renderer);
    }
}

fn check_reuse(renderer: *const Renderer) !void {
    const work = renderer.last_paint;
    try testing.expect(!work.fallback);
    // Without scroll copies every pixel of each dirty tile would need repainting.
    const viewport = renderer.cells.viewport;
    var overlap = viewport;
    const delta = renderer.cells.dy;
    overlap.y += @max(0, -delta);
    overlap.height -= @intCast(@abs(delta));
    const overlap_area: u64 = @intCast(overlap.width * overlap.height);
    var dirty_overlap: u64 = 0;
    var dirty_pixels: u64 = 0;
    for (0..renderer.grid.rows) |row| {
        for (0..renderer.grid.columns) |column| {
            const x: u32 = @intCast(column);
            const y: u32 = @intCast(row);
            if (!renderer.grid.is_dirty(x, y)) continue;
            const tile = renderer.grid.tile_rect(x, y);
            dirty_pixels += @intCast(tile.width * tile.height);
            const common = tile.intersect(overlap);
            dirty_overlap += @intCast(common.width * common.height);
        }
    }
    std.debug.print("wheel: cell phase={t} dy={d} overlap copies={d} " ++
        "scroll_px={d} repaint_px={d}/{d}\n", .{
        renderer.cells.phase,
        renderer.cells.dy,
        work.scroll_copies,
        work.scroll_pixels,
        work.repaint_pixels,
        dirty_pixels,
    });
    std.debug.print("wheel: overlap={d} clean_overlap={d} dirty_overlap={d} copied={d}\n", .{
        overlap_area, overlap_area - dirty_overlap, dirty_overlap, work.scroll_pixels,
    });
    try testing.expect(work.scroll_pixels <= dirty_overlap);
    try testing.expect(work.scroll_copies > 0);
    try testing.expect(work.scroll_pixels > 0);
    try testing.expect(work.repaint_pixels < dirty_pixels);
}

fn compare(scene: Scene, effects: Effects) !void {
    var reference: Captures = @splat(null);
    defer for (&reference) |*slot| {
        if (slot.*) |*image| image.deinit(gpa);
    };
    try pass(scene, effects, .full, &reference);
    try testing.expect(!std.mem.eql(u8, reference[0].?.pixels, reference[1].?.pixels));
    try pass(scene, effects, .cached, &reference);
}

test "cached SDL timeline wheel matches full paint and reuses dirty pixels" {
    try compare(.narrow, .plain);
}

test "cached SDL timeline wheel matches full paint at the warm window probe positions" {
    try compare(.window_warm, .plain);
}

test "cached SDL timeline wheel with a preceding shimmer and stationary popup shadow" {
    try compare(.window_warm, .mixed); // Density 1.
    try compare(.narrow, .mixed); // Density 2.
}
