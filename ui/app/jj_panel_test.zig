//! Unit and headless draw tests for `jj_panel.zig` and jj mode in `git_panel.zig`.

const std = @import("std");
const ymui = @import("ymui");
const jj_panel = @import("jj_panel.zig");
const git_panel = @import("git_panel.zig");

const testing = std.testing;
const gpa = testing.allocator;
const Context = ymui.Context;
const Testing = ymui.testing.Testing;

// reference: src/git/jj.odin:56-73
test "jj_panel: parse_changes decodes tab-separated log lines and json escapes" {
    const raw =
        "kqvz1234\t11223344\t\tC\t\"wip \\\"quoted\\\"\\\\path\"\n" ++
        "mnop5678\t55667788\tmain\tI\t\"base\\tcommit\"\n" ++
        "malformed-line-ignored\n";

    var parsed = try jj_panel.parse_changes(gpa, raw);
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 2), parsed.items.len);
    try testing.expectEqualStrings("kqvz1234", parsed.items[0].id);
    try testing.expectEqualStrings("11223344", parsed.items[0].commit);
    try testing.expect(parsed.items[0].is_conflict());
    try testing.expect(!parsed.items[0].is_immutable());
    try testing.expectEqualStrings("wip \"quoted\"\\path", parsed.items[0].summary);

    try testing.expectEqualStrings("mnop5678", parsed.items[1].id);
    try testing.expectEqualStrings("main", parsed.items[1].bookmarks);
    try testing.expect(parsed.items[1].is_immutable());
    try testing.expectEqualStrings("base\tcommit", parsed.items[1].summary);
}

// reference: src/gui/app_jj.odin:41-69
test "jj_panel: apply_done emits exact toast strings and clears composer on commit/split" {
    var st = jj_panel.State.init(gpa);
    defer st.deinit();

    try testing.expect(st.apply_done(.commit, "op1"));
    try testing.expectEqualStrings("Committed", st.last_toast.?.message);
    try testing.expect(st.last_toast.?.undoable);

    try testing.expect(st.apply_done(.split, "op2"));
    try testing.expectEqualStrings("Committed into a change of its own", st.last_toast.?.message);

    try testing.expect(!st.apply_done(.describe, "op3"));
    try testing.expectEqualStrings("Described", st.last_toast.?.message);

    try testing.expect(!st.apply_done(.squash, "op4"));
    try testing.expectEqualStrings("Squashed into the change under it", st.last_toast.?.message);

    try testing.expect(!st.apply_done(.abandon, "op5"));
    try testing.expectEqualStrings("Abandoned the change", st.last_toast.?.message);

    try testing.expect(!st.apply_done(.edit, "op6"));
    try testing.expectEqualStrings("Editing that change", st.last_toast.?.message);

    try testing.expect(!st.apply_done(.discard, "op7"));
    try testing.expectEqualStrings("Discarded", st.last_toast.?.message);

    try testing.expect(!st.apply_done(.push, ""));
    try testing.expectEqualStrings("Pushed", st.last_toast.?.message);
    try testing.expect(!st.last_toast.?.undoable);

    try testing.expect(!st.apply_done(.undo, ""));
    try testing.expectEqualStrings("Undid the last jj operation", st.last_toast.?.message);
    try testing.expect(!st.last_toast.?.undoable);
}

// reference: src/gui/app_jj.odin:77-88
test "jj_panel: request_split_file refuses empty message with stg_need_msg" {
    var st = jj_panel.State.init(gpa);
    defer st.deinit();

    try testing.expect(!st.request_split_file("b.txt", "   "));
    try testing.expectEqualStrings("Write a commit message first", st.last_toast.?.message);
    try testing.expect(st.take_action() == null);

    try testing.expect(st.request_split_file("b.txt", "Only b"));
    const act = st.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("b.txt", act.split_file.path);
    try testing.expectEqualStrings("Only b", act.split_file.message);
}

// reference: src/gui/app_jj.odin:91-124
test "jj_panel: draw_stack renders Edit and Abandon only on mutable changes" {
    var st = jj_panel.State.init(gpa);
    defer st.deinit();
    try st.set_log(
        "aaaa1111\t00001111\t\t\t\"working copy\"\n" ++
            "bbbb2222\t00002222\tfeat\t\t\"mutable change\"\n" ++
            "cccc3333\t00003333\tmain\tI\t\"immutable base\"\n",
        "working copy",
    );

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t = Testing.init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();

    const Draw = struct {
        st: *jj_panel.State,
        pub fn run(self: *@This(), c: *Context) ymui.context.Error!void {
            try self.st.draw_stack(c);
        }
    };
    var d = Draw{ .st = &st };
    _ = try t.settle(ctx, &d);

    try testing.expect(std.mem.find(u8, t.recorded(), "bbbb2222") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "mutable change") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "immutable base") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Edit") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Abandon") != null);

    try t.click_tag(ctx, "jj_stack_edit");
    _ = try t.settle(ctx, &d);
    const act = st.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("bbbb2222", act.edit);
}

// reference: src/gui/app_commits.odin:260-310
test "jj_panel: conflict banner and Log tab mark @ (conflict) with Resolve with agent" {
    var panel = git_panel.Panel.init(gpa);
    defer panel.deinit();
    panel.is_jj = true;
    panel.set_branch("@", false, 0, 0, false);
    try panel.jj.set_conflicts(&.{"conflict.txt"});
    try panel.set_commits(&.{
        .{ .hash = "kqvz1234", .short = "kqvz1234", .subject = "merge branch", .is_head = true, .has_conflict = true },
    }, false);
    panel.set_tab(.commits);

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t = Testing.init(gpa, .pixels(.{ .width = 640, .height = 800 }, 1));
    defer t.deinit();

    const Draw = struct {
        p: *git_panel.Panel,
        pub fn run(self: *@This(), c: *Context) ymui.context.Error!void {
            try self.p.draw(c, 640);
        }
    };
    var d = Draw{ .p = &panel };
    _ = try t.settle(ctx, &d);

    try testing.expect(std.mem.find(u8, t.recorded(), "Conflicts in @") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "1 conflicted") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Resolve with agent") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "@ (conflict)") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Operations") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Bookmarks") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Log") != null);

    try t.click_tag(ctx, "jj_resolve_agent");
    _ = try t.settle(ctx, &d);
    const act = panel.take_action() orelse return error.TestUnexpectedResult;
    try testing.expect(act == .jj and act.jj == .resolve_conflicts);
}

// reference: src/gui/app_git_tabs.odin:1565-1623
test "jj_panel: operations tab renders Undo last operation and Restore to here" {
    var st = jj_panel.State.init(gpa);
    defer st.deinit();
    try st.set_ops(&.{
        .{ .hash = "op_head_111", .short = "op_head", .subject = "describe commit" },
        .{ .hash = "op_prev_222", .short = "op_prev", .subject = "new empty commit" },
    });
    st.toggle_open_op("op_prev_222");

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t = Testing.init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();

    const Draw = struct {
        st: *jj_panel.State,
        pub fn run(self: *@This(), c: *Context) ymui.context.Error!void {
            try self.st.draw_operations_tab(c);
        }
    };
    var d = Draw{ .st = &st };
    _ = try t.settle(ctx, &d);

    try testing.expect(std.mem.find(u8, t.recorded(), "Undo last operation") != null);
    try testing.expect(std.mem.find(u8, t.recorded(), "Restore to here") != null);

    try t.click_tag(ctx, "jj_op_restore");
    _ = try t.settle(ctx, &d);
    const act = st.take_action() orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("op_prev_222", act.restore);
}

// reference: src/i18n/i18n.odin:gp_jj_no_git
test "jj_panel: bare jj without git shows colocate guidance" {
    var panel = git_panel.Panel.init(gpa);
    defer panel.deinit();
    panel.jj.bare_jj = true;

    const ctx = try Context.create(gpa, .{});
    defer ctx.destroy(gpa);
    var t = Testing.init(gpa, .pixels(.{ .width = 600, .height = 400 }, 1));
    defer t.deinit();

    const Draw = struct {
        p: *git_panel.Panel,
        pub fn run(self: *@This(), c: *Context) ymui.context.Error!void {
            try self.p.draw(c, 600);
        }
    };
    var d = Draw{ .p = &panel };
    _ = try t.settle(ctx, &d);

    try testing.expect(std.mem.find(u8, t.recorded(), "jj git init --colocate") != null);
}
