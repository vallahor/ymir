//! Unit and headless draw tests for `git_panel.zig` and `diff_view.zig` staging/view_keep.

const std = @import("std");
const titan = @import("titan");
const git_panel = @import("git_panel.zig");
const diff_view = @import("../diff/diff_view.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Context = titan.Context;
const Testing = titan.testing.Testing;

const Harness = struct {
    panel: git_panel.Panel,
    ctx: *Context,
    t: Testing,

    fn init(h: *Harness) !void {
        h.panel = git_panel.Panel.init(gpa);
        errdefer h.panel.deinit();
        h.ctx = try Context.create(gpa, .window);
        errdefer h.ctx.destroy(gpa);
        h.t = Testing.init(gpa, .pixels(.{ .width = 640, .height = 800 }, 1));
    }

    fn deinit(h: *Harness) void {
        h.t.deinit();
        h.ctx.destroy(gpa);
        h.panel.deinit();
    }

    fn draw(h: *Harness) !void {
        const Draw = struct {
            panel: *git_panel.Panel,
            pub fn run(self: *@This(), ctx: *Context) titan.context.Error!void {
                try self.panel.draw(ctx, 640);
            }
        };
        var d = Draw{ .panel = &h.panel };
        _ = try h.t.settle(h.ctx, &d);
    }

    fn click(h: *Harness, tag: []const u8) !void {
        try h.t.click_tag(h.ctx, tag);
        try h.draw();
    }

    /// Turns the wheel over the tab body; one event moves the list by at most 1024 lines.
    fn wheel(h: *Harness, lines: f32) !void {
        const body = try h.box("git_panel_body");
        var rest = lines;
        while (rest != 0) {
            const delta = std.math.clamp(rest, -1000, 1000);
            rest -= delta;
            try h.t.push(.{ .wheel = .{
                .position = body.center(),
                .delta = .{ .x = 0, .y = delta },
            } });
        }
        try h.draw();
    }

    fn box(h: *const Harness, tag: []const u8) !titan.metrics.Rect {
        const id = h.ctx.find_tag(tag) orelse return error.TagNotFound;
        return h.ctx.box_of(id) orelse error.TagNotFound;
    }

    /// The last element with `tag` that has its center in the list.
    fn last_box(h: *const Harness, tag: []const u8) ?titan.metrics.Rect {
        const list = h.box("git_lines") catch return null;
        var found: ?titan.metrics.Rect = null;
        for (h.ctx.tags.items) |item| {
            const item_tag = h.ctx.tag_of(item.id) orelse continue;
            if (!std.mem.eql(u8, item_tag, tag)) continue;
            const item_box = h.ctx.box_of(item.id) orelse continue;
            if (list.contains(item_box.center())) found = item_box;
        }
        return found;
    }

    fn click_last(h: *Harness, tag: []const u8) !void {
        const found = h.last_box(tag) orelse return error.TagNotFound;
        try h.t.click(found.center());
        try h.draw();
    }

    fn rows_drawn(h: *const Harness) u32 {
        var count: u32 = 0;
        for (h.ctx.tags.items) |item| {
            const tag = h.ctx.tag_of(item.id) orelse continue;
            const row = std.mem.eql(u8, tag, "git_status_file") or
                std.mem.eql(u8, tag, "git_working_file") or
                std.mem.eql(u8, tag, "git_staged_file");
            if (row) count += 1;
        }
        return count;
    }

    fn shows(h: *Harness, needle: []const u8) bool {
        return std.mem.find(u8, h.t.recorded(), needle) != null;
    }
    fn shows_tagged_wrapped(h: *const Harness, tag: []const u8, needle: []const u8) !bool {
        var joined: std.ArrayList(u8) = .empty;
        defer joined.deinit(gpa);
        for (h.ctx.commands.items) |cmd| {
            if (cmd.kind != .text or cmd.data == .none) continue;
            const d = h.ctx.data.items[@backingInt(cmd.data)];
            if (d.tag.len == 0) continue;
            const cmd_tag = h.ctx.text.items[d.tag.start..][0..d.tag.len];
            if (!std.mem.eql(u8, cmd_tag, tag)) continue;
            if (joined.items.len > 0) try joined.append(gpa, ' ');
            const span = cmd.kind.text.text;
            try joined.appendSlice(gpa, h.ctx.text.items[span.start..][0..span.len]);
        }
        return std.mem.find(u8, joined.items, needle) != null;
    }
};

// reference: src/gui/app_git_panel.odin:35-60
test "git_panel: merge_files merges staged and working changes sorted by path" {
    const staged = [_]git_panel.StatInput{
        .{ .path = "b.txt", .status = .modified, .add = 2, .del = 1 },
        .{ .path = "new.md", .status = .added, .add = 5, .del = 0 },
    };
    const working = [_]git_panel.StatInput{
        .{ .path = "b.txt", .status = .modified, .add = 3, .del = 0 },
        .{ .path = "a.txt", .status = .modified, .add = 1, .del = 1 },
    };
    const merged = try git_panel.merge_files(gpa, &staged, &working, false);
    defer gpa.free(merged);

    try testing.expectEqual(@as(usize, 3), merged.len);
    try testing.expectEqualStrings("a.txt", merged[0].path);
    try testing.expect(!merged[0].staged and merged[0].working);
    try testing.expectEqualStrings("b.txt", merged[1].path);
    try testing.expect(merged[1].staged and merged[1].working);
    try testing.expectEqual(@as(u32, 5), merged[1].add);
    try testing.expectEqual(@as(u32, 1), merged[1].del);
    try testing.expectEqualStrings("new.md", merged[2].path);
    try testing.expect(merged[2].staged and !merged[2].working);
}

// reference: src/gui/app_git_tabs.odin:836-1065
test "git_panel: stage, unstage, hunk actions and discard confirm" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("feat", false, 0, 0, true);
    h.panel.set_tab(.files);
    const hunks = [_]git_panel.Hunk{
        .{ .header = "@@ -1,3 +1,4 @@", .preview = "+LINE THREE", .staged = false },
    };
    try h.panel.set_files(&.{
        .{ .path = "a.txt", .working = true, .hunks = &hunks },
        .{ .path = "b.txt", .staged = true, .working = false },
    });

    try h.draw();
    try testing.expect(h.shows("Staged changes (1)"));
    try testing.expect(h.shows("Changes (1)"));
    try testing.expect(h.shows("Stage all"));
    try testing.expect(h.shows("Unstage all"));

    try h.click("git_stage_btn");
    const act1 = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("a.txt", act1.stage_file);

    try h.click("git_unstage_btn");
    const act2 = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("b.txt", act2.unstage_file);

    // Expand a.txt to reveal its hunk and click Stage hunk
    try h.click("git_working_file");
    try testing.expect(h.shows("Stage hunk"));
    try h.click("git_stage_hunk");
    const act3 = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("a.txt", act3.stage_hunk.path);
    try testing.expectEqual(@as(u32, 0), act3.stage_hunk.hunk);

    // Discard asks confirmation first, Esc cancels it
    try h.click("git_discard_btn");
    try testing.expect(h.shows("Discard changes to a.txt?"));
    try testing.expect(h.panel.handle_key(.{ .code = .escape }));
    try testing.expectEqual(git_panel.Confirm.none, h.panel.confirm);
}

test "git_panel: file rows show the status and the line counts of the file" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.panel.set_branch("feat", false, 0, 0, true);
    h.panel.set_tab(.files);
    try h.panel.set_files(&.{
        .{ .path = "a.txt", .status = .deleted, .del = 41, .working = true },
        .{ .path = "both.txt", .add = 73, .staged = true, .working = true },
    });
    try h.draw();
    try testing.expect(h.shows("\"D\""));
    try testing.expect(h.shows("\"M\""));
    try testing.expect(h.shows("-41"));
    // One total covers both halves of the file, so neither section row claims it.
    try testing.expect(!h.shows("+73"));
    // The first file row is the staged half of `both.txt`.
    const pill = try h.box("git_file_status");
    const unstage = try h.box("git_unstage_btn");
    try testing.expect(pill.width > 0 and pill.x + pill.width <= unstage.x);
}

// reference: src/gui/app_git_panel.odin:200-205
test "git_panel: commit composer validates message, staged count, amend and push" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("main", false, 1, 0, true);
    h.panel.set_tab(.files);
    try h.panel.set_files(&.{
        .{ .path = "a.txt", .staged = true },
        .{ .path = "b.txt", .staged = true },
    });

    try h.draw();
    try testing.expect(h.shows("Commit 2 files"));
    try testing.expect(h.shows("Push ↑1"));

    // Empty message is refused
    try testing.expect(!h.panel.submit_commit());
    try testing.expectEqualStrings("Write a commit message first", h.panel.last_toast.?);

    // Non-empty message commits
    h.panel.set_commit_msg("Add things");
    try testing.expect(h.panel.submit_commit());
    const act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Add things", act.commit.message);
    try testing.expect(!act.commit.amend);

    // Amend allowed even with 0 staged files
    try h.panel.set_files(&.{});
    h.panel.amend = true;
    try testing.expect(h.panel.submit_commit());
    const act2 = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expect(act2.commit.amend);
}

// reference: src/gui/app_git_tabs.odin:1103-1235
test "git_panel: branches list, checkout and delete confirmation" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("main", false, 0, 0, true);
    h.panel.set_tab(.branches);
    try h.panel.set_branches(&.{
        .{ .name = "main", .current = true },
        .{ .name = "older", .current = false },
        .{ .name = "origin/far", .remote = true },
    });

    try h.draw();
    try testing.expect(h.shows("main"));
    try testing.expect(h.shows("older"));
    try testing.expect(h.shows("origin/far"));

    // Open remote branch and checkout
    h.panel.toggle_open("b", "origin/far");
    try h.draw();
    try h.click("git_br_checkout");
    const act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("origin/far", act.checkout_branch);

    // Open local branch and delete requires confirmation
    h.panel.toggle_open("b", "origin/far");
    h.panel.toggle_open("b", "older");
    try h.draw();
    try h.click("git_br_delete");
    try testing.expect(h.shows("Delete branch older? Unmerged commits on it are lost."));
    try h.click("git_confirm_yes");
    const del_act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("older", del_act.delete_branch);
}

// reference: src/gui/app_commits.odin:249-310
test "git_panel: commits list, cherry-pick and conflict op banner" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("main", false, 0, 0, true);
    h.panel.op_state = .cherry_picking;
    h.panel.unmerged_count = 1;
    h.panel.set_tab(.commits);
    try h.panel.set_commits(&.{
        .{ .hash = "abc123456789", .short = "abc1234", .subject = "add f1 file" },
    }, false);

    h.panel.toggle_open("c", "abc123456789");
    try h.draw();
    try testing.expect(h.shows("Cherry-pick in progress"));
    try testing.expect(h.shows("Resolve with agent"));
    try testing.expect(h.shows("add f1 file"));
    try testing.expect(h.shows("Cherry-pick"));

    try h.click("git_cm_cherry");
    const act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("abc123456789", act.cherry_pick);
}

// reference: src/gui/app_git_tabs.odin:1455-1560
test "git_panel: stash create, apply, pop and drop confirmation" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("main", false, 0, 0, true);
    h.panel.set_tab(.stash);
    try h.panel.set_stashes(&.{
        .{ .ref = "stash@{0}", .message = "WIP on main" },
    });

    h.panel.toggle_open("z", "stash@{0}");
    try h.draw();
    try testing.expect(h.shows("Untracked files"));
    try testing.expect(h.shows("Staged only"));
    try testing.expect(h.shows("Keep index"));
    try testing.expect(h.shows("Apply"));
    try testing.expect(h.shows("Pop"));
    try testing.expect(h.shows("Drop"));

    try h.click("git_stash_pop");
    const pop_act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("stash@{0}", pop_act.stash_pop);

    try h.click("git_stash_drop");
    try testing.expect(h.shows("Drop stash@{0}? Its changes are lost."));
    try h.click("git_confirm_yes");
    const drop_act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("stash@{0}", drop_act.stash_drop);
}

// reference: src/gui/app_panel_keep_test.odin:17-52
test "git_panel: view_keep saves and restores per-session tab and DiffView state" {
    var panel = git_panel.Panel.init(gpa);
    defer panel.deinit();

    var keep_a: git_panel.Keep = .{};
    var keep_b: git_panel.Keep = .{};

    panel.set_tab(.commits);
    panel.set_commit_msg("draft msg");
    panel.toggle_open("c", "deadbeef");
    panel.save_keep(&keep_a);

    // Unseen session resets to Status tab
    panel.load_keep(&keep_b);
    try testing.expectEqual(git_panel.Tab.status, panel.tab);
    try testing.expectEqualStrings("", panel.commit_msg());
    try testing.expect(!panel.is_open("c", "deadbeef"));

    // Returning to session A restores Commits tab and draft
    panel.load_keep(&keep_a);
    try testing.expectEqual(git_panel.Tab.commits, panel.tab);
    try testing.expectEqualStrings("draft msg", panel.commit_msg());
    try testing.expect(panel.is_open("c", "deadbeef"));

    // DiffView PanelKeep preserves pick, picked_file, and open states
    var dv: diff_view.DiffView = .{ .gpa = gpa };
    defer dv.clear();
    try dv.load(&.{
        .{ .path = "x.zig", .add = 1, .del = 0, .patch = "" },
    }, "feat", "main");
    dv.pick = .uncommitted;
    dv.files[0].open = false;
    dv.picked_file = 0;

    var pk1: diff_view.PanelKeep = .{};
    dv.save_keep(&pk1, 300, 2000);

    dv.pick = .all;
    dv.files[0].open = true;
    dv.picked_file = null;

    dv.load_keep(&pk1);
    try testing.expectEqual(diff_view.Pick.uncommitted, dv.pick);
    try testing.expect(!dv.files[0].open);
    try testing.expectEqual(@as(?u32, 0), dv.picked_file);
    try testing.expectEqual(@as(f32, 300), pk1.scroll);
    try testing.expect(pk1.scroll_h >= 2000);
}

/// The frame draws the loader circle of the kit at one of its quarter turns.
fn spins(frame: []const u8) bool {
    for (titan.components.Spinner.GLYPHS) |glyph| {
        if (std.mem.find(u8, frame, glyph) != null) return true;
    }
    return false;
}

test "git_panel: every tab shows loading spinner or EmptyState, never empty text while loading" {
    const Case = struct {
        tab: git_panel.Tab,
        loading_tag: []const u8,
        empty_tag: []const u8,
        empty_text: []const u8,
        fetch_tag: ?[]const u8,
    };
    const cases = [_]Case{
        .{
            .tab = .status,
            .loading_tag = "git_status_loading",
            .empty_tag = "git_status_empty",
            .empty_text = git_panel.Strings.no_changes,
            .fetch_tag = "git_status_empty_fetch",
        },
        .{
            .tab = .files,
            .loading_tag = "git_files_loading",
            .empty_tag = "git_files_empty",
            .empty_text = git_panel.Strings.no_changes,
            .fetch_tag = "git_files_empty_fetch",
        },
        .{
            .tab = .branches,
            .loading_tag = "git_branches_loading",
            .empty_tag = "git_branches_empty",
            .empty_text = git_panel.Strings.no_branches,
            .fetch_tag = null,
        },
        .{
            .tab = .commits,
            .loading_tag = "git_commits_loading",
            .empty_tag = "git_commits_empty",
            .empty_text = git_panel.Strings.no_commits,
            .fetch_tag = "git_commits_empty_fetch",
        },
        .{
            .tab = .stash,
            .loading_tag = "git_stash_loading",
            .empty_tag = "git_stash_empty",
            .empty_text = git_panel.Strings.no_stashes,
            .fetch_tag = null,
        },
    };
    const widths = [_]f32{ 320, 640 };
    for (widths) |w| {
        var h: Harness = undefined;
        try h.init();
        defer h.deinit();
        h.t.frame_metrics = .pixels(.{ .width = w, .height = 800 }, 1);

        // No-repo loading vs EmptyState.
        h.panel.loading = true;
        try h.draw();
        try testing.expect(h.ctx.find_tag("git_loading") != null);
        try testing.expect(h.ctx.find_tag("git_no_repo") == null);
        h.panel.loading = false;
        try h.draw();
        try testing.expect(h.ctx.find_tag("git_no_repo") != null);
        try testing.expect(h.shows(git_panel.Strings.no_repo));

        h.panel.set_branch("main", false, 0, 0, true);
        for (cases) |c| {
            h.panel.set_tab(c.tab);
            h.panel.loading = true;
            try h.draw();
            try testing.expect(h.ctx.find_tag(c.loading_tag) != null);
            try testing.expect(spins(h.t.recorded()));
            try testing.expect(h.ctx.find_tag(c.empty_tag) == null);
            try testing.expect(!h.shows(c.empty_text));

            h.panel.loading = false;
            try h.draw();
            const empty_box = h.ctx.box_of(h.ctx.find_tag(c.empty_tag).?).?;
            try testing.expect(empty_box.width > 0);
            try testing.expect(h.ctx.find_tag(c.loading_tag) == null);
            try testing.expect(!spins(h.t.recorded()));
            try testing.expect(h.shows(c.empty_text));
            if (c.fetch_tag) |ftag| {
                try h.click(ftag);
                try testing.expectEqual(git_panel.Action.fetch, h.panel.take_action().?);
            }
        }
    }
}

test "git_panel: Worktrees tab lists entries, badges, open, merge, and dirty force remove" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("main", false, 0, 0, true);
    try h.panel.set_worktrees(&.{
        .{
            .path = "/repo",
            .branch = "main",
            .head = "aaaaaaa",
            .is_current = true,
            .is_main = true,
        },
        .{
            .path = "/repo-feat-clean",
            .branch = "feat/clean",
            .head = "bbbbbbb",
            .ahead = 2,
            .behind = 1,
        },
        .{
            .path = "/repo-feat-dirty",
            .branch = "feat/dirty",
            .head = "ccccccc",
            .dirty = true,
        },
    });

    // Digit '6' switches to the Worktrees tab and requests a refresh.
    try testing.expect(h.panel.handle_key(.{ .code = .codepoint, .codepoint = '6' }));
    try testing.expectEqual(git_panel.Tab.worktrees, h.panel.tab);
    try testing.expect(h.panel.take_worktrees_refresh());

    try h.draw();
    try testing.expect(h.shows("Worktrees"));
    try testing.expect(h.shows("role=small color=muted \"3\""));
    try testing.expect(h.shows("feat/clean"));
    try testing.expect(h.shows("↑2 ↓1"));
    try testing.expect(h.shows("feat/dirty"));
    try testing.expect(h.shows("dirty"));
    try testing.expect(h.ctx.find_tag("git_wt_dirty_2") != null);
    try testing.expect(h.ctx.find_tag("git_wt_ab_1") != null);

    // Open emits open_worktree for the chosen worktree path.
    try h.click("git_wt_open_1");
    const open_act = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/repo-feat-clean", open_act.open_worktree);

    // Merge opens confirmation with both Merge and Merge & remove.
    try h.click("git_wt_merge_1");
    try testing.expectEqual(git_panel.Confirm.merge_worktree, h.panel.confirm);
    try testing.expect(h.shows("Merge branch feat/clean into the main branch?"));
    try h.click("git_confirm_merge_remove");
    const merge_rm = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("feat/clean", merge_rm.merge_worktree.branch);
    try testing.expect(merge_rm.merge_worktree.remove_after);

    // Confirming Merge without remove keeps remove_after = false.
    try h.click("git_wt_merge_1");
    try h.click("git_confirm_yes");
    const merge_only = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("feat/clean", merge_only.merge_worktree.branch);
    try testing.expect(!merge_only.merge_worktree.remove_after);

    // Remove on clean worktree asks standard confirm (force = false).
    try h.click("git_wt_remove_1");
    try testing.expectEqual(git_panel.Confirm.remove_tree, h.panel.confirm);
    try h.click("git_confirm_yes");
    const rm_clean = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/repo-feat-clean", rm_clean.remove_worktree.path);
    try testing.expect(!rm_clean.remove_worktree.force);

    // Remove on dirty worktree asks force confirmation (force = true).
    try h.click("git_wt_remove_2");
    try testing.expectEqual(git_panel.Confirm.force_remove_tree, h.panel.confirm);
    const strip_id = h.ctx.find_tag("git_confirm_strip") orelse return error.TestUnexpectedResult;
    const strip_box = h.ctx.box_of(strip_id) orelse return error.TestUnexpectedResult;
    try testing.expect(strip_box.width <= 640);
    try testing.expect(try h.shows_tagged_wrapped(
        "git_confirm_msg",
        "has uncommitted changes. Force remove?",
    ));
    try h.click("git_confirm_yes");
    const rm_dirty = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("/repo-feat-dirty", rm_dirty.remove_worktree.path);
    try testing.expect(rm_dirty.remove_worktree.force);

    // Refresh emits refresh_worktrees.
    try h.click("git_wt_refresh");
    try testing.expectEqual(git_panel.Action.refresh_worktrees, h.panel.take_action().?);
}
// no reference test: docs/design/gui-audit/kit.md KIT-01 and KIT-02
test "git_panel: the branch chip opens Branches, and a cut commit list says so in plain text" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    h.panel.set_branch("main", false, 0, 0, true);
    h.panel.set_tab(.commits);
    try h.panel.set_commits(&.{
        .{ .hash = "abc123456789", .short = "abc1234", .subject = "add f1 file" },
        .{ .hash = "def123456789", .short = "def1234", .subject = "add f2 file" },
    }, true);
    try h.draw();
    try testing.expect(h.shows("Only the newest 2 commits are listed"));
    try testing.expect(!h.shows("Show more"));

    try h.click("git_branch_chip");
    try testing.expectEqual(.branches, h.panel.tab);
}

test "git_panel: long lists S2 draw only the files in view and reach the last one" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const files = try many_files(1100);
    defer free_files(files);
    try h.panel.set_files(files);
    h.panel.set_branch("feat", false, 0, 0, true);
    h.panel.set_tab(.files);
    try h.draw();
    try testing.expect(h.shows("Changes (1100)"));
    try testing.expect(h.shows("file_0000.txt"));
    try testing.expect(h.rows_drawn() < 40);
    // A row keeps its height; the list does not squeeze it.
    const row = try h.box("git_working_file");
    try testing.expectEqual(h.ctx.metrics.control_height(.compact), row.height);

    // The wheel moves the list by pixels, not by whole rows.
    try h.wheel(1.5);
    const moved = try h.box("git_working_file");
    try testing.expectApproxEqAbs(row.y - 1.5 * h.ctx.metrics.line, moved.y, 0.01);
    try h.wheel(2000);
    try testing.expect(h.shows("file_1099.txt"));
    try testing.expect(h.rows_drawn() < 40);
    try h.click_last("git_stage_btn");
    const stage = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("file_1099.txt", stage.stage_file);
    // The last row ends in the view.
    const list = try h.box("git_lines");
    const last = h.last_box("git_working_file") orelse return error.TagNotFound;
    try testing.expectApproxEqAbs(list.y + list.height, last.y + last.height, 1);

    // A shorter list keeps a row in view.
    try h.panel.set_files(files[0..60]);
    try h.draw();
    try testing.expect(h.shows("file_0059.txt"));
    try h.panel.set_files(files[0..2]);
    try h.draw();
    try testing.expect(h.shows("file_0000.txt"));
    try testing.expect(h.shows("file_0001.txt"));
}

test "git_panel: long lists S2 keep the staged files, an open file and the cursor in reach" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const files = try many_files(1100);
    defer free_files(files);
    for (files[0..500]) |*file| file.staged = true;
    for (files[0..400]) |*file| file.working = false;
    const hunks = [_]git_panel.Hunk{
        .{ .header = "@@ -1 +1 @@", .preview = "+one\n+two\n+three" },
        .{ .header = "@@ -9 +9 @@", .preview = "+last" },
    };
    files[1099].hunks = &hunks;
    try h.panel.set_files(files);
    h.panel.set_branch("feat", false, 0, 0, true);
    try h.draw();
    try testing.expect(h.rows_drawn() < 40);
    // The parts under the files stay in reach.
    try h.wheel(2000);
    try testing.expect(h.shows(git_panel.Strings.ask_agent));
    try h.wheel(-8);
    try h.click_last("git_status_file_open");
    try testing.expectEqual(.files, h.panel.tab);
    const opened = h.panel.cursor;
    try testing.expect(opened > 1100);
    try testing.expect(h.rows_drawn() < 40);

    // The cursor stops at the last row: 500 staged and 700 working files.
    for (0..100) |_| try testing.expect(h.panel.handle_key(.{
        .code = .down,
        .action = .press,
    }));
    try testing.expectEqual(1199, h.panel.cursor);
    try h.draw();
    try testing.expect(h.shows("file_1099.txt"));
    try testing.expect(h.panel.handle_key(.{ .code = .codepoint, .codepoint = ' ' }));
    const stage = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("file_1099.txt", stage.stage_file);

    // Enter closes and opens the file at the cursor.
    try testing.expect(h.panel.handle_key(.{ .code = .enter }));
    try testing.expect(h.panel.is_open("p", "file_1099.txt"));
    try testing.expect(h.panel.handle_key(.{ .code = .enter }));
    try testing.expect(!h.panel.is_open("p", "file_1099.txt"));

    // A click moves the cursor and leaves the arrow keys to the list.
    h.panel.cursor = 0;
    h.panel.cursor_active = false;
    try h.draw();
    // The hunks of an open last file are in reach.
    try h.click_last("git_working_file");
    try testing.expectEqual(1199, h.panel.cursor);
    try testing.expectEqual(titan.Id.none, h.ctx.focus);
    try h.wheel(2000);
    try h.click_last("git_stage_hunk");
    const hunk = h.panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("file_1099.txt", hunk.stage_hunk.path);
    try testing.expectEqual(1, hunk.stage_hunk.hunk);

    // Tab walks out of the view, and the list follows the focus.
    try h.wheel(-2000);
    try testing.expect(h.shows("Staged changes (500)"));
    for (0..120) |_| {
        try h.t.press_key(.tab, .{});
        try h.draw();
    }
    const down = h.panel.scroll[1];
    try testing.expect(down > 10);
    for (0..90) |_| {
        try h.t.press_key(.tab, .{ .shift = true });
        try h.draw();
    }
    try testing.expect(h.panel.scroll[1] < down - 10);
    const focused = h.ctx.box_of(h.ctx.focus) orelse return error.TagNotFound;
    const list = try h.box("git_lines");
    try testing.expect(focused.y >= list.y - 1);
    try testing.expect(focused.y + focused.height <= list.y + list.height + 1);
}

test "git_panel: long lists S4 the scrollbar moves the list, and a cut list says so" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    const files = try many_files(1100);
    defer free_files(files);
    try h.panel.set_files(files);
    h.panel.has_more_files = true;
    h.panel.set_branch("feat", false, 0, 0, true);
    h.panel.set_tab(.files);
    try h.draw();
    try testing.expect(h.shows("Changes (1100+)"));
    const thumb = try h.box("git_lines_bar");
    const list = try h.box("git_lines");
    try h.t.push(.{ .mouse = .{
        .position = thumb.center(),
        .button = .left,
        .action = .press,
    } });
    try h.draw();
    const bottom: titan.metrics.Point = .{
        .x = thumb.center().x,
        .y = list.y + list.height + 50,
    };
    try h.t.push(.{ .motion = .{ .position = bottom } });
    try h.draw();
    try h.t.push(.{ .mouse = .{ .position = bottom, .button = .left, .action = .release } });
    try h.draw();
    try testing.expect(h.shows("file_1099.txt"));
}

test "git_panel: long lists S2 scroll by whole cells in a terminal" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();
    h.t.deinit();
    h.t = Testing.init(gpa, .cells(640, 30));
    const files = try many_files(1100);
    defer free_files(files);
    try h.panel.set_files(files);
    h.panel.set_branch("feat", false, 0, 0, true);
    h.panel.set_tab(.files);
    try h.draw();
    try testing.expect(h.rows_drawn() < 40);
    const row = try h.box("git_working_file");
    try h.wheel(2);
    const moved = try h.box("git_working_file");
    try testing.expectEqual(row.y - 2, moved.y);
    try h.wheel(3000);
    try testing.expect(h.shows("file_1099.txt"));
    const list = try h.box("git_lines");
    const last = h.last_box("git_working_file") orelse return error.TagNotFound;
    try testing.expectEqual(list.y + list.height, last.y + last.height);

    h.panel.set_tab(.status);
    try h.wheel(3000);
    try testing.expect(h.shows(git_panel.Strings.ask_agent));
}

fn many_files(count: u32) ![]git_panel.FileEntry {
    const files = try gpa.alloc(git_panel.FileEntry, count);
    var made: u32 = 0;
    errdefer {
        for (files[0..made]) |file| gpa.free(file.path);
        gpa.free(files);
    }
    for (files, 0..) |*file, i| {
        file.* = .{ .path = try gpa.print("file_{d:0>4}.txt", .{i}), .working = true };
        made += 1;
    }
    return files;
}

fn free_files(files: []git_panel.FileEntry) void {
    for (files) |file| gpa.free(file.path);
    gpa.free(files);
}

test "git_panel: custom Targino checkbox toggles stage and amend, and Cmd+Enter submits commit" {
    var h: Harness = undefined;
    try h.init();
    defer h.deinit();

    const files = [_]git_panel.FileEntry{
        .{
            .path = "src/a.zig",
            .status = .modified,
            .working = true,
            .staged = false,
            .add = 2,
            .del = 1,
        },
    };
    try h.panel.set_files(&files);
    h.panel.set_branch("main", false, 0, 0, true);
    h.panel.set_tab(.status);
    try h.draw();

    // Toggle file staging via custom Targino checkbox.
    try h.click("git_status_box");
    const stage_act = h.panel.take_action() orelse return error.MissingAction;
    try testing.expect(stage_act == .stage_file);
    try testing.expectEqualStrings("src/a.zig", stage_act.stage_file);

    // Toggle Amend via custom Targino checkbox.
    try testing.expect(!h.panel.amend);
    try h.click("git_amend");
    try testing.expect(h.panel.amend);

    // Focus multi-line commit composer, type message, and submit via Cmd+Enter.
    try h.click("git_commit_msg");
    try h.t.write_text("Fix right dock");
    try h.draw();
    try h.t.press_key(.enter, .{ .super = true });
    try h.draw();

    const commit_act = h.panel.take_action() orelse return error.MissingAction;
    try testing.expect(commit_act == .commit);
    try testing.expectEqualStrings("Fix right dock", commit_act.commit.message);
    try testing.expect(commit_act.commit.amend);
}
