//! Header controls: mode descriptions/highlight/gate chip, menu_place, project/worker menus.

const std = @import("std");
const ymui = @import("ymui");
const wire = @import("ymir_client").wire;
const app_file = @import("app.zig");
const App = app_file.App;
const Intent = app_file.Intent;
const status_file = @import("status.zig");
const crumb_menu = @import("crumb_menu.zig");

const testing = std.testing;
const gpa = testing.allocator;

// reference: src/gui/app_header.odin:73
test "header: mode_description returns ymir vs Claude Code descriptions" {
    try testing.expectEqualStrings(
        "No questions. Hard locks still apply.",
        status_file.mode_description(.full, false),
    );
    try testing.expectEqualStrings(
        "Claude Code bypasses prompts; no ymir hard-lock gate",
        status_file.mode_description(.full, true),
    );
    try testing.expectEqualStrings(
        "Claude Code Plan mode; no implementation",
        status_file.mode_description(.read_only, true),
    );
}

// reference: src/gui/app_header.odin:787
test "header: mode_highlight times Full access and mode_chip reflects gate state" {
    var h: status_file.ModeHighlight = .{};
    try testing.expect(!status_file.mode_highlight(&h, .auto, true, 10, 1000));
    try testing.expect(status_file.mode_highlight(&h, .full, true, 10, 1000));
    try testing.expect(status_file.mode_highlight(&h, .full, true, 10, 10_999));
    try testing.expect(!status_file.mode_highlight(&h, .full, true, 10, 11_000));
    // quiet=false keeps highlight on past the timer.
    try testing.expect(status_file.mode_highlight(&h, .full, false, 10, 50_000));
    // Leaving Full and re-entering restarts the timer.
    try testing.expect(!status_file.mode_highlight(&h, .auto, true, 10, 51_000));
    try testing.expect(status_file.mode_highlight(&h, .full, true, 10, 52_000));

    var st: status_file.Status = .{};
    var buf: [64]u8 = undefined;
    st.gate_state = .no_gate;
    const no_gate = st.mode_chip(&buf, false);
    try testing.expectEqualStrings("⚠ no security gate", no_gate.text);
    try testing.expectEqual(ymui.command.ColorToken.danger, no_gate.color);

    st.gate_state = .unverified;
    const unv = st.mode_chip(&buf, false);
    try testing.expectEqualStrings("gate unverified", unv.text);
    try testing.expectEqual(ymui.command.ColorToken.faint_text, unv.color);

    st.gate_state = .pending;
    st.pending_mode = .full;
    const pend = st.mode_chip(&buf, false);
    try testing.expectEqualStrings("Full access …", pend.text);
    try testing.expectEqual(ymui.command.ColorToken.faint_text, pend.color);

    st.gate_state = .ok;
    st.current[status_file.MODE_SETTING] = @backingInt(status_file.Mode.full);
    _ = st.update_mode_highlight(1000);
    try testing.expectEqual(ymui.command.ColorToken.warning, st.mode_chip(&buf, false).color);
    _ = st.update_mode_highlight(12_000);
    try testing.expectEqual(ymui.command.ColorToken.muted, st.mode_chip(&buf, false).color);
}

// reference: src/gui/app_header.odin:385
test "header: menu_place places below, flips above when tight, and clamps horizontally" {
    const vp: ymui.metrics.Size = .{ .width = 800, .height = 600 };
    const top_anchor: ymui.metrics.Rect = .{ .x = 50, .y = 30, .width = 100, .height = 24 };
    const below = crumb_menu.menu_place(top_anchor, 220, 200, vp, 1);
    try testing.expectEqual(@as(f32, 58), below.y);
    try testing.expectEqual(@as(f32, 200), below.height);

    // Near bottom: more room above than below -> flips above anchor.
    const bot_anchor: ymui.metrics.Rect = .{ .x = 740, .y = 540, .width = 50, .height = 24 };
    const above = crumb_menu.menu_place(bot_anchor, 220, 200, vp, 1);
    try testing.expect(above.y + above.height <= bot_anchor.y);
    try testing.expect(above.x + above.width <= vp.width - 8);
}

// reference: src/gui/app_header.odin:434
test "header: project crumb menu lists Open, Recent (capped at 8), and New session" {
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    const sessions = [_]wire.SessionSummary{
        .{ .id = "s_0", .title = "Active", .status = .idle },
        .{ .id = "s_1", .title = "R1", .status = .idle },
        .{ .id = "s_2", .title = "R2", .status = .idle },
        .{ .id = "s_3", .title = "R3", .status = .idle },
        .{ .id = "s_4", .title = "R4", .status = .idle },
        .{ .id = "s_5", .title = "R5", .status = .idle },
        .{ .id = "s_6", .title = "R6", .status = .idle },
        .{ .id = "s_7", .title = "R7", .status = .idle },
        .{ .id = "s_8", .title = "R8", .status = .idle },
        .{ .id = "s_9", .title = "R9", .status = .idle },
    };
    try app.set_sessions(&sessions);
    try app.set_current("s_0");

    var entries_buf: [crumb_menu.PROJECT_ENTRIES_MAX]crumb_menu.ProjectEntry = undefined;
    const entries = app.project_menu_entries(&entries_buf);
    // 1 open + 8 recent cap = 9 entries (s_9 capped out).
    try testing.expectEqual(@as(usize, 9), entries.len);
    try testing.expect(entries[0].open);
    try testing.expect(!entries[1].open);

    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    try t.click_tag(ctx, "crumb_project");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Open\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Recent\"") != null);
    try testing.expect(ctx.find_tag("crumb_project_new") != null);

    try t.click_tag(ctx, "crumb_project_new");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.create, app.take_intent());
}

// reference: src/gui/app_header.odin:539
test "header: workers menu shows fork parent lineage and selects parent session" {
    try testing.expectEqual(@as(u32, 0), crumb_menu.worker_item_row(0, 0));
    try testing.expectEqual(@as(u32, 2), crumb_menu.worker_item_row(1, 0));
    try testing.expectEqual(@as(u32, 1), crumb_menu.worker_item_row(1, 2));

    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    try app.set_sessions(&.{
        .{ .id = "s_parent", .title = "Parent Session", .status = .idle },
        .{
            .id = "s_child",
            .title = "Child Session",
            .status = .idle,
            .parent = .{ .session = "s_parent", .item = "i_1" },
        },
    });
    try app.set_current("s_child");
    const parent = app.lineage_parent() orelse return error.MissingParent;
    try testing.expectEqual(@as(u32, 0), parent.session_index);
    try testing.expectEqualStrings("Parent Session", parent.title);

    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    try t.click_tag(ctx, "crumb_session");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("crumb_parent") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "forked from Parent Session") != null);

    try t.click_tag(ctx, "crumb_parent");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent{ .open = 0 }, app.take_intent());
}

// reference: src/gui/app_header.odin:643
test "header: header_title precedence, session menu button, and header_close focus restore" {
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    try testing.expectEqualStrings("New session", app.header_title());

    try app.set_sessions(&.{.{ .id = "s_1", .title = "Sidebar Title", .status = .idle }});
    try app.set_current("s_1");
    try testing.expectEqualStrings("Sidebar Title", app.header_title());

    app.set_session_name("s_1", "Renamed Title");
    try testing.expectEqualStrings("Renamed Title", app.header_title());

    const ctx = try ymui.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: ymui.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // Header session menu button opens the session actions card.
    try t.click_tag(ctx, "session_menu");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("session_copy_id") != null);
    try testing.expect(ctx.find_tag("session_close") != null);

    // header_close closes model filter popup and restores composer focus.
    app.palette.shown = true;
    app.palette.from_footer = true;
    app.palette.level = .models;
    app.focus = .timeline;
    app.header_close(ctx);
    try testing.expect(!app.palette.shown);
    try testing.expectEqual(app_file.Pane.composer, app.focus);
}
