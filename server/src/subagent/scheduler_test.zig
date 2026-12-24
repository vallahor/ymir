//! Tests for Scheduler (extracted from scheduler.zig).

const Scheduler = @import("scheduler.zig");
const std = @import("std");
const clock_module = @import("../clock.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");
const branch_ledger = @import("branch_ledger.zig");
const limits_module = @import("limits.zig");
const sources = @import("../search/sources.zig");
const progress = @import("progress.zig");
const store = @import("../store/store.zig");
const Status = @import("status.zig");
const planner = @import("planner.zig");
const backlog = @import("backlog.zig");
const credential_pool = @import("../providers/credential_pool.zig");
const thinking_module = @import("../agent/thinking.zig");
const prices = @import("../spend/prices.zig");
const workflow_context = @import("workflow_context.zig");
const workflow_journal = @import("../workflow/journal.zig");
const workflow_return_format = @import("../workflow/return_format.zig");
const prompt_files = @import("../prompts/overrides.zig");
const prompt_texts = @import("../prompts/texts.zig");
const session_module = @import("../session/session.zig");
const requests_module = @import("requests.zig");
const actor_module = @import("actor.zig");
const Actor = actor_module;
const Msg = actor_module.Msg;
const Run = run_module.Run;
const Db = db_module.Db;

const Runners = Scheduler.Runners;
const Preparer = Scheduler.Preparer;

const UpdateSink = Scheduler.UpdateSink;
const SAVE_EVERY_MS = Scheduler.SAVE_EVERY_MS;
const cost_text = Scheduler.cost_text;
const ADOPT_CHECK_MS = Scheduler.ADOPT_CHECK_MS;
const init = Scheduler.init;
const deinit = Scheduler.deinit;
const refused = Scheduler.refused;
const start = Scheduler.start;
const persist = Scheduler.persist;
const release = Scheduler.release;
const patch_workflow = Scheduler.patch_workflow;
const recover = Scheduler.recover;

const testing = std.testing;

const FakeRunners = struct {
    spawned: std.ArrayList([]const u8) = .empty,
    killed: std.ArrayList([]const u8) = .empty,

    fn runners(fake: *FakeRunners) Runners {
        return .{ .context = fake, .vtable = &.{ .spawn = spawn, .kill = kill } };
    }

    fn spawn(context: *anyopaque, run: *const Run) void {
        const fake: *FakeRunners = @ptrCast(@alignCast(context));
        fake.spawned.append(
            testing.allocator,
            testing.allocator.dupe(u8, run.id) catch unreachable,
        ) catch unreachable;
    }

    fn kill(context: *anyopaque, run: *const Run) void {
        const fake: *FakeRunners = @ptrCast(@alignCast(context));
        fake.killed.append(
            testing.allocator,
            testing.allocator.dupe(u8, run.id) catch unreachable,
        ) catch unreachable;
    }

    fn deinit(fake: *FakeRunners) void {
        for (fake.spawned.items) |id| testing.allocator.free(id);
        for (fake.killed.items) |id| testing.allocator.free(id);
        fake.spawned.deinit(testing.allocator);
        fake.killed.deinit(testing.allocator);
    }
};

const FakePreparer = struct {
    begun: std.ArrayList(u32) = .empty,

    fn preparer(fake: *FakePreparer) Preparer {
        return .{ .context = fake, .begin_fn = begin };
    }

    fn begin(context: *anyopaque, index: u32, _: *const Run) void {
        const fake: *FakePreparer = @ptrCast(@alignCast(context));
        fake.begun.append(testing.allocator, index) catch unreachable;
    }
};

const Rig = struct {
    t: db_module.TestDb,
    fake_clock: clock_module.FakeClock = .{ .wall = 1_000 },
    runners: FakeRunners = .{},
    preparer: FakePreparer = .{},

    fn init() !Rig {
        return .{ .t = try db_module.TestDb.init() };
    }

    fn deinit(rig: *Rig) void {
        rig.runners.deinit();
        rig.preparer.begun.deinit(testing.allocator);
        rig.t.deinit();
    }

    fn scheduler(rig: *Rig) Scheduler {
        return .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
    }
};

fn new_run(id: []const u8, parent: []const u8, worktree: bool) !Run {
    var run: Run = .{ .worktree = worktree, .report = .pass };
    errdefer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", parent);
    try run.set(testing.allocator, "task", "work");
    return run;
}

fn expect_idle_mail(db: Db, expected: ?[]const u8) !void {
    const mails = try db_module.mail_take(db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    if (expected) |text| {
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqual(.notice, mails[0].kind());
        try testing.expectEqual(.first, mails[0].priority);
        try testing.expect(!mails[0].urgent);
        try testing.expectEqualStrings(text, mails[0].text);
    } else {
        try testing.expectEqual(@as(usize, 0), mails.len);
    }
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "subagents scheduler idle alarm: waits for the threshold and no running children" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    // It waits in a tool: a long silence is no stall.
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const twenty_minutes = 20 * 60 * 1000;
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // No child yet.

    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .activity = .{ .run = child, .tool = true } });
    try testing.expectEqual(.running, s.actor.get(child).state);
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // The child is still running.
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "subagent (yw_p): idle 40 min, 0 running children");

    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // The same idle period.
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "subagents scheduler idle alarm: fires at 20 minutes" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    rig.fake_clock.wall += 20 * 60 * 1000 - 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null);
    rig.fake_clock.wall += 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "subagent (yw_p): idle 20 min, 0 running children");
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "subagents scheduler idle alarm: activity starts a new period" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    const twenty_minutes = 20 * 60 * 1000;
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "subagent (yw_p): idle 20 min, 0 running children");

    rig.fake_clock.wall += twenty_minutes;
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // The old timer must not fire.
    rig.fake_clock.wall += twenty_minutes - 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null); // Almost, but not yet.
    rig.fake_clock.wall += 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "subagent (yw_p): idle 20 min, 0 running children");
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "subagents scheduler idle alarm: a timer wake starts a new period" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    const twenty_minutes = 20 * 60 * 1000;
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    try s.send(.{ .turn_ended = .{
        .run = parent,
        .end = .{ .wait = .{ .kind = .timer, .until_ms = rig.fake_clock.wall + twenty_minutes } },
    } });
    try testing.expectEqual(.sleeping, s.actor.get(parent).state);
    rig.fake_clock.wall += twenty_minutes;
    try s.send(.tick);
    try testing.expectEqual(.running, s.actor.get(parent).state);
    try testing.expectEqual(3, rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_p", rig.runners.spawned.items[2]);
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    try expect_idle_mail(rig.t.db, null);

    rig.fake_clock.wall += twenty_minutes - 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null);
    rig.fake_clock.wall += 1;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "subagent (yw_p): idle 20 min, 0 running children");
}

// no reference test: git grep -inE 'idle_alarm|0 running children' a0301b53d -- src
test "subagents scheduler idle alarm: zero disables it" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    s.actor.config.idle_alarm_min = 0;
    const parent = try s.start(try new_run("yw_p", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = parent, .tool = true } });
    const child = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "ok" } } });
    rig.fake_clock.wall += 20 * 60 * 1000;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, null);

    s.actor.config.idle_alarm_min = 20;
    try s.send(.tick);
    try expect_idle_mail(rig.t.db, "subagent (yw_p): idle 20 min, 0 running children");
}

// reference: src/subagent_host/actor.odin:362 (the text), src/subagent_host/scheduler.odin:1039
// (urgent mail from ymir to the parent); src/subagent_host/actor_test.odin:288 checks
// "said nothing".
test "subagents scheduler: a stalled run's parent gets one urgent mail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const run = try s.start(try new_run("yw_q", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = run, .tool = false } });
    rig.fake_clock.wall += Actor.STALL_MS + 1;
    try s.send(.tick);
    try s.send(.tick);
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(mails[0].urgent);
    try testing.expectEqualStrings("[ymir] subagent yw_q has said nothing for 10 min while no " ++
        "tool runs (stalled): check on it (subagent.status{id=\"yw_q\"}), steer it " ++
        "(msg{to=\"yw_q\", text=\"...\"}) or cancel it (subagent.cancel{id=\"yw_q\"}).", mails[0]
        .text);
}

// reference: src/agent_core/subagents_test.odin:782
// reference: src/subagent_host/limits_test.odin:40 (test_limits_global)
test "subagents scheduler limits: the global limit counts every tree; a change holds at once" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    try limits_module.write(rig.t.db, .{ .global = 2, .session = 4 });
    const a1 = try s.start(try new_run("yw_a1", "sup:a", false));
    const a2 = try s.start(try new_run("yw_a2", "sup:a", false));
    const b1 = try s.start(try new_run("yw_b1", "sup:b", false));
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(a1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(a2).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(b1).state);
    try testing.expectEqual(run_module.Held.global, s.actor.get(b1).held);
    try testing.expectEqual(@as(u32, 2), s.actor.get(b1).held_max);
    // A change holds without a restart.
    try limits_module.write(rig.t.db, .{ .global = 3, .session = 4 });
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(b1).state);
    try testing.expectEqual(@as(u32, 0), s.actor.get(b1).held_max);
}

test "subagents scheduler limits: orchestrators use own budget and never wait on subagent slots" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    try limits_module.write(rig.t.db, .{ .global = 2, .session = 2 });
    const w1 = try s.start(try new_run("yw_w1", "sup:a", false));
    const w2 = try s.start(try new_run("yw_w2", "sup:a", false));
    var sup1_run = try new_run("yw_s1", "sup:a", false);
    sup1_run.role = .orchestrator;
    const s1 = try s.start(sup1_run);
    const w3 = try s.start(try new_run("yw_w3", "sup:a", false));
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(w1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(w2).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(s1).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(w3).state);
    try testing.expectEqual(run_module.Held.global, s.actor.get(w3).held);

    // Orchestrators have their own cap separate from subagent slots.
    s.actor.config.orchestrator_slots_max = 1;
    var sup2_run = try new_run("yw_s2", "sup:b", false);
    sup2_run.role = .orchestrator;
    const s2 = try s.start(sup2_run);
    try s.send(.tick);
    try testing.expectEqual(run_module.State.queued, s.actor.get(s2).state);
    try testing.expectEqual(run_module.Held.orchestrator, s.actor.get(s2).held);
    try testing.expectEqual(@as(u32, 1), s.actor.get(s2).held_max);
}

// reference: src/subagent_host/limits_test.odin:62 (test_limits_session)
test "subagents scheduler limits: the session limit counts one tree; another session still starts" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    try limits_module.write(rig.t.db, .{ .global = 4, .session = 2 });
    const a1 = try s.start(try new_run("yw_a1", "sup:a", false));
    try s.send(.tick);
    // a1's child: the same tree.
    const a2 = try s.start(try new_run("yw_a2", "yw_a1", false));
    const a3 = try s.start(try new_run("yw_a3", "sup:a", false));
    const b1 = try s.start(try new_run("yw_b1", "sup:b", false));
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(a1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(a2).state);
    try testing.expectEqual(run_module.State.queued, s.actor.get(a3).state);
    try testing.expectEqual(run_module.Held.session, s.actor.get(a3).held);
    try testing.expectEqual(@as(u32, 2), s.actor.get(a3).held_max);
    try testing.expectEqual(run_module.State.running, s.actor.get(b1).state);
}

test "subagents scheduler: runs a request; the end notice is mail to the parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try s.send(.{ .turn_ended = .{
        .run = p,
        .end = .{ .wait = .{ .kind = .subagent, .arg = "yw_c" } },
    } });
    // Two model calls in the turn: a tool call, then the answer.
    try s.send(.{ .turn_ended = .{
        .run = c,
        .end = .{ .done = "child result" },
        .usage = .{ .calls = 2 },
    } });
    // The parent heard the end: its wait ended and a new runner started from its session.
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqualStrings("yw_p", rig.runners.spawned.items[2]);
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "yw_p", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings("ymir", mails[0].sender);
    try testing.expectEqual(db_module.MailKind.child_end, mails[0].kind());
    try testing.expectEqualStrings(
        "[ymir_subagent completed] **subagent** (runId `yw_c`, exit 0)\n" ++
            "Usage: 2 turns, 0 tokens, 0 s active; answer cost own: cost unknown; subtree: cost " ++
            "unknown (excludes summaries and keepwarm)\n\nchild result",
        mails[0].text,
    );
}

/// The child end notices in `recipient`'s mail that name run `id`.
fn child_ends_of(db: Db, recipient: []const u8, id: []const u8) !usize {
    const mails = try db_module.mail_take(db, testing.allocator, recipient, 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    var buffer: [64]u8 = undefined;
    const needle = try std.mem.print(&buffer, "(runId `{s}`", .{id});
    var count: usize = 0;
    for (mails) |mail| {
        if (mail.kind() != .child_end) continue;
        if (std.mem.find(u8, mail.text, needle) != null) count += 1;
    }
    return count;
}

// no reference test: the reference cancels the children of a failed parent
// (src/subagent_host/scheduler.odin:844 at a0301b53d), so no child end outlives it. User
// decision 2026-12-03: the end goes to the nearest live ancestor, else the session.
test "subagents scheduler: a child of a failed parent reports to the nearest live ancestor" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    const g1 = try s.start(try new_run("yw_g1", "yw_c", false));
    const g2 = try s.start(try new_run("yw_g2", "yw_c", false));
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (56) Recv failure",
    } } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(g1).state);
    try s.send(.{ .turn_ended = .{ .run = g1, .end = .{ .done = "first result" } } });
    try testing.expectEqual(@as(usize, 0), try child_ends_of(rig.t.db, "yw_c", "yw_g1"));
    try testing.expectEqual(@as(usize, 1), try child_ends_of(rig.t.db, "yw_p", "yw_g1"));
    // With every ancestor ended, the session hears it.
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (52) Empty reply from server",
    } } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(g2).state);
    try s.send(.{ .turn_ended = .{ .run = g2, .end = .{ .done = "second result" } } });
    try testing.expectEqual(@as(usize, 0), try child_ends_of(rig.t.db, "yw_p", "yw_g2"));
    try testing.expectEqual(@as(usize, 1), try child_ends_of(rig.t.db, "sup:s1", "yw_g2"));
}

// no reference test: git grep -n 'MailKind\|child_end' a0301b53d -- src/subagent_host
test "orchestrator stall A1: scheduler stores child end with its notice" {
    var rig = try Rig.init();
    defer rig.deinit();
    var scheduler = rig.scheduler();
    defer scheduler.deinit();
    const child = try scheduler.start(try new_run("yw_c", "sup:s1", false));
    try scheduler.send(.{ .report = .{
        .run = child,
        .status = .issues,
        .git = "{\"head\":\"0123456789012345678901234567890123456789\"}",
    } });
    try scheduler.send(.{ .turn_ended = .{ .run = child, .end = .{ .done = "child result" } } });
    const mail = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 2);
    defer db_module.Mail.free_all(testing.allocator, mail);
    try testing.expectEqual(1, mail.len);
    try testing.expectEqual(db_module.MailKind.child_end, mail[0].kind());
    try testing.expectEqual(.first, mail[0].priority);
    const event = mail[0].child_end orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("yw_c", event.run);
    try testing.expectEqual(.issues, event.status);
    try testing.expectEqual(0, event.exit);
    const tip = event.tip orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("0123456789012345678901234567890123456789", tip);
}

// no reference test: git grep -n 'child_end' a0301b53d -- src/subagent_host
// The planner stores the verdict independently of the review's prose.
test "orchestrator stall A1: reviewer end keeps the verdict from the plan" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [256]u8 = undefined;
    const root = try std.mem.print(&root_buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    var path_buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(&path_buffer, "{s}/planner.db", .{root}, 0);
    var refusal: store.Refusal = .{};
    var db = try store.open(.planner, path, .read_write, &refusal);
    defer db.close();
    const steps: []const planner.StepIn = &.{.{ .title = "Review the change" }};
    const plan = (try planner.create(db, "/p", "s1", "Parser", "", steps, 10)).ok;
    const entry = try planner.add_entry(db, plan, 1, .review, .changes, "Details", "yw_r", 11);
    try testing.expect(entry == .ok);
    var scheduler = rig.scheduler();
    defer scheduler.deinit();
    scheduler.options.state_root = root;
    var run = try new_run("yw_r", "sup:s1", false);
    run.role = .reviewer;
    const reviewer = try scheduler.start(run);
    try scheduler.send(.{ .turn_ended = .{ .run = reviewer, .end = .{ .done = "Approved" } } });
    const mail = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 2);
    defer db_module.Mail.free_all(testing.allocator, mail);
    try testing.expectEqual(1, mail.len);
    const event = mail[0].child_end orelse return error.TestUnexpectedResult;
    try testing.expectEqual(.changes, event.verdict orelse return error.TestUnexpectedResult);
}

test "subagents scheduler: the end notice counts a turn per assistant message, not per turn end" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    // Two model calls in one turn, as a subagent that reads its mail mid-turn.
    try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .output = 1, .calls = 1 } } });
    try s.send(.{ .turn_ended = .{
        .run = c,
        .end = .{ .done = "c" },
        .usage = .{ .input = 4, .output = 2, .calls = 1 },
    } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.find(u8, mails[0].text, "Usage: 2 turns, 10 tokens,") != null);
}

test "subagents scheduler: each message counts the active time of the running runs" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    // No tick in between: the usage message of a model call counts the time since the start.
    rig.fake_clock.wall += 1_500;
    try s.send(.{ .usage = .{ .run = c, .call = .{ .calls = 1 } } });
    try testing.expectEqual(1_500, s.actor.get(c).active_ms);
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "child result" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir_subagent completed] **subagent** (runId `yw_c`, exit 0)\n" ++
            "Usage: 1 turns, 0 tokens, 1 s active; answer cost own: cost unknown; subtree: cost " ++
            "unknown (excludes summaries and keepwarm)\n\nchild result",
        mails[0].text,
    );
}

/// The states of the updates that went out, in order.
const UpdateLog = struct {
    states: [16]run_module.State = undefined,
    len: u32 = 0,

    fn sink(log: *UpdateLog) UpdateSink {
        return .{ .context = log, .publish_fn = publish };
    }

    fn publish(context: *anyopaque, run: *const Run, _: []const u8) void {
        const log: *UpdateLog = @ptrCast(@alignCast(context));
        log.states[log.len] = run.state;
        log.len += 1;
    }
};

test "subagents scheduler: a failed run's update goes out once; its told write sends none" {
    var rig = try Rig.init();
    defer rig.deinit();
    var log: UpdateLog = .{};
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .updated = log.sink(),
    });
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try s.send(.{ .usage = .{ .run = w, .call = .{ .calls = 5 } } });
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "curl: (7) Failed to connect to 127.0.0.1:9 after 0 ms",
    } } } });
    try testing.expect(s.actor.get(w).told);
    try testing.expectEqualSlices(
        run_module.State,
        &.{ .running, .failed },
        log.states[0..log.len],
    );
}

test "subagents scheduler: end notice subtree cost/tokens sum children; own is run's" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    const g = try s.start(try new_run("yw_g", "yw_c", false));
    const other = try s.start(try new_run("yw_o", "sup:s1", false));
    try s.send(.{ .usage = .{
        .run = p,
        .call = .{ .input = 10, .output = 5, .cost = 0.25, .calls = 1 },
    } });
    try s.send(.{ .usage = .{
        .run = c,
        .call = .{ .input = 100, .output = 20, .cost = 0.5, .calls = 1 },
    } });
    try s.send(.{ .usage = .{
        .run = g,
        .call = .{ .input = 1, .output = 1, .cost = 1.0, .calls = 1 },
    } });
    try s.send(.{ .usage = .{
        .run = other,
        .call = .{ .input = 1000, .output = 1000, .cost = 8.0, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = g, .end = .{ .done = "g" } } });
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "c" } } });
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .done = "p" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    // Own: the run's cost. Subtree: the run and its child and grandchild, not the sibling.
    try testing.expect(std.mem.find(u8, mails[0].text, "answer cost own: reported $0.25;") != null);
    try testing.expect(std.mem.find(
        u8,
        mails[0].text,
        "subtree: reported $1.75 (excludes summaries and keepwarm)",
    ) != null);
    // The token count is the subtree's: 15 + 120 + 2.
    try testing.expect(std.mem.find(u8, mails[0].text, "Usage: 1 turns, 137 tokens,") != null);
}

test "subagents scheduler: a run's end lets its claims go; the next in line gets them" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/src/",
        0,
        1,
    )).granted);
    try testing.expect(!(try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_b",
        "/p/src/a.zig",
        0,
        2,
    )).granted);
    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    const bus = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus.holds.items[0].who);
    try testing.expectEqualStrings("/p/src/a.zig", bus.holds.items[0].pattern);
    try testing.expectEqual(@as(usize, 0), bus.wants.items.len);
}

test "subagents scheduler: end notice shows open steps of run plan before answer" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buffer: [256]u8 = undefined;
    const root = try std.mem.print(&root_buffer, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const plan = plan: {
        var path_buffer: [256]u8 = undefined;
        const path = try std.mem.printSentinel(&path_buffer, "{s}/planner.db", .{root}, 0);
        var refusal: store.Refusal = .{};
        var db = try store.open(.planner, path, .read_write, &refusal);
        defer db.close();
        const steps: []const planner.StepIn = &.{.{ .title = "Build", .who = "yw_w" }};
        break :plan (try planner.create(db, "/p", "s1", "Parser", "", steps, 10)).ok;
    };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .state_root = root,
    });
    defer s.deinit();
    var run = try new_run("yw_w", "sup:s1", false);
    run.plan = plan;
    run.step = 1;
    const w = try s.start(run);
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "ok" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    var want_buffer: [512]u8 = undefined;
    const want = try std.mem.print(&want_buffer, "(excludes summaries and keepwarm)\n\n" ++
        "P{d}.1 Build: incomplete\nThis snapshot is status: it authorizes no restart or " ++
        "resend by itself; your task decides whether to resume this subagent.\n\nok", .{plan});
    try testing.expect(std.mem.endsWith(u8, mails[0].text, want));
    // A review run that wrote no review entry: its notice says its report is no approval.
    var review = try new_run("yw_r", "sup:s1", false);
    review.of = try testing.allocator.dupe(u8, "yw_w");
    const r = try s.start(review);
    try s.send(.{ .turn_ended = .{ .run = r, .end = .{ .done = "fine" } } });
    const told = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, told);
    try testing.expectEqual(@as(usize, 1), told.len);
    try testing.expect(std.mem.startsWith(u8, told[0].text, "[ymir_subagent completed] " ++
        "**subagent** (runId `yw_r`, exit 0)\nNo verdict recorded: this review run ended"));
}

test "subagents scheduler: a drift sets the status; its second level tells the parent once" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_d", "sup:s1", false));
    try s.send(.{ .drift = .{ .run = w, .signal = .idle, .level = 1, .text = "t1." } });
    try testing.expectEqual(run_module.Drift.idle, s.actor.get(w).drift);
    const first = Status.status_of(s.actor.get(w), .{});
    try testing.expectEqual(Status.Reason.drifting, first.reason);
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 0), mails.len);
    }
    const second: Msg = .{ .drift = .{ .run = w, .signal = .idle, .level = 2, .text = "t2." } };
    try s.send(second);
    // The same signal and level again tells nothing.
    try s.send(second);
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqualStrings("[ymir focus] subagent yw_d drifts (idle, past its " ++
            "threshold twice): t2. Read its activity (subagent.status{id=\"yw_d\", " ++
            "activity=true}), then steer it (msg{to=\"yw_d\", text=\"...\"}) " ++
            "back to one concrete deliverable and check, or one bounded finding for read-only " ++
            "work. Do not force edits or cancel solely on this heuristic.", mails[0].text);
        try testing.expect(mails[0].urgent);
    }
    // Back on task: the run works again.
    try s.send(.{ .drift = .{ .run = w, .signal = .none, .level = 0 } });
    try testing.expectEqual(run_module.Drift.none, s.actor.get(w).drift);
    try testing.expectEqual(@as(u8, 0), s.actor.get(w).drift_level);
    try testing.expectEqual(Status.Reason.working, Status.status_of(s.actor.get(w), .{}).reason);
}

test "subagents scheduler: a turn without report tells the parent its last text, then its end" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    s.actor.config.enforce_done = false;
    var run = try new_run("yw_w", "sup:s1", false);
    run.report = .none;
    try run.set(testing.allocator, "name", "wa");
    try run.set(testing.allocator, "task", "work, then report{}");
    const w = try s.start(run);
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "REPORT ALPHA\n" } } });
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqual(db_module.MailKind.notice, mails[0].kind());
        try testing.expectEqualStrings(
            "[ymir_subagent no_report] **subagent** (runId `yw_w`) wa\n\n" ++
                "Status: queued: report_nudge\nIts turn ended without report{}; the host asked " ++
                "it once to call report{}. Next: wait for its end (it comes next), or steer it " ++
                "(msg{to=\"yw_w\", text=\"...\"}) or cancel it (subagent.cancel{id=\"yw_w\"})." ++
                "\n\nLast text:\nREPORT ALPHA",
            mails[0].text,
        );
    }
    // The nudged turn ends: the end notice follows; no second nudge.
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "ok" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.startsWith(
        u8,
        mails[0].text,
        "[ymir_subagent completed] **subagent** (runId `yw_w`, exit 0) wa",
    ));
    // The status leads, then the answers of both turns.
    try testing.expect(std.mem.endsWith(
        u8,
        mails[0].text,
        "(excludes summaries and keepwarm)\n\nStatus: idle: no_report (nudged once)\nNext: " ++
            "read its answer; resume it with text that asks for report{}, or accept the " ++
            "answer\n\nREPORT ALPHA\n\n\nok",
    ));
    // The parent must act on it.
    try testing.expect(mails[0].urgent);
}

test "subagents scheduler: a cancelled run's notice names who cancelled it and its status" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    try s.send(.{ .cancel = .{ .run = c, .reason = "cancelled by sup:s1" } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir_subagent cancelled] **subagent** (runId `yw_c`, exit 1) " ++
            "(cancelled: cancelled by sup:s1)\nUsage: 0 turns, 0 tokens, 0 s active; answer " ++
            "cost own: cost unknown; subtree: cost unknown (excludes summaries and " ++
            "keepwarm)\n\nStatus: failed: cancelled\n\n",
        mails[0].text,
    );
}

test "subagents scheduler: start with unwritten row fails with cause start; no leaks" {
    var rig = try Rig.init();
    defer rig.deinit();
    // The warnings of the lost start failure and of the close (the row is still lost) are
    // expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler();
    defer s.deinit();
    // The run table is gone: the admission's row write fails after the actor took the run.
    try rig.t.db.exec("DROP TABLE run");
    try testing.expectError(error.Sqlite, s.start(try new_run("yw_w", "sup:s1", false)));
    // One owner: the actor keeps the run (its deinit frees it), and the run ended.
    try testing.expectEqual(@as(usize, 1), s.actor.entries.items.len);
    const run = s.actor.get(0);
    try testing.expectEqual(run_module.State.failed, run.state);
    try testing.expectEqual(run_module.EndCause.start, run.cause);
    try testing.expect(std.mem.startsWith(u8, run.@"error", "the start was not admitted: "));
    // The slot it took was asked for no runner; the end asks to end one, if any.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expectEqual(@as(usize, 1), rig.runners.killed.items.len);
    // A later tick does not start it.
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
}

test "subagents scheduler: provider 429 ends run with error parent sees; no quota gate" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    // A start needs no confirm at any quota percentage: quota is data only.
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
    const failure: @import("../providers/types.zig").Failure = .{
        .class = .quota,
        .message = "HTTP 429: usage limit reached",
    };
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = run_module.cause_of_failure(failure),
        .@"error" = failure.message,
    } } } });
    const run = s.actor.get(w);
    try testing.expectEqual(run_module.State.failed, run.state);
    try testing.expectEqual(run_module.EndCause.quota, run.cause);
    // Not retried by the host: one spawn only.
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    // A session's own subagent reports to `sup:<session>`, nobody else.
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "orchestrator"));
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.startsWith(
        u8,
        mails[0].text,
        "[ymir_subagent FAILED] **subagent** " ++
            "(runId `yw_w`, exit 1) (failed: HTTP 429: usage limit reached) · cause quota\n",
    ));
    // The run row keeps the error for every client that reads it.
    const rows = try db_module.run_load(rig.t.db, testing.allocator, false);
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    try testing.expectEqualStrings("HTTP 429: usage limit reached", rows[0].@"error");
}

// reference: src/subagent_host/report_nudge_test.odin:94
test "subagents scheduler: the row keeps the host's status: a planned retry, a call to the parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .connection,
        .@"error" = "connection reset",
    } } } });
    try testing.expect(s.actor.get(w).retry_at != 0);
    _ = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    const call = try db_module.mail_send(rig.t.db, .{
        .event_kind = .call,
        .priority = .interrupt,
        .sender = "yw_c",
        .recipient = "yw_p",
        .text = "which file?",
        .call = true,
    }, 1_000);
    var buffer: [20]u8 = undefined;
    const arg = try std.mem.print(&buffer, "{d}", .{call});
    try s.send(.{
        .turn_ended = .{ .run = c, .end = .{ .wait = .{ .kind = .reply, .arg = arg } } },
    });
    const rows = try db_module.run_load(rig.t.db, testing.allocator, false);
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    var seen: u32 = 0;
    for (rows) |row| {
        const read = Status.read(&row, .{}).status;
        if (std.mem.eql(u8, row.id, "yw_w")) {
            try testing.expectEqual(Status.Reason.retry_wait, read.reason);
            try testing.expectEqual(Status.Phase.queued, read.phase);
            seen += 1;
        }
        if (std.mem.eql(u8, row.id, "yw_c")) {
            try testing.expectEqual(Status.Reason.needs_answer, read.reason);
            try testing.expectEqual(Status.Phase.blocked, read.phase);
            seen += 1;
        }
    }
    try testing.expectEqual(@as(u32, 2), seen);
    var events = try rig.t.db.prepare("SELECT text FROM event WHERE run = 'yw_w' AND " ++
        "kind = 'status' ORDER BY seq DESC LIMIT 1");
    defer events.finalize();
    try testing.expect(try events.step());
    try testing.expectEqualStrings("queued: retry_wait (connection)", events.column_text(0));
}

test "subagents scheduler: turn end with failed row writes still ends run and tells parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    // The warnings of the failed writes and of the close (the rows and the answer are still
    // lost) are expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler();
    defer s.deinit();
    const p = try s.start(try new_run("yw_p", "sup:s1", false));
    const c = try s.start(try new_run("yw_c", "yw_p", false));
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .wait = .{ .kind = .children } } } });
    // The run table is gone: the answer and every row write of the end fail.
    try rig.t.db.exec("DROP TABLE run");
    s.send_end(.{ .turn_ended = .{ .run = c, .end = .{ .done = "child result" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(c).state);
    try testing.expect(s.actor.get(c).told);
    // The parent heard the end: its notice is mail, and a new runner started from its session.
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "yw_p"));
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqualStrings(
        "yw_p",
        rig.runners.spawned.items[rig.runners.spawned.items.len - 1],
    );
}

/// The state of run `id` in its row.
fn row_state(db: Db, id: []const u8) !run_module.State {
    var statement = try db.prepare("SELECT state FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return error.NoRow;
    return std.meta.stringToEnum(run_module.State, statement.column_text(0)) orelse error.BadRow;
}

test "subagents scheduler: a row write that fails keeps the change; a later tick writes it again" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    // The warning of the unsaved run is expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try rig.t.db.exec("CREATE TRIGGER no_end BEFORE UPDATE ON run WHEN NEW.state <> 'running' " ++
        "BEGIN SELECT RAISE(ABORT, 'test'); END");
    // The cancel holds in memory and the parent hears it; the row still says running.
    try s.send(.{ .cancel = .{ .run = w } });
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(w).state);
    try testing.expect(s.actor.entries.items[w].unsaved);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_w"));
    // A tick while the store refuses keeps the mark.
    try s.send(.tick);
    try testing.expect(s.actor.entries.items[w].unsaved);
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_w"));
    // The store takes rows again: the next tick writes the end.
    try rig.t.db.exec("DROP TRIGGER no_end");
    try s.send(.tick);
    try testing.expect(!s.actor.entries.items[w].unsaved);
    try testing.expectEqual(run_module.State.cancelled, try row_state(rig.t.db, "yw_w"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "subagents scheduler: spawn flushes deferred save and refuses an unpersisted run" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;
    // 1. A crash restart within SAVE_EVERY_MS must write attempts=2 before spawning.
    const w = try s.start(try new_run("yw_fast", "sup:s1", false));
    s.send_end(.{ .exited = .{ .run = w, .code = 9 } });
    try testing.expectEqual(@as(u32, 2), rig.runners.spawned.items.len);
    var saved = (try db_module.run_get(rig.t.db, testing.allocator, "yw_fast")) orelse
        return error.NoRow;
    defer saved.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 2), saved.attempts);
    // 2. An entry whose row has never reached project.db (saved == null) must not spawn.
    const unsaved: u32 = @intCast(s.actor.entries.items.len);
    try s.actor.entries.append(testing.allocator, .{
        .run = try new_run("yw_unwritten", "sup:s1", false),
    });
    try rig.t.db.exec("CREATE TRIGGER no_new_run BEFORE INSERT ON run " ++
        "WHEN NEW.id = 'yw_unwritten' BEGIN SELECT RAISE(ABORT, 'busy'); END");
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 2), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.queued, s.actor.get(unsaved).state);
    try testing.expectEqual(@as(u32, 0), s.actor.get(unsaved).attempts);
    try rig.t.db.exec("DROP TRIGGER no_new_run");
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 3), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_unwritten"));
}

test "subagents scheduler: row is visible in project.db before any consumer sees the run id" {
    var rig = try Rig.init();
    defer rig.deinit();
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&rig.t.tmp.sub_path},
        0,
    );
    const Consumer = struct {
        db_path: [:0]const u8,
        updates: u32 = 0,
        preps: u32 = 0,
        spawns: u32 = 0,
        missing: u32 = 0,
        stale: u32 = 0,

        fn check_visible(self: *@This(), run: *const Run) void {
            var refusal: store.Refusal = .{};
            var ro = store.open(.project, self.db_path, .read_only, &refusal) catch {
                self.missing += 1;
                return;
            };
            defer ro.close();
            var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
            defer arena_state.deinit();
            const got = (db_module.run_get(ro, arena_state.allocator(), run.id) catch {
                self.missing += 1;
                return;
            }) orelse {
                self.missing += 1;
                return;
            };
            if (got.state != run.state or !std.mem.eql(u8, got.wt_path, run.wt_path)) {
                self.stale += 1;
            }
        }

        fn publish(ctx: *anyopaque, run: *const Run, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.updates += 1;
            self.check_visible(run);
        }

        fn begin(ctx: *anyopaque, _: u32, run: *const Run) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.preps += 1;
            self.check_visible(run);
        }

        fn spawn(ctx: *anyopaque, run: *const Run) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.spawns += 1;
            self.check_visible(run);
        }

        fn kill(_: *anyopaque, _: *const Run) void {}
    };
    var consumer: Consumer = .{ .db_path = db_path };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = .{
            .context = &consumer,
            .vtable = &.{ .spawn = Consumer.spawn, .kill = Consumer.kill },
        },
        .preparer = .{ .context = &consumer, .begin_fn = Consumer.begin },
        .updated = .{ .context = &consumer, .publish_fn = Consumer.publish },
    });
    defer s.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    // 1. A failed initial persist must never publish, prepare or spawn the run id.
    try rig.t.db.exec("CREATE TRIGGER block_insert BEFORE INSERT ON run " ++
        "WHEN NEW.id = 'yw_uncommitted' BEGIN SELECT RAISE(ABORT, 'busy'); END");
    try testing.expectError(
        error.Constraint,
        s.start(try new_run("yw_uncommitted", "sup:s1", false)),
    );
    try testing.expectEqual(@as(u32, 0), consumer.updates);
    try testing.expectEqual(@as(u32, 0), consumer.preps);
    try testing.expectEqual(@as(u32, 0), consumer.spawns);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try rig.t.db.exec("DROP TRIGGER block_insert");

    // 2. A worktree start commits before update/prepare consumers run.
    const w = try s.start(try new_run("yw_wt_race", "sup:s1", true));
    try testing.expectEqual(@as(u32, 1), consumer.preps);
    try testing.expectEqual(@as(u32, 0), consumer.spawns);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try testing.expectEqual(@as(u32, 0), consumer.stale);

    // 3. A failed persist on prepared must not spawn or publish uncommitted wt_path/running.
    try rig.t.db.exec("CREATE TRIGGER block_update BEFORE UPDATE ON run " ++
        "WHEN NEW.id = 'yw_wt_race' BEGIN SELECT RAISE(ABORT, 'busy'); END");
    const updates_before = consumer.updates;
    try s.send(.{ .prepared = .{
        .run = w,
        .outcome = .{ .ready = .{
            .path = "/wt/a",
            .branch = "ymir/yw_wt_race",
            .base = "main",
            .notice = "",
        } },
    } });
    try testing.expectEqual(@as(u32, 0), consumer.spawns);
    try testing.expectEqual(updates_before, consumer.updates);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try testing.expectEqual(@as(u32, 0), consumer.stale);

    // 4. Once the DB accepts writes again, tick commits and spawns with visible wt_path.
    try rig.t.db.exec("DROP TRIGGER block_update");
    try s.send(.tick);
    try testing.expectEqual(@as(u32, 1), consumer.spawns);
    try testing.expectEqual(@as(u32, 0), consumer.missing);
    try testing.expectEqual(@as(u32, 0), consumer.stale);
}

/// The input tokens of the usage on the row of run `id`.
fn row_input(db: Db, id: []const u8) !i64 {
    var statement = try db.prepare("SELECT data FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return error.NoRow;
    var run = try Run.decode(testing.allocator, statement.column_text(0));
    defer run.deinit(testing.allocator);
    return run.usage().input;
}

/// Counts the run-row writes from here on; `row_writes` reads the count.
fn count_row_writes(db: Db) !void {
    try db.exec("CREATE TEMP TABLE row_writes (n INTEGER NOT NULL)");
    try db.exec("INSERT INTO row_writes VALUES (0)");
    try db.exec("CREATE TEMP TRIGGER row_insert AFTER INSERT ON run " ++
        "BEGIN UPDATE row_writes SET n = n + 1; END");
    try db.exec("CREATE TEMP TRIGGER row_update AFTER UPDATE ON run " ++
        "BEGIN UPDATE row_writes SET n = n + 1; END");
}

fn row_writes(db: Db) !i64 {
    var statement = try db.prepare("SELECT n FROM row_writes");
    defer statement.finalize();
    if (!try statement.step()) return error.NoRow;
    return statement.column_int(0);
}

test "subagents scheduler: usage inside the save interval writes the run row once, after it" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    try count_row_writes(rig.t.db);
    const calls_count = 10;
    for (0..calls_count) |_| {
        rig.fake_clock.wall += 100;
        try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .output = 1, .calls = 1 } } });
    }
    try testing.expectEqual(@as(i64, 0), try row_writes(rig.t.db));
    // A tick inside the interval writes nothing; the first tick after it writes the row once.
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 0), try row_writes(rig.t.db));
    rig.fake_clock.wall += SAVE_EVERY_MS;
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 1), try row_writes(rig.t.db));
    try testing.expectEqual(@as(i64, 3 * calls_count), try row_input(rig.t.db, "yw_c"));
    // Nothing waits: a later tick writes nothing.
    rig.fake_clock.wall += SAVE_EVERY_MS;
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 1), try row_writes(rig.t.db));
}

test "subagents scheduler: a tick under a held project.db lock waits once, not once per run" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler();
    defer s.deinit();
    const runs = [_]u32{
        try s.start(try new_run("yw_a", "sup:s1", false)),
        try s.start(try new_run("yw_b", "sup:s1", false)),
        try s.start(try new_run("yw_c", "sup:s1", false)),
        try s.start(try new_run("yw_d", "sup:s1", false)),
    };
    for (runs) |run| {
        try s.send(.{ .usage = .{ .run = run, .call = .{ .input = 3, .calls = 1 } } });
    }
    rig.fake_clock.wall += SAVE_EVERY_MS;
    // Another process holds the write lock, as a lane that writes the same project does.
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&rig.t.tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var other = try store.open(.project, db_path, .read_write, &refusal);
    defer other.close();
    try other.exec("BEGIN IMMEDIATE");
    const started: std.Io.Timestamp = .now(testing.io, .awake);
    try s.send(.tick);
    // One row met the lock and the tick stopped there: it did not wait again for each run.
    var unsaved: u32 = 0;
    for (runs) |run| unsaved += @intFromBool(s.actor.entries.items[run].unsaved);
    try testing.expectEqual(1, unsaved);
    // A run whose write failed gets more usage: the event does not wait for the lock again.
    for (runs) |run| {
        try s.send(.{ .usage = .{ .run = run, .call = .{ .input = 3, .calls = 1 } } });
    }
    const blocked_ms = started.untilNow(testing.io, .awake).toMilliseconds();
    try other.exec("ROLLBACK");
    if (blocked_ms >= store.BUSY_TIMEOUT_MS) {
        std.debug.print("the host loop was blocked for {d} ms\n", .{blocked_ms});
        return error.HostLoopBlocked;
    }
    // Nothing is lost: the next ticks write each row.
    rig.fake_clock.wall += SAVE_EVERY_MS;
    try s.send(.tick);
    for ([_][]const u8{ "yw_a", "yw_b", "yw_c", "yw_d" }) |id| {
        try testing.expectEqual(@as(i64, 6), try row_input(rig.t.db, id));
    }
}

/// Ends the write transaction of another connection after `wait_ms`.
fn release_lock(other: *Db, wait_ms: i64) void {
    testing.io.sleep(.fromMilliseconds(wait_ms), .awake) catch |err|
        std.debug.panic("the lock holder did not sleep: {t}", .{err});
    other.exec("ROLLBACK") catch |err|
        std.debug.panic("the lock holder did not roll back: {t}", .{err});
}

/// A ring callback that reads the row of the run as its end notice wakes the parent.
const RowAtNotice = struct {
    db: Db,
    id: []const u8,
    state: ?run_module.State = null,
    input: i64 = 0,

    fn ring(context: *anyopaque, _: []const u8) void {
        const seen: *RowAtNotice = @ptrCast(@alignCast(context));
        seen.state = row_state(seen.db, seen.id) catch null;
        seen.input = row_input(seen.db, seen.id) catch -1;
    }
};

test "subagents scheduler: a change of state is on the row before its end notice goes" {
    var rig = try Rig.init();
    defer rig.deinit();
    var seen: RowAtNotice = .{ .db = rig.t.db, .id = "yw_c" };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .ring = .{ .context = &seen, .ring_fn = RowAtNotice.ring },
    });
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    // The usage waits for its interval; the end inside it does not.
    rig.fake_clock.wall += 100;
    try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .output = 1, .calls = 1 } } });
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_c"));
    try testing.expectEqual(@as(i64, 0), try row_input(rig.t.db, "yw_c"));
    rig.fake_clock.wall += 100;
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .done = "c" } } });
    try testing.expectEqual(@as(?run_module.State, .done), seen.state);
    try testing.expectEqual(@as(i64, 3), seen.input);
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "subagents scheduler: an end after a tick under a held lock is on the row before its notice" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var seen: RowAtNotice = .{ .db = rig.t.db, .id = "yw_c" };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .ring = .{ .context = &seen, .ring_fn = RowAtNotice.ring },
    });
    defer s.deinit();
    const c = try s.start(try new_run("yw_c", "sup:s1", false));
    try s.send(.{ .usage = .{ .run = c, .call = .{ .input = 3, .calls = 1 } } });
    rig.fake_clock.wall += SAVE_EVERY_MS;
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&rig.t.tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var other = try store.open(.project, db_path, .read_write, &refusal);
    defer other.close();
    try other.exec("BEGIN IMMEDIATE");
    // The tick meets the lock first and stops after its short wait.
    try s.send(.tick);
    try testing.expect(s.actor.entries.items[c].unsaved);
    // The run ends while the lock is held: its row waits the full time, then the notice goes.
    var holder = try testing.io.concurrent(release_lock, .{ &other, 150 });
    defer holder.await(testing.io);
    try s.send(.{ .turn_ended = .{ .run = c, .end = .{ .failed = .{
        .cause = .provider,
        .@"error" = "c",
    } } } });
    try testing.expectEqual(@as(?run_module.State, .failed), seen.state);
    try testing.expectEqual(@as(i64, 3), seen.input);
}

/// The answer on the row of run `id`.
fn row_answer(db: Db, id: []const u8) ![]u8 {
    return (try db_module.run_answer(db, testing.allocator, id)) orelse error.NoRow;
}

test "subagents scheduler: failed answer write retries on later tick and indexes search" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    // The warnings of the unsaved answer and row are expected here: only errors go to the test
    // output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    const search = @import("../search/search.zig");
    const index = try search.prepare(testing.allocator, rig.t.db);
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    const o = try s.start(try new_run("yw_o", "sup:s2", false));
    try rig.t.db.exec("CREATE TRIGGER no_answer BEFORE UPDATE OF answer ON run WHEN NEW.id = " ++
        "'yw_w' AND NEW.answer <> OLD.answer BEGIN SELECT RAISE(ABORT, 'test'); END");
    s.send_end(.{ .turn_ended = .{ .run = w, .end = .{ .done = "The wombat report." } } });
    // The run ended in memory and keeps its answer; the row has none.
    try testing.expectEqual(run_module.State.done, s.actor.get(w).state);
    try testing.expectEqualStrings("The wombat report.", s.actor.entries.items[w].answer_unsaved.?);
    {
        const answer = try row_answer(rig.t.db, "yw_w");
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings("", answer);
    }
    // The parent got its end notice once, with the kept answer.
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.endsWith(u8, mails[0].text, "\n\nThe wombat report."));
    }
    // Another run ends later and the report scan marks its time.
    rig.fake_clock.set_wall_ms(2_000);
    try s.send(.{ .turn_ended = .{ .run = o, .end = .{ .done = "The emu report." } } });
    try testing.expectEqual(
        sources.Synced{ .written = 1, .scanned = 1 },
        try sources.sync_reports(testing.allocator, index),
    );
    // A tick while the store refuses keeps the answer.
    try s.send(.tick);
    try testing.expectEqualStrings("The wombat report.", s.actor.entries.items[w].answer_unsaved.?);
    {
        const answer = try row_answer(rig.t.db, "yw_w");
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings("", answer);
    }
    // The store takes the answer again: the next tick writes it with the row and frees it.
    try rig.t.db.exec("DROP TRIGGER no_answer");
    try s.send(.tick);
    try testing.expectEqual(@as(?[]u8, null), s.actor.entries.items[w].answer_unsaved);
    try testing.expect(!s.actor.entries.items[w].unsaved);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_w"));
    {
        const answer = try row_answer(rig.t.db, "yw_w");
        defer testing.allocator.free(answer);
        try testing.expectEqualStrings("The wombat report.", answer);
    }
    // The row ended before the scan's mark: the scan reads the rows again and indexes it.
    try testing.expectEqual(
        sources.Synced{ .written = 1, .scanned = 2 },
        try sources.sync_reports(testing.allocator, index),
    );
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(
        1,
        (try search.query(arena.allocator(), index, .{ .text = "wombat" })).len,
    );
    // No second end notice.
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "subagents scheduler: the close writes a waiting answer with its row once more" {
    var rig = try Rig.init();
    defer rig.deinit();
    // The warning of the unsaved answer is expected here: only errors go to the test output.
    testing.log_level = .err;
    defer testing.log_level = .warn;
    var s = rig.scheduler();
    var closed = false;
    defer if (!closed) s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try rig.t.db.exec("CREATE TRIGGER no_answer BEFORE UPDATE OF answer ON run WHEN NEW.id = " ++
        "'yw_w' AND NEW.answer <> OLD.answer BEGIN SELECT RAISE(ABORT, 'test'); END");
    s.send_end(.{ .turn_ended = .{ .run = w, .end = .{ .done = "The wombat report." } } });
    try testing.expect(s.actor.entries.items[w].answer_unsaved != null);
    try rig.t.db.exec("DROP TRIGGER no_answer");
    s.deinit();
    closed = true;
    const answer = try row_answer(rig.t.db, "yw_w");
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("The wombat report.", answer);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_w"));
}

/// Writes a live row that no entry holds, as a lost run table leaves it.
fn lost_row(db: Db, id: []const u8, state: run_module.State) !void {
    var run = try new_run(id, "sup:s1", false);
    defer run.deinit(testing.allocator);
    run.state = state;
    run.restart = .temporary;
    run.created_ms = 1;
    if (state == .sleeping) run.wait_kind = .message;
    try db_module.run_put(db, testing.allocator, &run, "s1", null);
}

test "subagents scheduler: resume a failed subagent from its row after restart" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const source: Run = .{
        .id = "yw_failed",
        .parent = "sup:s1",
        .state = .failed,
        .cause = .provider,
        .@"error" = "network error",
        .ended_ms = 42,
        .turns = 118,
        .attempts = 1,
        .plan = 23,
        .step = 2,
        .cwd = "/shared/checkout",
        .told = true,
    };
    try db_module.run_put(s.db, testing.allocator, &source, "s1", "last turn");
    try testing.expectEqual(0, try s.recover());
    const index = try s.find_for_resume(source.id) orelse return error.MissingFailedRun;
    try s.send(.{ .@"resume" = .{ .run = index, .text = "" } });
    const run = s.actor.get(index);
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings(source.cwd, run.cwd);
    try testing.expect(!run.worktree);
    try testing.expectEqual(source.plan, run.plan);
    try testing.expectEqual(source.step, run.step);
    try testing.expectEqual(source.turns, run.turns);
    try testing.expectEqual(source.attempts + 1, run.attempts);
    try testing.expectEqual(source.ended_ms, run.previous_ended_ms);
    try testing.expectEqual(0, run.ended_ms);
    try testing.expectEqualStrings("", run.@"error");
    const answer = try row_answer(s.db, source.id);
    defer testing.allocator.free(answer);
    try testing.expectEqualStrings("last turn", answer);
}

test "subagents scheduler: the workflow context is due until its notice is stored" {
    var rig = try Rig.init();
    defer rig.deinit();
    const id = "yw_stage";
    const DueRow = struct {
        /// What the runner of the run reads from its row at the start.
        fn read(db: Db, stored_at: ?i64) !bool {
            var row = try db_module.run_get(db, testing.allocator, id) orelse
                return error.MissingRun;
            defer row.deinit(testing.allocator);
            try testing.expect(row.resume_text.len > 0);
            return workflow_context.due(row, stored_at);
        }
    };
    {
        var s = rig.scheduler();
        defer s.deinit();
        const index = try s.start(try new_run(id, "sup:s1", false));
        // A runner that ends in its first start: due with no stored notice, and only then.
        const lost = try s.start(try new_run("yw_lost", "sup:s1", false));
        try s.send(.{ .exited = .{ .run = lost, .code = 9 } });
        try testing.expect(s.actor.get(lost).resume_text.len > 0);
        try testing.expect(workflow_context.due(s.actor.get(lost).*, null));
        try testing.expect(!workflow_context.due(s.actor.get(lost).*, 1));
        try s.send(.{ .report = .{ .run = index, .status = .pass } });
        try s.send(.{ .turn_ended = .{ .run = index, .end = .{ .done = "ok" } } });
        try testing.expectEqual(run_module.State.done, s.actor.get(index).state);
        try testing.expect(try s.resume_for_rework("sup:s1", id, "correct the failed check"));
        try testing.expectEqual(run_module.State.running, s.actor.get(index).state);
        try testing.expect(try DueRow.read(rig.t.db, 1));
    }
    var s = rig.scheduler();
    defer s.deinit();
    _ = try s.recover();
    const index = s.actor.find(id) orelse return error.MissingRun;
    try testing.expectEqual(run_module.State.running, s.actor.get(index).state);
    // The restart keeps the need, and a packet that is newer than the rework ends it.
    try testing.expect(try DueRow.read(rig.t.db, 1));
    const row_due_ms = s.actor.get(index).context_due_ms;
    try testing.expect(row_due_ms > 1);
    try testing.expect(!try DueRow.read(rig.t.db, row_due_ms));
}

fn adopted_events(db: Db) !i64 {
    var statement = try db.prepare("SELECT count(*) FROM event WHERE kind = 'adopted'");
    defer statement.finalize();
    _ = try statement.step();
    return statement.column_int(0);
}

test "subagents scheduler: tick adopts unowned live rows; running row dies as crash" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    try lost_row(rig.t.db, "yw_r", .running);
    try lost_row(rig.t.db, "yw_q", .queued);
    try lost_row(rig.t.db, "yw_s", .sleeping);
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 3), s.actor.entries.items.len);
    try testing.expectEqual(@as(i64, 3), try adopted_events(rig.t.db));
    // The running one lost its agent: it died, its row says so, and its parent heard it.
    const r = s.actor.get(s.actor.find("yw_r").?);
    try testing.expectEqual(run_module.State.died, r.state);
    try testing.expectEqual(run_module.EndCause.crash, r.cause);
    try testing.expectEqualStrings(
        "the agent exited (code -1) before finishing: no scheduler held it " ++
            "(its record was lost); its agent is gone",
        r.@"error",
    );
    try testing.expectEqual(run_module.State.died, try row_state(rig.t.db, "yw_r"));
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expectEqualStrings(
            "[ymir_subagent FAILED] **subagent** (runId `yw_r`, exit 1) (died: the agent exited " ++
                "(code -1) before finishing: no scheduler held it (its record was lost); " ++
                "its agent is gone) · cause crash\n\nIt was temporary: not restarted.\n" ++
                "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
                "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
                "Status: failed: crash\n" ++
                "Next: read its error; resume it once the cause is fixed, " ++
                "or do the task another way\n\n",
            mails[0].text,
        );
    }
    // The queued one runs; the sleeping one sleeps on.
    try testing.expectEqual(run_module.State.running, s.actor.get(s.actor.find("yw_q").?).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_q", rig.runners.spawned.items[0]);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(s.actor.find("yw_s").?).state);
    // The next check comes `ADOPT_CHECK_MS` later.
    try lost_row(rig.t.db, "yw_l", .queued);
    try s.send(.tick);
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_l"));
    rig.fake_clock.wall += ADOPT_CHECK_MS;
    try s.send(.tick);
    try testing.expect(s.actor.find("yw_l") != null);
    try testing.expectEqual(@as(i64, 4), try adopted_events(rig.t.db));
}

test "subagents scheduler: recover live rows with blank defaults" {
    var rig = try Rig.init();
    defer rig.deinit();
    var scheduler = rig.scheduler();
    defer scheduler.deinit();
    // Insert the stored JSON directly. The current writer uses names for these defaults.
    try rig.t.db.exec(
        \\INSERT INTO run (id, parent, state, created, data) VALUES
        \\('yw_r', 'sup:s1', 'running', 1, '{"id":"yw_r","parent":"sup:s1","cwd":".",
        \\ "agent":"subagent","thinking":"high","thinking_from":"start_subagent",
        \\ "state":"running","created_ms":1,"security":"full","restart":"","wait_kind":"",
        \\ "strategy":"","cleanup":"","held":"","cause":"none","retries":{"none":0,
        \\ "done":0,"login":0,"connection":0,"overload":0,"context_limit":0,"start":0,
        \\ "tool":0,"crash":0,"cancelled":0,"host_restart":0,"provider":0,"limit":0,
        \\ "quota":0,"other":0},"activity":"thinking"}'),
        \\('yw_d', 'sup:s1', 'done', 2, '{"id":"yw_d","parent":"sup:s1",
        \\ "state":"done","created_ms":2,"cleanup":"waiting","activity":""}');
    );
    const rows = try db_module.run_load(rig.t.db, testing.allocator, true);
    defer {
        for (rows) |*row| row.deinit(testing.allocator);
        testing.allocator.free(rows);
    }
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(run_module.Activity.thinking, rows[0].activity);
    try testing.expectEqual(run_module.Restart.transient, rows[0].restart);
    try testing.expectEqual(run_module.WaitKind.none, rows[0].wait_kind);
    try testing.expectEqual(run_module.Strategy.one_for_all, rows[0].strategy);
    try testing.expectEqual(run_module.Cleanup.none, rows[0].cleanup);
    try testing.expectEqual(run_module.Held.none, rows[0].held);
    try testing.expectEqual(run_module.Cleanup.waiting, rows[1].cleanup);
    try testing.expectEqual(run_module.Activity.unknown, rows[1].activity);

    try testing.expectEqual(2, try scheduler.recover());
    const recovered = scheduler.actor.get(scheduler.actor.find("yw_r").?);
    try testing.expectEqual(run_module.Activity.requesting, recovered.activity);
    const host_restart = @backingInt(run_module.EndCause.host_restart);
    try testing.expectEqual(1, recovered.retries.counts[host_restart]);
    try testing.expectEqual(1, rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_r", rig.runners.spawned.items[0]);
}

test "subagents scheduler: recovered host loss tells the parent why the process is gone" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    try lost_row(rig.t.db, "yw_r", .running);
    try testing.expectEqual(@as(u32, 1), try s.recover());
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir_subagent FAILED] **subagent** (runId `yw_r`, exit 1) (died: the agent exited " ++
            "(code -1) before finishing: the host that ran it stopped) · cause host_restart" ++
            "\n\nIt was temporary: not restarted.\n" ++
            "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
            "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
            "Status: failed: host_restart\n" ++
            "Next: resume it: subagent.handoff{id=\"yw_r\", restart=true, text=\"...\"}\n\n",
        mails[0].text,
    );
}

test "subagents scheduler: the parent and monitor hear only the crash that stays down" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const index = try s.start(try new_run("yw_crash", "sup:s1", false));
    try db_module.link_add(rig.t.db, "yw_monitor", "yw_crash", .monitor);
    const exited: Msg = .{ .exited = .{ .run = index, .code = 9 } };
    for (0..2) |_| {
        s.send_end(exited);
        try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));
        try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "yw_monitor"));
    }
    s.send_end(exited);
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir_subagent FAILED] **subagent** (runId `yw_crash`, exit 1) (died: the agent exited " ++
            "(code 9) before finishing) · attempt 3 · cause crash\n\nIt crashed again after 2 " ++
            "automatic restart(s) (at most 2 in 10 min): it stays down. " ++
            "Resume it (subagent.handoff{id=\"...\", restart=true, text=\"...\"}) " ++
            "once what kills it is fixed, or do its task another way.\n" ++
            "Usage: 0 turns, 0 tokens, 0 s active; answer cost own: cost unknown; " ++
            "subtree: cost unknown (excludes summaries and keepwarm)\n\n" ++
            "Status: failed: crash\nNext: read its error; resume it once the cause is fixed, " ++
            "or do the task another way\n\n",
        mails[0].text,
    );
    const down = try db_module.mail_take(rig.t.db, testing.allocator, "yw_monitor", 10);
    defer db_module.Mail.free_all(testing.allocator, down);
    try testing.expectEqual(@as(usize, 1), down.len);
    try testing.expectEqualStrings(
        "[ymir down] yw_crash (subagent) ended: died — " ++
            "the agent exited (code 9) before finishing",
        down[0].text,
    );
}

test "subagents scheduler: a monitor gets the down notice; there is no other end text" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const w = try s.start(try new_run("yw_w", "sup:s1", false));
    try db_module.link_add(rig.t.db, "yw_m", "yw_w", .monitor);
    try db_module.link_add(rig.t.db, "yw_x", "yw_w", .link);
    try s.send(.{ .turn_ended = .{
        .run = w,
        .end = .{ .failed = .{ .cause = .tool, .@"error" = "bad tool" } },
    } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "yw_m", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "[ymir down] yw_w (subagent) ended: failed — bad tool",
        mails[0].text,
    );
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "yw_x"));
    var old = try rig.t.db.prepare("SELECT count(*) FROM mail WHERE text LIKE '%[ymir end]%'");
    defer old.finalize();
    _ = try old.step();
    try testing.expectEqual(@as(i64, 0), old.column_int(0));
}

// no reference test: git grep -niE 'saved wait|typed.*wait' a0301b53d -- '*_test.odin'
test "typed wait scheduler: a full inbox cannot block a match or the deadline" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const now = s.clock.wall_ms();
    const matched = try s.start(try new_run("yw_match", "sup:s1", false));
    const expired = try s.start(try new_run("yw_expired", "sup:s1", false));
    for ([_]u32{ matched, expired }, [_]i64{ now + 1_000, now }) |run, until| {
        try s.send(.{ .turn_ended = .{ .run = run, .end = .{ .wait = .{
            .kind = .typed,
            .arg = "{\"targets\":[\"yw_child\"]}",
            .until_ms = until,
        } } } });
        const recipient = s.actor.get(run).id;
        for (0..1_025) |_| _ = try db_module.mail_send(rig.t.db, .{
            .event_kind = .message,
            .sender = "yw_other",
            .recipient = recipient,
        }, now);
    }
    _ = try db_module.mail_send(rig.t.db, .{
        .event_kind = .child_end,
        .sender = db_module.SENDER_YMIR,
        .recipient = "yw_match",
        .child_end = .{ .run = "yw_child", .status = .pass, .exit = 0 },
    }, now);
    try s.send(.tick);
    try testing.expectEqual(run_module.State.running, s.actor.get(expired).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(matched).state);
}

// reference: src/subagent_host/mail_state_test.odin:156
test "subagents scheduler: a mail row wakes a sleeping run; worktrees are prepared first" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .wait = .{ .kind = .message } } } });
    try s.check_mail();
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
    _ = try db_module.mail_send(
        rig.t.db,
        .{ .event_kind = .message, .sender = "main", .recipient = "yw_a", .text = "go" },
        5,
    );
    try s.check_mail();
    try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
    const w = try s.start(try new_run("yw_w", "sup:s1", true));
    try testing.expectEqualSlices(u32, &.{w}, rig.preparer.begun.items);
    try testing.expectEqual(run_module.State.queued, s.actor.get(w).state);
    try s.send(.{ .prepared = .{
        .run = w,
        .outcome = .{ .ready = .{ .path = "/wt", .branch = "ymir/yw_w" } },
    } });
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
}

test "subagents scheduler: a pause ends the process; the run sleeps through ticks until a resume" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
    try s.send(.{ .pause = .{ .run = a } });
    try testing.expectEqualStrings("yw_a", rig.runners.killed.items[0]);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
    try testing.expectEqual(run_module.WaitKind.paused, s.actor.get(a).wait_kind);
    try testing.expectEqual(run_module.State.sleeping, try row_state(rig.t.db, "yw_a"));
    // A second pause changes nothing; a tick does not wake it.
    try s.send(.{ .pause = .{ .run = a } });
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 1), rig.runners.killed.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
    try s.send(.{ .@"resume" = .{ .run = a, .text = "go on" } });
    try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
}

test "subagents scheduler: cancel and reload after a restart" {
    var rig = try Rig.init();
    defer rig.deinit();
    {
        var s = rig.scheduler();
        defer s.deinit();
        const a = try s.start(try new_run("yw_a", "sup:s1", false));
        const b = try s.start(try new_run("yw_b", "sup:s1", false));
        const c = try s.start(try new_run("yw_c", "sup:s1", false));
        try s.send(.{ .cancel = .{ .run = a } });
        try testing.expectEqualStrings("yw_a", rig.runners.killed.items[0]);
        try s.send(.{ .turn_ended = .{
            .run = b,
            .end = .{ .wait = .{ .kind = .timer, .until_ms = 99_999 } },
        } });
        _ = c;
    }
    var s = rig.scheduler();
    defer s.deinit();
    try testing.expectEqual(@as(u32, 2), try s.recover());
    const b = s.actor.find("yw_b").?;
    const c = s.actor.find("yw_c").?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(b).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(c).state);
    try testing.expectEqual(run_module.EndCause.host_restart, s.actor.get(c).cause);
    try testing.expectEqual(@as(?u32, null), s.actor.find("yw_a"));
}

test "subagents scheduler: a run paused by host stop is running again after recover" {
    var rig = try Rig.init();
    defer rig.deinit();
    try limits_module.write(rig.t.db, .{ .global = 1, .session = 1 });
    {
        var s = rig.scheduler();
        defer s.deinit();
        const a = try s.start(try new_run("yw_a", "sup:s1", false));
        const q = try s.start(try new_run("yw_q", "sup:s1", false));
        try testing.expectEqual(run_module.State.running, s.actor.get(a).state);
        try testing.expectEqual(run_module.State.queued, s.actor.get(q).state);
        s.pause_for_host_stop();
        try testing.expectEqual(run_module.State.sleeping, s.actor.get(a).state);
        try testing.expectEqual(run_module.WaitKind.paused, s.actor.get(a).wait_kind);
        try testing.expectEqual(run_module.PauseCause.host_restart, s.actor.get(a).pause_cause);
        // Host stop must not backfill freed slots with queued runs.
        try testing.expectEqual(run_module.State.queued, s.actor.get(q).state);
        try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
        try testing.expectEqual(@as(usize, 1), rig.runners.killed.items.len);
        try testing.expectEqualStrings("yw_a", rig.runners.killed.items[0]);
        var persisted = (try db_module.run_get(rig.t.db, testing.allocator, "yw_a")).?;
        defer persisted.deinit(testing.allocator);
        try testing.expectEqual(run_module.PauseCause.host_restart, persisted.pause_cause);
    }
    var s = rig.scheduler();
    defer s.deinit();
    try testing.expectEqual(@as(u32, 2), try s.recover());
    const a = s.actor.find("yw_a").?;
    const run_a = s.actor.get(a);
    try testing.expectEqual(run_module.State.running, run_a.state);
    try testing.expectEqual(run_module.WaitKind.none, run_a.wait_kind);
    try testing.expectEqual(run_module.PauseCause.manual, run_a.pause_cause);
    try testing.expectEqualStrings("", run_a.@"error");
    try testing.expectEqual(@as(u32, 2), run_a.attempts);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try testing.expectEqualStrings("yw_a", rig.runners.spawned.items[1]);
    // Completing the resumed run sends the usual completion mail to the parent.
    s.send_end(.{ .turn_ended = .{ .run = a, .end = .{ .done = "recovered ok" } } });
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.find(u8, mails[0].text, "recovered ok") != null);
}

test "subagents scheduler: a manual pause stays paused after recover" {
    var rig = try Rig.init();
    defer rig.deinit();
    {
        var s = rig.scheduler();
        defer s.deinit();
        const m = try s.start(try new_run("yw_m", "sup:s1", false));
        try s.send(.{ .pause = .{ .run = m, .reason = "user pause" } });
        try testing.expectEqual(run_module.State.sleeping, s.actor.get(m).state);
        try testing.expectEqual(run_module.WaitKind.paused, s.actor.get(m).wait_kind);
        try testing.expectEqual(run_module.PauseCause.manual, s.actor.get(m).pause_cause);
        // Host stop keeps an already-manual pause untouched.
        s.pause_for_host_stop();
        try testing.expectEqual(run_module.PauseCause.manual, s.actor.get(m).pause_cause);
    }
    var s = rig.scheduler();
    defer s.deinit();
    try testing.expectEqual(@as(u32, 1), try s.recover());
    const m = s.actor.find("yw_m").?;
    const run = s.actor.get(m);
    try testing.expectEqual(run_module.State.sleeping, run.state);
    try testing.expectEqual(run_module.WaitKind.paused, run.wait_kind);
    try testing.expectEqual(run_module.PauseCause.manual, run.pause_cause);
    try testing.expectEqualStrings("user pause", run.@"error");
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try Status.write_text(&w, run, Status.status_of(run, .{}));
    try testing.expectEqualStrings("idle: paused (manual)", w.buffered());
}

test "subagents scheduler: an old db row without pause_cause loads as manual" {
    var rig = try Rig.init();
    defer rig.deinit();
    try rig.t.db.exec(
        \\INSERT INTO run (id, parent, state, created, data) VALUES
        \\('yw_old_paused', 'sup:s1', 'sleeping', 1, '{"id":"yw_old_paused","parent":"sup:s1",
        \\ "cwd":".","state":"sleeping","wait_kind":"paused","created_ms":1}');
    );
    const loaded = try db_module.run_load(rig.t.db, testing.allocator, true);
    defer {
        for (loaded) |*row| row.deinit(testing.allocator);
        testing.allocator.free(loaded);
    }
    try testing.expectEqual(@as(usize, 1), loaded.len);
    try testing.expectEqual(run_module.PauseCause.manual, loaded[0].pause_cause);
    try testing.expectError(
        error.BadRow,
        run_module.Run.decode(testing.allocator, "{\"id\":\"yw_bad\",\"pause_cause\":\"bogus\"}"),
    );
    var s = rig.scheduler();
    defer s.deinit();
    try testing.expectEqual(@as(u32, 1), try s.recover());
    const idx = s.actor.find("yw_old_paused").?;
    const run = s.actor.get(idx);
    try testing.expectEqual(run_module.State.sleeping, run.state);
    try testing.expectEqual(run_module.WaitKind.paused, run.wait_kind);
    try testing.expectEqual(run_module.PauseCause.manual, run.pause_cause);
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    var buffer: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try Status.write_text(&w, run, Status.status_of(run, .{}));
    try testing.expectEqualStrings("idle: paused (manual)", w.buffered());
}

test {
    // The housekeeping tests: no other test file imports it.
    _ = @import("housekeeping.zig");
}

// no reference test: approved difference,
// docs/lessons/decision/a-long-tool-call-puts-a-subagent-in-a-long-running-state-that-t.md
test "subagents scheduler: a long call with no progress gets one urgent mail with the evidence" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    s.actor.config.idle_alarm_min = 0;
    const FixedCpu = struct {
        cpu: ?u64 = 7,
        fn sample(context: *anyopaque, _: *const Run) ?u64 {
            const probe: *@This() = @ptrCast(@alignCast(context));
            return probe.cpu;
        }
    };
    var fixed: FixedCpu = .{};
    s.options.probe = .{ .context = &fixed, .cpu_fn = FixedCpu.sample };
    const run = try s.start(try new_run("yw_h", "sup:s1", false));
    try s.send(.{ .activity = .{ .run = run, .tool = true, .name = "bash", .call = "make" } });
    // A tick each 30 s for 16 min.
    for (0..32) |_| {
        rig.fake_clock.wall += 30_000;
        try s.send(.tick);
    }
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(mails[0].urgent);
    try testing.expectEqualStrings(
        "[ymir] subagent yw_h shows no progress in one long tool call " ++
            "(bash: make, 15 min): CPU 0 for 10 min, no output for 10 min, no wait reason: " ++
            "check on it (subagent.status{id=\"yw_h\"}), steer it " ++
            "(msg{to=\"yw_h\", text=\"...\"}) or cancel it (subagent.cancel{id=\"yw_h\"}).",
        mails[0].text,
    );
}

// no reference test: automatic overnight subagent failover via CredentialPool is new in Ymir
test "subagents scheduler: failover rotates on login within SafetyCap without escalating" {
    var rig = try Rig.init();
    defer rig.deinit();

    var pool = try credential_pool.CredentialPool.open_memory();
    defer pool.deinit();
    try pool.upsert_slot(.{
        .id = "agy:main",
        .provider = "antigravity",
        .kind = .cli_profile,
        .batch = "impl-med",
        .secret_ref = "profile-1",
    });
    try pool.upsert_slot(.{
        .id = "openai:sub1",
        .provider = "openai-chatgpt",
        .kind = .oauth_sub,
        .batch = "impl-med",
        .secret_ref = "tok-1",
    });

    const policy: credential_pool.SettingsRoutingPolicy = .{
        .safety_cap = .{
            .max_effort = .medium,
            .allowed_targets = &.{
                .{ .provider = "antigravity", .max_effort = .medium, .batch = "impl-med" },
                .{ .provider = "openai-chatgpt", .max_effort = .medium, .batch = "impl-med" },
            },
            .require_allowlist = true,
        },
    };

    const IntentCtx = struct {
        fn resolve(
            _: *anyopaque,
            arena: std.mem.Allocator,
            _: *const Run,
        ) error{OutOfMemory}!?credential_pool.RoutingIntent {
            return credential_pool.routing_intent_from_spec(arena, .{
                .batch = "impl-med",
                // Workflow asks for xhigh first (dropped by SafetyCap), then medium.
                .target_specs = &.{
                    "antigravity:claude-sonnet-4-6@medium",
                    "openai-chatgpt:gpt-5.4@xhigh",
                    "openai-chatgpt:gpt-5.4@medium",
                },
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        }
    };
    var dummy_ctx: u8 = 0;

    var s = Scheduler.init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .failover = .{
            .pool = &pool,
            .policy = &policy,
            .routing_intent = .{ .context = &dummy_ctx, .resolve_fn = IntentCtx.resolve },
        },
    });
    defer s.deinit();

    var initial = try new_run("yw_fo1", "sup:s1", false);
    initial.model = try testing.allocator.dupe(u8, "antigravity/claude-sonnet-4-6");
    initial.thinking = .medium;
    const w = try s.start(initial);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // Antigravity fails with Authentication required (.login).
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .login,
        .@"error" = "antigravity: Authentication required",
    } } } });

    // Subagent automatically rotated within SafetyCap (never xhigh!) and re-spawned.
    const run = s.actor.get(w);
    try testing.expectEqual(run_module.State.running, run.state);
    try testing.expectEqualStrings("openai-chatgpt/gpt-5.4", run.model);
    try testing.expectEqual(thinking_module.Level.medium, run.thinking.level_of().?);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try testing.expectEqualStrings(
        "rotated antigravity/claude-sonnet-4-6@medium -> openai-chatgpt/gpt-5.4@medium (login)",
        run.note,
    );

    // Dead Antigravity slot is marked auth_failed in CredentialPool.
    var agy_slot = (try pool.get_slot(testing.allocator, "agy:main")).?;
    defer agy_slot.deinit(testing.allocator);
    try testing.expect(agy_slot.auth_failed);

    // Parent received the concise rotation notice.
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expectEqualStrings(
        "rotated antigravity/claude-sonnet-4-6@medium -> openai-chatgpt/gpt-5.4@medium (login)",
        mails[0].text,
    );
}

// no reference test: automatic overnight subagent failover on 5h quota and all_exhausted is new
test "subagents scheduler: failover rotates on 5h quota and fails clearly when all_exhausted" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.fake_clock.wall = 1_700_000_000_000;

    var pool = try credential_pool.CredentialPool.open_memory();
    defer pool.deinit();
    try pool.upsert_slot(.{
        .id = "anth:1",
        .provider = "anthropic",
        .kind = .api_key,
        .secret_ref = "sk-1",
    });
    try pool.upsert_slot(.{
        .id = "oai:1",
        .provider = "openai",
        .kind = .api_key,
        .secret_ref = "sk-2",
    });

    const policy: credential_pool.SettingsRoutingPolicy = .{
        .safety_cap = .{ .max_effort = .medium },
        .default_targets = &.{
            .{ .provider = "anthropic", .model = "claude-sonnet-4-6", .effort = .medium },
            .{ .provider = "openai", .model = "gpt-5.4", .effort = .medium },
        },
    };

    var s = Scheduler.init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .failover = .{
            .pool = &pool,
            .policy = &policy,
        },
    });
    defer s.deinit();

    var initial = try new_run("yw_fo2", "sup:s1", false);
    initial.model = try testing.allocator.dupe(u8, "anthropic/claude-sonnet-4-6");
    initial.thinking = .medium;
    const w = try s.start(initial);

    // First failure: anthropic hits 5h quota -> rotates to openai/gpt-5.4@medium.
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .quota,
        .@"error" = "5h window exhausted",
    } } } });
    const after_first = s.actor.get(w);
    try testing.expectEqual(run_module.State.running, after_first.state);
    try testing.expectEqualStrings("openai/gpt-5.4", after_first.model);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    var anth_slot = (try pool.get_slot(testing.allocator, "anth:1")).?;
    defer anth_slot.deinit(testing.allocator);
    try testing.expectEqual(
        rig.fake_clock.wall + credential_pool.WINDOW_5H_MS,
        anth_slot.window_exhausted_until_ms,
    );

    // Second failure: openai ALSO hits 5h quota -> all configured targets exhausted!
    rig.fake_clock.wall += 10_000;
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .failed = .{
        .cause = .quota,
        .@"error" = "5h window exhausted on openai",
    } } } });
    const after_second = s.actor.get(w);
    try testing.expectEqual(run_module.State.failed, after_second.state);
    try testing.expectEqual(run_module.EndCause.quota, after_second.cause);
    try testing.expect(
        std.mem.find(u8, after_second.@"error", "all configured failover targets exhausted") !=
            null,
    );
    try testing.expect(
        std.mem.find(u8, after_second.@"error", "anthropic/claude-sonnet-4-6@medium: window_5h") !=
            null,
    );
    try testing.expect(
        std.mem.find(u8, after_second.@"error", "openai/gpt-5.4@medium: window_5h") != null,
    );
    var expected_next_buf: [64]u8 = undefined;
    const expected_next = try std.fmt.bufPrint(
        &expected_next_buf,
        "earliest next_available_ms={d}",
        .{1_700_000_000_000 + credential_pool.WINDOW_5H_MS},
    );
    try testing.expect(std.mem.find(u8, after_second.@"error", expected_next) != null);
}

test "subagents scheduler: subscription cost estimate lands on run row and end notice" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var ymir_path_buf: [256]u8 = undefined;
    const ymir_path = std.mem.printSentinel(
        &ymir_path_buf,
        ".zig-cache/tmp/{s}/ymir.db",
        .{&tmp.sub_path},
        0,
    ) catch unreachable;
    var refusal: store.Refusal = .{};
    var ymir_db = try store.open(.ymir, ymir_path, .read_write, &refusal);
    defer ymir_db.close();
    try prices.put_manual(ymir_db, testing.allocator, .{
        .provider = "anthropic",
        .model = "claude-sonnet-4-6",
        .kind = .manual,
        .source_url = "",
        .fetched_at = 0,
        .snapshot = "{\"rates\":{\"input\":3.0,\"output\":15.0," ++
            "\"cache_read\":0.3,\"cache_write\":3.75}}",
    });
    var db_pricer: prices.DbPricer = .{ .db = ymir_db, .gpa = testing.allocator };
    var s = rig.scheduler();
    defer s.deinit();
    s.options.pricer = db_pricer.pricer();

    // 1. Subscription route (fallback claude-subscription -> anthropic), no reported cost.
    var sub_run = try new_run("yw_sub_cost", "sup:s1", false);
    try sub_run.set(testing.allocator, "model", "claude-subscription/claude-sonnet-4-6");
    const w_sub = try s.start(sub_run);
    try s.send(.{ .usage = .{
        .run = w_sub,
        .call = .{ .input = 100_000, .output = 10_000, .cost = 0, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = w_sub, .end = .{ .done = "sub ok" } } });

    // 2. Provider-reported cost lands in cost_reported alongside cost_estimate.
    var rep_run = try new_run("yw_rep_cost", "sup:s2", false);
    try rep_run.set(testing.allocator, "model", "anthropic/claude-sonnet-4-6");
    const w_rep = try s.start(rep_run);
    try s.send(.{ .usage = .{
        .run = w_rep,
        .call = .{ .input = 100_000, .output = 10_000, .cost = 0.52, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = w_rep, .end = .{ .done = "rep ok" } } });

    // 3. Unpriced model keeps cost_estimate null and notice says cost unknown.
    var unk_run = try new_run("yw_unk_cost", "sup:s3", false);
    try unk_run.set(testing.allocator, "model", "unknown-provider/no-price-model");
    const w_unk = try s.start(unk_run);
    try s.send(.{ .usage = .{
        .run = w_unk,
        .call = .{ .input = 100_000, .output = 10_000, .cost = 0, .calls = 1 },
    } });
    try s.send(.{ .turn_ended = .{ .run = w_unk, .end = .{ .done = "unk ok" } } });

    // Verify SQLite columns directly.
    {
        var stmt = try rig.t.db.prepare(
            "SELECT cost_reported, cost_estimate FROM run WHERE id = 'yw_sub_cost'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqual(@as(f64, 0), stmt.column_float(0));
        try testing.expect(stmt.column_type(1) != .null);
        try testing.expectApproxEqAbs(@as(f64, 0.45), stmt.column_float(1), 1e-9);
    }
    {
        var stmt = try rig.t.db.prepare(
            "SELECT cost_reported, cost_estimate FROM run WHERE id = 'yw_rep_cost'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectApproxEqAbs(@as(f64, 0.52), stmt.column_float(0), 1e-9);
        try testing.expect(stmt.column_type(1) != .null);
        try testing.expectApproxEqAbs(@as(f64, 0.45), stmt.column_float(1), 1e-9);
    }
    {
        var stmt = try rig.t.db.prepare(
            "SELECT cost_reported, cost_estimate FROM run WHERE id = 'yw_unk_cost'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqual(@as(f64, 0), stmt.column_float(0));
        try testing.expect(stmt.column_type(1) == .null);
    }

    // Verify end notices for all three runs.
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.find(
            u8,
            mails[0].text,
            "answer cost own: estimated $0.45; subtree: estimated $0.45",
        ) != null);
    }
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s2", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.find(
            u8,
            mails[0].text,
            "answer cost own: reported $0.52; subtree: reported $0.52",
        ) != null);
    }
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s3", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
        try testing.expect(std.mem.find(
            u8,
            mails[0].text,
            "answer cost own: cost unknown; subtree: cost unknown",
        ) != null);
    }
}

test "subagents scheduler: cost_text formats small estimates and unknown" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try cost_text(&w, 0, 0.001);
    try testing.expectEqualStrings("estimated <$0.01", w.buffered());
    w = .fixed(&buf);
    try cost_text(&w, 0, null);
    try testing.expectEqualStrings("cost unknown", w.buffered());
    w = .fixed(&buf);
    try cost_text(&w, 0.002, 0.50);
    try testing.expectEqualStrings("reported <$0.01", w.buffered());
}

test "subagent model change: known provider id is not refused when a slot shares its label" {
    var rig = try Rig.init();
    defer rig.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [256]u8 = undefined;
    const root = try std.mem.print(&root_buf, ".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const db_path = try credential_pool.pool_path(testing.allocator, root);
    defer testing.allocator.free(db_path);
    {
        var pool = try credential_pool.CredentialPool.open(db_path);
        defer pool.deinit();
        try pool.upsert_slot(.{
            .id = "openai",
            .provider = "anthropic",
            .kind = .api_key,
            .secret_ref = "sk-fake-1",
        });
        try pool.upsert_slot(.{
            .id = "claude2",
            .provider = "anthropic",
            .kind = .oauth_sub,
            .secret_ref = "sk-fake-2",
        });
    }

    var s = rig.scheduler();
    defer s.deinit();
    s.options.state_root = root;
    const w = try s.start(try new_run("yw_m1", "sup:s1", false));
    _ = w;

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Known provider id "openai" must not be refused and must not open global.db.
    const ok_why = try s.change_model(arena, "sup:s1", "yw_m1", .{
        .model = "openai/gpt-5",
        .thinking = null,
    });
    try testing.expectEqualStrings("", ok_why);
    try testing.expectEqual(@as(u32, 0), s.slot_lookup_opens);

    // Unknown provider id "claude2" that matches an oauth_sub slot is still refused.
    const bad_why = try s.change_model(arena, "sup:s1", "yw_m1", .{
        .model = "claude2/claude-opus-5-5",
        .thinking = null,
    });
    try testing.expectEqualStrings(
        "\"claude2\" is a credential slot label, not a provider; " ++
            "use claude-subscription/claude-opus-5-5",
        bad_why,
    );
    try testing.expectEqual(@as(u32, 1), s.slot_lookup_opens);

    // A second unknown provider lookup reuses the cached handle instead of reopening global.db.
    const other_why = try s.change_model(arena, "sup:s1", "yw_m1", .{
        .model = "custom-provider/model-x",
        .thinking = null,
    });
    try testing.expectEqualStrings("", other_why);
    try testing.expectEqual(@as(u32, 1), s.slot_lookup_opens);
}

test "subagents scheduler: auto-sleeping parent wakes on first child end mail or incoming mail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();

    var p_run = try new_run("yw_p", "sup:s1", false);
    p_run.role = .orchestrator;
    p_run.report = .none;
    const p = try s.start(p_run);
    const c1 = try s.start(try new_run("yw_c1", "yw_p", false));
    const c2 = try s.start(try new_run("yw_c2", "yw_p", false));

    // Parent ends plain-text turn with no report while 2 children are live -> sleeps silently.
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .done = "tracking" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try testing.expectEqual(run_module.State.sleeping, try row_state(rig.t.db, "yw_p"));
    var buf: [256]u8 = undefined;
    try testing.expect((try db_module.mail_pending(rig.t.db, &buf, "sup:s1", "", 0)) == null);

    // First of 2 children finishes -> delivers end mail to parent and wakes parent immediately.
    s.actor.get(c1).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = c1, .end = .{ .done = "c1 ok" } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(c2).state);
    const child_mail = try db_module.mail_pending(rig.t.db, &buf, "yw_p", "", 0);
    try testing.expect(child_mail != null);
    // Mark that mail read before testing incoming mail wake.
    const taken = try db_module.mail_take(rig.t.db, testing.allocator, "yw_p", 10);
    defer {
        for (taken) |*row| row.deinit(testing.allocator);
        testing.allocator.free(taken);
    }

    // Parent ends plain-text turn again while c2 is still live -> sleeps, then wakes on mail.
    try s.send(.{ .turn_ended = .{ .run = p, .end = .{ .done = "still tracking" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    try s.check_mail();
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(p).state);
    _ = try db_module.mail_send(
        rig.t.db,
        .{ .event_kind = .message, .sender = "main", .recipient = "yw_p", .text = "status?" },
        10,
    );
    try s.check_mail();
    try testing.expectEqual(run_module.State.running, s.actor.get(p).state);
}

test "subagents scheduler: patch_workflow accepts matching journaled cleanup step" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();

    const old_code =
        \\local r = cleanup{id = "yw_child"}
        \\sleep{ms = 60000}
        \\return r.ok and "old" or "err"
    ;
    const new_code =
        \\local r = cleanup{id = "yw_child"}
        \\sleep{ms = 60000}
        \\return r.ok and "patched" or "err"
    ;

    const step1 = try workflow_journal.journal_begin(
        rig.t.db,
        "yw_wf",
        .cleanup,
        "{\"id\":\"yw_child\"}",
        1_000,
    );
    try workflow_journal.journal_end(
        rig.t.db,
        step1,
        .{ .done = "{\"ok\":true,\"removed\":true}" },
        1_001,
    );

    var wf_run = try new_run("yw_wf", "sup:s1", false);
    wf_run.role = .workflow;
    try wf_run.set(testing.allocator, "workflow_code", old_code);
    const wf = try s.start(wf_run);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf).state);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const patch = try s.patch_workflow(arena.allocator(), wf, new_code);
    try testing.expectEqual(.resumed, std.meta.activeTag(patch));
    try testing.expectEqualStrings(new_code, s.actor.get(wf).workflow_code);

    const steps = try workflow_journal.journal_load(rig.t.db, arena.allocator(), "yw_wf");
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqual(workflow_journal.Verb.cleanup, steps[0].verb);
    try testing.expectEqual(workflow_journal.Verb.sleep, steps[1].verb);
}

test "subagents scheduler: patch_workflow refuses diverging journaled cleanup step" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();

    const old_code =
        \\local r = cleanup{id = "yw_child"}
        \\sleep{ms = 60000}
        \\return r.ok and "old" or "err"
    ;
    const diverging_code =
        \\local r = cleanup{id = "yw_other"}
        \\sleep{ms = 60000}
        \\return r.ok and "bad" or "err"
    ;

    const step1 = try workflow_journal.journal_begin(
        rig.t.db,
        "yw_wf_div",
        .cleanup,
        "{\"id\":\"yw_child\"}",
        1_000,
    );
    try workflow_journal.journal_end(
        rig.t.db,
        step1,
        .{ .done = "{\"ok\":true,\"removed\":true}" },
        1_001,
    );

    var wf_run = try new_run("yw_wf_div", "sup:s1", false);
    wf_run.role = .workflow;
    try wf_run.set(testing.allocator, "workflow_code", old_code);
    const wf = try s.start(wf_run);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf).state);

    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const patch = try s.patch_workflow(arena.allocator(), wf, diverging_code);
    try testing.expectEqual(.refused, std.meta.activeTag(patch));
    try testing.expect(std.mem.find(u8, patch.refused, "diverged at step 1") != null);
    try testing.expectEqualStrings(old_code, s.actor.get(wf).workflow_code);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf).state);

    const steps = try workflow_journal.journal_load(rig.t.db, arena.allocator(), "yw_wf_div");
    try testing.expectEqual(@as(usize, 2), steps.len);
}

test "S8 C11: default config nudges once with deliver_hint then fails EndCause.no_report" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    // Default Actor.Config has enforce_done = true.
    try testing.expect(s.actor.config.enforce_done);

    var run = try new_run("yw_c11", "sup:s1", false);
    run.report = .none;
    run.kind = .fix;
    const w = try s.start(run);

    // First turn end without done{}: nudged once with deliver_hint(.fix).
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "finished without done" } } });
    try testing.expectEqual(run_module.State.running, s.actor.get(w).state);
    try testing.expect(s.actor.get(w).no_done_nudged);
    try testing.expect(std.mem.find(
        u8,
        s.actor.get(w).resume_text,
        @import("result.zig").done_hint(.fix),
    ) != null);
    {
        const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
        defer db_module.Mail.free_all(testing.allocator, mails);
        try testing.expectEqual(@as(usize, 1), mails.len);
    }

    // Second turn end without done{}: fails with EndCause.no_report and surfaces in status/mail.
    try s.send(.{ .turn_ended = .{ .run = w, .end = .{ .done = "still no done" } } });
    const ended = s.actor.get(w);
    try testing.expectEqual(run_module.State.failed, ended.state);
    try testing.expectEqual(run_module.EndCause.no_report, ended.cause);
    const st = Status.status_of(ended, .{});
    try testing.expectEqual(Status.Phase.failed, st.phase);
    try testing.expectEqual(Status.Reason.no_report, st.reason);

    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    try testing.expect(std.mem.find(u8, mails[0].text, "[ymir_subagent FAILED]") != null);
    try testing.expect(std.mem.find(u8, mails[0].text, "cause no_report") != null);
    try testing.expect(
        std.mem.find(u8, mails[0].text, "Status: failed: no_report (nudged once)") != null,
    );
    try testing.expect(std.mem.find(u8, mails[0].text, "ask it to end with done{}") != null);
}

test "S8 C13: parent auto-sleeps with live children and wakes per child" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Start parent orchestrator (no done{} yet) and two child subagents.
    var p_run = try new_run("yw_orch", "sup:s1", false);
    p_run.role = .orchestrator;
    p_run.report = .none;
    const parent = try s.start(p_run);
    const c1 = try s.start(try new_run("yw_c1", "yw_orch", false));
    const c2 = try s.start(try new_run("yw_c2", "yw_orch", false));

    // Parent ends turn without done{} and without explicit wait{} while 2 children are live:
    // enters .sleeping (WaitKind.children, wait_any_child = true), NOT nudged/failed.
    try s.send(.{ .turn_ended = .{ .run = parent, .end = .{ .done = "dispatched both" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(parent).state);
    try testing.expectEqual(run_module.WaitKind.children, s.actor.get(parent).wait_kind);
    try testing.expect(s.actor.get(parent).wait_any_child);
    try testing.expect(!s.actor.get(parent).no_done_nudged);

    // Child 1 finishes -> parent automatically wakes (running).
    try s.send(.{ .turn_ended = .{ .run = c1, .end = .{ .done = "child 1 done" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(c1).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(parent).state);

    // Child 2 is still live in DB, so C12 live-child check still sees yw_c2.
    const live_after_c1 = try db_module.run_live_child_ids(rig.t.db, arena, "yw_orch");
    try testing.expectEqual(@as(usize, 1), live_after_c1.len);
    try testing.expectEqualStrings("yw_c2", live_after_c1[0]);

    // Parent ends turn again while child 2 still runs -> auto-sleeps again.
    try s.send(.{ .turn_ended = .{ .run = parent, .end = .{ .done = "waiting for c2" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(parent).state);
    try testing.expectEqual(run_module.WaitKind.children, s.actor.get(parent).wait_kind);

    // Child 2 finishes -> parent wakes again, and now 0 live children remain.
    try s.send(.{ .turn_ended = .{ .run = c2, .end = .{ .done = "child 2 done" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(c2).state);
    try testing.expectEqual(run_module.State.running, s.actor.get(parent).state);
    const live_after_c2 = try db_module.run_live_child_ids(rig.t.db, arena, "yw_orch");
    try testing.expectEqual(@as(usize, 0), live_after_c2.len);

    // Parent now calls done{} (report = .pass) and completes cleanly.
    s.actor.get(parent).report = .pass;
    try s.send(.{ .turn_ended = .{ .run = parent, .end = .{ .done = "all done" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(parent).state);
    try testing.expectEqual(run_module.EndCause.done, s.actor.get(parent).cause);
}

const FakeRevisionResolver = struct {
    commit: ?[]const u8 = null,

    fn resolver(self: *FakeRevisionResolver) Scheduler.RevisionResolver {
        return .{ .context = self, .resolve_fn = resolve };
    }

    fn resolve(
        raw: *anyopaque,
        arena: std.mem.Allocator,
        _: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        const self: *@This() = @ptrCast(@alignCast(raw));
        const commit = self.commit orelse return null;
        return try arena.dupe(u8, commit);
    }
};

fn send_workflow_start(
    s: *Scheduler,
    db: Db,
    arena: std.mem.Allocator,
    parent: []const u8,
    run_id: []const u8,
    wf_name: []const u8,
    code: []const u8,
    idempotency_key: []const u8,
    source_revision: workflow_journal.SourceRevision,
    enqueued_commit: []const u8,
    now_ms: i64,
) !requests_module.Reply {
    const wf_run: Run = .{
        .role = .workflow,
        .worktree = false,
        .id = run_id,
        .name = if (wf_name.len > 0) wf_name else "workflow",
        .parent = parent,
        .task = "workflow",
        .workflow_code = code,
        .workflow_name = wf_name,
    };
    const call_id = try requests_module.send(db, testing.allocator, parent, .{
        .kind = .start,
        .run = wf_run,
        .idempotency_key = idempotency_key,
        .source_revision = source_revision,
        .enqueued_commit = enqueued_commit,
    }, now_ms);
    _ = try requests_module.serve(s);
    const raw = (try db_module.reply_take(db, arena, call_id)) orelse
        return error.TestUnexpectedResult;
    return try requests_module.parse_reply(arena, raw.text);
}

test "subagent start: a workflow child with request=N puts the request row in its lane" {
    var rig = try Rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const planner_path = try arena.printSentinel("{s}/planner.db", .{root}, 0);
    var refusal: store.Refusal = .{};
    var planner_db = try store.open(.planner, planner_path, .read_write, &refusal);
    defer planner_db.close();
    const row = (try backlog.add(planner_db, "/p", .{
        .kind = .request,
        .text = "Do the work",
        .state = .queued,
        .actor = .model,
    }, 10)).ok;
    const code = "local a = subagent.start{{task=\"build it\", query_skip=\"workflow test\", " ++
        "request={d}}}\nreturn a.run";

    // The scheduler has the folder of planner.db: the child starts and the row names it.
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .state_root = root,
        .project_root = "/p",
    });
    defer s.deinit();
    const linked = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_wf_request",
        "lane",
        try arena.print(code, .{row}),
        "",
        .latest,
        "1234567890abcdef",
        1_000,
    );
    try testing.expect(linked.ok);
    try testing.expectEqual(2, s.actor.entries.items.len);
    const child = s.actor.get(1);
    try testing.expectEqualStrings("yw_wf_request", child.parent);
    const in_lane = try backlog.get(planner_db, arena, "/p", row) orelse return error.NoRow;
    try testing.expectEqual(backlog.State.in_lane, in_lane.state);
    try testing.expectEqualStrings(child.id, in_lane.run);

    // A row that is not open starts no child.
    const not_open = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_wf_closed",
        "lane-b",
        try arena.print(code, .{row + 98}),
        "",
        .latest,
        "1234567890abcdef",
        1_100,
    );
    try testing.expect(not_open.ok);
    try testing.expectEqual(3, s.actor.entries.items.len);
    try testing.expectEqualStrings("yw_wf_closed", s.actor.get(2).id);
    try testing.expectEqual(run_module.State.failed, s.actor.get(2).state);
    errdefer std.debug.print("{s}\n", .{s.actor.get(2).@"error"});
    try testing.expect(std.mem.find(u8, s.actor.get(2).@"error", try arena.print(
        "subagent start: request {d} is not an open request row; " ++
            "db{{from=\"requests\"}} lists the rows",
        .{row + 98},
    )) != null);
}

test "subagent start: a workflow child with request=N is refused on a host with no planner.db" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const reply = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_wf_bare",
        "lane",
        "local a = subagent.start{task=\"build it\", query_skip=\"workflow test\", request=1}\n" ++
            "return a.run",
        "",
        .latest,
        "1234567890abcdef",
        1_000,
    );
    try testing.expect(reply.ok);
    try testing.expectEqual(1, s.actor.entries.items.len);
    try testing.expectEqual(run_module.State.failed, s.actor.get(0).state);
    errdefer std.debug.print("{s}\n", .{s.actor.get(0).@"error"});
    try testing.expect(std.mem.find(
        u8,
        s.actor.get(0).@"error",
        "subagent start: request needs planner.db, which the host of this workflow did not " ++
            "open; start the lane without request",
    ) != null);
}

test "subagents scheduler: workflow idempotency_key deduplicates live and done runs" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const code = "sleep{ms = 60000}\nreturn 'ok'";
    // 1. First start creates yw_idem_1.
    const r1 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_idem_1",
        "deploy",
        code,
        "key-deploy-1",
        .latest,
        "",
        1_000,
    );
    try testing.expect(r1.ok);
    try testing.expectEqualStrings("yw_idem_1", r1.id);
    try testing.expectEqual(@as(usize, 1), s.actor.entries.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(0).state);

    // 2. Duplicate while live returns existing run id without triggering live-name refusal.
    const r2 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_idem_2",
        "deploy",
        code,
        "key-deploy-1",
        .latest,
        "",
        1_100,
    );
    try testing.expect(r2.ok);
    try testing.expectEqualStrings("yw_idem_1", r2.id);
    try testing.expectEqual(@as(usize, 1), s.actor.entries.items.len);

    // 3. Complete yw_idem_1; duplicate after completion still returns yw_idem_1.
    rig.fake_clock.wall += 70_000;
    try s.send(.tick);
    try testing.expectEqual(run_module.State.done, s.actor.get(0).state);

    const r3 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_idem_3",
        "deploy",
        code,
        "key-deploy-1",
        .latest,
        "",
        72_000,
    );
    try testing.expect(r3.ok);
    try testing.expectEqualStrings("yw_idem_1", r3.id);
    try testing.expectEqual(@as(usize, 1), s.actor.entries.items.len);

    // 4. Different idempotency_key under same parent starts a new run.
    const r4 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_idem_4",
        "deploy-b",
        code,
        "key-deploy-2",
        .latest,
        "",
        73_000,
    );
    try testing.expect(r4.ok);
    try testing.expectEqualStrings("yw_idem_4", r4.id);
    try testing.expectEqual(@as(usize, 2), s.actor.entries.items.len);

    // 5. Same idempotency_key under a different parent starts a distinct run.
    const r5 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s2",
        "yw_idem_5",
        "deploy-c",
        code,
        "key-deploy-1",
        .latest,
        "",
        74_000,
    );
    try testing.expect(r5.ok);
    try testing.expectEqualStrings("yw_idem_5", r5.id);
    try testing.expectEqual(@as(usize, 3), s.actor.entries.items.len);
}

test "subagents scheduler: workflow source_revision pinned refuses drift and latest continues" {
    var rig = try Rig.init();
    defer rig.deinit();
    var fake_rev: FakeRevisionResolver = .{ .commit = "aaa111111111" };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),

        .revision_resolver = fake_rev.resolver(),
    });
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Case A: pinned succeeds when HEAD matches enqueued_commit across resume.
    const r_ok = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_pin_ok",
        "",
        "sleep{ms = 5000}\nreturn 'pinned-ok'",
        "",
        .pinned,
        "",
        1_000,
    );
    try testing.expect(r_ok.ok);
    const ok_idx = s.actor.find("yw_pin_ok").?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(ok_idx).state);
    const meta_ok = (try workflow_journal.load_run_meta(rig.t.db, arena, "yw_pin_ok")).?;
    try testing.expectEqual(workflow_journal.SourceRevision.pinned, meta_ok.source_revision);
    try testing.expectEqualStrings("aaa111111111", meta_ok.enqueued_commit);

    rig.fake_clock.wall += 10_000;
    try s.send(.tick);
    try testing.expectEqual(run_module.State.done, s.actor.get(ok_idx).state);
    try testing.expectEqualStrings("pinned-ok", s.actor.get(ok_idx).result);

    // Case B: pinned refuses BEFORE running Lua code when HEAD changes before resume.
    fake_rev.commit = "ccc333333333";
    const r_drift = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_pin_drift",
        "",
        "sleep{ms = 5000}\ncleanup{id = 'yw_never'}\nreturn 'must-not-run'",
        "",
        .pinned,
        "",
        20_000,
    );
    try testing.expect(r_drift.ok);
    const drift_idx = s.actor.find("yw_pin_drift").?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(drift_idx).state);

    fake_rev.commit = "ddd444444444";
    rig.fake_clock.wall += 10_000;
    try s.send(.tick);
    try testing.expectEqual(run_module.State.failed, s.actor.get(drift_idx).state);
    try testing.expect(
        std.mem.find(u8, s.actor.get(drift_idx).@"error", "source_revision_changed") != null,
    );
    const drift_steps = try workflow_journal.journal_load(rig.t.db, arena, "yw_pin_drift");
    try testing.expectEqual(@as(usize, 1), drift_steps.len);
    try testing.expectEqual(workflow_journal.State.failed, drift_steps[0].state);
    try testing.expectEqual(workflow_journal.Cause.source_revision_changed, drift_steps[0].cause);

    // Case C: latest continues normally when HEAD changes before resume.
    fake_rev.commit = "eee555555555";
    const r_latest = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_latest_ok",
        "",
        "sleep{ms = 5000}\nreturn 'latest-ok'",
        "",
        .latest,
        "",
        40_000,
    );
    try testing.expect(r_latest.ok);
    const latest_idx = s.actor.find("yw_latest_ok").?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(latest_idx).state);

    fake_rev.commit = "fff666666666";
    rig.fake_clock.wall += 10_000;
    try s.send(.tick);
    try testing.expectEqual(run_module.State.done, s.actor.get(latest_idx).state);
    try testing.expectEqualStrings("latest-ok", s.actor.get(latest_idx).result);
}

test "subagents scheduler: workflow tell formats TOON and caps parent mail at 4 KiB" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const code =
        \\sleep{ms = 1000}
        \\return string.rep("payload-line-0123456789\n", 400)
    ;
    const r = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_big_out",
        "report-wf",
        code,
        "",
        .latest,
        "1234567890abcdef",
        1_000,
    );
    try testing.expect(r.ok);
    const idx = s.actor.find("yw_big_out").?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(idx).state);

    rig.fake_clock.wall += 5_000;
    try s.send(.tick);
    try testing.expectEqual(run_module.State.done, s.actor.get(idx).state);

    // Full answer remains intact in project.db for query{}.
    const db_row = (try db_module.run_get(rig.t.db, arena, "yw_big_out")).?;
    try testing.expect(db_row.result.len > 0);
    const full_answer = (try db_module.run_answer(rig.t.db, arena, "yw_big_out")).?;
    try testing.expect(full_answer.len > 8192);

    // Parent mail is compact TOON and strictly <= 4 KiB with query{} pointer.
    const mails = try db_module.mail_take(rig.t.db, testing.allocator, "sup:s1", 10);
    defer db_module.Mail.free_all(testing.allocator, mails);
    try testing.expectEqual(@as(usize, 1), mails.len);
    const mail_text = mails[0].text;
    try testing.expect(mail_text.len <= workflow_return_format.RETURN_CAP_BYTES);
    try testing.expect(std.unicode.utf8ValidateSlice(mail_text));
    try testing.expect(
        std.mem.find(u8, mail_text, "summary: workflow report-wf (yw_big_out) done") != null,
    );
    try testing.expect(std.mem.find(u8, mail_text, "revision: latest 1234567890ab") != null);
    try testing.expect(
        std.mem.find(u8, mail_text, "phases[1]{n,verb,state,cause,attempt,child}:") != null,
    );
    try testing.expect(std.mem.find(u8, mail_text, "truncated") != null);
    try testing.expect(
        std.mem.find(u8, mail_text, "db{from=\"runs\"}:where{id=\"yw_big_out\"}") != null,
    );
}

test "subagents scheduler: start_workflow cleans up workflow_run_meta when admit_gated fails" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Fill the actor table to RUNS_MAX with terminal entries so admit_gated returns RunsFull.
    try s.actor.entries.ensureTotalCapacity(gpa, actor_module.RUNS_MAX);
    var i: u32 = 0;
    while (i < actor_module.RUNS_MAX) : (i += 1) {
        s.actor.entries.appendAssumeCapacity(.{ .run = .{ .state = .done } });
    }

    var run1: Run = .{ .role = .workflow };
    try run1.set(gpa, "id", "yw_full_1");
    try run1.set(gpa, "parent", "main:s_full");
    try run1.set(gpa, "workflow_code", "return 'ok'");

    try testing.expectError(
        error.RunsFull,
        s.start_workflow(arena, run1, .{
            .idempotency_key = "key-after-full",
            .source_revision = .latest,
        }),
    );

    // The failed start must not leave an orphaned workflow_run_meta row.
    const orphan = try workflow_journal.lookup_idempotency_key(
        rig.t.db,
        arena,
        "main:s_full",
        "key-after-full",
    );
    try testing.expect(orphan == null);

    // Free capacity; a retry with the same idempotency_key now succeeds.
    s.actor.entries.clearRetainingCapacity();

    var run2: Run = .{ .role = .workflow };
    try run2.set(gpa, "id", "yw_full_2");
    try run2.set(gpa, "parent", "main:s_full");
    try run2.set(gpa, "workflow_code", "return 'ok'");

    const started = try s.start_workflow(arena, run2, .{
        .idempotency_key = "key-after-full",
        .source_revision = .latest,
    });
    switch (started) {
        .started => |idx| try testing.expectEqualStrings("yw_full_2", s.actor.get(idx).id),
        else => return error.TestUnexpectedResult,
    }
}

test "subagents scheduler: inline workflow idempotency returns persisted done after restart" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // First scheduler runs an inline_local workflow to completion and persists it to project.db.
    {
        var s1 = rig.scheduler();
        defer s1.deinit();

        var run: Run = .{
            .role = .workflow,
            .exec_mode = .inline_local,
        };
        try run.set(gpa, "id", "yw_inline_persisted");
        try run.set(gpa, "parent", "main:s_restart");
        try run.set(gpa, "workflow_code", "return 'persisted-ok'");
        defer run.deinit(gpa);

        const call_id = try requests_module.send(rig.t.db, gpa, "main:s_restart", .{
            .kind = .start,
            .run = run,
            .idempotency_key = "key-inline-restart",
            .source_revision = .latest,
        }, 1_000);
        try testing.expectEqual(@as(u32, 1), try requests_module.serve(&s1));
        var reply_row = (try db_module.reply_take(rig.t.db, gpa, call_id)).?;
        defer reply_row.deinit(gpa);
        const rep = try requests_module.parse_reply(arena, reply_row.text);
        try testing.expect(rep.ok);
        try testing.expectEqualStrings("yw_inline_persisted", rep.id);
        switch (rep.inline_state.?) {
            .done => |out| try testing.expectEqualStrings("persisted-ok", out),
            else => return error.TestUnexpectedResult,
        }
    }

    // Fresh recovered scheduler does not hold terminal runs in memory; repeated inline start
    // with the same idempotency_key must fall back to project.db and return .done.
    {
        var s2 = rig.scheduler();
        defer s2.deinit();
        _ = try s2.recover();
        try testing.expect(s2.actor.find("yw_inline_persisted") == null);

        var run: Run = .{
            .role = .workflow,
            .exec_mode = .inline_local,
        };
        try run.set(gpa, "id", "yw_inline_retry");
        try run.set(gpa, "parent", "main:s_restart");
        try run.set(gpa, "workflow_code", "return 'should-not-run'");
        defer run.deinit(gpa);

        const call_id = try requests_module.send(rig.t.db, gpa, "main:s_restart", .{
            .kind = .start,
            .run = run,
            .idempotency_key = "key-inline-restart",
            .source_revision = .latest,
        }, 2_000);
        try testing.expectEqual(@as(u32, 1), try requests_module.serve(&s2));
        var reply_row = (try db_module.reply_take(rig.t.db, gpa, call_id)).?;
        defer reply_row.deinit(gpa);
        const rep = try requests_module.parse_reply(arena, reply_row.text);
        try testing.expect(rep.ok);
        try testing.expectEqualStrings("yw_inline_persisted", rep.id);
        switch (rep.inline_state.?) {
            .done => |out| try testing.expectEqualStrings("persisted-ok", out),
            else => return error.TestUnexpectedResult,
        }
    }
}

test "subagents scheduler: secondary host does not adopt peer live rows until alone" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();

    const Flag = struct {
        value: bool = false,
        fn check(ctx: *const anyopaque) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return self.value;
        }
    };
    var alone_flag: Flag = .{ .value = false };

    // Peer host owns a running row and a host_restart-paused row in project.db.
    try db_module.run_put(rig.t.db, gpa, &.{
        .id = "yw_peer_run",
        .parent = "sup:s_peer",
        .state = .running,
    }, "s_peer", null);
    try db_module.run_put(rig.t.db, gpa, &.{
        .id = "yw_peer_paused",
        .parent = "sup:s_peer",
        .state = .sleeping,
        .wait_kind = .paused,
        .pause_cause = .host_restart,
    }, "s_peer", null);
    try db_module.run_put(rig.t.db, gpa, &.{
        .id = "yw_peer_ended",
        .parent = "sup:s_peer",
        .state = .done,
        .ended_ms = 100,
        .cleanup = .waiting,
        .wt_path = "/w/yw_peer_ended",
    }, "s_peer", null);

    var s = rig.scheduler();
    defer s.deinit();
    s.options.alone = .{ .context = &alone_flag, .alone_fn = Flag.check };

    // While another live host exists, tick, find_or_adopt, and find_for_resume skip peer rows.
    rig.fake_clock.wall += ADOPT_CHECK_MS;
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.actor.entries.items.len);
    try testing.expectEqual(@as(i64, 0), try adopted_events(rig.t.db));
    try testing.expect((try s.find_or_adopt("yw_peer_run")) == null);
    try testing.expect((try s.find_for_resume("yw_peer_ended")) == null);
    try testing.expectEqual(@as(i64, 0), try adopted_events(rig.t.db));

    // Once the peer host exits and this scheduler becomes alone, tick adopts live rows and
    // find_for_resume loads ended peer rows waiting for cleanup.
    alone_flag.value = true;
    rig.fake_clock.wall += ADOPT_CHECK_MS;
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 2), try adopted_events(rig.t.db));
    const paused_idx = s.actor.find("yw_peer_paused") orelse return error.MissingRun;
    try testing.expectEqual(run_module.State.running, s.actor.get(paused_idx).state);
    try testing.expect((try s.find_for_resume("yw_peer_ended")) != null);
}

fn new_workflow_run(
    id: []const u8,
    parent: []const u8,
    wf_name: []const u8,
    wf_path: []const u8,
    code: []const u8,
) !Run {
    var run: Run = .{
        .role = .workflow,
        .worktree = false,
    };
    errdefer run.deinit(testing.allocator);
    try run.set(testing.allocator, "id", id);
    try run.set(testing.allocator, "parent", parent);
    try run.set(testing.allocator, "name", if (wf_name.len > 0) wf_name else "workflow");
    try run.set(testing.allocator, "task", "workflow");
    try run.set(testing.allocator, "workflow_name", wf_name);
    if (wf_path.len > 0) try run.set(testing.allocator, "workflow_path", wf_path);
    try run.set(testing.allocator, "workflow_code", code);
    return run;
}

test "subagents scheduler workflow: Tier-1 and Tier-2 templates allow concurrent runs" {
    var rig = try Rig.init();
    defer rig.deinit();

    var ws_tmp = testing.tmpDir(.{});
    defer ws_tmp.cleanup();
    const io = std.Io.Threaded.global_single_threaded.io();
    try ws_tmp.dir.createDirPath(io, ".ymir/workflows");
    try ws_tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/workflows/zig_lane.zon",
        .data = ".{ .name = \"zig_lane\", .stages = .{} }\n",
    });

    var home_tmp = testing.tmpDir(.{});
    defer home_tmp.cleanup();
    try home_tmp.dir.createDirPath(io, ".ymir/workflows");
    try home_tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/workflows/user_lane.lua",
        .data = "return 'ok'\n",
    });

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ws_path = try arena.print(".zig-cache/tmp/{s}", .{&ws_tmp.sub_path});
    const home_path = try arena.print(".zig-cache/tmp/{s}", .{&home_tmp.sub_path});

    var s = rig.scheduler();
    defer s.deinit();
    s.options.project_root = ws_path;
    s.options.home = home_path;
    s.options.io = io;

    const sleep_code = "sleep{ms=60000}";

    // Tier-1 project template with canonical workflow_path: same-session & cross-session.
    const t1_a = try s.start(try new_workflow_run(
        "yw_t1_a",
        "sup:s1",
        "zig_lane",
        ".ymir/workflows/zig_lane.zon",
        sleep_code,
    ));
    const t1_b = try s.start(try new_workflow_run(
        "yw_t1_b",
        "sup:s1",
        "zig_lane",
        ".ymir/workflows/zig_lane.zon",
        sleep_code,
    ));
    const t1_c = try s.start(try new_workflow_run(
        "yw_t1_c",
        "sup:s2",
        "zig_lane",
        "",
        sleep_code,
    ));
    try testing.expect(s.actor.get(t1_a).state.live());
    try testing.expect(s.actor.get(t1_b).state.live());
    try testing.expect(s.actor.get(t1_c).state.live());

    // Tier-2 user template: concurrent runs both with canonical display path and resolved via home.
    const t2_a = try s.start(try new_workflow_run(
        "yw_t2_a",
        "sup:s1",
        "user_lane",
        "~/.ymir/workflows/user_lane.lua",
        sleep_code,
    ));
    const t2_b = try s.start(try new_workflow_run(
        "yw_t2_b",
        "sup:s2",
        "user_lane",
        "",
        sleep_code,
    ));
    try testing.expect(s.actor.get(t2_a).state.live());
    try testing.expect(s.actor.get(t2_b).state.live());

    // Overriding a template with a custom workflow_name still enforces singleton protection.
    const custom_a = try s.start(try new_workflow_run(
        "yw_custom_a",
        "sup:s1",
        "nightly-release",
        ".ymir/workflows/zig_lane.zon",
        sleep_code,
    ));
    try testing.expect(s.actor.get(custom_a).state.live());
    try testing.expectError(
        error.LimitRefused,
        s.start(try new_workflow_run(
            "yw_custom_b",
            "sup:s1",
            "nightly-release",
            ".ymir/workflows/zig_lane.zon",
            sleep_code,
        )),
    );
    try testing.expectEqualStrings(
        "workflow name \"nightly-release\" is already live",
        s.refused(),
    );
}

test "subagents scheduler workflow: Tier-3 bundled templates continue to allow concurrent runs" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();

    const sleep_code = "sleep{ms=60000}";
    const b1 = try s.start(try new_workflow_run(
        "yw_b1",
        "sup:s1",
        "lane",
        "bundled:lane.zon",
        sleep_code,
    ));
    const b2 = try s.start(try new_workflow_run(
        "yw_b2",
        "sup:s1",
        "lane",
        "",
        sleep_code,
    ));
    try testing.expect(s.actor.get(b1).state.live());
    try testing.expect(s.actor.get(b2).state.live());
}

test "subagents scheduler workflow: inline named workflows enforce singleton cleanly" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler();
    defer s.deinit();

    const sleep_code = "sleep{ms=60000}";

    // Explicit inline code= workflow with custom name enforces singleton while live.
    const first = try s.start(try new_workflow_run(
        "yw_inline_1",
        "sup:s1",
        "custom_singleton",
        "",
        sleep_code,
    ));
    try testing.expect(s.actor.get(first).state.live());
    try testing.expectError(
        error.LimitRefused,
        s.start(try new_workflow_run(
            "yw_inline_2",
            "sup:s1",
            "custom_singleton",
            "",
            sleep_code,
        )),
    );
    try testing.expectEqualStrings(
        "workflow name \"custom_singleton\" is already live",
        s.refused(),
    );

    // Failed gate admission (nesting limit) does not poison subsequent starts with "already live".
    const p1 = try s.start(try new_run("yw_nest_1", "sup:s1", false));
    const p2 = try s.start(try new_run("yw_nest_2", "yw_nest_1", false));
    const p3 = try s.start(try new_run("yw_nest_3", "yw_nest_2", false));
    const p4 = try s.start(try new_run("yw_nest_4", "yw_nest_3", false));
    _ = .{ p1, p2, p3, p4 };
    try testing.expectError(
        error.LimitRefused,
        s.start(try new_workflow_run(
            "yw_fail_gate",
            "yw_nest_4",
            "ephemeral_singleton",
            "",
            sleep_code,
        )),
    );
    const after_fail = try s.start(try new_workflow_run(
        "yw_after_fail",
        "sup:s1",
        "ephemeral_singleton",
        "",
        sleep_code,
    ));
    try testing.expect(s.actor.get(after_fail).state.live());

    // A stale live row in project.db whose in-memory run is already terminal does not block reuse.
    s.actor.entries.items[first].run.state = .failed;
    const second = try s.start(try new_workflow_run(
        "yw_inline_3",
        "sup:s1",
        "custom_singleton",
        "",
        sleep_code,
    ));
    try testing.expect(s.actor.get(second).state.live());
}

test "subagents scheduler workflow: stages keep session-pinned prompt overrides after disk edit" {
    var rig = try Rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "project" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const state_root = try std.fs.path.join(arena, &.{ base, "state" });
    try tmp.dir.createDirPath(testing.io, "project/.ymir/local/sessions/s1");
    try tmp.dir.createDirPath(testing.io, "home/.ymir/prompts");
    try tmp.dir.createDirPath(testing.io, "state");

    // Pin prompt override in session.db for session "s1".
    const db_path = try session_module.db_path(arena, root, "s1");
    var refusal: store.Refusal = .{};
    {
        var sdb = try store.open(.session, db_path, .read_write, &refusal);
        defer sdb.close();
        const pinned = [_]prompt_texts.Override{
            .{ .id = prompt_texts.id_of(.specializations, .code), .text = "PINNED_CODE_OVERRIDE" },
        };
        try testing.expect(try prompt_files.PromptPin.store_new(arena, sdb, &pinned, 1_000));
    }

    // Write a different prompt override on disk before stage 1.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/.ymir/prompts/specializations.zon",
        .data = ".{ .code = \"DISK_V1_OVERRIDE\" }",
    });

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .io = testing.io,
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .state_root = state_root,
        .project_root = root,
        .home = home,
    });
    defer s.deinit();

    const stage1_code =
        "local a = subagent.start{task=\"stage 1\", specialization=\"code\", " ++
        "query_skip=\"test\"}\n" ++
        "return a.run";
    const r1 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_pin_1",
        "pin_stage_1",
        stage1_code,
        "",
        .latest,
        "1234567890abcdef",
        1_000,
    );
    try testing.expect(r1.ok);
    try testing.expectEqual(2, s.actor.entries.items.len);
    const child1 = s.actor.get(1);
    try testing.expect(std.mem.find(u8, child1.task, "PINNED_CODE_OVERRIDE") != null);
    try testing.expect(std.mem.find(u8, child1.task, "DISK_V1_OVERRIDE") == null);

    // Modify the on-disk prompt file between stage 1 and stage 2.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/.ymir/prompts/specializations.zon",
        .data = ".{ .code = \"DISK_V2_MODIFIED\" }",
    });

    const stage2_code =
        "local a = subagent.start{task=\"stage 2\", specialization=\"code\", " ++
        "query_skip=\"test\"}\n" ++
        "return a.run";
    const r2 = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s1",
        "yw_pin_2",
        "pin_stage_2",
        stage2_code,
        "",
        .latest,
        "1234567890abcdef",
        2_000,
    );
    try testing.expect(r2.ok);
    try testing.expectEqual(4, s.actor.entries.items.len);
    const child2 = s.actor.get(3);
    try testing.expect(std.mem.find(u8, child2.task, "PINNED_CODE_OVERRIDE") != null);
    try testing.expect(std.mem.find(u8, child2.task, "DISK_V2_MODIFIED") == null);
}
test "subagents scheduler workflow: stage 2 reuses cached prompt overrides without session pin" {
    var rig = try Rig.init();
    defer rig.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ base, "project" });
    const home = try std.fs.path.join(arena, &.{ base, "home" });
    const state_root = try std.fs.path.join(arena, &.{ base, "state" });
    try tmp.dir.createDirPath(testing.io, "project");
    try tmp.dir.createDirPath(testing.io, "home/.ymir/prompts");
    try tmp.dir.createDirPath(testing.io, "state");

    // No session.db pin exists: stage 1 loads DISK_V1_OVERRIDE from disk and caches it on Ctx.
    try tmp.dir.writeFile(testing.io, .{
        .sub_path = "home/.ymir/prompts/specializations.zon",
        .data = ".{ .code = \"DISK_V1_OVERRIDE\" }",
    });

    // Mutate the on-disk prompt file as soon as stage 1 begins, before stage 2 starts.
    const MutatingPreparer = struct {
        dir: std.Io.Dir,
        inner: Scheduler.Preparer,
        mutated: bool = false,
        write_failed: bool = false,

        fn begin(ctx: *anyopaque, index: u32, run: *const run_module.Run) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.inner.begin_fn(self.inner.context, index, run);
            if (self.mutated) return;
            self.mutated = true;
            self.dir.writeFile(testing.io, .{
                .sub_path = "home/.ymir/prompts/specializations.zon",
                .data = ".{ .code = \"DISK_V2_MODIFIED\" }",
            }) catch {
                self.write_failed = true;
            };
        }
    };
    var preparer: MutatingPreparer = .{
        .dir = tmp.dir,
        .inner = rig.preparer.preparer(),
    };

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .io = testing.io,
        .runners = rig.runners.runners(),
        .preparer = .{ .context = &preparer, .begin_fn = MutatingPreparer.begin },
        .state_root = state_root,
        .project_root = root,
        .home = home,
    });
    defer s.deinit();

    const code =
        "local a = subagent.start{task=\"stage 1\", specialization=\"code\", " ++
        "query_skip=\"test\"}\n" ++
        "local b = subagent.start{task=\"stage 2\", specialization=\"code\", " ++
        "query_skip=\"test\"}\n" ++
        "return b.run";
    const r = try send_workflow_start(
        &s,
        rig.t.db,
        arena,
        "sup:s_unpinned",
        "yw_cache_1",
        "cache_two_stages",
        code,
        "",
        .latest,
        "1234567890abcdef",
        1_000,
    );
    try testing.expect(r.ok);
    try testing.expect(preparer.mutated);
    try testing.expectEqual(@as(usize, 3), s.actor.entries.items.len);
    try testing.expect(!preparer.write_failed);
    const child1 = s.actor.get(1);
    const child2 = s.actor.get(2);
    try testing.expect(std.mem.find(u8, child1.task, "DISK_V1_OVERRIDE") != null);
    try testing.expect(std.mem.find(u8, child2.task, "DISK_V1_OVERRIDE") != null);
    try testing.expect(std.mem.find(u8, child2.task, "DISK_V2_MODIFIED") == null);
}
fn end_event_count(db: Db, run_id: []const u8, kind: []const u8) !i64 {
    var statement = try db.prepare(
        "SELECT count(*) FROM event WHERE run = ?1 AND kind = ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, run_id);
    try statement.bind_text(2, kind);
    try testing.expect(try statement.step());
    return statement.column_int(0);
}

fn open_other_project_db(tmp: *const testing.TmpDir) !Db {
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    return store.open(.project, db_path, .read_write, &refusal);
}

test "subagents scheduler: end writes retry under TICK_BUSY_MS without stalling or losing writes" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    const LockAfterRow = struct {
        other: *Db,
        locked: bool = false,

        fn publish(context: *anyopaque, run: *const Run, _: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.locked or run.state != .done) return;
            self.other.exec("BEGIN IMMEDIATE") catch |err|
                std.debug.panic("lock acquisition failed: {t}", .{err});
            self.locked = true;
        }
    };
    var hook: LockAfterRow = .{ .other = &other };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .updated = .{ .context = &hook, .publish_fn = LockAfterRow.publish },
    });
    defer s.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/src/",
        0,
        1,
    )).granted);
    try testing.expect(!(try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_b",
        "/p/src/a.zig",
        0,
        2,
    )).granted);

    const started: std.Io.Timestamp = .now(testing.io, .awake);
    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    // A tick while the lock is still held also returns quickly without stalling 3 s.
    try s.send(.tick);
    const blocked_ms = started.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expect(hook.locked);
    if (blocked_ms >= store.BUSY_TIMEOUT_MS) {
        std.debug.print("the host loop was blocked for {d} ms\n", .{blocked_ms});
        return error.HostLoopBlocked;
    }

    // While locked: run row is committed, but event/mail/claims are durably queued at .event.
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_a"));
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.event, s.pending_ends.items[0].stage);
    try testing.expectEqual(@as(i64, 0), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));

    // Release the lock and tick: event -> parent mail -> claim release all flush in order.
    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    try testing.expect(s.actor.get(a).told);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    const bus = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus.holds.items[0].who);

    // Extra ticks never duplicate event or mail.
    try s.send(.tick);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "subagents scheduler: claim release retry after mail commits avoids dupes" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    const LockAfterMail = struct {
        other: *Db,
        locked: bool = false,

        fn ring(context: *anyopaque, who: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.locked or !std.mem.eql(u8, who, "sup:s1")) return;
            self.other.exec("BEGIN IMMEDIATE") catch |err|
                std.debug.panic("lock acquisition failed: {t}", .{err});
            self.locked = true;
        }
    };
    var hook: LockAfterMail = .{ .other = &other };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .ring = .{ .context = &hook, .ring_fn = LockAfterMail.ring },
    });
    defer s.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/src/",
        0,
        1,
    )).granted);
    try testing.expect(!(try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_b",
        "/p/src/a.zig",
        0,
        2,
    )).granted);

    const started: std.Io.Timestamp = .now(testing.io, .awake);
    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    const blocked_ms = started.untilNow(testing.io, .awake).toMilliseconds();
    try testing.expect(hook.locked);
    if (blocked_ms >= store.BUSY_TIMEOUT_MS) {
        std.debug.print("the host loop was blocked for {d} ms\n", .{blocked_ms});
        return error.HostLoopBlocked;
    }

    // Event and mail committed; only claim release is queued for retry.
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.claims, s.pending_ends.items[0].stage);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    const bus_before = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus_before.holds.items.len);
    try testing.expectEqualStrings("yw_a", bus_before.holds.items[0].who);

    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    const bus_after = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus_after.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus_after.holds.items[0].who);
    // Neither event nor mail was duplicated on retry.
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}

test "subagents scheduler: busy run row end preserves causal order and flushes on deinit" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    const OrderProbe = struct {
        db: Db,
        gpa: std.mem.Allocator,
        rang: bool = false,
        state: ?run_module.State = null,
        events: i64 = -1,
        claim_still_a: bool = false,

        fn ring(context: *anyopaque, who: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (!std.mem.eql(u8, who, "sup:s1")) return;
            self.rang = true;
            self.state = row_state(self.db, "yw_a") catch null;
            self.events = end_event_count(self.db, "yw_a", "done") catch -1;
            var arena_state: std.heap.ArenaAllocator = .init(self.gpa);
            defer arena_state.deinit();
            const bus = db_module.bus_load(self.db, arena_state.allocator()) catch return;
            self.claim_still_a = bus.holds.items.len == 1 and
                std.mem.eql(u8, bus.holds.items[0].who, "yw_a");
        }
    };
    var probe: OrderProbe = .{ .db = rig.t.db, .gpa = testing.allocator };

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    {
        var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
            .ring = .{ .context = &probe, .ring_fn = OrderProbe.ring },
        });
        defer s.deinit();
        s.busy_ms = 20;
        try rig.t.db.busy_timeout(20);

        const a = try s.start(try new_run("yw_a", "sup:s1", false));
        try testing.expect((try db_module.claim_take(
            rig.t.db,
            arena,
            "yw_a",
            "/p/src/",
            0,
            1,
        )).granted);
        try testing.expect(!(try db_module.claim_take(
            rig.t.db,
            arena,
            "yw_b",
            "/p/src/a.zig",
            0,
            2,
        )).granted);

        try other.exec("BEGIN IMMEDIATE");
        s.send_end(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
        try testing.expect(s.actor.entries.items[a].unsaved);
        try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
        try testing.expectEqual(.run_row, s.pending_ends.items[0].stage);
        try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_a"));
        try testing.expectEqual(@as(i64, 0), try end_event_count(rig.t.db, "yw_a", "done"));
        try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));

        // Release lock right before `s.deinit()` runs: shutdown flushes all stages in order.
        try other.exec("ROLLBACK");
    }

    // At the instant parent mail rang: row and event committed, claims still held.
    try testing.expect(probe.rang);
    try testing.expectEqual(@as(?run_module.State, .done), probe.state);
    try testing.expectEqual(@as(i64, 1), probe.events);
    try testing.expect(probe.claim_still_a);

    // After deinit: run row, event, parent mail, and claim release are all committed with no dupes.
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_a"));
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    const bus = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus.holds.items[0].who);
}

test "subagents scheduler: mail busy after event commits retries without duplicating event" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
    });
    defer s.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/src/",
        0,
        1,
    )).granted);
    try testing.expect(!(try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_b",
        "/p/src/a.zig",
        0,
        2,
    )).granted);

    // End run under a lock so the row/event stages are deferred, then simulate event already
    // committed and mail hitting SQLITE_BUSY under TICK_BUSY_MS.
    try other.exec("BEGIN IMMEDIATE");
    s.busy_ms = 20;
    try rig.t.db.busy_timeout(20);
    s.send_end(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try other.exec("ROLLBACK");

    try s.persist(a);
    try db_module.event_add(rig.t.db, rig.fake_clock.wall, "yw_a", .done, "done");
    s.pending_ends.items[0].stage = .mail;
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));

    // Hold lock again during tick: .mail hits error.Busy under TICK_BUSY_MS and stays queued.
    try other.exec("BEGIN IMMEDIATE");
    s.busy_ms = store.BUSY_TIMEOUT_MS;
    try rig.t.db.busy_timeout(store.BUSY_TIMEOUT_MS);
    const started: std.Io.Timestamp = .now(testing.io, .awake);
    try s.send(.tick);
    const blocked_ms = started.untilNow(testing.io, .awake).toMilliseconds();
    if (blocked_ms >= store.BUSY_TIMEOUT_MS) {
        std.debug.print("the host loop was blocked for {d} ms\n", .{blocked_ms});
        return error.HostLoopBlocked;
    }
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.mail, s.pending_ends.items[0].stage);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));

    // Release lock and tick: mail and claims flush, and end event count stays 1 (no duplicate).
    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    try testing.expect(s.actor.get(a).told);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_a", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    const bus = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus.holds.items[0].who);
}

test "subagents scheduler: resumed run releases prior claims and guards stale claims" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    const LockAfterMail = struct {
        other: *Db,
        locked: bool = false,

        fn ring(context: *anyopaque, who: []const u8) void {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.locked or !std.mem.eql(u8, who, "sup:s1")) return;
            self.other.exec("BEGIN IMMEDIATE") catch |err|
                std.debug.panic("lock acquisition failed: {t}", .{err});
            self.locked = true;
        }
    };
    var hook: LockAfterMail = .{ .other = &other };
    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .ring = .{ .context = &hook, .ring_fn = LockAfterMail.ring },
    });
    defer s.deinit();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try s.start(try new_run("yw_a", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/old/",
        0,
        1,
    )).granted);
    try testing.expect(!(try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_b",
        "/p/old/a.zig",
        0,
        2,
    )).granted);

    try s.send(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    try testing.expect(hook.locked);
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.claims, s.pending_ends.items[0].stage);
    const old_pending = s.pending_ends.items[0];

    // Release lock and resume before any tick runs: resume cancels the stale PendingEnd and
    // synchronously releases prior claims before the resumed run executes.
    try other.exec("ROLLBACK");
    try s.send(.{ .@"resume" = .{ .run = a, .text = "continue" } });
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    const bus_after_resume = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus_after_resume.holds.items.len);
    try testing.expectEqualStrings("yw_b", bus_after_resume.holds.items[0].who);

    // Resumed run acquires a brand-new claim; even if a stale .claims entry is encountered,
    // the terminal/ended_ms guard drops it without wiping the resumed run's new claim.
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_a",
        "/p/new/",
        0,
        3,
    )).granted);
    try s.pending_ends.append(testing.allocator, old_pending);
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    const bus_after_tick = try db_module.bus_load(rig.t.db, arena);
    var saw_new = false;
    for (bus_after_tick.holds.items) |hold| {
        if (std.mem.eql(u8, hold.who, "yw_a") and std.mem.eql(u8, hold.pattern, "/p/new/")) {
            saw_new = true;
        }
    }
    try testing.expect(saw_new);
}

test "subagents scheduler: deinit flush skips parent wake and bounds busy wait" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Part 1: deinit flushes pending DB writes without waking/spawning a sleeping parent.
    var spawns_before_deinit: usize = 0;
    {
        var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
        defer s.deinit();
        s.busy_ms = 20;
        try rig.t.db.busy_timeout(20);

        const parent = try s.start(try new_run("yw_p", "sup:s1", false));
        const child = try s.start(try new_run("yw_c", "yw_p", false));
        try s.send(.{ .turn_ended = .{
            .run = parent,
            .end = .{ .wait = .{ .kind = .subagent, .arg = "yw_c" } },
        } });
        try testing.expect((try db_module.claim_take(
            rig.t.db,
            arena,
            "yw_c",
            "/p/child/",
            0,
            1,
        )).granted);
        spawns_before_deinit = rig.runners.spawned.items.len;

        try other.exec("BEGIN IMMEDIATE");
        s.send_end(.{ .turn_ended = .{ .run = child, .end = .{ .done = "done" } } });
        try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
        try other.exec("ROLLBACK");
    }

    try testing.expectEqual(spawns_before_deinit, rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_c"));
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_c", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "yw_p"));
    const bus = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 0), bus.holds.items.len);

    // Part 2: deinit stops on the first error.Busy instead of multiplying busy_ms across N runs.
    {
        var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
        s.busy_ms = 40;
        try rig.t.db.busy_timeout(40);

        const r1 = try s.start(try new_run("yw_b1", "sup:s1", false));
        const r2 = try s.start(try new_run("yw_b2", "sup:s1", false));
        const r3 = try s.start(try new_run("yw_b3", "sup:s1", false));
        const r4 = try s.start(try new_run("yw_b4", "sup:s1", false));

        try other.exec("BEGIN IMMEDIATE");
        s.send_end(.{ .turn_ended = .{ .run = r1, .end = .{ .done = "1" } } });
        s.send_end(.{ .turn_ended = .{ .run = r2, .end = .{ .done = "2" } } });
        s.send_end(.{ .turn_ended = .{ .run = r3, .end = .{ .done = "3" } } });
        s.send_end(.{ .turn_ended = .{ .run = r4, .end = .{ .done = "4" } } });
        try testing.expectEqual(@as(usize, 4), s.pending_ends.items.len);

        const started: std.Io.Timestamp = .now(testing.io, .awake);
        s.deinit();
        const elapsed_ms = started.untilNow(testing.io, .awake).toMilliseconds();
        try other.exec("ROLLBACK");
        // Bounded to a single busy timeout, not 4 * 40ms (or 8 * 40ms across save + flush).
        try testing.expect(elapsed_ms < 160);
    }
}

test "subagents scheduler: pending end retries preserve multi-run FIFO order" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
    });
    defer s.deinit();
    s.busy_ms = 20;
    try rig.t.db.busy_timeout(20);

    const r1 = try s.start(try new_run("yw_f1", "sup:s1", false));
    const r2 = try s.start(try new_run("yw_f2", "sup:s1", false));
    const r3 = try s.start(try new_run("yw_f3", "sup:s1", false));

    try other.exec("BEGIN IMMEDIATE");
    s.send_end(.{ .turn_ended = .{ .run = r1, .end = .{ .done = "first" } } });
    s.send_end(.{ .turn_ended = .{ .run = r2, .end = .{ .done = "second" } } });
    s.send_end(.{ .turn_ended = .{ .run = r3, .end = .{ .done = "third" } } });
    try testing.expectEqual(@as(usize, 3), s.pending_ends.items.len);
    try testing.expectEqual(r1, s.pending_ends.items[0].run);
    try testing.expectEqual(r2, s.pending_ends.items[1].run);
    try testing.expectEqual(r3, s.pending_ends.items[2].run);

    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);

    // Verify end events were written in exact FIFO order (yw_f1, yw_f2, yw_f3).
    var stmt = try rig.t.db.prepare(
        "SELECT run FROM event WHERE kind = 'done' ORDER BY seq ASC",
    );
    defer stmt.finalize();
    const expected = [_][]const u8{ "yw_f1", "yw_f2", "yw_f3" };
    for (expected) |want| {
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings(want, stmt.column_text(0));
    }
    try testing.expect(!(try stmt.step()));
    try testing.expectEqual(@as(u32, 3), try db_module.mail_unread(rig.t.db, "sup:s1"));
}
test "subagents scheduler: no-op resume preserves PendingEnd and claims" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
    });
    defer s.deinit();
    s.busy_ms = 20;
    try rig.t.db.busy_timeout(20);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const a = try s.start(try new_run("yw_noop", "sup:s1", false));
    try testing.expect((try db_module.claim_take(
        rig.t.db,
        arena,
        "yw_noop",
        "/p/hold/",
        0,
        1,
    )).granted);

    try other.exec("BEGIN IMMEDIATE");
    s.send_end(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try other.exec("ROLLBACK");

    // Empty-text resume on a `.done` run is a no-op: keep PendingEnd and claims until `.mail`.
    try s.send(.{ .@"resume" = .{ .run = a, .text = "" } });
    try testing.expectEqual(run_module.State.done, s.actor.get(a).state);
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    const bus_mid = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 1), bus_mid.holds.items.len);
    try testing.expectEqual(@as(u32, 0), try db_module.mail_unread(rig.t.db, "sup:s1"));

    // Next tick flushes PendingEnd normally: writes row, event, mail, and releases claims.
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_noop"));
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_noop", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
    const bus_done = try db_module.bus_load(rig.t.db, arena);
    try testing.expectEqual(@as(usize, 0), bus_done.holds.items.len);
}

test "subagents scheduler: branch_end and review_verdict retry after Busy without duplicate event" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
    });
    defer s.deinit();
    s.busy_ms = 20;
    try rig.t.db.busy_timeout(20);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Part 1: branch_end hits Busy after .event has already committed.
    const lane = try s.start(try new_run("yw_lane", "sup:s1", false));
    try s.send(.{ .turn_ended = .{ .run = lane, .end = .{ .done = "done" } } });
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_lane", "done"));
    try testing.expect((try branch_ledger.get(rig.t.db, arena, "yw_lane")) == null);

    s.actor.get(lane).report_git = try testing.allocator.dupe(
        u8,
        "{\"branch\":\"feat/x\",\"head\":\"abc123\",\"ahead\":2}",
    );
    try s.pending_ends.append(testing.allocator, .{
        .run = lane,
        .ended_ms = s.actor.get(lane).ended_ms,
        .at_ms = rig.fake_clock.wall,
        .stage = .branch_end,
    });

    try other.exec("BEGIN IMMEDIATE");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.branch_end, s.pending_ends.items[0].stage);
    try testing.expect((try branch_ledger.get(rig.t.db, arena, "yw_lane")) == null);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_lane", "done"));

    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    const lane_row = (try branch_ledger.get(rig.t.db, arena, "yw_lane")) orelse
        return error.TestExpectedEqual;
    try testing.expectEqualStrings("feat/x", lane_row.branch);
    try testing.expectEqual(@as(u32, 2), lane_row.ahead);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_lane", "done"));

    // Part 2: review_verdict hits Busy after .event has already committed.
    var rev_run = try new_run("yw_rev", "sup:s1", false);
    rev_run.kind = .review;
    rev_run.report = .blocked;
    rev_run.of = try testing.allocator.dupe(u8, "yw_lane");
    const rev = try s.start(rev_run);
    try s.send(.{ .turn_ended = .{ .run = rev, .end = .{ .done = "finished" } } });
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_rev", "done"));
    try testing.expect((try branch_ledger.get(rig.t.db, arena, "yw_lane")).?.verdict == null);

    s.actor.get(rev).report = .pass;
    try s.pending_ends.append(testing.allocator, .{
        .run = rev,
        .ended_ms = s.actor.get(rev).ended_ms,
        .at_ms = rig.fake_clock.wall,
        .stage = .review_verdict,
    });

    try other.exec("BEGIN IMMEDIATE");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.review_verdict, s.pending_ends.items[0].stage);
    try testing.expect((try branch_ledger.get(rig.t.db, arena, "yw_lane")).?.verdict == null);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_rev", "done"));

    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    const rev_row = (try branch_ledger.get(rig.t.db, arena, "yw_lane")) orelse
        return error.TestExpectedEqual;
    try testing.expectEqual(branch_ledger.Verdict.approve, rev_row.verdict.?);
    try testing.expectEqualStrings("yw_rev", rev_row.verdict_run);
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_rev", "done"));
}

test "subagents scheduler: handle_end_notice honors entry.unsaved when row_busy is false" {
    var rig = try Rig.init();
    defer rig.deinit();
    testing.log_level = .err;
    defer testing.log_level = .warn;

    var other = try open_other_project_db(&rig.t.tmp);
    defer other.close();

    var s: Scheduler = .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
    });
    defer s.deinit();
    s.busy_ms = 20;
    try rig.t.db.busy_timeout(20);

    const a = try s.start(try new_run("yw_unsaved", "sup:s1", false));

    try other.exec("BEGIN IMMEDIATE");
    s.send_end(.{ .turn_ended = .{ .run = a, .end = .{ .done = "done" } } });
    try testing.expect(s.actor.entries.items[a].unsaved);
    try testing.expect(s.actor.entries.items[a].end_notice_pending);
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);

    // Clear PendingEnd so the tick's retry_end_notices re-enters handle_end_notice with
    // row_busy == false while entry.unsaved is still true.
    s.pending_ends.clearRetainingCapacity();
    try testing.expect(s.persist_busy_run == null);

    try s.send(.tick);
    try testing.expectEqual(@as(usize, 1), s.pending_ends.items.len);
    try testing.expectEqual(.run_row, s.pending_ends.items[0].stage);
    try testing.expectEqual(run_module.State.running, try row_state(rig.t.db, "yw_unsaved"));
    try testing.expectEqual(@as(i64, 0), try end_event_count(rig.t.db, "yw_unsaved", "done"));

    try other.exec("ROLLBACK");
    try s.send(.tick);
    try testing.expectEqual(@as(usize, 0), s.pending_ends.items.len);
    try testing.expectEqual(run_module.State.done, try row_state(rig.t.db, "yw_unsaved"));
    try testing.expectEqual(@as(i64, 1), try end_event_count(rig.t.db, "yw_unsaved", "done"));
    try testing.expectEqual(@as(u32, 1), try db_module.mail_unread(rig.t.db, "sup:s1"));
}
