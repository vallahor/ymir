//! The start view of a project without a session (lesson 128, a difference from the reference
//! that the user approved): the model picker with its thinking band, the access chip, Start
//! chat and Start worktree. No composer shows until a session exists.

const std = @import("std");
const titan = @import("titan");
const app_file = @import("../../app.zig");

const testing = std.testing;
const Testing = titan.testing.Testing;
const Context = titan.Context;
const App = app_file.App;
const Intent = app_file.Intent;
const gpa = testing.allocator;

const Screen = struct {
    app: App = undefined,
    ctx: *Context = undefined,
    t: Testing = undefined,

    /// The app of the project "repo" with no session, in the window at 1400x900.
    fn init(screen: *Screen) !void {
        screen.app = .init(gpa);
        errdefer screen.app.deinit();
        screen.app.set_project("repo");
        screen.app.focus = .composer;
        screen.ctx = try Context.create(gpa, .{});
        errdefer screen.ctx.destroy(gpa);
        screen.t = .init(gpa, .pixels(.{ .width = 1400, .height = 900 }, 1));
        try screen.settle();
    }

    fn deinit(screen: *Screen) void {
        screen.t.deinit();
        screen.ctx.destroy(gpa);
        screen.app.deinit();
    }

    fn settle(screen: *Screen) !void {
        _ = try screen.t.settle(screen.ctx, &screen.app);
    }

    /// The color of the lead icon in the row `tag`.
    fn icon_color(screen: *Screen, tag: []const u8) !titan.command.ColorToken {
        const ctx = screen.ctx;
        const row = ctx.box_of(ctx.find_tag(tag) orelse return error.NoRow) orelse
            return error.NoBox;
        for (ctx.commands.items) |item| {
            if (item.kind != .text or item.data == .none) continue;
            const data = ctx.data.items[@backingInt(item.data)];
            if (data.icon != .none and row.contains(item.box.center())) return data.color;
        }
        return error.NoIcon;
    }

    fn has(screen: *Screen, text: []const u8) bool {
        return std.mem.find(u8, screen.t.recorded(), text) != null;
    }

    /// The box of `tag` lies inside the start view's box.
    fn in_start_view(screen: *Screen, tag: []const u8) !bool {
        const ctx = screen.ctx;
        const view = ctx.box_of(ctx.find_tag("start_view") orelse return false) orelse
            return error.NoBox;
        const box = ctx.box_of(ctx.find_tag(tag) orelse return false) orelse return error.NoBox;
        return view.contains(box.center());
    }
};

// no reference test: git grep -n 'Start worktree' a0301b53d -- src/gui src/i18n finds none;
// lesson 128 (user 2026-11-30) replaces the reference's unstarted composer with this view.
test "start view: a project without a session shows the model picker and the starts, no composer" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    try testing.expect(ctx.find_tag("start_view") != null);
    try testing.expect(ctx.find_tag("model") != null);
    try testing.expect(ctx.find_tag("access") != null);
    try testing.expect(ctx.find_tag("start_chat") != null);
    try testing.expect(ctx.find_tag("start_worktree") != null);
    try testing.expect(ctx.find_tag("composer") == null);
    try testing.expect(ctx.find_tag("prompt_card") == null);
    try testing.expect(screen.has("\"Select model ▾\""));
    try testing.expect(screen.has("\"Start chat\""));
    try testing.expect(screen.has("\"Start worktree\""));
    // Typed keys reach no composer: there is no chat before a session.
    try screen.t.write_text("hello");
    try screen.settle();
    try testing.expectEqualStrings("", screen.app.composer.text());
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    // No wire method makes a worktree yet: its button takes no click.
    try screen.t.click_tag(ctx, "start_worktree");
    try screen.settle();
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try screen.t.click_tag(ctx, "start_chat");
    try screen.settle();
    try testing.expectEqual(Intent.start_chat, screen.app.take_intent());
}

// no reference test: git grep -n 'Start worktree' a0301b53d -- src/gui src/i18n finds none;
// lesson 128: the composer shows only in an existing session.
test "start view: an open session shows its composer and no start view" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try screen.app.set_sessions(&.{.{ .id = "s_alpha", .title = "Fix", .status = .idle }});
    try screen.app.set_current("s_alpha");
    try screen.settle();
    try testing.expect(screen.ctx.find_tag("start_view") == null);
    try testing.expect(screen.ctx.find_tag("composer") != null);
}

// reference: src/gui/app_layout.odin:1014 (draw_empty_recent: "Continue last" opens the session
// written last; "Recent sessions" lists at most EMPTY_RECENT = 5, a title or "(empty)").
// Lesson 134 (user 2026-11-30) puts the list on the start view.
test "start view: Continue last and the project's recent sessions; a click opens one" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try testing.expect(screen.ctx.find_tag("continue_last") == null);
    const ten = "2026-11-30T10:00:00Z";
    const eleven = "2026-11-30T11:00:00Z";
    try screen.app.set_sessions(&.{
        .{ .id = "s_a", .title = "Fix the build", .status = .idle, .last_active = ten },
        .{ .id = "s_b", .title = "", .status = .idle, .last_active = eleven },
        .{ .id = "s_c", .title = "Third", .status = .idle },
        .{ .id = "s_d", .title = "Fourth", .status = .idle },
        .{ .id = "s_e", .title = "Fifth", .status = .idle },
        .{ .id = "s_f", .title = "Sixth", .status = .idle },
    });
    try screen.settle();
    try testing.expect(try screen.in_start_view("continue_last"));
    try testing.expect(try screen.in_start_view("start_session_0"));
    try testing.expect(try screen.in_start_view("start_session_4"));
    try testing.expect(screen.ctx.find_tag("start_session_5") == null);
    try testing.expect(screen.has("\"Continue last\""));
    try testing.expect(screen.has("\"Recent sessions\""));
    try testing.expect(screen.has("\"Fix the build\""));
    try testing.expect(screen.has("\"New session\""));
    try testing.expect(!screen.has("\"Sixth\""));
    try screen.t.click_tag(screen.ctx, "start_session_2");
    try screen.settle();
    try testing.expectEqual(Intent{ .open = 2 }, screen.app.take_intent());
    try screen.t.click_tag(screen.ctx, "continue_last");
    try screen.settle();
    try testing.expectEqual(Intent{ .open = 1 }, screen.app.take_intent());
}

// reference: src/gui/app_layout.odin:1030-1050 (draw_empty_recent: the list is
// w = min(tw, 420 * S) wide at x = left + (tw - w) / 2, "Continue last" centred over it, and a
// title that does not fit ends with "…" through ui.label_ellipsis).
test "start view: the recent list is centred and a long title ends with an ellipsis" {
    const start_view = @import("start_view.zig");
    const long = "A very long session title that keeps going and going past the end of " ++
        "the list's wider column width and keeps going even further across the entire row " ++
        "so that its trailing text must be truncated with an ellipsis";
    for ([_]f32{ 1, 2 }) |scale| {
        var screen: Screen = .{};
        try screen.init();
        defer screen.deinit();
        try screen.app.set_sessions(&.{
            .{ .id = "s_a", .title = long, .status = .idle },
            .{ .id = "s_b", .title = "Short", .status = .idle },
        });
        screen.t.deinit();
        screen.t = .init(gpa, .pixels(.{ .width = 1400 * scale, .height = 900 * scale }, scale));
        try screen.settle();
        const ctx = screen.ctx;
        const col = ctx.box_of(ctx.find_tag("home_main_col") orelse return error.NoTag) orelse
            return error.NoBox;
        const middle = col.center().x;
        for ([_][]const u8{ "start_session_0", "start_session_1" }) |tag| {
            const box = ctx.box_of(ctx.find_tag(tag) orelse return error.NoTag) orelse
                return error.NoBox;
            try testing.expectApproxEqAbs(middle, box.center().x, 1);
        }
        const search_id = ctx.find_tag("home_session_search") orelse return error.NoTag;
        const search = ctx.box_of(search_id) orelse return error.NoBox;
        const cont = ctx.box_of(ctx.find_tag("continue_last") orelse return error.NoTag) orelse
            return error.NoBox;
        const row = ctx.box_of(ctx.find_tag("start_session_0") orelse return error.NoTag) orelse
            return error.NoBox;
        try testing.expect(search.y + search.height < row.y);
        try testing.expect(cont.y + cont.height < row.y);
        try testing.expect(cont.x >= search.x + search.width);
        try testing.expectApproxEqAbs(start_view.RECENT_WIDTH_MAX * scale, row.width, 1);
        try testing.expect(!screen.has(long));
        try testing.expect(screen.has("A very long session title"));
        try testing.expect(screen.has("…"));
    }
}

test "start view: hides right Diff panel, its toggle, and Main tab strip until a session opens" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    try testing.expect(ctx.find_tag("start_view") != null);
    try testing.expect(ctx.find_tag("right_card") == null);
    try testing.expect(ctx.find_tag("toggle_diff") == null);
    try testing.expect(ctx.find_tag("center_tabs") == null);
    try testing.expect(!screen.has("No recorded patches."));

    try screen.app.set_sessions(&.{.{ .id = "s_open", .title = "Opened", .status = .idle }});
    try screen.app.set_current("s_open");
    try screen.settle();
    try testing.expect(ctx.find_tag("start_view") == null);
    try testing.expect(ctx.find_tag("right_card") != null);
    try testing.expect(ctx.find_tag("toggle_diff") != null);
    try testing.expect(ctx.find_tag("center_plus") != null);
}
// reference: src/gui/app_security.odin:131 (mode_set: with no agent the mode is kept for the
// next start). The start view's access chip opens the access menu of the project's draft.
test "start view: the access chip opens the security choice before the start" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try testing.expect(screen.has("\"Auto ▾\""));
    try testing.expect(try screen.in_start_view("access"));
    try screen.t.click_tag(screen.ctx, "access");
    try screen.settle();
    try testing.expect(screen.app.palette.shown);
    try testing.expect(screen.app.palette.from_footer);
    try testing.expectEqual(.access, screen.app.palette.level);
    try testing.expectEqual(Intent.none, screen.app.take_intent());
}

// reference: src/gui/app_thinking_levels.odin:37 (model_menu_levels: the model picker's
// band). The start view's model chip opens the picker with its thinking band.
test "start view: the model chip opens the picker with its thinking levels" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    try app.palette.fill(gpa, .{}, .{ .models = &.{
        .{ .provider = "anthropic", .id = "claude-opus-4-6", .name = "Live Opus" },
    } }, &.{});
    const model = "anthropic/claude-opus-4-6";
    app.status.set_setting(.{ .key = "model", .value = .{ .string = model } });
    try screen.settle();
    try testing.expect(try screen.in_start_view("model"));
    try screen.t.click_tag(screen.ctx, "model");
    try screen.settle();
    try testing.expectEqual(Intent.palette_load, app.take_intent());
    try testing.expect(app.palette.shown);
    const chip = screen.ctx.box_of(screen.ctx.find_tag("model").?).?;
    const card = screen.ctx.box_of(screen.ctx.find_tag("palette").?).?;
    try testing.expectEqual(chip.x, card.x);
    try testing.expect(screen.ctx.find_tag("model_thinking") != null);
    try screen.t.click_tag(screen.ctx, "model_effort_high");
    try screen.settle();
    try testing.expectEqual(Intent{ .write_setting = .{ .thinking = .high } }, app.take_intent());
}

// reference: src/gui/app_center.odin:17-60 (Start worktree inline branch form)
test "start view: Start worktree opens the branch form and submits start_worktree intent" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    try testing.expect(ctx.find_tag("worktree_form") == null);
    try screen.t.click_tag(ctx, "start_worktree");
    try screen.settle();
    try testing.expect(ctx.find_tag("worktree_form") != null);
    try testing.expect(ctx.find_tag("worktree_branch") != null);
    try screen.t.click_tag(ctx, "worktree_branch");
    try screen.t.write_text("feat-panel");
    try screen.settle();
    try screen.t.click_tag(ctx, "worktree_create");
    try screen.settle();
    try testing.expectEqual(Intent.start_worktree, screen.app.take_intent());
    try testing.expectEqualStrings("feat-panel", screen.app.start_worktree.branch());
    try testing.expect(screen.app.start_worktree.busy);
    // An error unlocks the form and displays the message; Cancel then closes it.
    screen.app.start_worktree.set_error("branch already exists");
    try screen.settle();
    try testing.expect(screen.has("branch already exists"));
    try screen.t.click_tag(ctx, "worktree_cancel");
    try screen.settle();
    try testing.expect(ctx.find_tag("worktree_form") == null);
}

// reference: src/gui/app_layout.odin:965
test "start view: first run with no providers shows setup prompt and opens Settings Providers" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    screen.app.palette.providers.loaded = true;
    screen.app.palette.providers.claude.known = true;
    try screen.settle();
    try testing.expect(screen.has("No model provider is set up yet"));
    try testing.expect(ctx.find_tag("first_setup") != null);
    try screen.t.click_tag(ctx, "first_setup");
    try screen.settle();
    try testing.expect(screen.app.settings_window.shown);
    try testing.expectEqual(.providers, screen.app.settings_window.schema_page.?);
}

// reference: src/gui/app_surfaces.odin:206
test "app git wiring: launcher opens Git panel, forwards keys, dispatches actions, keeps state" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    const app = &screen.app;
    const diff_view = @import("../diff/diff_view.zig");
    const git_panel = @import("../source_control/git_panel.zig");

    try app.switch_session("sess-a", .existing);
    app.git.set_branch("feat", false, 0, 0, false);
    try app.git.set_files(&.{
        .{ .path = "a.txt", .status = .modified, .working = true },
    });
    try screen.settle();

    try screen.t.click_tag(ctx, "center_plus");
    try screen.settle();
    try screen.t.click_tag(ctx, "view_git");
    try screen.settle();
    try testing.expectEqual(diff_view.Surface.git, app.diff.surface);
    try testing.expect(screen.has("Ask the agent"));

    // Keyboard forwarding in focused right pane switches Git tabs (digit '4' -> commits).
    app.focus = .diff_view;
    ctx.focus = .none;
    try screen.t.write_text("4");
    try screen.settle();
    try testing.expectEqual(git_panel.Tab.commits, app.git.tab);

    // Digit '2' -> files tab, Space stages the cursor file and exposes pending action.
    try screen.t.write_text("2");
    try screen.settle();
    try testing.expectEqual(git_panel.Tab.files, app.git.tab);
    try screen.t.write_text(" ");
    try screen.settle();
    const staged = app.take_git_action();
    try testing.expect(staged != null);
    try testing.expectEqualStrings("a.txt", staged.?.stage_file);

    // Session switch saves and restores surface, git_keep tab, and diff_keep pick.
    try screen.t.write_text("4");
    try screen.settle();
    app.diff.pick = .uncommitted;
    try app.switch_session("sess-b", .existing);
    try testing.expectEqual(diff_view.Surface.diff, app.diff.surface);
    try testing.expectEqual(git_panel.Tab.status, app.git.tab);
    app.diff.pick = .all;

    // Return to sess-a restores Git surface, Commits tab, and Uncommitted diff pick.
    try app.switch_session("sess-a", .existing);
    try testing.expectEqual(diff_view.Surface.git, app.diff.surface);
    try testing.expectEqual(git_panel.Tab.commits, app.git.tab);
    try testing.expectEqual(diff_view.Pick.uncommitted, app.diff.pick);
}

// no reference test: git grep -n 'Start worktree' a0301b53d -- src/gui src/i18n finds none;
// user feedback replaces the bottom-squeezed card with a full-tab start screen.
test "start view: fills tab without timeline or composer and never clips with 5 sessions" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    const app = &screen.app;
    try testing.expectEqual(null, app.current());
    try testing.expect(!screen.has("Send a prompt to start"));
    try testing.expect(ctx.find_tag("timeline") == null);
    try testing.expect(ctx.find_tag("composer_area") == null);
    try testing.expect(ctx.find_tag("composer") == null);
    try testing.expect(ctx.find_tag("prompt_card") == null);
    try testing.expect(ctx.find_tag("status_more") == null);

    const view = ctx.box_of(ctx.find_tag("start_view").?).?;
    try testing.expect(view.height > 400);

    try app.set_sessions(&.{
        .{ .id = "s_0", .title = "Session zero", .status = .idle },
        .{ .id = "s_1", .title = "Session one", .status = .idle },
        .{ .id = "s_2", .title = "Session two", .status = .idle },
        .{ .id = "s_3", .title = "Session three", .status = .idle },
        .{ .id = "s_4", .title = "Session four", .status = .idle },
    });
    try screen.settle();
    // Open the inline worktree prompt too and verify zero vertical or horizontal clipping.
    try screen.t.click_tag(ctx, "start_worktree");
    try screen.settle();
    const full_view = ctx.box_of(ctx.find_tag("start_view").?).?;
    try testing.expect(full_view.height > 400);
    const window = ctx.metrics.size;
    const tags = [_][]const u8{
        "continue_last",
        "start_session_0",
        "start_session_1",
        "start_session_2",
        "start_session_3",
        "start_session_4",
        "model",
        "access",
        "start_chat",
        "start_worktree",
        "worktree_form",
        "worktree_branch",
        "worktree_create",
        "worktree_cancel",
    };
    for (tags) |tag| {
        const box = ctx.box_of(ctx.find_tag(tag).?).?;
        try testing.expect(box.x >= full_view.x);
        try testing.expect(box.x + box.width <= full_view.x + full_view.width);
        try testing.expect(box.y >= full_view.y);
        try testing.expect(box.y + box.height <= full_view.y + full_view.height);
        try testing.expect(box.x >= 0 and box.x + box.width <= window.width);
        try testing.expect(box.y >= 0 and box.y + box.height <= window.height);
    }

    // Clicking access opens the access picker cleanly within window bounds and selects a mode.
    try screen.t.click_tag(ctx, "access");
    try screen.settle();
    try testing.expect(app.palette.shown);
    try testing.expectEqual(.access, app.palette.level);
    const access_card = ctx.box_of(ctx.find_tag("palette").?).?;
    try testing.expect(access_card.x >= 0 and access_card.x + access_card.width <= window.width);
    try testing.expect(access_card.y >= 0 and access_card.y + access_card.height <= window.height);
    try screen.t.press_key(.down, .{});
    try screen.settle();
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expect(!app.palette.shown);
    const status_file = @import("../../layouts/status/status.zig");
    try testing.expectEqual(
        Intent{ .write_setting = .{ .setting = .{
            .setting = status_file.MODE_SETTING,
            .value = @backingInt(status_file.Mode.read_only),
        } } },
        app.take_intent(),
    );
}

// no reference test: git grep -n 'start_session_0' a0301b53d -- 'src/*_test.odin' finds none.
test "start view: untitled recent session shows New session and active model hides setup banner" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    app.palette.providers.loaded = true;
    app.palette.providers.claude.known = true;
    app.take_setting(.{
        .key = "model",
        .value = .{ .string = "fake/m" },
        .scope = .default,
    });
    try app.set_sessions(&.{
        .{ .id = "s_1234567890abcdef", .title = "", .status = .idle },
    });
    try screen.settle();
    try testing.expect(screen.has("\"New session\""));
    try testing.expect(!screen.has("(empty)"));
    try testing.expect(screen.has("\"m ▾\""));
    try testing.expect(!screen.has("Select model"));
    try testing.expect(!screen.has("No model provider is set up yet"));
}

test "App.create allocates and destroys cleanly without leaks" {
    const app = try App.create(gpa);
    defer app.destroy();
    app.set_project_root("/tmp/ymir");
    try testing.expectEqualStrings("/tmp/ymir", app.project_root());
    try testing.expectEqual(app_file.Pane.sidebar, app.focus);
}

test "start view: worktree base branch picker defaults to current and submits base_ref" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;

    try screen.t.click_tag(ctx, "start_worktree");
    try screen.settle();
    try testing.expect(screen.app.start_worktree.take_branches_refresh());

    screen.app.start_worktree.set_branches("main", &.{
        .{ .name = "main", .current = true, .remote = false },
        .{ .name = "origin/main", .current = false, .remote = true },
        .{ .name = "release/1.0", .current = false, .remote = false },
    });
    try testing.expectEqualStrings("main", screen.app.start_worktree.base_ref());
    try screen.settle();
    try testing.expect(ctx.find_tag("worktree_base_ref") != null);
    try testing.expect(ctx.find_tag("worktree_base_pick") != null);

    try screen.t.click_tag(ctx, "worktree_base_pick");
    try screen.settle();
    try testing.expect(ctx.find_tag("worktree_base_list") != null);
    try screen.t.click_tag(ctx, "worktree_base_opt_1");
    try screen.settle();
    try testing.expectEqualStrings("origin/main", screen.app.start_worktree.effective_base_ref().?);
    try testing.expect(ctx.find_tag("worktree_base_list") == null);

    try screen.t.click_tag(ctx, "worktree_branch");
    try screen.t.write_text("feat/wt-base");
    try screen.settle();
    try screen.t.click_tag(ctx, "worktree_create");
    try screen.settle();
    try testing.expectEqual(Intent.start_worktree, screen.app.take_intent());
    try testing.expectEqualStrings("feat/wt-base", screen.app.start_worktree.branch());
    try testing.expectEqualStrings("origin/main", screen.app.start_worktree.effective_base_ref().?);
}

test "start view: existing project worktrees exclude main and emit open_worktree intent" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;

    screen.app.start_worktree.set_worktrees(&.{
        .{ .path = "/repo", .branch = "main", .is_main = true },
        .{
            .path = "/repo-feat-a",
            .branch = "feat/a",
            .is_main = false,
            .dirty = true,
            .ahead = 2,
            .behind = 1,
        },
        .{ .path = "/repo-feat-b", .branch = "feat/b", .is_main = false },
    });
    try testing.expectEqual(@as(usize, 2), screen.app.start_worktree.worktree_items().len);
    try screen.settle();
    try testing.expect(ctx.find_tag("start_worktrees") != null);
    try testing.expect(screen.has("feat/a"));
    try testing.expect(screen.has("dirty · ↑2 ↓1"));
    try testing.expect(screen.has("feat/b"));

    try screen.t.click_tag(ctx, "start_worktree_open_0");
    try screen.settle();
    try testing.expectEqual(Intent{ .open_worktree = 0 }, screen.app.take_intent());
}
test "home hub: two-column >= 860 px, single-column below, projects focus without runner" {
    const start_view = @import("start_view.zig");
    const sidebar = @import("../../layouts/sidebar/sidebar.zig");

    try testing.expect(start_view.is_two_column(860, 1));
    try testing.expect(!start_view.is_two_column(859, 1));
    try testing.expect(start_view.is_two_column(1720, 2));
    try testing.expect(!start_view.is_two_column(1718, 2));

    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;

    app.set_project_root("/repo/main-proj");
    app.set_project("main-proj");
    app.side.projects[0].name.set("main-proj");
    app.side.projects[0].cwd.set("/repo/main-proj");
    app.side.projects[0].branch.set("main");
    const second_idx = try sidebar.add_project_group(app, "/repo/second-proj");
    app.side.projects[second_idx].branch.set("feat/hub");
    // Centered Home Hub renders the project pill bar, hero tray, and main column.
    if (app.panels.shown(.right)) app.panels.toggle(.right);
    try screen.settle();

    try testing.expect(ctx.find_tag("home_projects_col") != null);
    try testing.expect(ctx.find_tag("home_main_col") != null);
    try testing.expect(ctx.find_tag("home_location_tray") != null);
    try testing.expect(ctx.find_tag("home_open_folder") != null);
    try testing.expect(ctx.find_tag("home_quick") != null);
    // The accent fill is too dark for an icon on the selected pill.
    try testing.expectEqual(.accent_text, try screen.icon_color("home_project_0"));
    try testing.expectEqual(.muted, try screen.icon_color("home_project_1"));
    try testing.expectEqual(.muted, try screen.icon_color("home_no_project"));
    try screen.t.click_tag(ctx, "home_project_1");
    try screen.settle();
    try testing.expectEqualStrings("/repo/second-proj", app.project_root());
    try testing.expectEqualStrings("second-proj", app.project_name());
    try testing.expectEqual(null, app.current());
    try testing.expectEqual(Intent.none, app.take_intent());

    // Clicking "Open folder" requests the native folder picker without creating a session.
    try screen.t.click_tag(ctx, "home_open_folder");
    try screen.settle();
    try testing.expect(app.take_folder_picker());
    try testing.expectEqual(null, app.current());
    try testing.expectEqual(Intent.none, app.take_intent());

    // Narrow (< 860 px center): keeps the centered Home Hub cleanly without overflow.
    screen.t.deinit();
    screen.t = .init(gpa, .pixels(.{ .width = 760, .height = 900 }, 1));
    try screen.settle();
    try testing.expect(ctx.find_tag("home_main_col") != null);
    try testing.expect(ctx.find_tag("home_projects_col") != null);
}

test "home hub: day grouping, inline session search filter, and Esc start-phase rollback" {
    const start_view = @import("start_view.zig");
    const now: i64 = 1_760_000_000; // arbitrary UTC timestamp
    try testing.expectEqual(start_view.DayGroup.today, start_view.day_group(now, now - 60, 0));
    try testing.expectEqual(
        start_view.DayGroup.yesterday,
        start_view.day_group(now, now - std.time.s_per_day, 0),
    );
    try testing.expectEqual(
        start_view.DayGroup.earlier,
        start_view.day_group(now, now - 3 * std.time.s_per_day, 0),
    );

    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;

    app.side.now_s = now;
    try app.set_sessions(&.{
        .{ .id = "s0", .title = "Alpha today task", .status = .idle },
        .{ .id = "s1", .title = "Beta yesterday task", .status = .idle },
        .{ .id = "s2", .title = "Gamma older task", .status = .idle },
    });
    app.sessions.items[0].active_s = now - 120;
    app.sessions.items[1].active_s = now - std.time.s_per_day;
    app.sessions.items[2].active_s = now - 5 * std.time.s_per_day;
    try screen.settle();

    try testing.expect(ctx.find_tag("home_day_today") != null);
    try testing.expect(ctx.find_tag("home_day_yesterday") != null);
    try testing.expect(ctx.find_tag("home_day_earlier") != null);

    // Inline search narrows to matching session only.
    try screen.t.click_tag(ctx, "home_session_search");
    try screen.t.write_text("Beta");
    try screen.settle();
    try testing.expect(ctx.find_tag("start_session_1") != null);
    try testing.expect(ctx.find_tag("start_session_0") == null);
    try testing.expect(ctx.find_tag("start_session_2") == null);

    // Clicking Start chat enters optimistic start phase, and Esc rolls it back cleanly.
    try screen.t.click_tag(ctx, "start_chat");
    try screen.settle();
    try testing.expectEqual(start_view.StartPhase.starting_session, app.start_worktree.start_phase);
    try testing.expect(ctx.find_tag("home_start_phase") != null);
    try testing.expect(screen.has("Starting session…"));
    try testing.expectEqual(Intent.start_chat, app.intent);

    try screen.t.press_key(.escape, .{});
    try screen.settle();
    try testing.expectEqual(start_view.StartPhase.idle, app.start_worktree.start_phase);
    try testing.expectEqual(Intent.none, app.take_intent());
    try testing.expectEqual(null, app.current());
}

test "first run empty timeline: shows project, no-provider notice, and opens Providers" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;

    app.set_project("launch");
    try app.switch_session("s_empty", .created);
    app.palette.providers.loaded = true;
    app.palette.providers.claude.known = true;
    try screen.settle();

    try testing.expect(screen.has("launch"));
    try testing.expect(screen.has("Send a prompt to start"));
    try testing.expect(screen.has("No model provider is set up yet"));
    try testing.expect(ctx.find_tag("first_setup") != null);

    try screen.t.click_tag(ctx, "first_setup");
    try screen.settle();
    try testing.expect(app.settings_window.shown);
    try testing.expectEqual(.providers, app.settings_window.schema_page);
    try testing.expectEqual(.composer, app.focus);
}

test "home hub: draft composer submits on Enter, No project toggle hides worktree and keeps draft" {
    const start_view = @import("start_view.zig");
    const sidebar = @import("../../layouts/sidebar/sidebar.zig");

    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;

    app.set_project_root("/repo/main-proj");
    app.set_project("main-proj");
    app.side.projects[0].name.set("main-proj");
    app.side.projects[0].cwd.set("/repo/main-proj");
    _ = try sidebar.add_project_group(app, "/repo/second-proj");
    if (app.panels.shown(.right)) app.panels.toggle(.right);
    try screen.settle();

    try testing.expect(ctx.find_tag("home_draft_composer") != null);
    try testing.expect(ctx.find_tag("home_no_project") != null);
    try testing.expect(ctx.find_tag("start_worktree") != null);

    // Typing in the Home Hub draft composer creates no session and no intent (lesson 128).
    try screen.t.click_tag(ctx, "home_draft_composer");
    try screen.t.write_text("Explain this error");
    try screen.settle();
    try testing.expectEqualStrings("Explain this error", app.start_worktree.draft());
    try testing.expectEqual(null, app.current());
    try testing.expectEqual(Intent.none, app.take_intent());

    // Switching to "No project" keeps the typed draft, hides Start worktree, and spawns no runner.
    try screen.t.click_tag(ctx, "home_no_project");
    try screen.settle();
    try testing.expect(app.start_worktree.no_project);
    try testing.expectEqual(.accent_text, try screen.icon_color("home_no_project"));
    try testing.expectEqual(.muted, try screen.icon_color("home_project_0"));
    try testing.expectEqualStrings("Explain this error", app.start_worktree.draft());
    try testing.expect(ctx.find_tag("start_worktree") == null);
    try testing.expect(screen.has("No project"));
    try testing.expectEqual(null, app.current());
    try testing.expectEqual(Intent.none, app.take_intent());

    // Pressing Enter in the draft composer submits start_chat with the draft preserved.
    try screen.t.click_tag(ctx, "home_draft_composer");
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.start_chat, app.take_intent());
    try testing.expectEqual(start_view.StartPhase.starting_session, app.start_worktree.start_phase);
    try testing.expect(app.start_worktree.no_project);
    try testing.expectEqualStrings("Explain this error", app.start_worktree.draft());
}

test "sidebar new session buttons open Home Hub without swallowing project_new clicks" {
    const sidebar = @import("../../layouts/sidebar/sidebar.zig");

    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    const ctx = screen.ctx;

    app.set_project_root("/repo/alpha");
    app.set_project("alpha");
    app.side.projects[0].name.set("alpha");
    app.side.projects[0].cwd.set("/repo/alpha");
    const beta = try sidebar.add_project_group(app, "/repo/beta");
    try app.set_project_sessions(&.{
        .{ .id = "s_alpha", .title = "Alpha chat", .status = .idle },
    }, 0);
    try app.set_project_sessions(&.{
        .{ .id = "s_beta", .title = "Beta chat", .status = .idle },
    }, beta);
    try app.set_current("s_alpha");
    if (!app.panels.shown(.left)) app.panels.toggle(.left);
    try screen.settle();
    try testing.expect(ctx.find_tag("start_view") == null);

    // Clicking the top sidebar New session button opens the Home Hub without creating.
    try screen.t.click_tag(ctx, "side_new_session");
    try screen.settle();
    try testing.expectEqual(null, app.current());
    try testing.expectEqual(Intent.open_hub, app.take_intent());
    try testing.expect(ctx.find_tag("start_view") != null);
    try testing.expect(ctx.find_tag("home_no_project") != null);

    // Return to s_alpha, then hover project_1 and click its project_new button.
    try app.set_current("s_alpha");
    try screen.settle();
    try screen.t.move_to(ctx, "project_1");
    try screen.settle();
    try testing.expect(ctx.find_tag("project_new") != null);
    try screen.t.click_tag(ctx, "project_new");
    try screen.settle();
    try testing.expectEqual(null, app.current());
    try testing.expectEqual(Intent.open_hub, app.take_intent());
    try testing.expectEqualStrings("/repo/beta", app.project_root());
    try testing.expect(!app.start_worktree.no_project);
    try testing.expect(ctx.find_tag("start_view") != null);
}

test "home hub: worktree list load state does not re-request across redraws while in flight" {
    const start_view = @import("start_view.zig");

    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;

    app.set_project_root("/repo/main-proj");
    app.set_project("main-proj");
    try screen.settle();

    try testing.expectEqual(start_view.LoadState.requested, app.start_worktree.list_state);
    try testing.expect(app.start_worktree.wants_list_refresh());
    try testing.expect(app.start_worktree.take_list_refresh());
    try testing.expectEqual(start_view.LoadState.loading, app.start_worktree.list_state);
    try testing.expect(!app.start_worktree.wants_list_refresh());

    // Redrawing Home Hub repeatedly while the RPC is in flight must not re-request it.
    try screen.settle();
    try screen.settle();
    try testing.expectEqual(start_view.LoadState.loading, app.start_worktree.list_state);
    try testing.expect(!app.start_worktree.wants_list_refresh());
    try testing.expect(!app.start_worktree.take_list_refresh());

    // A disconnect resets in-flight loads back to idle so the next Home Hub draw reloads once.
    app.start_worktree.cancel_inflight_loads();
    try testing.expectEqual(start_view.LoadState.idle, app.start_worktree.list_state);
    try screen.settle();
    try testing.expectEqual(start_view.LoadState.requested, app.start_worktree.list_state);

    // Completing the load moves to loaded and stays quiet on subsequent frames.
    try testing.expect(app.start_worktree.take_list_refresh());
    app.start_worktree.set_worktrees(&.{});
    try testing.expectEqual(start_view.LoadState.loaded, app.start_worktree.list_state);
    try screen.settle();
    try testing.expectEqual(start_view.LoadState.loaded, app.start_worktree.list_state);
    try testing.expect(!app.start_worktree.wants_list_refresh());
}

test "home hub: a long prompt is kept, and a cut at the limit is told" {
    const limit = @import("start_view.zig").DRAFT_BYTES_MAX;
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const app = &screen.app;
    app.set_project_root("/repo/main-proj");
    app.set_project("main-proj");
    try screen.settle();
    try screen.t.click_tag(screen.ctx, "home_draft_composer");

    const long = try gpa.alloc(u8, 64 * 1024 + 1);
    defer gpa.free(long);
    @memset(long, 'x');
    try screen.t.paste(long[0 .. long.len - 1]);
    try screen.settle();
    try testing.expectEqual(long.len - 1, app.start_worktree.draft().len);
    try testing.expectEqual(long.len - 1, limit);
    try testing.expectEqual(0, app.toasts.count);

    try screen.t.write_text("y");
    try screen.settle();
    try testing.expectEqual(1, app.toasts.count);
    try testing.expect(std.mem.find(u8, app.toasts.items()[0].text(), "64 KiB") != null);

    app.start_worktree.clear_draft();
    app.toasts.remove(0);
    try screen.settle();
    try screen.t.paste(long);
    try screen.settle();
    try testing.expectEqual(limit, app.start_worktree.draft().len);
    try testing.expectEqual(1, app.toasts.count);
}

test "home hub: a quick start fills the draft without a session, then leaves the page" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    const ctx = screen.ctx;
    const prompt = &screen.app.start_worktree;
    try testing.expect(try screen.in_start_view("home_quick_tour"));
    const first = ctx.box_of(ctx.find_tag("home_quick_tour").?).?;
    const last = ctx.box_of(ctx.find_tag("home_quick_tests").?).?;
    try testing.expectEqual(first.y, last.y);
    try testing.expectApproxEqAbs(first.width, last.width, 1);
    try screen.t.click_tag(ctx, "home_quick_review");
    try screen.settle();
    try testing.expect(std.mem.startsWith(u8, prompt.draft(), "Review the uncommitted changes."));
    try testing.expectEqual(Intent.none, screen.app.take_intent());
    try testing.expect(ctx.find_tag("home_quick") == null);
    // Enter starts the chat: the focus is in the draft.
    try screen.t.press_key(.enter, .{});
    try screen.settle();
    try testing.expectEqual(Intent.start_chat, screen.app.take_intent());
}

test "home hub workbench v2: 820px max column, hero subtitle, and profile lock badge on pill" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    screen.app.side.projects[0].set_profile("prod", true);
    try screen.settle();
    const ctx = screen.ctx;
    const col = ctx.box_of(ctx.find_tag("home_main_col") orelse return error.NoCol).?;
    try testing.expectApproxEqAbs(@as(f32, 820), col.width, 1);
    try testing.expect(ctx.find_tag("home_hero_subtitle") != null);
    try testing.expect(ctx.find_tag("home_project_lock_0") != null);
    try testing.expect(screen.has("Open folder…"));
}
