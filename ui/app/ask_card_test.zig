//! The ask card through the ymui testing renderer: an ask_user select draws its question, its
//! options and the Recommended badge; a digit and Enter, or the Other field, give the reply the
//! server reads; many questions page with Next, Previous and Submit answers.

const std = @import("std");
const ymui = @import("ymui");
const ymir_client = @import("ymir_client");
const app_file = @import("app.zig");
const card_file = @import("card.zig");

const wire = ymir_client.wire;
const testing = std.testing;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
const Metrics = ymui.Metrics;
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
        const arena = screen.arena.allocator();
        const options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };
        const event = try std.json.parseFromSliceLeaky(wire.Event, arena, line, options);
        _ = try screen.app.timeline.apply(arena, event);
        try screen.settle();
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
            if (cmd.z != ymui.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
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
