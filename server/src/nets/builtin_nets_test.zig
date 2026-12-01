//! Parse, canonical round-trip, scenario and crash-recovery tests for the built-in
//! orchestration nets (`docs/nets/lane.md` and `docs/nets/integrate.md`).
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const engine = @import("engine.zig");
const handlers = @import("handlers.zig");
const markdown = @import("markdown.zig");
const store = @import("../store/store.zig");

const LANE_PATH = "docs/nets/lane.md";
const INTEGRATE_PATH = "docs/nets/integrate.md";
const START_MS: i64 = 1_000_000;
const DRIVE_STEPS_MAX: u32 = 200;
const EFFECTS_CAP: usize = 128;
const CRASH_SEQ_MAX: u32 = 128;
const PATH_BUF_BYTES: usize = 256;
const SQL_BUF_BYTES: usize = 384;

const TestDb = struct {
    tmp: testing.TmpDir,
    db: store.Db,

    fn init() !TestDb {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [PATH_BUF_BYTES]u8 = undefined;
        const path = try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/project.db",
            .{&tmp.sub_path},
            0,
        );
        var refusal: store.Refusal = .{};
        return .{ .tmp = tmp, .db = try store.open(.project, path, .read_write, &refusal) };
    }

    fn deinit(t: *TestDb) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

fn read_net(arena: Allocator, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        path,
        arena,
        .limited(markdown.FILE_BYTES_MAX),
    );
}

fn printed(arena: Allocator, net: *const markdown.Net) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try markdown.print(net, &out.writer);
    return out.written();
}

fn start_run(
    arena: Allocator,
    db: store.Db,
    id: []const u8,
    text: []const u8,
    tokens: []const engine.StartToken,
) !engine.Run {
    const result = try engine.start(
        testing.allocator,
        arena,
        db,
        id,
        text,
        tokens,
        "s",
        START_MS,
    );
    return switch (result) {
        .run => |run| run,
        .refused => |refusals| {
            std.debug.print("{d}: {s}\n", .{ refusals[0].line, refusals[0].text });
            return error.TestUnexpectedResult;
        },
        .failed => |message| {
            std.debug.print("{s}\n", .{message});
            return error.TestUnexpectedResult;
        },
    };
}

fn tokens_on(arena: Allocator, run: *const engine.Run, name: []const u8) ![]const []const u8 {
    for (run.net.places, 0..) |place, index| {
        if (std.mem.eql(u8, place.name, name)) {
            return run.place_tokens(arena, @fromBackingInt(@intCast(index)));
        }
    }
    return error.TestUnexpectedResult;
}

const MarkingEntry = struct {
    place: []const u8,
    tokens: []const []const u8,
};

fn snapshot_marking(arena: Allocator, run: *const engine.Run) ![]const MarkingEntry {
    const entries = try arena.alloc(MarkingEntry, run.net.places.len);
    for (run.net.places, 0..) |place, index| {
        const list = try run.place_tokens(arena, @fromBackingInt(@intCast(index)));
        const sorted = try arena.dupe([]const u8, list);
        std.mem.sort([]const u8, sorted, {}, struct {
            fn before(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.before);
        entries[index] = .{ .place = place.name, .tokens = sorted };
    }
    return entries;
}

fn expect_same_marking(want: []const MarkingEntry, got: []const MarkingEntry) !void {
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w.place, g.place);
        try testing.expectEqual(w.tokens.len, g.tokens.len);
        for (w.tokens, g.tokens) |wt, gt| try testing.expectEqualStrings(wt, gt);
    }
}

fn ok_bash(arena: Allocator, branch: []const u8, tip: []const u8) ![]const u8 {
    return engine.res_of_record(arena, .{
        .outcome = .ok,
        .exit_code = 0,
        .branch = branch,
        .tip = tip,
        .dirty = false,
    });
}

fn ok_tests(arena: Allocator, branch: []const u8, tip: []const u8, passed: u32) ![]const u8 {
    return engine.res_of_record(arena, .{
        .outcome = .ok,
        .exit_code = 0,
        .check_kind = .tests,
        .counts = .{ .passed = passed, .failed = 0, .skipped = 0 },
        .branch = branch,
        .tip = tip,
        .dirty = false,
    });
}

fn fail_bash(arena: Allocator, branch: []const u8, tip: []const u8, tail: []const u8) ![]const u8 {
    return engine.res_of_record(arena, .{
        .outcome = .failed,
        .exit_code = 1,
        .branch = branch,
        .tip = tip,
        .dirty = false,
        .tail = tail,
    });
}

fn worker_issues(
    arena: Allocator,
    branch: []const u8,
    tip: []const u8,
    wt: []const u8,
) ![]const u8 {
    return engine.res_of_record(arena, .{
        .outcome = .failed,
        .status = .issues,
        .run = "yw_lane1",
        .branch = branch,
        .tip = tip,
        .dirty = false,
        .worktree = wt,
        .tail = "one failing test",
    });
}

const OpCall = struct {
    transition: []const u8,
    handler: handlers.Handler,
    args: []const u8,
};

const DriveStats = struct {
    calls: std.ArrayList(OpCall) = .empty,
    timers_settled: u32 = 0,

    fn deinit(s: *DriveStats, gpa: Allocator) void {
        s.calls.deinit(gpa);
    }

    fn count(s: *const DriveStats, transition: []const u8) u32 {
        var total: u32 = 0;
        for (s.calls.items) |call| {
            if (std.mem.eql(u8, call.transition, transition)) total += 1;
        }
        return total;
    }

    fn first_index(s: *const DriveStats, transition: []const u8) ?usize {
        for (s.calls.items, 0..) |call, index| {
            if (std.mem.eql(u8, call.transition, transition)) return index;
        }
        return null;
    }
};

const LaneTransition = enum {
    work,
    resume_work,
    inspect_stall,
    escalate_stall,
    run_check,
    run_test,
    run_fmt,
    run_ref_tests,
    report_pass,
    report_blocked,
};

const IntegrateTransition = enum {
    preflight,
    merge_commit,
    check_disk,
    run_gate,
    run_ref_tests,
    publish_ready,
    escalate_user,
};

const MockDriver = union(enum) {
    lane: LaneMock,
    integrate: IntegrateMock,

    fn reply(d: *MockDriver, arena: Allocator, call: OpCall) ![]const u8 {
        return switch (d.*) {
            .lane => |*m| m.reply(arena, call),
            .integrate => |*m| m.reply(arena, call),
        };
    }
};

fn drive_net(
    gpa: Allocator,
    arena: Allocator,
    db: store.Db,
    run: *engine.Run,
    clock: *i64,
    driver: *MockDriver,
    stats: ?*DriveStats,
    effects: ?[]u8,
) !void {
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);
    var steps: u32 = 0;
    while (steps < DRIVE_STEPS_MAX) : (steps += 1) {
        began.clearRetainingCapacity();
        const progress = try engine.round(run, gpa, db, clock.*, &began);
        if (effects) |counts| {
            for (began.items) |number| {
                try testing.expect(number < counts.len);
                counts[number] += 1;
            }
        }
        switch (progress) {
            .ended => return,
            .failed => {
                std.debug.print("net failed: {s}\n", .{run.failure});
                return error.TestUnexpectedResult;
            },
            .not_running => return error.TestUnexpectedResult,
            .rate_limited => {
                clock.* += 1000;
                continue;
            },
            .fired, .idle => {},
        }
        var settled = false;
        var index = run.ops.items.len;
        while (index > 0) {
            index -= 1;
            const op = run.ops.items[index];
            const handler = run.handler_of(op);
            if (handler == .timer) continue;
            const t_name = run.net.transitions[@backingInt(op.transition)].name;
            const call: OpCall = .{
                .transition = t_name,
                .handler = handler,
                .args = try arena.dupe(u8, op.args),
            };
            if (stats) |s| try s.calls.append(gpa, call);
            const res = try driver.reply(arena, call);
            const result = try engine.settle(run, gpa, db, op.number, res, clock.*);
            if (result != .settled) {
                std.debug.print("settle failed on {s}: {s}\n", .{ t_name, run.failure });
                return error.TestUnexpectedResult;
            }
            settled = true;
        }
        if (settled) continue;
        if (engine.next_deadline(run)) |deadline| {
            clock.* = @max(clock.*, deadline);
            const ticked = try engine.tick(run, gpa, db, clock.*);
            if (stats) |s| s.timers_settled += ticked;
        }
    }
    return error.TestUnexpectedResult;
}

fn clone_crash(db: store.Db, src_id: []const u8, dst_id: []const u8, crash_seq: u32) !void {
    var buffer: [SQL_BUF_BYTES]u8 = undefined;
    const copy_events = try std.mem.printSentinel(&buffer, "INSERT INTO net_event " ++
        "SELECT '{s}', seq, at, kind, data FROM net_event WHERE run = '{s}' AND seq <= {d}", .{
        dst_id,
        src_id,
        crash_seq,
    }, 0);
    try db.exec(copy_events);
    const copy_run = try std.mem.printSentinel(&buffer, "INSERT INTO net_run " ++
        "SELECT '{s}', name, owner, 'running', started, updated FROM net_run " ++
        "WHERE id = '{s}'", .{
        dst_id,
        src_id,
    }, 0);
    try db.exec(copy_run);
}

fn expect_reason(token: []const u8, reason: []const u8) !void {
    var buf: [96]u8 = undefined;
    const needle = try std.mem.print(&buf, "reason = \"{s}\"", .{reason});
    try testing.expect(std.mem.find(u8, token, needle) != null);
}

// ---- Test 1: parse and canonical round-trip.

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin: lane.md and integrate.md parse and round-trip byte-identically" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { path: []const u8, name: []const u8, has_init: bool }{
        .{ .path = LANE_PATH, .name = "lane", .has_init = true },
        .{ .path = INTEGRATE_PATH, .name = "integrate", .has_init = false },
    };
    for (cases) |item| {
        const source = try read_net(arena, item.path);
        const parsed = try markdown.parse(arena, source);
        const net = switch (parsed) {
            .net => |net| net,
            .refused => |refusals| {
                for (refusals) |r| {
                    std.debug.print("{s}:{d}: {s}\n", .{ item.path, r.line, r.text });
                }
                return error.TestUnexpectedResult;
            },
        };
        try testing.expectEqualStrings(item.name, net.name);
        try testing.expectEqual(item.has_init, net.init.len > 0);
        try testing.expectEqualStrings(source, try printed(arena, &net));
    }
}

// ---- Test 2: lane.md scenarios and crash-at-any-commit recovery.

const LANE_START_TOKEN =
    "{base = \"ba3e7033\", filter = \"nets\", fmt_paths = \"server/src/nets\", " ++
    "lane = \"N7\", quota_max = 2, quota_wait_s = 300, task = \"implement builtin nets\"}";

const LaneMock = struct {
    branch: []const u8 = "ymir/yw_lane1",
    tip: []const u8 = "1111aaaa",
    worktree: []const u8 = "wt/lane1",
    dirty_on_pass: bool = false,
    fail_ref_tests: bool = false,
    issues_before_pass: u32 = 0,
    quota_before_pass: u32 = 0,
    stall_once: bool = false,
    stall_answer: []const u8 = "stop",
    worker_calls: u32 = 0,
    inspect_seen: bool = false,

    fn reply(m: *LaneMock, arena: Allocator, call: OpCall) ![]const u8 {
        const which = std.meta.stringToEnum(LaneTransition, call.transition) orelse
            return error.TestUnexpectedResult;
        return switch (which) {
            .work, .resume_work => blk: {
                const n = m.worker_calls;
                m.worker_calls += 1;
                if (n < m.quota_before_pass) {
                    break :blk engine.res_of_record(arena, .{
                        .outcome = .refused,
                        .status = .none,
                        .tail = "quota exhausted",
                    });
                }
                if (m.stall_once and n == 0) {
                    break :blk engine.res_of_record(arena, .{
                        .outcome = .timeout,
                        .status = .failed,
                        .branch = m.branch,
                        .worktree = m.worktree,
                        .tail = "worker timed out",
                    });
                }
                if (n < m.issues_before_pass) {
                    break :blk worker_issues(arena, m.branch, m.tip, m.worktree);
                }
                break :blk engine.res_of_record(arena, .{
                    .outcome = .ok,
                    .status = .pass,
                    .run = "yw_lane1",
                    .branch = m.branch,
                    .tip = m.tip,
                    .dirty = m.dirty_on_pass,
                    .worktree = m.worktree,
                    .tail = "lane done",
                });
            },
            .inspect_stall => blk: {
                m.inspect_seen = true;
                break :blk ok_bash(arena, m.branch, m.tip);
            },
            .escalate_stall => arena.print("{{answer = \"{s}\"}}", .{m.stall_answer}),
            .run_check, .run_fmt => ok_bash(arena, m.branch, m.tip),
            .run_test => ok_tests(arena, m.branch, m.tip, 18),
            .run_ref_tests => if (m.fail_ref_tests)
                fail_bash(arena, m.branch, m.tip, "1 unmarked test")
            else
                ok_bash(arena, m.branch, m.tip),
            .report_pass, .report_blocked => "{id = \"m1\", state = \"delivered\"}",
        };
    }
};

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin lane.md: happy pass runs worker, all four checks and reports pass" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, LANE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();

    const tokens = [_]engine.StartToken{.{ .place = "todo", .token = LANE_START_TOKEN }};
    var run = try start_run(arena, t.db, "L1", source, &tokens);
    defer run.deinit(gpa);
    var driver: MockDriver = .{ .lane = .{} };
    var stats: DriveStats = .{};
    defer stats.deinit(gpa);
    var clock = START_MS;
    try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);

    try testing.expectEqual(.ended, run.state);
    try testing.expectEqual(1, stats.count("work"));
    try testing.expectEqual(0, stats.count("resume_work"));
    try testing.expectEqual(1, stats.count("run_check"));
    try testing.expectEqual(1, stats.count("run_test"));
    try testing.expectEqual(1, stats.count("run_fmt"));
    try testing.expectEqual(1, stats.count("run_ref_tests"));
    try testing.expectEqual(1, stats.count("report_pass"));
    try testing.expectEqual(0, stats.count("report_blocked"));
    const passed = try tokens_on(arena, &run, "passed");
    try testing.expectEqual(1, passed.len);
    try testing.expect(std.mem.find(u8, passed[0], "status = \"pass\"") != null);
    try testing.expectEqual(0, (try tokens_on(arena, &run, "blocked")).len);
    const budget = try tokens_on(arena, &run, "resume_budget");
    try testing.expectEqual(1, budget.len);
    try testing.expectEqualStrings("{max = 1, used = 0}", budget[0]);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin lane.md: one resume on issues passes and second issues hits cap" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, LANE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "todo", .token = LANE_START_TOKEN }};

    // Case A: one issues -> one resume -> pass.
    {
        var run = try start_run(arena, t.db, "L2A", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .lane = .{ .issues_before_pass = 1 } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(1, stats.count("work"));
        try testing.expectEqual(1, stats.count("resume_work"));
        try testing.expectEqual(1, stats.count("report_pass"));
        try testing.expectEqual(1, (try tokens_on(arena, &run, "passed")).len);
        try testing.expectEqual(0, (try tokens_on(arena, &run, "blocked")).len);
        const budget = try tokens_on(arena, &run, "resume_budget");
        try testing.expectEqualStrings("{max = 1, used = 1}", budget[0]);
    }

    // Case B: two issues -> stops after 1 resume, no 3rd worker, blocked with resume_cap.
    {
        var run = try start_run(arena, t.db, "L2B", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .lane = .{ .issues_before_pass = 5 } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(2, driver.lane.worker_calls);
        try testing.expectEqual(1, stats.count("work"));
        try testing.expectEqual(1, stats.count("resume_work"));
        try testing.expectEqual(0, stats.count("run_check"));
        try testing.expectEqual(1, stats.count("report_blocked"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "resume_cap");
        const budget = try tokens_on(arena, &run, "resume_budget");
        try testing.expectEqualStrings("{max = 1, used = 1}", budget[0]);
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin lane.md: quota stop waits on timer until tick then retries and passes" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, LANE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "todo", .token = LANE_START_TOKEN }};

    var run = try start_run(arena, t.db, "L3", source, &tokens);
    defer run.deinit(gpa);
    var began: std.ArrayList(u32) = .empty;
    defer began.deinit(gpa);

    // First round opens `work`.
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(1, began.items.len);
    const quota_res = try engine.res_of_record(arena, .{
        .outcome = .refused,
        .tail = "quota limit",
    });
    const settled = try engine.settle(&run, gpa, t.db, began.items[0], quota_res, START_MS);
    try testing.expectEqual(.settled, settled);

    // Next round fires `queue_quota` -> `wait_quota` timer (300 s).
    began.clearRetainingCapacity();
    try testing.expectEqual(.fired, try engine.round(&run, gpa, t.db, START_MS, &began));
    try testing.expectEqual(0, began.items.len);
    const deadline = engine.next_deadline(&run) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(START_MS + 300_000, deadline);

    // Before deadline: tick settles nothing and worker does not restart.
    try testing.expectEqual(0, try engine.tick(&run, gpa, t.db, deadline - 1));
    try testing.expectEqual(.idle, try engine.round(&run, gpa, t.db, deadline - 1, &began));

    // At deadline: tick settles timer; drive finishes retry and passes.
    try testing.expectEqual(1, try engine.tick(&run, gpa, t.db, deadline));
    var driver: MockDriver = .{ .lane = .{} };
    var stats: DriveStats = .{};
    defer stats.deinit(gpa);
    var clock = deadline;
    try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
    try testing.expectEqual(.ended, run.state);
    try testing.expectEqual(1, stats.count("work"));
    try testing.expectEqual(1, (try tokens_on(arena, &run, "passed")).len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin lane.md: stall inspects wait.log and slot pids before ask_user" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, LANE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "todo", .token = LANE_START_TOKEN }};

    var run = try start_run(arena, t.db, "L4", source, &tokens);
    defer run.deinit(gpa);
    var driver: MockDriver = .{ .lane = .{ .stall_once = true, .stall_answer = "stop" } };
    var stats: DriveStats = .{};
    defer stats.deinit(gpa);
    var clock = START_MS;
    try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);

    try testing.expectEqual(.ended, run.state);
    try testing.expect(driver.lane.inspect_seen);
    const inspect_i = stats.first_index("inspect_stall") orelse return error.TestUnexpectedResult;
    const ask_i = stats.first_index("escalate_stall") orelse return error.TestUnexpectedResult;
    try testing.expect(inspect_i < ask_i);
    const inspect_args = stats.calls.items[inspect_i].args;
    try testing.expect(std.mem.find(u8, inspect_args, "wait.log") != null);
    try testing.expect(std.mem.find(u8, inspect_args, "main-build-slots") != null);
    try testing.expectEqual(handlers.Handler.ask_user, stats.calls.items[ask_i].handler);
    try testing.expectEqual(1, stats.count("report_blocked"));
    const blocked = try tokens_on(arena, &run, "blocked");
    try testing.expectEqual(1, blocked.len);
    try expect_reason(blocked[0], "stall_escalated");
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin lane.md: dirty tree, main branch and reference_tests failure block" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, LANE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "todo", .token = LANE_START_TOKEN }};

    // Dirty tree from worker: blocked before run_check.
    {
        var run = try start_run(arena, t.db, "L5A", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .lane = .{ .dirty_on_pass = true } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(0, stats.count("run_check"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "dirty_tree");
    }

    // Main branch from worker: blocked before run_check.
    {
        var run = try start_run(arena, t.db, "L5B", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .lane = .{ .branch = "main" } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(0, stats.count("run_check"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "invalid_branch");
    }

    // reference_tests exits 1: blocked at stage reference_tests.
    {
        var run = try start_run(arena, t.db, "L5C", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .lane = .{ .fail_ref_tests = true } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(1, stats.count("run_ref_tests"));
        try testing.expectEqual(0, stats.count("report_pass"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "reference_tests_failed");
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin lane.md: crash at any commit recovers to identical marking" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, LANE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "todo", .token = LANE_START_TOKEN }};

    var ref_run = try start_run(arena, t.db, "LR", source, &tokens);
    defer ref_run.deinit(gpa);
    var ref_driver: MockDriver = .{ .lane = .{} };
    var ref_clock = START_MS;
    try drive_net(gpa, arena, t.db, &ref_run, &ref_clock, &ref_driver, null, null);
    try testing.expectEqual(.ended, ref_run.state);
    const want = try snapshot_marking(arena, &ref_run);
    const last = ref_run.seq;
    try testing.expect(last > 10 and last <= CRASH_SEQ_MAX);

    var crash: u32 = 1;
    while (crash < last) : (crash += 1) {
        const id = try arena.print("KL{d}", .{crash});
        try clone_crash(t.db, "LR", id, crash);
        var run = try engine.recover(gpa, t.db, id);
        defer run.deinit(gpa);
        try testing.expectEqual(crash, run.seq);
        var again: [EFFECTS_CAP]u8 = @splat(0);
        const pending = try engine.recover_effects(&run, gpa, arena, t.db, START_MS);
        for (pending) |item| {
            if (item.recovery == .lookup) again[item.number] += 1;
        }
        var driver: MockDriver = .{ .lane = .{} };
        var clock = START_MS;
        if (run.state != .ended) {
            try drive_net(gpa, arena, t.db, &run, &clock, &driver, null, &again);
        }
        for (again) |count| try testing.expect(count <= 1);
        try testing.expectEqual(.ended, run.state);
        try expect_same_marking(want, try snapshot_marking(arena, &run));
    }
}

// ---- Test 3: integrate.md scenarios and crash-at-any-commit recovery.

const INTEGRATE_START_TOKEN =
    "{base = \"ba3e7033\", batch = \"B1\", commits = {\"aaaa1111\", \"bbbb2222\"}, " ++
    "disk_floor_gib = 14, flake_backoff_s = 5, flake_max = 2, " ++
    "known_flakes = {conformance = true}, worktree = \"wt/int1\"}";

const IntegrateMock = struct {
    branch: []const u8 = "ymir/int-b1",
    tip: []const u8 = "2222bbbb",
    dirty_preflight: bool = false,
    disk_low: bool = false,
    fail_test_once: bool = false,
    conformance_fails: u32 = 0,
    fail_ref_tests: bool = false,
    conformance_calls: u32 = 0,

    fn reply(m: *IntegrateMock, arena: Allocator, call: OpCall) ![]const u8 {
        const which = std.meta.stringToEnum(IntegrateTransition, call.transition) orelse
            return error.TestUnexpectedResult;
        return switch (which) {
            .preflight => engine.res_of_record(arena, .{
                .outcome = .ok,
                .exit_code = 0,
                .branch = m.branch,
                .tip = m.tip,
                .dirty = m.dirty_preflight,
            }),
            .merge_commit => ok_bash(arena, m.branch, "3333cccc"),
            .check_disk => if (m.disk_low)
                fail_bash(arena, m.branch, "3333cccc", "only 9 GiB free")
            else
                ok_bash(arena, m.branch, "3333cccc"),
            .run_gate => blk: {
                if (std.mem.find(u8, call.args, "conformance") != null) {
                    const n = m.conformance_calls;
                    m.conformance_calls += 1;
                    if (n < m.conformance_fails) {
                        break :blk fail_bash(
                            arena,
                            m.branch,
                            "3333cccc",
                            "conformance transient timeout",
                        );
                    }
                    break :blk ok_bash(arena, m.branch, "3333cccc");
                }
                if (std.mem.find(u8, call.args, "zig build test") != null) {
                    if (m.fail_test_once) {
                        break :blk fail_bash(arena, m.branch, "3333cccc", "unit test failure");
                    }
                    break :blk ok_tests(arena, m.branch, "3333cccc", 42);
                }
                break :blk ok_bash(arena, m.branch, "3333cccc");
            },
            .run_ref_tests => if (m.fail_ref_tests)
                fail_bash(arena, m.branch, "3333cccc", "unmarked reference test")
            else
                ok_bash(arena, m.branch, "3333cccc"),
            .publish_ready => "{id = \"m2\", state = \"delivered\"}",
            .escalate_user => "{answer = \"abort\"}",
        };
    }
};

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin integrate.md: happy merge and green gate publishes ready" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, INTEGRATE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "batch", .token = INTEGRATE_START_TOKEN }};

    var run = try start_run(arena, t.db, "I1", source, &tokens);
    defer run.deinit(gpa);
    var driver: MockDriver = .{ .integrate = .{} };
    var stats: DriveStats = .{};
    defer stats.deinit(gpa);
    var clock = START_MS;
    try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);

    try testing.expectEqual(.ended, run.state);
    try testing.expectEqual(1, stats.count("preflight"));
    try testing.expectEqual(2, stats.count("merge_commit"));
    try testing.expectEqual(1, stats.count("check_disk"));
    try testing.expectEqual(4, stats.count("run_gate"));
    try testing.expectEqual(1, stats.count("run_ref_tests"));
    try testing.expectEqual(1, stats.count("publish_ready"));
    try testing.expectEqual(0, stats.count("escalate_user"));
    const ready = try tokens_on(arena, &run, "ready");
    try testing.expectEqual(1, ready.len);
    try testing.expect(std.mem.find(u8, ready[0], "status = \"ready\"") != null);
    try testing.expectEqual(0, (try tokens_on(arena, &run, "blocked")).len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin integrate.md: refuses merge when on main or dirty" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, INTEGRATE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "batch", .token = INTEGRATE_START_TOKEN }};

    // On main: refuses merge and escalates via ask_user.
    {
        var run = try start_run(arena, t.db, "I2A", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .integrate = .{ .branch = "main" } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(1, stats.count("preflight"));
        try testing.expectEqual(0, stats.count("merge_commit"));
        try testing.expectEqual(1, stats.count("escalate_user"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "on_main_or_detached");
    }

    // Dirty tree: refuses merge and escalates via ask_user.
    {
        var run = try start_run(arena, t.db, "I2B", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .integrate = .{ .dirty_preflight = true } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(1, stats.count("preflight"));
        try testing.expectEqual(0, stats.count("merge_commit"));
        try testing.expectEqual(1, stats.count("escalate_user"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "dirty_tree");
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin integrate.md: blocks gate when disk is below 14 GiB" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, INTEGRATE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "batch", .token = INTEGRATE_START_TOKEN }};

    var run = try start_run(arena, t.db, "I3", source, &tokens);
    defer run.deinit(gpa);
    var driver: MockDriver = .{ .integrate = .{ .disk_low = true } };
    var stats: DriveStats = .{};
    defer stats.deinit(gpa);
    var clock = START_MS;
    try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);

    try testing.expectEqual(.ended, run.state);
    try testing.expectEqual(1, stats.count("check_disk"));
    try testing.expectEqual(0, stats.count("run_gate"));
    try testing.expectEqual(0, stats.count("run_ref_tests"));
    try testing.expectEqual(1, stats.count("escalate_user"));
    const blocked = try tokens_on(arena, &run, "blocked");
    try testing.expectEqual(1, blocked.len);
    try expect_reason(blocked[0], "disk_below_floor");
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin integrate.md: retries named known flake within cap and passes" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, INTEGRATE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "batch", .token = INTEGRATE_START_TOKEN }};

    var run = try start_run(arena, t.db, "I4", source, &tokens);
    defer run.deinit(gpa);
    var driver: MockDriver = .{ .integrate = .{ .conformance_fails = 2 } };
    var stats: DriveStats = .{};
    defer stats.deinit(gpa);
    var clock = START_MS;
    try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);

    try testing.expectEqual(.ended, run.state);
    try testing.expectEqual(3, driver.integrate.conformance_calls);
    try testing.expectEqual(2, stats.timers_settled);
    try testing.expectEqual(1, stats.count("publish_ready"));
    try testing.expectEqual(0, stats.count("escalate_user"));
    try testing.expectEqual(1, (try tokens_on(arena, &run, "ready")).len);
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin integrate.md: escalates unknown failure, retry cap or ref fail" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, INTEGRATE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "batch", .token = INTEGRATE_START_TOKEN }};

    // Unknown failure (test is not in known_flakes): 0 retries, immediate escalation.
    {
        var run = try start_run(arena, t.db, "I5A", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .integrate = .{ .fail_test_once = true } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(0, stats.timers_settled);
        try testing.expectEqual(1, stats.count("escalate_user"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "unknown_gate_failure");
    }

    // Known flake fails beyond flake_max (2): 2 timer retries, then escalates.
    {
        var run = try start_run(arena, t.db, "I5B", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .integrate = .{ .conformance_fails = 5 } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(3, driver.integrate.conformance_calls);
        try testing.expectEqual(2, stats.timers_settled);
        try testing.expectEqual(1, stats.count("escalate_user"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "flake_retries_exhausted");
    }

    // reference_tests fails: never retried, escalates via ask_user.
    {
        var run = try start_run(arena, t.db, "I5C", source, &tokens);
        defer run.deinit(gpa);
        var driver: MockDriver = .{ .integrate = .{ .fail_ref_tests = true } };
        var stats: DriveStats = .{};
        defer stats.deinit(gpa);
        var clock = START_MS;
        try drive_net(gpa, arena, t.db, &run, &clock, &driver, &stats, null);
        try testing.expectEqual(.ended, run.state);
        try testing.expectEqual(0, stats.timers_settled);
        try testing.expectEqual(0, stats.count("publish_ready"));
        try testing.expectEqual(1, stats.count("escalate_user"));
        const blocked = try tokens_on(arena, &run, "blocked");
        try testing.expectEqual(1, blocked.len);
        try expect_reason(blocked[0], "reference_tests_failed");
    }
}

// no reference test: git grep -n -i 'nets\|petri' a0301b53d -- src (the reference has no nets)
test "nets builtin integrate.md: crash at any commit recovers to identical marking" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const source = try read_net(arena, INTEGRATE_PATH);
    var t: TestDb = try .init();
    defer t.deinit();
    const tokens = [_]engine.StartToken{.{ .place = "batch", .token = INTEGRATE_START_TOKEN }};

    var ref_run = try start_run(arena, t.db, "IR", source, &tokens);
    defer ref_run.deinit(gpa);
    var ref_driver: MockDriver = .{ .integrate = .{} };
    var ref_clock = START_MS;
    try drive_net(gpa, arena, t.db, &ref_run, &ref_clock, &ref_driver, null, null);
    try testing.expectEqual(.ended, ref_run.state);
    const want = try snapshot_marking(arena, &ref_run);
    const last = ref_run.seq;
    try testing.expect(last > 14 and last <= CRASH_SEQ_MAX);

    var crash: u32 = 1;
    while (crash < last) : (crash += 1) {
        const id = try arena.print("KI{d}", .{crash});
        try clone_crash(t.db, "IR", id, crash);
        var run = try engine.recover(gpa, t.db, id);
        defer run.deinit(gpa);
        try testing.expectEqual(crash, run.seq);
        var again: [EFFECTS_CAP]u8 = @splat(0);
        const pending = try engine.recover_effects(&run, gpa, arena, t.db, START_MS);
        for (pending) |item| {
            if (item.recovery == .lookup) again[item.number] += 1;
        }
        var driver: MockDriver = .{ .integrate = .{} };
        var clock = START_MS;
        if (run.state != .ended) {
            try drive_net(gpa, arena, t.db, &run, &clock, &driver, null, &again);
        }
        for (again) |count| try testing.expect(count <= 1);
        try testing.expectEqual(.ended, run.state);
        try expect_same_marking(want, try snapshot_marking(arena, &run));
    }
}
