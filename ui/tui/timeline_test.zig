//! The timeline's sideways move through the TUI renderer: Left and Right move the blocks of the
//! cursor's row in the cells, the move stops at the longest line in view, and another row
//! under the cursor starts at the left again. The code spans of a row paint its cells in the
//! theme's colors of their roles.

const std = @import("std");
const ymui = @import("ymui");
const ymir_app = @import("ymir_app");
const ymir_client = @import("ymir_client");
const renderer_file = @import("renderer.zig");
const cells = @import("cells.zig");

const testing = std.testing;
const gpa = testing.allocator;
const wire = ymir_client.wire;
const App = ymir_app.App;
const Renderer = renderer_file.Renderer;
const SHIFT_STEP_COLUMNS = ymir_app.timeline_view.SHIFT_STEP_COLUMNS;

const COLS = 40;
const ROWS = 12;
/// Frames until the layout settles.
const SETTLE_FRAMES_MAX = 8;
/// The bytes of one row of text: a cell holds at most a few bytes.
const ROW_BYTES_MAX = COLS * cells.GRAPHEME_BYTES_MAX;

/// The added line of the diff: wider than the timeline.
const LONG = "abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";

/// A user message and a file change whose diff has a line of 63 bytes after its mark.
const snapshot_json =
    \\{"snapshot_seq":2,"session":{"id":"s_a","status":"idle","last_seq":2},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Change it"}},
    \\  {"id":"i_2","kind":"file_change","status":"completed","data":{"path":"c.zig","kind":"modify",
    \\   "diff":"@@ -1 +1 @@\n-old\n+
++ LONG ++
    \\"}}
    \\ ]}
;

const Run = struct {
    app: App,
    r: Renderer,
    ctx: *ymui.Context,
    arena_state: std.heap.ArenaAllocator,

    fn init(run: *Run, json: []const u8) !void {
        run.arena_state = .init(gpa);
        errdefer run.arena_state.deinit();
        run.app = .init(gpa);
        errdefer run.app.deinit();
        const sessions = [_]wire.SessionSummary{.{ .id = "s_a", .status = .idle }};
        try run.app.set_sessions(&sessions);
        try run.app.set_current("s_a");
        const arena = run.arena_state.allocator();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const snapshot =
            try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
        try run.app.timeline.load(arena, snapshot);
        run.app.focus = .timeline;
        try run.r.init(gpa, testing.io, COLS, ROWS, .{});
        errdefer run.r.deinit();
        run.ctx = try ymui.Context.create(gpa, .{});
        try run.settle();
    }

    fn deinit(run: *Run) void {
        run.ctx.destroy(gpa);
        run.r.deinit();
        run.app.deinit();
        run.arena_state.deinit();
    }

    fn settle(run: *Run) !void {
        for (0..SETTLE_FRAMES_MAX) |_| {
            const frame = try ymui.renderer.run_frame(run.ctx, &run.r, &run.app);
            if (frame.refresh == null) return;
        }
        return error.NotSettled;
    }

    fn press(run: *Run, code: ymui.event.KeyCode) !void {
        try run.r.event_list.append(gpa, .{ .key = .{ .code = code } });
        try run.settle();
    }

    /// The text of the front buffer's row `y`, with trailing blanks.
    fn row(run: *const Run, y: u16, out: *[ROW_BYTES_MAX]u8) []const u8 {
        const buffer = &run.r.front;
        var len: usize = 0;
        for (0..buffer.cols) |x| {
            const item = buffer.cell(@intCast(x), y);
            if (item.text == .tail) continue;
            var scratch: [4]u8 = undefined;
            const bytes = buffer.text_bytes(item.text, &scratch);
            @memcpy(out[len..][0..bytes.len], bytes);
            len += bytes.len;
        }
        return out[0..len];
    }

    /// A left press (and its release) on the screen row `y`.
    fn click(run: *Run, y: u16) !void {
        const position: ymui.metrics.Point = .{ .x = 10.5, .y = @as(f32, @floatFromInt(y)) + 0.5 };
        try run.r.event_list.append(gpa, .{ .mouse = .{
            .button = .left,
            .action = .press,
            .position = position,
        } });
        try run.r.event_list.append(gpa, .{ .mouse = .{
            .button = .left,
            .action = .release,
            .position = position,
        } });
        try run.settle();
    }

    /// The screen row whose text holds `needle`.
    fn row_with(run: *const Run, needle: []const u8) !u16 {
        var out: [ROW_BYTES_MAX]u8 = undefined;
        for (0..run.r.front.rows) |y| {
            if (std.mem.find(u8, run.row(@intCast(y), &out), needle) != null) return @intCast(y);
        }
        return error.LineNotShown;
    }

    /// The row of the added line: the one that starts with its mark after the indent.
    fn added_line(run: *const Run, out: *[ROW_BYTES_MAX]u8) ![]const u8 {
        for (0..run.r.front.rows) |y| {
            const text = run.row(@intCast(y), out);
            if (std.mem.startsWith(u8, text, "    +")) return text;
            const moved = std.mem.startsWith(u8, text, "    ") and
                std.mem.find(u8, text, "4567") != null;
            if (moved) return text;
        }
        return error.LineNotShown;
    }
};

test "tui timeline: Right shows the later columns of a long diff line" {
    var run: Run = undefined;
    try run.init(snapshot_json);
    defer run.deinit();
    var out: [ROW_BYTES_MAX]u8 = undefined;
    // Up puts the cursor on the file change: its line starts at the left, cut at the edge.
    try run.press(.up);
    try testing.expectEqual(@as(?u32, 1), run.app.view.cursor);
    try testing.expectEqualStrings("    +" ++ LONG[0 .. COLS - 6] ++ " ", try run.added_line(&out));
    // Right moves it by a step: the indent stays, the text starts at its ninth column.
    try run.press(.right);
    try testing.expectEqual(SHIFT_STEP_COLUMNS, run.app.view.shift);
    const shift = SHIFT_STEP_COLUMNS;
    const moved = "    " ++ ("+" ++ LONG)[shift..][0 .. COLS - 5] ++ " ";
    try testing.expectEqualStrings(moved, try run.added_line(&out));
    // Left moves it back.
    try run.press(.left);
    try testing.expectEqualStrings("    +" ++ LONG[0 .. COLS - 6] ++ " ", try run.added_line(&out));
}

test "tui timeline: a press on the moved row keeps the move; a press on another row resets it" {
    var run: Run = undefined;
    try run.init(snapshot_json);
    defer run.deinit();
    try run.press(.up);
    try run.press(.right);
    try testing.expectEqual(SHIFT_STEP_COLUMNS, run.app.view.shift);
    // A press on the diff line of the cursor's row: the same row, the move stays.
    try run.click(try run.row_with("0123"));
    try testing.expectEqual(@as(?u32, 1), run.app.view.cursor);
    try testing.expectEqual(SHIFT_STEP_COLUMNS, run.app.view.shift);
    // A press on the user message: another row, the move is gone.
    try run.click(try run.row_with("Change it"));
    try testing.expectEqual(@as(?u32, 0), run.app.view.cursor);
    try testing.expectEqual(0, run.app.view.shift);
}

test "tui timeline: the move stops when the longest line ends at the edge; another row starts at the left" {
    var run: Run = undefined;
    try run.init(snapshot_json);
    defer run.deinit();
    var out: [ROW_BYTES_MAX]u8 = undefined;
    try run.press(.up);
    for (0..10) |_| try run.press(.right);
    // The left and right insets take one column each from the visible width.
    try testing.expectEqual(@as(u32, 5 + LONG.len + 1 - COLS), run.app.view.shift);
    const text = try run.added_line(&out);
    try testing.expect(std.mem.endsWith(u8, text, "WXYZ "));
    // Up puts the cursor on the user message: the shift is gone.
    try run.press(.up);
    try testing.expectEqual(@as(?u32, 0), run.app.view.cursor);
    try testing.expectEqual(0, run.app.view.shift);
    try run.press(.down);
    try testing.expectEqualStrings("    +" ++ LONG[0 .. COLS - 6] ++ " ", try run.added_line(&out));
}

/// Two codemode calls with the same script shape: the first with its code spans (a keyword and a
/// number), the second with none (an older server, or a language with no grammar).
const code_snapshot_json =
    \\{"snapshot_seq":2,"session":{"id":"s_a","status":"idle","last_seq":2},
    \\ "items":[
    \\  {"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode",
    \\   "args":{"code":"local x = 1"},"output":"","x-ymir/call_id":"c_1",
    \\   "x-ymir/highlight":[{"field":"args.code","spans":[[0,5,1],[10,1,10]]}]}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"codemode",
    \\   "args":{"code":"local y = 2"},"output":"","x-ymir/call_id":"c_2"}}
    \\ ]}
;

test "tui timeline: a row's code spans paint the theme's role colors; a row with no spans is plain" {
    var run: Run = undefined;
    try run.init(code_snapshot_json);
    defer run.deinit();
    const theme = &run.ctx.options.theme;
    const text: cells.Color = rgb(theme.rgba(.text));
    const keyword: cells.Color = rgb(theme.code.get(.keyword));
    const number: cells.Color = rgb(theme.code.get(.number));
    try testing.expect(!std.meta.eql(text, keyword));
    try testing.expect(!std.meta.eql(text, number));
    try run.click(try run.row_with("Show Work"));
    // The inset and the script indent put its first character in column 4.
    const spans_row = try run.row_with("    local x = 1");
    const front = &run.r.front;
    for (4..9) |x| try testing.expectEqual(keyword, front.cell(@intCast(x), spans_row).style.fg);
    try testing.expectEqual(text, front.cell(10, spans_row).style.fg);
    try testing.expectEqual(number, front.cell(14, spans_row).style.fg);
    const plain_row = try run.row_with("    local y = 2");
    for (4..15) |x| try testing.expectEqual(text, front.cell(@intCast(x), plain_row).style.fg);
}

fn rgb(color: ymui.command.Rgba) cells.Color {
    return .rgb(color.r, color.g, color.b);
}
