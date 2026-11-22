//! The app screens through the ymui testing renderer, in both metric sets: the sidebar at a
//! wide and a narrow width and Ctrl+B on each, the sidebar keys, and the timeline of a fixed
//! snapshot with markdown, nested tool calls and an open call, and the patches of edits.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const timeline_view = @import("timeline_view.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const Metrics = ymui.Metrics;
const App = app_file.App;
const gpa = testing.allocator;

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .running },
    .{ .id = "s_beta", .status = .idle },
    .{ .id = "s_gamma", .title = "Write the docs", .status = .interrupted },
};

const cells_wide: Metrics = .cells(120, 10);
const cells_narrow: Metrics = .cells(80, 10);
const pixels_wide: Metrics = .pixels(.{ .width = 1000, .height = 200 }, 1);
const pixels_narrow: Metrics = .pixels(.{ .width = 700, .height = 200 }, 1);

/// The frame record must equal the golden file `testdata/NAME`.
fn expect_golden(comptime name: []const u8, actual: []const u8) !void {
    try std.testing.expectEqualStrings(@embedFile("testdata/" ++ name), actual);
}

/// The app with the fixed session list; `s_beta` is open.
fn fixed_app(app: *App) !void {
    app.* = .init(gpa);
    errdefer app.deinit();
    try app.set_sessions(&sessions);
    try app.set_current("s_beta");
}

const ctrl_b: ymui.event.Data = .{ .key = .{ .code = .codepoint, .codepoint = 'b', .mods = .{ .ctrl = true } } };

/// The record of the sidebar frame at `frame_metrics`, after Ctrl+B when `toggle`.
fn sidebar_frame(comptime name: []const u8, frame_metrics: Metrics, toggle: bool) !void {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    const shown = app.sidebar_visible(&frame_metrics);
    if (toggle) {
        try t.push(ctrl_b);
        _ = try t.settle(ctx, &app);
        try testing.expectEqual(!shown, app.sidebar_visible(&frame_metrics));
    }
    try testing.expectEqual(shown != toggle, ctx.find_tag("sidebar") != null);
    try expect_golden(name, t.recorded());
}

test "app sidebar: a wide frame shows it, in cells" {
    try sidebar_frame("sidebar_wide_cells.txt", cells_wide, false);
}

test "app sidebar: a narrow frame hides it, in cells" {
    try sidebar_frame("sidebar_narrow_cells.txt", cells_narrow, false);
}

test "app sidebar: Ctrl+B hides it in a wide frame, in cells" {
    try sidebar_frame("sidebar_wide_toggle_cells.txt", cells_wide, true);
}

test "app sidebar: Ctrl+B shows it in a narrow frame, in cells" {
    try sidebar_frame("sidebar_narrow_toggle_cells.txt", cells_narrow, true);
}

test "app sidebar: a wide frame shows it, in pixels" {
    try sidebar_frame("sidebar_wide_pixels.txt", pixels_wide, false);
}

test "app sidebar: a narrow frame hides it, in pixels" {
    try sidebar_frame("sidebar_narrow_pixels.txt", pixels_narrow, false);
}

test "app sidebar: Ctrl+B hides it in a wide frame, in pixels" {
    try sidebar_frame("sidebar_wide_toggle_pixels.txt", pixels_wide, true);
}

test "app sidebar: Ctrl+B shows it in a narrow frame, in pixels" {
    try sidebar_frame("sidebar_narrow_toggle_pixels.txt", pixels_narrow, true);
}

test "app sidebar: Up and Down select in range, Enter opens, n makes a session" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, cells_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    // The open session is selected.
    try testing.expectEqual(1, app.selected);
    try testing.expect(app.is_current(1));
    try t.press_key(.up, .{});
    try t.press_key(.up, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(0, app.selected);
    for (0..4) |_| try t.press_key(.down, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(2, app.selected);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());

    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.create, app.take_intent());
    // The new session's prompt goes to the composer; Tab gives the keys back to the sidebar.
    try testing.expectEqual(app_file.Pane.composer, app.focus);
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.sidebar, app.focus);

    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .open = 2 }, app.take_intent());
    try testing.expectEqual(app_file.Pane.composer, app.focus);

    // In the composer `n` is text, not a command; Tab gives the keys back to the sidebar.
    try t.type_char('n');
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent.none, app.take_intent());
    try testing.expectEqualStrings("n", app.composer.text());
    try t.press_key(.tab, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Pane.sidebar, app.focus);
}

test "app sidebar: a click on a row opens its session" {
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, pixels_wide);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "session_0");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(app_file.Intent{ .open = 0 }, app.take_intent());
    try testing.expectEqual(0, app.selected);
}

test "app sidebar: the list refuses more sessions than its limit and a long id" {
    var app: App = .init(gpa);
    defer app.deinit();
    const many = try gpa.alloc(wire.SessionSummary, app_file.SESSIONS_MAX + 1);
    defer gpa.free(many);
    @memset(many, .{ .id = "s_1", .status = .idle });
    try testing.expectError(error.TooManySessions, app.set_sessions(many));
    const long_id = "s_" ++ @as([app_file.SESSION_ID_BYTES_MAX]u8, @splat('x'));
    try testing.expectError(error.SessionIdTooLong, app.set_sessions(&.{.{ .id = long_id, .status = .idle }}));
    try testing.expectError(error.SessionIdTooLong, app.set_current(long_id));
}

/// A session with a user message, an agent message with a code block, a tool call with a
/// nested call, and a notice.
const snapshot_json =
    \\{"snapshot_seq":9,"session":{"id":"s_beta","status":"idle","last_seq":9},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Run the tests\nand fix them"}},
    \\  {"id":"i_2","kind":"agent_message","status":"completed","data":{"text":"I run them:\n```zig\nzig build test\n```\nDone."}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"script","args":{"code":"x"},"output":"two\nlines","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"failed","data":{"tool":"bash","args":{"command":"false"},"parent":"i_3","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_5","kind":"notice","status":"completed","data":{"level":"info","text":"Context folded"}}
    \\ ]}
;

test "app timeline: messages, a code block, nested tool rows, and Enter opens a call" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, snapshot_json, .{ .ignore_unknown_fields = true });
    try app.timeline.load(arena, snapshot);
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, .cells(80, 16));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden("timeline_cells.txt", t.recorded());

    // Up from the end reaches the notice, then the nested call, then its parent.
    for (0..3) |_| try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 2), app.view.cursor);
    try testing.expect(app.view.open.isSet(2));
    try expect_golden("timeline_open_cells.txt", t.recorded());

    // Enter on a message opens nothing; End follows the end again.
    try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    try t.press_key(.end, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.view.open.isSet(1));
    try testing.expectEqual(@as(?u32, null), app.view.cursor);
}

/// An edit call with two changes (9 diff lines), a failed edit, and a file change with a
/// unified diff.
const diff_snapshot_json =
    \\{"snapshot_seq":4,"session":{"id":"s_beta","status":"idle","last_seq":4},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Rename them"}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"a.zig","edits":[
    \\   {"oldText":"const a = 1;\nconst b = 2;","newText":"const alpha = 1;\nconst beta = 2;"},
    \\   {"oldText":"fn f() void {}\nfn g() void {}\n","newText":"fn first() void {}\nfn second() void {}\nfn third() void {}\n"}]},
    \\   "output":"Edited a.zig (2 changes)","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_3","kind":"tool_call","status":"failed","data":{"tool":"edit","args":{"path":"b.zig","oldText":"x","newText":"y"},
    \\   "error":"oldText not found","x-ymir/call_id":"c_2"}},
    \\  {"id":"i_4","kind":"file_change","status":"completed","data":{"path":"c.zig","kind":"modify",
    \\   "diff":"--- a/c.zig\n+++ b/c.zig\n@@ -1 +1 @@\n-old\n+new"}}
    \\ ]}
;

/// The frames of the diff snapshot at `frame_metrics`: closed, then Enter on the edit row.
fn diff_frames(
    comptime closed_name: []const u8,
    comptime open_name: []const u8,
    frame_metrics: Metrics,
) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = diff_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    app.focus = .timeline;
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden(closed_name, t.recorded());

    for (0..3) |_| try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(@as(?u32, 1), app.view.cursor);
    try expect_golden(open_name, t.recorded());
}

test "app timeline: an edit's diff block shows 8 lines and Enter shows all, in cells" {
    try diff_frames("timeline_diff_cells.txt", "timeline_diff_open_cells.txt", .cells(80, 24));
}

test "app timeline: an edit's diff block shows 8 lines and Enter shows all, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 480 }, 1);
    try diff_frames("timeline_diff_pixels.txt", "timeline_diff_open_pixels.txt", frame_metrics);
}

/// A codemode call with a 9-line script and the edit call it ran.
const script_snapshot_json =
    \\{"snapshot_seq":3,"session":{"id":"s_beta","status":"idle","last_seq":3},
    \\ "items":[
    \\  {"id":"i_1","kind":"tool_call","status":"completed","data":{"tool":"codemode","args":{"code":
    \\   "-- rename in two files\nlocal paths = {\"a.zig\", 'b.zig'}\nfor i = 1, #paths do\n  tools.edit{path = paths[i], oldText = \"x\", newText = [[y\nz]]}\nend\n--[==[ a long\ncomment ]==] return 0x1F + 2.5e3\ntext(\"done\")\n"},
    \\   "output":"done","x-ymir/call_id":"c_1"}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"a.zig","oldText":"x","newText":"y\nz"},
    \\   "parent":"i_1","x-ymir/call_id":"c_1/1"}}
    \\ ]}
;

fn script_frame(comptime name: []const u8, frame_metrics: Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = script_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden(name, t.recorded());
}

test "app timeline: a codemode call shows its script in Lua colors and its edit's diff, in cells" {
    try script_frame("timeline_script_cells.txt", .cells(80, 20));
}

test "app timeline: a codemode call shows its script in Lua colors and its edit's diff, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 400 }, 1);
    try script_frame("timeline_script_pixels.txt", frame_metrics);
}

/// A codemode call with two nested patches (the second one cut, one more change omitted) and
/// the nested edit item the patch covers, a direct edit with its patch, and an edit with no
/// patch (an older server): its arguments' changes.
const patch_snapshot_json =
    \\{"snapshot_seq":5,"session":{"id":"s_beta","status":"idle","last_seq":5},
    \\ "items":[
    \\  {"id":"i_1","kind":"user_message","status":"completed","data":{"text":"Change them"}},
    \\  {"id":"i_2","kind":"tool_call","status":"completed","data":{"tool":"codemode",
    \\   "args":{"code":"tools.edit{path=\"a.zig\",oldText=\"one\",newText=\"two\"}\ntools.write{path=\"b.zig\",content=\"x\"}"},
    \\   "output":"done","x-ymir/call_id":"c_1","x-ymir/nested":{"calls":[
    \\    {"id":"c_1/1","name":"edit","status":"ok","arguments":{"path":"a.zig"},
    \\     "details":{"patch":"@@ -1,3 +1,3 @@\n const a = 0;\n-const b = one;\n+const b = two;\n const c = 2;\n"}},
    \\    {"id":"c_1/2","name":"write","status":"ok","arguments":{"path":"b.zig"},
    \\     "details":{"patch":"@@ -0,0 +1,5 @@\n+x1\n+x2\n\\ patch cut: 3 more lines not shown\n"}}],
    \\   "complete":false,"omitted":1}}},
    \\  {"id":"i_3","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"a.zig","oldText":"one","newText":"two"},
    \\   "result":{"path":"a.zig","edits":1,"line":2,"patch":"@@ -1,3 +1,3 @@\n const a = 0;\n-const b = one;\n+const b = two;\n const c = 2;\n"},
    \\   "parent":"i_2","x-ymir/call_id":"c_1/1"}},
    \\  {"id":"i_4","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"c.zig","oldText":"old","newText":"new"},
    \\   "output":"Edited c.zig","result":{"path":"c.zig","edits":1,"line":4,"patch":"@@ -3,3 +3,3 @@\n fn f() void {\n-    old();\n+    new();\n }\n"},
    \\   "x-ymir/call_id":"c_2"}},
    \\  {"id":"i_5","kind":"tool_call","status":"completed","data":{"tool":"edit","args":{"path":"d.zig","oldText":"x","newText":"y"},
    \\   "output":"Edited d.zig","x-ymir/call_id":"c_3"}}
    \\ ]}
;

fn patch_frame(comptime name: []const u8, frame_metrics: Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = patch_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden(name, t.recorded());
}

test "app timeline: the patches of a script, of a direct edit, and the fallback, in cells" {
    try patch_frame("timeline_patch_cells.txt", .cells(80, 32));
}

test "app timeline: the patches of a script, of a direct edit, and the fallback, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 640 }, 1);
    try patch_frame("timeline_patch_pixels.txt", frame_metrics);
}

test "app timeline: a closed patch shows its first lines and a count; an open one shows all" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var patch: std.ArrayList(u8) = .empty;
    try patch.appendSlice(arena, "@@ -0,0 +1,29 @@\\n");
    for (0..29) |_| try patch.appendSlice(arena, "+x\\n");
    const json = try std.fmt.allocPrint(arena,
        \\{{"snapshot_seq":1,"session":{{"id":"s","status":"idle","last_seq":1}},"items":[
        \\ {{"id":"i_1","kind":"tool_call","status":"completed","data":{{"tool":"write",
        \\  "args":{{"path":"a"}},"result":{{"patch":"{s}"}}}}}}]}}
    , .{patch.items});
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    var timeline: ymir_client.timeline.Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, snapshot);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    for ([_]bool{ false, true }) |open| {
        view.open.setValue(0, open);
        try view.build(gpa, &timeline);
        var shown: u32 = 0;
        var hidden: u32 = 0;
        for (view.lines.items) |line| {
            if (line.patch) shown += 1;
            if (line.kind == .more) hidden += line.len;
        }
        // 30 lines: the hunk header and 29 added lines.
        const shown_want: u32 = if (open) 30 else timeline_view.PATCH_LINES_COLLAPSED;
        try testing.expectEqual(shown_want, shown);
        try testing.expectEqual(30 - shown_want, hidden);
    }
}

test "app timeline: each line of a failed message's error shows, in its order" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const json =
        \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
        \\ {"id":"i_1","kind":"agent_message","status":"failed","data":{"text":"",
        \\  "x-ymir/error":"No model is set.\nType /, choose model.\n\nSet YMIR_MODEL."}}]}
    ;
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    var timeline: ymir_client.timeline.Timeline = .init(gpa);
    defer timeline.deinit();
    try timeline.load(arena, snapshot);
    var view: timeline_view.View = .{};
    defer view.deinit(gpa);
    try view.build(gpa, &timeline);
    const extra = timeline.row(0).extra;
    var shown: std.ArrayList([]const u8) = .empty;
    for (view.lines.items) |line| {
        if (line.kind == .failure) try shown.append(arena, extra[line.start..][0..line.len]);
    }
    // The empty line between two parts does not show.
    try testing.expectEqual(@as(usize, 3), shown.items.len);
    try testing.expectEqualStrings("No model is set.", shown.items[0]);
    try testing.expectEqualStrings("Type /, choose model.", shown.items[1]);
    try testing.expectEqualStrings("Set YMIR_MODEL.", shown.items[2]);
}

/// An agent message with each part of the markdown subset.
const markdown_snapshot_json =
    \\{"snapshot_seq":1,"session":{"id":"s_beta","status":"idle","last_seq":1},
    \\ "items":[
    \\  {"id":"i_1","kind":"agent_message","status":"completed","data":{"text":
    \\   "# Plan\n## Steps\n### Notes\n- Run `zig build` **now**\n  * see [the docs](https://ziglang.org)\n2. done\nA `**not bold**` and an open `tick\n```\n# not a heading\n```"}}
    \\ ]}
;

fn markdown_frame(comptime name: []const u8, frame_metrics: Metrics) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var app: App = undefined;
    try fixed_app(&app);
    defer app.deinit();
    const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
    const json = markdown_snapshot_json;
    const snapshot = try std.json.parseFromSliceLeaky(wire.Snapshot, arena, json, options);
    try app.timeline.load(arena, snapshot);
    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: Testing = .init(gpa, frame_metrics);
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try expect_golden(name, t.recorded());
}

test "app timeline: an agent message shows the markdown subset, in cells" {
    try markdown_frame("timeline_markdown_cells.txt", .cells(120, 16));
}

test "app timeline: an agent message shows the markdown subset, in pixels" {
    const frame_metrics: Metrics = .pixels(.{ .width = 800, .height = 400 }, 1);
    try markdown_frame("timeline_markdown_pixels.txt", frame_metrics);
}
