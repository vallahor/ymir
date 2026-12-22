//! Row 501: a request comes through the live event handler between input batches.
const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const app_file = @import("../../app.zig");
const link = @import("../../services/link.zig");
const Testing = titan.testing.Testing;
const testing = std.testing;
const gpa = testing.allocator;

const opened =
    \\{"type":"request.opened","session":"s","seq":1,"data":{"request":"first",
    \\"session":"s","kind":"tool","reason":"Run tool?","available_decisions":["once","deny"]}}
;
const queued =
    \\{"type":"request.opened","session":"s","seq":2,"data":{"request":"next",
    \\"session":"s","kind":"command","reason":"Run command?","available_decisions":["deny"]}}
;
const resolved =
    \\{"type":"request.resolved","session":"s","seq":3,"data":{"request":"first",
    \\"decision":"deny","author":{"id":"user"}}}
;

const Screen = struct {
    app: app_file.App,
    ctx: *titan.Context,
    renderer: Testing,

    fn init(s: *Screen) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        try s.app.set_sessions(&.{.{ .id = "s", .title = "Session", .status = .idle }});
        try s.app.set_current("s");
        s.ctx = try titan.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.renderer = .init(gpa, .pixels(.{ .width = 900, .height = 500 }, 1));
        errdefer s.renderer.deinit();
        try s.frame();
        try s.renderer.click_tag(s.ctx, "prompt");
        try s.renderer.write_text("draft");
        try s.frame();
        try s.expect_quiet();
    }

    fn deinit(s: *Screen) void {
        s.renderer.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn frame(s: *Screen) !void {
        _ = try s.renderer.settle(s.ctx, &s.app);
    }

    fn receive(s: *Screen, line: []const u8) !void {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const event = try std.json.parseFromSliceLeaky(wire.Event, arena, line, .{});
        try testing.expectEqual(.applied, try link.apply(&s.app, arena, .{ .event = event }));
    }

    fn expect_quiet(s: *Screen) !void {
        try testing.expectEqual(app_file.Intent.none, s.app.take_intent());
        try testing.expectEqualStrings("draft", s.app.composer.text());
    }

    fn expect_answer(s: *Screen, id: []const u8, decision: wire.ApprovalDecision) !void {
        const expected: app_file.Intent = .{ .respond = .{ .decision = decision } };
        try testing.expectEqual(expected, s.app.take_intent());
        try testing.expectEqualStrings(id, s.app.card.request());
        try s.expect_quiet();
    }

    fn label_position(s: *Screen, label: []const u8) !titan.event.Point {
        for (s.ctx.commands.items) |command| {
            // The timeline can show the same reason behind the approval.
            if (command.z == 0 or command.kind != .text) continue;
            const bytes = s.ctx.event_text(command.kind.text.text);
            if (std.mem.eql(u8, bytes, label)) return command.box.center();
        }
        return error.LabelNotShown;
    }
};

test "app card: arrival takes neither y nor Enter; a later Tab and decision work" {
    for ([_]bool{ false, true }) |enter| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        if (enter) try s.renderer.press_key(.enter, .{}) else try s.renderer.type_char('y');
        try s.receive(opened);
        try s.frame();
        try s.expect_quiet();
        const regions = .{ "card_reason", "card_body", "prompt_card", "session_0", "main_tab" };
        inline for (regions) |tag| try testing.expect(s.ctx.find_tag(tag) != null);
        try s.renderer.type_char('n');
        try s.renderer.paste("ignored");
        try s.frame();
        try s.expect_quiet();
        try s.renderer.press_key(.tab, .{});
        try s.renderer.press_key(.enter, .{});
        try s.frame();
        try s.expect_quiet();
        try s.renderer.type_char('s'); // Not offered.
        try s.frame();
        try s.expect_quiet();
        try s.renderer.press_key(.down, .{});
        try s.frame();
        try s.renderer.press_key(.enter, .{});
        try s.frame();
        try s.expect_answer("first", .deny);
    }
}

test "app card: recent typing guards a quiet arrival; repeats cannot arm or answer" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.receive(opened);
    try s.frame();
    try s.renderer.push(.{ .key = .{ .code = .tab, .action = .repeat } });
    try s.frame();
    try s.renderer.type_char('y');
    try s.frame();
    try s.expect_quiet();
    try s.renderer.press_key(.tab, .{});
    try s.frame();
    try s.renderer.push(.{ .key = .{ .code = .enter, .action = .repeat } });
    try s.renderer.push(.{ .key = .{ .code = .codepoint, .codepoint = 'y', .action = .repeat } });
    try s.frame();
    try s.expect_quiet();
    try s.renderer.type_char('y');
    try s.frame();
    try s.expect_answer("first", .once);
}

test "app card: click the reason to arm or click an offered decision directly" {
    for ([_]bool{ false, true }) |direct| {
        var s: Screen = undefined;
        try s.init();
        defer s.deinit();
        try s.receive(opened);
        try s.frame();
        if (direct) {
            try s.renderer.click(try s.label_position("n  Deny"));
        } else {
            try s.renderer.click(try s.label_position("Run tool?"));
            try s.renderer.type_char('y');
            try s.frame();
            try s.expect_quiet();
            try s.renderer.type_char('n');
        }
        try s.frame();
        try s.expect_answer("first", .deny);
    }
}

test "app card: a request replacing a popup rejects its pending Tab and Enter" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    // The gear opens the settings window, so open the settings popup directly.
    s.app.palette.open_settings();
    try s.frame();
    try testing.expect(s.app.palette.shown);
    _ = s.app.take_intent(); // Opening the popup can request its lists.
    try s.renderer.press_key(.tab, .{});
    try s.renderer.press_key(.enter, .{});
    try s.receive(opened);
    try s.frame();
    try s.expect_quiet();
    try s.renderer.type_char('y');
    try s.frame();
    try s.expect_quiet();
    try s.renderer.click(try s.label_position("n  Deny"));
    try s.frame();
    try s.expect_answer("first", .deny);
}

test "app card: the next request cannot inherit a press or an armed keyboard" {
    var s: Screen = undefined;
    try s.init();
    defer s.deinit();
    try s.receive(opened);
    try s.frame();
    try s.renderer.press_key(.tab, .{});
    try s.frame();
    const point = try s.label_position("y  Allow once");
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    try s.frame();
    try s.expect_quiet();
    try s.receive(queued);
    try s.receive(resolved);
    try s.renderer.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    try s.frame();
    try s.renderer.press_key(.enter, .{});
    try s.frame();
    try s.expect_quiet();
    try s.renderer.press_key(.tab, .{});
    try s.frame();
    try s.renderer.press_key(.enter, .{});
    try s.frame();
    try s.expect_answer("next", .deny);
}
