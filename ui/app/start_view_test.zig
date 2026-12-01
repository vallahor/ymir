//! The start view of a project without a session (lesson 128, a difference from the reference
//! that the user approved): the model picker with its thinking band, the access chip, Start
//! chat and Start worktree. No composer shows until a session exists.

const std = @import("std");
const ymui = @import("ymui");
const app_file = @import("app.zig");

const testing = std.testing;
const Testing = ymui.testing.Testing;
const Context = ymui.Context;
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
    try testing.expect(screen.has("\"(empty)\""));
    try testing.expect(!screen.has("\"Sixth\""));
    try screen.t.click_tag(screen.ctx, "start_session_2");
    try screen.settle();
    try testing.expectEqual(Intent{ .open = 2 }, screen.app.take_intent());
    try screen.t.click_tag(screen.ctx, "continue_last");
    try screen.settle();
    try testing.expectEqual(Intent{ .open = 1 }, screen.app.take_intent());
}

// reference: src/gui/app_security.odin:131 (mode_set: with no agent the mode is kept for the
// next start). The start view's access chip opens the access menu of the project's draft.
test "start view: the access chip opens the security choice before the start" {
    var screen: Screen = .{};
    try screen.init();
    defer screen.deinit();
    try testing.expect(screen.has("\"Auto · sandbox ▾\""));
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
    const diff_view = @import("diff_view.zig");
    const git_panel = @import("git_panel.zig");

    try app.switch_session("sess-a", .existing);
    app.git.set_branch("feat", false, 0, 0, false);
    try app.git.set_files(&.{
        .{ .path = "a.txt", .status = .modified, .working = true },
    });
    try screen.settle();

    // Open "+" launcher and select Git ("G").
    try screen.t.click_tag(ctx, "center_plus");
    try screen.settle();
    try testing.expect(ctx.find_tag("view_git") != null);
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
