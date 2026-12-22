//! Diff view line wrap: stacked and split wrapping, toggle, scroll range, selection copy,
//! find highlights, hover `+` badge and resize rewrap.

const std = @import("std");
const titan = @import("titan");
const diff_view = @import("diff_view.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Context = titan.Context;
const Testing = titan.testing.Testing;
const Rect = titan.metrics.Rect;
const DiffView = diff_view.DiffView;

const Screen = struct {
    view: DiffView,

    pub fn run(screen: *Screen, ctx: *Context) diff_view.Error!void {
        _ = try diff_view.draw(&screen.view, ctx, false, null, .{
            .width = ctx.metrics.size.width,
            .code_font = 13,
        });
    }
};

fn box_of(ctx: *const Context, tag: []const u8) !Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

const LONG_ADDED =
    "alpha_start_token " ++
    "middle_segment_one middle_segment_two middle_segment_three " ++
    "middle_segment_four NEEDLE_TAIL_END";

const LONG_REMOVED =
    "old_start_token " ++
    "removed_segment_one removed_segment_two removed_segment_three " ++
    "removed_segment_four OLD_TAIL_END";

const WRAP_PATCH =
    "@@ -1,2 +1,2 @@\n" ++
    " short_ctx\n" ++
    "-" ++ LONG_REMOVED ++ "\n" ++
    "+" ++ LONG_ADDED ++ "\n";

test "diff wrap: long line wraps at narrow width with wrap on and stays one row with wrap off" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load_ordered(&.{
        .{ .path = "src/wrap.zig", .add = 1, .del = 1, .patch = WRAP_PATCH },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 400 }, 1));
    defer t.deinit();

    // Default wrap is ON: long lines wrap to multiple visual rows inside the pane width.
    try testing.expect(screen.view.wrap);
    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const r0 = try box_of(ctx, "diff_line_0");
    const r1 = try box_of(ctx, "diff_line_1");
    const r2 = try box_of(ctx, "diff_line_2");
    try testing.expectEqual(pitch, r0.height);
    try testing.expect(r1.height >= pitch * 2);
    try testing.expect(r2.height >= pitch * 2);
    try testing.expectEqual(r1.y + r1.height, r2.y);

    // Tail of the wrapped added line is drawn inside the pane width and on a continuation row.
    const frame = try titan.renderer.run_frame(ctx, &t, &screen);
    var found_tail = false;
    var num_two_count: u32 = 0;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const txt = frame.bytes(cmd.kind.text.text);
        if (std.mem.find(u8, txt, "NEEDLE_TAIL_END") != null) {
            found_tail = true;
            try testing.expect(cmd.box.y >= r2.y + pitch - 0.5);
            try testing.expect(cmd.box.x + cmd.box.width <= 320.5);
        }
        if (std.mem.eql(u8, txt, "2") and
            cmd.box.y >= r2.y - 0.5 and cmd.box.y < r2.y + r2.height)
        {
            num_two_count += 1;
        }
    }
    try testing.expect(found_tail);
    // Line number draws on the first visual row only.
    try testing.expectEqual(@as(u32, 1), num_two_count);

    // With wrap OFF, rows keep one visual row.
    screen.view.wrap = false;
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(pitch, (try box_of(ctx, "diff_line_1")).height);
    try testing.expectEqual(pitch, (try box_of(ctx, "diff_line_2")).height);
}

test "diff wrap: toolbar toggle changes layout on the same frame state" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load_ordered(&.{
        .{ .path = "src/wrap.zig", .add = 1, .del = 1, .patch = WRAP_PATCH },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 360, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const wrapped_h = (try box_of(ctx, "diff_line_2")).height;
    try testing.expect(wrapped_h >= pitch * 2);

    // Click the toolbar wrap button: layout switches to single-row immediately.
    try t.click_tag(ctx, "wrap");
    _ = try t.settle(ctx, &screen);
    try testing.expect(!screen.view.wrap);
    try testing.expectEqual(pitch, (try box_of(ctx, "diff_line_2")).height);

    // Click again: wraps back to the multi-row height.
    try t.click_tag(ctx, "wrap");
    _ = try t.settle(ctx, &screen);
    try testing.expect(screen.view.wrap);
    try testing.expectEqual(wrapped_h, (try box_of(ctx, "diff_line_2")).height);
}

test "diff wrap: scroll range at bottom shows the last wrapped row fully" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const tail_patch =
        "@@ -1,12 +1,13 @@\n" ++
        " line 1\n line 2\n line 3\n line 4\n line 5\n" ++
        " line 6\n line 7\n line 8\n line 9\n line 10\n" ++
        " line 11\n line 12\n" ++
        "+" ++ LONG_ADDED ++ "\n";
    try screen.view.load_ordered(&.{
        .{ .path = "src/tail.zig", .add = 1, .patch = tail_patch },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 260 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const list = try box_of(ctx, "diff_list");
    // Scroll down far past the bottom.
    try t.push(.{ .wheel = .{ .position = list.center(), .delta = .{ .x = 0, .y = 50 } } });
    _ = try t.settle(ctx, &screen);

    const last = try box_of(ctx, "diff_line_12");
    try testing.expect(last.height >= pitch * 2);
    // Last wrapped row fits completely inside the list with no cut bottom and no blank gap.
    try testing.expect(last.y + last.height <= list.y + list.height + 0.5);
    try testing.expect((list.y + list.height) - (last.y + last.height) < pitch + 0.5);

    // Tail text of the last wrapped row is drawn inside the list.
    const frame = try titan.renderer.run_frame(ctx, &t, &screen);
    var found_tail = false;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const txt = frame.bytes(cmd.kind.text.text);
        if (std.mem.find(u8, txt, "NEEDLE_TAIL_END") != null) {
            found_tail = true;
            try testing.expect(cmd.box.y + cmd.box.height <= list.y + list.height + 0.5);
        }
    }
    try testing.expect(found_tail);
}

test "diff wrap: selection copy of a wrapped line gives the source line once" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load_ordered(&.{
        .{ .path = "src/wrap.zig", .add = 1, .del = 1, .patch = WRAP_PATCH },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const r2 = try box_of(ctx, "diff_line_2");
    try testing.expect(r2.height >= pitch * 2);

    // Triple click on a continuation visual row selects the full source line once.
    const cont_point: titan.metrics.Point = .{
        .x = r2.x + r2.width * 0.6,
        .y = r2.y + pitch + pitch * 0.5,
    };
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = cont_point,
        .clicks = 3,
    } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = cont_point } });
    _ = try t.settle(ctx, &screen);

    const selection = screen.view.body.selection orelse return error.MissingSelection;
    try testing.expect(!selection.lines);
    ctx.extras.clipboard = null;
    try selection.copy(&screen.view.rows, ctx);
    const clip_full = if (ctx.extras.clipboard) |s| ctx.text.items[s.start..][0..s.len] else "";
    try testing.expectEqualStrings(LONG_ADDED, clip_full);

    // Drag across visual rows 0 -> 1 selects a contiguous substring with no inserted newlines.
    const p0: titan.metrics.Point = .{ .x = r2.x + 80, .y = r2.y + pitch * 0.5 };
    const p1: titan.metrics.Point = .{ .x = r2.x + 120, .y = r2.y + pitch * 1.5 };
    try t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = p0, .clicks = 1 } });
    try t.push(.{ .motion = .{ .button = .left, .position = p1 } });
    try t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = p1 } });
    _ = try t.settle(ctx, &screen);

    const dragged = screen.view.body.selection orelse return error.MissingSelection;
    ctx.extras.clipboard = null;
    try dragged.copy(&screen.view.rows, ctx);
    const clip = if (ctx.extras.clipboard) |s| ctx.text.items[s.start..][0..s.len] else "";
    try testing.expect(clip.len > 10);
    try testing.expect(std.mem.findScalar(u8, clip, '\n') == null);
    try testing.expect(std.mem.find(u8, LONG_ADDED, clip) != null);
}

test "diff wrap: split view keeps left and right aligned when one side wraps" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const split_patch =
        "@@ -1,3 +1,3 @@\n" ++
        " top_ctx\n" ++
        "-short_old\n" ++
        "+" ++ LONG_ADDED ++ "\n" ++
        " bottom_ctx\n";
    try screen.view.load_ordered(&.{
        .{ .path = "src/split.zig", .add = 1, .del = 1, .patch = split_patch },
    }, "feat", "main");
    screen.view.split = true;
    screen.view.wrap = true;

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 520, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;

    // Pair 1 pairs removed row 1 (short) on the left with added row 2 (wrapped) on the right.
    const left_1 = try box_of(ctx, "diff_line_l_1");
    const right_2 = try box_of(ctx, "diff_line_r_2");
    try testing.expectEqual(left_1.y, right_2.y);
    try testing.expectEqual(left_1.height, right_2.height);
    try testing.expect(right_2.height >= pitch * 3);
    try testing.expect(left_1.x + left_1.width <= right_2.x + 0.5);

    // Context row 3 after the pair stays aligned on both sides.
    const left_3 = try box_of(ctx, "diff_line_l_3");
    const right_3 = try box_of(ctx, "diff_line_r_3");
    try testing.expectEqual(left_3.y, right_3.y);
    try testing.expectEqual(left_1.y + left_1.height, left_3.y);
}

test "diff wrap: find highlights appear on continuation rows" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load_ordered(&.{
        .{ .path = "src/wrap.zig", .add = 1, .del = 1, .patch = WRAP_PATCH },
    }, "feat", "main");
    screen.view.find.shown = true;
    const query = "NEEDLE_TAIL";
    @memcpy(screen.view.find.query[0..query.len], query);
    screen.view.find.len = query.len;
    screen.view.find.synced = false;

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const r2 = try box_of(ctx, "diff_line_2");
    try testing.expect(r2.height >= pitch * 2);

    const frame = try titan.renderer.run_frame(ctx, &t, &screen);
    var found_hit_text = false;
    for (frame.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const txt = frame.bytes(cmd.kind.text.text);
        if (std.mem.find(u8, txt, query) != null and cmd.box.y >= r2.y + pitch - 0.5) {
            found_hit_text = true;
        }
    }
    try testing.expect(found_hit_text);
}

test "diff wrap: resize rewraps rows and hover plus stays on first visual row" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load_ordered(&.{
        .{ .path = "src/wrap.zig", .add = 1, .del = 1, .patch = WRAP_PATCH },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const narrow_h = (try box_of(ctx, "diff_line_2")).height;
    try testing.expect(narrow_h >= pitch * 2);

    // Hover a continuation visual row: the round + badge stays on the first visual row.
    const r2 = try box_of(ctx, "diff_line_2");
    const cont_hover: titan.metrics.Point = .{
        .x = r2.x + 80,
        .y = r2.y + pitch + pitch * 0.5,
    };
    try t.push(.{ .motion = .{ .position = cont_hover } });
    _ = try t.settle(ctx, &screen);
    const plus = try box_of(ctx, "diff_line_plus");
    try testing.expect(plus.y >= r2.y - 1 and plus.y + plus.height <= r2.y + pitch + 1);

    // Widen the pane so the line fits on one visual row.
    t.frame_metrics = .pixels(.{ .width = 1200, .height = 400 }, 1);
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(pitch, (try box_of(ctx, "diff_line_2")).height);

    // Narrow again: rewraps back to the narrow height.
    t.frame_metrics = .pixels(.{ .width = 320, .height = 400 }, 1);
    _ = try t.settle(ctx, &screen);
    try testing.expectEqual(narrow_h, (try box_of(ctx, "diff_line_2")).height);
}

fn count_selection_rects(ctx: *const Context) usize {
    var count: usize = 0;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .rectangle or cmd.data == .none) continue;
        const data = ctx.data.items[@backingInt(cmd.data)];
        if (data.color == .text_selection) count += 1;
    }
    return count;
}

test "diff cache: char-range selection update and clear invalidate L3 cached row" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load_ordered(&.{
        .{ .path = "src/wrap.zig", .add = 1, .del = 1, .patch = WRAP_PATCH },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 900, .height = 400 }, 1));
    defer t.deinit();

    // Warm the L3 cache across two frames with no selection.
    _ = try t.settle(ctx, &screen);
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.subtree_cache_stats().frame_hits > 0);
    const base_sel_rects = count_selection_rects(ctx);

    // Apply a char-range selection programmatically (no pointer event on row 2).
    screen.view.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 2, .byte = 0 },
        .end = .{ .row = 2, .byte = 18 },
        .lines = false,
        .dragging = false,
    };
    _ = try t.settle(ctx, &screen);
    const sel_rects_warm = count_selection_rects(ctx);
    try testing.expect(sel_rects_warm > base_sel_rects);
    // Warm the selected state in L3 too.
    _ = try t.settle(ctx, &screen);

    // Clear the selection programmatically (no pointer event) and confirm highlight disappears.
    screen.view.body.selection = null;
    _ = try t.settle(ctx, &screen);
    const cleared_rects_warm = count_selection_rects(ctx);
    ctx.set_cache_bypass(true);
    _ = try t.settle(ctx, &screen);
    const cleared_rects_cold = count_selection_rects(ctx);
    try testing.expectEqual(cleared_rects_cold, cleared_rects_warm);
    try testing.expectEqual(base_sel_rects, cleared_rects_warm);
}

test "diff wrap: small wheel steps move the rows by pixels, to an end flush with the list" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const patch =
        "@@ -1,12 +1,13 @@\n" ++
        " line 1\n line 2\n line 3\n line 4\n line 5\n" ++
        " line 6\n line 7\n line 8\n line 9\n line 10\n" ++
        " line 11\n line 12\n" ++
        "+" ++ LONG_ADDED ++ "\n";
    try screen.view.load_ordered(&.{
        .{ .path = "src/tail.zig", .add = 1, .patch = patch },
    }, "feat", "main");
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 260 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    const pitch: f32 = 19.5;
    const list = try box_of(ctx, "diff_list");
    const start = (try box_of(ctx, "diff_line_4")).y;
    // The steps cross the file header, whose height is not the height of a line.
    var moved: f32 = 0;
    for ([_]f32{ 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, 1, -1, -1, -1 }) |direction| {
        try t.push(.{ .wheel = .{
            .position = list.center(),
            .delta = .{ .x = 0, .y = 0.25 * direction },
        } });
        _ = try t.settle(ctx, &screen);
        moved += 0.25 * pitch * direction;
        try testing.expectApproxEqAbs(moved, start - (try box_of(ctx, "diff_line_4")).y, 1);
    }

    try t.push(.{ .wheel = .{ .position = list.center(), .delta = .{ .x = 0, .y = 50 } } });
    _ = try t.settle(ctx, &screen);
    const last = try box_of(ctx, "diff_line_12");
    try testing.expectApproxEqAbs(list.y + list.height, last.y + last.height, 1);
}
