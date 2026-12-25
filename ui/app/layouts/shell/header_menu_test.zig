//! Header controls: mode descriptions/highlight/gate chip, menu_place, project/subagent menus.

const std = @import("std");
const titan = @import("titan");
const wire = @import("ymir_client").wire;
const app_file = @import("../../app.zig");
const App = app_file.App;
const Intent = app_file.Intent;
const status_file = @import("../status/status.zig");
const crumb_menu = @import("crumb_menu.zig");

const testing = std.testing;
const gpa = testing.allocator;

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
    try testing.expectEqual(titan.command.ColorToken.danger, no_gate.color);

    st.gate_state = .unverified;
    const unv = st.mode_chip(&buf, false);
    try testing.expectEqualStrings("gate unverified", unv.text);
    try testing.expectEqual(titan.command.ColorToken.faint_text, unv.color);

    st.gate_state = .pending;
    st.pending_mode = .full;
    const pend = st.mode_chip(&buf, false);
    try testing.expectEqualStrings("Full access …", pend.text);
    try testing.expectEqual(titan.command.ColorToken.faint_text, pend.color);

    st.gate_state = .ok;
    st.current[status_file.MODE_SETTING] = @backingInt(status_file.Mode.full);
    _ = st.update_mode_highlight(1000);
    try testing.expectEqual(titan.command.ColorToken.warning, st.mode_chip(&buf, false).color);
    _ = st.update_mode_highlight(12_000);
    try testing.expectEqual(titan.command.ColorToken.muted, st.mode_chip(&buf, false).color);

    // When policy_enabled is OFF, footer reports Policy off instead of Auto or active mode.
    st.set_setting(.{ .key = "policy_enabled", .value = .{ .string = "off" } });
    const off_chip = st.mode_chip(&buf, false);
    try testing.expectEqualStrings("Policy off", off_chip.text);
    try testing.expectEqual(titan.command.ColorToken.faint_text, off_chip.color);
    try testing.expectEqualStrings("Policy off", st.mode_chip(&buf, true).text);
    try testing.expectEqualStrings("Policy off", st.access_label());

    // Turning policy_enabled back ON restores the active mode label.
    st.set_setting(.{ .key = "policy_enabled", .value = .{ .string = "on" } });
    try testing.expectEqualStrings("Full access", st.mode_chip(&buf, false).text);
    try testing.expectEqualStrings("Full access", st.access_label());
}

test "header: scoped policy_enabled updates keep footer synced with merged layers" {
    var app: App = .init(gpa);
    defer app.deinit();
    var buf: [64]u8 = undefined;

    app.status.gate_state = .ok;
    app.take_setting(.{ .key = "mode", .value = .{ .string = "auto" } });

    // Initial chain from settings/read: default=off, session=on -> effective on (Auto).
    const chain = [_]wire.SettingLayerValue{
        .{ .scope = .default, .value = .{ .string = "off" } },
        .{ .scope = .session, .value = .{ .string = "on" } },
    };
    app.take_setting(.{
        .key = "policy_enabled",
        .value = .{ .string = "on" },
        .scope = .session,
        .chain = &chain,
    });
    try testing.expectEqual(status_file.PolicySwitch.on, app.status.policy_enabled.?);
    try testing.expectEqualStrings("Auto", app.status.mode_chip(&buf, false).text);

    // Live scoped reset (session -> Inherit sends value = .null): falls back to default=off.
    app.take_setting(.{
        .key = "policy_enabled",
        .value = .null,
        .scope = .session,
    });
    try testing.expectEqual(status_file.PolicySwitch.off, app.status.policy_enabled.?);
    try testing.expectEqualStrings("Policy off", app.status.mode_chip(&buf, false).text);
    try testing.expectEqualStrings("Policy off", app.status.mode_chip(&buf, true).text);
    try testing.expectEqualStrings("Policy off", app.status.access_label());

    // Non-winning global=on while session=off overrides: footer must stay Policy off.
    app.take_setting(.{
        .key = "policy_enabled",
        .value = .{ .string = "off" },
        .scope = .session,
    });
    app.take_setting(.{
        .key = "policy_enabled",
        .value = .{ .string = "on" },
        .scope = .global,
    });
    try testing.expectEqual(status_file.PolicySwitch.off, app.status.policy_enabled.?);
    try testing.expectEqualStrings("Policy off", app.status.mode_chip(&buf, false).text);

    // Clearing the session override exposes the winning global=on layer again.
    app.take_setting(.{
        .key = "policy_enabled",
        .value = .null,
        .scope = .session,
    });
    try testing.expectEqual(status_file.PolicySwitch.on, app.status.policy_enabled.?);
    try testing.expectEqualStrings("Auto", app.status.mode_chip(&buf, false).text);
}

// reference: src/gui/app_header.odin:385
test "header: menu_place places below, flips above when tight, and clamps horizontally" {
    const vp: titan.metrics.Size = .{ .width = 800, .height = 600 };
    const top_anchor: titan.metrics.Rect = .{ .x = 50, .y = 30, .width = 100, .height = 24 };
    const below = crumb_menu.menu_place(top_anchor, 220, 200, vp, 1);
    try testing.expectEqual(@as(f32, 58), below.y);
    try testing.expectEqual(@as(f32, 200), below.height);

    // Near bottom: more room above than below -> flips above anchor.
    const bot_anchor: titan.metrics.Rect = .{ .x = 740, .y = 540, .width = 50, .height = 24 };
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

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    try t.click_tag(ctx, "crumb_project");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Open\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"Recent\"") != null);
    try testing.expect(ctx.find_tag("crumb_project_new") != null);
    // The check of the open session keeps its contrast on the selected row.
    const check_ink = "color=accent_text \"✓\" icon=check";
    try testing.expect(std.mem.find(u8, t.recorded(), check_ink) != null);

    try t.click_tag(ctx, "crumb_project_new");
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.create, app.take_intent());
}

// reference: src/gui/app_header.odin:539
test "header: subagents menu shows fork parent lineage and selects parent session" {
    try testing.expectEqual(@as(u32, 0), crumb_menu.subagent_item_row(0, 0));
    try testing.expectEqual(@as(u32, 2), crumb_menu.subagent_item_row(1, 0));
    try testing.expectEqual(@as(u32, 1), crumb_menu.subagent_item_row(1, 2));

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

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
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

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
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

test "header menus: keyboard wraps model list and drives mode menu with draft kept" {
    var app: App = .init(gpa);
    defer app.deinit();
    app.focus = .composer;
    try app.set_sessions(&.{.{ .id = "s_1", .title = "Main", .status = .idle }});
    try app.set_current("s_1");
    app.status.set_setting(.{ .key = "mode", .value = .{ .string = "auto" } });
    app.status.set_setting(.{ .key = "sandbox", .value = .{ .string = "on" } });
    app.status.gate_state = .ok;
    const models = [_]wire.ModelInfo{
        .{ .provider = "fake", .id = "fake-large", .name = "Fake Large" },
        .{ .provider = "fake", .id = "fake-medium", .name = "Fake Medium" },
        .{ .provider = "fake", .id = "fake-mini", .name = "Fake Mini" },
        .{ .provider = "other", .id = "other-large", .name = "Other Large" },
        .{ .provider = "other", .id = "other-small", .name = "Other Small" },
    };
    try app.palette.fill(gpa, .{}, .{ .models = &models }, &.{});
    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Send a prompt to start") != null);

    const cmd_k: titan.event.Data = .{
        .key = .{ .code = .codepoint, .codepoint = 'k', .mods = .{ .super = true } },
    };
    // Cmd+K -> "model" -> Enter opens model menu; Down Down Enter picks fake-mini and keeps open.
    try t.push(cmd_k);
    _ = try t.settle(ctx, &app);
    try t.write_text("model");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Actions") != null);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    _ = app.take_intent();
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") != null);
    try t.press_key(.down, .{});
    try t.press_key(.down, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    const pick1 = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(pick1));
    const w1 = app.palette.write_of(pick1.write_setting).?;
    try testing.expectEqualStrings("fake/fake-mini", w1.value.string);
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") != null);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") == null);

    // Up from the first model wraps to the last (other-small).
    try t.push(cmd_k);
    _ = try t.settle(ctx, &app);
    try t.write_text("model");
    _ = try t.settle(ctx, &app);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    _ = app.take_intent();
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") != null);
    try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    const pick2 = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(pick2));
    const w2 = app.palette.write_of(pick2.write_setting).?;
    try testing.expectEqualStrings("other/other-small", w2.value.string);
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") != null);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") == null);

    // End, Home, Esc closes without picking.
    try t.push(cmd_k);
    _ = try t.settle(ctx, &app);
    try t.write_text("model");
    _ = try t.settle(ctx, &app);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    _ = app.take_intent();
    try t.press_key(.end, .{});
    try t.press_key(.home, .{});
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.none, app.take_intent());
    try testing.expect(std.mem.find(u8, t.recorded(), "Other Large") == null);

    // Mode from Cmd+K ("mode: read") sets read_only and updates mode chip.
    try t.push(cmd_k);
    _ = try t.settle(ctx, &app);
    try t.write_text("mode: read");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Actions") != null);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    const mode1 = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(mode1));
    const mw1 = app.palette.write_of(mode1.write_setting).?;
    try testing.expectEqualStrings("read-only", mw1.value.string);
    app.status.set_setting(.{ .key = "mode", .value = mw1.value });
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Read-only ▾") != null);
    // Mode menu by keys: End (Full access), Up (Auto), Enter.
    try t.click_tag(ctx, "access");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Full access") != null);
    try t.press_key(.end, .{});
    try t.press_key(.up, .{});
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    const mode2 = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(mode2));
    const mw2 = app.palette.write_of(mode2.write_setting).?;
    try testing.expectEqualStrings("auto", mw2.value.string);
    app.status.set_setting(.{ .key = "mode", .value = mw2.value });
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Full access") == null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Auto ▾") != null);
    // Enter with mode menu open and nothing lit picks nothing and preserves composer "draft".
    try t.write_text("draft");
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "access");
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Full access") != null);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    try testing.expectEqual(Intent.none, app.take_intent());
    try testing.expect(std.mem.find(u8, t.recorded(), "Full access") != null);
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(std.mem.find(u8, t.recorded(), "Full access") == null);
    try testing.expectEqualStrings("draft", app.composer.text());
    try testing.expect(std.mem.find(u8, t.recorded(), "draft") != null);

    // Last input wins: Down lights Read-only, mouse moves onto Full access, Enter picks full.
    try t.click_tag(ctx, "access");
    _ = try t.settle(ctx, &app);
    try t.press_key(.down, .{});
    _ = try t.settle(ctx, &app);
    var full_box: ?titan.metrics.Rect = null;
    for (ctx.commands.items) |cmd| {
        if (cmd.kind != .text) continue;
        if (std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), "Full access")) {
            full_box = cmd.box;
            break;
        }
    }
    try t.push(.{ .motion = .{ .position = (full_box orelse return error.MissingFull).center() } });
    _ = try t.settle(ctx, &app);
    try t.press_key(.enter, .{});
    _ = try t.settle(ctx, &app);
    const mode3 = app.take_intent();
    try testing.expectEqual(.write_setting, std.meta.activeTag(mode3));
    const mw3 = app.palette.write_of(mode3.write_setting).?;
    try testing.expectEqualStrings("full", mw3.value.string);
    try testing.expectEqualStrings("draft", app.composer.text());
}

test "header: duplicate-named projects disambiguate with branch, tooltip, and menu header" {
    const sidebar = @import("../sidebar/sidebar.zig");
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    app.set_project_root("/Users/dev/projects/ymir");
    try app.set_sessions(&.{
        .{ .id = "s_0", .title = "Fix visual bugs", .status = .idle },
    });
    try app.set_current("s_0");
    try sidebar.load_fixture(&app, .{
        .now = "2026-11-22T10:00:00.000Z",
        .projects = &.{
            .{ .name = "ymir", .branch = "feat/polish", .cwd = "/Users/dev/projects/ymir" },
            .{ .name = "ymir", .branch = "main", .cwd = "/Users/dev/work/ymir" },
        },
        .rows = &.{
            .{ .id = "s_0", .project = 0 },
        },
    });

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1200, .height = 700 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // Crumb shows disambiguating place ("projects/ymir") and active branch ("feat/polish").
    try testing.expect(std.mem.find(u8, t.recorded(), "\"projects/ymir\"") != null);
    try testing.expect(ctx.find_tag("crumb_project_branch") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"feat/polish\"") != null);

    // Hovering crumb_project reveals a Tooltip with the full project_root path.
    try t.move_to(ctx, "crumb_project");
    _ = try t.settle(ctx, &app);
    t.clock_ms += 500;
    _ = try t.settle(ctx, &app);
    var tip_found = false;
    for (ctx.commands.items) |cmd| {
        if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
        if (std.mem.eql(u8, ctx.event_text(cmd.kind.text.text), "/Users/dev/projects/ymir")) {
            tip_found = true;
            break;
        }
    }
    try testing.expect(tip_found);

    // Clicking crumb_project opens crumb_project_choices with path & branch header at top.
    try t.click_tag(ctx, "crumb_project");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("crumb_project_header") != null);
    const path_id = ctx.find_tag("crumb_project_path") orelse return error.MissingPath;
    const path_box = ctx.box_of(path_id).?;
    const branch_box = ctx.box_of(
        ctx.find_tag("crumb_project_branch_info") orelse return error.MissingBranch,
    ).?;
    const open_box = ctx.box_of(ctx.find_tag("crumb_head_open") orelse return error.MissingOpen).?;
    try testing.expect(path_box.y < branch_box.y);
    try testing.expect(branch_box.y < open_box.y);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"/Users/dev/projects/ymir\"") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "\"feat/polish\"") != null);
}

test "header: empty or unmatched project_root does not inherit projects[0] metadata" {
    const sidebar = @import("../sidebar/sidebar.zig");
    for ([_][]const u8{ "", "/Users/dev/unlisted/other" }) |root| {
        var app: App = .init(gpa);
        defer app.deinit();
        app.set_project("other");
        if (root.len > 0) app.set_project_root(root);
        try app.set_sessions(&.{
            .{ .id = "s_0", .title = "Scratch", .status = .idle },
        });
        try app.set_current("s_0");
        try sidebar.load_fixture(&app, .{
            .now = "2026-11-22T10:00:00.000Z",
            .projects = &.{
                .{ .name = "ymir", .branch = "feat/secret", .cwd = "/Users/dev/projects/ymir" },
                .{ .name = "ymir", .branch = "main", .cwd = "/Users/dev/work/ymir" },
            },
            .rows = &.{
                .{ .id = "s_0", .project = 0 },
            },
        });
        app.side.projects[0].set_profile("secret-vault", true);

        const ctx = try titan.Context.create(gpa, .{});
        defer ctx.destroy(gpa);
        var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 700 }, 1));
        defer t.deinit();
        _ = try t.settle(ctx, &app);

        const proj_box = ctx.box_of(
            ctx.find_tag("crumb_project") orelse return error.MissingCrumbProject,
        ).?;
        try testing.expect(ctx.find_tag("crumb_project_branch") == null);
        try testing.expect(ctx.find_tag("hdr_profile_lock") == null);
        try testing.expect(std.mem.find(u8, t.recorded(), "secret-vault") == null);
        var saw_other = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.kind != .text or !proj_box.contains(cmd.box.center())) continue;
            const txt = ctx.event_text(cmd.kind.text.text);
            if (std.mem.eql(u8, txt, "other")) saw_other = true;
            try testing.expect(!std.mem.eql(u8, txt, "feat/secret"));
            try testing.expect(!std.mem.eql(u8, txt, "projects/ymir"));
        }
        try testing.expect(saw_other);

        try t.move_to(ctx, "crumb_project");
        _ = try t.settle(ctx, &app);
        t.clock_ms += 500;
        _ = try t.settle(ctx, &app);
        var saw_wrong_tip = false;
        var saw_expected_tip = false;
        for (ctx.commands.items) |cmd| {
            if (cmd.z != titan.layer.Layer.tooltip.z() or cmd.kind != .text) continue;
            const tip = ctx.event_text(cmd.kind.text.text);
            if (std.mem.eql(u8, tip, "/Users/dev/projects/ymir")) saw_wrong_tip = true;
            if (root.len > 0 and std.mem.eql(u8, tip, root)) saw_expected_tip = true;
        }
        try testing.expect(!saw_wrong_tip);
        try testing.expectEqual(root.len > 0, saw_expected_tip);
    }
}

test "header: codemode expand popover toggles defaults and profile lock badge renders" {
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    app.set_project_root("/work/ymir");
    try app.set_sessions(&.{
        .{ .id = "s_0", .title = "Workbench v2", .status = .idle },
    });
    try app.set_current("s_0");
    app.side.projects[0].cwd.set("/work/ymir");
    app.side.projects[0].set_profile("work-vault", true);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    // Exact 40px flush alignment across sidebar header and main header.
    const side_hdr = ctx.box_of(ctx.find_tag("side_hdr") orelse return error.MissingSideHdr).?;
    const main_hdr = ctx.box_of(ctx.find_tag("title") orelse return error.MissingTitle).?;
    try testing.expectApproxEqAbs(@as(f32, 40), side_hdr.height, 1);
    try testing.expectApproxEqAbs(@as(f32, 40), main_hdr.height, 1);
    try testing.expectApproxEqAbs(side_hdr.y, main_hdr.y, 1);

    // Credential lock badge and Codemode expand button appear in main header.
    try testing.expect(ctx.find_tag("hdr_profile_lock") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "work-vault") != null);
    try testing.expect(ctx.find_tag("hdr_cm_expand") != null);
    try testing.expect(ctx.find_tag("cm_expand_popover") == null);

    // Clicking hdr_cm_expand opens popover; toggling master & individual switches updates state.
    try t.click_tag(ctx, "hdr_cm_expand");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("cm_expand_popover") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Always Expand") != null);

    try t.click_tag(ctx, "cm_expand_all");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.title_drag.cm_expand.defaults.all_on());

    try t.click_tag(ctx, "cm_expand_ran");
    _ = try t.settle(ctx, &app);
    try testing.expect(app.title_drag.cm_expand.defaults.codemode);
    try testing.expect(!app.title_drag.cm_expand.defaults.ran);
    try testing.expect(app.title_drag.cm_expand.defaults.output);

    // Escape closes the popover cleanly.
    try t.press_key(.escape, .{});
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("cm_expand_popover") == null);
}

test "header: 3-pane narrow center keeps toggle_diff inside title and closes cm popover on resize" {
    var app: App = .init(gpa);
    defer app.deinit();
    app.set_project("ymir");
    app.set_project_root("/work/ymir");
    try app.set_sessions(&.{
        .{
            .id = "s_0",
            .title = "Very long session title that must truncate instead of clipping header toggles",
            .status = .idle,
        },
    });
    try app.set_current("s_0");
    app.side.projects[0].cwd.set("/work/ymir");
    app.side.projects[0].set_profile("prod-isolated-vault", true);

    const ctx = try titan.Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    // 1000x200 3-pane layout has sidebar=256, right=444, center=300 (same as screens_test).
    var t: titan.testing.Testing = .init(gpa, .pixels(.{ .width = 1000, .height = 200 }, 1));
    defer t.deinit();
    _ = try t.settle(ctx, &app);

    const title_box = ctx.box_of(ctx.find_tag("title") orelse return error.MissingTitle).?;
    const toggle_box = ctx.box_of(
        ctx.find_tag("toggle_diff") orelse return error.MissingRightToggle,
    ).?;
    try testing.expect(toggle_box.x >= title_box.x);
    try testing.expect(toggle_box.x + toggle_box.width <= title_box.x + title_box.width + 0.5);
    try testing.expect(ctx.find_tag("hdr_cm_expand") == null);
    try testing.expect(ctx.find_tag("hdr_workflows") == null);
    try testing.expect(ctx.find_tag("hdr_profile_lock") == null);

    // Widen to 1400x900, open cm_expand_popover, then resize back to 1000x200: must close and settle.
    t.frame_metrics = .pixels(.{ .width = 1400, .height = 900 }, 1);
    _ = try t.settle(ctx, &app);
    try t.click_tag(ctx, "hdr_cm_expand");
    _ = try t.settle(ctx, &app);
    try testing.expect(ctx.find_tag("cm_expand_popover") != null);
    try testing.expect(app.title_drag.cm_expand.open);

    t.frame_metrics = .pixels(.{ .width = 1000, .height = 200 }, 1);
    _ = try t.settle(ctx, &app);
    try testing.expect(!app.title_drag.cm_expand.open);
    try testing.expect(ctx.find_tag("cm_expand_popover") == null);
}
