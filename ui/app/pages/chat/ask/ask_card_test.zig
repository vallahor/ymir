//! The ask card through the ymui testing renderer: an ask_user select draws its question, its
//! options and the Recommended badge; a digit and Enter, or the Other field, give the reply the
//! server reads; many questions page with Next, Previous and Submit answers.

const std = @import("std");
const titan = @import("titan");
const ymir_client = @import("ymir_client");
const app_file = @import("../../../app.zig");
const card_file = @import("../../../layouts/overlays/card.zig");
const timeline_view_file = @import("../timeline/timeline_view.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const Metrics = titan.Metrics;
const App = app_file.App;
const Intent = app_file.Intent;
const gpa = testing.allocator;

const pixels: Metrics = .pixels(.{ .width = 900, .height = 600 }, 1);

const sessions = [_]wire.SessionSummary{
    .{ .id = "s_alpha", .title = "Fix the parser", .status = .idle },
};

/// One question, a recommended option and the user's own words.
const ONE = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
    "\"request\":\"r_ask\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
    "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Which database?\\\"," ++
    "\\\"options\\\":[{\\\"label\\\":\\\"SQLite\\\",\\\"recommended\\\":true}," ++
    "{\\\"label\\\":\\\"Postgres\\\"}],\\\"allow_other\\\":true}]}\"," ++
    "\"options\":[\"SQLite\",\"Postgres\"]}}";

/// One question with a key: the Remember box shows.
const KEYED = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
    "\"request\":\"r_key\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
    "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Which database?\\\"," ++
    "\\\"key\\\":\\\"db\\\",\\\"options\\\":[{\\\"label\\\":\\\"SQLite\\\"}]}]}\"," ++
    "\"options\":[\"SQLite\"]}}";

/// Two questions: the pager.
const TWO = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
    "\"request\":\"r_two\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
    "\"title\":\"ymir.ask_user {\\\"questions\\\":[" ++
    "{\\\"question\\\":\\\"First?\\\",\\\"options\\\":[{\\\"label\\\":\\\"a\\\"}]}," ++
    "{\\\"question\\\":\\\"Second?\\\",\\\"options\\\":[{\\\"label\\\":\\\"b\\\"}]}]}\"," ++
    "\"options\":[\"a\"]}}";

/// A message of the user at 14:32, then a question with a quote of it and a file, and an option
/// with an image.
const SAID = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"item.completed\",\"data\":{" ++
    "\"id\":\"u_1\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
    "\"at\":\"1970-01-01T14:32:00Z\"," ++
    "\"data\":{\"text\":\"The parser fails on tabs, so we skip them.\"}}}";
const REFS = "{\"seq\":2,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
    "\"request\":\"r_refs\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
    "\"title\":\"ymir.ask_user {\\\"questions\\\":[{" ++
    "\\\"question\\\":\\\"Why does the parser fail on tabs?\\\"," ++
    "\\\"refs\\\":[{\\\"quote\\\":\\\"the parser fails on tabs\\\"}," ++
    "{\\\"file\\\":\\\"src/a.zig:12\\\"}]," ++
    "\\\"options\\\":[{\\\"label\\\":\\\"Skip tabs\\\"," ++
    "\\\"refs\\\":[{\\\"image\\\":\\\"shot.png\\\",\\\"note\\\":\\\"the error\\\"}]}," ++
    "{\\\"label\\\":\\\"Expand tabs\\\"}]}]}\"," ++
    "\"options\":[\"Skip tabs\",\"Expand tabs\"]}}";

/// A number question from 0 to 600 by 5, at 120 seconds, with the fields of `extra`.
fn number_event(comptime extra: []const u8) []const u8 {
    return "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_num\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Timeout?\\\"," ++
        "\\\"kind\\\":\\\"number\\\",\\\"min\\\":0,\\\"max\\\":600,\\\"step\\\":5," ++
        "\\\"default\\\":120,\\\"unit\\\":\\\"s\\\"," ++ extra ++ "}]}\"," ++
        "\"options\":[]}}";
}
const SLIDER = number_event("\\\"input\\\":\\\"slider\\\"");
const INPUT = number_event("\\\"input\\\":\\\"input\\\",\\\"presets\\\":[30,60,300]");
const BOTH = number_event("\\\"input\\\":\\\"both\\\",\\\"presets\\\":[30,60,300]");

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,
    arena: std.heap.ArenaAllocator = undefined,

    fn init(screen: *Screen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        screen.app.focus = .composer;
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, pixels);
        errdefer screen.t.deinit();
        screen.arena = .init(gpa);
        try screen.settle();
        try screen.app.set_sessions(&sessions);
        try screen.app.set_current("s_alpha");
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.arena.deinit();
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    fn apply(screen: *Screen, line: []const u8) !void {
        try screen.feed(line);
        try screen.settle();
    }

    /// Takes the event of `line` and draws nothing yet.
    fn feed(screen: *Screen, line: []const u8) !void {
        const arena = screen.arena.allocator();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const event = try std.json.parseFromSliceLeaky(wire.Event, arena, line, options);
        _ = try screen.app.timeline.apply(arena, event);
    }

    /// The `value` of `request/respond` for the answer the frame asked for.
    fn value(screen: *Screen) ![]const u8 {
        const answer = switch (screen.app.take_intent()) {
            .respond => |answer| answer,
            else => return error.TestUnexpectedResult,
        };
        try testing.expectEqual(card_file.Answer.ask, answer);
        const index = screen.app.timeline.find(screen.app.card.request()) orelse
            return error.TestUnexpectedResult;
        const view = screen.app.timeline.row(index);
        const arena = screen.arena.allocator();
        const decision = try card_file.decision_json(arena, &screen.app.card, view, answer);
        return decision.object.get("value").?.string;
    }

    fn shows(screen: *Screen, text: []const u8) bool {
        return std.mem.find(u8, screen.t.recorded(), text) != null;
    }

    /// The tooltip text over the first element with `tag`, after the hover delay.
    fn tip_of(screen: *Screen, tag: []const u8) ![]const u8 {
        try screen.t.move_to(screen.ctx, tag);
        try screen.settle();
        screen.t.clock_ms += 500;
        try screen.settle();
        for (screen.ctx.commands.items) |cmd| {
            if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
            return screen.ctx.event_text(cmd.kind.text.text);
        }
        return error.MissingTooltip;
    }

    /// The whole text of the tooltip over the first element with `tag`, as the card asked for
    /// it (the drawn lines leave out an empty line).
    fn tip_text_of(screen: *Screen, tag: []const u8) ![]const u8 {
        _ = try screen.tip_of(tag);
        const request = screen.ctx.tooltip_request orelse return error.MissingTooltip;
        return screen.ctx.event_text(request.text);
    }
};

// no reference test: git grep -n -l 'ask_primary\|draw_ask\|ask_pre' a0301b53d -- 'src/gui/*test*'
// Draw order and texts: src/gui/app_ask.odin:277 (draw_ask), src/i18n/i18n.odin:1836-1847.
test "ask card: one question with its options and the Recommended badge, a digit and Enter" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(ONE);
    try testing.expect(screen.ctx.find_tag("ask_card") != null);
    try testing.expect(screen.ctx.find_tag("card_body") == null);
    try testing.expect(screen.ctx.find_tag("ask_recommended") != null);
    try testing.expect(screen.shows("Choose an option"));
    try testing.expect(screen.shows("Which database?"));
    try testing.expect(screen.shows("SQLite"));
    try testing.expect(screen.shows("Postgres"));
    try testing.expect(screen.shows("Recommended"));
    try testing.expect(screen.shows("Select"));
    try testing.expect(!screen.shows("Next question"));

    try screen.t.type_char('2');
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    // reference: server/src/runner/ask_card.zig:1130 (the reply the server reads)
    const picked = "{\"answers\":[{\"picked\":[1],\"text\":\"\"}]}";
    try testing.expectEqualStrings(picked, try screen.value());
}

// reference: src/gui/app_ask_refs.odin:225-240 (the Related button: the 14 px Search icon 6 px
// in, then its label "Related" 5 px after it, i18n.odin:1855)
test "ask card: the Related button shows its label beside the Search icon" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(ONE);
    try testing.expect(screen.ctx.find_tag("ask_related") != null);
    // A label with an icon draws only the icon: the word is its own text, after the icon.
    try testing.expect(screen.shows("\"Related\"\n"));
    try testing.expect(screen.shows("icon=search"));
    const button_id = screen.ctx.find_tag("ask_related") orelse return error.TagNotFound;
    const button = screen.ctx.box_of(button_id) orelse return error.TagNotFound;
    var icon: ?titan.metrics.Rect = null;
    var word: ?titan.metrics.Rect = null;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (cmd.box.y < button.y or cmd.box.y > button.y + button.height) continue;
        const text = screen.ctx.event_text(cmd.kind.text.text);
        if (std.mem.eql(u8, text, "⌕")) icon = cmd.box;
        if (std.mem.eql(u8, text, "Related")) word = cmd.box;
    }
    const icon_box = icon orelse return error.TestUnexpectedResult;
    const word_box = word orelse return error.TestUnexpectedResult;
    try testing.expectEqual(14, icon_box.width);
    try testing.expectEqual(6, icon_box.x - button.x);
    try testing.expectEqual(5, word_box.x - (icon_box.x + icon_box.width));
}

// no reference test: git grep -n -l 'ask_other_field' a0301b53d -- 'src/gui/*test*'
// The Other row: src/gui/app_ask.odin:656 (ask_other_field); Escape: app_ask.odin:110.
test "ask card: the Other field replaces the pick and Enter sends it; Escape cancels" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(ONE);
    try testing.expect(screen.shows("Other"));
    try screen.t.type_char('3');
    try screen.settle();
    try screen.t.type_char('h');
    try screen.t.type_char('i');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const typed = "{\"answers\":[{\"picked\":[],\"text\":\"hi\"}]}";
    try testing.expectEqualStrings(typed, try screen.value());

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(Intent{ .respond = .cancelled }, screen.app.take_intent());
}

// no reference test: git grep -n -l 'ask_next_visible' a0301b53d -- 'src/gui/*test*'
// The footer: src/gui/app_ask.odin:556-566 (Next question, Previous, Submit answers).
test "ask card: two questions page with Next question, Previous and Submit answers" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(TWO);
    try testing.expect(screen.shows("First?"));
    try testing.expect(screen.shows("Next question"));
    try testing.expect(!screen.shows("Previous"));
    // Enter never goes past an unanswered question.
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(0, screen.app.card.ask.cur);
    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try testing.expect(!screen.shows("Next question"));
    try testing.expect(screen.shows("Second?"));
    try testing.expect(screen.shows("Previous"));
    try testing.expect(screen.shows("Submit answers"));
    try testing.expectEqual(1, screen.app.card.ask.cur);
    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[0],\"text\":\"\"},{\"picked\":[0],\"text\":\"\"}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}

// no reference test: git grep -l 'ask_chip\|ask_refs_flow\|ask_related' a0301b53d -- 'src/gui/*test*'
// Chips: src/gui/app_ask_refs.odin:104 (ask_chip_of), :208 (ask_refs_flow), :273 (Related);
// texts: src/i18n/i18n.odin:866 (img_unreadable), :1851-1857.
test "ask card: ref chips under the question and on an option; Related lists earlier messages" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(SAID);
    try screen.apply(REFS);
    try testing.expect(screen.shows("You · 14:32"));
    try testing.expect(screen.shows("a.zig:12"));
    try testing.expect(screen.shows("the error"));
    const go = "“the parser fails on tabs”\n\nClick to go there";
    try testing.expectEqualStrings(go, try screen.tip_text_of("ask_ref_quote"));
    const unreadable = "src/a.zig:12\n\nCan't open this image";
    try testing.expectEqualStrings(unreadable, try screen.tip_text_of("ask_ref_file"));
    const image = "shot.png\n\nCan't open this image";
    try testing.expectEqualStrings(image, try screen.tip_text_of("ask_ref_image"));

    // The host says the file exists: its chip opens it.
    const batch = try screen.app.paths.take_batch(screen.arena.allocator());
    try testing.expectEqual(2, batch.len);
    const answers = [_]wire.FsExistsAnswer{
        .{ .path = "src/a.zig", .exists = true, .abs = "/p/src/a.zig" },
        .{ .path = "shot.png" },
    };
    try screen.app.paths.receive(gpa, &answers);
    try screen.settle();
    const open = "src/a.zig:12\n\nClick to open";
    try testing.expectEqualStrings(open, try screen.tip_text_of("ask_ref_file"));

    const related_tip = "Find earlier messages about this question";
    try testing.expectEqualStrings(related_tip, try screen.tip_of("ask_related"));
    try testing.expect(screen.ctx.find_tag("ask_related_hit") == null);
    try screen.t.click_tag(screen.ctx, "ask_related");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_related_hit") != null);
    try testing.expect(screen.shows("The parser fails on tabs, so we skip them."));
}

// no reference test: git grep -n -l 'ask_of' a0301b53d -- 'src/gui/*test*'
// The dot tip: src/gui/app_ask.odin:374, i18n.odin:1849 (ask_of = "Question %d of %d").
test "ask card: a question dot names its place as Question N of M" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(TWO);
    try testing.expectEqualStrings("Question 1 of 2", try screen.tip_of("ask_dot"));
}

// no reference test: git grep -n -l 'ask_remember' a0301b53d -- 'src/gui/*test*'
// The footer: src/gui/app_ask.odin:575-596, i18n.odin:1839-1841; the reply field remember:
// server/src/runner/ask_card.zig:538.
test "ask card: You decide and Remember explain themselves; Remember goes in the reply" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(KEYED);
    const decide_tip = "Let the agent choose this one (it says what it chose and why)";
    try testing.expectEqualStrings(decide_tip, try screen.tip_of("ask_decide"));
    const remember_tip = "Answer this question the same way by itself next time";
    try testing.expectEqualStrings(remember_tip, try screen.tip_of("ask_remember"));
    try screen.t.click_tag(screen.ctx, "ask_remember");
    try screen.settle();
    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[0],\"text\":\"\",\"remember\":true}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}

// no reference test: git grep -l ask_filter_field a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:743 (ask_shown_opts), :800 (ask_filter_field), :58 (ask_reset)
test "ask card: option filter narrows 12+ options, maps digits and resets on question change" {
    const FILTER_REQ =
        "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_filt\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[" ++
        "{\\\"question\\\":\\\"Pick one\\\",\\\"options\\\":[" ++
        "{\\\"label\\\":\\\"Alpha\\\"},{\\\"label\\\":\\\"Bravo\\\"}," ++
        "{\\\"label\\\":\\\"Charlie\\\"},{\\\"label\\\":\\\"Delta\\\"}," ++
        "{\\\"label\\\":\\\"Echo\\\"},{\\\"label\\\":\\\"Foxtrot\\\"}," ++
        "{\\\"label\\\":\\\"Golf\\\"},{\\\"label\\\":\\\"Hotel\\\"}," ++
        "{\\\"label\\\":\\\"India\\\"},{\\\"label\\\":\\\"Juliet\\\"}," ++
        "{\\\"label\\\":\\\"Kilo\\\"},{\\\"label\\\":\\\"Lima\\\"}]}," ++
        "{\\\"question\\\":\\\"Next?\\\",\\\"options\\\":[{\\\"label\\\":\\\"Done\\\"}]}]}\"," ++
        "\"options\":[\"Alpha\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(FILTER_REQ);

    try testing.expect(screen.ctx.find_tag("ask_filter") != null);
    try testing.expect(screen.shows("Filter options"));
    try screen.t.click_tag(screen.ctx, "ask_filter");
    try screen.settle();
    try screen.t.write_text("lima");
    try screen.settle();
    try testing.expectEqualStrings("lima", screen.app.card.ask.filter());
    try testing.expectEqualSlices(u32, &.{11}, screen.app.card.ask.shown_slice());
    try testing.expect(screen.shows("Lima"));
    var opt_count: u32 = 0;
    for (screen.ctx.tags.items) |item| {
        if (std.mem.eql(u8, screen.ctx.event_text(item.tag), "ask_option")) opt_count += 1;
    }
    try testing.expectEqual(@as(u32, 1), opt_count);

    // Enter returns focus from filter to card; digit 1 picks Lima (original index 11).
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(1, screen.app.card.ask.cur);
    try testing.expectEqualStrings("", screen.app.card.ask.filter());
    try testing.expect(screen.ctx.find_tag("ask_filter") == null);

    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[11],\"text\":\"\"},{\"picked\":[0],\"text\":\"\"}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}

// no reference test: git grep -n -l 'ask_preview_opt\|ask_preview_md' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:542 (preview), :763 (ask_preview_opt), :773 (ask_preview_md)
test "ask card: option preview pane renders code, diff and hides on bare option" {
    const PREVIEW_REQ =
        "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_prev\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Patch?\\\"," ++
        "\\\"options\\\":[" ++
        "{\\\"label\\\":\\\"CodeOpt\\\",\\\"recommended\\\":true," ++
        "\\\"preview\\\":{\\\"kind\\\":\\\"code\\\",\\\"lang\\\":\\\"zig\\\"," ++
        "\\\"text\\\":\\\"const a = 42;\\\"}}," ++
        "{\\\"label\\\":\\\"DiffOpt\\\"," ++
        "\\\"preview\\\":{\\\"kind\\\":\\\"diff\\\",\\\"text\\\":\\\"-old\\\\n+new\\\"}}," ++
        "{\\\"label\\\":\\\"BareOpt\\\"}" ++
        "]}]}\",\"options\":[\"CodeOpt\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(PREVIEW_REQ);

    try testing.expect(screen.ctx.find_tag("ask_preview") != null);
    try testing.expect(screen.shows("const"));
    try testing.expect(screen.shows("42"));

    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_preview") != null);
    try testing.expect(screen.shows("+new"));

    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_preview") == null);
}

// no reference test: git grep -n -l 'ask_fades\|ask_fold' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:364 (fold), :601 (ask_fades)
test "ask card: scrollable body shows edge fades and header fold collapses card" {
    const MANY_REQ =
        "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_many\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Pick **one**?\\\"," ++
        "\\\"options\\\":[" ++
        "{\\\"label\\\":\\\"Opt01\\\",\\\"description\\\":\\\"desc 1\\\"}," ++
        "{\\\"label\\\":\\\"Opt02\\\",\\\"description\\\":\\\"desc 2\\\"}," ++
        "{\\\"label\\\":\\\"Opt03\\\",\\\"description\\\":\\\"desc 3\\\"}," ++
        "{\\\"label\\\":\\\"Opt04\\\",\\\"description\\\":\\\"desc 4\\\"}," ++
        "{\\\"label\\\":\\\"Opt05\\\",\\\"description\\\":\\\"desc 5\\\"}," ++
        "{\\\"label\\\":\\\"Opt06\\\",\\\"description\\\":\\\"desc 6\\\"}," ++
        "{\\\"label\\\":\\\"Opt07\\\",\\\"description\\\":\\\"desc 7\\\"}," ++
        "{\\\"label\\\":\\\"Opt08\\\",\\\"description\\\":\\\"desc 8\\\"}," ++
        "{\\\"label\\\":\\\"Opt09\\\",\\\"description\\\":\\\"desc 9\\\"}," ++
        "{\\\"label\\\":\\\"Opt10\\\",\\\"description\\\":\\\"desc 10\\\"}," ++
        "{\\\"label\\\":\\\"Opt11\\\",\\\"description\\\":\\\"desc 11\\\"}," ++
        "{\\\"label\\\":\\\"Opt12\\\",\\\"description\\\":\\\"desc 12\\\"}," ++
        "{\\\"label\\\":\\\"Opt13\\\",\\\"description\\\":\\\"desc 13\\\"}," ++
        "{\\\"label\\\":\\\"Opt14\\\",\\\"description\\\":\\\"desc 14\\\"}" ++
        "]}]}\",\"options\":[\"Opt01\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(MANY_REQ);

    try testing.expect(screen.ctx.find_tag("ask_body") != null);
    try testing.expect(screen.ctx.find_tag("ask_fade_bottom") != null);
    try testing.expect(screen.ctx.find_tag("ask_fade_top") == null);

    // Scroll down inside the body: top fade appears.
    const body_pos = try Testing.center_of(screen.ctx, "ask_body");
    try screen.t.push(.{ .wheel = .{ .position = body_pos, .delta = .{ .x = 0, .y = 6 } } });
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_fade_top") != null);

    // Fold collapses body and shows plain question summary without markdown markers.
    try screen.t.click_tag(screen.ctx, "ask_fold");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_body") == null);
    try testing.expect(screen.ctx.find_tag("ask_collapsed_summary") != null);
    try testing.expect(screen.shows("Pick one?"));

    // Fold again expands the card back.
    try screen.t.click_tag(screen.ctx, "ask_fold");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_body") != null);
}

// no reference test: git grep -l ask_attach_paths a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:206-274 (attach/paste/insert), :643-675 (multiline Other)
test "ask card: multiline Other grows, attach_paths and paste_image expand tokens on reply" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(ONE);

    try screen.t.type_char('3');
    try screen.settle();
    try testing.expect(screen.app.card.ask.is_field_focused());

    // Multiline Other grows taller with Shift+Enter.
    const h1 = screen.ctx.box_of(screen.ctx.find_tag("ask_answer").?).?.height;
    try screen.t.write_text("line one");
    try screen.t.press_key(.enter, .{ .shift = true });
    try screen.t.write_text("line two");
    try screen.t.press_key(.enter, .{ .shift = true });
    try screen.t.write_text("line three");
    try screen.settle();
    const h3 = screen.ctx.box_of(screen.ctx.find_tag("ask_answer").?).?.height;
    try testing.expect(h3 > h1);

    // Clear and test attach_paths (plain file mention + image chip) and paste_image.
    screen.app.card.ask.drafts[0].text_len = 0;
    try screen.app.card.ask.attach_paths("/proj/src/main.zig\n/proj/pic.png", "/proj");
    const png_bytes = "\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root_abs = try tmp.dir.realPathFileAlloc(testing.io, ".", screen.arena.allocator());
    try testing.expect(try screen.app.card.ask.paste_image(
        testing.io,
        root_abs,
        root_abs,
        1234,
        png_bytes,
    ));
    // Invalid image bytes are rejected without inserting.
    try testing.expect(!try screen.app.card.ask.paste_image(
        testing.io,
        root_abs,
        root_abs,
        1235,
        "not an image",
    ));
    // Unwritable paste path records the attach_unreadable notice.
    try testing.expect(!try screen.app.card.ask.paste_image(
        testing.io,
        "/dev/null/cannot-create",
        root_abs,
        1236,
        png_bytes,
    ));
    try testing.expect(std.mem.startsWith(u8, screen.app.card.ask.notice(), "cannot read "));

    // Reply expands image chip tokens to [Context #n] markers with the attached context block.
    const reply_json = try screen.app.card.ask.reply(screen.arena.allocator());
    try testing.expect(std.mem.find(u8, reply_json, "@src/main.zig") != null);
    try testing.expect(std.mem.find(u8, reply_json, "[Context #1]") != null);
    try testing.expect(std.mem.find(u8, reply_json, "[Context #2]") != null);
    try testing.expect(std.mem.find(u8, reply_json, "@pic.png") != null);
    try testing.expect(std.mem.find(u8, reply_json, "pasted-2.png") != null);
    try testing.expect(
        std.mem.find(u8, reply_json, @import("../composer/mention.zig").TOK_PAD) == null,
    );
}

// reference: src/gui/app_ask.odin:398 (reveal scrolled option on arrows), :542 (SQL token preview)
test "ask card: arrow reveals clipped option and SQL preview emits keyword token" {
    const LONG_SQL =
        "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_long\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Which database?" ++
        " We need concurrency, backups, migrations, hosting limits and SQL experience." ++
        " We need concurrency, backups, migrations, hosting limits and SQL experience." ++
        " We need concurrency, backups, migrations, hosting limits and SQL experience." ++
        " We need concurrency, backups, migrations, hosting limits and SQL experience." ++
        " We need concurrency, backups, migrations, hosting limits and SQL experience.\\\", " ++
        "\\\"header\\\":\\\"Database\\\",\\\"options\\\":[" ++
        "{\\\"label\\\":\\\"Postgres with a very long label that keeps going past the width " ++
        "of the card so it has to wrap onto another line\\\"," ++
        "\\\"description\\\":\\\"Relational, runs as a separate server; best for many writers " ++
        "and JSON queries. Relational, runs as a separate server; best for many writers and " ++
        "JSON queries. Relational, runs as a separate server; best for many writers.\\\", " ++
        "\\\"recommended\\\":true," ++
        "\\\"preview\\\":{\\\"kind\\\":\\\"code\\\",\\\"lang\\\":\\\"sql\\\"," ++
        "\\\"text\\\":\\\"CREATE TABLE notes (id INTEGER);\\\"}}," ++
        "{\\\"label\\\":\\\"SQLite\\\",\\\"description\\\":\\\"One file.\\\"}," ++
        "{\\\"label\\\":\\\"MySQL\\\"}]}]}\",\"options\":[\"Postgres\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    // Low enough that the second option has no room above the buttons.
    screen.t.frame_metrics = .pixels(.{ .width = 900, .height = 440 }, 1);
    try screen.apply(LONG_SQL);

    try testing.expect(screen.shows("CREATE"));
    try testing.expect(!screen.shows("SQLite"));
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try testing.expect(screen.shows("SQLite"));
    try testing.expect(screen.app.card.ask.body_scroll > 0);
}

// reference: src/gui/app_ask.odin:206 (ask_field_focused drop into Other), :545 (caret scroll)
test "ask card: Other keeps focus past body cap and takes dropped image" {
    const OTHER_REQ =
        "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_other\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Which one?\\\"," ++
        "\\\"options\\\":[{\\\"label\\\":\\\"Alpha\\\"},{\\\"label\\\":\\\"Bravo\\\"}]," ++
        "\\\"allow_other\\\":true}]}\",\"options\":[\"Alpha\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(OTHER_REQ);

    try screen.t.type_char('3');
    try screen.settle();
    try testing.expect(screen.app.card.ask.is_field_focused());

    for (0..18) |_| {
        try screen.t.write_text("line of custom answer");
        try screen.t.press_key(.enter, .{ .shift = true });
    }
    try screen.settle();
    try testing.expect(screen.app.card.ask.is_field_focused());
    try testing.expect(screen.app.card.ask.body_scroll > 0);
    try testing.expect(!screen.shows("Alpha"));

    const path = try screen.t.script.events.append_text(gpa, "/proj/dot.png");
    try screen.t.push(.{ .drop = .{ .path = path, .position = .{ .x = 5, .y = 5 } } });
    try screen.settle();
    try testing.expect(screen.shows("Image"));
    const reply_json = try screen.app.card.ask.reply(screen.arena.allocator());
    try testing.expect(std.mem.find(u8, reply_json, "[Context #1]") != null);
}

// no reference test: git grep -n -l 'ask_pre' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:68 (ask_pre composer focus restore)
test "ask card: composer focus restores on ask close, timeline focus is preserved" {
    const RESOLVED =
        "{\"seq\":2,\"session\":\"s_alpha\",\"type\":\"request.resolved\",\"data\":{" ++
        "\"request\":\"r_ask\",\"session\":\"s_alpha\",\"decision\":{\"cancelled\":true}}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    screen.app.focus = .composer;
    try screen.apply(ONE);
    try testing.expect(screen.app.ask_open);
    try testing.expect(screen.app.ask_restore_composer);

    // Resolving the ask restores composer focus.
    screen.app.focus = .timeline;
    try screen.apply(RESOLVED);
    try testing.expect(!screen.app.ask_open);
    try testing.expectEqual(app_file.Pane.composer, screen.app.focus);

    // Negative case: when timeline had focus before ask opened, focus stays on timeline.
    const ONE2 =
        "{\"seq\":3,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_ask2\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Q?\\\"," ++
        "\\\"options\\\":[{\\\"label\\\":\\\"A\\\"}]}]}\",\"options\":[\"A\"]}}";
    const RESOLVED2 =
        "{\"seq\":4,\"session\":\"s_alpha\",\"type\":\"request.resolved\",\"data\":{" ++
        "\"request\":\"r_ask2\",\"session\":\"s_alpha\",\"decision\":{\"cancelled\":true}}}";
    screen.app.focus = .timeline;
    try screen.apply(ONE2);
    try testing.expect(!screen.app.ask_restore_composer);
    try screen.apply(RESOLVED2);
    try testing.expectEqual(app_file.Pane.timeline, screen.app.focus);
}

// no reference test: git grep -l ask_goto a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask_refs.odin:74 (ask_goto), :147 (ask_chip_draw), :273 (ask_related_list)
test "ask card: quote chip and Related jump pulse timeline row; cut snippet gets tooltip" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(SAID);
    // Add filler messages so SAID scrolls off the top of the viewport.
    for (0..25) |i| {
        var buf: [256]u8 = undefined;
        const msg = try std.fmt.bufPrint(
            &buf,
            "{{\"seq\":{d},\"session\":\"s_alpha\",\"type\":\"item.completed\",\"data\":{{" ++
                "\"id\":\"m_{d}\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
                "\"data\":{{\"text\":\"Filler message line {d} with extra padding.\"}}}}}}",
            .{ i + 2, i, i },
        );
        try screen.apply(msg);
    }
    // Add one long message so its Related snippet overflows and earns a tooltip.
    const LONG_SAID =
        "{\"seq\":28,\"session\":\"s_alpha\",\"type\":\"item.completed\",\"data\":{" ++
        "\"id\":\"u_long\",\"kind\":\"user_message\",\"status\":\"completed\"," ++
        "\"at\":\"1970-01-01T14:35:00Z\",\"data\":{\"text\":" ++
        "\"Why does parser fail tabs when the line is extremely long and keeps going " ++
        "well beyond the width of the ask card related hit row so that the snippet clips.\"}}}";
    try screen.apply(LONG_SAID);
    const REFS2 =
        "{\"seq\":29,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_refs2\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{" ++
        "\\\"question\\\":\\\"Why does the parser fail on tabs?\\\"," ++
        "\\\"refs\\\":[{\\\"quote\\\":\\\"the parser fails on tabs\\\"}]," ++
        "\\\"options\\\":[{\\\"label\\\":\\\"Fix\\\"}]}]}\",\"options\":[\"Fix\"]}}";
    try screen.apply(REFS2);

    // Click quote chip: timeline jumps to row 0 and pulses the quoted range.
    try screen.t.click_tag(screen.ctx, "ask_ref_quote");
    try screen.settle();
    try testing.expect(screen.app.view.pulse != null);
    try testing.expectEqual(@as(u32, 0), screen.app.view.pulse.?.row);
    try testing.expect(screen.ctx.find_tag("ask_pulse") != null);

    // Pulse expires after PULSE_MS.
    screen.t.clock_ms += timeline_view_file.View.PULSE_MS + 100;
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_pulse") == null);

    // Open Related: hover the first hit (newest, long snippet) for its cut snippet tooltip,
    // then click it to jump and pulse its timeline row.
    try screen.t.click_tag(screen.ctx, "ask_related");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_related_hit") != null);
    const tip = try screen.tip_text_of("ask_related_hit");
    try testing.expect(std.mem.find(u8, tip, "related hit row") != null);
    try screen.t.click_tag(screen.ctx, "ask_related_hit");
    try screen.settle();
    try testing.expect(screen.app.view.pulse != null);
    try testing.expect(screen.ctx.find_tag("ask_pulse") != null);
}

// no reference test: git grep -n -l 'ask_row_answer\|ask_pairs_block' a0301b53d -- 'src/gui/*test*'
// reference: src/gui/app_ask.odin:700-740, src/gui/app_tools.odin:555-585
test "ask card: Asked tool row summarizes collapsed answers and renders expanded Q/A pairs" {
    const ASKED_OK =
        "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"item.completed\",\"data\":{" ++
        "\"id\":\"t_ask1\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{\"tool\":\"ask_user\",\"args\":{\"questions\":[{\"question\":" ++
        "\"Which **database**?\"}]},\"output\":\"The user answered:\\n" ++
        "Q: Which **database**?\\nA: SQLite\\nQ: Port?\\nA: 5432\"}}}";
    const SEP =
        "{\"seq\":2,\"session\":\"s_alpha\",\"type\":\"item.completed\",\"data\":{" ++
        "\"id\":\"m_sep\",\"kind\":\"agent_message\",\"status\":\"completed\"," ++
        "\"data\":{\"text\":\"Noted.\"}}}";
    const ASKED_DISMISSED =
        "{\"seq\":3,\"session\":\"s_alpha\",\"type\":\"item.completed\",\"data\":{" ++
        "\"id\":\"t_ask2\",\"kind\":\"tool_call\",\"status\":\"completed\"," ++
        "\"data\":{\"tool\":\"ask_user\",\"args\":{\"questions\":[{\"question\":" ++
        "\"Continue?\"}]},\"output\":\"User dismissed the dialog\"}}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(ASKED_OK);
    try screen.apply(SEP);
    try screen.apply(ASKED_DISMISSED);

    // Collapsed Asked row: plain question + separator + summarized answers.
    try testing.expect(screen.shows("Asked"));
    try testing.expect(screen.ctx.find_tag("ask_row_summary") != null);
    try testing.expect(screen.shows("Which database?"));
    try testing.expect(screen.shows("SQLite · 5432"));
    try testing.expect(screen.ctx.find_tag("ask_pair_question") == null);

    // Expanding row 0 shows Q/A pairs; expanding dismissed row 2 falls back to plain output.
    screen.app.view.set_open(0, true);
    screen.app.view.set_open(2, true);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("ask_pair_question") != null);
    try testing.expect(screen.ctx.find_tag("ask_pair_answer") != null);
    try testing.expect(screen.shows("Port?"));
    try testing.expect(screen.shows("5432"));
    try testing.expect(screen.shows("User dismissed the dialog"));
}

// reference: src/gui/app_ask_refs.odin:142-177 (ask_ref_text: bounded 2-line excerpt + tooltip)
test "ask card: ref file excerpt formats 2 bounded lines and appears in the file chip tooltip" {
    const ask_card = @import("ask_card.zig");
    var buf: [512]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    try ask_card.format_excerpt(&writer, "line 10\nline 11\nline 12\nline 13\nline 14", 10, 12);
    try testing.expect(std.mem.find(u8, writer.buffered(), "› 12  line 12") != null);
    try testing.expect(std.mem.find(u8, writer.buffered(), "  11  line 11") != null);
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(SAID);
    try screen.apply(REFS);
    const batch = try screen.app.paths.take_batch(screen.arena.allocator());
    try testing.expectEqual(2, batch.len);
    const answers = [_]wire.FsExistsAnswer{
        .{ .path = "src/a.zig", .exists = true, .abs = "/p/src/a.zig" },
        .{ .path = "shot.png" },
    };
    try screen.app.paths.receive(gpa, &answers);
    try screen.settle();
    const req = screen.app.card.ask.take_excerpt_request().?;
    try testing.expectEqualStrings("src/a.zig", req.path);
    try testing.expectEqual(@as(u32, 12), req.target_line);
    try screen.app.card.ask.receive_excerpt(
        gpa,
        req.key,
        "const a = 1;\nconst b = 2;\nconst c = 3;",
        req.start_line,
        req.target_line,
    );
    try screen.settle();
    const tip = try screen.tip_text_of("ask_ref_file");
    try testing.expect(std.mem.startsWith(u8, tip, "src/a.zig:12\n\n"));
    try testing.expect(std.mem.find(u8, tip, "const c = 3;") != null);
    try testing.expect(std.mem.endsWith(u8, tip, "\n\nClick to open"));
    // Timezone offset shifts ask_who clock cleanly.
    screen.app.tz_offset_s = 3600;
    try screen.settle();
    try testing.expect(screen.shows("You · 15:32"));
}

test "chip icon size: ask card ref chips draw Tag.ICON_SIZE icons" {
    const expected = titan.Tag.ICON_SIZE.pixels(.file);
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(SAID);
    try screen.apply(REFS);
    const quote_box = screen.ctx.box_of(screen.ctx.find_tag("ask_ref_quote") orelse
        return error.MissingQuoteChip) orelse return error.MissingQuoteChip;
    const file_box = screen.ctx.box_of(screen.ctx.find_tag("ask_ref_file") orelse
        return error.MissingFileChip) orelse return error.MissingFileChip;
    const image_box = screen.ctx.box_of(screen.ctx.find_tag("ask_ref_image") orelse
        return error.MissingImageChip) orelse return error.MissingImageChip;
    var saw_quote = false;
    var saw_file = false;
    var saw_image = false;
    for (screen.ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const data = screen.ctx.data.items[@backingInt(cmd.data)];
        if (data.icon == .none) continue;
        const center = cmd.box.center();
        if (quote_box.contains(center) and data.icon == .message_square) {
            try testing.expectEqual(expected, cmd.box.width);
            try testing.expectEqual(expected, cmd.box.height);
            saw_quote = true;
        }
        if (file_box.contains(center) and data.file_icon == .zig) {
            try testing.expectEqual(expected, cmd.box.width);
            try testing.expectEqual(expected, cmd.box.height);
            saw_file = true;
        }
        if (image_box.contains(center) and data.icon == .image) {
            try testing.expectEqual(expected, cmd.box.width);
            try testing.expectEqual(expected, cmd.box.height);
            saw_image = true;
        }
    }
    try testing.expect(saw_quote);
    try testing.expect(saw_file);
    try testing.expect(saw_image);
}
test "ask card: plain string options render and submit without panicking" {
    const PLAIN = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_plain\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"Where?\\\"," ++
        "\\\"options\\\":[\\\"Sidebar\\\",\\\"Timeline\\\"]}]}\"," ++
        "\"options\":[\"Sidebar\",\"Timeline\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(PLAIN);
    try testing.expect(screen.ctx.find_tag("ask_card") != null);
    try testing.expect(screen.shows("Where?"));
    try testing.expect(screen.shows("Sidebar"));
    try testing.expect(screen.shows("Timeline"));
    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqualStrings(
        "{\"answers\":[{\"picked\":[0],\"text\":\"\"}]}",
        try screen.value(),
    );
}

/// Three options with a sentence of description each, a reason and a recommendation, on the
/// first of two questions: the longest card of an everyday question.
const THREE = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
    "\"request\":\"r_three\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
    "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":" ++
    "\\\"Which cache should the parser use for the tokens of a file?\\\"," ++
    "\\\"context\\\":\\\"The choice sets the memory limit of each session.\\\"," ++
    "\\\"recommendation\\\":\\\"it holds **one** copy of each file\\\",\\\"options\\\":[" ++
    "{\\\"label\\\":\\\"Shared cache\\\",\\\"recommended\\\":true,\\\"description\\\":" ++
    "\\\"All sessions read one cache; the host frees the oldest file when it is full.\\\"}," ++
    "{\\\"label\\\":\\\"Cache per session\\\",\\\"description\\\":" ++
    "\\\"Each session keeps its own tokens; two sessions on one file hold them twice.\\\"}," ++
    "{\\\"label\\\":\\\"No cache\\\",\\\"description\\\":" ++
    "\\\"The parser reads the file again for each request; it uses the least memory.\\\"}" ++
    "],\\\"allow_other\\\":true},{\\\"question\\\":\\\"Second?\\\"," ++
    "\\\"options\\\":[{\\\"label\\\":\\\"b\\\"}]}]}\",\"options\":[\"Shared cache\"]}}";

fn rect_of(screen: *const Screen, tag: []const u8) !titan.Rect {
    const id = screen.ctx.find_tag(tag) orelse return error.TagNotFound;
    return screen.ctx.box_of(id) orelse error.TagNotFound;
}

test "ask card: a small window shows all three options above the buttons" {
    for ([_]Metrics{
        pixels,
        .pixels(.{ .width = 1400, .height = 900 }, 1),
    }) |metrics| {
        var screen: Screen = .{};
        try screen.init();
        defer screen.deinit();
        screen.t.frame_metrics = metrics;
        try screen.apply(THREE);
        const view = try rect_of(&screen, "ask_body");
        const footer = try rect_of(&screen, "ask_footer");
        try testing.expect(view.y + view.height <= footer.y);
        var rows: u32 = 0;
        var last_bottom: f32 = view.y;
        for (screen.ctx.tags.items) |item| {
            const tag = screen.ctx.event_text(item.tag);
            const row_tag = std.mem.eql(u8, tag, "ask_option") or
                std.mem.eql(u8, tag, "ask_other");
            if (!row_tag) continue;
            const row = screen.ctx.box_of(item.id) orelse return error.TagNotFound;
            rows += 1;
            try testing.expect(row.y >= last_bottom);
            last_bottom = row.y + row.height;
        }
        // Three options and Other, all in the part of the body that shows.
        try testing.expectEqual(4, rows);
        try testing.expect(last_bottom <= view.y + view.height);
        // No empty band under the last row, and the card stays below the tabs.
        try testing.expect(view.y + view.height - last_bottom <= 8);
        const card = try rect_of(&screen, "ask_card");
        const timeline = try rect_of(&screen, "timeline");
        try testing.expect(card.y >= timeline.y);
        try testing.expect(screen.shows("Recommended: Shared cache"));
        try testing.expect(!screen.shows("**"));
    }
}

// User decision 2026-12-22 (#2638): with a question open the notice goes above the card.
test "ask card: a notice stays above the card, and each button of the card takes its click" {
    for ([_]Metrics{
        pixels,
        .pixels(.{ .width = 1400, .height = 900 }, 1),
    }) |metrics| for ([_][]const u8{ "ask_cancel", "ask_decide", "ask_next" }) |button| {
        var screen: Screen = .{};
        try screen.init();
        defer screen.deinit();
        screen.t.frame_metrics = metrics;
        // The card then goes to the right edge, under the toasts.
        screen.app.panels.hidden.set(.right, true);
        screen.app.toasts.observe_disk(15 << 30);
        try screen.apply(TWO);
        try screen.t.type_char('1');
        try screen.settle();
        const card = try rect_of(&screen, "card");
        const toast = try rect_of(&screen, "toast");
        try testing.expectEqual(card.y - 8, toast.y + toast.height);
        try testing.expectEqual(metrics.size.width - 24, toast.x + toast.width);
        try testing.expect(toast.y >= 24);

        try testing.expectEqual(0, screen.app.card.ask.cur);
        try screen.t.click_tag(screen.ctx, button);
        try screen.settle();
        if (std.mem.eql(u8, button, "ask_cancel")) {
            try testing.expect(screen.app.take_intent() == .respond);
        } else {
            try testing.expectEqual(1, screen.app.card.ask.cur);
        }
        try testing.expectEqual(1, screen.app.toasts.count);
    };
}

test "ask card: only the notices that fit above a tall card show, and the older ones wait" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(THREE);
    screen.t.frame_metrics = .pixels(.{ .width = 900, .height = 500 }, 1);
    try screen.settle();
    screen.app.toasts.push(.info, "The parser is ready", screen.t.clock_ms + 4000);
    screen.app.toasts.push(.info, "The build is ready", std.math.maxInt(u32));
    screen.app.toasts.observe_disk(15 << 30);
    try screen.settle();
    // There is no room between the tab bar and the card: all wait.
    try testing.expect(screen.ctx.find_tag("toast") == null);
    screen.t.frame_metrics = .pixels(.{ .width = 900, .height = 640 }, 1);
    try screen.settle();
    const tall = try rect_of(&screen, "card");
    const above = try rect_of(&screen, "toast");
    const tabs = try rect_of(&screen, "center_tabs");
    try testing.expectEqual(tall.y - 8, above.y + 2 * above.height + 8);
    try testing.expect(above.y >= tabs.y + tabs.height);
    try testing.expect(screen.shows("The build is ready"));
    try testing.expect(!screen.shows("The parser is ready"));
    // ⌘Z takes back only what the user can see.
    screen.app.toasts.list[0].undo_kind = .restore_layout;
    try testing.expectEqual(.none, screen.app.toasts.undo_key(true));
    screen.app.toasts.list[0].undo_kind = .info;
    // The time of a notice does not run while it waits, so it then shows for all of its 4000 ms.
    screen.t.clock_ms += 60_000;
    try screen.settle();
    try testing.expectEqual(3, screen.app.toasts.count);
    screen.t.frame_metrics = .pixels(.{ .width = 900, .height = 900 }, 1);
    try screen.settle();
    try testing.expect(screen.shows("The parser is ready"));
    screen.t.clock_ms += 2000;
    try screen.settle();
    try testing.expect(screen.shows("The parser is ready"));
    screen.t.clock_ms += 2000;
    try screen.settle();
    try testing.expect(!screen.shows("The parser is ready"));
    try testing.expectEqual(2, screen.app.toasts.count);
}

test "ask card: an error that comes again while it waits then shows for its time only" {
    const ERROR_MS = @import("../../../layouts/shell/toasts.zig").ERROR_MS;
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(THREE);
    screen.t.frame_metrics = .pixels(.{ .width = 900, .height = 500 }, 1);
    try screen.settle();
    screen.app.toasts.push_error("The build failed", screen.t.clock_ms);
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("toast") == null);
    screen.t.clock_ms += 60_000;
    screen.app.toasts.push_error("The build failed", screen.t.clock_ms);
    try screen.settle();
    try testing.expectEqual(1, screen.app.toasts.count);
    screen.t.frame_metrics = .pixels(.{ .width = 900, .height = 900 }, 1);
    try screen.settle();
    try testing.expect(screen.shows("The build failed"));
    screen.t.clock_ms += ERROR_MS - 100;
    try screen.settle();
    try testing.expect(screen.shows("The build failed"));
    screen.t.clock_ms += 100;
    try screen.settle();
    try testing.expectEqual(0, screen.app.toasts.count);
}
test "ask card: the notices above a tall card never cover the tab bar" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(THREE);
    screen.app.toasts.push(.info, "The parser is ready", std.math.maxInt(u32));
    const LONG: [360]u8 = @splat('w');
    screen.app.toasts.push(.failure, &LONG, std.math.maxInt(u32));
    var shown: u32 = 0;
    var height: f32 = 260;
    while (height <= 900) : (height += 20) {
        screen.t.frame_metrics = .pixels(.{ .width = 900, .height = height }, 1);
        try screen.settle();
        const strip = try rect_of(&screen, "center_tabs");
        const id = screen.ctx.find_tag("toast") orelse continue;
        const toast = screen.ctx.box_of(id) orelse return error.TagNotFound;
        shown += 1;
        try testing.expect(toast.y >= strip.y + strip.height);
        try testing.expect(toast.y + toast.height <= (try rect_of(&screen, "card")).y);
    }
    try testing.expect(shown > 0);
}

test "ask card: the note keeps globs, dunder names and code; only paired bold marks go" {
    const GLOBS = "{\"seq\":1,\"session\":\"s_alpha\",\"type\":\"request.opened\",\"data\":{" ++
        "\"request\":\"r_globs\",\"session\":\"s_alpha\",\"kind\":\"select\"," ++
        "\"title\":\"ymir.ask_user {\\\"questions\\\":[{\\\"question\\\":\\\"What to skip?\\\"," ++
        "\\\"context\\\":\\\"Skip src/**/*.zig, lib/**/*.c and __init__.py in **each** run.\\\"," ++
        "\\\"recommendation\\\":\\\"**`a ** b`** and 2**8 stay, **kwargs too\\\"," ++
        "\\\"options\\\":[{\\\"label\\\":\\\"**/*.zig and __main__\\\"," ++
        "\\\"recommended\\\":true},{\\\"label\\\":\\\"None\\\"}]}]}\"," ++
        "\"options\":[\"None\"]}}";
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(GLOBS);
    try testing.expectEqualStrings(
        "Skip src/**/*.zig, lib/**/*.c and __init__.py in each run.\n\n" ++
            "Recommended: **/*.zig and __main__ — `a ** b` and 2**8 stay, **kwargs too",
        screen.app.card.ask.notes[0],
    );
    try testing.expect(screen.shows("src/**/*.zig"));
    try testing.expect(screen.shows("__init__.py"));
}

/// Draws until the window rests. Each painted card has the box `before` or the box at rest: no
/// frame shows a height between them.
fn expect_one_step(screen: *Screen, before: ?titan.Rect) !void {
    var boxes: [16]titan.Rect = undefined;
    var count: usize = 0;
    while (true) {
        const frame = try titan.renderer.run_frame(screen.ctx, &screen.t, &screen.app);
        if (rect_of(screen, "ask_card")) |box| {
            if (count == boxes.len) return error.NotSettled;
            boxes[count] = box;
            count += 1;
        } else |_| {}
        if (frame.refresh == null) break;
    }
    try testing.expect(count > 0);
    const rest = boxes[count - 1];
    for (boxes[0..count]) |box| {
        if (before) |old| if (std.meta.eql(old, box)) continue;
        try testing.expectEqual(rest, box);
    }
}

test "ask card: the first painted frame of a question has its final height" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.feed(THREE);
    try expect_one_step(&screen, null);
    const first = try rect_of(&screen, "ask_card");
    // An unanswered question has no next one.
    try screen.t.type_char('1');
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "ask_next");
    try expect_one_step(&screen, first);
    const second = try rect_of(&screen, "ask_card");
    try testing.expect(second.height < first.height);
    try screen.t.click_tag(screen.ctx, "ask_prev");
    try expect_one_step(&screen, second);
    try testing.expectEqual(first, try rect_of(&screen, "ask_card"));
    // The dot of the first question, from the second.
    try screen.t.click_tag(screen.ctx, "ask_next");
    try screen.settle();
    try testing.expectEqual(1, screen.app.card.ask.cur);
    try screen.t.click_tag(screen.ctx, "ask_dot");
    try expect_one_step(&screen, second);
    try testing.expectEqual(first, try rect_of(&screen, "ask_card"));
}

test "ask card: collect_typed_text returns empty when nothing typed and preserves text on cancel" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.feed(THREE);
    try screen.settle();

    // Nothing typed yet -> empty string.
    const empty = try screen.app.card.ask.collect_typed_text(gpa);
    defer gpa.free(empty);
    try testing.expectEqualStrings("", empty);

    // Pre-populate composer draft, type custom text in AskCard, then cancel with Escape.
    screen.app.composer.set_text("existing draft");
    screen.app.card.ask.insert("custom answer note");
    const collected = try screen.app.card.ask.collect_typed_text(gpa);
    defer gpa.free(collected);
    try testing.expectEqualStrings("custom answer note", collected);

    try screen.t.press_key(.escape, .none);
    try screen.settle();
    try testing.expectEqualStrings(
        "existing draft\ncustom answer note",
        screen.app.composer.text(),
    );
}

test "ask card: a slider number has no field, and the keys move it to a step and to its ends" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(SLIDER);
    try testing.expect(screen.ctx.find_tag("ask_number.slider") != null);
    try testing.expect(screen.ctx.find_tag("ask_number.field") == null);
    try testing.expect(screen.shows("120"));
    try screen.t.press_key(.right, .{});
    try screen.settle();
    try testing.expect(screen.shows("125"));
    try screen.t.press_key(.home, .{});
    try screen.settle();
    try testing.expectEqual(0, screen.app.card.ask.drafts[0].number);
    try screen.t.press_key(.end, .{});
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[],\"text\":\"\",\"number\":600}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}

test "ask card: a typed number replaces the old one, and Enter sends it" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(INPUT);
    try testing.expect(screen.ctx.find_tag("ask_number.slider") == null);
    try testing.expect(screen.ctx.find_tag("ask_number.field") != null);
    try screen.t.type_char('4');
    try screen.settle();
    try screen.t.type_char('5');
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[],\"text\":\"\",\"number\":45}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}

test "ask card: the button sends the number that is still in the field, held to its bounds" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(INPUT);
    for ("9999") |byte| {
        try screen.t.type_char(byte);
        try screen.settle();
    }
    try screen.t.click_tag(screen.ctx, "ask_next");
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[],\"text\":\"\",\"number\":600}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}

test "ask card: a text that is not a number is not sent" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(INPUT);
    for ("4-") |byte| {
        try screen.t.type_char(byte);
        try screen.settle();
    }
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try testing.expect(screen.app.card.ask.number_invalid);
}

test "ask card: a preset sets the slider and the field together" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.apply(BOTH);
    try testing.expect(screen.ctx.find_tag("ask_number.slider") != null);
    try testing.expect(screen.ctx.find_tag("ask_number.field") != null);
    try screen.t.click_tag(screen.ctx, "ask_number.preset_0");
    try screen.settle();
    try testing.expectEqual(30, screen.app.card.ask.drafts[0].number);
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    const reply = "{\"answers\":[{\"picked\":[],\"text\":\"\",\"number\":30}]}";
    try testing.expectEqualStrings(reply, try screen.value());
}
