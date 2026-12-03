//! The Diff toolbar of a worker pane: one row when it fits, two compact rows when it does not.

const std = @import("std");
const ymui = @import("ymui");
const diff_view = @import("diff_view.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Context = ymui.Context;
const Testing = ymui.testing.Testing;
const Rect = ymui.metrics.Rect;
const DiffView = diff_view.DiffView;

const Screen = struct {
    view: DiffView,
    /// The width the worker toolbar needs on one row, measured in the last frame.
    needed: f32 = 0,

    pub fn run(screen: *Screen, ctx: *Context) !void {
        screen.needed = diff_view.worker_toolbar_width(&screen.view, ctx, .of(&ctx.metrics));
        _ = try diff_view.draw(&screen.view, ctx, false, .{
            .width = ctx.metrics.size.width,
            .code_font = 13,
        });
    }
};

fn box_of(ctx: *const Context, tag: []const u8) !Rect {
    const id = ctx.find_tag(tag) orelse return error.TagNotFound;
    return ctx.box_of(id) orelse error.TagNotFound;
}

const Tab = enum { branch, session };

// reference: src/gui/app_panel_test.odin:14-106 (test_worker_diff_header_geometry: the boxes of
// the worker toolbar at 360, 540 and 800 px, scales 1 and 2, Branch and Session, 0 or 3 tests)
test "diff toolbar: a narrow worker pane puts the views on a second row, inside the pane" {
    for ([2]f32{ 1, 2 }) |scale| {
        for ([3]f32{ 360, 540, 800 }) |width| {
            for ([2]Tab{ .branch, .session }) |tab| {
                for ([2]u32{ 0, 3 }) |tests| {
                    try expect_geometry(scale, width, tab, tests);
                }
            }
        }
    }
}

fn expect_geometry(scale: f32, width: f32, tab: Tab, tests: u32) !void {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const view = &screen.view;
    try view.load(&.{.{ .path = "fixture.odin", .add = 1234567, .del = 987654 }}, "", "");
    view.worker.set(
        true,
        "/Users/someuser/projects/odin/ymir-wt/yw_911f8c8d9163ce77",
        "main",
        false,
        false,
    );
    view.pick = if (tab == .branch) .changes else .turn;
    view.turn = 12345;
    view.tests_count = tests;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const pane = width * scale;
    var t: Testing = .init(gpa, .pixels(.{ .width = pane, .height = 300 * scale }, scale));
    defer t.deinit();
    // Two frames, as the reference: the second one sizes from the first one's boxes.
    _ = try t.settle(ctx, &screen);
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    errdefer std.debug.print("scale {d} width {d} {t} tests {d}\n", .{ scale, width, tab, tests });

    const source = try box_of(ctx, "source");
    var last: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 };
    const keys = [_][]const u8{
        "refresh", "all", "stacked", "split", "wrap", "ws", "tests", "tree",
    };
    for (keys) |key| {
        if (std.mem.eql(u8, key, "refresh") and tab == .session) continue;
        if (std.mem.eql(u8, key, "tests") and tests == 0) continue;
        errdefer std.debug.print("key {s}\n", .{key});
        const r = try box_of(ctx, key);
        try testing.expect(r.width > 0 and r.x >= 0 and r.x + r.width <= pane + 1);
        if (last.height > 0 and last.y == r.y) try testing.expect(last.x + last.width <= r.x);
        last = r;
    }
    const tree = try box_of(ctx, "tree");
    const compact = screen.needed > pane;
    try testing.expectEqual(compact, tree.y > source.y + source.height);
    if (tab == .branch) {
        const path = try box_of(ctx, "worker_path");
        const base = try box_of(ctx, "worker_comparison");
        try testing.expect(path.width > 0 and base.width > 0);
        try testing.expect(path.x + path.width <= base.x and base.x + base.width <= pane);
        try testing.expect(path.y >= tree.y + tree.height);
    }
    // The +N and -N counts of the toolbar: right of the source, inside the pane.
    var counts: u32 = 0;
    var lines = std.mem.splitScalar(u8, t.recorded(), '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, " role=mono ") == null) continue;
        const quote = std.mem.findScalar(u8, line, '"') orelse continue;
        if (line[quote + 1] != '+' and line[quote + 1] != '-') continue;
        const r = try parse_box(line["text ".len..]);
        if (r.y >= tree.y + tree.height) continue; // the file rows
        counts += 1;
        try testing.expect(r.x >= source.x + source.width and r.x + r.width <= pane);
    }
    try testing.expectEqual(2, counts);
    // app_diff.odin:357-370 (source_label): a worker's Branch source names its worktree.
    const label = if (tab == .branch) "\"Worktree changes\"" else "\"Turn 12345\"";
    try testing.expect(std.mem.find(u8, t.recorded(), label) != null);
    // app_panel.odin:330-342: only the first row has the bottom border.
    try testing.expect(std.mem.find(u8, t.recorded(), "tag=diff_toolbar_row2") == null);
    if (compact) try testing.expect(std.mem.find(u8, t.recorded(), "tag=diff_toolbar\n") != null);
}

const Pick = enum { all, changes };

// no reference test: src/gui/app_panel_test.odin:14 checks only a worker pane (the compact rule
// of src/gui/app_panel.odin:282); app_diff_test.odin and app_layout_test.odin have no toolbar.
test "diff toolbar: a main pane at its minimum and middle widths keeps each control inside" {
    for ([2]f32{ 1, 2 }) |scale| {
        for ([3]f32{ 360, 540, 800 }) |width| {
            for ([2]Pick{ .all, .changes }) |pick| {
                for ([2]u32{ 0, 3 }) |tests| {
                    try expect_main_pane(scale, width, pick, tests);
                }
            }
        }
    }
}

fn expect_main_pane(scale: f32, width: f32, pick: Pick, tests: u32) !void {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const view = &screen.view;
    const files = [_]diff_view.FileInput{.{ .path = "fixture.zig", .add = 377, .del = 8 }};
    switch (pick) {
        .all => try view.load(&files, "", ""),
        .changes => try view.load(
            &files,
            "feature/a-rather-long-branch-name-for-the-panel",
            "main",
        ),
    }
    view.pick = if (pick == .changes) .changes else .all;
    view.tests_count = tests;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const pane = width * scale;
    var t: Testing = .init(gpa, .pixels(.{ .width = pane, .height = 300 * scale }, scale));
    defer t.deinit();
    _ = try t.settle(ctx, &screen);
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    errdefer std.debug.print("scale {d} width {d} {t} tests {d}\n", .{ scale, width, pick, tests });

    // Each control: a box inside the pane, left of the next one on its row.
    const source = try box_of(ctx, "source");
    var last: Rect = .{};
    const keys = [_][]const u8{
        "source", "base", "diff_counts", "refresh", "all",  "stacked",
        "split",  "wrap", "ws",          "tests",   "tree", "panel_max",
    };
    for (keys) |key| {
        if (std.mem.eql(u8, key, "base") and pick != .changes) continue;
        if (std.mem.eql(u8, key, "tests") and tests == 0) continue;
        errdefer std.debug.print("key {s}\n", .{key});
        const r = try box_of(ctx, key);
        try testing.expect(r.width > 0 and r.x >= 0 and r.x + r.width <= pane + 1);
        if (last.height > 0 and last.y == r.y) try testing.expect(last.x + last.width <= r.x);
        last = r;
    }
    // Nothing of the strip or the toolbar draws past the pane's right edge.
    const tree = try box_of(ctx, "tree");
    var labels: u32 = 0;
    var lines = std.mem.splitScalar(u8, t.recorded(), '\n');
    while (lines.next()) |line| {
        const kind_end = std.mem.findScalar(u8, line, ' ') orelse continue;
        const kind = line[0..kind_end];
        const drawn = std.mem.eql(u8, kind, "text") or std.mem.eql(u8, kind, "rectangle") or
            std.mem.eql(u8, kind, "border");
        if (!drawn) continue;
        const r = try parse_box(line[kind_end + 1 ..]);
        if (r.y >= tree.y + tree.height) continue; // the file rows
        errdefer std.debug.print("line {s}\n", .{line});
        try testing.expect(r.x >= 0 and r.x + r.width <= pane + 1);
        // The source label stays inside its picker.
        if (r.y >= source.y and r.y < source.y + source.height and r.x >= source.x and
            r.x < source.x + source.width and std.mem.find(u8, line, " role=ui ") != null)
        {
            labels += 1;
            try testing.expect(r.x + r.width <= source.x + source.width);
        }
    }
    try testing.expectEqual(1, labels);
    // The source label ellipsizes where the row is short; a wide pane shows it whole.
    const recorded = t.recorded();
    const whole = if (pick == .changes) "\"Changes\"" else "\"All recorded edits\"";
    if (width == 800) try testing.expect(std.mem.find(u8, recorded, whole) != null);
    // The test driver's text advances do not scale: only scale 1 runs short of room.
    if (width == 360 and pick == .changes and scale == 1) {
        try testing.expect(std.mem.find(u8, recorded, whole) == null);
        try testing.expect(std.mem.find(u8, recorded, "\"Chang…\"") != null);
    }
    // At the minimum width the controls take clicks.
    if (width != 360) return;
    try t.click_tag(ctx, "tree");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.tree);
    try t.click_tag(ctx, "split");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.split);
    try t.click_tag(ctx, "source");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.source_menu);
}

// reference: src/gui/app_panel.odin:312
test "diff toolbar: view controls match recorded frame before component move" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const view = &screen.view;
    const files = [_]diff_view.FileInput{.{ .path = "fixture.zig", .add = 12, .del = 3 }};
    try view.load(&files, "main", "main");
    view.pick = .changes;
    view.tests_count = 2;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 540, .height = 120 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &screen);
    const before_record =
        \\frame pixel 540x120
        \\rectangle 0,0 540x32 color=tab_bar radius=none tag=panel_tabs
        \\rectangle 0,2 83x30 color=tab_active radius=round tag=panel_tab
        \\text 10,10.5 12x12 role=ui color=strong "±" icon=file_diff
        \\text 29,9.5 28x14 role=small color=text "Diff"
        \\text 65,10.5 12x12 role=ui color=muted "×" icon=close
        \\text 494,7 14x14 role=ui color=muted "+" icon=plus
        \\text 521,7 14x14 role=ui color=muted "⤢" icon=expand
        \\rectangle 0,32 540x88 color=background radius=card
        \\scissor_start 0,32 540x34
        \\text 13,41 56x16 role=ui color=text "Changes"
        \\text 73,43 12x12 role=small color=faint "▾" icon=chevron_down
        \\scissor_start 94,42 29x14
        \\text 94,42 28x14 role=small color=muted "main"
        \\scissor_end 0,0 0x0
        \\text 127,43 12x12 role=small color=faint "→" icon=arrow_right
        \\text 150,42 28x14 role=small color=text "main"
        \\text 182,43 12x12 role=small color=faint "▾" icon=chevron_down
        \\text 266,41 24x16 role=mono color=success "+12"
        \\text 294,41 16x16 role=mono color=danger "-3"
        \\text 325,42 14x14 role=ui color=muted "↻" icon=refresh
        \\text 353,42 14x14 role=ui color=muted "⊟" icon=collapse_all
        \\rectangle 376,37 46x24 color=background radius=card tag=views
        \\rectangle 378,39 20x20 color=selection radius=round tag=stacked
        \\text 381,42 14x14 role=ui color=strong "☰" icon=stacked
        \\text 403,42 14x14 role=ui color=muted "◫" icon=split
        \\rectangle 426,37 24x24 color=selection radius=round tag=wrap
        \\text 431,42 14x14 role=ui color=strong "↩" icon=wrap
        \\rectangle 454,37 24x24 color=selection radius=round tag=ws
        \\text 459,42 14x14 role=ui color=strong "¶" icon=whitespace
        \\text 487,42 14x14 role=ui color=muted "⚗" icon=flask_conical_off
        \\text 515,42 14x14 role=ui color=muted "⊢" icon=tree
        \\border 0,32 540x34 color=border kind=thin radius=none width=0,0,0,1 tag=diff_toolbar
        \\scissor_end 0,0 0x0
        \\scissor_start 0,66 540x54
        \\scissor_start 0,66 540x32
        \\rectangle 0,66 540x32 color=background radius=none tag=file_0
        \\text 8,74 16x16 role=ui color=muted "▾" icon=chevron_down
        \\text 24,74 16x16 role=ui color=muted "▯" icon=file
        \\scissor_start 46,74 89x16
        \\text 46,74 88x16 role=ui color=strong "fixture.zig"
        \\scissor_end 0,0 0x0
        \\text 143,76 12x12 role=ui color=faint "⧉" icon=copy
        \\text 167,76 12x12 role=ui color=faint "▯" icon=file
        \\text 480,74 24x16 role=mono color=success "+12"
        \\text 511,74 16x16 role=mono color=danger "-3"
        \\scissor_end 0,0 0x0
        \\scissor_end 0,0 0x0
        \\
    ;
    try testing.expectEqualStrings(before_record, t.recorded());

    // Click each migrated toolbar button and check state transitions.
    try t.click_tag(ctx, "split");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.split);
    try t.click_tag(ctx, "stacked");
    _ = try t.settle(ctx, &screen);
    try testing.expect(!view.split);
    try t.click_tag(ctx, "wrap");
    _ = try t.settle(ctx, &screen);
    try testing.expect(!view.wrap);
    try t.click_tag(ctx, "ws");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.whitespace);
    try t.click_tag(ctx, "tests");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.hide_tests);
    try t.click_tag(ctx, "tree");
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.tree);
}

/// The `x,y wxh` box at the start of a recorded command.
fn parse_box(bytes: []const u8) !Rect {
    const head = bytes[0 .. std.mem.findScalar(u8, bytes, ' ') orelse return error.BadBox];
    const size_start = head.len + 1;
    const size_end = std.mem.findScalarPos(u8, bytes, size_start, ' ') orelse bytes.len;
    const x, const y = std.mem.cutScalar(u8, head, ',') orelse return error.BadBox;
    const w, const h = std.mem.cutScalar(u8, bytes[size_start..size_end], 'x') orelse
        return error.BadBox;
    return .{
        .x = try std.fmt.parseFloat(f32, x),
        .y = try std.fmt.parseFloat(f32, y),
        .width = try std.fmt.parseFloat(f32, w),
        .height = try std.fmt.parseFloat(f32, h),
    };
}
