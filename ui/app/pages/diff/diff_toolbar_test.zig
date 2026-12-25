//! The Diff toolbar: main session and subagent panes shrink the source label first, then move
//! view toggles to a second compact row so the right cluster never clips.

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

    pub fn run(screen: *Screen, ctx: *Context) !void {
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

const Tab = enum { branch, session };

// reference: src/gui/app_panel_test.odin:14-106 (test_subagent_diff_header_geometry: the boxes of
// the subagent toolbar at 360, 540 and 800 px, scales 1 and 2, Branch and Session, 0 or 3 tests)
test "diff toolbar: a narrow subagent pane puts the views on a second row, inside the pane" {
    for ([2]f32{ 1, 2 }) |scale| {
        for ([3]f32{ 340, 540, 800 }) |width| {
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
    view.subagent.set(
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
    var st: ScaledTesting = .{
        .inner = .init(gpa, .pixels(.{ .width = pane, .height = 300 * scale }, scale)),
        .scale = scale,
    };
    defer st.inner.deinit();
    _ = try titan.testing.settle_frames(ctx, &st, &screen);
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
    const compact = width == 340;
    try testing.expectEqual(compact, tree.y > source.y + source.height);
    if (tab == .branch) {
        const path = try box_of(ctx, "subagent_path");
        const base = try box_of(ctx, "subagent_comparison");
        try testing.expect(path.width > 0 and base.width > 0);
        try testing.expect(path.x + path.width <= base.x and base.x + base.width <= pane);
        try testing.expect(path.y >= tree.y + tree.height);
    }
    // The +N and -N counts of the toolbar: right of the source, inside the pane.
    var counts: u32 = 0;
    var lines = std.mem.splitScalar(u8, st.inner.recorded(), '\n');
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
    // app_diff.odin:357-370 (source_label): a subagent's Branch source names its worktree.
    const label = if (tab == .branch) "\"Worktree changes\"" else "\"Turn 12345\"";
    try testing.expect(std.mem.find(u8, st.inner.recorded(), label) != null);
    // app_panel.odin:330-342: only the first row has the bottom border.
    try testing.expect(std.mem.find(u8, st.inner.recorded(), "tag=diff_toolbar_row2") == null);
    if (compact) {
        try testing.expect(std.mem.find(u8, st.inner.recorded(), "tag=diff_toolbar\n") != null);
    }
}

const Pick = enum { all, changes };

test "diff toolbar: a main pane adapts at narrow widths without clipping controls" {
    for ([2]f32{ 1, 2 }) |scale| {
        for ([2]Pick{ .all, .changes }) |pick| {
            for ([2]u32{ 0, 3 }) |tests| {
                for ([5]f32{ 320, 360, 540, 560, 900 }) |width| {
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
    errdefer std.debug.print("scale {d} width {d} {t} tests {d}\n", .{ scale, width, pick, tests });

    const source = try box_of(ctx, "source");
    try testing.expect(source.width > 0 and source.x >= 0 and source.x + source.width <= pane + 1);
    var last = source;
    const keys = [_][]const u8{
        "base", "diff_counts", "refresh", "all", "stacked", "split", "wrap", "ws", "tests", "tree",
    };
    for (keys) |key| {
        if (std.mem.eql(u8, key, "base") and pick != .changes) continue;
        if (std.mem.eql(u8, key, "tests") and tests == 0) continue;
        errdefer std.debug.print("key {s}\n", .{key});
        const r = try box_of(ctx, key);
        try testing.expect(r.width > 0 and r.x >= 0 and r.x + r.width <= pane + 1);
        if (last.y == r.y) try testing.expect(last.x + last.width <= r.x + 0.5);
        last = r;
    }
    const row = try box_of(ctx, "diff_toolbar");
    try testing.expectEqual(0, row.x);
    try testing.expectEqual(pane, row.width);
    if (width == 900) {
        try testing.expectEqual(null, ctx.find_tag("diff_toolbar_compact"));
        const whole = if (pick == .changes) "\"Changes\"" else "\"All recorded edits\"";
        try testing.expect(std.mem.find(u8, t.recorded(), whole) != null);
    }
    // The source picker keeps its click.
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
        \\rectangle 0,0 540x40 color=background radius=none tag=panel_tabs
        \\rectangle 0,10 83x30 color=tab_active radius=round tag=panel_tab
        \\text 10,18.5 12x12 role=ui color=text "±" icon=file_diff
        \\text 29,17.5 28x14 role=small color=text "Diff"
        \\text 65,18.5 12x12 role=ui color=muted "×" icon=close
        \\rectangle 0,39 83x1 color=accent radius=none tag=active_tab_line
        \\text 500,13 14x14 role=ui color=muted "+" icon=plus
        \\text 523,13 14x14 role=ui color=muted "⤢" icon=expand
        \\border 0,0 540x40 color=border_variant kind=thin radius=none width=0,0,0,1 tag=panel_tabs
        \\rectangle 0,40 540x80 color=background radius=none
        \\scissor_start 0,40 540x34
        \\text 13,49 56x16 role=ui color=text "Changes"
        \\text 73,51 12x12 role=small color=faint_text "▾" icon=chevron_down
        \\scissor_start 94,50 29x14
        \\text 94,50 28x14 role=small color=muted "main"
        \\scissor_end 0,0 0x0
        \\text 127,51 12x12 role=small color=faint "→" icon=arrow_right
        \\text 150,50 28x14 role=small color=text "main"
        \\text 182,51 12x12 role=small color=faint_text "▾" icon=chevron_down
        \\text 266,49 24x16 role=mono color=success "+12"
        \\text 294,49 16x16 role=mono color=danger "-3"
        \\text 323,50 14x14 role=ui color=muted "⌕" icon=search
        \\text 347,50 14x14 role=ui color=muted "↻" icon=refresh
        \\text 371,50 14x14 role=ui color=muted "⊟" icon=collapse_all
        \\rectangle 392,45 46x24 color=background radius=card tag=views
        \\rectangle 394,47 20x20 color=selection radius=round tag=stacked
        \\text 397,50 14x14 role=ui color=strong "☰" icon=stacked
        \\text 419,50 14x14 role=ui color=muted "◫" icon=split
        \\border 392,45 46x24 color=border_variant kind=thin radius=card width=1,1,1,1 tag=views
        \\rectangle 442,47 20x20 color=selection radius=round tag=wrap
        \\text 445,50 14x14 role=ui color=strong "↩" icon=wrap
        \\rectangle 466,47 20x20 color=selection radius=round tag=ws
        \\text 469,50 14x14 role=ui color=strong "¶" icon=whitespace
        \\text 493,50 14x14 role=ui color=muted "⚗" icon=flask_conical_off
        \\text 517,50 14x14 role=ui color=muted "⊢" icon=tree
        \\border 0,40 540x34 color=border kind=thin radius=none width=0,0,0,1 tag=diff_toolbar
        \\scissor_end 0,0 0x0
        \\scissor_start 0,74 540x46
        \\scissor_start 0,74 540x32
        \\rectangle 0,74 540x32 color=code radius=group
        \\scissor_start 0,74 540x32
        \\rectangle 0,74 540x32 color=bubble radius=none tag=file_0
        \\text 8,82 16x16 role=ui color=muted "▾" icon=chevron_down
        \\scissor_start 26,82 89x16
        \\text 26,82 88x16 role=ui color=strong "fixture.zig"
        \\scissor_end 0,0 0x0
        \\text 123,84 12x12 role=ui color=faint_text "⧉" icon=copy
        \\text 147,84 12x12 role=ui color=faint_text "▯" icon=file
        \\text 465,82 24x16 role=mono color=success "+12"
        \\text 496,82 16x16 role=mono color=danger "-3"
        \\text 517.5,82 8x16 role=mono color=warning "M"
        \\border 0,74 540x32 color=border kind=thin radius=none width=0,0,0,1 tag=file_0
        \\scissor_end 0,0 0x0
        \\border 0,74 540x32 color=border kind=thin radius=group width=1,1,1,1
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

/// Finds the recorded text string drawn inside `box` (at its y band and x span).
fn text_in_box(recorded: []const u8, box: Rect) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, " icon=") != null) continue;
        const r = try parse_box(line["text ".len..]);
        if (r.x + 0.5 < box.x or r.x + r.width > box.x + box.width + 0.5) continue;
        if (r.y + 0.5 < box.y or r.y + r.height > box.y + box.height + 0.5) continue;
        const start = std.mem.findScalar(u8, line, '"') orelse continue;
        const end = std.mem.findScalarLast(u8, line, '"') orelse continue;
        if (end <= start) continue;
        return line[start + 1 .. end];
    }
    return null;
}

/// Checks that every toolbar control and the +N/-N counts stay inside `[0, pane]` and do not
/// overlap siblings on the same row.
fn expect_controls_inside(
    ctx: *const Context,
    recorded: []const u8,
    pane: f32,
    tests_shown: bool,
) !void {
    const source = try box_of(ctx, "source");
    try testing.expect(source.width > 0 and source.x >= 0 and source.x + source.width <= pane + 1);
    var last = source;
    const keys = [_][]const u8{
        "diff_counts", "refresh", "all", "stacked", "split", "wrap", "ws", "tests", "tree",
    };
    for (keys) |key| {
        if (std.mem.eql(u8, key, "tests") and !tests_shown) continue;
        errdefer std.debug.print("control {s} out of pane {d}\n", .{ key, pane });
        const r = try box_of(ctx, key);
        try testing.expect(r.width > 0 and r.x >= 0 and r.x + r.width <= pane + 1);
        if (last.y == r.y) try testing.expect(last.x + last.width <= r.x + 0.5);
        last = r;
    }
    const counts = try box_of(ctx, "diff_counts");
    try testing.expect(counts.x >= source.x + source.width - 0.5);
    var count_labels: u32 = 0;
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "text ")) continue;
        if (std.mem.find(u8, line, " role=mono ") == null) continue;
        const quote = std.mem.findScalar(u8, line, '"') orelse continue;
        if (line[quote + 1] != '+' and line[quote + 1] != '-') continue;
        const r = try parse_box(line["text ".len..]);
        if (r.y >= source.y + source.height) continue;
        count_labels += 1;
        try testing.expect(r.x >= source.x + source.width - 0.5 and r.x + r.width <= pane + 1);
    }
    try testing.expectEqual(2, count_labels);
}

/// Testing wrapper that scales text advance with UI scale, matching a HiDPI GUI renderer.
const ScaledTesting = struct {
    inner: Testing,
    scale: f32,

    pub const support_mouse = true;
    pub const support_hover = true;
    pub const support_overlay_color = true;

    pub fn metrics(s: *ScaledTesting) titan.Metrics {
        return s.inner.metrics();
    }
    pub fn events(s: *ScaledTesting) *const titan.event.EventList {
        return s.inner.events();
    }
    pub fn measure_text(
        s: *ScaledTesting,
        role: titan.metrics.TextRole,
        text: []const u8,
    ) titan.metrics.Size {
        const base = s.inner.measure_text(role, text);
        return .{ .width = base.width * s.scale, .height = base.height * s.scale };
    }
    const FrameError = error{ DuplicateId, NestedSettingsRow, UnnamedToggle, WriteFailed };

    pub fn begin_frame(s: *ScaledTesting) error{}!void {
        try s.inner.begin_frame();
    }
    pub fn end_frame(s: *ScaledTesting, frame: *const titan.command.Frame) FrameError!void {
        try s.inner.end_frame(frame);
    }
    pub fn wait(
        s: *ScaledTesting,
        timeout_ms: u32,
        handles: []const u32,
    ) titan.renderer.Wake {
        return s.inner.wait(timeout_ms, handles);
    }
    pub fn clipboard_set(s: *ScaledTesting, text: []const u8) titan.CopyError!void {
        try s.inner.clipboard_set(text);
    }
    pub fn title_set(s: *ScaledTesting, text: []const u8) void {
        s.inner.title_set(text);
    }
};

fn expect_recorded_edits_adapt(subagent: bool) !void {
    for ([2]f32{ 1, 2 }) |scale| {
        var screen: Screen = .{ .view = .{ .gpa = gpa } };
        defer screen.view.clear();
        const view = &screen.view;
        try view.load(&.{.{ .path = "fixture.zig", .add = 200, .del = 482 }}, "", "");
        view.pick = .all;
        if (subagent) view.subagent.set(true, "/tmp/subagent-wt", "main", false, false);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);

        // Wide pane: one row, full source label, all controls inside.
        const wide = 540 * scale;
        var st: ScaledTesting = .{
            .inner = .init(gpa, .pixels(.{ .width = wide, .height = 300 * scale }, scale)),
            .scale = scale,
        };
        defer st.inner.deinit();
        _ = try titan.testing.settle_frames(ctx, &st, &screen);
        errdefer std.debug.print("subagent={} scale={d}\n", .{ subagent, scale });
        try expect_controls_inside(ctx, st.inner.recorded(), wide, false);
        const wide_source = (try text_in_box(
            st.inner.recorded(),
            try box_of(ctx, "source"),
        )) orelse return error.SourceTextMissing;
        try testing.expectEqualStrings("All recorded edits", wide_source);
        const wide_tree = try box_of(ctx, "tree");
        const wide_src_box = try box_of(ctx, "source");
        try testing.expect(wide_tree.y < wide_src_box.y + wide_src_box.height);

        // Live resize to 384 px: single frame adapts without clipping; source ends with "…".
        const narrow = 384 * scale;
        st.inner.frame_metrics = .pixels(.{ .width = narrow, .height = 300 * scale }, scale);
        _ = try titan.renderer.run_frame(ctx, &st, &screen);
        try expect_controls_inside(ctx, st.inner.recorded(), narrow, false);
        const narrow_source = (try text_in_box(
            st.inner.recorded(),
            try box_of(ctx, "source"),
        )) orelse return error.SourceTextMissing;
        try testing.expect(std.mem.startsWith(u8, narrow_source, "All"));
        try testing.expect(std.mem.endsWith(u8, narrow_source, "…"));
        try testing.expect(!std.mem.eql(u8, narrow_source, "All recorded edits"));

        // Live resize to 280 px: view toggles move to compact row 2, nothing clips.
        const tight = 280 * scale;
        st.inner.frame_metrics = .pixels(.{ .width = tight, .height = 300 * scale }, scale);
        _ = try titan.renderer.run_frame(ctx, &st, &screen);
        try expect_controls_inside(ctx, st.inner.recorded(), tight, false);
        const tight_src = try box_of(ctx, "source");
        const tight_tree = try box_of(ctx, "tree");
        try testing.expect(tight_tree.y >= tight_src.y + tight_src.height);

        // Live resize back to 540 px: restores single row and full source label.
        st.inner.frame_metrics = .pixels(.{ .width = wide, .height = 300 * scale }, scale);
        _ = try titan.renderer.run_frame(ctx, &st, &screen);
        try expect_controls_inside(ctx, st.inner.recorded(), wide, false);
        const restored = (try text_in_box(
            st.inner.recorded(),
            try box_of(ctx, "source"),
        )) orelse return error.SourceTextMissing;
        try testing.expectEqualStrings("All recorded edits", restored);
    }
}

test "diff toolbar: main session recorded edits shrink source and stay inside narrow pane" {
    try expect_recorded_edits_adapt(false);
}

test "diff toolbar: subagent diff recorded edits shrink source and stay inside narrow pane" {
    try expect_recorded_edits_adapt(true);
}

test "diff toolbar: branch controls stay inside narrow pane" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const view = &screen.view;
    try view.load(
        &.{.{ .path = "fixture.zig", .add = 200, .del = 482 }},
        "feature/a-rather-long-branch-name-for-the-panel",
        "main",
    );
    view.pick = .changes;
    view.tests_count = 3;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 360, .height = 300 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &screen);
    try expect_controls_inside(ctx, t.recorded(), 360, true);
    const source = try box_of(ctx, "source");
    const refresh = try box_of(ctx, "refresh");
    try testing.expect(refresh.x + refresh.width <= 361);
    try testing.expect(source.x + source.width <= refresh.x);
}

test "diff toolbar: cells frame shrinks source and wraps views when narrow" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    const view = &screen.view;
    try view.load(&.{.{ .path = "fixture.zig", .add = 200, .del = 482 }}, "", "");
    view.pick = .all;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);

    var t: Testing = .init(gpa, .cells(60, 20));
    defer t.deinit();
    _ = try t.settle(ctx, &screen);
    try expect_controls_inside(ctx, t.recorded(), 60, false);
    const wide_source = (try text_in_box(t.recorded(), try box_of(ctx, "source"))) orelse
        return error.SourceTextMissing;
    try testing.expectEqualStrings("All recorded edits", wide_source);

    t.frame_metrics = .cells(40, 20);
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try expect_controls_inside(ctx, t.recorded(), 40, false);
    const narrow_source = (try text_in_box(t.recorded(), try box_of(ctx, "source"))) orelse
        return error.SourceTextMissing;
    try testing.expect(std.mem.startsWith(u8, narrow_source, "All"));
    try testing.expect(std.mem.endsWith(u8, narrow_source, "…"));

    t.frame_metrics = .cells(28, 20);
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try expect_controls_inside(ctx, t.recorded(), 28, false);
    const tight_src = try box_of(ctx, "source");
    const tight_tree = try box_of(ctx, "tree");
    try testing.expect(tight_tree.y >= tight_src.y + tight_src.height);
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

test "diff toolbar: diff_search toggles find bar open and closed" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load(&.{.{
        .path = "src/example.zig",
        .patch = "--- a/src/example.zig\n+++ b/src/example.zig\n" ++
            "@@ -1,2 +1,2 @@\n-const a = 1;\n+const a = 2;\n const b = 3;\n",
        .add = 1,
        .del = 1,
    }}, "", "");
    screen.view.pick = .all;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    try testing.expect(!screen.view.find.shown);
    try t.click_tag(ctx, "diff_search");
    _ = try t.settle(ctx, &screen);
    try testing.expect(screen.view.find.shown);
    try testing.expect(std.mem.find(u8, t.recorded(), "Find in changes") != null);

    try t.click_tag(ctx, "diff_search");
    _ = try t.settle(ctx, &screen);
    try testing.expect(!screen.view.find.shown);
}

test "diff body: diff_selection_copy sets wants_copy and copies selected lines" {
    var screen: Screen = .{ .view = .{ .gpa = gpa } };
    defer screen.view.clear();
    try screen.view.load(&.{.{
        .path = "src/copy_me.zig",
        .patch = "--- a/src/copy_me.zig\n+++ b/src/copy_me.zig\n" ++
            "@@ -1,2 +1,3 @@\n const keep = 1;\n-const old_val = 2;\n" ++
            "+const new_val = 3;\n+const extra = 4;\n",
        .add = 2,
        .del = 1,
    }}, "", "");
    screen.view.pick = .all;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 400 }, 1));
    defer t.deinit();

    _ = try t.settle(ctx, &screen);
    // Select the first added/removed rows in file 0.
    screen.view.body.selection = .{
        .file = 0,
        .anchor = .{ .row = 1, .byte = 0 },
        .end = .{ .row = 2, .byte = 0 },
        .lines = true,
        .dragging = false,
    };
    ctx.refresh(@src());
    _ = try t.settle(ctx, &screen);
    try testing.expect(ctx.find_tag("diff_selection_copy") != null);

    try t.click_tag(ctx, "diff_selection_copy");
    _ = try t.settle(ctx, &screen);
    try testing.expect(!screen.view.body.wants_copy);
    try testing.expect(std.mem.find(u8, t.clipboard_text(), "old_val") != null or
        std.mem.find(u8, t.clipboard_text(), "new_val") != null);
}
