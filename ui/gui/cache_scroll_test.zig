//! Compare two frames of a clipped row list on the full and cached SDL software painters.
const std = @import("std");
const gui = @import("gui");
const ymui = @import("ymui");

const testing = std.testing;
const gpa = testing.allocator;
const Renderer = gui.window.Renderer;
const Image = gui.png.Image;
const Command = ymui.command.Command;
const Rect = ymui.metrics.Rect;
const Mode = @FieldType(gui.window.Options, "paint_mode");
const Case = enum {
    upward,
    downward,
    changed_row,
    popup,
    jump,
    wrong_hint,
    unrelated_damage,
    fractional_clip,
    fractional_offset,
};
// The old viewport contains only four pixels of each end row. On a 13-pixel
// scroll the entering row cannot be reused, but the other clipped row can.
const VIEW: Rect = .{ .x = 31, .y = 60, .width = 445, .height = 264 };
const ROWS = 28;

fn draw(renderer: *Renderer, case: Case, moved: bool) !void {
    const offset: f32 = if (!moved) 0 else switch (case) {
        .downward => 13,
        .jump => -VIEW.height,
        .fractional_offset => -13.25,
        else => -13,
    };
    var viewport = VIEW;
    if (case == .fractional_clip or case == .fractional_offset) {
        // Both clip heights round to the same pixel edge.
        viewport.height += if (moved) @as(f32, 0.25) else -0.25;
    }
    var storage: [ROWS + 4]Command = undefined;
    var scene: std.ArrayList(Command) = .initBuffer(&storage);
    scene.appendAssumeCapacity(.{ .box = viewport, .kind = .{ .rectangle = .{
        .color = .{ .r = 62, .a = 255 },
    } } });
    scene.appendAssumeCapacity(.{ .box = viewport, .kind = .{ .scissor_start = .{
        .horizontal = true,
        .vertical = true,
    } } });
    for (0..ROWS) |i| {
        if (case == .unrelated_damage) break; // Only the uniform viewport underlay is visible.
        // Keep rows beyond both clip edges so a jump exposes different content, not a blank.
        const y = VIEW.y - 32 + @as(f32, @floatFromInt(i * 32)) + offset;
        scene.appendAssumeCapacity(.{
            .box = .{ .x = VIEW.x, .y = y, .width = VIEW.width, .height = 32 },
            .kind = .{ .rectangle = .{ .color = .{
                .r = @intCast(i * 9),
                .g = if (case == .changed_row and moved and i == 5) 255 else 45,
                .b = @intCast(255 - i * 7),
                .a = 255,
            } } },
        });
    }
    scene.appendAssumeCapacity(.{ .box = .{}, .kind = .scissor_end });
    if (case == .popup) scene.appendAssumeCapacity(.{
        .box = .{ .x = 165, .y = 140, .width = 90, .height = 42 },
        .kind = .{ .rectangle = .{ .color = .{ .g = 230, .a = 155 } } },
    });
    if (case == .unrelated_damage and moved) scene.appendAssumeCapacity(.{
        .box = .{ .x = 8, .y = 400, .width = 2, .height = 12 },
        .kind = .{ .rectangle = .{ .color = .{ .g = 255, .a = 255 } } },
    });
    var hint_box = viewport;
    if (case == .wrong_hint) hint_box.x += 8;
    try renderer.begin_frame();
    try renderer.end_frame(&.{
        .metrics = renderer.metrics(),
        .commands = scene.items,
        .data = &.{},
        .text = "",
        .scroll_hints = .single(.{ .box = hint_box, .offset_y = -offset }),
    });
}
fn pass(case: Case, mode: Mode, reference: *[2]?Image) !void {
    var renderer: Renderer = undefined;
    try renderer.init(gpa, testing.io, .{
        .width = 512,
        .height = if (case == .unrelated_damage) 448 else 384,
        .target = .offscreen,
        .paint_mode = mode,
    });
    defer renderer.deinit();
    for (reference, 0..) |*slot, step| {
        try draw(&renderer, case, step == 1);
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
        if (step == 1) {
            const work = renderer.last_paint;
            std.debug.print("scroll {t}: dirty={d}/{d} " ++
                "copied_px={d} repaint_px={d} copies={d}\n", .{
                case,
                work.dirty_tiles,
                work.total_tiles,
                work.scroll_pixels,
                work.repaint_pixels,
                work.scroll_copies,
            });
            try testing.expect(!work.fallback);
            try testing.expect(work.repaint_pixels > 0);
            try testing.expectEqual(1, work.composites);
            switch (case) {
                // Only four previously visible rows belong to a cell that now needs
                // new content. Every other overlap pixel, even in the right column,
                // Only four previously visible rows belong to a cell that now needs
                // new content. Every other overlap pixel, even in the right column,
                // must be copied. Full-frame byte equality above also checks both edges.
                .upward, .downward, .fractional_clip, .fractional_offset => try testing.expectEqual(
                    445 * (264 - 13 - 4),
                    work.scroll_pixels,
                ),
                .unrelated_damage => {
                    try testing.expectEqual(1, work.dirty_tiles);
                    try testing.expectEqual(0, work.scroll_copies);
                    try testing.expectEqual(0, work.scroll_pixels);
                },
                .wrong_hint, .jump => {
                    try testing.expectEqual(0, work.scroll_copies);
                    try testing.expectEqual(0, work.scroll_pixels);
                },
                else => {
                    try testing.expect(work.scroll_pixels > 0);
                    try testing.expect(work.repaint_pixels < 512 * 384);
                },
            }
        }
    }
}

fn run(case: Case) !void {
    var reference: [2]?Image = @splat(null);
    defer for (&reference) |*slot| {
        if (slot.*) |*image| image.deinit(gpa);
    };
    try pass(case, .full, &reference);
    try testing.expect(!std.mem.eql(u8, reference[0].?.pixels, reference[1].?.pixels));
    try pass(case, .cached, &reference);
}

test "cached SDL scroll: reuse pixels when rows move upward by 13 pixels" {
    try run(.upward);
}

test "cached SDL scroll: reuse pixels when rows move downward by 13 pixels" {
    try run(.downward);
}

test "cached SDL scroll: reuse pixels when fractional clip bounds snap to the same box" {
    try run(.fractional_clip);
}

test "cached SDL scroll: snap fractional scroll offset cleanly and reuse overlap pixels" {
    try run(.fractional_offset);
}
test "cached SDL scroll: repaint a changed row and reuse unchanged rows" {
    try run(.changed_row);
}

test "cached SDL scroll: keep a popup stationary and reuse pixels elsewhere" {
    try run(.popup);
}

test "cached SDL scroll: reuse no pixels on a viewport-height jump" {
    try run(.jump);
}

test "cached SDL scroll: reuse no pixels for a hint without a matching scissor" {
    try run(.wrong_hint);
}

test "cached SDL scroll: skip the snapshot when only a tile outside the viewport is dirty" {
    try run(.unrelated_damage);
}

test "cached SDL scroll: reuse pixels across two simultaneous non-overlapping scroll regions" {
    const left_view: Rect = .{ .x = 16, .y = 40, .width = 200, .height = 264 };
    const right_view: Rect = .{ .x = 248, .y = 40, .width = 240, .height = 264 };
    var reference: [2]?Image = @splat(null);
    defer for (&reference) |*slot| {
        if (slot.*) |*image| image.deinit(gpa);
    };
    for ([_]Mode{ .full, .cached }) |mode| {
        var renderer: Renderer = undefined;
        try renderer.init(gpa, testing.io, .{
            .width = 512,
            .height = 384,
            .target = .offscreen,
            .paint_mode = mode,
        });
        defer renderer.deinit();
        for (&reference, 0..) |*slot, step| {
            const moved = step == 1;
            const left_off: f32 = if (moved) -13 else 0;
            const right_off: f32 = if (moved) 9 else 0;
            var storage: [2 * (ROWS + 3)]Command = undefined;
            var scene: std.ArrayList(Command) = .initBuffer(&storage);
            for ([_]struct { view: Rect, off: f32, tint: u8 }{
                .{ .view = left_view, .off = left_off, .tint = 40 },
                .{ .view = right_view, .off = right_off, .tint = 160 },
            }) |pane| {
                scene.appendAssumeCapacity(.{ .box = pane.view, .kind = .{ .rectangle = .{
                    .color = .{ .r = 48, .g = 48, .b = 56, .a = 255 },
                } } });
                scene.appendAssumeCapacity(.{ .box = pane.view, .kind = .{ .scissor_start = .{
                    .horizontal = true,
                    .vertical = true,
                } } });
                for (0..ROWS) |i| {
                    const y = pane.view.y - 32 + @as(f32, @floatFromInt(i * 32)) + pane.off;
                    const row_box: Rect = .{
                        .x = pane.view.x,
                        .y = y,
                        .width = pane.view.width,
                        .height = 32,
                    };
                    scene.appendAssumeCapacity(.{
                        .box = row_box,
                        .kind = .{ .rectangle = .{ .color = .{
                            .g = pane.tint,
                            .b = @intCast(255 - i * 6),
                            .a = 255,
                        } } },
                    });
                }
                scene.appendAssumeCapacity(.{ .box = .{}, .kind = .scissor_end });
            }
            var hints: ymui.ScrollHints = .{};
            hints.add(.{ .box = left_view, .offset_y = -left_off });
            hints.add(.{ .box = right_view, .offset_y = -right_off });
            try renderer.begin_frame();
            try renderer.end_frame(&.{
                .metrics = renderer.metrics(),
                .commands = scene.items,
                .data = &.{},
                .text = "",
                .scroll_hints = hints,
            });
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
            if (moved) {
                const work = renderer.last_paint;
                try testing.expect(!work.fallback);
                // Both regions reuse overlap pixels: total copied pixels exceed either pane alone.
                const single_pane_max: u64 = 240 * 264;
                try testing.expect(work.scroll_pixels > single_pane_max);
                try testing.expect(work.repaint_pixels < 512 * 384);
            }
        }
    }
}
