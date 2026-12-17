//! W1 tests (design section 7): journal, replay, suspend, wake, divergence, budget,
//! host auto-resume, resume by name, live name uniqueness, and purge retention.

const std = @import("std");
const testing = std.testing;
const clock_module = @import("../clock.zig");
const subagents_db = @import("../subagent/db.zig");
const branch_ledger = @import("../subagent/branch_ledger.zig");
const git_exec = @import("../subagent/git_exec.zig");
const prep_module = @import("../subagent/prep.zig");
const run_module = @import("../subagent/run.zig");
const Scheduler = @import("../subagent/scheduler.zig");
const lifetime = @import("../subagent/lifetime.zig");
const requests = @import("../subagent/requests.zig");
const Coordinator = @import("../subagent/tools.zig");
const store = @import("../store/store.zig");
const journal = @import("journal.zig");
const native = @import("native.zig");
const project_workflows = @import("project_workflows.zig");
const runtime = @import("runtime.zig");
const zon_workflow = @import("zon_workflow.zig");

const Run = run_module.Run;

const FakeRunners = struct {
    spawned: std.ArrayList([]u8) = .empty,
    killed: std.ArrayList([]u8) = .empty,

    fn deinit(self: *FakeRunners) void {
        for (self.spawned.items) |id| testing.allocator.free(id);
        self.spawned.deinit(testing.allocator);
        for (self.killed.items) |id| testing.allocator.free(id);
        self.killed.deinit(testing.allocator);
    }

    const VTABLE: Scheduler.Runners.VTable = .{
        .spawn = on_spawn,
        .kill = on_kill,
    };

    fn runners(self: *FakeRunners) Scheduler.Runners {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn on_spawn(ctx: *anyopaque, run: *const Run) void {
        const self: *FakeRunners = @ptrCast(@alignCast(ctx));
        const copy = testing.allocator.dupe(u8, run.id) catch return;
        self.spawned.append(testing.allocator, copy) catch testing.allocator.free(copy);
    }

    fn on_kill(ctx: *anyopaque, run: *const Run) void {
        const self: *FakeRunners = @ptrCast(@alignCast(ctx));
        const copy = testing.allocator.dupe(u8, run.id) catch return;
        self.killed.append(testing.allocator, copy) catch testing.allocator.free(copy);
    }
};

const FakePreparer = struct {
    fn preparer(self: *FakePreparer) Scheduler.Preparer {
        return .{ .context = self, .begin_fn = on_begin };
    }
    fn on_begin(_: *anyopaque, _: u32, _: *const Run) void {}
};

const Rig = struct {
    t: subagents_db.TestDb,
    fake_clock: clock_module.FakeClock = .{ .wall = 10_000 },
    runners: FakeRunners = .{},
    preparer: FakePreparer = .{},

    fn init() !Rig {
        return .{ .t = try subagents_db.TestDb.init() };
    }

    fn deinit(rig: *Rig) void {
        rig.runners.deinit();
        rig.t.deinit();
    }

    fn scheduler(rig: *Rig, slots_max: u32) Scheduler {
        return .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
            .config = .{ .slots_max = slots_max, .session_slots_max = slots_max },
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
    }
};

fn make_workflow(
    id: []const u8,
    parent: []const u8,
    name: []const u8,
    code: []const u8,
) !Run {
    const gpa = testing.allocator;
    var r: Run = .{
        .role = .workflow,
        .worktree = false,
    };
    errdefer r.deinit(gpa);
    try r.set(gpa, "id", id);
    try r.set(gpa, "parent", parent);
    try r.set(gpa, "task", "workflow");
    try r.set(gpa, "workflow_name", name);
    try r.set(gpa, "workflow_code", code);
    return r;
}

test "workflow run: Run encodes and decodes role=.workflow and workflow fields" {
    const gpa = testing.allocator;
    var r = try make_workflow("yw_wf000000000001", "session:s1", "deploy", "return 'ok'");
    defer r.deinit(gpa);
    try r.set(gpa, "workflow_path", "workflows/deploy.lua");
    try r.set(gpa, "workflow_args", "{\"env\":\"prod\"}");
    const encoded = try r.encode(gpa);
    defer gpa.free(encoded);
    try testing.expect(std.mem.find(u8, encoded, "\"role\":\"workflow\"") != null);
    var back = try Run.decode(gpa, encoded);
    defer back.deinit(gpa);
    try testing.expectEqual(run_module.Role.workflow, back.role);
    try testing.expectEqualStrings("return 'ok'", back.workflow_code);
    try testing.expectEqualStrings("workflows/deploy.lua", back.workflow_path);
    try testing.expectEqualStrings("deploy", back.workflow_name);
    try testing.expectEqualStrings("{\"env\":\"prod\"}", back.workflow_args);
}

const LockHolder = struct {
    db: journal.Db,
    locked: std.atomic.Value(bool) = .init(false),
    fails: std.atomic.Value(u32) = .init(0),

    /// The holder's wait for its own write lock, at 1 ms each.
    const LOCK_WAITS_MAX: u32 = 3000;

    fn hold(holder: *LockHolder) void {
        holder.write() catch |err| {
            std.log.warn("workflow journal lock holder: {t}", .{err});
            _ = holder.fails.fetchAdd(1, .monotonic);
        };
        holder.locked.store(true, .release);
    }

    /// Holds a write transaction for 15 ms, far below the 3000 ms busy timeout.
    fn write(holder: *LockHolder) !void {
        try holder.db.begin_immediate();
        errdefer holder.db.rollback();
        try holder.db.exec("INSERT INTO lock_probe (key) VALUES ('k')");
        holder.locked.store(true, .release);
        try testing.io.sleep(.fromMilliseconds(15), .awake);
        try holder.db.commit();
    }

    fn begin_after_lock(holder: *LockHolder, db: journal.Db) !journal.StepRef {
        var waits: u32 = 0;
        while (!holder.locked.load(.acquire)) : (waits += 1) {
            if (waits >= LOCK_WAITS_MAX) return error.LockNotTaken;
            try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return journal.journal_begin(db, "yw_00000000000000bb", .start, "{}", 10_000);
    }
};

test "workflow journal: journal_begin waits out a write lock of another connection" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &path_buffer,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db1 = try store.open(.project, path, .read_write, &refusal);
    defer db1.close();
    var db2 = try store.open(.project, path, .read_write, &refusal);
    defer db2.close();
    try journal.ensure(db1);
    try db1.exec("CREATE TABLE lock_probe (key TEXT PRIMARY KEY)");

    var holder: LockHolder = .{ .db = db2 };
    const thread = try std.Thread.spawn(.{}, LockHolder.hold, .{&holder});
    const begun = holder.begin_after_lock(db1);
    thread.join();
    try testing.expectEqual(0, holder.fails.load(.monotonic));
    const step = try begun;
    try testing.expectEqual(1, step.n);

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const steps = try journal.journal_load(db1, arena_state.allocator(), "yw_00000000000000bb");
    try testing.expectEqual(1, steps.len);
    try testing.expectEqual(journal.State.running, steps[0].state);
}

test "workflow replay: restart skips done steps and retries cut step" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const owner = "yw_00000000000000aa";
    // Pre-populate journal: step 1 (start) is done, step 2 (check) was cut while running.
    const s1 = try journal.journal_begin(
        rig.t.db,
        owner,
        .start,
        "{\"task\":\"slice A\"}",
        10_000,
    );
    try testing.expectEqual(@as(u32, 1), s1.n);
    var child_buf: [19]u8 = undefined;
    const child_id = run_module.request_run_id(&child_buf, owner, "wf.1.1");
    try journal.journal_child(rig.t.db, s1, child_id);
    const s1_res = try std.fmt.allocPrint(gpa, "{{\"run\":\"{s}\"}}", .{child_id});
    defer gpa.free(s1_res);
    try journal.journal_end(rig.t.db, s1, .{ .done = s1_res }, 10_001);

    const s2 = try journal.journal_begin(
        rig.t.db,
        owner,
        .check,
        "{\"paths\":[\"a.zig\"]}",
        10_002,
    );
    try testing.expectEqual(@as(u32, 2), s2.n);

    // Replay with a pluggable check verb and a child counter.
    const State = struct {
        starts: u32 = 0,
        checks: u32 = 0,
        fn start_child(
            ctx: *anyopaque,
            _: std.mem.Allocator,
            spec: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            st.starts += 1;
            return .{ .ok = spec.id };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn run_check(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.checks += 1;
            return .{ .done = "{\"ok\":true}" };
        }
    };
    var st: State = .{};
    const verbs = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "check",
        .call = State.run_check,
        .ctx = &st,
    }};
    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code =
        \\local a = subagent.start{task="slice A"}
        \\local c = check{paths={"a.zig"}}
        \\return a.run .. ":" .. tostring(c.ok)
        ,
        .now_ms = 10_050,
        .callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &verbs,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), st.starts);
    try testing.expectEqual(@as(u32, 1), st.checks);
    switch (res) {
        .done => |text| {
            const want = try std.fmt.allocPrint(gpa, "{s}:true", .{child_id});
            defer gpa.free(want);
            try testing.expectEqualStrings(want, text);
        },
        else => return error.TestUnexpectedResult,
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqual(@as(u32, 2), steps[1].attempt);
    try testing.expectEqual(journal.State.done, steps[1].state);
}

test "workflow replay: idempotent child start finds existing child after lost row write" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000002";
    var child_buf: [19]u8 = undefined;
    const expected_child = run_module.request_run_id(&child_buf, owner, "wf.1.1");

    // Pre-create the child run (simulating a crash after child admission, before journal write).
    var pre: Run = .{};
    try pre.set(gpa, "id", expected_child);
    try pre.set(gpa, "parent", owner);
    try pre.set(gpa, "task", "slice A");
    _ = try s.start(pre);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // Now start the workflow that calls subagent.start{task="slice A"} and returns its id.
    const wf = try make_workflow(
        owner,
        "session:s1",
        "idem",
        "local a = subagent.start{task=\"slice A\", worktree=false, " ++
            "query_skip=\"workflow test\"}\nreturn a.run",
    );
    const idx = try s.start(wf);
    const run = s.actor.get(idx);
    try testing.expectEqual(run_module.State.done, run.state);
    try testing.expectEqualStrings(expected_child, run.result);
    // Child count stayed 1 (no duplicate runner spawned).
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
}

test "workflow lifecycle: waiting workflow holds no process and sibling takes slot" {
    var rig = try Rig.init();
    defer rig.deinit();
    // Only 1 subagent slot total!
    var s = rig.scheduler(1);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf = try make_workflow(
        "yw_0000000000000003",
        "session:s1",
        "sleeper",
        "sleep{ms=5000}\nreturn 'awake'",
    );
    const wf_idx = try s.start(wf);
    // Workflow runs in host (no runner process) and suspends on timer.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.timer, s.actor.get(wf_idx).wait_kind);

    // Sibling subagent takes the single slot immediately.
    var sib: Run = .{};
    try sib.set(gpa, "id", "yw_000000000000003b");
    try sib.set(gpa, "parent", "session:s1");
    try sib.set(gpa, "task", "sibling work");
    const sib_idx = try s.start(sib);
    try testing.expectEqual(run_module.State.running, s.actor.get(sib_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
}

test "workflow replay: wake on child end replays workflow and returns child result" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf = try make_workflow(
        "yw_0000000000000004",
        "session:s1",
        "waiter",
        \\local a = subagent.start{task="do work", worktree=false, query_skip="workflow test"}
        \\local w = wait{runs={a.run}}
        \\return w.runs[1].state .. ":" .. w.runs[1].result
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;

    // Finish the child run.
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "all green" } } });
    // Workflow should have woken, replayed, and completed with child's result.
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("done:all green", s.actor.get(wf_idx).result);
}

test "workflow replay: divergence wakes owner with decide call and cancel fails" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000005";
    const s1 = try journal.journal_begin(rig.t.db, owner, .sleep, "{\"ms\":100}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_100);

    // Program now calls subagent.start at step 1 instead of sleep.
    const wf = try make_workflow(
        owner,
        "session:s1",
        "diverge",
        "local a = subagent.start{task=\"other\"}\nreturn a.run",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);

    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);
    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "session:s1",
        .recipient = owner,
        .text = "cancel",
        .reply_to = call.id,
    }, 10_200);
    try s.check_mail();

    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: " ++
            "the journal has sleep and the program called start",
        s.actor.get(wf_idx).@"error",
    );
}

test "workflow sandbox: run is unknown global and busy loop hits budget" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf_tools = try make_workflow(
        "yw_000000000000006a",
        "session:s1",
        "no-tools",
        "return run{cmd='echo hi'}",
    );
    const idx1 = try s.start(wf_tools);
    try testing.expectEqual(run_module.State.failed, s.actor.get(idx1).state);
    try testing.expect(std.mem.find(u8, s.actor.get(idx1).@"error", "run") != null);

    const wf_loop = try make_workflow(
        "yw_000000000000006b",
        "session:s1",
        "busy-loop",
        "local x = 0; while true do x = x + 1 end",
    );
    const idx2 = try s.start(wf_loop);
    try testing.expectEqual(run_module.State.failed, s.actor.get(idx2).state);
    try testing.expectEqualStrings(runtime.BUDGET_TEXT, s.actor.get(idx2).@"error");
}

test "workflow lifecycle: host auto-resume wakes workflow at recover after offline end" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000007";
    var child_id_owned: []u8 = undefined;
    {
        var s1 = rig.scheduler(4);
        defer s1.deinit();
        const wf = try make_workflow(
            owner,
            "session:s1",
            "auto-resume",
            \\local a = subagent.start{task="work", worktree=false, query_skip="workflow test"}
            \\local w = wait{runs={a.run}}
            \\return w.runs[1].result
            ,
        );
        const wf_idx = try s1.start(wf);
        try testing.expectEqual(run_module.State.sleeping, s1.actor.get(wf_idx).state);
        child_id_owned = try gpa.dupe(u8, rig.runners.spawned.items[0]);
    }
    defer gpa.free(child_id_owned);

    // Simulate child ending in db while host was down.
    var child = (try subagents_db.run_get(rig.t.db, gpa, child_id_owned)).?;
    defer child.deinit(gpa);
    child.state = .done;
    child.told = true;
    try child.set(gpa, "result", "finished offline");
    try subagents_db.run_put(rig.t.db, gpa, &child, "s1", "finished offline");

    // New scheduler recovers from db: sleeping workflow must auto-resume and finish!
    var s2 = rig.scheduler(4);
    defer s2.deinit();
    _ = try s2.recover();
    const wf_idx = s2.actor.find(owner).?;
    try testing.expectEqual(run_module.State.done, s2.actor.get(wf_idx).state);
    try testing.expectEqualStrings("finished offline", s2.actor.get(wf_idx).result);
}

test "workflow lifecycle: resume by name reruns failed workflow from its journal" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    // Workflow fails on first run unless mail has arrived, or we fail it via a child or error.
    // Here: step 1 starts a child (journaled done), then checks state.mail{}; if empty, errors!
    const wf = try make_workflow(
        "yw_0000000000000008",
        "session:s1",
        "resumable",
        \\local a = subagent.start{task="step1", worktree=false, query_skip="workflow test"}
        \\local m = state.mail{}
        \\if #m == 0 then error("waiting for go") end
        \\return a.run .. ":" .. m[1].text
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // Deliver mail so the resumed replay succeeds, and resume by name.
    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .message,
        .sender = "session:s1",
        .recipient = "yw_0000000000000008",
        .text = "go",
    }, 10_100);
    var ref_arena: std.heap.ArenaAllocator = .init(gpa);
    defer ref_arena.deinit();
    const found = (try s.find_workflow_ref(ref_arena.allocator(), "session:s1", "resumable")).?;
    try testing.expectEqual(wf_idx, found);
    try s.send(.{ .@"resume" = .{ .run = found, .text = "retry" } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    // Child was NOT started a second time (replayed from journal).
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const want = try std.fmt.allocPrint(gpa, "{s}:go", .{rig.runners.spawned.items[0]});
    defer gpa.free(want);
    try testing.expectEqualStrings(want, s.actor.get(wf_idx).result);
}

test "workflow lifecycle: name is unique among live workflows" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf1 = try make_workflow(
        "yw_000000000000009a",
        "session:s1",
        "release",
        "sleep{ms=60000}\nreturn 'ok'",
    );
    _ = try s.start(wf1);

    const wf2 = try make_workflow(
        "yw_000000000000009b",
        "session:s1",
        "release",
        "return 'second'",
    );
    try testing.expectError(error.LimitRefused, s.start(wf2));
    try testing.expect(std.mem.find(u8, s.refused(), "release") != null);
}

test "workflow lifecycle: purge keeps children of a live workflow run" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf = try make_workflow(
        "yw_0000000000000010",
        "session:s1",
        "keeper",
        \\local a = subagent.start{task="child1", worktree=false, query_skip="workflow test"}
        \\local w = wait{runs={a.run}}
        \\sleep{ms=60000}
        \\return w.runs[1].result
        ,
    );
    const wf_idx = try s.start(wf);
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;

    // End the child; workflow wakes, replays wait, then sleeps on timer (still live!).
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "done1" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.timer, s.actor.get(wf_idx).wait_kind);

    // Mark the child's end notice as read and advance time past GRACE_MS.
    try rig.t.db.exec("UPDATE mail SET read = 1, delivered = 10000");
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const out = try lifetime.purge(rig.t.db, arena.allocator(), &s.actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = 10_000 + lifetime.GRACE_MS + 10_000,
    });
    try testing.expectEqual(@as(u32, 0), out.whole);
    const still_there = try subagents_db.run_get(rig.t.db, gpa, child_id);
    try testing.expect(still_there != null);
    if (still_there) |c| {
        var mut = c;
        mut.deinit(gpa);
    }
}

test "workflow lifecycle: requests.serve resolves resume by name and returns run id" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000011";
    const wf = try make_workflow(
        owner,
        "session:s1",
        "by-name-req",
        \\local m = state.mail{}
        \\if #m == 0 then error("not yet") end
        \\return m[1].text
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);

    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .message,
        .sender = "session:s1",
        .recipient = owner,
        .text = "proceed",
    }, 10_200);

    const seq = try requests.send(
        rig.t.db,
        gpa,
        "session:s1",
        .{ .kind = .@"resume", .id = "by-name-req", .text = "resume" },
        10_300,
    );
    const key = try subagents_db.control_key(gpa, seq);
    defer gpa.free(key);
    _ = try requests.serve(&s);
    const reply_raw = (try subagents_db.reply_row_take(rig.t.db, gpa, key)).?;
    defer gpa.free(reply_raw);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try requests.parse_reply(arena.allocator(), reply_raw);
    try testing.expect(reply.ok);
    try testing.expectEqualStrings(owner, reply.id);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("proceed", s.actor.get(wf_idx).result);
}

test "workflow policy: chain copies to children and start route checks apply" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const deny_policy =
        \\{"rules":[{"deny":"exec rm"}]}
    ;
    var wf = try make_workflow(
        "yw_0000000000000012",
        "sup:s1",
        "policy-wf",
        \\local a = subagent.start{task="slice A", worktree=false, query_skip="workflow test"}
        \\return a.run
        ,
    );
    try wf.set(gpa, "policy", deny_policy);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;
    const child_policy = s.actor.get(child_idx).policy;
    try testing.expect(std.mem.find(u8, child_policy, "\"deny\"") != null);
    try testing.expect(std.mem.find(u8, child_policy, "exec rm") != null);

    // Invalid model is refused by the shared start route check.
    const bad_wf = try make_workflow(
        "yw_000000000000012b",
        "sup:s1",
        "bad-model-wf",
        \\local a = subagent.start{task="slice B", model="not-a-model", worktree=false,
        \\  query_skip="workflow test"}
        \\return a.run
        ,
    );
    const bad_idx = try s.start(bad_wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(bad_idx).state);
    try testing.expect(std.mem.find(u8, s.actor.get(bad_idx).@"error", "provider/id") != null);
}

test "workflow policy: empty workflow policy does not produce fail-closed child policy" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf = try make_workflow(
        "yw_000000000000012c",
        "sup:s1",
        "empty-policy-wf",
        \\local a = subagent.start{task="slice C", worktree=false, query_skip="workflow test"}
        \\return a.run
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;
    try testing.expectEqualStrings("", s.actor.get(child_idx).policy);
}

test "workflow policy: native workflow tool enforces may_start role gate" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const CatalogResult = @import("../codemode/catalog.zig").Result;
    const Stub = struct {
        fn req(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: requests.Request,
        ) Coordinator.RequestError!requests.Reply {
            return .{ .ok = true };
        }
        fn wf_fn(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) std.mem.Allocator.Error!CatalogResult {
            return .{ .text = "should not run" };
        }
    };
    var dummy: u8 = 0;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    inline for (.{
        .{ run_module.Role.consultant, "start refused: a consultant starts no subagents" },
        .{
            run_module.Role.oracle,
            "start refused: an oracle only answers the subagents' calls; " ++
                "the main session starts subagents",
        },
    }) |case| {
        var coord: Coordinator = .{
            .db = rig.t.db,
            .planner_db = rig.t.db,
            .control = .{
                .context = &dummy,
                .request_fn = Stub.req,
                .workflow_fn = Stub.wf_fn,
            },
            .clock = rig.fake_clock.clock(),
            .caller = .{ .id = "yw_caller", .session = "s1", .cwd = ".", .role = case[0] },
            .seed = 1,
        };
        const run_res = try coord.call(
            arena.allocator(),
            .workflow,
            "{\"action\":\"run\",\"code\":\"return 1\"}",
        );
        try testing.expect(run_res.failed);
        try testing.expectEqualStrings(case[1], run_res.text);

        const res_res = try coord.call(
            arena.allocator(),
            .workflow,
            "{\"action\":\"resume\",\"ref\":\"wf1\"}",
        );
        try testing.expect(res_res.failed);
        try testing.expectEqualStrings(case[1], res_res.text);
    }
}

test "workflow policy: resume rejects another session's workflow by name and id" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000014";
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "secret-wf",
        "error('stopped')",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);

    // Another session tries to resume by name and by id.
    for ([_][]const u8{ "secret-wf", owner }) |ref| {
        const seq = try requests.send(
            rig.t.db,
            gpa,
            "sup:s2",
            .{ .kind = .@"resume", .id = ref, .text = "hijack" },
            10_500,
        );
        const key = try subagents_db.control_key(gpa, seq);
        defer gpa.free(key);
        _ = try requests.serve(&s);
        const reply_raw = (try subagents_db.reply_row_take(rig.t.db, gpa, key)).?;
        defer gpa.free(reply_raw);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const reply = try requests.parse_reply(arena.allocator(), reply_raw);
        try testing.expect(!reply.ok);
        try testing.expectEqualStrings("no such run", reply.@"error");
        try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    }
}

test "workflow policy: wait accepts only the workflow's own children" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    // Start a foreign subagent owned by another session.
    var foreign: Run = .{ .role = .subagent, .kind = .code };
    try foreign.set(gpa, "id", "yw_00000000000000f1");
    try foreign.set(gpa, "parent", "sup:other");
    try foreign.set(gpa, "task", "foreign task");
    try foreign.set(gpa, "cwd", ".");
    _ = try s.start(foreign);

    const wf = try make_workflow(
        "yw_0000000000000015",
        "sup:s1",
        "wait-foreign",
        \\local w = wait{runs={"yw_00000000000000f1"}}
        \\return w
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expect(std.mem.find(u8, s.actor.get(wf_idx).@"error", "not a child") != null);
}

test "workflow sandbox: globals exclude store, string.dump, and coroutine" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf = try make_workflow(
        "yw_0000000000000016",
        "sup:s1",
        "closed-globals",
        \\assert(store == nil, "store must be nil")
        \\assert(coroutine == nil, "coroutine must be nil")
        \\assert(string.dump == nil, "string.dump must be nil")
        \\assert(debug == nil, "debug must be nil")
        \\assert(load == nil, "load must be nil")
        \\return "closed"
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("closed", s.actor.get(wf_idx).result);
}
fn count_calls_from(db: subagents_db.Db, sender: []const u8) !i64 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM mail WHERE sender = ?1 AND call = 1");
    defer stmt.finalize();
    try stmt.bind_text(1, sender);
    _ = try stmt.step();
    return stmt.column_int(0);
}

fn count_steps(db: subagents_db.Db, run: []const u8) !i64 {
    var stmt = try db.prepare("SELECT COUNT(*) FROM workflow_step WHERE run = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, run);
    _ = try stmt.step();
    return stmt.column_int(0);
}

fn latest_call_from(
    db: subagents_db.Db,
    gpa: std.mem.Allocator,
    sender: []const u8,
) !?subagents_db.Mail {
    var stmt = try db.prepare(
        "SELECT id FROM mail WHERE sender = ?1 AND call = 1 ORDER BY id DESC LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, sender);
    if (!try stmt.step()) return null;
    const id = stmt.column_int(0);
    return try subagents_db.mail_get(db, gpa, id);
}

fn send_patch_request(
    s: *Scheduler,
    db: subagents_db.Db,
    arena: std.mem.Allocator,
    sender: []const u8,
    ref: []const u8,
    code: []const u8,
    now_ms: i64,
) !requests.Reply {
    const gpa = testing.allocator;
    const seq = try requests.send(
        db,
        gpa,
        sender,
        .{ .kind = .workflow_patch, .id = ref, .text = code },
        now_ms,
    );
    const key = try subagents_db.control_key(gpa, seq);
    defer gpa.free(key);
    _ = try requests.serve(s);
    const reply_raw = (try subagents_db.reply_row_take(db, arena, key)).?;
    return try requests.parse_reply(arena, reply_raw);
}

test "workflow decide: sends one call and suspends with no slot" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(1);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000031";
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "decide-suspend",
        \\local ans = decide{question="Ship release?", options={"yes", "no"}}
        \\return "answer:" .. ans
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);
    // Workflow holds no runner process or slot; a sibling can take the 1 slot.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    var sibling: Run = .{ .role = .subagent, .kind = .code };
    try sibling.set(gpa, "id", "yw_0000000000000031s");
    try sibling.set(gpa, "parent", "sup:s1");
    try sibling.set(gpa, "task", "sibling");
    const sib_idx = try s.start(sibling);
    try testing.expectEqual(run_module.State.running, s.actor.get(sib_idx).state);

    // Exactly one call mail sent to the workflow's owner with question and options.
    try testing.expectEqual(@as(i64, 1), try count_calls_from(rig.t.db, owner));
    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);
    try testing.expectEqualStrings("sup:s1", call.recipient);
    try testing.expectEqualStrings("Ship release?\nOptions: yes / no", call.text);
    const expected_arg = try std.fmt.allocPrint(gpa, "{d}", .{call.id});
    defer gpa.free(expected_arg);
    try testing.expectEqualStrings(expected_arg, s.actor.get(wf_idx).wait_arg);
}

test "workflow decide: reply wakes workflow and returns answer" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000032";
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "decide-reply",
        \\local ans = decide{question="Pick mode", options={"fast", "safe"}}
        \\return "picked:" .. ans
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);

    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);

    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "sup:s1",
        .recipient = owner,
        .text = "safe",
        .reply_to = call.id,
    }, 10_500);
    try s.check_mail();

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("picked:safe", s.actor.get(wf_idx).result);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqual(journal.Verb.decide, steps[0].verb);
    try testing.expectEqual(journal.State.done, steps[0].state);
    try testing.expectEqualStrings("\"safe\"", steps[0].result.?);
}

test "workflow decide: replay returns journaled answer without second mail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000033";
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "decide-replay",
        \\local ans = decide{question="Continue?"}
        \\sleep{ms=100}
        \\return "done:" .. ans
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);

    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);
    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "sup:s1",
        .recipient = owner,
        .text = "yes",
        .reply_to = call.id,
    }, 10_200);
    try s.check_mail();

    // Now suspended on sleep (step 2); advance clock to trigger a second replay.
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.timer, s.actor.get(wf_idx).wait_kind);
    rig.fake_clock.wall += 200;
    try s.send(.tick);

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("done:yes", s.actor.get(wf_idx).result);
    // Still only 1 call mail sent across both replays.
    try testing.expectEqual(@as(i64, 1), try count_calls_from(rig.t.db, owner));
}

test "workflow decide: divergence sends decide call to owner instead of failing" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000034";
    const s1 = try journal.journal_begin(rig.t.db, owner, .sleep, "{\"ms\":100}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_100);

    const wf = try make_workflow(
        owner,
        "sup:s1",
        "diverge-decide",
        "local a = subagent.start{task=\"other\"}\nreturn a.run",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);
    try testing.expectEqual(@as(i64, 1), try count_calls_from(rig.t.db, owner));

    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);
    try testing.expectEqualStrings("sup:s1", call.recipient);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: " ++
            "the journal has sleep and the program called start\n" ++
            "Options: patch / cancel",
        call.text,
    );
}

test "workflow decide: cancel answer to divergence ends run failed" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000035";
    const s1 = try journal.journal_begin(rig.t.db, owner, .sleep, "{\"ms\":100}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_100);

    const wf = try make_workflow(
        owner,
        "sup:s1",
        "diverge-cancel",
        "local a = subagent.start{task=\"other\"}\nreturn a.run",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);

    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);

    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "sup:s1",
        .recipient = owner,
        .text = "cancel",
        .reply_to = call.id,
    }, 10_500);
    try s.check_mail();

    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: " ++
            "the journal has sleep and the program called start",
        s.actor.get(wf_idx).@"error",
    );
    // No second call mail was sent on the cancel replay.
    try testing.expectEqual(@as(i64, 1), try count_calls_from(rig.t.db, owner));
}

test "workflow patch: matching prefix resumes and runs new tail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000036";
    const s1 = try journal.journal_begin(rig.t.db, owner, .sleep, "{\"ms\":100}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_100);

    // Starts with diverged code -> suspends waiting for decide/patch.
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "patch-ok",
        "local a = subagent.start{task=\"wrong\"}\nreturn a.run",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        "patch-ok",
        "sleep{ms=100}\nreturn \"new-tail\"",
        10_500,
    );
    try testing.expect(reply.ok);
    try testing.expectEqualStrings(owner, reply.id);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("new-tail", s.actor.get(wf_idx).result);
}

test "workflow patch: different prefix refuses naming first different step" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000037";
    const s1 = try journal.journal_begin(rig.t.db, owner, .sleep, "{\"ms\":100}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_100);

    const wf = try make_workflow(
        owner,
        "sup:s1",
        "patch-bad",
        "sleep{ms=100}\nerror(\"boom\")",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        owner,
        "local a = subagent.start{task=\"mismatch\"}\nreturn a.run",
        10_500,
    );
    try testing.expect(!reply.ok);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: " ++
            "the journal has sleep and the program called start",
        reply.@"error",
    );
    // Code was not replaced and run stayed failed.
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "sleep{ms=100}\nerror(\"boom\")",
        s.actor.get(wf_idx).workflow_code,
    );
}

test "workflow patch: sender that does not command run is refused" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000038";
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "patch-auth",
        "error(\"stopped\")",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);

    for ([_][]const u8{ "patch-auth", owner }) |ref| {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const reply = try send_patch_request(
            &s,
            rig.t.db,
            arena.allocator(),
            "sup:s2",
            ref,
            "return \"hijacked\"",
            10_500,
        );
        try testing.expect(!reply.ok);
        try testing.expectEqualStrings("no such run", reply.@"error");
        try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    }
}
test "workflow patch: golden texts for workflow tool, codemode helper, decide, patch" {
    // 1. Native workflow tool description and schema.
    var found_tool = false;
    for (Coordinator.TOOLS) |tool| {
        if (std.mem.eql(u8, tool.name, "workflow")) {
            found_tool = true;
            try testing.expectEqualStrings(
                "Start, resume, or patch a durable workflow run " ++
                    "(action: start, run, resume, or patch; inline=true: you run each stage " ++
                    "and end it with deliver{}).",
                tool.description,
            );
            try testing.expectEqualStrings(
                "{\"type\":\"object\",\"required\":[\"action\"],\"properties\":{" ++
                    "\"action\":{\"type\":\"string\"," ++
                    "\"enum\":[\"start\",\"run\",\"resume\",\"patch\"]}," ++
                    "\"code\":{\"type\":\"string\"},\"path\":{\"type\":\"string\"}," ++
                    "\"name\":{\"type\":\"string\"},\"args\":{},\"ref\":{\"type\":\"string\"}," ++
                    "\"run\":{\"type\":\"string\"},\"inline\":{\"type\":\"boolean\"}," ++
                    "\"idempotency_key\":{\"type\":\"string\"}," ++
                    "\"source_revision\":{\"type\":\"string\",\"enum\":[\"latest\",\"pinned\"]}}}",
                tool.schema_json,
            );
        }
    }
    try testing.expect(found_tool);

    // 2. Codemode workflow helper usage text.
    const helpers = @import("../codemode/helpers.zig");
    try testing.expectEqualStrings(
        "workflow.start{code=LUA | path=PATH | name=NAME, args?}, " ++
            "workflow.run{code=LUA | path=PATH | name=NAME, args?}, " ++
            "workflow.resume{ref=ID_OR_NAME}, or workflow.patch{run=ID_OR_NAME, code=LUA}",
        helpers.SPECS.get(.workflow).usage,
    );

    // 3. decide validation error text and dry_replay early-end divergence text.
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_bad = try make_workflow(
        "yw_0000000000000039",
        "sup:s1",
        "decide-no-q",
        "return decide{}",
    );
    const bad_idx = try s.start(wf_bad);
    try testing.expectEqual(run_module.State.failed, s.actor.get(bad_idx).state);
    try testing.expect(
        std.mem.find(u8, s.actor.get(bad_idx).@"error", "decide: question is required") != null,
    );

    const owner2 = "yw_000000000000003a";
    const s1 = try journal.journal_begin(rig.t.db, owner2, .sleep, "{\"ms\":10}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_010);
    const wf_short = try make_workflow(owner2, "sup:s1", "patch-short", "sleep{ms=10}\nerror('x')");
    _ = try s.start(wf_short);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const short_reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        owner2,
        "return 'too-early'",
        10_500,
    );
    try testing.expect(!short_reply.ok);
    try testing.expectEqualStrings(
        "workflow: the replay diverged at step 1: the journal has sleep and the program called end",
        short_reply.@"error",
    );
}

test "workflow patch: leaves workflow_code unchanged when resume is refused" {
    const cleanup_module = @import("../subagent/cleanup.zig");
    const Pool = @import("../loop/pool.zig");

    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_000000000000003b";
    const old_code = "error(\"stopped\")";
    const wf = try make_workflow(owner, "sup:s1", "patch-atomic", old_code);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);

    const NoopExec = struct {
        fn submit(_: *anyopaque, _: Pool.Job) error{ QueueFull, Stopping }!void {}
    };
    var noop: NoopExec = .{};
    var cleaner = try cleanup_module.Cleaner.init(
        gpa,
        testing.io,
        .{ .context = &noop, .submit_fn = NoopExec.submit },
        ".",
        100,
    );
    defer cleaner.deinit();
    cleaner.jobs[0] = .{ .used = true, .index = wf_idx, .phase = .check };
    s.options.cleaner = &cleaner;

    // First resume is held while the cleanup check runs; a second resume returns CleanupBusy.
    try s.send(.{ .@"resume" = .{ .run = wf_idx, .text = "held" } });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        owner,
        "return \"patched\"",
        10_500,
    );
    try testing.expect(!reply.ok);
    try testing.expectEqualStrings(Scheduler.CLEANUP_BUSY, reply.@"error");

    // Neither memory nor persisted DB should retain the new code.
    try testing.expectEqualStrings(old_code, s.actor.get(wf_idx).workflow_code);
    const db_row = (try subagents_db.run_get(rig.t.db, arena.allocator(), owner)).?;
    try testing.expectEqualStrings(old_code, db_row.workflow_code);
}

test "workflow patch: a failed save of the new code leaves the run, its row and journal" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_000000000000003c";
    const old_code = "error(\"stopped\")";
    const wf = try make_workflow(owner, "sup:s1", "patch-save", old_code);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    const steps_before = try count_steps(rig.t.db, owner);

    try rig.t.db.exec("CREATE TRIGGER no_patch BEFORE UPDATE OF data ON run " ++
        "WHEN instr(NEW.data, 'patched') > 0 BEGIN SELECT RAISE(ABORT, 'no patch'); END");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        owner,
        "sleep{ms=1}\nreturn \"patched\"",
        10_500,
    );
    try testing.expect(!reply.ok);
    try testing.expectEqualStrings(
        "workflow.patch: the new code was not saved (Constraint); the run is unchanged",
        reply.@"error",
    );
    // Nothing ran: the run, its row and its journal stay as before the patch.
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(old_code, s.actor.get(wf_idx).workflow_code);
    try testing.expectEqual(steps_before, try count_steps(rig.t.db, owner));
    const db_row = (try subagents_db.run_get(rig.t.db, arena.allocator(), owner)).?;
    try testing.expectEqualStrings(old_code, db_row.workflow_code);
    try testing.expectEqual(run_module.State.failed, db_row.state);
}

test "workflow patch: a resume held by the cleanup check is saved and says it waits" {
    const cleanup_module = @import("../subagent/cleanup.zig");
    const Pool = @import("../loop/pool.zig");

    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_000000000000003d";
    const new_code = "return \"patched\"";
    const wf = try make_workflow(owner, "sup:s1", "patch-held", "error(\"stopped\")");
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);

    const NoopExec = struct {
        fn submit(_: *anyopaque, _: Pool.Job) error{ QueueFull, Stopping }!void {}
    };
    var noop: NoopExec = .{};
    var cleaner = try cleanup_module.Cleaner.init(
        gpa,
        testing.io,
        .{ .context = &noop, .submit_fn = NoopExec.submit },
        ".",
        100,
    );
    defer cleaner.deinit();
    cleaner.jobs[0] = .{ .used = true, .index = wf_idx, .phase = .check };
    s.options.cleaner = &cleaner;

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        owner,
        new_code,
        10_500,
    );
    try testing.expect(reply.ok);
    try testing.expect(reply.held);
    // The code is saved; the run waits for the check and runs when it ends.
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(new_code, s.actor.get(wf_idx).workflow_code);
    const db_row = (try subagents_db.run_get(rig.t.db, arena.allocator(), owner)).?;
    try testing.expectEqualStrings(new_code, db_row.workflow_code);

    cleaner.jobs[0] = .{};
    s.options.cleaner = null;
    s.resume_release(wf_idx);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("patched", s.actor.get(wf_idx).result);
}

/// The project of a workflow whose code child is reviewed: a review reads the tree of its
/// target, and that tree must be inside the project of the workflow.
const EXAMPLE_PROJECT = "/example";
const EXAMPLE_WORKTREE = EXAMPLE_PROJECT ++ "/.ymir/local/worktrees/lane";

/// Readies the worktree of the next child of `parent_id` that waits for one, at `path`.
fn prepare_child_at(s: *Scheduler, parent_id: []const u8, path: []const u8) !u32 {
    for (s.actor.entries.items, 0..) |entry, i| {
        if (!std.mem.eql(u8, entry.run.parent, parent_id)) continue;
        if (!entry.run.worktree or entry.run.wt_path.len > 0) continue;
        const idx: u32 = @intCast(i);
        try s.send(.{ .prepared = .{
            .run = idx,
            .outcome = .{ .ready = .{
                .path = path,
                .branch = "feat/example",
                .base = "main",
                .notice = "",
            } },
        } });
        return idx;
    }
    return error.TestUnexpectedResult;
}

test "workflow examples: simple.lua reaches done in rig" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const code = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "examples/workflows/simple.lua",
        gpa,
        .limited(run_module.WORKFLOW_CODE_MAX),
    );
    defer gpa.free(code);

    const wf = try make_workflow("yw_0000000000000201", "sup:s1", "ex-simple", code);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    // A code or fix child gets its own worktree: it spawns when the worktree is ready.
    _ = try prepare_child_of(&s, "yw_0000000000000201");
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    const child_idx = s.actor.find(rig.runners.spawned.items[0]).?;
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "patch ready" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("patch ready", s.actor.get(wf_idx).result);
}

test "workflow examples: review_loop.lua reaches done with rework on changes" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const code = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "examples/workflows/review_loop.lua",
        gpa,
        .limited(run_module.WORKFLOW_CODE_MAX),
    );
    defer gpa.free(code);

    var wf = try make_workflow("yw_0000000000000202", "sup:s1", "ex-review", code);
    try wf.set(gpa, "cwd", EXAMPLE_PROJECT);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    // A code or fix child gets its own worktree: it spawns when the worktree is ready.
    _ = try prepare_child_at(&s, "yw_0000000000000202", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // 1. Coder finishes -> reviewer starts.
    const coder_idx = s.actor.find(rig.runners.spawned.items[0]).?;
    try s.send(.{ .report = .{ .run = coder_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = coder_idx, .end = .{ .done = "v1 code" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    // 2. Reviewer requests changes -> rework child starts.
    const rev_idx = s.actor.find(rig.runners.spawned.items[1]).?;
    try s.send(.{ .report = .{ .run = rev_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev_idx, .end = .{ .done = "changes: add test" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    _ = try prepare_child_at(&s, "yw_0000000000000202", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 3), rig.runners.spawned.items.len);

    // 3. Rework child finishes -> workflow done with reworked result.
    const fix_idx = s.actor.find(rig.runners.spawned.items[2]).?;
    try s.send(.{ .report = .{ .run = fix_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = fix_idx, .end = .{ .done = "v2 fixed" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("v2 fixed", s.actor.get(wf_idx).result);
}

test "workflow examples: parallel_lanes.lua reaches done in rig" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const code = try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "examples/workflows/parallel_lanes.lua",
        gpa,
        .limited(run_module.WORKFLOW_CODE_MAX),
    );
    defer gpa.free(code);

    const wf = try make_workflow("yw_0000000000000203", "sup:s1", "ex-parallel", code);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    // A code or fix child gets its own worktree: it spawns when the worktree is ready.
    _ = try prepare_child_of(&s, "yw_0000000000000203");
    _ = try prepare_child_of(&s, "yw_0000000000000203");
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    const a_idx = s.actor.find(rig.runners.spawned.items[0]).?;
    const b_idx = s.actor.find(rig.runners.spawned.items[1]).?;
    try s.send(.{ .report = .{ .run = a_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = a_idx, .end = .{ .done = "lane A ok" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try s.send(.{ .report = .{ .run = b_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = b_idx, .end = .{ .done = "lane B ok" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("lane A ok; lane B ok", s.actor.get(wf_idx).result);
}

test "workflow wait: reported child exposes status, branch, head, and verdict" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf = try make_workflow(
        "yw_0000000000000301",
        "session:s1",
        "wait-reported",
        \\local a = subagent.start{task="build feature", worktree=false, query_skip="workflow test"}
        \\local w = wait{ids={a.run}}
        \\local r = w.runs[1]
        \\return r.id .. "|" .. r.state .. "|" .. r.result .. "|" .. r.error .. "|" ..
        \\  r.status .. "|" .. r.branch .. "|" .. r.head .. "|" .. r.verdict
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;

    // Populate worktree fields on the child and record durable branch tip + verdict in ledger.
    // Ledger tip takes precedence over wt_tip; wt_branch takes precedence over ledger branch.
    try s.actor.get(child_idx).set(gpa, "wt_branch", "ymir/lane-feat");
    try s.actor.get(child_idx).set(gpa, "wt_tip", "1111111111");
    try branch_ledger.record_run_end(
        rig.t.db,
        child_id,
        "ymir/fallback-branch",
        "2222222222",
        2,
        10_100,
    );
    _ = try branch_ledger.set_verdict_at(
        rig.t.db,
        child_id,
        .approve,
        "yw_reviewer00000001",
        "looks good",
        10_200,
    );
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "shipped" } } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    const expected = try gpa.print(
        "{s}|done|shipped||pass|ymir/lane-feat|2222222222|approve",
        .{child_id},
    );
    defer gpa.free(expected);
    try testing.expectEqualStrings(expected, s.actor.get(wf_idx).result);
}

test "workflow wait: unreported child without ledger returns empty structured fields" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf = try make_workflow(
        "yw_0000000000000302",
        "session:s1",
        "wait-unreported",
        \\local a = subagent.start{task="quick note", worktree=false, query_skip="workflow test"}
        \\local w = wait{ids={a.run}}
        \\local r = w.runs[1]
        \\return type(r.status) .. ":" .. r.status .. "|" ..
        \\  type(r.branch) .. ":" .. r.branch .. "|" ..
        \\  type(r.head) .. ":" .. r.head .. "|" ..
        \\  type(r.verdict) .. ":" .. r.verdict
        ,
    );
    const wf_idx = try s.start(wf);
    const child_idx = s.actor.find(rig.runners.spawned.items[0]).?;
    // Under C11 (enforce_done = true), an unreported child is nudged once then fails no_report.
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "plain" } } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "plain" } } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "string:|string:|string:|string:",
        s.actor.get(wf_idx).result,
    );
}

test "workflow wait: failed child preserves state, error, and report status" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf = try make_workflow(
        "yw_0000000000000303",
        "session:s1",
        "wait-failed",
        \\local a = subagent.start{task="fail with report", worktree=false,
        \\  query_skip="workflow test"}
        \\local b = subagent.start{task="fail plain", worktree=false, query_skip="workflow test"}
        \\local w = wait{ids={a.run, b.run}}
        \\local r1, r2 = w.runs[1], w.runs[2]
        \\return r1.state .. ":" .. r1.error .. ":" .. r1.status .. "|" ..
        \\  r2.state .. ":" .. r2.error .. ":" .. r2.status
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    const a_idx = s.actor.find(rig.runners.spawned.items[0]).?;
    const b_idx = s.actor.find(rig.runners.spawned.items[1]).?;

    try s.send(.{ .report = .{ .run = a_idx, .status = .issues } });
    try s.send(.{ .turn_ended = .{
        .run = a_idx,
        .end = .{ .failed = .{ .cause = .tool, .@"error" = "tests failed" } },
    } });
    try s.send(.{ .turn_ended = .{
        .run = b_idx,
        .end = .{ .failed = .{ .cause = .tool, .@"error" = "crashed" } },
    } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "failed:tests failed:issues|failed:crashed:",
        s.actor.get(wf_idx).result,
    );
}

test "workflow wait: restart lookup reads persisted child and branch ledger from SQLite" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000304";
    const child_id = "yw_0000000000000394";

    // Persist a terminal child directly in SQLite without inserting it into s.actor.
    var child: Run = .{
        .state = .done,
        .report = .pass,
    };
    defer child.deinit(gpa);
    try child.set(gpa, "id", child_id);
    try child.set(gpa, "parent", wf_id);
    try child.set(gpa, "task", "persisted work");
    try child.set(gpa, "result", "recovered ok");
    try child.set(gpa, "wt_tip", "aaaa1111");
    try subagents_db.run_put(rig.t.db, gpa, &child, "session:s1", null);

    // Leave wt_branch empty on child so ledger_row.branch is used, and ledger tip overrides wt_tip.
    try branch_ledger.record_run_end(
        rig.t.db,
        child_id,
        "ymir/recovered-branch",
        "bbbb2222",
        1,
        10_500,
    );
    _ = try branch_ledger.set_verdict_at(
        rig.t.db,
        child_id,
        .changes,
        "yw_reviewer00000004",
        "fix edge case",
        10_600,
    );

    const wf = try make_workflow(
        wf_id,
        "session:s1",
        "wait-restart",
        \\local w = wait{ids={"yw_0000000000000394"}}
        \\local r = w.runs[1]
        \\return r.id .. "|" .. r.state .. "|" .. r.result .. "|" .. r.error .. "|" ..
        \\  r.status .. "|" .. r.branch .. "|" .. r.head .. "|" .. r.verdict
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expect(s.actor.find(child_id) == null);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "yw_0000000000000394|done|recovered ok||pass|ymir/recovered-branch|bbbb2222|changes",
        s.actor.get(wf_idx).result,
    );
}

test "workflow wait: reviewer child resolves verdict from review table" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const wf = try make_workflow(
        "yw_0000000000000305",
        "session:s1",
        "wait-reviewer",
        \\local r1 = subagent.start{task="review lane 1", worktree=false,
        \\  query_skip="workflow test"}
        \\local r2 = subagent.start{task="review lane 2", worktree=false,
        \\  query_skip="workflow test"}
        \\local w = wait{ids={r1.run, r2.run}}
        \\return w.runs[1].verdict .. "|" .. w.runs[1].branch .. "|" ..
        \\  w.runs[2].verdict .. "|" .. w.runs[2].branch
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    const rev1_id = rig.runners.spawned.items[0];
    const rev2_id = rig.runners.spawned.items[1];
    const rev1_idx = s.actor.find(rev1_id).?;
    const rev2_idx = s.actor.find(rev2_id).?;

    // Reviewers have no branch row of their own; their verdicts live in the review table.
    _ = try branch_ledger.record_review(
        rig.t.db,
        "yw_lane000000000001",
        rev1_id,
        .approve,
        "clean",
        10_100,
    );
    _ = try branch_ledger.record_review(
        rig.t.db,
        "yw_lane000000000002",
        rev2_id,
        .changes,
        "needs test",
        10_200,
    );

    try s.send(.{ .report = .{ .run = rev1_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev1_idx, .end = .{ .done = "approved" } } });
    try s.send(.{ .report = .{ .run = rev2_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev2_idx, .end = .{ .done = "changes" } } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("approve||changes|", s.actor.get(wf_idx).result);
}

test "workflow wait: wait without ids uses list_children and returns enriched fields" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf = try make_workflow(
        "yw_0000000000000306",
        "session:s1",
        "wait-all",
        \\local a = subagent.start{task="lane work", worktree=false, query_skip="workflow test"}
        \\local w = wait{}
        \\local r = w.runs[1]
        \\return r.status .. "|" .. r.branch .. "|" .. r.head .. "|" .. r.verdict
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;

    // No ledger row: head falls back to r.wt_tip, branch comes from r.wt_branch.
    try s.actor.get(child_idx).set(gpa, "wt_branch", "ymir/all-branch");
    try s.actor.get(child_idx).set(gpa, "wt_tip", "cccc3333");
    try s.send(.{ .report = .{ .run = child_idx, .status = .blocked } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "blocked on spec" } } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("blocked|ymir/all-branch|cccc3333|", s.actor.get(wf_idx).result);
}

test "workflow wait: wait without ids after restart returns persisted children" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000401";
    const child1_id = "yw_0000000000000411";
    const child2_id = "yw_0000000000000412";

    var child1: Run = .{
        .state = .done,
        .report = .pass,
        .created_ms = 1000,
    };
    defer child1.deinit(gpa);
    try child1.set(gpa, "id", child1_id);
    try child1.set(gpa, "parent", wf_id);
    try child1.set(gpa, "task", "persisted one");
    try child1.set(gpa, "result", "ok one");
    try child1.set(gpa, "wt_tip", "1111aaaa");
    try subagents_db.run_put(rig.t.db, gpa, &child1, "session:s1", null);

    try branch_ledger.record_run_end(
        rig.t.db,
        child1_id,
        "ymir/wf4a-one",
        "2222bbbb",
        1,
        10_500,
    );
    _ = try branch_ledger.set_verdict_at(
        rig.t.db,
        child1_id,
        .approve,
        "yw_reviewer00000401",
        "looks good",
        10_600,
    );

    var child2: Run = .{
        .state = .done,
        .report = .issues,
        .created_ms = 2000,
    };
    defer child2.deinit(gpa);
    try child2.set(gpa, "id", child2_id);
    try child2.set(gpa, "parent", wf_id);
    try child2.set(gpa, "task", "persisted two");
    try child2.set(gpa, "result", "issues two");
    try child2.set(gpa, "wt_branch", "ymir/wf4a-two");
    try child2.set(gpa, "wt_tip", "3333cccc");
    try subagents_db.run_put(rig.t.db, gpa, &child2, "session:s1", null);

    const wf = try make_workflow(
        wf_id,
        "session:s1",
        "wf4a-wait-restart",
        \\local w = wait{}
        \\local out = tostring(#w.runs)
        \\for i = 1, #w.runs do
        \\  local r = w.runs[i]
        \\  out = out .. ";" .. r.id .. "|" .. r.state .. "|" .. r.result .. "|" ..
        \\    r.status .. "|" .. r.branch .. "|" .. r.head .. "|" .. r.verdict
        \\end
        \\return out
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expect(s.actor.find(child1_id) == null);
    try testing.expect(s.actor.find(child2_id) == null);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "2;yw_0000000000000411|done|ok one|pass|ymir/wf4a-one|2222bbbb|approve;" ++
            "yw_0000000000000412|done|issues two|issues|ymir/wf4a-two|3333cccc|",
        s.actor.get(wf_idx).result,
    );
}

test "workflow wait: list_children deduplicates child in actor and SQLite" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000402";
    const child_id = "yw_0000000000000421";

    var live: Run = .{};
    try live.set(gpa, "id", child_id);
    try live.set(gpa, "parent", wf_id);
    try live.set(gpa, "task", "live child");
    const child_idx = try s.start(live);
    try s.actor.get(child_idx).set(gpa, "wt_branch", "ymir/live-branch");
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "live-memory" } } });

    // Overwrite SQLite row with stale values so we verify in-memory state stays authoritative.
    var stale: Run = .{
        .state = .done,
        .report = .blocked,
    };
    defer stale.deinit(gpa);
    try stale.set(gpa, "id", child_id);
    try stale.set(gpa, "parent", wf_id);
    try stale.set(gpa, "task", "live child");
    try stale.set(gpa, "result", "stale-db");
    try stale.set(gpa, "wt_branch", "ymir/stale-branch");
    try subagents_db.run_put(rig.t.db, gpa, &stale, "session:s1", null);

    const wf = try make_workflow(
        wf_id,
        "session:s1",
        "wf4a-dedup",
        \\local w = wait{}
        \\local r = w.runs[1]
        \\return tostring(#w.runs) .. "|" .. r.id .. "|" .. r.result .. "|" ..
        \\  r.status .. "|" .. r.branch
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expect(s.actor.find(child_id) != null);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "1|yw_0000000000000421|live-memory|pass|ymir/live-branch",
        s.actor.get(wf_idx).result,
    );
}

test "workflow wait: list_children excludes persisted children of another parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000403";
    const own_child_id = "yw_0000000000000431";
    const other_child_id = "yw_0000000000000432";

    var own_child: Run = .{ .state = .done, .report = .pass };
    defer own_child.deinit(gpa);
    try own_child.set(gpa, "id", own_child_id);
    try own_child.set(gpa, "parent", wf_id);
    try own_child.set(gpa, "task", "own work");
    try own_child.set(gpa, "result", "own ok");
    try subagents_db.run_put(rig.t.db, gpa, &own_child, "session:s1", null);

    var other_child: Run = .{ .state = .done, .report = .pass };
    defer other_child.deinit(gpa);
    try other_child.set(gpa, "id", other_child_id);
    try other_child.set(gpa, "parent", "yw_0000000000009999");
    try other_child.set(gpa, "task", "other work");
    try other_child.set(gpa, "result", "other ok");
    try subagents_db.run_put(rig.t.db, gpa, &other_child, "session:s1", null);

    const wf = try make_workflow(
        wf_id,
        "session:s1",
        "wf4a-isolation",
        \\local w = wait{}
        \\local first = w.runs[1] and w.runs[1].id or "none"
        \\return tostring(#w.runs) .. "|" .. first
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("1|yw_0000000000000431", s.actor.get(wf_idx).result);
}

test "workflow wait: start_child after restart reuses persisted ended child" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000404";
    var child_buf: [19]u8 = undefined;
    const expected_child = run_module.request_run_id(&child_buf, owner, "wf.1.1");

    // Persist an ended child directly in SQLite (absent from s.actor, no journal row).
    var persisted: Run = .{
        .state = .done,
        .report = .pass,
    };
    defer persisted.deinit(gpa);
    try persisted.set(gpa, "id", expected_child);
    try persisted.set(gpa, "parent", owner);
    try persisted.set(gpa, "task", "slice A");
    try persisted.set(gpa, "result", "original ended result");
    try subagents_db.run_put(rig.t.db, gpa, &persisted, "session:s1", null);

    const wf = try make_workflow(
        owner,
        "session:s1",
        "wf4a-idem-restart",
        "local a = subagent.start{task=\"slice A\", worktree=false, " ++
            "query_skip=\"workflow test\"}\nreturn a.run",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(expected_child, s.actor.get(wf_idx).result);
    // No duplicate runner spawned and no new actor entry created.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expect(s.actor.find(expected_child) == null);

    // Persisted ended row in SQLite stays intact.
    var stored = (try subagents_db.run_get(rig.t.db, gpa, expected_child)).?;
    defer stored.deinit(gpa);
    try testing.expectEqual(run_module.State.done, stored.state);
    try testing.expectEqual(run_module.Report.pass, stored.report);
    try testing.expectEqualStrings("original ended result", stored.result);
}

test "workflow wait: start_child refuses when persisted run belongs to another parent" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000405";
    const foreign_parent = "yw_0000000000009995";
    var child_buf: [19]u8 = undefined;
    const colliding_id = run_module.request_run_id(&child_buf, owner, "wf.1.1");

    // Persist a foreign run with the colliding id in SQLite (absent from s.actor).
    var foreign: Run = .{
        .state = .done,
        .report = .pass,
    };
    defer foreign.deinit(gpa);
    try foreign.set(gpa, "id", colliding_id);
    try foreign.set(gpa, "parent", foreign_parent);
    try foreign.set(gpa, "task", "foreign work");
    try foreign.set(gpa, "result", "foreign result");
    try subagents_db.run_put(rig.t.db, gpa, &foreign, "session:s2", null);

    const wf = try make_workflow(
        owner,
        "session:s1",
        "wf4a-foreign-collision",
        \\local ok, err = pcall(function()
        \\  return subagent.start{task="slice A", worktree=false, query_skip="workflow test"}
        \\end)
        \\return tostring(ok) .. "|" .. tostring(err)
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expect(std.mem.startsWith(u8, s.actor.get(wf_idx).result, "false|"));
    try testing.expect(std.mem.indexOf(u8, s.actor.get(wf_idx).result, "another parent") != null);
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expect(s.actor.find(colliding_id) == null);

    // Foreign row in SQLite must not be overwritten.
    var stored = (try subagents_db.run_get(rig.t.db, gpa, colliding_id)).?;
    defer stored.deinit(gpa);
    try testing.expectEqualStrings(foreign_parent, stored.parent);
    try testing.expectEqual(run_module.State.done, stored.state);
    try testing.expectEqualStrings("foreign result", stored.result);
}

test "workflow handoff: returns deterministic packet for child run with zero LLM call" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000410";
    const child_id = "yw_0000000000000411";

    var child: Run = .{
        .role = .subagent,
        .state = .done,
        .report = .pass,
    };
    defer child.deinit(gpa);
    try child.set(gpa, "id", child_id);
    try child.set(gpa, "parent", owner);
    try child.set(gpa, "task", "implement feature X");
    try child.set(gpa, "result", "feature X done");
    try subagents_db.run_put(rig.t.db, gpa, &child, "sup:s1", null);

    const wf = try make_workflow(
        owner,
        "sup:s1",
        "wf4b-child-handoff",
        \\local h = handoff{of="yw_0000000000000411"}
        \\local flat = string.gsub(tostring(h.text), "\n", " / ")
        \\return tostring(h.ok) .. "|" .. tostring(h.run) .. "|" .. flat
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    const res = s.actor.get(wf_idx).result;
    try testing.expect(std.mem.startsWith(u8, res, "true|" ++ child_id ++ "|"));
    try testing.expect(std.mem.indexOf(u8, res, "[handoff " ++ child_id ++ "]") != null);
    try testing.expect(std.mem.indexOf(u8, res, "implement feature X") != null);
    try testing.expect(std.mem.indexOf(u8, res, "done") != null);
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
}

test "workflow handoff: allows self and descendants and refuses foreign runs" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000412";
    const child_id = "yw_0000000000000413";
    const grandchild_id = "yw_0000000000000414";
    const foreign_id = "yw_0000000000000415";

    var child: Run = .{ .role = .orchestrator, .state = .done, .report = .pass };
    defer child.deinit(gpa);
    try child.set(gpa, "id", child_id);
    try child.set(gpa, "parent", owner);
    try child.set(gpa, "task", "child orchestrator");
    try subagents_db.run_put(rig.t.db, gpa, &child, "sup:s1", null);

    var grandchild: Run = .{ .role = .subagent, .state = .done, .report = .pass };
    defer grandchild.deinit(gpa);
    try grandchild.set(gpa, "id", grandchild_id);
    try grandchild.set(gpa, "parent", child_id);
    try grandchild.set(gpa, "task", "grandchild leaf task");
    try subagents_db.run_put(rig.t.db, gpa, &grandchild, "sup:s1", null);

    var foreign: Run = .{ .role = .subagent, .state = .done, .report = .pass };
    defer foreign.deinit(gpa);
    try foreign.set(gpa, "id", foreign_id);
    try foreign.set(gpa, "parent", "yw_0000000000009999");
    try foreign.set(gpa, "task", "foreign secret task");
    try subagents_db.run_put(rig.t.db, gpa, &foreign, "sup:s2", null);

    const wf = try make_workflow(
        owner,
        "sup:s1",
        "wf4b-ownership",
        \\local function has(s, needle)
        \\  return s ~= nil and string.find(s, needle, 1, true) ~= nil
        \\end
        \\local h_self = handoff{of="yw_0000000000000412"}
        \\local h_desc = handoff{of="yw_0000000000000414"}
        \\local h_for = handoff{of="yw_0000000000000415"}
        \\return table.concat({
        \\  tostring(h_self.ok),
        \\  tostring(h_self.run),
        \\  tostring(has(h_self.text, "[handoff yw_0000000000000412]")),
        \\  tostring(h_desc.ok),
        \\  tostring(h_desc.run),
        \\  tostring(has(h_desc.text, "[handoff yw_0000000000000414]")),
        \\  tostring(has(h_desc.text, "grandchild leaf task")),
        \\  tostring(h_for.ok),
        \\  tostring(h_for.error),
        \\  tostring(has(h_for.error, "foreign secret task")),
        \\}, "|")
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    const expected = "true|" ++ owner ++ "|true|true|" ++ grandchild_id ++
        "|true|true|false|handoff: " ++ foreign_id ++
        " is not a run you own or command.|false";
    try testing.expectEqualStrings(expected, s.actor.get(wf_idx).result);
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
}

test "workflow handoff: refuses missing, empty, or non-table input without crashing" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    const owner = "yw_0000000000000416";
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "wf4b-bad-args",
        \\local a = handoff{}
        \\local b = handoff{of=""}
        \\local c = handoff("not-a-table")
        \\local d = handoff{of=42}
        \\return table.concat({
        \\  tostring(a.ok) .. "|" .. tostring(a.error),
        \\  tostring(b.ok) .. "|" .. tostring(b.error),
        \\  tostring(c.ok) .. "|" .. tostring(c.error),
        \\  tostring(d.ok) .. "|" .. tostring(d.error),
        \\}, ";;")
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    const expected_line = "false|handoff: of is required: handoff{of=\"<run id>\"}";
    var parts = std.mem.splitSequence(u8, s.actor.get(wf_idx).result, ";;");
    for (0..4) |_| {
        const part = parts.next() orelse return error.TestUnexpectedResult;
        try testing.expectEqualStrings(expected_line, part);
    }
    try testing.expect(parts.next() == null);
}

test "workflow handoff: journal step replays cached packet on resume" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000417";
    const child_id = "yw_0000000000000418";

    var child: Run = .{ .role = .subagent, .state = .done, .report = .pass };
    defer child.deinit(gpa);
    try child.set(gpa, "id", child_id);
    try child.set(gpa, "parent", owner);
    try child.set(gpa, "task", "initial task v1");
    try child.set(gpa, "result", "initial result v1");
    try subagents_db.run_put(rig.t.db, gpa, &child, "sup:s1", null);

    const wf = try make_workflow(
        owner,
        "sup:s1",
        "wf4b-journal-replay",
        \\local h = handoff{of="yw_0000000000000418"}
        \\local ans = decide{question="Continue?"}
        \\local flat = string.gsub(tostring(h.text), "\n", " / ")
        \\return tostring(h.ok) .. "|" .. flat .. "||" .. tostring(ans)
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);

    // Verify journal step 1 recorded .handoff as .done.
    {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
        try testing.expect(steps.len >= 2);
        try testing.expectEqual(journal.Verb.handoff, steps[0].verb);
        try testing.expectEqual(journal.State.done, steps[0].state);
    }

    // Mutate underlying child run in SQLite before resuming.
    try child.set(gpa, "task", "mutated task v2");
    try child.set(gpa, "result", "mutated result v2");
    try subagents_db.run_put(rig.t.db, gpa, &child, "sup:s1", null);

    var call = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call.deinit(gpa);
    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "sup:s1",
        .recipient = owner,
        .text = "proceed",
        .reply_to = call.id,
    }, 10_500);
    try s.check_mail();

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    const res = s.actor.get(wf_idx).result;
    try testing.expect(std.mem.indexOf(u8, res, "initial task v1") != null);
    try testing.expect(std.mem.indexOf(u8, res, "mutated task v2") == null);
    try testing.expect(std.mem.endsWith(u8, res, "||proceed"));
}

test "workflow handoff: patch_workflow dry-replays journaled handoff and runs new tail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_0000000000000419";
    const child_id = "yw_0000000000000420";

    var child: Run = .{ .role = .subagent, .state = .done, .report = .pass };
    defer child.deinit(gpa);
    try child.set(gpa, "id", child_id);
    try child.set(gpa, "parent", owner);
    try child.set(gpa, "task", "patched child task");
    try subagents_db.run_put(rig.t.db, gpa, &child, "sup:s1", null);

    // Pre-seed journal step 1 as a completed handoff step.
    const s1 = try journal.journal_begin(
        rig.t.db,
        owner,
        .handoff,
        "{\"of\":\"" ++ child_id ++ "\"}",
        10_000,
    );
    try journal.journal_end(
        rig.t.db,
        s1,
        .{ .done = "{\"ok\":true,\"run\":\"" ++ child_id ++ "\",\"text\":\"[handoff cached]\"}" },
        10_100,
    );

    // Start with diverged code -> suspends waiting for decide/patch.
    const wf = try make_workflow(
        owner,
        "sup:s1",
        "wf4b-patch-handoff",
        "local a = subagent.start{task=\"wrong\"}\nreturn a.run",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        "wf4b-patch-handoff",
        \\local h1 = handoff{of="yw_0000000000000420"}
        \\local h2 = handoff{of="yw_0000000000000419"}
        \\return tostring(h1.text) .. "||" .. tostring(h2.ok) .. "|" .. tostring(h2.run)
    ,
        10_500,
    );
    try testing.expect(reply.ok);
    try testing.expectEqualStrings(owner, reply.id);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings(
        "[handoff cached]||true|" ++ owner,
        s.actor.get(wf_idx).result,
    );
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
}

const InlineNoopCb = struct {
    starts: u32 = 0,
    last_task_buf: [128]u8 = undefined,
    last_task_len: usize = 0,

    fn last_task(self: *const @This()) []const u8 {
        return self.last_task_buf[0..self.last_task_len];
    }

    fn start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        self.starts += 1;
        const n = @min(spec.task.len, self.last_task_buf.len);
        @memcpy(self.last_task_buf[0..n], spec.task[0..n]);
        self.last_task_len = n;
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }

    fn lookup_child(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        return null;
    }

    fn list_children(
        _: *anyopaque,
        _: std.mem.Allocator,
    ) runtime.CallbackError![]const runtime.ChildStatus {
        return &.{};
    }

    fn read_mail(
        _: *anyopaque,
        _: std.mem.Allocator,
    ) runtime.CallbackError![]const runtime.MailItem {
        return &.{};
    }

    fn callbacks(self: *@This()) runtime.Callbacks {
        return .{
            .ctx = self,
            .start_child = start_child,
            .lookup_child = lookup_child,
            .list_children = list_children,
            .read_mail = read_mail,
        };
    }
};

test "workflow inline: parse_inline_pragma positive and negative cases" {
    // Positive cases
    try testing.expect(runtime.parse_inline_pragma("--- inline=true"));
    try testing.expect(runtime.parse_inline_pragma("--- inline=true\nreturn 1"));
    try testing.expect(runtime.parse_inline_pragma("\xEF\xBB\xBF--- inline=true\r\nreturn 1"));
    try testing.expect(runtime.parse_inline_pragma("  \t--- inline=true  \t\r\nreturn 1"));
    try testing.expect(runtime.parse_inline_pragma("--- inline=true -- run inline\nreturn 1"));
    try testing.expect(runtime.parse_inline_pragma("\xEF\xBB\xBF\t --- inline=true -- note\r\n"));

    // Negative cases
    try testing.expect(!runtime.parse_inline_pragma(""));
    try testing.expect(!runtime.parse_inline_pragma("--- inline=false"));
    try testing.expect(!runtime.parse_inline_pragma("--- inline=false\nreturn 1"));
    try testing.expect(!runtime.parse_inline_pragma("\n--- inline=true\nreturn 1"));
    try testing.expect(!runtime.parse_inline_pragma("local x = 1\n--- inline=true\nreturn x"));
    try testing.expect(!runtime.parse_inline_pragma("return 1"));
    try testing.expect(!runtime.parse_inline_pragma("--- inline=truefoo"));
    try testing.expect(!runtime.parse_inline_pragma("--- inline=true extra"));
    try testing.expect(!runtime.parse_inline_pragma("-- inline=true"));
}

test "workflow inline: 2-stage workflow yields stages and completes deterministically" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000000501";
    const code =
        \\local s1 = subagent.start{kind="code", name="impl", task="implement feature"}
        \\local s2 = subagent.start{
        \\  kind="review", name="rev", task="review: " .. tostring(s1.summary),
        \\}
        \\return tostring(s1.summary) .. " -> " .. tostring(s2.verdict)
    ;

    var cb: InlineNoopCb = .{};

    // Replay 1: yields stage 1 (code) without calling start_child.
    var r1 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 20_000,
        .callbacks = cb.callbacks(),
        .exec_mode = .inline_local,
    });
    defer r1.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), cb.starts);
    const st1 = switch (r1) {
        .stage => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 1), st1.step_seq);
    try testing.expectEqual(journal.Verb.start, st1.verb);
    try testing.expectEqual(run_module.TaskKind.code, st1.kind);
    try testing.expectEqualStrings("implement feature", st1.task);
    try testing.expectEqualStrings("impl", st1.name);
    try testing.expect(st1.step_key.len > 0);
    try testing.expect(st1.args_json.len > 0);

    // Deliver stage 1 result.
    try runtime.deliver_inline_stage(
        rig.t.db,
        gpa,
        owner,
        st1.step_seq,
        .{ .done = "{\"summary\":\"patch-ready\"}" },
        20_100,
    );

    // Replay 2: stage 1 replays from journal, yields stage 2 (review) with stage 1 result in task.
    var r2 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 20_200,
        .callbacks = cb.callbacks(),
        .exec_mode = .inline_local,
    });
    defer r2.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), cb.starts);
    const st2 = switch (r2) {
        .stage => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 2), st2.step_seq);
    try testing.expectEqual(journal.Verb.start, st2.verb);
    try testing.expectEqual(run_module.TaskKind.review, st2.kind);
    try testing.expectEqualStrings("review: patch-ready", st2.task);
    try testing.expectEqualStrings("rev", st2.name);

    // Deliver stage 2 result.
    try runtime.deliver_inline_stage(
        rig.t.db,
        gpa,
        owner,
        st2.step_seq,
        .{ .done = "{\"verdict\":\"approve\"}" },
        20_300,
    );

    // Replay 3: both stages replay from journal and workflow finishes .done.
    var r3 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 20_400,
        .callbacks = cb.callbacks(),
        .exec_mode = .inline_local,
    });
    defer r3.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), cb.starts);
    switch (r3) {
        .done => |out| try testing.expectEqualStrings("patch-ready -> approve", out),
        else => return error.TestUnexpectedResult,
    }
}

test "workflow inline: pragma activates inline mode with default exec_mode" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000000502";
    const code =
        \\--- inline=true
        \\local s = subagent.start{kind="code", task="pragma stage"}
        \\return tostring(s.ok)
    ;

    var cb: InlineNoopCb = .{};
    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 21_000,
        .callbacks = cb.callbacks(),
        .exec_mode = .subagents,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), cb.starts);
    switch (res) {
        .stage => |st| {
            try testing.expectEqual(@as(u32, 1), st.step_seq);
            try testing.expectEqualStrings("pragma stage", st.task);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "workflow inline: per-stage inline=false spawns child while siblings yield" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000000503";
    const code =
        \\--- inline=true
        \\local child = subagent.start{kind="code", task="spawned child", inline=false}
        \\local st = subagent.start{kind="review", task="inline review of " .. tostring(child.run)}
        \\return tostring(child.run) .. ":" .. tostring(st.verdict)
    ;

    var cb: InlineNoopCb = .{};

    // Replay 1: stage 1 has inline=false -> calls start_child; stage 2 yields inline.
    var r1 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 22_000,
        .callbacks = cb.callbacks(),
        .exec_mode = .subagents,
    });
    defer r1.deinit(gpa);

    try testing.expectEqual(@as(u32, 1), cb.starts);
    try testing.expectEqualStrings("spawned child", cb.last_task());
    const st2 = switch (r1) {
        .stage => |s| s,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 2), st2.step_seq);
    try testing.expectEqual(run_module.TaskKind.review, st2.kind);
    try testing.expect(std.mem.startsWith(u8, st2.task, "inline review of yw_"));

    try runtime.deliver_inline_stage(
        rig.t.db,
        gpa,
        owner,
        st2.step_seq,
        .{ .done = "{\"verdict\":\"ok\"}" },
        22_100,
    );

    // Replay 2: completes without calling start_child again.
    var r2 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 22_200,
        .callbacks = cb.callbacks(),
        .exec_mode = .subagents,
    });
    defer r2.deinit(gpa);

    try testing.expectEqual(@as(u32, 1), cb.starts);
    switch (r2) {
        .done => |out| try testing.expect(std.mem.endsWith(u8, out, ":ok")),
        else => return error.TestUnexpectedResult,
    }
}

test "workflow inline: deliver_inline_stage rejects bad owner, missing, non-running" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000000504";
    const other_owner = "yw_0000000000000599";

    // Missing step (empty journal).
    try testing.expectError(
        error.NotFound,
        runtime.deliver_inline_stage(rig.t.db, gpa, owner, 1, .{ .done = "{}" }, 23_000),
    );

    // Create a running step 1 via journal_begin.
    const ref1 = try journal.journal_begin(rig.t.db, owner, .start, "{\"task\":\"t1\"}", 23_000);
    try testing.expectEqual(@as(u32, 1), ref1.n);

    // Wrong owner rejected with NotFound.
    try testing.expectError(
        error.NotFound,
        runtime.deliver_inline_stage(rig.t.db, gpa, other_owner, 1, .{ .done = "{}" }, 23_100),
    );

    // Missing step sequence for right owner rejected with NotFound.
    try testing.expectError(
        error.NotFound,
        runtime.deliver_inline_stage(rig.t.db, gpa, owner, 2, .{ .done = "{}" }, 23_100),
    );

    // Deliver step 1 as done, then second delivery must fail with NotRunning.
    try runtime.deliver_inline_stage(rig.t.db, gpa, owner, 1, .{ .done = "{\"ok\":true}" }, 23_200);
    try testing.expectError(
        error.NotRunning,
        runtime.deliver_inline_stage(rig.t.db, gpa, owner, 1, .{ .done = "{}" }, 23_300),
    );

    // Create step 2, deliver as failed, then re-deliver must fail with NotRunning.
    const ref2 = try journal.journal_begin(rig.t.db, owner, .start, "{\"task\":\"t2\"}", 23_400);
    try testing.expectEqual(@as(u32, 2), ref2.n);
    try runtime.deliver_inline_stage(
        rig.t.db,
        gpa,
        owner,
        2,
        .{ .failed = .{ .cause = .@"error", .result = "{\"ok\":false}" } },
        23_500,
    );
    try testing.expectError(
        error.NotRunning,
        runtime.deliver_inline_stage(rig.t.db, gpa, owner, 2, .{ .done = "{}" }, 23_600),
    );

    // Create step 3, force state to pending, verify NotRunning.
    const ref3 = try journal.journal_begin(rig.t.db, owner, .start, "{\"task\":\"t3\"}", 23_700);
    try testing.expectEqual(@as(u32, 3), ref3.n);
    try rig.t.db.exec(
        "UPDATE workflow_step SET state = 'pending' " ++
            "WHERE run = 'yw_0000000000000504' AND n = 3",
    );
    try testing.expectError(
        error.NotRunning,
        runtime.deliver_inline_stage(rig.t.db, gpa, owner, 3, .{ .done = "{}" }, 23_800),
    );
}

test "workflow inline: dry_replay succeeds on inline pragma with zero side effects" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;
    const owner = "yw_0000000000000505";
    const code =
        \\--- inline=true
        \\local s1 = subagent.start{kind="code", task="dry stage 1"}
        \\local s2 = subagent.start{kind="review", task="dry stage 2"}
        \\return tostring(s1.ok) .. ":" .. tostring(s2.ok)
    ;

    var cb: InlineNoopCb = .{};
    var dry = try runtime.dry_replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 24_000,
        .callbacks = cb.callbacks(),
        .exec_mode = .inline_background,
    });
    defer dry.deinit(gpa);

    try testing.expectEqual(runtime.DryResult.ok, dry);
    try testing.expectEqual(@as(u32, 0), cb.starts);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 0), steps.len);
}

test "workflow inline: inline_local 2-stage refuses bad verb or foreign caller" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000601";
    const parent = "session:s1";
    var wf = try make_workflow(
        wf_id,
        parent,
        "wf6-inline-local",
        \\local s1 = subagent.start{kind="code", task="implement feature"}
        \\local s2 = subagent.start{kind="review", task="review " .. s1.patch}
        \\return s1.patch .. ":" .. s2.verdict
        ,
    );
    wf.exec_mode = .inline_local;
    const wf_idx = try s.start(wf);

    // Stage 1 yields inline without spawning any child run.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(?u32, 1), s.actor.get(wf_idx).inline_stage_seq);
    try testing.expectEqual(
        @as(?run_module.TaskKind, .code),
        s.actor.get(wf_idx).inline_stage_verb,
    );
    try testing.expect(s.actor.get(wf_idx).inline_stage_key.len > 0);
    const st1 = s.active_inline_stage(wf_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 1), st1.step_seq);
    try testing.expectEqual(run_module.TaskKind.code, st1.kind);
    try testing.expectEqualStrings("implement feature", st1.task);

    // Tick and mail must never prematurely wake a sleeping inline-stage workflow.
    rig.fake_clock.wall += 60_000;
    try s.send(.tick);
    try s.send(.{ .mail = .{ .run = wf_idx, .sender = parent, .reply_to = 0 } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(?u32, 1), s.actor.get(wf_idx).inline_stage_seq);

    // Refuses missing workflow, foreign caller, and wrong verb; stage 1 stays open.
    try testing.expectError(
        error.NotFound,
        s.deliver_inline_stage("yw_missing000000000", parent, .code, .{ .done = "{}" }, 11_000),
    );
    try testing.expectError(
        error.NotOwner,
        s.deliver_inline_stage(wf_id, "yw_foreign000000000", .code, .{ .done = "{}" }, 11_000),
    );
    try testing.expectError(
        error.VerbMismatch,
        s.deliver_inline_stage(wf_id, parent, .review, .{ .done = "{}" }, 11_000),
    );
    try testing.expectEqual(@as(?u32, 1), s.actor.get(wf_idx).inline_stage_seq);

    // Deliver stage 1 -> deterministically advances to stage 2 with stage 1 result in Lua.
    var r1 = try s.deliver_inline_stage(
        wf_id,
        parent,
        .code,
        .{ .done = "{\"patch\":\"p1\"}" },
        11_000,
    );
    defer r1.deinit(gpa);

    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    const st2 = switch (r1) {
        .stage => |st| st,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 2), st2.step_seq);
    try testing.expectEqual(run_module.TaskKind.review, st2.kind);
    try testing.expectEqualStrings("review p1", st2.task);
    try testing.expectEqual(@as(?u32, 2), s.actor.get(wf_idx).inline_stage_seq);
    try testing.expectEqual(
        @as(?run_module.TaskKind, .review),
        s.actor.get(wf_idx).inline_stage_verb,
    );

    // Deliver stage 2 -> completes workflow .done with combined result.
    var r2 = try s.deliver_inline_stage(
        wf_id,
        parent,
        .review,
        .{ .done = "{\"verdict\":\"approved\"}" },
        12_000,
    );
    defer r2.deinit(gpa);

    switch (r2) {
        .done => |out| try testing.expectEqualStrings("p1:approved", out),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("p1:approved", s.actor.get(wf_idx).result);
    try testing.expectEqual(@as(?u32, null), s.actor.get(wf_idx).inline_stage_seq);
    try testing.expectEqual(@as(?run_module.TaskKind, null), s.actor.get(wf_idx).inline_stage_verb);
    try testing.expectEqualStrings("", s.actor.get(wf_idx).inline_stage_key);
    try testing.expect(s.active_inline_stage(wf_id) == null);

    // Delivering after completion is refused.
    try testing.expectError(
        error.WorkflowNotLive,
        s.deliver_inline_stage(wf_id, parent, .review, .{ .done = "{}" }, 13_000),
    );
}

test "workflow inline: inline_local pragma and inline=false escape spawns child" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000602";
    const parent = "session:s1";
    // Leave exec_mode at default .subagents; pragma activates inline mode.
    const wf = try make_workflow(
        wf_id,
        parent,
        "wf6-pragma-escape",
        \\--- inline=true
        \\local s1 = subagent.start{kind="code", task="inline step 1"}
        \\local child = subagent.start{
        \\  kind="review",
        \\  task="spawned review for " .. s1.tag,
        \\  inline=false,
        \\  query_skip="workflow test",
        \\}
        \\local w = wait{ids={child.run}}
        \\return s1.tag .. ":" .. w.runs[1].result
        ,
    );
    const wf_idx = try s.start(wf);

    // Stage 1 yields inline with zero spawned child runs.
    try testing.expectEqual(@as(usize, 0), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(?u32, 1), s.actor.get(wf_idx).inline_stage_seq);
    try testing.expectEqual(
        @as(?run_module.TaskKind, .code),
        s.actor.get(wf_idx).inline_stage_verb,
    );

    // Deliver stage 1 -> stage 2 uses inline=false, spawns a real child, returns .waiting.
    var r1 = try s.deliver_inline_stage(
        wf_id,
        parent,
        .code,
        .{ .done = "{\"tag\":\"t1\"}" },
        11_000,
    );
    defer r1.deinit(gpa);

    try testing.expectEqual(Scheduler.InlineDeliverResult.waiting, r1);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(?u32, null), s.actor.get(wf_idx).inline_stage_seq);
    try testing.expect(s.active_inline_stage(wf_id) == null);

    // Finish the spawned child -> workflow wakes and completes .done.
    const child_id = rig.runners.spawned.items[0];
    const child_idx = s.actor.find(child_id).?;
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "child-ok" } } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("t1:child-ok", s.actor.get(wf_idx).result);
}

test "workflow inline: Run JSON roundtrip preserves exec_mode and active inline stage" {
    const gpa = testing.allocator;

    var original: Run = .{
        .role = .workflow,
        .exec_mode = .inline_background,
        .inline_stage_seq = 3,
        .inline_stage_verb = .review,
    };
    defer original.deinit(gpa);
    try original.set(gpa, "id", "yw_0000000000000603");
    try original.set(gpa, "inline_stage_key", "3:review:check");

    const encoded = try original.encode(gpa);
    defer gpa.free(encoded);

    var decoded = try Run.decode(gpa, encoded);
    defer decoded.deinit(gpa);

    try testing.expectEqual(run_module.ExecMode.inline_background, decoded.exec_mode);
    try testing.expectEqual(@as(?u32, 3), decoded.inline_stage_seq);
    try testing.expectEqual(@as(?run_module.TaskKind, .review), decoded.inline_stage_verb);
    try testing.expectEqualStrings("3:review:check", decoded.inline_stage_key);

    // Legacy row missing new fields decodes cleanly to backward-compatible defaults.
    var legacy = try Run.decode(gpa, "{\"id\":\"yw_legacy000000001\"}");
    defer legacy.deinit(gpa);

    try testing.expectEqual(run_module.ExecMode.subagents, legacy.exec_mode);
    try testing.expectEqual(@as(?u32, null), legacy.inline_stage_seq);
    try testing.expectEqual(@as(?run_module.TaskKind, null), legacy.inline_stage_verb);
    try testing.expectEqualStrings("", legacy.inline_stage_key);
}

test "workflow inline: inline_background binds 1 solo actor and completes via mail" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const wf_id = "yw_0000000000000604";
    const parent = "session:s1";
    var wf = try make_workflow(
        wf_id,
        parent,
        "wf6-inline-bg",
        \\local s1 = subagent.start{kind="code", task="bg code stage"}
        \\local s2 = subagent.start{kind="review", task="bg review " .. s1.out}
        \\return s1.out .. "+" .. s2.verdict
        ,
    );
    wf.exec_mode = .inline_background;
    const wf_idx = try s.start(wf);

    // Exactly 1 solo actor is bound and spawned (no per-stage subagents).
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const solo_id = s.inline_solo_actor(wf_id) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(rig.runners.spawned.items[0], solo_id);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(?u32, 1), s.actor.get(wf_idx).inline_stage_seq);

    // Foreign caller is refused even in inline_background mode.
    try testing.expectError(
        error.NotOwner,
        s.deliver_inline_stage(wf_id, "yw_foreign000000000", .code, .{ .done = "{}" }, 11_000),
    );

    // Solo actor delivers stage 1 -> stage 2 dispatched to same solo actor, zero extra spawns.
    var r1 = try s.deliver_inline_stage(
        wf_id,
        solo_id,
        .code,
        .{ .done = "{\"out\":\"c1\"}" },
        11_000,
    );
    defer r1.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const st2 = switch (r1) {
        .stage => |st| st,
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(u32, 2), st2.step_seq);
    try testing.expectEqual(run_module.TaskKind.review, st2.kind);
    try testing.expectEqualStrings("bg review c1", st2.task);

    // Solo actor received stage 2 dispatch mail.
    {
        var stmt = try rig.t.db.prepare(
            "SELECT count(*) FROM mail WHERE recipient = ?1 AND sender = ?2",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, solo_id);
        try stmt.bind_text(2, wf_id);
        try testing.expect(try stmt.step());
        try testing.expect(stmt.column_int(0) >= 1);
    }

    // Solo actor delivers stage 2 -> workflow finishes .done and parent receives completion mail.
    var r2 = try s.deliver_inline_stage(
        wf_id,
        solo_id,
        .review,
        .{ .done = "{\"verdict\":\"pass\"}" },
        12_000,
    );
    defer r2.deinit(gpa);

    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    switch (r2) {
        .done => |out| try testing.expectEqualStrings("c1+pass", out),
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("c1+pass", s.actor.get(wf_idx).result);

    // Parent received completion mail (child_end notice).
    {
        var stmt = try rig.t.db.prepare(
            "SELECT text FROM mail WHERE recipient = ?1 ORDER BY id DESC LIMIT 1",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, parent);
        try testing.expect(try stmt.step());
        const mail_text = stmt.column_text(0);
        try testing.expect(std.mem.indexOf(u8, mail_text, wf_id) != null);
        try testing.expect(std.mem.indexOf(u8, mail_text, "c1+pass") != null);
    }
}

test "workflow replay: second workflow under orchestrator reviews code run from first workflow" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    try tmp.dir.createDirPath(io, "proj/.ymir/local/worktrees/yw_orch");
    try tmp.dir.createDirPath(io, "proj/.ymir/local/worktrees/yw_code1");
    try tmp.dir.createDirPath(io, "outside");
    const proj = try std.fs.path.join(arena, &.{ base, "proj" });
    const wt_orch = try std.fs.path.join(
        arena,
        &.{ proj, ".ymir", "local", "worktrees", "yw_orch" },
    );
    const wt_code1 = try std.fs.path.join(
        arena,
        &.{ proj, ".ymir", "local", "worktrees", "yw_code1" },
    );
    const outside = try std.fs.path.join(arena, &.{ base, "outside" });

    var rig = try Rig.init();
    defer rig.deinit();
    var s = Scheduler.init(gpa, rig.t.db, rig.fake_clock.clock(), .{
        .config = .{ .slots_max = 4, .session_slots_max = 4 },
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .io = io,
    });
    defer s.deinit();

    // Seed orchestrator -> wf1 -> {yw_code1 (worktree), yw_code2 (worktree=false)} in s1,
    // plus a foreign run in s2 and an outside-project run in s1.
    try subagents_db.run_put(rig.t.db, arena, &.{
        .id = "yw_orch0000000001",
        .parent = "sup:s1",
        .role = .orchestrator,
        .name = "orch",
        .cwd = wt_orch,
        .wt_path = wt_orch,
        .task = "orch",
    }, "s1", null);
    try subagents_db.run_put(rig.t.db, arena, &.{
        .id = "yw_wf100000000001",
        .parent = "yw_orch0000000001",
        .role = .workflow,
        .name = "wf1",
        .cwd = wt_orch,
        .task = "workflow",
    }, "s1", null);
    try subagents_db.run_put(rig.t.db, arena, &.{
        .id = "yw_code1000000001",
        .parent = "yw_wf100000000001",
        .role = .subagent,
        .state = .done,
        .name = "code1",
        .cwd = wt_orch,
        .wt_path = wt_code1,
        .task = "implement 1",
    }, "s1", null);
    try subagents_db.run_put(rig.t.db, arena, &.{
        .id = "yw_code2000000002",
        .parent = "yw_wf100000000001",
        .role = .subagent,
        .state = .done,
        .name = "code2",
        .cwd = proj,
        .wt_path = "",
        .worktree = false,
        .task = "implement 2",
    }, "s1", null);
    try subagents_db.run_put(rig.t.db, arena, &.{
        .id = "yw_foreign0000001",
        .parent = "sup:s2",
        .role = .subagent,
        .name = "foreign",
        .cwd = proj,
        .wt_path = wt_code1,
        .task = "foreign",
    }, "s2", null);
    try subagents_db.run_put(rig.t.db, arena, &.{
        .id = "yw_outside0000001",
        .parent = "yw_wf100000000001",
        .role = .subagent,
        .state = .done,
        .name = "outside",
        .cwd = outside,
        .wt_path = outside,
        .task = "outside",
    }, "s1", null);

    // Workflow #2 reviews both yw_code1 (sibling worktree) and yw_code2 (worktree=false).
    var wf2 = try make_workflow(
        "yw_wf200000000002",
        "yw_orch0000000001",
        "review-both",
        \\local r1 = subagent.start{
        \\  kind = "review",
        \\  of = "yw_code1000000001",
        \\  task = "review code1",
        \\  query_skip = "no files",
        \\}
        \\local r2 = subagent.start{
        \\  kind = "review",
        \\  of = "yw_code2000000002",
        \\  task = "review code2",
        \\  worktree = false,
        \\  query_skip = "no files",
        \\}
        \\return r1.run .. "," .. r2.run
        ,
    );
    try wf2.set(gpa, "cwd", wt_orch);
    const wf2_idx = try s.start(wf2);
    try testing.expectEqual(run_module.State.done, s.actor.get(wf2_idx).state);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    const rev1_idx = s.actor.find(rig.runners.spawned.items[0]) orelse
        return error.TestUnexpectedResult;
    const rev2_idx = s.actor.find(rig.runners.spawned.items[1]) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqualStrings(wt_code1, s.actor.get(rev1_idx).cwd);
    try testing.expectEqualStrings(proj, s.actor.get(rev2_idx).cwd);

    // Workflow #3 trying cross-session of= fails with exact session refusal.
    var wf3 = try make_workflow(
        "yw_wf300000000003",
        "yw_orch0000000001",
        "bad-session",
        \\local r = subagent.start{
        \\  kind = "review",
        \\  of = "yw_foreign0000001",
        \\  task = "review foreign",
        \\  query_skip = "no files",
        \\}
        \\return r.run
        ,
    );
    try wf3.set(gpa, "cwd", wt_orch);
    const wf3_idx = try s.start(wf3);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf3_idx).state);
    try testing.expect(std.mem.indexOf(
        u8,
        s.actor.get(wf3_idx).@"error",
        "is not in your session tree.",
    ) != null);

    // Workflow #4 trying outside-project of= fails with exact project refusal.
    var wf4 = try make_workflow(
        "yw_wf400000000004",
        "yw_orch0000000001",
        "bad-tree",
        \\local r = subagent.start{
        \\  kind = "review",
        \\  of = "yw_outside0000001",
        \\  task = "review outside",
        \\  query_skip = "no files",
        \\}
        \\return r.run
        ,
    );
    try wf4.set(gpa, "cwd", wt_orch);
    const wf4_idx = try s.start(wf4);
    try testing.expectEqual(run_module.State.failed, s.actor.get(wf4_idx).state);
    try testing.expect(
        std.mem.indexOf(
            u8,
            s.actor.get(wf4_idx).@"error",
            "tree is outside the caller's project",
        ) != null,
    );
}

test "workflow guard: failure after recorded side effect never retries" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const owner = "yw_guard0000000001";
    const s1 = try journal.journal_begin(rig.t.db, owner, .check, "{}", 70_000);
    try journal.journal_record_side_effect(
        rig.t.db,
        s1,
        .external_verb,
        "deploy_step",
        70_001,
    );

    const State = struct {
        calls: u32 = 0,
        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn verb_call(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.calls += 1;
            return .{ .done = "{\"ok\":true}" };
        }
    };

    var st: State = .{};
    const verbs = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "deploy",
        .call = State.verb_call,
        .ctx = &st,
    }};

    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = "local r = deploy{}\nreturn tostring(r.ok) .. ':' .. tostring(r.cause)",
        .now_ms = 70_010,
        .callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &verbs,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(@as(u32, 0), st.calls);
    switch (res) {
        .done => |out| try testing.expectEqualStrings("false:failed_after_side_effect", out),
        else => return error.TestUnexpectedResult,
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqual(journal.State.failed, steps[0].state);
    try testing.expectEqual(journal.Cause.failed_after_side_effect, steps[0].cause);
    try testing.expectEqual(@as(u32, 1), steps[0].attempt);
    try testing.expect(steps[0].has_side_effect());
    try testing.expectEqual(journal.SideEffectKind.external_verb, steps[0].side_effect);
    try testing.expectEqual(
        journal.RetryDecision.fail_after_side_effect,
        steps[0].retry_decision(runtime.MAX_ATTEMPTS),
    );
    try testing.expect(
        std.mem.indexOf(u8, steps[0].result orelse "", "safe_to_repeat=true") != null,
    );

    // Replaying again returns the recorded failure and still never invokes the handler.
    var res2 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = "local r = deploy{}\nreturn tostring(r.ok) .. ':' .. tostring(r.cause)",
        .now_ms = 70_020,
        .callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &verbs,
    });
    defer res2.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), st.calls);

    // In-flight error after handler.side_effect_kind != .none records failed_after_side_effect.
    const owner_live = "yw_guard0000000002";
    const FailVerb = struct {
        calls: u32 = 0,
        fn call(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            return error.Failed;
        }
    };
    var fv: FailVerb = .{};
    const fail_verbs = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "mutate",
        .call = FailVerb.call,
        .ctx = &fv,
        .side_effect_kind = .git_mutation,
    }};
    var res_live = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner_live,
        .code = "local r = mutate{}\nreturn tostring(r.cause)",
        .now_ms = 70_030,
        .callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &fail_verbs,
    });
    defer res_live.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), fv.calls);
    switch (res_live) {
        .done => |out| try testing.expectEqualStrings("failed_after_side_effect", out),
        else => return error.TestUnexpectedResult,
    }
    const live_steps = try journal.journal_load(rig.t.db, arena.allocator(), owner_live);
    try testing.expectEqual(@as(usize, 1), live_steps.len);
    try testing.expectEqual(journal.Cause.failed_after_side_effect, live_steps[0].cause);
    try testing.expectEqual(journal.SideEffectKind.git_mutation, live_steps[0].side_effect);
    try testing.expectEqual(@as(u32, 1), live_steps[0].attempt);
}

test "workflow guard: safe_to_repeat allows retry after side effect" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const owner = "yw_guard0000000003";
    const s1 = try journal.journal_begin_with_policy(
        rig.t.db,
        owner,
        .check,
        "{\"safe_to_repeat\":true}",
        true,
        71_000,
    );
    try journal.journal_record_side_effect(
        rig.t.db,
        s1,
        .external_verb,
        "idempotent_sync",
        71_001,
    );

    const State = struct {
        calls: u32 = 0,
        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn verb_call(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.calls += 1;
            return .{ .done = "{\"ok\":true,\"synced\":true}" };
        }
    };

    var st: State = .{};
    const verbs = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "sync_op",
        .call = State.verb_call,
        .ctx = &st,
    }};

    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = "local r = sync_op{safe_to_repeat=true}\nreturn tostring(r.synced)",
        .now_ms = 71_010,
        .callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &verbs,
    });
    defer res.deinit(gpa);

    try testing.expectEqual(@as(u32, 1), st.calls);
    switch (res) {
        .done => |out| try testing.expectEqualStrings("true", out),
        else => return error.TestUnexpectedResult,
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqual(journal.State.done, steps[0].state);
    try testing.expectEqual(@as(u32, 2), steps[0].attempt);
    try testing.expect(steps[0].safe_to_repeat);
    try testing.expectEqual(journal.SideEffectKind.external_verb, steps[0].side_effect);
}

test "workflow guard: transient cut before side effect retries up to max attempts" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const owner = "yw_guard0000000004";
    // Step 1 cut BEFORE any side effect was recorded.
    _ = try journal.journal_begin(rig.t.db, owner, .check, "{}", 72_000);

    const State = struct {
        calls: u32 = 0,
        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn verb_call(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.calls += 1;
            return .{ .done = "{\"ok\":true}" };
        }
    };

    var st: State = .{};
    const verbs = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "probe",
        .call = State.verb_call,
        .ctx = &st,
    }};

    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = "local r = probe{}\nreturn tostring(r.ok)",
        .now_ms = 72_010,
        .callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &verbs,
    });
    defer res.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), st.calls);
    switch (res) {
        .done => |out| try testing.expectEqualStrings("true", out),
        else => return error.TestUnexpectedResult,
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(u32, 2), steps[0].attempt);
    try testing.expectEqual(journal.State.done, steps[0].state);

    // Exhausted retries without side effect fail with host_restart.
    const owner_exhausted = "yw_guard0000000005";
    const se = try journal.journal_begin(rig.t.db, owner_exhausted, .check, "{}", 72_100);
    _ = try journal.journal_retry(rig.t.db, se, 72_101);
    _ = try journal.journal_retry(rig.t.db, se, 72_102);

    var st2: State = .{};
    const verbs2 = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "probe",
        .call = State.verb_call,
        .ctx = &st2,
    }};
    var res_ex = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner_exhausted,
        .code = "local r = probe{}\nreturn tostring(r.ok)",
        .now_ms = 72_110,
        .callbacks = .{
            .ctx = &st2,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
        },
        .verbs = &verbs2,
    });
    defer res_ex.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), st2.calls);
    switch (res_ex) {
        .done => |out| try testing.expectEqualStrings("false", out),
        else => return error.TestUnexpectedResult,
    }
    const ex_steps = try journal.journal_load(rig.t.db, arena.allocator(), owner_exhausted);
    try testing.expectEqual(journal.Cause.host_restart, ex_steps[0].cause);
    try testing.expectEqual(runtime.MAX_ATTEMPTS, ex_steps[0].attempt);
}

test "workflow meta: idempotency_key deduplicates per session and parses source_revision" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    try testing.expectEqual(journal.SourceRevision.latest, try journal.SourceRevision.parse(""));
    try testing.expectEqual(
        journal.SourceRevision.latest,
        try journal.SourceRevision.parse("latest"),
    );
    try testing.expectEqual(
        journal.SourceRevision.pinned,
        try journal.SourceRevision.parse("pinned"),
    );
    try testing.expectError(
        error.InvalidSourceRevision,
        journal.SourceRevision.parse("unknown"),
    );

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // First registration creates the run.
    const r1 = try journal.register_run(rig.t.db, a, .{
        .run = "yw_idem0000000001",
        .owner_session = "session:alpha",
        .idempotency_key = "deploy-42",
        .enqueued_commit = "abc123",
        .source_revision = .pinned,
        .created = 80_000,
    });
    switch (r1) {
        .created => |m| {
            try testing.expectEqualStrings("yw_idem0000000001", m.run);
            try testing.expectEqualStrings("abc123", m.enqueued_commit);
            try testing.expectEqual(journal.SourceRevision.pinned, m.source_revision);
        },
        .existing => return error.TestUnexpectedResult,
    }

    // Repeating same (owner_session, idempotency_key) returns existing original run id.
    const r2 = try journal.register_run(rig.t.db, a, .{
        .run = "yw_idem0000000002",
        .owner_session = "session:alpha",
        .idempotency_key = "deploy-42",
        .enqueued_commit = "def456",
        .source_revision = .latest,
        .created = 80_005,
    });
    switch (r2) {
        .existing => |m| {
            try testing.expectEqualStrings("yw_idem0000000001", m.run);
            try testing.expectEqualStrings("abc123", m.enqueued_commit);
            try testing.expectEqual(journal.SourceRevision.pinned, m.source_revision);
        },
        .created => return error.TestUnexpectedResult,
    }
    try testing.expect((try journal.load_run_meta(rig.t.db, a, "yw_idem0000000002")) == null);

    // Lookup finds the original run; unknown or empty keys return null.
    const found = (try journal.lookup_idempotency_key(
        rig.t.db,
        a,
        "session:alpha",
        "deploy-42",
    )) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("yw_idem0000000001", found.run);
    try testing.expect((try journal.lookup_idempotency_key(
        rig.t.db,
        a,
        "session:alpha",
        "",
    )) == null);

    // Different session with the same idempotency_key creates a distinct run.
    const r3 = try journal.register_run(rig.t.db, a, .{
        .run = "yw_idem0000000003",
        .owner_session = "session:beta",
        .idempotency_key = "deploy-42",
        .enqueued_commit = "abc123",
        .source_revision = .latest,
        .created = 80_010,
    });
    switch (r3) {
        .created => |m| try testing.expectEqualStrings("yw_idem0000000003", m.run),
        .existing => return error.TestUnexpectedResult,
    }

    // Empty idempotency_key allows multiple runs for the same session.
    const e1 = try journal.register_run(rig.t.db, a, .{
        .run = "yw_idem0000000004",
        .owner_session = "session:alpha",
        .idempotency_key = "",
        .created = 80_020,
    });
    const e2 = try journal.register_run(rig.t.db, a, .{
        .run = "yw_idem0000000005",
        .owner_session = "session:alpha",
        .idempotency_key = "",
        .created = 80_021,
    });
    switch (e1) {
        .created => |m| try testing.expectEqualStrings("yw_idem0000000004", m.run),
        .existing => return error.TestUnexpectedResult,
    }
    switch (e2) {
        .created => |m| try testing.expectEqualStrings("yw_idem0000000005", m.run),
        .existing => return error.TestUnexpectedResult,
    }
}

test "workflow revision: pinned refuses before Lua execution on mismatch and latest runs" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const State = struct {
        calls: u32 = 0,
        head: []const u8 = "commit_aaa",

        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn current_rev(
            ctx: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const u8 {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            return st.head;
        }
        fn verb_call(
            ctx: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            const st: *@This() = @ptrCast(@alignCast(ctx.?));
            st.calls += 1;
            return .{ .done = "{\"ok\":true}" };
        }
    };

    var st: State = .{};
    const verbs = [_]runtime.VerbHandler{.{
        .verb = .check,
        .name = "step_op",
        .call = State.verb_call,
        .ctx = &st,
    }};
    const cbs: runtime.Callbacks = .{
        .ctx = &st,
        .start_child = State.start_child,
        .lookup_child = State.lookup_child,
        .list_children = State.list_children,
        .read_mail = State.read_mail,
        .current_revision = State.current_rev,
    };

    // 1. latest runs even when current commit differs from enqueued_commit.
    var res_latest = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_rev000000000001",
        .code = "local r = step_op{}\nreturn tostring(r.ok)",
        .now_ms = 90_000,
        .callbacks = cbs,
        .verbs = &verbs,
        .source_revision = .latest,
        .enqueued_commit = "commit_old",
        .current_commit = "commit_new",
    });
    defer res_latest.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), st.calls);
    switch (res_latest) {
        .done => |out| try testing.expectEqualStrings("true", out),
        else => return error.TestUnexpectedResult,
    }

    // 2. pinned runs when current_commit == enqueued_commit (resolved via callback + run meta).
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    _ = try journal.register_run(rig.t.db, arena.allocator(), .{
        .run = "yw_rev000000000002",
        .owner_session = "session:s1",
        .enqueued_commit = "commit_aaa",
        .source_revision = .pinned,
        .created = 90_005,
    });
    st.calls = 0;
    st.head = "commit_aaa";
    var res_match = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_rev000000000002",
        .code = "local r = step_op{}\nreturn tostring(r.ok)",
        .now_ms = 90_010,
        .callbacks = cbs,
        .verbs = &verbs,
    });
    defer res_match.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), st.calls);
    switch (res_match) {
        .done => |out| try testing.expectEqualStrings("true", out),
        else => return error.TestUnexpectedResult,
    }

    // 3. pinned refuses on initial attempt before executing any Lua step code.
    st.calls = 0;
    var res_init_mismatch = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_rev000000000003",
        .code = "local r = step_op{}\nreturn tostring(r.ok)",
        .now_ms = 90_020,
        .callbacks = cbs,
        .verbs = &verbs,
        .source_revision = .pinned,
        .enqueued_commit = "commit_aaa",
        .current_commit = "commit_bbb",
    });
    defer res_init_mismatch.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), st.calls);
    switch (res_init_mismatch) {
        .failed => |msg| try testing.expect(
            std.mem.indexOf(u8, msg, "source_revision_changed") != null,
        ),
        else => return error.TestUnexpectedResult,
    }
    const init_steps = try journal.journal_load(rig.t.db, arena.allocator(), "yw_rev000000000003");
    try testing.expectEqual(@as(usize, 0), init_steps.len);

    // 4. pinned refuses on resume and marks an open running step with source_revision_changed.
    const resume_owner = "yw_rev000000000004";
    _ = try journal.journal_begin(rig.t.db, resume_owner, .check, "{}", 90_030);
    st.calls = 0;
    var res_resume_mismatch = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = resume_owner,
        .code = "local r = step_op{}\nreturn tostring(r.ok)",
        .now_ms = 90_040,
        .callbacks = cbs,
        .verbs = &verbs,
        .source_revision = .pinned,
        .enqueued_commit = "commit_aaa",
        .current_commit = "commit_ccc",
    });
    defer res_resume_mismatch.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), st.calls);
    switch (res_resume_mismatch) {
        .failed => |msg| try testing.expect(
            std.mem.indexOf(u8, msg, "source_revision_changed") != null,
        ),
        else => return error.TestUnexpectedResult,
    }
    const resume_steps = try journal.journal_load(rig.t.db, arena.allocator(), resume_owner);
    try testing.expectEqual(@as(usize, 1), resume_steps.len);
    try testing.expectEqual(journal.State.failed, resume_steps[0].state);
    try testing.expectEqual(journal.Cause.source_revision_changed, resume_steps[0].cause);
    try testing.expectEqual(@as(u32, 1), resume_steps[0].attempt);

    // 5. pinned missing enqueued_commit and missing current_commit both refuse before execution.
    st.calls = 0;
    var res_no_enq = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_rev000000000005",
        .code = "local r = step_op{}\nreturn tostring(r.ok)",
        .now_ms = 90_050,
        .callbacks = cbs,
        .verbs = &verbs,
        .source_revision = .pinned,
        .enqueued_commit = "",
        .current_commit = "commit_aaa",
    });
    defer res_no_enq.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), st.calls);
    switch (res_no_enq) {
        .failed => |msg| try testing.expect(
            std.mem.indexOf(u8, msg, "source_revision_changed") != null,
        ),
        else => return error.TestUnexpectedResult,
    }

    st.head = "";
    var res_no_cur = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_rev000000000006",
        .code = "local r = step_op{}\nreturn tostring(r.ok)",
        .now_ms = 90_060,
        .callbacks = cbs,
        .verbs = &verbs,
        .source_revision = .pinned,
        .enqueued_commit = "commit_aaa",
    });
    defer res_no_cur.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), st.calls);
    switch (res_no_cur) {
        .failed => |msg| try testing.expect(
            std.mem.indexOf(u8, msg, "source_revision_changed") != null,
        ),
        else => return error.TestUnexpectedResult,
    }
}

test "workflow journal: register_run OOM rolls back cleanly without double-unlock or orphan" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    var fail_index: usize = 0;
    var saw_oom = false;
    while (fail_index < 32) : (fail_index += 1) {
        var failing = testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        var arena: std.heap.ArenaAllocator = .init(failing.allocator());
        defer arena.deinit();
        const res = journal.register_run(rig.t.db, arena.allocator(), .{
            .run = "yw_oom_reg",
            .owner_session = "s_oom",
            .idempotency_key = "k_oom",
            .enqueued_commit = "abc123",
            .source_revision = .pinned,
            .created = 1_000,
        });
        if (res) |_| {
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            saw_oom = true;
            var check_arena: std.heap.ArenaAllocator = .init(gpa);
            defer check_arena.deinit();
            const found = try journal.load_run_meta(
                rig.t.db,
                check_arena.allocator(),
                "yw_oom_reg",
            );
            try testing.expect(found == null);
        }
    }
    try testing.expect(saw_oom);

    var ok_arena: std.heap.ArenaAllocator = .init(gpa);
    defer ok_arena.deinit();
    const final = try journal.load_run_meta(rig.t.db, ok_arena.allocator(), "yw_oom_reg");
    try testing.expect(final != null);
    try testing.expectEqualStrings("yw_oom_reg", final.?.run);
}

test "workflow decide: records mail_sent before send_decide and blocks duplicate mail on replay" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const State = struct {
        db: journal.Db,
        owner: []const u8,
        send_calls: u32 = 0,
        saw_mail_sent_before_send: bool = false,

        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn send_decide(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.send_calls += 1;
            const guard = journal.journal_step_guard(
                self.db,
                arena,
                .{ .run = self.owner, .n = 1 },
            ) catch return error.Failed;
            if (guard.side_effect == .mail_sent) {
                self.saw_mail_sent_before_send = true;
            }
            // Simulate a failure/crash before journal_child writes step.child.
            return error.Failed;
        }
    };

    const owner = "yw_decide_guard_1";
    var st: State = .{ .db = rig.t.db, .owner = owner };
    const cbs: runtime.Callbacks = .{
        .ctx = &st,
        .start_child = State.start_child,
        .lookup_child = State.lookup_child,
        .list_children = State.list_children,
        .read_mail = State.read_mail,
        .send_decide = State.send_decide,
    };
    const code =
        \\local ans = decide{ question = "Ship?" }
        \\if type(ans) == "table" and ans.cause then return ans.cause end
        \\return tostring(ans)
    ;

    var r1 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 5_000,
        .callbacks = cbs,
    });
    defer r1.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), st.send_calls);
    try testing.expect(st.saw_mail_sent_before_send);
    switch (r1) {
        .failed => {},
        else => return error.TestUnexpectedResult,
    }

    // Replay must fail the step with failed_after_side_effect without calling send_decide again.
    var r2 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 5_100,
        .callbacks = cbs,
    });
    defer r2.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), st.send_calls);
    switch (r2) {
        .done => |out| try testing.expectEqualStrings("failed_after_side_effect", out),
        else => return error.TestUnexpectedResult,
    }
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqual(journal.Cause.failed_after_side_effect, steps[0].cause);
    try testing.expectEqual(journal.SideEffectKind.mail_sent, steps[0].side_effect);
}

test "workflow pluggable verb: preserves refused cause while marking post-effect errors" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const State = struct {
        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn verb_refuse(
            _: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            return .{ .failed = .{
                .cause = .refused,
                .result = "{\"ok\":false,\"error\":\"dirty worktree\"}",
            } };
        }
        fn verb_fail(
            _: ?*anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!journal.Outcome {
            return .{ .failed = .{
                .cause = .@"error",
                .result = "{\"ok\":false,\"error\":\"mid-flight io error\"}",
            } };
        }
    };

    var st: State = .{};
    const cbs: runtime.Callbacks = .{
        .ctx = &st,
        .start_child = State.start_child,
        .lookup_child = State.lookup_child,
        .list_children = State.list_children,
        .read_mail = State.read_mail,
    };
    const verbs = [_]runtime.VerbHandler{
        .{
            .verb = .cleanup,
            .name = "cleanup_refuse",
            .call = State.verb_refuse,
            .ctx = &st,
            .side_effect_kind = .cleanup_mutation,
        },
        .{
            .verb = .cleanup,
            .name = "cleanup_err",
            .call = State.verb_fail,
            .ctx = &st,
            .side_effect_kind = .cleanup_mutation,
        },
    };

    const owner = "yw_cleanup_refuse_1";
    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code =
        \\local a = cleanup_refuse{}
        \\local b = cleanup_err{}
        \\return tostring(a.ok) .. ":" .. tostring(b.ok)
        ,
        .now_ms = 6_000,
        .callbacks = cbs,
        .verbs = &verbs,
    });
    defer res.deinit(gpa);
    switch (res) {
        .done => |out| try testing.expectEqualStrings("false:false", out),
        else => return error.TestUnexpectedResult,
    }

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqual(journal.State.failed, steps[0].state);
    try testing.expectEqual(journal.Cause.refused, steps[0].cause);
    try testing.expectEqual(journal.State.failed, steps[1].state);
    try testing.expectEqual(journal.Cause.failed_after_side_effect, steps[1].cause);
}

test "workflow decide: two identical questions send distinct calls and answers" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_decide_two_same_1";
    const wf = try make_workflow(
        owner,
        "session:s1",
        "decide-two-same",
        \\local a = decide{question="Continue?"}
        \\local b = decide{question="Continue?"}
        \\return a .. ":" .. b
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);

    var call1 = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call1.deinit(gpa);
    try testing.expectEqual(@as(i64, 1), try count_calls_from(rig.t.db, owner));

    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "session:s1",
        .recipient = owner,
        .text = "first",
        .reply_to = call1.id,
    }, 10_200);
    try s.check_mail();

    // Step 2 must send a fresh call mail and suspend for its own reply.
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(run_module.WaitKind.reply, s.actor.get(wf_idx).wait_kind);
    try testing.expectEqual(@as(i64, 2), try count_calls_from(rig.t.db, owner));

    var call2 = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call2.deinit(gpa);
    try testing.expect(call2.id != call1.id);

    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "session:s1",
        .recipient = owner,
        .text = "second",
        .reply_to = call2.id,
    }, 10_400);
    try s.check_mail();

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("first:second", s.actor.get(wf_idx).result);

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 2), steps.len);
    const id1 = try std.fmt.allocPrint(arena.allocator(), "{d}", .{call1.id});
    const id2 = try std.fmt.allocPrint(arena.allocator(), "{d}", .{call2.id});
    try testing.expectEqualStrings(id1, steps[0].child);
    try testing.expectEqualStrings(id2, steps[1].child);
}

test "workflow decide: crash before journal_child recovers call via find_call" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const State = struct {
        send_calls: u32 = 0,
        find_calls: u32 = 0,
        lookup_calls: u32 = 0,
        recovered_id: ?i64 = null,
        reply_text: ?[]const u8 = null,

        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
        fn send_decide(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.send_calls += 1;
            // Simulate a crash after the call mail is sent but before journal_child runs.
            return error.Failed;
        }
        fn find_call(
            raw: *anyopaque,
            text: []const u8,
        ) runtime.CallbackError!?i64 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.find_calls += 1;
            if (!std.mem.eql(u8, text, "Continue?")) return null;
            return self.recovered_id;
        }
        fn lookup_reply(
            raw: *anyopaque,
            arena: std.mem.Allocator,
            call_id: i64,
        ) runtime.CallbackError!?[]const u8 {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.lookup_calls += 1;
            if (self.recovered_id == null or call_id != self.recovered_id.?) return null;
            if (self.reply_text) |txt| return try arena.dupe(u8, txt);
            return null;
        }
    };

    const code =
        \\local ans = decide{ question = "Continue?" }
        \\return tostring(ans)
    ;

    // Subcase 1: reply already arrived before replay.
    {
        const owner = "yw_decide_recover_replied";
        var st: State = .{ .recovered_id = 77, .reply_text = "approved" };
        const cbs: runtime.Callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
            .send_decide = State.send_decide,
            .find_call = State.find_call,
            .lookup_reply = State.lookup_reply,
        };
        var r1 = try runtime.replay(gpa, .{
            .db = rig.t.db,
            .owner = owner,
            .code = code,
            .now_ms = 6_000,
            .callbacks = cbs,
        });
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), st.send_calls);
        try testing.expectEqual(@as(u32, 0), st.find_calls);
        switch (r1) {
            .failed => {},
            else => return error.TestUnexpectedResult,
        }

        var r2 = try runtime.replay(gpa, .{
            .db = rig.t.db,
            .owner = owner,
            .code = code,
            .now_ms = 6_100,
            .callbacks = cbs,
        });
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), st.send_calls);
        try testing.expectEqual(@as(u32, 1), st.find_calls);
        try testing.expectEqual(@as(u32, 1), st.lookup_calls);
        switch (r2) {
            .done => |out| try testing.expectEqualStrings("approved", out),
            else => return error.TestUnexpectedResult,
        }

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
        try testing.expectEqual(@as(usize, 1), steps.len);
        try testing.expectEqual(journal.State.done, steps[0].state);
        try testing.expectEqualStrings("77", steps[0].child);
    }

    // Subcase 2: reply has not yet arrived; replay binds child and suspends cleanly.
    {
        const owner = "yw_decide_recover_pending";
        var st: State = .{ .recovered_id = 88, .reply_text = null };
        const cbs: runtime.Callbacks = .{
            .ctx = &st,
            .start_child = State.start_child,
            .lookup_child = State.lookup_child,
            .list_children = State.list_children,
            .read_mail = State.read_mail,
            .send_decide = State.send_decide,
            .find_call = State.find_call,
            .lookup_reply = State.lookup_reply,
        };
        var r1 = try runtime.replay(gpa, .{
            .db = rig.t.db,
            .owner = owner,
            .code = code,
            .now_ms = 7_000,
            .callbacks = cbs,
        });
        defer r1.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), st.send_calls);
        try testing.expectEqual(@as(u32, 0), st.find_calls);
        switch (r1) {
            .failed => {},
            else => return error.TestUnexpectedResult,
        }

        var r2 = try runtime.replay(gpa, .{
            .db = rig.t.db,
            .owner = owner,
            .code = code,
            .now_ms = 7_100,
            .callbacks = cbs,
        });
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), st.send_calls);
        try testing.expectEqual(@as(u32, 1), st.find_calls);
        try testing.expectEqual(@as(u32, 1), st.lookup_calls);
        switch (r2) {
            .wait => |w| {
                try testing.expectEqual(run_module.WaitKind.reply, w.kind);
                try testing.expectEqualStrings("88", w.arg);
            },
            else => return error.TestUnexpectedResult,
        }

        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
        try testing.expectEqual(@as(usize, 1), steps.len);
        try testing.expectEqual(journal.State.running, steps[0].state);
        try testing.expectEqualStrings("88", steps[0].child);
    }
}

test "workflow decide: find_call excludes mail bound to an earlier step" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_decide_excl_1";
    const wf = try make_workflow(
        owner,
        "session:s1",
        "decide-excl",
        \\local a = decide{question="Continue?"}
        \\local b = decide{question="Continue?"}
        \\if type(b) == "table" and b.cause then return a .. ":" .. b.cause end
        \\return a .. ":" .. tostring(b)
        ,
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);

    var call1 = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call1.deinit(gpa);

    _ = try subagents_db.mail_send(rig.t.db, .{
        .event_kind = .reply,
        .sender = "session:s1",
        .recipient = owner,
        .text = "yes",
        .reply_to = call1.id,
    }, 10_200);
    try s.check_mail();

    // Step 2 sent call2; remove call2 and clear step 2's child so only step 1's mail remains
    // while step 2 still has side_effect = mail_sent and child = "".
    var call2 = (try latest_call_from(rig.t.db, gpa, owner)).?;
    defer call2.deinit(gpa);
    try testing.expect(call2.id != call1.id);

    {
        var del = try rig.t.db.prepare("DELETE FROM mail WHERE id = ?1");
        defer del.finalize();
        try del.bind_int(1, call2.id);
        _ = try del.step();
    }
    {
        var upd = try rig.t.db.prepare(
            "UPDATE workflow_step SET child = '' WHERE run = ?1 AND n = 2",
        );
        defer upd.finalize();
        try upd.bind_text(1, owner);
        _ = try upd.step();
    }

    // Trigger replay via the scheduler; Ctx.find_call must exclude call1 and step 2 must fail
    // with failed_after_side_effect rather than binding step 1's mail ID.
    s.actor.get(wf_idx).state = .failed;
    try s.send(.{ .@"resume" = .{ .run = wf_idx, .text = "replay" } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    try testing.expectEqualStrings("yes:failed_after_side_effect", s.actor.get(wf_idx).result);
    try testing.expectEqual(@as(i64, 1), try count_calls_from(rig.t.db, owner));

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const steps = try journal.journal_load(rig.t.db, arena.allocator(), owner);
    try testing.expectEqual(@as(usize, 2), steps.len);
    const id1 = try std.fmt.allocPrint(arena.allocator(), "{d}", .{call1.id});
    try testing.expectEqualStrings(id1, steps[0].child);
    try testing.expectEqualStrings("", steps[1].child);
    try testing.expectEqual(journal.State.failed, steps[1].state);
    try testing.expectEqual(journal.Cause.failed_after_side_effect, steps[1].cause);
}

test "workflow subagent verb aliases: all TaskKind verbs set spec.kind, args_json and replay" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const owner = "yw_verb_aliases_1";
    const code =
        \\local shared = { task = "review slice", of = "yw_parent_a" }
        \\local r1 = subagent.code{task="t_code"}
        \\local r2 = subagent.fix{task="t_fix"}
        \\local r3 = subagent.investigate{task="t_investigate"}
        \\local r4 = subagent.design{task="t_design"}
        \\local r5 = subagent.docs{task="t_docs"}
        \\local r6 = subagent.review(shared)
        \\assert(shared.kind == nil, "caller table must not be mutated")
        \\local r7 = subagent.eval{task="t_eval", of=r1.run}
        \\local r8 = subagent.integrate{task="t_integrate"}
        \\local r9 = subagent.summarize{task="t_summarize", kind="summarize"}
        \\return r1.run .. "," .. r6.run .. "," .. r9.run
    ;

    const Recorded = struct {
        kind: run_module.TaskKind,
        args_json: []u8,
        id: []u8,
    };
    const State = struct {
        gpa: std.mem.Allocator,
        calls: std.ArrayList(Recorded) = .empty,

        fn deinit(self: *@This()) void {
            for (self.calls.items) |c| {
                self.gpa.free(c.args_json);
                self.gpa.free(c.id);
            }
            self.calls.deinit(self.gpa);
        }

        fn start_child(
            ctx: *anyopaque,
            arena: std.mem.Allocator,
            spec: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            const st: *@This() = @ptrCast(@alignCast(ctx));
            try st.calls.append(st.gpa, .{
                .kind = spec.kind,
                .args_json = try st.gpa.dupe(u8, spec.args_json),
                .id = try st.gpa.dupe(u8, spec.id),
            });
            return .{ .ok = try arena.dupe(u8, spec.id) };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
    };

    var st: State = .{ .gpa = gpa };
    defer st.deinit();

    const cbs: runtime.Callbacks = .{
        .ctx = &st,
        .start_child = State.start_child,
        .lookup_child = State.lookup_child,
        .list_children = State.list_children,
        .read_mail = State.read_mail,
    };

    // First run executes all 9 subagent.<verb> calls and journals each step.
    var r1 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 20_000,
        .callbacks = cbs,
    });
    defer r1.deinit(gpa);

    const expected_kinds = [_]run_module.TaskKind{
        .code,
        .fix,
        .investigate,
        .design,
        .docs,
        .review,
        .eval,
        .integrate,
        .summarize,
    };
    try testing.expectEqual(expected_kinds.len, st.calls.items.len);

    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const pa = parse_arena.allocator();

    for (expected_kinds, st.calls.items) |want_kind, rec| {
        try testing.expectEqual(want_kind, rec.kind);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, pa, rec.args_json, .{});
        try testing.expect(parsed == .object);
        const kind_field = parsed.object.get("kind") orelse return error.TestExpectedEqual;
        try testing.expect(kind_field == .string);
        try testing.expectEqualStrings(@tagName(want_kind), kind_field.string);
    }

    // Verify `of` was preserved alongside injected `kind` on subagent.review.
    const review_json = try std.json.parseFromSliceLeaky(
        std.json.Value,
        pa,
        st.calls.items[5].args_json,
        .{},
    );
    try testing.expectEqualStrings("yw_parent_a", review_json.object.get("of").?.string);
    try testing.expectEqualStrings("review", review_json.object.get("kind").?.string);

    const first_text = switch (r1) {
        .done => |t| t,
        else => return error.TestUnexpectedResult,
    };

    // Second replay must be deterministic: 0 new start_child calls and identical return value.
    const calls_before = st.calls.items.len;
    var r2 = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = owner,
        .code = code,
        .now_ms = 20_100,
        .callbacks = cbs,
    });
    defer r2.deinit(gpa);
    try testing.expectEqual(calls_before, st.calls.items.len);
    switch (r2) {
        .done => |t| try testing.expectEqualStrings(first_text, t),
        else => return error.TestUnexpectedResult,
    }
}

test "workflow subagent verb aliases: conflicting kind is rejected" {
    var rig = try Rig.init();
    defer rig.deinit();
    const gpa = testing.allocator;

    const Noop = struct {
        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return error.Failed;
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
    };
    var dummy: u8 = 0;
    const cbs: runtime.Callbacks = .{
        .ctx = &dummy,
        .start_child = Noop.start_child,
        .lookup_child = Noop.lookup_child,
        .list_children = Noop.list_children,
        .read_mail = Noop.read_mail,
    };

    var res_str = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_verb_conflict_1",
        .code = "return subagent.review{task=\"check\", kind=\"code\"}",
        .now_ms = 21_000,
        .callbacks = cbs,
    });
    defer res_str.deinit(gpa);
    switch (res_str) {
        .failed => |msg| {
            try testing.expect(std.mem.find(u8, msg, "subagent.review") != null);
            try testing.expect(std.mem.find(u8, msg, "conflicting kind") != null);
        },
        else => return error.TestUnexpectedResult,
    }

    var res_num = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_verb_conflict_2",
        .code = "return subagent.code{task=\"impl\", kind=123}",
        .now_ms = 21_001,
        .callbacks = cbs,
    });
    defer res_num.deinit(gpa);
    switch (res_num) {
        .failed => |msg| {
            try testing.expect(std.mem.find(u8, msg, "subagent.code") != null);
            try testing.expect(std.mem.find(u8, msg, "conflicting kind") != null);
        },
        else => return error.TestUnexpectedResult,
    }
}

fn load_starter_workflow(
    gpa: std.mem.Allocator,
    name: []const u8,
) !project_workflows.LoadedWorkflow {
    for ([_][]const u8{ ".", ".." }) |root| {
        var res = try project_workflows.load_project_workflow(gpa, testing.io, root, name);
        switch (res) {
            .ok => |wf| return wf,
            .not_found => continue,
            .refused => {
                res.deinit(gpa);
                return error.TestUnexpectedResult;
            },
        }
    }
    return error.FileNotFound;
}

test "workflow starter blueprints: code_review runs code, review, rework, and re-review" {
    const gpa = testing.allocator;
    var loaded = try load_starter_workflow(gpa, "code_review");
    defer loaded.deinit(gpa);

    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    var wf = try make_workflow("yw_0000000000000601", "sup:s1", "bp-code-review", loaded.code);
    try wf.set(gpa, "cwd", EXAMPLE_PROJECT);
    try wf.set(gpa, "workflow_args", "{\"task\":\"add widget\",\"max_rounds\":2}");
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    // A code or fix child gets its own worktree: it spawns when the worktree is ready.
    _ = try prepare_child_at(&s, "yw_0000000000000601", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // 1. Initial code child spawns as .subagent/.code with empty `of`.
    const code_id = rig.runners.spawned.items[0];
    const code_idx = s.actor.find(code_id).?;
    const code_run = s.actor.get(code_idx);
    try testing.expectEqual(run_module.Role.subagent, code_run.role);
    try testing.expectEqual(run_module.TaskKind.code, code_run.kind);
    try testing.expectEqualStrings("", code_run.of);

    try s.send(.{ .report = .{ .run = code_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = code_idx, .end = .{ .done = "widget v1" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    // 2. Review round 1 spawns as .reviewer/.review targeting the code run.
    const rev1_id = rig.runners.spawned.items[1];
    const rev1_idx = s.actor.find(rev1_id).?;
    const rev1_run = s.actor.get(rev1_idx);
    try testing.expectEqual(run_module.Role.reviewer, rev1_run.role);
    try testing.expectEqual(run_module.TaskKind.review, rev1_run.kind);
    try testing.expectEqualStrings(code_id, rev1_run.of);

    _ = try branch_ledger.record_review(
        rig.t.db,
        code_id,
        rev1_id,
        .changes,
        "add edge test",
        10_100,
    );
    try s.send(.{ .report = .{ .run = rev1_idx, .status = .issues } });
    try s.send(.{ .turn_ended = .{ .run = rev1_idx, .end = .{ .done = "add edge test" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    _ = try prepare_child_at(&s, "yw_0000000000000601", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 3), rig.runners.spawned.items.len);

    // 3. Rework spawns as .subagent/.code (NOT .reviewer), with empty `of` and prior ID in task.
    const rework_id = rig.runners.spawned.items[2];
    const rework_idx = s.actor.find(rework_id).?;
    const rework_run = s.actor.get(rework_idx);
    try testing.expectEqual(run_module.Role.subagent, rework_run.role);
    try testing.expectEqual(run_module.TaskKind.code, rework_run.kind);
    try testing.expectEqualStrings("", rework_run.of);
    try testing.expect(std.mem.find(u8, rework_run.task, code_id) != null);
    try testing.expect(std.mem.find(u8, rework_run.task, "add edge test") != null);

    try s.send(.{ .report = .{ .run = rework_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rework_idx, .end = .{ .done = "widget v2" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 4), rig.runners.spawned.items.len);

    // 4. Review round 2 spawns as .reviewer/.review targeting the rework run and approves.
    const rev2_id = rig.runners.spawned.items[3];
    const rev2_idx = s.actor.find(rev2_id).?;
    const rev2_run = s.actor.get(rev2_idx);
    try testing.expectEqual(run_module.Role.reviewer, rev2_run.role);
    try testing.expectEqual(run_module.TaskKind.review, rev2_run.kind);
    try testing.expectEqualStrings(rework_id, rev2_run.of);

    _ = try branch_ledger.record_review(
        rig.t.db,
        rework_id,
        rev2_id,
        .approve,
        "looks good",
        10_200,
    );
    try s.send(.{ .report = .{ .run = rev2_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev2_idx, .end = .{ .done = "looks good" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);

    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        parse_arena.allocator(),
        s.actor.get(wf_idx).result,
        .{},
    );
    try testing.expect(parsed == .object);
    try testing.expect(parsed.object.get("ok").?.bool);
    try testing.expectEqual(@as(i64, 2), parsed.object.get("rounds").?.integer);
    try testing.expectEqualStrings(rework_id, parsed.object.get("code_run").?.string);
    try testing.expectEqualStrings(rev2_id, parsed.object.get("review_run").?.string);
}

test "workflow starter blueprints: fanout_impl runs parallel slices and fan-in review" {
    const gpa = testing.allocator;
    var loaded = try load_starter_workflow(gpa, "fanout_impl");
    defer loaded.deinit(gpa);

    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    var wf = try make_workflow("yw_0000000000000602", "sup:s1", "bp-fanout-impl", loaded.code);
    try wf.set(gpa, "cwd", EXAMPLE_PROJECT);
    try wf.set(
        gpa,
        "workflow_args",
        "{\"slices\":[{\"name\":\"api\",\"task\":\"build api\"}," ++
            "{\"name\":\"ui\",\"task\":\"build ui\"}],\"review_task\":\"check integration\"}",
    );
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    // A code or fix child gets its own worktree: it spawns when the worktree is ready.
    _ = try prepare_child_at(&s, "yw_0000000000000602", EXAMPLE_WORKTREE);
    _ = try prepare_child_at(&s, "yw_0000000000000602", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    // 1. Both parallel slices spawn as .subagent/.code with empty `of`.
    const s0_id = rig.runners.spawned.items[0];
    const s1_id = rig.runners.spawned.items[1];
    const s0_idx = s.actor.find(s0_id).?;
    const s1_idx = s.actor.find(s1_id).?;
    const s0_run = s.actor.get(s0_idx);
    const s1_run = s.actor.get(s1_idx);
    try testing.expectEqual(run_module.Role.subagent, s0_run.role);
    try testing.expectEqual(run_module.TaskKind.code, s0_run.kind);
    try testing.expectEqualStrings("", s0_run.of);
    try testing.expectEqual(run_module.Role.subagent, s1_run.role);
    try testing.expectEqual(run_module.TaskKind.code, s1_run.kind);
    try testing.expectEqualStrings("", s1_run.of);

    try s.send(.{ .report = .{ .run = s0_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = s0_idx, .end = .{ .done = "api ready" } } });
    try s.send(.{ .report = .{ .run = s1_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = s1_idx, .end = .{ .done = "ui ready" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(usize, 3), rig.runners.spawned.items.len);

    // 2. Fan-in review spawns as .reviewer/.review referencing both slice IDs.
    const rev_id = rig.runners.spawned.items[2];
    const rev_idx = s.actor.find(rev_id).?;
    const rev_run = s.actor.get(rev_idx);
    try testing.expectEqual(run_module.Role.reviewer, rev_run.role);
    try testing.expectEqual(run_module.TaskKind.review, rev_run.kind);
    try testing.expectEqualStrings(s0_id, rev_run.of);
    try testing.expect(std.mem.find(u8, rev_run.task, s0_id) != null);
    try testing.expect(std.mem.find(u8, rev_run.task, s1_id) != null);

    _ = try branch_ledger.record_review(
        rig.t.db,
        s0_id,
        rev_id,
        .approve,
        "all slices clean",
        10_300,
    );
    try s.send(.{ .report = .{ .run = rev_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev_idx, .end = .{ .done = "all slices clean" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);

    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        parse_arena.allocator(),
        s.actor.get(wf_idx).result,
        .{},
    );
    try testing.expect(parsed == .object);
    try testing.expect(parsed.object.get("ok").?.bool);
    try testing.expectEqualStrings("approve", parsed.object.get("verdict").?.string);
    try testing.expectEqualStrings(rev_id, parsed.object.get("review_run").?.string);
    const slices = parsed.object.get("slices").?.array;
    try testing.expectEqual(@as(usize, 2), slices.items.len);
    try testing.expectEqualStrings(s0_id, slices.items[0].string);
    try testing.expectEqualStrings(s1_id, slices.items[1].string);
}

fn make_native_workflow(
    id: []const u8,
    parent: []const u8,
    name: []const u8,
    wf: run_module.NativeWorkflow,
    args_json: []const u8,
) !Run {
    const gpa = testing.allocator;
    var r: Run = .{
        .role = .workflow,
        .worktree = false,
        .native_workflow = wf,
    };
    errdefer r.deinit(gpa);
    try r.set(gpa, "id", id);
    try r.set(gpa, "parent", parent);
    try r.set(gpa, "task", "workflow");
    try r.set(gpa, "workflow_name", name);
    try r.set(gpa, "workflow_args", args_json);
    return r;
}

const NativeTestHooks = struct {
    branch: []const u8 = "feat/native-test",
    dirty: bool = false,
    check_ok: bool = true,
    fast_checks_ok: bool = true,
    merge_called: u32 = 0,
    fast_checks_called: u32 = 0,

    fn hooks(self: *NativeTestHooks) Scheduler.NativeHooks {
        return .{
            .ctx = self,
            .inspect_tree = on_inspect_tree,
            .run_check = on_run_check,
            .check_red_green = on_check_red_green,
            .classify_risk = on_classify_risk,
            .merge_tips = on_merge_tips,
            .run_fast_checks = on_run_fast_checks,
        };
    }

    fn on_inspect_tree(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.TreeState {
        const self: *NativeTestHooks = @ptrCast(@alignCast(raw));
        return .{ .branch = self.branch, .dirty = self.dirty };
    }

    fn on_run_check(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *NativeTestHooks = @ptrCast(@alignCast(raw));
        return if (self.check_ok) .passed else .{ .failed = .{ .exit_code = 1, .output = "fail" } };
    }

    fn on_check_red_green(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RedGreenProof {
        return .{ .not_checked_reason = "pure unit verification" };
    }

    fn on_classify_risk(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: native.CheckTarget,
    ) runtime.CallbackError!native.RiskClassification {
        return .{};
    }

    fn on_merge_tips(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: native.MergeRequest,
    ) runtime.CallbackError!native.MergeResult {
        const self: *NativeTestHooks = @ptrCast(@alignCast(raw));
        self.merge_called += 1;
        return .{ .merged = .{ .candidate = "cafebabe", .base = "deadbeef" } };
    }

    fn on_run_fast_checks(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: native.CandidateTarget,
    ) runtime.CallbackError!native.CheckResult {
        const self: *NativeTestHooks = @ptrCast(@alignCast(raw));
        self.fast_checks_called += 1;
        return if (self.fast_checks_ok)
            .passed
        else
            .{ .failed = .{ .exit_code = 1, .output = "fast check failed" } };
    }
};

fn scheduler_with_hooks(rig: *Rig, slots_max: u32, hooks: *NativeTestHooks) Scheduler {
    return .init(testing.allocator, rig.t.db, rig.fake_clock.clock(), .{
        .config = .{ .slots_max = slots_max, .session_slots_max = slots_max },
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .native_hooks = hooks.hooks(),
    });
}

fn prepare_child_of(s: *Scheduler, parent_id: []const u8) !u32 {
    for (s.actor.entries.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.run.parent, parent_id) and
            entry.run.worktree and entry.run.wt_path.len == 0)
        {
            const idx: u32 = @intCast(i);
            try s.send(.{ .prepared = .{
                .run = idx,
                .outcome = .{ .ready = .{
                    .path = "/wt/native",
                    .branch = "feat/native-test",
                    .base = "main",
                    .notice = "",
                } },
            } });
            return idx;
        }
    }
    return error.TestUnexpectedResult;
}

/// Ends the reviewer of the lane `lane_idx` with an `approve` of the work run `work_idx`. A
/// lane always starts an independent reviewer after its checks, and waits for the verdict.
fn approve_lane_review(s: *Scheduler, rig: *Rig, lane_idx: u32, work_idx: u32) !void {
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(lane_idx).state);
    const spawned = rig.runners.spawned.items;
    if (spawned.len == 0) return error.TestUnexpectedResult;
    const review_id = spawned[spawned.len - 1];
    const review_idx = s.actor.find(review_id) orelse return error.TestUnexpectedResult;
    try testing.expect(review_idx != work_idx);
    try testing.expectEqualStrings(s.actor.get(lane_idx).id, s.actor.get(review_idx).parent);
    try testing.expectEqual(run_module.TaskKind.review, s.actor.get(review_idx).kind);
    _ = try branch_ledger.record_review(
        rig.t.db,
        s.actor.get(work_idx).id,
        review_id,
        .approve,
        "approved",
        10_500,
    );
    try s.send(.{ .report = .{ .run = review_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = review_idx, .end = .{ .done = "approved" } } });
}

test "native workflow scheduler: Run JSON round-trip and legacy null default" {
    const gpa = testing.allocator;
    var r = try make_native_workflow("yw_nw000000000001", "sup:s1", "lane-run", .lane, "{}");
    defer r.deinit(gpa);
    const encoded = try r.encode(gpa);
    defer gpa.free(encoded);
    try testing.expect(std.mem.find(u8, encoded, "\"native_workflow\":\"lane\"") != null);
    var back = try Run.decode(gpa, encoded);
    defer back.deinit(gpa);
    try testing.expectEqual(@as(?run_module.NativeWorkflow, .lane), back.native_workflow);

    // Legacy JSON row omitting `native_workflow` decodes cleanly as `null`.
    var legacy = try Run.decode(gpa, "{\"id\":\"yw_old00000000001\",\"role\":\"workflow\"}");
    defer legacy.deinit(gpa);
    try testing.expectEqual(@as(?run_module.NativeWorkflow, null), legacy.native_workflow);
}

test "native workflow scheduler: plain, lane, patch refusal, and dry_run safety" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{};
    var s = scheduler_with_hooks(&rig, 4, &hooks);
    defer s.deinit();

    // 1. plain: start -> suspend -> child pass -> replay -> done with Outcome.passed.
    const plain_wf = try make_native_workflow(
        "yw_nw000000000010",
        "sup:s1",
        "nw-plain",
        .plain,
        "{\"task\":\"implement plain helper\",\"kind\":\"code\"}",
    );
    const plain_idx = try s.start(plain_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(plain_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // dry_run_workflow on empty code is safe; patch_workflow refuses native workflow runs.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(
        @as(?[]const u8, null),
        try s.dry_run_workflow(arena, "yw_nw000000000010", "", "{}", .subagents),
    );
    const patch_res = try s.patch_workflow(arena, plain_idx, "return 'patched'");
    switch (patch_res) {
        .refused => |why| try testing.expect(std.mem.find(u8, why, "native") != null),
        else => return error.TestUnexpectedResult,
    }

    const p_child_id = rig.runners.spawned.items[0];
    const p_child_idx = s.actor.find(p_child_id).?;
    try s.send(.{ .report = .{ .run = p_child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = p_child_idx, .end = .{ .done = "plain ok" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(plain_idx).state);
    var p_out = try native.Outcome.decode_json(gpa, s.actor.get(plain_idx).result);
    defer p_out.deinit(gpa);
    switch (p_out) {
        .passed => |summary| try testing.expectEqualStrings("plain ok", summary),
        else => return error.TestUnexpectedResult,
    }

    // 2. lane: start -> child pass -> tree/check/prove/classify -> review approves -> done.
    const lane_wf = try make_native_workflow(
        "yw_nw000000000011",
        "sup:s1",
        "nw-lane",
        .lane,
        "{\"task\":\"implement lane feature\",\"kind\":\"code\",\"effort\":\"medium\"}",
    );
    const lane_idx = try s.start(lane_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(lane_idx).state);
    const l_child_idx = try prepare_child_of(&s, "yw_nw000000000011");
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try s.actor.get(l_child_idx).set(gpa, "wt_branch", "feat/native-test");
    try s.actor.get(l_child_idx).set(gpa, "wt_tip", "abc12345");
    try s.send(.{ .report = .{ .run = l_child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = l_child_idx, .end = .{ .done = "lane ok" } } });
    // A lane always runs an independent reviewer: the lane is done when it approves.
    try approve_lane_review(&s, &rig, lane_idx, l_child_idx);
    try testing.expectEqual(run_module.State.done, s.actor.get(lane_idx).state);
    var l_out = try native.Outcome.decode_json(gpa, s.actor.get(lane_idx).result);
    defer l_out.deinit(gpa);
    switch (l_out) {
        .passed => {},
        else => return error.TestUnexpectedResult,
    }
}

test "native workflow scheduler: review, review_panel, finding, finding_fan, design, docs" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{};
    var s = scheduler_with_hooks(&rig, 8, &hooks);
    defer s.deinit();

    // 1. review
    const rev_wf = try make_native_workflow(
        "yw_nw000000000020",
        "sup:s1",
        "nw-review",
        .review,
        "{\"task\":\"review diff\",\"kind\":\"review\",\"review_tip\":\"abc123\"}",
    );
    const rev_idx = try s.start(rev_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(rev_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    const rev_c_id = rig.runners.spawned.items[0];
    const rev_c_idx = s.actor.find(rev_c_id).?;
    _ = try branch_ledger.record_review(rig.t.db, "yw_target", rev_c_id, .approve, "ok", 10_100);
    try s.send(.{ .report = .{ .run = rev_c_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev_c_idx, .end = .{ .done = "approved" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(rev_idx).state);
    var rev_out = try native.Outcome.decode_json(gpa, s.actor.get(rev_idx).result);
    defer rev_out.deinit(gpa);
    switch (rev_out) {
        .reviewed => |r| try testing.expectEqual(branch_ledger.Verdict.approve, r.verdict),
        else => return error.TestUnexpectedResult,
    }

    // 2. review_panel (2 scopes)
    const panel_wf = try make_native_workflow(
        "yw_nw000000000021",
        "sup:s1",
        "nw-panel",
        .review_panel,
        "{\"task\":\"panel review\",\"kind\":\"review\",\"review_tip\":\"abc123\"," ++
            "\"review_scopes\":[\"policy\",\"tests\"]}",
    );
    const panel_idx = try s.start(panel_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(panel_idx).state);
    try testing.expectEqual(@as(usize, 3), rig.runners.spawned.items.len);
    for (rig.runners.spawned.items[1..3]) |cid| {
        const cidx = s.actor.find(cid).?;
        _ = try branch_ledger.record_review(rig.t.db, "yw_target", cid, .approve, "ok", 10_200);
        try s.send(.{ .report = .{ .run = cidx, .status = .pass } });
        try s.send(.{ .turn_ended = .{ .run = cidx, .end = .{ .done = "ok" } } });
    }
    try testing.expectEqual(run_module.State.done, s.actor.get(panel_idx).state);
    var panel_out = try native.Outcome.decode_json(gpa, s.actor.get(panel_idx).result);
    defer panel_out.deinit(gpa);
    switch (panel_out) {
        .reviewed => |r| try testing.expectEqual(branch_ledger.Verdict.approve, r.verdict),
        else => return error.TestUnexpectedResult,
    }

    // 3. finding
    const find_wf = try make_native_workflow(
        "yw_nw000000000022",
        "sup:s1",
        "nw-finding",
        .finding,
        "{\"task\":\"investigate latency\",\"kind\":\"investigate\"}",
    );
    const find_idx = try s.start(find_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(find_idx).state);
    const find_c_idx = s.actor.find(rig.runners.spawned.items[3]).?;
    try s.send(.{ .report = .{ .run = find_c_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = find_c_idx, .end = .{ .done = "root cause found" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(find_idx).state);

    // 4. finding_fan (2 sub_questions -> synthesis)
    const fan_wf = try make_native_workflow(
        "yw_nw000000000023",
        "sup:s1",
        "nw-finding-fan",
        .finding_fan,
        "{\"task\":\"investigate both\",\"kind\":\"investigate\"," ++
            "\"sub_questions\":[\"check cpu\",\"check io\"]}",
    );
    const fan_idx = try s.start(fan_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(fan_idx).state);
    try testing.expectEqual(@as(usize, 6), rig.runners.spawned.items.len);
    for (rig.runners.spawned.items[4..6]) |cid| {
        const cidx = s.actor.find(cid).?;
        try s.send(.{ .report = .{ .run = cidx, .status = .pass } });
        try s.send(.{ .turn_ended = .{ .run = cidx, .end = .{ .done = "answer" } } });
    }
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(fan_idx).state);
    try testing.expectEqual(@as(usize, 7), rig.runners.spawned.items.len);
    const synth_idx = s.actor.find(rig.runners.spawned.items[6]).?;
    try s.send(.{ .report = .{ .run = synth_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = synth_idx, .end = .{ .done = "synthesized" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(fan_idx).state);

    // 5. design
    const des_wf = try make_native_workflow(
        "yw_nw000000000024",
        "sup:s1",
        "nw-design",
        .design,
        "{\"task\":\"design schema\",\"kind\":\"design\"}",
    );
    const des_idx = try s.start(des_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(des_idx).state);
    const des_c_idx = try prepare_child_of(&s, "yw_nw000000000024");
    try s.send(.{ .report = .{ .run = des_c_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = des_c_idx, .end = .{ .done = "design ready" } } });
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(des_idx).state);
    const des_rev_id = rig.runners.spawned.items[rig.runners.spawned.items.len - 1];
    const des_rev_idx = s.actor.find(des_rev_id).?;
    _ = try branch_ledger.record_review(
        rig.t.db,
        s.actor.get(des_c_idx).id,
        des_rev_id,
        .approve,
        "design approved",
        10_400,
    );
    try s.send(.{ .report = .{ .run = des_rev_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = des_rev_idx, .end = .{ .done = "design approved" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(des_idx).state);

    // 6. docs
    const docs_wf = try make_native_workflow(
        "yw_nw000000000025",
        "sup:s1",
        "nw-docs",
        .docs,
        "{\"task\":\"update docs\",\"kind\":\"docs\"}",
    );
    const docs_idx = try s.start(docs_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(docs_idx).state);
    const docs_c_idx = try prepare_child_of(&s, "yw_nw000000000025");
    try s.send(.{ .report = .{ .run = docs_c_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = docs_c_idx, .end = .{ .done = "docs updated" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(docs_idx).state);
}

test "native workflow scheduler: integrate and lane_merge stop at ready without delegation" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{};
    var s = scheduler_with_hooks(&rig, 4, &hooks);
    defer s.deinit();

    // 1. integrate without publish_delegated runs merge + fast checks and stops at passed/ready.
    const int_wf = try make_native_workflow(
        "yw_nw000000000030",
        "sup:s1",
        "nw-integrate",
        .integrate,
        "{\"task\":\"integrate tips\",\"kind\":\"integrate\"," ++
            "\"merge_tips\":[{\"branch\":\"feat/a\",\"head\":\"1111aaaa\"}]," ++
            "\"publish_delegated\":false}",
    );
    const int_idx = try s.start(int_wf);
    try testing.expectEqual(run_module.State.done, s.actor.get(int_idx).state);
    try testing.expectEqual(@as(u32, 1), hooks.merge_called);
    try testing.expectEqual(@as(u32, 1), hooks.fast_checks_called);
    var int_out = try native.Outcome.decode_json(gpa, s.actor.get(int_idx).result);
    defer int_out.deinit(gpa);
    switch (int_out) {
        .passed => {},
        else => return error.TestUnexpectedResult,
    }

    // 2. lane_merge without delegation runs lane work child -> checks -> stops at ready.
    const lm_wf = try make_native_workflow(
        "yw_nw000000000031",
        "sup:s1",
        "nw-lane-merge",
        .lane_merge,
        "{\"task\":\"lane and merge\",\"kind\":\"code\",\"publish_delegated\":false}",
    );
    const lm_idx = try s.start(lm_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(lm_idx).state);
    const lm_c_idx = try prepare_child_of(&s, "yw_nw000000000031");
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
    try s.actor.get(lm_c_idx).set(gpa, "wt_branch", "feat/native-test");
    try s.actor.get(lm_c_idx).set(gpa, "wt_tip", "2222bbbb");
    try s.send(.{ .report = .{ .run = lm_c_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = lm_c_idx, .end = .{ .done = "lane_merge ok" } } });
    // A lane always runs an independent reviewer: the lane is ready when it approves.
    try approve_lane_review(&s, &rig, lm_idx, lm_c_idx);
    try testing.expectEqual(run_module.State.done, s.actor.get(lm_idx).state);
    try testing.expectEqual(@as(u32, 1), hooks.merge_called);
    try testing.expectEqual(@as(u32, 1), hooks.fast_checks_called);
    var lm_out = try native.Outcome.decode_json(gpa, s.actor.get(lm_idx).result);
    defer lm_out.deinit(gpa);
    switch (lm_out) {
        .passed => {},
        else => return error.TestUnexpectedResult,
    }
}

test "native workflow scheduler: solo end-to-end" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{};
    var s = scheduler_with_hooks(&rig, 4, &hooks);
    defer s.deinit();

    const solo_wf = try make_native_workflow(
        "yw_nw000000000040",
        "sup:s1",
        "nw-solo",
        .solo,
        "{\"task\":\"solo quick fix\",\"kind\":\"code\"}",
    );
    const solo_idx = try s.start(solo_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(solo_idx).state);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    const child_idx = s.actor.find(rig.runners.spawned.items[0]).?;
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "solo fixed" } } });
    try testing.expectEqual(run_module.State.done, s.actor.get(solo_idx).state);
    var out = try native.Outcome.decode_json(gpa, s.actor.get(solo_idx).result);
    defer out.deinit(gpa);
    switch (out) {
        .passed => |summary| try testing.expect(std.mem.find(u8, summary, "solo fixed") != null),
        else => return error.TestUnexpectedResult,
    }
}

test "native workflow scheduler: resume_child rework path and refusal guards" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{ .check_ok = false };
    var s = scheduler_with_hooks(&rig, 4, &hooks);
    defer s.deinit();

    // 1. Happy rework path: check fails on turn 1 -> lane resumes SAME child -> turn 2 passes.
    const lane_wf = try make_native_workflow(
        "yw_nw000000000050",
        "sup:s1",
        "nw-rework",
        .lane,
        "{\"task\":\"fix with rework\",\"kind\":\"code\"}",
    );
    const lane_idx = try s.start(lane_wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(lane_idx).state);
    const child_idx = try prepare_child_of(&s, "yw_nw000000000050");
    const child_id = try gpa.dupe(u8, s.actor.get(child_idx).id);
    defer gpa.free(child_id);
    try s.actor.get(child_idx).set(gpa, "wt_branch", "feat/rework-test");
    try s.actor.get(child_idx).set(gpa, "wt_tip", "aaa11111");

    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "first attempt" } } });

    // Check failed -> workflow resumed the same child run instead of completing with stale .done.
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(lane_idx).state);
    try testing.expect(s.actor.get(child_idx).state.live());
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);
    try testing.expectEqualStrings(child_id, rig.runners.spawned.items[1]);
    try testing.expect(s.actor.get(child_idx).resume_text.len > 0);

    // Turn 2 succeeds and check now passes.
    hooks.check_ok = true;
    try s.send(.{ .report = .{ .run = child_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = child_idx, .end = .{ .done = "reworked ok" } } });
    // A lane always runs an independent reviewer: the lane is done when it approves.
    try approve_lane_review(&s, &rig, lane_idx, child_idx);
    try testing.expectEqual(run_module.State.done, s.actor.get(lane_idx).state);
    var ok_out = try native.Outcome.decode_json(gpa, s.actor.get(lane_idx).result);
    defer ok_out.deinit(gpa);
    switch (ok_out) {
        .passed => {},
        else => return error.TestUnexpectedResult,
    }

    // 2. Empty message refused directly without making child live.
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const empty_res = try s.resume_workflow_child(
        "yw_nw000000000050",
        arena_state.allocator(),
        .{ .id = child_id, .message = "", .step_key = "wf.rework.empty" },
    );
    switch (empty_res) {
        .refused => |why| try testing.expect(std.mem.find(u8, why, "non-empty") != null),
        .ok => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(run_module.State.done, s.actor.get(child_idx).state);

    // 3. Cleanup-held child: resume_child refuses with CLEANUP_BUSY and never holds a resume.
    var rig_held = try Rig.init();
    defer rig_held.deinit();
    var hooks_held: NativeTestHooks = .{ .check_ok = false };
    const Pool = @import("../loop/pool.zig");
    const noop_exec: prep_module.Executor = .{
        .context = &rig_held,
        .submit_fn = struct {
            fn f(_: *anyopaque, _: Pool.Job) error{ QueueFull, Stopping }!void {}
        }.f,
    };
    const cleanup_mod = @import("../subagent/cleanup.zig");
    var cleaner = try cleanup_mod.Cleaner.init(gpa, testing.io, noop_exec, "", 1000);
    defer cleaner.deinit();
    var s_held: Scheduler = .init(gpa, rig_held.t.db, rig_held.fake_clock.clock(), .{
        .config = .{ .slots_max = 4, .session_slots_max = 4 },
        .runners = rig_held.runners.runners(),
        .preparer = rig_held.preparer.preparer(),
        .cleaner = &cleaner,
        .native_hooks = hooks_held.hooks(),
    });
    defer s_held.deinit();

    const held_wf = try make_native_workflow(
        "yw_nw000000000051",
        "sup:s1",
        "nw-rework-held",
        .lane,
        "{\"task\":\"rework held\",\"kind\":\"code\"}",
    );
    const held_idx = try s_held.start(held_wf);
    const held_c_idx = try prepare_child_of(&s_held, "yw_nw000000000051");
    try s_held.actor.get(held_c_idx).set(gpa, "wt_branch", "feat/held-test");
    try s_held.actor.get(held_c_idx).set(gpa, "wt_tip", "bbb22222");
    cleaner.jobs[0].used = true;
    cleaner.jobs[0].index = held_c_idx;

    try s_held.send(.{ .report = .{ .run = held_c_idx, .status = .pass } });
    try s_held.send(.{ .turn_ended = .{ .run = held_c_idx, .end = .{ .done = "done1" } } });
    try testing.expect(!s_held.resume_waits(held_c_idx));
    try testing.expectEqual(run_module.State.done, s_held.actor.get(held_c_idx).state);
    try testing.expectEqual(run_module.State.done, s_held.actor.get(held_idx).state);
    var held_out = try native.Outcome.decode_json(gpa, s_held.actor.get(held_idx).result);
    defer held_out.deinit(gpa);
    switch (held_out) {
        .blocked => |b| try testing.expect(std.mem.find(u8, b.detail, "cleanup") != null),
        else => return error.TestUnexpectedResult,
    }

    // 4. Deleted child: resume_child refuses and lane blocks instead of treating stale .done as ok.
    var rig_del = try Rig.init();
    defer rig_del.deinit();
    var hooks_del: NativeTestHooks = .{ .check_ok = false };
    var s_del = scheduler_with_hooks(&rig_del, 4, &hooks_del);
    defer s_del.deinit();

    const del_wf = try make_native_workflow(
        "yw_nw000000000052",
        "sup:s1",
        "nw-rework-del",
        .lane,
        "{\"task\":\"rework deleted\",\"kind\":\"code\"}",
    );
    const del_idx = try s_del.start(del_wf);
    const del_c_idx = try prepare_child_of(&s_del, "yw_nw000000000052");
    try s_del.actor.get(del_c_idx).set(gpa, "wt_branch", "feat/del-test");
    try s_del.actor.get(del_c_idx).set(gpa, "wt_tip", "ccc33333");
    s_del.actor.get(del_c_idx).cleanup = .deleted;

    try s_del.send(.{ .report = .{ .run = del_c_idx, .status = .pass } });
    try s_del.send(.{ .turn_ended = .{ .run = del_c_idx, .end = .{ .done = "done1" } } });
    try testing.expectEqual(run_module.State.done, s_del.actor.get(del_c_idx).state);
    try testing.expectEqual(run_module.State.done, s_del.actor.get(del_idx).state);
    var del_out = try native.Outcome.decode_json(gpa, s_del.actor.get(del_idx).result);
    defer del_out.deinit(gpa);
    switch (del_out) {
        .blocked => |b| try testing.expect(std.mem.find(u8, b.detail, "deleted") != null),
        else => return error.TestUnexpectedResult,
    }
}

test "native workflow scheduler: cancel_child one_for_all and rest_for_one" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{};
    var s = scheduler_with_hooks(&rig, 8, &hooks);
    defer s.deinit();

    // 1. one_for_all (review_panel): member 1 failure cancels BOTH member 0 and member 2.
    const panel_wf = try make_native_workflow(
        "yw_nw000000000060",
        "sup:s1",
        "nw-cancel-all",
        .review_panel,
        "{\"task\":\"panel cancel\",\"kind\":\"review\",\"review_tip\":\"abc123\"," ++
            "\"review_scopes\":[\"policy\",\"tests\",\"behavior\"]}",
    );
    const panel_idx = try s.start(panel_wf);
    try testing.expectEqual(@as(usize, 3), rig.runners.spawned.items.len);
    const r0 = s.actor.find(rig.runners.spawned.items[0]).?;
    const r1 = s.actor.find(rig.runners.spawned.items[1]).?;
    const r2 = s.actor.find(rig.runners.spawned.items[2]).?;

    try s.send(.{ .turn_ended = .{
        .run = r1,
        .end = .{ .failed = .{ .cause = .other, .@"error" = "reviewer crashed" } },
    } });
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(r0).state);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(r2).state);
    try testing.expectEqual(run_module.State.done, s.actor.get(panel_idx).state);
    var panel_out = try native.Outcome.decode_json(gpa, s.actor.get(panel_idx).result);
    defer panel_out.deinit(gpa);
    switch (panel_out) {
        .blocked => {},
        else => return error.TestUnexpectedResult,
    }

    // 2. rest_for_one (finding_fan): member 1 failure cancels member 2, leaving member 0 live.
    const fan_wf = try make_native_workflow(
        "yw_nw000000000061",
        "sup:s1",
        "nw-cancel-rest",
        .finding_fan,
        "{\"task\":\"fan cancel\",\"kind\":\"investigate\"," ++
            "\"sub_questions\":[\"q0\",\"q1\",\"q2\"]}",
    );
    const fan_idx = try s.start(fan_wf);
    try testing.expectEqual(@as(usize, 6), rig.runners.spawned.items.len);
    const f0 = s.actor.find(rig.runners.spawned.items[3]).?;
    const f1 = s.actor.find(rig.runners.spawned.items[4]).?;
    const f2 = s.actor.find(rig.runners.spawned.items[5]).?;

    try s.send(.{ .turn_ended = .{
        .run = f1,
        .end = .{ .failed = .{ .cause = .other, .@"error" = "worker failed" } },
    } });
    try testing.expectEqual(run_module.State.running, s.actor.get(f0).state);
    try testing.expectEqual(run_module.State.cancelled, s.actor.get(f2).state);
    try testing.expectEqual(run_module.State.done, s.actor.get(fan_idx).state);
}

test "native workflow scheduler: send_steer delivers level 1 to child and level 2 to parent" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    var hooks: NativeTestHooks = .{};
    var s = scheduler_with_hooks(&rig, 4, &hooks);
    defer s.deinit();

    const lane_wf = try make_native_workflow(
        "yw_nw000000000070",
        "sup:s1",
        "nw-steer",
        .lane,
        "{\"task\":\"steer task\",\"kind\":\"code\"}",
    );
    const lane_idx = try s.start(lane_wf);
    const child_idx = try prepare_child_of(&s, "yw_nw000000000070");
    const child_id = try gpa.dupe(u8, s.actor.get(child_idx).id);
    defer gpa.free(child_id);

    // Level 1 drift -> steer mail delivered to the child run.
    try s.send(.{ .drift = .{
        .run = child_idx,
        .signal = .reread,
        .level = 1,
        .text = "repeating edit",
    } });
    try s.send(.{ .@"resume" = .{ .run = lane_idx, .text = "check drift 1" } });

    var stmt1 = try rig.t.db.prepare(
        "SELECT COUNT(*) FROM mail WHERE kind = 'steer' AND sender = ?1 AND recipient = ?2",
    );
    defer stmt1.finalize();
    try stmt1.bind_text(1, "yw_nw000000000070");
    try stmt1.bind_text(2, child_id);
    try testing.expect(try stmt1.step());
    try testing.expectEqual(@as(i64, 1), stmt1.column_int(0));

    // Level 2 drift -> focus steer mail delivered to the parent session.
    try s.send(.{ .drift = .{
        .run = child_idx,
        .signal = .reread,
        .level = 2,
        .text = "still looping",
    } });
    try s.send(.{ .@"resume" = .{ .run = lane_idx, .text = "check drift 2" } });

    var stmt2 = try rig.t.db.prepare(
        "SELECT text FROM mail WHERE kind = 'steer' AND sender = ?1 AND recipient = 'sup:s1'",
    );
    defer stmt2.finalize();
    try stmt2.bind_text(1, "yw_nw000000000070");
    try testing.expect(try stmt2.step());
    try testing.expect(std.mem.find(u8, stmt2.column_text(0), "[ymir focus]") != null);
}

test "native workflow scheduler: S4 fallback commit_wip guards and handoff propagation" {
    const gpa = testing.allocator;
    const io = testing.io;
    const two_routes = "\"route_table\":{\"exec\":[\"openai/gpt-5.4@medium\"," ++
        "\"anthropic/claude-opus-4-6@high\"]}";

    // 1. Non-worktree run (.plain): real commit_wip refuses without touching any git repo.
    {
        var rig = try Rig.init();
        defer rig.deinit();
        var s: Scheduler = .init(gpa, rig.t.db, rig.fake_clock.clock(), .{
            .io = io,
            .config = .{ .slots_max = 4, .session_slots_max = 4 },
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
        defer s.deinit();

        const wf = try make_native_workflow(
            "yw_nw000000000080",
            "sup:s1",
            "nw-s4-nowt",
            .plain,
            "{\"task\":\"plain fallback\",\"kind\":\"code\"," ++ two_routes ++ "}",
        );
        const wf_idx = try s.start(wf);
        try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
        const c0 = s.actor.find(rig.runners.spawned.items[0]).?;

        try s.send(.{ .turn_ended = .{
            .run = c0,
            .end = .{ .failed = .{ .cause = .quota, .@"error" = "quota hit" } },
        } });
        try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);
        try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
        var out = try native.Outcome.decode_json(gpa, s.actor.get(wf_idx).result);
        defer out.deinit(gpa);
        switch (out) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.wip_commit_failed, b.cause);
                try testing.expect(std.mem.find(u8, b.detail, "isolated child worktree") != null);
            },
            else => return error.TestUnexpectedResult,
        }
    }

    // 2. Worktree checked out on `main`: real commit_wip refuses and creates no commit on `main`.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const repo_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

        _ = (try git_exec.git(arena, io, repo_dir, &.{ "init", "-b", "main" })) orelse
            return error.TestUnexpectedResult;
        _ = (try git_exec.git(arena, io, repo_dir, &.{ "config", "user.name", "Test" })) orelse
            return error.TestUnexpectedResult;
        _ = (try git_exec.git(
            arena,
            io,
            repo_dir,
            &.{ "config", "user.email", "test@example.com" },
        )) orelse return error.TestUnexpectedResult;
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "v1\n" });
        _ = (try git_exec.git(arena, io, repo_dir, &.{ "add", "a.txt" })) orelse
            return error.TestUnexpectedResult;
        _ = (try git_exec.git(arena, io, repo_dir, &.{ "commit", "-m", "init" })) orelse
            return error.TestUnexpectedResult;
        const head_before = std.mem.trim(
            u8,
            (try git_exec.git(arena, io, repo_dir, &.{ "rev-parse", "HEAD" })) orelse
                return error.TestUnexpectedResult,
            " \t\r\n",
        );
        // Make working tree dirty on `main`.
        try tmp.dir.writeFile(io, .{ .sub_path = "a.txt", .data = "dirty\n" });

        var rig = try Rig.init();
        defer rig.deinit();
        var s: Scheduler = .init(gpa, rig.t.db, rig.fake_clock.clock(), .{
            .io = io,
            .config = .{ .slots_max = 4, .session_slots_max = 4 },
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
        });
        defer s.deinit();

        const wf = try make_native_workflow(
            "yw_nw000000000081",
            "sup:s1",
            "nw-s4-main",
            .lane,
            "{\"task\":\"lane main guard\",\"kind\":\"code\"," ++ two_routes ++ "}",
        );
        const wf_idx = try s.start(wf);
        const c0_idx: u32 = blk: {
            for (s.actor.entries.items, 0..) |entry, i| {
                if (std.mem.eql(u8, entry.run.parent, "yw_nw000000000081")) {
                    const idx: u32 = @intCast(i);
                    try s.send(.{ .prepared = .{
                        .run = idx,
                        .outcome = .{ .ready = .{
                            .path = repo_dir,
                            .branch = "main",
                            .base = "main",
                            .notice = "",
                        } },
                    } });
                    break :blk idx;
                }
            }
            return error.TestUnexpectedResult;
        };

        try s.send(.{ .turn_ended = .{
            .run = c0_idx,
            .end = .{ .failed = .{ .cause = .quota, .@"error" = "quota hit" } },
        } });
        try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
        var out = try native.Outcome.decode_json(gpa, s.actor.get(wf_idx).result);
        defer out.deinit(gpa);
        switch (out) {
            .blocked => |b| {
                try testing.expectEqual(native.BlockCause.wip_commit_failed, b.cause);
                try testing.expect(std.mem.find(u8, b.detail, "main branch") != null);
            },
            else => return error.TestUnexpectedResult,
        }
        const head_after = std.mem.trim(
            u8,
            (try git_exec.git(arena, io, repo_dir, &.{ "rev-parse", "HEAD" })) orelse
                return error.TestUnexpectedResult,
            " \t\r\n",
        );
        try testing.expectEqualStrings(head_before, head_after);
    }

    // 3. Successful S4 fallback propagates `base_branch` -> `Run.worktree_base` and `handoff`
    // into the fallback child's `Run.task`.
    {
        var rig = try Rig.init();
        defer rig.deinit();
        const WipHooks = struct {
            base: NativeTestHooks = .{},

            fn hooks(self: *@This()) Scheduler.NativeHooks {
                var h = self.base.hooks();
                h.commit_wip = on_commit_wip;
                return h;
            }

            fn on_commit_wip(
                _: *anyopaque,
                _: std.mem.Allocator,
                _: native.CheckTarget,
            ) runtime.CallbackError!native.WipCommitResult {
                return .{ .committed = .{ .branch = "feat/wip-saved", .head = "cafebabe" } };
            }
        };
        var wip_hooks: WipHooks = .{};
        var s: Scheduler = .init(gpa, rig.t.db, rig.fake_clock.clock(), .{
            .io = io,
            .config = .{ .slots_max = 4, .session_slots_max = 4 },
            .runners = rig.runners.runners(),
            .preparer = rig.preparer.preparer(),
            .native_hooks = wip_hooks.hooks(),
        });
        defer s.deinit();

        const wf = try make_native_workflow(
            "yw_nw000000000082",
            "sup:s1",
            "nw-s4-prop",
            .lane,
            "{\"task\":\"implement feature\",\"kind\":\"code\"," ++ two_routes ++ "}",
        );
        const wf_idx = try s.start(wf);
        const c0_idx = try prepare_child_of(&s, "yw_nw000000000082");
        try subagents_db.run_answer_put(
            rig.t.db,
            s.actor.get(c0_idx).id,
            "step 1 done; finish step 2",
        );

        try s.send(.{ .turn_ended = .{
            .run = c0_idx,
            .end = .{ .failed = .{ .cause = .quota, .@"error" = "quota hit" } },
        } });
        try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);

        // Locate the newly spawned fallback child (not c0_idx).
        const c1_idx: u32 = blk: {
            for (s.actor.entries.items, 0..) |entry, i| {
                const idx: u32 = @intCast(i);
                if (idx != c0_idx and std.mem.eql(u8, entry.run.parent, "yw_nw000000000082")) {
                    break :blk idx;
                }
            }
            return error.TestUnexpectedResult;
        };
        const c1 = s.actor.get(c1_idx);
        try testing.expect(c1.worktree);
        try testing.expect(std.mem.find(u8, c1.task, "implement feature") != null);
        try testing.expect(std.mem.find(u8, c1.task, "step 1 done; finish step 2") != null);
    }
}

test "workflow lua: subagent start wires handoff, base_branch, effort, and from chaining" {
    const gpa = testing.allocator;
    const io = testing.io;
    var rig = try Rig.init();
    defer rig.deinit();
    var s: Scheduler = .init(gpa, rig.t.db, rig.fake_clock.clock(), .{
        .io = io,
        .config = .{ .slots_max = 4, .session_slots_max = 4 },
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
    });
    defer s.deinit();

    // 1. Chain stage 1 -> stage 2 using handoff, base_branch, effort, and from.
    const wf_code =
        \\local r1 = subagent.code{
        \\  task = "stage one work",
        \\  accept = {"zig build check"},
        \\  worktree = true,
        \\  effort = "high",
        \\  base_branch = "feat/explicit",
        \\  handoff = "initial context",
        \\}
        \\wait{runs = {r1.run}}
        \\local r2 = subagent.code{
        \\  task = "stage two work",
        \\  accept = {"zig build check"},
        \\  worktree = true,
        \\  from = r1.run,
        \\  handoff = "extra stage note",
        \\}
        \\wait{runs = {r2.run}}
        \\return r1.run .. "->" .. r2.run
    ;
    const wf = try make_workflow("yw_wf_chain000001", "sup:s1", "chain-test", wf_code);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);

    const c1_idx: u32 = blk: {
        for (s.actor.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.run.parent, "yw_wf_chain000001")) {
                break :blk @intCast(i);
            }
        }
        return error.TestUnexpectedResult;
    };
    const c1 = s.actor.get(c1_idx);
    try testing.expect(c1.worktree);
    try testing.expectEqualStrings("feat/explicit", c1.worktree_base);
    try testing.expectEqual(run_module.Thinking.high, c1.thinking);
    try testing.expect(std.mem.find(u8, c1.task, "stage one work") != null);

    // Prepare c1 on a worktree branch, record answer, and finish c1.
    try s.send(.{ .prepared = .{
        .run = c1_idx,
        .outcome = .{ .ready = .{
            .path = "/tmp/wt-stage-one",
            .branch = "feat/stage-one",
            .base = "feat/explicit",
            .notice = "",
        } },
    } });
    try subagents_db.run_answer_put(rig.t.db, s.actor.get(c1_idx).id, "stage one finished cleanly");
    try subagents_db.run_answer_put(rig.t.db, s.actor.get(c1_idx).id, "stage one finished cleanly");
    try s.send(.{ .report = .{ .run = c1_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{
        .run = c1_idx,
        .end = .{ .done = "stage one done" },
    } });
    // Locate c2 and verify inherited branch + merged handoff from c1 + explicit handoff.
    const c2_idx: u32 = blk: {
        for (s.actor.entries.items, 0..) |entry, i| {
            const idx: u32 = @intCast(i);
            if (idx != c1_idx and std.mem.eql(u8, entry.run.parent, "yw_wf_chain000001")) {
                break :blk idx;
            }
        }
        return error.TestUnexpectedResult;
    };
    const c2 = s.actor.get(c2_idx);
    try testing.expect(c2.worktree);
    try testing.expectEqualStrings("feat/stage-one", c2.worktree_base);
    try testing.expect(std.mem.find(u8, c2.task, "stage two work") != null);
    try testing.expect(std.mem.find(u8, c2.task, s.actor.get(c1_idx).id) != null);
    try testing.expect(std.mem.find(u8, c2.task, "extra stage note") != null);

    try s.send(.{ .prepared = .{
        .run = c2_idx,
        .outcome = .{ .ready = .{
            .path = "/tmp/wt-stage-two",
            .branch = "feat/stage-two",
            .base = "feat/stage-one",
            .notice = "",
        } },
    } });
    try s.send(.{ .report = .{ .run = c2_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{
        .run = c2_idx,
        .end = .{ .done = "stage two done" },
    } });
    // 2. Invalid effort is rejected cleanly with a Lua error.
    const bad_effort = try make_workflow(
        "yw_wf_badeffort01",
        "sup:s1",
        "bad-effort",
        "subagent.code{task=\"x\", accept={\"c\"}, effort=\"turbo\"}",
    );
    const bad_eff_idx = try s.start(bad_effort);
    try testing.expectEqual(run_module.State.failed, s.actor.get(bad_eff_idx).state);
    try testing.expect(
        std.mem.find(u8, s.actor.get(bad_eff_idx).@"error", "unknown effort") != null,
    );

    // 3. Unknown `from` run id refuses cleanly.
    const bad_from = try make_workflow(
        "yw_wf_badfrom0001",
        "sup:s1",
        "bad-from",
        "subagent.code{task=\"x\", accept={\"c\"}, from=\"yw_doesnotexist01\"}",
    );
    const bad_from_idx = try s.start(bad_from);
    try testing.expectEqual(run_module.State.failed, s.actor.get(bad_from_idx).state);
}

test "workflow wait: returns bounded answer alongside branch, head, and verdict" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    try journal.ensure(rig.t.db);
    const Mock = struct {
        const long_answer: [5000]u8 = @splat('a');
        fn start_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            _: runtime.ChildSpec,
        ) runtime.CallbackError!runtime.StartResult {
            return .{ .refused = "unused" };
        }
        fn lookup_child(
            _: *anyopaque,
            _: std.mem.Allocator,
            id: []const u8,
        ) runtime.CallbackError!?runtime.ChildStatus {
            if (std.mem.eql(u8, id, "yw_short")) {
                return .{
                    .id = "yw_short",
                    .state = .done,
                    .result = "ok",
                    .branch = "feat/short",
                    .head = "1111aaaa",
                    .verdict = .approve,
                    .answer = "short answer text",
                };
            }
            if (std.mem.eql(u8, id, "yw_long")) {
                return .{
                    .id = "yw_long",
                    .state = .done,
                    .result = "ok",
                    .branch = "feat/long",
                    .head = "2222bbbb",
                    .verdict = .changes,
                    .answer = &long_answer,
                };
            }
            return null;
        }
        fn list_children(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.ChildStatus {
            return &.{};
        }
        fn read_mail(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) runtime.CallbackError![]const runtime.MailItem {
            return &.{};
        }
    };
    var dummy: u8 = 0;
    const code =
        \\local w = wait{runs = {"yw_short", "yw_long"}}
        \\local r1, r2 = w.runs[1], w.runs[2]
        \\assert(r1.answer == "short answer text", "short answer mismatch")
        \\assert(r1.branch == "feat/short" and r1.head == "1111aaaa" and r1.verdict == "approve")
        \\assert(#r2.answer <= 4096, "long answer not bounded")
        \\assert(r2.answer:sub(-14) == "...[truncated]", "missing truncation suffix")
        \\assert(r2.branch == "feat/long" and r2.head == "2222bbbb" and r2.verdict == "changes")
        \\return tostring(#r2.answer)
    ;
    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_wait_answer001",
        .code = code,
        .now_ms = 1000,
        .callbacks = .{
            .ctx = &dummy,
            .start_child = Mock.start_child,
            .lookup_child = Mock.lookup_child,
            .list_children = Mock.list_children,
            .read_mail = Mock.read_mail,
        },
    });
    defer res.deinit(gpa);
    switch (res) {
        .done => |out| try testing.expectEqualStrings("4096", out),
        .failed => |why| {
            std.debug.print("workflow wait failed: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

const BodyMock = struct {
    fn start_child(
        _: *anyopaque,
        _: std.mem.Allocator,
        _: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        return .{ .refused = "unused" };
    }
    fn lookup_child(
        _: *anyopaque,
        arena: std.mem.Allocator,
        id: []const u8,
    ) runtime.CallbackError!?runtime.ChildStatus {
        // The run row keeps one line of each report: this is what a join read before.
        return .{
            .id = try arena.dupe(u8, id),
            .state = .done,
            .status = .pass,
            .result = "title line",
        };
    }
    fn list_children(
        _: *anyopaque,
        _: std.mem.Allocator,
    ) runtime.CallbackError![]const runtime.ChildStatus {
        return &.{};
    }
    fn read_mail(
        _: *anyopaque,
        _: std.mem.Allocator,
    ) runtime.CallbackError![]const runtime.MailItem {
        return &.{};
    }
};

test "workflow wait: the whole handoff body of each child survives wait{runs=...}" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    try journal.ensure(rig.t.db);
    const body_one = "title line\n\nfindings:\n- the first finding\n- the second finding\n\n" ++
        "notes:\nthe last line of child one";
    const body_two = "title line\nsecond line of child two\nthird line of child two";
    try subagents_db.handoff_put(rig.t.db, .{
        .run = "yw_body_one",
        .status = .pass,
        .summary = "title line",
        .body = body_one,
        .created_at = 10,
    });
    try subagents_db.handoff_put(rig.t.db, .{
        .run = "yw_body_two",
        .status = .pass,
        .summary = "title line",
        .body = body_two,
        .created_at = 11,
    });
    var dummy: u8 = 0;
    const code =
        \\local w = wait{runs = {"yw_body_one", "yw_body_two", "yw_no_handoff"}}
        \\assert(w.runs[3].result == "title line", "a run with no handoff keeps its report line")
        \\return w.runs[1].result .. "\n==\n" .. w.runs[2].result
    ;
    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_wait_body00001",
        .code = code,
        .now_ms = 1000,
        .callbacks = .{
            .ctx = &dummy,
            .start_child = BodyMock.start_child,
            .lookup_child = BodyMock.lookup_child,
            .list_children = BodyMock.list_children,
            .read_mail = BodyMock.read_mail,
        },
    });
    defer res.deinit(gpa);
    switch (res) {
        .done => |out| try testing.expectEqualStrings(body_one ++ "\n==\n" ++ body_two, out),
        .failed => |why| {
            std.debug.print("workflow wait failed: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
}

const WorktreeCapture = struct {
    kinds: [8]run_module.TaskKind = undefined,
    worktrees: [8]bool = undefined,
    count: u32 = 0,

    fn start_child(
        ctx: *anyopaque,
        arena: std.mem.Allocator,
        spec: runtime.ChildSpec,
    ) runtime.CallbackError!runtime.StartResult {
        const capture: *WorktreeCapture = @ptrCast(@alignCast(ctx));
        if (capture.count == capture.kinds.len) return error.Failed;
        capture.kinds[capture.count] = spec.kind;
        capture.worktrees[capture.count] = spec.worktree;
        capture.count += 1;
        return .{ .ok = try arena.dupe(u8, spec.id) };
    }
};

test "workflow lua: a code or fix start with no worktree field gets its own worktree" {
    const gpa = testing.allocator;
    var rig = try Rig.init();
    defer rig.deinit();
    try journal.ensure(rig.t.db);
    var capture: WorktreeCapture = .{};
    const code =
        \\subagent.code{task = "one", accept = {"c"}}
        \\subagent.start{kind = "fix", task = "two", accept = {"c"}}
        \\subagent.code{task = "three", accept = {"c"}, worktree = false}
        \\subagent.start{kind = "investigate", task = "four"}
        \\subagent.start{kind = "investigate", task = "five", worktree = true}
        \\return "started"
    ;
    var res = try runtime.replay(gpa, .{
        .db = rig.t.db,
        .owner = "yw_wt_default0001",
        .code = code,
        .now_ms = 1000,
        .callbacks = .{
            .ctx = &capture,
            .start_child = WorktreeCapture.start_child,
            .lookup_child = BodyMock.lookup_child,
            .list_children = BodyMock.list_children,
            .read_mail = BodyMock.read_mail,
        },
    });
    defer res.deinit(gpa);
    switch (res) {
        .done => |out| try testing.expectEqualStrings("started", out),
        .failed => |why| {
            std.debug.print("workflow start failed: {s}\n", .{why});
            return error.TestUnexpectedResult;
        },
        else => return error.TestUnexpectedResult,
    }
    try testing.expectEqual(5, capture.count);
    const kinds = [_]run_module.TaskKind{ .code, .fix, .code, .investigate, .investigate };
    const worktrees = [_]bool{ true, true, false, false, true };
    try testing.expectEqualSlices(run_module.TaskKind, &kinds, capture.kinds[0..5]);
    try testing.expectEqualSlices(bool, &worktrees, capture.worktrees[0..5]);
}

test "workflow verbs: check and inspect_tree journal and replay deterministically" {
    const gpa = testing.allocator;
    const io = testing.io;
    var rig = try Rig.init();
    defer rig.deinit();

    const CountingHooks = struct {
        check_calls: u32 = 0,
        inspect_calls: u32 = 0,

        fn hooks(self: *@This()) Scheduler.NativeHooks {
            return .{
                .ctx = self,
                .run_check = on_check,
                .inspect_tree = on_inspect,
            };
        }
        fn on_check(
            raw: *anyopaque,
            _: std.mem.Allocator,
            _: native.CheckTarget,
        ) runtime.CallbackError!native.CheckResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.check_calls += 1;
            return .passed;
        }
        fn on_inspect(
            raw: *anyopaque,
            _: std.mem.Allocator,
            target: native.CheckTarget,
        ) runtime.CallbackError!native.TreeState {
            const self: *@This() = @ptrCast(@alignCast(raw));
            self.inspect_calls += 1;
            return .{
                .branch = if (target.branch.len > 0) target.branch else "feat/demo",
                .dirty = false,
            };
        }
    };
    var counting: CountingHooks = .{};
    var s: Scheduler = .init(gpa, rig.t.db, rig.fake_clock.clock(), .{
        .io = io,
        .config = .{ .slots_max = 4, .session_slots_max = 4 },
        .runners = rig.runners.runners(),
        .preparer = rig.preparer.preparer(),
        .native_hooks = counting.hooks(),
    });
    defer s.deinit();

    const wf_code =
        \\local t = inspect_tree{branch = "feat/demo", head = "deadbeef"}
        \\local c = check{branch = "feat/demo"}
        \\local r = subagent.code{
        \\  task = "after checks",
        \\  accept = {"zig build check"},
        \\  query_skip = "test",
        \\}
        \\wait{runs = {r.run}}
        \\assert(t.clean == true and t.branch == "feat/demo" and t.head == "deadbeef")
        \\assert(c.ok == true and c.exit == 0 and c.summary == "checks passed")
        \\return t.branch .. ":" .. tostring(c.exit)
    ;
    const wf = try make_workflow("yw_wf_verbs000001", "sup:s1", "verbs-test", wf_code);
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    try testing.expectEqual(@as(u32, 1), counting.inspect_calls);
    try testing.expectEqual(@as(u32, 1), counting.check_calls);

    const c_idx: u32 = blk: {
        for (s.actor.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.run.parent, "yw_wf_verbs000001")) {
                break :blk @intCast(i);
            }
        }
        return error.TestUnexpectedResult;
    };
    try s.send(.{ .report = .{ .run = c_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{
        .run = c_idx,
        .end = .{ .done = "done" },
    } });
    // Replay must NOT re-execute journaled inspect_tree or check callbacks.
    try testing.expectEqual(@as(u32, 1), counting.inspect_calls);
    try testing.expectEqual(@as(u32, 1), counting.check_calls);
}

test "workflow patch: replaces trailing failed step with zero side effects without divergence" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();
    const gpa = testing.allocator;

    const owner = "yw_00000000000009f1";
    const s1 = try journal.journal_begin(rig.t.db, owner, .sleep, "{\"ms\":10}", 10_000);
    try journal.journal_end(rig.t.db, s1, .{ .done = "{\"ok\":true}" }, 10_010);
    // Trailing step 2 failed before any side effect was recorded.
    const s2 = try journal.journal_begin(
        rig.t.db,
        owner,
        .start,
        "{\"task\":\"bad\"}",
        10_020,
    );
    try journal.journal_end(
        rig.t.db,
        s2,
        .{ .failed = .{ .cause = .refused, .result = "{}" } },
        10_025,
    );

    const old_code = "sleep{ms=10}\nsubagent.start{task=\"bad\"}";
    var wf = try make_workflow(owner, "sup:s1", "patch-failed-tail", old_code);
    defer wf.deinit(gpa);
    wf.state = .failed;
    try subagents_db.run_put(rig.t.db, gpa, &wf, "s1", null);
    try s.actor.entries.append(gpa, .{ .run = try wf.clone(gpa), .saved = .failed });

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const reply = try send_patch_request(
        &s,
        rig.t.db,
        arena.allocator(),
        "sup:s1",
        owner,
        "sleep{ms=10}\nsleep{ms=5}\nreturn \"fixed\"",
        10_500,
    );
    try testing.expect(reply.ok);
    const idx = s.actor.find(owner).?;
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(idx).state);
    rig.fake_clock.wall += 100;
    try s.send(.tick);
    try testing.expectEqual(run_module.State.done, s.actor.get(idx).state);
    try testing.expectEqualStrings("fixed", s.actor.get(idx).result);
}

test "workflow scheduler: allows parallel live native lane workflows" {
    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    var wf1 = try make_workflow("yw_00000000000009f2", "sup:s1", "lane", "sleep{ms=100}");
    wf1.native_workflow = .lane;
    var wf2 = try make_workflow("yw_00000000000009f3", "sup:s1", "lane", "sleep{ms=100}");
    wf2.native_workflow = .lane;

    const idx1 = try s.start(wf1);
    const idx2 = try s.start(wf2);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(idx1).state);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(idx2).state);
}
test "workflow zon: executes draft -> review -> rework -> approve loop through durable runtime" {
    const gpa = testing.allocator;
    const zon_src =
        \\.{
        \\    .name = "feature",
        \\    .max_revisions = 2,
        \\    .entry = "draft",
        \\    .stages = .{
        \\        .{
        \\            .id = "draft",
        \\            .kind = .agent,
        \\            .role = .code,
        \\            .task = "Implement {task}\nFeedback: {feedback}",
        \\            .on_ok = "review",
        \\        },
        \\        .{
        \\            .id = "review",
        \\            .kind = .agent,
        \\            .role = .review,
        \\            .of = "draft",
        \\            .task = "Review {task}",
        \\            .on_ok = "done",
        \\            .on_fail = "draft",
        \\        },
        \\    },
        \\}
    ;
    var compiled = try zon_workflow.parse_and_compile(gpa, zon_src, ".ymir/workflows/feature.zon");
    defer compiled.deinit(gpa);
    const code = switch (compiled) {
        .ok => |c| c,
        .invalid => return error.TestUnexpectedResult,
    };

    var rig = try Rig.init();
    defer rig.deinit();
    var s = rig.scheduler(4);
    defer s.deinit();

    var wf = try make_workflow("yw_00000000000009f4", "sup:s1", "zon-feature", code);
    try wf.set(gpa, "cwd", EXAMPLE_PROJECT);
    try wf.set(gpa, "workflow_args", "{\"task\":\"add zon parser\"}");
    const wf_idx = try s.start(wf);
    try testing.expectEqual(run_module.State.sleeping, s.actor.get(wf_idx).state);
    _ = try prepare_child_at(&s, "yw_00000000000009f4", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 1), rig.runners.spawned.items.len);

    // 1. Draft round 1 completes -> spawns review targeting draft.
    const draft1_id = rig.runners.spawned.items[0];
    const draft1_idx = s.actor.find(draft1_id).?;
    try s.send(.{ .report = .{ .run = draft1_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = draft1_idx, .end = .{ .done = "draft v1" } } });
    try testing.expectEqual(@as(usize, 2), rig.runners.spawned.items.len);

    // 2. Review round 1 requests changes -> loops back to draft with feedback injected.
    const rev1_id = rig.runners.spawned.items[1];
    const rev1_idx = s.actor.find(rev1_id).?;
    try testing.expectEqualStrings(draft1_id, s.actor.get(rev1_idx).of);
    _ = try branch_ledger.record_review(
        rig.t.db,
        draft1_id,
        rev1_id,
        .changes,
        "handle empty stages",
        10_100,
    );
    try s.send(.{ .report = .{ .run = rev1_idx, .status = .issues } });
    try s.send(.{ .turn_ended = .{ .run = rev1_idx, .end = .{ .done = "handle empty stages" } } });
    _ = try prepare_child_at(&s, "yw_00000000000009f4", EXAMPLE_WORKTREE);
    try testing.expectEqual(@as(usize, 3), rig.runners.spawned.items.len);

    // 3. Rework draft round 2 receives feedback -> completes -> spawns review round 2.
    const draft2_id = rig.runners.spawned.items[2];
    const draft2_idx = s.actor.find(draft2_id).?;
    try testing.expect(std.mem.find(u8, s.actor.get(draft2_idx).task, "handle empty stages") != null);
    try s.send(.{ .report = .{ .run = draft2_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = draft2_idx, .end = .{ .done = "draft v2" } } });
    try testing.expectEqual(@as(usize, 4), rig.runners.spawned.items.len);

    // 4. Review round 2 approves -> workflow completes cleanly.
    const rev2_id = rig.runners.spawned.items[3];
    const rev2_idx = s.actor.find(rev2_id).?;
    try testing.expectEqualStrings(draft2_id, s.actor.get(rev2_idx).of);
    _ = try branch_ledger.record_review(
        rig.t.db,
        draft2_id,
        rev2_id,
        .approve,
        "looks good",
        10_200,
    );
    try s.send(.{ .report = .{ .run = rev2_idx, .status = .pass } });
    try s.send(.{ .turn_ended = .{ .run = rev2_idx, .end = .{ .done = "looks good" } } });

    try testing.expectEqual(run_module.State.done, s.actor.get(wf_idx).state);
    var parse_arena: std.heap.ArenaAllocator = .init(gpa);
    defer parse_arena.deinit();
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        parse_arena.allocator(),
        s.actor.get(wf_idx).result,
        .{},
    );
    try testing.expect(parsed == .object);
    try testing.expect(parsed.object.get("ok").?.bool);
    try testing.expectEqualStrings("done", parsed.object.get("status").?.string);
    try testing.expectEqual(@as(i64, 1), parsed.object.get("revisions").?.integer);
    try testing.expectEqualStrings("looks good", parsed.object.get("output").?.string);
    const runs_obj = parsed.object.get("runs").?.object;
    try testing.expectEqualStrings(draft2_id, runs_obj.get("draft").?.string);
    try testing.expectEqualStrings(rev2_id, runs_obj.get("review").?.string);
}
