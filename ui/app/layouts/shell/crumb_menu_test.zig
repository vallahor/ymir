//! Session and subagent selection through the real title strip, tab strip and center card.
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const App = @import("../../app.zig").App;
const link = @import("../../services/link.zig");
const testing = std.testing;
const gpa = testing.allocator;
const Testing = titan.testing.Testing;

const first: client.wire.SubagentInfo = .{
    .session = "w_first",
    .state = "queued",
    .name = "First task",
};
const second: client.wire.SubagentInfo = .{
    .session = "w_second",
    .state = "running",
    .name = "Second task",
};

const Screen = struct {
    app: App,
    ctx: *titan.Context,
    t: Testing,

    fn init(s: *Screen, subagents: []const client.wire.SubagentInfo) !void {
        s.app = .init(gpa);
        errdefer s.app.deinit();
        s.app.set_project("project");
        try s.app.set_sessions(&.{.{ .id = "root", .title = "Root title", .status = .idle }});
        try s.app.set_current("root");
        try testing.expect(!s.app.subagents.load(subagents, &.{}));
        s.ctx = try titan.Context.create(gpa, .{});
        errdefer s.ctx.destroy(gpa);
        s.t = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
        errdefer s.t.deinit();
        try s.settle();
    }

    fn deinit(s: *Screen) void {
        s.t.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn settle(s: *Screen) !void {
        _ = try s.t.settle(s.ctx, &s.app);
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.t.click_tag(s.ctx, tag);
        try s.settle();
    }

    fn expect_text(s: *Screen, needle: []const u8) !void {
        try testing.expect(std.mem.find(u8, s.t.recorded(), needle) != null);
    }

    fn box(s: *Screen, tag: []const u8) !titan.metrics.Rect {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        return s.ctx.box_of(id) orelse error.BoxNotFound;
    }
};

// no reference test: the tab_active fill of the active subagent and Main tabs is a user decision
// (lesson 170, docs/lessons/decisions/), not reference behavior.
test "subagent breadcrumb: pick the second subagent and return to Main without moving the cards" {
    var s: Screen = undefined;
    try s.init(&.{first});
    defer s.deinit();
    // The second choice arrives after the first frame on the subscribed session's event path.
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const update = try std.json.parseFromSliceLeaky(client.wire.Event, arena.allocator(),
        \\{"session":"root","seq":2,"type":"subagent.updated",
        \\ "data":{"session":"w_second","state":"running","name":"Second task"}}
    , .{});
    const change = try link.apply(&s.app, arena.allocator(), .{ .event = update });
    try testing.expectEqual(.applied, change);
    try s.settle();
    const regions = [_][]const u8{
        "title", "sidebar_card", "center_card", "right_card", "panel_pair",
    };
    var boxes: [regions.len]titan.metrics.Rect = undefined;
    for (&regions, &boxes) |tag, *rect| rect.* = try s.box(tag);
    try s.expect_text("\"Main\" tag=crumb_owner");
    try s.click("crumb_subagent");
    try s.expect_text("z=10 role=ui color=text \"Root title\"");
    try s.expect_text("z=10 role=ui color=muted \"idle\"");
    try s.expect_text("z=10 role=ui color=muted \"running\"");
    try s.expect_text("z=10 role=ui color=muted \"queued\"");
    for (&regions, boxes) |tag, rect| try testing.expectEqual(rect, try s.box(tag));
    try s.click("crumb_pick_w_second");
    const active = s.app.active_subagent_tab() orelse return error.NoSubagentTab;
    try testing.expectEqualStrings(second.session, s.app.subagent_tab_id(active));
    try s.expect_text("\"Second task\" tag=crumb_owner");
    // The active subagent tab is a notebook tab in tab_active (lesson 170).
    try s.expect_text("color=tab_active radius=round tag=subagent_tab_0");
    try testing.expect(s.ctx.find_tag("subagent_bar_back") != null);
    try testing.expect(s.ctx.find_tag("prompt") == null);
    try s.click("crumb_session");
    try s.click("crumb_main");
    try testing.expectEqual(null, s.app.active_subagent_tab());
    // Main closes the unpinned subagent tab (user decision 2026-12-02).
    try testing.expectEqual(0, s.app.subagent_tab_count());
    try s.expect_text("\"Main\" tag=crumb_owner");
    try s.expect_text("color=tab_active radius=round tag=main_tab");
    try testing.expect(s.ctx.find_tag("prompt") != null);
    try testing.expectEqualStrings("root", s.app.current().?);
    for (&regions, boxes) |tag, rect| try testing.expectEqual(rect, try s.box(tag));
}

test "subagent breadcrumb: session with no subagents explains empty roster and cannot select" {
    var s: Screen = undefined;
    try s.init(&.{});
    defer s.deinit();
    try testing.expect(s.ctx.find_tag("crumb_subagent") == null);
    try s.click("crumb_session");
    try testing.expect(s.ctx.find_tag("crumb_empty") != null);
    try s.expect_text("\"No subagents\"");
    try s.expect_text("Start a subagent from chat to see it here.");
    try s.click("crumb_main");
    try s.t.press_key(.down, .{});
    try s.t.press_key(.enter, .{});
    try s.settle();
    try testing.expect(s.ctx.find_tag("crumb_choices") != null);
    try testing.expectEqual(0, s.app.subagent_tab_count());
    try testing.expectEqual(.none, s.app.take_intent());
}

test "subagent breadcrumb: keyboard traversal opens the menu and selects the highlighted subagent" {
    var s: Screen = undefined;
    try s.init(&.{ first, second });
    defer s.deinit();
    const subagent = s.ctx.find_tag("crumb_subagent").?;
    // Shift+Tab is widget traversal; plain Tab outside the menu changes panes.
    for (0..64) |_| {
        if (s.ctx.focus == subagent) break;
        try s.t.press_key(.tab, .{ .shift = true });
        try s.settle();
    } else return error.CrumbNotReachable;
    try s.t.press_key(.enter, .{});
    try s.settle();
    try testing.expect(s.ctx.find_tag("crumb_choices") != null);
    try s.t.press_key(.down, .{});
    try s.t.press_key(.down, .{});
    try s.t.press_key(.enter, .{});
    try s.settle();
    const active = s.app.active_subagent_tab() orelse return error.NoSubagentTab;
    try testing.expectEqualStrings(second.session, s.app.subagent_tab_id(active));
    try s.expect_text("\"Second task\" tag=crumb_owner");
    // Opening a subagent asks for its read-only view and nothing else.
    try testing.expectEqual(.subagent_read, s.app.take_intent());
}

test "subagent breadcrumb: Escape cancels and an outside click does not activate the panel toggle" {
    var s: Screen = undefined;
    try s.init(&.{ first, second });
    defer s.deinit();
    try s.click("crumb_session");
    try s.t.press_key(.down, .{});
    try s.t.paste("not for the prompt");
    try s.t.press_key(.escape, .{});
    try s.settle();
    try testing.expect(s.ctx.find_tag("crumb_choices") == null);
    try testing.expectEqualStrings("", s.app.composer.text());
    try testing.expectEqual(.none, s.app.take_intent());
    try s.click("crumb_subagent");
    try s.click("toggle_diff");
    try testing.expect(s.ctx.find_tag("crumb_choices") == null);
    try testing.expect(s.app.panels.shown(.right));
    try testing.expectEqual(0, s.app.subagent_tab_count());
}

test "subagent breadcrumb: a new modal takes priority without taking the menu Enter" {
    var s: Screen = undefined;
    try s.init(&.{first});
    defer s.deinit();
    try s.click("crumb_subagent");
    try s.t.press_key(.down, .{});
    try s.settle();
    try s.expect_text("color=selection radius=round tag=crumb_pick_w_first");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const request = try std.json.parseFromSliceLeaky(client.wire.Event, arena.allocator(),
        \\{"seq":1,"session":"root","type":"request.opened","data":{"request":"r_1",
        \\ "session":"root","kind":"tool","reason":"Check the file",
        \\ "available_decisions":["once","deny"]}}
    , .{});
    const change = try link.apply(&s.app, arena.allocator(), .{ .event = request });
    try testing.expectEqual(.applied, change);
    try s.t.press_key(.enter, .{});
    try s.settle();
    try testing.expectEqual(null, s.app.active_subagent_tab());
    try testing.expectEqual(0, s.app.subagent_tab_count());
    try testing.expect(s.ctx.find_tag("crumb_choices") == null);
    try testing.expect(s.ctx.find_tag("card_body") != null);
    try testing.expect(s.app.modal_shown);
    try testing.expectEqualStrings("r_1", s.app.card.request());
    try testing.expectEqual(.none, s.app.take_intent());
    // Click the offered decision at its rendered location. Its row has no test tag.
    for (s.ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (!std.mem.eql(u8, s.ctx.event_text(cmd.kind.text.text), "n  Deny")) continue;
        try s.t.click(cmd.box.center());
        break;
    } else return error.DecisionNotShown;
    try s.settle();
    const intent = s.app.take_intent();
    try testing.expect(intent == .respond);
    try testing.expectEqual(.deny, intent.respond.decision);
}

test "subagent breadcrumb: a reordered roster does not give a captured press to another subagent" {
    var s: Screen = undefined;
    try s.init(&.{ first, second });
    defer s.deinit();
    try s.click("crumb_subagent");
    const point = try Testing.center_of(s.ctx, "crumb_pick_w_first");
    try s.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    try s.settle();
    try testing.expect(!s.app.subagents.load(&.{ second, first }, &.{}));
    try s.settle();
    try testing.expect((try s.box("crumb_pick_w_second")).contains(point));
    try s.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    try s.settle();
    try testing.expectEqual(0, s.app.subagent_tab_count());
    try s.click("crumb_pick_w_first");
    try testing.expectEqualStrings(
        first.session,
        s.app.subagent_tab_id(s.app.active_subagent_tab().?),
    );
    try s.expect_text("\"First task\" tag=crumb_owner");
}
fn inside(rect: titan.metrics.Rect, point: titan.metrics.Point) bool {
    return point.x >= rect.x and point.x < rect.x + rect.width and
        point.y >= rect.y and point.y < rect.y + rect.height;
}

// no reference test: git -C <reference> grep -n -i 'titlebar\|drag_add\|TITLE_H' a0301b53d --
// 'src/**/*_test.odin' tests (no match). Behavior: src/gui/app_header.odin:902 and :939-941.
test "title strip: the title inset moves the breadcrumb past the buttons; the empty strip drags" {
    var s: Screen = undefined;
    try s.init(&.{});
    defer s.deinit();
    const before = try s.box("crumb_session");
    s.t.inset = 120;
    s.ctx.refresh(@src());
    try s.settle();
    const title = try s.box("title");
    const crumb = try s.box("crumb_project");
    const session = try s.box("crumb_session");
    const pair = try s.box("panel_pair");
    try testing.expect(session.x > before.x);
    const rects = s.t.drag.slice();
    try testing.expectEqual(3, rects.len);
    // The left part: from the window's left edge past the inset, up to the first crumb.
    try testing.expectEqual(title.x, rects[0].x);
    try testing.expect(rects[0].width >= 120);
    const nav_fwd = try s.box("hdr_nav_fwd");
    try testing.expectEqual(nav_fwd.x + nav_fwd.width, rects[1].x);
    try testing.expect(rects[1].x + rects[1].width <= crumb.x);
    // The middle part: between the breadcrumb and the pane toggles.
    try testing.expect(rects[2].x >= session.x + session.width);
    try testing.expect(rects[2].x + rects[2].width <= pair.x);
    try testing.expect(rects[2].width > 0);
    for (rects) |rect| {
        try testing.expectEqual(title.y, rect.y);
        try testing.expectEqual(title.height, rect.height);
        try testing.expect(!inside(rect, crumb.center()));
        try testing.expect(!inside(rect, session.center()));
        try testing.expect(!inside(rect, pair.center()));
    }
}

// reference: src/gui/app_popups_test.odin:45
test "subagent breadcrumb: session title menu takes menu keys only and keeps composer typing" {
    var s: Screen = undefined;
    try s.init(&.{ first, second });
    defer s.deinit();
    try s.click("prompt");
    try s.click("crumb_session");
    try testing.expect(s.ctx.find_tag("crumb_choices") != null);
    // Typing goes to the composer while the menu stays open.
    try s.t.write_text("hi");
    try s.settle();
    try testing.expectEqualStrings("hi", s.app.composer.text());
    try testing.expect(s.ctx.find_tag("crumb_choices") != null);
    // Menu keys still navigate and Esc closes the menu.
    try s.t.press_key(.down, .{});
    try s.settle();
    try s.expect_text("color=selection radius=round tag=crumb_pick_w_first");
    try s.t.press_key(.escape, .{});
    try s.settle();
    try testing.expect(s.ctx.find_tag("crumb_choices") == null);
    // Reopen and close with a click outside.
    try s.click("crumb_session");
    try testing.expect(s.ctx.find_tag("crumb_choices") != null);
    try s.click("toggle_diff");
    try testing.expect(s.ctx.find_tag("crumb_choices") == null);
}

test "subagent breadcrumb: loading state shows spinner and hides empty text at narrow and wide" {
    const widths = [_]f32{ 640, 1400 };
    for (widths) |w| {
        var s: Screen = undefined;
        try s.init(&.{});
        defer s.deinit();
        s.t.frame_metrics = .pixels(.{ .width = w, .height = 900 }, 1);
        s.app.subagents.loading = true;
        try s.settle();
        try s.click("crumb_session");
        const loading_box = try s.box("crumb_loading");
        const spin_box = try s.box("crumb_loading_spinner");
        try testing.expect(spin_box.x >= loading_box.x);
        try testing.expect(s.ctx.find_tag("crumb_empty") == null);
        try s.expect_text("Loading subagents…");
        try testing.expect(std.mem.find(u8, s.t.recorded(), "\"No subagents\"") == null);

        try testing.expect(!s.app.subagents.load(&.{}, &.{}));
        try s.settle();
        const empty_box = try s.box("crumb_empty");
        try testing.expect(empty_box.width > 0);
        try testing.expect(s.ctx.find_tag("crumb_loading") == null);
        try s.expect_text("\"No subagents\"");
    }
}

test "title strip: compact muted separator and symmetric crumb_part insets at s1 and s2" {
    const frame_layout = @import("frame_layout.zig");
    for ([_]f32{ 1, 2 }) |density| {
        var s: Screen = undefined;
        try s.init(&.{});
        defer s.deinit();
        s.t.frame_metrics = titan.Metrics.pixels(.{ .width = 1400, .height = 900 }, 1)
            .with_density(density);
        s.ctx.refresh(@src());
        try s.settle();

        const sizes = frame_layout.Sizes.of(&s.t.frame_metrics);
        try testing.expectApproxEqAbs(@as(f32, 12), sizes.crumb_separator, 0.01);
        const sep = try s.box("crumb_sep_project");
        try testing.expectApproxEqAbs(sizes.crumb_separator, sep.width, 0.01);

        var sep_color: ?titan.command.ColorToken = null;
        var sep_icon: ?titan.metrics.Rect = null;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.kind != .text or cmd.data == .none) continue;
            const data = s.ctx.data.items[@backingInt(cmd.data)];
            if (data.icon != .chevron_right) continue;
            if (sep.contains(cmd.box.center())) {
                sep_color = data.color;
                sep_icon = cmd.box;
                break;
            }
        }
        try testing.expectEqual(
            titan.command.ColorToken.muted,
            sep_color orelse return error.MissingSep,
        );
        const icon_box = sep_icon orelse return error.MissingSep;
        const eps = 0.5 / density;
        try testing.expect(icon_box.x >= sep.x - eps);
        try testing.expect(icon_box.y >= sep.y - eps);
        try testing.expect(icon_box.x + icon_box.width <= sep.x + sep.width + eps);
        try testing.expect(icon_box.y + icon_box.height <= sep.y + sep.height + eps);
        try testing.expectApproxEqAbs(sep.center().x, icon_box.center().x, eps);
        try testing.expectApproxEqAbs(sep.center().y, icon_box.center().y, eps);

        // P1 / M4: symmetric Space.sm insets on crumb_project with zero trailing slack.
        const proj = try s.box("crumb_project");
        var proj_text: ?titan.metrics.Rect = null;
        for (s.ctx.commands.items) |cmd| {
            if (cmd.kind != .text) continue;
            if (!std.mem.eql(u8, s.ctx.event_text(cmd.kind.text.text), "project")) continue;
            if (proj.contains(cmd.box.center())) {
                proj_text = cmd.box;
                break;
            }
        }
        const tbox = proj_text orelse return error.MissingProjectText;
        const pad: f32 = @floatFromInt(s.t.frame_metrics.space(.sm));
        const left = tbox.x - proj.x;
        const right = (proj.x + proj.width) - (tbox.x + tbox.width);
        try testing.expectApproxEqAbs(pad, left, 1.0 / density);
        try testing.expectApproxEqAbs(pad, right, 1.0 / density);
        try testing.expectApproxEqAbs(left, right, 1.0 / density);
    }
}
