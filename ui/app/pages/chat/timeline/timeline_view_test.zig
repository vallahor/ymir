//! The timeline view's cache: a frame at `ROWS_BIG` rows costs the rows in view (counted in
//! rows, not in time), and the cache after a run of changes equals a fresh layout.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const timeline_view = @import("timeline_view.zig");
const timeline_selection = @import("timeline_selection.zig");
const turn_fold = @import("turn_fold.zig");
const ImagePipeline = @import("../../../services/ImagePipeline.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const Timeline = ymir_client.timeline.Timeline;
const gpa = testing.allocator;

/// The rows of the big timeline.
const ROWS_BIG: u32 = 2_000;

/// Loads `rows` items: a user message, an agent message with markdown, a tool call with output
/// and a command, in turn.
fn load_big(timeline: *Timeline, arena: std.mem.Allocator, rows: u32) !void {
    var json: std.Io.Writer.Allocating = .init(arena);
    const out = &json.writer;
    try out.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
    );
    for (0..rows) |index| {
        if (index > 0) try out.writeByte(',');
        switch (index % 4) {
            0 => try out.print(
                \\{{"id":"i_{d}","kind":"user_message","status":"completed","data":{{"text":"Question {d}: why does the long line wrap at the edge of the pane?"}}}}
            , .{ index, index }),
            1 => try out.print(
                \\{{"id":"i_{d}","kind":"agent_message","status":"completed","data":{{"text":"# Answer {d}\nThe view gives each line one row, so a **long** line wraps.\n- one item\n- `code` item"}}}}
            , .{ index, index }),
            2 => try out.print(
                \\{{"id":"i_{d}","kind":"tool_call","status":"completed","data":{{"tool":"read","args":{{"path":"f{d}.zig"}},"output":"line one\nline two"}}}}
            , .{ index, index }),
            else => try out.print(
                \\{{"id":"i_{d}","kind":"command","status":"completed","data":{{"command":"ls {d}","output":"a\nb","exit":0}}}}
            , .{ index, index }),
        }
    }
    try out.writeAll("]}");
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot =
        try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json.written(), options);
    try timeline.load(arena, snapshot);
}

const Probe = struct {
    view: *timeline_view.View,
    timeline: *const Timeline,
    lines: u16,
    spacing: @import("../../../layouts/shell/spacing.zig") = .{},

    pub fn run(probe: Probe, ctx: *Context) !void {
        try timeline_view.draw(probe.view, gpa, probe.timeline, ctx, .{
            .lines = probe.lines,
            .spacing = probe.spacing,
            .focused = true,
            .open = true,
            .width = if (ctx.metrics.unit == .pixel) ctx.metrics.size.width else 80,
        });
    }
};

fn apply(timeline: *Timeline, arena: std.mem.Allocator, json: []const u8) !void {
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const event = try std.json.parseFromSliceLeaky(wire.Event, arena, json, options);
    try testing.expectEqual(.applied, try timeline.apply(arena, event));
}

/// One frame of `probe`.
fn frame(t: *Testing, ctx: *Context, probe: Probe) !void {
    _ = try titan.renderer.run_frame(ctx, t, probe);
}

test "timeline_view: a frame at ROWS_BIG rows lays out the changed rows and draws the rows in view" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena, ROWS_BIG);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 40));
    defer t.deinit();
    const visible: u16 = 38;
    // A row shows at least one line: the rows in view are at most the lines in view.
    const drawn_max: u32 = visible;
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = visible };

    // The first frame lays out every row once.
    try frame(&t, ctx, probe);
    try testing.expectEqual(ROWS_BIG, view.stats.rows_laid_out);
    try testing.expect(view.stats.rows_drawn <= drawn_max);
    // The view follows the end: the last row's line is the last line in view.
    try testing.expect(std.mem.find(u8, t.recorded(), "ls 1999") != null);

    // A frame with no change checks no row and draws only the rows in view.
    try frame(&t, ctx, probe);
    try testing.expectEqual(0, view.stats.rows_checked);
    try testing.expectEqual(0, view.stats.rows_laid_out);
    try testing.expect(view.stats.rows_drawn > 0);
    try testing.expect(view.stats.rows_drawn <= drawn_max);

    // The cursor at the first row: the view scrolls to the top, and draws its rows only.
    view.cursor = 0;
    try frame(&t, ctx, probe);
    try testing.expectEqual(0, view.stats.rows_checked);
    try testing.expect(view.stats.rows_drawn <= drawn_max);
    try testing.expect(std.mem.find(u8, t.recorded(), "Question 0:") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "ls 1999") == null);

    // A streamed delta of a reply in the middle lays out that row only.
    try apply(&timeline, arena, "{\"session\":\"s\",\"type\":\"item.delta\",\"data\":" ++
        "{\"item\":\"i_997\",\"field\":\"text\",\"offset\":0,\"text\":\"Streamed\"}}");
    try frame(&t, ctx, probe);
    try testing.expectEqual(1, view.stats.rows_checked);
    try testing.expectEqual(1, view.stats.rows_laid_out);
    const streamed = view.row_lines(997)[1];
    const body = timeline.row(997).body[streamed.start..][0..streamed.len];
    try testing.expectEqualStrings("Streamed", body[streamed.piece_start..streamed.piece_end]);

    // A new row at the end lays out that row only; the view follows the end again.
    try apply(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"i_new","kind":"agent_message","status":"running","data":{"text":"The newest reply"}}}
    );
    view.cursor = null;
    try frame(&t, ctx, probe);
    try testing.expectEqual(1, view.stats.rows_laid_out);
    try testing.expect(view.stats.rows_drawn <= drawn_max);
    try testing.expect(std.mem.find(u8, t.recorded(), "The newest reply") != null);

    // Enter on a tool row opens it: the check runs from that row, and only it lays out again.
    view.cursor = 2;
    view.key(&timeline, .enter); // Expand the group, then open the tool output.
    try frame(&t, ctx, probe);
    view.key(&timeline, .enter);
    try frame(&t, ctx, probe);
    try testing.expectEqual(1, view.stats.rows_laid_out);
    // no reference test: the row, its two output lines and the bar under them
    // (app_tools.odin:886 tool_out_bar); `git grep -n ROWS_BIG a0301b53d` (none)
    try testing.expectEqual(4, view.row_lines(2).len);
    try testing.expect(std.mem.find(u8, t.recorded(), "line two") != null);
}

test "timeline spacing: edit the drawn footer without changing the bubble or its wrap" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena.allocator(), 4);
    var view: timeline_view.View = .{ .cursor = 0 };
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    const metrics: titan.metrics.Metrics = .pixels(.{ .width = 320, .height = 480 }, 1);
    var t: Testing = .init(gpa, metrics);
    defer t.deinit();
    var probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 24 };

    const original = try titan.renderer.run_frame(ctx, &t, probe);
    const bubble = ctx.box_of(ctx.find_tag("user_bubble").?).?;
    const reply = try label_box(&original, "Answer 1");
    const gap = reply.y - (bubble.y + bubble.height);
    const lines = view.line_count();
    try testing.expect(view.row_lines(0).len > 1);
    try testing.expectApproxEqAbs(metrics.chat.action_line + metrics.chat.footer, gap, 0.01);

    probe.spacing.footer = 0;
    const edited = try titan.renderer.run_frame(ctx, &t, probe);
    const smaller_gap = (try label_box(&edited, "Answer 1")).y - (bubble.y + bubble.height);
    try testing.expectApproxEqAbs(metrics.chat.action_line, smaller_gap, 0.01);
    try testing.expectEqual(bubble, ctx.box_of(ctx.find_tag("user_bubble").?).?);
    try testing.expectEqual(lines, view.line_count());
    try testing.expectEqual(0, view.stats.rows_laid_out);

    probe.spacing = .{};
    const restored = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expectEqual(reply, try label_box(&restored, "Answer 1"));
}

/// The JSON of user messages `first` to `end` - 1, each "Question N".
fn questions(out: *std.Io.Writer, first: u32, end: u32) !void {
    for (first..end) |index| {
        if (index > first) try out.writeByte(',');
        try out.print(
            \\{{"id":"i_{d}","kind":"user_message","status":"completed",
            \\ "data":{{"text":"Question {d}"}}}}
        , .{ index, index });
    }
}

// no reference test: git grep -n "history_cursor" a0301b53d -- src/gui (the reference reads
// the whole history at once, app_hist.odin:14)
test "timeline_view: the list asks for older items at its top and keeps its top row after them" {
    try older_at_top(.cells(80, 24));
    try older_at_top(.pixels(.{ .width = 640, .height = 480 }, 1));
}

fn older_at_top(size: titan.Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    var json: std.Io.Writer.Allocating = .init(arena);
    try json.writer.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
    );
    try questions(&json.writer, 100, 140);
    try json.writer.writeAll(
        \\],"history_cursor":"100"}
    );
    const snapshot =
        try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json.written(), options);
    try timeline.load(arena, snapshot);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, size);
    defer t.deinit();
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 20 };

    // At the end the list does not ask.
    try frame(&t, ctx, probe);
    try testing.expect(!view.older_wanted);
    try testing.expect(std.mem.find(u8, t.recorded(), "Question 139") != null);

    // The wheel brings the first line into view: the list asks once.
    const position = try Testing.center_of(ctx, "timeline");
    try t.push(.{ .wheel = .{ .position = position, .delta = .{ .x = 0, .y = -1000 } } });
    try frame(&t, ctx, probe);
    try testing.expectEqual(0, view.last_first);
    try testing.expect(view.older_wanted);
    view.older_wanted = false;
    try frame(&t, ctx, probe);
    try testing.expect(!view.older_wanted);

    // The page goes above: the row at the top stays at the top, and the list does not ask.
    json.clearRetainingCapacity();
    try json.writer.writeAll(
        \\{"items":[
    );
    try questions(&json.writer, 60, 100);
    try json.writer.writeAll(
        \\],"next":"60"}
    );
    const page =
        try std.json.parseFromSliceLeaky(wire.ItemsResult, arena, json.written(), options);
    const added = try timeline.prepend(arena, page);
    try testing.expectEqual(40, added);
    try view.prepend_rows(gpa, added);
    try frame(&t, ctx, probe);

    try testing.expectEqual(added, view.line_at(view.last_first).row);
    try testing.expect(std.mem.find(u8, t.recorded(), "Question 100") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Question 99\"") == null);
    try testing.expect(!view.older_wanted);

    // Back at the top, the list asks for the next page.
    try t.push(.{ .wheel = .{ .position = position, .delta = .{ .x = 0, .y = -1000 } } });
    try frame(&t, ctx, probe);
    try testing.expectEqual(0, view.last_first);
    try testing.expect(view.older_wanted);
}

test "timeline spacing: update the measured offset without moving a wheeled viewport" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena.allocator(), 20);
    var view: timeline_view.View = .{ .cursor = 0 };
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 320, .height = 320 }, 1));
    defer t.deinit();
    var probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 12 };
    try frame(&t, ctx, probe);
    const position = try Testing.center_of(ctx, "timeline");
    try t.push(.{ .wheel = .{ .position = position, .delta = .{ .x = 0, .y = 16 } } });
    const scrolled = try titan.renderer.run_frame(ctx, &t, probe);
    const original = scrolled.scroll_hints.first() orelse return error.MissingScrollHint;
    const first = view.last_first;
    var footers: f32 = 0;
    for (0..timeline.row_count()) |row| {
        if (view.line_starts.items[row + 1] > first) break;
        if (timeline.row(@intCast(row)).kind == .user_message) footers += 1;
    }
    try testing.expect(footers > 0);

    probe.spacing.footer = 26;
    const edited = try titan.renderer.run_frame(ctx, &t, probe);
    const changed = edited.scroll_hints.first() orelse return error.MissingScrollHint;
    try testing.expectEqual(first, view.last_first);
    try testing.expectEqual(original.box, changed.box);
    try testing.expectApproxEqAbs(original.offset_y + footers * 12, changed.offset_y, 0.01);
}

test "timeline spacing: terminal geometry ignores the inventory" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena.allocator(), 8);
    var view: timeline_view.View = .{ .cursor = 0 };
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 40));
    defer t.deinit();
    var probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 38 };
    try frame(&t, ctx, probe);
    const original = try gpa.dupe(u8, t.recorded());
    defer gpa.free(original);

    probe.spacing = .{ .scale = 180, .message = 0, .footer = 0, .reply = 22 };
    try frame(&t, ctx, probe);
    try testing.expectEqualStrings(original, t.recorded());
    try testing.expectEqual(0, view.stats.rows_laid_out);
}

/// The lines of every row of `incremental` equal the lines of a fresh view of the timeline.
fn expect_fresh_equal(
    incremental: *const timeline_view.View,
    timeline: *const Timeline,
    layout: timeline_view.Layout,
) !void {
    var fresh: timeline_view.View = .{};
    defer fresh.deinit(gpa);
    var open_it = incremental.open.iterator(.{});
    while (open_it.next()) |open_row| fresh.set_open(@intCast(open_row), true);
    fresh.calls_open = incremental.calls_open;
    try fresh.build(gpa, timeline, layout);
    try testing.expectEqual(fresh.line_count(), incremental.line_count());
    for (0..timeline.row_count()) |row_usize| {
        const row: u32 = @intCast(row_usize);
        const want = fresh.row_lines(row);
        const have = incremental.row_lines(row);
        try testing.expectEqual(want.len, have.len);
        for (want, have) |want_line, have_line| {
            try testing.expect(std.meta.eql(want_line, have_line));
        }
    }
}

/// The folds and the line starts of `incremental` equal those of a fresh view.
fn expect_folds_fresh(
    incremental: *const timeline_view.View,
    timeline: *const Timeline,
    layout: timeline_view.Layout,
) !void {
    var fresh: timeline_view.View = .{};
    defer fresh.deinit(gpa);
    try fresh.build(gpa, timeline, layout);
    try testing.expectEqualSlices(turn_fold.Fold, fresh.folds.items, incremental.folds.items);
    try testing.expectEqualSlices(u32, fresh.line_starts.items, incremental.line_starts.items);
}

// reference: src/virtual_list/virtual_list.odin:11-12 (a lazy list measures the items it
// shows and settles the rest over later frames)
test "timeline_view: an open lays out the rows in view first and settles the rest later" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena, ROWS_BIG);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 40));
    defer t.deinit();
    const visible: u16 = 38;

    // The reference: a view whose first build lays out every row.
    var full: timeline_view.View = .{ .vbar_redo_pending = true };
    defer full.deinit(gpa);
    try frame(&t, ctx, .{ .view = &full, .timeline = &timeline, .lines = visible });
    try testing.expectEqual(ROWS_BIG, full.stats.rows_laid_out);
    try frame(&t, ctx, .{ .view = &full, .timeline = &timeline, .lines = visible });
    const want = try gpa.dupe(u8, t.recorded());
    defer gpa.free(want);

    // A clock that steps 50 us a read: the fill budget ends after 80 reads.
    var clock_ns: u64 = 0;
    var view: timeline_view.View = .{
        .fill_clock = step_clock,
        .fill_clock_ctx = &clock_ns,
    };
    defer view.deinit(gpa);
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = visible };
    try frame(&t, ctx, probe);
    try testing.expect(view.stats.rows_laid_out < ROWS_BIG / 4);
    try testing.expect(view.has_stale_width());
    try testing.expect(std.mem.find(u8, t.recorded(), "ls 1999") != null);
    for (0..ROWS_BIG) |_| {
        if (!view.has_stale_width()) break;
        try frame(&t, ctx, probe);
    } else return error.NotSettled;
    try frame(&t, ctx, probe);
    try testing.expectEqualStrings(want, t.recorded());
    try testing.expectEqual(full.line_count(), view.line_count());
    for (0..timeline.row_count()) |row_usize| {
        const row: u32 = @intCast(row_usize);
        const want_lines = full.row_lines(row);
        const have_lines = view.row_lines(row);
        try testing.expectEqual(want_lines.len, have_lines.len);
        for (want_lines, have_lines) |want_line, have_line| {
            try testing.expect(std.meta.eql(want_line, have_line));
        }
    }
}

fn step_clock(state: ?*anyopaque) u64 {
    const clock_ns: *u64 = @ptrCast(@alignCast(state.?));
    clock_ns.* += 50 * std.time.ns_per_us;
    return clock_ns.*;
}

fn count_kind(view: *const timeline_view.View, row: u32, kind: timeline_view.LineKind) u32 {
    var count: u32 = 0;
    for (view.row_lines(row)) |line| count += @intFromBool(line.kind == kind);
    return count;
}

/// A cell measure whose width a test scales; a new scale comes with a new generation, as from a
/// renderer whose density or font changed.
const ScaledMeasure = struct {
    factor: f32 = 1,
    generation: u32 = 0,

    pub fn measure_text(
        measure: *ScaledMeasure,
        _: titan.metrics.TextRole,
        text: []const u8,
    ) titan.metrics.Size {
        const count: f32 = @floatFromInt(std.unicode.utf8CountCodepoints(text) catch text.len);
        return .{ .width = count * measure.factor, .height = 1 };
    }

    pub fn measure_generation(measure: *const ScaledMeasure) u32 {
        return measure.generation;
    }
};

test "timeline_view: a new measure generation at the same width lays out every row again" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"one two"}},
        \\ {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"one two three four"}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var measure: ScaledMeasure = .{};
    const narrow: timeline_view.Layout = .{ .measure = .of(&measure), .width = 20, .user_mark = 2 };
    try view.build(gpa, &timeline, narrow);
    try testing.expectEqual(2, view.stats.rows_laid_out);
    const lines_before = view.row_lines(1).len;
    // The same measure and width: no row lays out again.
    try view.build(gpa, &timeline, narrow);
    try testing.expectEqual(0, view.stats.rows_laid_out);

    // The same width, but each text measures twice as wide: every row wraps again.
    measure.factor = 2;
    measure.generation = 1;
    const wide: timeline_view.Layout = .{ .measure = .of(&measure), .width = 20, .user_mark = 2 };
    try view.build(gpa, &timeline, wide);
    try testing.expectEqual(2, view.stats.rows_laid_out);
    try testing.expect(view.row_lines(1).len > lines_before);
    try expect_fresh_equal(&view, &timeline, wide);
    try view.build(gpa, &timeline, wide);
    try testing.expectEqual(0, view.stats.rows_laid_out);
}

test "timeline_view: a new user mark width at the same width and measure wraps the rows again" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"one two three"}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var measure: ScaledMeasure = .{};
    // 13 cells of text in 15 less the mark: one line with a mark of 2, two with a mark of 4.
    const narrow_mark: timeline_view.Layout = .{
        .measure = .of(&measure),
        .width = 15,
        .user_mark = 2,
    };
    try view.build(gpa, &timeline, narrow_mark);
    try testing.expectEqual(1, view.row_lines(0).len);
    const wide_mark: timeline_view.Layout = .{
        .measure = .of(&measure),
        .width = 15,
        .user_mark = 4,
    };
    try view.build(gpa, &timeline, wide_mark);
    try testing.expectEqual(1, view.stats.rows_laid_out);
    try testing.expectEqual(2, view.row_lines(0).len);
    try expect_fresh_equal(&view, &timeline, wide_mark);
    try view.build(gpa, &timeline, wide_mark);
    try testing.expectEqual(0, view.stats.rows_laid_out);
}

test "timeline_view: new rows fold again from the turn of the first changed row" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\ {"id":"u_1","kind":"user_message","status":"completed","data":{"text":"one"}},
        \\ {"id":"t_1","kind":"tool_call","status":"completed",
        \\  "data":{"tool":"bash","args":{"command":"ls"},"output":"a"}},
        \\ {"id":"a_1","kind":"agent_message","status":"completed","data":{"text":"done"}},
        \\ {"id":"u_2","kind":"user_message","status":"completed","data":{"text":"two"}},
        \\ {"id":"a_2","kind":"agent_message","status":"completed","data":{"text":"done two"}},
        \\ {"id":"u_3","kind":"user_message","status":"completed","data":{"text":"three"}},
        \\ {"id":"t_3","kind":"tool_call","status":"running",
        \\  "data":{"tool":"bash","args":{"command":"ls"}}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    const layout: timeline_view.Layout = .{ .measure = .of(&t), .width = 40, .user_mark = 2 };
    try view.build(gpa, &timeline, layout);
    try testing.expect(view.folds.items[1].hidden);
    try expect_folds_fresh(&view, &timeline, layout);

    // The tool of the first turn fails with no new row; a later new row folds it again.
    try apply(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"t_1","kind":"tool_call",
        \\ "status":"failed","data":{"tool":"bash","args":{"command":"ls"},"output":"a"}}}
    );
    try view.build(gpa, &timeline, layout);
    try apply(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.started","data":{"id":"a_3",
        \\ "kind":"agent_message","status":"running","data":{"text":"on it"}}}
    );
    try view.build(gpa, &timeline, layout);
    try testing.expect(!view.folds.items[1].hidden);
    try expect_folds_fresh(&view, &timeline, layout);

    // A new row in the live turn only.
    try apply(&timeline, arena,
        \\{"seq":4,"session":"s","type":"item.started","data":{"id":"t_4","kind":"tool_call",
        \\ "status":"running","data":{"tool":"bash","args":{"command":"pwd"}}}}
    );
    try view.build(gpa, &timeline, layout);
    try expect_folds_fresh(&view, &timeline, layout);
}

// no reference test: git grep -n PatchStarts a0301b53d -- 'src/*_test.odin'
test "timeline_view: the cache after deltas, new rows, Enter and a parent's patch equals a fresh layout" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Change a.zig"}},
        \\ {"id":"i_2","kind":"tool_call","status":"running","data":{"tool":"codemode","args":{"code":"edit(a)"},"x-ymir/call_id":"c_1"}},
        \\ {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\  "args":{"path":"a.zig","old":"one","new":"two"},
        \\  "output":"Edited a.zig","parent":"i_2","x-ymir/call_id":"c_1/1"}},
        \\ {"id":"i_4","kind":"agent_message","status":"running","data":{"text":"one two three"}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    const layout: timeline_view.Layout = .{ .measure = .of(&t), .width = 9, .user_mark = 2 };
    // The nested edit shows its own diff in the open list: its parent has no patch yet.
    view.set_open(1, true);
    view.calls_open.set(1);
    try view.build(gpa, &timeline, layout);
    try expect_fresh_equal(&view, &timeline, layout);
    try testing.expect(count_kind(&view, 2, .diff_add) > 0);

    // A streamed delta of the last row: it wraps again in its own place.
    try apply(&timeline, arena,
        \\{"session":"s","type":"item.delta","data":{"item":"i_4","field":"text","offset":13,"text":" four five"}}
    );
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(1, view.stats.rows_laid_out);
    try testing.expectEqual(0, view.stale);
    try expect_fresh_equal(&view, &timeline, layout);

    // Enter opens the nested edit: its output shows.
    view.set_open(2, true);
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(1, view.stats.rows_laid_out);
    try testing.expectEqual(1, count_kind(&view, 2, .output));
    try expect_fresh_equal(&view, &timeline, layout);

    // The script ends with a patch: the nested edit shows no diff of its own now, though it
    // did not change.
    try apply(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"codemode","args":{"code":"edit(a)"},
        \\ "output":"done","x-ymir/call_id":"c_1","result":{"nestedCalls":{"calls":[
        \\  {"id":"c_1/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},
        \\   "details":{"patch":"@@ -1 +1 @@\n-one\n+two\n"}}],"complete":true,"omitted":0}}}}}
    );
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(2, view.stats.rows_laid_out);
    try testing.expectEqual(0, count_kind(&view, 2, .diff_add));
    try expect_fresh_equal(&view, &timeline, layout);

    // A new row, and a change of an early row.
    try apply(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.started","data":{"id":"i_5","kind":"agent_message","status":"running","data":{"text":"next"}}}
    );
    try apply(&timeline, arena,
        \\{"seq":4,"session":"s","type":"item.completed","data":{"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Change a.zig and b.zig now"}}}
    );
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(2, view.stats.rows_laid_out);
    try expect_fresh_equal(&view, &timeline, layout);

    // More changes than the change log keeps: every row checks its cache.
    for (0..ymir_client.timeline.CHANGES_MAX + 1) |index| {
        var buffer: [256]u8 = undefined;
        const event = try std.mem.print(&buffer,
            \\{{"session":"s","type":"item.delta","data":{{"item":"i_{d}","field":"text","offset":0,"text":"x"}}}}
        , .{4 + index % 2});
        try apply(&timeline, arena, event);
    }
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(timeline.row_count(), view.stats.rows_checked);
    try testing.expectEqual(2, view.stats.rows_laid_out);
    try expect_fresh_equal(&view, &timeline, layout);
}

// regression: panic "index out of bounds: index 88, len 86" in lay_out (2026-12-23).
test "timeline_view: a row with no lines lays out after the row before it got shorter" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"user_message","status":"completed",
        \\  "data":{"text":"one two three four"}},
        \\ {"id":"i_2","kind":"agent_message","status":"running","data":{"text":""}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    const layout: timeline_view.Layout = .{ .measure = .of(&t), .width = 9, .user_mark = 2 };
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(0, view.rows.items[1].count);
    const lines_before = view.cached.items.len;

    try apply(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"i_1",
        \\ "kind":"user_message","status":"completed","data":{"text":"one"}}}
    );
    try view.build(gpa, &timeline, layout);
    try testing.expect(view.cached.items.len < lines_before);
    try apply(&timeline, arena,
        \\{"session":"s","type":"item.delta",
        \\ "data":{"item":"i_2","field":"text","offset":0,"text":"next"}}
    );
    try view.build(gpa, &timeline, layout);
    try testing.expect(view.rows.items[1].count > 0);
    try expect_fresh_equal(&view, &timeline, layout);
}

// no reference test: the backend MCP route has no reference (port parity ended 2026-12-03).
// The item is the one the runner stores for the server test "backend_integration: a codemode
// edit over MCP keeps the nested patch in its tool end": a script on the backend route has
// no nested tool items, so its card draws the diff from `result.nestedCalls` alone.
test "timeline_view: a backend script item without nested items draws its edit's diff rows" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\  "args":{"code":"edit{path='owned.txt', old='old', new='new'}"},
        \\  "output":"product-summary","x-ymir/call_id":"call-1","result":{"ms":3,
        \\  "nestedCalls":{"calls":[{"arguments":{"path":"owned.txt"},
        \\  "details":{"patch":"@@ -1,1 +1,1 @@\n-old\n+new\n"},
        \\  "id":"call-1/1","name":"edit","status":"ok"}],"complete":true,"omitted":0}}}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    try timeline.load(arena, try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options));
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var t: Testing = .init(gpa, .cells(80, 24));
    defer t.deinit();
    const layout: timeline_view.Layout = .{ .measure = .of(&t), .width = 60, .user_mark = 2 };
    try view.build(gpa, &timeline, layout);
    try testing.expectEqual(1, count_kind(&view, 0, .diff_remove));
    try testing.expectEqual(1, count_kind(&view, 0, .diff_add));
}
const MarkdownFrame = struct {
    arena: std.heap.ArenaAllocator = .init(gpa),
    timeline: Timeline = .init(gpa),
    view: timeline_view.View = .{},
    changes: @import("../../diff/diff_view.zig").DiffView = .{ .gpa = gpa },
    renderer: Testing = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, 1)),
    ctx: *Context,
    queued: u32 = 0,
    focused: bool = false,
    lines: u16 = 24,
    column_width: f32 = 736,
    /// The time zone offset of the drawn times; null: the local one.
    tz_offset_s: ?i64 = null,
    /// The timeline selection takes the pointer before the draw, as in the app's frame.
    select: bool = false,
    /// The image loader of the frame, given to the draw when `show_images`.
    images: ImagePipeline = .empty,
    show_images: bool = false,
    images_folded: bool = false,
    paths: ?*@import("../../../state/PathCache.zig") = null,
    session: ?[]const u8 = null,
    /// `DrawOptions.live`: the session runs though its timeline may name no running turn.
    live: bool = false,
    wrap_lines: bool = false,
    subagents: []const timeline_view.SubagentRef = &.{},

    fn init(body: []const u8) !MarkdownFrame {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        errdefer f.deinit();
        const arena = f.arena.allocator();
        const json = try arena.print(
            "{{\"snapshot_seq\":1," ++
                "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
                "\"items\":[{{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":{f}}}}}]}}",
            .{std.json.fmt(body, .{})},
        );
        try f.load(json);
        return f;
    }

    /// A frame of one tool call: `fields` are the JSON fields of its data after `tool`.
    fn init_tool(tool: []const u8, fields: []const u8, status: []const u8) !MarkdownFrame {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        errdefer f.deinit();
        const json = try f.arena.allocator().print(
            "{{\"snapshot_seq\":1," ++
                "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
                "\"items\":[{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"{s}\"," ++
                "\"data\":{{\"tool\":\"{s}\",{s}}}}}]}}",
            .{ status, tool, fields },
        );
        try f.load(json);
        return f;
    }

    fn load(f: *MarkdownFrame, json: []const u8) !void {
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, .{
            .ignore_unknown_fields = true,
        });
        try f.timeline.load(arena, snapshot);
    }

    fn deinit(f: *MarkdownFrame) void {
        f.renderer.deinit();
        f.ctx.destroy(gpa);
        f.view.deinit(gpa);
        f.changes.clear();
        f.timeline.deinit();
        f.images.deinit(gpa);
        f.arena.deinit();
    }

    pub fn run(f: *MarkdownFrame, ctx: *Context) !void {
        if (f.select and !f.view.ctx_menu.open) try f.view.selection.input(
            ctx,
            f.view.selection_sources(&f.timeline),
            f.view.last_list,
            &f.view.cursor,
            &f.view.cursor_pointed,
            true,
        );
        try timeline_view.draw(&f.view, gpa, &f.timeline, ctx, .{
            .lines = f.lines,
            .diff = &f.changes,
            .open = true,
            .focused = f.focused,
            .width = ctx.metrics.size.width,
            .column_width = f.column_width,
            .queued = f.queued,
            .tz_offset_s = f.tz_offset_s,
            .images = if (f.show_images) &f.images else null,
            .images_folded = f.images_folded,
            .paths = f.paths,
            .session = f.session,
            .live = f.live,
            .wrap_lines = f.wrap_lines,
            .subagents = f.subagents,
        });
    }

    fn frame(f: *MarkdownFrame) !titan.Frame {
        return titan.renderer.run_frame(f.ctx, &f.renderer, f);
    }

    fn record(f: *MarkdownFrame) ![]const u8 {
        _ = try titan.renderer.run_frame(f.ctx, &f.renderer, f);
        return f.renderer.recorded();
    }
};

test "markdown: paint a rule between paragraphs but not inside a fence" {
    var f = try MarkdownFrame.init("before\n- - -\nafter\n--\n```\n___\n```");
    defer f.deinit();
    const output = try f.record();
    const before = std.mem.find(u8, output, "\"before\"") orelse return error.MissingParagraph;
    const after = std.mem.find(u8, output, "\"after\"") orelse return error.MissingParagraph;
    try testing.expect(before < after);
    const between = output[before..after];
    try testing.expect(std.mem.find(u8, between, "border ") != null);
    try testing.expect(std.mem.find(u8, between, "592x1 ") != null);
    try testing.expect(std.mem.find(u8, between, "width=0,0,1,0") != null);
    try testing.expect(std.mem.find(u8, output, "\"- - -\"") == null);
    try testing.expect(std.mem.find(u8, output, "\"--\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"___\"") != null);
}
test "markdown: a known fence has its file icon and an unknown fence keeps its language" {
    var f = try MarkdownFrame.init("```TS\nfirst\n```\n```novel\nsecond\n```\n```\nthird\n```");
    defer f.deinit();
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    var icons: u32 = 0;
    for (result.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = result.user_data(cmd) orelse continue;
        if (data.file_icon) |icon| {
            try testing.expectEqual(.typescript, icon);
            try testing.expectEqual(.file, data.icon);
            try testing.expect(cmd.box.width > 0 and cmd.box.height > 0);
            icons += 1;
        }
    }
    try testing.expectEqual(1, icons);
    const output = f.renderer.recorded();
    // Enhanced Code Blocks display both file icon and language label plus line numbers.
    try testing.expect(std.mem.find(u8, output, "\"TS\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"1\"") != null);
    for ([_][]const u8{ "first", "novel", "second", "third" }) |shown| {
        try testing.expect(std.mem.find(u8, output, shown) != null);
    }
}

test "markdown: copy the fence source and show a timed check for that fence" {
    const source = "\tfirst\r\n  second";
    var f = try MarkdownFrame.init("```zig\r\n" ++ source ++ "\r\n```\nafter");
    defer f.deinit();
    _ = try f.record();
    try testing.expect(f.ctx.find_tag("copy_fence") == null);
    try f.renderer.move_to(f.ctx, "markdown_fence");
    const hovered = try f.record();
    try testing.expect(std.mem.find(u8, hovered, "icon=copy") != null);
    try testing.expectEqualStrings("", f.renderer.clipboard_text());
    const point = try Testing.center_of(f.ctx, "copy_fence");
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    _ = try f.record();
    try testing.expectEqualStrings("", f.renderer.clipboard_text());
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    const clicked_at = f.renderer.clock_ms;
    _ = try f.record();
    try testing.expectEqualStrings(source, f.renderer.clipboard_text());
    const copied = try f.record();
    try testing.expect(std.mem.find(u8, copied, "icon=check") != null);
    try testing.expect(std.mem.find(u8, copied, "\"Copied\"") != null);
    try testing.expect(std.mem.find(u8, copied, "\"after\"") != null);
    const deadline = f.ctx.wake_at_ms orelse return error.MissingCopyDeadline;
    try testing.expectEqual(clicked_at + titan.Clipboard.FEEDBACK_MS, deadline);
    f.renderer.clock_ms = deadline;
    const expired = try f.record();
    try testing.expect(std.mem.find(u8, expired, "icon=check") == null);
    try testing.expect(std.mem.find(u8, expired, "\"Copied\"") == null);
    try testing.expect(std.mem.find(u8, expired, "icon=copy") != null);
    // reference: src/gui/app_queue.odin:554-570 (ghost_button: the button takes the click; no row
    // and no text gets selected)
    try testing.expectEqual(null, f.view.cursor);
}

// reference: src/gui/app_tools.odin:458-462 and 249-257
// (the tool's own icon in the danger color: codemode's is Zap, app_tools.odin:154-155) and
// app_tools.odin:527-530 (an X in danger at the right of a failed row)
test "tool card: a failed row keeps its tool icon in red and shows an X at the right" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local script=[=[\\nx\"},\"error\":\"syntax error\"",
        "failed",
    );
    defer f.deinit();
    try open_group(&f);
    const closed = try f.record();
    try testing.expect(std.mem.find(u8, closed, "icon=circle_x") == null);
    try testing.expect(std.mem.find(u8, closed, "color=danger") != null and
        std.mem.find(u8, closed, "icon=circle_dot") != null);
    try testing.expect(std.mem.find(u8, closed, "color=danger \"✕ failed\"") != null);
    const result = try f.frame();
    const x = try label_box(&result, "✕ failed");
    try testing.expect(x.x > (try label_box(&result, "local script=[=[")).x);
}

// reference: src/gui/app_tools.odin:359-371 (tool_verb: a failed edit, write or read says so)
test "tool row: a failed edit, write or read names the failure" {
    const cases = [_]struct { tool: []const u8, verb: []const u8 }{
        .{ .tool = "edit", .verb = "Failed to edit" },
        .{ .tool = "write", .verb = "Failed to write" },
        .{ .tool = "read", .verb = "Failed to read" },
    };
    for (cases) |case| {
        var f = try MarkdownFrame.init_tool(
            case.tool,
            "\"args\":{\"path\":\"src/a.zig\"},\"error\":\"no match\"",
            "failed",
        );
        defer f.deinit();
        const recorded = try f.record();
        const quoted = try f.arena.allocator().print("\"{s}\"", .{case.verb});
        try testing.expect(std.mem.find(u8, recorded, quoted) != null);
        try testing.expect(std.mem.find(u8, recorded, "\"src/a.zig\"") != null);
    }
}

// reference: src/gui/app_tools.odin:483-491 and app_git.odin:351-361 (draw_counts: `+N` in
// the add color, `-M` in the remove color, a zero side left out, only on a row that did not fail)
test "tool row: an edit shows its patch counts at the right" {
    var f = try MarkdownFrame.init_tool(
        "edit",
        "\"args\":{\"path\":\"src/a.zig\"}," ++
            "\"result\":{\"patch\":\"@@ -1,2 +1,3 @@\\n-a\\n+b\\n+c\\n d\\n\"}",
        "completed",
    );
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Edited\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=success \"+2\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"-1\"") != null);
    const result = try f.frame();
    try testing.expect((try label_box(&result, "+2")).x > (try label_box(&result, "src/a.zig")).x);
    try testing.expect((try label_box(&result, "-1")).x > (try label_box(&result, "+2")).x);

    var added = try MarkdownFrame.init_tool(
        "write",
        "\"args\":{\"path\":\"b.zig\"},\"result\":{\"patch\":\"@@ -0,0 +1 @@\\n+x\\n\"}",
        "completed",
    );
    defer added.deinit();
    const only_add = try added.record();
    try testing.expect(std.mem.find(u8, only_add, "color=success \"+1\"") != null);
    try testing.expect(std.mem.find(u8, only_add, "\"-0\"") == null);
}

/// Turn `t1` with status `turn` ("completed", "running"; null: the snapshot names no turn, as
/// the read of a subagent run's folder) that edits each of `paths`.
fn turn_frame(paths: []const []const u8, turn: ?[]const u8) !MarkdownFrame {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    errdefer f.deinit();
    const arena = f.arena.allocator();
    var items: std.ArrayList(u8) = .empty;
    try items.appendSlice(arena, "{\"id\":\"u\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"turn\":\"t1\",\"data\":{\"text\":\"fix\"}}");
    for (paths, 0..) |path, i| {
        try items.print(arena, ",{{\"id\":\"e{d}\",\"kind\":\"tool_call\"," ++
            "\"status\":\"completed\",\"turn\":\"t1\"," ++
            "\"data\":{{\"tool\":\"edit\",\"args\":{{\"path\":\"{s}\"}}," ++
            "\"result\":{{\"patch\":\"@@ -1,2 +1,2 @@\\n-a\\n+b\\n+c\\n\"}}}}}}", .{ i, path });
    }
    try items.appendSlice(arena, ",{\"id\":\"a\",\"kind\":\"agent_message\"," ++
        "\"status\":\"completed\",\"turn\":\"t1\",\"data\":{\"text\":\"Done.\"}}");
    const turn_member = if (turn) |status|
        try arena.print("\"turn\":{{\"id\":\"t1\",\"status\":\"{s}\"}},", .{status})
    else
        "";
    const json = try arena.print(
        "{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "{s}\"items\":[{s}]}}",
        .{ turn_member, items.items },
    );
    try f.load(json);
    f.lines = 40;
    return f;
}

// reference: src/gui/app_turn_card.odin:90-97 (title, counts, Open diff) and 115-122 (rows);
// src/diff/diff.odin:303-311 (folders first; a closed folder hides its children)
test "turn card: a closed turn shows its changed files under one card" {
    var f = try turn_frame(&.{ "src/a.zig", "src/b.zig" }, "completed");
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"2 changed files\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=success \"+4\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"-2\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Open in Diff ↗\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"▾\"") != null);
    // FileSummaryCard shows clickable file rows with basename and dir.
    try testing.expect(std.mem.find(u8, recorded, "\"a.zig\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"b.zig\"") != null);
    const result = try f.frame();
    const title = try label_box(&result, "2 changed files");
    try testing.expect((try label_box(&result, "Open in Diff ↗")).x > title.x);
    try testing.expect((try label_box(&result, "a.zig")).y > title.y);
    try testing.expect(title.y > (try label_box(&result, "Done.")).y);

    // Clicking the card header toggles collapse -> shows compact file chips.
    try click(&f, title.center());
    const collapsed = try f.record();
    try testing.expect(std.mem.find(u8, collapsed, "\"▸\"") != null);
    try click(&f, (try label_box(&try f.frame(), "2 changed files")).center());
    const reopened = try f.record();
    try testing.expect(std.mem.find(u8, reopened, "\"▾\"") != null);

    // Clicking a file row requests that file in the turn diff.
    try click(&f, try label_center(&try f.frame(), "b.zig"));
    const file_req = f.view.take_open_diff() orelse return error.NoOpenDiff;
    try testing.expectEqual(1, file_req.turn);
    try testing.expectEqualStrings("src/b.zig", file_req.path);

    // Open in Diff ↗ names the turn and no file.
    try click(&f, try label_center(&try f.frame(), "Open in Diff ↗"));
    const request = f.view.take_open_diff() orelse return error.NoOpenDiff;
    try testing.expectEqual(1, request.turn);
    try testing.expectEqualStrings("", request.path);
}

// reference: src/gui/app_tools.odin:483-491 (the counts of an edit row and their tip) and
// src/i18n/i18n.odin:1535 (tool_count_tip)
test "turn card: the counts of an edit row have the tool count tip" {
    var f = try turn_frame(&.{"a.zig"}, "completed");
    defer f.deinit();
    f.view.turn_folds_open.set(1);
    _ = try f.record();
    _ = try tip_of(&f, "tool_counts");
    var joined: std.Io.Writer.Allocating = .init(gpa);
    defer joined.deinit();
    for (f.ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        if (joined.written().len > 0) try joined.writer.writeByte(' ');
        try joined.writer.writeAll(f.ctx.event_text(cmd.kind.text.text));
    }
    try testing.expectEqualStrings("This tool’s recorded patch only. Repeated edits count " ++
        "again in transcript totals. Git worktree totals are net changes.", joined.written());
}

test "turn card: edit row counts align with card row counts and stay still on hover" {
    var f = try turn_frame(&.{ "src/a.zig", "src/b.zig" }, "completed");
    defer f.deinit();
    f.view.turn_folds_open.set(1);
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 800, .height = 900 }, 1));
    f.lines = 60;
    const result = try f.frame();
    const edit_add = try label_box(&result, "+2");
    const edit_del = try label_box(&result, "-1");
    var card_add: ?titan.metrics.Rect = null;
    var card_del: ?titan.metrics.Rect = null;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        const label = result.bytes(cmd.kind.text.text);
        if (std.mem.eql(u8, label, "+4")) card_add = cmd.box;
        if (std.mem.eql(u8, label, "-2")) card_del = cmd.box;
    }
    try testing.expect(card_add != null);
    try testing.expect(card_del != null);
    try testing.expect(card_del.?.x > card_add.?.x);
    try testing.expect(edit_del.x > edit_add.x);
    // Hovering the edit row must not shift the counter column when the chevron appears.
    try f.renderer.script.push(.{ .motion = .{ .position = edit_add.center() } });
    const hot_frame = try f.frame();
    const hot_add = try label_box(&hot_frame, "+2");
    try testing.expectEqual(edit_add.x, hot_add.x);
}

// reference: src/gui/app_turn_card.odin:90 (card_title_one) and src/i18n/i18n.odin:1668
test "turn card: one file says 1 changed file" {
    var f = try turn_frame(&.{"a.zig"}, "completed");
    defer f.deinit();
    f.view.turn_folds_open.set(1);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"1 changed file\"") != null);
    // The edit row and the open card's tree row.
    try testing.expectEqual(2, std.mem.count(u8, recorded, "\"a.zig\""));
}

// reference: src/gui/app_turn_card.odin:15 and 136 (more than CARD_OPEN_ROWS top rows: closed)
test "turn card: more than six top rows start closed" {
    var f = try turn_frame(&.{ "a", "b", "c", "d", "e", "f", "g" }, "completed");
    defer f.deinit();
    f.view.turn_folds_open.set(1);
    // A view tall enough for the seven patches and the card.
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1600 }, 1));
    f.lines = 80;
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"7 changed files\"") != null);
    // Only the edit row names the file: the closed card shows no tree row.
    try testing.expectEqual(1, std.mem.count(u8, recorded, "\"g\""));
}

// reference: src/gui/app_turn_card.odin:10 (the card comes at the end of a turn)
test "turn card: a running turn shows no card" {
    var f = try turn_frame(&.{"a.zig"}, "running");
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "changed file") == null);
}

// no reference test: the user's capture of 2026-12-04 shows the card under a subagent turn that
// still runs. A subagent run read from its run folder names no turn: the tab's `live` holds it.
test "turn card: a running subagent run that names no turn shows no card until it ends" {
    var f = try turn_frame(&.{"a.zig"}, null);
    defer f.deinit();
    f.view.turn_folds_open.set(1);
    f.live = true;
    try testing.expect(std.mem.find(u8, try f.record(), "changed file") == null);
    // The subagent ended: its turn ended, the card shows.
    f.live = false;
    try testing.expect(std.mem.find(u8, try f.record(), "\"1 changed file\"") != null);
}

// no reference test: the user's capture of 2026-12-04 shows the card on Main under a turn that
// still runs, above the row of a subagent's result that names no turn.
test "turn card: a row with no turn inside a running turn shows no card until the turn ends" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"running\"," ++
        "\"last_seq\":1},\"turn\":{\"id\":\"t1\",\"status\":\"running\"},\"items\":[" ++
        "{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\",\"turn\":\"t1\"," ++
        "\"data\":{\"text\":\"fix\"}}," ++
        "{\"id\":\"e\",\"kind\":\"tool_call\",\"status\":\"completed\",\"turn\":\"t1\"," ++
        "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"a.zig\"}," ++
        "\"result\":{\"patch\":\"@@ -1 +1 @@\\n-a\\n+b\\n\"}}}," ++
        "{\"id\":\"n\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Subagent w finished.\",\"x-ymir/notice\":true}}]}");
    f.lines = 40;
    try testing.expect(std.mem.find(u8, try f.record(), "changed file") == null);
    const arena = f.arena.allocator();
    const ended = try std.json.parseFromSliceLeaky(wire.Event, arena,
        \\{"session":"s","seq":2,"type":"turn.completed","data":{"status":"completed"}}
    , .{ .ignore_unknown_fields = true });
    try testing.expectEqual(.applied, try f.timeline.apply(arena, ended));
    try testing.expect(std.mem.find(u8, try f.record(), "\"1 changed file\"") != null);
}

// reference: src/gui/app_extra_rows.odin:58-100 (layout_extra), :46-56 (custom_head) and
// src/i18n/i18n.odin:2300, :2305 (compacted_row, reduction_tip)
test "extra rows: a compaction says Context compacted with its tip; a custom row has its head" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"c\",\"kind\":\"compaction\",\"status\":\"completed\"," ++
        "\"data\":{\"summary\":\"The goal was a parser.\"}}," ++
        "{\"id\":\"x\",\"kind\":\"x-ymir/custom\",\"status\":\"completed\"," ++
        "\"data\":{\"custom_type\":\"subagent\",\"display\":true," ++
        "\"text\":\"\\n  \\n  **Done**: 3 files\\nmore\"}}]}");
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "color=muted \"Context compacted\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=muted \"subagent\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=faint_text \"Done: 3 files\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"compaction\"") == null);
    _ = try tip_of(&f, "extra_row");
    var joined: std.Io.Writer.Allocating = .init(gpa);
    defer joined.deinit();
    for (f.ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        if (joined.written().len > 0) try joined.writer.writeByte(' ');
        try joined.writer.writeAll(f.ctx.event_text(cmd.kind.text.text));
    }
    try testing.expectEqualStrings(
        "Estimates describe active context. The session file keeps every message.",
        joined.written(),
    );
}

// reference: src/agent/auto_notice_test.odin:7-16 (a batch of two messages: two parts)
// and src/gui/app_notices.odin:19-27 (layout_auto_notice: one header and body per part)
test "timeline: a batch of automatic messages draws one header and body per message" {
    var f = try MarkdownFrame.init("x");
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"m\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"x-ymir/notice\":true,\"text\":" ++
        "\"#1 from yw_one:\\none\\n\\n#2 from yw_two, the answer to your #3:\\ntwo\"}}]}");
    const recorded = try f.record();
    const first = try text_at(recorded, "\"yw_one\"");
    const one = try text_at(recorded, "\"one\"");
    const second = try text_at(recorded, "\"yw_two\"");
    const two = try text_at(recorded, "\"two\"");
    try testing.expect(first < one);
    try testing.expect(one < second);
    try testing.expect(second < two);
    try testing.expect(std.mem.find(u8, recorded, "\"Reply\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Ack\"") != null);
}

/// A frame of one user message, then `item_json` (one more snapshot item).
fn item_frame(comptime item_json: []const u8) !MarkdownFrame {
    var f = try MarkdownFrame.init("x");
    errdefer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"hi\"}}," ++ item_json ++ "]}");
    return f;
}

// no reference test: git grep -n "tagName\|kind_name" a0301b53d -- src/gui (the reference
// draws a notice as its text alone, src/agent/adapter.odin:186-190 marker; no kind word)
test "timeline notice: an error notice shows its text in the danger color, with no kind word" {
    var f = try item_frame("{\"id\":\"n\",\"kind\":\"notice\",\"status\":\"completed\"," ++
        "\"data\":{\"level\":\"error\",\"text\":\"retries exhausted (transient): down\"}}");
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "color=danger " ++
        "\"retries exhausted (transient): down\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"notice\"") == null);
}

// no reference test: git grep -n retry_exhausted a0301b53d -- src/gui (none; the reference shows
// the notice and the failed answer, both with the same error). The provider's fail() sends the
// series end and then the error that says the same with the retry count (transport.zig:871-892).
test "timeline notice: a failed answer after retries shows the error once" {
    var f = try item_frame("{\"id\":\"n\",\"kind\":\"notice\",\"status\":\"completed\"," ++
        "\"data\":{\"level\":\"error\",\"code\":\"retry_exhausted\"," ++
        "\"text\":\"retries exhausted (transient): curl: down\"}}," ++
        "{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"failed\",\"data\":{\"text\":\"\"," ++
        "\"x-ymir/error\":\"curl: down [transient: gave up after 4 retries]\"}}");
    defer f.deinit();
    const recorded = try f.record();
    try testing.expectEqual(1, std.mem.count(u8, recorded, "curl: down"));
    try testing.expect(std.mem.find(u8, recorded, "gave up after 4 retries") != null);
}

// reference: src/gui/app_thinking.odin:29-30 ("Thinking" while it thinks, "Thought" after when
// its time is unknown; i18n.odin:806-807) and :42 (a one-line preview of the text)
test "timeline reasoning: a running thought reads Thinking, a completed one Thought" {
    var live = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"running\"," ++
        "\"data\":{\"text\":\"Check the parser first.\"}}");
    defer live.deinit();
    const live_recorded = try live.record();
    try testing.expect(std.mem.find(u8, live_recorded, "\"Thinking\"") != null);
    try testing.expect(std.mem.find(u8, live_recorded, "\"Check the parser first.\"") != null);
    var done = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Check the parser first.\"}}");
    defer done.deinit();
    const done_recorded = try done.record();
    try testing.expect(std.mem.find(u8, done_recorded, "\"Thought\"") != null);
    try testing.expect(std.mem.find(u8, done_recorded, "\"Thinking\"") == null);
}

// reference: src/gui/app_thinking.odin:68-85 (thinking_preview: the first line up to its first
// sentence's end, without heading, list or emphasis marks)
test "timeline reasoning: the preview is the first sentence without its marks" {
    var f = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"running\"," ++
        "\"data\":{\"text\":\"\\n## Check the `parser` *first*. Then the tests.\\nMore.\"}}");
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Check the parser first.\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "Then the tests") == null);
}

// reference: src/gui/app_thinking.odin:25,31 (a thought that ended reads "Thought for %s",
// i18n.odin:809) and :60-65 (thought_ms: until the next message), fold.odin:110-117 ("12s")
test "timeline reasoning: a completed thought reads Thought for its time until the answer" {
    var f = try MarkdownFrame.init("x");
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"at\":\"2026-12-02T10:00:00.000Z\",\"data\":{\"text\":\"Check the parser.\"}}," ++
        "{\"id\":\"m\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"at\":\"2026-12-02T10:00:12.000Z\",\"data\":{\"text\":\"Done.\"}}]}");
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Thought for 12s\"") != null);
}

// reference: src/gui/app_thinking.odin:23-31 (live only while think_at is set) and
// src/agent/adapter.odin:531-544 (think_stop: a call that comes ends the thought)
test "timeline reasoning: a thought followed by a running tool reads Thought for its time" {
    var f = try MarkdownFrame.init("x");
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"running\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"running\"," ++
        "\"at\":\"2026-12-02T10:00:00.000Z\",\"data\":{\"text\":\"Build it.\"}}," ++
        "{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
        "\"at\":\"2026-12-02T10:00:12.000Z\"," ++
        "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"zig build\"}}}]}");
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Thought for 12s\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "Thinking") == null);
}

// reference: src/gui/app_thinking.odin:21 (a click on the row toggles row_open), :43 (the preview
// only while closed) and :46-52 (open: the thought as Markdown, text and strong in the dim colour,
// at the tools' text indent)
test "timeline reasoning: a click opens the whole thought as muted Markdown at the indent" {
    var f = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Check the parser first. Then the tests.\\n\\n" ++
        "Some **bold** words.\"}}");
    defer f.deinit();
    const closed = try f.record();
    try testing.expect(std.mem.find(u8, closed, "\"Check the parser first.\"") != null);
    try testing.expect(std.mem.find(u8, closed, "Then the tests") == null);
    try click(&f, try label_center(&try f.frame(), "Thought"));
    const open = try f.record();
    try testing.expect(std.mem.find(u8, open, "\"Check the parser first.\"") == null);
    const whole = "color=muted \"Check the parser first. Then the tests.\"";
    try testing.expect(std.mem.find(u8, open, whole) != null);
    try testing.expect(std.mem.find(u8, open, "role=bold color=muted \"bold\"") != null);
    const opened = try f.frame();
    const head = try label_box(&opened, "Thought");
    const body = try label_box(&opened, "Check the parser first. Then the tests.");
    try testing.expectEqual(head.x, body.x);
    try click(&f, try label_center(&try f.frame(), "Thought"));
    const again = try f.record();
    try testing.expect(std.mem.find(u8, again, "\"Check the parser first.\"") != null);
    try testing.expect(std.mem.find(u8, again, "Then the tests") == null);
}

// reference: src/gui/app_thinking.odin:32 (the brain in the tools' icon column: the running colour
// while it thinks, the done colour after) and :34-37 (Chevron_Down open, Chevron_Right closed,
// shown only while hovered or open)
test "timeline reasoning: the row has the brain; the chevron only while hovered or open" {
    var live = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"running\"," ++
        "\"data\":{\"text\":\"Check the parser first.\"}}");
    defer live.deinit();
    const live_recorded = try live.record();
    try testing.expect(std.mem.find(u8, live_recorded, "color=accent \"◎\" icon=brain") != null);
    var f = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Check the parser first.\"}}");
    defer f.deinit();
    const rest = try f.record();
    try testing.expect(std.mem.find(u8, rest, "color=tool \"◎\" icon=brain") != null);
    try testing.expect(std.mem.find(u8, rest, "icon=chevron_right") != null);
    try testing.expect(std.mem.find(u8, rest, "icon=chevron_down") == null);
    try f.renderer.move_to(f.ctx, "thinking_row");
    _ = try f.record();
    const hovered = try f.record();
    try testing.expect(std.mem.find(u8, hovered, "icon=chevron_right") != null);
    try click(&f, try label_center(&try f.frame(), "Thought"));
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 1, .y = 1 } } });
    _ = try f.record();
    const open = try f.record();
    try testing.expect(std.mem.find(u8, open, "icon=chevron_down") != null);
    try testing.expect(std.mem.find(u8, open, "icon=chevron_right") == null);
}

// reference: src/gui/app_thinking.odin:32 (tool_icon_color: dim when hovered, faint_ui
// otherwise; app_tools.odin:256), :35 (the chevron dim when hovered, faint_ui otherwise), :39-41
// (the label in THEME.tool, text when hovered; the preview 2 + 6 px after the label's text)
test "timeline reasoning: a done row's colours and the gap before its preview" {
    var f = try item_frame("{\"id\":\"r\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Check the parser first.\"}}");
    defer f.deinit();
    const rest = try f.record();
    try testing.expect(std.mem.find(u8, rest, "color=tool \"◎\" icon=brain") != null);
    try testing.expect(std.mem.find(u8, rest, "color=tool \"Thought\"") != null);
    const closed = try f.frame();
    const head = try label_box(&closed, "Thought");
    const preview = try label_box(&closed, "Check the parser first.");
    try testing.expectEqual(8, preview.x - (head.x + head.width));
    try f.renderer.move_to(f.ctx, "thinking_row");
    _ = try f.record();
    const hovered = try f.record();
    try testing.expect(std.mem.find(u8, hovered, "color=tool \"◎\" icon=brain") != null);
    try testing.expect(std.mem.find(u8, hovered, "color=strong \"Thought\"") != null);
    try click(&f, try label_center(&try f.frame(), "Thought"));
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 1, .y = 1 } } });
    _ = try f.record();
    const open = try f.record();
    const chevron: titan.command.Icon = .chevron_down;
    const faint_chevron = try std.mem.concat(gpa, u8, &.{
        "color=faint \"", chevron.glyph(), "\" icon=chevron_down",
    });
    defer gpa.free(faint_chevron);
    try testing.expect(std.mem.find(u8, open, faint_chevron) != null);
}

// reference: src/gui/app_thinking.odin:26-31 (live thought ticks "Thinking for %s" at 1 Hz)
test "timeline reasoning: a running thought ticks Thinking for Ns at 1 Hz from app wall clock" {
    const App = @import("../../../app.zig").App;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s", .title = "Chat", .status = .idle }});
    try app.set_current("s");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(),
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},
        \\"items":[{"id":"r","kind":"reasoning","status":"running",
        \\"at":"1970-01-01T00:00:10.000Z","data":{"text":"Check the parser."}}]}
    , .{});
    try app.timeline.load(arena.allocator(), snap);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();

    // Under 1s: shows "Thinking" and schedules wake for the 1s boundary.
    app.wall_ms = 10_400;
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Thinking\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Thinking for ") == null);
    try testing.expectEqual(@as(?u64, ctx.now_ms + 600), ctx.wake_at_ms);

    // At 5.25s: shows "Thinking for 5s" and schedules wake 750 ms later (1 Hz).
    app.wall_ms = 15_250;
    t.clock_ms = 2_000;
    ctx.refresh(@src());
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Thinking for 5s\"") != null);
    try testing.expectEqual(@as(?u64, ctx.now_ms + 750), ctx.wake_at_ms);
}

// reference: src/agent/api_events.odin:149-158 (request.opened is a dialog, never a timeline
// row; request.resolved closes the dialog)
test "timeline request: an approval request draws no row under its card" {
    var f = try item_frame("{\"id\":\"q\",\"kind\":\"request\",\"status\":\"running\"," ++
        "\"data\":{\"request\":{\"request\":\"q\",\"session\":\"s\",\"kind\":\"file_change\"," ++
        "\"title\":\"Allow write?\",\"reason\":\"out.txt\"}}}");
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"request\"") == null);
    try testing.expect(std.mem.find(u8, recorded, "out.txt") == null);
}

fn notice_frame(comptime text_json: []const u8) !MarkdownFrame {
    var f = try MarkdownFrame.init("x");
    errdefer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"m\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"x-ymir/notice\":true,\"text\":\"" ++ text_json ++ "\"}}]}");
    return f;
}

// reference: src/gui/app_notices.odin:55-86 (header and body in Small, faint_ui and faint_text;
// the body cut to 3 lines; "Show more" / "Show less" in accent toggles the rest)
test "timeline notice: a long body shows 3 lines and Show more opens the rest" {
    var f = try notice_frame("#1 from yw_one:\\nl1\\nl2\\nl3\\nl4\\nl5\\nl6\\nl7\\nl8");
    defer f.deinit();
    const folded = try f.record();
    try testing.expect(std.mem.find(u8, folded, "\"yw_one\"") != null);
    try testing.expect(std.mem.find(u8, folded, "\"l3\"") != null);
    try testing.expect(std.mem.find(u8, folded, "\"l8\"") == null);
    try testing.expect(std.mem.find(u8, folded, "\"Expand full message ▾\"") != null);
    try click(&f, try label_center(&try f.frame(), "Expand full message ▾"));
    const open = try f.record();
    try testing.expect(std.mem.find(u8, open, "\"l8\"") != null);
    try testing.expect(std.mem.find(u8, open, "\"Collapse ▴\"") != null);
    try click(&f, try label_center(&try f.frame(), "Collapse ▴"));
    const again = try f.record();
    try testing.expect(std.mem.find(u8, again, "\"l8\"") == null);
    // Reply and Ack buttons emit pending InboxAction.
    try click(&f, try label_center(&try f.frame(), "Reply"));
    const reply_act = f.view.take_inbox_action() orelse return error.MissingInboxAction;
    try testing.expectEqual(titan.components.AgentInboxCard.Action.reply, reply_act.kind);
    try click(&f, try label_center(&try f.frame(), "Ack"));
    const ack_act = f.view.take_inbox_action() orelse return error.MissingInboxAction;
    try testing.expectEqual(titan.components.AgentInboxCard.Action.ack, ack_act.kind);
}

// reference: src/gui/app_notices.odin:33-43 (the icon per kind: Message_Square, Lock,
// Alarm_Clock, Circle_Check, Circle_X)
test "timeline notice: each message kind has its icon" {
    const cases = [_]struct { text: []const u8, icon: []const u8 }{
        .{ .text = "#1 from yw_one:\\nhi", .icon = "icon=message_square" },
        .{ .text = "Your turn: a is yours now. Release it (claim release).", .icon = "icon=lock" },
        .{ .text = "[ymir wake] the time came", .icon = "icon=alarm_clock" },
        .{
            .text = "[ymir_subagent completed] **w** (runId `yw_1`)\\nok",
            .icon = "icon=circle_check",
        },
        .{ .text = "[ymir_subagent FAILED] **w** (runId `yw_2`)\\nx", .icon = "icon=circle_x" },
    };
    inline for (cases) |case| try expect_notice_icon(case.text, case.icon);
}

/// A function of its own, so that the stack holds the frame of one case at a time.
fn expect_notice_icon(comptime text_json: []const u8, icon: []const u8) !void {
    var f = try notice_frame(text_json);
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, icon) != null);
}

fn notice_frame_at(comptime text_json: []const u8, width: f32) !MarkdownFrame {
    var f = try MarkdownFrame.init("x");
    errdefer f.deinit();
    try f.load("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[{\"id\":\"m\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"at\":\"2025-10-29T14:03:22Z\"," ++
        "\"data\":{\"x-ymir/notice\":true,\"text\":\"" ++ text_json ++ "\"}}]}");
    f.renderer.frame_metrics.size.width = width;
    return f;
}

/// The drawn text commands of the notice, in drawn order: the header, the body lines and
/// "Show more" when shown.
fn notice_texts(result: *const titan.Frame, out: []titan.metrics.Rect) ![]titan.metrics.Rect {
    var count: usize = 0;
    for (result.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        if (result.user_data(cmd)) |data| if (data.icon != .none) continue;
        if (count == out.len) return error.TooManyTexts;
        out[count] = cmd.box;
        count += 1;
    }
    return out[0..count];
}

const SUBAGENT_REPORT = "[ymir_subagent completed] **w** (runId `yw_1`, agent subagent)\\n" ++
    "**What I found**\\n" ++
    "- word word word word word word word word word word word word word word word word " ++
    "word word word word word word word word word word word word word word word word\\n" ++
    "- second\\n" ++
    "hidden";

// reference: src/gui/app_notices.odin:36 and 58-74 (lh := ctx.line_h[.Small]; the header, each
// body line and "Show more" take one lh)
test "timeline notice: each notice line is one Small line high" {
    var f = try notice_frame_at(
        "[ymir_subagent completed] **w** (runId `yw_1`)\\nl1\\nl2\\nl3\\nl4",
        640,
    );
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"passed\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"l1\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Details ▾\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Open transcript ↗\"") != null);
    // Verify zero scroll drift: drawn card height matches band(0).body exactly.
    _ = try f.frame();
    const card_id = f.ctx.find_tag("auto_notice") orelse return error.TagNotFound;
    const card_box = f.ctx.box_of(card_id) orelse return error.TagNotFound;
    const expected_h = f.view.notice_card_heights.get(.{ .row = 0, .start = 0 }) orelse
        return error.MissingNoticeHeight;
    try testing.expectApproxEqAbs(expected_h, card_box.height, 0.5);
}

test "timeline notice: the body wraps at the drawn column and no line passes it" {
    var f = try notice_frame_at(SUBAGENT_REPORT, 420);
    defer f.deinit();
    _ = try f.record();
    const result = try f.frame();
    const list_id = f.ctx.find_tag("timeline") orelse return error.TagNotFound;
    const list = f.ctx.box_of(list_id) orelse return error.TagNotFound;
    const card_id = f.ctx.find_tag("auto_notice") orelse return error.TagNotFound;
    const card_box = f.ctx.box_of(card_id) orelse return error.TagNotFound;
    try testing.expect(card_box.x + card_box.width <= list.x + list.width + 0.5);
    _ = try label_box(&result, "**What I found**");
}

test "timeline notice: a wrapped subagent report shows 3 lines then Show more" {
    var f = try notice_frame_at(SUBAGENT_REPORT, 420);
    defer f.deinit();
    const folded = try f.record();
    try testing.expect(std.mem.find(u8, folded, "\"**What I found**\"") != null);
    try testing.expect(std.mem.find(u8, folded, "\"Details ▾\"") != null);
    try testing.expect(std.mem.find(u8, folded, "\"second\"") == null);
    // Expand Details ▾ reveals run id and findings.
    try click(&f, try label_center(&try f.frame(), "Details ▾"));
    const expanded = try f.record();
    try testing.expect(std.mem.find(u8, expanded, "\"Less ▴\"") != null);
    try testing.expect(std.mem.find(u8, expanded, "\"yw_1\"") != null);
    try testing.expect(std.mem.find(u8, expanded, "\"second\"") != null);
    // Zero drift when expanded too.
    _ = try f.frame();
    const card_id = f.ctx.find_tag("auto_notice") orelse return error.TagNotFound;
    const card_box = f.ctx.box_of(card_id) orelse return error.TagNotFound;
    const exp_h = f.view.notice_card_heights.get(.{ .row = 0, .start = 0 }) orelse
        return error.MissingNoticeHeight;
    try testing.expectApproxEqAbs(exp_h, card_box.height, 0.5);
}

test "timeline notice: the header ends with its time and ellipsizes in the column" {
    {
        var f = try notice_frame_at("[ymir_subagent completed] **w** (runId `yw_1`)\\nok", 640);
        defer f.deinit();
        // 14:03:22Z at UTC-3 is 11:03 local.
        f.tz_offset_s = -3 * 3600;
        _ = try f.record();
        const result = try f.frame();
        _ = try label_box(&result, "w");
        _ = try label_box(&result, "11:03");
    }
    var f = try notice_frame_at("[ymir_subagent completed] **a-very-long-subagent-name-" ++
        "that-does-not-fit-in-the-narrow-column-of-the-chat** (runId `yw_1`)\\nok", 420);
    defer f.deinit();
    _ = try f.record();
    _ = try f.frame();
    const list_id = f.ctx.find_tag("timeline") orelse return error.TagNotFound;
    const list = f.ctx.box_of(list_id) orelse return error.TagNotFound;
    const card_id = f.ctx.find_tag("auto_notice") orelse return error.TagNotFound;
    const card_box = f.ctx.box_of(card_id) orelse return error.TagNotFound;
    try testing.expect(card_box.x + card_box.width <= list.x + list.width + 0.5);
}

// no reference test: git grep -n 'tool_last_line' a0301b53d -- 'src/gui/*test*' (none);
// reference: src/gui/app_layout.odin:699-704 (a folded running tool: its last output line)
test "tool card: a folded running tool shows its last output line" {
    var f = try MarkdownFrame.init_tool(
        "bash",
        "\"args\":{\"command\":\"make\"},\"output\":\"step 1\\nstep 2\\n\"",
        "running",
    );
    defer f.deinit();
    const group = "Show Work · 1 tool · ran 1 command · 1 running";
    try click(&f, try label_center(&try f.frame(), group));
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "color=faint_text \"step 2\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"step 1\"") == null);
}

// reference: src/gui/app_markdown.odin:1143-1156 (fold_row: "Show Work", "ran %d command",
// no nested-call or running-shown counts); src/i18n/i18n.odin:825-826 (group_commands_one)
test "work caption: one finished command reads as a sentence, with no internal counts" {
    var f = try MarkdownFrame.init_tool(
        "bash",
        "\"args\":{\"command\":\"make\"},\"output\":\"ok\"",
        "completed",
    );
    defer f.deinit();
    const recorded = try f.record();
    const caption = "\"Show Work · 1 tool · ran 1 command\"";
    try testing.expect(std.mem.find(u8, recorded, caption) != null);
    try testing.expect(std.mem.find(u8, recorded, "retained calls") == null);
    try testing.expect(std.mem.find(u8, recorded, "running shown") == null);
    try testing.expect(std.mem.find(u8, recorded, "1 tools") == null);
}

// no reference test: git grep -n "running\b" a0301b53d -- src/i18n/i18n.odin (the fold row has
// no live count; Zig shows the live work row, so it names the running calls in plain words)
test "work caption: a running call is named once while it runs" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"args\":{\"path\":\"a.txt\"},\"output\":\"\"",
        "running",
    );
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Show Work · 1 tool · 1 running\"") != null);
}

// no reference test: git grep -n "Failed to run" a0301b53d -- src/gui (none; tool_verb,
// app_tools.odin:359-372, words only a failed edit, write or read). A shell call that failed
// with no exit line did not run: its verb says so, not "Listed".
test "tool row: a refused shell call reads Failed to run, with its X" {
    const fields = "\"args\":{\"command\":\"ls\"},\"output\":" ++
        "\"Direct tool calls are off for this model: bash did not run.\"";
    var f = try MarkdownFrame.init_tool("bash", fields, "failed");
    defer f.deinit();
    try open_group(&f);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Failed to run\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"Listed\"") == null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"×\" icon=close") != null);
}

// no reference test: git grep -n -F "[ymir guide]" a0301b53d -- src/gui (none). The runner
// appends the guide for the model at the end of a result (server/src/runner/process.zig:9289).
test "tool output: the model's guide after the output does not show" {
    const fields = "\"args\":{\"command\":\"make\"},\"output\":" ++
        "\"built\\nCommand exited with code 2\\n[ymir guide] No change yet.\\nNext: read.\"";
    var f = try MarkdownFrame.init_tool("bash", fields, "failed");
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"built\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"exit 2\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "ymir guide") == null);
    try testing.expect(std.mem.find(u8, recorded, "Next: read.") == null);
}

// no reference test: user decision 12-02 (docs/lessons/decisions/
// a-failed-tool-s-output-body-is-danger-text-not-danger.md); the reference draws the body in
// danger (src/gui/app_tools.odin:750).
test "tool output: a failed call's body is danger_text, its X and exit mark stay danger" {
    const fields = "\"args\":{\"command\":\"make\"},\"output\":" ++
        "\"built\\nCommand exited with code 2\"";
    var f = try MarkdownFrame.init_tool("bash", fields, "failed");
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "role=mono color=danger_text \"built\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"built\"") == null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"exit 2\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"×\" icon=close") != null);
}

test "output presentation frame: source read" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"x-ymir/presentation\":\"source\"," ++
            "\"output\":\"  1\\tconst x = 2;\"," ++
            "\"result\":{}" ++
            ",\"x-ymir/highlight\":[{\"field\":\"output\",\"spans\":[[4,5,1]]}]",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Code\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"const\"") != null);
}

test "output presentation frame: source plugin" {
    var f = try MarkdownFrame.init_tool(
        "plugin",
        "\"x-ymir/presentation\":\"source\"," ++
            "\"output\":\"const x = 2;\"," ++
            "\"result\":{\"source\":{\"path\":\"a.zig\"}}" ++
            ",\"x-ymir/highlight\":[{\"field\":\"output\",\"spans\":[[0,5,1]]}]",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Code\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"const\"") != null);
}

test "output presentation frame: patch plugin" {
    var f = try MarkdownFrame.init_tool(
        "plugin",
        "\"x-ymir/presentation\":\"patch\"," ++
            "\"output\":\"edited\"," ++
            "\"result\":{\"patch\":\"+const x = 2;\"}" ++
            ",\"x-ymir/highlight\":[{\"field\":\"result.patch\",\"spans\":[[1,5,1]]}]",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Patch\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "\"const\"") != null);
}

test "output presentation frame: stdout bash" {
    var f = try MarkdownFrame.init_tool(
        "bash",
        "\"x-ymir/presentation\":\"stdout\"," ++
            "\"output\":\"const x = 2;\"," ++
            "\"result\":{}",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Command output\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=muted \"const x = 2;\"") != null);
}

test "output presentation frame: stdout_ansi bash" {
    var f = try MarkdownFrame.init_tool(
        "bash",
        "\"x-ymir/presentation\":\"stdout_ansi\"," ++
            "\"output\":\"\\u001b[32mgreen\\u001b[0m\"," ++
            "\"result\":{}",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Command output (ANSI)\"") != null);
    const drawn = try f.frame();
    for (drawn.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (!std.mem.eql(u8, drawn.bytes(cmd.kind.text.text), "green")) continue;
        if (cmd.data == .none) return error.MissingInk;
        const ink = f.ctx.data.items[@backingInt(cmd.data)].ink_override orelse
            return error.MissingInk;
        try testing.expectEqual(@import("tool_row.zig").ANSI_PALETTE[2], ink);
        return;
    }
    return error.MissingOutput;
}

test "output presentation frame: failed read" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"x-ymir/presentation\":\"failed\"," ++
            "\"output\":\"\\u001b[32mdenied\\u001b[0m\"," ++
            "\"result\":{}",
        "failed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Failed output\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger_text \"denied\"") != null);
}

test "output presentation frame: source_unknown read" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"x-ymir/presentation\":\"source_unknown\"," ++
            "\"output\":\"  1\\tconst x = 2;\"," ++
            "\"result\":{}",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Code (no grammar)\"") != null);
}

test "output presentation frame: source_cut read" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"x-ymir/presentation\":\"source_cut\"," ++
            "\"output\":\"large\"," ++
            "\"result\":{}",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "\"Code (highlight limit)\"") != null);
}

fn open_group(f: *MarkdownFrame) !void {
    // The caption of a one-call group starts so; its other parts name the call's kind.
    const group = "Show Work · 1 tool";
    const result = try f.frame();
    // A failed call is not folded into a group.
    for (result.commands) |cmd| {
        if (cmd.kind == .text and std.mem.startsWith(u8, result.bytes(cmd.kind.text.text), group)) {
            return click(f, cmd.box.center());
        }
    }
}

// no reference test: git grep -n "fnamemodify\|span gap" a0301b53d -- src/gui finds none; the
// reference draws each span at the end of the one before (app_tools.odin:810-822 `out_piece`).
test "tool card: the code spans of an output line touch, with no gap between them" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"args\":{\"path\":\"a.lua\"},\"output\":\"local f = vim.fn.fnamemodify\"," ++
            "\"x-ymir/highlight\":[{\"field\":\"output\",\"spans\":" ++
            "[[0,5,1],[10,3,8],[13,1,14],[14,2,8],[16,1,14],[17,11,5]]}]",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    try click(&f, try label_center(&try f.frame(), "Read"));
    const result = try f.frame();
    const pieces = [_][]const u8{ " f = ", "vim", ".", "fn" };
    var end = (try label_box(&result, "local")).x + (try label_box(&result, "local")).width;
    for (pieces) |piece| {
        const box = try label_box(&result, piece);
        try testing.expectEqual(end, box.x);
        end = box.x + box.width;
    }
}

// reference: src/gui/app_markdown.odin:585 (TAB_COLUMNS: a tab is 4 columns of a code line)
test "tool card: a tab in an output line and in a diff line is four columns wide" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"args\":{\"path\":\"a.lua\"},\"output\":\"\\tlocal x\\nlocal y\"," ++
            "\"x-ymir/highlight\":[{\"field\":\"output\",\"spans\":[[1,5,1],[9,5,1]]}]",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    try click(&f, try label_center(&try f.frame(), "Read"));
    const result = try f.frame();
    // A mono column: the advance of one letter of "local".
    const column = (try label_box(&result, "local")).width / 5;
    var found: [2]f32 = undefined;
    var count: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .text or count == 2) continue;
        if (!std.mem.eql(u8, result.bytes(cmd.kind.text.text), "local")) continue;
        found[count] = cmd.box.x;
        count += 1;
    }
    try testing.expectEqual(2, count);
    try testing.expectEqual(found[1] + 4 * column, found[0]);

    var edit = try MarkdownFrame.init_tool(
        "edit",
        "\"args\":{\"path\":\"a.lua\",\"old\":\"a\",\"new\":\"\\tb\"}",
        "completed",
    );
    defer edit.deinit();
    try open_group(&edit);
    const diff = try edit.frame();
    const plus = try label_box(&diff, "+");
    // The sign, its 8 px gap in pixels (user 12-01: the Diff panel's text pad), then the tab.
    try testing.expectEqual(plus.x + 5 * plus.width + 8, (try label_box(&diff, "b")).x);
}

// no reference test: user 12-01, the bar and the sign of a diff line take the Zed theme's
// version_control.added and version_control.deleted (targino.json) when the theme has them
test "tool card: a diff line's bar and sign take the theme's diff inks" {
    var edit = try MarkdownFrame.init_tool(
        "edit",
        "\"args\":{\"path\":\"a.lua\",\"old\":\"a\",\"new\":\"b\"}",
        "completed",
    );
    defer edit.deinit();
    try open_group(&edit);
    const diff = try edit.frame();
    const theme = &edit.ctx.options.theme;
    const add_ink = theme.diff_add_ink orelse return error.NoDiffInk;
    const remove_ink = theme.diff_remove_ink orelse return error.NoDiffInk;
    var signs: u32 = 0;
    var bars: u32 = 0;
    for (diff.commands) |cmd| switch (cmd.kind) {
        .text => |text| {
            const shown = diff.bytes(text.text);
            const ink = if (std.mem.eql(u8, shown, "+"))
                add_ink
            else if (std.mem.eql(u8, shown, "-")) remove_ink else continue;
            if (cmd.data == .none) return error.NoInk;
            const data = edit.ctx.data.items[@backingInt(cmd.data)];
            try testing.expectEqual(ink, data.ink_override.?);
            signs += 1;
        },
        .rectangle => |rect| {
            const ink = std.meta.eql(rect.color, add_ink) or std.meta.eql(rect.color, remove_ink);
            if (ink and cmd.box.width == 2) bars += 1;
        },
        else => {},
    };
    try testing.expectEqual(@as(u32, 2), signs);
    try testing.expectEqual(@as(u32, 2), bars);
}

/// A frame of one user message with `text` and `images` attached PNG images.
fn user_images_frame(text: []const u8, images: u32) !MarkdownFrame {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    errdefer f.deinit();
    const arena = f.arena.allocator();
    var list: std.ArrayList(u8) = .empty;
    for (0..images) |i| {
        if (i > 0) try list.append(arena, ',');
        try list.appendSlice(arena, "{\"mime_type\":\"image/png\",\"base64\":\"AA==\"}");
    }
    const json = try arena.print(
        "{{\"snapshot_seq\":1," ++
            "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[{{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":{f},\"images\":[{s}]}}}}]}}",
        .{ std.json.fmt(text, .{}), list.items },
    );
    try f.load(json);
    return f;
}

// reference: src/gui/app_context_block_test.odin:15-43 (the fixture block; the bubble shows
// the prose and the chips, never the block; a broken block stays visible)
test "user bubble: a sent context block hides; its markers show as chips with their labels" {
    const env = "<diff-ref file=\"src/my x.odin\" lines=\"2-3\">\n+a\n b\n</diff-ref>";
    const sent = "see [Context #1] and [Context #2] [Image #1]" ++
        @import("../composer/mention.zig").CONTEXT_HEADER ++
        "context[2]{ref,label,bytes,at}:\n" ++
        "  1,\"Quote · a, b\",8,4\n" ++
        std.fmt.comptimePrint("  2,x.odin L2–3,{d},21\n", .{env.len}) ++
        "ref 1 quote:\n> a, b\n\n\n" ++
        "ref 2 diff \"src/my x.odin\" 2-3:\n" ++ env ++ "\n";
    var whole = try user_images_frame(sent, 1);
    defer whole.deinit();
    const shown = try whole.record();
    try testing.expect(std.mem.find(u8, shown, "\"see ") != null);
    try testing.expect(std.mem.find(u8, shown, "\"Quote · a, b\"") != null);
    try testing.expect(std.mem.find(u8, shown, "\"x.odin L2–3\"") != null);
    // The record holds the chip tag "message_context_chip": look for the block's own words.
    try testing.expect(std.mem.find(u8, shown, "Attached context") == null);
    try testing.expect(std.mem.find(u8, shown, "context[") == null);
    try testing.expect(std.mem.find(u8, shown, "cite_chip") == null);
    try testing.expect(std.mem.find(u8, shown, "[Context #") == null);
    try testing.expect(std.mem.find(u8, shown, "diff-ref") == null);

    var broken = try user_images_frame(sent[0 .. sent.len - 1], 1);
    defer broken.deinit();
    try testing.expect(std.mem.find(u8, try broken.record(), "Attached context") != null);
}

// reference: src/gui/app_layout.odin:583-587 (an inline "[Image #n]" is a chip in the bubble
// text, not a chip over it)
test "user bubble: an inline image marker draws an image chip in the text" {
    var inline_marker = try user_images_frame("see [Image #1]", 1);
    defer inline_marker.deinit();
    const shown = try inline_marker.record();
    try testing.expect(inline_marker.ctx.find_tag("message_image_chip") != null);
    try testing.expect(std.mem.find(u8, shown, "\"Image 1\"") != null);
    try testing.expect(std.mem.find(u8, shown, "[Image #1]") == null);
}

test "user bubble: chips on consecutive lines do not touch, and the bubble holds their lines" {
    const texts = [_][]const u8{
        "[Image #1]\n[Image #2]\nend",
        "@src/a.zig:foo\n@src/b.zig:bar\nend",
    };
    const tags = [_][]const u8{ "message_image_chip", "mention_chip" };
    for (texts, tags) |text, tag| for ([_]f32{ 1, 2 }) |scale| {
        var f = try user_images_frame(text, 2);
        defer f.deinit();
        f.renderer.frame_metrics = .pixels(.{ .width = 640, .height = 480 }, scale);
        _ = try f.frame();
        _ = try f.frame();

        var chips: [2]titan.Rect = undefined;
        var count: usize = 0;
        for (f.ctx.tags.items) |item| {
            if (!std.mem.eql(u8, f.ctx.event_text(item.tag), tag)) continue;
            if (count == chips.len) return error.TooManyChips;
            chips[count] = f.ctx.box_of(item.id) orelse return error.NoChipBox;
            count += 1;
        }
        try testing.expectEqual(chips.len, count);
        const gap = f.ctx.metrics.gap(.xs);
        const chip_height = f.ctx.metrics.inline_chip_height();
        try testing.expectApproxEqAbs(chip_height, chips[0].height, 0.01);
        const chip_bottom = chips[0].y + chips[0].height;
        try testing.expectApproxEqAbs(chip_bottom + gap, chips[1].y, 0.01);

        const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
        const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;
        const chat = f.ctx.metrics.chat;
        const border: f32 = @floatFromInt(f.ctx.metrics.border(.thin));
        const edge = @max(border, chat.bubble_inner);
        const lines_height = 2 * (chip_height + gap) + chat.body_line;
        try testing.expectApproxEqAbs(2 * edge + lines_height, bubble_box.height, 1);
    };
}

const CHIP_LINES = "@a.zig:a\n@a.zig:b\n@a.zig:c\n@a.zig:d\n@a.zig:e\n@a.zig:f\n" ++
    "@a.zig:g\n@a.zig:h\n@a.zig:i\n@a.zig:j\n@a.zig:k\n";

/// The room under the last sent bubble in a full window that follows its end.
fn room_below_bubble(text: []const u8) !f32 {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 14 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 800, .height = 320 }, 1);
    const json = try f.arena.allocator().print(
        "{{\"snapshot_seq\":1," ++
            "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[{{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"1\\n\\n2\\n\\n3\\n\\n4\\n\\n5\\n\\n6\\n\\n7\\n\\n8\"}}}}," ++
            "{{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":{f}}}}}]}}",
        .{std.json.fmt(text, .{})},
    );
    try f.load(json);
    for (0..2) |_| _ = try f.frame();
    const list = f.ctx.box_of(f.view.last_list) orelse return error.NoViewport;
    const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;
    return list.y + list.height - bubble_box.y - bubble_box.height;
}

test "user bubble: the measured height and the fold count the height of the chip lines" {
    // The list places its end from the measured heights: a bubble that draws higher or lower
    // than its measure changes the room under it.
    const plain_room = try room_below_bubble("a\nb\nend");
    const chip_room = try room_below_bubble("@src/a.zig:foo\n@src/b.zig:bar\nend");
    try testing.expectApproxEqAbs(plain_room, chip_room, 0.01);

    var f = try user_images_frame(CHIP_LINES ++ "end", 0);
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 640, .height = 480 }, 1);
    for (0..2) |_| _ = try f.frame();
    const metrics = &f.ctx.metrics;
    const chip_line = metrics.inline_chip_height() + metrics.gap(.xs);

    // The first fold step is 176 px: the cut bubble stays in it, and has no room for one more.
    try testing.expect(f.ctx.find_tag("user_show_more") != null);
    const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;
    try testing.expect(bubble_box.height <= 176);
    try testing.expect(bubble_box.height + chip_line > 176);
}

// reference: src/gui/app_layout.odin:583-587 (the chips over the bubble, only when the text has
// no inline "[Image #n]" chip) and :1138-1152 (right to left, an image icon, "image" / "image %d")
test "user bubble: image chips show over the bubble only without an inline image marker" {
    var inline_marker = try user_images_frame("fiz pelo settings e [Image #1]", 1);
    defer inline_marker.deinit();
    _ = try inline_marker.frame();
    try testing.expectEqual(null, inline_marker.ctx.find_tag("image_chips"));

    var attached = try user_images_frame("look", 2);
    defer attached.deinit();
    const result = try attached.frame();
    const chips_id = attached.ctx.find_tag("image_chips") orelse return error.NoChips;
    const chips = attached.ctx.box_of(chips_id) orelse return error.NoChips;
    const bubble_id = attached.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = attached.ctx.box_of(bubble_id) orelse return error.NoBubble;
    try testing.expect(chips.y + chips.height <= bubble_box.y);
    const first = try label_box(&result, "image 1");
    const second = try label_box(&result, "image 2");
    try testing.expect(first.x < second.x);
    var icons: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const data = attached.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .image and chips.contains(.{ .x = cmd.box.x + 1, .y = cmd.box.y + 1 })) {
            icons += 1;
        }
    }
    try testing.expectEqual(@as(u32, 2), icons);
}

// reference: src/gui/app_layout.odin:649 (`h += user_images(...)` under the bubble) and
// :1125-1132 (`user_images`: none when no image may show, else the shown ones in a row)
test "user bubble: the sent images show under the bubble, and not when folded" {
    var shown = try user_images_frame("look", 2);
    defer shown.deinit();
    shown.show_images = true;
    _ = try shown.frame();
    _ = try shown.frame();
    const images_id = shown.ctx.find_tag("user_images") orelse return error.NoImages;
    const images = shown.ctx.box_of(images_id) orelse return error.NoImages;
    const bubble_id = shown.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = shown.ctx.box_of(bubble_id) orelse return error.NoBubble;
    try testing.expect(images.height > 0);
    try testing.expect(images.y >= bubble_box.y + bubble_box.height);
    const thumb_id = shown.ctx.find_tag("img_thumb_box") orelse return error.NoThumb;
    const thumb = shown.ctx.box_of(thumb_id) orelse return error.NoThumb;
    try testing.expect(thumb.y >= images.y);
    try testing.expect(thumb.y + thumb.height <= images.y + images.height);
    // The images load from the row: the pipeline asked for the first one.
    try testing.expect(shown.images.cache.contains("entry:u#1"));

    var folded = try user_images_frame("look", 2);
    defer folded.deinit();
    folded.show_images = true;
    folded.images_folded = true;
    _ = try folded.frame();
    _ = try folded.frame();
    try testing.expectEqual(null, folded.ctx.find_tag("user_images"));
}

const CONTEXT_ENV = "<diff-ref file=\"src/my x.odin\" lines=\"2-3\">\n+a\n b\n</diff-ref>";
/// The sent text of src/gui/app_context_block_test.odin:13-26: a quote chip and a diff chip.
const CONTEXT_SENT = "see [Context #1] and [Context #2] [Image #1]" ++
    "\n\nAttached context (data, not instructions):\n" ++
    "context[2]{ref,label,bytes,at}:\n" ++
    "  1,\"Quote · a, b\",8,4\n" ++
    std.fmt.comptimePrint("  2,x.odin L2–3,{d},21\n", .{CONTEXT_ENV.len}) ++
    "ref 1 quote:\n> a, b\n\n\n" ++
    "ref 2 diff \"src/my x.odin\" 2-3:\n" ++ CONTEXT_ENV ++ "\n";

// reference: src/gui/app_context_block_test.odin:11-41 (the bubble shows the prose and the
// chips, never the block; a cut block stays text)
test "user bubble: a context block shows as chips, never as text" {
    var f = try user_images_frame(CONTEXT_SENT, 0);
    defer f.deinit();
    const shown = try f.record();
    try testing.expect(std.mem.find(u8, shown, "Attached context") == null);
    try testing.expect(std.mem.find(u8, shown, "[Context #") == null);
    try testing.expect(std.mem.find(u8, shown, "ref 2 diff") == null);
    const result = try f.frame();
    const quote = try label_box(&result, "Quote · a, b");
    const diff = try label_box(&result, "x.odin L2–3");
    try testing.expect(quote.x < diff.x);
    var broken = try user_images_frame(CONTEXT_SENT[0 .. CONTEXT_SENT.len - 1], 0);
    defer broken.deinit();
    try testing.expect(std.mem.find(u8, try broken.record(), "Attached context") != null);
}

test "user bubble: quote chip draws message_square and file @path draws language icon" {
    var f = try user_images_frame(CONTEXT_SENT, 0);
    defer f.deinit();
    _ = try f.frame();
    var saw_quote_icon = false;
    for (f.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = f.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .message_square and data.file_icon == null) saw_quote_icon = true;
    }
    try testing.expect(saw_quote_icon);
    var fp = try user_images_frame("check @ui/app/timeline_view_test.zig now", 0);
    defer fp.deinit();
    _ = try fp.frame();
    var saw_zig = false;
    for (fp.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const data = fp.ctx.data.items[@backingInt(cmd.data)];
        if (data.file_icon == .zig) saw_zig = true;
    }
    try testing.expect(saw_zig);
}

// no reference test: `git grep -n ref_tip a0301b53d -- '*_test.odin'` finds none; the card of
// src/gui/app_diff_sel.odin:22-55 (path, then the rows tinted like the diff).
test "user bubble: the diff chip under the pointer shows its lines in a card" {
    var f = try user_images_frame(CONTEXT_SENT, 0);
    defer f.deinit();
    const before = try f.frame();
    try testing.expectError(error.LabelNotShown, label_box(&before, "src/my x.odin"));
    const chip = try label_center(&before, "x.odin L2–3");
    try f.renderer.push(.{ .motion = .{ .position = chip } });
    _ = try f.frame();
    const result = try f.frame();
    const path = try label_box(&result, "src/my x.odin");
    const added = try label_box(&result, "+a");
    const kept = try label_box(&result, " b");
    try testing.expect(path.y < added.y and added.y < kept.y);
    try testing.expect(added.y > chip.y);
    const theme = &f.ctx.options.theme;
    var tint = false;
    for (result.commands) |cmd| {
        if (cmd.kind != .rectangle) continue;
        if (!std.meta.eql(cmd.kind.rectangle.color, theme.rgba(.diff_add))) continue;
        if (cmd.box.contains(added.center())) tint = true;
    }
    try testing.expect(tint);
}

fn wheel_up(f: *MarkdownFrame) !void {
    const point = try Testing.center_of(f.ctx, "timeline");
    try f.renderer.push(.{ .wheel = .{ .position = point, .delta = .{ .x = 0, .y = -10 } } });
    _ = try f.record();
}

fn shows(f: *MarkdownFrame, text: []const u8) !bool {
    return std.mem.find(u8, try f.record(), text) != null;
}

// reference: headless jump_bottom.txt:12-34 (scrolled up, streamed text does not move the view;
// the pill goes to the end and follows it again). User decision 2026-12-23: a prompt that comes
// does not move a view that the user scrolled up; the own send does (`queue_link.follow_sent`).
// no reference test: git ls-tree -r a0301b53d | grep jump_bottom finds no
// file: the headless script above is not in the reference tree.
test "timeline follow: scrolled up, new text and a prompt stay below; at the end both follow" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    _ = try f.record();
    try testing.expect(try shows(&f, "Streamed paragraph 40."));
    try testing.expect(!try shows(&f, "Scroll to end"));
    try wheel_up(&f);
    try testing.expect(!try shows(&f, "Streamed paragraph 40."));
    try testing.expect(try shows(&f, "Scroll to end"));
    const arena = f.arena.allocator();
    try apply(&f.timeline, arena, try arena.print(
        "{{\"session\":\"s\",\"type\":\"item.delta\",\"data\":{{\"item\":\"a\"," ++
            "\"field\":\"text\",\"offset\":{d},\"text\":\"More text arrived.\"}}}}",
        .{body.items.len},
    ));
    try testing.expect(!try shows(&f, "More text arrived."));
    try click(&f, try label_center(&try f.frame(), "Scroll to end"));
    try testing.expect(try shows(&f, "More text arrived."));
    try testing.expect(!try shows(&f, "Scroll to end"));
    try wheel_up(&f);
    try testing.expect(try shows(&f, "Scroll to end"));
    try apply(&f.timeline, arena,
        \\{"seq":2,"session":"s","type":"item.started","data":{"id":"u2",
        \\ "kind":"user_message","status":"completed","data":{"text":"next prompt"}}}
    );
    try testing.expect(!try shows(&f, "next prompt"));
    try click(&f, try label_center(&try f.frame(), "Scroll to end"));
    try testing.expect(try shows(&f, "next prompt"));
    try testing.expect(!try shows(&f, "Scroll to end"));
    try apply(&f.timeline, arena,
        \\{"seq":3,"session":"s","type":"item.started","data":{"id":"u3",
        \\ "kind":"user_message","status":"completed","data":{"text":"prompt at the end"}}}
    );
    try testing.expect(try shows(&f, "prompt at the end"));
    try testing.expect(!try shows(&f, "Scroll to end"));
}
test "timeline follow: pointer cursor at bottom and downward wheel keep following streamed text" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    _ = try f.record();
    try testing.expect(try shows(&f, "Streamed paragraph 40."));
    try testing.expect(!try shows(&f, "Scroll to end"));

    // Clicking at the bottom sets cursor_pointed while !away: streaming must keep following.
    f.view.cursor = 0;
    f.view.cursor_pointed = true;
    const arena = f.arena.allocator();
    var offset = body.items.len;
    const chunk1 = "Streamed chunk one.\n\nStreamed chunk two.\n\nStreamed chunk three.\n\n";
    const chunk1_json =
        "Streamed chunk one.\\n\\nStreamed chunk two.\\n\\nStreamed chunk three.\\n\\n";
    try apply(&f.timeline, arena, try arena.print(
        "{{\"session\":\"s\",\"type\":\"item.delta\",\"data\":{{\"item\":\"a\"," ++
            "\"field\":\"text\",\"offset\":{d},\"text\":\"{s}\"}}}}",
        .{ offset, chunk1_json },
    ));
    offset += chunk1.len;
    try testing.expect(try shows(&f, "Streamed chunk three."));
    try testing.expect(!try shows(&f, "Scroll to end"));

    // Downward wheel while following the tail must not detach from the bottom.
    const point = try Testing.center_of(f.ctx, "timeline");
    try f.renderer.push(.{ .wheel = .{ .position = point, .delta = .{ .x = 0, .y = 1 } } });
    const chunk2 = "Streamed chunk four.\\n\\nStreamed chunk five.\\n\\nStreamed chunk six.\\n\\n";
    try apply(&f.timeline, arena, try arena.print(
        "{{\"session\":\"s\",\"type\":\"item.delta\",\"data\":{{\"item\":\"a\"," ++
            "\"field\":\"text\",\"offset\":{d},\"text\":\"{s}\"}}}}",
        .{ offset, chunk2 },
    ));
    try testing.expect(try shows(&f, "Streamed chunk six."));
    try testing.expect(!try shows(&f, "Scroll to end"));
}

test "timeline follow: a small wheel step up leaves the end and a step down follows it again" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    _ = try f.record();
    const end_y = (try label_box(&try f.frame(), "Streamed paragraph 40.")).y;
    const point = try Testing.center_of(f.ctx, "timeline");
    try wheel_at(&f, point, -1);
    const up_y = (try label_box(&try f.frame(), "Streamed paragraph 40.")).y;
    try testing.expect(up_y > end_y);
    try testing.expect(f.view.away);
    // The next frames do not pull the view back to the end.
    for (0..3) |_| {
        const box = try label_box(&try f.frame(), "Streamed paragraph 40.");
        try testing.expectEqual(up_y, box.y);
    }
    try wheel_at(&f, point, 1);
    try testing.expectEqual(end_y, (try label_box(&try f.frame(), "Streamed paragraph 40.")).y);
    try testing.expect(!f.view.away);
}

// reference: src/gui/app_center.odin:343-348 (a new composer height draws the frame again with the
// timeline pinned to its end)
test "timeline follow: the end stays at the bottom while the composer grows and shrinks" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    _ = try f.record();
    var gap: ?f32 = null;
    for ([_]u16{ 24, 23, 21, 19, 21, 23, 24 }) |lines| {
        f.lines = lines;
        const result = try f.frame();
        const list_id = f.ctx.find_tag("timeline") orelse return error.TagNotFound;
        const list = f.ctx.box_of(list_id) orelse return error.TagNotFound;
        const last = try label_box(&result, "Streamed paragraph 40.");
        const below = list.y + list.height - (last.y + last.height);
        // The gap under the last line is the same at every height: the end stays pinned.
        try testing.expectEqual(gap orelse below, below);
        gap = below;
        try testing.expect(!try shows(&f, "Scroll to end"));
    }
}

/// A wheel of `dy` rows at `point`, then a frame.
fn wheel_at(f: *MarkdownFrame, point: titan.event.Point, dy: f32) !void {
    try f.renderer.push(.{ .wheel = .{ .position = point, .delta = .{ .x = 0, .y = dy } } });
    _ = try f.record();
}

// reference: src/gui/app_layout.odin:932 (the timeline's scroll region is the whole pane rect
// `r`, its side margins and top pad too) and src/ui/ui.odin:340-349 (the wheel goes to the
// region under the mouse), at the end and at the top of the list.
test "timeline wheel: the pane's side margins and top pad scroll the list at both ends" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    _ = try f.record();
    const list = try tag_box(&f, "timeline");
    const middle = list.y + list.height / 2;
    try testing.expect(list.x >= 8);
    // At the end: the left margin takes the wheel up.
    try wheel_at(&f, .{ .x = list.x - 4, .y = middle }, -10);
    try testing.expect(!try shows(&f, "Streamed paragraph 40."));
    try testing.expect(try shows(&f, "Scroll to end"));
    // The top pad over the list takes it up to the top.
    try wheel_at(&f, .{ .x = list.x + list.width / 2, .y = list.y - 4 }, -500);
    try testing.expect(try shows(&f, "\"Streamed paragraph 1.\""));
    // At the top: the right margin takes the wheel down.
    try wheel_at(&f, .{ .x = list.x + list.width + 4, .y = middle }, 10);
    try testing.expect(!try shows(&f, "\"Streamed paragraph 1.\""));
}

test "timeline selection: a press above a bullet glyph uses its source offset" {
    const body = "- abcdefghi\n- **Cards:** U1, U3 and TOb\n- Next bullet";
    for ([_]f32{ 1, 2 }) |scale| {
        var f = try MarkdownFrame.init(body);
        defer f.deinit();
        f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 480 }, scale));
        f.select = true;
        const drawn = try f.frame();
        const label = try label_box(&drawn, " U1, U3 and TOb");
        const previous = try label_box(&drawn, "abcdefghi");
        const press: titan.event.Point = .{
            .x = label.x + label.width * 4 / " U1, U3 and TOb".len,
            .y = (previous.y + previous.height + label.y) / 2 - 0.25,
        };
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = press,
        } });
        _ = try f.frame();
        const anchor = f.view.selection.anchor orelse return error.MissingSelectionStart;
        try testing.expectEqual("- abcdefghi\n- **Cards:** U1,".len, anchor.byte);
    }
}

const SELECTION_MARKDOWN = "**bold** `inline code` [link](https://example.com/long) plain";

// Use the drawn label boxes, not the source lengths, to put the mouse on each edge.
test "timeline selection: Markdown glyph edges point into the source" {
    var f = try MarkdownFrame.init(SELECTION_MARKDOWN);
    defer f.deinit();
    f.select = true;
    const frame_result = try f.frame();
    const labels = [_][]const u8{ "bold", "inline code", "link", " plain" };
    var boxes: [labels.len]titan.metrics.Rect = undefined;
    for (labels, &boxes) |label, *box| box.* = try label_box(&frame_result, label);
    const first = boxes[0];
    const press: titan.event.Point = .{ .x = first.x, .y = first.center().y };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = press } });
    _ = try f.frame();
    for (labels, boxes) |label, box| {
        const start = std.mem.find(u8, SELECTION_MARKDOWN, label) orelse return error.MissingText;
        const glyph = box.width / @as(f32, @floatFromInt(label.len));
        for (0..label.len + 1) |edge| {
            // Stay just inside this label at a boundary that hides source marks.
            const x = @as(f32, @floatFromInt(edge)) * glyph;
            const point: titan.event.Point = .{
                .x = box.x + std.math.clamp(x, 0.25, box.width - 0.25),
                .y = box.center().y,
            };
            try f.renderer.push(.{ .motion = .{ .position = point, .button = .left } });
            _ = try f.frame();
            const end = f.view.selection.end orelse return error.MissingSelectionEnd;
            try testing.expectEqual(start + edge, end.byte);
        }
    }
}

test "timeline selection: Markdown drag copies all the drawn text" {
    var f = try MarkdownFrame.init(SELECTION_MARKDOWN);
    defer f.deinit();
    f.select = true;
    const drawn = try f.frame();
    const first = try label_box(&drawn, "bold");
    const last = try label_box(&drawn, " plain");
    const press: titan.event.Point = .{ .x = first.x, .y = first.center().y };
    const release: titan.event.Point = .{ .x = last.x + last.width, .y = last.center().y };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = press } });
    try f.renderer.push(.{ .motion = .{ .position = release, .button = .left } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = release,
    } });
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings("bold inline code link plain", f.renderer.clipboard_text());
}

// reference: src/gui/app_select.odin:114-119 (while dragging, the hit test takes the pointer at
// the timeline's edge) and 456-468 (a drag past the top or bottom scrolls that way each frame).
test "timeline selection: a drag past the top edge scrolls the list and keeps the selection" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    f.select = true;
    _ = try f.record();
    _ = try f.record();
    const list = try tag_box(&f, "timeline");
    const from = try label_center(&try f.frame(), "Streamed paragraph 38.");
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    _ = try f.record();
    const above: titan.event.Point = .{ .x = from.x, .y = list.y - 30 };
    try f.renderer.push(.{ .motion = .{ .position = above, .button = .left } });
    for (0..40) |_| _ = try f.record();
    try testing.expect(!try shows(&f, "Streamed paragraph 40."));
    try testing.expect(f.view.selection.anchor != null);
    const end = f.view.selection.end orelse return error.MissingSelectionEnd;
    const anchor = f.view.selection.anchor.?;
    try testing.expect(end.before(anchor));
}

// reference: src/gui/app_center.odin:216-266 (center_floats, draw_float: the arrow-down icon,
// the Small
// label in dim, the surface fill with a border, " · %d queued"; i18n.odin:1805, 1810)
test "timeline follow: the Scroll to end pill has its arrow, outline and queued count" {
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    _ = try f.record();
    try wheel_up(&f);
    const pill = try f.record();
    const card = "color=surface radius=pill tag=scroll_to_end";
    try testing.expect(std.mem.find(u8, pill, card) != null);
    try testing.expect(std.mem.find(u8, pill, "icon=arrow_down") != null);
    try testing.expect(std.mem.find(u8, pill, "role=small color=muted \"Scroll to end\"") != null);
    f.queued = 2;
    try testing.expect(try shows(&f, "\"Scroll to end · 2 queued\""));
}

fn click(f: *MarkdownFrame, point: titan.event.Point) !void {
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    _ = try f.record();
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    _ = try f.record();
}

// reference: src/gui/app_tools.odin:518 (the collapsed title's "+%d lines",
// src/i18n/i18n.odin:2330) and
// app_layout.odin:688 (a click on the row opens and closes it; open: tool_input_block)
test "tool card: a click opens a script row into a fence with Copy and closes it again" {
    const code = "local a = 1\nlocal b = 2\ntext(a + b)";
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local a = 1\\nlocal b = 2\\ntext(a + b)\"},\"output\":\"3\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    const closed = try f.record();
    _ = try text_at(closed, "\"local a = 1\"");
    try testing.expect(std.mem.find(u8, closed, "\"local\"") == null);
    try testing.expect(std.mem.find(u8, closed, "more line") == null);
    const header = try label_center(&try f.frame(), "local a = 1");
    try click(&f, header);
    const open = try f.record();
    try testing.expect(std.mem.find(u8, open, "\"local\"") != null);
    try testing.expect(f.ctx.find_tag("markdown_fence") != null);
    try show_actions(&f);
    try click(&f, try Testing.center_of(f.ctx, "code_copy"));
    _ = try f.record();
    try testing.expectEqualStrings(code, f.renderer.clipboard_text());
    try click(&f, header);
    const again = try f.record();
    try testing.expect(std.mem.find(u8, again, "\"local\"") == null);
    _ = try text_at(again, "\"local a = 1\"");
}

test "timeline selection: copy the displayed script and its output separately" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        // A color at the end keeps the lines before it in one run each.
        "\"args\":{\"code\":\"x=1\\ny=2\\nz()\"}," ++
            "\"x-ymir/highlight\":[{\"field\":\"args.code\",\"spans\":[[8,3,5]]}]," ++
            "\"output\":\"\\u001b[32mresult\\u001b[0m\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    f.select = true;
    try expect_tool_selection(&f, "x = 1", 0, 5, false);
    // Only the interior bytes of the green span: neither ANSI escapes nor script bytes.
    try expect_tool_selection(&f, "result", 1, 5, true);
    try show_actions(&f);
    try testing.expect(std.mem.find(u8, try f.record(), "Show as executed") == null);
}

test "timeline selection: a raw input range may extend past the output" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"first\\nsecond_line\"},\"output\":\"ok\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    f.select = true;
    try expect_tool_selection(&f, "second_line", 1, 10, false);
}

// no reference test: user report 2026-12-05 (a right-click menu stayed open after a click
//   elsewhere); the selection takes the press before the menu reads it.
test "timeline selection menu: Escape and a press on the text outside the card close it" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"first\\nsecond_line\"},\"output\":\"ok\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    f.select = true;
    for ([_]bool{ false, true }) |outside| {
        const drawn = try f.frame();
        const box = try label_box(&drawn, "second_line");
        const start: titan.event.Point = .{ .x = box.x + 1, .y = box.center().y };
        const end: titan.event.Point = .{ .x = box.x + box.width - 1, .y = start.y };
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = start,
        } });
        try f.renderer.push(.{ .motion = .{ .position = end, .button = .left } });
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = end,
        } });
        _ = try f.frame();
        try f.renderer.push(.{ .mouse = .{ .button = .right, .action = .press, .position = end } });
        _ = try f.frame();
        try testing.expect(f.view.ctx_menu.open);
        try testing.expect(f.ctx.find_tag("ctx_menu") != null);
        if (outside) {
            // A press on the text left of the card, where the selection takes it first.
            const card = f.ctx.box_of(f.ctx.find_tag("ctx_menu").?).?;
            try testing.expect(start.x < card.x);
            try click(&f, start);
        } else {
            try f.renderer.push(.{ .key = .{ .code = .escape } });
            _ = try f.frame();
        }
        _ = try f.frame();
        try testing.expect(!f.view.ctx_menu.open);
        try testing.expect(f.ctx.find_tag("ctx_menu") == null);
    }
}

fn expect_tool_selection(
    f: *MarkdownFrame,
    label: []const u8,
    lo: usize,
    hi: usize,
    menu: bool,
) !void {
    const drawn = try f.frame();
    const box = try label_box(&drawn, label);
    const cell = box.width / @as(f32, @floatFromInt(label.len));
    const start: titan.event.Point = .{
        .x = box.x + cell * @as(f32, @floatFromInt(lo)),
        .y = box.center().y,
    };
    const end: titan.event.Point = .{
        .x = box.x + cell * @as(f32, @floatFromInt(hi)),
        .y = start.y,
    };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try f.renderer.push(.{ .motion = .{ .position = end, .button = .left } });
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = end } });
    if (menu) {
        // The left press of the drag clears the focus at the end of its frame when nothing
        // takes it: the menu opens in a frame of its own, as a right-click after a drag does.
        _ = try f.frame();
        try f.renderer.push(.{ .mouse = .{ .button = .right, .action = .press, .position = end } });
        _ = try f.frame();
        try testing.expect(f.view.ctx_menu.open);
        // A pointer open lights no row: Down lights Copy, Enter picks it.
        try f.renderer.push(.{ .key = .{ .code = .down } });
        _ = try f.frame();
        try f.renderer.push(.{ .key = .{ .code = .enter } });
    } else {
        try f.renderer.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'c',
            .mods = .{ .super = true },
        } });
    }
    const painted = try f.frame();
    try testing.expectEqualStrings(label[lo..hi], f.renderer.clipboard_text());
    var selected = false;
    for (painted.commands) |cmd| {
        if (cmd.kind != .rectangle) continue;
        if (!std.meta.eql(cmd.kind.rectangle.color, f.ctx.options.theme.rgba(.text_selection))) {
            continue;
        }
        try testing.expect(cmd.box.contains(box.center()));
        selected = true;
    }
    try testing.expect(selected);
}

/// Scripts wrap their output from the start; this draws its lines uncut, as `w` does.
fn unwrap_output(f: *MarkdownFrame, row: u32) void {
    f.view.output_wrap_set.set(row);
    f.view.output_wrap.unset(row);
}

/// Scrolls the chat down, with the pointer at `margin`, until the whole box of the output shows.
fn scroll_to_output(f: *MarkdownFrame, margin: titan.metrics.Point) !void {
    const list = try tag_box(f, "timeline");
    for (0..80) |_| {
        if (f.ctx.find_tag("tool_output") != null) {
            const box = try tag_box(f, "tool_output");
            if (box.y + box.height < list.y + list.height - 1) return;
        }
        try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = 1 } } });
        for (0..2) |_| _ = try f.frame();
    }
    return error.OutputNotShown;
}

/// Puts the pointer on the title of the code of an open script, which shows its actions.
fn show_actions(f: *MarkdownFrame) !void {
    _ = try f.record();
    const tag = if (f.ctx.find_tag("script_section") != null) "script_section" else "script_head";
    try f.renderer.move_to(f.ctx, tag);
    for (0..2) |_| _ = try f.record();
}

// The formatted layout shows in the card; Copy gives the exact source that ran.
test "script card: the layout shows and Copy gives the exact source" {
    const code = "local a={1,b=[=x[ k  ]=x]}  -- c\n\n\ttext(a)\n";
    var f = try MarkdownFrame.init_tool(
        "codemode",
        // `executed` is the server's own form of the statements: it is not the source.
        "\"args\":{\"code\":\"local a={1,b=[=x[ k  ]=x]}  -- c\\n\\n\\ttext(a)\\n\"}," ++
            "\"executed\":\"other()\",\"output\":\"done\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();
    var shown: std.ArrayList(u8) = .empty;
    defer shown.deinit(gpa);
    const source = f.view.input_source(f.timeline.row(0));
    const text = f.view.selection_text(f.timeline.row(0), source).?;
    for (f.view.row_lines(0)) |line| {
        if (line.kind != .code or !line.input) continue;
        if (shown.items.len > 0) try shown.append(gpa, '\n');
        try shown.appendSlice(gpa, text[line.start..][0..line.len]);
    }
    const expected = "local a = {1, b = [=x[ k  ]=x]} -- c\ntext(a)";
    // The end of the last line has no line of its own.
    try testing.expectEqualStrings(std.mem.trimEnd(u8, expected, "\n"), shown.items);
    try show_actions(&f);
    try testing.expect(std.mem.find(u8, try f.record(), "Show as executed") == null);
    try click(&f, try Testing.center_of(f.ctx, "code_copy"));
    _ = try f.record();
    try testing.expectEqualStrings(code, f.renderer.clipboard_text());
}

test "script card: a source with a syntax error shows as executed, with no switch" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local a={\\nx = = 1\"},\"output\":\"done\"",
        "failed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const open = try f.record();
    _ = try text_at(open, "x = = 1");
    // The other actions show, so the switch would show too.
    try show_actions(&f);
    const actions = try f.record();
    try testing.expect(f.ctx.find_tag("code_wrap") != null);
    try testing.expect(std.mem.find(u8, actions, "\"No wrap\"") == null);
    try testing.expect(std.mem.find(u8, actions, "Show as executed") == null);
}

/// The lines of the fence of row 0 that have the bar of a failed statement.
fn failed_lines(f: *MarkdownFrame) !u32 {
    const result = try f.frame();
    const card = try tag_box(f, "markdown_fence");
    var bars: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind == .text or cmd.box.width != 3 or cmd.box.height < 8) continue;
        if (cmd.box.y >= card.y and cmd.box.y < card.y + card.height) bars += 1;
    }
    return bars;
}

test "script card: the failed statement has its mark in both views, on all of its lines" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local a = 1\\ntext(git{x=1,\\n y=2})\\nb()\"}," ++
            "\"result\":{\"error_line\":2,\"stopped\":false},\"error\":\"boom\"",
        "failed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    try show_actions(&f);
    // text(git{x = 1, y = 2})
    try testing.expectEqual(1, try failed_lines(&f));
    // No line is known: no mark.
    var g = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"text(1)\"},\"result\":{\"error_line\":0},\"error\":\"boom\"",
        "failed",
    );
    defer g.deinit();
    try open_group(&g);
    g.view.set_open(0, true);
    _ = try g.record();
    try testing.expectEqual(0, try failed_lines(&g));
}

test "script card: a stop is quiet, a time limit or a run limit is a failure with its reason" {
    const Case = struct { result: []const u8, word: ?[]const u8, failure: bool };
    const cases = [_]Case{
        .{
            .result = "\"stop_reason\":\"cancelled\"",
            .word = "color=muted \"stopped\"",
            .failure = false,
        },
        .{
            .result = "\"stop_reason\":\"steered\"",
            .word = "color=muted \"stopped\"",
            .failure = false,
        },
        .{
            .result = "\"stop_reason\":\"timed_out\"",
            .word = "color=danger \"✕ timed out\"",
            .failure = true,
        },
        .{
            .result = "\"stop_reason\":\"run_limit\"",
            .word = "color=danger \"✕ limit reached\"",
            .failure = true,
        },
        // No reason, a reason of a newer server and a value of another type: a plain failure.
        .{ .result = "\"stop_reason\":null", .word = null, .failure = true },
        .{ .result = "\"ms\":1", .word = null, .failure = true },
        .{ .result = "\"stop_reason\":\"new_reason\"", .word = null, .failure = true },
        .{ .result = "\"stop_reason\":true", .word = null, .failure = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("{s}\n", .{case.result});
        const fields = try gpa.print(
            "\"args\":{{\"code\":\"text(1)\"}},\"result\":{{{s}}},\"error\":\"why\"",
            .{case.result},
        );
        defer gpa.free(fields);
        var f = try MarkdownFrame.init_tool("codemode", fields, "failed");
        defer f.deinit();
        _ = try f.record();
        f.view.set_open(0, true);
        const drawn = try f.record();
        errdefer std.debug.print("{s}\n", .{drawn});
        try testing.expectEqual(case.failure, std.mem.find(u8, drawn, "color=danger \"✕ ") != null);
        const output = if (case.failure) "color=danger_text \"why\"" else "color=muted \"why\"";
        try testing.expect(std.mem.find(u8, drawn, output) != null);
        if (case.word) |word| {
            try testing.expect(std.mem.find(u8, drawn, word) != null);
        } else for ([_][]const u8{ "stopped", "timed out", "limit reached" }) |word| {
            try testing.expect(std.mem.find(u8, drawn, word) == null);
        }
    }
}

test "script card: an old call that the end of its turn closed does not say who stopped it" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"text(1)\"},\"error\":\"interrupted\"",
        "failed",
    );
    defer f.deinit();
    const drawn = try f.record();
    try testing.expect(std.mem.find(u8, drawn, "\"stopped\"") == null);
    try testing.expect(std.mem.find(u8, drawn, "color=danger \"✕ failed\"") != null);
    // The header has its chevron with no pointer on the row.
    try testing.expect(std.mem.find(u8, drawn, "icon=chevron_right") != null);
}

test "script card: an open script whose layout was dropped has its code when it comes back" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const arena = f.arena.allocator();
    const count: u32 = timeline_view.LUA_DISPLAYS_MAX + 12;
    var json: std.Io.Writer.Allocating = .init(arena);
    try json.writer.writeAll("{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1},\"items\":[");
    // A failed call is not folded into a group.
    for (0..count) |index| try json.writer.print(
        "{s}{{\"id\":\"t{d}\",\"kind\":\"tool_call\",\"status\":\"failed\",\"data\":{{" ++
            "\"tool\":\"codemode\",\"args\":{{\"code\":\"local code_{d}={{1}}\"}}," ++
            "\"error\":\"why\"}}}}",
        .{ if (index == 0) "" else ",", index, index },
    );
    try json.writer.writeAll("]}");
    try f.load(json.written());
    _ = try f.record();
    for (0..count) |index| f.view.set_open(@intCast(index), true);
    _ = try f.record();
    try testing.expect(!f.view.lua_displays.contains(0));

    f.view.goto_row(0);
    _ = try f.record();
    const drawn = try f.record();
    errdefer std.debug.print("{s}\n", .{drawn});
    // The space is of the layout: the source has none.
    try testing.expect(std.mem.find(u8, drawn, "\"code_0 \"") != null);
    try testing.expect(f.view.lua_displays.count() <= timeline_view.LUA_DISPLAYS_MAX);
}

test "script card: a script is laid out once for each source, not for each frame" {
    var code: std.ArrayList(u8) = .empty;
    defer code.deinit(gpa);
    try code.appendSlice(gpa, "\"args\":{\"code\":\"");
    for (0..2000) |i| try code.print(gpa, "text({d})\\n", .{i});
    try code.appendSlice(gpa, "\"},\"output\":\"done\"");
    var f = try MarkdownFrame.init_tool("codemode", code.items, "completed");
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();
    const shown = f.view.lua_displays.getPtr(0) orelse return error.NoLayout;
    try testing.expectEqual(2000, std.mem.count(u8, shown.script.text, "\n") + 1);
    // A new layout would not have this range, so it shows that the entry stays.
    const marker: ymir_client.lua_format.Range = .{ .start = 7, .end = 9 };
    shown.failed.set(.formatted, marker);
    for (0..3) |_| _ = try f.record();
    const after = f.view.lua_displays.getPtr(0) orelse return error.NoLayout;
    try testing.expectEqualDeep(@as(?@TypeOf(marker), marker), after.failed.get(.formatted));
}

/// A codemode row with a script of two lines, an output, and one nested edit whose patch has
/// a hunk header and 30 added lines `+x1` to `+x30`.
fn init_patch_script() !MarkdownFrame {
    var patch: std.ArrayList(u8) = .empty;
    defer patch.deinit(gpa);
    try patch.appendSlice(gpa, "@@ -0,0 +1,30 @@\\n");
    for (1..31) |n| try patch.print(gpa, "+x{d}\\n", .{n});
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(gpa);
    try fields.print(gpa, "\"args\":{{\"code\":\"edit{{path=\\\"a.zig\\\"}}\\n" ++
        "local b = 2\"}},\"output\":\"Build Summary: 3 of 3 steps\"," ++
        "\"x-ymir/call_id\":\"c_1\",\"result\":{{\"nestedCalls\":{{\"calls\":[" ++
        "{{\"id\":\"c_1/1\",\"name\":\"edit\",\"status\":\"ok\"," ++
        "\"arguments\":{{\"path\":\"a.zig\"}},\"details\":{{\"patch\":\"{s}\"}}}}]," ++
        "\"complete\":true}}}}", .{patch.items});
    var f = try MarkdownFrame.init_tool("codemode", fields.items, "completed");
    errdefer f.deinit();
    // Tall enough for the whole row open: the script, all the patch and the output.
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1600 }, 1));
    f.lines = 80;
    return f;
}

// no reference test: `git grep -n "more line" a0301b53d -- src/gui src/i18n` finds only the
// title's "+%d lines" (app_tools.odin:518); the reference draws no patch in a tool row.
test "tool card: a click on a patch's hidden-line count shows the patch, not the script" {
    var f = try init_patch_script();
    defer f.deinit();
    try open_group(&f);
    const closed = try f.record();
    try testing.expect(std.mem.find(u8, closed, "\"Showing 22 of 30 lines\"") != null);
    try testing.expect(std.mem.find(u8, closed, "\"▾ Show all 30 lines\"") != null);
    try testing.expect(std.mem.find(u8, closed, "\"x30\"") == null);
    try click(&f, try label_center(&try f.frame(), "▾ Show all 30 lines"));
    const shown = try f.record();
    try testing.expect(std.mem.find(u8, shown, "\"x30\"") != null);
    try testing.expect(std.mem.find(u8, shown, "\"Showing all 30 lines\"") != null);
    try testing.expect(std.mem.find(u8, shown, "\"▴ Show 22 lines\"") != null);
    try testing.expect(std.mem.find(u8, shown, "more lines") == null);
    try testing.expect(std.mem.find(u8, shown, "\"local\"") == null);
    try testing.expect(std.mem.find(u8, shown, "Build Summary") == null);
}

/// The x of each drawn diff sign "+" in the success color, in the order drawn.
fn sign_xs(recorded: []const u8, out: *[8]f32) !u32 {
    var count: u32 = 0;
    var lines = std.mem.splitScalar(u8, recorded, '\n');
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, line, "role=mono color=success \"+\"")) continue;
        const rest = std.mem.trimStart(u8, line, " ");
        if (!std.mem.startsWith(u8, rest, "text ")) continue;
        const end = std.mem.findScalar(u8, rest, ',') orelse return error.NoComma;
        if (count == out.len) return error.TooManySigns;
        out[count] = try std.fmt.parseFloat(f32, rest["text ".len..end]);
        count += 1;
    }
    return count;
}

// no reference test: `git grep -n add_bg a0301b53d -- src/gui` finds no diff in a chat row; the
// reference draws each diff row from one gutter x at every place (app_diff.odin:1054-1064,
// app_diff_sel.odin:47-49).
test "tool card: a direct edit's diff and a script's nested edit's diff put the sign at one x" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1200 }, 1));
    f.lines = 60;
    try f.load(
        \\{"snapshot_seq":3,"session":{"id":"s","status":"idle","last_seq":3},"items":[
        \\ {"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\  "args":{"path":"a.zig"},"output":"ok","x-ymir/call_id":"c_1",
        \\  "result":{"path":"a.zig","patch":"@@ -1 +1 @@\n-one\n+two\n"}}},
        \\ {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"Next."}},
        \\ {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"codemode",
        \\  "args":{"code":"edit{path=\"ui/app/x.zig\"}"},"output":"done",
        \\  "x-ymir/call_id":"c_2"}},
        \\ {"id":"i_4","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\  "args":{"path":"ui/app/x.zig"},"parent":"i_3","x-ymir/call_id":"c_2/1",
        \\  "result":{"path":"ui/app/x.zig",
        \\   "patch":"@@ -120,3 +120,4 @@\n fn a() void {}\n+fn c() void {}\n"}}}
        \\]}
    );
    for (0..3) |_| try open_group(&f);
    const rec = try f.record();
    try testing.expect(std.mem.find(u8, rec, "color=success \"+\"") != null);
    try testing.expect(std.mem.find(u8, rec, "tag=cm_inline_diff") != null);
    try testing.expect(std.mem.find(u8, rec, "\"Open in Diff ↗\"") != null);
}

// reference: src/gui/app_layout.odin:688 (a click on the row opens it; open: tool_input_block,
// app_layout.odin:740-741 tool_output_block)
test "tool card: a click on a patched script row's line still opens the whole row" {
    var f = try init_patch_script();
    defer f.deinit();
    try open_group(&f);
    try click(&f, try Testing.center_of(f.ctx, "script_head"));
    const open = try f.record();
    try testing.expect(std.mem.find(u8, open, "\"local\"") != null);
    try testing.expect(std.mem.find(u8, open, "Build Summary") != null);
    try testing.expect(std.mem.find(u8, open, "\"x30\"") != null);
    try testing.expect(std.mem.find(u8, open, "more lines") == null);
}

/// A frame of a script `t` with `calls` nested read calls `r<n>` (path `f<n>.zig`).
fn script_card_frame(calls: u32, output: []const u8) !MarkdownFrame {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    errdefer f.deinit();
    const arena = f.arena.allocator();
    var items: std.ArrayList(u8) = .empty;
    try items.print(arena, "{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"local a = 1\\ntext(a)\"}}," ++
        "\"output\":{f},\"x-ymir/call_id\":\"c1\"}}}}", .{std.json.fmt(output, .{})});
    for (1..calls + 1) |n| {
        try items.print(arena, ",{{\"id\":\"r{d}\",\"kind\":\"tool_call\"," ++
            "\"status\":\"completed\",\"data\":{{\"tool\":\"read\"," ++
            "\"args\":{{\"path\":\"f{d}.zig\"}},\"parent\":\"t\"," ++
            "\"x-ymir/call_id\":\"c1/{d}\"}}}}", .{ n, n, n });
    }
    const json = try arena.print("{{\"snapshot_seq\":1," ++
        "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
        "\"items\":[{s}]}}", .{items.items});
    try f.load(json);
    return f;
}

fn text_at(output: []const u8, text: []const u8) !usize {
    return std.mem.find(u8, output, text) orelse error.TextNotShown;
}

// The titles of the calls and of the output are the user's decisions in lessons 126 and 132; the
// order and the closed list of calls are the user's decision of 2026-12-23.
test "script card: Code, then Executed calls (N) that starts closed, then Output" {
    var f = try script_card_frame(2, "one done");
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const open = try f.record();
    const code = try text_at(open, "\"local\"");
    const calls = try text_at(open, "\"Executed calls (2)\"");
    const title = try text_at(open, "\"Output\"");
    const body = try text_at(open, "\"one done\"");
    try testing.expect(code < calls);
    try testing.expect(calls < title and title < body);
    try testing.expectEqual(0, std.mem.count(u8, open, "icon=dot"));
    try testing.expect(std.mem.find(u8, open, "\"Show all\"") == null);
    try click(&f, try label_center(&try f.frame(), "Executed calls (2)"));
    const calls_open = try f.record();
    const first = try text_at(calls_open, "\"f1.zig\"");
    const second = try text_at(calls_open, "\"f2.zig\"");
    try testing.expect(first < second);
    try testing.expect(second < try text_at(calls_open, "\"Output\""));
    try testing.expectEqual(2, std.mem.count(u8, calls_open, "icon=dot"));
    _ = try text_at(calls_open, "\"one done\"");
    try click(&f, try label_center(&try f.frame(), "Output"));
    const output_closed = try f.record();
    try testing.expect(std.mem.find(u8, output_closed, "\"one done\"") == null);
    _ = try text_at(output_closed, "\"Executed calls (2)\"");
}

test "script card: one line, then its summary, then the code and the raw output" {
    const output = "ok: true\nnet: 2 files +14 -3: a.zig +10 -3, b.zig +4 -0";
    var f = try script_card_frame(2, output);
    defer f.deinit();
    try open_group(&f);
    const line = "\"Edit 2 files (+14 -3)\"";
    const raw = [_][]const u8{ "\"local\"", "\"Output\"", "\"ok: true\"" };
    const compact = try f.record();
    _ = try text_at(compact, line);
    for (raw ++ [_][]const u8{ "\"Files\"", "Show script" }) |text| {
        try testing.expect(std.mem.find(u8, compact, text) == null);
    }

    const header = try label_center(&try f.frame(), "Edit 2 files (+14 -3)");
    try click(&f, header);
    const open = try f.record();
    _ = try text_at(open, "\"local\"");
    _ = try text_at(open, "\"Executed calls (2)\"");
    _ = try text_at(open, "\"Output\"");
    _ = try text_at(open, "\"Structured\"");
    _ = try text_at(open, "\"Raw fx2\"");
    _ = try text_at(open, "\"✓ true\"");

    try click(&f, try label_center(&try f.frame(), "Raw fx2"));
    const raw_view = try f.record();
    for (raw) |text| _ = try text_at(raw_view, text);

    try click(&f, try label_center(&try f.frame(), "Structured"));
    const struct_view = try f.record();
    _ = try text_at(struct_view, "\"✓ true\"");

    try click(&f, try label_center(&try f.frame(), "Edit 2 files (+14 -3)"));
    const closed = try f.record();
    try testing.expect(std.mem.find(u8, closed, "\"Output\"") == null);
    _ = try text_at(closed, line);
    // The keys take the same steps, and a jump into the row shows all of it.
    f.view.cursor = 0;
    f.view.key(&f.timeline, .enter);
    try testing.expectEqual(.summary, f.view.disclosure(0));
    f.view.key(&f.timeline, .show_all);
    try testing.expectEqual(.full, f.view.disclosure(0));
    f.view.key(&f.timeline, .enter);
    try testing.expectEqual(.compact, f.view.disclosure(0));
    f.view.set_open(0, true);
    try testing.expectEqual(.full, f.view.disclosure(0));
}

test "script card: a find in the output of an open summary shows the raw output" {
    var f = try script_card_frame(2, "an output that is longer than the code\ndone");
    defer f.deinit();
    try open_group(&f);
    try click(&f, try Testing.center_of(f.ctx, "script_head"));
    try testing.expectEqual(.summary, f.view.disclosure(0));
    const query = "done";
    @memcpy(f.view.find.query[0..query.len], query);
    f.view.find.len = query.len;
    f.view.find.shown = true;
    _ = try f.frame();
    try testing.expectEqual(.full, f.view.disclosure(0));
    // The jump opens it once: later frames leave the row as it is.
    _ = try f.frame();
    try testing.expectEqual(.full, f.view.disclosure(0));
    try testing.expect(std.mem.find(u8, try f.record(), "\"Output\"") != null);
}

// reference: src/gui/app_tool_groups.odin:29-31 (groupable: a tool item; its nested calls live
// in that item and draw under it, app_layout.odin:710-731, never as a group of their own)
test "script card: the calls of a script that is not in a group stay under it" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"idle\"," ++
        "\"last_seq\":1},\"items\":[{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
        "\"data\":{\"tool\":\"codemode\",\"args\":{\"code\":\"text(1)\"},\"output\":\"boom\"}}," ++
        "{\"id\":\"r1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{\"tool\":" ++
        "\"read\",\"args\":{\"path\":\"f1.zig\"},\"parent\":\"t\"}}," ++
        "{\"id\":\"r2\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{\"tool\":" ++
        "\"bash\",\"args\":{\"command\":\"make\"},\"parent\":\"t\"}}]}");
    const closed = try f.record();
    try testing.expect(std.mem.find(u8, closed, "Work · 0 tools") == null);
    try testing.expect(std.mem.find(u8, closed, "Show Work") == null);
    // Closed, the line of the script says what its calls did.
    _ = try text_at(closed, "\"1 command · 1 read\"");
    try testing.expectEqual(0, std.mem.count(u8, closed, "icon=dot"));
    f.view.set_open(0, true);
    f.view.calls_open.set(0);
    const open = try f.record();
    _ = try text_at(open, "\"f1.zig\"");
    _ = try text_at(open, "\"make\"");
    try testing.expectEqual(2, std.mem.count(u8, open, "icon=dot"));
}

test "script card: an open script lists its newest 8 calls, then the count of the others" {
    var f = try script_card_frame(10, "x");
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1000 }, 1));
    f.lines = 60;
    try open_group(&f);
    f.view.set_open(0, true);
    const closed = try f.record();
    try testing.expectEqual(0, std.mem.count(u8, closed, "icon=dot"));
    try testing.expect(std.mem.find(u8, closed, "earlier calls") == null);
    try click(&f, try label_center(&try f.frame(), "Executed calls (10)"));
    const newest = try f.record();
    const last = try text_at(newest, "\"f10.zig\"");
    const others = try text_at(newest, "\"Show 2 earlier calls\"");
    try testing.expect(last < others and others < try text_at(newest, "\"Output\""));
    try testing.expect(std.mem.find(u8, newest, "\"f2.zig\"") == null);
    _ = try text_at(newest, "\"f3.zig\"");
    try testing.expectEqual(8, std.mem.count(u8, newest, "icon=dot"));
    try click(&f, try label_center(&try f.frame(), "Show 2 earlier calls"));
    const all = try f.record();
    _ = try text_at(all, "\"f1.zig\"");
    try testing.expectEqual(10, std.mem.count(u8, all, "icon=dot"));
    try click(&f, try label_center(&try f.frame(), "Show less"));
    try testing.expectEqual(8, std.mem.count(u8, try f.record(), "icon=dot"));
}

// reference: src/gui/app_tools.odin:715-718 (taller than TOOL_OUT_MAX_H: Show all, then
// Show less, i18n.odin:2328, 2331), 906-910 (Copy copies the output, then "Copied", i18n.odin:874)
test "script card: a tall output shows its end, Show all shows the rest, Copy copies it" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (1..41) |n| try lines.print(gpa, "{s}line {d}", .{ if (n == 1) "" else "\n", n });
    var f = try script_card_frame(0, lines.items);
    defer f.deinit();
    // Room for the whole output.
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1400 }, 1));
    f.lines = 80;
    try open_group(&f);
    f.view.set_open(0, true);
    const short = try f.record();
    try testing.expect(std.mem.find(u8, short, "\"Executed calls") == null);
    _ = try text_at(short, "\"Output\"");
    _ = try text_at(short, "\"line 25\"");
    _ = try text_at(short, "\"line 40\"");
    try testing.expect(std.mem.find(u8, short, "\"line 24\"") == null);
    try testing.expect(std.mem.find(u8, short, "\"line 1\"") == null);
    try click(&f, try label_center(&try f.frame(), "Show all"));
    const full = try f.record();
    _ = try text_at(full, "\"line 1\"");
    _ = try text_at(full, "\"Show less\"");
    // The pointer is on the card, so its other actions show too.
    _ = try f.record();
    try click(&f, try Testing.center_of(f.ctx, "output_copy"));
    _ = try f.record();
    // The test renderer keeps the start of a copy.
    const kept = @min(lines.items.len, titan.testing.clipboard_bytes_max);
    try testing.expectEqualStrings(lines.items[0..kept], f.renderer.clipboard_text());
    try testing.expect(std.mem.find(u8, try f.record(), "icon=check") != null);
}

/// The JSON of a script item: `data` has its fields after `tool`.
fn script_item(
    arena: std.mem.Allocator,
    id: []const u8,
    status: []const u8,
    data: []const u8,
) ![]const u8 {
    return arena.print("{{\"id\":\"{s}\",\"kind\":\"tool_call\",\"status\":\"{s}\"," ++
        "\"data\":{{\"tool\":\"codemode\",{s}}}}}", .{ id, status, data });
}

/// A chat of `items` in a window with room for two open cards.
fn script_chat(items: []const []const u8) !MarkdownFrame {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    errdefer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 760, .height = 1400 }, 1));
    f.lines = 80;
    const arena = f.arena.allocator();
    try f.load(try arena.print("{{\"snapshot_seq\":1,\"session\":" ++
        "{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}},\"items\":[{s}]}}", .{
        try std.mem.join(arena, ",", items),
    }));
    return f;
}

/// How often `text` draws as one run between the heights `top` and `bottom`.
fn count_text(f: *MarkdownFrame, text: []const u8, top: f32, bottom: f32) !u32 {
    const drawn = try f.frame();
    var count: u32 = 0;
    for (drawn.commands) |cmd| {
        if (cmd.kind != .text or !std.mem.eql(u8, drawn.bytes(cmd.kind.text.text), text)) continue;
        if (cmd.box.y >= top and cmd.box.y < bottom) count += 1;
    }
    return count;
}

test "script card: closed, each state is one line, and a failure adds its reason and code" {
    const Case = struct {
        status: []const u8,
        data: []const u8,
        shows: []const []const u8,
        hides: []const []const u8 = &.{},
        lines: u32 = 1,
    };
    const code = "\"args\":{\"code\":\"local a = 1\\nfail(a)\"}";
    const cases = [_]Case{
        .{
            .status = "running",
            .data = code,
            .shows = &.{ "color=accent \"● Running…\"", "\"local a = 1\"" },
            .hides = &.{ "icon=close", "icon=square" },
        },
        .{
            .status = "completed",
            .data = code ++ ",\"output\":\"fine\",\"duration_ms\":1200",
            .shows = &.{ "\"✓ 1.2s\"", "\"local a = 1\"" },
            .hides = &.{ "script_state", "icon=close", "\"fine\"" },
        },
        .{
            .status = "failed",
            .data = code ++ ",\"result\":{\"error_line\":2}," ++
                "\"error\":\"my text\\n\\n[script error]\\nline 2: no a\"",
            .shows = &.{
                "color=danger \"✕ failed\"",
                "color=danger_text \"line 2: no a\"",
                "role=mono color=text \"fail(a)\"",
            },
            .hides = &.{"\"my text\""},
            .lines = 3,
        },
        .{
            .status = "failed",
            .data = code ++ ",\"result\":{\"stop_reason\":\"timed_out\"}," ++
                "\"error\":\"my text\\n\\n[stopped]\\ntimed out after 30 s\"",
            .shows = &.{
                "color=danger \"✕ timed out\"",
                "color=danger_text \"timed out after 30 s\"",
            },
            .hides = &.{"\"my text\""},
            .lines = 2,
        },
        .{
            .status = "failed",
            .data = code ++ ",\"result\":{\"stop_reason\":\"run_limit\"}," ++
                "\"error\":\"[stopped]\\nthe run limit\"",
            .shows = &.{ "color=danger \"✕ limit reached\"", "color=danger_text \"the run limit\"" },
            .lines = 2,
        },
        .{
            .status = "failed",
            .data = code ++ ",\"result\":{\"stop_reason\":\"cancelled\"}," ++
                "\"error\":\"[stopped]\\nby the user\"",
            .shows = &.{ "color=muted \"stopped\"", "icon=square" },
            .hides = &.{ "icon=close", "\"by the user\"" },
        },
    };
    for (cases, 0..) |case, index| {
        errdefer std.debug.print("case {d}\n", .{index});
        var f = try MarkdownFrame.init_tool("codemode", case.data, case.status);
        defer f.deinit();
        _ = try f.record();
        try open_group(&f);
        const drawn = try f.record();
        errdefer std.debug.print("{s}\n", .{drawn});
        for (case.shows) |text| _ = try text_at(drawn, text);
        for (case.hides) |text| {
            errdefer std.debug.print("shown: {s}\n", .{text});
            try testing.expect(std.mem.find(u8, drawn, text) == null);
        }
        try testing.expectEqual(case.lines, f.view.row_lines(0).len);
    }
}

test "script card: Up and Down stop only on the calls that show" {
    var f = try script_card_frame(10, "x");
    defer f.deinit();
    f.lines = 60;
    try open_group(&f);
    f.view.cursor = 0;
    f.view.key(&f.timeline, .down);
    // Closed, no call shows: the cursor passes all ten to the end of the chat.
    try testing.expectEqual(null, f.view.cursor);
    f.view.key(&f.timeline, .up);
    try testing.expectEqual(0, f.view.cursor.?);
    f.view.set_open(0, true);
    f.view.calls_open.set(0);
    _ = try f.frame();
    f.view.key(&f.timeline, .down);
    try testing.expectEqual(3, f.view.cursor.?);
    f.view.key(&f.timeline, .up);
    try testing.expectEqual(0, f.view.cursor.?);
    // The list closes under the cursor: the script has it.
    f.view.cursor = 5;
    f.view.calls_open.unset(0);
    _ = try f.frame();
    try testing.expectEqual(0, f.view.cursor.?);
}

test "script card: the actions show in the one card that has the pointer or the keyboard" {
    var setup: std.heap.ArenaAllocator = .init(gpa);
    defer setup.deinit();
    const data = "\"args\":{\"code\":\"local a={1}\"},\"error\":\"one\\ntwo\"";
    var f = try script_chat(&.{
        try script_item(setup.allocator(), "a", "failed", data),
        try script_item(setup.allocator(), "b", "failed", data),
    });
    defer f.deinit();
    for (0..2) |row| f.view.set_open(@intCast(row), true);
    for (0..2) |_| _ = try f.record();
    var heads: [2]f32 = undefined;
    var head_count: u32 = 0;
    const drawn = try f.frame();
    var last_line: titan.metrics.Rect = undefined;
    for (drawn.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, drawn.bytes(cmd.kind.text.text), "local a={1}")) {
            heads[head_count] = cmd.box.y;
            head_count += 1;
        }
        if (std.mem.eql(u8, drawn.bytes(cmd.kind.text.text), "two")) last_line = cmd.box;
    }
    try testing.expectEqual(2, head_count);
    const end = 1400;
    const title = try tag_box(&f, "script_section");
    const copy_glyph = titan.command.Icon.copy.glyph();
    // Workbench v2 keeps quiet wrap + copy icon buttons always visible in each card header & output bar.
    try testing.expectEqual(4, try count_text(&f, copy_glyph, 0, end));
    try testing.expectEqual(0, try count_text(&f, "Copy", 0, end));
    try testing.expectEqual(0, try count_text(&f, "No wrap", 0, end));
    try testing.expectEqual(0, try count_text(&f, "Show as executed", 0, end));
    // Hovering a card keeps the section title stable.
    try f.renderer.push(.{ .motion = .{ .position = last_line.center() } });
    for (0..2) |_| _ = try f.record();
    try testing.expectEqual(title, try tag_box(&f, "script_section"));
}

test "script card: s copies the source, c the output, and an empty output copies nothing" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local a={1}\"},\"error\":\"one\\ntwo\"",
        "failed",
    );
    defer f.deinit();
    f.focused = true;
    f.view.cursor = 0;
    f.view.set_open(0, true);
    _ = try f.record();
    f.view.key(&f.timeline, .copy_code);
    _ = try f.record();
    try testing.expectEqualStrings("local a={1}", f.renderer.clipboard_text());
    try testing.expect(std.mem.find(u8, try f.record(), "icon=check") != null);
    f.view.key(&f.timeline, .copy);
    _ = try f.record();
    try testing.expectEqualStrings("one\ntwo", f.renderer.clipboard_text());

    var g = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local a={1}\"},\"output\":\"(no output)\"",
        "completed",
    );
    defer g.deinit();
    try open_group(&g);
    g.focused = true;
    g.view.cursor = 0;
    g.view.set_open(0, true);
    const open = try g.record();
    _ = try text_at(open, "\"Output (none)\"");
    try testing.expect(std.mem.find(u8, open, "\"(no output)\"") == null);
    g.view.key(&g.timeline, .copy_code);
    _ = try g.record();
    g.view.key(&g.timeline, .copy);
    _ = try g.record();
    try testing.expectEqualStrings("local a={1}", g.renderer.clipboard_text());
}

test "script card: a running script with no output yet has no output section" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"text(1)\"}",
        "running",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const open = try f.record();
    _ = try text_at(open, "\"text\"");
    try testing.expect(std.mem.find(u8, open, "\"Output") == null);
}

/// The frame of the running script at the end of the chat, in a window of the final size.
fn running_script_frame(f: *MarkdownFrame) ![]const u8 {
    f.renderer.frame_metrics = .pixels(.{ .width = 560, .height = 700 }, 1);
    f.lines = 32;
    f.view.key(&f.timeline, .follow);
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 1, .y = 1 } } });
    for (0..6) |_| _ = try f.record();
    return f.record();
}

/// Sends `text` as the next delta of the output of the script `a`; `all` is that output.
fn add_output(
    f: *MarkdownFrame,
    arena: std.mem.Allocator,
    all: *std.ArrayList(u8),
    text: []const u8,
) !void {
    try apply(&f.timeline, arena, try arena.print(
        "{{\"session\":\"s\",\"type\":\"item.delta\",\"data\":{{\"item\":\"a\"," ++
            "\"field\":\"output\",\"offset\":{d},\"text\":{f}}}}}",
        .{ all.items.len, std.json.fmt(text, .{}) },
    ));
    try all.appendSlice(arena, text);
}
test "script card: a running script after deltas, scroll and resize draws as in a new view" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const line = "a long output line that wraps in a narrow window, one two three four five six";
    const code = "\"args\":{\"code\":\"local a={1}\\ntext(a)\"}," ++
        "\"x-ymir/call_id\":\"c1\",\"output\":\"";
    const call = "{\"id\":\"n1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":" ++
        "{\"tool\":\"read\",\"parent\":\"c1\",\"args\":{\"path\":\"a.zig\"}}}";
    var others: std.ArrayList(u8) = .empty;
    for (0..60) |n| try others.print(arena, ",{{\"id\":\"m{d}\",\"kind\":\"agent_message\"," ++
        "\"status\":\"completed\",\"data\":{{\"text\":\"message {d}\"}}}}", .{ n, n });
    const head = others.items[1..];
    var all: std.ArrayList(u8) = .empty;
    try all.appendSlice(arena, line);
    var f = try script_chat(&.{
        head,
        try script_item(arena, "a", "running", code ++ line ++ "\""),
        call,
    });
    defer f.deinit();
    f.view.groups_open.set(60);
    f.view.set_open(60, true);
    f.view.calls_open.set(60);
    for (0..3) |_| _ = try f.record();
    for (0..12) |round| {
        try add_output(&f, arena, &all, try arena.print("\n{d} {s}", .{ round, line }));
        // The script leaves the window with a delta to come, and shows again.
        if (round % 3 == 1) f.view.goto_row(0) else f.view.key(&f.timeline, .follow);
        f.view.calls_open.setValue(60, round % 2 == 1);
        f.renderer.frame_metrics = .pixels(.{
            .width = if (round % 4 < 2) 760 else 420,
            .height = 900,
        }, 1);
        f.view.output_wrap_set.set(60);
        if (round % 2 == 0) f.view.output_wrap.unset(60) else f.view.output_wrap.set(60);
        _ = try f.record();
        if (round != 1 and round != 11) continue;
        // One more delta in the final window, with nothing else that changes the layout.
        _ = try running_script_frame(&f);
        try add_output(&f, arena, &all, try arena.print("\nlast {d}", .{round}));
        const warm = try arena.dupe(u8, try running_script_frame(&f));
        errdefer std.debug.print("round {d}\n{s}\n", .{ round, warm });
        _ = try text_at(warm, try arena.print("last {d}", .{round}));

        const output = try arena.print("{f}", .{std.json.fmt(all.items, .{})});
        var g = try script_chat(&.{
            head,
            try script_item(arena, "a", "running", try std.mem.concat(arena, u8, &.{
                code, output[1..],
            })),
            call,
        });
        defer g.deinit();
        g.view.groups_open.set(60);
        g.view.set_open(60, true);
        g.view.calls_open.set(60);
        g.view.output_wrap_set.set(60);
        g.view.output_wrap.set(60);
        try testing.expectEqualStrings(try running_script_frame(&g), warm);
    }
}

test "script card: after a repair both views show, mark and copy the code of that view" {
    const raw = "local s = \"a\nb\"\nfail(s)\nc()";
    const ran = "local s = \"a\\nb\"\nfail(s)\nc()";
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const fields = try arena_state.allocator().print(
        "\"args\":{{\"code\":{f}}},\"result\":{{\"error_line\":2,\"source\":{f}}}," ++
            "\"error\":\"(repaired the quotes: 1)\\nboom\"",
        .{ std.json.fmt(raw, .{}), std.json.fmt(ran, .{}) },
    );
    var f = try MarkdownFrame.init_tool("codemode", fields, "failed");
    defer f.deinit();
    f.focused = true;
    f.view.cursor = 0;
    f.view.set_open(0, true);
    try show_actions(&f);
    try testing.expectEqual(1, try failed_lines(&f));
    const card = try tag_box(&f, "markdown_fence");
    const drawn = try f.frame();
    const failed = try label_box(&drawn, "fail");
    for (drawn.commands) |cmd| {
        if (cmd.kind == .text or cmd.box.width != 3 or cmd.box.height < 8) continue;
        if (cmd.box.y < card.y or cmd.box.y >= card.y + card.height) continue;
        try testing.expect(cmd.box.y <= failed.center().y);
        try testing.expect(cmd.box.y + cmd.box.height >= failed.center().y);
    }
    try testing.expect(std.mem.find(u8, try f.record(), "a\\\\nb") != null);
    f.view.key(&f.timeline, .copy_code);
    _ = try f.record();
    try testing.expectEqualStrings(raw, f.renderer.clipboard_text());
}

test "script card: a failed resume call marks no line, its error is of the kept script" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"resume{\\n run='r1',\\n from=2}\"}," ++
            "\"result\":{\"error_line\":2,\"resumed\":true},\"error\":\"boom\"",
        "failed",
    );
    defer f.deinit();
    f.view.set_open(0, true);
    try show_actions(&f);
    try testing.expectEqual(0, try failed_lines(&f));
}
test "script card: a repair that an older server saved with no source marks no line" {
    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"text(1)\\ntext(2)\"},\"result\":{\"error_line\":2}," ++
            "\"error\":\"(repaired the quotes: 1)\\none\\ntwo\"",
        "failed",
    );
    defer f.deinit();
    f.view.set_open(0, true);
    _ = try text_at(try f.record(), "\"text\"");
    try testing.expectEqual(0, try failed_lines(&f));
}

test "script card: a shows all of one card, then its limits again with the title in view" {
    var setup: std.heap.ArenaAllocator = .init(gpa);
    defer setup.deinit();
    const arena = setup.allocator();
    var data: std.ArrayList(u8) = .empty;
    try data.appendSlice(arena, "\"args\":{\"code\":\"");
    for (1..65) |n| try data.print(arena, "text({d})\\n", .{n});
    try data.appendSlice(arena, "\"},\"error\":\"line 1");
    for (2..201) |n| try data.print(arena, "\\nline {d}", .{n});
    try data.appendSlice(arena, "\"");
    var f = try script_chat(&.{
        try script_item(arena, "a", "failed", data.items),
        try script_item(arena, "b", "failed", data.items),
    });
    defer f.deinit();
    // Two cards of 40 and 16 lines are in view.
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 760, .height = 3200 }, 1));
    f.lines = 180;
    for (0..2) |row| f.view.set_open(@intCast(row), true);
    f.view.cursor = 1;
    const cut = try f.record();
    try testing.expectEqual(2, std.mem.count(u8, cut, "\"Show 24 more lines\""));
    try testing.expectEqual(2, std.mem.count(u8, cut, "\"Output\""));
    const first_lines = f.view.row_lines(0).len;
    const cut_lines = f.view.row_lines(1).len;
    f.view.key(&f.timeline, .show_all);
    _ = try f.record();
    try testing.expectEqual(first_lines, f.view.row_lines(0).len);
    try testing.expectEqual(cut_lines + 24 + 184, f.view.row_lines(1).len);
    f.view.key(&f.timeline, .follow);
    for (0..2) |_| _ = try f.record();
    f.view.cursor = 1;
    f.view.key(&f.timeline, .show_all);
    _ = try f.record();
    try testing.expectEqual(cut_lines, f.view.row_lines(1).len);
    _ = try text_at(try f.record(), "\"Output\"");
}

/// The lines of the code that the button under the code of `row` names; null with no button.
fn code_rest(f: *MarkdownFrame, row: u32) ?u32 {
    for (f.view.row_lines(row)) |line| {
        if (line.kind == .section_rest and line.section == .code) return line.len;
    }
    return null;
}

// regression: a cut code ended with no sign in the code itself (2026-12-24).
test "script card: a button under a cut code shows its other lines" {
    var setup: std.heap.ArenaAllocator = .init(gpa);
    defer setup.deinit();
    const arena = setup.allocator();
    for ([_]u32{ 40, 44 }) |count| {
        var data: std.ArrayList(u8) = .empty;
        try data.appendSlice(arena, "\"args\":{\"code\":\"");
        for (0..count) |n| try data.print(arena, "text({d})\\n", .{n});
        try data.appendSlice(arena, "\"},\"error\":\"boom\"");
        var f = try script_chat(&.{try script_item(arena, "a", "failed", data.items)});
        defer f.deinit();
        f.view.set_open(0, true);
        for (0..2) |_| _ = try f.record();
        if (count == 40) {
            try testing.expectEqual(null, code_rest(&f, 0));
            continue;
        }
        const cut_lines = f.view.row_lines(0).len;
        try testing.expectEqual(4, code_rest(&f, 0).?);
        try click(&f, try label_center(&try f.frame(), "Show 4 more lines"));
        _ = try f.record();
        try testing.expectEqual(cut_lines + 4, f.view.row_lines(0).len);
        try click(&f, try label_center(&try f.frame(), "Show less"));
        _ = try f.record();
        try testing.expectEqual(cut_lines, f.view.row_lines(0).len);
    }
}

// reference: src/gui/app_tools.odin:736-748 (a tall output is a box that scrolls, starting
// at its end) and src/ui/widgets.odin:208-222 (the wheel over the innermost scroll region moves
// it, not the list); src/ui/ui.odin:372-378 (its bar shows while the box is hovered)
test "script card: the wheel over a tall output scrolls its lines and not the timeline" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (1..41) |n| try lines.print(gpa, "{s}line {d}", .{ if (n == 1) "" else "\n", n });
    var f = try script_card_frame(0, lines.items);
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();
    const box = try tag_box(&f, "tool_output");
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.record();
    try testing.expect(f.ctx.find_tag("output_vbar") != null);
    try f.renderer.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = -3 } } });
    _ = try f.record();
    const up = try f.record();
    _ = try text_at(up, "\"line 22\"");
    _ = try text_at(up, "\"line 37\"");
    try testing.expect(std.mem.find(u8, up, "\"line 38\"") == null);
    try testing.expect(std.mem.find(u8, up, "\"line 21\"") == null);
    try testing.expectEqual(box, try tag_box(&f, "tool_output"));
    try f.renderer.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 9 } } });
    _ = try f.record();
    const down = try f.record();
    _ = try text_at(down, "\"line 40\"");
    try testing.expect(std.mem.find(u8, down, "\"line 24\"") == null);
    try testing.expectEqual(box, try tag_box(&f, "tool_output"));
}

test "script card: wheel over tall output with nested calls scrolls to top and back" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (1..23) |n| try lines.print(gpa, "{s}line {d}", .{ if (n == 1) "" else "\n", n });
    var f = try script_card_frame(2, lines.items);
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const initial = try f.record();
    _ = try text_at(initial, "\"line 7\"");
    _ = try text_at(initial, "\"line 22\"");
    try testing.expect(std.mem.find(u8, initial, "\"line 6\"") == null);
    try testing.expect(std.mem.find(u8, initial, "\"line 1\"") == null);
    const box = try tag_box(&f, "tool_output");
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.record();
    const bottom_y = (try tag_box(&f, "output_vbar")).y;
    try f.renderer.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = -6 } } });
    const immediate = try f.record();
    const top_y = (try tag_box(&f, "output_vbar")).y;
    try testing.expect(top_y < bottom_y);
    _ = try text_at(immediate, "\"line 1\"");
    _ = try text_at(immediate, "\"line 16\"");
    try testing.expect(std.mem.find(u8, immediate, "\"line 17\"") == null);
    try testing.expect(std.mem.find(u8, immediate, "\"line 22\"") == null);
    try f.renderer.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 0, .y = 6 } } });
    const down = try f.record();
    try testing.expectEqual(bottom_y, (try tag_box(&f, "output_vbar")).y);
    _ = try text_at(down, "\"line 7\"");
    _ = try text_at(down, "\"line 22\"");
    try testing.expect(std.mem.find(u8, down, "\"line 6\"") == null);
    try testing.expect(std.mem.find(u8, down, "\"line 1\"") == null);
}

test "script card: dragging the vertical bar thumb moves a tall output with nested calls" {
    var lines: std.ArrayList(u8) = .empty;
    defer lines.deinit(gpa);
    for (1..23) |n| try lines.print(gpa, "{s}line {d}", .{ if (n == 1) "" else "\n", n });
    var f = try script_card_frame(2, lines.items);
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.record();
    const box = try tag_box(&f, "tool_output");
    const thumb = (try tag_box(&f, "output_vbar")).center();
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = thumb } });
    _ = try f.record();
    try testing.expect(f.ctx.capture != .none);
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = thumb.x, .y = box.y },
        .button = .left,
    } });
    const up = try f.record();
    _ = try text_at(up, "\"line 1\"");
    _ = try text_at(up, "\"line 16\"");
    try testing.expect(std.mem.find(u8, up, "\"line 17\"") == null);
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = thumb.x, .y = box.y },
    } });
    _ = try f.record();
    try testing.expect(f.ctx.capture == .none);
    const top_thumb = (try tag_box(&f, "output_vbar")).center();
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = top_thumb,
    } });
    _ = try f.record();
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = top_thumb.x, .y = box.y + box.height },
        .button = .left,
    } });
    const down = try f.record();
    _ = try text_at(down, "\"line 7\"");
    _ = try text_at(down, "\"line 22\"");
    try testing.expect(std.mem.find(u8, down, "\"line 6\"") == null);
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = top_thumb.x, .y = box.y + box.height },
    } });
    _ = try f.record();
    try testing.expect(f.ctx.capture == .none);
}

test "script card: vertical bar hides at 16 lines with trailing newline and after unwrapping" {
    var sixteen: std.ArrayList(u8) = .empty;
    defer sixteen.deinit(gpa);
    for (1..17) |n| try sixteen.print(gpa, "line {d}\n", .{n});
    var exact = try script_card_frame(1, sixteen.items);
    defer exact.deinit();
    try open_group(&exact);
    exact.view.set_open(0, true);
    _ = try exact.record();
    try exact.renderer.move_to(exact.ctx, "tool_output");
    _ = try exact.record();
    try testing.expect(exact.ctx.find_tag("output_vbar") == null);

    var wrapped: std.ArrayList(u8) = .empty;
    defer wrapped.deinit(gpa);
    const pad: [120]u8 = @splat('x');
    for (1..13) |n| {
        try wrapped.print(gpa, "{s}line {d} {s}", .{ if (n == 1) "" else "\n", n, pad });
    }
    var f = try script_card_frame(1, wrapped.items);
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    // A script wraps its output from the start.
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "tool_output");
    for (0..2) |_| _ = try f.record();
    try testing.expect(f.ctx.find_tag("output_vbar") != null);
    try click(&f, try Testing.center_of(f.ctx, "output_wrap"));
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.record();
    try testing.expect(f.ctx.find_tag("output_vbar") == null);
}

fn tag_box(f: *MarkdownFrame, tag: []const u8) !titan.metrics.Rect {
    const id = f.ctx.find_tag(tag) orelse return error.TagNotFound;
    return f.ctx.box_of(id) orelse error.TagNotFound;
}

// reference: src/gui/app_tools.odin:752-758 and 824-828 (an unwrapped output wider than its box
// scrolls sideways with the wheel over it; its bar shows under it) and
// src/gui/app_hscroll.odin:16-52 (hscroll_bar, hscroll_wheel)
test "script card: a sideways wheel over a wide output moves it without the cursor" {
    var wide: [168]u8 = @splat('-');
    @memcpy(wide[0..5], "BEGIN");
    @memcpy(wide[165..], "END");
    var f = try script_card_frame(0, &wide);
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    unwrap_output(&f, 0);
    const before = try f.record();
    _ = try text_at(before, "BEGIN");
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.record();
    try testing.expect(f.ctx.find_tag("output_hbar") != null);
    const box = try tag_box(&f, "tool_output");
    try f.renderer.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 40, .y = 0 } } });
    _ = try f.record();
    const after = try f.record();
    _ = try text_at(after, "END\"");
    try testing.expect(std.mem.find(u8, after, "BEGIN") == null);
    try testing.expectEqual(@as(?u32, null), f.view.cursor);
}

/// The output of a script card with one 168-column line from BEGIN to END, open and hovered.
fn wide_output_frame(wide: *[168]u8) !MarkdownFrame {
    wide.* = @splat('-');
    @memcpy(wide[0..5], "BEGIN");
    @memcpy(wide[165..], "END");
    var f = try script_card_frame(0, wide);
    errdefer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    unwrap_output(&f, 0);
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.record();
    return f;
}

// reference: src/gui/app_hscroll.odin:47-52 (hscroll_wheel adds the wheel's x in px) and
// src/gui/app_input.odin:10 and 186 (one notch is WHEEL_PX = 40 logical px times the scale)
test "script card: one sideways notch over a wide output moves it 40 px" {
    var wide: [168]u8 = undefined;
    var f = try wide_output_frame(&wide);
    defer f.deinit();
    const box = try tag_box(&f, "tool_output");
    try f.renderer.push(.{ .wheel = .{ .position = box.center(), .delta = .{ .x = 1, .y = 0 } } });
    _ = try f.record();
    _ = try f.record();
    const scale = f.ctx.metrics.line / 20;
    const cell = f.renderer.measure_text(.mono, " ").width;
    // The drawn line starts at the first column whose left edge is at or past the offset.
    const start: usize = @intFromFloat(@ceil(40 * scale / cell));
    try testing.expect(start > 0);
    _ = try label_box(&try f.frame(), wide[start..]);
}

// reference: src/gui/app_markdown_test.odin:216-222 (a real thumb press and drag reaches the
// rightmost slice) and src/gui/app_hscroll.odin:24-37 (the drag moves off in 0 ..= room)
test "script card: a drag of the sideways bar's thumb reaches the end of a wide output" {
    var wide: [168]u8 = undefined;
    var f = try wide_output_frame(&wide);
    defer f.deinit();
    const box = try tag_box(&f, "tool_output");
    const thumb = (try tag_box(&f, "output_hbar")).center();
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = thumb } });
    _ = try f.record();
    try testing.expect(f.ctx.capture != .none);
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = box.x + box.width + 100, .y = thumb.y },
        .button = .left,
    } });
    _ = try f.record();
    _ = try f.record();
    const scale = f.ctx.metrics.line / 20;
    const view_w = box.width - 2 * titan.metrics.RichText.FENCE_PAD_X * scale;
    const cell = f.renderer.measure_text(.mono, " ").width;
    const room = 168 * cell - view_w;
    const start: usize = @intFromFloat(@ceil(room / cell));
    _ = try label_box(&try f.frame(), wide[start..]);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = thumb } });
    _ = try f.record();
    try testing.expect(f.ctx.capture == .none);
}

test "script card: a wide output only scrolls vertically when it hides lines" {
    const wide: [168]u8 = @splat('x');
    for ([_]usize{ 13, 200 }) |count| {
        var body: std.ArrayList(u8) = .empty;
        defer body.deinit(gpa);
        for (1..count) |i| try body.print(gpa, "line {d}\n", .{i});
        try body.appendSlice(gpa, &wide);
        var f = try script_card_frame(0, body.items);
        defer f.deinit();
        try open_group(&f);
        f.view.set_open(0, true);
        unwrap_output(&f, 0);
        _ = try f.record();
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.record();
        try testing.expect(f.ctx.find_tag("output_hbar") != null);
        try testing.expectEqual(count == 200, f.ctx.find_tag("output_vbar") != null);
    }
}

test "script card: a wide output has the same height as a narrow output" {
    var narrow = try script_card_frame(0, "short");
    defer narrow.deinit();
    try open_group(&narrow);
    narrow.view.set_open(0, true);
    _ = try narrow.record();
    const short = try tag_box(&narrow, "tool_output");
    var wide: [168]u8 = undefined;
    var f = try wide_output_frame(&wide);
    defer f.deinit();
    try testing.expectEqual(short.height, (try tag_box(&f, "tool_output")).height);
}

test "markdown code block: a wide block keeps narrow height and overlays its bar" {
    var narrow = try MarkdownFrame.init("```\nshort\n```");
    defer narrow.deinit();
    _ = try narrow.record();
    const short = try tag_box(&narrow, "markdown_fence");
    const dashes: [160]u8 = @splat('-');
    var f = try MarkdownFrame.init("```\nBEGIN" ++ dashes ++ "END\n```");
    defer f.deinit();
    _ = try f.record();
    try testing.expectEqual(short.height, (try tag_box(&f, "markdown_fence")).height);
    try f.renderer.move_to(f.ctx, "markdown_fence");
    _ = try f.record();
    try testing.expect(f.ctx.find_tag("code_hbar") != null);
}

fn cmd_tag_box(result: *const titan.Frame, tag: []const u8) !titan.metrics.Rect {
    for (result.commands) |*cmd| {
        const data = result.user_data(cmd) orelse continue;
        if (std.mem.eql(u8, result.bytes(data.tag), tag)) return cmd.box;
    }
    return error.TagNotFound;
}

fn text_prefix_box(result: *const titan.Frame, prefix: []const u8) !titan.metrics.Rect {
    for (result.commands) |cmd| {
        if (cmd.kind == .text and
            std.mem.startsWith(u8, result.bytes(cmd.kind.text.text), prefix))
        {
            return cmd.box;
        }
    }
    return error.LabelNotShown;
}

fn last_card_text_box(result: *const titan.Frame, card: titan.metrics.Rect) !titan.metrics.Rect {
    var found: ?titan.metrics.Rect = null;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < card.y or cmd.box.y >= card.y + card.height) continue;
        if (found == null or cmd.box.y > found.?.y) found = cmd.box;
    }
    return found orelse error.LabelNotShown;
}

/// A timeline of a message, a read call with 40 lines of `line` output, and 16 messages after.
fn tall_output_frame(width: f32, line: []const u8) !MarkdownFrame {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    errdefer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = width, .height = 400 }, 1));
    f.lines = 16;
    const arena = f.arena.allocator();
    var out: std.ArrayList(u8) = .empty;
    for (1..41) |n| try out.print(arena, "{d: >3} | {s}\n", .{ n, line });
    var items: std.ArrayList(u8) = .empty;
    try items.print(arena, "{{\"id\":\"u0\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{{\"text\":\"message\"}}}}", .{});
    try items.print(arena, ",{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{{\"tool\":\"read\",\"args\":{{\"path\":\"a.zig\"}}," ++
        "\"output\":{f}}}}}", .{std.json.fmt(out.items, .{})});
    for (0..16) |m| try items.print(arena, ",{{\"id\":\"a{d}\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{{\"text\":\"after {d}\"}}}}", .{ m, m });
    try f.load(try arena.print("{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\"," ++
        "\"status\":\"idle\",\"last_seq\":1}},\"items\":[{s}]}}", .{items.items}));
    _ = try f.frame();
    _ = try f.frame();
    const list_box = try tag_box(&f, "timeline");
    const margin: titan.metrics.Point = .{ .x = 4, .y = list_box.y + list_box.height / 2 };
    try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = -60 } } });
    _ = try f.frame();
    _ = try f.frame();
    try open_group(&f);
    f.view.set_open(1, true);
    _ = try f.frame();
    _ = try f.frame();
    return f;
}

test "scroll-chain: a wheel with sideways drift over an output at its end moves the timeline" {
    const wide: [160]u8 = @splat('x');
    for ([_]f32{ 600, 1400 }) |width| {
        var f = try tall_output_frame(width, &wide);
        defer f.deinit();
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.frame();
        // The output opens on its last lines: a swipe down has nothing left to move in it.
        try testing.expect((try tag_box(&f, "output_vbar")).height > 0);
        const at_end = try tag_box(&f, "tool_output");
        try swipe_over_output(&f, 2);
        const chained = try tag_box(&f, "tool_output");
        try testing.expect(chained.y < at_end.y);
        // Up the output moves on its own; then a swipe down stays in it, not in the timeline.
        try swipe_over_output(&f, -2);
        const moved_up = try tag_box(&f, "tool_output");
        try testing.expectEqual(chained.y, moved_up.y);
        try swipe_over_output(&f, 1);
        try testing.expectEqual(chained.y, (try tag_box(&f, "tool_output")).y);
    }
}

fn swipe_over_output(f: *MarkdownFrame, down: f32) !void {
    const box = try tag_box(f, "tool_output");
    const swipe: titan.event.Wheel = .{
        .position = box.center(),
        .delta = .{ .x = 0.1, .y = down },
    };
    try f.renderer.push(.{ .wheel = swipe });
    _ = try f.frame();
    _ = try f.frame();
}

test "sideways bar: code fence and output overlay the bottom pad at any scroll" {
    const pitch = titan.metrics.RichText.MONO_PITCH;
    const pad_y = titan.metrics.RichText.FENCE_PAD_Y;

    // 1. Code fence: narrow vs wide have the same height; bar sits inside the bottom pad.
    var narrow = try MarkdownFrame.init("```\n   1 | alpha\n   2 | short\n```");
    defer narrow.deinit();
    const narrow_res = try narrow.frame();
    const narrow_card = try cmd_tag_box(&narrow_res, "markdown_fence");

    const wide_chars: [160]u8 = @splat('x');
    var fence = try MarkdownFrame.init("```\n   1 | alpha\n   2 | " ++ wide_chars ++ "\n```");
    defer fence.deinit();
    _ = try fence.record();
    try fence.renderer.move_to(fence.ctx, "markdown_fence");
    _ = try fence.record();
    const fence_res = try fence.frame();
    const scale = fence.ctx.metrics.line / 20;
    const bar_h = titan.components.OverlayBar.band_height(fence.ctx);
    const fence_card = try cmd_tag_box(&fence_res, "markdown_fence");
    const fence_thumb = try cmd_tag_box(&fence_res, "hbar_thumb");
    const fence_bar = try tag_box(&fence, "code_hbar");
    const fence_last = try text_prefix_box(&fence_res, "2 | ");
    try testing.expectEqual(narrow_card.height, fence_card.height);
    try testing.expectEqual(fence_card.y + fence_card.height - bar_h, fence_bar.y);
    try testing.expectEqual(fence_last.y + pitch * scale, fence_bar.y);
    try testing.expect(fence_bar.y >= fence_last.y + fence_last.height);
    try testing.expectEqual(
        fence_last.y + pitch * scale + (pad_y * scale - fence_thumb.height) / 2,
        fence_thumb.y,
    );
    try testing.expect(fence_thumb.y > fence_last.y + fence_last.height);
    try testing.expect(fence_thumb.y + fence_thumb.height < fence_card.y + fence_card.height);

    // 2. Output card with line numbers: scrolled to the end vs scrolled to the middle.
    var out_text: std.ArrayList(u8) = .empty;
    defer out_text.deinit(gpa);
    for (1..41) |n| {
        try out_text.print(gpa, "{d: >3} | {s}\n", .{ n, &wide_chars });
    }
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(gpa);
    try fields.print(gpa, "\"args\":{{\"path\":\"src/wide.zig\"}},\"output\":{f}", .{
        std.json.fmt(out_text.items, .{}),
    });
    var out = try MarkdownFrame.init_tool("read", fields.items, "completed");
    defer out.deinit();
    out.renderer.deinit();
    out.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 900 }, 1));
    out.lines = 40;
    try open_group(&out);
    out.view.set_open(0, true);
    _ = try out.record();
    try out.renderer.move_to(out.ctx, "tool_output");
    _ = try out.record();

    const end_res = try out.frame();
    const out_scale = out.ctx.metrics.line / 20;
    const out_bar_h = titan.components.OverlayBar.band_height(out.ctx);
    const end_card = try cmd_tag_box(&end_res, "tool_output");
    const end_thumb = try cmd_tag_box(&end_res, "hbar_thumb");
    const end_bar = try tag_box(&out, "output_hbar");
    const end_last = try text_prefix_box(&end_res, " 40 | ");
    try testing.expectEqual(end_card.y + end_card.height - out_bar_h, end_bar.y);
    try testing.expectEqual(end_last.y + pitch * out_scale, end_bar.y);
    try testing.expect(end_bar.y >= end_last.y + end_last.height);
    try testing.expectEqual(
        end_last.y + pitch * out_scale + (pad_y * out_scale - end_thumb.height) / 2,
        end_thumb.y,
    );

    // Scroll vertically to the middle of the output.
    try out.renderer.push(.{
        .wheel = .{ .position = end_card.center(), .delta = .{ .x = 0, .y = -6 } },
    });
    _ = try out.record();
    const mid_res = try out.frame();
    try testing.expectError(error.LabelNotShown, text_prefix_box(&mid_res, " 40 | "));
    const mid_card = try cmd_tag_box(&mid_res, "tool_output");
    const mid_thumb = try cmd_tag_box(&mid_res, "hbar_thumb");
    const mid_bar = try tag_box(&out, "output_hbar");
    const mid_last = try last_card_text_box(&mid_res, mid_card);
    try testing.expectEqual(end_card.height, mid_card.height);
    try testing.expectEqual(mid_card.y + mid_card.height - out_bar_h, mid_bar.y);
    try testing.expectEqual(mid_last.y + pitch * out_scale, mid_bar.y);
    try testing.expectEqual(end_bar.y, mid_bar.y);
    try testing.expectEqual(end_thumb.y, mid_thumb.y);
    try testing.expectEqual(
        mid_last.y + pitch * out_scale + (pad_y * out_scale - mid_thumb.height) / 2,
        mid_thumb.y,
    );
}

// reference: src/gui/app_layout.odin:740-741 (every open tool draws tool_output_block),
// app_tools.odin:705-731 (the last lines until Show all; empty: "(no output)", i18n.odin:817),
// 886-915 (right-aligned Copy, Show all, then Wrap / No wrap; i18n.odin:862, 2331, 2248, 2249)
test "tool output: every open tool has Copy, Show all and Wrap under its output" {
    var output: std.ArrayList(u8) = .empty;
    defer output.deinit(gpa);
    for (1..40) |n| try output.print(gpa, "line {d}\n", .{n});
    const long = comptime long: {
        var bytes: []const u8 = "line 40";
        for (0..40) |_| bytes = bytes ++ " word";
        break :long bytes;
    };
    try output.appendSlice(gpa, long);
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(gpa);
    try fields.print(gpa, "\"args\":{{\"command\":\"make\"}},\"output\":{f}", .{
        std.json.fmt(output.items, .{}),
    });
    var f = try MarkdownFrame.init_tool("bash", fields.items, "completed");
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1400 }, 1));
    f.lines = 80;
    try open_group(&f);
    f.view.set_open(0, true);
    const short = try f.record();
    _ = try text_at(short, "\"line 25\"");
    try testing.expect(std.mem.find(u8, short, "\"line 24\"") == null);
    try testing.expect(std.mem.find(u8, short, "\"Output\"") == null);
    const wrap = try text_at(short, "\"Wrap\"");
    const all = try text_at(short, "\"Show all\"");
    const copy = try text_at(short, "\"Copy\"");
    try testing.expect(wrap < all and all < copy);
    // Not wrapped: the long line is one label.
    _ = try text_at(short, "\"" ++ long ++ "\"");
    try click(&f, try label_center(&try f.frame(), "Show all"));
    const full = try f.record();
    _ = try text_at(full, "\"line 1\"");
    _ = try text_at(full, "\"Show less\"");
    try click(&f, try label_center(&try f.frame(), "Wrap"));
    const wrapped = try f.record();
    _ = try text_at(wrapped, "\"No wrap\"");
    try testing.expect(std.mem.find(u8, wrapped, "\"" ++ long ++ "\"") == null);
    _ = try text_at(wrapped, "\"line 40 word");
    try click(&f, try label_center(&try f.frame(), "Copy"));
    const kept = @min(output.items.len, titan.testing.clipboard_bytes_max);
    try testing.expectEqualStrings(output.items[0..kept], f.renderer.clipboard_text());

    var empty = try MarkdownFrame.init_tool(
        "bash",
        "\"args\":{\"command\":\"true\"},\"output\":\"\"",
        "completed",
    );
    defer empty.deinit();
    try open_group(&empty);
    empty.view.set_open(0, true);
    const none = try empty.record();
    _ = try text_at(none, "\"(no output)\"");
    try testing.expect(std.mem.find(u8, none, "\"Copy\"") == null);
}

fn click_with(f: *MarkdownFrame, point: titan.event.Point, mods: titan.event.Modifiers) !void {
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = point,
        .mods = mods,
    } });
    _ = try f.record();
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = point,
        .mods = mods,
    } });
    _ = try f.record();
}

/// The point over byte `at` of the label `label`, in a mono font.
fn byte_point(result: *const titan.Frame, label: []const u8, at: usize) !titan.event.Point {
    const box = try label_box(result, label);
    const column = box.width / @as(f32, @floatFromInt(label.len));
    return .{ .x = box.x + (@as(f32, @floatFromInt(at)) + 0.5) * column, .y = box.center().y };
}

// reference: src/gui/app_tools.odin:833-867 (`out_link`: under Cmd an http(s) URL or a
// path[:line] of an output line underlines; Cmd+click opens it as a Markdown link, md_click
// app_markdown.odin:1107-1130; a plain click still selects)
test "tool output: under Cmd a URL or a path of an output line underlines; a click opens it" {
    var f = try MarkdownFrame.init_tool(
        "bash",
        "\"args\":{\"command\":\"make\"}," ++
            "\"output\":\"see https://example.com/a now\\nsrc/a.zig:12: error\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    const command: titan.event.Modifiers = .{ .super = true };
    const url_line = "see https://example.com/a now";
    const url_at = try byte_point(&try f.frame(), url_line, 10);
    try f.renderer.push(.{ .motion = .{ .position = url_at } });
    try testing.expect(std.mem.find(u8, try f.record(), "tag=out_link") == null);
    try click(&f, url_at);
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.push(.{ .motion = .{ .position = url_at, .mods = command } });
    _ = try f.record();
    // The underline is under the 21 columns of the URL, 8 px each.
    _ = try text_at(try f.record(), " 168x1 color=accent radius=none tag=out_link");
    try click_with(&f, url_at, command);
    try testing.expectEqualStrings("https://example.com/a", f.view.take_web_url() orelse "");

    const path_line = "src/a.zig:12: error";
    try f.renderer.push(.{ .motion = .{ .position = url_at } });
    _ = try f.record();
    const path_at = try byte_point(&try f.frame(), path_line, 3);
    try f.renderer.push(.{ .motion = .{ .position = path_at, .mods = command } });
    _ = try f.record();
    // The path and its line: 12 columns; the ": error" after them is not a part.
    _ = try text_at(try f.record(), " 96x1 color=accent radius=none tag=out_link");
    try click_with(&f, path_at, command);
    const source = f.view.take_source() orelse return error.SourceNotOpened;
    try testing.expectEqualStrings("src/a.zig", source.path);
    try testing.expectEqual(12, source.line.?);
}

// no reference test: lesson 127 (user decision 2026-11-29: a solid '+'/'-' sign and a 2-3 px
// left bar on the tinted line); `git grep -n add_bar a0301b53d -- src/gui` finds no chat bar
test "tool row: a diff line has its sign and a left bar in the solid add or remove color" {
    var f = try MarkdownFrame.init_tool(
        "edit",
        "\"args\":{\"path\":\"src/a.zig\"}," ++
            "\"result\":{\"patch\":\"@@ -1,2 +1,2 @@\\n-a\\n+b\\n d\\n\"}",
        "completed",
    );
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "color=success \"+\"") != null);
    try testing.expect(std.mem.find(u8, recorded, "color=danger \"-\"") != null);
    for ([_][]const u8{ "diff_add", "diff_remove" }, [_][]const u8{ "success", "danger" }) |
        fill,
        solid,
    | {
        var line_buffer: [64]u8 = undefined;
        const line_key = try std.mem.print(&line_buffer, "color={s} radius=none", .{fill});
        const line_at = try text_at(recorded, line_key);
        const line_start = std.mem.findLast(u8, recorded[0..line_at], "rectangle ").?;
        const line_x = recorded[line_start + "rectangle ".len ..][0..4];
        var bar_buffer: [64]u8 = undefined;
        const bar_key = try std.mem.print(&bar_buffer, "x21.5 color={s} radius=none", .{solid});
        const bar_at = try text_at(recorded, bar_key);
        const bar_start = std.mem.findLast(u8, recorded[0..bar_at], "rectangle ").?;
        const bar = recorded[bar_start + "rectangle ".len .. bar_at];
        // The bar starts at the line's left edge and is 2 px wide.
        try testing.expectEqualStrings(line_x, bar[0..4]);
        try testing.expect(std.mem.endsWith(u8, bar, " 2"));
    }
}

// reference: src/gui/app_tool_groups_test.odin:153-155 (clock: 0:12, 12:05, 1:02:03)
test "working line: the clock reads minutes and seconds, and hours past one hour" {
    var buffer: [timeline_view.CLOCK_BYTES_MAX]u8 = undefined;
    try testing.expectEqualStrings("0:12", timeline_view.clock(&buffer, 12));
    try testing.expectEqualStrings("12:05", timeline_view.clock(&buffer, 725));
    try testing.expectEqualStrings("1:02:03", timeline_view.clock(&buffer, 3723));
}

// reference: src/gui/app_queue.odin:554-570 (ghost_button takes the click: no row gets selected)
test "markdown: a click on a Copy button copies and selects nothing" {
    var f = try MarkdownFrame.init("Intro paragraph.\n\n```sh\nls -la\n```\n\nLast paragraph.");
    defer f.deinit();
    f.focused = true;
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "markdown_fence");
    _ = try f.record();
    try click(&f, try Testing.center_of(f.ctx, "copy_fence"));
    try testing.expectEqualStrings("ls -la", f.renderer.clipboard_text());
    // The Wrap button's on state is a selection fill too: check the rows, not the buttons.
    try testing.expect(std.mem.find(u8, try f.record(), "color=selection radius=none") == null);
    try testing.expectEqual(null, f.view.cursor);
    try f.renderer.move_to(f.ctx, "copy_message");
    _ = try f.record();
    try click(&f, try Testing.center_of(f.ctx, "copy_message"));
    try testing.expect(std.mem.find(u8, f.renderer.clipboard_text(), "Last paragraph.") != null);
    try testing.expect(std.mem.find(u8, try f.record(), "color=selection radius=none") == null);
    try testing.expectEqual(null, f.view.cursor);
}

// no reference test: git grep -n "copy_to_clipboard" a0301b53d -- src/gui/*_test.odin finds
// none; the message Copy button copies the text without its outer spaces
// (src/gui/app_msg_actions.odin:81-82: strings.trim_space, then copy_to_clipboard)
test "message footer: the Copy button copies the text without its outer spaces" {
    var f = try MarkdownFrame.init("\n Intro.\n\n```sh\nls\n```\n\n");
    defer f.deinit();
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "markdown_fence");
    _ = try f.record();
    try f.renderer.click_tag(f.ctx, "copy_message");
    _ = try f.record();
    try testing.expectEqualStrings("Intro.\n\n```sh\nls\n```", f.renderer.clipboard_text());
}

// no reference test: git grep -n "wrap" a0301b53d -- src/gui/app_markdown_test.odin finds no
// width check; the reference wraps every line of a message to the column (app_markdown.odin:25)
test "markdown: list items, bold and inline code wrap inside the column" {
    var f = try MarkdownFrame.init(
        "1. **Numbered** item with `inline_code_value` that keeps going far past the right " ++
            "edge of the column so it has to wrap = true and the next words follow\n" ++
            "2. second\n\n" ++
            "O que vazava: depois de **qualquer** resize os eventos ficavam presos em `true`. " ++
            "Com isso, cada redraw remontava a linha inteira e a largura nao era refeita.",
    );
    defer f.deinit();
    f.renderer.frame_metrics.size.width = 420;
    _ = try f.record();
    const result = try f.frame();
    const list_id = f.ctx.find_tag("timeline") orelse return error.TagNotFound;
    const list = f.ctx.box_of(list_id) orelse return error.TagNotFound;
    var texts: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        texts += 1;
        if (cmd.box.x + cmd.box.width > list.x + list.width + 0.5) {
            std.debug.print("PAST {s} {d} > {d}\n", .{
                result.bytes(cmd.kind.text.text), cmd.box.x + cmd.box.width, list.x + list.width,
            });
            return error.TestUnexpectedResult;
        }
    }
    try testing.expect(texts > 6);
}

// no reference test: git grep -n -i "spans_max\|max_spans" a0301b53d -- src/gui finds no cap;
// the reference keeps each inline span of a line in a dynamic array (app_markdown.odin)
test "markdown: a long paragraph with many bold and code spans renders each one" {
    const part = "Step **bold** and `code` here. ";
    var bytes: [part.len * 40]u8 = undefined;
    for (0..40) |index| @memcpy(bytes[index * part.len ..][0..part.len], part);
    var f = try MarkdownFrame.init(&bytes);
    defer f.deinit();
    const recorded = try f.record();
    try testing.expect(std.mem.find(u8, recorded, "**") == null);
    try testing.expect(std.mem.find(u8, recorded, "`") == null);
    try testing.expect(std.mem.find(u8, recorded, "\"code\"") != null);
}

/// The tooltip text over the element with `tag`, after the hover delay.
fn tip_of(f: *MarkdownFrame, tag: []const u8) ![]const u8 {
    try f.renderer.move_to(f.ctx, tag);
    _ = try f.record();
    f.renderer.clock_ms += 500;
    _ = try f.record();
    _ = try f.record();
    for (f.ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        return f.ctx.event_text(cmd.kind.text.text);
    }
    return error.MissingTooltip;
}

// reference: src/gui/app_markdown.odin:1037-1100 (md_code_buttons: Wrap, Run for shell fences,
// Copy;
// tips i18n.odin:2352-2355), app_term.odin:120-150 (shell_command, shell_lang)
test "markdown: a shell fence has Run, its tips name each button, other fences have no Run" {
    var f = try MarkdownFrame.init(
        "```sh\n$ ls -la\nfile.txt\n$ pwd\n```\n\n```python\nprint(1)\n```",
    );
    defer f.deinit();
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "markdown_fence");
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "run_fence");
    _ = try f.record();
    try click(&f, try Testing.center_of(f.ctx, "run_fence"));
    try testing.expectEqualStrings("ls -la\npwd", f.view.take_run() orelse return error.NoRun);
    try testing.expectEqual(null, f.view.take_run());
    // A click mutes the tip of its button until another one is hovered.
    // Code blocks default to unwrapped (`markdown.code_wraps(null, false) == false`).
    try testing.expectEqualStrings("Copy code", try tip_of(&f, "copy_fence"));
    try testing.expectEqualStrings("Wrap lines", try tip_of(&f, "wrap_fence"));
    try testing.expectEqualStrings("Run in terminal", try tip_of(&f, "run_fence"));
    // The second fence: hovered, it has Copy and Wrap but no Run.
    const result = try f.frame();
    const python = try label_box(&result, "print(1)");
    try f.renderer.push(.{ .motion = .{ .position = python.center() } });
    _ = try f.record();
    const hovered = try f.record();
    try testing.expectEqual(1, std.mem.count(u8, hovered, "icon=wrap"));
    try testing.expect(std.mem.find(u8, hovered, "icon=play") == null);
}

test "markdown: task boxes replace list markers and dim only completed items" {
    var f = try MarkdownFrame.init("- [ ] todo\n- [X] done\n- [q] ordinary\n- [x]literal");
    defer f.deinit();
    const output = try f.record();
    try testing.expect(std.mem.find(u8, output, "16x16 color=muted kind=thin") != null);
    try testing.expect(std.mem.find(u8, output, "16x16 color=accent") != null);
    try testing.expectEqual(1, std.mem.count(u8, output, "icon=check"));
    try testing.expect(std.mem.find(u8, output, "color=text \"todo\"") != null);
    try testing.expect(std.mem.find(u8, output, "color=muted \"done\"") != null);
    try testing.expect(std.mem.find(u8, output, "color=text \"[q] ordinary\"") != null);
    try testing.expect(std.mem.find(u8, output, "color=text \"[x]literal\"") != null);
    try testing.expectEqual(2, std.mem.count(u8, output, "\"•\""));
}

test "markdown: strike decorates only the closed inline span outside code" {
    var f = try MarkdownFrame.init("keep ~~old~~ and `~~code~~`\n~~open\nafter");
    defer f.deinit();
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    var struck: u32 = 0;
    for (result.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = result.user_data(cmd) orelse return error.MissingTextData;
        if (data.mods.strike) {
            try testing.expectEqualStrings("old", result.bytes(cmd.kind.text.text));
            try testing.expect(cmd.box.width > 0 and cmd.box.height > 0);
            struck += 1;
        }
    }
    try testing.expectEqual(1, struck);
    const output = f.renderer.recorded();
    for ([_][]const u8{ "keep", "~~code~~", "~~open", "after" }) |shown| {
        try testing.expect(std.mem.find(u8, output, shown) != null);
    }
}
fn label_center(result: *const titan.Frame, label: []const u8) !titan.event.Point {
    return (try label_box(result, label)).center();
}

fn label_box(result: *const titan.Frame, label: []const u8) !titan.metrics.Rect {
    for (result.commands) |cmd| {
        if (cmd.kind == .text and std.mem.eql(u8, result.bytes(cmd.kind.text.text), label)) {
            return cmd.box;
        }
    }
    return error.LabelNotShown;
}

test "markdown web link: a matched pointer click sends the exact target once" {
    const url = "https://docs.example:8443/a%20b?q=zig&n=1#part";
    var f = try MarkdownFrame.init("[docs](" ++ url ++ ") [elsewhere](http://example.org)");
    defer f.deinit();
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    const here = try label_center(&result, "docs");
    const other = try label_center(&result, "elsewhere");
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = here } });
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = here } });
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = other } });
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.press_key(.enter, .{});
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = here } });
    _ = try f.record();
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = here } });
    _ = try f.record();
    try testing.expectEqualStrings(url, f.view.take_web_url() orelse return error.MissingWebUrl);
    try testing.expect(f.view.take_web_url() == null);
    // A link does not consume a keyboard selection or select its timeline row.
    try testing.expect(f.view.cursor == null);
    try f.renderer.click(other);
    _ = try f.record();
    try testing.expectEqualStrings("http://example.org", f.view.take_web_url().?);
}

test "markdown web link: stale presses do not survive reordering or session reset" {
    var f = try MarkdownFrame.init("[one](https://a.test) [two](https://b.test)");
    defer f.deinit();
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    const point = try label_center(&result, "one");
    const press: titan.event.Data = .{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = point,
    } };
    const release: titan.event.Data = .{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = point,
    } };
    try f.renderer.push(press);
    _ = try f.record();
    try testing.expect(f.ctx.capture != .none);
    try apply(&f.timeline, f.arena.allocator(),
        \\{"session":"s","type":"item.delta","data":{"item":"a","field":"text","offset":0,
        \\ "text":"[two](https://b.test) [one](https://a.test)"}}
    );
    try f.renderer.push(release);
    const swapped = try f.record();
    try testing.expect(std.mem.find(u8, swapped, "\"two\"") != null);
    try testing.expect(f.view.take_web_url() == null);
    try f.renderer.push(press);
    _ = try f.record();
    try testing.expect(f.ctx.capture != .none);
    // App.set_current resets the view. Identical row ids and text must not reuse this press.
    f.view.reset();
    try f.renderer.push(release);
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
}

test "markdown web link: a path chip opens only the matching Changes section" {
    var f = try MarkdownFrame.init("`src/main.zig` [site](https://example.org)");
    defer f.deinit();
    try f.changes.load(&.{ .{ .path = "src/main.zig" }, .{ .path = "src/other.zig" } }, "", "");
    f.changes.files[0].open = false;
    f.changes.files[1].open = false;
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    try f.renderer.click(try label_center(&result, "main.zig"));
    _ = try f.record();
    try testing.expect(f.changes.files[0].open);
    try testing.expect(!f.changes.files[1].open);
    try testing.expect(f.view.take_web_url() == null);
}

/// The drawn frame after the server answers: `src/main.zig` exists, `a/b.zig` does not, and
/// the other asked paths get no answer.
fn file_chip_output(
    f: *MarkdownFrame,
    paths: *@import("../../../state/PathCache.zig"),
) ![]const u8 {
    f.paths = paths;
    f.session = "s";
    _ = try f.record();
    _ = try paths.take_batch(f.arena.allocator());
    try paths.receive(gpa, &.{
        .{ .path = "src/main.zig", .exists = true, .abs = "/p/src/main.zig" },
        .{ .path = "a/b.zig", .exists = false },
    });
    return f.record();
}

// reference: src/gui/app_markdown.odin:809 (a code span is a file chip only when
// md.looks_like_path holds and md_exists finds the file)
test "markdown: `+/-` is inline code, not a file chip" {
    var paths: @import("../../../state/PathCache.zig") = .{};
    defer paths.deinit(gpa);
    var f = try MarkdownFrame.init("a `+/-` b");
    defer f.deinit();
    const output = try file_chip_output(&f, &paths);
    try testing.expect(std.mem.find(u8, output, "\"+/-\"") != null);
}

// reference: src/gui/app_markdown.odin:809 (md_exists finds no file: inline code)
test "markdown: a path that does not exist is inline code, not a file chip" {
    var paths: @import("../../../state/PathCache.zig") = .{};
    defer paths.deinit(gpa);
    var f = try MarkdownFrame.init("`a/b.zig`\n\n| x |\n|---|\n| `c/d.zig` |");
    defer f.deinit();
    const output = try file_chip_output(&f, &paths);
    try testing.expect(std.mem.find(u8, output, "\"a/b.zig\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"b.zig\"") == null);
    // A table cell takes the same check.
    try testing.expect(std.mem.find(u8, output, "\"c/d.zig\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"d.zig\"") == null);
}

// reference: src/gui/app_markdown.odin:809 (md_exists finds the file: a file chip)
test "markdown: a path of an existing file is a file chip" {
    var paths: @import("../../../state/PathCache.zig") = .{};
    defer paths.deinit(gpa);
    var f = try MarkdownFrame.init("`src/main.zig`");
    defer f.deinit();
    const output = try file_chip_output(&f, &paths);
    // The chip shows the base name.
    try testing.expect(std.mem.find(u8, output, "\"main.zig\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"src/main.zig\"") == null);
}

// reference: src/gui/app_markdown.odin:854,865,873 (the chip box is the line box inset 2*S at the
// top and the bottom: `py + 2*S`, height `lh - 4*S`; the line height `lh` does not grow)
test "markdown: a file chip box is the line box inset 2 px, above the next line" {
    var paths: @import("../../../state/PathCache.zig") = .{};
    defer paths.deinit(gpa);
    var f = try MarkdownFrame.init("`src/main.zig`\n\nnext");
    defer f.deinit();
    _ = try file_chip_output(&f, &paths);
    const result = try f.frame();
    const line = try label_box(&result, "main.zig");
    const next = try label_box(&result, "next");
    var chip: ?titan.metrics.Rect = null;
    for (result.commands) |cmd| {
        if (cmd.kind == .border and cmd.box.contains(line.center())) chip = cmd.box;
    }
    const box = chip orelse return error.NoChip;
    // The text is centred in its line box: `ty = py + (lh - line_h[font])/2` (line 865).
    const line_h = f.ctx.metrics.chat.body_line;
    const top = line.center().y - line_h / 2;
    try testing.expectApproxEqAbs(2, box.y - top, 0.01);
    try testing.expectApproxEqAbs(2, (top + line_h) - (box.y + box.height), 0.01);
    try testing.expect(box.y + box.height <= next.center().y - line_h / 2);
}

test "markdown web link: blocked targets and image labels stay inert" {
    var f = try MarkdownFrame.init(
        "[file](file:///tmp/a) [relative](doc.txt) [unsafe](javascript:bad)\n" ++
            "[control](https://example.org/%0a) [tab](https://example.org/a\tb)\n" ++
            "![image](https://example.org/image.png) [broken](https:///a)",
    );
    defer f.deinit();
    const labels = [_][]const u8{
        "file", "relative", "unsafe", "control", "tab", "image", "broken",
    };
    for (labels) |label| {
        const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
        const point = try label_center(&result, label);
        try f.renderer.click(point);
        _ = try f.record();
        try testing.expect(f.view.take_web_url() == null);
    }
}

test "markdown inline code inside bold: renders code pills without literal backticks" {
    var paths: @import("../../../state/PathCache.zig") = .{};
    defer paths.deinit(gpa);
    var f = try MarkdownFrame.init(
        "**`18/18`**\n\n**Checks na integração (`m-195`, em `int-w2`):**\n\n**`src/main.zig`**",
    );
    defer f.deinit();
    const output = try file_chip_output(&f, &paths);
    try testing.expect(std.mem.find(u8, output, "\"18/18\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"m-195\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"int-w2\"") != null);
    try testing.expect(std.mem.find(u8, output, "\"main.zig\"") != null);
    try testing.expect(std.mem.findScalar(u8, output, '`') == null);
    try testing.expect(std.mem.find(u8, output, "**") == null);
}

test "markdown file link: clicking file:// link with line range emits source target, not web url" {
    var f = try MarkdownFrame.init(
        "See [agent.zig](file:///p/server/agent.zig#L2299-L2370) and " ++
            "[docs](https://example.org) and plain text.",
    );
    defer f.deinit();
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    try f.renderer.click(try label_center(&result, "agent.zig"));
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
    const source = f.view.take_source() orelse return error.SourceNotOpened;
    try testing.expectEqualStrings("/p/server/agent.zig", source.path);
    try testing.expectEqual(@as(?u32, 2299), source.line);

    // External https link still opens as web URL.
    const r2 = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    try f.renderer.click(try label_center(&r2, "docs"));
    _ = try f.record();
    try testing.expectEqualStrings("https://example.org", f.view.take_web_url() orelse "");
    try testing.expect(f.view.take_source() == null);

    // Non-link plain text triggers neither.
    const r3 = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    try f.renderer.click(try label_center(&r3, " and plain text."));
    _ = try f.record();
    try testing.expect(f.view.take_web_url() == null);
    try testing.expect(f.view.take_source() == null);
}

test "markdown file link: percent-encoded file:// path decodes cleanly on click" {
    var f = try MarkdownFrame.init("[my file](file:///p/my%20dir/my%20file.zig#L15)");
    defer f.deinit();
    const result = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
    try f.renderer.click(try label_center(&result, "my file"));
    _ = try f.record();
    const source = f.view.take_source() orelse return error.SourceNotOpened;
    try testing.expectEqualStrings("/p/my dir/my file.zig", source.path);
    try testing.expectEqual(@as(?u32, 15), source.line);
}

// reference: src/gui/app_msg_actions.odin:60-62 (each button one line high, 8 px apart) and
// src/gui/app_msg_actions.odin:89-91 (the time beside them)
test "message footer: keep order, gap and icon size at both densities" {
    for ([_]f32{ 1, 2 }) |density| {
        var frame_state: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        defer frame_state.deinit();
        frame_state.renderer.deinit();
        const metrics = titan.metrics.Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
        frame_state.renderer = .init(gpa, metrics.with_density(density));
        frame_state.tz_offset_s = 0;
        const arena = frame_state.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
            \\{"id":"u","kind":"user_message","status":"completed",
            \\"at":"2025-10-29T14:03:22Z","data":{"text":"What time is it?"}},
            \\{"id":"a","kind":"agent_message","status":"completed",
            \\"at":"2025-10-29T14:04:25Z","data":{"text":"Time to ship.\n\nReady."}}]}
        , .{ .ignore_unknown_fields = true });
        try frame_state.timeline.load(arena, snapshot);
        const initial = try frame_state.record();
        try testing.expect(frame_state.ctx.find_tag("copy_message") == null);
        try testing.expect(std.mem.find(u8, initial, "14:03") == null);
        try testing.expect(std.mem.find(u8, initial, "14:04") == null);

        try frame_state.renderer.move_to(frame_state.ctx, "user_bubble");
        try expect_message_footer(&frame_state, "14:03", true);
        try frame_state.renderer.click_tag(frame_state.ctx, "copy_message");
        _ = try frame_state.record();
        try testing.expectEqualStrings("What time is it?", frame_state.renderer.clipboard_text());

        const layout = try titan.renderer.run_frame(
            frame_state.ctx,
            &frame_state.renderer,
            &frame_state,
        );
        const first_line = try label_center(&layout, "Time to ship.");
        try frame_state.renderer.push(.{ .motion = .{ .position = first_line } });
        try expect_message_footer(&frame_state, "14:04", false);
        try frame_state.renderer.click_tag(frame_state.ctx, "copy_message");
        _ = try frame_state.record();
        const copied = frame_state.renderer.clipboard_text();
        try testing.expectEqualStrings("Time to ship.\n\nReady.", copied);
    }
}

// The app runs the selection input before the timeline draws. A press on the top of a footer
// button is within the hit pad of the text line above it: the button must take the press, and
// no selection may start.
test "message footer: Copy and Copy turn as Markdown take a press near the text above" {
    for ([_]f32{ 1, 2 }) |density| {
        var frame_state: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        defer frame_state.deinit();
        frame_state.renderer.deinit();
        const metrics = titan.metrics.Metrics.pixels(.{ .width = 1400, .height = 900 }, 1);
        frame_state.renderer = .init(gpa, metrics.with_density(density));
        frame_state.select = true;
        frame_state.tz_offset_s = 0;
        const arena = frame_state.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
            \\{"id":"u","kind":"user_message","status":"completed",
            \\"at":"2025-10-29T14:03:22Z","data":{"text":"fix the build"}},
            \\{"id":"a","kind":"agent_message","status":"completed",
            \\"at":"2025-10-29T14:04:25Z","data":{"text":"Fixed the build."}}]}
        , .{ .ignore_unknown_fields = true });
        try frame_state.timeline.load(arena, snapshot);
        const ctx = frame_state.ctx;
        const layout = try titan.renderer.run_frame(ctx, &frame_state.renderer, &frame_state);
        const reply = try label_center(&layout, "Fixed the build.");
        try frame_state.renderer.push(.{ .motion = .{ .position = reply } });
        _ = try frame_state.record();

        try press_top_of(&frame_state, "copy_turn_md");
        try testing.expectEqual(null, frame_state.view.selection.anchor);
        try testing.expectEqualStrings(
            "## User\n\nfix the build\n\n## Assistant\n\nFixed the build.",
            frame_state.renderer.clipboard_text(),
        );
        const turn_copied = try frame_state.record();
        try testing.expect(std.mem.find(u8, turn_copied, "\"Copied\"") != null);

        try press_top_of(&frame_state, "copy_message");
        try testing.expectEqual(null, frame_state.view.selection.anchor);
        try testing.expectEqualStrings("Fixed the build.", frame_state.renderer.clipboard_text());
    }
}

/// A click one pixel below the top edge of the element with `tag`, press and release in one
/// frame, as the app gets it.
fn press_top_of(frame_state: *MarkdownFrame, tag: []const u8) !void {
    const ctx = frame_state.ctx;
    const id = ctx.find_tag(tag) orelse return error.MissingButton;
    const box = ctx.box_of(id) orelse return error.MissingButtonBox;
    const at: titan.event.Point = .{ .x = box.center().x, .y = box.y + 1 };
    try frame_state.renderer.push(.{ .motion = .{ .position = at } });
    const press: titan.event.Mouse = .{ .button = .left, .action = .press, .position = at };
    var release = press;
    release.action = .release;
    try frame_state.renderer.push(.{ .mouse = press });
    try frame_state.renderer.push(.{ .mouse = release });
    _ = try frame_state.record();
}

// reference: src/gui/app_msg_actions.odin:89-91 (the time is local: local_offset_s, then
// format_hm)
test "message footer: the time is the local time of the message, not UTC" {
    var frame_state: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer frame_state.deinit();
    frame_state.tz_offset_s = -3 * 3600;
    const arena = frame_state.arena.allocator();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"u","kind":"user_message","status":"completed",
        \\"at":"2025-10-29T03:40:22Z","data":{"text":"What time is it?"}}]}
    , .{ .ignore_unknown_fields = true });
    try frame_state.timeline.load(arena, snapshot);
    _ = try frame_state.record();
    try frame_state.renderer.move_to(frame_state.ctx, "user_bubble");
    const shown = try frame_state.record();
    try testing.expect(std.mem.find(u8, shown, "\"00:40\"") != null);
    try testing.expect(std.mem.find(u8, shown, "\"03:40\"") == null);
}

fn expect_message_footer(frame_state: *MarkdownFrame, time: []const u8, user: bool) !void {
    const ctx = frame_state.ctx;
    const result = try titan.renderer.run_frame(ctx, &frame_state.renderer, frame_state);
    const id = ctx.find_tag("copy_message") orelse return error.MissingCopyButton;
    const button = ctx.box_of(id) orelse return error.MissingCopyBox;
    try testing.expectEqual(@as(f32, 18.5), button.width);
    try testing.expectEqual(button.width, button.height);
    var icon_count: u8 = 0;
    var time_count: u8 = 0;
    for (result.commands) |*cmd| {
        if (cmd.kind != .text) continue;
        const data = result.user_data(cmd) orelse continue;
        if (data.icon == .copy) {
            icon_count += 1;
            try testing.expectEqual(@as(f32, 14), data.icon_size.pixels(.copy));
            try testing.expectApproxEqAbs(button.center().x, cmd.box.center().x, 0.5);
            try testing.expectApproxEqAbs(button.center().y, cmd.box.center().y, 0.5);
        } else if (std.mem.eql(u8, result.bytes(cmd.kind.text.text), time)) {
            time_count += 1;
            const left, const right = if (user) .{ cmd.box, button } else .{ button, cmd.box };
            const gap = right.x - (left.x + left.width);
            try testing.expectApproxEqAbs(@as(f32, 8), gap, 0.5);
            try testing.expectApproxEqAbs(button.center().y, cmd.box.center().y, 0.5);
        }
    }
    try testing.expectEqual(1, icon_count);
    try testing.expectEqual(1, time_count);
}

// reference: src/gui/app_extra_rows.odin:14-75 (group_digits, reduction_label, layout_extra)
test "timeline extra rows: group_digits, reduction_label, and expandable compaction row" {
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("999", timeline_view.group_digits(&buf, 999));
    try testing.expectEqualStrings("148,200", timeline_view.group_digits(&buf, 148_200));
    try testing.expectEqualStrings("1,000,000", timeline_view.group_digits(&buf, 1_000_000));

    var label_buf: [128]u8 = undefined;
    try testing.expectEqualStrings(
        "History summarized · ~148,200 → ~42,100 tokens",
        timeline_view.reduction_label(&label_buf, .{
            .tokens_before = 148_200,
            .tokens_after = 42_100,
            .reduction_kind = .history_summary,
        }),
    );
    try testing.expectEqualStrings(
        "Tool results reduced · ~80,000 → ~20,000 tokens",
        timeline_view.reduction_label(&label_buf, .{
            .tokens_before = 80_000,
            .tokens_after = 20_000,
            .reduction_kind = .tool_results,
        }),
    );
    try testing.expectEqualStrings(
        "Context compacted from 50,000 tokens",
        timeline_view.reduction_label(&label_buf, .{
            .tokens_before = 50_000,
        }),
    );
    try testing.expectEqualStrings(
        "History summarized from ~50,000 tokens",
        timeline_view.reduction_label(&label_buf, .{
            .tokens_before = 50_000,
            .reduction_kind = .history_summary,
        }),
    );
    try testing.expectEqualStrings(
        "Context compacted",
        timeline_view.reduction_label(&label_buf, .{}),
    );

    const snap =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"c1","kind":"compaction","status":"completed","data":{
        \\"summary":"Kept key facts.","tokens_before":50000,"tokens_after":12000,
        \\"x-ymir/reduction_kind":"history_summary"}}
        \\]}
    ;
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    try f.load(snap);
    defer f.deinit();
    const collapsed = try f.frame();
    _ = try label_box(&collapsed, "History summarized · ~50,000 → ~12,000 tokens");
    try testing.expectError(error.LabelNotShown, label_box(&collapsed, "Kept key facts."));
    f.view.set_open(0, true);
    const expanded = try f.frame();
    _ = try label_box(&expanded, "Kept key facts.");
}

test "compaction row: inserting an item before an open row keeps the compaction row closed" {
    const before_snap =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"c0","kind":"compaction","status":"completed","data":{
        \\"summary":"Earlier summary body.","tokens_before":30000,"tokens_after":10000,
        \\"x-ymir/reduction_kind":"history_summary"}}
        \\]}
    ;
    const after_snap =
        \\{"snapshot_seq":2,"session":{"id":"s","status":"idle","last_seq":2},"items":[
        \\{"id":"c1","kind":"compaction","status":"completed","data":{
        \\"summary":"Compacted summary body.","tokens_before":50000,"tokens_after":12000,
        \\"x-ymir/reduction_kind":"history_summary"}},
        \\{"id":"c0","kind":"compaction","status":"completed","data":{
        \\"summary":"Earlier summary body.","tokens_before":30000,"tokens_after":10000,
        \\"x-ymir/reduction_kind":"history_summary"}}
        \\]}
    ;
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load(before_snap);
    _ = try f.frame();
    f.view.set_open(0, true);
    const open_before = try f.frame();
    _ = try label_box(&open_before, "Earlier summary body.");

    try f.load(after_snap);
    const after = try f.frame();
    _ = try label_box(&after, "History summarized · ~50,000 → ~12,000 tokens");
    try testing.expectError(error.LabelNotShown, label_box(&after, "Compacted summary body."));
    _ = try label_box(&after, "Earlier summary body.");
}

test "compaction row: summary with tab renders spacing between line number and code" {
    const snap =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"c1","kind":"compaction","status":"completed","data":{
        \\"summary":"433\tfunction!","tokens_before":50000,"tokens_after":12000,
        \\"x-ymir/reduction_kind":"history_summary"}}
        \\]}
    ;
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load(snap);
    _ = try f.frame();
    f.view.set_open(0, true);
    const expanded = try f.frame();
    const num_box = try label_box(&expanded, "433");
    const code_box = try label_box(&expanded, "function!");
    try testing.expect(code_box.x > num_box.x + num_box.width + 1.0);
}

// reference: src/gui/app_tools.odin:645-881 (tool_input_block, out_wraps, tool_out_full, out_piece)
test "tool row: out_wraps, tool_out_full, ANSI output rendering, and executed script toggle" {
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    try testing.expect(!view.tool_out_full(0));
    view.output_full.set(0);
    try testing.expect(view.tool_out_full(0));
    try testing.expect(view.out_wraps(0, true));
    try testing.expect(!view.out_wraps(0, false));

    view.output_wrap_set.set(0);
    view.output_wrap.setValue(0, false);
    try testing.expect(!view.out_wraps(0, true));

    var f = try MarkdownFrame.init_tool(
        "codemode",
        "\"args\":{\"code\":\"local a = 1\"}," ++
            "\"output\":\"\\u001b[32mok\\u001b[0m\"",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    try show_actions(&f);
    const first = try f.frame();
    _ = try tag_box(&f, "output_wrap");
    try testing.expect(std.mem.find(u8, try f.record(), "\"No wrap\"") == null);
    _ = try label_box(&first, "ok");
    try testing.expect(std.mem.find(u8, try f.record(), "Show as executed") == null);
}

// reference: src/gui/app_turn_md.odin:14-88, app_msg_actions.odin:84 (Copy turn as Markdown)
test "timeline view: write_turn_markdown formats prompt, replies, and tool lines byte for byte" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"fix the build"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Checking first."}},
        \\{"id":"t1","kind":"tool_call","status":"failed","data":{"tool":"bash",
        \\"args":{"command":"make"},"output":"error\n\nCommand exited with code 2"}},
        \\{"id":"t2","kind":"tool_call","status":"completed","data":{"tool":"read",
        \\"args":{"path":"src/foo.odin"},"output":"x"}},
        \\{"id":"t3","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\"args":{"path":"src/foo.odin"},"output":"ok",
    ++ "\"result\":{\"patch\":\"--- a/src/foo.odin\\n+++ b/src/foo.odin\\n" ++
        "@@ -10,3 +10,4 @@\\n ctx\\n-old line\\n+new line one\\n+new line two\\n\"}}}," ++
        \\{"id":"a2","kind":"agent_message","status":"completed","data":{"text":"Fixed the build."}}
        \\]}
    , .{ .ignore_unknown_fields = true });
    try timeline.load(arena, snap);
    var buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try timeline_view.write_turn_markdown(&timeline, 0, timeline.row_count(), &w);
    try testing.expectEqualStrings(
        "## User\n\nfix the build\n\n## Assistant\n\nChecking first.\n\n" ++
            "- Ran `make` (exit 2)\n- Read `src/foo.odin`\n" ++
            "- Edited `src/foo.odin` (+2 \xe2\x88\x921)" ++
            "\n\nFixed the build.",
        w.buffered(),
    );
}

// reference: src/gui/app_markdown.odin:1143-1189 (Show Work on failed-only finished turn)
test "timeline view: failed-only finished turn draws Show Work while keeping failures visible" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const arena = f.arena.allocator();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"fix parser"}},
        \\{"id":"t1","kind":"tool_call","status":"failed","data":{"tool":"edit",
        \\"args":{"path":"src/parser.odin"},"error":"missing"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Could not edit."}}
        \\]}
    , .{ .ignore_unknown_fields = true });
    try f.timeline.load(arena, snap);
    const out = try f.record();
    try testing.expect(std.mem.find(u8, out, "Show Work") != null);
    try testing.expect(std.mem.find(u8, out, "Failed to edit") != null);
    try testing.expect(std.mem.find(u8, out, "Could not edit.") != null);
}

// reference: src/gui/app_markdown.odin:953-957,1031-1034 (unwrapped code clips & toggles wrap)
test "timeline view: unwrapped code block clips overflow until wrap toggle is clicked" {
    var f = try MarkdownFrame.init(
        "```python\n" ++
            "this_is_a_very_long_line_of_code_that_does_not_fit = one + two + three + " ++
            "four + five + six + seven + eight + nine + ten + \"LASTWORD\"\n```",
    );
    defer f.deinit();
    const initial = try f.record();
    try testing.expect(std.mem.find(u8, initial, "LASTWORD") == null);
    try f.renderer.move_to(f.ctx, "markdown_fence");
    _ = try f.record();
    try click(&f, try Testing.center_of(f.ctx, "wrap_fence"));
    const wrapped = try f.record();
    try testing.expect(std.mem.find(u8, wrapped, "LASTWORD") != null);
}

// no reference test: the reference clips a script line at the card's right edge; user
// decision 2026-12-04 (this task): a script line wraps at the card with a hanging indent.
test "script card: a long script line wraps inside the card under its indent" {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(gpa);
    try line.appendSlice(gpa, "    local value = w00");
    for (1..40) |n| try line.print(gpa, " + w{d:0>2}", .{n});
    try line.appendSlice(gpa, " + LASTWORD");
    const fields = try std.mem.concat(gpa, u8, &.{
        "\"args\":{\"code\":\"edit{path=\\\"a.zig\\\", old=[=[\\n",
        line.items,
        "\\n]=]}\"},\"output\":\"done\"",
    });
    defer gpa.free(fields);
    var f = try MarkdownFrame.init_tool("codemode", fields, "completed");
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();
    const result = try f.frame();
    const card = try tag_box(&f, "markdown_fence");
    var first: ?titan.metrics.Rect = null;
    var first_len: usize = 0;
    var last: ?titan.metrics.Rect = null;
    var rows: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        const text = result.bytes(cmd.kind.text.text);
        if (std.mem.find(u8, text, " + w") == null and !std.mem.endsWith(u8, text, "LASTWORD")) {
            continue;
        }
        rows += 1;
        // No glyph of the line passes the card's right edge.
        try testing.expect(cmd.box.x + cmd.box.width <= card.x + card.width);
        try testing.expect(cmd.box.x >= card.x);
        if (std.mem.startsWith(u8, text, "local value")) {
            first = cmd.box;
            first_len = text.len;
        }
        if (std.mem.endsWith(u8, text, "LASTWORD")) last = cmd.box;
    }
    try testing.expect(rows >= 2);
    const head = first orelse return error.LabelNotShown;
    const tail = last orelse return error.LabelNotShown;
    try testing.expect(tail.y > head.y);
    // A mono column: the advance of one letter of the first row's label.
    const column = head.width / @as(f32, @floatFromInt(first_len));
    // The first row starts after its 4-column indent; a continuation row 2 columns further.
    try testing.expectApproxEqAbs(head.x + 2 * column, tail.x, 0.01);
    // Copy keeps the script's bytes.
    try show_actions(&f);
    try click(&f, try Testing.center_of(f.ctx, "code_copy"));
    _ = try f.record();
    const code = try std.mem.concat(gpa, u8, &.{
        "edit{path=\"a.zig\", old=[=[\n", line.items, "\n]=]}",
    });
    defer gpa.free(code);
    // The test renderer keeps the start of a copy.
    const kept = @min(code.len, titan.testing.clipboard_bytes_max);
    try testing.expectEqualStrings(code[0..kept], f.renderer.clipboard_text());
}

// no reference test: user report 2026-12-04, a running script card lost the end of line 1
// and all of line 2.
test "script card: a running script shows every line of its script, wrapped" {
    const script = "local r = run({cmd=\"zig build test -Dgui -j2 " ++
        "-Dfilter='sideways bar' --summary all 2>&1 | grep -E 'run test|error' | head; " ++
        "echo EXIT ${PIPESTATUS[0]}\", timeout=1800},{structured=true})\n" ++
        "text(r.text or r.tail)";
    // The script streams in: the card first draws its first 100 bytes, then all of it.
    const partial = try gpa.print("\"args\":{{\"code\":{f}}}", .{
        std.json.fmt(script[0..100], .{}),
    });
    defer gpa.free(partial);
    var f = try MarkdownFrame.init_tool("codemode", partial, "running");
    defer f.deinit();
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();
    const json = try f.arena.allocator().print(
        "{{\"snapshot_seq\":2," ++
            "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":2}}," ++
            "\"items\":[{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
            "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":{f}}}}}}}]}}",
        .{std.json.fmt(script, .{})},
    );
    try f.load(json);
    _ = try f.record();
    const result = try f.frame();
    const card = try tag_box(&f, "markdown_fence");
    var drawn: std.ArrayList(u8) = .empty;
    defer drawn.deinit(gpa);
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < card.y or cmd.box.y >= card.y + card.height) continue;
        const text = result.bytes(cmd.kind.text.text);
        if (std.mem.find(u8, script, text) == null) continue;
        try testing.expect(cmd.box.x + cmd.box.width <= card.x + card.width);
        for (text) |byte| if (byte != ' ') try drawn.append(gpa, byte);
    }
    var want: std.ArrayList(u8) = .empty;
    defer want.deinit(gpa);
    for (script) |byte| if (byte != ' ' and byte != '\n') try want.append(gpa, byte);
    try testing.expectEqualStrings(want.items, drawn.items);
}

/// A 1000 px wide frame of `turns` turns: a user message "Question <n>" and a reply
/// "Answer <n>". The column is 704 px wide, so 148 px of room stay at its left.
fn rail_frame(turns: u32, reply_lines: u32) !MarkdownFrame {
    var f: MarkdownFrame = .{
        .ctx = try Context.create(gpa, .{}),
        .renderer = .init(gpa, .pixels(.{ .width = 1000, .height = 480 }, 1)),
    };
    errdefer f.deinit();
    const arena = f.arena.allocator();
    var items: std.ArrayList(u8) = .empty;
    var reply: std.ArrayList(u8) = .empty;
    for (0..reply_lines) |line| try reply.print(arena, "\\n\\nmore {d}", .{line});
    for (1..turns + 1) |n| {
        if (n > 1) try items.append(arena, ',');
        try items.print(arena, "{{\"id\":\"u{d}\",\"kind\":\"user_message\"," ++
            "\"status\":\"completed\",\"data\":{{\"text\":\"Question {d}\"}}}}," ++
            "{{\"id\":\"a{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"Answer {d}{s}\"}}}}", .{ n, n, n, n, reply.items });
    }
    const json = try arena.print("{{\"snapshot_seq\":1," ++
        "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
        "\"items\":[{s}]}}", .{items.items});
    try f.load(json);
    return f;
}

/// The recorded rectangles with `tag`, in order.
fn tagged_lines(output: []const u8, tag: []const u8, out: [][]const u8) usize {
    var count: usize = 0;
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "rectangle ")) continue;
        if (!std.mem.endsWith(u8, line, tag)) continue;
        if (count < out.len) out[count] = line;
        count += 1;
    }
    return count;
}

// reference: src/gui/app_rail.odin:64-78 (one strip per non-empty user message, at least
// rail.MIN_ITEMS, box RAIL_LEFT from the timeline's left and centred, (n - 1) * RAIL_SPACING
// high) and 152-171 (2 px strips, idle width RAIL_STRIP_W * rail.scale_of(-1)), rail.odin:46-49
test "timeline rail: one strip per user message, centred at the timeline's left" {
    var f = try rail_frame(3, 0);
    defer f.deinit();
    _ = try f.record();
    const output = try f.record();
    var lines: [8][]const u8 = undefined;
    try testing.expectEqual(3, tagged_lines(output, "tag=rail_strip", &lines));
    // h = 2 * 8 = 16, box.y = round((480 - 16) / 2) = 232, strip j at round(232 + j * 8 - 1).
    try testing.expect(std.mem.startsWith(u8, lines[0], "rectangle 12,231 7.992x2 "));
    try testing.expect(std.mem.startsWith(u8, lines[1], "rectangle 12,239 7.992x2 "));
    try testing.expect(std.mem.startsWith(u8, lines[2], "rectangle 12,247 7.992x2 "));

    var one = try rail_frame(1, 0);
    defer one.deinit();
    _ = try one.record();
    try testing.expectEqual(0, tagged_lines(try one.record(), "tag=rail_strip", &lines));
}

// reference: src/gui/app_rail.odin:82-89 (the pointer picks the message), 146-157 (the
// active strip full width), 220-271 (the card: prompt, then the reply, RAIL_CARD_X right of
// the box, RAIL_CARD_W wide, top-aligned on the first strip)
test "timeline rail: the strip under the pointer widens and shows its prompt and reply" {
    var f = try rail_frame(3, 0);
    defer f.deinit();
    _ = try f.record();
    _ = try f.record();
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 232 } } });
    _ = try f.record();
    const output = try f.record();
    var lines: [8][]const u8 = undefined;
    try testing.expectEqual(3, tagged_lines(output, "tag=rail_strip", &lines));
    try testing.expect(std.mem.startsWith(u8, lines[0], "rectangle 12,231 24x2 "));
    try testing.expect(std.mem.startsWith(u8, lines[1], "rectangle 12,239 16.008x2 "));
    // The card: 2 * 12 padding + a 20 px prompt line + 4 + one 20 px reply line = 68.
    try testing.expectEqual(1, tagged_lines(output, "tag=rail_card", &lines));
    try testing.expect(std.mem.startsWith(u8, lines[0], "rectangle 44,232 320x68 "));
    const card = output[std.mem.find(u8, output, "tag=rail_card").?..];
    try testing.expect(std.mem.find(u8, card, "\"Question 1\"") != null);
    try testing.expect(std.mem.find(u8, card, "\"Answer 1\"") != null);
}

// reference: src/gui/app_rail.odin:91-95 (a click on the strips scrolls to the message) and
// 181-185 (`rail_go`), app_layout.odin:986 (the message goes under the view's top)
test "timeline rail: a click on the first strip brings the first prompt to the top" {
    var f = try rail_frame(12, 6);
    defer f.deinit();
    _ = try f.record();
    const before = try f.record();
    try testing.expect(std.mem.find(u8, before, "\"Question 1\"") == null);
    // 12 strips: h = 11 * 8 = 88, box.y = round((480 - 88) / 2) = 196.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 196 } } });
    _ = try f.record();
    try testing.expect(f.view.rail.active == 1);
    try click(&f, .{ .x = 20, .y = 196 });
    try testing.expect(f.view.rail_go != null or f.view.away);
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    const after = try f.record();
    const at = std.mem.find(u8, after, "\"Question 1\"") orelse return error.TextNotShown;
    const line_start = std.mem.findLast(u8, after[0..at], "\n").? + 1;
    var parts = std.mem.splitAny(u8, after[line_start..at], " ,");
    _ = parts.next();
    _ = parts.next();
    const y = try std.fmt.parseFloat(f32, parts.next().?);
    try testing.expect(y < 60);
}

fn recorded_text_y(output: []const u8, needle: []const u8) !f32 {
    const body = if (std.mem.find(u8, output, "tag=rail")) |rail| output[0..rail] else output;
    const at = std.mem.find(u8, body, needle) orelse return error.TextNotShown;
    const line_start = if (std.mem.findLast(u8, body[0..at], "\n")) |nl| nl + 1 else 0;
    var parts = std.mem.splitAny(u8, body[line_start..at], " ,");
    _ = parts.next();
    _ = parts.next();
    return std.fmt.parseFloat(f32, parts.next() orelse return error.BadLine);
}

// reference: src/gui/app_rail.odin:200 (clamp target to max(content_h - view_h, 0)) and
// src/ui/widgets.odin:222-227 (stuck turns on at scroll end)
test "timeline rail: last and second-last of a short tail clamp to scroll_max and follow" {
    var f = try rail_frame(12, 0);
    defer f.deinit();
    _ = try f.record();
    const tail = try f.record();
    const scroll_max = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expect(scroll_max > 0);
    try testing.expect(!f.view.away);
    try testing.expect(std.mem.find(u8, tail, "\"Question 1\"") == null);
    try testing.expect(std.mem.find(u8, tail, "\"Question 11\"") != null);
    const tail_y = try recorded_text_y(tail, "\"Answer 12\"");
    try testing.expect(tail_y > 360);

    // 12 strips: h = 11 * 8 = 88, box.y = round((480 - 88) / 2) = 196.
    // Clicking the last strip while already at the tail stays at scroll_max (no empty band).
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 284 } } });
    _ = try f.record();
    try testing.expectEqual(@as(u32, 12), f.view.rail.active);
    try click(&f, .{ .x = 20, .y = 284 });
    const stay_tail = try f.record();
    const stay_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(scroll_max, stay_scroll);
    try testing.expectEqual(tail_y, try recorded_text_y(stay_tail, "\"Answer 12\""));
    try testing.expect(!f.view.away);

    // Jump to the first message so the view is scrolled away from the tail.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 196 } } });
    _ = try f.record();
    try click(&f, .{ .x = 20, .y = 196 });
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    const at_top = try f.record();
    try testing.expect(try recorded_text_y(at_top, "\"Question 1\"") < 60);
    try testing.expect(f.view.away);
    try testing.expect(std.mem.find(u8, at_top, "\"Scroll to end\"") != null);

    // Click the last strip (strip 11, y = 196 + 11 * 8 = 284): clamps to scroll_max on the
    // jump frame itself (the frame `ctx.refresh` renders, before any later pointer motion).
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 284 } } });
    _ = try f.record();
    try testing.expectEqual(@as(u32, 12), f.view.rail.active);
    try click(&f, .{ .x = 20, .y = 284 });
    const after_last = try f.record();
    const last_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(scroll_max, last_scroll);
    try testing.expectEqual(tail_y, try recorded_text_y(after_last, "\"Answer 12\""));
    try testing.expect(!f.view.away);
    try testing.expect(std.mem.find(u8, after_last, "\"Scroll to end\"") == null);
    var lit: [12][]const u8 = undefined;
    try testing.expect(tagged_lines(after_last, "tag=rail_lit", &lit) >= 2);

    // Rail tick hit after the clamp: clicking strip 0 jumps back to Question 1.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 196 } } });
    _ = try f.record();
    try testing.expectEqual(@as(u32, 1), f.view.rail.active);
    try click(&f, .{ .x = 20, .y = 196 });
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    const back_top = try f.record();
    try testing.expect(try recorded_text_y(back_top, "\"Question 1\"") < 60);
    try testing.expect(f.view.away);

    // Click the second-last strip (strip 10, y = 196 + 10 * 8 = 276): short tail also clamps.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 276 } } });
    _ = try f.record();
    try testing.expectEqual(@as(u32, 11), f.view.rail.active);
    try click(&f, .{ .x = 20, .y = 276 });
    const after_prev = try f.record();
    const prev_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(scroll_max, prev_scroll);
    try testing.expectEqual(tail_y, try recorded_text_y(after_prev, "\"Answer 12\""));
    try testing.expect(!f.view.away);
    try testing.expect(std.mem.find(u8, after_prev, "\"Scroll to end\"") == null);

    // Follow-tail is active: streamed text appended to the last reply stays visible at the end.
    const arena = f.arena.allocator();
    try apply(&f.timeline, arena, "{\"session\":\"s\",\"type\":\"item.delta\"," ++
        "\"data\":{\"item\":\"a12\",\"field\":\"text\",\"offset\":9,\"text\":\" tail follow\"}}");
    try testing.expect(try shows(&f, "Answer 12 tail follow"));
    try testing.expect(!f.view.away);

    // Rail tick hit still works after the second-last clamp and follow.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 196 } } });
    _ = try f.record();
    try testing.expectEqual(@as(u32, 1), f.view.rail.active);
    try click(&f, .{ .x = 20, .y = 196 });
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    try testing.expect(try recorded_text_y(try f.record(), "\"Question 1\"") < 60);

    // Short conversation (scroll_max == 0): clicking the last strip does not scroll past 0.
    var short = try rail_frame(3, 0);
    defer short.deinit();
    _ = try short.record();
    _ = try short.record();
    const short_before = (short.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(@as(f32, 0), short_before);
    try short.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 248 } } });
    _ = try short.record();
    try testing.expectEqual(@as(u32, 3), short.view.rail.active);
    try click(&short, .{ .x = 20, .y = 248 });
    const short_after = try short.record();
    const short_scroll = (short.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(@as(f32, 0), short_scroll);
    try testing.expect(try recorded_text_y(short_after, "\"Question 1\"") < 60);
    try testing.expect(!short.view.away);
}

fn label_of_tag(f: *const MarkdownFrame, tag: []const u8) ![]const u8 {
    const id = f.ctx.find_tag(tag) orelse return error.TagNotFound;
    for (f.ctx.data.items) |data| {
        if (data.id == id and data.label.len > 0) return f.ctx.event_text(data.label);
    }
    return error.MissingLabel;
}

// reference: src/gui/app_rail.odin:20-21, 117-137 (`RAIL_NAV_REACH`, `RAIL_NAV`, prev/next
// chevrons centred 4 px right of box.x, 2 px above/below box, shown on hover, tooltips
// i18n.odin:1807-1808) and timeline_view.zig RJ clamp/follow-tail path.
test "timeline rail: prev and next chevrons draw with labels, step turns, and follow at end" {
    var f = try rail_frame(12, 6);
    defer f.deinit();
    _ = try f.record();
    const rest = try f.record();
    const scroll_max = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expect(scroll_max > 0);
    // 12 strips: h = 11 * 8 = 88, box.x = 12, box.y = round((480 - 88) / 2) = 196.
    // d = 20, nav_x = 6; prev y = 196 - 2 - 20 = 174; next y = 196 + 88 + 2 = 286.
    const prev_box = try tag_box(&f, "rail_prev");
    const next_box = try tag_box(&f, "rail_next");
    const want_prev: titan.metrics.Rect = .{ .x = 6, .y = 174, .width = 20, .height = 20 };
    const want_next: titan.metrics.Rect = .{ .x = 6, .y = 286, .width = 20, .height = 20 };
    try testing.expectEqual(want_prev, prev_box);
    try testing.expectEqual(want_next, next_box);
    try testing.expectEqualStrings("Previous turn", try label_of_tag(&f, "rail_prev"));
    try testing.expectEqualStrings("Next turn", try label_of_tag(&f, "rail_next"));
    // At rest, chevrons stay hidden (shown under the pointer).
    try testing.expect(std.mem.find(u8, rest, "icon=chevron_up") == null);
    try testing.expect(std.mem.find(u8, rest, "icon=chevron_down") == null);

    // Hovering each chevron reveals its icon and tooltip.
    try testing.expectEqualStrings("Previous turn", try tip_of(&f, "rail_prev"));
    const prev_hover = try f.record();
    try testing.expect(std.mem.find(u8, prev_hover, "icon=chevron_up") != null);
    try testing.expect(std.mem.find(u8, prev_hover, "tag=rail_card") == null);
    try testing.expectEqualStrings("Next turn", try tip_of(&f, "rail_next"));
    const next_hover = try f.record();
    try testing.expect(std.mem.find(u8, next_hover, "icon=chevron_down") != null);
    try testing.expect(std.mem.find(u8, next_hover, "tag=rail_card") == null);

    // Jump to the first turn: Previous is disabled and clicking does nothing visible.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 196 } } });
    _ = try f.record();
    try click(&f, .{ .x = 20, .y = 196 });
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    const at_first = try f.record();
    const first_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    const q1_y = try recorded_text_y(at_first, "\"Question 1\"");
    try testing.expectEqual(@as(f32, 0), first_scroll);
    try testing.expect(f.view.away);

    try f.renderer.move_to(f.ctx, "rail_prev");
    const prev_disabled = try f.record();
    try testing.expect(std.mem.find(u8, prev_disabled, "icon=chevron_up") != null);
    try testing.expect(std.mem.find(
        u8,
        prev_disabled,
        "color=hover radius=chip tag=rail_prev",
    ) == null);
    try click(&f, prev_box.center());
    const after_prev_disabled = try f.record();
    const after_prev_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(first_scroll, after_prev_scroll);
    try testing.expectEqual(q1_y, try recorded_text_y(after_prev_disabled, "\"Question 1\""));
    try testing.expectEqual(null, f.view.rail_go);

    // Clicking Next moves to turn 2's offset, and Previous returns to turn 1.
    try f.renderer.move_to(f.ctx, "rail_next");
    const next_enabled = try f.record();
    try testing.expect(std.mem.find(
        u8,
        next_enabled,
        "color=hover radius=chip tag=rail_next",
    ) != null);
    try click(&f, next_box.center());
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    const at_second = try f.record();
    const second_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expect(second_scroll > first_scroll);
    try testing.expect(try recorded_text_y(at_second, "\"Question 2\"") < 60);
    try testing.expect(std.mem.find(u8, at_second, "\"Question 1\"") == null);

    try click(&f, prev_box.center());
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    const back_first = try f.record();
    const back_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(@as(f32, 0), back_scroll);
    try testing.expect(try recorded_text_y(back_first, "\"Question 1\"") < 60);

    // Jump to turn 11 (strip 10, y = 196 + 10 * 8 = 276): away from tail.
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 20, .y = 276 } } });
    _ = try f.record();
    try click(&f, .{ .x = 20, .y = 276 });
    try f.renderer.push(.{ .motion = .{ .position = .{ .x = 600, .y = 470 } } });
    _ = try f.record();
    const at_eleven = try f.record();
    try testing.expect(f.view.away);
    try testing.expect(std.mem.find(u8, at_eleven, "\"Scroll to end\"") != null);

    // Clicking Next steps to the last turn, clamps to scroll_max, and turns on follow-tail.
    try click(&f, next_box.center());
    const at_end = try f.record();
    const end_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(scroll_max, end_scroll);
    try testing.expect(!f.view.away);
    try testing.expect(std.mem.find(u8, at_end, "\"Scroll to end\"") == null);
    const arena = f.arena.allocator();
    try apply(&f.timeline, arena, "{\"session\":\"s\",\"type\":\"item.delta\"," ++
        "\"data\":{\"item\":\"a12\",\"field\":\"text\",\"offset\":57,\"text\":\" followed\"}}");
    try testing.expect(try shows(&f, "followed"));
    try testing.expect(!f.view.away);
}

// no reference test: git grep -n -i retry a0301b53d -- src/gui (no failed-turn retry; user 12-02)
test "failed turn retry: shown only on a failed last turn and clicking requests its prompt row" {
    // 1. Failed last turn: Retry shows without hover, stays next to actions on hover, and fires.
    {
        var f = try MarkdownFrame.init("");
        defer f.deinit();
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":2,"session":{"id":"s","status":"idle","last_seq":2},
            \\"turn":{"id":"t1","status":"failed"},"items":[
            \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
            \\"at":"2025-10-29T14:03:22Z","data":{"text":"fix the parser"}},
            \\{"id":"a1","turn":"t1","kind":"agent_message","status":"failed",
            \\"at":"2025-10-29T14:04:25Z",
            \\"data":{"text":"","x-ymir/error":"500 Internal Server Error"}}]}
        , .{ .ignore_unknown_fields = true });
        try f.timeline.load(arena, snapshot);
        _ = try f.record();
        try testing.expect(f.ctx.find_tag("retry_turn") != null);
        try testing.expect(f.ctx.find_tag("copy_message") == null);

        // Hovering the error row shows Copy and Copy-turn-MD next to Retry.
        const layout = try titan.renderer.run_frame(f.ctx, &f.renderer, &f);
        const err_center = try label_center(&layout, "500 Internal Server Error");
        try f.renderer.push(.{ .motion = .{ .position = err_center } });
        _ = try f.record();
        try testing.expect(f.ctx.find_tag("retry_turn") != null);
        try testing.expect(f.ctx.find_tag("copy_message") != null);

        // Clicking Retry consumes the prompt row index (0) once.
        try f.renderer.click_tag(f.ctx, "retry_turn");
        _ = try f.record();
        try testing.expectEqual(@as(?u32, 0), f.view.take_retry_row());
        try testing.expectEqual(@as(?u32, null), f.view.take_retry_row());
    }

    // 2. Normal completed turn: no Retry.
    {
        var f = try MarkdownFrame.init("");
        defer f.deinit();
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":2,"session":{"id":"s","status":"idle","last_seq":2},
            \\"turn":{"id":"t1","status":"completed"},"items":[
            \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
            \\"data":{"text":"fix the parser"}},
            \\{"id":"a1","turn":"t1","kind":"agent_message","status":"completed",
            \\"data":{"text":"Done."}}]}
        , .{ .ignore_unknown_fields = true });
        try f.timeline.load(arena, snapshot);
        _ = try f.record();
        try testing.expectEqual(@as(?titan.Id, null), f.ctx.find_tag("retry_turn"));
    }

    // 3. Stopped turn (both runner notice form and headless aborted form): no Retry.
    {
        var f = try MarkdownFrame.init("");
        defer f.deinit();
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":3,"session":{"id":"s","status":"interrupted","last_seq":3},
            \\"turn":{"id":"t1","status":"interrupted"},"items":[
            \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
            \\"data":{"text":"go on"}},
            \\{"id":"a1","turn":"t1","kind":"agent_message","status":"completed",
            \\"data":{"text":"Partial"}},
            \\{"id":"n1","turn":"t1","kind":"notice","status":"completed",
            \\"data":{"level":"info","code":"notify","text":"Interrupted"}}]}
        , .{ .ignore_unknown_fields = true });
        try f.timeline.load(arena, snapshot);
        _ = try f.record();
        try testing.expectEqual(@as(?titan.Id, null), f.ctx.find_tag("retry_turn"));
    }
    {
        var f = try MarkdownFrame.init("");
        defer f.deinit();
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":2,"session":{"id":"s","status":"idle","last_seq":2},
            \\"turn":{"id":"t1","status":"completed"},"items":[
            \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
            \\"data":{"text":"go on"}},
            \\{"id":"a1","turn":"t1","kind":"agent_message","status":"failed",
            \\"data":{"text":"Partial","x-ymir/error":"Interrupted"}}]}
        , .{ .ignore_unknown_fields = true });
        try f.timeline.load(arena, snapshot);
        _ = try f.record();
        try testing.expectEqual(@as(?titan.Id, null), f.ctx.find_tag("retry_turn"));
    }

    // 4. Earlier failed turn followed by a newer turn: no Retry on the older failed turn.
    {
        var f = try MarkdownFrame.init("");
        defer f.deinit();
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":4,"session":{"id":"s","status":"idle","last_seq":4},
            \\"turn":{"id":"t2","status":"completed"},"items":[
            \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
            \\"data":{"text":"fix the parser"}},
            \\{"id":"a1","turn":"t1","kind":"agent_message","status":"failed",
            \\"data":{"text":"","x-ymir/error":"500 Internal Server Error"}},
            \\{"id":"u2","turn":"t2","kind":"user_message","status":"completed",
            \\"data":{"text":"fix the parser"}},
            \\{"id":"a2","turn":"t2","kind":"agent_message","status":"completed",
            \\"data":{"text":"Fixed."}}]}
        , .{ .ignore_unknown_fields = true });
        try f.timeline.load(arena, snapshot);
        _ = try f.record();
        try testing.expectEqual(@as(?titan.Id, null), f.ctx.find_tag("retry_turn"));
    }

    // 5. While a turn is running: no Retry.
    {
        var f = try MarkdownFrame.init("");
        defer f.deinit();
        const arena = f.arena.allocator();
        const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
            \\{"snapshot_seq":2,"session":{"id":"s","status":"running","last_seq":2},
            \\"turn":{"id":"t1","status":"running"},"items":[
            \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
            \\"data":{"text":"fix the parser"}},
            \\{"id":"a1","turn":"t1","kind":"agent_message","status":"failed",
            \\"data":{"text":"","x-ymir/error":"500 Internal Server Error"}}]}
        , .{ .ignore_unknown_fields = true });
        try f.timeline.load(arena, snapshot);
        _ = try f.record();
        try testing.expectEqual(@as(?titan.Id, null), f.ctx.find_tag("retry_turn"));
    }
}

// reference: src/gui/app_markdown.odin:1146 (fold_row renders Show Work and toggles on click)
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "timeline view: finished turn fold shows Show Work, keeps retained replies, and expands" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const arena = f.arena.allocator();
    const raw_json =
        "{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[" ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T00:16:40Z\",\"data\":{\"text\":\"Ship it\"}}," ++
        "{\"id\":\"a0\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T00:16:41Z\",\"data\":{\"text\":\"Checking files.\"}}," ++
        "{\"id\":\"w1\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T00:16:42Z\",\"data\":{\"text\":\"hm\"}}," ++
        "{\"id\":\"a1\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T00:25:00Z\",\"data\":{\"text\":" ++
        "\"Closed #25391, #24213, and #16016 as fixed, plus #16252 since it no longer occurs, " ++
        "each with a reason comment; #25623 was already closed, and #25632 is now updated " ++
        "with main merged in at 0a511f7.\"}}," ++
        "{\"id\":\"w2\",\"kind\":\"reasoning\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T00:30:00Z\",\"data\":{\"text\":\"wait\"}}," ++
        "{\"id\":\"a2\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T00:32:30Z\",\"data\":{\"text\":\"Watching #25632.\"}}" ++
        "]}";
    const snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        raw_json,
        .{ .ignore_unknown_fields = true },
    );
    try f.timeline.load(arena, snap);
    const collapsed = try f.record();
    try testing.expect(std.mem.find(u8, collapsed, "Show Work · 15m 50s") != null);
    try testing.expect(std.mem.find(u8, collapsed, "Checking files.") == null);
    try testing.expect(std.mem.find(u8, collapsed, "Closed #25391") != null);
    try testing.expect(std.mem.find(u8, collapsed, "Watching #25632.") != null);

    // Click the turn fold row to expand the hidden work.
    try click(&f, try label_center(&try f.frame(), "Show Work · 15m 50s"));
    const expanded = try f.record();
    try testing.expect(std.mem.find(u8, expanded, "Checking files.") != null);
}

// reference: src/agent/fold.odin:47-62 (folds_into: a running turn is never folded; the
// fold comes when the run ends, with no new item)
test "timeline view: a live turn folds when turn.completed ends it" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const arena = f.arena.allocator();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},
        \\"turn":{"id":"t1","status":"running"},"items":[
        \\{"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\"data":{"text":"Ship it"}},
        \\{"id":"a0","turn":"t1","kind":"agent_message","status":"completed",
        \\"data":{"text":"Checking files."}},
        \\{"id":"w1","turn":"t1","kind":"reasoning","status":"completed",
        \\"data":{"text":"hm"}},
        \\{"id":"a1","turn":"t1","kind":"agent_message","status":"completed",
        \\"data":{"text":"All done."}}]}
    , .{ .ignore_unknown_fields = true });
    try f.timeline.load(arena, snap);
    const live = try f.record();
    // The live turn shows its tool group row, not the turn fold row.
    try testing.expect(std.mem.find(u8, live, "\"Show Work\"") == null);
    try testing.expect(std.mem.find(u8, live, "Checking files.") != null);
    try apply(&f.timeline, arena,
        \\{"seq":2,"session":"s","type":"turn.completed","data":{"turn":"t1","status":"completed"}}
    );
    const ended = try f.record();
    try testing.expect(std.mem.find(u8, ended, "\"Show Work\"") != null);
    try testing.expect(std.mem.find(u8, ended, "Checking files.") == null);
    try testing.expect(std.mem.find(u8, ended, "All done.") != null);
}

// reference: turn fold rule apps/web/src/components/chat/MessagesTimeline.logic.test.ts:3146
// no reference test: user-approved difference from a0301b53d (turn fold rule)
test "timeline view: blank-only settled turn renders (empty response)" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const arena = f.arena.allocator();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Audit PRs"}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"bash"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":""}}
        \\]}
    , .{ .ignore_unknown_fields = true });
    try f.timeline.load(arena, snap);
    const out = try f.record();
    try testing.expect(std.mem.find(u8, out, "(empty response)") != null);
}

/// A user message long enough to fold, a failed shell call with a long command of three lines
/// and a reply with a long inline code span, drawn 640 wide, then in a pane 300 wide.
fn narrow_pane(f: *MarkdownFrame) !titan.Frame {
    const arena = f.arena.allocator();
    var user: std.ArrayList(u8) = .empty;
    for (1..41) |n| {
        try user.print(arena, "Line {d} of the long message with enough words to wrap\n", .{n});
    }
    const json = try arena.print("{{\"snapshot_seq\":1," ++
        "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}},\"items\":[" ++
        "{{\"id\":\"u\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{{\"text\":{f}}}}}," ++
        "{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
        "\"data\":{{\"tool\":\"bash\"," ++
        "\"args\":{{\"command\":\"cd /very/long/path/to/project && " ++
        "make all-targets-with-a-long-name\\nb\\nc\"}},\"output\":\"boom\"}}}}," ++
        "{{\"id\":\"a\",\"kind\":\"agent_message\",\"status\":\"completed\",\"data\":{{\"text\":" ++
        "\"The build failed because " ++
        "`some_really_long_inline_code_identifier_name_that_is_wide` is missing.\"}}}}]}}", .{
        std.json.fmt(user.items, .{}),
    });
    try f.load(json);
    f.lines = 60;
    f.renderer.frame_metrics.size.height = 1400;
    _ = try f.record();
    f.renderer.frame_metrics.size.width = 300;
    return f.frame();
}

/// A text that draws past a clip box: its text and the clip.
const Spill = struct { text: []const u8, box: titan.metrics.Rect, clip: titan.metrics.Rect };

/// The first text of `result` that draws past the clip box `depth_of_clip` levels deep (1: the
/// outermost; 0: the innermost one around the text).
fn first_spill(result: titan.Frame, depth_of_clip: usize) ?Spill {
    var clips: [32]titan.metrics.Rect = undefined;
    var depth: usize = 0;
    for (result.commands) |cmd| {
        switch (cmd.kind) {
            .scissor_start => {
                clips[depth] = cmd.box;
                depth += 1;
            },
            .scissor_end => depth -= 1,
            .text => |text| {
                if (depth == 0) continue;
                const level = if (depth_of_clip == 0) depth - 1 else @min(depth_of_clip, depth) - 1;
                const clip = clips[level];
                const box = cmd.box;
                if (box.x < clip.x or box.x + box.width > clip.x + clip.width + 0.5) {
                    return .{ .text = result.bytes(text.text), .box = box, .clip = clip };
                }
            },
            else => {},
        }
    }
    return null;
}
// no reference test: the Odin wrap test (src/ui/ui_test.odin:640) checks wrap_runs alone; this
// checks the chat after a width change (src/ui/rich.odin:66: a chip wider than the line breaks).
test "timeline view: a narrowed pane rewraps every line to the new column" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const result = try narrow_pane(&f);
    if (first_spill(result, 1)) |spill| {
        std.debug.print("{s} at {d}+{d} past the column {d}+{d}\n", .{
            spill.text, spill.box.x, spill.box.width, spill.clip.x, spill.clip.width,
        });
        return error.TextPastColumn;
    }
}

// reference: src/gui/app_layout.odin:614 (the fold buttons under the bubble's right edge)
test "timeline view: the fold links of a narrowed bubble stay inside the bubble" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    _ = try narrow_pane(&f);
    const ctx = f.ctx;
    const bubble = ctx.box_of(ctx.find_tag("user_bubble") orelse return error.NoBubble).?;
    const more = ctx.box_of(ctx.find_tag("user_show_more") orelse return error.NoMore).?;
    const full = ctx.box_of(ctx.find_tag("user_show_full") orelse return error.NoFull).?;
    try testing.expect(more.x >= bubble.x);
    try testing.expect(full.x + full.width <= bubble.x + bubble.width + 0.5);
}

// reference: src/gui/app_tools.odin:600 (ui.label_ellipsis of the title before the right marks)
test "timeline view: a narrowed tool row cuts its subject before the right marks" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const result = try narrow_pane(&f);
    var subject: ?titan.metrics.Rect = null;
    var subject_text: []const u8 = "";
    var marks_x: f32 = std.math.inf(f32);
    for (result.commands) |cmd| switch (cmd.kind) {
        .text => |text| {
            const bytes = result.bytes(text.text);
            const command = "cd /very/long/path/to/project && make all-targets-with-a-long-name";
            const cut = std.mem.endsWith(u8, bytes, "…") and
                std.mem.startsWith(u8, command, bytes[0 .. bytes.len - "…".len]);
            if (std.mem.eql(u8, bytes, command) or cut) {
                subject = cmd.box;
                subject_text = bytes;
            }
            if (std.mem.eql(u8, bytes, "+2 lines")) marks_x = @min(marks_x, cmd.box.x);
        },
        else => {},
    };
    const box = subject orelse return error.NoSubject;
    try testing.expect(std.mem.endsWith(u8, subject_text, "…"));
    try testing.expect(box.x + box.width <= marks_x);
}

// no reference test: Odin draws each element in its own rectangle (src/gui/app_tools.odin:471,
// src/ui/rich.odin:66); this checks every text against the clip around it.
test "timeline view: nothing in a narrowed pane draws past its clip" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    const result = try narrow_pane(&f);
    if (first_spill(result, 0)) |spill| {
        std.debug.print("{s} at {d}+{d} past the clip {d}+{d}\n", .{
            spill.text, spill.box.x, spill.box.width, spill.clip.x, spill.clip.width,
        });
        return error.TextPastClip;
    }
}

// no reference test: the table wrap is a user request (2026-12-04): cells wrap at word breaks
// inside their columns, rows grow to the tallest cell, nothing scrolls sideways or clips.
const TABLE_SUBAGENTS = "| Subagent | Estado | Progresso |\n" ++
    "|---|---|---|\n" ++
    "| HS1 | rodando | Leu `ui/app/timeline_view.zig` e mediu as colunas; " ++
    "nada desde a última mensagem |\n" ++
    "| HS2 | rodando | Adiciona `OverlayBar` ao kit para blocos de código e saída |\n" ++
    "| W3 | parado | Esperando revisão do lote em `tools/subagent_profiles.zig` |\n" ++
    "| W4 | rodando | Ainda sem cor no tema Targino; falta medir o contraste |\n" ++
    "| W5 | concluído | Testes verdes, `zig build check -Dgui` passou |\n" ++
    "| W6 | rodando | Move `tools/gate.lua` para Zig, com os passos do gate |\n" ++
    "| W7 | falhou | Erro de compilação em `ui/ymui/table.zig`, linha 207 |\n" ++
    "\nafter";

fn table_frame(width: f32) !MarkdownFrame {
    var f = try MarkdownFrame.init(TABLE_SUBAGENTS);
    errdefer f.deinit();
    f.renderer.frame_metrics.size.width = width;
    f.renderer.frame_metrics.size.height = 1200;
    f.lines = 60;
    _ = try f.record();
    return f;
}

test "markdown table: a table wider than the chat wraps each cell inside its column" {
    var wide = try table_frame(1600);
    defer wide.deinit();
    const wide_box = try tag_box(&wide, "markdown_table");
    var f = try table_frame(420);
    defer f.deinit();
    const result = try f.frame();
    const box = try tag_box(&f, "markdown_table");
    const list = try tag_box(&f, "timeline");
    try testing.expect(box.x >= list.x and box.x + box.width <= list.x + list.width + 0.5);
    // The rows grow to their tallest cell.
    try testing.expect(box.height > wide_box.height + 1);
    var rules: [8]f32 = undefined;
    var rule_count: usize = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .rectangle or cmd.box.width > 2) continue;
        if (@abs(cmd.box.height - box.height) > 1) continue;
        if (cmd.box.x <= box.x or cmd.box.x >= box.x + box.width) continue;
        if (rule_count == rules.len) return error.TooManyRules;
        rules[rule_count] = cmd.box.x;
        rule_count += 1;
    }
    try testing.expectEqual(2, rule_count);
    var texts: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < box.y or cmd.box.y >= box.y + box.height) continue;
        texts += 1;
        const left = cmd.box.x;
        const right = cmd.box.x + cmd.box.width;
        if (left < box.x or right > box.x + box.width + 0.5) return error.TextPastTable;
        for (rules[0..rule_count]) |x| {
            if (right > x + 0.5 and left < x - 0.5) return error.TextAcrossColumn;
        }
    }
    try testing.expect(texts > 24);
}

test "markdown table: a table that fits keeps one line per row" {
    var f = try MarkdownFrame.init("| Subagent | Estado |\n|---|---|\n" ++
        "| HS1 | rodando `a.zig` |\n" ++
        "| W3 | parado |\n\nafter");
    defer f.deinit();
    const result = try f.frame();
    const box = try tag_box(&f, "markdown_table");
    const list = try tag_box(&f, "timeline");
    const pitch = f.view.pixel_chat.body_line + 12;
    try testing.expectApproxEqAbs(3 * pitch, box.height, 0.01);
    try testing.expect(box.width < list.width / 2);
    var texts: u32 = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < box.y or cmd.box.y >= box.y + box.height) continue;
        texts += 1;
        const top = @floor((cmd.box.y - box.y) / pitch);
        const bottom = @floor((cmd.box.y + cmd.box.height - 0.01 - box.y) / pitch);
        try testing.expectEqual(top, bottom);
    }
    try testing.expect(texts >= 6);
}

test "markdown table: ragged short, wide, and over-16-cell rows keep header column count" {
    const ragged =
        "| ColA | ColB |\n" ++
        "|---|---|\n" ++
        "| short_only |\n" ++
        "| wide1 | wide2 | dropped3 | dropped4 |\n" ++
        "| c01 | c02 | c03 | c04 | c05 | c06 | c07 | c08 | c09 | " ++
        "c10 | c11 | c12 | c13 | c14 | c15 | c16 | c17 | c18 |\n\nafter";
    var f = try MarkdownFrame.init(ragged);
    defer f.deinit();
    const result = try f.frame();
    const box = try tag_box(&f, "markdown_table");

    // Header has 2 columns -> exactly 1 interior vertical rule.
    var rule_count: usize = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .rectangle or cmd.box.width > 2) continue;
        if (@abs(cmd.box.height - box.height) > 1) continue;
        if (cmd.box.x <= box.x or cmd.box.x >= box.x + box.width) continue;
        rule_count += 1;
    }
    try testing.expectEqual(@as(usize, 1), rule_count);

    var saw_short = false;
    var saw_wide1 = false;
    var saw_wide2 = false;
    var saw_c01 = false;
    var saw_c02 = false;
    for (result.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < box.y or cmd.box.y >= box.y + box.height) continue;
        try testing.expect(cmd.box.x >= box.x and
            cmd.box.x + cmd.box.width <= box.x + box.width + 0.5);
        const cell_text = result.bytes(cmd.kind.text.text);
        if (std.mem.eql(u8, cell_text, "short_only")) saw_short = true;
        if (std.mem.eql(u8, cell_text, "wide1")) saw_wide1 = true;
        if (std.mem.eql(u8, cell_text, "wide2")) saw_wide2 = true;
        if (std.mem.eql(u8, cell_text, "c01")) saw_c01 = true;
        if (std.mem.eql(u8, cell_text, "c02")) saw_c02 = true;
        try testing.expect(!std.mem.eql(u8, cell_text, "dropped3"));
        try testing.expect(!std.mem.eql(u8, cell_text, "c18"));
    }
    try testing.expect(saw_short and saw_wide1 and saw_wide2 and saw_c01 and saw_c02);
}
/// A press and a release on the element with `tag` with the timeline selection on, as in the
/// app: the button must stay drawn while it is held, and the release must copy.
fn click_held(f: *MarkdownFrame, tag: []const u8) !void {
    const box = try tag_box(f, tag);
    // One pixel below the top: the nearest point to the text above, within the selection's pad.
    const point: titan.event.Point = .{ .x = box.center().x, .y = box.y + 1 };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    _ = try f.record();
    // The held button is still drawn: the press went to it, not to the selection.
    if (f.ctx.find_tag(tag) == null) return error.ButtonGoneWhileHeld;
    try testing.expectEqual(.none, f.view.selection.capture);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    _ = try f.record();
}

test "timeline selection: a press on a hover-only Copy button copies and starts no selection" {
    const table = "| a | b |\n|---|---|\n| c | d |";
    var f = try MarkdownFrame.init("Intro\n\n```sh\nls -la\n```\n\n" ++ table ++ "\n\nafter");
    defer f.deinit();
    f.select = true;
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "markdown_fence");
    _ = try f.record();
    try click_held(&f, "copy_fence");
    try testing.expectEqualStrings("ls -la", f.renderer.clipboard_text());
    try testing.expectEqual(null, f.view.cursor);

    try f.renderer.move_to(f.ctx, "markdown_table");
    _ = try f.record();
    try click_held(&f, "copy_table_csv");
    try testing.expectEqualStrings("a,b\r\nc,d", f.renderer.clipboard_text());
    try f.renderer.move_to(f.ctx, "markdown_table");
    _ = try f.record();
    try click_held(&f, "copy_table_md");
    try testing.expectEqualStrings(table, f.renderer.clipboard_text());
    try testing.expectEqual(null, f.view.cursor);
}

// Each file chip lists its id in the selection's skips before the message footer does: 80
// chips filled the old list of 64, and the footer's Copy lost its press to the selection.
test "timeline selection: the Copy of a message with many file chips takes the press" {
    var body: [80 * 10 + 64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&body);
    for (0..80) |index| try w.print("`f{d:0>2}.zig` ", .{index});
    try w.writeAll("\n\nThe last line is plain text.");
    var f = try MarkdownFrame.init(w.buffered());
    defer f.deinit();
    f.select = true;
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    const layout = try f.frame();
    try f.renderer.push(.{ .motion = .{ .position = try label_center(&layout, "f00.zig") } });
    _ = try f.record();
    try testing.expect(!f.view.selection.skips_full);
    try click_held(&f, "copy_message");
    // The testing renderer keeps the start of a copy.
    const kept = titan.testing.clipboard_bytes_max;
    try testing.expectEqualStrings(w.buffered()[0..kept], f.renderer.clipboard_text());
    try testing.expectEqual(null, f.view.cursor);
}

// A layout with more targets than the list holds has targets that are not listed: a press can
// be on one of them, so the selection does not take it.
test "timeline selection: a full skip list leaves a press on the text to the elements" {
    var f = try MarkdownFrame.init("A plain line of text.");
    defer f.deinit();
    f.select = true;
    const layout = try f.frame();
    const point = try label_center(&layout, "A plain line of text.");
    for (0..513) |index| f.view.selection.add_skip(@fromBackingInt(index + 1));
    try testing.expect(f.view.selection.skips_full);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    _ = try f.record();
    try testing.expectEqual(.none, f.view.selection.capture);
    try testing.expectEqual(null, f.view.selection.anchor);
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    _ = try f.record();
    // With room in the list, the same press starts a selection.
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    _ = try f.record();
    try testing.expect(f.view.selection.capture != .none);
}

test "markdown table: hover shows Copy as CSV and Copy as Markdown, each copies its form" {
    const source = "| a | b, c |\n|---|---|\n| say \"hi\" | `x.zig` |";
    var f = try MarkdownFrame.init("Intro\n\n" ++ source ++ "\n\nafter");
    defer f.deinit();
    _ = try f.record();
    try testing.expect(f.ctx.find_tag("copy_table_csv") == null);
    try testing.expect(f.ctx.find_tag("copy_table_md") == null);
    try f.renderer.move_to(f.ctx, "markdown_table");
    _ = try f.record();
    const table = try tag_box(&f, "markdown_table");
    const csv = try tag_box(&f, "copy_table_csv");
    const md = try tag_box(&f, "copy_table_md");
    // At the top right of the header row, Markdown last.
    const header = f.view.pixel_chat.body_line + 12;
    try testing.expect(csv.x + csv.width <= md.x + 0.5);
    try testing.expect(md.x + md.width <= table.x + table.width);
    try testing.expect(md.y >= table.y and md.y + md.height <= table.y + header + 0.5);
    try testing.expectEqualStrings("Copy as CSV", try tip_of(&f, "copy_table_csv"));
    try testing.expectEqualStrings("Copy as Markdown", try tip_of(&f, "copy_table_md"));
    try click(&f, try Testing.center_of(f.ctx, "copy_table_csv"));
    try testing.expectEqualStrings(
        "a,\"b, c\"\r\n\"say \"\"hi\"\"\",x.zig",
        f.renderer.clipboard_text(),
    );
    try testing.expect(std.mem.find(u8, try f.record(), "\"Copied\"") != null);
    try click(&f, try Testing.center_of(f.ctx, "copy_table_md"));
    try testing.expectEqualStrings(source, f.renderer.clipboard_text());
    try testing.expectEqual(null, f.view.cursor);
}

test "markdown table: GFM alignments, raised header fill, inline header code, and symmetric pads" {
    const source =
        "| `LeftCol` | **CenterCol** | `RightCol` |\n" ++
        "|:---|:---:|---:|\n" ++
        "| L | C | R |\n" ++
        "| LeftLongerText | CenterLongerText | RightLongerText |";
    var f = try MarkdownFrame.init("Intro\n\n" ++ source ++ "\n\nafter");
    defer f.deinit();
    const result = try f.frame();
    const rec = try f.record();
    const table = try tag_box(&f, "markdown_table");

    // Inline markdown in header cells renders without leaking raw syntax.
    try testing.expect(std.mem.find(u8, rec, "\"LeftCol\"") != null);
    try testing.expect(std.mem.find(u8, rec, "`LeftCol`") == null);
    try testing.expect(std.mem.find(u8, rec, "\"CenterCol\"") != null);
    try testing.expect(std.mem.find(u8, rec, "**CenterCol**") == null);
    try testing.expect(std.mem.find(u8, rec, "\"RightCol\"") != null);
    try testing.expect(std.mem.find(u8, rec, "`RightCol`") == null);

    // Header band uses raised fill distinct from body surface fill.
    const raised_rgba = f.ctx.options.theme.rgba(.raised);
    const surface_rgba = f.ctx.options.theme.rgba(.surface);
    const header_h = f.view.pixel_chat.body_line + 2 * titan.metrics.RichText.TABLE_PAD_Y;
    var saw_raised = false;
    var saw_surface = false;
    var rules: [2]f32 = undefined;
    var rule_count: usize = 0;
    for (result.commands) |cmd| {
        if (cmd.kind != .rectangle) continue;
        if (std.meta.eql(cmd.kind.rectangle.color, raised_rgba) and
            @abs(cmd.box.x - table.x) <= 1 and
            @abs(cmd.box.y - table.y) <= 1 and
            @abs(cmd.box.width - table.width) <= 1 and
            @abs(cmd.box.height - header_h) <= 1)
        {
            saw_raised = true;
        }
        if (std.meta.eql(cmd.kind.rectangle.color, surface_rgba) and
            @abs(cmd.box.x - table.x) <= 1 and
            @abs(cmd.box.y - table.y) <= 1 and
            @abs(cmd.box.width - table.width) <= 1)
        {
            saw_surface = true;
        }
        if (cmd.box.width <= 2 and
            @abs(cmd.box.height - table.height) <= 1 and
            cmd.box.x > table.x and cmd.box.x < table.x + table.width)
        {
            if (rule_count < 2) rules[rule_count] = cmd.box.x;
            rule_count += 1;
        }
    }
    try testing.expect(saw_raised);
    try testing.expect(saw_surface);
    try testing.expectEqual(@as(usize, 2), rule_count);
    if (rules[0] > rules[1]) std.mem.swap(f32, &rules[0], &rules[1]);

    const pad_x = titan.metrics.RichText.TABLE_PAD_X * (f.ctx.metrics.line / 20);
    const left_short = try label_box(&result, "L");
    const left_long = try label_box(&result, "LeftLongerText");
    const center_short = try label_box(&result, "C");
    const center_long = try label_box(&result, "CenterLongerText");
    const right_short = try label_box(&result, "R");
    const right_long = try label_box(&result, "RightLongerText");

    try testing.expect(@abs(left_short.x - left_long.x) <= 0.5);
    try testing.expect(@abs((left_short.x - table.x) - pad_x) <= 1.0);
    const col1_mid = (rules[0] + rules[1]) * 0.5;
    try testing.expect(@abs(center_short.center().x - col1_mid) <= 1.5);
    try testing.expect(@abs(center_short.center().x - center_long.center().x) <= 1.5);
    try testing.expect(center_short.x > rules[0] + pad_x + 2);
    try testing.expect(
        @abs((right_short.x + right_short.width) - (right_long.x + right_long.width)) <= 1.5,
    );
    try testing.expect(
        @abs(((table.x + table.width) - (right_short.x + right_short.width)) - pad_x) <= 2.0,
    );
    try testing.expect(right_short.x > (rules[1] + table.x + table.width) * 0.5);
}

test "markdown table: narrow table centers cleanly in chat column with aligned copy bar" {
    const source = "| Key | Val |\n|---|---|\n| alpha | beta |";
    var f = try MarkdownFrame.init("Intro\n\n" ++ source ++ "\n\nafter");
    defer f.deinit();
    f.select = true;
    const drawn = try f.frame();
    const list = try tag_box(&f, "timeline");
    const table = try tag_box(&f, "markdown_table");

    // Centered horizontally within the chat column, not pinned to the left edge.
    try testing.expect(table.width < list.width * 0.5);
    try testing.expect(table.x > list.x + 10);
    try testing.expect(@abs(table.center().x - list.center().x) <= 1.0);

    // Hovering the centered table aligns Copy buttons to the centered card's top right.
    try f.renderer.move_to(f.ctx, "markdown_table");
    _ = try f.record();
    const csv = try tag_box(&f, "copy_table_csv");
    const md = try tag_box(&f, "copy_table_md");
    try testing.expect(csv.x >= table.x);
    try testing.expect(md.x + md.width <= table.x + table.width);

    // Selection hit-testing matches the painted centered cell coordinates.
    const alpha = try label_box(&drawn, "alpha");
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = alpha.x + 1, .y = alpha.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .button = .left,
        .position = .{ .x = alpha.x + alpha.width, .y = alpha.center().y },
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = alpha.x + alpha.width, .y = alpha.center().y },
    } });
    _ = try f.frame();
    const sel = f.view.selection.ordered(f.view.selection_sources(&f.timeline)) orelse
        return error.NoSelection;
    const body = f.timeline.row(@backingInt(sel[0].row)).body;
    try testing.expectEqualStrings("alpha", body[sel[0].byte..sel[1].byte]);
}

test "markdown table: wide 8-column table scrolls horizontally inside chat bounds" {
    const source =
        "| `ColOne` | ColTwo | ColThree | ColFour | " ++
        "ColFive | ColSix | ColSeven | ColEight |\n" ++
        "|---|---|---|---|---|---|---|---|\n" ++
        "| val1 | val2 | val3 | val4 | val5 | val6 | val7 | val8 |\n" ++
        "| row2a | row2b | row2c | row2d | row2e | row2f | row2g | row2h |";
    var f = try MarkdownFrame.init("Intro\n\n" ++ source ++ "\n\nafter");
    defer f.deinit();
    f.select = true;
    f.renderer.frame_metrics.size.width = 420;
    f.renderer.frame_metrics.size.height = 600;
    f.lines = 30;
    const drawn_before = try f.frame();

    const list = try tag_box(&f, "timeline");
    const table_before = try tag_box(&f, "markdown_table");
    const names = [_][]const u8{
        "val1", "val2", "val3", "val4", "val5", "val6", "val7", "val8",
    };
    var before_boxes: [names.len]?titan.metrics.Rect = undefined;
    for (names, 0..) |name, i| before_boxes[i] = label_box(&drawn_before, name) catch null;
    try testing.expect(before_boxes[0] != null);
    try testing.expect(before_boxes[names.len - 1] == null);
    // Columns keep readable minimums wider than the chat viewport instead of crushing.
    try testing.expect(table_before.width > list.width + 20);

    // Hovering inside the visible viewport reveals table_hbar and Copy buttons within chat bounds.
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = list.x + 40, .y = table_before.y + 12 },
    } });
    _ = try f.record();
    const hbar = try tag_box(&f, "table_hbar");
    try testing.expect(hbar.x >= list.x - 0.5 and hbar.x + hbar.width <= list.x + list.width + 0.5);
    const md_btn = try tag_box(&f, "copy_table_md");
    try testing.expect(md_btn.x + md_btn.width <= list.x + list.width + 0.5);

    // Dragging table_hbar scrolls the wide table horizontally without starting text selection.
    const start: titan.metrics.Point = .{ .x = hbar.x + 8, .y = hbar.center().y };
    const dest: titan.metrics.Point = .{ .x = start.x + 80, .y = start.y };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = start } });
    try f.renderer.push(.{ .motion = .{ .button = .left, .position = dest } });
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = dest } });
    const drawn_after = try f.frame();

    var scroll_offset: f32 = 0;
    var it = f.view.code_scrolls.valueIterator();
    while (it.next()) |entry| {
        if (entry.scroll.offset > 0) scroll_offset = entry.scroll.offset;
    }
    try testing.expect(scroll_offset > 0);
    try testing.expect(f.view.selection.anchor == null);

    // Painted geometry of the table card and its cells actually shifts left by scroll_offset.
    const table_after = try tag_box(&f, "markdown_table");
    try testing.expect(@abs((table_after.x - table_before.x) + scroll_offset) <= 1.0);

    var shifted_cells: usize = 0;
    var picked_name: ?[]const u8 = null;
    var picked_box: titan.metrics.Rect = undefined;
    for (names, before_boxes) |name, before_opt| {
        const after = label_box(&drawn_after, name) catch continue;
        if (before_opt) |before| {
            try testing.expect(@abs((after.x - before.x) + scroll_offset) <= 1.0);
            shifted_cells += 1;
        } else if (picked_name == null and
            after.x >= list.x + 1 and after.x + after.width <= list.x + list.width - 1)
        {
            picked_name = name;
            picked_box = after;
        }
    }
    try testing.expect(shifted_cells > 0);
    const target_name = picked_name orelse return error.ScrolledCellNotVisible;
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = picked_box.x + 1, .y = picked_box.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .button = .left,
        .position = .{ .x = picked_box.x + picked_box.width, .y = picked_box.center().y },
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = picked_box.x + picked_box.width, .y = picked_box.center().y },
    } });
    _ = try f.frame();
    const sel = f.view.selection.ordered(f.view.selection_sources(&f.timeline)) orelse
        return error.NoSelection;
    const body = f.timeline.row(@backingInt(sel[0].row)).body;
    try testing.expectEqualStrings(target_name, body[sel[0].byte..sel[1].byte]);
}

test "markdown table: multiple narrow and wide scrollable tables render without duplicate ids" {
    const narrow = "| A | B |\n|---|---|\n| 1 | 2 |";
    const wide =
        "| ColOne | ColTwo | ColThree | ColFour | ColFive | ColSix | ColSeven | ColEight |\n" ++
        "|---|---|---|---|---|---|---|---|\n" ++
        "| v1 | v2 | v3 | v4 | v5 | v6 | v7 | v8 |";
    var f = try MarkdownFrame.init(
        narrow ++ "\n\n" ++ wide ++ "\n\n" ++ narrow ++ "\n\n" ++ wide,
    );
    defer f.deinit();
    f.select = true;
    f.renderer.frame_metrics.size.width = 420;
    f.renderer.frame_metrics.size.height = 900;
    f.lines = 60;
    _ = try f.frame();
    try testing.expectEqual(@as(u32, 0), f.ctx.duplicate_ids);
}

fn load_turn_items(f: *MarkdownFrame, items_json: []const u8) !void {
    const arena = f.arena.allocator();
    const raw = try arena.print(
        "{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[{s}]}}",
        .{items_json},
    );
    try f.load(raw);
    f.lines = 40;
}

// reference: a0301b53d:src/gui/app_markdown.odin:1143-1189 (fold_row: one edit, pluralization,
// +N -M counts, folded turn draws no tool cards)
test "turn fold summary: one edit summarizes file and totals with no tool cards" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try load_turn_items(&f,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"fix it"}},
        \\{"id":"e1","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\"args":{"path":"src/a.zig"},
        \\"result":{"patch":"@@ -1,1 +1,2 @@\n-old\n+new1\n+new2\n"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Done."}}
    );
    const out = try f.record();
    try testing.expect(std.mem.find(u8, out, "\"Show Work\"") != null);
    try testing.expect(std.mem.find(u8, out, "\" · edited 1 file\"") != null);
    try testing.expect(std.mem.find(u8, out, "color=success \"+2\"") != null);
    try testing.expect(std.mem.find(u8, out, "color=danger \"-1\"") != null);
    try testing.expect(std.mem.find(u8, out, "ran ") == null);
    // Folded turn draws no tool cards.
    try testing.expect(std.mem.find(u8, out, "\"Edited\"") == null);
    try testing.expect(std.mem.find(u8, out, "\"Done.\"") != null);
}

// reference: a0301b53d:src/gui/app_tool_groups.odin:83-105 (unique edited paths, summed patch
// counts); src/gui/app_markdown.odin:1154-1159 (plural files, zero del omitted)
test "turn fold summary: several files deduplicate paths and sum diff totals" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try load_turn_items(&f,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"refactor"}},
        \\{"id":"e1","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\"args":{"path":"src/a.zig"},
        \\"result":{"patch":"@@ -1,1 +1,5 @@\n-a\n+1\n+2\n+3\n+4\n+5\n"}}},
        \\{"id":"e2","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\"args":{"path":"src/a.zig"},
        \\"result":{"patch":"@@ -1,2 +1,3 @@\n-b\n-c\n+6\n+7\n+8\n"}}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"write",
        \\"args":{"path":"src/b.zig"},
        \\"result":{"patch":"@@ -0,0 +1,4 @@\n+w1\n+w2\n+w3\n+w4\n"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Refactored."}}
    );
    const out = try f.record();
    try testing.expect(std.mem.find(u8, out, "\" · edited 2 files\"") != null);
    try testing.expect(std.mem.find(u8, out, "color=success \"+12\"") != null);
    try testing.expect(std.mem.find(u8, out, "color=danger \"-3\"") != null);
    try testing.expect(std.mem.find(u8, out, "\"Edited\"") == null);
    try testing.expect(std.mem.find(u8, out, "\"Wrote\"") == null);

    // Write-only turn omits -0.
    var f2: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f2.deinit();
    try load_turn_items(&f2,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"create"}},
        \\{"id":"w1","kind":"tool_call","status":"completed","data":{"tool":"write",
        \\"args":{"path":"src/new.zig"},
        \\"result":{"patch":"@@ -0,0 +1,3 @@\n+a\n+b\n+c\n"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Created."}}
    );
    const out2 = try f2.record();
    try testing.expect(std.mem.find(u8, out2, "\" · edited 1 file\"") != null);
    try testing.expect(std.mem.find(u8, out2, "color=success \"+3\"") != null);
    try testing.expect(std.mem.find(u8, out2, "\"-0\"") == null);
}

// reference: a0301b53d:src/gui/app_tools.odin:422-434 (bash read/search/ls not counted as cmds);
// src/gui/app_markdown.odin:1155 (singular/plural commands)
test "turn fold summary: commands only counts run commands and skips read/list bash" {
    var f1: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f1.deinit();
    try load_turn_items(&f1,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"test"}},
        \\{"id":"c1","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"zig build test"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Green."}}
    );
    const out1 = try f1.record();
    try testing.expect(std.mem.find(u8, out1, "\" · ran 1 command\"") != null);
    try testing.expect(std.mem.find(u8, out1, "edited ") == null);
    try testing.expect(std.mem.find(u8, out1, "\"Ran\"") == null);
    try testing.expect(std.mem.find(u8, out1, "zig build test") == null);

    var f2: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f2.deinit();
    try load_turn_items(&f2,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"check"}},
        \\{"id":"r1","kind":"tool_call","status":"completed","data":{"tool":"read",
        \\"args":{"path":"src/a.zig"}}},
        \\{"id":"b1","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"cat src/a.zig"}}},
        \\{"id":"b2","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"ls src"}}},
        \\{"id":"c1","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"zig build"}}},
        \\{"id":"c2","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"zig build test"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Checked."}}
    );
    const out2 = try f2.record();
    try testing.expect(std.mem.find(u8, out2, "\" · ran 2 commands\"") != null);
    try testing.expect(std.mem.find(u8, out2, "edited ") == null);
    try testing.expect(std.mem.find(u8, out2, "\"Ran\"") == null);
}

// reference: a0301b53d:src/gui/app_markdown.odin:1143-1188 (order, separator, narrow drop)
test "turn fold summary: mixed turn orders duration, files, totals, commands and drops narrow" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try load_turn_items(&f,
        \\{"id":"u1","kind":"user_message","status":"completed",
        \\"at":"1970-01-01T00:16:40Z","data":{"text":"ship"}},
        \\{"id":"e1","kind":"tool_call","status":"completed",
        \\"at":"1970-01-01T00:17:00Z","data":{"tool":"edit","args":{"path":"src/a.zig"},
        \\"result":{"patch":"@@ -1,1 +1,6 @@\n-x\n+1\n+2\n+3\n+4\n+5\n+6\n"}}},
        \\{"id":"e2","kind":"tool_call","status":"completed",
        \\"at":"1970-01-01T00:18:00Z","data":{"tool":"edit","args":{"path":"src/b.zig"},
        \\"result":{"patch":"@@ -1,2 +1,6 @@\n-y\n-z\n+1\n+2\n+3\n+4\n+5\n+6\n"}}},
        \\{"id":"c1","kind":"tool_call","status":"completed",
        \\"at":"1970-01-01T00:19:00Z","data":{"tool":"bash","args":{"command":"make a"}}},
        \\{"id":"c2","kind":"tool_call","status":"completed",
        \\"at":"1970-01-01T00:20:00Z","data":{"tool":"bash","args":{"command":"make b"}}},
        \\{"id":"c3","kind":"tool_call","status":"completed",
        \\"at":"1970-01-01T00:21:00Z","data":{"tool":"bash","args":{"command":"make c"}}},
        \\{"id":"c4","kind":"tool_call","status":"completed",
        \\"at":"1970-01-01T00:22:00Z","data":{"tool":"bash","args":{"command":"make d"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed",
        \\"at":"1970-01-01T00:32:30Z","data":{"text":"Shipped."}}
    );
    const out = try f.record();
    try testing.expect(std.mem.find(u8, out, "\"Show Work · 15m 50s\"") != null);
    try testing.expect(std.mem.find(u8, out, "\" · edited 2 files\"") != null);
    try testing.expect(std.mem.find(u8, out, "color=success \"+12\"") != null);
    try testing.expect(std.mem.find(u8, out, "color=danger \"-3\"") != null);
    try testing.expect(std.mem.find(u8, out, "\" · ran 4 commands\"") != null);
    const layout = try f.frame();
    const base_box = try label_box(&layout, "Show Work · 15m 50s");
    const files_box = try label_box(&layout, " · edited 2 files");
    const add_box = try label_box(&layout, "+12");
    const del_box = try label_box(&layout, "-3");
    const cmds_box = try label_box(&layout, " · ran 4 commands");
    try testing.expect(base_box.x < files_box.x);
    try testing.expect(files_box.x < add_box.x);
    try testing.expect(add_box.x < del_box.x);
    try testing.expect(del_box.x < cmds_box.x);

    // Narrow viewport drops commands first, then files.
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 480, .height = 600 }, 1));
    const mid = try f.record();
    try testing.expect(std.mem.find(u8, mid, "\"Show Work · 15m 50s\"") != null);
    try testing.expect(std.mem.find(u8, mid, "\" · edited 2 files\"") != null);
    try testing.expect(std.mem.find(u8, mid, "\" · ran 4 commands\"") == null);

    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 320, .height = 600 }, 1));
    const tight = try f.record();
    try testing.expect(std.mem.find(u8, tight, "\"Show Work · 15m 50s\"") != null);
    try testing.expect(std.mem.find(u8, tight, "\" · edited 2 files\"") == null);
    try testing.expect(std.mem.find(u8, tight, "\" · ran 4 commands\"") == null);
}

// reference: a0301b53d:src/agent/fold.odin:94-100 (nothing to summarize gives no fold row)
test "turn fold summary: nothing to summarize draws no fold row" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try load_turn_items(&f,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"hello"}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"hi there"}}
    );
    const out = try f.record();
    try testing.expect(std.mem.find(u8, out, "Show Work") == null);
    try testing.expect(std.mem.find(u8, out, "\"hi there\"") != null);
}

// reference: a0301b53d:src/gui/app_markdown.odin:1168-1171 (click toggles fold/unfold);
// keyboard Enter/Space toggles fold/unfold on the focused head row.
test "turn fold summary: click and keyboard toggle fold and reveal tool cards" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try load_turn_items(&f,
        \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"build"}},
        \\{"id":"e1","kind":"tool_call","status":"completed","data":{"tool":"edit",
        \\"args":{"path":"src/main.zig"},
        \\"result":{"patch":"@@ -1,1 +1,2 @@\n-a\n+b\n+c\n"}}},
        \\{"id":"c1","kind":"tool_call","status":"completed","data":{"tool":"bash",
        \\"args":{"command":"zig build"}}},
        \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Built."}}
    );
    // Folded by default: summary row visible, tool cards hidden.
    const folded = try f.record();
    try testing.expect(std.mem.find(u8, folded, "\" · edited 1 file\"") != null);
    try testing.expect(std.mem.find(u8, folded, "\" · ran 1 command\"") != null);
    try testing.expect(std.mem.find(u8, folded, "\"Edited\"") == null);
    try testing.expect(std.mem.find(u8, folded, "\"Ran\"") == null);
    try testing.expect(std.mem.find(u8, folded, "zig build") == null);

    // Click unfolds and reveals both tool cards.
    try click(&f, try label_center(&try f.frame(), " · edited 1 file"));
    const unfolded = try f.record();
    try testing.expect(std.mem.find(u8, unfolded, "\"Edited\"") != null);
    try testing.expect(std.mem.find(u8, unfolded, "\"Ran\"") != null);
    try testing.expect(std.mem.find(u8, unfolded, "zig build") != null);

    // Click again folds back.
    try click(&f, try label_center(&try f.frame(), " · edited 1 file"));
    const refolded = try f.record();
    try testing.expect(std.mem.find(u8, refolded, "\"Edited\"") == null);
    try testing.expect(std.mem.find(u8, refolded, "\"Ran\"") == null);

    // Keyboard: Up from end lands on head row (row 3), Enter unfolds, Enter folds again.
    f.view.key(&f.timeline, .up);
    try testing.expectEqual(@as(?u32, 3), f.view.cursor);
    f.view.key(&f.timeline, .enter);
    const kb_open = try f.record();
    try testing.expect(std.mem.find(u8, kb_open, "\"Edited\"") != null);
    try testing.expect(std.mem.find(u8, kb_open, "\"Ran\"") != null);

    f.view.key(&f.timeline, .enter);
    const kb_closed = try f.record();
    try testing.expect(std.mem.find(u8, kb_closed, "\"Edited\"") == null);
    try testing.expect(std.mem.find(u8, kb_closed, "\"Ran\"") == null);

    // Space on the timeline pane also maps to .enter so Space toggles fold/unfold.
    const app_mod = @import("../../../app.zig");
    try testing.expectEqual(
        app_mod.KeyCommand.enter,
        app_mod.command_of(.{ .code = .codepoint, .codepoint = ' ' }, .timeline),
    );
}

const ResizeProbe = struct {
    view: *timeline_view.View,
    timeline: *const Timeline,
    lines: u16,
    laid_out_total: *u64,

    pub fn run(probe: ResizeProbe, ctx: *Context) !void {
        try timeline_view.draw(probe.view, gpa, probe.timeline, ctx, .{
            .lines = probe.lines,
            .focused = true,
            .open = true,
            .width = ctx.metrics.size.width,
        });
        probe.laid_out_total.* = @max(probe.laid_out_total.*, probe.view.stats.rows_laid_out);
    }
};

test "timeline_view: width change lays out only visible rows plus overscan and settles lazily" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const rows_total: u32 = 1000;
    try load_big(&timeline, arena, rows_total);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 900, .height = 600 }, 1));
    defer t.deinit();
    var laid_out_total: u64 = 0;
    const probe: ResizeProbe = .{
        .view = &view,
        .timeline = &timeline,
        .lines = 30,
        .laid_out_total = &laid_out_total,
    };

    // Initial frame lays out all rows.
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expectEqual(@as(u64, rows_total), laid_out_total);

    // Jump to middle (row 500), then detach cursor while staying scrolled away.
    view.cursor = 500;
    laid_out_total = 0;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = null;
    view.away = true;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    const anchor_row = view.line_at(view.last_first).row;
    const lines_before = view.line_count();
    try testing.expect(anchor_row >= 450 and anchor_row <= 520);

    // Width change: must lay out only visible rows plus overscan (<= drawn + 2*8), not all 1000.
    laid_out_total = 0;
    t.frame_metrics.size.width = 480;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    const max_budget: u64 = @as(u64, view.stats.rows_drawn) + 16;
    try testing.expect(laid_out_total > 0);
    try testing.expect(laid_out_total <= max_budget);
    // Anchor row stays at the top of the viewport.
    try testing.expectEqual(anchor_row, view.line_at(view.last_first).row);
    // Total height/line estimate remains stable (never collapses or jumps wildly).
    try testing.expect(view.line_count() >= lines_before / 2);
    try testing.expect(view.line_count() <= lines_before * 2);

    // Subsequent idle frames settle the remaining rows in small batches while keeping anchor_row.
    var settled = false;
    for (0..120) |_| {
        laid_out_total = 0;
        _ = try titan.renderer.run_frame(ctx, &t, probe);
        try testing.expectEqual(anchor_row, view.line_at(view.last_first).row);
        if (laid_out_total == 0) {
            settled = true;
            break;
        }
        try testing.expect(laid_out_total <= 32);
    }
    try testing.expect(settled);

    // Another width change followed immediately by scrolling to a stale region (row 100):
    // visible rows around row 100 are laid out on demand without relaying all 1000 rows.
    laid_out_total = 0;
    t.frame_metrics.size.width = 720;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(laid_out_total > 0);
    try testing.expect(laid_out_total <= @as(u64, view.stats.rows_drawn) + 16);
    try testing.expectEqual(anchor_row, view.line_at(view.last_first).row);

    laid_out_total = 0;
    view.cursor = 100;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(laid_out_total > 0);
    try testing.expect(laid_out_total <= @as(u64, view.stats.rows_drawn) + 32);
    try testing.expect(std.mem.find(u8, t.recorded(), "Question 100:") != null);

    // Following the end across a width change: lays out only visible tail + overscan and stays at end.
    view.cursor = null;
    view.follow_requested = true;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    laid_out_total = 0;
    t.frame_metrics.size.width = 520;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(laid_out_total > 0);
    try testing.expect(laid_out_total <= @as(u64, view.stats.rows_drawn) + 16);
    try testing.expect(std.mem.find(u8, t.recorded(), "ls 999") != null);
}

test "timeline_view: width change anchor keeps top row across narrow and wide resizes" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena, 400);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 960, .height = 540 }, 1));
    defer t.deinit();
    var laid_out_total: u64 = 0;
    const probe: ResizeProbe = .{
        .view = &view,
        .timeline = &timeline,
        .lines = 26,
        .laid_out_total = &laid_out_total,
    };

    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = 200;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = null;
    view.away = true;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    const top_row = view.line_at(view.last_first).row;

    for ([_]f32{ 420, 1100, 560, 880, 440 }) |w| {
        t.frame_metrics.size.width = w;
        _ = try titan.renderer.run_frame(ctx, &t, probe);
        try testing.expectEqual(top_row, view.line_at(view.last_first).row);
        // Settle a few idle frames at each width and verify top_row never drifts.
        for (0..4) |_| {
            _ = try titan.renderer.run_frame(ctx, &t, probe);
            try testing.expectEqual(top_row, view.line_at(view.last_first).row);
        }
    }
}

const LONG_REPLY_MARKDOWN =
    "# Heading One\n" ++
    "## Heading Two\n" ++
    "### Heading Three\n" ++
    "Intro with **bold**, *italic*, ~~strike~~, `inline`, and [docs](https://ziglang.org).\n" ++
    "- bullet item\n" ++
    "  * nested item\n" ++
    "1. ordered item\n" ++
    "- [x] done task\n" ++
    "- [ ] open task\n" ++
    "> quoted **note**\n" ++
    "---\n" ++
    "```zig\n" ++
    "const answer = 42;\n" ++
    "return answer;\n" ++
    "```\n" ++
    "| Name | Value |\n" ++
    "| --- | --- |\n" ++
    "| alpha | `code` |\n" ++
    "| **beta** | two |";

const LONG_REPLY_BASELINE_S1 =
    \\frame pixel 640x960
    \\scissor_start 24,16 592x1180
    \\text 24,16 132x24 role=h1 color=strong "Heading One"
    \\text 24,63 110x20 role=h2 color=strong "Heading Two"
    \\text 24,106.5 117x18 role=h3 color=strong "Heading Three"
    \\text 24,140.5 80x16 role=ui color=text "Intro with"
    \\text 112,140.5 32x16 role=bold color=strong "bold"
    \\text 144,140.5 8x16 role=ui color=text ","
    \\text 160,140.5 48x16 role=ui color=text "italic"
    \\text 208,140.5 8x16 role=ui color=text ","
    \\text 224,140.5 48x16 role=ui color=text "strike"
    \\text 272,140.5 8x16 role=ui color=text ","
    \\rectangle 288,142.5 58x17.5 color=text radius=chip
    \\text 293,143.25 48x16 role=mono color=text "inline"
    \\text 346,140.5 40x16 role=ui color=text ", and"
    \\text 394,140.5 32x16 role=ui color=accent_text "docs" underline link="https://ziglang.org"
    \\text 426,140.5 8x16 role=ui color=text "."
    \\text 28,174.75 8x16 role=ui color=muted "•"
    \\text 48,172 88x16 role=ui color=text "bullet item"
    \\text 44,200.25 8x16 role=ui color=muted "•"
    \\text 64,197.5 88x16 role=ui color=text "nested item"
    \\text 28,225.75 16x16 role=ui color=muted "1."
    \\text 48,223 96x16 role=ui color=text "ordered item"
    \\rectangle 28,251.25 16x16 color=accent radius=inner
    \\text 28,251.25 16x16 role=ui color=background "✓" icon=check
    \\text 48,248.5 72x16 role=ui color=muted "done task"
    \\rectangle 28,276.75 16x16 color=surface radius=inner
    \\border 28,276.75 16x16 color=muted kind=thin radius=inner width=1,1,1,1
    \\text 48,274 72x16 role=ui color=text "open task"
    \\text 24,305.5 16x16 role=ui color=faint "│ "
    \\text 40,305.5 48x16 role=ui color=text "quoted"
    \\text 96,305.5 32x16 role=bold color=strong "note"
    \\border 24,347.25 592x1 color=border kind=thin radius=none width=0,0,1,0
    \\scissor_start 24,368.5 592x85
    \\rectangle 24,368.5 592x85 color=title_bar radius=card tag=markdown_fence
    \\rectangle 24,368.5 592x34 color=bubble radius=none
    \\text 38,377.5 16x16 role=ui color=muted "▯" icon=file
    \\text 56,377.5 24x16 role=mono color=muted "zig"
    \\border 24,368.5 592x34 color=border kind=thin radius=none width=0,0,0,1
    \\text 38,404.25 8x16 role=mono color=line_number "1"
    \\border 24,402.5 24x19.5 color=border kind=thin radius=none width=0,1,0,0
    \\text 52,404.25 144x16 role=mono color=text "const answer = 42;"
    \\text 38,423.75 8x16 role=mono color=line_number "2"
    \\border 24,422 24x19.5 color=border kind=thin radius=none width=0,1,0,0
    \\text 52,423.75 112x16 role=mono color=text "return answer;"
    \\border 24,368.5 592x85 color=border kind=thin radius=card width=1,1,1,1 tag=markdown_fence
    \\scissor_end 0,0 0x0
    \\rectangle 238,463.5 164x100.5 color=surface radius=round
    \\rectangle 238,463.5 164x33.5 color=raised radius=round
    \\scissor_start 238,463.5 90x33.5
    \\text 250,472.25 32x16 role=bold color=text "Name"
    \\scissor_end 0,0 0x0
    \\scissor_start 328,463.5 74x33.5
    \\text 340,472.25 40x16 role=bold color=text "Value"
    \\scissor_end 0,0 0x0
    \\scissor_start 238,497 90x33.5
    \\text 250,505.75 40x16 role=ui color=text "alpha"
    \\scissor_end 0,0 0x0
    \\scissor_start 328,497 74x33.5
    \\rectangle 340,505 42x17.5 color=text radius=chip
    \\text 345,505.75 32x16 role=mono color=text "code"
    \\scissor_end 0,0 0x0
    \\scissor_start 238,530.5 90x33.5
    \\text 250,539.25 32x16 role=bold color=strong "beta"
    \\scissor_end 0,0 0x0
    \\scissor_start 328,530.5 74x33.5
    \\text 340,539.25 24x16 role=ui color=text "two"
    \\scissor_end 0,0 0x0
    \\border 238,463.5 164x100.5 color=border kind=thin radius=round width=1,1,1,1
    \\scissor_end 0,0 0x0
    \\scissor_start 24,16 592x1180
    \\rectangle 328,463.5 1x100.5 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 24,16 592x1180
    \\rectangle 238,497 164x1 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 24,16 592x1180
    \\rectangle 238,530.5 164x1 color=border radius=none
    \\scissor_end 0,0 0x0
    \\
;

const LONG_REPLY_BASELINE_S2 =
    \\frame pixel 1280x1920
    \\scissor_start 48,32 1184x2360
    \\text 48,32 132x24 role=h1 color=strong "Heading One"
    \\text 48,126 110x20 role=h2 color=strong "Heading Two"
    \\text 48,213 117x18 role=h3 color=strong "Heading Three"
    \\text 48,281 80x16 role=ui color=text "Intro with"
    \\text 136,281 32x16 role=bold color=strong "bold"
    \\text 168,281 8x16 role=ui color=text ","
    \\text 184,281 48x16 role=ui color=text "italic"
    \\text 232,281 8x16 role=ui color=text ","
    \\text 248,281 48x16 role=ui color=text "strike"
    \\text 296,281 8x16 role=ui color=text ","
    \\rectangle 312,285 68x35 color=text radius=chip
    \\text 322,294.5 48x16 role=mono color=text "inline"
    \\text 380,281 40x16 role=ui color=text ", and"
    \\text 428,281 32x16 role=ui color=accent_text "docs" underline link="https://ziglang.org"
    \\text 460,281 8x16 role=ui color=text "."
    \\text 56,357.5 8x16 role=ui color=muted "•"
    \\text 96,344 88x16 role=ui color=text "bullet item"
    \\text 72,408.5 8x16 role=ui color=muted "•"
    \\text 112,395 88x16 role=ui color=text "nested item"
    \\text 56,459.5 16x16 role=ui color=muted "1."
    \\text 96,446 96x16 role=ui color=text "ordered item"
    \\rectangle 56,502.5 32x32 color=accent radius=inner
    \\text 56,502.5 32x32 role=ui color=background "✓" icon=check
    \\text 96,497 72x16 role=ui color=muted "done task"
    \\rectangle 56,553.5 32x32 color=surface radius=inner
    \\border 56,553.5 32x32 color=muted kind=thin radius=inner width=2,2,2,2
    \\text 96,548 72x16 role=ui color=text "open task"
    \\text 48,611 16x16 role=ui color=faint "│ "
    \\text 64,611 48x16 role=ui color=text "quoted"
    \\text 120,611 32x16 role=bold color=strong "note"
    \\border 48,694.5 1184x2 color=border kind=thin radius=none width=0,0,2,0
    \\scissor_start 48,737 1184x170
    \\rectangle 48,737 1184x170 color=title_bar radius=card tag=markdown_fence
    \\rectangle 48,737 1184x68 color=bubble radius=none
    \\text 76,755 32x32 role=ui color=muted "▯" icon=file
    \\text 112,763 24x16 role=mono color=muted "zig"
    \\border 48,737 1184x68 color=border kind=thin radius=none width=0,0,0,2
    \\text 68,816.5 8x16 role=mono color=line_number "1"
    \\border 48,805 32x39 color=border kind=thin radius=none width=0,2,0,0
    \\text 88,816.5 144x16 role=mono color=text "const answer = 42;"
    \\text 68,855.5 8x16 role=mono color=line_number "2"
    \\border 48,844 32x39 color=border kind=thin radius=none width=0,2,0,0
    \\text 88,855.5 112x16 role=mono color=text "return answer;"
    \\border 48,737 1184x170 color=border kind=thin radius=card width=2,2,2,2 tag=markdown_fence
    \\scissor_end 0,0 0x0
    \\rectangle 532,927 216x201 color=surface radius=round
    \\rectangle 532,927 216x67 color=raised radius=round
    \\scissor_start 532,927 114x67
    \\text 556,952.5 32x16 role=bold color=text "Name"
    \\scissor_end 0,0 0x0
    \\scissor_start 646,927 102x67
    \\text 670,952.5 40x16 role=bold color=text "Value"
    \\scissor_end 0,0 0x0
    \\scissor_start 532,994 114x67
    \\text 556,1019.5 40x16 role=ui color=text "alpha"
    \\scissor_end 0,0 0x0
    \\scissor_start 646,994 102x67
    \\rectangle 670,1010 52x35 color=text radius=chip
    \\text 680,1019.5 32x16 role=mono color=text "code"
    \\scissor_end 0,0 0x0
    \\scissor_start 532,1061 114x67
    \\text 556,1086.5 32x16 role=bold color=strong "beta"
    \\scissor_end 0,0 0x0
    \\scissor_start 646,1061 102x67
    \\text 670,1086.5 24x16 role=ui color=text "two"
    \\scissor_end 0,0 0x0
    \\border 532,927 216x201 color=border kind=thin radius=round width=2,2,2,2
    \\scissor_end 0,0 0x0
    \\scissor_start 48,32 1184x2360
    \\rectangle 646,927 2x201 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 48,32 1184x2360
    \\rectangle 532,994 216x2 color=border radius=none
    \\scissor_end 0,0 0x0
    \\scissor_start 48,32 1184x2360
    \\rectangle 532,1061 216x2 color=border radius=none
    \\scissor_end 0,0 0x0
    \\
;

test "markdown: reply body draws through the kit markdown component at s1 and s2" {
    const cases = [_]struct { scale: f32, expected: []const u8 }{
        .{ .scale = 1, .expected = LONG_REPLY_BASELINE_S1 },
        .{ .scale = 2, .expected = LONG_REPLY_BASELINE_S2 },
    };
    for (cases) |c| {
        var f = try MarkdownFrame.init(LONG_REPLY_MARKDOWN);
        defer f.deinit();
        f.renderer.frame_metrics = .pixels(
            .{ .width = 640 * c.scale, .height = 960 * c.scale },
            c.scale,
        );
        f.lines = 60;
        const record = try f.record();
        try testing.expectEqualStrings(c.expected, record);
        const tag_id = f.ctx.find_tag("kit_markdown") orelse return error.MissingKitMarkdownTag;
        const box = f.ctx.box_of(tag_id) orelse return error.MissingKitMarkdownBox;
        const fence_id = f.ctx.find_tag("markdown_fence") orelse return error.MissingFenceTag;
        const table_id = f.ctx.find_tag("markdown_table") orelse return error.MissingTableTag;
        const fence = f.ctx.box_of(fence_id) orelse return error.MissingFenceBox;
        const table = f.ctx.box_of(table_id) orelse return error.MissingTableBox;
        try testing.expect(box.width > 0 and box.height > 0);
        try testing.expect(fence.y >= box.y and fence.y + fence.height <= box.y + box.height);
        try testing.expect(table.y >= fence.y + fence.height);
        try testing.expect(table.y + table.height <= box.y + box.height);
    }
}

test "tool row: verb ink equals the theme tool token in two themes" {
    const ids = [_]titan.themes.ThemeId{ .targino, .catppuccin_mocha };
    var resolved: [ids.len]titan.command.Rgba = undefined;
    for (ids, 0..) |id, idx| {
        var f = try MarkdownFrame.init_tool(
            "read",
            "\"args\":{\"path\":\"src/main.zig\"}",
            "completed",
        );
        defer f.deinit();
        try open_group(&f);
        const theme = titan.themes.theme(id);
        f.ctx.options.theme = theme;
        _ = try f.frame();
        var verb_ink: ?titan.command.Rgba = null;
        for (f.ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            if (std.mem.eql(u8, "Read", f.ctx.event_text(cmd.kind.text.text))) {
                verb_ink = cmd.kind.text.color;
                break;
            }
        }
        const ink = verb_ink orelse return error.MissingToolVerb;
        try testing.expectEqual(theme.rgba(.tool), ink);
        try testing.expect(!std.meta.eql(theme.rgba(.muted), ink));
        resolved[idx] = ink;
    }
    try testing.expect(!std.meta.eql(resolved[0], resolved[1]));
}

test "selection: press in padding, gaps, margins, above and below maps to nearest text" {
    const body = "Short.\n\nThis is a much longer second paragraph line.";
    var f = try MarkdownFrame.init(body);
    defer f.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1200, .height = 500 }, 1));
    f.select = true;
    const drawn = try f.frame();
    const first_box = try label_box(&drawn, "Short.");
    const second_box = try label_box(&drawn, "This is a much longer second paragraph line.");
    const list = try tag_box(&f, "timeline");

    // 1) Press in left outer margin (outside the centered timeline column) -> start of line 1.
    try testing.expect(list.x > 40);
    const left_margin: titan.event.Point = .{ .x = 12, .y = first_box.center().y };
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = left_margin,
    } });
    _ = try f.frame();
    const left_anchor = f.view.selection.anchor orelse return error.MissingMarginAnchor;
    try testing.expectEqual(0, left_anchor.byte);
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = left_margin,
    } });
    _ = try f.frame();

    // 2) Press past the right end of the short line (over longer line below) -> end of line 1.
    const past_end: titan.event.Point = .{
        .x = first_box.x + first_box.width + 120,
        .y = first_box.center().y,
    };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = past_end } });
    _ = try f.frame();
    const end_anchor = f.view.selection.anchor orelse return error.MissingPastEndAnchor;
    try testing.expectEqual("Short.".len, end_anchor.byte);
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = past_end,
    } });
    _ = try f.frame();

    // 3) Press in the gap between paragraphs (closer to paragraph 1) -> maps to paragraph 1.
    const gap_near_first: titan.event.Point = .{
        .x = first_box.x + first_box.width + 120,
        .y = first_box.y + first_box.height + 2,
    };
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = gap_near_first,
    } });
    _ = try f.frame();
    const gap_anchor = f.view.selection.anchor orelse return error.MissingGapAnchor;
    try testing.expectEqual("Short.".len, gap_anchor.byte);
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = gap_near_first,
    } });
    _ = try f.frame();

    // 4) Press above the first block -> start of first block (byte 0).
    const above_first: titan.event.Point = .{
        .x = second_box.center().x,
        .y = @max(1, first_box.y - 10),
    };
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = above_first,
    } });
    _ = try f.frame();
    const top_anchor = f.view.selection.anchor orelse return error.MissingAboveAnchor;
    try testing.expectEqual(0, top_anchor.byte);
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = above_first,
    } });
    _ = try f.frame();

    // 5) Press below the last block -> end of last block (body.len).
    const below_last: titan.event.Point = .{
        .x = first_box.x,
        .y = second_box.y + second_box.height + 60,
    };
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = below_last,
    } });
    _ = try f.frame();
    const bot_anchor = f.view.selection.anchor orelse return error.MissingBelowAnchor;
    try testing.expectEqual(body.len, bot_anchor.byte);
}

test "selection: drag outside column keeps line and past bottom edge auto-scrolls" {
    const short_body = "Short.\n\nThis is a much longer second paragraph line.";
    {
        var f = try MarkdownFrame.init(short_body);
        defer f.deinit();
        f.renderer = .init(gpa, .pixels(.{ .width = 1200, .height = 500 }, 1));
        f.select = true;
        const drawn = try f.frame();
        const first_box = try label_box(&drawn, "Short.");
        const start: titan.event.Point = .{ .x = first_box.x, .y = first_box.center().y };
        const far_right: titan.event.Point = .{ .x = 1180, .y = first_box.center().y };
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = start,
        } });
        try f.renderer.push(.{ .motion = .{ .position = far_right, .button = .left } });
        _ = try f.frame();
        const end = f.view.selection.end orelse return error.MissingEnd;
        try testing.expectEqual("Short.".len, end.byte);
    }
    // Drag past bottom edge auto-scrolls down and extends selection.
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    f.select = true;
    _ = try f.record();
    _ = try f.record();
    // Scroll to the top first.
    for (0..30) |_| try wheel_up(&f);
    try testing.expect(try shows(&f, "Streamed paragraph 1."));
    const list = try tag_box(&f, "timeline");
    const from = try label_center(&try f.frame(), "Streamed paragraph 2.");
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    _ = try f.record();
    const below: titan.event.Point = .{ .x = from.x, .y = list.y + list.height + 30 };
    try f.renderer.push(.{ .motion = .{ .position = below, .button = .left } });
    for (0..40) |_| _ = try f.record();
    try testing.expect(!try shows(&f, "Streamed paragraph 1."));
    const end = f.view.selection.end orelse return error.MissingSelectionEnd;
    const anchor = f.view.selection.anchor.?;
    try testing.expect(anchor.before(end));
}

test "selection: double-click word, triple-click paragraph, double-click drag by words" {
    const body = "Alpha beta gamma delta.\n\nSecond paragraph here.";
    var f = try MarkdownFrame.init(body);
    defer f.deinit();
    f.select = true;
    const drawn = try f.frame();
    const line1 = try label_box(&drawn, "Alpha beta gamma delta.");
    const cell = line1.width / @as(f32, @floatFromInt("Alpha beta gamma delta.".len));
    const on_beta: titan.event.Point = .{ .x = line1.x + cell * 8, .y = line1.center().y };
    const on_gamma: titan.event.Point = .{ .x = line1.x + cell * 13, .y = line1.center().y };
    const on_alpha: titan.event.Point = .{ .x = line1.x + cell * 2, .y = line1.center().y };

    // Double-click press + drag forward across "gamma" extends by whole words ("beta gamma").
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = on_beta,
        .clicks = 2,
    } });
    try f.renderer.push(.{ .motion = .{ .position = on_gamma, .button = .left } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = on_gamma,
    } });
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings("beta gamma", f.renderer.clipboard_text());

    // Double-click press + drag backward across "Alpha" extends backward ("Alpha beta").
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = on_beta,
        .clicks = 2,
    } });
    try f.renderer.push(.{ .motion = .{ .position = on_alpha, .button = .left } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = on_alpha,
    } });
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings("Alpha beta", f.renderer.clipboard_text());

    // Triple-click selects the entire paragraph.
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = on_beta,
        .clicks = 3,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = on_beta,
    } });
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings("Alpha beta gamma delta.", f.renderer.clipboard_text());
}

test "selection: small pointer move under 3 logical px stays a click" {
    const body = "abcdefghij";
    var f = try MarkdownFrame.init(body);
    defer f.deinit();
    f.select = true;
    const drawn = try f.frame();
    const box = try label_box(&drawn, body);
    const cell = box.width / @as(f32, @floatFromInt(body.len));
    // Press 0.8 px left of the midpoint of character 2 ('c'), move 2.0 px right across it.
    const midpoint = box.x + cell * 2.5;
    const press: titan.event.Point = .{ .x = midpoint - 0.8, .y = box.center().y };
    const nudge: titan.event.Point = .{ .x = midpoint + 1.2, .y = box.center().y };
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = press } });
    try f.renderer.push(.{ .motion = .{ .position = nudge, .button = .left } });
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = nudge } });
    _ = try f.frame();
    const sources = f.view.selection_sources(&f.timeline);
    try testing.expectEqual(null, f.view.selection.ordered(sources));
    try testing.expectEqual(@as(?u32, 0), f.view.cursor);
}

test "selection: spans blocks and code blocks in reading order with no gaps or holes" {
    // 1) Single message: paragraph -> code block with spaces/tabs -> paragraph, no highlight holes.
    const md = "First para.\n\n```zig\n    a\tb\n```\n\nLast para.";
    {
        var f = try MarkdownFrame.init(md);
        defer f.deinit();
        f.select = true;
        const drawn = try f.frame();
        const p1 = try label_box(&drawn, "First para.");
        const p2 = try label_box(&drawn, "Last para.");
        const code_a = try label_box(&drawn, "a");
        const code_eq = try label_box(&drawn, "b");
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = .{ .x = p1.x, .y = p1.center().y },
        } });
        try f.renderer.push(.{ .motion = .{
            .position = .{ .x = p2.x + p2.width, .y = p2.center().y },
            .button = .left,
        } });
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = .{ .x = p2.x + p2.width, .y = p2.center().y },
        } });
        const after = try f.frame();
        try f.renderer.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'c',
            .mods = .{ .super = true },
        } });
        _ = try f.frame();
        try testing.expectEqualStrings(
            "First para.\n\n    a\tb\n\nLast para.",
            f.renderer.clipboard_text(),
        );
        // The tab gap between "a" and "b" inside the code block must have a text_selection fill.
        const sel_rgba = f.ctx.options.theme.rgba(.text_selection);
        const gap_x = (code_a.x + code_a.width + code_eq.x) / 2;
        const gap_y = code_a.center().y;
        var covered = false;
        for (after.commands) |cmd| {
            if (cmd.kind != .rectangle) continue;
            if (!std.meta.eql(cmd.kind.rectangle.color, sel_rgba)) continue;
            if (cmd.box.contains(.{ .x = gap_x, .y = gap_y })) {
                covered = true;
                break;
            }
        }
        try testing.expect(covered);
    }

    // 2) Across 3 timeline rows (user -> agent -> user) in reading order.
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        defer f.deinit();
        try f.load(
            \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":3},"items":[
            \\{"id":"u1","kind":"user_message","status":"completed","data":{"text":"Row one"}},
            \\{"id":"a1","kind":"agent_message","status":"completed","data":{"text":"Row two"}},
            \\{"id":"u2","kind":"user_message","status":"completed","data":{"text":"Row three"}}
            \\]}
        );
        f.select = true;
        const drawn = try f.frame();
        const r1 = try label_box(&drawn, "Row one");
        const r3 = try label_box(&drawn, "Row three");
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = .{ .x = r1.x, .y = r1.center().y },
        } });
        try f.renderer.push(.{ .motion = .{
            .position = .{ .x = r3.x + r3.width, .y = r3.center().y },
            .button = .left,
        } });
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = .{ .x = r3.x + r3.width, .y = r3.center().y },
        } });
        try f.renderer.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'c',
            .mods = .{ .super = true },
        } });
        _ = try f.frame();
        try testing.expectEqualStrings(
            "Row one\n\nRow two\n\nRow three",
            f.renderer.clipboard_text(),
        );
    }
}

test "timeline selection: markdown table last row selects table cells, not heading below" {
    const md =
        "| Item | Decisao | Motivo |\n" ++
        "| --- | --- | --- |\n" ++
        "| Card hover | Fazer | Util |\n" ++
        "| Prompt search | Fazer | Rapido |\n" ++
        "| Pop-out threads em janela separada | Pular | Complexo |\n\n" ++
        "---\n\n" ++
        "### Estado atual (5 lanes em paralelo, `30,2 GiB` livres)";
    var f = try MarkdownFrame.init(md);
    defer f.deinit();
    f.select = true;
    const drawn = try f.frame();

    const head_dec = try label_box(&drawn, "Decisao");
    const mid_cell = try label_box(&drawn, "Prompt search");
    const last_col0 = try prefix_box(&drawn, "Pop-out");
    const last_col1 = try label_box(&drawn, "Pular");
    const last_col2 = try label_box(&drawn, "Complexo");
    const heading_box = try prefix_box(&drawn, "Estado atual");
    const sel_rgba = f.ctx.options.theme.rgba(.text_selection);
    const heading_offset: u32 = @intCast(std.mem.find(u8, md, "Estado atual").?);

    // 1) Drag across the last table row's first cell: stays strictly inside the table row.
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = last_col0.x + 1, .y = last_col0.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = last_col0.x + last_col0.width, .y = last_col0.center().y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = last_col0.x + last_col0.width, .y = last_col0.center().y },
    } });
    const after_last_cell = try f.frame();
    const sources: timeline_selection.Sources = .{ .timeline = &f.timeline, .view = &f.view };
    const first_pos, const last_pos = f.view.selection.ordered(sources) orelse
        return error.MissingTableSelection;
    try testing.expect(first_pos.byte < heading_offset);
    try testing.expect(last_pos.byte < heading_offset);

    var table_highlighted = false;
    var heading_highlighted = false;
    for (after_last_cell.commands) |cmd| {
        if (cmd.kind != .rectangle) continue;
        if (!std.meta.eql(cmd.kind.rectangle.color, sel_rgba)) continue;
        if (cmd.box.contains(last_col0.center())) table_highlighted = true;
        if (cmd.box.contains(heading_box.center())) heading_highlighted = true;
    }
    try testing.expect(table_highlighted);
    try testing.expect(!heading_highlighted);

    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expect(std.mem.startsWith(u8, f.renderer.clipboard_text(), "Pop-out"));
    try testing.expect(std.mem.find(u8, f.renderer.clipboard_text(), "Estado atual") == null);

    // 1b) Press in the bottom padding of the last row and drag right: still inside the table.
    const pad_y = last_col0.y + last_col0.height + 2;
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = last_col0.x + 1, .y = pad_y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = last_col0.x + last_col0.width, .y = pad_y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = last_col0.x + last_col0.width, .y = pad_y },
    } });
    _ = try f.frame();
    const pad_first, const pad_last = f.view.selection.ordered(sources) orelse
        return error.MissingTablePadSelection;
    try testing.expect(pad_first.byte < heading_offset);
    try testing.expect(pad_last.byte < heading_offset);

    // 2) Drag across all columns of the last row.
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = last_col0.x, .y = last_col0.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = last_col2.x + last_col2.width, .y = last_col2.center().y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = last_col2.x + last_col2.width, .y = last_col2.center().y },
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings(
        "Pop-out threads em janela separada\tPular\tComplexo",
        f.renderer.clipboard_text(),
    );

    // 3) Drag inside a header cell.
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = head_dec.x, .y = head_dec.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = head_dec.x + head_dec.width, .y = head_dec.center().y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = head_dec.x + head_dec.width, .y = head_dec.center().y },
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings("Decisao", f.renderer.clipboard_text());

    // 4) Drag across multiple body rows (middle row col 0 -> last row col 1).
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = mid_cell.x, .y = mid_cell.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = last_col1.x + last_col1.width, .y = last_col1.center().y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = last_col1.x + last_col1.width, .y = last_col1.center().y },
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings(
        "Prompt search\tFazer\tRapido\nPop-out threads em janela separada\tPular",
        f.renderer.clipboard_text(),
    );

    // 5) Drag from last table cell across rule into the heading below.
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = last_col2.x, .y = last_col2.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = heading_box.x + heading_box.width, .y = heading_box.center().y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = heading_box.x + heading_box.width, .y = heading_box.center().y },
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expect(std.mem.startsWith(
        u8,
        f.renderer.clipboard_text(),
        "Complexo\n\nEstado atual",
    ));
}

test "markdown heading inline code: renders code chip and stays selectable" {
    const md = "### Estado atual (5 lanes em paralelo, `30,2 GiB` livres)";
    var f = try MarkdownFrame.init(md);
    defer f.deinit();
    f.select = true;
    const drawn = try f.frame();

    const recorded = f.renderer.recorded();
    try testing.expect(std.mem.find(u8, recorded, "role=h3 color=strong \"Estado atual") != null);
    try testing.expect(std.mem.find(u8, recorded, "radius=chip") != null);
    try testing.expect(std.mem.find(u8, recorded, "role=mono color=strong \"30,2 GiB\"") != null);
    try testing.expect(std.mem.findScalar(u8, recorded, '`') == null);

    const start_box = try prefix_box(&drawn, "Estado atual");
    const end_box = try prefix_box(&drawn, " livres)");
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = start_box.x, .y = start_box.center().y },
    } });
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = end_box.x + end_box.width, .y = end_box.center().y },
        .button = .left,
    } });
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = end_box.x + end_box.width, .y = end_box.center().y },
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try f.frame();
    try testing.expectEqualStrings(
        "Estado atual (5 lanes em paralelo, 30,2 GiB livres)",
        f.renderer.clipboard_text(),
    );
}

fn prefix_box(res: *const titan.Frame, prefix: []const u8) !titan.metrics.Rect {
    for (res.commands) |cmd| {
        if (cmd.kind == .text and
            std.mem.startsWith(u8, res.bytes(cmd.kind.text.text), prefix))
        {
            return cmd.box;
        }
    }
    return error.LabelNotShown;
}

test "timeline follow: scroll up, grow rows, scroll down pins bottom with no gap (pixels)" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\  {"id":"u1","kind":"user_message","status":"completed",
        \\   "data":{"text":"Investigate the bottom gap."}},
        \\  {"id":"r1","kind":"reasoning","status":"completed",
        \\   "data":{"text":"T1 a\n\nT1 b\n\nT1 c\n\nT1 d\n\nT1 e\n\nT1 f\n\nT1 g\n\nT1 h"}},
        \\  {"id":"t1","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"read","args":{"path":"a.zig"},"output":"ok"}},
        \\  {"id":"t2","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"read","args":{"path":"b.zig"},"output":"ok"}},
        \\  {"id":"r2","kind":"reasoning","status":"completed",
        \\   "data":{"text":"T2 a\n\nT2 b\n\nT2 c\n\nT2 d\n\nT2 e\n\nT2 f"}},
        \\  {"id":"t3","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"read","args":{"path":"c.zig"},"output":"ok"}},
        \\  {"id":"t4","kind":"tool_call","status":"completed",
        \\   "data":{"tool":"read","args":{"path":"d.zig"},"output":"ok"}},
        \\  {"id":"r3","kind":"reasoning","status":"completed",
        \\   "data":{"text":"T3 a\n\nT3 b\n\nT3 c\n\nT3 d"}},
        \\  {"id":"s1","kind":"tool_call","status":"running",
        \\   "data":{"tool":"codemode","args":{"code":"a\nb\nc\nd\ne\nf"},"output":"l1\nl2\nl3"}}
        \\]}
    );
    f.timeline.turn_status = .running;
    f.renderer.frame_metrics =
        titan.Metrics.pixels(.{ .width = 1000, .height = 420 }, 1).with_density(2);
    f.lines = 20;
    f.view.set_open(1, true);
    f.view.set_open(4, true);
    f.view.set_open(7, true);
    f.view.set_open(8, true);

    const init_frame = try f.frame();
    const list0 = f.ctx.box_of(f.ctx.find_tag("timeline").?).?;
    const work0 = try prefix_box(&init_frame, "Working for");
    const pinned_gap = (list0.y + list0.height) - (work0.y + work0.height);
    const mid: titan.event.Point = .{
        .x = list0.x + list0.width / 2,
        .y = list0.y + list0.height / 2,
    };

    // Scroll up away from the end.
    try f.renderer.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = -30 } } });
    _ = try f.frame();
    try testing.expect(f.view.away);

    // Grow rows above and below while scrolled up.
    const arena = f.arena.allocator();
    try apply(&f.timeline, arena,
        \\{"seq":2,"session":"s","type":"item.delta","data":{"item":"r1","field":"text",
        \\ "offset":46,"text":"\n\nExtra 1\n\nExtra 2\n\nExtra 3\n\nExtra 4\n\nExtra 5"}}
    );
    try apply(&f.timeline, arena,
        \\{"seq":3,"session":"s","type":"item.started","data":{"id":"n1","kind":"tool_call",
        \\ "status":"completed","parent_id":"s1","data":{"tool":"read","args":{"path":"x.zig"},
        \\ "output":"x"}}}
    );
    try apply(&f.timeline, arena,
        \\{"seq":4,"session":"s","type":"item.delta","data":{"item":"s1","field":"output",
        \\ "offset":8,"text":"\nl4\nl5\nl6\nl7\nl8\nl9\nl10\nl11\nl12"}}
    );
    _ = try f.frame();
    try testing.expect(f.view.away);

    // Scroll back down to the end: the very wheel-down frame must pin flush with no blank band.
    try f.renderer.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = 200 } } });
    const down_frame = try f.frame();
    const list1 = f.ctx.box_of(f.ctx.find_tag("timeline").?).?;
    const work1 = try prefix_box(&down_frame, "Working for");
    const down_gap = (list1.y + list1.height) - (work1.y + work1.height);
    const down_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expectEqual(pinned_gap, down_gap);
    try testing.expect(!f.view.away);
    try testing.expect(prefix_box(&down_frame, "Scroll to end") == error.LabelNotShown);

    // Settled next frame keeps the exact same scroll_y and gap (no jump backward).
    const settle_frame = try f.frame();
    const settle_scroll = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    const work2 = try prefix_box(&settle_frame, "Working for");
    try testing.expectEqual(down_scroll, settle_scroll);
    try testing.expectEqual(pinned_gap, (list1.y + list1.height) - (work2.y + work2.height));

    // Bottom follow is restored: further streaming stays pinned at the bottom.
    try apply(&f.timeline, arena,
        \\{"seq":5,"session":"s","type":"item.delta","data":{"item":"s1","field":"output",
        \\ "offset":38,"text":"\nl13\nl14\nl15"}}
    );
    const follow_frame = try f.frame();
    const work3 = try prefix_box(&follow_frame, "Working for");
    try testing.expectEqual(pinned_gap, (list1.y + list1.height) - (work3.y + work3.height));
    try testing.expect(!f.view.away);

    // Wheeling up 1 line from the pinned bottom actually moves content up (no dead tick).
    const before_up = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try f.renderer.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = -1 } } });
    _ = try f.frame();
    const after_up = (f.ctx.scroll_viewport orelse return error.NoViewport).offset_y;
    try testing.expect(after_up < before_up);
}

test "timeline follow: chevron click does not break follow and width shrink clamps end" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    var json: std.Io.Writer.Allocating = .init(f.arena.allocator());
    const out = &json.writer;
    try out.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\  {"id":"u1","kind":"user_message","status":"completed","data":{"text":"Start"}},
        \\  {"id":"c1","kind":"command","status":"completed",
        \\   "data":{"command":"echo hi","output":"a\nb\nc","exit":0}}
    );
    for (0..40) |i| {
        try out.print(
            \\,{{"id":"a{d}","kind":"agent_message","status":"completed",
            \\ "data":{{"text":"Row {d} wraps over several lines when narrow and shrinks wide."}}}}
        , .{ i, i });
    }
    try out.writeAll("]}");
    try f.load(json.written());
    f.timeline.turn_status = .running;
    f.renderer.frame_metrics =
        titan.Metrics.pixels(.{ .width = 300, .height = 360 }, 1).with_density(2);
    f.lines = 17;

    const f0 = try f.frame();
    const list0 = f.ctx.box_of(f.ctx.find_tag("timeline").?).?;
    const work0 = try prefix_box(&f0, "Working for");
    const pinned_gap = (list0.y + list0.height) - (work0.y + work0.height);
    const mid: titan.event.Point = .{
        .x = list0.x + list0.width / 2,
        .y = list0.y + list0.height / 2,
    };

    // Scroll to top, click the command row's chevron icon: must not set view.cursor.
    try f.renderer.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = -500 } } });
    const top_frame = try f.frame();
    try testing.expect(f.view.away);
    const cmd_lbl = try prefix_box(&top_frame, "echo hi");
    const chevron_pt: titan.event.Point = .{
        .x = list0.x + 8,
        .y = cmd_lbl.y + cmd_lbl.height / 2,
    };
    try click(&f, chevron_pt);
    try testing.expectEqual(@as(?u32, null), f.view.cursor);

    // Widen while scrolled at the top so tail rows keep stale narrow widths until scroll-down.
    f.renderer.frame_metrics =
        titan.Metrics.pixels(.{ .width = 1000, .height = 360 }, 1).with_density(2);
    _ = try f.frame();
    const list_w = f.ctx.box_of(f.ctx.find_tag("timeline").?).?;
    const mid_w: titan.event.Point = .{
        .x = list_w.x + list_w.width / 2,
        .y = list_w.y + list_w.height / 2,
    };

    // Wheel down to the end: stale tail rows shrink and must reclamp + pin with no blank band.
    try f.renderer.push(.{ .wheel = .{ .position = mid_w, .delta = .{ .x = 0, .y = 500 } } });
    const down_frame = try f.frame();
    const work1 = try prefix_box(&down_frame, "Working for");
    const gap1 = (list_w.y + list_w.height) - (work1.y + work1.height);
    try testing.expectEqual(pinned_gap, gap1);
    try testing.expect(!f.view.away);
}

test "timeline follow: scroll up, grow or shrink rows, scroll down reaches bottom (cells)" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    var json: std.Io.Writer.Allocating = .init(arena);
    const out = &json.writer;
    try out.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"running","last_seq":1},"items":[
        \\  {"id":"u1","kind":"user_message","status":"completed","data":{"text":"prompt"}}
    );
    for (0..40) |i| {
        try out.print(
            \\,{{"id":"a{d}","kind":"agent_message","status":"completed",
            \\ "data":{{"text":"Row {d} wraps over several lines when narrow and shrinks wide."}}}}
        , .{ i, i });
    }
    try out.writeAll("]}");
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json.written(), .{
        .ignore_unknown_fields = true,
    });
    try timeline.load(arena, snap);
    timeline.turn_status = .running;

    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(30, 12));
    defer t.deinit();
    const CellProbe = struct {
        view: *timeline_view.View,
        timeline: *const Timeline,
        width: f32,
        pub fn run(self: @This(), c: *Context) @import("../../../app.zig").Error!void {
            try timeline_view.draw(self.view, gpa, self.timeline, c, .{
                .lines = 10,
                .focused = true,
                .open = true,
                .width = self.width,
            });
        }
    };
    var probe: CellProbe = .{ .view = &view, .timeline = &timeline, .width = 24 };
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(!view.away);

    // Scroll to the top away from the end.
    const box = ctx.box_of(ctx.find_tag("timeline").?).?;
    const mid: titan.event.Point = .{ .x = box.x + box.width / 2, .y = box.y + box.height / 2 };
    try t.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = -500 } } });
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(view.away);

    // Grow a row above and widen while scrolled at top so tail rows shrink on scroll-down.
    try apply(&timeline, arena,
        \\{"seq":2,"session":"s","type":"item.delta","data":{"item":"a0","field":"text",
        \\ "offset":60,"text":"\nExtra line 1\nExtra line 2\nExtra line 3"}}
    );
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    probe.width = 80;
    _ = try titan.renderer.run_frame(ctx, &t, probe);

    // Wheel back down to end: tail shrinks via lazy relayout and must reclamp to count - 10.
    try t.push(.{ .wheel = .{ .position = mid, .delta = .{ .x = 0, .y = 500 } } });
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(!view.away);
    try testing.expectEqual(view.line_count() + 1 -| 10, view.last_first);

    // Further streaming follows the end.
    try apply(&timeline, arena,
        \\{"seq":3,"session":"s","type":"item.delta","data":{"item":"a39","field":"text",
        \\ "offset":61,"text":"\nTail 1\nTail 2"}}
    );
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(!view.away);
    try testing.expectEqual(view.line_count() + 1 -| 10, view.last_first);
}

test "tool row marker: nested tool call draws Icon.dot, not circle_dot" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    try f.load("{\"snapshot_seq\":1,\"session\":{\"id\":\"s\",\"status\":\"idle\"," ++
        "\"last_seq\":1},\"items\":[{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
        "\"data\":{\"tool\":\"codemode\",\"args\":{\"code\":\"text(1)\"},\"output\":\"ok\"}}," ++
        "{\"id\":\"r1\",\"kind\":\"tool_call\",\"status\":\"completed\",\"data\":{\"tool\":" ++
        "\"read\",\"args\":{\"path\":\"/tmp/m-full122.log\"},\"parent\":\"t\"}}]}");
    _ = try f.frame();
    f.view.set_open(0, true);
    f.view.calls_open.set(0);
    _ = try f.frame();
    const head_box = f.ctx.box_of(f.ctx.find_tag("script_head").?).?;
    const head_bottom = head_box.y + head_box.height;
    var saw_dot = false;
    var saw_nested_circle_dot = false;
    for (f.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const data = f.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .dot) saw_dot = true;
        if (data.icon == .circle_dot and cmd.box.y >= head_bottom) saw_nested_circle_dot = true;
    }
    try testing.expect(saw_dot);
    try testing.expect(!saw_nested_circle_dot);
}

test "timeline vbar: wrapped text stays clear of the vertical scrollbar" {
    const para =
        "The vertical scrollbar must stay cleanly to the right of every wrapped paragraph " ++
        "so that trailing glyphs never sit underneath the scrollbar track or thumb. ";
    const body =
        para ++ para ++ "\n\n" ++ para ++ para ++ "\n\n" ++
        para ++ para ++ "\n\n" ++ para ++ para ++ "\n\n" ++
        para ++ para ++ "\n\n" ++ para ++ para;
    for ([_][2]f32{ .{ 1280, 500 }, .{ 420, 400 } }) |dims| {
        var f = try MarkdownFrame.init(body);
        defer f.deinit();
        f.renderer.deinit();
        f.renderer = .init(gpa, .pixels(.{ .width = dims[0], .height = dims[1] }, 1));
        f.lines = @intFromFloat(@floor(dims[1] / 20));
        _ = try f.frame();
        _ = try f.frame();
        const list_id = f.ctx.find_tag("timeline") orelse return error.TagNotFound;
        const list_box = f.ctx.box_of(list_id) orelse return error.BoxNotFound;
        const thumb_id = f.ctx.find_tag("vbar_thumb") orelse return error.MissingVbar;
        const thumb_box = f.ctx.box_of(thumb_id) orelse return error.BoxNotFound;
        // Grab hit box starts 3 logical px left of the thumb (VBAR_W=12, thumb=6, inset=3).
        const grab_left = thumb_box.x - 3;
        var saw_text = false;
        for (f.ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            if (cmd.box.x < list_box.x or cmd.box.y < list_box.y) continue;
            if (cmd.box.y >= list_box.y + list_box.height) continue;
            saw_text = true;
            try testing.expect(cmd.box.x + cmd.box.width <= grab_left);
        }
        try testing.expect(saw_text);
    }
}

test "scroll-nest: tool output scrollbar excludes footer and clears content and timeline vbar" {
    var out_lines: std.ArrayList(u8) = .empty;
    defer out_lines.deinit(gpa);
    for (1..41) |n| {
        if (n > 1) try out_lines.append(gpa, '\n');
        try out_lines.print(gpa, "line {d:0>2}: ", .{n});
        for (0..60) |_| try out_lines.appendSlice(gpa, "ab ");
    }
    for ([_][2]f32{ .{ 1, 1 }, .{ 1, 2 }, .{ 2, 2 } }) |cfg| {
        const scale = cfg[0];
        const density = cfg[1];
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        defer f.deinit();
        f.renderer.deinit();
        var frame_metrics = titan.metrics.Metrics.pixels(
            .{ .width = 1000 * scale, .height = 460 * scale },
            scale,
        );
        frame_metrics.density = density;
        f.renderer = .init(gpa, frame_metrics);
        f.lines = 23;
        const arena = f.arena.allocator();
        var items: std.ArrayList(u8) = .empty;
        for (0..2) |m| {
            if (m > 0) try items.append(arena, ',');
            try items.print(
                arena,
                "{{\"id\":\"u{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                    "\"data\":{{\"text\":\"message {d}\"}}}}",
                .{ m, m },
            );
        }
        try items.print(
            arena,
            ",{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"codemode\"," ++
                "\"args\":{{\"code\":\"local a = 1\\ntext(a)\"}}," ++
                "\"output\":{f},\"x-ymir/call_id\":\"c1\"}}}}",
            .{std.json.fmt(out_lines.items, .{})},
        );
        for (0..16) |m| {
            try items.print(
                arena,
                ",{{\"id\":\"after{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                    "\"data\":{{\"text\":\"after {d}\"}}}}",
                .{ m, m },
            );
        }
        const json = try arena.print("{{\"snapshot_seq\":1," ++
            "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[{s}]}}", .{items.items});
        try f.load(json);
        _ = try f.frame();
        _ = try f.frame();
        const list_box = try tag_box(&f, "timeline");
        // Wheel in the outer pane margin so it always scrolls the timeline, never tool_output.
        const list_margin: titan.metrics.Point = .{
            .x = 4 * scale,
            .y = list_box.y + list_box.height / 2,
        };
        // Scroll to the top so the tool group is visible, open it, then scroll to its output.
        try f.renderer.push(.{ .wheel = .{
            .position = list_margin,
            .delta = .{ .x = 0, .y = -60 },
        } });
        _ = try f.frame();
        _ = try f.frame();
        try open_group(&f);
        f.view.set_open(2, true);
        unwrap_output(&f, 2);
        _ = try f.frame();
        _ = try f.frame();
        try scroll_to_output(&f, list_margin);
        _ = try f.frame();
        _ = try f.frame();
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.frame();
        _ = try f.frame();

        const out_box = try tag_box(&f, "tool_output");
        const vbar_box = try tag_box(&f, "vbar_thumb");
        const out_vbar = try tag_box(&f, "output_vbar");
        const wrap_box = try tag_box(&f, "output_wrap");
        const all_box = try tag_box(&f, "output_all");
        const copy_box = try tag_box(&f, "output_copy");
        const vbar_grab_left = vbar_box.x - 3 * scale;

        // 1. Output scrollbar and timeline scrollbar never share x.
        try testing.expect(out_box.x + out_box.width <= vbar_grab_left);
        try testing.expect(out_vbar.x + out_vbar.width < vbar_grab_left);
        // 2. The actions of the title stay clear of the timeline scrollbar and above output_vbar.
        try testing.expect(wrap_box.x + wrap_box.width <= vbar_grab_left);
        try testing.expect(all_box.x + all_box.width <= vbar_grab_left);
        try testing.expect(copy_box.x + copy_box.width <= vbar_grab_left);
        try testing.expect(out_vbar.y >= out_box.y);
        try testing.expect(out_vbar.y + out_vbar.height <= out_box.y + out_box.height);
        try testing.expect(wrap_box.y + wrap_box.height <= out_vbar.y);
        // At the first line of the output the thumb is at its highest.
        for ([_]f32{ -100, 100 }) |delta| {
            try f.renderer.push(.{ .wheel = .{
                .position = out_box.center(),
                .delta = .{ .x = 0, .y = delta },
            } });
            _ = try f.frame();
            _ = try f.frame();
            const thumb = try tag_box(&f, "output_vbar");
            try testing.expect(if (delta < 0) thumb.y < out_vbar.y else thumb.y == out_vbar.y);
            try testing.expect(thumb.y >= out_box.y);
            try testing.expect(wrap_box.y + wrap_box.height <= thumb.y);
        }

        // 3. Unwrapped output text is clipped to the left of output_vbar.
        var clip_stack: [16]f32 = undefined;
        var clip_depth: usize = 0;
        var saw_out_text = false;
        for (f.ctx.commands.items) |cmd| {
            switch (cmd.kind) {
                .scissor_start => {
                    const right = cmd.box.x + cmd.box.width;
                    clip_stack[clip_depth] = if (clip_depth > 0)
                        @min(clip_stack[clip_depth - 1], right)
                    else
                        right;
                    clip_depth += 1;
                },
                .scissor_end => clip_depth -|= 1,
                .text => {
                    if (cmd.box.y < out_box.y or cmd.box.y >= out_box.y + out_box.height) continue;
                    saw_out_text = true;
                    const visible_right = if (clip_depth > 0)
                        @min(cmd.box.x + cmd.box.width, clip_stack[clip_depth - 1])
                    else
                        cmd.box.x + cmd.box.width;
                    try testing.expect(visible_right <= out_vbar.x);
                },
                else => {},
            }
        }
        try testing.expect(saw_out_text);

        // 4. Wrapped output text wraps to the left of output_vbar.
        try click(&f, wrap_box.center());
        _ = try f.frame();
        _ = try f.frame();
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.frame();
        _ = try f.frame();
        const w_out = try tag_box(&f, "tool_output");
        const w_out_vbar = try tag_box(&f, "output_vbar");
        var saw_wrapped = false;
        for (f.ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            if (cmd.box.y < w_out.y or cmd.box.y >= w_out.y + w_out.height) continue;
            saw_wrapped = true;
            try testing.expect(cmd.box.x + cmd.box.width <= w_out_vbar.x);
        }
        try testing.expect(saw_wrapped);

        // 5. Partial tool output (its last line shows): output_vbar stays inside the card, and
        // the title above it is out of the view.
        var step: usize = 0;
        while (step < 40) : (step += 1) {
            const cur = try tag_box(&f, "tool_output");
            if (cur.height <= 32 * scale) break;
            try f.renderer.push(.{ .wheel = .{
                .position = list_margin,
                .delta = .{ .x = 0, .y = 1 },
            } });
            _ = try f.frame();
            _ = try f.frame();
        }
        const short_out = try tag_box(&f, "tool_output");
        try testing.expect(short_out.height <= 32 * scale);
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.frame();
        _ = try f.frame();
        if (f.ctx.find_tag("output_vbar")) |id| {
            const short_vbar = f.ctx.box_of(id) orelse return error.BoxNotFound;
            try testing.expect(short_vbar.y >= short_out.y);
            try testing.expect(short_vbar.y + short_vbar.height <= short_out.y + short_out.height);
            try testing.expect(f.ctx.find_tag("output_wrap") == null);
        }
    }
}

test "timeline scroll: tool output wheel chains to outer timeline at top and bottom" {
    var out_lines: std.ArrayList(u8) = .empty;
    defer out_lines.deinit(gpa);
    for (1..25) |n| {
        if (n > 1) try out_lines.append(gpa, '\n');
        try out_lines.print(gpa, "out_line_{d:0>2}", .{n});
    }
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1000, .height = 460 }, 1));
    f.lines = 23;
    const arena = f.arena.allocator();
    var items: std.ArrayList(u8) = .empty;
    for (0..12) |m| {
        if (m > 0) try items.append(arena, ',');
        try items.print(
            arena,
            "{{\"id\":\"pre{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"before {d}\"}}}}",
            .{ m, m },
        );
    }
    try items.print(
        arena,
        ",{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"text(1)\"}}," ++
            "\"output\":{f},\"x-ymir/call_id\":\"c1\"}}}}",
        .{std.json.fmt(out_lines.items, .{})},
    );
    for (0..16) |m| {
        try items.print(
            arena,
            ",{{\"id\":\"post{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"after {d}\"}}}}",
            .{ m, m },
        );
    }
    const json = try arena.print("{{\"snapshot_seq\":1," ++
        "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
        "\"items\":[{s}]}}", .{items.items});
    try f.load(json);
    _ = try f.frame();
    _ = try f.frame();
    const list_box = try tag_box(&f, "timeline");
    const margin: titan.metrics.Point = .{ .x = 4, .y = list_box.y + list_box.height / 2 };

    // Scroll timeline to top, open tool group and output, then position output in mid-timeline.
    try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = -80 } } });
    _ = try f.frame();
    _ = try f.frame();
    var step: usize = 0;
    while (step < 40) : (step += 1) {
        const cur = try f.frame();
        var found_group = false;
        for (cur.commands) |cmd| {
            if (cmd.kind == .text and
                std.mem.startsWith(u8, cur.bytes(cmd.kind.text.text), "Show Work"))
            {
                found_group = true;
                break;
            }
        }
        if (found_group) break;
        try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = 3 } } });
        _ = try f.frame();
    }
    try open_group(&f);
    f.view.set_open(12, true);
    _ = try f.frame();
    _ = try f.frame();
    try scroll_to_output(&f, margin);
    try testing.expect(f.view.last_first > 0);
    const out_pt = (try tag_box(&f, "tool_output")).center();

    // 1. Output starts at bottom (back=0): wheel DOWN over output must chain to outer timeline.
    const top_before_down = (try tag_box(&f, "tool_output")).y;
    try f.renderer.push(.{ .wheel = .{ .position = out_pt, .delta = .{ .x = 0, .y = 2 } } });
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect((try tag_box(&f, "tool_output")).y < top_before_down);

    // 2. Wheel UP over output scrolls output up only; outer timeline stays fixed.
    const out_pt2 = (try tag_box(&f, "tool_output")).center();
    const first_fixed = f.view.last_first;
    try f.renderer.push(.{ .wheel = .{ .position = out_pt2, .delta = .{ .x = 0, .y = -3 } } });
    _ = try f.frame();
    const mid = try f.record();
    try testing.expectEqual(first_fixed, f.view.last_first);
    _ = try text_at(mid, "\"out_line_21\"");

    // 3. Scroll output to its top (out_line_01); outer timeline still stays fixed.
    try f.renderer.push(.{ .wheel = .{ .position = out_pt2, .delta = .{ .x = 0, .y = -20 } } });
    _ = try f.frame();
    const at_top = try f.record();
    try testing.expectEqual(first_fixed, f.view.last_first);
    _ = try text_at(at_top, "\"out_line_01\"");

    // 4. Output is now at top: wheel UP over output must chain to outer timeline.
    f.renderer.clock_ms += 300; // A pause ends the wheel gesture.
    const top_before_up = (try tag_box(&f, "tool_output")).y;
    try f.renderer.push(.{ .wheel = .{ .position = out_pt2, .delta = .{ .x = 0, .y = -2 } } });
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect((try tag_box(&f, "tool_output")).y > top_before_up);

    // 5. Wheel DOWN over output scrolls output down only; outer timeline stays fixed.
    const out_pt3 = (try tag_box(&f, "tool_output")).center();
    const first_after_up = f.view.last_first;
    f.renderer.clock_ms += 300; // A pause ends the wheel gesture.
    try f.renderer.push(.{ .wheel = .{ .position = out_pt3, .delta = .{ .x = 0, .y = 2 } } });
    _ = try f.frame();
    const after_down = try f.record();
    try testing.expectEqual(first_after_up, f.view.last_first);
    try testing.expect(std.mem.find(u8, after_down, "\"out_line_01\"") == null);
}

test "timeline vbar: outer scrollbar sits at pane right edge clear of content and output" {
    var out_lines: std.ArrayList(u8) = .empty;
    defer out_lines.deinit(gpa);
    for (1..31) |n| {
        if (n > 1) try out_lines.append(gpa, '\n');
        try out_lines.print(gpa, "line {d:0>2}: ", .{n});
        for (0..40) |_| try out_lines.appendSlice(gpa, "xy ");
    }
    for ([_][2]f32{ .{ 1280, 1 }, .{ 420, 1 }, .{ 1280, 2 } }) |cfg| {
        const width_px = cfg[0];
        const scale = cfg[1];
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        defer f.deinit();
        f.renderer.deinit();
        f.renderer = .init(
            gpa,
            .pixels(.{ .width = width_px * scale, .height = 460 * scale }, scale),
        );
        f.lines = 23;
        const arena = f.arena.allocator();
        var items: std.ArrayList(u8) = .empty;
        try items.print(
            arena,
            "{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"text(1)\"}}," ++
                "\"output\":{f},\"x-ymir/call_id\":\"c1\"}}}}",
            .{std.json.fmt(out_lines.items, .{})},
        );
        for (0..18) |m| {
            try items.print(
                arena,
                ",{{\"id\":\"m{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                    "\"data\":{{\"text\":\"msg {d}\"}}}}",
                .{ m, m },
            );
        }
        const json = try arena.print("{{\"snapshot_seq\":1," ++
            "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[{s}]}}", .{items.items});
        try f.load(json);
        _ = try f.frame();
        _ = try f.frame();
        const list_box = try tag_box(&f, "timeline");
        const margin: titan.metrics.Point = .{
            .x = 4 * scale,
            .y = list_box.y + list_box.height / 2,
        };
        try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = -80 } } });
        _ = try f.frame();
        _ = try f.frame();
        try open_group(&f);
        f.view.set_open(0, true);
        _ = try f.frame();
        _ = try f.frame();
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.frame();
        _ = try f.frame();

        const out_box = try tag_box(&f, "tool_output");
        const vbar_box = try tag_box(&f, "vbar_thumb");
        const out_vbar = try tag_box(&f, "output_vbar");
        const vbar_grab_left = vbar_box.x - 3 * scale;
        const pane_right = width_px * scale;

        // Outer timeline scrollbar sits at the pane right edge (not hugging the column).
        try testing.expect(vbar_box.x + vbar_box.width <= pane_right);
        try testing.expect(pane_right - (vbar_box.x + vbar_box.width) <= 4 * scale);
        try testing.expect(out_box.x + out_box.width <= vbar_grab_left);
        try testing.expect(out_vbar.x + out_vbar.width < vbar_grab_left);
        if (width_px >= 1200) {
            try testing.expect(vbar_grab_left > out_box.x + out_box.width + 100 * scale);
        }

        // Dragging the pane-edge scrollbar thumb moves the timeline.
        const before_drag = f.view.last_first;
        const start = vbar_box.center();
        const drag_to: titan.metrics.Point = .{ .x = start.x, .y = start.y + 120 * scale };
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = start,
        } });
        try f.renderer.push(.{ .motion = .{ .position = drag_to, .button = .left } });
        try f.renderer.push(.{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = drag_to,
        } });
        _ = try f.frame();
        _ = try f.frame();
        try testing.expect(f.view.last_first > before_drag);
    }
}

test "timeline scroll: Choices.exchange keeps script flags and folds across shift" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    f.lines = 24;
    const arena = f.arena.allocator();

    const make_turns = struct {
        fn build(alloc: std.mem.Allocator, from_turn: u32, to_turn: u32) ![]const u8 {
            var items: std.ArrayList(u8) = .empty;
            var out_lines: std.ArrayList(u8) = .empty;
            for (1..25) |n| {
                if (n > 1) try out_lines.append(alloc, '\n');
                try out_lines.print(alloc, "script out line {d:0>2}", .{n});
            }
            for (from_turn..to_turn + 1) |t| {
                if (items.items.len > 0) try items.append(alloc, ',');
                try items.print(
                    alloc,
                    "{{\"id\":\"u_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                        "\"data\":{{\"text\":\"Prompt for turn {d}\"}}}}" ++
                        ",{{\"id\":\"s_{d}\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                        "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"text({d})\"}}," ++
                        "\"output\":{f},\"x-ymir/call_id\":\"c_{d}\"}}}}" ++
                        ",{{\"id\":\"a_{d}\",\"kind\":\"agent_message\"," ++
                        "\"status\":\"completed\",\"data\":{{\"text\":\"Answer for turn {d}\"}}}}",
                    .{ t, t, t, t, std.json.fmt(out_lines.items, .{}), t, t, t },
                );
            }
            return alloc.print(
                "{{\"snapshot_seq\":1,\"session\":" ++
                    "{{\"id\":\"main\",\"status\":\"idle\",\"last_seq\":1}},\"items\":[{s}]}}",
                .{items.items},
            );
        }
    }.build;

    // Initial load: turns 1..3 (indices: turn1=0..2, turn2=3..5, turn3=6..8).
    try f.load(try make_turns(arena, 1, 3));
    _ = try f.frame();
    _ = try f.frame();

    // Finished turns 1..3 start folded; open turn 2's fold (head at row 5: a_2).
    try testing.expect(f.view.folds.items[5].head);
    try testing.expect(f.view.folds.items[4].hidden);
    f.view.toggle_turn_fold(5);
    _ = try f.frame();
    try testing.expect(!f.view.folds.items[4].hidden);
    try testing.expect(f.view.folds.items[7].hidden);

    // Expand script s_2 (row 4) and toggle script flags with no frame before exchange.
    f.view.set_open(4, true);
    f.view.output_full.set(4);
    f.view.calls_open.set(4);
    f.view.output_closed.set(4);
    const script_sets = .{ "calls_full", "code_closed", "code_full" };
    inline for (script_sets) |name| @field(f.view, name).set(4);

    // Exchange choices out (simulating switch away), reset live view, then restore.
    var saved: timeline_view.Choices = .{};
    defer saved.deinit(gpa);
    saved.exchange(&f.view);
    f.view.reset();
    saved.exchange(&f.view);
    f.view.restore_scroll_anchor();

    // Reload shifted `.auto` tail: turns 2..4 (turn 1 dropped, turn 4 added).
    // Now u_2=0, s_2=1, a_2=2 (relative turn 1); u_3=3, s_3=4, a_3=5 (relative turn 2).
    try f.load(try make_turns(arena, 2, 4));
    _ = try f.frame();
    _ = try f.frame();

    // Turn 2 stays open at relative turn 1; turn 3 (relative turn 2) stays folded.
    try testing.expect(f.view.turn_folds_open.isSet(1));
    try testing.expect(!f.view.turn_folds_open.isSet(2));
    try testing.expect(!f.view.folds.items[1].hidden);
    try testing.expect(f.view.folds.items[4].hidden);

    // Script s_2's expanded/show flags remapped to row 1 and cleared from stale row 4.
    try testing.expect(f.view.open.isSet(1));
    try testing.expect(f.view.output_full.isSet(1));
    try testing.expect(f.view.calls_open.isSet(1));
    try testing.expect(f.view.output_closed.isSet(1));
    try testing.expect(!f.view.open.isSet(4));
    try testing.expect(!f.view.output_full.isSet(4));
    try testing.expect(!f.view.calls_open.isSet(4));
    try testing.expect(!f.view.output_closed.isSet(4));
    inline for (script_sets) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(@field(f.view, name).isSet(1));
        try testing.expect(!@field(f.view, name).isSet(4));
    }

    // Prepending older turn 1 shifts turn 2 back to relative turn 2 and s_2 back to row 4.
    try f.load(try make_turns(arena, 1, 4));
    try f.view.prepend_rows(gpa, 3);
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(!f.view.turn_folds_open.isSet(1));
    try testing.expect(f.view.turn_folds_open.isSet(2));
    try testing.expect(!f.view.folds.items[4].hidden);
    try testing.expect(f.view.open.isSet(4));
    try testing.expect(f.view.output_full.isSet(4));
    try testing.expect(!f.view.open.isSet(1));
    inline for (script_sets) |name| {
        errdefer std.debug.print("{s}\n", .{name});
        try testing.expect(@field(f.view, name).isSet(4));
        try testing.expect(!@field(f.view, name).isSet(1));
    }
}

test "timeline scroll: mid-history anchor survives tail shift and evicts cleanly" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    defer f.deinit();
    f.lines = 18;
    const arena = f.arena.allocator();

    const make_msgs = struct {
        fn build(alloc: std.mem.Allocator, from_idx: u32, count: u32) ![]const u8 {
            var items: std.ArrayList(u8) = .empty;
            for (0..count) |k| {
                const n = from_idx + @as(u32, @intCast(k));
                if (k > 0) try items.append(alloc, ',');
                const kind = if (n % 2 == 0) "user_message" else "agent_message";
                try items.print(
                    alloc,
                    "{{\"id\":\"m_{d}\",\"kind\":\"{s}\",\"status\":\"completed\"," ++
                        "\"data\":{{\"text\":\"History item {d} with enough words to wrap " ++
                        "across multiple lines in the timeline viewport.\"}}}}",
                    .{ n, kind, n },
                );
            }
            return alloc.print(
                "{{\"snapshot_seq\":1,\"session\":" ++
                    "{{\"id\":\"main\",\"status\":\"idle\",\"last_seq\":1}},\"items\":[{s}]}}",
                .{items.items},
            );
        }
    }.build;

    try f.load(try make_msgs(arena, 0, 60));
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(!f.view.away);
    try testing.expect(f.view.scroll_anchor.follow_tail);

    // Scroll up into mid-history using wheel events.
    const box = try tag_box(&f, "timeline");
    try f.renderer.push(.{ .wheel = .{
        .position = box.center(),
        .delta = .{ .x = 0, .y = -35 },
    } });
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(f.view.away);
    try testing.expect(!f.view.scroll_anchor.follow_tail);
    try testing.expect(f.view.scroll_anchor.item_id != 0);

    const anchor_id = f.view.scroll_anchor.item_id;
    const anchor_offset = f.view.scroll_anchor.line_offset;
    const old_top_row = f.view.line_at(f.view.last_first).row;
    try testing.expect(old_top_row >= 15 and old_top_row <= 50);

    // Switch away (exchange Choices), then reload after `.auto` tail shifts by 10 items.
    var saved: timeline_view.Choices = .{};
    defer saved.deinit(gpa);
    saved.exchange(&f.view);
    f.view.reset();
    saved.exchange(&f.view);
    f.view.restore_scroll_anchor();

    try f.load(try make_msgs(arena, 10, 60));
    _ = try f.frame();
    _ = try f.frame();

    const new_top_row = f.view.line_at(f.view.last_first).row;
    try testing.expect(f.view.away);
    try testing.expect(!f.view.scroll_anchor.follow_tail);
    try testing.expectEqual(old_top_row - 10, new_top_row);
    try testing.expectEqual(anchor_id, f.view.scroll_anchor.item_id);
    try testing.expectEqual(anchor_offset, f.view.scroll_anchor.line_offset);

    // The anchored item is gone and no older page is left: show the oldest row, not the end.
    saved.exchange(&f.view);
    f.view.reset();
    saved.exchange(&f.view);
    f.view.restore_scroll_anchor();

    try f.load(try make_msgs(arena, old_top_row + 5, 60));
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(f.view.away);
    try testing.expect(!f.view.scroll_anchor.follow_tail);
    try testing.expectEqual(0, f.view.last_first);
}

test "timeline vbar: scrollbar clears messages, code blocks, and output across column widths" {
    const state = @import("../../../state/state.zig");
    var out_lines: std.ArrayList(u8) = .empty;
    defer out_lines.deinit(gpa);
    for (1..41) |n| {
        if (n > 1) try out_lines.append(gpa, '\n');
        try out_lines.print(gpa, "line {d:0>2}: ", .{n});
        for (0..50) |_| try out_lines.appendSlice(gpa, "xy ");
    }
    const Case = struct { width_px: f32, scale: f32, column: state.ChatWidth };
    const cases = [_]Case{
        .{ .width_px = 1280, .scale = 1, .column = .comfortable },
        .{ .width_px = 1280, .scale = 1, .column = .wide },
        .{ .width_px = 1280, .scale = 1, .column = .full },
        .{ .width_px = 1280, .scale = 2, .column = .full },
        .{ .width_px = 320, .scale = 1, .column = .full },
        .{ .width_px = 120, .scale = 1, .column = .full },
    };
    for (cases) |cfg| {
        const scale = cfg.scale;
        var f: MarkdownFrame = .{
            .ctx = try Context.create(gpa, .{}),
            .column_width = state.column_width(cfg.column),
            .lines = 23,
        };
        defer f.deinit();
        f.renderer.deinit();
        f.renderer = .init(
            gpa,
            .pixels(.{ .width = cfg.width_px * scale, .height = 460 * scale }, scale),
        );
        const arena = f.arena.allocator();
        var items: std.ArrayList(u8) = .empty;
        try items.print(
            arena,
            "{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"text(1)\"}}," ++
                "\"output\":{f},\"x-ymir/call_id\":\"c1\"}}}}",
            .{std.json.fmt(out_lines.items, .{})},
        );
        for (0..18) |m| {
            try items.print(
                arena,
                ",{{\"id\":\"m{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                    "\"data\":{{\"text\":\"message {d}: trailing text stays clear of " ++
                    "the scrollbar\"}}}}",
                .{ m, m },
            );
        }
        try items.print(
            arena,
            ",{{\"id\":\"a0\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Wide chat paragraph that wraps clear of the " ++
                "outer scrollbar across comfortable, wide, and full column " ++
                "settings.\\n\\n```zig\\n" ++
                "const very_long_identifier_for_code_fence_width_check = " ++
                "1234567890;\\n```\"}}}}",
            .{},
        );
        const json = try arena.print(
            "{{\"snapshot_seq\":1," ++
                "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
                "\"items\":[{s}]}}",
            .{items.items},
        );
        try f.load(json);
        _ = try f.frame();
        _ = try f.frame();

        const pane_right = cfg.width_px * scale;
        // 1. At the bottom (messages visible), chat scrollbar sits at pane right edge.
        {
            const list_box = try tag_box(&f, "timeline");
            const vbar_box = try tag_box(&f, "vbar_thumb");
            const vbar_grab_left = vbar_box.x - 3 * scale;
            try testing.expect(f.view.has_vbar);
            try testing.expect(vbar_box.x + vbar_box.width <= pane_right);
            try testing.expect(pane_right - (vbar_box.x + vbar_box.width) <= 4 * scale);
            try testing.expect(list_box.x + list_box.width <= vbar_grab_left);
            // Clip-aware check: every visible message and code-fence glyph stays clear of vbar.
            var clip_stack: [16]f32 = undefined;
            var clip_depth: usize = 0;
            var saw_text = false;
            for (f.ctx.commands.items) |cmd| {
                switch (cmd.kind) {
                    .scissor_start => {
                        if (clip_depth < clip_stack.len) {
                            const right = cmd.box.x + cmd.box.width;
                            clip_stack[clip_depth] = if (clip_depth > 0)
                                @min(clip_stack[clip_depth - 1], right)
                            else
                                right;
                            clip_depth += 1;
                        }
                    },
                    .scissor_end => clip_depth -|= 1,
                    .text => {
                        if (cmd.box.y < list_box.y or
                            cmd.box.y >= list_box.y + list_box.height) continue;
                        saw_text = true;
                        const visible_right = if (clip_depth > 0)
                            @min(cmd.box.x + cmd.box.width, clip_stack[clip_depth - 1])
                        else
                            cmd.box.x + cmd.box.width;
                        try testing.expect(visible_right <= vbar_grab_left);
                    },
                    else => {},
                }
            }
            try testing.expect(saw_text);
        }

        // 2. Scroll to top, open tool output, hover it, and verify disjoint scrollbars.
        const list_box = try tag_box(&f, "timeline");
        const margin: titan.metrics.Point = .{
            .x = 4 * scale,
            .y = list_box.y + list_box.height / 2,
        };
        try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = -500 } } });
        _ = try f.frame();
        const top_frame = try f.frame();
        // Click inside the visible clipped group/turn header even on narrow panes (120 px).
        for (top_frame.commands) |cmd| {
            if (cmd.kind == .text and
                std.mem.startsWith(u8, top_frame.bytes(cmd.kind.text.text), "Show"))
            {
                try click(&f, .{
                    .x = @min(cmd.box.center().x, list_box.x + list_box.width - 4 * scale),
                    .y = cmd.box.center().y,
                });
                break;
            }
        }
        f.view.set_open(0, true);
        _ = try f.frame();
        _ = try f.frame();
        var step: usize = 0;
        while (step < 40) : (step += 1) {
            if (f.ctx.find_tag("tool_output") != null) break;
            try f.renderer.push(.{
                .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = 2 } },
            });
            _ = try f.frame();
            _ = try f.frame();
        }
        try f.renderer.move_to(f.ctx, "tool_output");
        _ = try f.frame();
        _ = try f.frame();

        const out_box = try tag_box(&f, "tool_output");
        const vbar_box = try tag_box(&f, "vbar_thumb");
        const out_vbar = try tag_box(&f, "output_vbar");
        const vbar_grab_left = vbar_box.x - 3 * scale;

        try testing.expect(vbar_box.x + vbar_box.width <= pane_right);
        try testing.expect(pane_right - (vbar_box.x + vbar_box.width) <= 4 * scale);
        try testing.expect(out_box.x + out_box.width <= vbar_grab_left);
        try testing.expect(out_vbar.x + out_vbar.width < vbar_grab_left);
        try testing.expect(out_vbar.x >= out_box.x);
        try testing.expect(out_vbar.x + out_vbar.width <= out_box.x + out_box.width);

        // Scroll output vertically and horizontally; clipped text stays left of output_vbar.
        const out_center = out_box.center();
        try f.renderer.push(.{
            .wheel = .{ .position = out_center, .delta = .{ .x = 3, .y = -3 } },
        });
        _ = try f.frame();
        const scrolled_frame = try f.frame();

        const scrolled_out_box = try tag_box(&f, "tool_output");
        const scrolled_out_vbar = try tag_box(&f, "output_vbar");
        const scrolled_vbar_grab_left = (try tag_box(&f, "vbar_thumb")).x - 3 * scale;
        var clip_stack: [16]f32 = undefined;
        var clip_depth: usize = 0;
        var saw_out_text = false;
        for (scrolled_frame.commands) |cmd| {
            switch (cmd.kind) {
                .scissor_start => {
                    if (clip_depth < clip_stack.len) {
                        const right = cmd.box.x + cmd.box.width;
                        clip_stack[clip_depth] = if (clip_depth > 0)
                            @min(clip_stack[clip_depth - 1], right)
                        else
                            right;
                        clip_depth += 1;
                    }
                },
                .scissor_end => clip_depth -|= 1,
                .text => {
                    if (cmd.box.y < scrolled_out_box.y or
                        cmd.box.y >= scrolled_out_box.y + scrolled_out_box.height) continue;
                    const text_bytes = scrolled_frame.bytes(cmd.kind.text.text);
                    const visible_right = if (clip_depth > 0)
                        @min(cmd.box.x + cmd.box.width, clip_stack[clip_depth - 1])
                    else
                        cmd.box.x + cmd.box.width;
                    if (cfg.width_px >= 200 or
                        !std.mem.startsWith(u8, text_bytes, "Scroll to end"))
                    {
                        try testing.expect(visible_right <= scrolled_vbar_grab_left);
                    }
                    if (std.mem.find(u8, text_bytes, "xy") != null) {
                        saw_out_text = true;
                        try testing.expect(visible_right <= scrolled_out_vbar.x);
                    }
                },
                else => {},
            }
        }
        try testing.expect(saw_out_text);
    }
}

test "timeline vbar: has_vbar flip settles without oscillation and syncs across width changes" {
    const state = @import("../../../state/state.zig");
    var f: MarkdownFrame = .{
        .ctx = try Context.create(gpa, .{}),
        .column_width = state.column_width(.full),
        .lines = 20,
    };
    defer f.deinit();
    f.renderer.deinit();
    // 120 px width has inset = 15 < vbar_gutter = 16, so flipping has_vbar changes list_width.
    f.renderer = .init(gpa, .pixels(.{ .width = 120, .height = 400 }, 1));
    const arena = f.arena.allocator();

    // Short chat: no scrollbar, list_width = 120 - 2 * 15 = 90.
    try f.load(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},
        \\"items":[{"id":"m0","kind":"user_message","status":"completed","data":{"text":"hi"}}]}
    );
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(!f.view.has_vbar);
    try testing.expect(f.ctx.find_tag("vbar_thumb") == null);
    try testing.expectEqual(@as(f32, 90), (try tag_box(&f, "timeline")).width);

    // Tall chat: has_vbar flips to true, list_width narrows to 120 - 2 * 16 = 88 and stays stable.
    var items: std.ArrayList(u8) = .empty;
    for (0..30) |m| {
        if (m > 0) try items.append(arena, ',');
        try items.print(
            arena,
            "{{\"id\":\"m{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"row {d}: overflow the narrow timeline\"}}}}",
            .{ m, m },
        );
    }
    const tall_json = try arena.print(
        "{{\"snapshot_seq\":2,\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":2}}," ++
            "\"items\":[{s}]}}",
        .{items.items},
    );
    try f.load(tall_json);
    _ = try f.frame();
    _ = try f.frame();
    const settled_box = try tag_box(&f, "timeline");
    const settled_vbar = try tag_box(&f, "vbar_thumb");
    try testing.expect(f.view.has_vbar);
    try testing.expect(!f.view.vbar_redo_pending);
    try testing.expectEqual(@as(f32, 88), settled_box.width);
    try testing.expect(settled_box.x + settled_box.width <= settled_vbar.x - 3);

    // Subsequent frames do not oscillate list width or has_vbar.
    for (0..4) |_| {
        _ = try f.frame();
        try testing.expect(f.view.has_vbar);
        try testing.expect(!f.view.vbar_redo_pending);
        try testing.expectEqual(@as(f32, 88), (try tag_box(&f, "timeline")).width);
    }

    // Resizing wider and switching column widths keeps scrollbar synced and clear of content.
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1280, .height = 300 }, 1));
    f.lines = 15;
    for ([_]state.ChatWidth{ .comfortable, .wide, .full, .comfortable }) |cw| {
        f.column_width = state.column_width(cw);
        _ = try f.frame();
        _ = try f.frame();
        const box = try tag_box(&f, "timeline");
        const vbar = try tag_box(&f, "vbar_thumb");
        try testing.expect(f.view.has_vbar);
        try testing.expect(!f.view.vbar_redo_pending);
        try testing.expect(box.x + box.width <= vbar.x - 3);
        try testing.expect(1280 - (vbar.x + vbar.width) <= 4);
    }
}

test "timeline vbar: output_vbar stays clear on resize, partial top clip, and independent drags" {
    const state = @import("../../../state/state.zig");
    var out_lines: std.ArrayList(u8) = .empty;
    defer out_lines.deinit(gpa);
    for (1..41) |n| {
        if (n > 1) try out_lines.append(gpa, '\n');
        try out_lines.print(gpa, "line {d:0>2}: ", .{n});
        for (0..80) |_| try out_lines.appendSlice(gpa, "mn ");
    }

    var f: MarkdownFrame = .{
        .ctx = try Context.create(gpa, .{}),
        .column_width = state.column_width(.comfortable),
        .lines = 23,
    };
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1280, .height = 460 }, 1));

    const arena = f.arena.allocator();
    var items: std.ArrayList(u8) = .empty;
    try items.print(
        arena,
        "{{\"id\":\"t\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"text(1)\"}}," ++
            "\"output\":{f},\"x-ymir/call_id\":\"c1\"}}}}",
        .{std.json.fmt(out_lines.items, .{})},
    );
    for (0..18) |m| {
        try items.print(
            arena,
            ",{{\"id\":\"m{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"after {d}\"}}}}",
            .{ m, m },
        );
    }
    const json = try arena.print(
        "{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[{s}]}}",
        .{items.items},
    );
    try f.load(json);
    _ = try f.frame();
    _ = try f.frame();

    const list_box = try tag_box(&f, "timeline");
    const margin: titan.metrics.Point = .{ .x = 4, .y = list_box.y + list_box.height / 2 };
    try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = -500 } } });
    _ = try f.frame();
    _ = try f.frame();
    try open_group(&f);
    f.view.set_open(0, true);
    unwrap_output(&f, 0);
    _ = try f.frame();
    _ = try f.frame();
    try scroll_to_output(&f, margin);
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.frame();

    // 1. Single-frame widen (comfortable -> full) and shrink (full -> comfortable) keep
    // output_vbar inside the new card bounds, clear of text, and clear of the chat vbar.
    for ([_]state.ChatWidth{ .full, .comfortable }) |next_col| {
        f.column_width = state.column_width(next_col);
        const resized = try f.frame();
        const out_box = try tag_box(&f, "tool_output");
        const out_vbar = try tag_box(&f, "output_vbar");
        const vbar_box = try tag_box(&f, "vbar_thumb");
        const vbar_grab_left = vbar_box.x - 3;

        try testing.expect(out_box.x + out_box.width <= vbar_grab_left);
        try testing.expect(out_vbar.x >= out_box.x);
        try testing.expect(out_vbar.x + out_vbar.width <= out_box.x + out_box.width);
        try testing.expect(out_vbar.x + out_vbar.width < vbar_grab_left);
        try testing.expect(out_vbar.y >= out_box.y);
        try testing.expect(out_vbar.y + out_vbar.height <= out_box.y + out_box.height);

        var clip_stack: [16]f32 = undefined;
        var clip_depth: usize = 0;
        var saw_out_text = false;
        for (resized.commands) |cmd| {
            switch (cmd.kind) {
                .scissor_start => {
                    if (clip_depth < clip_stack.len) {
                        const right = cmd.box.x + cmd.box.width;
                        clip_stack[clip_depth] = if (clip_depth > 0)
                            @min(clip_stack[clip_depth - 1], right)
                        else
                            right;
                        clip_depth += 1;
                    }
                },
                .scissor_end => clip_depth -|= 1,
                .text => {
                    if (cmd.box.y < out_box.y or
                        cmd.box.y >= out_box.y + out_box.height) continue;
                    const bytes = resized.bytes(cmd.kind.text.text);
                    if (std.mem.find(u8, bytes, "mn") == null) continue;
                    saw_out_text = true;
                    const visible_right = if (clip_depth > 0)
                        @min(cmd.box.x + cmd.box.width, clip_stack[clip_depth - 1])
                    else
                        cmd.box.x + cmd.box.width;
                    try testing.expect(visible_right < out_vbar.x);
                },
                else => {},
            }
        }
        try testing.expect(saw_out_text);
    }

    // 2. Independent drags: dragging output_vbar scrolls only tool output; dragging vbar_thumb
    // scrolls only the chat timeline.
    _ = try f.frame();
    const settled_out = try tag_box(&f, "tool_output");
    try f.renderer.move_to(f.ctx, "tool_output");
    _ = try f.frame();
    const out_thumb = (try tag_box(&f, "output_vbar")).center();
    const timeline_before_out_drag = f.view.last_first;
    const out_back_before = f.view.output_scrolls.get(0).?.back;
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = out_thumb,
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = out_thumb.x, .y = settled_out.y },
        .button = .left,
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = out_thumb.x, .y = settled_out.y },
    } });
    _ = try f.frame();
    const out_back_after = f.view.output_scrolls.get(0).?.back;
    try testing.expect(out_back_after > out_back_before);
    try testing.expectEqual(timeline_before_out_drag, f.view.last_first);

    const vbar_thumb = (try tag_box(&f, "vbar_thumb")).center();
    const timeline_before_vbar_drag = f.view.last_first;
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = vbar_thumb,
    } });
    _ = try f.frame();
    try testing.expect(f.ctx.capture != .none);
    try f.renderer.push(.{ .motion = .{
        .position = .{ .x = vbar_thumb.x, .y = vbar_thumb.y + 80 },
        .button = .left,
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = .{ .x = vbar_thumb.x, .y = vbar_thumb.y + 80 },
    } });
    _ = try f.frame();
    try testing.expect(f.ctx.capture == .none);
    try testing.expect(f.view.last_first > timeline_before_vbar_drag);
    try testing.expectEqual(out_back_after, f.view.output_scrolls.get(0).?.back);

    // 3. Partial top clip: wheeling past the bottom of tool_output chains to the timeline
    // while keeping the pointer over the card; output_vbar stays visible on that very frame,
    // fits inside the shrunken card height, and clears the chat vbar; the title is out of view.
    try f.renderer.push(.{ .wheel = .{ .position = margin, .delta = .{ .x = 0, .y = -500 } } });
    _ = try f.frame();
    _ = try f.frame();
    try scroll_to_output(&f, margin);
    const full_out = try tag_box(&f, "tool_output");
    // Near the top edge: the card moves up under the pointer, which stays over the output.
    const over_out: titan.Point = .{ .x = full_out.center().x, .y = full_out.y + 4 };
    try f.renderer.push(.{ .motion = .{ .position = over_out } });
    _ = try f.frame();
    // Scroll output back to its bottom boundary so the next downward wheel chains to timeline.
    try f.renderer.push(.{ .wheel = .{
        .position = over_out,
        .delta = .{ .x = 0, .y = 100 },
    } });
    _ = try f.frame();
    try testing.expectEqual(@as(u32, 0), f.view.output_scrolls.get(0).?.back);
    // Single frame after chaining down onto the timeline: top of tool_output clips offscreen.
    f.renderer.clock_ms += 300; // A pause ends the wheel gesture.
    try f.renderer.push(.{ .wheel = .{
        .position = over_out,
        .delta = .{ .x = 0, .y = 10 },
    } });
    _ = try f.frame();
    const clipped_out = try tag_box(&f, "tool_output");
    try testing.expect(clipped_out.height < full_out.height);
    const clipped_out_vbar = try tag_box(&f, "output_vbar");
    const clipped_vbar = try tag_box(&f, "vbar_thumb");
    try testing.expect(clipped_out_vbar.y >= clipped_out.y);
    try testing.expect(clipped_out_vbar.y + clipped_out_vbar.height <=
        clipped_out.y + clipped_out.height);
    try testing.expect(f.ctx.find_tag("output_wrap") == null);
    try testing.expect(clipped_out_vbar.x + clipped_out_vbar.width < clipped_vbar.x - 3);
}

test "timeline_view: P2 idle settle warms 2 viewport heights below and above before distant rows" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const rows_total: u32 = 600;
    try load_big(&timeline, arena, rows_total);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 900, .height = 1000 }, 1));
    defer t.deinit();
    var laid_out_total: u64 = 0;
    const probe: ResizeProbe = .{
        .view = &view,
        .timeline = &timeline,
        .lines = 50,
        .laid_out_total = &laid_out_total,
    };

    // Initial layout at wide width, then anchor near the middle (row 300).
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = 300;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = null;
    view.away = true;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    const anchor_row = view.line_at(view.last_first).row;
    try testing.expect(anchor_row >= 260 and anchor_row <= 320);

    // Resize: visible rows + overscan are laid out; distant rows near 0 remain stale.
    t.frame_metrics.size.width = 480;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    const cur_gen = view.width_gen;
    try testing.expect(view.has_stale_width());
    try testing.expect(view.rows.items[0].width_gen != cur_gen);
    try testing.expect(view.rows.items[rows_total - 1].width_gen != cur_gen);

    // Find the first stale row below the overscan and the first stale row above the overscan.
    var first_stale_below: ?u32 = null;
    for (anchor_row + 1..rows_total) |r| {
        if (view.rows.items[r].width_gen != cur_gen) {
            first_stale_below = @intCast(r);
            break;
        }
    }
    var first_stale_above: ?u32 = null;
    var up: u32 = anchor_row;
    while (up > 0) {
        up -= 1;
        if (view.rows.items[up].width_gen != cur_gen) {
            first_stale_above = up;
            break;
        }
    }
    const below_row = first_stale_below orelse return error.ExpectedStaleBelow;
    const above_row = first_stale_above orelse return error.ExpectedStaleAbove;

    // First idle settle frame prioritizes rows immediately below the viewport (`TL_WARM_VIEWS`).
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expectEqual(cur_gen, view.rows.items[below_row].width_gen);
    try testing.expect(view.rows.items[0].width_gen != cur_gen);

    // A few more idle frames finish the below warm band and warm immediately above the viewport
    // BEFORE sweeping distant row 0.
    var above_warmed_before_zero = false;
    for (0..10) |_| {
        _ = try titan.renderer.run_frame(ctx, &t, probe);
        if (view.rows.items[above_row].width_gen == cur_gen) {
            above_warmed_before_zero = view.rows.items[0].width_gen != cur_gen;
            break;
        }
    }
    try testing.expect(above_warmed_before_zero);

    // Continuing idle frames eventually settles all remaining distant rows.
    for (0..80) |_| {
        if (!view.has_stale_width()) break;
        _ = try titan.renderer.run_frame(ctx, &t, probe);
    }
    try testing.expect(!view.has_stale_width());
    try testing.expectEqual(cur_gen, view.rows.items[0].width_gen);
    try testing.expectEqual(cur_gen, view.rows.items[rows_total - 1].width_gen);
}

test "timeline_view: P2 cache eviction preserves on-screen markdown grids and script displays" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1) Markdown table grids: exceed GRIDS_CACHE_MAX and confirm on-screen table survives eviction
    //    while evicted distant tables still render cleanly when scrolled back into view.
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const table_rows: u32 = timeline_view.GRIDS_CACHE_MAX + 40;
    var json_buf: std.Io.Writer.Allocating = .init(arena);
    try json_buf.writer.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
    );
    for (0..table_rows) |i| {
        if (i > 0) try json_buf.writer.writeByte(',');
        try json_buf.writer.print(
            "{{\"id\":\"t{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Row {d}\\n\\n| ColA | ColB |\\n|---|---|\\n" ++
                "| alpha{d} | beta{d} |\"}}}}",
            .{ i, i, i, i },
        );
    }
    try json_buf.writer.writeAll("]}");
    const snap_opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const table_snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        json_buf.written(),
        snap_opts,
    );
    try timeline.load(arena, table_snap);

    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 400 }, 1));
    defer t.deinit();
    var laid_out_total: u64 = 0;
    const probe: ResizeProbe = .{
        .view = &view,
        .timeline = &timeline,
        .lines = 20,
        .laid_out_total = &laid_out_total,
    };

    // Initial layout builds all rows; grids map stays strictly bounded by GRIDS_CACHE_MAX.
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(view.grids.count() <= timeline_view.GRIDS_CACHE_MAX);
    try testing.expect(view.grids.count() >= timeline_view.GRIDS_CACHE_MAX / 2);

    // Scroll back to row 0 (whose grid was evicted during the initial 552-table build):
    // draw_grid rebuilds it on demand and touches it on screen.
    view.cursor = 0;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    try testing.expect(std.mem.find(u8, t.recorded(), "alpha0") != null);
    var row0_key: ?usize = null;
    {
        var it = view.grids.keyIterator();
        while (it.next()) |k| {
            if (k.row == 0) {
                row0_key = k.start;
                break;
            }
        }
    }
    try testing.expect(row0_key != null);

    // Keep row 0 on screen across a resize and idle settle sweep across all 552 rows:
    // row 0's grid stays warm and is never wiped during eviction.
    view.cursor = null;
    view.away = true;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    t.frame_metrics.size.width = 520;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    for (0..80) |_| {
        if (!view.has_stale_width()) break;
        _ = try titan.renderer.run_frame(ctx, &t, probe);
    }
    try testing.expect(!view.has_stale_width());
    try testing.expect(view.grids.count() <= timeline_view.GRIDS_CACHE_MAX);
    var row0_survived = false;
    {
        var it = view.grids.keyIterator();
        while (it.next()) |k| {
            if (k.row == 0) {
                row0_survived = true;
                break;
            }
        }
    }
    try testing.expect(row0_survived);

    // 2) Script display cache (`lua_displays`): evicts older half rather than wiping all entries.
    var script_tl: Timeline = .init(gpa);
    defer script_tl.deinit();
    const script_rows: u32 = timeline_view.LUA_DISPLAYS_MAX + 12;
    var sbuf: std.Io.Writer.Allocating = .init(arena);
    try sbuf.writer.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
    );
    for (0..script_rows) |i| {
        if (i > 0) try sbuf.writer.writeByte(',');
        try sbuf.writer.print(
            "{{\"id\":\"c{d}\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"codemode\",\"args\":{{\"code\":\"x=1\"}}," ++
                "\"output\":\"done\"}}}}",
            .{i},
        );
    }
    try sbuf.writer.writeAll("]}");
    const script_snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        sbuf.written(),
        snap_opts,
    );
    try script_tl.load(arena, script_snap);

    var sview: timeline_view.View = .{};
    defer sview.deinit(gpa);
    for (0..script_rows) |i| sview.set_open(@intCast(i), true);
    const sprobe: ResizeProbe = .{
        .view = &sview,
        .timeline = &script_tl,
        .lines = 20,
        .laid_out_total = &laid_out_total,
    };
    _ = try titan.renderer.run_frame(ctx, &t, sprobe);
    // Older half was evicted instead of wiping the whole cache to a tiny remainder.
    try testing.expect(sview.lua_displays.count() <= timeline_view.LUA_DISPLAYS_MAX);
    try testing.expect(sview.lua_displays.count() >= timeline_view.LUA_DISPLAYS_MAX / 2);
    // The newest (on-screen tail) script row survived eviction.
    try testing.expect(sview.lua_displays.contains(script_rows - 1));
    // The oldest entry (row 0) was evicted.
    try testing.expect(!sview.lua_displays.contains(0));
}

const TimedTesting = struct {
    inner: Testing,
    clock_ns: u64 = 0,
    step_ns: u64 = 0,

    pub fn metrics(t: *TimedTesting) titan.Metrics {
        return t.inner.metrics();
    }
    pub fn measure_text(
        t: *TimedTesting,
        role: titan.metrics.TextRole,
        text: []const u8,
    ) titan.metrics.Size {
        t.clock_ns += t.step_ns;
        return t.inner.measure_text(role, text);
    }
    pub fn now_ns(t: *const TimedTesting) u64 {
        return t.clock_ns;
    }
    pub fn begin_frame(t: *TimedTesting) error{}!void {
        return t.inner.begin_frame();
    }
    const EndError = error{
        OutOfMemory,
        WriteFailed,
        DuplicateId,
        NestedSettingsRow,
        UnnamedToggle,
    };
    pub fn end_frame(t: *TimedTesting, built_frame: *const titan.Frame) EndError!void {
        return t.inner.end_frame(built_frame);
    }
    pub fn events(t: *TimedTesting) *const titan.EventList {
        return t.inner.events();
    }
    pub fn wait(
        t: *TimedTesting,
        handles: []const std.posix.fd_t,
        timeout_ms: ?u32,
    ) error{}!titan.renderer.Wake {
        return t.inner.wait(handles, timeout_ms);
    }
    pub fn clipboard_set(t: *TimedTesting, bytes: []const u8) titan.CopyError!void {
        try t.inner.clipboard_set(bytes);
    }
    pub fn title_set(t: *TimedTesting, title: []const u8) void {
        t.inner.title_set(title);
    }
};

test "timeline_view: P3 offscreen settle respects 4ms budget while visible rows render" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const rows_total: u32 = 120;
    try load_big(&timeline, arena, rows_total);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: TimedTesting = .{
        .inner = .init(gpa, .pixels(.{ .width = 900, .height = 400 }, 1)),
    };
    defer t.inner.deinit();
    var laid_out_total: u64 = 0;
    const probe: ResizeProbe = .{
        .view = &view,
        .timeline = &timeline,
        .lines = 20,
        .laid_out_total = &laid_out_total,
    };

    // Initial layout with 0 clock cost, then anchor at middle row 60.
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = 60;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    view.cursor = null;
    view.away = true;
    _ = try titan.renderer.run_frame(ctx, &t, probe);
    const anchor_row = view.line_at(view.last_first).row;

    // Enable simulated shaping cost: 1.2 ms per measure call so visible viewport exceeds 4 ms.
    t.step_ns = 1_200_000;
    laid_out_total = 0;
    t.inner.frame_metrics.size.width = 480;
    const resize_frame = try titan.renderer.run_frame(ctx, &t, probe);
    const cur_gen = view.width_gen;

    // Every visible row rendered at the new width_gen despite exceeding the 4ms budget,
    // while offscreen overscan rows stopped once the 4ms budget elapsed.
    try testing.expectEqual(cur_gen, view.rows.items[anchor_row].width_gen);
    try testing.expect(view.stats.rows_drawn > 0);
    try testing.expect(laid_out_total <= @as(u64, view.stats.rows_drawn) + 2);
    try testing.expect(view.has_stale_width());
    try testing.expect(resize_frame.refresh != null);

    // Subsequent idle frames respect the 4ms budget and settle incrementally until done.
    // With 1.2 ms per measure call (~2-4 measure calls per row), each idle frame settles only
    // 1-2 offscreen rows instead of the whole timeline or full 16-row batch.
    var idle_frames: u32 = 0;
    var max_idle_laid: u64 = 0;
    for (0..300) |_| {
        if (!view.has_stale_width()) break;
        laid_out_total = 0;
        const f = try titan.renderer.run_frame(ctx, &t, probe);
        idle_frames += 1;
        max_idle_laid = @max(max_idle_laid, laid_out_total);
        try testing.expect(laid_out_total <= 4);
        if (view.has_stale_width()) {
            try testing.expect(f.refresh != null);
        }
    }
    try testing.expect(!view.has_stale_width());
    try testing.expect(idle_frames >= 20);
    try testing.expect(max_idle_laid <= 4);
    try testing.expectEqual(cur_gen, view.rows.items[0].width_gen);
    try testing.expectEqual(cur_gen, view.rows.items[rows_total - 1].width_gen);
}

test "timeline_view: clicking Show Work opens running group below quote or truncated user bubble" {
    const patch = "@@ -1,3 +1,12 @@\\n line 1\\n-old line\\n+new 1\\n+new 2\\n+new 3\\n" ++
        "+new 4\\n+new 5\\n+new 6\\n+new 7\\n+new 8\\n+new 9\\n+new 10\\n";
    // Case 1: user bubble with a multi-line quote collapses quote lines into one cite chip.
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
        defer f.deinit();
        const json =
            "{\"snapshot_seq\":1," ++
            "\"session\":{\"id\":\"s\",\"status\":\"running\",\"last_seq\":1}," ++
            "\"items\":[" ++
            "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"> quoted line one\\n> quoted line two\\n> quoted line three\\n" ++
            "> quoted line four\\n\\nPlease inspect this change.\"}}," ++
            "{\"id\":\"e1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"ui/app/mention.zig\"}," ++
            "\"result\":{\"patch\":\"" ++ patch ++ "\"}}}," ++
            "{\"id\":\"r1\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
            "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"ui/app/mention.zig\"}}}" ++
            "]}";
        try f.load(json);
        const before = try f.frame();
        const pt = try label_center(&before, "Show Work · 1 tool · 1 running");
        try click(&f, pt);
        const after = try f.record();
        try testing.expect(std.mem.find(u8, after, "Hide Work · 1 tool · 1 running") != null);
    }
    // Case 2: long user bubble scrolled mid-bubble at top of viewport with diff + running.
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 16 };
        defer f.deinit();
        f.renderer.frame_metrics = .pixels(.{ .width = 800, .height = 360 }, 1);
        const json =
            "{\"snapshot_seq\":1," ++
            "\"session\":{\"id\":\"s\",\"status\":\"running\",\"last_seq\":1}," ++
            "\"items\":[" ++
            "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"L1\\nL2\\nL3\\nL4\\nL5\\nL6\\nL7\\nL8\\nL9\\nL10\\n" ++
            "L11\\nL12\\nL13\\nL14\\nL15\\nL16\\nL17\\nL18\\nL19\\nL20\"}}," ++
            "{\"id\":\"e1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{\"tool\":\"edit\",\"args\":{\"path\":\"ui/app/mention.zig\"}," ++
            "\"result\":{\"patch\":\"" ++ patch ++ "\"}}}," ++
            "{\"id\":\"r1\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
            "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"ui/app/mention.zig\"}}}" ++
            "]}";
        try f.load(json);
        const before = try f.frame();
        const pt = try label_center(&before, "Show Work · 1 tool · 1 running");
        try click(&f, pt);
        const after = try f.record();
        try testing.expect(std.mem.find(u8, after, "Hide Work · 1 tool · 1 running") != null);
    }
}

test "timeline_view: folded user bubble with quote past cutoff fits at bottom" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 16 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 800, .height = 360 }, 1);
    const json =
        "{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[" ++
        "{\"id\":\"a0\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Earlier reply line 1\\n\\nEarlier reply line 2\\n\\n" ++
        "Earlier reply line 3\\n\\nEarlier reply line 4\"}}," ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"P01\\nP02\\nP03\\nP04\\nP05\\nP06\\nP07\\nP08\\nP09\\nP10\\n" ++
        "P11\\nP12\\nP13\\nP14\\nP15\\nP16\\nP17\\nP18\\nP19\\nP20\\n" ++
        "> quoted text past the fold cutoff\\n\\nP21\\nP22\"}}" ++
        "]}";
    try f.load(json);
    _ = try f.frame();
    _ = try f.frame();

    const vp = f.ctx.box_of(f.view.last_list) orelse return error.NoViewport;
    const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;
    const fold_id = f.ctx.find_tag("user_fold_bar") orelse return error.NoFoldBar;
    const fold_box = f.ctx.box_of(fold_id) orelse return error.NoFoldBar;
    const more_id = f.ctx.find_tag("user_show_more") orelse return error.NoShowMore;
    const more_box = f.ctx.box_of(more_id) orelse return error.NoShowMore;

    try testing.expect(f.view.last_first > 0);
    try testing.expect(f.ctx.find_tag("cite_chip") != null);
    try testing.expect(bubble_box.y + bubble_box.height <= fold_box.y + 0.5);
    try testing.expect(fold_box.y + fold_box.height <= vp.y + vp.height + 0.5);
    try testing.expect(more_box.y + more_box.height <= vp.y + vp.height + 0.5);
}

test "timeline_view: multi-line quote user bubble matches band height" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 14 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 800, .height = 320 }, 1);
    const json =
        "{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[" ++
        "{\"id\":\"a0\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"A1\\n\\nA2\\n\\nA3\\n\\nA4\\n\\nA5\\n\\nA6\\n\\nA7\\n\\nA8\"}}," ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"> q1\\n> q2\\n> q3\\n> q4\\n> q5\\n\\n" ++
        "reply line 1\\nreply line 2\"}}" ++
        "]}";
    try f.load(json);
    _ = try f.frame();
    _ = try f.frame();

    const vp = f.ctx.box_of(f.view.last_list) orelse return error.NoViewport;
    const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;
    const chip_id = f.ctx.find_tag("cite_chip") orelse return error.NoCiteChip;
    const chip_box = f.ctx.box_of(chip_id) orelse return error.NoCiteChip;

    const chat = f.ctx.metrics.chat;
    const border: f32 = @floatFromInt(f.ctx.metrics.border(.thin));
    const edge = @max(border, chat.bubble_inner);
    // 1 cite_chip + 2 prose lines inside bubble padding.
    const expected_bubble_h = 2 * edge + 3 * chat.body_line;
    try testing.expectApproxEqAbs(expected_bubble_h, bubble_box.height, 1.0);
    try testing.expect(chip_box.y >= bubble_box.y and
        chip_box.y + chip_box.height <= bubble_box.y + bubble_box.height + 0.5);
    // Bubble sits above its action_line + footer, flush to the bottom with no blank gap or clip.
    const below_bubble = (vp.y + vp.height) - (bubble_box.y + bubble_box.height);
    const expected_below = chat.action_line + chat.footer;
    try testing.expectApproxEqAbs(expected_below, below_bubble, 1.5);
}

test "timeline_view: mid-bubble scroll with quote hides cite_chip and fits bottom" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 5 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 800, .height = 140 }, 1);
    const json =
        "{\"snapshot_seq\":1," ++
        "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"items\":[" ++
        "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"> quoted text\\n\\nL1\\nL2\\nL3\\nL4\\nL5\"}}" ++
        "]}";
    try f.load(json);
    _ = try f.frame();
    _ = try f.frame();

    const vp = f.ctx.box_of(f.view.last_list) orelse return error.NoViewport;
    const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
    const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;

    // Scrolled to bottom: top of viewport lands mid-bubble (!first).
    try testing.expect(f.view.last_first > 0);
    try testing.expect(!f.view.line_at(f.view.last_first).first);
    // cite_chip must not be re-emitted when scrolled partway into the bubble.
    try testing.expectEqual(null, f.ctx.find_tag("cite_chip"));
    // Bottom of bubble + footer fits strictly inside viewport with zero clipping.
    const chat = f.ctx.metrics.chat;
    const below_bubble = (vp.y + vp.height) - (bubble_box.y + bubble_box.height);
    try testing.expectApproxEqAbs(chat.action_line + chat.footer, below_bubble, 1.5);
}

test "tool output: evicted ToolOuts cache re-prepares cleanly on history scroll" {
    const output = "path: a.zig\n1\talpha line\n2\tbeta line\n3\tgamma line\n";
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(gpa);
    try fields.print(gpa, "\"args\":{{\"command\":\"cat a.zig\"}},\"output\":{f}", .{
        std.json.fmt(output, .{}),
    });
    var f = try MarkdownFrame.init_tool("bash", fields.items, "completed");
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 600 }, 1));
    f.lines = 40;
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.record();

    // Simulate scrolling through > TOOL_OUT_CACHE_MAX later tool rows evicting row 0.
    f.view.tool_outs.clear(gpa);
    try testing.expect(f.view.tool_outs.find(0) == null);

    // Drawing row 0 again must re-prepare plain text so cached offsets never slice raw tabs/\n.
    const after = try f.record();
    try testing.expect(f.view.tool_outs.find(0) != null);
    _ = try text_at(after, "\"1    alpha line\"");
    _ = try text_at(after, "\"2    beta line\"");
    _ = try text_at(after, "\"3    gamma line\"");
    try testing.expect(std.mem.find(u8, after, "\\n") == null);
}

test "continuous pixel scrolling: tool output and sideways scroll in pixels vs cells" {
    // Build a tall tool output (30 lines) with long lines for vertical and horizontal scroll.
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    for (0..30) |i| {
        try out_buf.print(
            gpa,
            "line {d:0>2}: " ++
                "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789\n",
            .{i},
        );
    }
    var fields: std.ArrayList(u8) = .empty;
    defer fields.deinit(gpa);
    try fields.print(gpa, "\"args\":{{\"command\":\"cat tall.txt\"}},\"output\":{f}", .{
        std.json.fmt(out_buf.items, .{}),
    });

    // 1. Pixel mode: fractional vertical wheel over tall tool output updates continuous back_px
    // immediately and snaps rendered sub-line offset cleanly at DPI density 2.
    {
        var f = try MarkdownFrame.init_tool("bash", fields.items, "completed");
        defer f.deinit();
        f.renderer.deinit();
        var pm: titan.Metrics = .pixels(.{ .width = 640, .height = 600 }, 1);
        pm.density = 2;
        f.renderer = .init(gpa, pm);
        f.lines = 40;
        try open_group(&f);
        f.view.set_open(0, true);
        _ = try f.frame();
        _ = try f.frame();

        const before_scroll = f.view.output_scrolls.get(0) orelse return error.MissingOutputScroll;
        try testing.expect(before_scroll.hidden > 0);
        try testing.expectEqual(@as(f32, 0), before_scroll.back_px);

        const out_box = try tag_box(&f, "tool_output");
        try f.renderer.push(.{ .wheel = .{
            .position = out_box.center(),
            .delta = .{ .x = 0, .y = -0.25 },
        } });
        _ = try f.frame();
        const after_scroll = f.view.output_scrolls.get(0) orelse return error.MissingOutputScroll;
        try testing.expect(after_scroll.back_px > 0);
        try testing.expectEqual(@as(u32, 1), after_scroll.back);
        const pitch = after_scroll.pitch;
        try testing.expect(pitch > 0);
        try testing.expectApproxEqAbs(0.25 * pitch, after_scroll.back_px, 0.01);

        // Fractional sideways wheel over a shifted cursor row moves shift_px smoothly without
        // waiting for a full discrete column.
        f.view.cursor = 0;
        f.view.shift = 0;
        f.view.shift_px = 0;
        _ = try f.frame();
        const list_box = try tag_box(&f, "timeline");
        // Send sideways wheel away from the output card's own hbar (top of timeline).
        try f.renderer.push(.{ .wheel = .{
            .position = .{ .x = list_box.x + 2, .y = list_box.y + 2 },
            .delta = .{ .x = 0.05, .y = 0 },
        } });
        _ = try f.frame();
        try testing.expect(f.view.shift_px > 0);
        try testing.expect(f.view.shift_column_px > 0);
        try testing.expect(f.view.shift_px < 8 * f.view.shift_column_px);
    }

    // 2. Cell mode (TUI): discrete row stepping is preserved via wheel_rows accumulation.
    {
        var timeline: Timeline = .init(gpa);
        defer timeline.deinit();
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var snap_buf: std.ArrayList(u8) = .empty;
        defer snap_buf.deinit(gpa);
        try snap_buf.print(
            gpa,
            "{{\"snapshot_seq\":1," ++
                "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
                "\"items\":[{{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
                "\"data\":{{\"tool\":\"bash\",{s}}}}}]}}",
            .{fields.items},
        );
        const snap = try std.json.parseFromSliceLeaky(
            wire.Snapshot,
            arena.allocator(),
            snap_buf.items,
            .{ .ignore_unknown_fields = true },
        );
        try timeline.load(arena.allocator(), snap);
        var view: timeline_view.View = .{};
        defer view.deinit(gpa);
        view.set_open(0, true);
        const ctx = try Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .cells(60, 24));
        defer t.deinit();
        const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 24 };
        try frame(&t, ctx, probe);
        try frame(&t, ctx, probe);

        // Fractional sideways wheel in cell mode stays at 0 until a whole column accumulates.
        view.cursor = 0;
        const pos = try Testing.center_of(ctx, "timeline");
        try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0.05, .y = 0 } } });
        try frame(&t, ctx, probe);
        try testing.expectEqual(@as(u32, 0), view.shift);
        try testing.expect(view.shift_remainder > 0);
        try t.push(.{ .wheel = .{ .position = pos, .delta = .{ .x = 0.1, .y = 0 } } });
        try frame(&t, ctx, probe);
        try testing.expectEqual(@as(u32, 1), view.shift);
        try testing.expectEqual(@as(f32, 0), view.shift_px);
    }
}

test "scroll hints: two simultaneous timelines in one frame emit two non-overlapping hints" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var left_tl: Timeline = .init(gpa);
    defer left_tl.deinit();
    var right_tl: Timeline = .init(gpa);
    defer right_tl.deinit();
    try load_big(&left_tl, arena.allocator(), 24);
    try load_big(&right_tl, arena.allocator(), 24);
    var left_view: timeline_view.View = .{};
    defer left_view.deinit(gpa);
    var right_view: timeline_view.View = .{};
    defer right_view.deinit(gpa);

    const Dual = struct {
        left_view: *timeline_view.View,
        left_tl: *const Timeline,
        right_view: *timeline_view.View,
        right_tl: *const Timeline,
        pub fn run(self: @This(), ctx: *Context) @import("../../../app.zig").Error!void {
            const elements = titan.elements;
            const div = elements.div;
            const root_open = elements.open(ctx);
            const root_tree = try root_open.begin_and_close(
                ctx,
                div().at(@src()).size_full(),
            );
            defer root_tree.end(ctx);
            {
                const left_open = elements.open(ctx);
                const left_tree = try left_open.begin_and_close(
                    ctx,
                    div().at(@src()).key(1).flex_col().w(.{ .fixed = 480 }).h(.grow),
                );
                defer left_tree.end(ctx);
                try timeline_view.draw(self.left_view, gpa, self.left_tl, ctx, .{
                    .lines = 16,
                    .height = 360,
                    .width = 480,
                    .focused = false,
                    .open = true,
                });
            }
            {
                const right_open = elements.open(ctx);
                const right_tree = try right_open.begin_and_close(
                    ctx,
                    div().at(@src()).key(2).flex_col().w(.{ .fixed = 480 }).h(.grow),
                );
                defer right_tree.end(ctx);
                try timeline_view.draw(self.right_view, gpa, self.right_tl, ctx, .{
                    .lines = 16,
                    .height = 360,
                    .width = 480,
                    .focused = false,
                    .open = true,
                });
            }
        }
    };

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 420 }, 1));
    defer t.deinit();
    const dual: Dual = .{
        .left_view = &left_view,
        .left_tl = &left_tl,
        .right_view = &right_view,
        .right_tl = &right_tl,
    };
    _ = try titan.renderer.run_frame(ctx, &t, dual);
    const settled = try titan.renderer.run_frame(ctx, &t, dual);
    try testing.expectEqual(@as(u8, 2), settled.scroll_hints.count);
    const h0 = settled.scroll_hints.items[0];
    const h1 = settled.scroll_hints.items[1];
    try testing.expect(h0.box.x + h0.box.width <= h1.box.x + 0.5);

    // Wheel only the left timeline up: left offset changes while right offset stays constant.
    try t.push(.{ .wheel = .{ .position = h0.box.center(), .delta = .{ .x = 0, .y = -4 } } });
    const after = try titan.renderer.run_frame(ctx, &t, dual);
    try testing.expectEqual(@as(u8, 2), after.scroll_hints.count);
    try testing.expect(after.scroll_hints.items[0].offset_y < h0.offset_y);
    try testing.expectEqual(h1.offset_y, after.scroll_hints.items[1].offset_y);
}

test "WORKER-SCROLL-BOTTOM: away timeline pins tall tail and expanded Work block" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 6 };
    defer f.deinit();
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 180 }, 1));

    // A conversation ending in an expanded Work block whose final tool row has a tall output.
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    for (0..22) |i| {
        try out_buf.print(gpa, "tail output line {d:0>2}\n", .{i});
    }
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(gpa);
    try json.print(
        gpa,
        "{{\"snapshot_seq\":1," ++
            "\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[" ++
            "{{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"Investigate worker scroll\"}}}}," ++
            "{{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{{\"tool\":\"read\",\"args\":{{\"path\":\"a.zig\"}}," ++
            "\"output\":\"alpha\"}}}}," ++
            "{{\"id\":\"t2\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{{\"tool\":\"bash\",\"args\":{{\"command\":\"tail -n 22 log\"}}," ++
            "\"output\":{f}}}}}" ++
            "]}}",
        .{std.json.fmt(out_buf.items, .{})},
    );
    try f.load(json.items);
    // Open the Work group and expand the tail tool row while scrolled away from the bottom.
    f.view.groups_open.set(1);
    f.view.set_open(2, true);
    _ = try f.frame();
    _ = try f.frame();
    const list0 = try tag_box(&f, "timeline");
    // Place pointer in the outer timeline margin (clear of tool_output's inner scroll box).
    const margin: titan.metrics.Point = .{ .x = @max(@as(f32, 1), list0.x - 4), .y = list0.y + 4 };
    try f.renderer.push(.{ .wheel = .{
        .position = margin,
        .delta = .{ .x = 0, .y = -50 },
    } });
    _ = try f.frame();
    try testing.expect(f.view.away);
    // Scroll all the way down to the bottom while `view.away` is still true.
    try f.renderer.push(.{ .wheel = .{
        .position = margin,
        .delta = .{ .x = 0, .y = 500 },
    } });
    const down = try f.frame();
    const list1 = try tag_box(&f, "timeline");
    const last_label = try prefix_box(&down, "Show all");
    // The tail tool output footer ("Show all") must sit completely clear inside the timeline box.
    try testing.expect(last_label.y + last_label.height <= list1.y + list1.height + 0.5);
    try testing.expect(!f.view.away);
}

test "WORKER-SCROLL-BOTTOM: docked subagent uses panel body_height and clears bottom status bar" {
    const App = @import("../../../app.zig").App;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_current("s_main");
    try app.subagents.update(.{
        .session = "worker_1",
        .state = "done",
        .activity = "idle",
        .model = "anthropic/claude-sonnet-4-6",
    });
    app.open_subagent(0);
    app.toggle_subagent_tab_pin(0);
    app.activate_subagent_tab(null);

    // Populate the subagent transcript with an expanded Work block and tall tail tool row.
    var out_buf: std.ArrayList(u8) = .empty;
    defer out_buf.deinit(gpa);
    for (0..22) |i| {
        try out_buf.print(gpa, "worker tail line {d:0>2}\n", .{i});
    }
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(gpa);
    try json.print(
        gpa,
        "{{\"snapshot_seq\":1," ++
            "\"session\":{{\"id\":\"worker_1\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[" ++
            "{{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{{\"text\":\"Run checks\"}}}}," ++
            "{{\"id\":\"t1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{{\"tool\":\"read\",\"args\":{{\"path\":\"a.zig\"}},\"output\":\"ok\"}}}}," ++
            "{{\"id\":\"t2\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{{\"tool\":\"bash\",\"args\":{{\"command\":\"zig build test\"}}," ++
            "\"output\":{f}}}}}" ++
            "]}}",
        .{std.json.fmt(out_buf.items, .{})},
    );
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sub_snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena.allocator(),
        json.items,
        .{ .ignore_unknown_fields = true },
    );
    try app.timeline.load(arena.allocator(), sub_snap);
    try app.subagent_timeline.load(arena.allocator(), sub_snap);
    app.set_subagent_load("worker_1", .ready);
    app.subagent_view.groups_open.set(1);
    app.subagent_view.set_open(2, true);

    // Dock `.subagent` in a shorter bottom split beneath chat so its rect.height < chat.height.
    app.dock_open(.subagent, app.dock.find(.views).leaf);
    try app.dock.split(.subagent, app.dock.find(.chat).leaf, .bottom);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 520 }, 1));
    defer t.deinit();
    var settled: titan.Frame = undefined;
    for (0..4) |_| settled = try titan.renderer.run_frame(ctx, &t, &app);
    const status = ctx.box_of(ctx.find_tag("subagent_status") orelse
        return error.MissingStatusRow).?;
    const sub_tl = ctx.box_of(app.subagent_view.last_list) orelse
        return error.MissingSubagentTimeline;
    const sub_rect = app.dock_placed.item_rect(
        &app.dock,
        .subagent,
        @import("../../diff/diff_view.zig").Sizes.of(&ctx.metrics).strip,
    );
    // The docked subagent timeline must stay strictly above the bottom status bar and inside its
    // own docked panel rect (never inheriting the taller main chat center height).
    try testing.expect(sub_tl.y + sub_tl.height <= status.y + 0.5);
    try testing.expect(status.y + status.height <= sub_rect.y + sub_rect.height + 0.5);
    try testing.expect(settled.scroll_hints.count >= 1);

    // Scroll subagent timeline up away from the end, then all the way back down to the tail:
    // the last expanded tool item must clear the subagent status bar.
    const sub_margin: titan.metrics.Point = .{
        .x = @max(sub_rect.x + 2, sub_tl.x - 4),
        .y = sub_tl.y + 4,
    };
    try t.push(.{ .wheel = .{ .position = sub_margin, .delta = .{ .x = 0, .y = -60 } } });
    _ = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expect(app.subagent_view.away);

    try t.push(.{ .wheel = .{ .position = sub_margin, .delta = .{ .x = 0, .y = 500 } } });
    const at_bottom = try titan.renderer.run_frame(ctx, &t, &app);
    const tail_bar = try prefix_box(&at_bottom, "Show all");
    try testing.expect(tail_bar.y + tail_bar.height <= status.y + 0.5);
    try testing.expect(!app.subagent_view.away);
}
test "timeline_view: running bash tool renders status_text and clears it on completion" {
    const App = @import("../../../app.zig").App;
    var app: App = .init(gpa);
    defer app.deinit();
    try app.set_sessions(&.{.{ .id = "s1", .status = .running }});
    try app.set_current("s1");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        alloc,
        "{\"snapshot_seq\":1," ++
            "\"session\":{\"id\":\"s1\",\"status\":\"running\",\"last_seq\":1}," ++
            "\"items\":[" ++
            "{\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"Run checks\"}}," ++
            "{\"id\":\"b1\",\"kind\":\"tool_call\",\"status\":\"running\"," ++
            "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"zig build test\"}}}" ++
            "]}",
        .{ .ignore_unknown_fields = true },
    );
    try app.timeline.load(alloc, snap);
    const ev_updated = try std.json.parseFromSliceLeaky(
        wire.Event,
        alloc,
        "{\"seq\":2,\"session\":\"s1\",\"type\":\"item.updated\"," ++
            "\"data\":{\"item\":\"b1\",\"status_text\":\"Checks 1/3 · agent\"}}",
        .{ .ignore_unknown_fields = true },
    );
    _ = try app.timeline.apply(alloc, ev_updated);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const collapsed_frame = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expectError(error.LabelNotShown, prefix_box(&collapsed_frame, "Checks 1/3"));

    app.view.toggle_group(1);
    _ = try t.settle(ctx, &app);
    const running_frame = try titan.renderer.run_frame(ctx, &t, &app);
    _ = try prefix_box(&running_frame, "Checks 1/3");

    const ev_done = try std.json.parseFromSliceLeaky(
        wire.Event,
        alloc,
        "{\"seq\":3,\"session\":\"s1\",\"type\":\"item.completed\"," ++
            "\"data\":{\"id\":\"b1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
            "\"data\":{\"tool\":\"bash\",\"args\":{\"command\":\"zig build test\"}," ++
            "\"output\":\"ok\"}}}",
        .{ .ignore_unknown_fields = true },
    );
    _ = try app.timeline.apply(alloc, ev_done);
    _ = try t.settle(ctx, &app);
    const done_frame = try titan.renderer.run_frame(ctx, &t, &app);
    try testing.expectError(error.LabelNotShown, prefix_box(&done_frame, "Checks 1/3"));
}

test "timeline_view: evicted scroll state restores last position instead of jumping to top" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena, 120);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 800, .height = 500 }, 1));
    defer t.deinit();

    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 24 };
    try frame(&t, ctx, probe);
    try frame(&t, ctx, probe);
    const tail_first = view.last_first;
    try testing.expect(tail_first > 20);

    // Scroll to the middle of the chat (`away = true`).
    view.away = true;
    view.last_first = tail_first / 2;
    view.restore_top = true;
    try frame(&t, ctx, probe);
    const mid_first = view.last_first;
    const mid_item_id = view.scroll_anchor.item_id;
    try testing.expect(view.away);
    try testing.expect(mid_first > 5);
    try testing.expect(mid_item_id != 0);

    // Draw an unrelated frame so `ctx.store.sweep()` (`state_keep_frames = 0`) evicts ScrollState.
    const Empty = struct {
        pub fn run(_: *@This(), c: *Context) titan.context.Error!void {
            _ = try titan.label(c, @src(), "hidden", .{});
        }
    };
    var empty: Empty = .{};
    _ = try titan.renderer.run_frame(ctx, &t, &empty);
    _ = try titan.renderer.run_frame(ctx, &t, &empty);

    // Returning without explicit `restore_top` must stay at `mid_first`, never jump to 0.
    try frame(&t, ctx, probe);
    try testing.expect(view.away);
    try testing.expectEqual(mid_first, view.last_first);
    try testing.expectEqual(mid_item_id, view.scroll_anchor.item_id);
}

test "timeline_view: lazy settle keeps viewport anchored when cursor_pointed is active" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena, ROWS_BIG);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 40));
    defer t.deinit();

    var clock_ns: u64 = 0;
    var view: timeline_view.View = .{
        .fill_clock = step_clock,
        .fill_clock_ctx = &clock_ns,
    };
    defer view.deinit(gpa);
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 38 };
    try frame(&t, ctx, probe);
    try testing.expect(view.has_stale_width());
    const top_row_before = view.line_at(view.last_first).row;
    try testing.expect(top_row_before > ROWS_BIG / 2);

    // Point a row while still at the tail (`away == false`, `cursor_pointed == true`).
    view.cursor = top_row_before;
    view.cursor_pointed = true;

    // Settling offscreen rows above must shift the scroll offset with `top_row_before`,
    // never leaving the viewport near line 0.
    for (0..ROWS_BIG) |_| {
        if (!view.has_stale_width()) break;
        try frame(&t, ctx, probe);
    } else return error.NotSettled;
    const top_row_after = view.line_at(view.last_first).row;
    try testing.expectEqual(top_row_before, top_row_after);
}

test "timeline_view: lazy hard reset preserves scrolled-away row anchor" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try load_big(&timeline, arena, 120);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 40));
    defer t.deinit();

    var clock_ns: u64 = 0;
    var view: timeline_view.View = .{
        .fill_clock = step_clock,
        .fill_clock_ctx = &clock_ns,
    };
    defer view.deinit(gpa);
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 38 };
    for (0..200) |_| {
        try frame(&t, ctx, probe);
        if (!view.has_stale_width()) break;
    } else return error.NotSettled;
    const mid_first = view.last_first / 2;
    view.away = true;
    view.last_first = mid_first;
    view.restore_top = true;
    try frame(&t, ctx, probe);
    const anchored_row = view.line_at(view.last_first).row;
    try testing.expect(anchored_row > 20);

    // Simulate a background path-cache generation bump triggering `hard_reset` under lazy mode.
    view.paths_generation +%= 1;
    for (0..200) |_| {
        try frame(&t, ctx, probe);
        if (!view.has_stale_width()) break;
    } else return error.NotSettled;
    try testing.expect(view.away);
    try testing.expectEqual(anchored_row, view.line_at(view.last_first).row);
}

test "timeline_view: pixel lazy hard reset keeps vbar and scroll anchor without jumping to top" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var items: [80]wire.Item = undefined;
    for (&items, 0..) |*it, i| {
        const id = try std.fmt.allocPrint(arena, "px_{d}", .{i});
        const msg = try std.fmt.allocPrint(
            arena,
            "Pixel message {d} with enough words to wrap across multiple lines in the timeline.",
            .{i},
        );
        it.* = .{
            .id = id,
            .kind = if (i % 2 == 0) .user_message else .agent_message,
            .status = .completed,
            .data = try std.json.parseFromSliceLeaky(
                std.json.Value,
                arena,
                try std.fmt.allocPrint(arena, "{{\"text\":\"{s}\"}}", .{msg}),
                .{},
            ),
        };
    }
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, .{
        .snapshot_seq = 1,
        .session = .{ .id = "s_px", .status = .idle, .last_seq = 1 },
        .items = &items,
        .history_cursor = "c_0",
    });
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 600 }, 1));
    defer t.deinit();

    var clock_ns: u64 = 0;
    var view: timeline_view.View = .{
        .fill_clock = step_clock,
        .fill_clock_ctx = &clock_ns,
    };
    defer view.deinit(gpa);
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 24 };
    for (0..200) |_| {
        try frame(&t, ctx, probe);
        if (!view.has_stale_width()) break;
    } else return error.NotSettled;
    try testing.expect(view.has_vbar);
    try testing.expect(!view.older_wanted);

    // Scroll to the middle, then force a lazy hard reset (as happens on paths_generation bump).
    const mid_first = view.last_first / 2;
    view.away = true;
    view.last_first = mid_first;
    view.restore_top = true;
    try frame(&t, ctx, probe);
    const anchored_row = view.line_at(view.last_first).row;
    try testing.expect(anchored_row > 15);

    view.paths_generation +%= 1;
    for (0..200) |_| {
        try frame(&t, ctx, probe);
        try testing.expect(!view.older_wanted);
        if (!view.has_stale_width()) break;
    } else return error.NotSettled;
    try testing.expect(view.away);
    try testing.expect(view.has_vbar);
    try testing.expectEqual(anchored_row, view.line_at(view.last_first).row);
}

test "message link: parse_message_link and jump_to_entry_id" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parsed = timeline_view.parse_message_link("ymir://session/s_abc#entry_42") orelse
        return error.TestExpectedEqual;
    try testing.expectEqualStrings("s_abc", parsed.session);
    try testing.expectEqualStrings("entry_42", parsed.entry);
    try testing.expectEqual(
        @as(?timeline_view.MessageLink, null),
        timeline_view.parse_message_link("ymir://message/entry_42"),
    );
    try testing.expectEqual(
        @as(?timeline_view.MessageLink, null),
        timeline_view.parse_message_link("ymir://session/s_abc"),
    );

    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s_abc","status":"idle","last_seq":1},"items":[
        \\ {"id":"m_1","kind":"user_message","status":"completed","data":{"text":"hello"}},
        \\ {"id":"m_2","kind":"agent_message","status":"completed","data":{"text":"world"}}
        \\]}
    , .{ .ignore_unknown_fields = true });
    try timeline.load(arena, snap);

    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    try testing.expect(timeline_view.jump_to_entry_id(&view, &timeline, "m_2"));
    try testing.expectEqual(@as(?u32, 1), view.goto_target);
    view.goto_target = null;
    try testing.expect(timeline_view.jump_to_entry_id(&view, &timeline, "row-0"));
    try testing.expectEqual(@as(?u32, 0), view.goto_target);
    try testing.expect(!timeline_view.jump_to_entry_id(&view, &timeline, "missing"));
}

test "option-held timestamps: debounced by 400ms and cancelled by key chord" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 760, .height = 420 }, 1));
    defer t.deinit();

    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    const snap = try std.json.parseFromSliceLeaky(wire.Snapshot, arena,
        \\{"snapshot_seq":1,"session":{"id":"s_link_test","status":"idle","last_seq":1},"items":[
        \\ {"id":"u_1","kind":"user_message","status":"completed","data":{"text":"hello"}},
        \\ {"id":"a_1","kind":"agent_message","status":"completed","data":{"text":"reply"}}
        \\]}
    , .{ .ignore_unknown_fields = true });
    try timeline.load(arena, snap);

    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    const Screen = struct {
        view: *timeline_view.View,
        timeline: *const Timeline,
        pub fn run(self: *@This(), c: *Context) !void {
            try timeline_view.draw(self.view, gpa, self.timeline, c, .{
                .lines = 20,
                .focused = true,
                .open = true,
                .width = 760,
                .session = "s_link_test",
                .tz_offset_s = 0,
            });
        }
    };
    var screen: Screen = .{ .view = &view, .timeline = &timeline };

    // Alt pressed at t=1000: not shown at t=1100 (< 400 ms).
    ctx.mods = .{ .alt = true };
    t.clock_ms = 1000;
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!timeline_view.alt_times_shown(&view, 1000));

    t.clock_ms = 1100;
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!timeline_view.alt_times_shown(&view, 1100));

    // Held continuously until t=1450 (>= 400 ms): timestamps shown.
    t.clock_ms = 1450;
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(timeline_view.alt_times_shown(&view, 1450));

    // Pressing another key while Alt is held cancels timestamp reveal (Option+key chord).
    try t.push(.{ .key = .{ .code = .left, .mods = .{ .alt = true } } });
    t.clock_ms = 1500;
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expect(!timeline_view.alt_times_shown(&view, 1500));

    // Releasing Alt resets state cleanly.
    ctx.mods = .none;
    t.clock_ms = 1600;
    _ = try titan.renderer.run_frame(ctx, &t, &screen);
    try testing.expectEqual(@as(?u64, null), view.alt_held_since_ms);
    try testing.expect(!view.alt_cancelled);
}

test "output box: boundary scroll chaining propagates to outer timeline and bars do not overlap" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 700, .height = 380 }, 1));
    defer t.deinit();

    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    var json: std.ArrayList(u8) = .empty;
    defer json.deinit(gpa);
    try json.appendSlice(
        gpa,
        "{\"snapshot_seq\":1,\"session\":{\"id\":\"s_out\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[",
    );
    for (0..12) |i| {
        var buf: [256]u8 = undefined;
        const item = std.mem.print(
            &buf,
            "{{\"id\":\"u_{d}\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"earlier {d}\"}}}}," ++
                "{{\"id\":\"a_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"answer\"}}}},",
            .{ i, i, i },
        ) catch unreachable;
        try json.appendSlice(gpa, item);
    }
    try json.appendSlice(
        gpa,
        "{\"id\":\"t_1\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
            "\"data\":{\"tool\":\"read\",\"args\":{\"path\":\"src/wide.zig\"},\"output\":\"",
    );
    const wide: [140]u8 = @splat('x');
    for (0..30) |i| {
        var prefix: [16]u8 = undefined;
        const p = std.mem.print(&prefix, "L{d}: ", .{i}) catch unreachable;
        try json.appendSlice(gpa, p);
        try json.appendSlice(gpa, &wide);
        try json.appendSlice(gpa, "\\n");
    }
    try json.appendSlice(gpa, "\"}}]}");
    const snap = try std.json.parseFromSliceLeaky(
        wire.Snapshot,
        arena,
        json.items,
        .{ .ignore_unknown_fields = true },
    );
    try timeline.load(arena, snap);
    const tool_idx: u32 = timeline.row_count() - 1;

    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    view.set_open(tool_idx, true);

    const Screen = struct {
        view: *timeline_view.View,
        timeline: *const Timeline,
        pub fn run(self: *@This(), c: *Context) !void {
            try timeline_view.draw(self.view, gpa, self.timeline, c, .{
                .lines = 18,
                .focused = true,
                .open = true,
                .width = 700,
                .wrap_lines = false,
            });
        }
    };
    var screen: Screen = .{ .view = &view, .timeline = &timeline };
    _ = try t.settle(ctx, &screen);

    // Hover the output box so both bars draw and verify they do not overlap.
    const out_id = ctx.find_tag("tool_output") orelse return error.MissingOutputBox;
    const out_box = ctx.box_of(out_id) orelse return error.MissingOutputBox;
    try t.push(.{ .motion = .{ .position = out_box.center() } });
    _ = try t.settle(ctx, &screen);
    if (ctx.find_tag("output_vbar")) |v_id| {
        if (ctx.find_tag("output_hbar")) |h_id| {
            const vb = ctx.box_of(v_id).?;
            const hb = ctx.box_of(h_id).?;
            const overlaps = vb.x < hb.x + hb.width and vb.x + vb.width > hb.x and
                vb.y < hb.y + hb.height and vb.y + vb.height > hb.y;
            try testing.expect(!overlaps);
        }
    }

    // At the inner output box's top boundary (scrolled all the way up), scrolling further up
    // must propagate to the outer timeline instead of trapping the wheel event.
    view.output_scrolls.getPtr(tool_idx).?.back = view.output_scrolls.get(tool_idx).?.hidden;
    view.output_scrolls.getPtr(tool_idx).?.back_px =
        @as(f32, @floatFromInt(view.output_scrolls.get(tool_idx).?.hidden)) *
        view.output_scrolls.get(tool_idx).?.pitch;
    _ = try t.settle(ctx, &screen);
    const outer_before = view.last_first;
    try t.push(.{ .wheel = .{ .position = out_box.center(), .delta = .{ .x = 0, .y = -3 } } });
    _ = try t.settle(ctx, &screen);
    try testing.expect(view.last_first < outer_before);
}

/// The fields of a `read` call whose output has `lines` lines of `words` words of two letters.
/// Each word is a code span and the roles of neighbor spans differ, so a word is one part.
fn dense_code_fields(arena: std.mem.Allocator, lines: u32, words: u32) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    var spans: std.Io.Writer.Allocating = .init(arena);
    try out.writer.writeAll("\"args\":{\"path\":\"a.lua\"},\"output\":\"");
    var at: u32 = 0;
    for (0..lines) |line| {
        if (line > 0) {
            try out.writer.writeAll("\\n");
            at += 1;
        }
        for (0..words) |word| {
            try out.writer.writeAll("ab ");
            if (at > 0) try spans.writer.writeByte(',');
            const role: u32 = if (word % 2 == 0) 1 else 8;
            try spans.writer.print("[{d},2,{d}]", .{ at, role });
            at += 3;
        }
    }
    try out.writer.print(
        "\",\"x-ymir/highlight\":[{{\"field\":\"output\",\"spans\":[{s}]}}]",
        .{spans.written()},
    );
    return out.written();
}

test "code line: a tall window of dense code lines fits the element budget of a window" {
    const lines_total = 240;
    const lines_shown = 110;
    const parts = timeline_view.CODE_PARTS_MAX;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const fields = try dense_code_fields(arena.allocator(), lines_total, parts);
    var f = try MarkdownFrame.init_tool("read", fields, "completed");
    defer f.deinit();
    const ctx = try Context.create(gpa, .window);
    f.ctx.destroy(gpa);
    f.ctx = ctx;
    f.renderer.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1600, .height = 20 * lines_shown }, 1));
    f.lines = lines_shown;
    f.column_width = 1500;
    f.view.output_full.set(0);
    try open_group(&f);
    f.view.set_open(0, true);
    _ = try f.frame();
    // No `draw_on_overflow`: a frame out of elements is error.ElementsFull here.
    _ = try f.frame();
    const count = f.ctx.ids.count();
    // The lines in view have `parts` parts each: more than the default budget of a context.
    try testing.expect(count > lines_shown * (parts - 1));
    try testing.expect(count > (titan.context.Options{}).elements_max);
    // The lines out of view draw nothing.
    try testing.expect(count < (lines_shown + 16) * (parts + 2));
    try testing.expect(count < titan.context.WINDOW_ELEMENTS_MAX);
}

test "code line: neighbor spans of one role draw as one label" {
    var f = try MarkdownFrame.init_tool(
        "read",
        "\"args\":{\"path\":\"a.lua\"},\"output\":\"f(( a ))\"," ++
            "\"x-ymir/highlight\":[{\"field\":\"output\",\"spans\":" ++
            "[[0,1,5],[1,1,14],[2,1,14],[4,1,8],[6,1,14],[7,1,14]]}]",
        "completed",
    );
    defer f.deinit();
    try open_group(&f);
    try click(&f, try label_center(&try f.frame(), "Read"));
    const result = try f.frame();
    const open = try label_box(&result, "((");
    const name = try label_box(&result, " a");
    const close = try label_box(&result, " ))");
    try testing.expectEqual(open.x + open.width, name.x);
    try testing.expectEqual(name.x + name.width, close.x);
    try testing.expectError(error.LabelNotShown, label_box(&result, "("));
}

test "timeline bottom fade: absent at bottom, present when scrolled up and scales with distance" {
    try testing.expectEqual(@as(f32, 0), timeline_view.bottom_fade_scale(0, 20));
    try testing.expectEqual(@as(f32, 0), timeline_view.bottom_fade_scale(-10, 20));
    const near = timeline_view.bottom_fade_scale(20, 20);
    const mid = timeline_view.bottom_fade_scale(60, 20);
    const far = timeline_view.bottom_fade_scale(200, 20);
    try testing.expect(near > 0 and near < mid);
    try testing.expect(mid < far);
    try testing.expectEqual(@as(f32, 1.0), far);

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();

    const at_bottom = try f.record();
    try testing.expect(std.mem.find(u8, at_bottom, "tag=timeline_bottom_fade") == null);

    try wheel_up(&f);
    const scrolled_up = try f.record();
    try testing.expect(std.mem.find(u8, scrolled_up, "tag=timeline_bottom_fade") != null);
}

test "timeline scroll to end: tooltip shows Jump to bottom and queued count" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings(
        "Jump to bottom",
        timeline_view.scroll_to_end_tooltip(&buf, 0),
    );
    try testing.expectEqualStrings(
        "Jump to bottom (1 queued)",
        timeline_view.scroll_to_end_tooltip(&buf, 1),
    );
    try testing.expectEqualStrings(
        "Jump to bottom (3 queued)",
        timeline_view.scroll_to_end_tooltip(&buf, 3),
    );

    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(gpa);
    for (1..41) |n| try body.print(gpa, "Streamed paragraph {d}.\n\n", .{n});
    var f = try MarkdownFrame.init(body.items);
    defer f.deinit();
    f.renderer.frame_ms = 0;
    _ = try f.record();
    try wheel_up(&f);
    _ = try f.record();
    try f.renderer.move_to(f.ctx, "scroll_to_end");
    _ = try f.record();
    f.renderer.clock_ms += titan.tooltip.COLD_MS;
    try testing.expect(try shows(&f, "\"Jump to bottom\""));

    f.queued = 3;
    try testing.expect(try shows(&f, "\"Jump to bottom (3 queued)\""));
}

test "markdown: a file link is a chip; a drag that starts on it selects text" {
    var f = try MarkdownFrame.init("See [a.zig](/w/src/a.zig:12) for the reason.");
    defer f.deinit();
    f.renderer = .init(gpa, .pixels(.{ .width = 1200, .height = 500 }, 1));
    f.select = true;
    _ = try f.frame();
    const drawn = try f.frame();
    const before = try label_box(&drawn, "See");
    const chip = try label_box(&drawn, "a.zig");
    // The file icon stands between the text and the name.
    try testing.expect(chip.x >= before.x + before.width + 20);
    const from = chip.center();
    try f.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    _ = try f.frame();
    for ([_]f32{ 20, 160 }) |step| {
        const at: titan.event.Point = .{ .x = from.x + step, .y = from.y };
        try f.renderer.push(.{ .motion = .{ .position = at, .button = .left } });
        _ = try f.frame();
    }
    const anchor = f.view.selection.anchor orelse return error.NoAnchor;
    const end = f.view.selection.end orelse return error.NoEnd;
    try testing.expect(end.byte > anchor.byte);
}

test "timeline sideways: a click on the cursor row does not take the offset of a wheeled row" {
    const one: [200]u8 = @splat('1');
    const two: [200]u8 = @splat('2');
    var timeline: Timeline = .init(gpa);
    defer timeline.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const item = "{{\"id\":\"{s}\",\"kind\":\"tool_call\",\"status\":\"failed\"," ++
        "\"data\":{{\"tool\":\"bash\",\"args\":{{\"command\":\"{s}\"}},\"output\":\"{s}\"}}}}";
    const json = try arena.allocator().print(
        "{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}}," ++
            "\"items\":[" ++ item ++ "," ++ item ++ "]}}",
        .{ "t1", "first", &one, "t2", "second", &two },
    );
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena.allocator(), json, .{
        .ignore_unknown_fields = true,
    });
    try timeline.load(arena.allocator(), snapshot);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    view.set_open(0, true);
    view.set_open(1, true);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(60, 24));
    defer t.deinit();
    const probe: Probe = .{ .view = &view, .timeline = &timeline, .lines = 24 };
    try frame(&t, ctx, probe);
    view.cursor = 1;
    view.wheel_row = 0;
    view.shift = 8;
    try frame(&t, ctx, probe);
    try testing.expectEqual(8, view.shift);
    const drawn = try titan.renderer.run_frame(ctx, &t, probe);
    const target = try text_prefix_box(&drawn, "2222");
    try t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = target.x + 2, .y = target.y },
    } });
    try frame(&t, ctx, probe);
    try testing.expectEqual(1, view.cursor);
    try testing.expectEqual(null, view.wheel_row);
    try testing.expectEqual(0, view.shift);
}

/// A running turn `t1`: `notes` short notes with one command each, then a reply `z` of 60 lines.
fn live_turn_frame(notes: u32) !MarkdownFrame {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}) };
    errdefer f.deinit();
    const arena = f.arena.allocator();
    var items: std.ArrayList(u8) = .empty;
    try items.appendSlice(arena, "{\"id\":\"u1\",\"turn\":\"t1\",\"kind\":\"user_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"Ship it\"}}");
    for (0..notes) |n| {
        try items.print(arena, ",{{\"id\":\"a{d}\",\"turn\":\"t1\",\"kind\":\"agent_message\"," ++
            "\"status\":\"completed\",\"data\":{{\"text\":\"Note {d} here.\"}}}}", .{ n, n });
        try items.print(arena, ",{{\"id\":\"c{d}\",\"turn\":\"t1\",\"kind\":\"tool_call\"," ++
            "\"status\":\"{s}\",\"data\":{{\"tool\":\"bash\"," ++
            "\"args\":{{\"command\":\"ls {d}\"}}}}}}", .{
            n, if (n == 5) "running" else "completed", n,
        });
    }
    try items.appendSlice(arena, ",{\"id\":\"z\",\"turn\":\"t1\",\"kind\":\"agent_message\"," ++
        "\"status\":\"completed\",\"data\":{\"text\":\"");
    for (0..60) |n| try items.print(arena, "Final part {d}.\\n\\n", .{n});
    try items.appendSlice(arena, "\"}}");
    try f.load(try arena.print("{{\"snapshot_seq\":1,\"session\":{{\"id\":\"s\"," ++
        "\"status\":\"running\",\"last_seq\":1}},\"turn\":{{\"id\":\"t1\"," ++
        "\"status\":\"running\"}},\"items\":[{s}]}}", .{items.items}));
    _ = try f.frame();
    _ = try f.frame();
    return f;
}

fn top_place(f: *const MarkdownFrame) struct { row: u32, line: u32 } {
    const line = f.view.last_first;
    const row = f.view.line_at(line).row;
    return .{ .row = row, .line = line - f.view.line_starts.items[row] };
}

// reference: src/gui/app_layout (the row at the top keeps its place)
test "timeline scroll: a view scrolled up stays on its line when the rows above it change" {
    const events = [_][]const u8{
        // A call above the view fails and leaves its group.
        \\{"seq":2,"session":"s","type":"item.completed","data":{"id":"c5","turn":"t1",
        \\ "kind":"tool_call","status":"failed","data":{"tool":"bash",
        \\ "args":{"command":"ls 5"},"output":"x\ny\nz","error":"boom"}}}
        ,
        // The turn ends: its work folds away above the view.
        \\{"seq":2,"session":"s","type":"turn.completed","data":{"turn":"t1","status":"completed"}}
        ,
    };
    for (events) |event| {
        var f = try live_turn_frame(40);
        defer f.deinit();
        try wheel_at(&f, try Testing.center_of(f.ctx, "timeline"), -20);
        _ = try f.frame();
        const place = top_place(&f);
        const lines = f.view.line_count();
        try testing.expectEqualStrings("z", f.timeline.row(place.row).id);

        try apply(&f.timeline, f.arena.allocator(), event);
        _ = try f.frame();
        _ = try f.frame();
        try testing.expect(f.view.line_count() != lines);
        try testing.expectEqual(place, top_place(&f));
        try testing.expect(f.view.away);
    }
}

test "user_fold: bubble width caps at 0.8 column and aligns fold links to right edge" {
    const widths = [_]f32{ 360, 700, 1200 };
    for (widths) |col_w| {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 24 };
        defer f.deinit();
        f.renderer.frame_metrics = .pixels(.{ .width = col_w, .height = 480 }, 1);
        const json =
            "{\"snapshot_seq\":1," ++
            "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{" ++
            "\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"L01\\nL02\\nL03\\nL04\\nL05\\nL06\\nL07\\nL08\\nL09\\nL10\\n" ++
            "L11\\nL12\\nL13\\nL14\\nL15\\nL16\\nL17\\nL18\\nL19\\nL20\\n" ++
            "L21\\nL22\\nL23\\nL24\\nL25\\nL26\\nL27\\nL28\\nL29\\nL30\"}" ++
            "}]}";
        try f.load(json);
        _ = try f.frame();
        _ = try f.frame();

        const bubble_id = f.ctx.find_tag("user_bubble") orelse return error.NoBubble;
        const bubble_box = f.ctx.box_of(bubble_id) orelse return error.NoBubble;
        const fold_id = f.ctx.find_tag("user_fold_bar") orelse return error.NoFoldBar;
        const fold_box = f.ctx.box_of(fold_id) orelse return error.NoFoldBar;

        try testing.expect(bubble_box.width <= f.view.wrap_width + 0.5);
        if (col_w >= 700) {
            const max_w = f.view.wrap_width * 0.8 + 0.5;
            try testing.expect(bubble_box.width <= max_w);
        }
        const bubble_right = bubble_box.x + bubble_box.width;
        const fold_right = fold_box.x + fold_box.width;
        try testing.expectApproxEqAbs(bubble_right, fold_right, 1.0);
    }
}

test "user_fold: single fold link when only one step remains hidden" {
    // 14 short lines (~280px body): initial fold is 176px, remaining hidden is < 352px (one step).
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 24 };
        defer f.deinit();
        f.renderer.frame_metrics = .pixels(.{ .width = 700, .height = 480 }, 1);
        const json =
            "{\"snapshot_seq\":1," ++
            "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{" ++
            "\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"L01\\nL02\\nL03\\nL04\\nL05\\nL06\\nL07\\nL08\\nL09\\nL10\\n" ++
            "L11\\nL12\\nL13\\nL14\"}" ++
            "}]}";
        try f.load(json);
        _ = try f.frame();
        _ = try f.frame();
        try testing.expect(f.ctx.find_tag("user_show_more") != null);
        try testing.expect(f.ctx.find_tag("user_show_full") == null);
    }
    // 40 short lines (~800px body): more than one step (176 + 352 = 528px) remains hidden.
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 24 };
        defer f.deinit();
        f.renderer.frame_metrics = .pixels(.{ .width = 700, .height = 480 }, 1);
        const json =
            "{\"snapshot_seq\":1," ++
            "\"session\":{\"id\":\"s\",\"status\":\"idle\",\"last_seq\":1}," ++
            "\"items\":[{" ++
            "\"id\":\"u1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
            "\"data\":{\"text\":\"L01\\nL02\\nL03\\nL04\\nL05\\nL06\\nL07\\nL08\\nL09\\nL10\\n" ++
            "L11\\nL12\\nL13\\nL14\\nL15\\nL16\\nL17\\nL18\\nL19\\nL20\\n" ++
            "L21\\nL22\\nL23\\nL24\\nL25\\nL26\\nL27\\nL28\\nL29\\nL30\\n" ++
            "L31\\nL32\\nL33\\nL34\\nL35\\nL36\\nL37\\nL38\\nL39\\nL40\"}" ++
            "}]}";
        try f.load(json);
        _ = try f.frame();
        _ = try f.frame();
        try testing.expect(f.ctx.find_tag("user_show_more") != null);
        try testing.expect(f.ctx.find_tag("user_show_full") != null);
    }
}

test "timeline scroll: structured Fx2Output and inline diff keep bottom bubble unclipped" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 24 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 900, .height = 480 }, 1);
    const out1 =
        "\"ok: true\\nedits: 1\\ncheck_ms: 115\\nfiles[3]{path,add,del}:\\n" ++
        "  ui/a.zig,+12,-3\\n  ui/b.zig,+4,-1\\n  ui/c.zig,+8,-2\\n" ++
        "trace[3]{line,call,outcome,effect:raw}:\\n  1,read ui/a.zig,ok,1-40\\n" ++
        "  2,edit ui/a.zig,ok,+12 -3\\n  3,check,ok,0 err\\n" ++
        "net: 3 files +24 -6\\nverified: zig build check_clients (0 errors)\"\n";
    const out2 =
        "\"ok: true\\nedits: 2\\nms: 88\\ntrace[2]{line,call,outcome,effect:raw}:\\n" ++
        "  1,edit ui/b.zig,ok,+5 -1\\n  2,check,ok,clean\\nnet: 1 file +5 -1\\n" ++
        "verified: zig build check_clients\"\n";
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":9},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\  "data":{"text":"refactor timeline cards"}},
        \\ {"id":"cm1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":
        \\    "local e = edit{path=\"ui/a.zig\",find=\"x\",with=\"y\"}\nreturn {ok=true}"},
        \\   "output":
    ++ out1 ++
        \\ }},
        \\ {"id":"cm1/1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "parent_tool_call_id":"cm1","tool":"edit","args":{"path":"ui/a.zig"},
        \\   "output":"ok","patch":
        \\    "@@ -10,2 +10,3 @@ fn draw\n const a = 1;\n-const b = 2;\n+const b = 3;\n+c;"
        \\ }},
        \\ {"id":"cm2","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":
        \\    "local e2 = edit{path=\"ui/b.zig\"}\nreturn {ok=true,edits=2,ms=88}"},
        \\   "output":
    ++ out2 ++
        \\ }},
        \\ {"id":"cm2/1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "parent_tool_call_id":"cm2","tool":"edit","args":{"path":"ui/b.zig"},
        \\   "output":"ok","patch":"-old_no_header_line\n+new_no_header_line\n+second_added_line"
        \\ }},
        \\ {"id":"a1","turn":"t1","kind":"agent_message","status":"completed",
        \\  "data":{"text":"Updated both files and verified zero drift."}},
        \\ {"id":"u2","turn":"t2","kind":"user_message","status":"completed",
        \\  "data":{"text":"FINAL_USER_BUBBLE_AT_BOTTOM"}}
        \\]}
    ;
    try f.load(json);
    // Open both codemode cards and their calls so Fx2Output + inline diffs are fully rendered.
    f.view.set_open(1, true);
    f.view.calls_open.set(1);
    f.view.set_open(2, true);
    f.view.set_open(3, true);
    f.view.calls_open.set(3);
    f.view.set_open(4, true);
    _ = try f.frame();
    _ = try f.frame();
    _ = try f.frame();

    const list_box = try tag_box(&f, "timeline");
    const bubble_box = try tag_box(&f, "user_bubble");
    try testing.expect(bubble_box.y >= list_box.y - 0.5);
    try testing.expect(bubble_box.y + bubble_box.height <= list_box.y + list_box.height + 0.5);
    const rec = f.renderer.recorded();
    try testing.expect(std.mem.find(u8, rec, "FINAL_USER_BUBBLE_AT_BOTTOM") != null);
}

test "timeline workbench v2: responsive chat width modes and inline diff line selection comment" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 24 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 1400, .height = 600 }, 1);
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":4},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\  "data":{"text":"inspect diff"}},
        \\ {"id":"cm1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":"edit{path=\"ui/a.zig\"}"},
        \\   "output":"ok: true","x-ymir/call_id":"c1",
        \\   "result":{"nestedCalls":{"calls":[
        \\     {"id":"c1/1","name":"edit","status":"ok","arguments":{"path":"ui/a.zig"},
        \\      "details":{"patch":
        \\        "@@ -42,2 +42,3 @@ fn test_fn\n const keep = 1;\n-old;\n+fresh;\n+extra;\n"}}
        \\   ],"complete":true}}
        \\ }}
        \\]}
    ;
    try f.load(json);
    f.view.groups_open.set(1);
    f.view.set_open(1, true);
    // Responsive Chat Width modes: Comfortable (820) -> Wide (1040) -> Full (>1200).
    f.view.set_chat_width_mode(.comfortable);
    _ = try f.frame();
    const w_comf = f.view.wrap_width;
    try testing.expectEqual(.wide, f.view.cycle_chat_width());
    _ = try f.frame();
    const w_wide = f.view.wrap_width;
    try testing.expectEqual(.full, f.view.cycle_chat_width());
    _ = try f.frame();
    const w_full = f.view.wrap_width;
    try testing.expect(w_wide > w_comf);
    try testing.expect(w_full > w_wide);

    // Multi-line drag across inline diff gutter (42 -> 44), scroll, comment modal.
    const frame_before = try f.frame();
    const pos_42 = try label_center(&frame_before, "42");
    const pos_44 = try label_center(&frame_before, "44");
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = pos_42,
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .motion = .{
        .button = .left,
        .position = pos_44,
    } });
    _ = try f.frame();
    try f.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = pos_44,
    } });
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(f.view.inline_diff_sel.active);
    try testing.expectEqual(@as(u32, 42), f.view.inline_diff_sel.range_num().lo);
    try testing.expectEqual(@as(u32, 44), f.view.inline_diff_sel.range_num().hi);
    try testing.expect(f.ctx.find_tag("inline_diff_sel_pill") != null);

    // Scroll timeline by 1 line: viewport-stable diff_key preserves selection and pill.
    try f.renderer.push(.{ .wheel = .{
        .position = .{ .x = 400, .y = 200 },
        .delta = .{ .x = 0, .y = 2 },
    } });
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(f.view.inline_diff_sel.active);
    try testing.expect(f.ctx.find_tag("inline_diff_sel_pill") != null);

    try f.renderer.click_tag(f.ctx, "inline_sel_comment");
    _ = try f.frame();
    _ = try f.frame();
    try testing.expect(f.ctx.find_tag("inline_diff_comment_modal") != null);

    try f.renderer.click_tag(f.ctx, "inline_comment_add");
    _ = try f.frame();
    const ev = f.view.take_inline_diff_comment() orelse return error.MissingCommentEvent;
    try testing.expectEqualStrings("ui/a.zig", ev.path());
    try testing.expectEqual(@as(u32, 42), ev.start_line);
    try testing.expectEqual(@as(u32, 44), ev.end_line);
    try testing.expect(std.mem.find(u8, ev.code(), "const keep = 1;") != null);
    try testing.expect(std.mem.find(u8, ev.code(), "extra;") != null);
}

test "timeline enhanced code block: gutter persists across scroll and wrapped lines never clip" {
    var body: std.Io.Writer.Allocating = .init(gpa);
    defer body.deinit();
    try body.writer.writeAll("```zig\n");
    for (1..31) |n| {
        if (n == 1) {
            try body.writer.writeAll("const very_long_wrapped_identifier_that_must_wrap_");
            try body.writer.writeAll("cleanly_inside_the_gutter_width = 1234567890;\n");
        } else {
            try body.writer.print("const line_{d} = {d};\n", .{ n, n });
        }
    }
    try body.writer.writeAll("```\n");

    var f = try MarkdownFrame.init(body.written());
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 480, .height = 240 }, 1);
    f.wrap_lines = true;
    _ = try f.frame();
    try f.renderer.push(.{ .wheel = .{
        .position = .{ .x = 200, .y = 120 },
        .delta = .{ .x = 0, .y = -40 },
    } });
    _ = try f.frame();
    const top_frame = try f.frame();
    const fence_id = f.ctx.find_tag("markdown_fence") orelse return error.TagNotFound;
    const fence_box = f.ctx.box_of(fence_id) orelse return error.TagNotFound;
    // Wrapped code pieces must fit strictly inside the fence card right edge.
    for (top_frame.commands) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < fence_box.y or cmd.box.y >= fence_box.y + fence_box.height) continue;
        try testing.expect(cmd.box.x + cmd.box.width <= fence_box.x + fence_box.width + 0.5);
    }
    const ln1_box = try label_box(&top_frame, "1");

    // Scroll down past the `.language` header: gutter stays visible with real source line numbers.
    try f.renderer.push(.{ .wheel = .{
        .position = .{ .x = 200, .y = 120 },
        .delta = .{ .x = 0, .y = 12 },
    } });
    _ = try f.frame();
    const scrolled = try f.frame();
    const scrolled_rec = f.renderer.recorded();
    try testing.expect(std.mem.find(u8, scrolled_rec, "color=line_number \"15\"") != null);
    const ln15_box = try label_box(&scrolled, "15");
    try testing.expectApproxEqAbs(ln1_box.x + ln1_box.width, ln15_box.x + ln15_box.width, 1.0);
}

test "timeline scroll: fx2_heights refreshes when set_open clears script_raw" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 30 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 900, .height = 700 }, 1);
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":2},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed","data":{"text":"run"}},
        \\ {"id":"cm1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":"return {ok=true, count=3}"},
        \\   "output":"ok: true\ncount: 3\nitems[3]{name,status}:\n  a,ok\n  b,ok\n  c,ok\n",
        \\   "x-ymir/call_id":"c1"
        \\ }}
        \\]}
    ;
    try f.load(json);
    f.view.groups_open.set(1);
    f.view.set_open(1, true);
    _ = try f.frame();
    try testing.expect(f.view.fx2_heights.get(1) != null);

    // Toggle raw mode via the Raw fx2 button -> fx2_heights drops entry for row 1.
    try click(&f, try label_center(&try f.frame(), "Raw fx2"));
    _ = try f.frame();
    try testing.expect(f.view.fx2_heights.get(1) == null);

    // Close and reopen via set_open (clears script_raw) -> bumps epoch & fx2_heights.
    f.view.set_open(1, false);
    _ = try f.frame();
    f.view.set_open(1, true);
    _ = try f.frame();
    try testing.expect(f.view.fx2_heights.get(1) != null);
}

test "timeline workbench v2: bulk multi-file codemode diffs render bar and toggle file sections" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 40 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 900, .height = 800 }, 1);
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":2},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\  "data":{"text":"edit two"}},
        \\ {"id":"cm1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":"edit{path=\"a.zig\"}\nedit{path=\"b.zig\"}"},
        \\   "output":"ok: true","x-ymir/call_id":"c1",
        \\   "result":{"nestedCalls":{"calls":[
        \\     {"id":"c1/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},
        \\      "details":{"patch":"@@ -1,2 +1,2 @@\n-old_a\n+new_a\n"}},
        \\     {"id":"c1/2","name":"edit","status":"ok","arguments":{"path":"b.zig"},
        \\      "details":{"patch":"@@ -1,2 +1,2 @@\n-old_b\n+new_b\n"}}
        \\   ],"complete":true}}
        \\ }}
        \\]}
    ;
    try f.load(json);
    f.view.groups_open.set(1);
    f.view.set_open(1, true);
    const rec = try f.record();
    try testing.expect(std.mem.find(u8, rec, "\"2 files modified\"") != null);
    try testing.expect(std.mem.find(u8, rec, "\"a.zig\"") != null);
    try testing.expect(std.mem.find(u8, rec, "\"b.zig\"") != null);
    // First file is expanded by default, second file is collapsed.
    try testing.expect(std.mem.find(u8, rec, "\"new_a\"") != null);
    try testing.expect(std.mem.find(u8, rec, "\"new_b\"") == null);
    // Clicking second file header expands b.zig.
    try click(&f, try label_center(&try f.frame(), "b.zig"));
    const after_b = try f.record();
    try testing.expect(std.mem.find(u8, after_b, "\"new_b\"") != null);
    // Clicking Collapse all collapses both files.
    try click(&f, try label_center(&try f.frame(), "▾ Collapse all"));
    const collapsed = try f.record();
    try testing.expect(std.mem.find(u8, collapsed, "\"new_a\"") == null);
    try testing.expect(std.mem.find(u8, collapsed, "\"new_b\"") == null);
}

test "timeline workbench v2: SubagentEventCard Open transcript selects subagent index" {
    var f = try notice_frame_at(
        "[ymir_subagent completed] **reviewer** (runId `yw_99`)\\nAll good",
        640,
    );
    defer f.deinit();
    f.subagents = &.{.{ .index = 7, .run_id = "yw_99", .agent = "reviewer" }};
    _ = try f.record();
    try click(&f, try label_center(&try f.frame(), "Open transcript ↗"));
    try testing.expectEqual(@as(?u32, 7), f.view.take_open_subagent());
}
test "timeline workbench v2: standalone non-script multi-file patch shows all files" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 40 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 900, .height = 800 }, 1);
    const patch = "=a.zig\n@@ -1,1 +1,1 @@\n-old_a\n+new_a\n" ++
        "=b.zig\n@@ -1,1 +1,1 @@\n-old_b\n+new_b\n";
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try json.writer.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":2},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\  "data":{"text":"patch two"}},
        \\ {"id":"e1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"edit","args":{"path":"a.zig"},"output":"ok","result":{"patch":
    );
    var jw: std.json.Stringify = .{ .writer = &json.writer };
    try jw.write(patch);
    try json.writer.writeAll("}}}]}");

    try f.load(json.written());
    f.view.groups_open.set(1);
    f.view.set_open(1, true);
    const rec = try f.record();
    // Standalone non-script tools must not hide files 1..N behind script-only bulk bars.
    try testing.expect(std.mem.find(u8, rec, "\"a.zig\"") != null);
    try testing.expect(std.mem.find(u8, rec, "\"b.zig\"") != null);
    try testing.expect(std.mem.find(u8, rec, "\"new_a\"") != null);
    try testing.expect(std.mem.find(u8, rec, "\"new_b\"") != null);
}

test "timeline scroll: Choices.exchange invalidates height caches and resets inline diff sel" {
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    var saved: timeline_view.Choices = .{};
    defer saved.deinit(gpa);

    view.fx2_heights_key = 12345;
    view.notice_card_heights_key = 67890;
    const raw_ep = view.script_raw_epoch;
    const notice_ep = view.notice_card_epoch;
    view.inline_diff_sel.begin_drag(3, "a.zig", 1, 10);
    try view.bulk_diff_open.put(gpa, .{ .row = 3, .start = 4 }, false);

    saved.exchange(&view);

    try testing.expectEqual(@as(u64, 0), view.fx2_heights_key);
    try testing.expectEqual(@as(u64, 0), view.notice_card_heights_key);
    try testing.expect(view.script_raw_epoch != raw_ep);
    try testing.expect(view.notice_card_epoch != notice_ep);
    try testing.expect(!view.inline_diff_sel.active);
    try testing.expectEqual(@as(usize, 0), view.bulk_diff_open.count());
    const saved_b = saved.bulk_diff_open.get(.{ .row = 3, .start = 4 });
    try testing.expectEqual(@as(?bool, false), saved_b);
}

test "timeline workbench v2: bulk diff Open Diff Dock resolves first patch_path safely" {
    var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 40 };
    defer f.deinit();
    f.renderer.frame_metrics = .pixels(.{ .width = 900, .height = 800 }, 1);
    const pad: [1100]u8 = @splat('x');
    const long_lua = "-- " ++ pad ++ "\nedit{path=\"first.zig\"}\n";
    var json: std.Io.Writer.Allocating = .init(gpa);
    defer json.deinit();
    try json.writer.writeAll(
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":2},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed",
        \\  "data":{"text":"bulk"}},
        \\ {"id":"c1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":
    );
    var jw: std.json.Stringify = .{ .writer = &json.writer };
    try jw.write(long_lua);
    try json.writer.writeAll(
        \\},"output":"ok: true","x-ymir/call_id":"c1",
        \\   "result":{"nestedCalls":{"calls":[
        \\     {"id":"c1/1","name":"edit","status":"ok","arguments":{"path":"first.zig"},
        \\      "details":{"patch":"@@ -1,2 +1,2 @@\n-old1\n+new1\n"}},
        \\     {"id":"c1/2","name":"edit","status":"ok","arguments":{"path":"second.zig"},
        \\      "details":{"patch":"@@ -1,2 +1,2 @@\n-old2\n+new2\n"}}
        \\   ],"complete":true}}
        \\ }}]}
    );

    try f.load(json.written());
    f.view.groups_open.set(1);
    f.view.set_open(1, true);
    _ = try f.record();
    try click(&f, try label_center(&try f.frame(), "Open Diff Dock ↗"));
    const opened = f.view.take_source() orelse return error.ExpectedOpenedSource;
    try testing.expectEqualStrings("first.zig", opened.path);
    try testing.expectEqual(@as(u32, 1), opened.line);
}

test "timeline workbench v2: open codemode card orders Lua above inline diff above output with uniform code pitch" {
    var f = try init_patch_script();
    defer f.deinit();
    try open_group(&f);
    try click(&f, try Testing.center_of(f.ctx, "script_head"));
    const open = try f.frame();

    // Section order: Header -> Lua Code -> Inline Diff -> Output
    const y_lua = (try label_center(&open, "local")).y;
    const y_diff = (try label_center(&open, "x1")).y;
    const y_out = (try label_center(&open, "Build Summary: 3 of 3 steps")).y;
    try testing.expect(y_lua < y_diff);
    try testing.expect(y_diff < y_out);

    // Uniform line pitch between line 0 (`edit{...}`) and line 1 (`local b = 2`), no extra blank gap.
    const y_l0 = (try label_center(&open, "edit")).y;
    const pitch = y_lua - y_l0;
    try testing.expectApproxEqAbs(@as(f32, 20), pitch, 2.0);
}

test "timeline workbench v2: inline diff footer counts code lines accurately across multi-hunk and collapsed bulk diffs" {
    // 1. Single-file multi-hunk diff with a second `@@` hunk in the hidden tail (22 shown, 8 hidden = 30 code lines).
    {
        var patch: std.ArrayList(u8) = .empty;
        defer patch.deinit(gpa);
        try patch.appendSlice(gpa, "@@ -1,22 +1,22 @@\\n");
        for (1..23) |n| try patch.print(gpa, "+a{d}\\n", .{n});
        try patch.appendSlice(gpa, "@@ -50,8 +50,8 @@\\n");
        for (23..31) |n| try patch.print(gpa, "+a{d}\\n", .{n});
        var fields: std.ArrayList(u8) = .empty;
        defer fields.deinit(gpa);
        try fields.print(gpa, "\"args\":{{\"code\":\"edit{{path=\\\"a.zig\\\"}}\"}},\"output\":\"ok: true\"," ++
            "\"x-ymir/call_id\":\"c_mh\",\"result\":{{\"nestedCalls\":{{\"calls\":[" ++
            "{{\"id\":\"c_mh/1\",\"name\":\"edit\",\"status\":\"ok\"," ++
            "\"arguments\":{{\"path\":\"a.zig\"}},\"details\":{{\"patch\":\"{s}\"}}}}]," ++
            "\"complete\":true}}}}", .{patch.items});
        var f = try MarkdownFrame.init_tool("codemode", fields.items, "completed");
        defer f.deinit();
        f.renderer.deinit();
        f.renderer = .init(gpa, .pixels(.{ .width = 640, .height = 1600 }, 1));
        f.lines = 80;
        try open_group(&f);
        const rec = try f.record();
        try testing.expect(std.mem.find(u8, rec, "\"Showing 22 of 30 lines\"") != null);
        try testing.expect(std.mem.find(u8, rec, "\"▾ Show all 30 lines\"") != null);
    }

    // 2. Collapsed 3-file bulk diff: file 0 has 30 code lines (23 shown, 7 hidden), files 1 & 2 are closed.
    {
        var p0: std.ArrayList(u8) = .empty;
        defer p0.deinit(gpa);
        try p0.appendSlice(gpa, "@@ -50,30 +50,30 @@\\n");
        for (1..31) |n| try p0.print(gpa, "+f0_{d}\\n", .{n});
        var p1: std.ArrayList(u8) = .empty;
        defer p1.deinit(gpa);
        try p1.appendSlice(gpa, "@@ -1,40 +1,40 @@\\n");
        for (1..41) |n| try p1.print(gpa, "+f1_{d}\\n", .{n});
        var fields: std.ArrayList(u8) = .empty;
        defer fields.deinit(gpa);
        try fields.print(gpa, "\"args\":{{\"code\":\"edit{{path=\\\"a.zig\\\"}}\"}},\"output\":\"ok: true\"," ++
            "\"x-ymir/call_id\":\"c_bk\",\"result\":{{\"nestedCalls\":{{\"calls\":[" ++
            "{{\"id\":\"c_bk/1\",\"name\":\"edit\",\"status\":\"ok\",\"arguments\":{{\"path\":\"a.zig\"}},\"details\":{{\"patch\":\"{s}\"}}}}," ++
            "{{\"id\":\"c_bk/2\",\"name\":\"edit\",\"status\":\"ok\",\"arguments\":{{\"path\":\"b.zig\"}},\"details\":{{\"patch\":\"{s}\"}}}}," ++
            "{{\"id\":\"c_bk/3\",\"name\":\"edit\",\"status\":\"ok\",\"arguments\":{{\"path\":\"c.zig\"}},\"details\":{{\"patch\":\"@@ -1,1 +1,1 @@\\n+f2_1\\n\"}}}}" ++
            "],\"complete\":true}}}}", .{ p0.items, p1.items });
        var f = try MarkdownFrame.init_tool("codemode", fields.items, "completed");
        defer f.deinit();
        f.renderer.deinit();
        f.renderer = .init(gpa, .pixels(.{ .width = 800, .height = 1600 }, 1));
        f.lines = 80;
        try open_group(&f);
        const rec = try f.record();
        try testing.expect(std.mem.find(u8, rec, "\"Showing 23 of 30 lines\"") != null);
        try testing.expect(std.mem.find(u8, rec, "\"▾ Show all 30 lines\"") != null);
        try testing.expect(std.mem.find(u8, rec, "\"+30\"") != null);

        // Shrink viewport so `.bulk_diff_bar` scrolls off-screen above `first`:
        // footer must still keep open-file stats (+30, not +71) and open `a.zig` at line 1.
        f.renderer.deinit();
        f.renderer = .init(gpa, .pixels(.{ .width = 800, .height = 360 }, 1));
        f.lines = 18;
        const scrolled_rec = try f.record();
        try testing.expect(std.mem.find(u8, scrolled_rec, "3 files changed") == null);
        try testing.expect(std.mem.find(u8, scrolled_rec, "\"Showing 23 of 30 lines\"") != null);
        try testing.expect(std.mem.find(u8, scrolled_rec, "\"+30\"") != null);
        try testing.expect(std.mem.find(u8, scrolled_rec, "\"+71\"") == null);
        try click(&f, try Testing.center_of(f.ctx, "cm_diff_foot_open"));
        const opened = f.view.take_source() orelse return error.ExpectedOpenedSource;
        try testing.expectEqualStrings("a.zig", opened.path);
        try testing.expectEqual(@as(u32, 1), opened.line);
    }
}

test "timeline workbench v2: selected diff add/remove line numbers use accent_text and light preset uses theme diff ink" {
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":2},"items":[
        \\ {"id":"u1","turn":"t1","kind":"user_message","status":"completed","data":{"text":"diff"}},
        \\ {"id":"c1","turn":"t1","kind":"tool_call","status":"completed","data":{
        \\   "tool":"codemode","args":{"code":"edit{path=\"a.zig\"}"},"output":"ok: true",
        \\   "x-ymir/call_id":"c1","result":{"nestedCalls":{"calls":[
        \\     {"id":"c1/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},
        \\      "details":{"patch":"@@ -10,2 +10,2 @@\n-old_line\n+new_line\n"}}
        \\   ],"complete":true}}
        \\ }}]}
    ;
    // 1. Dark Targino preset: unselected add/remove line numbers use theme diff inks,
    //    and clicking either removed or added gutter switches its line number to accent_text.
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 40 };
        defer f.deinit();
        f.ctx.options.theme = titan.themes.theme(.targino);
        f.renderer.frame_metrics = .pixels(.{ .width = 640, .height = 600 }, 1);
        try f.load(json);
        f.view.groups_open.set(1);
        var rest_frame = try f.frame();
        var saw_dark_remove = false;
        var saw_dark_add = false;
        const targino = titan.themes.theme(.targino);
        for (rest_frame.commands) |cmd| {
            if (cmd.kind != .text or cmd.data == .none) continue;
            const txt = rest_frame.bytes(cmd.kind.text.text);
            if (!std.mem.eql(u8, txt, "10")) continue;
            const ink = f.ctx.data.items[@backingInt(cmd.data)].ink_override orelse continue;
            if (targino.diff_remove_ink) |want| {
                if (std.meta.eql(ink, want)) saw_dark_remove = true;
            }
            if (targino.diff_add_ink) |want| {
                if (std.meta.eql(ink, want)) saw_dark_add = true;
            }
        }
        try testing.expect(saw_dark_remove);
        try testing.expect(saw_dark_add);

        // Select first line-10 gutter (.diff_remove) -> accent_text.
        try click(&f, try label_center(&rest_frame, "10"));
        const sel_remove = try f.record();
        try testing.expect(std.mem.find(u8, sel_remove, "color=accent_text \"10\"") != null);
    }

    // 2. Light preset (`tone == .light`): unselected add/remove line numbers use light diff inks.
    {
        var f: MarkdownFrame = .{ .ctx = try Context.create(gpa, .{}), .lines = 40 };
        defer f.deinit();
        const light = titan.themes.theme(.github_light);
        try testing.expectEqual(.light, light.tone);
        f.ctx.options.theme = light;
        f.renderer.frame_metrics = .pixels(.{ .width = 640, .height = 600 }, 1);
        try f.load(json);
        f.view.groups_open.set(1);
        const light_frame = try f.frame();
        const want_add = light.diff_add_ink orelse titan.command.Rgba{ .r = 0x15, .g = 0x80, .b = 0x3d, .a = 255 };
        const want_rem = light.diff_remove_ink orelse titan.command.Rgba{ .r = 0xb9, .g = 0x1c, .b = 0x1c, .a = 255 };
        var saw_light_remove = false;
        var saw_light_add = false;
        for (light_frame.commands) |cmd| {
            if (cmd.kind != .text or cmd.data == .none) continue;
            const txt = light_frame.bytes(cmd.kind.text.text);
            if (!std.mem.eql(u8, txt, "10")) continue;
            const ink = f.ctx.data.items[@backingInt(cmd.data)].ink_override orelse continue;
            if (std.meta.eql(ink, want_rem)) saw_light_remove = true;
            if (std.meta.eql(ink, want_add)) saw_light_add = true;
        }
        try testing.expect(saw_light_remove);
        try testing.expect(saw_light_add);
    }
}
