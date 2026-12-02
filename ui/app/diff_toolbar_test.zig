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
