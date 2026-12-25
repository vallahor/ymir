//! Exercise the public App frame and its normal input route in both renderer metrics.
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const app_file = @import("../../../app.zig");
const Index = @import("timeline_find_index.zig");
const t = std.testing;
const Testing = titan.testing.Testing;
const cells: titan.Metrics = .cells(110, 20);
const pixels: titan.Metrics = .pixels(.{ .width = 1040, .height = 560 }, 1);
fn repeat(comptime text: []const u8, comptime count: u32) [text.len * count]u8 {
    var bytes: [text.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(bytes[i * text.len ..][0..text.len], text);
    return bytes;
}

const items =
    \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"One one"}},
    \\{"id":"a","kind":"agent_message","status":"running","data":{"text":"**O**ne [link](secret)"}},
    \\{"id":"b","kind":"tool_call","status":"completed","data":{"tool":"read","output":"
++ repeat("line\\n", 45) ++ repeat("long column ", 100) ++ "ONE at end\"}}";
const prefix =
    \\{"snapshot_seq":1,"session":{"id":"s","status":"idle","last_seq":1},"items":[
;
const Screen = struct {
    app: app_file.App,
    ctx: *titan.Context,
    renderer: Testing,

    fn init(s: *Screen, metrics: titan.Metrics, json: []const u8) !void {
        s.app = .init(t.allocator);
        errdefer s.app.deinit();
        try s.app.set_current("s");
        s.app.focus = .composer;
        try s.load(json);
        s.ctx = try titan.Context.create(t.allocator, .{});
        errdefer s.ctx.destroy(t.allocator);
        s.renderer = .init(t.allocator, metrics);
        errdefer s.renderer.deinit();
        try s.frame();
    }

    fn load(s: *Screen, json: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(t.allocator);
        defer arena.deinit();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const model = try std.json.parseFromSliceLeaky(
            client.wire.Snapshot,
            arena.allocator(),
            json,
            options,
        );
        try s.app.timeline.load(arena.allocator(), model);
    }

    fn frame(s: *Screen) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
    }

    fn deinit(s: *Screen) void {
        s.renderer.deinit();
        s.ctx.destroy(t.allocator);
        s.app.deinit();
    }

    fn open(s: *Screen, query: []const u8) !void {
        try s.renderer.push(.{ .key = .{
            .code = .codepoint,
            .codepoint = 'f',
            .mods = .{ .super = true },
        } });
        try s.renderer.write_text(query);
        try s.frame();
    }

    fn see(s: *Screen, text: []const u8) !void {
        try t.expect(std.mem.find(u8, s.renderer.recorded(), text) != null);
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.renderer.click_tag(s.ctx, tag);
        try s.frame();
    }
};

/// Get the pointer coordinate from the drawn glyph run, independently of the view's hit map.
fn text_point(s: *const Screen, bytes: []const u8, advance: f32) !titan.event.Point {
    for (s.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const span = cmd.kind.text.text;
        const shown = s.ctx.text.items[span.start..][0..span.len];
        if (std.mem.eql(u8, shown, bytes)) {
            return .{ .x = cmd.box.x + advance, .y = cmd.box.y + cmd.box.height / 2 };
        }
    }
    return error.TextRunNotFound;
}

test "timeline selection: drag across two pixel messages and copy the Unicode range" {
    var s: Screen = undefined;
    const rows =
        \\{"id":"a","kind":"user_message","status":"completed","data":{"text":"go café"}},
        \\{"id":"b","kind":"user_message","status":"completed","data":{"text":"🙂猫 stop"}}
    ;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    const from = try text_point(&s, "go café", s.renderer.measure_text(.ui, "go ").width);
    const to = try text_point(&s, "🙂猫 stop", s.renderer.measure_text(.ui, "🙂猫").width);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try s.frame();
    try s.renderer.push(.{ .motion = .{ .button = .left, .position = to } });
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    try s.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    _ = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    try t.expectEqualStrings("café\n\n🙂猫", s.renderer.clipboard_text());
    for (s.ctx.events.items) |event| try t.expect(event.handled);
    try t.expectEqual(.none, s.ctx.capture);
    try s.renderer.press_key(.escape, .{});
    _ = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    try t.expect(s.ctx.events.items[0].handled);
    try t.expect(s.app.view.selection.anchor == null);
    const next = try titan.renderer.run_frame(s.ctx, &s.renderer, &s.app);
    try t.expect(next.extras.clipboard == null);
    try t.expectEqual(0, s.ctx.events.items.len);
    try t.expectEqualStrings("", s.app.composer.text());
}

/// The bytes that the first band of `token` covers. The run itself is never divided.
fn marked_text(
    s: *Screen,
    role: titan.metrics.TextRole,
    token: titan.command.ColorToken,
) ![]const u8 {
    const want = s.ctx.options.theme.rgba(token);
    for (s.ctx.commands.items, 0..) |band, i| {
        if (band.kind != .rectangle or !std.meta.eql(want, band.kind.rectangle.color)) continue;
        for (s.ctx.commands.items[i + 1 ..]) |cmd| {
            if (cmd.kind != .text) continue;
            if (cmd.box.y != band.box.y or cmd.box.height != band.box.height) break;
            const span = cmd.kind.text.text;
            const run = s.ctx.text.items[span.start..][0..span.len];
            const lo = prefix_of(s, role, run, band.box.x - cmd.box.x) orelse break;
            const right = band.box.x + band.box.width - cmd.box.x;
            const hi = prefix_of(s, role, run, right) orelse break;
            return run[lo..hi];
        }
    }
    return error.BandNotFound;
}

/// The length of the prefix of `run` that is `width` wide.
fn prefix_of(s: *Screen, role: titan.metrics.TextRole, run: []const u8, width: f32) ?usize {
    for (0..run.len + 1) |len| {
        if (len < run.len and run[len] & 0xc0 == 0x80) continue;
        if (@abs(s.renderer.measure_text(role, run[0..len]).width - width) < 0.5) return len;
    }
    return null;
}
test "timeline selection: a selection inside a word keeps the text run whole and in place" {
    var s: Screen = undefined;
    const rows =
        \\{"id":"b","kind":"agent_message","status":"completed","data":{"text":"Alpha beta gamma"}}
    ;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    s.app.focus = .timeline;
    try s.frame();
    const before = try text_point(&s, "Alpha beta gamma", 0);
    const revision = s.app.timeline.row_revision(0);
    const selection = &s.app.view.selection;
    for (1.."Alpha beta gamma".len) |end| {
        selection.anchor = .{ .row = .of(0), .revision = revision, .byte = 0 };
        selection.end = .{ .row = .of(0), .revision = revision, .byte = @intCast(end) };
        try s.frame();
        // The lookup fails when the selection divides the run.
        try t.expectEqual(before, try text_point(&s, "Alpha beta gamma", 0));
        const marked = try marked_text(&s, .ui, .text_selection);
        try t.expectEqualStrings("Alpha beta gamma"[0..end], marked);
    }
}

// reference: src/gui/app_select.odin:145,219-227 (the selected bytes get a band under their text)
test "timeline selection: a selected range draws the selection fill under its bytes only" {
    var s: Screen = undefined;
    const rows =
        \\{"id":"a","kind":"user_message","status":"completed","data":{"text":"go café"}},
        \\{"id":"b","kind":"agent_message","status":"completed","data":{"text":"Alpha beta gamma"}}
    ;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    const selection = &s.app.view.selection;
    selection.anchor = .{ .row = .of(0), .revision = s.app.timeline.row_revision(0), .byte = 3 };
    selection.end = .{ .row = .of(1), .revision = s.app.timeline.row_revision(1), .byte = 5 };
    // A press in the timeline gives it the focus; the selection belongs to the focused pane.
    s.app.focus = .timeline;
    try s.frame();
    try t.expectEqualStrings("café", try marked_text(&s, .ui, .text_selection));
    selection.anchor = .{ .row = .of(1), .revision = s.app.timeline.row_revision(1), .byte = 0 };
    try s.frame();
    try t.expectEqualStrings("Alpha", try marked_text(&s, .ui, .text_selection));
}

/// The drawn command box of the glyph run `bytes`.
fn text_box(s: *const Screen, bytes: []const u8) !titan.metrics.Rect {
    for (s.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        const span = cmd.kind.text.text;
        if (std.mem.eql(u8, s.ctx.text.items[span.start..][0..span.len], bytes)) return cmd.box;
    }
    return error.TextRunNotFound;
}

// reference: src/gui/app_select.odin:425-432 (Cite under the end, or over it without room;
// the frame takes border_focus)
test "timeline selection: Cite at the end of the chat moves over the selection end" {
    var s: Screen = undefined;
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"explain"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"
    ++ repeat("Some earlier paragraph.\\n\\n", 30) ++
        \\Final words here"}}
    ;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    // The fill splits the run once selected: take its box before the drag.
    const end_line = try text_box(&s, "Final words here");
    const from = try text_point(&s, "Final words here", 2);
    const to = try text_point(&s, "Final words here", 60);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try s.frame();
    try s.renderer.push(.{ .motion = .{ .button = .left, .position = to } });
    try s.frame();
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    try s.frame();
    try s.frame();
    const list = (s.ctx.target_of(s.app.view.last_list) orelse return error.NoList).box;
    const bar_id = s.ctx.find_tag("selection_toolbar") orelse return error.NoToolbar;
    const cite = s.ctx.box_of(bar_id) orelse return error.NoToolbar;
    try t.expect(end_line.y + end_line.height <= list.y + list.height);
    try t.expect(cite.y >= list.y);
    try t.expect(cite.y + cite.height <= end_line.y);
    const focus = s.ctx.options.theme.rgba(.border_focus);
    const at: titan.event.Point = .{ .x = cite.x + 1, .y = cite.y + cite.height / 2 };
    var framed = false;
    for (s.ctx.commands.items) |cmd| {
        if (cmd.kind != .border) continue;
        if (std.meta.eql(focus, cmd.kind.border.color) and cmd.box.contains(at)) framed = true;
    }
    try t.expect(framed);
}

test "timeline selection: a release outside text leaves the next Copy to the pane" {
    var s: Screen = undefined;
    const rows =
        \\{"id":"a","kind":"user_message","status":"completed","data":{"text":"whole row"}}
    ;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    const from = try text_point(&s, "whole row", s.renderer.measure_text(.ui, "whole").width);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try s.frame();
    try t.expect(s.ctx.capture != .none);
    const outside = try Testing.center_of(s.ctx, "prompt");
    try s.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = outside,
    } });
    try s.frame();
    try t.expectEqual(.none, s.ctx.capture);
    try t.expect(s.app.view.selection.anchor == null);
    try t.expect(s.app.view.selection.end == null);
    try t.expectEqualStrings("", s.renderer.clipboard_text());
    try s.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    try s.frame();
    try t.expectEqualStrings("whole row", s.renderer.clipboard_text());
}

test "timeline selection: multi-row span copies in order and a replaced anchor clears" {
    var s: Screen = undefined;
    const rows =
        \\{"id":"a","kind":"user_message","status":"completed","data":{"text":"first"}},
        \\{"id":"b","kind":"user_message","status":"completed","data":{"text":"second"}},
        \\{"id":"c","kind":"user_message","status":"completed","data":{"text":"third"}}
    ;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    const from = try text_point(&s, "first", 8);
    const distant = try text_point(&s, "third", 8);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try s.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = distant,
    } });
    try s.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    try s.frame();
    try t.expectEqual(.none, s.ctx.capture);
    try t.expectEqualStrings("irst\n\nsecond\n\nt", s.renderer.clipboard_text());

    const adjacent = try text_point(&s, "second", 16);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try s.renderer.push(.{ .mouse = .{
        .button = .left,
        .action = .release,
        .position = adjacent,
    } });
    try s.frame();
    try t.expect(s.app.view.selection.end != null);
    const replaced =
        \\{"id":"r","kind":"user_message","status":"completed","data":{"text":"replacement"}}
    ;
    try s.load(prefix ++ replaced ++ "]}");
    try s.renderer.push(.{ .key = .{
        .code = .codepoint,
        .codepoint = 'c',
        .mods = .{ .super = true },
    } });
    try s.frame();
    try t.expect(s.app.view.selection.anchor == null);
    try t.expect(s.app.view.selection.end == null);
    try t.expectEqualStrings("irst\n\nsecond\n\nt", s.renderer.clipboard_text());
}

test "timeline find: Cmd F directs typed text to the query and leaves the shell regions" {
    for ([_]titan.Metrics{ cells, pixels }) |metrics| {
        var s: Screen = undefined;
        try s.init(metrics, prefix ++ items ++ "]}");
        defer s.deinit();
        try s.renderer.write_text("draft");
        try s.frame();
        const prompt = s.ctx.box_of(s.ctx.find_tag("prompt").?).?;
        try s.open("");
        try s.see("Find in conversation");
        try t.expectEqual(s.ctx.find_tag("find_query").?, s.ctx.focus);
        try s.renderer.write_text("One");
        try s.frame();
        try t.expect(std.mem.find(u8, s.renderer.recorded(), "Find in conversation") == null);
        try t.expectEqualStrings("draft", s.app.composer.text());
        const bar = s.ctx.box_of(s.ctx.find_tag("timeline_find").?).?;
        const list = s.ctx.box_of(s.ctx.find_tag("timeline").?).?;
        try t.expect(bar.height > 0 and list.height > 0);
        try t.expect(bar.y < list.y);
        try t.expectEqual(prompt, s.ctx.box_of(s.ctx.find_tag("prompt").?).?);
        try s.see("tag=prompt_card");
        try s.see("tag=send");
        try s.see(if (metrics.unit == .pixel) "1/4" else "1 of 4");
    }
}

test "timeline find: a new query starts at the first hit after the viewport top" {
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"early pear"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"
    ++ repeat("middle paragraph\\n\\n", 45) ++ "late pear\"}}";
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        const size: titan.metrics.Size = .{ .width = 1040 * density, .height = 560 * density };
        try s.init(.pixels(size, density), prefix ++ rows ++ "]}");
        defer s.deinit();
        try s.renderer.push(.{ .wheel = .{
            .position = try Testing.center_of(s.ctx, "timeline"),
            .delta = .{ .x = 0, .y = 1200 },
        } });
        try s.frame();
        try t.expect(s.app.view.last_first > 0);
        try s.open("pear");
        try s.see("2/2");
        try s.renderer.press_key(.down, .{});
        try s.frame();
        try s.see("1/2");
        try s.renderer.press_key(.up, .{});
        try s.frame();
        try s.see("2/2");
    }
}

test "timeline find: message and tool hits track streamed replacement without hidden markup" {
    var s: Screen = undefined;
    try s.init(cells, prefix ++ items ++ "]}");
    defer s.deinit();
    try s.open("one");
    try s.see("1 of 4");
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const event = try std.json.parseFromSliceLeaky(client.wire.Event, arena.allocator(),
        \\{"session":"s","type":"item.delta","data":{"item":"a","field":"text","offset":0,
        \\"text":"one ONE"}}
    , .{ .ignore_unknown_fields = true });
    try t.expectEqual(.applied, try s.app.timeline.apply(arena.allocator(), event));
    try s.frame();
    try s.see("1 of 5");
}

const chip_items =
    \\{"id":"a","kind":"agent_message","status":"completed",
    \\"data":{"text":"a `+/-` b `src/main.zig`"}}
;

/// The server answers the asked paths: `src/main.zig` exists, the others get no answer.
fn answer_paths(s: *Screen) !void {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    _ = try s.app.paths.take_batch(arena.allocator());
    try s.app.paths.receive(t.allocator, &.{
        .{ .path = "src/main.zig", .exists = true, .abs = "/p/src/main.zig" },
    });
    try s.frame();
}

test "timeline find file chip: matches drawn inline code and chip label, not hidden folder" {
    const Case = struct {
        drawn: ?[]const u8 = null,
        query: []const u8,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{ .drawn = "\"+/-\"", .query = "+/-", .expected = "1/1" },
        .{ .query = "-", .expected = "1/1" },
        .{ .drawn = "\"main.zig\"", .query = "main.zig", .expected = "1/1" },
        .{ .query = "src/", .expected = "0/0" },
    };
    for (cases) |case| {
        var s: Screen = undefined;
        try s.init(pixels, prefix ++ chip_items ++ "]}");
        defer s.deinit();
        try answer_paths(&s);
        if (case.drawn) |drawn| try s.see(drawn);
        try s.open(case.query);
        try s.see(case.expected);
    }
}

test "timeline find: repeated occurrences have separate active and secondary tints" {
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ items ++ "]}");
    defer s.deinit();
    try s.open("one");
    try t.expectEqualStrings("One", try marked_text(&s, .ui, .text_selection));
    try t.expectEqualStrings("one", try marked_text(&s, .ui, .selection));
    try s.click("find_next");
    try s.see("2/4");
    try t.expectEqualStrings("one", try marked_text(&s, .ui, .text_selection));
}

test "timeline find: reveal opens the work group and scrolls to the matched output line" {
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ items ++ "]}");
    defer s.deinit();
    try t.expect(std.mem.find(u8, s.renderer.recorded(), "at end") == null);
    try s.open("ONE at end");
    try s.see("1/1");
    try s.see("role=mono color=muted \"ONE at end\"");
    // no reference test: app_tools.odin:705-718 (a tall output shows its end: the hit there
    // needs no Show all); `git grep -n tfind_out_line a0301b53d -- 'src/gui/*test*'` (none)
    try s.see("\"Show all\"");
    try s.click("find_close");
    try t.expect(!s.app.view.open.isSet(2));
    try t.expect(!s.app.view.groups_open.isSet(2));
}

test "timeline find: no result disables movement and the count distinguishes truncation" {
    var s: Screen = undefined;
    const repeated =
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"[link](secret)
    ++ repeat(" q", Index.HITS_MAX + 1) ++ "\"}}";
    try s.init(cells, prefix ++ repeated ++ "]}");
    defer s.deinit();
    try s.open("secret");
    try s.see("No results");
    try s.click("find_next");
    try s.see("No results");
    try s.click("find_close");
    try s.open("q");
    try s.see("1 of 256+");
}

test "timeline find: Shift Enter and Previous step backward and wrap" {
    var s: Screen = undefined;
    try s.init(cells, prefix ++ items ++ "]}");
    defer s.deinit();
    try s.open("one");
    try s.renderer.press_key(.enter, .{ .shift = true });
    try s.frame();
    try s.see("4 of 4");
    try t.expectEqualStrings("ONE", try marked_text(&s, .mono, .text_selection));
    try s.click("find_previous");
    try s.see("3 of 4");
}

test "timeline find: Next and Enter advance without sending the draft" {
    var s: Screen = undefined;
    try s.init(cells, prefix ++ items ++ "]}");
    defer s.deinit();
    try s.open("one");
    try s.renderer.press_key(.enter, .{});
    try s.frame();
    try s.see("2 of 4");
    try s.click("find_next");
    try s.see("3 of 4");
    try t.expectEqual(app_file.Intent.none, s.app.take_intent());
}

test "timeline find: Escape restores focus selection and wheel position; close clamps lost rows" {
    var s: Screen = undefined;
    const lines =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"first\n
    ++ repeat("middle\\n", 45) ++ "last\"}}";
    try s.init(cells, prefix ++ lines ++ "]}");
    defer s.deinit();
    try s.renderer.write_text("preserve");
    try s.renderer.press_key(.left, .{ .shift = true });
    try s.frame();
    const focus = s.ctx.focus;
    try s.renderer.push(.{ .wheel = .{
        .position = try Testing.center_of(s.ctx, "timeline"),
        .delta = .{ .x = 0, .y = -5 },
    } });
    try s.frame();
    const before = s.app.view.last_first;
    try t.expect(before > 0);
    try s.open("first");
    try t.expectEqual(0, s.app.view.last_first);
    try s.renderer.press_key(.escape, .{});
    try s.frame();
    try t.expectEqual(focus, s.ctx.focus);
    try t.expectEqual(before, s.app.view.last_first);
    try t.expect(s.ctx.find_tag("timeline_find") == null);
    try s.renderer.write_text("!");
    try s.frame();
    try t.expectEqualStrings("preserv!", s.app.composer.text());
    try s.open("last");
    try s.load(prefix ++ items ++ "]}");
    try s.frame();
    try s.see("No results");
    try s.click("find_close");
    try t.expectEqual(0, s.app.view.last_first);
    try t.expectEqual(focus, s.ctx.focus);
}

// no reference test: `git grep -n tfind_out_line a0301b53d -- 'src/gui/*test*'` (none);
// reference: src/gui/app_tools.odin:733-738 (a find hit in a tall output: its line shows)
test "timeline find: a hit in the hidden start of a tall output shows the whole output" {
    const tall =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"Read it"}},
        \\{"id":"b","kind":"tool_call","status":"completed","data":{"tool":"read","output":"
    ++ "ONE at start\\n" ++ repeat("line\\n", 45) ++ "end\"}}";
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ tall ++ "]}");
    defer s.deinit();
    try s.open("ONE at start");
    try s.see("1/1");
    try s.see("role=mono color=muted \"ONE at start\"");
    try t.expect(s.app.view.output_full.isSet(1));
}

test "timeline find: pixel mode uses compact N/M counter and Aa case toggle filters hits" {
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ items ++ "]}");
    defer s.deinit();
    try s.open("One");
    try s.see("1/4");
    try t.expect(!s.app.view.find.index.case_sensitive);
    try s.click("find_case");
    try t.expect(s.app.view.find.index.case_sensitive);
    try s.see("1/2");
    try s.click("find_case");
    try t.expect(!s.app.view.find.index.case_sensitive);
    try s.see("1/4");
}

test "timeline find: a session switch forgets hits and cannot reopen the old output" {
    var s: Screen = undefined;
    try s.init(cells, prefix ++ items ++ "]}");
    defer s.deinit();
    try s.open("at end");
    try s.see("1 of 1");
    try s.app.set_current("new");
    try s.load(prefix ++ "]}");
    try s.frame();
    try t.expect(s.ctx.find_tag("timeline_find") == null);
    try s.open("at end");
    try s.see("No results");
    try t.expectEqual(0, s.app.view.line_count());
    try t.expectEqualStrings("", s.app.composer.text());
}

// reference: src/gui/app_find.odin:326-343 (Enter confirms match; Escape stays at match)
test "timeline find: Enter then Escape stays at the matched line instead of restoring scroll" {
    var s: Screen = undefined;
    const lines =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"TOP_MARKER\n
    ++ repeat("middle\\n", 45) ++ "BOTTOM_MARKER\"}}";
    try s.init(cells, prefix ++ lines ++ "]}");
    defer s.deinit();
    try t.expect(s.app.view.last_first > 0);
    try s.open("TOP_MARKER");
    try t.expectEqual(0, s.app.view.last_first);
    try s.renderer.press_key(.enter, .{});
    try s.frame();
    try s.renderer.press_key(.escape, .{});
    try s.frame();
    try t.expect(s.ctx.find_tag("timeline_find") == null);
    try t.expectEqual(0, s.app.view.last_first);
}

fn select_agent_span(s: *Screen, line: []const u8, from_x: f32, to_x: f32) !void {
    const from = try text_point(s, line, from_x);
    const to = try text_point(s, line, to_x);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = from } });
    try s.frame();
    try s.renderer.push(.{ .motion = .{ .button = .left, .position = to } });
    try s.frame();
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = to } });
    try s.frame();
    try s.frame();
}

fn expect_toolbar_tip(s: *Screen, tag: []const u8, want: []const u8) !void {
    try s.renderer.move_to(s.ctx, "prompt");
    try s.frame();
    try s.renderer.move_to(s.ctx, tag);
    try s.frame();
    s.renderer.clock_ms += 500;
    try s.frame();
    for (s.ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        try t.expectEqualStrings(want, s.ctx.event_text(cmd.kind.text.text));
        return;
    }
    return error.MissingTooltip;
}

test "selection: toolbar Cite keeps focus and Reply focuses composer with caret at end" {
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"explain"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"Alpha beta gamma"}}
    ;
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    s.app.focus = .timeline;
    try s.frame();
    try select_agent_span(&s, "Alpha beta gamma", 2, 60);
    try t.expect(s.ctx.find_tag("selection_toolbar") != null);
    try expect_toolbar_tip(&s, "selection_cite", "Cite");
    try expect_toolbar_tip(&s, "selection_reply", "Reply");
    try expect_toolbar_tip(&s, "selection_reply_voice", "Reply with voice");

    // Cite attaches the quote chip, clears selection, and keeps focus on timeline.
    try s.click("selection_cite");
    try t.expectEqual(.timeline, s.app.focus);
    try t.expectEqual(@as(usize, 1), s.app.composer.tokens.entries.items.len);
    try t.expect(s.app.view.selection.anchor == null);

    // Add draft text with caret at start, select again, then Reply focuses composer at end.
    s.app.composer.caret = 0;
    s.app.composer.caret_to = 0;
    s.app.focus = .timeline;
    try s.frame();
    try select_agent_span(&s, "Alpha beta gamma", 2, 60);
    try s.click("selection_reply");
    try t.expectEqual(.composer, s.app.focus);
    try t.expectEqual(s.app.composer.len, s.app.composer.caret);
    try t.expect(s.app.view.selection.anchor == null);
}

test "selection: toolbar Reply with voice starts voice and hides when voice is off" {
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"explain"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"Alpha beta gamma"}}
    ;
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();

    // Voice off: third button is absent.
    s.app.composer.voice = .off;
    try s.frame();
    try select_agent_span(&s, "Alpha beta gamma", 2, 60);
    try t.expect(s.ctx.find_tag("selection_cite") != null);
    try t.expect(s.ctx.find_tag("selection_reply") != null);
    try t.expect(s.ctx.find_tag("selection_reply_voice") == null);

    // Voice on: Reply with voice attaches, focuses composer at end, and triggers mic.
    s.app.composer.voice = .idle;
    s.app.focus = .timeline;
    try s.frame();
    try t.expect(s.ctx.find_tag("selection_reply_voice") != null);
    try s.click("selection_reply_voice");
    try t.expectEqual(.composer, s.app.focus);
    try t.expectEqual(s.app.composer.len, s.app.composer.caret);
    try t.expectEqual(@as(usize, 1), s.app.composer.tokens.entries.items.len);
    try t.expect(s.app.composer.mic_clicked);
    try t.expect(s.app.view.selection.anchor == null);
}

test "selection: toolbar over CITE_MAX disables buttons and clicks start no selection" {
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"explain"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"
    ++ repeat("Some earlier paragraph.\\n\\n", 180) ++ "Final words here\"}}";
    var s: Screen = undefined;
    try s.init(pixels, prefix ++ rows ++ "]}");
    defer s.deinit();
    s.app.focus = .timeline;
    const body = s.app.timeline.row(1).body;
    s.app.view.selection.anchor = .{
        .row = .of(1),
        .revision = s.app.timeline.row_revision(1),
        .byte = 0,
    };
    s.app.view.selection.end = .{
        .row = .of(1),
        .revision = s.app.timeline.row_revision(1),
        .byte = @intCast(body.len),
    };
    try s.frame();
    try s.frame();
    const tags = [_][]const u8{ "selection_cite", "selection_reply", "selection_reply_voice" };
    for (tags) |tag| {
        try expect_toolbar_tip(&s, tag, "Shorten selection");
        const before_anchor = s.app.view.selection.anchor;
        const before_end = s.app.view.selection.end;
        try s.click(tag);
        // Disabled: does not cite, does not start a new selection.
        try t.expectEqual(@as(usize, 0), s.app.composer.tokens.entries.items.len);
        try t.expectEqual(before_anchor, s.app.view.selection.anchor);
        try t.expectEqual(before_end, s.app.view.selection.end);
    }
}

test "selection: toolbar aligns icon buttons symmetrically at narrow and wide widths" {
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"explain"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"Alpha beta gamma"}}
    ;
    for ([_]f32{ 480, 1280 }) |width| {
        var s: Screen = undefined;
        try s.init(.pixels(.{ .width = width, .height = 560 }, 1), prefix ++ rows ++ "]}");
        defer s.deinit();
        try select_agent_span(&s, "Alpha beta gamma", 2, 60);
        const bar = s.ctx.box_of(s.ctx.find_tag("selection_toolbar") orelse return error.NoBar).?;
        const b0 = s.ctx.box_of(s.ctx.find_tag("selection_cite") orelse return error.NoBtn).?;
        const b1 = s.ctx.box_of(s.ctx.find_tag("selection_reply") orelse return error.NoBtn).?;
        const b2 = s.ctx.box_of(
            s.ctx.find_tag("selection_reply_voice") orelse return error.NoBtn,
        ).?;
        // Single row, equal button boxes, symmetric insets inside the toolbar card.
        try t.expectApproxEqAbs(b0.y, b1.y, 0.5);
        try t.expectApproxEqAbs(b1.y, b2.y, 0.5);
        try t.expectApproxEqAbs(b0.width, b1.width, 0.5);
        try t.expectApproxEqAbs(b1.width, b2.width, 0.5);
        try t.expectApproxEqAbs(b0.height, b1.height, 0.5);
        const left_inset = b0.x - bar.x;
        const right_inset = (bar.x + bar.width) - (b2.x + b2.width);
        const top_inset = b0.y - bar.y;
        const bottom_inset = (bar.y + bar.height) - (b0.y + b0.height);
        try t.expectApproxEqAbs(left_inset, right_inset, 1.0);
        try t.expectApproxEqAbs(top_inset, bottom_inset, 1.0);
        try t.expectApproxEqAbs(b1.x - (b0.x + b0.width), b2.x - (b1.x + b1.width), 0.5);
    }
}

test "selection: Reply and Reply with voice continue on the same line without a line break" {
    const rows =
        \\{"id":"u","kind":"user_message","status":"completed","data":{"text":"explain"}},
        \\{"id":"a","kind":"agent_message","status":"completed","data":{"text":"Alpha beta gamma"}}
    ;
    var s: Screen = undefined;
    try s.init(.pixels(.{ .width = 1400, .height = 560 }, 1), prefix ++ rows ++ "]}");
    defer s.deinit();

    // Empty composer: Reply inserts the cite chip and subsequent typing stays on the same line.
    try select_agent_span(&s, "Alpha beta gamma", 2, 60);
    try s.click("selection_reply");
    try t.expectEqual(.composer, s.app.focus);
    try t.expect(std.mem.findScalar(u8, s.app.composer.text(), '\n') == null);
    const chip_id = s.ctx.find_tag("chip") orelse return error.MissingChip;
    const chip = s.ctx.box_of(chip_id) orelse return error.MissingChip;
    const caret_before = (s.ctx.extras.caret orelse return error.MissingCaret).box;
    const chip_mid = chip.y + chip.height / 2;
    try t.expectApproxEqAbs(chip_mid, caret_before.y + caret_before.height / 2, 0.5);
    try t.expect(caret_before.x > chip.x + chip.width);

    try s.renderer.write_text("follow up");
    try s.frame();
    try s.frame();
    try t.expect(std.mem.findScalar(u8, s.app.composer.text(), '\n') == null);
    const caret_after = (s.ctx.extras.caret orelse return error.MissingCaret).box;
    try t.expectApproxEqAbs(chip_mid, caret_after.y + caret_after.height / 2, 0.5);
    try t.expect(caret_after.x > caret_before.x);

    // Reply with voice also appends on the same line without a newline.
    s.app.composer.voice = .idle;
    s.app.focus = .timeline;
    try s.frame();
    try select_agent_span(&s, "Alpha beta gamma", 2, 60);
    try s.click("selection_reply_voice");
    try t.expectEqual(.composer, s.app.focus);
    try t.expect(std.mem.findScalar(u8, s.app.composer.text(), '\n') == null);
    const caret_voice = (s.ctx.extras.caret orelse return error.MissingCaret).box;
    try t.expectApproxEqAbs(chip_mid, caret_voice.y + caret_voice.height / 2, 0.5);
}
