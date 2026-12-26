//! Exercise the row controls with pointer input, and read subagent events on the normal link.
const std = @import("std");
const titan = @import("titan");
const client = @import("ymir_client");
const link = @import("../../services/link.zig");
const read_host_ready = @import("../../services/link_test.zig").read_host_ready;
const subagent_tabs = @import("../../pages/chat/subagents/subagent_tabs.zig");
const App = @import("../../app.zig").App;
const T = std.testing;
const gpa = T.allocator;
const Testing = titan.testing.Testing;

const Screen = struct {
    app: App,
    ctx: *titan.Context,
    t: Testing,

    fn init() !Screen {
        return .{
            .app = .init(gpa),
            .ctx = try titan.Context.create(gpa, .{}),
            .t = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1)),
        };
    }

    fn deinit(s: *Screen) void {
        s.t.deinit();
        s.ctx.destroy(gpa);
        s.app.deinit();
    }

    fn frame(s: *Screen) !void {
        _ = try s.t.settle(s.ctx, &s.app);
    }

    fn click(s: *Screen, tag: []const u8) !void {
        try s.t.click_tag(s.ctx, tag);
        try s.frame();
    }

    fn open_menu(s: *Screen, tag: []const u8) !void {
        const position = try Testing.center_of(s.ctx, tag);
        try s.t.push(.{ .mouse = .{
            .button = .right,
            .action = .press,
            .position = position,
        } });
        try s.frame();
    }

    fn dismiss(s: *Screen, tag: []const u8) !void {
        try s.open_menu(tag);
        try s.click("session_dismiss_subagents");
    }

    fn shown(s: *const Screen, tag: []const u8) bool {
        return s.ctx.find_tag(tag) != null;
    }

    fn load_subagents(s: *Screen, rows: []const client.wire.SubagentInfo) !void {
        try T.expect(!s.app.load_subagents(rows));
        try s.frame();
    }

    fn subagent_update(s: *Screen, comptime data: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        const json = "{\"session\":\"root\",\"type\":\"subagent.updated\",\"data\":" ++ data ++ "}";
        const event = try std.json.parseFromSliceLeaky(client.wire.Event, scratch, json, .{});
        try T.expectEqual(.applied, try link.apply(&s.app, scratch, .{ .event = event }));
        try s.frame();
    }

    fn selected(s: *Screen, tag: []const u8) !bool {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        const box = s.ctx.box_of(id) orelse return error.TagNotFound;
        for (s.ctx.commands.items) |c| {
            if (c.kind != .rectangle or c.data == .none) continue;
            if (!std.meta.eql(c.box, box)) continue;
            if (s.ctx.data.items[@backingInt(c.data)].color == .selection) return true;
        }
        return false;
    }
    fn row_fill(s: *Screen, tag: []const u8) !?titan.command.Rgba {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        const box = s.ctx.box_of(id) orelse return error.TagNotFound;
        for (s.ctx.commands.items) |c| {
            if (c.kind != .rectangle or c.data == .none) continue;
            if (!std.meta.eql(c.box, box)) continue;
            return c.kind.rectangle.color;
        }
        return null;
    }

    /// The data of the one icon drawn inside the row `tag`.
    fn row_icon(s: *Screen, tag: []const u8) !titan.command.UserData {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        const row = s.ctx.box_of(id) orelse return error.TagNotFound;
        var found: ?titan.command.UserData = null;
        for (s.ctx.commands.items) |c| {
            if (c.kind != .text or c.data == .none) continue;
            const data = s.ctx.data.items[@backingInt(c.data)];
            if (data.icon == .none) continue;
            const center: titan.metrics.Point = .{
                .x = c.box.x + c.box.width / 2,
                .y = c.box.y + c.box.height / 2,
            };
            if (!row.contains(center)) continue;
            if (found != null) return error.TooManyIcons;
            found = data;
        }
        return found orelse error.IconNotFound;
    }

    /// The box of the text command `text` drawn inside the row `tag`.
    fn text_box(s: *const Screen, tag: []const u8, text: []const u8) !titan.metrics.Rect {
        const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
        const row = s.ctx.box_of(id) orelse return error.TagNotFound;
        for (s.ctx.commands.items) |c| {
            if (c.kind != .text) continue;
            if (!std.mem.eql(u8, text, s.ctx.event_text(c.kind.text.text))) continue;
            const center: titan.metrics.Point = .{
                .x = c.box.x + c.box.width / 2,
                .y = c.box.y + c.box.height / 2,
            };
            if (row.contains(center)) return c.box;
        }
        return error.TextNotFound;
    }

    fn owner(s: *Screen) !void {
        try s.app.set_sessions(&.{.{ .id = "root", .status = .idle }});
        try s.app.set_current("root");
        try s.frame();
        try T.expect(s.ctx.find_tag("subagent_fold_0") == null);
        try s.app.subagents.update(.{ .session = "child", .state = "failed" });
        try s.frame();
    }
};

test "sidebar rename: a press elsewhere saves only a name that the user changed" {
    for ([_]bool{ false, true }) |typed| {
        var s = try Screen.init();
        defer s.deinit();
        try s.app.set_sessions(&.{.{ .id = "aab", .status = .idle }});
        try s.app.set_current("aab");
        try s.frame();
        try s.open_menu("session_0");
        try s.click("session_rename");
        try T.expect(s.shown("side_rename_field"));
        // The automatic title arrives while the field shows the first one.
        try s.app.set_sessions(&.{.{ .id = "aab", .title = "Fix the parser", .status = .idle }});
        try s.frame();
        if (typed) try s.t.write_text("My name");
        try s.frame();
        for ([_]titan.event.ButtonAction{ .press, .release }) |action| {
            try s.t.push(.{ .mouse = .{
                .button = .left,
                .action = action,
                .position = .{ .x = 900, .y = 300 },
            } });
            try s.frame();
        }
        try T.expect(!s.shown("side_rename_field"));
        const name = s.app.ui_state.session_names.get("aab");
        if (typed) {
            try T.expectEqualStrings("My name", name orelse return error.NameNotSaved);
        } else {
            try T.expectEqual(null, name);
        }
    }
}
test "sidebar session row: selection fill follows the open session" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "alpha", .title = "Alpha session", .status = .idle },
        .{ .id = "beta", .title = "Beta session", .status = .idle },
    });
    try s.app.set_current("alpha");
    try s.frame();
    try T.expect(try s.selected("session_0"));
    try T.expect(!(try s.selected("session_1")));
    // The current row keeps the pyramid and takes the current tint; the other row has none
    // (lesson 205).
    const current_ink = s.ctx.options.theme.session_current_ink orelse return error.NoCurrentInk;
    const current_icon = try s.row_icon("session_0");
    try T.expectEqual(.pyramid, current_icon.icon);
    try T.expectEqual(.focus, current_icon.color);
    try T.expectEqual(current_ink, current_icon.ink_override.?);
    const other_icon = try s.row_icon("session_1");
    try T.expectEqual(.pyramid, other_icon.icon);
    try T.expectEqual(null, other_icon.ink_override);

    try s.click("session_1");
    const intent = s.app.take_intent();
    try T.expectEqual(.open, std.meta.activeTag(intent));
    try T.expectEqual(1, intent.open);
    // Apply the successful open as the link would, then move the pointer off both rows.
    try s.app.set_current("beta");
    try s.t.push(.{ .motion = .{ .position = .{ .x = 700, .y = 650 } } });
    try s.frame();
    try T.expect(!(try s.selected("session_0")));
    try T.expect(try s.selected("session_1"));
}

test "GUI spacing: sidebar subagent rows use their own height" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    const original = s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?;
    s.app.spacing.scale = 150;
    try s.frame();
    try T.expectEqual(original, s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?);
    s.app.spacing.subagent_row = 30;
    try s.frame();
    const edited = s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?;
    try T.expectEqual(original.height + 6, edited.height);
}

// reference: src/gui/app_sidebar.odin:862-878 (arrow, title, then subagent_detail) and
// docs/lessons/decision/gui-sidebar-session-row-then-subagent-rows-with-an-arrow-super.md
test "sidebar subagent tree: a default subagent row is arrow, name, then status and counts" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    // A default subagent's role icon, the square, in its state's color (lesson 205).
    const arrow = try s.row_icon("child_0_0");
    try T.expectEqual(.square, arrow.icon);
    try T.expectEqual(.danger, arrow.color);
    // Title on the first line; status (i18n wbar_status) under it at the same left edge.
    const title = try s.text_box("child_0_0", "Unnamed subagent");
    const status = try s.text_box("child_0_0", "Failed");
    try T.expectEqual(title.x, status.x);
    try T.expect(status.y >= title.y + title.height);
    // Workbench v2 pixel mode omits the placeholder "—" when diff counts are not ready.
    try T.expectError(error.TextNotFound, s.text_box("child_0_0", "—"));
}

// reference: src/gui/app_ctxmenu.odin:131 (Escape closes the menu); the menu opens at the
//   pointer (audit 1202 M7 drew it at x=12, y=805).
test "sidebar subagent menu: it opens at the pointer; Escape and an outside click close it" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    const position = try Testing.center_of(s.ctx, "child_0_0");
    try s.open_menu("child_0_0");
    const card = s.ctx.box_of(s.ctx.find_tag("target_menu").?).?;
    try T.expectApproxEqAbs(position.x, card.x, 1);
    try T.expectApproxEqAbs(position.y, card.y, 1);
    try s.t.press_key(.escape, .{});
    try s.frame();
    try T.expect(!s.shown("target_menu"));
    try s.open_menu("child_0_0");
    try T.expect(s.shown("target_menu"));
    try s.t.push(.{ .mouse = .{
        .button = .left,
        .action = .press,
        .position = .{ .x = card.x + card.width + 200, .y = card.y },
    } });
    try s.frame();
    try T.expect(!s.shown("target_menu"));
}

// reference: src/gui/app_ctxmenu.odin:155 (Resume row for a paused subagent), :292 (case 104).
// no reference test: git grep -n -E 'target_resume|subagent_resume\(' a0301b53d
//   -- 'src/gui/*_test.odin'
test "sidebar subagent menu: Resume shows for a paused subagent and asks subagents/resume" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try s.open_menu("child_0_0");
    try T.expect(s.shown("target_menu"));
    try T.expect(!s.shown("target_resume"));
    s.app.side.target_menu.clear();
    try s.app.subagents.update(.{ .session = "child", .state = "running", .paused = true });
    try s.frame();
    try s.open_menu("child_0_0");
    try T.expect(s.shown("target_resume"));
    _ = try s.text_box("target_resume", "Resume");
    try s.click("target_resume");
    try T.expect(!s.shown("target_menu"));
    try T.expectEqual(.subagent_resume, std.meta.activeTag(s.app.take_intent()));
    try T.expectEqualStrings("child", s.app.pending_resume.?.get());
}

// reference: src/gui/app_sidebar_card.odin:20-55 (subagent_card_view), :152-213 (side_card)
test "sidebar subagent card: hover shows the card beside the row, line by line" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try T.expect(!s.shown("subagent_card"));
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    const row = s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?;
    const card = s.ctx.box_of(s.ctx.find_tag("subagent_card") orelse return error.NoCard).?;
    // margin 8 to the right of the row, at the row's top.
    try T.expectApproxEqAbs(row.x + row.width + 8, card.x, 1);
    try T.expectApproxEqAbs(row.y, card.y, 1);
    // Without description or task brief, no Description row is shown.
    const lines = [_][]const u8{
        "Subagent",
        "Unnamed subagent",
        "Failed",
        "Why it failed: No error details recorded.",
        "Click to open its transcript",
    };
    try T.expectError(
        error.TextNotFound,
        s.text_box("subagent_card", "Description: No description available."),
    );
    var bottom = card.y;
    for (lines) |line| {
        const box = try s.text_box("subagent_card", line);
        try T.expect(box.y >= bottom);
        bottom = box.y + box.height;
    }
    try T.expect(bottom <= card.y + card.height);
}

/// A full roster: a chain of 32 nested subagents, then 32 subagents of the session.
fn full_tree(s: *Screen) !void {
    try s.app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try s.app.set_current("root");
    var ids: [64][8]u8 = undefined;
    var rows: [64]client.wire.SubagentInfo = undefined;
    for (&rows, &ids, 0..) |*row, *id, i| {
        const text = try std.mem.print(id, "yw_{d:0>2}", .{i});
        const nested = i > 0 and i < 32;
        row.* = .{
            .session = text,
            .state = "done",
            .name = "audit subagent",
            .parent_id = if (nested) rows[i - 1].session else "",
            .depth = if (nested) @intCast(i) else 0,
        };
    }
    try s.load_subagents(&rows);
}

// no reference test: git grep -n -E 'depth|indent' a0301b53d -- src/gui/app_sidebar.odin
//   (it indents each level with no cap; audit 1202 M8 shows labels past the sidebar edge)
test "sidebar subagent tree: the indent stops at the fourth level" {
    var s = try Screen.init();
    defer s.deinit();
    try full_tree(&s);
    try T.expectEqual(0, s.ctx.layout_error_count);
    const list = s.ctx.box_of(s.ctx.find_tag("sessions") orelse return error.TagNotFound) orelse
        return error.TagNotFound;
    const first = try s.text_box("child_0_0", "audit subagent");
    const second = try s.text_box("child_0_1", "audit subagent");
    const fourth = try s.text_box("child_0_3", "audit subagent");
    try T.expect(second.x > first.x);
    try T.expectEqual(fourth.x, (try s.text_box("child_0_4", "audit subagent")).x);
    for ([_][]const u8{ "child_0_3", "child_0_8", "child_0_12" }) |tag| {
        const label = try s.text_box(tag, "audit subagent");
        try T.expectEqual(fourth.x, label.x);
        try T.expect(label.x + label.width <= list.x + list.width);
    }
}

// no reference test: git grep -n 'wtip_r' a0301b53d -- src/gui (the reference keeps the card
//   while the pointer stays; audit 1202 B4 shows it over the opened tab)
test "sidebar children: a click closes the hover card until the pointer leaves the row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    try T.expect(s.app.side.hover_card.active);
    try s.click("child_0_0");
    try T.expect(s.app.active_subagent_tab() != null);
    try T.expect(!s.app.side.hover_card.active);
    try s.t.move_to(s.ctx, "session_0");
    try s.frame();
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    try T.expect(s.app.side.hover_card.active);
}

test "sidebar children: fold and expand without selecting a row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try T.expect(std.mem.find(u8, s.t.recorded(), "▾ 1") != null);
    try s.click("subagent_fold_0");
    try T.expect(s.ctx.find_tag("child_0_0") == null);
    try T.expect(s.ctx.find_tag("session_0") != null);
    try T.expectEqual(null, s.app.active_subagent_tab());
    try T.expectEqual(.none, s.app.take_intent());
    try s.click("subagent_fold_0");
    try T.expect(s.ctx.find_tag("child_0_0") != null);
}

test "sidebar children: a repeated owner cannot replace the session page or repeat a roster" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    const before = s.app.side.item_count;
    try T.expectError(error.DuplicateSessionId, s.app.set_sessions(&.{
        .{ .id = "root", .title = "First copy", .status = .running },
        .{ .id = "other", .status = .idle },
        .{ .id = "root", .title = "Second copy", .status = .interrupted },
    }));
    try s.frame();
    try T.expectEqual(1, s.app.session_count());
    try T.expectEqualStrings("", s.app.session_title(0));
    try T.expectEqual(.idle, s.app.session_status(0));
    try T.expectEqual(before, s.app.side.item_count);
    try T.expect(s.ctx.find_tag("child_0_0") != null);
    try T.expect(try s.selected("session_0"));
}

test "sidebar children: a subagent gets the selection and the owner takes it back" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try T.expect(try s.selected("session_0"));
    try T.expect(!try s.selected("child_0_0"));
    try s.click("child_0_0");
    try T.expect(try s.selected("child_0_0"));
    try T.expect(!try s.selected("session_0"));
    try T.expect(s.ctx.find_tag("prompt") == null);
    try s.click("session_0");
    try T.expect(try s.selected("session_0"));
    try T.expect(!try s.selected("child_0_0"));
    try T.expect(s.ctx.find_tag("prompt") != null);
}

test "sidebar children: a modal opening on the same frame consumes the child click" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    // "/settings" is not a local command: Manage skills opens settings with a key.
    s.app.palette.skill_rows = false;
    try s.app.palette.fill(gpa, .{ .skills = &.{.{ .name = "review" }} }, .{}, &.{});
    try s.frame();
    try s.click("status_more");
    try s.click("status_more_skills");
    try T.expect(s.app.skills.shown);
    try s.t.press_key(.end, .{});
    try s.t.press_key(.enter, .{});
    try s.t.click_tag(s.ctx, "child_0_0");
    try s.frame();
    try T.expect(s.app.palette.shown);
    try T.expectEqual(null, s.app.active_subagent_tab());
}

fn reply(comptime id: u32, comptime result: []const u8) []const u8 {
    return "{\"jsonrpc\":\"2.0\",\"id\":" ++ std.fmt.comptimePrint("{d}", .{id}) ++
        ",\"result\":" ++ result ++ "}\n";
}

// reference: src/gui/app_sessions.odin:251 (show_open: the session shown until now goes on in
// the background) and src/gui/app_sessions_test.odin:50: no unsubscribe on a switch.
test "sidebar children: switch owners by run id and show resumed state from the socket" {
    // skip: requires POSIX (not supported on Windows).
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = T.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try client.fixture.safe_root.create(arena, io, null);
    defer std.Io.Dir.cwd().deleteTree(io, root) catch |err| std.log.warn("socket root: {t}", .{err});
    const path = try arena.print("{s}/sidebar", .{root});
    const addr: std.Io.net.UnixAddress = try .init(path);
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var c: client.Client = try .init(gpa, io, .{ .name = "sidebar", .timeout_ms = 1000 });
    defer c.deinit();
    try c.connect(path);
    var peer = try server.accept(io);
    defer peer.close(io);
    var w = peer.writer(io, &.{});
    const session = "{\"id\":\"b\",\"status\":\"idle\",\"last_seq\":0}";
    const roster = "{\"session\":\"wanted\",\"state\":\"failed\"}";
    const sessions = "{\"sessions\":[{\"id\":\"a\",\"status\":\"idle\"}," ++
        "{\"id\":\"b\",\"status\":\"idle\"},{\"id\":\"c\",\"status\":\"idle\"}]}";
    const vanished = "{\"session\":\"gone\",\"state\":\"done\"}";
    try w.interface.writeAll(comptime reply(1, sessions) ++ reply(2, "{}") ++
        reply(3, "{\"subagents\":[" ++ roster ++ "]}") ++
        reply(4, "{\"subagents\":[" ++ vanished ++ "]}") ++
        reply(5, "{\"last_seq\":0,\"snapshot\":{\"snapshot_seq\":0,\"session\":" ++ session ++
            ",\"subagents\":[{\"session\":\"other\",\"state\":\"done\"}," ++ roster ++ "]}}") ++
        reply(6, "{\"session\":" ++ session ++ "}") ++
        reply(7, "{\"last_seq\":0,\"snapshot\":{\"snapshot_seq\":0,\"session\":" ++
            "{\"id\":\"wanted\",\"status\":\"idle\",\"last_seq\":0}}}"));
    // The test peer serves only these calls; do not send a settings or grammar request.
    c.served = .empty;
    inline for (.{
        .@"project/sessions", .@"subagents/list",      .@"session/subscribe",
        .@"session/read",     .@"session/unsubscribe",
    }) |method| c.served.insert(method);
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_current("a");
    s.app.grammars.settle_project(s.app.project_root());
    const project: link.Project = .{ .id = "p" };
    try link.load_sessions(&s.app, &c, arena, project);
    try s.frame();
    try s.click("child_1_0");
    try link.perform(&s.app, &c, arena, project);
    while (s.app.opening != null) {
        _ = try link.read_connected(&s.app, &c, arena, project);
        try link.perform(&s.app, &c, arena, project);
    }
    try s.frame();
    try T.expectEqualStrings("b", s.app.current().?);
    try T.expectEqualStrings("wanted", s.app.subagent_tab_id(s.app.active_subagent_tab().?));
    try T.expect(try s.selected("child_1_1"));
    try s.click("session_1"); // Only the sidebar draws the state now.
    const states = [_][]const u8{ "queued", "running", "done", "queued", "running" };
    const labels = [_][]const u8{ "Queued", "Running", "Done", "Queued", "Running" };
    for (states, labels, 1..) |state, label, n| {
        try w.interface.print("{{\"jsonrpc\":\"2.0\",\"method\":\"event\",\"params\":" ++
            "{{\"session\":\"b\",\"type\":\"subagent.updated\",\"seq\":{d},\"data\":" ++
            "{{\"session\":\"wanted\",\"state\":\"{s}\"}}}}}}\n", .{ n, state });
        try T.expect(try read_host_ready(&s.app, &c, arena, project));
        try s.frame();
        try T.expectEqualStrings(state, @tagName(s.app.subagents.states[1]));
        try T.expect(std.mem.find(u8, s.t.recorded(), label) != null);
        try T.expectEqual(2, s.app.subagent_count());
    }

    // The background row for "gone" still exists. Its owner's fresh roster replaces it.
    const owner = "{\"id\":\"c\",\"status\":\"idle\",\"last_seq\":0}";
    const present = "{\"session\":\"replacement\",\"state\":\"running\"}";
    const snapshot = "{\"last_seq\":0,\"snapshot\":{\"snapshot_seq\":0,\"session\":" ++
        owner ++ ",\"subagents\":[" ++ present ++ "]}}";
    // The session left stays subscribed in the background (F22): no unsubscribe.
    try w.interface.print("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{s}}}\n", .{
        c.next_id,
        snapshot,
    });
    try s.click("child_2_1");
    try link.perform(&s.app, &c, arena, project);
    while (s.app.opening != null) {
        _ = try link.read_connected(&s.app, &c, arena, project);
        try link.perform(&s.app, &c, arena, project);
    }
    try s.frame();
    try T.expectEqualStrings("c", s.app.current().?);
    try T.expectEqual(null, s.app.active_subagent_tab());
    try T.expect(try s.selected("session_2"));
    try T.expect(!try s.selected("child_2_0"));
}

const RUNNING: client.wire.SubagentInfo = .{ .session = "work", .state = "running" };
const DONE: client.wire.SubagentInfo = .{ .session = "review", .state = "done" };
const OTHER: client.wire.SubagentInfo = .{ .session = "foreign", .state = "running" };

fn dismiss_owner(s: *Screen) !void {
    s.app.subagents_cleanup_s = -1;
    try s.app.set_sessions(&.{
        .{ .id = "root", .title = "Root session", .status = .running },
        .{ .id = "other", .title = "Other session", .status = .idle },
    });
    try s.app.set_current("root");
}

// reference: src/gui/app_subagents.odin:756
//   (dismiss_subagents: drops this owner's rows and tabs; its runs go on)
test "dismiss subagents: the menu hides only this owner's rows and tabs, not its runs" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.app.side.background.append("other", &.{OTHER}, &.{});
    try s.load_subagents(&.{ RUNNING, DONE });
    try s.click("child_0_1");
    s.app.toggle_subagent_tab_pin(s.app.active_subagent_tab().?);
    try s.click("child_0_0");
    try T.expect(s.shown("subagent_tab_0"));
    try T.expect(s.shown("subagent_tab_1"));
    try T.expect(s.shown("subagent_bar_title"));
    try T.expectEqual(.subagent_read, s.app.take_intent());
    // The view changed: its own diff loads (app_subagent_git.odin:89-96, subagent_git_ensure).
    try T.expectEqual(.load_diff, s.app.take_intent());
    const revision = s.app.timeline.revision;

    try s.open_menu("session_0");
    try T.expect(std.mem.find(u8, s.t.recorded(), "\"Dismiss subagents\"") != null);
    try s.t.move_to(s.ctx, "session_dismiss_subagents");
    try s.frame();
    s.t.clock_ms += 500;
    try s.frame();
    const tip = s.ctx.tooltip_request orelse return error.MissingTooltip;
    try T.expectEqualStrings(
        "Remove this session's subagents from the sidebar and close their tabs",
        s.ctx.event_text(tip.text),
    );
    try T.expect(tip.owner == s.ctx.find_tag("session_dismiss_subagents").?);
    try s.click("session_dismiss_subagents");
    try T.expect(!s.shown("child_0_0"));
    try T.expect(!s.shown("child_0_1"));
    try T.expect(!s.shown("subagent_fold_0"));
    try T.expect(!s.shown("subagent_tab_0"));
    try T.expect(!s.shown("subagent_tab_1"));
    try T.expect(!s.shown("subagent_bar_title"));
    try T.expect(s.shown("prompt"));
    try T.expectEqual(null, s.app.active_subagent_tab());
    try T.expect(s.shown("child_1_0"));
    try T.expectEqualStrings("root", s.app.current().?);
    try T.expectEqual(revision, s.app.timeline.revision);
    try T.expectEqual(.running, s.app.session_status(0));
    try T.expectEqual(2, s.app.subagent_count());
    try T.expectEqual(.running, s.app.subagents.states[0]);
    try T.expectEqual(.done, s.app.subagents.states[1]);
    // The menu must not send an interrupt, a subagent cancel, or any other command. Main is
    // on screen again: its own diff loads (src/gui/app_panel_keep.odin:141-160, then
    // src/gui/app_subagent_git.odin:75-96).
    try T.expectEqual(.load_diff, s.app.take_intent());
    try T.expectEqual(.none, s.app.take_intent());
    try s.open_menu("session_0");
    try T.expect(!s.shown("session_dismiss_subagents"));
}

// reference: src/gui/app_subagents.odin:756
//   (dismiss_subagents on a background owner: the current session's view stays)
test "dismiss subagents: a background owner loses its parked tabs without changing Main" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.app.set_current("other");
    try s.load_subagents(&.{OTHER});
    try s.click("child_1_0");
    s.app.toggle_subagent_tab_pin(0);
    try s.app.set_current("root");
    try s.app.side.background.append("other", &.{OTHER}, &.{});
    try s.load_subagents(&.{RUNNING});
    try s.click("child_0_0");
    try T.expectEqual(.subagent_read, s.app.take_intent());
    // The view changed: its own diff loads (app_subagent_git.odin:89-96, subagent_git_ensure).
    try T.expectEqual(.load_diff, s.app.take_intent());
    try s.dismiss("session_1");
    try T.expect(!s.shown("child_1_0"));
    try T.expect(s.shown("child_0_0"));
    try T.expect(s.shown("subagent_tab_0"));
    try T.expect(s.shown("subagent_bar_title"));
    try T.expectEqualStrings("work", s.app.subagent_tab_id(s.app.active_subagent_tab().?));
    try T.expectEqual(.none, s.app.take_intent());
    try s.app.set_current("other");
    try s.load_subagents(&.{OTHER});
    try T.expect(!s.shown("child_1_0"));
    try T.expectEqual(0, s.app.subagent_tab_count());
    try T.expectEqual(.running, s.app.subagents.states[0]);
}

// reference: src/gui/app_subagents_dismiss_test.odin:105
//   (test_dismissed_running_subagent_stays_dismissed)
test "dismiss subagents: running and ambiguous failures stay hidden until a known end" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.load_subagents(&.{RUNNING});
    try s.dismiss("session_0");
    try s.subagent_update("{\"session\":\"work\",\"state\":\"running\"}");
    try T.expect(!s.shown("child_0_0"));
    try s.subagent_update("{\"session\":\"work\",\"state\":\"failed\"}");
    try T.expectEqual(.failed, s.app.subagents.states[0]);
    try T.expect(!s.shown("child_0_0"));
    try s.subagent_update("{\"session\":\"work\",\"state\":\"running\"}");
    try T.expect(!s.shown("child_0_0"));
    try T.expectEqual(0, s.app.subagent_tab_count());

    try s.subagent_update("{\"session\":\"work\",\"state\":\"done\"}");
    try T.expect(!s.shown("child_0_0"));
    try s.subagent_update("{\"session\":\"work\",\"state\":\"queued\"}");
    try T.expect(!s.shown("child_0_0"));
    try s.subagent_update("{\"session\":\"work\",\"state\":\"running\"}");
    try T.expect(s.shown("child_0_0"));
    // A subagent tab opens only when the user selects it (user decision 2026-12-02).
    try T.expect(!s.shown("subagent_tab_0"));
    try T.expectEqual(null, s.app.active_subagent_tab());
    try T.expectEqual(.none, s.app.take_intent());
}

test "dismiss subagents: full rosters drop absent ended entries, but hold live entries" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.load_subagents(&.{ RUNNING, DONE });
    try s.dismiss("session_0");
    try s.load_subagents(&.{});
    try s.load_subagents(&.{ DONE, RUNNING });
    try T.expect(s.shown("child_0_0"));
    try T.expect(!s.shown("child_0_1"));
    try T.expectEqual(0, s.app.subagent_tab_count());

    try s.click("crumb_subagent");
    try s.click("crumb_pick_work");
    try T.expect(s.shown("child_0_1"));
    try T.expect(s.shown("subagent_tab_0"));
    try T.expect(s.shown("subagent_bar_title"));
    try T.expectEqualStrings("work", s.app.subagent_tab_id(s.app.active_subagent_tab().?));
    try T.expectEqual(.subagent_read, s.app.take_intent());
}

// no reference test: git grep -n -i -E 'sweep.*(tab|view|select)|(tab|view|select).*sweep'
//   a0301b53d -- 'src/gui/*_test.odin'
test "dismiss subagents: cleanup waits for the transcript to close and skips live runs" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 1;
    try s.load_subagents(&.{ RUNNING, DONE });
    try s.click("child_0_0");
    s.app.toggle_subagent_tab_pin(0);
    try s.click("child_0_1");
    // A pinned tab stays when the user leaves it, so the sweep is what closes it.
    s.app.toggle_subagent_tab_pin(1);
    s.t.clock_ms += 2000;
    try s.frame();
    try T.expect(s.shown("child_0_1"));
    try T.expect(s.shown("subagent_bar_title"));
    try s.click("main_tab");
    try T.expect(s.shown("child_0_1"));
    try T.expect(s.shown("subagent_tab_1"));
    s.t.clock_ms += 1000;
    try s.frame();
    try T.expect(!s.shown("child_0_1"));
    try T.expect(!s.shown("subagent_tab_1"));
    try T.expect(s.shown("child_0_0"));
    try T.expect(s.shown("subagent_tab_0"));
    try T.expectEqual(.done, s.app.subagents.states[1]);

    try s.subagent_update("{\"session\":\"review\",\"state\":\"running\"}");
    try T.expect(s.shown("child_0_1"));
    try T.expect(!s.shown("subagent_tab_1"));
    try T.expectEqual(null, s.app.active_subagent_tab());
}

// reference: src/gui/app_subagents.odin:670 (subagent_listed: an ended subagent with no tab is not
//   listed); audit 1202 M9: ended subagents came back on each restart.
test "dismiss subagents: a restart lists no subagent whose cleanup time passed while it was off" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 10;
    const ended_ms: i64 = 1_800_000_000_000;
    var old = DONE;
    old.ended_ms = ended_ms;
    var recent: client.wire.SubagentInfo = .{ .session = "recent", .state = "done" };
    recent.ended_ms = ended_ms + 15_000;
    s.app.wall_ms = ended_ms + 20_000;
    try s.load_subagents(&.{ RUNNING, old, recent });
    try s.frame();
    try T.expect(s.shown("child_0_0"));
    // The other ended 5 s ago: it goes 5 s later, not a whole delay after the start.
    try T.expectEqual(2, s.app.listed_subagent_count(0));
    s.t.clock_ms += 5_000;
    s.app.wall_ms += 5_000;
    try s.frame();
    try T.expectEqual(1, s.app.listed_subagent_count(0));
}

// no reference test: git grep -n 'subagents_sweep' a0301b53d -- src/gui (it sweeps each open
//   session; audit 1202 M9: a restart with no open session kept a row's ended subagents)
test "dismiss subagents: a background row's ended subagents go by wall time, with no open session" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "root", .title = "Root session", .status = .idle },
        .{ .id = "other", .title = "Other session", .status = .idle },
    });
    s.app.subagents_cleanup_s = 10;
    const ended_ms: i64 = 1_800_000_000_000;
    var old: client.wire.SubagentInfo = .{ .session = "old", .state = "done" };
    old.ended_ms = ended_ms;
    var recent: client.wire.SubagentInfo = .{ .session = "recent", .state = "done" };
    recent.ended_ms = ended_ms + 15_000;
    try s.app.side.background.append("other", &.{ OTHER, old, recent }, &.{});
    s.app.wall_ms = ended_ms + 20_000;
    try s.frame();
    try T.expectEqual(2, s.app.listed_subagent_count(1));
    s.t.clock_ms += 5_000;
    s.app.wall_ms += 5_000;
    try s.frame();
    try T.expectEqual(1, s.app.listed_subagent_count(1));
}

const NOW_MS: i64 = 1_800_000_000_000;
const LEAD: client.wire.SubagentInfo = .{
    .session = "lead",
    .state = "running",
    .parent_id = "sup:root",
    .started_ms = NOW_MS - (2 * 60 + 5) * 60_000,
    .diff_add = 12,
    .diff_del = 3,
    .diff_ready = true,
};
const SUB: client.wire.SubagentInfo = .{
    .session = "sub",
    .state = "running",
    .parent_id = "lead",
    .depth = 1,
    .started_ms = NOW_MS - 7 * 60_000,
};
const SUB_DONE: client.wire.SubagentInfo = .{
    .session = "sub_done",
    .state = "done",
    .parent_id = "lead",
    .depth = 1,
    .started_ms = NOW_MS - 5 * 3600_000,
    .ended_ms = NOW_MS - 3 * 3600_000,
    .diff_add = 4,
    .diff_del = 1,
    .diff_ready = true,
};

/// The subagent rows of `owner`: the lead's elapsed time and counts, its running child's elapsed
/// time, and its ended child's age and counts.
fn expect_row_times(s: *const Screen, owner: u32) !void {
    var tag: [32]u8 = undefined;
    const lead = try std.mem.print(&tag, "child_{d}_0", .{owner});
    _ = try s.text_box(lead, "2h 5m");
    _ = try s.text_box(lead, "+12");
    _ = try s.text_box(lead, "-3");
    var tag_1: [32]u8 = undefined;
    _ = try s.text_box(try std.mem.print(&tag_1, "child_{d}_1", .{owner}), "7m");
    var tag_2: [32]u8 = undefined;
    const ended = try std.mem.print(&tag_2, "child_{d}_2", .{owner});
    _ = try s.text_box(ended, "3h");
    _ = try s.text_box(ended, "+4");
    _ = try s.text_box(ended, "-1");
}

// reference: src/gui/app_sidebar.odin:845-853 (draw_subagent: a running subagent shows
//   elapsed_short(now - started), an ended one age_short(now - ended)) and :876 (subagent_detail)
test "sidebar subagent rows: the open session's subagent and nested children show time and counts" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.wall_ms = NOW_MS;
    try s.load_subagents(&.{ LEAD, SUB, SUB_DONE });
    try expect_row_times(&s, 0);
}

// reference: src/gui/app_sidebar.odin:845-853 (draw_subagent draws a background session's
//   subagents the same way)
test "sidebar subagent rows: a background session's subagent and nested children show time" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.wall_ms = NOW_MS;
    try s.app.side.background.append("other", &.{ LEAD, SUB, SUB_DONE }, &.{});
    try s.frame();
    try expect_row_times(&s, 1);
}

// no reference test: the user asked on 2026-12-02 that a subagent tab opens only on selection;
//   the reference opens running subagents by themselves (src/gui/app_subagents.odin, wtab_adopt).
test "subagent tabs: the running roster adds no tab and keeps the selected tab's focus" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.load_subagents(&.{ RUNNING, DONE });
    try T.expectEqual(0, s.app.subagent_tab_count());
    try T.expectEqual(null, s.app.active_subagent_tab());
    try T.expectEqual(.none, s.app.take_intent());

    try s.click("child_0_1");
    try T.expectEqualStrings("review", s.app.subagent_tab_id(s.app.active_subagent_tab().?));
    try T.expectEqual(.subagent_read, s.app.take_intent());
    // The view changed: its own diff loads (app_subagent_git.odin:89-96, subagent_git_ensure).
    try T.expectEqual(.load_diff, s.app.take_intent());
    try s.subagent_update("{\"session\":\"second\",\"state\":\"running\"}");
    try T.expectEqual(1, s.app.subagent_tab_count());
    try T.expectEqualStrings("review", s.app.subagent_tab_id(s.app.active_subagent_tab().?));
    try T.expectEqual(.none, s.app.take_intent());

    s.app.close_subagent_tab(0);
    try s.subagent_update("{\"session\":\"work\",\"state\":\"running\"}");
    try T.expectEqual(0, s.app.subagent_tab_count());
    try T.expect(s.shown("child_0_0"));
    try s.app.set_current("other");
    try s.app.set_current("root");
    try s.load_subagents(&.{ DONE, RUNNING, .{ .session = "second", .state = "running" } });
    try T.expectEqual(0, s.app.subagent_tab_count());
    try T.expect(s.shown("child_0_1"));
    try s.click("child_0_1");
    try T.expectEqualStrings("work", s.app.subagent_tab_id(s.app.active_subagent_tab().?));
}

// reference: src/gui/app_sidebar.odin:1243-1252 (the hover card replaces the row tooltip).
test "dismiss subagents: a subagent tooltip appears on hover but not through the menu" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.load_subagents(&.{RUNNING});
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    s.t.clock_ms += 500;
    try s.frame();
    // The hover card (src/gui/app_sidebar.odin:1243-1252) replaces the row tooltip.
    try T.expect(s.shown("subagent_card"));

    try s.open_menu("session_0");
    try T.expect(s.shown("session_dismiss_subagents"));
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    s.t.clock_ms += 500;
    try s.frame();
    try T.expect(!s.shown("subagent_card"));
}

// no reference test: git grep -n -e wcu_waiting_in -e wcu_open_project a0301b53d --
// 'src/*_test.odin' finds none; the row is src/gui/app_ctxmenu.odin:191, its action :277
test "project menu: the cleanup row opens the modal for the project's waiting subagents" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{ .session = "w_wait", .state = "done", .needs_you = true, .result = "dirty tree" },
        .{ .session = "w_run", .state = "running" },
    });
    try s.open_menu("project_0");
    try T.expect(s.shown("project_subagent_cleanup"));
    try s.click("project_subagent_cleanup");
    try T.expect(s.app.cleanup.open);
    try T.expect(s.app.cleanup.project);
    try T.expectEqual(1, s.app.cleanup.run_count);
    try T.expectEqualStrings("w_wait", s.app.cleanup.items()[0].id());
}

// reference: testdata/headless/sidebar_menus.txt:49-59 (Pin project, open again, Escape).
test "project menu: after a pick, the menu opened again at the same point closes on Escape" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    // The composer has the keys, as after a send: an open menu keeps the focus from it.
    s.app.focus = .composer;
    try s.frame();
    try T.expect(s.ctx.focus == s.ctx.find_tag("prompt").?);
    try s.open_menu("project_0");
    try T.expect(s.shown("ctx_menu"));
    try s.click("project_pin");
    try T.expect(!s.shown("ctx_menu"));
    try s.open_menu("project_0");
    try T.expect(s.shown("ctx_menu"));
    try s.t.press_key(.escape, .{});
    try s.frame();
    try T.expect(!s.shown("ctx_menu"));
}

// no reference test: user report 2026-12-05 (a right-click menu stayed open after a click on
//   another row); the kit Menu closes on a press outside its card.
test "session menu: a click on another session row closes it" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "alpha", .title = "Alpha session", .status = .idle },
        .{ .id = "beta", .title = "Beta session", .status = .idle },
    });
    try s.app.set_current("alpha");
    try s.frame();
    try s.open_menu("session_0");
    try T.expect(s.shown("ctx_menu"));
    // The card opens at the pointer and covers the row's center: press left of the card.
    const card = s.ctx.box_of(s.ctx.find_tag("ctx_menu").?).?;
    const row = s.ctx.box_of(s.ctx.find_tag("session_1").?).?;
    try T.expect(row.x < card.x - 4);
    const point: titan.metrics.Point = .{ .x = row.x + 2, .y = row.center().y };
    try s.t.push(.{ .mouse = .{ .button = .left, .action = .press, .position = point } });
    try s.t.push(.{ .mouse = .{ .button = .left, .action = .release, .position = point } });
    try s.frame();
    try T.expect(!s.shown("ctx_menu"));
    try s.open_menu("session_0");
    try T.expect(s.shown("ctx_menu"));
    try s.click("project_0");
    try T.expect(!s.shown("ctx_menu"));
}

// no reference test: the reference roster had no need-you group (user decision 2026-12-04).
test "sidebar: subagents whose cleanup needs you take no slot and show as one count row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{ .session = "w_wait_1", .state = "done", .needs_you = true },
        .{ .session = "w_run_1", .state = "running" },
        .{ .session = "w_wait_2", .state = "failed", .needs_you = true },
        .{ .session = "w_run_2", .state = "queued" },
        .{ .session = "w_run_3", .state = "sleeping" },
    });
    try T.expectEqual(3, s.app.subagent_count());
    try T.expect(s.shown("child_0_2"));
    try T.expect(!s.shown("child_0_3"));
    try T.expect(s.shown("subagent_need_you_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "2 need you") != null);
    try T.expect(!s.shown("subagent_more_0"));
    // The project menu's cleanup still lists both.
    try s.open_menu("project_0");
    try s.click("project_subagent_cleanup");
    try T.expectEqual(2, s.app.cleanup.run_count);
}

test "sidebar: need-you row hover card and click open per-subagent cleanup" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{
            .session = "w_wait_1",
            .name = "Drop the cache",
            .state = "done",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /wt/yr-3 (branch b3) has uncommitted changes",
        },
        .{ .session = "w_run_1", .state = "running" },
        .{
            .session = "w_wait_2",
            .name = "Tune the parser",
            .state = "failed",
            .needs_you = true,
            .held_by = "user",
            .held_reason = "- /wt/yr-1 has uncommitted changes\n- and a second line of why",
        },
    });
    try T.expect(s.shown("subagent_need_you_0"));
    const pos = try Testing.center_of(s.ctx, "subagent_need_you_0");
    try s.t.push(.{ .motion = .{ .position = pos } });
    try s.frame();
    try T.expectEqual(titan.command.PointerShape.hand, s.ctx.extras.pointer);

    const card = s.t.recorded();
    const first_heading = std.mem.find(u8, card, "Its cleanup waits for you:") orelse
        return error.TestUnexpectedResult;
    const dup_heading = std.mem.findPos(
        u8,
        card,
        first_heading + 1,
        "Its cleanup waits for you:",
    );
    try T.expect(dup_heading == null);
    try T.expect(std.mem.find(u8, card, "Description:") == null);
    try T.expect(std.mem.find(u8, card, "and a second line of why") == null);
    try T.expect(std.mem.find(u8, card, "Click to keep, retry or discard its files") != null);

    try s.click("subagent_need_you_0");
    try T.expect(s.app.cleanup.open);
    try T.expectEqual(2, s.app.cleanup.run_count);
    const modal = s.t.recorded();
    try T.expect(std.mem.find(u8, modal, "Cleanup waits for you") != null);
    try T.expect(std.mem.find(u8, modal, "Keep files") != null);
    try T.expect(std.mem.find(u8, modal, "Retry cleanup") != null);
    try T.expect(std.mem.find(u8, modal, "Discard changes…") != null);
    try T.expect(std.mem.find(u8, modal, "Keep all") != null);
    try T.expect(std.mem.find(u8, modal, "Retry all") != null);
    try T.expect(std.mem.find(u8, modal, "and a second line of why") != null);
    // Moving onto the need-you row behind the modal backdrop must not revive its hover card.
    try s.t.push(.{ .motion = .{ .position = pos } });
    try s.frame();
    const click_hint = "Click to keep, retry or discard its files";
    try T.expect(std.mem.find(u8, s.t.recorded(), click_hint) == null);
}

// no reference test: the reference cut the roster at its slots with no row (user decision
// 2026-12-04: a visible "+N more" row).
test "sidebar: live subagents past the slots show as a +N more row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    const slots = @import("../../pages/chat/subagents/subagent_tabs.zig").SUBAGENTS_MAX;
    const rows = try gpa.alloc(client.wire.SubagentInfo, slots + 3);
    defer gpa.free(rows);
    const ids = try gpa.alloc([16]u8, rows.len);
    defer gpa.free(ids);
    for (rows, ids, 0..) |*row, *bytes, i| {
        row.* = .{ .session = try std.mem.print(bytes, "w_{d}", .{i}), .state = "running" };
    }
    try T.expect(s.app.load_subagents(rows));
    try T.expectEqual(slots, s.app.subagent_count());
    // The list's end comes into view: the row is the last line.
    s.app.side.wheeled = true;
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(s.shown("subagent_more_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "+3 more") != null);
    try T.expect(!s.shown("subagent_need_you_0"));
}

// no reference test: the reference cut the roster at its slots with no row (user decision
// 2026-12-04: a visible "+N more" row).
test "sidebar: a live subagent event with every slot taken counts in the +N more row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    const slots = @import("../../pages/chat/subagents/subagent_tabs.zig").SUBAGENTS_MAX;
    const rows = try gpa.alloc(client.wire.SubagentInfo, slots);
    defer gpa.free(rows);
    const ids = try gpa.alloc([16]u8, rows.len);
    defer gpa.free(ids);
    for (rows, ids, 0..) |*row, *bytes, i| {
        row.* = .{ .session = try std.mem.print(bytes, "w_{d}", .{i}), .state = "running" };
    }
    try s.load_subagents(rows);
    // A new live subagent finds no slot: it counts once, also when its events repeat.
    try s.app.update_subagent(.{ .session = "w_new", .state = "running" });
    try s.app.update_subagent(.{ .session = "w_new", .state = "running" });
    try T.expectEqual(slots, s.app.subagent_count());
    try T.expectEqual(1, s.app.subagent_counts(0).more);
    try s.frame();
    s.app.side.wheeled = true;
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "+1 more") != null);
    // A need-you end moves it to the need-you row; another end keeps it in the count, as an
    // ended subagent with no row.
    try s.app.update_subagent(.{ .session = "w_new", .state = "done", .needs_you = true });
    try T.expectEqual(0, s.app.subagent_counts(0).more);
    try T.expectEqual(1, s.app.subagent_counts(0).need_you);
    try s.app.update_subagent(.{ .session = "w_gone", .state = "running" });
    try s.app.update_subagent(.{ .session = "w_gone", .state = "cancelled" });
    try T.expectEqual(1, s.app.subagent_counts(0).more);
    try T.expectEqual(1, s.app.subagent_counts(0).need_you);
}

// reference: src/gui/app_sidebar.odin:579, src/gui/app_tabs.odin:401-405,
// src/gui/app_header.odin:673
test "ellipsis: long subagent row, subagent tab, and session crumb truncate with ellipsis" {
    var s = try Screen.init();
    defer s.deinit();
    const long_session =
        "Very long session title that overflows the breadcrumb pill maximum width easily";
    const long_subagent =
        "Very long subagent title that overflows both the sidebar row and the center tab strip";
    try s.app.set_sessions(&.{.{ .id = "root", .title = long_session, .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{.{
        .session = "w_long",
        .state = "running",
        .name = long_subagent,
    }});
    // The user opens and pins the subagent's tab, then goes back to Main: a running subagent
    // opens no tab by itself, and Main closes an unpinned one.
    s.app.open_subagent(0);
    s.app.toggle_subagent_tab_pin(0);
    s.app.activate_subagent_tab(null);
    try s.frame();
    const recorded = s.t.recorded();
    // None of the three clipped labels draws the full raw string without an ellipsis.
    try T.expect(std.mem.find(u8, recorded, long_subagent) == null);
    try T.expect(std.mem.find(u8, recorded, long_session) == null);
    // The subagent tab truncates at 28 codepoints with "…" (app_tabs.odin:397-405).
    try T.expect(std.mem.find(u8, recorded, "Very long subagent title tha…") != null);
    // At least one sidebar subagent row and session crumb end with "…".
    try T.expect(std.mem.find(u8, recorded, "Very long session title") != null);
    try T.expect(std.mem.find(u8, recorded, "…\"") != null);
}

// reference: src/gui/app_sidebar.odin:740-765 (the icon, a fit column with the title over the
// reason, and the rest of the row share the row's vertical center)
test "sidebar session row: a failed row centers its icon and its title over its reason" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "s1", .title = "Alpha session", .status = .idle }});
    s.app.sessions.items[0].failed = true;
    s.app.sessions.items[0].set_fail_msg("429");
    try s.frame();
    const row = s.ctx.box_of(s.ctx.find_tag("session_0").?).?;
    const title = try s.text_box("session_0", "Alpha session");
    const reason = try s.text_box("session_0", "Failed: 429");
    // The reason sits right under the title: no dead room between them.
    try T.expectEqual(title.y + title.height, reason.y);
    // The title and the reason together take the row's vertical center.
    const middle = row.y + row.height / 2;
    try T.expectApproxEqAbs(middle, (title.y + reason.y + reason.height) / 2, 1);
    // The status icon takes the same center.
    var icon_box: ?titan.metrics.Rect = null;
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        if (s.ctx.data.items[@backingInt(c.data)].icon == .none) continue;
        if (c.box.x >= title.x or !row.contains(c.box.center())) continue;
        icon_box = c.box;
    }
    const icon = icon_box orelse return error.IconNotFound;
    try T.expectApproxEqAbs(middle, icon.y + icon.height / 2, 1);
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04: the role
// icon sits on the name line, aligned with the title, not in the middle of the two lines.
test "sidebar subagent tree: the role icon on the name line, the state under the name" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    const title = try s.text_box("child_0_0", "Unnamed subagent");
    const state = try s.text_box("child_0_0", "Failed");
    const row = s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?;
    var anchor: ?titan.command.InkAnchor = null;
    var icon: ?titan.metrics.Rect = null;
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const data = s.ctx.data.items[@backingInt(c.data)];
        if (data.icon != .square or !row.contains(c.box.center())) continue;
        anchor = data.ink_anchor;
        icon = c.box;
    }
    const tile = icon orelse return error.IconNotFound;
    const title_middle = title.y + title.height / 2;
    // The tile shares the title's middle; its ink centers on the title's capitals.
    try T.expectApproxEqAbs(title_middle, tile.y + tile.height / 2, 0.5);
    const ink = anchor orelse return error.IconNotFound;
    try T.expect(ink == .adjacent_text);
    try T.expectEqual(.capital, ink.adjacent_text.center);
    try T.expectEqual(title, s.ctx.box_of(ink.adjacent_text.id).?);
    // Not the middle of the two-line row.
    try T.expect(@abs(row.y + row.height / 2 - (tile.y + tile.height / 2)) > 4);
    try T.expect(tile.x + tile.width <= title.x);
    // The state line starts under the name, below it.
    try T.expectEqual(title.x, state.x);
    try T.expect(state.y >= title.y + title.height);
}

/// The `.faint` line rectangles that cross the box of row `tag`.
fn tree_lines(s: *const Screen, tag: []const u8, out: []titan.metrics.Rect) ![]titan.metrics.Rect {
    const row = s.ctx.box_of(s.ctx.find_tag(tag) orelse return error.TagNotFound) orelse
        return error.TagNotFound;
    const sb = s.ctx.box_of(s.ctx.find_tag("sidebar") orelse return error.TagNotFound) orelse
        row;
    const band: titan.metrics.Rect = .{
        .x = sb.x,
        .y = row.y,
        .width = sb.width,
        .height = row.height,
    };
    var count: usize = 0;
    for (s.ctx.commands.items) |c| {
        if (c.kind != .rectangle or c.data == .none) continue;
        if (s.ctx.data.items[@backingInt(c.data)].color != .faint) continue;
        if (c.box.width > 1 and c.box.height > 1) continue;
        if (!band.contains(c.box.center())) continue;
        if (count == out.len) return error.TooManyLines;
        out[count] = c.box;
        count += 1;
    }
    return out[0..count];
}

/// The box of the one icon `icon` drawn inside row `tag`.
fn row_icon_box(s: *const Screen, tag: []const u8, icon: titan.command.Icon) !titan.metrics.Rect {
    const row = s.ctx.box_of(s.ctx.find_tag(tag) orelse return error.TagNotFound) orelse
        return error.TagNotFound;
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        if (s.ctx.data.items[@backingInt(c.data)].icon != icon) continue;
        if (row.contains(c.box.center())) return c.box;
    }
    return error.IconNotFound;
}

/// The one line in `lines` that holds the point (x, y).
fn line_at(lines: []const titan.metrics.Rect, x: f32, y: f32) !titan.metrics.Rect {
    for (lines) |line| {
        if (x >= line.x and x <= line.x + line.width and y >= line.y and y <= line.y + line.height)
            return line;
    }
    return error.LineNotFound;
}

// no reference test: lesson 205 (sidebar-role-icons), user decision 2026-12-04: icon tree
// lines; the reference draws an arrow and no lines (src/gui/app_sidebar.odin:599-612).
test "sidebar subagent tree: lines run from each parent's icon into each child's icon" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.wall_ms = NOW_MS;
    try s.load_subagents(&.{ LEAD, SUB, SUB_DONE });
    var buffer: [16]titan.metrics.Rect = undefined;
    const pyramid = try row_icon_box(&s, "session_0", .pyramid);
    const session = s.ctx.box_of(s.ctx.find_tag("session_0").?).?;
    const trunk = pyramid.x + pyramid.width / 2;
    // The session row: one line from the pyramid's bottom half on through the row gap (rule
    // A11) to the lead's row.
    const lead_row = s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?;
    try T.expect(lead_row.y > session.y + session.height);
    const session_lines = try tree_lines(&s, "session_0", &buffer);
    try T.expectEqual(1, session_lines.len);
    const leave = session_lines[0];
    try T.expectApproxEqAbs(trunk, leave.x + leave.width / 2, 0.01);
    try T.expect(leave.y > pyramid.y + pyramid.height / 2);
    try T.expect(leave.y < pyramid.y + pyramid.height);
    try T.expectApproxEqAbs(lead_row.y, leave.y + leave.height, 0.01);
    // The lead: the trunk down to the square's middle and an elbow into its left edge; no
    // sibling follows, so the trunk stops there; a line leaves the square's bottom.
    const lead = try row_icon_box(&s, "child_0_0", .square);
    const lead_middle = lead.y + lead.height / 2;
    const lead_x = lead.x + lead.width / 2;
    const lead_lines = try tree_lines(&s, "child_0_0", &buffer);
    try T.expectEqual(3, lead_lines.len);
    const down = try line_at(lead_lines, trunk, lead_row.y + 0.5);
    try T.expectApproxEqAbs(lead_row.y, down.y, 0.01);
    try T.expectApproxEqAbs(lead_middle + 0.5, down.y + down.height, 0.01);
    const elbow = try line_at(lead_lines, (trunk + lead.x) / 2, lead_middle);
    try T.expectApproxEqAbs(lead_middle, elbow.y + elbow.height / 2, 0.01);
    try T.expect(elbow.x + elbow.width > lead.x);
    try T.expect(elbow.x + elbow.width < lead_x - 4);
    const child = try line_at(lead_lines, lead_x, lead_row.y + lead_row.height - 0.5);
    try T.expect(child.y > lead_middle + 4);
    try T.expect(child.y < lead.y + lead.height);
    // The line runs on through the subagent gap to the next row (user decision 2026-12-05).
    const sub_row = s.ctx.box_of(s.ctx.find_tag("child_0_1").?).?;
    try T.expect(sub_row.y > lead_row.y + lead_row.height);
    try T.expectApproxEqAbs(sub_row.y, child.y + child.height, 0.01);
    // The first child: one indent right; its parent's line goes on to the second child.
    const sub = try row_icon_box(&s, "child_0_1", .square);
    try T.expectApproxEqAbs(lead_x + 16, sub.x + sub.width / 2, 0.01);
    const sub_lines = try tree_lines(&s, "child_0_1", &buffer);
    try T.expectEqual(3, sub_lines.len);
    const on = try line_at(sub_lines, lead_x, sub_row.y + sub_row.height - 0.5);
    const last_row = s.ctx.box_of(s.ctx.find_tag("child_0_2").?).?;
    try T.expectApproxEqAbs(last_row.y, on.y + on.height, 0.01);
    // The last child: an elbow only, the trunk ends at its middle.
    const last_lines = try tree_lines(&s, "child_0_2", &buffer);
    try T.expectEqual(2, last_lines.len);
    try T.expectError(error.LineNotFound, line_at(last_lines, lead_x, last_row.y +
        last_row.height - 0.5));
}

/// The color of the text command `text` inside row `tag`.
fn text_color(s: *const Screen, tag: []const u8, text: []const u8) !titan.command.ColorToken {
    const box = try s.text_box(tag, text);
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none or !std.meta.eql(c.box, box)) continue;
        return s.ctx.data.items[@backingInt(c.data)].color;
    }
    return error.TextNotFound;
}

// reference: src/gui/app_subagent_diff_test.odin:605 and :461 (recorded_subagent_draw_counts: a
//   polled subagent draws +4 in add color and -2 in remove color, no "—"; a subagent with no
//   counts draws "—")
test "sidebar subagent rows: a running subagent shows its git counts; no counts show a dash" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try s.app.set_current("root");
    try s.app.subagents.update(.{ .session = "edits", .state = "running" });
    try s.app.subagents.update(.{ .session = "none", .state = "running" });
    try s.frame();
    try T.expectError(error.TextNotFound, s.text_box("child_0_0", "—"));
    try T.expectError(error.TextNotFound, s.text_box("child_0_1", "—"));
    const SubagentDiff = @import("../../pages/chat/subagents/SubagentDiff.zig");
    const candidate: SubagentDiff.Candidate = .of(
        "edits",
        s.app.subagents.states[0],
        &s.app.subagents.meta[0],
        s.app.wall_ms,
    );
    const counts: SubagentDiff.Counts = .{ .added = 377, .deleted = 8 };
    s.app.subagent_diff.finish(candidate, s.app.wall_ms, .{ .counts = counts });
    try s.frame();
    try T.expectEqual(.success, try text_color(&s, "child_0_0", "+377"));
    try T.expectEqual(.danger, try text_color(&s, "child_0_0", "-8"));
    try T.expectError(error.TextNotFound, s.text_box("child_0_0", "—"));
    try T.expectError(error.TextNotFound, s.text_box("child_0_1", "—"));
}

test "sidebar subagent card: task brief replaces empty description up to 2 lines" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{
            .session = "with_task",
            .state = "running",
            .task = "Investigate stale worktrees\nKeep uncommitted edits safe\nThird line cut",
        },
        .{
            .session = "empty_task",
            .state = "failed",
        },
    });
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    try T.expect(s.shown("subagent_card"));
    _ = try s.text_box("subagent_card", "Task: Investigate stale worktrees");
    _ = try s.text_box("subagent_card", "Keep uncommitted edits safe…");
    try T.expectError(error.TextNotFound, s.text_box("subagent_card", "Third line cut"));
    try T.expectError(
        error.TextNotFound,
        s.text_box("subagent_card", "Description: No description available."),
    );

    try s.t.move_to(s.ctx, "child_0_1");
    try s.frame();
    try T.expect(s.shown("subagent_card"));
    try T.expectError(
        error.TextNotFound,
        s.text_box("subagent_card", "Description: No description available."),
    );
}

/// First drawn text command inside `tag` that starts with `prefix` and has no icon.
fn row_text_prefix(s: *const Screen, tag: []const u8, prefix: []const u8) ![]const u8 {
    const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
    const box = s.ctx.box_of(id) orelse return error.TagNotFound;
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text) continue;
        if (c.data != .none and s.ctx.data.items[@backingInt(c.data)].icon != .none) continue;
        const center: titan.metrics.Point = .{
            .x = c.box.x + c.box.width / 2,
            .y = c.box.y + c.box.height / 2,
        };
        if (!box.contains(center)) continue;
        const txt = s.ctx.event_text(c.kind.text.text);
        if (std.mem.startsWith(u8, txt, prefix)) return txt;
    }
    return error.TextNotFound;
}

/// True when any non-icon text command drawn right of `min_x` equals `want`.
fn has_card_text(s: *const Screen, min_x: f32, want: []const u8) bool {
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.box.x < min_x) continue;
        if (c.data != .none and s.ctx.data.items[@backingInt(c.data)].icon != .none) continue;
        if (std.mem.eql(u8, s.ctx.event_text(c.kind.text.text), want)) return true;
    }
    return false;
}

/// True when any non-icon text command drawn right of `min_x` starts with `prefix`.
fn has_card_prefix(s: *const Screen, min_x: f32, prefix: []const u8) bool {
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.box.x < min_x) continue;
        if (c.data != .none and s.ctx.data.items[@backingInt(c.data)].icon != .none) continue;
        if (std.mem.startsWith(u8, s.ctx.event_text(c.kind.text.text), prefix)) return true;
    }
    return false;
}

test "derived display title: sidebar row, hover card and tab for short, long and review" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Main", .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{
            .session = "yw_sup",
            .state = "running",
            .role = "orchestrator",
            .agent = "subagent",
            .name = "WT: subagent tree",
            .parent_id = "sup:root",
            .started_ms = 1000,
        },
        .{
            .session = "yw_dx",
            .state = "running",
            .agent = "subagent",
            .name = "DX: diff budgets",
            .parent_id = "sup:root",
            .started_ms = 2000,
        },
        .{
            .session = "yw_rev_plain",
            .state = "running",
            .agent = "reviewer",
            .of = "yw_dx",
            .name = "DX review",
            .parent_id = "sup:root",
            .started_ms = 3000,
        },
        .{
            .session = "yw_rev_topic",
            .state = "running",
            .agent = "reviewer",
            .of = "yw_dx",
            .name = "DX sandbox review",
            .parent_id = "sup:root",
            .started_ms = 4000,
        },
        .{
            .session = "yw_long",
            .state = "running",
            .agent = "subagent",
            .name = "K24: elements API gaps (dashed border, tab shapes, child_offset scroll)" ++
                " and old boxes",
            .parent_id = "sup:root",
            .started_ms = 5000,
        },
        .{
            .session = "yw_ora",
            .state = "running",
            .role = "oracle",
            .agent = "consultant",
            .name = "",
            .parent_id = "sup:root",
            .started_ms = 6000,
        },
    });

    // Sidebar rows draw role icons and normalized derived titles.
    try T.expectEqual(.diamond, (try s.row_icon("child_0_0")).icon);
    _ = try s.text_box("child_0_0", "WT subagent tree");

    try T.expectEqual(.square, (try s.row_icon("child_0_1")).icon);
    _ = try s.text_box("child_0_1", "DX diff budgets");

    // Reviewers with `of` and `agent="reviewer"` get the circle icon and "review of <CODE>".
    try T.expectEqual(.circle, (try s.row_icon("child_0_2")).icon);
    _ = try s.text_box("child_0_2", "review of DX");

    try T.expectEqual(.circle, (try s.row_icon("child_0_3")).icon);
    _ = try s.text_box("child_0_3", "review of DX · sandbox");

    // Long name normalizes "K24: " -> "K24 " and clips with ellipsis inside the sidebar row.
    try T.expectEqual(.square, (try s.row_icon("child_0_4")).icon);
    const long_row = try row_text_prefix(&s, "child_0_4", "K24 elements API");
    try T.expect(std.mem.endsWith(u8, long_row, "…"));

    // Oracle with empty name gets triangle icon and "Oracle" fallback.
    try T.expectEqual(.triangle, (try s.row_icon("child_0_5")).icon);
    _ = try s.text_box("child_0_5", "Oracle");

    // Hover card for reviewer draws derived title and raw name · id identity.
    const row_box = s.ctx.box_of(s.ctx.find_tag("child_0_3").?).?;
    try s.t.move_to(s.ctx, "child_0_3");
    try s.frame();
    try T.expect(s.app.side.hover_card.active);
    try T.expect(has_card_text(&s, row_box.x + row_box.width, "review of DX · sandbox"));
    try T.expect(has_card_text(
        &s,
        row_box.x + row_box.width,
        "DX sandbox review · yw_rev_topic",
    ));

    // Hover card for long subagent draws normalized derived title.
    try s.t.move_to(s.ctx, "child_0_4");
    try s.frame();
    try T.expect(s.app.side.hover_card.active);
    try T.expect(has_card_prefix(&s, row_box.x + row_box.width, "K24 elements API gaps"));

    // Tab titles draw derived labels (clipped at 28 runes for long names).
    try s.click("child_0_1");
    _ = try s.text_box("subagent_tab_0", "DX diff budgets");
    try s.click("child_0_2");
    _ = try s.text_box("subagent_tab_0", "review of DX");
    try s.click("child_0_4");
    const long_tab = try row_text_prefix(&s, "subagent_tab_0", "K24 elements API gaps");
    try T.expect(std.mem.endsWith(u8, long_tab, "…"));
}

test "sidebar tree: workflow role renders layers_2 icon, Workflow label, and child connector" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{
            .session = "yw_wf",
            .state = "running",
            .role = "workflow",
            .agent = "workflow",
            .name = "deploy",
            .parent_id = "sup:root",
            .started_ms = 1000,
        },
        .{
            .session = "yw_sub",
            .state = "running",
            .role = "subagent",
            .agent = "subagent",
            .name = "step one",
            .parent_id = "yw_wf",
            .depth = 1,
            .started_ms = 2000,
        },
    });
    try T.expectEqual(.layers_2, (try s.row_icon("child_0_0")).icon);
    try T.expectEqual(.square, (try s.row_icon("child_0_1")).icon);
    // Hover card shows "Workflow" metadata label.
    const row_box = s.ctx.box_of(s.ctx.find_tag("child_0_0").?).?;
    try s.t.move_to(s.ctx, "child_0_0");
    try s.frame();
    try T.expect(s.app.side.hover_card.active);
    try T.expect(has_card_text(&s, row_box.x + row_box.width, "Workflow"));
}

// no reference test: the reference roster had no slot rule for dismissed subagents (user shots
//   2026-12-05: "+6 more" and no row while 6 subagents ran).
test "sidebar: a dismissed ended subagent takes no slot from a running one" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    try s.load_subagents(&.{DONE});
    try s.dismiss("session_0");
    const slots = @import("../../pages/chat/subagents/subagent_tabs.zig").SUBAGENTS_MAX;
    const rows = try gpa.alloc(client.wire.SubagentInfo, slots + 1);
    defer gpa.free(rows);
    const ids = try gpa.alloc([16]u8, slots);
    defer gpa.free(ids);
    for (rows[0..slots], ids, 0..) |*row, *bytes, i| {
        const live = i < 6;
        row.* = .{
            .session = try std.mem.print(bytes, "w_{d}", .{i}),
            .state = if (live) "running" else "done",
        };
    }
    rows[slots] = DONE;
    const partial = s.app.load_subagents(rows);
    try s.frame();
    try T.expectEqual(slots, s.app.subagent_count());
    for (rows[0..6]) |row| try T.expect(s.app.subagents.find(row.session) != null);
    try T.expect(s.app.subagents.find(DONE.session) == null);
    try T.expectEqual(0, s.app.subagent_counts(0).more);
    try T.expect(!partial);
    // The dismissal holds: the next roster still gives the subagent no slot.
    try T.expect(!s.app.load_subagents(rows));
    try T.expect(s.app.subagents.find(DONE.session) == null);
    try T.expectEqual(0, s.app.subagent_counts(0).more);
}

// no reference test: long sessions with >64 subagents load all rows and paginate cleanly.
test "sidebar: running subagents get rows before 70 ended ones; +N more expands all 76" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    var rows: [76]client.wire.SubagentInfo = undefined;
    var ids: [rows.len][16]u8 = undefined;
    for (&rows, &ids, 0..) |*row, *bytes, i| {
        const live = i < 6;
        row.* = .{
            .session = try std.mem.print(bytes, "w_{d}", .{i}),
            .state = if (live) "running" else "done",
        };
    }
    try T.expect(!s.app.load_subagents(&rows));
    try s.frame();
    try T.expect(s.shown("child_0_0"));
    for (rows) |row| try T.expect(s.app.subagents.find(row.session) != null);
    try T.expectEqual(@as(u32, 0), s.app.subagent_counts(0).more);
    s.app.side.wheeled = true;
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    // Initially paginated to SUBAGENT_ROWS (16): 60 loaded rows hidden behind "+60 more".
    try T.expect(std.mem.find(u8, s.t.recorded(), "+60 more") != null);
    // Expand through all 76 rows cleanly with no artificial "(limit 64)" wall.
    for (0..4) |_| {
        try s.click("subagent_more_0");
        s.app.side.first = std.math.maxInt(u32);
        try s.frame();
    }
    try T.expect(!s.shown("subagent_more_0"));
    try T.expect(s.shown("subagent_less_0"));
    try T.expectEqual(@as(u32, 76), planned_child_count(&s.app, 0));
}

// Regression test: dismissing 64 ended subagents and launching 3 new live subagents must not
// show any phantom "+N more" or "(limit 64)" row.
test "sidebar: dismissing 64 ended subagents then launching 3 live ones shows no +N more row" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
    try s.app.set_current("root");
    var ended: [64]client.wire.SubagentInfo = undefined;
    var ids: [ended.len][16]u8 = undefined;
    for (&ended, &ids, 0..) |*row, *bytes, i| {
        row.* = .{
            .session = try std.mem.print(bytes, "old_{d:0>2}", .{i}),
            .state = "done",
            .name = "Old run",
        };
    }
    try s.load_subagents(&ended);
    try s.dismiss("session_0");
    try T.expectEqual(@as(u32, 0), s.app.listed_subagent_count(0));
    try T.expectEqual(@as(u32, 0), s.app.subagent_counts(0).more);

    // Launch 3 new live subagents via live events.
    try s.app.update_subagent(.{ .session = "live_1", .state = "running", .name = "Live one" });
    try s.app.update_subagent(.{ .session = "live_2", .state = "running", .name = "Live two" });
    try s.app.update_subagent(.{ .session = "live_3", .state = "running", .name = "Live three" });
    try s.frame();

    try T.expectEqual(@as(u32, 0), s.app.subagent_counts(0).more);
    try T.expectEqual(@as(u32, 3), planned_child_count(&s.app, 0));
    try T.expect(!s.shown("subagent_more_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "limit 64") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), " more") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Live one") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Live three") != null);
}

// Regression test: even at the full roster ceiling, dismissing all ended subagents and launching
// 3 new live subagents evicts dismissed slots without creating any phantom "+N more" row.
test "sidebar: dismissing ceiling ended subagents then launching 3 live shows no +N more" {
    const slots = @import("../../pages/chat/subagents/subagent_tabs.zig").SUBAGENTS_MAX;
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
    try s.app.set_current("root");
    const ended = try gpa.alloc(client.wire.SubagentInfo, slots);
    defer gpa.free(ended);
    const ids = try gpa.alloc([16]u8, slots);
    defer gpa.free(ids);
    for (ended, ids, 0..) |*row, *bytes, i| {
        row.* = .{
            .session = try std.mem.print(bytes, "old_{d:0>4}", .{i}),
            .state = "done",
        };
    }
    try s.load_subagents(ended);
    try s.dismiss("session_0");
    try T.expectEqual(@as(u32, 0), s.app.listed_subagent_count(0));

    try s.app.update_subagent(.{ .session = "live_a", .state = "running", .name = "Worker A" });
    try s.app.update_subagent(.{ .session = "live_b", .state = "running", .name = "Worker B" });
    try s.app.update_subagent(.{ .session = "live_c", .state = "running", .name = "Worker C" });
    try s.frame();

    try T.expectEqual(@as(u32, 0), s.app.subagent_counts(0).more);
    try T.expectEqual(@as(u32, 3), planned_child_count(&s.app, 0));
    try T.expect(!s.shown("subagent_more_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "Worker A") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Worker B") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Worker C") != null);
}

test "sidebar dots: shows Awaiting, Failed, running statuses and folds to open session" {
    var s = try Screen.init();
    defer s.deinit();
    s.app.panels.sidebar_w = 340;
    try s.app.set_sessions(&.{
        .{ .id = "a1", .title = "alpha one", .status = .idle },
        .{ .id = "a2", .title = "alpha two", .status = .idle },
        .{ .id = "a3", .title = "alpha three", .status = .idle },
        .{ .id = "b1", .title = "beta one", .status = .idle },
        .{ .id = "sc1", .title = "scratch one", .status = .idle },
    });
    try s.app.set_current("a1");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const scratch = arena.allocator();
    const sel_json =
        \\{"session":"a1","seq":1,"type":"request.opened","data":{"request":"s1",
        \\"session":"a1","kind":"select","title":"Pick a lockfile","options":["Allow","Block"]}}
    ;
    const sel_ev = try std.json.parseFromSliceLeaky(client.wire.Event, scratch, sel_json, .{});
    try T.expectEqual(.applied, try link.apply(&s.app, scratch, .{ .event = sel_ev }));
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "Pick a lockfile") != null);

    // alpha one awaits the lockfile pick, beta one fails with "boom", scratch one runs.
    s.app.sessions.items[0].status = .running;
    s.app.sessions.items[0].set_waiting_prompt("Pick a lockfile", false);
    s.app.sessions.items[3].failed = true;
    s.app.sessions.items[3].set_fail_msg("boom");
    s.app.sessions.items[4].status = .running;
    try s.app.set_current("a2");
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "Awaiting: Pick a lock") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Failed: boom") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "running") != null);

    // Click the "Sessions" header to fold the list: only the open session stays visible.
    try s.click("project_0");
    try T.expect(std.mem.find(u8, s.t.recorded(), "alpha two") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "alpha one") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "alpha three") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "beta one") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "scratch one") == null);
}

test "sidebar dependent: finished code subagent stays with Waiting for review until reviewer ends" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 1;
    try s.load_subagents(&.{
        .{
            .session = "code_1",
            .state = "done",
            .role = "subagent",
            .agent = "subagent",
            .name = "DX code",
            .ended_ms = 1_000,
        },
        .{
            .session = "rev_1",
            .state = "running",
            .role = "reviewer",
            .agent = "reviewer",
            .of = "code_1",
            .name = "DX review",
            .started_ms = 1_500,
        },
    });
    // View the finished code subagent, then leave its tab for Main.
    try s.click("child_0_0");
    s.app.toggle_subagent_tab_pin(0);
    try s.click("main_tab");
    s.t.clock_ms += 5_000;
    try s.frame();

    // Code subagent stays in the tree with "Waiting for review" and reviewer nests under it.
    try T.expect(s.shown("child_0_0"));
    try T.expect(s.shown("child_0_1"));
    const code_title = try s.text_box("child_0_0", "DX code");
    const rev_title = try s.text_box("child_0_1", "review of DX");
    try T.expect(rev_title.x > code_title.x);
    _ = try s.text_box("child_0_0", "Waiting for review");
    const forest = s.app.side.forest_cache.slice();
    try T.expectEqual(@as(usize, 2), forest.len);
    try T.expectEqual(@as(u8, 0), forest[0].depth);
    try T.expectEqual(@as(u8, 1), forest[1].depth);

    // Once the reviewer finishes, the code subagent returns to "Done" and auto-dismiss resumes.
    try s.subagent_update(
        "{\"session\":\"rev_1\",\"state\":\"done\",\"role\":\"reviewer\"," ++
            "\"agent\":\"reviewer\",\"of\":\"code_1\",\"name\":\"DX review\",\"ended_ms\":6000}",
    );
    _ = try s.text_box("child_0_0", "Done");
    s.t.clock_ms += 1_500;
    try s.frame();
    try T.expect(!s.shown("child_0_0"));
    try T.expect(!s.shown("child_0_1"));
}

test "sidebar dependent: auto-dismissed code subagent reappears when live reviewer starts" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 1;
    const ended_ms: i64 = 1_800_000_000_000;
    s.app.wall_ms = ended_ms + 5_000;
    const code_row: client.wire.SubagentInfo = .{
        .session = "code_2",
        .state = "done",
        .role = "subagent",
        .agent = "subagent",
        .name = "DX code",
        .ended_ms = ended_ms,
    };
    try s.load_subagents(&.{code_row});
    // Auto-dismiss already hid code_2.
    try T.expect(!s.shown("child_0_0"));

    // Live reviewer arrives via update: code_2 reappears as parent with Waiting for review.
    try s.subagent_update(
        "{\"session\":\"rev_2\",\"state\":\"running\",\"role\":\"reviewer\"," ++
            "\"agent\":\"reviewer\",\"of\":\"code_2\",\"name\":\"DX review\"}",
    );
    try T.expect(s.shown("child_0_0"));
    try T.expect(s.shown("child_0_1"));
    const code_title = try s.text_box("child_0_0", "DX code");
    const rev_title = try s.text_box("child_0_1", "review of DX");
    try T.expect(rev_title.x > code_title.x);
    _ = try s.text_box("child_0_0", "Waiting for review");

    // Full roster reload while reviewer is still live keeps code_2 in the tree too.
    try s.load_subagents(&.{
        code_row,
        .{
            .session = "rev_2",
            .state = "running",
            .role = "reviewer",
            .agent = "reviewer",
            .of = "code_2",
            .name = "DX review",
        },
    });
    try T.expect(s.shown("child_0_0"));
    try T.expect(s.shown("child_0_1"));
    _ = try s.text_box("child_0_0", "Waiting for review");
}

test "sidebar dependent: live child or non-reviewer of holds parent with Waiting on subagent" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 1;
    try s.load_subagents(&.{
        .{
            .session = "parent_a",
            .state = "done",
            .role = "subagent",
            .agent = "subagent",
            .name = "Parent A",
            .ended_ms = 1_000,
        },
        .{
            .session = "child_b",
            .state = "running",
            .role = "subagent",
            .agent = "subagent",
            .parent_id = "parent_a",
            .name = "Child B",
        },
        .{
            .session = "target_c",
            .state = "done",
            .role = "subagent",
            .agent = "subagent",
            .name = "Target C",
            .ended_ms = 1_000,
        },
        .{
            .session = "dep_d",
            .state = "running",
            .role = "subagent",
            .agent = "subagent",
            .of = "target_c",
            .name = "Integrate D",
        },
    });
    s.t.clock_ms += 5_000;
    try s.frame();

    // Parent A stays with "Waiting on subagent" and Child B nests under it.
    const parent_box = try s.text_box("child_0_0", "Parent A");
    const child_box = try s.text_box("child_0_1", "Child B");
    try T.expect(child_box.x > parent_box.x);
    _ = try s.text_box("child_0_0", "Waiting on subagent");

    // Target C stays with "Waiting on subagent" for non-reviewer `of` dependent D.
    const target_box = try s.text_box("child_0_2", "Target C");
    const dep_box = try s.text_box("child_0_3", "Integrate D");
    try T.expect(dep_box.x > target_box.x);
    _ = try s.text_box("child_0_2", "Waiting on subagent");

    // Once Child B ends, Parent A returns to "Done" and auto-dismisses after cleanup delay.
    try s.subagent_update(
        "{\"session\":\"child_b\",\"state\":\"done\",\"role\":\"subagent\"," ++
            "\"agent\":\"subagent\",\"parent_id\":\"parent_a\"," ++
            "\"name\":\"Child B\",\"ended_ms\":6000}",
    );
    _ = try s.text_box("child_0_0", "Done");
    s.t.clock_ms += 1_500;
    try s.frame();
    try T.expectEqual(@as(u32, 2), s.app.listed_subagent_count(0));
}

test "sidebar dependent: cyclic dependencies terminate safely and render" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 1;
    try s.load_subagents(&.{
        .{
            .session = "cyc_a",
            .state = "done",
            .role = "subagent",
            .parent_id = "cyc_b",
            .name = "Cycle A",
            .ended_ms = 1_000,
        },
        .{
            .session = "cyc_b",
            .state = "running",
            .role = "subagent",
            .parent_id = "cyc_a",
            .name = "Cycle B",
        },
    });
    s.t.clock_ms += 5_000;
    try s.frame();
    try T.expect(s.shown("child_0_0"));
    try T.expect(s.shown("child_0_1"));
    _ = try s.text_box("child_0_0", "Waiting on subagent");

    // When both cycle members are ended, neither holds the other and both auto-dismiss.
    try s.subagent_update(
        "{\"session\":\"cyc_b\",\"state\":\"done\",\"role\":\"subagent\"," ++
            "\"parent_id\":\"cyc_a\",\"name\":\"Cycle B\",\"ended_ms\":6000}",
    );
    s.t.clock_ms += 1_500;
    try s.frame();
    try T.expect(!s.shown("child_0_0"));
    try T.expect(!s.shown("child_0_1"));
}

test "sidebar dependent: transitive chain keeps grandparent and parent with distinct wait labels" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.subagents_cleanup_s = 1;
    try s.load_subagents(&.{
        .{
            .session = "sup_1",
            .state = "done",
            .role = "orchestrator",
            .agent = "orchestrator",
            .name = "Plan lead",
            .ended_ms = 1_000,
        },
        .{
            .session = "code_1",
            .state = "done",
            .role = "subagent",
            .agent = "subagent",
            .parent_id = "sup_1",
            .name = "DX code",
            .ended_ms = 2_000,
        },
        .{
            .session = "rev_1",
            .state = "running",
            .role = "reviewer",
            .agent = "reviewer",
            .parent_id = "sup_1",
            .of = "code_1",
            .name = "DX review",
            .started_ms = 2_500,
        },
    });
    s.t.clock_ms += 5_000;
    try s.frame();

    // Transitive wait: sup_1 waits on subagent, code_1 waits for review, rev_1 nests at depth 2.
    const sup_box = try s.text_box("child_0_0", "Plan lead");
    const code_box = try s.text_box("child_0_1", "DX code");
    const rev_box = try s.text_box("child_0_2", "review of DX");
    try T.expect(code_box.x > sup_box.x);
    try T.expect(rev_box.x > code_box.x);
    _ = try s.text_box("child_0_0", "Waiting on subagent");
    _ = try s.text_box("child_0_1", "Waiting for review");
    const forest = s.app.side.forest_cache.slice();
    try T.expectEqual(@as(usize, 3), forest.len);
    try T.expectEqual(@as(u8, 0), forest[0].depth);
    try T.expectEqual(@as(u8, 1), forest[1].depth);
    try T.expectEqual(@as(u8, 2), forest[2].depth);
}

test "sidebar dependent: background session keeps finished parent with live reviewer nested" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "root", .title = "Root session", .status = .idle },
        .{ .id = "other", .title = "Other session", .status = .idle },
    });
    try s.app.set_current("other");
    try s.app.set_current("root");
    s.app.subagents_cleanup_s = 10;
    const ended_ms: i64 = 1_800_000_000_000;
    s.app.wall_ms = ended_ms + 30_000;
    try s.app.side.background.append("other", &.{
        .{
            .session = "bg_code",
            .state = "done",
            .role = "subagent",
            .agent = "subagent",
            .name = "BG code",
            .ended_ms = ended_ms,
        },
        .{
            .session = "bg_rev",
            .state = "running",
            .role = "reviewer",
            .agent = "reviewer",
            .of = "bg_code",
            .name = "BG review",
            .started_ms = ended_ms + 1_000,
        },
    }, &.{});
    try s.frame();

    // Background sweep does not dismiss bg_code while bg_rev is live; nesting and status hold.
    try T.expectEqual(@as(u32, 2), s.app.listed_subagent_count(1));
    const code_box = try s.text_box("child_1_0", "BG code");
    const rev_box = try s.text_box("child_1_1", "review of BG");
    try T.expect(rev_box.x > code_box.x);
    _ = try s.text_box("child_1_0", "Waiting for review");

    // Explicit session dismissal still hides both rows together.
    try s.dismiss("session_1");
    try T.expectEqual(@as(u32, 0), s.app.listed_subagent_count(1));
    try T.expect(!s.shown("child_1_0"));
    try T.expect(!s.shown("child_1_1"));
}

test "sidebar session switch: leaving a session preserves live subagents and live updates" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "sess_a", .title = "Session A", .status = .idle },
        .{ .id = "sess_b", .title = "Session B", .status = .idle },
    });
    try s.app.set_current("sess_a");
    try s.app.update_subagent(.{
        .session = "sub_live",
        .state = "running",
        .role = "subagent",
        .agent = "subagent",
        .name = "Build fix",
        .started_ms = 1_000,
    });
    try s.frame();
    _ = try s.text_box("child_0_0", "Build fix");

    // Switching away flushes sess_a's live subagents into the background roster.
    try s.app.switch_session("sess_b", .existing);
    try s.frame();
    try T.expectEqual(@as(u32, 1), s.app.listed_subagent_count(0));
    _ = try s.text_box("child_0_0", "Build fix");

    // Background subagent.updated adds a second live subagent and updates the first in place.
    try s.app.update_background_subagent("sess_a", .{
        .session = "sub_live",
        .state = "sleeping",
        .role = "subagent",
        .agent = "subagent",
        .name = "Build fix",
    });
    try s.app.update_background_subagent("sess_a", .{
        .session = "sub_second",
        .state = "queued",
        .role = "subagent",
        .agent = "subagent",
        .name = "Lint pass",
    });
    try s.frame();
    try T.expectEqual(@as(u32, 2), s.app.listed_subagent_count(0));
    _ = try s.text_box("child_0_0", "Build fix");
    _ = try s.text_box("child_0_1", "Lint pass");

    // Seeding back when returning to sess_a restores both rows immediately.
    try s.app.switch_session("sess_a", .existing);
    s.app.seed_subagents_from_background("sess_a");
    try s.frame();
    try T.expectEqual(@as(u32, 2), s.app.listed_subagent_count(0));
    _ = try s.text_box("child_0_0", "Build fix");
    _ = try s.text_box("child_0_1", "Lint pass");
}

test "subagent_tabs: background remove adjusts earlier owner ranges after out-of-order upsert" {
    // Case 1: need_you_ranges bumped on earlier owner s_0 by upsert on later owner s_1.
    var bg_ny: subagent_tabs.Background = .init(gpa);
    defer bg_ny.deinit();
    try bg_ny.append("s_0", &.{.{ .session = "w_0", .state = "running" }}, &.{});
    try bg_ny.append("s_1", &.{.{ .session = "w_1", .state = "running" }}, &.{});
    try bg_ny.upsert("s_1", .{ .session = "ny_1", .state = "done", .needs_you = true }, &.{});
    try T.expectEqual(@as(u32, 1), bg_ny.need_you_kept);

    bg_ny.remove("s_1");
    try T.expectEqual(@as(u32, 0), bg_ny.need_you_kept);
    try T.expectEqual(@as(u32, 0), bg_ny.need_you_of("s_0").len);

    try bg_ny.upsert("s_0", .{ .session = "ny_0", .state = "failed", .needs_you = true }, &.{});
    try T.expectEqual(@as(u32, 1), bg_ny.need_you_of("s_0").len);
    try T.expectEqualStrings("ny_0", bg_ny.need_you_of("s_0")[0].id.get());
    try bg_ny.upsert("s_0", .{ .session = "w_0b", .state = "queued" }, &.{});
    try T.expectEqual(@as(u32, 2), bg_ny.range("s_0").count);
    bg_ny.remove("s_0");
    try T.expectEqual(@as(u32, 0), bg_ny.owner_count);
    try T.expectEqual(@as(u32, 0), bg_ny.count);
    try T.expectEqual(@as(u32, 0), bg_ny.need_you_kept);

    // Case 2: regular ranges bumped on earlier owner s_0 by upsert on later owner s_1.
    var bg_reg: subagent_tabs.Background = .init(gpa);
    defer bg_reg.deinit();
    try bg_reg.append("s_0", &.{.{
        .session = "ny_a",
        .state = "done",
        .needs_you = true,
    }}, &.{});
    try bg_reg.append("s_1", &.{.{
        .session = "ny_b",
        .state = "done",
        .needs_you = true,
    }}, &.{});
    try bg_reg.upsert("s_1", .{ .session = "run_1", .state = "running" }, &.{});
    try T.expectEqual(@as(u32, 1), bg_reg.count);

    bg_reg.remove("s_1");
    try T.expectEqual(@as(u32, 0), bg_reg.count);
    try T.expectEqual(@as(u32, 0), bg_reg.range("s_0").count);

    try bg_reg.upsert("s_0", .{ .session = "run_0", .state = "running" }, &.{});
    try T.expectEqual(@as(u32, 1), bg_reg.range("s_0").count);
    try T.expectEqual(subagent_tabs.State.running, bg_reg.find_state("s_0", "run_0").?);
    bg_reg.remove("s_0");
    try T.expectEqual(@as(u32, 0), bg_reg.owner_count);
    try T.expectEqual(@as(u32, 0), bg_reg.count);
    try T.expectEqual(@as(u32, 0), bg_reg.need_you_kept);
}

fn planned_child_count(app: *const App, owner: u32) u32 {
    var n: u32 = 0;
    for (app.side.lines()) |item| switch (item.line) {
        .child => |c| if (c.owner == owner) {
            n += 1;
        },
        else => {},
    };
    return n;
}

fn has_planned_subagent(app: *const App, owner: u32, id: []const u8) bool {
    const idx = app.subagents.find(id) orelse return false;
    for (app.side.lines()) |item| switch (item.line) {
        .child => |c| if (c.owner == owner and c.index == @backingInt(idx)) return true,
        else => {},
    };
    return false;
}

test "sidebar subagent tree: connector lines clip to sessions viewport and never overlap footer" {
    const heights = [_]f32{ 220, 235, 250, 265, 280, 295, 310 };
    var saw_clipped_child = false;
    for (heights) |height| {
        var s: Screen = .{
            .app = .init(gpa),
            .ctx = try titan.Context.create(gpa, .{}),
            .t = .init(gpa, .pixels(.{ .width = 1400, .height = height }, 1)),
        };
        defer s.deinit();
        try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
        try s.app.set_current("root");
        try s.load_subagents(&.{
            .{ .session = "w_lead", .state = "running", .name = "Lead" },
            .{ .session = "w_sub1", .state = "running", .name = "Sub 1", .parent_id = "w_lead" },
            .{ .session = "w_sub2", .state = "running", .name = "Sub 2", .parent_id = "w_lead" },
            .{ .session = "w_sib", .state = "running", .name = "Sibling" },
            .{ .session = "w_sib2", .state = "running", .name = "Sibling 2" },
        });
        const list_id = s.ctx.find_tag("sessions") orelse return error.TagNotFound;
        const list = s.ctx.box_of(list_id) orelse return error.TagNotFound;
        const foot_id = s.ctx.find_tag("side_foot") orelse return error.TagNotFound;
        const foot = s.ctx.box_of(foot_id) orelse return error.TagNotFound;
        const list_bottom = list.y + list.height;
        try T.expect(foot.y >= list_bottom - 0.01);

        // Confirm at least one height exercises a child row partially crossing the list bottom.
        for (0..5) |idx| {
            var tag_buf: [24]u8 = undefined;
            const tag = std.mem.print(&tag_buf, "child_0_{d}", .{idx}) catch unreachable;
            if (s.ctx.find_tag(tag)) |id| {
                if (s.ctx.box_of(id)) |box| {
                    if (box.y < list_bottom and box.y + box.height > list_bottom + 1) {
                        saw_clipped_child = true;
                    }
                }
            }
        }

        // Every faint 1 px tree connector inside the sidebar column must stay within `sessions`.
        var tree_segments: u32 = 0;
        for (s.ctx.commands.items) |c| {
            if (c.kind != .rectangle or c.data == .none) continue;
            if (s.ctx.data.items[@backingInt(c.data)].color != .faint) continue;
            if (c.box.width > 1.01 and c.box.height > 1.01) continue;
            if (c.box.x < list.x or c.box.x >= list.x + list.width) continue;
            tree_segments += 1;
            try T.expect(c.box.y >= list.y - 0.01);
            try T.expect(c.box.y + c.box.height <= list_bottom + 0.01);
            try T.expect(c.box.y + c.box.height <= foot.y + 0.01);
        }
        try T.expect(tree_segments > 0);
    }
    try T.expect(saw_clipped_child);
}

test "sidebar: clicking +N more expands hidden subagents and Show less collapses back" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    var rows: [24]client.wire.SubagentInfo = undefined;
    var ids: [rows.len][16]u8 = undefined;
    for (&rows, &ids, 0..) |*row, *bytes, i| {
        const id = try std.mem.print(bytes, "w_{d:0>2}", .{i});
        // Place a live reviewer nested under a finished late parent to verify ancestor retention.
        if (i == 22) {
            row.* = .{ .session = id, .state = "done", .name = "Finished parent" };
        } else if (i == 23) {
            row.* = .{
                .session = id,
                .state = "running",
                .name = "Live reviewer",
                .parent_id = rows[22].session,
            };
        } else {
            row.* = .{
                .session = id,
                .state = if (i < 2) "running" else "done",
                .name = "Worker",
            };
        }
    }
    try s.load_subagents(&rows);
    try T.expectEqual(sidebar.SUBAGENT_ROWS, planned_child_count(&s.app, 0));
    // Scroll to the bottom so "+8 more" is visible and clickable.
    s.app.side.wheeled = true;
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(s.shown("subagent_more_0"));
    try T.expect(!s.shown("subagent_less_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "+8 more") != null);
    // Active nested reviewer and its finished parent are kept in the initial planned slice.
    try T.expect(has_planned_subagent(&s.app, 0, "w_22"));
    try T.expect(has_planned_subagent(&s.app, 0, "w_23"));

    // Clicking "+8 more" expands the remaining 8 loaded rows and exposes "Show less".
    try s.click("subagent_more_0");
    try T.expectEqual(@as(u32, 24), planned_child_count(&s.app, 0));
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(!s.shown("subagent_more_0"));
    try T.expect(s.shown("subagent_less_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "Show less") != null);

    // Clicking "Show less" collapses back to SUBAGENT_ROWS and restores "+8 more".
    try s.click("subagent_less_0");
    try T.expectEqual(sidebar.SUBAGENT_ROWS, planned_child_count(&s.app, 0));
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(s.shown("subagent_more_0"));
    try T.expect(!s.shown("subagent_less_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "+8 more") != null);
}

test "sidebar: +N more pages past 64 subagents to render all rows and collapses cleanly" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    var rows: [76]client.wire.SubagentInfo = undefined;
    var ids: [rows.len][16]u8 = undefined;
    for (&rows, &ids, 0..) |*row, *bytes, i| {
        row.* = .{
            .session = try std.mem.print(bytes, "r_{d:0>2}", .{i}),
            .state = if (i < 4) "running" else "done",
        };
    }
    try T.expect(!s.app.load_subagents(&rows));
    try s.frame();
    try T.expectEqual(sidebar.SUBAGENT_ROWS, planned_child_count(&s.app, 0));
    try T.expectEqual(@as(u32, 0), s.app.subagent_counts(0).more);

    // Page through all 76 loaded items in SUBAGENT_MORE (16) increments with no 64-run dead end.
    const expected_shown = [_]u32{ 32, 48, 64, 76 };
    for (expected_shown) |want| {
        s.app.side.wheeled = true;
        s.app.side.first = std.math.maxInt(u32);
        try s.frame();
        try T.expect(s.shown("subagent_more_0"));
        try T.expect(std.mem.find(u8, s.t.recorded(), "limit 64") == null);
        try s.click("subagent_more_0");
        try T.expectEqual(want, planned_child_count(&s.app, 0));
    }

    // All 76 rows are now rendered: only "Show less" shows, with no "+N more (limit 64)" row.
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(!s.shown("subagent_more_0"));
    try T.expect(s.shown("subagent_less_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "limit 64") == null);

    // Clicking "Show less" collapses back to SUBAGENT_ROWS and restores "+60 more".
    try s.click("subagent_less_0");
    try T.expectEqual(sidebar.SUBAGENT_ROWS, planned_child_count(&s.app, 0));
    s.app.side.first = std.math.maxInt(u32);
    try s.frame();
    try T.expect(s.shown("subagent_more_0"));
    try T.expect(!s.shown("subagent_less_0"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "+60 more") != null);
}

test "sidebar: running subagent row displays live model and effort badge before completion" {
    var s = try Screen.init();
    defer s.deinit();
    s.app.panels.sidebar_w = 360;
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .running }});
    try s.app.set_current("root");
    try s.load_subagents(&.{
        .{
            .session = "r_neon",
            .name = "coder",
            .state = "running",
            .model = "antigravity/gemini-4-neon",
            .effort = .high,
        },
        .{
            .session = "r_opus",
            .name = "reviewer",
            .state = "running",
            .model = "anthropic/claude-opus-4-6",
            .effort = .high,
        },
    });
    try T.expect(s.shown("subagent_model_badge"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "Neon High") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Opus High") != null);
}

test "sidebar: compact association chip shows single ref or +N summary with bounded hover popover" {
    var s = try Screen.init();
    defer s.deinit();
    s.app.panels.sidebar_w = 340;
    try s.app.set_sessions(&.{
        .{ .id = "s_none", .title = "Plain session", .status = .idle },
        .{ .id = "s_one", .title = "fix{issue=\"#123\"} single ref", .status = .idle },
        .{
            .id = "s_many",
            .title = "fix{issue=\"#123\"} fix{pr=\"#45\"} #200 PR #99",
            .status = .running,
        },
    });
    try s.app.set_current("s_many");
    try s.frame();

    // 0 refs -> no chip; 1 ref -> single chip "#123"; 4 refs -> "#123 +3".
    try T.expect(!s.shown("session_assoc_0"));
    try T.expect(s.shown("session_assoc_1"));
    try T.expect(s.shown("session_assoc_2"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "\"#123\"") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "\"#123 +3\"") != null);
    try T.expect(!s.shown("assoc_popover"));

    // Hovering the single-ref chip does not open the multi-item popover.
    try s.t.move_to(s.ctx, "session_assoc_1");
    try s.frame();
    try T.expect(!s.shown("assoc_popover"));

    // Hovering the multi-ref chip opens the bounded hover popover listing all 4 items.
    try s.t.move_to(s.ctx, "session_assoc_2");
    try s.frame();
    const pop_id = s.ctx.find_tag("assoc_popover") orelse return error.MissingAssocPopover;
    const box = s.ctx.box_of(pop_id) orelse return error.MissingAssocPopoverBox;
    try T.expect(box.x >= 0 and box.y >= 0);
    try T.expect(box.x + box.width <= 1400);
    try T.expect(box.y + box.height <= 900);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Linked (4)") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "PR #45") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "#200") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "PR #99") != null);

    // Clicking an item in the popover records activation and closes the popover.
    try s.click("assoc_item_1");
    try T.expect(!s.shown("assoc_popover"));
    try T.expect(s.app.side.last_activated_assoc != null);
    try T.expectEqualStrings("PR #45", s.app.side.last_activated_assoc.?.view().label);
}

test "sidebar: Waiting on you derives live count, routes clicks, and hides when cleared" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    s.app.panels.sidebar_w = 340;
    try s.app.set_sessions(&.{
        .{ .id = "s_app", .title = "Deploy lane", .status = .running },
        .{ .id = "s_ask", .title = "Design lane", .status = .running },
        .{ .id = "s_mcp", .title = "GitHub sync", .status = .running },
        .{ .id = "s_cur", .title = "Active lane", .status = .idle },
    });
    try s.app.set_current("s_cur");
    try s.frame();

    // Empty state -> hidden (zero visual noise).
    var list: sidebar.WaitingList = .{};
    sidebar.derive_waiting_items(&s.app, &list);
    try T.expectEqual(@as(usize, 0), list.count());
    try T.expect(!s.shown("waiting_on_you"));

    // Pending approval + ask_user + wait_continue -> count 3.
    s.app.sessions.items[0].set_waiting_prompt("Allow bash command?", false);
    s.app.sessions.items[1].set_waiting_prompt("Which branch should we target?", true);
    s.app.continuation.set(1_700_000_000_000, true, "in 5m", "Resume integration");
    sidebar.derive_waiting_items(&s.app, &list);
    try T.expectEqual(@as(usize, 3), list.count());
    try T.expectEqual(sidebar.WaitingKind.approval, list.slice()[0].kind);
    try T.expectEqual(sidebar.WaitingKind.ask_user, list.slice()[1].kind);
    try T.expectEqual(sidebar.WaitingKind.wait_continue, list.slice()[2].kind);
    try s.frame();
    try T.expect(s.shown("waiting_on_you"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "Waiting on you (3)") != null);

    // Add MCP auth waiting prompt -> count 4 with .mcp_auth kind.
    s.app.sessions.items[2].set_waiting_prompt("Authenticate MCP server github", false);
    sidebar.derive_waiting_items(&s.app, &list);
    try T.expectEqual(@as(usize, 4), list.count());
    try T.expectEqual(sidebar.WaitingKind.mcp_auth, list.slice()[2].kind);
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "Waiting on you (4)") != null);

    // Clicking the pill expands actionable items; clicking item 0 jumps to s_app.
    try s.click("waiting_on_you");
    try T.expect(s.shown("waiting_item_0"));
    try T.expect(s.shown("waiting_item_1"));
    try T.expect(s.shown("waiting_item_2"));
    try T.expect(s.shown("waiting_item_3"));
    try s.click("waiting_item_0");
    try T.expectEqual(@as(u32, 0), s.app.selected);
    try T.expectEqual(@import("../../app.zig").Intent{ .open = 0 }, s.app.take_intent());
    try T.expect(!s.app.side.waiting_expanded);

    // Clearing all live waiting conditions drops count to 0 and hides the pill automatically.
    s.app.sessions.items[0].set_waiting_prompt("", false);
    s.app.sessions.items[1].set_waiting_prompt("", false);
    s.app.sessions.items[2].set_waiting_prompt("", false);
    s.app.continuation.clear();
    sidebar.derive_waiting_items(&s.app, &list);
    try T.expectEqual(@as(usize, 0), list.count());
    try s.frame();
    try T.expect(!s.shown("waiting_on_you"));
}

test "sidebar subagent card: suppresses detail and prior tooltips so never two hovers" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .status = .idle }});
    try s.app.set_current("root");
    try s.load_subagents(&.{RUNNING});
    try s.frame();

    // Hover directly over the subagent detail line (which carries status_tip) and wait past 500 ms.
    const row = s.ctx.box_of(s.ctx.find_tag("child_0_0") orelse return error.NoRow).?;
    try s.t.script.push(.{ .motion = .{
        .position = .{ .x = row.x + 36, .y = row.y + row.height - 6 },
    } });
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();

    try T.expect(s.shown("subagent_card"));
    try T.expectEqual(null, s.ctx.tooltip_request);
    try T.expectEqual(.idle, s.ctx.tooltip_state.phase);

    // Warm handoff: if another tooltip was already visible, moving onto the subagent row
    // dismisses it immediately instead of leaving a closing tooltip beside the hover card.
    s.ctx.tooltip_state.phase = .visible;
    s.ctx.tooltip_state.owner = s.ctx.find_tag("session_0") orelse return error.NoSession;
    try s.t.script.push(.{ .motion = .{ .position = .{ .x = row.x + 40, .y = row.y + 8 } } });
    try s.frame();

    try T.expect(s.shown("subagent_card"));
    try T.expectEqual(null, s.ctx.tooltip_request);
    try T.expectEqual(.idle, s.ctx.tooltip_state.phase);
}

const FakeHost = @import("../../services/link_test.zig").FakeHost;
const settle_open = @import("../../services/link_test.zig").settle_open;
const find_async_id = @import("../../services/link_test.zig").find_async_id;
const read_ready = @import("../../services/link_test.zig").read_ready;
const add_project_group = @import("sidebar.zig").add_project_group;

fn subscribe_reply(
    comptime id: u32,
    comptime session: []const u8,
    comptime subagents: []const u8,
) []const u8 {
    return reply(id, "{\"last_seq\":1,\"snapshot\":{\"snapshot_seq\":1,\"session\":" ++
        "{\"id\":\"" ++ session ++ "\",\"status\":\"idle\",\"last_seq\":1}," ++
        "\"subagents\":[" ++ subagents ++ "]}}");
}

/// Two project groups on a fake host that serves subscribe: A with `s_a`, and B with a full
/// page of 5 sessions whose rosters were read with the page.
const Groups = struct {
    host: FakeHost,
    c: client.Client,
    peer: std.Io.net.Stream,
    w: std.Io.net.Stream.Writer,
    arena_state: std.heap.ArenaAllocator,

    fn init(g: *Groups, s: *Screen) !void {
        const io = T.io;
        g.host = try .init(io);
        errdefer g.host.deinit(io);
        g.c = try .init(gpa, io, .{ .name = "side-groups", .timeout_ms = 1000 });
        errdefer g.c.deinit();
        try g.c.connect(g.host.path());
        g.peer = try g.host.server.accept(io);
        g.w = g.peer.writer(io, &.{});
        g.arena_state = .init(gpa);
        g.c.served = .empty;
        g.c.served.insert(.@"session/subscribe");
        g.c.served.insert(.@"session/unsubscribe");
        s.app.set_project_root("/work/a");
        s.app.grammars.settle_project(s.app.project_root());
        try T.expectEqual(0, try add_project_group(&s.app, "/work/a"));
        try T.expectEqual(1, try add_project_group(&s.app, "/work/b"));
        try s.app.set_project_sessions(&.{.{ .id = "s_a", .status = .running }}, 0);
        try s.app.set_project_sessions(&.{
            .{ .id = "s_b", .status = .idle },
            .{ .id = "b_1", .status = .running },
            .{ .id = "b_2", .status = .running },
            .{ .id = "b_3", .status = .running },
            .{ .id = "b_4", .status = .running },
        }, 1);
        // The roster page of group B, as `install_group` appends it: each row has a live run.
        const owners = [_][]const u8{ "s_b", "b_1", "b_2", "b_3", "b_4" };
        const runs = [_][]const u8{ "bw_0", "bw_1", "bw_2", "bw_3", "bw_4" };
        for (owners, runs) |owner, run| {
            try s.app.side.background.append(owner, &.{
                .{ .session = run, .state = "running" },
            }, &.{});
        }
    }

    fn deinit(g: *Groups) void {
        g.arena_state.deinit();
        g.peer.close(T.io);
        g.c.deinit();
        g.host.deinit(T.io);
    }

    /// A sidebar click on the session row of `id`, and the frames that show it.
    fn open(g: *Groups, s: *Screen, id: []const u8, line: []const u8) !void {
        const arena = g.arena_state.allocator();
        const row = s.app.find_session(id) orelse return error.NoSession;
        var tag_buffer: [32]u8 = undefined;
        try s.click(try std.mem.print(&tag_buffer, "session_{d}", .{row}));
        try g.w.interface.writeAll(line);
        try link.perform(&s.app, &g.c, arena, .{ .root = "/work/a" });
        try settle_open(&s.app, &g.c, arena);
        try T.expectEqualStrings(id, s.app.current().?);
        try s.frame();
    }

    /// A `subagent.updated` event of `owner`'s run `run`.
    fn event(
        g: *Groups,
        s: *Screen,
        owner: []const u8,
        run: []const u8,
        seq: i64,
        state: []const u8,
    ) !void {
        const arena = g.arena_state.allocator();
        var data: std.json.ObjectMap = .empty;
        try data.put(arena, "session", .{ .string = run });
        try data.put(arena, "state", .{ .string = state });
        _ = try link.apply(&s.app, arena, .{ .event = .{
            .session = owner,
            .seq = seq,
            .type = .@"subagent.updated",
            .data = .{ .object = data },
        } });
    }
};

test "sidebar groups: a session of another group keeps the left owner's running rows" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s = try Screen.init();
    defer s.deinit();
    var g: Groups = undefined;
    try g.init(&s);
    defer g.deinit();
    try s.frame();
    const running = "{\"session\":\"w_1\",\"state\":\"running\"}," ++
        "{\"session\":\"w_2\",\"state\":\"running\"}";
    try g.open(&s, "s_a", comptime subscribe_reply(1, "s_a", running));
    const owner = s.app.find_session("s_a") orelse return error.NoSession;
    try T.expectEqual(2, planned_child_count(&s.app, owner));

    try g.open(&s, "s_b", comptime subscribe_reply(2, "s_b", ""));
    try T.expect(!s.app.is_current(owner));
    try T.expectEqual(2, s.app.listed_subagent_count(owner));
    try T.expectEqual(2, planned_child_count(&s.app, owner));
    const last = s.app.find_session("b_4") orelse return error.NoSession;
    try T.expectEqual(1, planned_child_count(&s.app, last));
}

test "sidebar groups: a subagent that ends while its owner is not open shows its end state" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s = try Screen.init();
    defer s.deinit();
    var g: Groups = undefined;
    try g.init(&s);
    defer g.deinit();
    try s.frame();
    const running = "{\"session\":\"w_1\",\"state\":\"running\"}," ++
        "{\"session\":\"w_2\",\"state\":\"running\"}," ++
        "{\"session\":\"w_3\",\"state\":\"running\"}";
    try g.open(&s, "s_a", comptime subscribe_reply(1, "s_a", running));
    try g.open(&s, "s_b", comptime subscribe_reply(2, "s_b", ""));

    const ends = [_]subagent_tabs.State{ .done, .failed, .cancelled };
    const runs = [_][]const u8{ "w_1", "w_2", "w_3" };
    for (ends, runs, 0..) |end, run, k| {
        try g.event(&s, "s_a", run, 2 + @as(i64, @intCast(k)), @tagName(end));
    }
    for (ends, runs) |end, run| {
        const state = s.app.side.background.find_state("s_a", run) orelse
            return error.NoSubagent;
        try T.expectEqual(end, state);
    }

    // The host's snapshot of the owner lists the end states.
    const ended = "{\"session\":\"w_1\",\"state\":\"done\"}," ++
        "{\"session\":\"w_2\",\"state\":\"failed\"}," ++
        "{\"session\":\"w_3\",\"state\":\"cancelled\"}";
    try g.open(&s, "s_a", comptime subscribe_reply(3, "s_a", ended));
    for (ends, runs) |end, run| {
        const found = s.app.subagents.find(run) orelse return error.NoSubagent;
        try T.expectEqual(end, s.app.subagents.states[@backingInt(found)]);
    }
}

test "sidebar groups: a stale list still ends a row that the open read from the roster cache" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var s = try Screen.init();
    defer s.deinit();
    var g: Groups = undefined;
    try g.init(&s);
    defer g.deinit();
    g.c.served.insert(.@"subagents/list");
    try s.frame();
    const arena = g.arena_state.allocator();
    // b_4 was never open: its row is from the page read, and bw_4 ended later with no event.
    try g.open(&s, "b_4", comptime subscribe_reply(1, "b_4", ""));
    const seeded = s.app.subagents.find("bw_4") orelse return error.NoSubagent;
    try T.expectEqual(.running, s.app.subagents.states[@backingInt(seeded)]);
    try link.perform(&s.app, &g.c, arena, .{ .root = "/work/a" });
    const list_id = find_async_id(&g.c, .subagents_list, "b_4") orelse return error.NoList;

    // An event of another owner comes before the list reply: the reply is stale.
    try g.event(&s, "s_b", "bw_0", 2, "running");
    try g.w.interface.print(
        "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"result\":{{\"subagents\":[" ++
            "{{\"session\":\"bw_4\",\"state\":\"done\"}}]}}}}\n",
        .{list_id},
    );
    for (0..64) |_| {
        if (!g.c.has_async_tag(.subagents_list, "b_4")) break;
        _ = try read_ready(&s.app, &g.c, arena, .{ .root = "/work/a" });
    } else return error.NoReply;
    const found = s.app.subagents.find("bw_4") orelse return error.NoSubagent;
    try T.expectEqual(.done, s.app.subagents.states[@backingInt(found)]);
}

test "sidebar tree: background workflow matches current depth and TreeLines" {
    var s = try Screen.init();
    defer s.deinit();
    const hierarchy = [_]client.wire.SubagentInfo{
        .{
            .session = "wf_0",
            .state = "running",
            .role = "workflow",
            .name = "deploy",
            .parent_id = "sup:root",
            .depth = 0,
            .started_ms = 1000,
        },
        .{
            .session = "sub_0",
            .state = "running",
            .role = "subagent",
            .parent_id = "wf_0",
            .depth = 1,
            .started_ms = 2000,
        },
        .{
            .session = "sub_1",
            .state = "running",
            .role = "subagent",
            .parent_id = "wf_0",
            .depth = 1,
            .started_ms = 2001,
        },
        .{
            .session = "sub_2",
            .state = "running",
            .role = "subagent",
            .parent_id = "wf_0",
            .depth = 1,
            .started_ms = 2002,
        },
        .{
            .session = "sub_3",
            .state = "running",
            .role = "subagent",
            .parent_id = "wf_0",
            .depth = 1,
            .started_ms = 2003,
        },
    };
    try s.app.set_sessions(&.{
        .{ .id = "root", .title = "Root", .status = .running },
        .{ .id = "other", .title = "Other", .status = .idle },
    });
    try s.app.set_current("root");
    try s.load_subagents(&hierarchy);

    const RowState = struct { depth: u8, tree: @import("sidebar.zig").TreeLines };
    var active_rows: [5]RowState = undefined;
    var active_n: usize = 0;
    for (s.app.side.lines()) |item| {
        if (item.line != .child) continue;
        if (item.line.child.owner != 0) continue;
        active_rows[active_n] = .{ .depth = item.line.child.depth, .tree = item.line.child.tree };
        active_n += 1;
    }
    try T.expectEqual(0, active_rows[0].depth);
    try T.expect(active_rows[0].tree.children);
    for (1..5) |k| {
        try T.expectEqual(1, active_rows[k].depth);
        try T.expect(!active_rows[k].tree.children);
        try T.expectEqual(k < 4, active_rows[k].tree.more);
    }

    // Switch to another session so "root" renders from background subagent storage.
    try s.app.side.background.append("root", &hierarchy, &.{});
    try s.app.set_current("other");
    try s.load_subagents(&.{});
    var bg_rows: [5]RowState = undefined;
    var bg_n: usize = 0;
    for (s.app.side.lines()) |item| {
        if (item.line != .child) continue;
        bg_rows[bg_n] = .{ .depth = item.line.child.depth, .tree = item.line.child.tree };
        bg_n += 1;
    }
    try T.expectEqual(active_n, bg_n);
    for (0..active_n) |k| {
        try T.expectEqual(active_rows[k].depth, bg_rows[k].depth);
        try T.expectEqual(active_rows[k].tree, bg_rows[k].tree);
    }
}

test "sidebar sort: attention bubbles need_you, running and unread; updated and manual order" {
    const sidebar_plan = @import("sidebar_plan.zig");
    const state_file = @import("../../state/state.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const refs = [_]sidebar_plan.SessionRef{
        .{ .path = "s_idle_new", .created = 5000, .status = .idle },
        .{ .path = "s_unread", .created = 2000, .status = .unread },
        .{ .path = "s_running", .created = 3000, .status = .running },
        .{ .path = "s_need_you", .created = 1000, .status = .running, .need_you = true },
        .{ .path = "s_idle_old", .created = 4000, .status = .idle },
    };
    const projects = [_]sidebar_plan.Project{.{
        .cwd = "/work/ymir",
        .dir = "/work/ymir",
        .sessions = &refs,
    }};
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);

    // .updated sorts newest created/updated first regardless of status.
    const by_updated = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .sort = .updated,
    });
    try T.expectEqualSlices(u32, &.{ 0, 4, 2, 1, 3 }, by_updated.projects[0].rows);

    // .attention bubbles need_you > running > unread > idle (tie-breaking by updated).
    const by_attention = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .sort = .attention,
    });
    try T.expectEqualSlices(u32, &.{ 3, 2, 1, 0, 4 }, by_attention.projects[0].rows);

    // .manual respects explicit saved manual order, then preserves original input order.
    const by_manual = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .sort = .manual,
        .manual_order = &.{ "s_idle_old", "s_unread" },
    });
    try T.expectEqualSlices(u32, &.{ 4, 1, 0, 2, 3 }, by_manual.projects[0].rows);
}

test "sidebar filter: all, running, waiting and unread filter sessions cleanly" {
    const sidebar_plan = @import("sidebar_plan.zig");
    const state_file = @import("../../state/state.zig");
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const refs = [_]sidebar_plan.SessionRef{
        .{ .path = "s_idle", .created = 5000, .status = .idle },
        .{ .path = "s_run", .created = 4000, .status = .running },
        .{ .path = "s_wait", .created = 3000, .status = .waiting },
        .{ .path = "s_unread", .created = 2000, .status = .unread },
        .{ .path = "s_need_child", .created = 1000, .status = .running, .need_you = true },
    };
    const projects = [_]sidebar_plan.Project{.{
        .cwd = "/work/ymir",
        .dir = "/work/ymir",
        .sessions = &refs,
    }};
    var state = state_file.defaults(.{});
    defer state.deinit(gpa);

    const all_plan = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .filter = .all,
    });
    try T.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, all_plan.projects[0].rows);

    const run_plan = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .filter = .running,
    });
    try T.expectEqualSlices(u32, &.{ 1, 4 }, run_plan.projects[0].rows);

    const wait_plan = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .filter = .waiting,
    });
    try T.expectEqualSlices(u32, &.{ 2, 4 }, wait_plan.projects[0].rows);

    const unread_plan = try sidebar_plan.plan(arena, &state, &projects, .{
        .launch_dir = "/work/ymir",
        .filter = .unread,
    });
    try T.expectEqualSlices(u32, &.{3}, unread_plan.projects[0].rows);

    // State JSON persistence round-trip for side_sort and side_filter.
    state.settings.side_sort = .attention;
    state.settings.side_filter = .waiting;
    const raw = try state_file.marshal(gpa, &state);
    defer gpa.free(raw);
    var parsed = try state_file.parse(gpa, raw, .{});
    defer parsed.deinit(gpa);
    try T.expectEqual(state_file.SidebarSort.attention, parsed.settings.side_sort);
    try T.expectEqual(state_file.SidebarFilter.waiting, parsed.settings.side_filter);
}

test "sidebar path index: O(1) normalized lookup resolves trailing slashes and worktrees" {
    const sidebar = @import("sidebar.zig");
    const sidebar_plan = @import("sidebar_plan.zig");

    var index: sidebar_plan.ProjectPathIndex = .empty;
    defer index.deinit(gpa);

    // Register main repo, nested worktree, and hundreds of extra worktrees.
    try index.put(gpa, "/work/ymir/", 0);
    try index.put(gpa, "/work/ymir/.ymir/local/worktrees/feat-auth//", 1);
    try index.put(gpa, "/work/other/.", 2);

    var buf: [128]u8 = undefined;
    for (3..400) |i| {
        const wt = try std.mem.print(&buf, "/work/ymir/.ymir/local/worktrees/wt-{d}/", .{i});
        try index.put(gpa, wt, @intCast(i));
    }

    // Exact matches normalize trailing slashes, duplicate slashes, and `/./`.
    try T.expectEqual(@as(?u32, 0), index.get_exact("/work/ymir"));
    try T.expectEqual(@as(?u32, 0), index.get_exact("/work/ymir///"));
    try T.expectEqual(@as(?u32, 1), index.get_exact("/work/ymir/.ymir/local/worktrees/feat-auth"));
    try T.expectEqual(@as(?u32, 2), index.get_exact("/work/other"));
    try T.expectEqual(@as(?u32, 350), index.get_exact("/work/ymir/.ymir/local/worktrees/wt-350"));

    // Subpath resolution picks the deepest matching worktree, not the parent project.
    try T.expectEqual(
        @as(?u32, 1),
        index.resolve("/work/ymir/.ymir/local/worktrees/feat-auth/ui/app/sidebar.zig"),
    );
    try T.expectEqual(
        @as(?u32, 399),
        index.resolve("/work/ymir/.ymir/local/worktrees/wt-399/src/main.zig"),
    );
    try T.expectEqual(@as(?u32, 0), index.resolve("/work/ymir/ui/app/sidebar.zig"));
    // Sibling prefix must never falsely match `/work/ymir`.
    try T.expectEqual(@as(?u32, null), index.resolve("/work/ymir-clone/src/main.zig"));

    // Verify `sidebar.add_project_group` + `resolve_project_for_path` use the O(1) index.
    var s = try Screen.init();
    defer s.deinit();
    try T.expectEqual(@as(u8, 0), try sidebar.add_project_group(&s.app, "/work/ymir"));
    try T.expectEqual(@as(u8, 0), try sidebar.add_project_group(&s.app, "/work/ymir/"));
    try T.expectEqual(
        @as(u8, 1),
        try sidebar.add_project_group(&s.app, "/work/ymir/.ymir/local/worktrees/wt-1"),
    );
    try T.expectEqual(
        @as(?u8, 0),
        sidebar.resolve_project_for_path(&s.app, "/work/ymir/src/a.zig"),
    );
    try T.expectEqual(
        @as(?u8, 1),
        sidebar.resolve_project_for_path(&s.app, "/work/ymir/.ymir/local/worktrees/wt-1/src/a.zig"),
    );
    try T.expectEqual(
        @as(?u8, null),
        sidebar.resolve_project_for_path(&s.app, "/work/ymir2/a.zig"),
    );
}

test "sidebar controls: 1-click view chips switch sort mode and status filter live" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{
            .id = "s_idle",
            .title = "Idle newest",
            .status = .idle,
            .last_active = "2026-11-22T09:59:00.000Z",
        },
        .{
            .id = "s_run",
            .title = "Running job",
            .status = .running,
            .last_active = "2026-11-22T09:30:00.000Z",
        },
        .{
            .id = "s_wait",
            .title = "Waiting prompt",
            .status = .interrupted,
            .last_active = "2026-11-22T09:00:00.000Z",
        },
        .{
            .id = "s_unread",
            .title = "Unread note",
            .status = .idle,
            .last_active = "2026-11-22T08:00:00.000Z",
        },
    });
    try s.app.set_current("s_idle");
    try sidebar.load_fixture(&s.app, .{
        .now = "2026-11-22T10:00:00.000Z",
        .projects = &.{.{ .name = "ymir", .branch = "main", .cwd = "/work/ymir" }},
        .rows = &.{
            .{ .id = "s_wait", .waiting_prompt = "Approve edit?" },
            .{ .id = "s_unread", .unread = true },
        },
    });
    try s.frame();

    // Hidden at default state.
    try T.expect(!s.shown("side_filter_row"));
    try T.expect(!s.shown("side_sort_row"));

    // Right-click Eye reveals the compact sort & filter strip without forcing active_only.
    try s.open_menu("side_active_only");
    try T.expect(s.shown("side_filter_row"));
    try T.expect(s.shown("side_sort_row"));
    try T.expect(!s.app.side.active_only);

    // 1-click Attention sort bubbles waiting -> running -> unread -> idle.
    try s.click("side_sort_attention");
    try T.expectEqual(sidebar.SidebarSort.attention, s.app.side.sort);
    var order: [4]u32 = undefined;
    var n: usize = 0;
    for (s.app.side.lines()) |item| {
        if (item.line != .session) continue;
        order[n] = item.line.session.index;
        n += 1;
    }
    try T.expectEqual(@as(usize, 4), n);
    try T.expectEqualSlices(u32, &.{ 2, 1, 3, 0 }, &order);

    // 1-click Waiting filter shows only the waiting session.
    try s.click("side_filter_waiting");
    try T.expectEqual(sidebar.SidebarFilter.waiting, s.app.side.filter);
    try T.expect(s.shown("session_2"));
    try T.expect(!s.shown("session_0"));
    try T.expect(!s.shown("session_1"));
    try T.expect(!s.shown("session_3"));

    // 1-click Unread filter shows only the unread session.
    try s.click("side_filter_unread");
    try T.expectEqual(sidebar.SidebarFilter.unread, s.app.side.filter);
    try T.expect(s.shown("session_3"));
    try T.expect(!s.shown("session_2"));

    // 1-click Running filter shows only the running session.
    try s.click("side_filter_running");
    try T.expectEqual(sidebar.SidebarFilter.running, s.app.side.filter);
    try T.expect(s.shown("session_1"));
    try T.expect(!s.shown("session_3"));

    // Close chip resets to default and hides the strip.
    try s.click("side_view_controls_close");
    try T.expectEqual(sidebar.SidebarSort.updated, s.app.side.sort);
    try T.expectEqual(sidebar.SidebarFilter.all, s.app.side.filter);
    try T.expect(!s.shown("side_filter_row"));
}

test "sidebar alt peek: holding Alt reveals inline branch and worktree badges on session rows" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "s_main", .title = "Core work", .status = .running },
        .{ .id = "s_wt", .title = "Auth refactor", .status = .idle },
        .{ .id = "s_wt_detached", .title = "Detached wt", .status = .idle },
        .{ .id = "s_plain", .title = "Scratchpad", .status = .idle },
    });
    try s.app.set_current("s_main");
    try sidebar.load_fixture(&s.app, .{
        .now = "2026-11-22T10:00:00.000Z",
        .projects = &.{
            .{ .name = "ymir", .branch = "main", .cwd = "/work/ymir" },
            .{
                .name = "wt-auth",
                .branch = "feat/auth",
                .cwd = "/work/ymir/.ymir/local/worktrees/wt-auth",
                .depth = 1,
            },
            .{
                .name = "wt-probe",
                .cwd = "/work/ymir/.ymir/local/worktrees/wt-probe",
                .depth = 1,
            },
            .{ .name = "notes", .cwd = "/work/notes" },
        },
        .rows = &.{
            .{ .id = "s_main", .project = 0 },
            .{ .id = "s_wt", .project = 1 },
            .{ .id = "s_wt_detached", .project = 2 },
            .{ .id = "s_plain", .project = 3 },
        },
    });
    try s.frame();

    // Without Alt held, inline branch badges stay hidden.
    try T.expect(!s.shown("session_branch_0"));
    try T.expect(!s.shown("session_branch_1"));
    try T.expect(!s.shown("session_branch_2"));
    try T.expect(!s.shown("session_branch_3"));

    // Hold Alt: inline branch/worktree badges appear on rows with metadata.
    try s.t.push(.{ .motion = .{
        .position = .{ .x = 40, .y = 120 },
        .mods = .{ .alt = true },
    } });
    try s.frame();
    try T.expect(s.shown("session_branch_0"));
    try T.expect(s.shown("session_branch_1"));
    try T.expect(s.shown("session_branch_2"));
    try T.expect(!s.shown("session_branch_3"));
    _ = try s.text_box("session_branch_0", "main");
    _ = try s.text_box("session_branch_1", "feat/auth");
    _ = try s.text_box("session_branch_2", "wt-probe");

    // Release Alt: badges disappear immediately.
    try s.t.push(.{ .motion = .{
        .position = .{ .x = 40, .y = 120 },
        .mods = .none,
    } });
    try s.frame();
    try T.expect(!s.shown("session_branch_0"));
    try T.expect(!s.shown("session_branch_1"));
    try T.expect(!s.shown("session_branch_2"));
}

test "sidebar subagent tree: nested child row draws ancestor continuation rail" {
    var s = try Screen.init();
    defer s.deinit();
    try dismiss_owner(&s);
    s.app.wall_ms = NOW_MS;
    try s.load_subagents(&.{
        .{
            .session = "sub_1",
            .role = "worker",
            .name = "Subagent 1",
            .state = "running",
        },
        .{
            .session = "child_rev_1",
            .role = "reviewer",
            .name = "Child Reviewer 1",
            .state = "running",
            .parent_id = "sub_1",
        },
        .{
            .session = "sub_2",
            .role = "worker",
            .name = "Subagent 2",
            .state = "running",
        },
    });

    const pyramid = try row_icon_box(&s, "session_0", .pyramid);
    const trunk = pyramid.x + pyramid.width / 2;
    const child_row = s.ctx.box_of(s.ctx.find_tag("child_0_1").?).?;
    const sub2_row = s.ctx.box_of(s.ctx.find_tag("child_0_2").?).?;
    var sess_buf: [8]titan.metrics.Rect = undefined;
    const sess_lines = try tree_lines(&s, "session_0", &sess_buf);
    const expected_width = sess_lines[0].width;
    var buffer: [16]titan.metrics.Rect = undefined;
    const lines = try tree_lines(&s, "child_0_1", &buffer);

    // Depth-0 continuation rail runs continuously across the depth-1 child row and its gap.
    const rail = try line_at(lines, trunk, child_row.y + child_row.height / 2);
    try T.expect(rail.width > 0);
    try T.expectApproxEqAbs(expected_width, rail.width, 0.01);
    try T.expectApproxEqAbs(trunk, rail.x + rail.width / 2, 0.01);
    try T.expectApproxEqAbs(child_row.y, rail.y, 0.01);
    try T.expectApproxEqAbs(sub2_row.y, rail.y + rail.height, 0.01);
}

test "sidebar pills: assoc and branch chips keep symmetric md insets at s1 and s2" {
    const sidebar = @import("sidebar.zig");
    for ([_]f32{ 1, 2 }) |density| {
        var s = try Screen.init();
        defer s.deinit();
        s.t.frame_metrics = titan.Metrics.pixels(.{ .width = 1400, .height = 900 }, 1)
            .with_density(density);
        s.app.panels.sidebar_w = 340;
        try s.app.set_sessions(&.{
            .{
                .id = "s_assoc",
                .title = "fix{issue=\"#19\"} fix{pr=\"#45\"} #200 PR #99",
                .status = .running,
            },
        });
        try s.app.set_current("s_assoc");
        try sidebar.load_fixture(&s.app, .{
            .now = "2026-11-22T10:00:00.000Z",
            .projects = &.{
                .{ .name = "ymir", .branch = "feat/ui", .cwd = "/work/ymir" },
            },
            .rows = &.{
                .{ .id = "s_assoc", .project = 0 },
            },
        });
        try s.load_subagents(&.{
            .{
                .session = "child_a",
                .role = "worker",
                .name = "Child worker",
                .task = "fix #19 #45",
                .state = "running",
            },
        });
        const expected_inset: f32 = @floatFromInt(s.t.frame_metrics.space(.md));
        // At rest: session_assoc_0 and child_assoc_0_0 show with symmetric md insets.
        for ([_]struct { tag: []const u8, text: []const u8 }{
            .{ .tag = "session_assoc_0", .text = "#19 +3" },
            .{ .tag = "child_assoc_0_0", .text = "#19 +1" },
        }) |case| {
            const pill_id = s.ctx.find_tag(case.tag) orelse return error.TagNotFound;
            const pill = s.ctx.box_of(pill_id) orelse return error.BoxNotFound;
            const label = try s.text_box(case.tag, case.text);
            const left = label.x - pill.x;
            const right = (pill.x + pill.width) - (label.x + label.width);
            try T.expectApproxEqAbs(expected_inset, left, 1.0 / density);
            try T.expectApproxEqAbs(expected_inset, right, 1.0 / density);
            try T.expectApproxEqAbs(left, right, 1.0 / density);
        }

        // With Alt held: session_branch_0 also keeps symmetric md + border insets.
        try s.t.push(.{ .motion = .{
            .position = .{ .x = 40, .y = 120 },
            .mods = .{ .alt = true },
        } });
        try s.frame();
        const branch_id = s.ctx.find_tag("session_branch_0") orelse return error.TagNotFound;
        const branch_pill = s.ctx.box_of(branch_id) orelse return error.BoxNotFound;
        const branch_label = try s.text_box("session_branch_0", "feat/ui");
        const b_left = branch_label.x - branch_pill.x;
        const b_right = (branch_pill.x + branch_pill.width) - (branch_label.x + branch_label.width);
        try T.expectApproxEqAbs(expected_inset, b_left, 1.0 / density);
        try T.expectApproxEqAbs(expected_inset, b_right, 1.0 / density);
        try T.expectApproxEqAbs(b_left, b_right, 1.0 / density);
    }
}

fn row_title_color(ctx: *const titan.Context, title: []const u8) ?titan.command.ColorToken {
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text or cmd.data == .none) continue;
        const span = cmd.kind.text.text;
        const text = ctx.text.items[span.start..][0..span.len];
        if (std.mem.eql(u8, text, title)) return ctx.data.items[@backingInt(cmd.data)].color;
    }
    return null;
}

test "sidebar cache: focus toggle updates selected row cursor title color without pointer events" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "s0", .title = "Alpha Session", .status = .idle },
        .{ .id = "s1", .title = "Beta Session", .status = .idle },
    });
    try s.app.set_current("s0");
    s.app.selected = 1;
    s.app.focus = .composer;

    // Warm L3 cache on two frames with composer focused.
    try s.frame();
    try s.frame();
    try T.expectEqual(
        @as(?titan.command.ColorToken, .text),
        row_title_color(s.ctx, "Beta Session"),
    );

    // Move keyboard focus to sidebar programmatically (no pointer event on Beta Session).
    s.app.focus = .sidebar;
    try s.frame();
    try T.expectEqual(
        @as(?titan.command.ColorToken, .strong),
        row_title_color(s.ctx, "Beta Session"),
    );
    // Warm focused state in L3, then return focus to composer.
    try s.frame();
    s.app.focus = .composer;
    try s.frame();
    try T.expectEqual(
        @as(?titan.command.ColorToken, .text),
        row_title_color(s.ctx, "Beta Session"),
    );
}
test "sidebar: fold stays keyed by session ID across reorder and forest cache hashes inputs" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "s_1", .title = "Session 1", .status = .idle },
        .{ .id = "s_2", .title = "Session 2", .status = .idle },
    });
    try s.app.set_current("s_2");
    sidebar.toggle_collapsed(&s.app, "s_1");
    try T.expect(s.app.side.is_collapsed_id("s_1"));
    try T.expect(!s.app.side.is_collapsed_id("s_2"));

    // Adding a new session shifts indices (s_1 moves from 0 -> 1, s_2 from 1 -> 2).
    try s.app.add_session("s_new");
    try T.expect(s.app.side.is_collapsed_id("s_1"));
    try T.expect(!s.app.side.is_collapsed_id("s_2"));
    try T.expect(!s.app.side.is_collapsed_id("s_new"));

    // Forest cache must not return stale nesting for another session with the same count.
    var cache: sidebar.SubagentForestCache = .{};
    defer cache.deinit(gpa);
    const nested = [_]sidebar.NestInput{
        .{ .id = "yw_parent", .running = true },
        .{ .id = "yw_child", .spawn_parent = "yw_parent", .running = true },
    };
    const flat = [_]sidebar.NestInput{
        .{ .id = "yw_other_a", .running = true },
        .{ .id = "yw_other_b", .running = true },
    };
    const tops = [_]u32{ 0, 1 };
    const r1 = try sidebar.nest_reviews(&cache, gpa, gpa, &nested, &tops, &.{}, null);
    try T.expectEqual(@as(usize, 2), r1.len);
    try T.expectEqual(@as(u8, 1), r1[1].depth);
    const r2 = try sidebar.nest_reviews(&cache, gpa, gpa, &flat, &tops, &.{}, null);
    try T.expectEqual(@as(usize, 2), r2.len);
    try T.expectEqual(@as(u8, 0), r2[1].depth);
}

test "sidebar: small wheel steps move the rows by pixels, to an end flush with the list" {
    var s = try Screen.init();
    defer s.deinit();
    s.t.deinit();
    s.t = .init(gpa, .pixels(.{ .width = 1400, .height = 420 }, 1));
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    var rows: [24]client.wire.SubagentInfo = undefined;
    var ids: [rows.len][16]u8 = undefined;
    for (&rows, &ids, 0..) |*row, *bytes, i| {
        row.* = .{ .session = try std.mem.print(bytes, "w_{d}", .{i}), .state = "running" };
    }
    _ = s.app.load_subagents(&rows);
    try s.frame();
    const list = s.ctx.box_of(s.ctx.find_tag("sessions") orelse return error.NoList).?;
    const Row = struct {
        fn y(screen: *Screen) !f32 {
            const id = screen.ctx.find_tag("session_0") orelse return error.NoRow;
            return (screen.ctx.box_of(id) orelse return error.NoRow).y;
        }
    };
    const start = try Row.y(&s);
    const step = 0.125 * s.ctx.metrics.line;
    var moved: f32 = 0;
    for ([_]f32{ 1, 1, 1, 1, 1, -1, -1, 1, -1 }) |direction| {
        try s.t.push(.{ .wheel = .{
            .position = list.center(),
            .delta = .{ .x = 0, .y = 0.125 * direction },
        } });
        try s.frame();
        moved += step * direction;
        try T.expectApproxEqAbs(moved, start - try Row.y(&s), 1);
    }

    // At the end the first line can be cut, and the tree lines stay inside the list.
    try s.t.push(.{ .wheel = .{ .position = list.center(), .delta = .{ .x = 0, .y = 60 } } });
    try s.frame();
    const end_row = s.app.side.first;
    const end_px = s.app.side.first_px;
    try T.expect(end_row > 0 and end_px > 0);
    try s.t.push(.{ .wheel = .{ .position = list.center(), .delta = .{ .x = 0, .y = 1 } } });
    try s.frame();
    try T.expectEqual(end_row, s.app.side.first);
    try T.expectApproxEqAbs(end_px, s.app.side.first_px, 0.01);
}
test "sidebar: a live update above or below the view leaves the rows in view where they are" {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var s = try Screen.init();
    defer s.deinit();
    s.t.deinit();
    s.t = .init(gpa, .pixels(.{ .width = 1400, .height = 420 }, 1));
    const rows = try arena.alloc(client.wire.SessionSummary, 200);
    for (rows, 0..) |*row, i| row.* = .{
        .id = try arena.print("s_{d}", .{i}),
        .title = "Row",
        .status = .idle,
        .last_active = try arena.print("2026-11-20T{d:0>2}:{d:0>2}:00.000Z", .{
            (1000 - i) / 60, (1000 - i) % 60,
        }),
    };
    try s.app.refresh_sessions(rows, 0, null);
    s.app.side.projects[0].shown = @intCast(rows.len);
    try s.frame();
    const list = s.ctx.box_of(s.ctx.find_tag("sessions") orelse return error.NoList).?;
    try s.t.push(.{ .wheel = .{ .position = list.center(), .delta = .{ .x = 0, .y = 60.4 } } });
    try s.frame();
    const View = struct {
        id: []const u8,
        px: f32,

        /// The first session in view, and its pixels above the list.
        fn of(screen: *const Screen, memory: std.mem.Allocator) !@This() {
            const side = &screen.app.side;
            const line = side.lines()[side.first].line;
            if (line != .session) return error.NoSession;
            const id = screen.app.session_id(line.session.index);
            return .{ .id = try memory.dupe(u8, id), .px = side.first_px };
        }
    };
    var view: View = try .of(&s, arena);
    try T.expect(s.app.side.first > 20 and view.px > 0);

    const Change = enum { below_to_top, above_to_top, new, removed, selected_to_top };
    for (std.enums.values(Change)) |change| {
        var next: std.ArrayList(client.wire.SessionSummary) = .empty;
        const moved: ?[]const u8 = switch (change) {
            .below_to_top => "s_150",
            .above_to_top => "s_5",
            .selected_to_top => "s_120",
            .new, .removed => null,
        };
        if (change == .selected_to_top) {
            s.app.selected = s.app.find_session("s_120").?;
            try s.frame();
            try s.t.push(.{ .wheel = .{
                .position = list.center(),
                .delta = .{ .x = 0, .y = -40 },
            } });
            try s.frame();
            view = try .of(&s, arena);
        }
        if (change == .new) try next.append(arena, .{
            .id = "s_new",
            .status = .running,
            .last_active = "2026-11-21T00:00:00.000Z",
        });
        for (rows) |row| {
            if (moved) |id| if (std.mem.eql(u8, row.id, id)) {
                var newest = row;
                newest.last_active = "2026-11-22T00:00:00.000Z";
                try next.insert(arena, 0, newest);
                continue;
            };
            if (change == .removed and std.mem.eql(u8, row.id, "s_3")) continue;
            try next.append(arena, row);
        }
        try s.app.refresh_sessions(next.items, 0, null);
        try s.frame();
        const after: View = try .of(&s, arena);
        try T.expectEqualStrings(view.id, after.id);
        try T.expectApproxEqAbs(view.px, after.px, 1);
    }
    // The first row in view becomes the newest session: the next row keeps its place.
    const first = s.app.side.first;
    const second = s.app.session_id(s.app.side.lines()[first + 1].line.session.index);
    const second_id = try arena.dupe(u8, second);
    const first_px = s.app.side.first_px;
    var next: std.ArrayList(client.wire.SessionSummary) = .empty;
    for (rows) |row| {
        if (std.mem.eql(u8, row.id, view.id)) {
            var newest = row;
            newest.last_active = "2026-11-23T00:00:00.000Z";
            try next.insert(arena, 0, newest);
        } else try next.append(arena, row);
    }
    try s.app.refresh_sessions(next.items, 0, null);
    try s.frame();
    const at = s.app.side.first;
    try T.expectEqualStrings(
        second_id,
        s.app.session_id(s.app.side.lines()[at + 1].line.session.index),
    );
    try T.expectApproxEqAbs(first_px, s.app.side.first_px, 1);
}
test "sidebar: pins that did not load have a line that asks for them again" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.refresh_sessions(&.{.{ .id = "s_1", .title = "Row", .status = .idle }}, 0, null);
    try s.frame();
    try T.expect(s.ctx.find_tag("retry_pins") == null);
    s.app.side.projects[0].paging.pins = .{ .state = .failed };
    try s.frame();
    try s.t.click_tag(s.ctx, "retry_pins");
    try s.frame();
    try T.expectEqual(.ready, s.app.side.projects[0].paging.pins.state);
    try s.frame();
    try T.expect(s.ctx.find_tag("retry_pins") == null);
}

test "held mail: the row tooltip names the waiting mail beside the status of the session" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{
        .{ .id = "root", .title = "Root", .status = .idle },
        .{ .id = "busy", .title = "Busy", .status = .running, .held_mail = 2 },
    });
    try s.app.set_current("root");
    try s.frame();
    try s.t.move_to(s.ctx, "session_1");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    const tip = s.ctx.tooltip_request orelse return error.MissingTooltip;
    const text = s.ctx.event_text(tip.text);
    try T.expect(std.mem.endsWith(u8, text, "\n2 messages wait"));
    try T.expect(text.len > "\n2 messages wait".len);
}

test "sidebar hierarchy: active subagent gets full selection while parent keeps subtle tint" {
    var s = try Screen.init();
    defer s.deinit();
    try s.owner();
    try s.app.set_sessions(&.{
        .{ .id = "root", .title = "Root session", .status = .idle },
        .{ .id = "other", .title = "Other session", .status = .idle },
    });
    try s.app.set_current("root");
    try s.frame();
    // Move pointer off all rows so hover fill does not mask row backgrounds.
    try s.t.push(.{ .motion = .{ .position = .{ .x = 700, .y = 650 } } });
    try s.frame();

    const sel_rgba = s.ctx.options.theme.rgba(.selection);
    try T.expect(try s.selected("session_0"));
    try T.expectEqual(sel_rgba, (try s.row_fill("session_0")).?);
    try T.expect(!(try s.selected("child_0_0")));
    try T.expectEqual(null, try s.row_fill("child_0_0"));
    try T.expectEqual(null, try s.row_fill("session_1"));

    // Activating a subagent gives it the full selection fill while the parent keeps a subtle tint.
    try s.click("child_0_0");
    try s.t.push(.{ .motion = .{ .position = .{ .x = 700, .y = 650 } } });
    try s.frame();
    try T.expect(s.app.active_subagent_tab() != null);
    try T.expect(try s.selected("child_0_0"));
    try T.expectEqual(sel_rgba, (try s.row_fill("child_0_0")).?);
    try T.expect(!(try s.selected("session_0")));
    const parent_tint = (try s.row_fill("session_0")) orelse return error.MissingParentTint;
    const expected_tint = titan.themes.mix(
        s.ctx.options.theme.rgba(.surface),
        sel_rgba,
        40,
    );
    try T.expectEqual(expected_tint, parent_tint);
    try T.expect(!std.meta.eql(sel_rgba, parent_tint));
    try T.expectEqual(null, try s.row_fill("session_1"));

    // Clicking the parent session returns to the main session with full selection fill.
    try s.click("session_0");
    try s.t.push(.{ .motion = .{ .position = .{ .x = 700, .y = 650 } } });
    try s.frame();
    try T.expectEqual(null, s.app.active_subagent_tab());
    try T.expect(try s.selected("session_0"));
    try T.expectEqual(sel_rgba, (try s.row_fill("session_0")).?);
    try T.expect(!(try s.selected("child_0_0")));
    try T.expectEqual(null, try s.row_fill("child_0_0"));
}

test "sidebar tooltips: project row shows title only when truncated and keeps clipped metadata" {
    var s = try Screen.init();
    defer s.deinit();
    const long_name = "extremely-long-project-name-that-exceeds-sidebar-width";
    const long_branch = "feature/very-long-branch-name-that-clips-in-sidebar";
    const p_branch = try add_project_group(&s.app, "/work/app");
    const p_long = try add_project_group(&s.app, "/work/" ++ long_name);
    const p_short = try add_project_group(&s.app, "/work/ok");
    s.app.side.projects[p_branch].branch.set(long_branch);
    try s.app.set_project_sessions(&.{.{ .id = "s_b", .title = "B", .status = .idle }}, p_branch);
    try s.app.set_project_sessions(&.{.{ .id = "s_l", .title = "L", .status = .idle }}, p_long);
    try s.app.set_project_sessions(&.{.{ .id = "s_s", .title = "S", .status = .idle }}, p_short);
    try s.frame();

    // Short project name with no clipped metadata: no redundant tooltip.
    try s.t.move_to(s.ctx, "project_2");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    try T.expectEqual(null, s.ctx.tooltip_request);

    // Short project name that fits + clipped branch: tooltip shows branch without repeating name.
    try s.t.move_to(s.ctx, "project_0");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    const branch_tip = s.ctx.tooltip_request orelse return error.MissingTooltip;
    const branch_text = s.ctx.event_text(branch_tip.text);
    try T.expectEqualStrings(long_branch, branch_text);

    // Truncated project title: tooltip shows the full project name.
    try s.t.move_to(s.ctx, "project_1");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    const long_tip = s.ctx.tooltip_request orelse return error.MissingTooltip;
    try T.expectEqualStrings(long_name, s.ctx.event_text(long_tip.text));
}

test "sidebar tooltips: session row shows title only when truncated and keeps status reason" {
    var s = try Screen.init();
    defer s.deinit();
    const long_title =
        "A very long session title that definitely exceeds the available sidebar width";
    try s.app.set_sessions(&.{
        .{ .id = "s_short", .title = "Short", .status = .idle },
        .{ .id = "s_status", .title = "Brief", .status = .running },
        .{ .id = "s_long", .title = long_title, .status = .idle },
    });
    try s.app.set_current("s_short");
    try s.frame();

    // Short idle session title fits cleanly: no redundant tooltip.
    try s.t.move_to(s.ctx, "session_0");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    try T.expectEqual(null, s.ctx.tooltip_request);

    // Short waiting session title fits cleanly: tooltip keeps status metadata without title.
    try s.t.move_to(s.ctx, "session_1");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    const status_tip = s.ctx.tooltip_request orelse return error.MissingTooltip;
    const status_text = s.ctx.event_text(status_tip.text);
    try T.expect(status_text.len > 0);
    try T.expect(std.mem.indexOf(u8, status_text, "Brief") == null);

    // Truncated session title: tooltip shows the full title.
    try s.t.move_to(s.ctx, "session_2");
    try s.frame();
    s.t.clock_ms += 600;
    try s.frame();
    const long_tip = s.ctx.tooltip_request orelse return error.MissingTooltip;
    try T.expectEqualStrings(long_title, s.ctx.event_text(long_tip.text));
}

test "sidebar header: the fold chevron leads and a pinned project shows its mark until hover" {
    var s = try Screen.init();
    defer s.deinit();
    try s.app.set_sessions(&.{.{ .id = "root", .title = "Root", .status = .idle }});
    try s.app.set_current("root");
    try s.frame();
    var icons: [4]titan.command.Icon = undefined;
    try T.expectEqualSlices(
        titan.command.Icon,
        &.{.oct_chevron_down},
        try header_icons(&s, "project_0", &icons),
    );
    try s.open_menu("project_0");
    try s.click("project_pin");
    try s.t.push(.{ .motion = .{ .position = .{ .x = 900, .y = 500 } } });
    try s.frame();
    try T.expect(!s.shown("project_pin"));
    try T.expectEqualSlices(
        titan.command.Icon,
        &.{ .oct_chevron_down, .oct_pin },
        try header_icons(&s, "project_0", &icons),
    );
    try s.t.move_to(s.ctx, "project_0");
    try s.frame();
    // The Unpin button takes the place of the mark: one pin, not two.
    try T.expect(s.shown("project_pin"));
    try T.expectEqualSlices(
        titan.command.Icon,
        &.{ .oct_chevron_down, .oct_pin, .oct_gear, .square_pen },
        try header_icons(&s, "project_0", &icons),
    );
}

test "sidebar workbench v2: project profile lock, gear settings, pinned collapse, update popover" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    s.app.panels.sidebar_w = 340;
    try s.app.set_sessions(&.{
        .{ .id = "s_1", .title = "Fix #42 parser", .status = .running },
        .{ .id = "s_2", .title = "Failed build", .status = .idle },
    });
    s.app.sessions.items[1].failed = true;
    s.app.sessions.items[1].set_fail_msg("Build exit 1");
    try s.app.set_current("s_1");
    try s.app.ui_state.pinned_sessions.append(s.app.gpa, try s.app.gpa.dupe(u8, "s_1"));
    s.app.side.projects[0].set_profile("prod-vault", true);
    s.app.side.set_session_meta("s_1", "Neon", 42, 7);
    s.app.side.update.set(
        .available,
        "v0.9.4",
        "2h ago",
        "Calm Rail sidebar polish.\nHeader popover and Home Hub.",
    );
    try s.frame();

    // Verify symmetric 6px scroll padding on Needs attention & Pinned, project lock, and update badge.
    try T.expect(s.shown("needs_attention_strip"));
    try T.expect(s.shown("waiting_on_you"));
    try T.expect(s.shown("pinned"));
    try T.expect(s.shown("pinned_count"));
    try T.expect(s.shown("project_lock_0"));
    try T.expect(s.shown("side_update_btn"));
    // Verify compact 18px ⌘K pill sits cleanly inside side_search.
    const srch = s.ctx.box_of(s.ctx.find_tag("side_search").?).?;
    const kbd = s.ctx.box_of(s.ctx.find_tag("side_kbd").?).?;
    try T.expectApproxEqAbs(@as(f32, 18), kbd.height, 1.0);
    try T.expect(kbd.x >= srch.x and kbd.x + kbd.width <= srch.x + srch.width);
    try T.expect(kbd.y > srch.y and kbd.y + kbd.height < srch.y + srch.height);
    const sb = s.ctx.box_of(s.ctx.find_tag("sidebar").?).?;
    const na = s.ctx.box_of(s.ctx.find_tag("needs_attention_strip").?).?;
    try T.expectApproxEqAbs(@as(f32, 6), na.x - sb.x, 1.0);
    try T.expectApproxEqAbs(@as(f32, 6), (sb.x + sb.width) - (na.x + na.width), 1.0);
    const pn = s.ctx.box_of(s.ctx.find_tag("pinned").?).?;
    try T.expectApproxEqAbs(@as(f32, 6), pn.x - sb.x, 1.0);
    try T.expect(std.mem.find(u8, s.t.recorded(), "Neon") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "+42") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "-7") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "⌘1") != null);

    // Project Gear sets requested_project_settings and opens Settings.
    try s.t.move_to(s.ctx, "project_0");
    try s.frame();
    try T.expect(s.shown("project_settings"));
    try s.click("project_settings");
    try T.expectEqual(@as(?u8, 0), s.app.side.take_project_settings_request());
    try T.expect(s.app.settings_window.shown);
    s.app.toggle_settings_window(s.ctx);
    try s.frame();

    // Collapsing Pinned hides pinned session rows while keeping the header.
    try s.click("pinned");
    try T.expect(s.app.side.pinned_collapsed);
    try s.click("pinned");
    try T.expect(!s.app.side.pinned_collapsed);

    // Clicking the update badge opens the Update Popover; changelog and install actions set flags.
    try s.click("side_update_btn");
    try T.expect(s.shown("side_update_popover"));
    try T.expect(std.mem.find(u8, s.t.recorded(), "Update ready to download") != null);
    try s.click("side_update_changelog");
    try T.expect(s.app.side.update.take_changelog_request());
    try s.click("side_update_install");
    try T.expect(s.app.side.update.take_install_request());
    try T.expect(!s.shown("side_update_popover"));
    try T.expectEqual(titan.Id.none, s.app.side.update.overlay_id);

    // Opening a modal dialog closes the update popover so it never floats above modals.
    s.app.side.update.set(.available, "v0.9.4", "2h ago", "Notes");
    try s.frame();
    try s.click("side_update_btn");
    try T.expect(s.shown("side_update_popover"));
    s.app.quit_dialog.open = true;
    try s.frame();
    try T.expect(!s.app.side.update.popover_open);
    try T.expectEqual(titan.Id.none, s.app.side.update.overlay_id);
    try T.expect(!s.shown("side_update_popover"));
    s.app.quit_dialog.open = false;
    try s.frame();

    // Active+unread eye filter keeps both running and unread idle sessions.
    s.app.sessions.items[1].failed = false;
    s.app.sessions.items[1].unread = true;
    s.app.side.active_only = true;
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "Failed build") != null);
    s.app.side.active_only = false;
    try s.frame();
    // Hiding the sidebar while update popover is open closes it cleanly without spinning.
    try s.click("side_update_btn");
    try T.expect(s.shown("side_update_popover"));
    s.app.panels.toggle(.left);
    try s.frame();
    try T.expect(!s.app.side.update.popover_open);
    try T.expect(!s.shown("side_update_popover"));
    s.app.panels.toggle(.left);
    try s.frame();

    // Dismiss hides update button completely.
    try s.click("side_update_btn");
    try T.expect(s.shown("side_update_popover"));
    try s.click("side_update_dismiss");
    try T.expect(!s.shown("side_update_btn"));
    try T.expect(!s.shown("side_update_popover"));
    _ = sidebar;
}

test "sidebar workbench v2: loose No Project rows keep age detail instead of permanent Cmd+N" {
    const sidebar = @import("sidebar.zig");
    var s = try Screen.init();
    defer s.deinit();
    s.app.panels.sidebar_w = 320;
    try s.app.set_sessions(&.{
        .{ .id = "s_proj", .title = "Main work", .status = .idle },
        .{ .id = "s_loose", .title = "Quick note", .status = .idle },
    });
    try s.app.set_current("s_proj");
    try sidebar.load_fixture(&s.app, .{
        .now = "2026-11-22T10:00:00.000Z",
        .projects = &.{
            .{ .name = "ymir", .cwd = "/work/ymir" },
            .{ .name = "scratch", .cwd = "/tmp/scratch", .loose = true },
        },
        .rows = &.{
            .{ .id = "s_proj", .project = 0 },
            .{ .id = "s_loose", .project = 1 },
        },
    });
    s.app.sessions.items[0].active_s = s.app.side.now_s - 120;
    s.app.sessions.items[1].active_s = s.app.side.now_s - 300;
    try s.frame();

    // Unpinned loose row must NOT permanently display ⌘2 when Cmd is not held; it keeps its age.
    try T.expect(std.mem.find(u8, s.t.recorded(), "⌘1") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "⌘2") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "5m") != null);

    // Pinning s_proj shows permanent ⌘1 on the pinned row only, not ⌘2 on the loose row.
    try s.app.ui_state.pinned_sessions.append(s.app.gpa, try s.app.gpa.dupe(u8, "s_proj"));
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "⌘1") != null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "⌘2") == null);
    try T.expect(std.mem.find(u8, s.t.recorded(), "5m") != null);

    // Holding Cmd reveals jump hints on unpinned rows too.
    s.app.side.cmd_held = true;
    try s.frame();
    try T.expect(std.mem.find(u8, s.t.recorded(), "⌘2") != null);
}

test "sidebar workbench v2: large diffs and 2x scale preserve title room without row overflow" {
    const sidebar = @import("sidebar.zig");
    for ([_]struct { scale: f32, width: f32 }{
        .{ .scale = 1, .width = 220 },
        .{ .scale = 2, .width = 240 },
    }) |case| {
        var app: App = .init(gpa);
        defer app.deinit();
        app.panels.sidebar_w = case.width;
        try app.set_sessions(&.{
            .{ .id = "s_big", .title = "Important session title", .status = .running },
        });
        try app.set_current("s_big");
        try sidebar.load_fixture(&app, .{
            .now = "2026-11-22T10:00:00.000Z",
            .projects = &.{
                .{ .name = "ymir-workbench", .cwd = "/work/ymir" },
            },
            .rows = &.{
                .{ .id = "s_big", .project = 0 },
            },
        });
        app.sessions.items[0].active_s = app.side.now_s - 60;
        try app.ui_state.pinned_sessions.append(app.gpa, try app.gpa.dupe(u8, "s_big"));
        app.side.set_session_meta("s_big", "Neon-High", 999999, 888888);

        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, case.scale));
        defer t.deinit();
        _ = try t.settle(ctx, &app);

        const row_id = ctx.find_tag("session_0") orelse return error.MissingRow;
        const row_box = ctx.box_of(row_id) orelse return error.MissingRowBox;
        var saw_title = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.z != 0) continue;
            if (!row_box.contains(cmd.box.center())) continue;
            try T.expect(cmd.box.x + cmd.box.width <= row_box.x + row_box.width + 1);
            if (cmd.kind == .text) {
                const txt = ctx.event_text(cmd.kind.text.text);
                if (std.mem.startsWith(u8, txt, "Imp")) saw_title = true;
            }
        }
        try T.expect(saw_title);
    }
}

/// The icons in the row `tag`, in draw order.
fn header_icons(
    s: *Screen,
    tag: []const u8,
    buffer: *[4]titan.command.Icon,
) ![]const titan.command.Icon {
    const id = s.ctx.find_tag(tag) orelse return error.TagNotFound;
    const row = s.ctx.box_of(id) orelse return error.TagNotFound;
    var count: usize = 0;
    for (s.ctx.commands.items) |c| {
        if (c.kind != .text or c.data == .none) continue;
        const icon = s.ctx.data.items[@backingInt(c.data)].icon;
        if (icon == .none or !row.contains(c.box.center())) continue;
        if (count == buffer.len) return error.TooManyIcons;
        buffer[count] = icon;
        count += 1;
    }
    return buffer[0..count];
}
