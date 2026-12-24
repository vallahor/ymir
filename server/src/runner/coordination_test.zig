//! Coordination tests that run a subagent's helper calls against a scheduler host.

const std = @import("std");
const testing = std.testing;
const Coordination = @import("coordination.zig");
const agent_module = @import("agent.zig");
const TestHost = @import("TestHost.zig");
const clock_module = @import("../clock.zig");
const store = @import("../store/store.zig");
const db_module = @import("../subagent/db.zig");
const Bell = @import("../subagent/bell.zig");
const requests = @import("../subagent/requests.zig");
const run_module = @import("../subagent/run.zig");
const planner = @import("../subagent/planner.zig");
const start_verbs = @import("../subagent/start_verbs.zig");
const git_facts = @import("../subagent/git_facts.zig");
const settings_layers = @import("../settings/layers.zig");
const ymir_db = @import("../store/ymir_db.zig");

fn own_pid() i64 {
    return switch (@import("builtin").os.tag) {
        .windows => std.os.windows.GetCurrentProcessId(),
        else => std.c.getpid(),
    };
}

test "workflow step closes on a pass result" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture below.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var system_clock: clock_module.SystemClock = .init(io);

    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    var owner: Coordination = undefined;
    try owner.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = tree, .role = .orchestrator },
    });
    defer owner.deinit();
    const plan_id = (try planner.create(owner.planner_db, tree, "s_1", "p", "", &.{
        .{ .title = "s1", .kind = .code, .who = "yw_step1", .accept = &.{"builds"} },
        .{ .title = "s2", .kind = .code, .who = "yw_step2", .needs = &.{1} },
    }, 1000)).ok;

    const ids = [_][]const u8{ "yw_step1", "yw_step2" };
    for (ids, 1..) |id, n| {
        var run: run_module.Run = .{
            .kind = .code,
            .role = .subagent,
            .plan = plan_id,
            .step = @intCast(n),
        };
        errdefer run.deinit(gpa);
        try run.set(gpa, "id", id);
        try run.set(gpa, "parent", "sup:s_1");
        try run.set(gpa, "task", "work");
        try run.set(gpa, "wt_path", tree);
        try run.set(gpa, "wt_base", "main");
        _ = try host.scheduler.start(run);
    }

    const thread = try std.Thread.spawn(.{}, TestHost.serve, .{&host});
    defer {
        host.stop.store(true, .release);
        thread.join();
    }
    var stop: std.atomic.Value(bool) = .init(false);

    const Case = struct { id: []const u8, plan: i64, args: []const u8 };
    const cases = [_]Case{
        // A blocked result validates but is no pass: its step stays open.
        .{
            .id = "yw_step2",
            .plan = plan_id,
            .args = "{\"status\":\"blocked\",\"summary\":\"x\"}",
        },
        .{
            .id = "yw_step1",
            .plan = plan_id,
            .args = "{\"status\":\"pass\",\"checks\":[\"make exit 0\"]}",
        },
    };
    for (cases) |case| {
        var coord: Coordination = undefined;
        try coord.open(gpa, io, system_clock.clock(), .{
            .project_db = project_db,
            .planner_db = planner_db,
            .caller = .{
                .id = case.id,
                .session = "s_1",
                .cwd = tree,
                .role = .subagent,
                .plan = case.plan,
            },
            .reply_timeout_ms = 10_000,
        });
        defer coord.deinit();
        const helpers = coord.helpers();
        const res = try helpers.call(helpers.context, arena, .done, case.args, &stop, null);
        try testing.expect(!res.failed);
    }

    // The pass closed step 1 and passed its criterion; the plan and its step records stay.
    const after = (try planner.load(owner.planner_db, arena, plan_id)) orelse
        return error.TestPlanMissing;
    try testing.expectEqual(@as(usize, 2), after.steps.len);
    try testing.expectEqual(planner.StepState.done, after.steps[0].state);
    try testing.expectEqual(@as(?bool, true), after.steps[0].criteria[0].pass);
    try testing.expect(after.steps[1].state != .done);

    // A pass of the final step closes it and leaves the plan, step and link rows present.
    var final_coord: Coordination = undefined;
    try final_coord.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{
            .id = "yw_step2",
            .session = "s_1",
            .cwd = tree,
            .role = .subagent,
            .plan = plan_id,
        },
        .reply_timeout_ms = 10_000,
    });
    defer final_coord.deinit();
    const final_helpers = final_coord.helpers();
    const final_res = try final_helpers.call(
        final_helpers.context,
        arena,
        .done,
        "{\"status\":\"pass\",\"checks\":[\"tests exit 0\"]}",
        &stop,
        null,
    );
    try testing.expect(!final_res.failed);

    const final_plan = (try planner.load(owner.planner_db, arena, plan_id)) orelse
        return error.TestPlanMissing;
    try testing.expectEqual(planner.PlanState.done, final_plan.state);
    try testing.expectEqual(@as(usize, 2), final_plan.steps.len);
    try testing.expectEqual(planner.StepState.done, final_plan.steps[0].state);
    try testing.expectEqual(@as(?bool, true), final_plan.steps[0].criteria[0].pass);
    try testing.expectEqual(planner.StepState.done, final_plan.steps[1].state);
    try testing.expectEqualSlices(u32, &.{1}, final_plan.steps[1].needs);
}

test "runner coordination: msg to a paused child resumes it and updates policy RunFacts" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var system_clock: clock_module.SystemClock = .init(io);
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{ .context = &host.context, .vtable = &.{
            .spawn = TestHost.spawn,
            .kill = TestHost.kill,
        } },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    const idx = try host.scheduler.start(try (run_module.Run{
        .id = "yw_paused",
        .parent = "sup:s_1",
        .name = "paused_child",
        .cwd = "/p",
        .task = "paused task",
        .model = "p/m",
    }).clone(gpa));
    try host.scheduler.send(.{ .pause = .{ .run = idx, .reason = "paused" } });
    try testing.expectEqual(run_module.State.sleeping, host.scheduler.actor.get(idx).state);
    try testing.expectEqual(run_module.WaitKind.paused, host.scheduler.actor.get(idx).wait_kind);

    const host_thread = try std.Thread.spawn(.{}, TestHost.serve, .{&host});
    var joined = false;
    defer if (!joined) {
        host.stop.store(true, .release);
        host.bell.ring(io, host.bell.port());
        host_thread.join();
    };

    var coordination: Coordination = undefined;
    try coordination.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .reply_timeout_ms = 10_000,
        .caller = .{ .id = "sup:s_1", .session = "s_1", .cwd = "/p", .role = .main },
    });
    defer coordination.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const runs = coordination.policy_runs();
    const facts = (try runs.vtable.?.run(runs.context, arena, "yw_paused")).?;
    try testing.expect(facts.paused);

    var stop: std.atomic.Value(bool) = .init(false);
    const helpers = coordination.helpers();
    const res = try helpers.call(
        helpers.context,
        arena,
        .msg,
        "{\"to\":\"yw_paused\",\"text\":\"resume via msg\"}",
        &stop,
        null,
    );
    try testing.expect(!res.failed);
    const expected = "yw_paused was paused: resumed with the message. Done: resume yw_paused.";
    try testing.expectEqualStrings(expected, res.text);
    try testing.expect(std.mem.find(u8, res.details_json, "\"resumed\":\"yw_paused\"") != null);

    host.stop.store(true, .release);
    host.bell.ring(io, host.bell.port());
    host_thread.join();
    joined = true;

    try testing.expectEqual(run_module.State.running, host.scheduler.actor.get(idx).state);
    try testing.expectEqual(run_module.WaitKind.none, host.scheduler.actor.get(idx).wait_kind);
    try testing.expectEqualStrings("resume via msg", host.scheduler.actor.get(idx).resume_text);
}

test "runner coordination: agent.oracle refuses consultant recursion and empty question" {
    const gpa = testing.allocator;
    var clock: clock_module.FakeClock = .{};
    var coordination: Coordination = undefined;
    try coordination.open(gpa, testing.io, clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "yw_consult", .session = "s_1", .cwd = "/p", .role = .consultant },
    });
    defer coordination.deinit();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    const recursion = try start_verbs.agent_start(
        &coordination.coordinator,
        arena.allocator(),
        .oracle,
        "{\"question\":\"Which file?\"}",
    );
    try testing.expect(recursion.failed);
    try testing.expectEqualStrings(
        "consult: a consultant asks no consultant (no recursion)",
        recursion.text,
    );

    coordination.coordinator.caller.role = .main;
    const missing = try start_verbs.agent_start(
        &coordination.coordinator,
        arena.allocator(),
        .oracle,
        "{}",
    );
    try testing.expect(missing.failed);
    try testing.expectEqualStrings("consult: the question is empty", missing.text);
}

test "route: helper_call admits wait, list, agent.status and pins use_plan failure" {
    const gpa = testing.allocator;
    const stop: std.atomic.Value(bool) = .init(false);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for (std.enums.values(run_module.Role)) |role| {
        var clock: clock_module.FakeClock = .{};
        var coordination: Coordination = undefined;
        try coordination.open(gpa, testing.io, clock.clock(), .{
            .project_db = ":memory:",
            .planner_db = ":memory:",
            .caller = .{ .id = "yw_role", .session = "s_wait", .cwd = "/p", .role = role },
        });
        defer coordination.deinit();
        const helpers = coordination.helpers();

        const waited = try helpers.call(
            helpers.context,
            arena,
            .subagent_wait,
            "{\"ids\":[]}",
            &stop,
            null,
        );
        try testing.expect(!waited.failed);
        try testing.expectEqualStrings("{}", waited.text);

        const listed = try helpers.call(
            helpers.context,
            arena,
            .subagent_list,
            "{}",
            &stop,
            null,
        );
        try testing.expect(!listed.failed);
        try testing.expectEqualStrings("No subagents match.", listed.text);

        // Production agent.status path via Coordination.open (native_agent_status).
        const status = try helpers.call(
            helpers.context,
            arena,
            .agent,
            "{\"action\":\"status\"}",
            &stop,
            null,
        );
        try testing.expect(!status.failed);
        try testing.expectEqualStrings("No subagents match.", status.text);
    }

    // A start with step= runs use_plan for every role and keeps "subagent failed: <err>" on
    // error; without step=, a non-starter hits the route refusal.
    {
        var clock: clock_module.FakeClock = .{};
        var coordination: Coordination = undefined;
        try coordination.open(gpa, testing.io, clock.clock(), .{
            .project_db = ":memory:",
            .planner_db = ":memory:",
            .caller = .{ .id = "sup:s_plan", .session = "s_plan", .cwd = "/p", .role = .main },
        });
        defer coordination.deinit();
        try coordination.planner_db.exec("DROP TABLE plan");
        const helpers = coordination.helpers();

        const sum_err = try helpers.call(
            helpers.context,
            arena,
            .subagent,
            "{\"role\":\"reviewer\",\"kind\":\"summarize\",\"task\":\"t\",\"step\":1}",
            &stop,
            null,
        );
        try testing.expect(sum_err.failed);
        try testing.expectEqualStrings("subagent failed: Sqlite", sum_err.text);

        const orch_err = try helpers.call(
            helpers.context,
            arena,
            .subagent,
            "{\"role\":\"orchestrator\",\"goal\":\"g\",\"accept\":[\"a\"],\"step\":1}",
            &stop,
            null,
        );
        try testing.expect(orch_err.failed);
        try testing.expectEqualStrings("subagent failed: Sqlite", orch_err.text);

        coordination.coordinator.caller.role = .subagent;
        coordination.coordinator.caller.id = "yw_sub";
        const sub_plan_err = try helpers.call(
            helpers.context,
            arena,
            .subagent,
            "{\"role\":\"reviewer\",\"kind\":\"summarize\",\"task\":\"t\",\"step\":1}",
            &stop,
            null,
        );
        try testing.expect(sub_plan_err.failed);
        try testing.expectEqualStrings("subagent failed: Sqlite", sub_plan_err.text);

        const sub_res = try helpers.call(
            helpers.context,
            arena,
            .subagent,
            "{\"role\":\"reviewer\",\"kind\":\"summarize\",\"task\":\"t\"}",
            &stop,
            null,
        );
        try testing.expect(sub_res.failed);
        try testing.expectEqualStrings(
            "a subagent starts nothing. Ask your parent: msg{call=true, text=...}.",
            sub_res.text,
        );
    }
}

test "route: agent.status keeps the plan filter of subagent.list" {
    const gpa = testing.allocator;
    const stop: std.atomic.Value(bool) = .init(false);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var clock: clock_module.FakeClock = .{};
    var coordination: Coordination = undefined;
    try coordination.open(gpa, testing.io, clock.clock(), .{
        .project_db = ":memory:",
        .planner_db = ":memory:",
        .caller = .{ .id = "sup:s_one", .session = "s_one", .cwd = "/p", .role = .main },
    });
    defer coordination.deinit();
    for ([_][]const u8{ "yw_seven", "yw_eight" }, [_]i64{ 7, 8 }) |id, plan| {
        const run: run_module.Run = .{
            .id = id,
            .parent = "sup:s_one",
            .name = id,
            .cwd = "/p",
            .state = .running,
            .plan = plan,
            .step = 1,
        };
        try db_module.run_put(coordination.db, gpa, &run, "s_one", null);
    }
    const helpers = coordination.helpers();
    const listed = try helpers.call(
        helpers.context,
        arena,
        .subagent_list,
        "{\"plan\":7}",
        &stop,
        null,
    );
    try testing.expect(!listed.failed);
    try testing.expect(std.mem.find(u8, listed.text, "yw_seven") != null);
    try testing.expect(std.mem.find(u8, listed.text, "yw_eight") == null);
    const status = try helpers.call(
        helpers.context,
        arena,
        .agent,
        "{\"action\":\"status\",\"plan\":7}",
        &stop,
        null,
    );
    try testing.expect(!status.failed);
    try testing.expectEqualStrings(listed.text, status.text);
}

test "runner coordination: db{} and query{db=} read the state ymir.db that the run opened" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffers: [3][256]u8 = undefined;
    var files: [3][:0]const u8 = undefined;
    for (&buffers, &files, [_][]const u8{ "project", "planner", "ymir" }) |*buffer, *path, name| {
        path.* = try std.mem.printSentinel(
            buffer,
            ".zig-cache/tmp/{s}/{s}.db",
            .{ &tmp.sub_path, name },
            0,
        );
    }
    var system_clock: clock_module.SystemClock = .init(io);
    var coordination: Coordination = undefined;
    try coordination.open(gpa, io, system_clock.clock(), .{
        .project_db = files[0],
        .planner_db = files[1],
        .ymir_db = files[2],
        .caller = .{ .id = "yw_1", .session = "s_1", .cwd = "/p" },
        .reply_timeout_ms = 100,
    });
    defer coordination.deinit();
    try ymir_db.kv_put(coordination.ymir_db.?, "state", "{\"version\":2}", 7);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const stop: std.atomic.Value(bool) = .init(false);
    const helpers = coordination.helpers();

    const read = try helpers.call(helpers.context, arena, .db,
        \\{"name":"ymir","sql":"select value from kv where key='state'"}
    , &stop, null);
    try testing.expectEqualStrings("value\n{\"version\":2}\n(1 row)", read.text);
    try testing.expect(!read.failed);

    const queried = try helpers.call(helpers.context, arena, .db,
        \\{"db":"ymir","from":"kv","where":{"key":"state"},"select":["value"]}
    , &stop, null);
    try testing.expect(!queried.failed);
    const details = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        queried.details_json,
        .{},
    );
    const rows = details.object.get("rows").?.array.items;
    try testing.expectEqual(1, rows.len);
    try testing.expectEqualStrings("{\"version\":2}", rows[0].object.get("value").?.string);
}

fn call_with_host(
    host: *TestHost,
    coord: *Coordination,
    arena: std.mem.Allocator,
    kind: @import("../codemode/helpers.zig").Helper,
    args: []const u8,
) !@import("../codemode/catalog.zig").Result {
    var stop: std.atomic.Value(bool) = .init(false);
    const helpers = coord.helpers();
    host.stop.store(false, .release);
    const server = try std.Thread.spawn(.{}, TestHost.serve, .{host});
    defer {
        host.stop.store(true, .release);
        host.bell.ring(testing.io, host.bell.port());
        server.join();
    }
    return helpers.call(helpers.context, arena, kind, args, &stop, null);
}
fn deliver_with_host(
    host: *TestHost,
    coord: *Coordination,
    arena: std.mem.Allocator,
    args: []const u8,
) !@import("../codemode/catalog.zig").Result {
    var stop: std.atomic.Value(bool) = .init(false);
    host.stop.store(false, .release);
    const server = try std.Thread.spawn(.{}, TestHost.serve, .{host});
    defer {
        host.stop.store(true, .release);
        host.bell.ring(testing.io, host.bell.port());
        server.join();
    }
    return coord.deliver(arena, args, &stop);
}

fn workflow_run_of(arena: std.mem.Allocator, db: db_module.Db, json: []const u8) !run_module.Run {
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const id = parsed.object.get("run").?.string;
    return (try db_module.run_get(db, arena, id)) orelse error.TestUnexpectedResult;
}

/// Ends the raw code lane `run` in the project db, as the host does when its agent ends. A
/// main session runs one raw code lane at a time: the next direct code start of a test needs
/// the lane before it ended.
fn lane_end(arena: std.mem.Allocator, db: db_module.Db, run: run_module.Run) !void {
    try testing.expect(run.state.live());
    var ended = run;
    ended.state = .done;
    const session = try db_module.run_session(db, arena, run.id) orelse
        return error.TestUnexpectedResult;
    try db_module.run_put(db, arena, &ended, session, null);
}

test "workflow plan: workflow.start writes plan steps with kind and child done{} closes them" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const project_db = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    const planner_db_path = try std.fs.path.joinZ(arena, &.{ root, "planner.db" });

    var clock: clock_module.FakeClock = .{ .wall = 40_000 };
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
        .state_root = root,
        .project_root = tree,
    });
    defer host.scheduler.deinit();

    var main: Coordination = undefined;
    try main.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = tree,
        .caller = .{ .id = "sup:s_wf_plan", .session = "s_wf_plan", .cwd = tree, .role = .main },
        .reply_timeout_ms = 2_000,
    });
    defer main.deinit();

    // 1. Two-stage workflow (code then fix): plan has TaskKinds; child done{} closes each step.
    const wf_code =
        "local a = subagent.start{kind=\"code\", name=\"part-a\", task=\"Add a\"," ++
        " query_skip=\"test\", worktree=false}\n" ++
        "local wa = wait{runs={a.run}}\n" ++
        "local b = subagent.start{kind=\"fix\", name=\"part-b\", task=\"Fix b\"," ++
        " query_skip=\"test\", worktree=false}\n" ++
        "local wb = wait{runs={b.run}}\nreturn wa.runs[1].result .. wb.runs[1].result";
    const start_args = try std.json.Stringify.valueAlloc(arena, .{
        .action = "start",
        .name = "two-edit",
        .code = wf_code,
    }, .{});
    const started = try call_with_host(&host, &main, arena, .workflow, start_args);
    try testing.expect(!started.failed);
    const wf_row = try workflow_run_of(arena, host.db, started.details_json);
    try testing.expect(wf_row.plan > 0);
    try testing.expectEqual(
        planner.Work{ .open = .{ .plan = wf_row.plan, .edit_steps = 2 } },
        try planner.open_work(main.planner_db, "s_wf_plan"),
    );
    const plan1 = (try planner.load(main.planner_db, arena, wf_row.plan)) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 2), plan1.steps.len);
    try testing.expectEqual(@as(?run_module.TaskKind, .code), plan1.steps[0].kind);
    try testing.expectEqual(@as(?run_module.TaskKind, .fix), plan1.steps[1].kind);

    const c1 = (try db_module.run_load_children(host.db, arena, wf_row.id))[0];
    try testing.expectEqual(wf_row.plan, c1.plan);
    try testing.expectEqual(@as(u32, 1), c1.step);
    try testing.expectEqualStrings(c1.id, plan1.steps[0].who);

    var child1: Coordination = undefined;
    try child1.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = tree,
        .caller = .{
            .id = c1.id,
            .session = "s_wf_plan",
            .cwd = tree,
            .role = .subagent,
            .plan = c1.plan,
        },
        .reply_timeout_ms = 2_000,
    });
    defer child1.deinit();
    const d1 = try call_with_host(
        &host,
        &child1,
        arena,
        .done,
        "{\"status\":\"pass\",\"summary\":\"part a\",\"checks\":[\"zig build check exit 0\"]}",
    );
    try testing.expect(!d1.failed);
    try testing.expectEqual(
        planner.Work{ .open = .{ .plan = wf_row.plan, .edit_steps = 1 } },
        try planner.open_work(main.planner_db, "s_wf_plan"),
    );

    try host.scheduler.send(.{ .turn_ended = .{
        .run = host.scheduler.actor.find(c1.id).?,
        .end = .{ .done = "part a ok" },
    } });
    const children2 = try db_module.run_load_children(host.db, arena, wf_row.id);
    const c2 = if (std.mem.eql(u8, children2[0].id, c1.id)) children2[1] else children2[0];
    try testing.expectEqual(wf_row.plan, c2.plan);
    try testing.expectEqual(@as(u32, 2), c2.step);

    const red_green = @import("../subagent/red_green.zig");
    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(host.db, arena, c2.id, 40_010, .{
        .kind = .tests,
        .cmd = "zig build test",
        .names = &.{"pkg.fix"},
        .state = "before",
        .ok = false,
        .exit = 1,
        .failed = &.{"pkg.fix"},
    });
    try red_green.save(host.db, arena, c2.id, 40_020, .{
        .kind = .tests,
        .cmd = "zig build test",
        .names = &.{"pkg.fix"},
        .state = now_state,
        .ok = true,
        .exit = 0,
        .passed = 1,
    });
    var child2: Coordination = undefined;
    try child2.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = tree,
        .caller = .{
            .id = c2.id,
            .session = "s_wf_plan",
            .cwd = tree,
            .role = .subagent,
            .plan = c2.plan,
        },
        .reply_timeout_ms = 2_000,
    });
    defer child2.deinit();
    const d2 = try call_with_host(
        &host,
        &child2,
        arena,
        .done,
        "{\"status\":\"pass\",\"summary\":\"part b\",\"cause\":\"bug\"," ++
            "\"red_green\":[\"pkg.fix\"],\"checks\":[\"zig build check exit 0\"]}",
    );
    try testing.expect(!d2.failed);
    try testing.expectEqual(planner.Work.none, try planner.open_work(main.planner_db, "s_wf_plan"));
    const plan_done = (try planner.load(main.planner_db, arena, wf_row.plan)) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(planner.PlanState.done, plan_done.state);
    try testing.expectEqual(planner.StepState.done, plan_done.steps[0].state);
    try testing.expectEqual(planner.StepState.done, plan_done.steps[1].state);
    const c2_idx = host.scheduler.actor.find(c2.id).?;
    try host.scheduler.send(.{ .turn_ended = .{ .run = c2_idx, .end = .{ .done = "ok" } } });

    // 2. Dry-run failure and 0-stage workflow write no plan; untaken branch closes on end.
    const dry_fail = try call_with_host(
        &host,
        &main,
        arena,
        .workflow,
        "{\"action\":\"start\",\"code\":\"error('boom')\"}",
    );
    try testing.expect(dry_fail.failed);
    const zero = try call_with_host(
        &host,
        &main,
        arena,
        .workflow,
        "{\"action\":\"start\",\"code\":\"return 1\"}",
    );
    const zero_row = try workflow_run_of(arena, host.db, zero.details_json);
    try testing.expectEqual(@as(i64, 0), zero_row.plan);

    const br_code =
        "local a = subagent.start{kind=\"code\", task=\"Impl\"," ++
        " query_skip=\"test\", worktree=false}\n" ++
        "local wa = wait{runs={a.run}}\n" ++
        "if wa.runs[1].result == 'changes' then subagent.start{kind=\"fix\", task=\"Fix\"," ++
        " query_skip=\"test\", worktree=false} end\n" ++
        "return wa.runs[1].result";
    const br_args = try std.json.Stringify.valueAlloc(arena, .{
        .action = "start",
        .name = "branch-wf",
        .code = br_code,
    }, .{});
    const br = try call_with_host(&host, &main, arena, .workflow, br_args);
    const br_row = try workflow_run_of(arena, host.db, br.details_json);
    const br_c1 = (try db_module.run_load_children(host.db, arena, br_row.id))[0];
    const br_idx = host.scheduler.actor.find(br_c1.id).?;
    try host.scheduler.send(.{ .report = .{ .run = br_idx, .status = .pass } });
    try host.scheduler.send(.{ .turn_ended = .{ .run = br_idx, .end = .{ .done = "ok" } } });
    try testing.expectEqual(planner.Work.none, try planner.open_work(main.planner_db, "s_wf_plan"));
    const br_plan = (try planner.load(main.planner_db, arena, br_row.plan)) orelse
        return error.TestUnexpectedResult;
    try testing.expectEqual(planner.StepState.done, br_plan.steps[0].state);
    try testing.expectEqual(planner.StepState.skipped, br_plan.steps[1].state);
}

test "done auto-fill: minimal done fills checks, red_green, git, not_checked" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const red_green = @import("../subagent/red_green.zig");

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var system_clock: clock_module.SystemClock = .init(io);

    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    // Create a fix lane with named accept checks.
    const fix_draft: run_module.Run = blk: {
        var r: run_module.Run = .{ .kind = .fix, .role = .subagent };
        errdefer r.deinit(gpa);
        try r.set(gpa, "id", "yw_autofill");
        try r.set(gpa, "parent", "sup:s_af");
        try r.set(gpa, "task", "fix parser");
        try r.set(gpa, "wt_path", tree);
        try r.set(gpa, "wt_base", "main");
        try r.set(gpa, "accept_checks", "[\"zig build check\",\"zig build gui_test\"]");
        break :blk r;
    };
    _ = try host.scheduler.start(fix_draft);

    var coord: Coordination = undefined;
    try coord.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "yw_autofill", .session = "s_af", .cwd = tree, .role = .subagent },
        .reply_timeout_ms = 10_000,
    });
    defer coord.deinit();

    // 1. Without any records, minimal done{} refuses and names the exact call to create the record.
    const no_rec = try call_with_host(
        &host,
        &coord,
        arena,
        .done,
        "{\"status\":\"pass\",\"summary\":\"fixed parser\"}",
    );
    try testing.expect(no_rec.failed);
    try testing.expect(std.mem.find(u8, no_rec.text, "zig build check") != null);

    // 2. Record a red test before fix, a check, and a green test at current tree state.
    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(host.db, arena, "yw_autofill", 1000, .{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none '-Dfilter=parser handles empty'",
        .names = &.{"parser handles empty"},
        .state = "oldbase0000",
        .ok = false,
        .exit = 1,
        .failed = &.{"parser.parser handles empty"},
    });
    try red_green.save(host.db, arena, "yw_autofill", 1001, .{
        .kind = .check,
        .cmd = "zig build check -Dui=none",
        .state = now_state,
        .ok = true,
        .exit = 0,
    });
    try red_green.save(host.db, arena, "yw_autofill", 1002, .{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none '-Dfilter=parser handles empty'",
        .names = &.{"parser handles empty"},
        .state = now_state,
        .ok = true,
        .exit = 0,
        .passed = 1,
    });

    // 3. Minimal done{status="pass", summary="fixed parser"} succeeds!
    const ok_res = try call_with_host(
        &host,
        &coord,
        arena,
        .done,
        "{\"status\":\"pass\",\"summary\":\"fixed parser\"}",
    );
    errdefer std.debug.print("auto-fill done failed: {s}\n", .{ok_res.text});
    try testing.expect(!ok_res.failed);
    const parsed = try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        ok_res.details_json,
        .{},
    );
    const obj = parsed.object;
    try testing.expectEqual(@as(usize, 2), obj.get("checks").?.array.items.len);
    try testing.expectEqual(@as(usize, 1), obj.get("red_green").?.array.items.len);
    try testing.expectEqualStrings(
        "verified",
        obj.get("red_green").?.array.items[0].object.get("verdict").?.string,
    );
    try testing.expectEqual(@as(usize, 1), obj.get("not_checked").?.array.items.len);
    try testing.expectEqualStrings(
        "zig build gui_test",
        obj.get("not_checked").?.array.items[0].string,
    );
    try testing.expect(obj.get("sha").?.string.len > 0);
    try testing.expect(obj.get("result").?.object.get("files").?.array.items.len > 0);

    // 4. Explicit fields override host-filled values.
    const override_res = try call_with_host(
        &host,
        &coord,
        arena,
        .done,
        "{\"status\":\"pass\",\"summary\":\"fixed parser\",\"cause\":\"explicit cause\"," ++
            "\"checks\":[{\"cmd\":\"custom check\",\"exit\":0}],\"not_checked\":[\"manual gap\"]}",
    );
    try testing.expect(!override_res.failed);
    const ov = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        override_res.details_json,
        .{},
    )).object;
    try testing.expectEqual(@as(usize, 1), ov.get("checks").?.array.items.len);
    try testing.expectEqualStrings(
        "custom check",
        ov.get("checks").?.array.items[0].object.get("cmd").?.string,
    );
    try testing.expectEqual(@as(usize, 1), ov.get("not_checked").?.array.items.len);
    try testing.expectEqualStrings(
        "manual gap",
        ov.get("not_checked").?.array.items[0].string,
    );
}

test "deliver parity: omitted verb on standalone inline stage infers verb and auto-fills host" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const red_green = @import("../subagent/red_green.zig");

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var clock: clock_module.FakeClock = .{ .wall = 6000 };
    var stop: std.atomic.Value(bool) = .init(false);

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_del_auto", .session = "s_del_auto", .cwd = tree, .role = .main },
    });
    defer main_coord.deinit();

    // 1. Omitted verb with no open stage returns a clear refusal.
    const no_open = try main_coord.deliver(
        arena,
        "{\"status\":\"pass\",\"summary\":\"nothing open\"}",
        &stop,
    );
    try testing.expect(no_open.failed);
    try testing.expect(std.mem.find(u8, no_open.text, "no open inline stage") != null);

    // 2. Open an inline code stage, record a check and a skipped step, then omit verb and checks.
    try testing.expect((try main_coord.open_inline_stage(arena, .code)) == null);
    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(main_coord.db, arena, "sup:s_del_auto", 6001, .{
        .kind = .check,
        .cmd = "zig build check -Dui=none",
        .state = now_state,
        .ok = true,
        .exit = 0,
    });
    try red_green.save(main_coord.db, arena, "sup:s_del_auto", 6002, .{
        .kind = .step,
        .cmd = "zig build gui_test",
        .state = now_state,
        .ok = false,
        .exit = 0,
        .ran = false,
        .from_steps = true,
    });

    // Explicit mismatched verb is still refused.
    const wrong_verb = try main_coord.deliver(
        arena,
        "{\"verb\":\"fix\",\"status\":\"pass\",\"summary\":\"wrong\"}",
        &stop,
    );
    try testing.expect(wrong_verb.failed);
    try testing.expect(std.mem.find(u8, wrong_verb.text, "open inline stage is \"code\"") != null);

    // Omitted verb succeeds and host-fills checks, git facts, and not_checked.
    const ok_res = try main_coord.deliver(
        arena,
        "{\"status\":\"pass\",\"summary\":\"implemented feature\"}",
        &stop,
    );
    errdefer std.debug.print("standalone deliver failed: {s}\n", .{ok_res.text});
    try testing.expect(!ok_res.failed);
    const obj = (try std.json.parseFromSliceLeaky(
        std.json.Value,
        arena,
        ok_res.details_json,
        .{},
    )).object;
    try testing.expectEqualStrings("code", obj.get("kind").?.string);
    try testing.expectEqualStrings("pass", obj.get("status").?.string);
    try testing.expectEqualStrings("implemented feature", obj.get("summary").?.string);
    try testing.expectEqual(@as(usize, 1), obj.get("checks").?.array.items.len);
    try testing.expectEqualStrings(
        "zig build check -Dui=none",
        obj.get("checks").?.array.items[0].object.get("cmd").?.string,
    );
    try testing.expectEqual(@as(usize, 1), obj.get("not_checked").?.array.items.len);
    try testing.expectEqualStrings(
        "zig build gui_test",
        obj.get("not_checked").?.array.items[0].string,
    );
    try testing.expect(obj.get("sha").?.string.len > 0);
}

test "deliver parity: inline workflow stage infers omitted verb and journals host-enriched result" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const red_green = @import("../subagent/red_green.zig");

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var system_clock: clock_module.SystemClock = .init(io);

    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_wf_del", .session = "s_wf_del", .cwd = tree, .role = .main },
        .reply_timeout_ms = 10_000,
    });
    defer main_coord.deinit();

    const wf_code =
        "local s = subagent.start{kind=\"code\", task=\"implement\"}\n" ++
        "local r = subagent.start{kind=\"review\", task=\"review \" .. s.custom_tag}\n" ++
        "local has_sha = (s.sha and #s.sha > 0) and \"yes\" or \"no\"\n" ++
        "local has_file = (s.files and #s.files > 0) and \"yes\" or \"no\"\n" ++
        "return s.checks[1].cmd .. \"|\" .. s.not_checked[1] .. \"|\" .. " ++
        "s.red_green[1].verdict .. \"|\" .. has_sha .. \"|\" .. has_file .. \"|\" .. " ++
        "s.custom_tag .. \"|\" .. r.verdict";
    const start_args = try std.json.Stringify.valueAlloc(arena, .{
        .action = "run",
        .@"inline" = true,
        .code = wf_code,
    }, .{});
    const stage1 = try call_with_host(&host, &main_coord, arena, .workflow, start_args);
    errdefer std.debug.print("workflow start failed: {s}\n", .{stage1.text});
    try testing.expect(!stage1.failed);
    try testing.expect(std.mem.find(u8, stage1.text, "stage 1 (code): implement") != null);

    // Record red test before fix, passing check, green test at HEAD, and a skipped step.
    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(host.db, arena, "sup:s_wf_del", 7000, .{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none '-Dfilter=deliver_wf'",
        .names = &.{"deliver_wf"},
        .state = "oldbase0000",
        .ok = false,
        .exit = 1,
        .failed = &.{"runner.deliver_wf"},
    });
    try red_green.save(host.db, arena, "sup:s_wf_del", 7001, .{
        .kind = .check,
        .cmd = "zig build check -Dui=none",
        .state = now_state,
        .ok = true,
        .exit = 0,
    });
    try red_green.save(host.db, arena, "sup:s_wf_del", 7002, .{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none '-Dfilter=deliver_wf'",
        .names = &.{"deliver_wf"},
        .state = now_state,
        .ok = true,
        .exit = 0,
        .passed = 1,
    });
    try red_green.save(host.db, arena, "sup:s_wf_del", 7003, .{
        .kind = .step,
        .cmd = "zig build gui_test",
        .state = now_state,
        .ok = false,
        .exit = 0,
        .ran = false,
        .from_steps = true,
    });

    // Explicit wrong verb on workflow stage refuses with echo-back showing open stage verb.
    const wrong_wf_verb = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"verb\":\"review\",\"status\":\"pass\",\"summary\":\"coded it\"}",
    );
    try testing.expect(wrong_wf_verb.failed);
    try testing.expect(
        std.mem.find(u8, wrong_wf_verb.text, "open inline stage is \"code\"") != null,
    );
    try testing.expect(std.mem.find(
        u8,
        wrong_wf_verb.text,
        "Form: deliver{verb=\"code\", status=\"pass\", summary=\"coded it\"",
    ) != null);

    // Deliver stage 1 with omitted verb and custom result field; host fills checks/git/red_green.
    const stage2 = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"status\":\"pass\",\"summary\":\"coded it\",\"result\":{\"custom_tag\":\"ok42\"}}",
    );
    errdefer std.debug.print("workflow stage 1 deliver failed: {s}\n", .{stage2.text});
    try testing.expect(!stage2.failed);
    try testing.expect(std.mem.find(u8, stage2.text, "stage 2 (review): review ok42") != null);

    // Deliver stage 2 with omitted verb as well.
    const finished = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"status\":\"pass\",\"summary\":\"looks good\",\"result\":{\"verdict\":\"approve\"}}",
    );
    errdefer std.debug.print("workflow stage 2 deliver failed: {s}\n", .{finished.text});
    try testing.expect(!finished.failed);
    try testing.expect(std.mem.find(
        u8,
        finished.text,
        "done: zig build check -Dui=none|zig build gui_test|verified|yes|yes|ok42|approve",
    ) != null);
}

test "deliver parity: refusals echo caller values, open stage verb, and missing-field template" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const red_green = @import("../subagent/red_green.zig");

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var clock: clock_module.FakeClock = .{ .wall = 8000 };
    var stop: std.atomic.Value(bool) = .init(false);

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_del_ref", .session = "s_del_ref", .cwd = tree, .role = .main },
    });
    defer main_coord.deinit();
    try testing.expect((try main_coord.open_inline_stage(arena, .fix)) == null);

    // 1. Bad status preserves caller summary, open stage verb, and fix missing-field template.
    const bad_status = try main_coord.deliver(
        arena,
        "{\"status\":\"maybe\",\"summary\":\"fixed parser\"}",
        &stop,
    );
    try testing.expect(bad_status.failed);
    try testing.expect(std.mem.find(
        u8,
        bad_status.text,
        "Form: deliver{verb=\"fix\", status=\"pass\", summary=\"fixed parser\", " ++
            "result={cause=\"...\", red_green={\"pkg.test\"}}",
    ) != null);

    // 2. Missing summary on blocked echoes verb and status="blocked".
    const blocked_no_sum = try main_coord.deliver(
        arena,
        "{\"status\":\"blocked\"}",
        &stop,
    );
    try testing.expect(blocked_no_sum.failed);
    try testing.expect(std.mem.find(
        u8,
        blocked_no_sum.text,
        "Form: deliver{verb=\"fix\", status=\"blocked\", summary=\"...\", " ++
            "result={cause=\"...\", red_green={\"pkg.test\"}}",
    ) != null);

    // 3. Non-table result echoes caller values and open stage verb.
    const bad_result = try main_coord.deliver(
        arena,
        "{\"status\":\"pass\",\"summary\":\"fixed parser\",\"result\":\"oops\"}",
        &stop,
    );
    try testing.expect(bad_result.failed);
    try testing.expect(std.mem.find(
        u8,
        bad_result.text,
        "Form: deliver{verb=\"fix\", status=\"pass\", summary=\"fixed parser\", " ++
            "result={cause=\"...\", red_green={\"pkg.test\"}}",
    ) != null);

    // 4. Invalid verb while stage is open echoes open stage verb and caller values.
    const bad_verb = try main_coord.deliver(
        arena,
        "{\"verb\":\"bogus\",\"status\":\"pass\",\"summary\":\"fixed parser\"}",
        &stop,
    );
    try testing.expect(bad_verb.failed);
    try testing.expect(std.mem.find(
        u8,
        bad_verb.text,
        "Form: deliver{verb=\"fix\", status=\"pass\", summary=\"fixed parser\", " ++
            "result={cause=\"...\", red_green={\"pkg.test\"}}",
    ) != null);

    // 5. Missing typed pass field with recorded check echoes checks, summary, verb, and template.
    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(main_coord.db, arena, "sup:s_del_ref", 8001, .{
        .kind = .check,
        .cmd = "zig build check -Dui=none",
        .state = now_state,
        .ok = true,
        .exit = 0,
    });
    const missing_cause = try main_coord.deliver(
        arena,
        "{\"status\":\"pass\",\"summary\":\"fixed parser\"}",
        &stop,
    );
    try testing.expect(missing_cause.failed);
    try testing.expect(std.mem.find(
        u8,
        missing_cause.text,
        "Form: deliver{verb=\"fix\", status=\"pass\", summary=\"fixed parser\", " ++
            "result={cause=\"...\", red_green={\"pkg.test\"}}, " ++
            "checks={{cmd=\"zig build check -Dui=none\", exit=0}}}",
    ) != null);

    // 6. Non-pass invalid verdict refusals for review and eval echo caller status via refusal_form.
    const close_fix = try main_coord.deliver(
        arena,
        "{\"status\":\"blocked\",\"summary\":\"closing fix stage\"}",
        &stop,
    );
    try testing.expect(!close_fix.failed);

    try testing.expect((try main_coord.open_inline_stage(arena, .review)) == null);
    const bad_review_verdict = try main_coord.deliver(
        arena,
        "{\"status\":\"issues\",\"summary\":\"partial review\",\"verdict\":\"bogus\"}",
        &stop,
    );
    try testing.expect(bad_review_verdict.failed);
    try testing.expect(std.mem.find(
        u8,
        bad_review_verdict.text,
        "Form: deliver{verb=\"review\", status=\"issues\", summary=\"partial review\", " ++
            "result={verdict=\"approve\"|\"changes\"}",
    ) != null);
    const close_review = try main_coord.deliver(
        arena,
        "{\"status\":\"blocked\",\"summary\":\"closing review stage\"}",
        &stop,
    );
    try testing.expect(!close_review.failed);

    try testing.expect((try main_coord.open_inline_stage(arena, .eval)) == null);
    const bad_eval_verdict = try main_coord.deliver(
        arena,
        "{\"status\":\"issues\",\"summary\":\"partial eval\",\"verdict\":\"bogus\"}",
        &stop,
    );
    try testing.expect(bad_eval_verdict.failed);
    try testing.expect(std.mem.find(
        u8,
        bad_eval_verdict.text,
        "Form: deliver{verb=\"eval\", status=\"issues\", summary=\"partial eval\", " ++
            "result={verdict=\"pass\"|\"fail\", criteria=",
    ) != null);
}

const EmptyCatalog = struct {
    fn catalog() @import("../codemode/catalog.zig").Catalog {
        const S = struct {
            const C = @import("../codemode/catalog.zig");
            fn list(_: *anyopaque) []const C.Tool {
                return &.{};
            }
            fn start(
                _: *anyopaque,
                _: []const u8,
                _: []const u8,
                _: C.StartOptions,
                _: *const std.atomic.Value(bool),
            ) C.StartError!C.CallId {
                return error.UnknownTool;
            }
            fn wait(_: *anyopaque, _: C.CallId, _: std.mem.Allocator) error{OutOfMemory}!C.Result {
                return .{ .text = "" };
            }
            var dummy: u8 = 0;
            const vtable: C.Catalog.VTable = .{ .list = list, .start = start, .wait = wait };
        };
        return .{ .context = @ptrCast(&S.dummy), .vtable = &S.vtable };
    }
};

test "deliver parity: multiple open inline workflows route by verb and refuse invalid" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const red_green = @import("../subagent/red_green.zig");

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var system_clock: clock_module.SystemClock = .init(io);

    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_wf_multi", .session = "s_wf_multi", .cwd = tree, .role = .main },
        .reply_timeout_ms = 10_000,
    });
    defer main_coord.deinit();

    // Open workflow A on `code` and workflow B on `review`.
    const wf_a_args = try std.json.Stringify.valueAlloc(arena, .{
        .action = "run",
        .@"inline" = true,
        .code = "local s = subagent.start{kind=\"code\", task=\"code A\"}\n" ++
            "return \"A:\" .. s.summary",
    }, .{});
    const wf_a = try call_with_host(&host, &main_coord, arena, .workflow, wf_a_args);
    try testing.expect(!wf_a.failed);
    try testing.expect(std.mem.find(u8, wf_a.text, "stage 1 (code): code A") != null);

    const wf_b_args = try std.json.Stringify.valueAlloc(arena, .{
        .action = "run",
        .@"inline" = true,
        .code = "local r = subagent.start{kind=\"review\", task=\"review B\"}\n" ++
            "return \"B:\" .. r.verdict",
    }, .{});
    const wf_b = try call_with_host(&host, &main_coord, arena, .workflow, wf_b_args);
    try testing.expect(!wf_b.failed);
    try testing.expect(std.mem.find(u8, wf_b.text, "stage 1 (review): review B") != null);

    // 1. Omitted verb refuses because multiple inline workflow stages are open.
    const omitted = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"status\":\"pass\",\"summary\":\"ambiguous\"}",
    );
    try testing.expect(omitted.failed);
    try testing.expect(
        std.mem.find(u8, omitted.text, "multiple inline workflow stages are open") != null,
    );

    // 2. Invalid verb falls back to DELIVER_FORM instead of echoing workflow A's verb.
    const bad_verb = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"verb\":\"bogus\",\"status\":\"pass\",\"summary\":\"oops\"}",
    );
    try testing.expect(bad_verb.failed);
    try testing.expect(
        std.mem.find(u8, bad_verb.text, "Form: deliver{verb=\"code\"|\"fix\"|") != null,
    );
    try testing.expect(
        std.mem.find(u8, bad_verb.text, "Form: deliver{verb=\"code\", status=") == null,
    );

    // 3. Valid verb matching 0 open stages refuses clearly.
    const no_match = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"verb\":\"fix\",\"status\":\"pass\",\"summary\":\"wrong verb\"}",
    );
    try testing.expect(no_match.failed);
    try testing.expect(
        std.mem.find(u8, no_match.text, "no open inline workflow stage for verb \"fix\"") != null,
    );

    // 4. verb="review" routes cleanly to workflow B (the second open workflow).
    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(host.db, arena, "sup:s_wf_multi", 8201, .{
        .kind = .check,
        .cmd = "zig build check -Dui=none",
        .state = now_state,
        .ok = true,
        .exit = 0,
    });
    const done_b = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"verb\":\"review\",\"status\":\"pass\",\"summary\":\"looks good\"," ++
            "\"result\":{\"verdict\":\"approve\"}}",
    );
    errdefer std.debug.print("deliver workflow B failed: {s}\n", .{done_b.text});
    try testing.expect(!done_b.failed);
    try testing.expect(std.mem.find(u8, done_b.text, "done: B:approve") != null);

    // 5. Only workflow A remains open; omitted verb now delivers cleanly to workflow A.
    const done_a = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"status\":\"pass\",\"summary\":\"coded A\"}",
    );
    errdefer std.debug.print("deliver workflow A failed: {s}\n", .{done_a.text});
    try testing.expect(!done_a.failed);
    try testing.expect(std.mem.find(u8, done_a.text, "done: A:coded A") != null);

    // 6. Two open workflows on the same verb refuse clearly as ambiguous.
    const wf_c = try call_with_host(&host, &main_coord, arena, .workflow, wf_a_args);
    try testing.expect(!wf_c.failed);
    const wf_d = try call_with_host(&host, &main_coord, arena, .workflow, wf_a_args);
    try testing.expect(!wf_d.failed);
    const dup_verb = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"verb\":\"code\",\"status\":\"pass\",\"summary\":\"which one\"}",
    );
    try testing.expect(dup_verb.failed);
    try testing.expect(std.mem.find(
        u8,
        dup_verb.text,
        "2 open inline workflow stages match verb \"code\"",
    ) != null);
}

test "deliver parity: host-enriched typed result fields win over conflicting raw args.result" {
    // skip: requires POSIX (not supported on Windows), as the done{} fixture above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = try git_facts.test_repo(arena, io, &tmp);
    const red_green = @import("../subagent/red_green.zig");

    var project_buffer: [256]u8 = undefined;
    const tmp_dir = ".zig-cache/tmp/{s}/";
    const sub = .{&tmp.sub_path};
    const project_db = try std.mem.printSentinel(&project_buffer, tmp_dir ++ "project.db", sub, 0);
    var planner_buffer: [256]u8 = undefined;
    const planner_db = try std.mem.printSentinel(&planner_buffer, tmp_dir ++ "planner.db", sub, 0);
    var system_clock: clock_module.SystemClock = .init(io);

    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, system_clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, system_clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db,
        .caller = .{ .id = "sup:s_wf_prio", .session = "s_wf_prio", .cwd = tree, .role = .main },
        .reply_timeout_ms = 10_000,
    });
    defer main_coord.deinit();

    const wf_code =
        "local s = subagent.start{kind=\"code\", task=\"implement\"}\n" ++
        "local r = subagent.start{kind=\"review\", task=\"review\"}\n" ++
        "local commit_ok = (s.commit == s.sha and s.commit ~= \"0000000fake\")" ++
        " and \"ok\" or s.commit\n" ++
        "local file_ok = (s.files[1] ~= \"bogus.zig\") and \"ok\" or s.files[1]\n" ++
        "return commit_ok .. \"|\" .. file_ok .. \"|\" .. s.tests[1].name .. \"|\" .. " ++
        "s.custom_tag .. \"|\" .. r.verdict .. \"|\" .. r.review_tag";
    const start_args = try std.json.Stringify.valueAlloc(arena, .{
        .action = "run",
        .@"inline" = true,
        .code = wf_code,
    }, .{});
    const stage1 = try call_with_host(&host, &main_coord, arena, .workflow, start_args);
    try testing.expect(!stage1.failed);

    const now_state = try red_green.tree_state(arena, io, tree);
    try red_green.save(host.db, arena, "sup:s_wf_prio", 8300, .{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none '-Dfilter=host_wins'",
        .names = &.{"host_wins"},
        .state = "oldbase0000",
        .ok = false,
        .exit = 1,
        .failed = &.{"runner.host_wins"},
    });
    try red_green.save(host.db, arena, "sup:s_wf_prio", 8301, .{
        .kind = .check,
        .cmd = "zig build check -Dui=none",
        .state = now_state,
        .ok = true,
        .exit = 0,
    });
    try red_green.save(host.db, arena, "sup:s_wf_prio", 8302, .{
        .kind = .tests,
        .cmd = "zig build test_server -Dui=none '-Dfilter=host_wins'",
        .names = &.{"host_wins"},
        .state = now_state,
        .ok = true,
        .exit = 0,
        .passed = 1,
    });

    // Pass conflicting commit/files/tests in args.result alongside custom_tag.
    const stage2 = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"status\":\"pass\",\"summary\":\"coded it\",\"result\":{" ++
            "\"commit\":\"0000000fake\",\"files\":[\"bogus.zig\"]," ++
            "\"tests\":[{\"name\":\"fake.test\",\"green\":false}],\"custom_tag\":\"keep_me\"}}",
    );
    errdefer std.debug.print("stage 1 deliver failed: {s}\n", .{stage2.text});
    try testing.expect(!stage2.failed);

    // Pass unnormalized whitespace verdict alongside custom review_tag; normalized typed wins.
    const finished = try deliver_with_host(
        &host,
        &main_coord,
        arena,
        "{\"status\":\"pass\",\"summary\":\"reviewed\",\"result\":{" ++
            "\"verdict\":\"  approve  \",\"review_tag\":\"rev99\"}}",
    );
    errdefer std.debug.print("stage 2 deliver failed: {s}\n", .{finished.text});
    try testing.expect(!finished.failed);
    try testing.expect(std.mem.find(
        u8,
        finished.text,
        "done: ok|ok|runner.host_wins|keep_me|approve|rev99",
    ) != null);
}

test "workflow 3-tier resolution: user tier, project override, fail-closed, and listing" {
    // skip: requires POSIX (not supported on Windows), as the host fixtures above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try tmp.dir.createDirPath(io, "ws/.ymir/workflows");
    try tmp.dir.createDirPath(io, "home/.ymir/workflows");
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.ymir/workflows/user_ship.lua",
        .data = "return 'from user'\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.ymir/workflows/override_me.lua",
        .data = "return 'user version'\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/.ymir/workflows/override_me.lua",
        .data = "return 'project version'\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.ymir/workflows/broken_proj.lua",
        .data = "return 'valid user fallback'\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ws/.ymir/workflows/broken_proj.lua",
        .data = "local syntax_err =",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "home/.ymir/workflows/docs.lua",
        .data = "function bad_user(",
    });

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const ws = try tmp.dir.realPathFileAlloc(io, "ws", arena);
    const home = try tmp.dir.realPathFileAlloc(io, "home", arena);
    const project_db = try std.fs.path.joinZ(arena, &.{ base, "project.db" });
    const planner_db_path = try std.fs.path.joinZ(arena, &.{ base, "planner.db" });

    var clock: clock_module.FakeClock = .{ .wall = 50_000 };
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
        .state_root = base,
        .project_root = ws,
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = ws,
        .home = home,
        .caller = .{ .id = "sup:s_wf_3tier", .session = "s_wf_3tier", .cwd = ws, .role = .main },
        .reply_timeout_ms = 2_000,
    });
    defer main_coord.deinit();

    // 1. Resolves `<home>/.ymir/workflows/user_ship.lua` when absent in project.
    const r_user = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"name\":\"user_ship\"}",
    );
    try testing.expect(!r_user.failed);
    const user_row = try workflow_run_of(arena, host.db, r_user.details_json);
    try testing.expectEqualStrings("~/.ymir/workflows/user_ship.lua", user_row.workflow_path);
    try testing.expectEqualStrings("return 'from user'\n", user_row.workflow_code);

    // 2. Project workflow overrides user workflow of the same name.
    const r_proj = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"name\":\"override_me\"}",
    );
    try testing.expect(!r_proj.failed);
    const proj_row = try workflow_run_of(arena, host.db, r_proj.details_json);
    try testing.expectEqualStrings(".ymir/workflows/override_me.lua", proj_row.workflow_path);
    try testing.expectEqualStrings("return 'project version'\n", proj_row.workflow_code);

    // 3. Broken project file fails closed without falling back to valid user file.
    const r_broken_proj = try main_coord.workflow_call(
        arena,
        "{\"action\":\"start\",\"name\":\"broken_proj\"}",
    );
    try testing.expect(r_broken_proj.failed);

    // 4. Broken user file fails closed without falling back to native `docs`.
    const r_broken_user = try main_coord.workflow_call(
        arena,
        "{\"action\":\"start\",\"name\":\"docs\"}",
    );
    try testing.expect(r_broken_user.failed);
    try testing.expect(std.mem.find(u8, r_broken_user.text, "built-in native") == null);

    // 5. Built-in native name without project/user override dispatches Tier 3 native workflow.
    const r_native = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"name\":\"lane\",\"args\":{\"task\":\"tier3 lane task\"}}",
    );
    try testing.expect(!r_native.failed);
    const bundled_row = try workflow_run_of(arena, host.db, r_native.details_json);
    try testing.expect(bundled_row.workflow_code.len > 0);
    try testing.expectEqualStrings("lane", bundled_row.workflow_name);

    // 6. Unknown name lists available workflows across project, user, and built-in native tiers.
    const r_unknown = try main_coord.workflow_call(
        arena,
        "{\"action\":\"start\",\"name\":\"no_such_wf\"}",
    );
    try testing.expect(r_unknown.failed);
    try testing.expect(std.mem.find(u8, r_unknown.text, ".ymir/workflows/") != null);
    try testing.expect(std.mem.find(u8, r_unknown.text, "~/.ymir/workflows/") != null);
    try testing.expect(std.mem.find(u8, r_unknown.text, "override_me") != null);
    try testing.expect(std.mem.find(u8, r_unknown.text, "user_ship") != null);
    try testing.expect(std.mem.find(u8, r_unknown.text, "lane") != null);
    try testing.expect(std.mem.find(u8, r_unknown.text, "docs") != null);
}

test "coordination bundled .zon workflow: starts compiled lua and allows patch" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project_db = try std.fs.path.joinZ(arena, &.{ base, "project.db" });
    const planner_db_path = try std.fs.path.joinZ(arena, &.{ base, "planner.db" });

    var clock: clock_module.FakeClock = .{ .wall = 60_000 };
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
        .state_root = base,
        .project_root = base,
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = base,
        .caller = .{ .id = "sup:s_nw_val", .session = "s_nw_val", .cwd = base, .role = .main },
        .reply_timeout_ms = 2_000,
    });
    defer main_coord.deinit();

    const Refused = struct { args: []const u8, why: []const u8, contract: bool = true };
    const call_text = "call: workflow.start{name=\"solo\"";
    for ([_]Refused{
        .{ .args = "{\"task\":\"x\",\"sync\":1}", .why = "undeclared argument \"sync\" (declared" },
        .{ .args = "{}", .why = "missing required input \"task\"" },
        .{
            .args = "{\"task\":\"x\",\"_inherited\":true}",
            .why = "undeclared argument \"_inherited\"",
        },
        .{
            .args = "{\"task\":\"x\",\"effort\":\"most\"}",
            .why = "effort must",
            .contract = false,
        },
    }) |case| {
        const call = try arena.print(
            "{{\"action\":\"start\",\"name\":\"solo\",\"args\":{s}}}",
            .{case.args},
        );
        const result = try main_coord.workflow_call(arena, call);
        try testing.expect(result.failed);
        try testing.expect(std.mem.find(u8, result.text, case.why) != null);
        try testing.expectEqual(case.contract, std.mem.find(u8, result.text, call_text) != null);
    }
    try testing.expectEqual(0, host.scheduler.actor.entries.items.len);
    const one = try main_coord.workflow_call(arena, "{\"action\":\"catalog\",\"match\":\"solo\"}");
    try testing.expect(std.mem.find(u8, one.text, call_text) != null);

    // Lua text of a caller is no query.
    const with_text = try main_coord.workflow_call(
        arena,
        "{\"action\":\"start\",\"name\":\"solo\",\"args\":{\"task\":\"x\"}," ++
            "\"context\":\"[{\\\"key\\\":\\\"n\\\",\\\"source\\\":\\\"msg{}\\\"}]\"}",
    );
    try testing.expect(with_text.failed);
    try testing.expectEqual(0, host.scheduler.actor.entries.items.len);

    const r_start = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"name\":\"solo\",\"args\":{\"task\":\"build feature\"}," ++
            "\"context\":\"[{\\\"key\\\":\\\"n\\\",\\\"value\\\":\\\"1\\\"}]\"}",
    );
    try testing.expect(!r_start.failed);
    const wf_row = try workflow_run_of(arena, host.db, r_start.details_json);
    // An agent of the workflow, or of a workflow inside it, finds the context in this row.
    const workflow_context = @import("../subagent/workflow_context.zig");
    const stage: run_module.Run = .{ .id = "yw_stage", .workflow_id = wf_row.id };
    try testing.expectEqualStrings(
        "[{\"key\":\"n\",\"value\":\"1\"}]",
        try workflow_context.of_run(arena, host.db, stage),
    );
    try testing.expectEqualStrings("solo", wf_row.workflow_name);
    try testing.expect(wf_row.workflow_code.len > 0);

    // A `.zon` path gets the same compile and contract, and the receipt names the chosen model.
    try tmp.dir.createDirPath(io, "flows");
    const source = @import("../workflow/bundled.zig").lookup("solo").?.source;
    try tmp.dir.writeFile(io, .{ .sub_path = "flows/mine.zon", .data = source });
    const Catalog = struct {
        fn models(
            _: *anyopaque,
            _: std.mem.Allocator,
        ) error{OutOfMemory}![]const agent_module.Model {
            return &.{.{ .provider = "claude-subscription", .id = "claude-opus-5-6" }};
        }
    };
    var fake: agent_module.FakeAgent = .init(gpa);
    defer fake.deinit();
    var vtable = fake.agent().vtable.*;
    vtable.models = Catalog.models;
    main_coord.agent = .{ .context = &fake, .vtable = &vtable };
    const r_refused = try main_coord.workflow_call(
        arena,
        "{\"action\":\"start\",\"path\":\"flows/mine.zon\",\"args\":{}}",
    );
    try testing.expect(r_refused.failed);
    const path_call = "call: workflow.start{path=\"flows/mine.zon\", args={task=";
    try testing.expect(std.mem.find(u8, r_refused.text, path_call) != null);
    const r_path = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"path\":\"flows/mine.zon\",\"model\":\"opus 5.6\"," ++
            "\"args\":{\"task\":\"x\"}}",
    );
    errdefer std.debug.print("{s}\n", .{r_path.text});
    try testing.expect(!r_path.failed);
    const chosen = "(workflow, model claude-subscription/claude-opus-5-6)";
    try testing.expect(std.mem.find(u8, r_path.text, chosen) != null);
}

test "coordination workflow: short model name requests settled models while full id uses cached" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project_db = try std.fs.path.joinZ(arena, &.{ base, "project.db" });
    const planner_db_path = try std.fs.path.joinZ(arena, &.{ base, "planner.db" });
    var clock: clock_module.FakeClock = .{ .wall = 60_000 };
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
        .state_root = base,
        .project_root = base,
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = base,
        .caller = .{ .id = "sup:s_settled", .session = "s_settled", .cwd = base, .role = .main },
        .reply_timeout_ms = 2_000,
    });
    defer main_coord.deinit();
    const ModeProbe = struct {
        last_mode: ?agent_module.ModelQueryMode = null,

        fn stats(_: *anyopaque) agent_module.Stats {
            return .{};
        }

        fn models_with_mode(
            ctx: *anyopaque,
            _: std.mem.Allocator,
            mode: agent_module.ModelQueryMode,
        ) error{OutOfMemory}![]const agent_module.Model {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.last_mode = mode;
            return switch (mode) {
                .cached => &.{.{
                    .provider = "claude-code",
                    .id = "sonnet",
                    .origin = .seed,
                    .discovery_pending = true,
                }},
                .settled => &.{.{
                    .provider = "claude-code",
                    .id = "claude-opus-5-6",
                    .origin = .live,
                }},
            };
        }
    };
    var probe: ModeProbe = .{};
    var fake: agent_module.FakeAgent = .init(gpa);
    defer fake.deinit();
    var vtable = fake.agent().vtable.*;
    vtable.stats = ModeProbe.stats;
    vtable.models_with_mode = ModeProbe.models_with_mode;
    main_coord.agent = .{ .context = &probe, .vtable = &vtable };

    const r_full = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"name\":\"judge\",\"model\":\"claude-code/claude-opus-5-6\"," ++
            "\"args\":{\"task\":\"full id\"}}",
    );
    errdefer std.debug.print("{s}\n", .{r_full.text});
    try testing.expect(!r_full.failed);
    try testing.expectEqual(agent_module.ModelQueryMode.cached, probe.last_mode);

    probe.last_mode = null;
    const r_short = try call_with_host(
        &host,
        &main_coord,
        arena,
        .workflow,
        "{\"action\":\"start\",\"name\":\"judge\",\"model\":\"opus 5.6\"," ++
            "\"args\":{\"task\":\"short name\"}}",
    );
    errdefer std.debug.print("{s}\n", .{r_short.text});
    try testing.expect(!r_short.failed);
    try testing.expectEqual(agent_module.ModelQueryMode.settled, probe.last_mode);
    try testing.expect(std.mem.find(
        u8,
        r_short.text,
        "(workflow judge, model claude-code/claude-opus-5-6)",
    ) != null);
}

test "coordination strategy.resolve: explicit, mapping, needs_skill, unknown, and backward compat" {
    // skip: requires POSIX (not supported on Windows), as the host fixtures above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project_db = try std.fs.path.joinZ(arena, &.{ base, "project.db" });
    const planner_db_path = try std.fs.path.joinZ(arena, &.{ base, "planner.db" });

    var clock: clock_module.FakeClock = .{ .wall = 70_000 };
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
        .state_root = base,
        .project_root = base,
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = base,
        .caller = .{ .id = "sup:s_strat", .session = "s_strat", .cwd = base, .role = .main },
        .reply_timeout_ms = 2_000,
    });
    defer main_coord.deinit();

    // 1. Unconfigured backward compatibility: spawns direct .subagent with no strategy line.
    const r_compat = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"role\":\"subagent\",\"task\":\"legacy direct subagent\"," ++
            "\"kind\":\"code\",\"accept\":[\"zig build check\"],\"query_skip\":\"unit test\"}",
    );
    try testing.expect(!r_compat.failed);
    try testing.expect(std.mem.find(u8, r_compat.text, "strategy ") == null);
    const compat_row = try workflow_run_of(arena, host.db, r_compat.details_json);
    try testing.expectEqual(run_module.Role.subagent, compat_row.role);
    try lane_end(arena, host.db, compat_row);

    // 2. Explicit strategy="plain": starts direct .subagent and includes formatted strategy line.
    const r_plain = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"role\":\"subagent\",\"task\":\"explicit plain task\",\"kind\":\"code\"," ++
            "\"accept\":[\"zig build check\"],\"query_skip\":\"unit test\",\"strategy\":\"plain\"}",
    );
    try testing.expect(!r_plain.failed);
    try testing.expect(std.mem.find(
        u8,
        r_plain.text,
        "strategy plain \xc2\xb7 kind code \xc2\xb7 from strategy=",
    ) != null);
    const plain_row = try workflow_run_of(arena, host.db, r_plain.details_json);
    try testing.expectEqual(run_module.Role.subagent, plain_row.role);
    try lane_end(arena, host.db, plain_row);

    // 3. Explicit strategy="lane": dispatches native .lane workflow with strategy line.
    const r_lane = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"explicit lane task\",\"kind\":\"code\",\"strategy\":\"lane\"}",
    );
    try testing.expect(!r_lane.failed);
    try testing.expect(std.mem.find(
        u8,
        r_lane.text,
        "strategy lane \xc2\xb7 kind code \xc2\xb7 from strategy=",
    ) != null);
    const lane_row = try workflow_run_of(arena, host.db, r_lane.details_json);
    try testing.expectEqual(run_module.Role.workflow, lane_row.role);
    try testing.expectEqualStrings("lane", lane_row.workflow_name);

    // 4. Unknown strategy refuses without starting any run.
    const runs_before_unknown = host.scheduler.actor.entries.items.len;
    const r_unknown = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"bad strat\",\"kind\":\"code\",\"strategy\":\"no_such_strat\"}",
    );
    try testing.expect(r_unknown.failed);
    try testing.expect(std.mem.find(u8, r_unknown.text, "unknown strategy") != null);
    try testing.expectEqual(runs_before_unknown, host.scheduler.actor.entries.items.len);

    // 5. Project/session mapping via settings_stack (session overrides project).
    var stack = settings_layers.empty_stack();
    stack.set(.project, .{ .members = &.{
        .{ .key = "strategies", .value = "{\"code\":\"solo\",\"docs\":\"docs\"}" },
    } });
    stack.set(.session, .{ .members = &.{
        .{ .key = "strategies", .value = "{\"code\":\"lane\"}" },
    } });
    main_coord.settings_stack = &stack;

    const r_mapped = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"mapped session lane\",\"kind\":\"code\"}",
    );
    try testing.expect(!r_mapped.failed);
    try testing.expect(std.mem.find(
        u8,
        r_mapped.text,
        "strategy lane \xc2\xb7 kind code \xc2\xb7 from session mapping",
    ) != null);
    const mapped_row = try workflow_run_of(arena, host.db, r_mapped.details_json);
    try testing.expectEqual(run_module.Role.workflow, mapped_row.role);
    try testing.expectEqualStrings("lane", mapped_row.workflow_name);

    // 6. strategy_skill configured with no mapping for kind -> needs_skill refusal, no run started.
    var skill_stack = settings_layers.empty_stack();
    skill_stack.set(.project, .{ .members = &.{
        .{ .key = "strategy_skill", .value = "\"choose-strategy\"" },
    } });
    main_coord.settings_stack = &skill_stack;

    const runs_before_skill = host.scheduler.actor.entries.items.len;
    const r_skill = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"needs skill choice\",\"kind\":\"design\"}",
    );
    try testing.expect(r_skill.failed);
    try testing.expect(std.mem.find(u8, r_skill.text, "strategy needed") != null);
    try testing.expect(std.mem.find(u8, r_skill.text, "choose-strategy") != null);
    try testing.expectEqual(runs_before_skill, host.scheduler.actor.entries.items.len);
}

test "coordination strategy.resolve: trial alone, unmapped compat, and plain.lua override" {
    // skip: requires POSIX (not supported on Windows), as the host fixtures above.
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const project_db = try std.fs.path.joinZ(arena, &.{ base, "project.db" });
    const planner_db_path = try std.fs.path.joinZ(arena, &.{ base, "planner.db" });

    var clock: clock_module.FakeClock = .{ .wall = 80_000 };
    var refusal: store.Refusal = .{};
    var host: TestHost = .{
        .db = try store.open(.project, project_db, .read_write, &refusal),
        .bell = try Bell.open(io),
    };
    defer host.db.close();
    defer host.bell.close(io);
    try db_module.bell_put(host.db, host.bell.port(), requests.SCHEDULER_BELL, own_pid());
    host.scheduler = .init(gpa, host.db, clock.clock(), .{
        .runners = .{
            .context = &host.context,
            .vtable = &.{ .spawn = TestHost.spawn, .kill = TestHost.kill },
        },
        .preparer = .{ .context = &host.context, .begin_fn = TestHost.begin },
        .ring = .{ .context = &host, .ring_fn = TestHost.ring },
        .state_root = base,
        .project_root = base,
    });
    defer host.scheduler.deinit();

    var main_coord: Coordination = undefined;
    try main_coord.open(gpa, io, clock.clock(), .{
        .project_db = project_db,
        .planner_db = planner_db_path,
        .root = base,
        .caller = .{ .id = "sup:s_strat2", .session = "s_strat2", .cwd = base, .role = .main },
        .reply_timeout_ms = 2_000,
    });
    defer main_coord.deinit();

    // 1. strategy_trial configured alone (no strategies, no strategy_skill) runs strategy.resolve()
    // and enforces explicit > trial > baked_default precedence without incrementing on explicit.
    var trial_stack = settings_layers.empty_stack();
    trial_stack.set(.project, .{ .members = &.{
        .{ .key = "strategy_trial", .value = "{\"code\":{\"candidate\":\"solo\",\"every\":2}}" },
    } });
    main_coord.settings_stack = &trial_stack;

    // Start 1: counter becomes 1 (1 % 2 != 0) -> falls through to baked default .lane.
    const r_t1 = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"trial start 1\",\"kind\":\"code\"}",
    );
    try testing.expect(!r_t1.failed);
    try testing.expect(std.mem.find(
        u8,
        r_t1.text,
        "strategy lane \xc2\xb7 kind code \xc2\xb7 from baked default",
    ) != null);
    const t1_row = try workflow_run_of(arena, host.db, r_t1.details_json);
    try testing.expectEqual(run_module.Role.workflow, t1_row.role);
    try testing.expectEqualStrings("lane", t1_row.workflow_name);

    // Start 2: counter becomes 2 (2 % 2 == 0) -> trial candidate .solo wins.
    const r_t2 = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"trial start 2\",\"kind\":\"code\"}",
    );
    try testing.expect(!r_t2.failed);
    try testing.expect(std.mem.find(
        u8,
        r_t2.text,
        "strategy solo \xc2\xb7 kind code \xc2\xb7 from trial",
    ) != null);
    const t2_row = try workflow_run_of(arena, host.db, r_t2.details_json);
    try testing.expectEqual(run_module.Role.workflow, t2_row.role);
    try testing.expectEqualStrings("solo", t2_row.workflow_name);

    // Explicit strategy="plain" overrides trial and must not increment the trial counter.
    const r_exp = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"role\":\"subagent\",\"task\":\"explicit beats trial\",\"kind\":\"code\"," ++
            "\"accept\":[\"zig build check\"],\"query_skip\":\"unit test\",\"strategy\":\"plain\"}",
    );
    try testing.expect(!r_exp.failed);
    try testing.expect(std.mem.find(
        u8,
        r_exp.text,
        "strategy plain \xc2\xb7 kind code \xc2\xb7 from strategy=",
    ) != null);
    const exp_row = try workflow_run_of(arena, host.db, r_exp.details_json);
    try testing.expectEqual(run_module.Role.subagent, exp_row.role);
    try lane_end(arena, host.db, exp_row);

    // Start 3 (non-explicit): counter becomes 3 (not 4), confirming explicit did not increment it.
    const r_t3 = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"trial start 3\",\"kind\":\"code\"}",
    );
    try testing.expect(!r_t3.failed);
    try testing.expect(std.mem.find(
        u8,
        r_t3.text,
        "strategy lane \xc2\xb7 kind code \xc2\xb7 from baked default",
    ) != null);

    // 2. Unmapped-kind backward compat: mapping `review` must NOT hijack unmapped `code`.
    var review_only_stack = settings_layers.empty_stack();
    review_only_stack.set(.project, .{ .members = &.{
        .{ .key = "strategies", .value = "{\"review\":\"review_panel\"}" },
    } });
    main_coord.settings_stack = &review_only_stack;

    const r_unmapped = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"role\":\"subagent\",\"task\":\"unmapped code stays direct\",\"kind\":\"code\"," ++
            "\"accept\":[\"zig build check\"],\"query_skip\":\"unit test\"}",
    );
    try testing.expect(!r_unmapped.failed);
    try testing.expect(std.mem.find(u8, r_unmapped.text, "strategy ") == null);
    const unmapped_row = try workflow_run_of(arena, host.db, r_unmapped.details_json);
    try testing.expectEqual(run_module.Role.subagent, unmapped_row.role);

    const r_mapped_rev = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"mapped review\",\"kind\":\"review\"," ++
            "\"review_tip\":\"abc123\",\"review_scopes\":[\"policy\",\"tests\"]}",
    );
    try testing.expect(!r_mapped_rev.failed);
    try testing.expect(std.mem.find(
        u8,
        r_mapped_rev.text,
        "strategy review_panel \xc2\xb7 kind review \xc2\xb7 from project mapping",
    ) != null);
    const mapped_rev_row = try workflow_run_of(arena, host.db, r_mapped_rev.details_json);
    try testing.expectEqual(run_module.Role.workflow, mapped_rev_row.role);
    try testing.expectEqualStrings("review_panel", mapped_rev_row.workflow_name);

    // 3. `.ymir/workflows/plain.lua` overrides direct `.plain` and dispatches as Tier 1 workflow.
    main_coord.settings_stack = null;
    try tmp.dir.createDirPath(io, ".ymir/workflows");
    const plain_lua_code = "return \"custom project plain override\"\n";
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/workflows/plain.lua",
        .data = plain_lua_code,
    });

    const r_override = try call_with_host(
        &host,
        &main_coord,
        arena,
        .subagent,
        "{\"task\":\"override plain\",\"kind\":\"code\",\"strategy\":\"plain\"}",
    );
    try testing.expect(!r_override.failed);
    try testing.expect(std.mem.find(
        u8,
        r_override.text,
        "strategy plain \xc2\xb7 kind code \xc2\xb7 from strategy=",
    ) != null);
    const override_row = try workflow_run_of(arena, host.db, r_override.details_json);
    try testing.expectEqual(run_module.Role.workflow, override_row.role);
    try testing.expect(
        std.mem.find(u8, override_row.workflow_code, "custom project plain") != null,
    );
}
test "backend_driver: vt_models_with_mode settled waits for discovery and marks pending seeds" {
    const BackendDriver = @import("backend_driver.zig");
    const model_catalog = @import("../catalog/model_catalog.zig");
    const claude_catalog = @import("claude_catalog.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const catalogs_dir = try tmp.dir.realPathFileAlloc(io, ".", arena);

    var sys_clk = clock_module.SystemClock.init(io);
    const clk = sys_clk.clock();
    var drv = BackendDriver.init(testing.allocator, io, clk, .{
        .product = .@"claude-code",
        .cwd = catalogs_dir,
        .catalogs_dir = catalogs_dir,
        .catalog_settle_timeout_ms = 500,
    });
    defer drv.deinit();

    // Simulate an in-flight catalog refresh that writes claude-code.json shortly after start.
    const Writer = struct {
        io: std.Io,
        dir: []const u8,
        drv: *BackendDriver,
        now_ms: i64,
        failed: std.atomic.Value(bool) = .init(false),

        fn run(self: *@This()) void {
            defer self.drv.catalog_busy.store(false, .release);
            self.io.sleep(.fromMilliseconds(25), .awake) catch {
                self.failed.store(true, .release);
                return;
            };
            var buf_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer buf_arena.deinit();
            const list: model_catalog.List = .{
                .route = claude_catalog.ROUTE,
                .source = .claude_initialize,
                .origin = .live,
                .fetched_ms = self.now_ms,
                .key_tag = model_catalog.key_tag_of(""),
                .entries = &.{
                    .{ .id = "claude-opus-4-6", .name = "Claude Opus 4.6", .window = 200_000 },
                },
            };
            model_catalog.write(self.io, buf_arena.allocator(), self.dir, &list) catch {
                self.failed.store(true, .release);
                return;
            };
        }
    };

    drv.catalog_checked = true;
    drv.catalog_busy.store(true, .release);
    var writer: Writer = .{
        .io = io,
        .dir = catalogs_dir,
        .drv = &drv,
        .now_ms = clk.wall_ms(),
    };
    const thread = try std.Thread.spawn(.{}, Writer.run, .{&writer});
    defer thread.join();

    // Cached query does not wait: returns seed rows marked discovery_pending.
    const agent_iface = drv.agent();
    const cached = try agent_iface.models_with_mode(arena, .cached);
    try testing.expect(cached.len > 0);
    for (cached) |row| {
        try testing.expectEqual(@as(?model_catalog.Origin, .seed), row.origin);
        try testing.expect(row.discovery_pending);
    }

    // Settled query waits in wait_catalog_settled() and returns the newly written live catalog.
    const settled = try agent_iface.models_with_mode(arena, .settled);
    try testing.expect(!writer.failed.load(.acquire));
    try testing.expectEqual(@as(usize, 1), settled.len);
    try testing.expectEqualStrings("claude-opus-4-6", settled[0].id);
    try testing.expectEqual(@as(?model_catalog.Origin, .live), settled[0].origin);
    try testing.expect(!settled[0].discovery_pending);

    // Timeout while busy returns seed rows marked discovery_pending.
    var timeout_tmp = testing.tmpDir(.{});
    defer timeout_tmp.cleanup();
    const empty_dir = try timeout_tmp.dir.realPathFileAlloc(io, ".", arena);
    var slow_drv = BackendDriver.init(testing.allocator, io, clk, .{
        .product = .@"claude-code",
        .cwd = empty_dir,
        .catalogs_dir = empty_dir,
        .catalog_settle_timeout_ms = 20,
    });
    defer slow_drv.deinit();
    slow_drv.catalog_checked = true;
    slow_drv.catalog_busy.store(true, .release);
    const timed_out = try slow_drv.agent().models_with_mode(arena, .settled);
    slow_drv.catalog_busy.store(false, .release);
    try testing.expect(timed_out.len > 0);
    try testing.expectEqual(@as(?model_catalog.Origin, .seed), timed_out[0].origin);
    try testing.expect(timed_out[0].discovery_pending);

    // Settled .not_logged_in empty catalog returns seed rows with discovery_pending = false.
    const unauth_list: model_catalog.List = .{
        .route = claude_catalog.ROUTE,
        .source = .claude_initialize,
        .origin = .seed,
        .fetched_ms = clk.wall_ms(),
        .key_tag = model_catalog.key_tag_of(""),
        .failure = .not_logged_in,
        .failed_ms = clk.wall_ms(),
        .entries = &.{},
    };
    try model_catalog.write(io, arena, empty_dir, &unauth_list);
    const unauth = try slow_drv.agent().models_with_mode(arena, .settled);
    try testing.expect(unauth.len > 0);
    try testing.expectEqual(@as(?model_catalog.Origin, .seed), unauth[0].origin);
    try testing.expect(!unauth[0].discovery_pending);
}
