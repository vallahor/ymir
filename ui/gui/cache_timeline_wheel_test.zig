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
fn pass(mode: Mode, reference: *Captures) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .target = .offscreen,
        .paint_mode = mode,
        .width = 1200,
        .height = 380,
        .density = 2,
        .display = .{ .reduce_motion = true },
    });
    defer renderer.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var app: ymir_app.App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_beta");
    const snapshot = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena.allocator(),
        snapshot_json,
        .{ .ignore_unknown_fields = true },
    );
    try app.timeline.load(arena.allocator(), snapshot);
    const ctx = try ymui.Context.create(gpa, renderer.display.context_options());
    defer ctx.destroy(gpa);

    const Stage = enum { initial, settle, select_top, ready, wheel };
    var previous_y: f32 = 0;
    var previous_offset: f32 = 0;
    for (std.enums.values(Stage)) |stage| {
        if (stage == .select_top) app.view.cursor = 0;
        if (stage == .wheel) {
            const id = ctx.find_tag("timeline") orelse return error.MissingTimeline;
            const list = ctx.box_of(id) orelse return error.MissingTimeline;
            // Hit exposed list content, not the floating scroll-to-end button.
            try renderer.event_list.append(gpa, .{ .wheel = .{
                .position = .{ .x = list.x + 2, .y = list.y + 2 },
                .delta = .{ .x = 0, .y = 1 },
            } });
        }
        try renderer.begin_frame();
        const frame = try ymir_app.frame(&app, ctx, .{
            .metrics = renderer.metrics(),
            .measure = .of(&renderer),
            .events = renderer.events(),
            .now_ms = 1000,
        });
        try renderer.end_frame(&frame);
        const slot = switch (stage) {
            .ready => &reference[0],
            .wheel => &reference[1],
            else => continue,
        };
        const hint = frame.scroll_hint orelse return error.MissingTimelineHint;
        const label_y = for (frame.commands) |cmd| {
            if (cmd.kind == .text and std.mem.eql(u8, frame.bytes(cmd.kind.text.text), "I run them:"))
                break cmd.box.y;
        } else return error.MissingAnchor;
        if (stage == .ready) {
            previous_y = label_y;
            previous_offset = hint.offset_y;
        } else {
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
    try testing.expect(work.scroll_pixels > 0);
    try testing.expect(work.repaint_pixels < dirty_pixels);
}

test "cached SDL timeline wheel matches full paint and reuses dirty pixels" {
    var reference: Captures = @splat(null);
    defer for (&reference) |*slot| {
        if (slot.*) |*image| image.deinit(gpa);
    };
    try pass(.full, &reference);
    try testing.expect(!std.mem.eql(u8, reference[0].?.pixels, reference[1].?.pixels));
    try pass(.cached, &reference);
}
