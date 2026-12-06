//! Builds wire `WorkerInfo` views from persisted or live `Run` rows and optional `planner.db`
//! state. Shared by `workers/list`, `worker.updated`, session snapshots, and `x-ymir/host/summary`.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");
const store = @import("../store/store.zig");
const db_module = @import("db.zig");
const run_module = @import("run.zig");
const status_module = @import("status.zig");
const git_facts = @import("git_facts.zig");
const planner = @import("planner.zig");

const Run = run_module.Run;

pub const ReadError = store.OpenError || db_module.Error || error{ OutOfMemory, TooManyRuns };

/// The most live runs one session list reads; one more fails with TooManyRuns. No scheduler
/// keeps this many runs alive, so the list never cuts a live run.
pub const LIVE_RUNS_MAX: u32 = db_module.RUNS_ALL_MAX;

/// The live runs of session ?1 (`schema.RUN_LIVE_WHERE`) in creation order, at most ?2 rows.
/// The index `run_live` serves it with no sort where the host made it. `run_put` writes the
/// session id in `supervisor`; a second value there makes SQLite pick `run_supervisor` and sort.
pub const LIVE_SQL = "SELECT id, state, data FROM run WHERE supervisor = ?1" ++
    " AND " ++ store.schema.RUN_LIVE_WHERE ++ " AND json_valid(data) ORDER BY created, id LIMIT ?2";

comptime {
    // The live condition names the prefix of a cleanup that waits for a person.
    const needs_you = run_module.CleanupWhy.NEEDS_YOU;
    const term = std.fmt.comptimePrint("1, {d}) = '{s}'", .{ needs_you.len, needs_you });
    std.debug.assert(std.mem.find(u8, store.schema.RUN_LIVE_WHERE, term) != null);
}

fn effort_of(thinking: run_module.Thinking) ?protocol.WorkerEffort {
    return switch (thinking) {
        .adaptive => .adaptive,
        .off => .off,
        .low => .low,
        .medium => .medium,
        .high => .high,
        .xhigh => .xhigh,
        .unset => null,
    };
}

pub fn usage_of(usage: run_module.Usage) protocol.Usage {
    return .{
        .input = usage.input,
        .output = usage.output,
        .cache_read = usage.cache_read,
        .cache_write = usage.cache_write,
        .cost = usage.cost,
    };
}

/// Converts one `Run` into the wire `WorkerInfo` shape.
pub fn from_run(
    arena: std.mem.Allocator,
    run: *const Run,
    depth: i64,
    plan_summary: ?protocol.WorkerPlanSummary,
    net: ?protocol.WorkerNet,
) protocol.WorkerInfo {
    const computed = status_module.status_of(run, .{});
    const phase = run.phase orelse computed.phase;
    const reason = if (run.phase != null) run.reason else computed.reason;
    const needs_you = run.needs_you();
    const paused = run.state == .sleeping and run.wait_kind == .paused;

    var held_by: []const u8 = "";
    var held_reason: []const u8 = "";
    if (run.held != .none) {
        held_by = @tagName(run.held);
        held_reason = if (run.wait_arg.len > 0) run.wait_arg else "workers-at-once limit";
    } else if (run.wait_kind == .limit) {
        held_by = "limit";
        held_reason = if (run.@"error".len > 0) run.@"error" else run.wait_arg;
    } else if (needs_you) {
        held_by = "user";
        held_reason = std.mem.trimStart(u8, run.cleanup_why, run_module.CleanupWhy.NEEDS_YOU);
    } else if (run.lock_wait) {
        held_by = "lock";
        held_reason = "waiting for claim";
    }

    var diff_add: i64 = 0;
    var diff_del: i64 = 0;
    var diff_files: i64 = 0;
    var diff_ready = false;
    if (run.report_git.len > 0) {
        if (std.json.parseFromSliceLeaky(
            git_facts.GitFacts,
            arena,
            run.report_git,
            .{ .ignore_unknown_fields = true },
        )) |facts| {
            if (facts.diff_files) |files| {
                diff_ready = true;
                diff_files = files;
                diff_add = facts.diff_add orelse 0;
                diff_del = facts.diff_del orelse 0;
            }
        } else |_| {}
    }

    return .{
        .session = run.id,
        .state = @tagName(run.state),
        .plan = if (run.plan > 0) run.plan else null,
        .step = if (run.step > 0) @as(i64, run.step) else null,
        .model = run.model,
        .effort = effort_of(run.thinking),
        .usage = usage_of(run.usage()),
        .name = run.name,
        .task = run.task,
        .agent = @tagName(run.agent),
        .role = if (run.role != .unknown) @tagName(run.role) else "",
        .phase = @tagName(phase),
        .reason = @tagName(reason),
        .activity = if (run.activity != .unknown) @tagName(run.activity) else "",
        .needs_you = needs_you,
        .paused = paused,
        .held_by = held_by,
        .held_reason = held_reason,
        .diff_add = diff_add,
        .diff_del = diff_del,
        .diff_files = diff_files,
        .diff_ready = diff_ready,
        .parent_id = run.parent,
        .of = run.of,
        .depth = depth,
        .started_ms = run.started_ms,
        .ended_ms = run.ended_ms,
        .worktree = run.wt_path,
        .base = run.wt_base,
        .result = run.result,
        .@"error" = run.@"error",
        .plan_summary = plan_summary,
        .context_tokens = run.context_tokens,
        .running_tool = if (run.state == .running and run.tool_since_ms > 0) .{
            .call = if (run.tool_call.len > 0) run.tool_call else run.tool_name,
            .since_ms = run.tool_since_ms,
        } else null,
        .net = net,
    };
}

/// The net firings that one read of the net log takes, newest first.
pub const NET_FIRINGS_MAX: u32 = 1024;

/// One fired operation of a net: the worker run its request id names, and the net's state.
pub const NetOp = struct {
    worker: [19]u8,
    net: protocol.WorkerNet,
};

/// The newest fired operations of the project's nets, from the net log in project.db
/// (docs/workers.md, "The net log"). A net starts a worker with the operation id `RUN.N` as its
/// request id, so the worker's run id is `request_run_id(owner, "RUN.N")`. A project.db with no
/// net log gives none.
pub fn load_net_ops(arena: std.mem.Allocator, db: store.Db) ReadError![]const NetOp {
    {
        var exists = try db.prepare("SELECT count(*) FROM sqlite_master WHERE type = 'table' " ++
            "AND name IN ('net_run', 'net_event')");
        defer exists.finalize();
        if (!try exists.step() or exists.column_int(0) < 2) return &.{};
    }
    var statement = try db.prepare(
        \\SELECT r.id, r.name, r.owner, r.state, json_extract(e.data, '$.number'),
        \\ coalesce(json_extract(e.data, '$.transition'), ''),
        \\ coalesce((SELECT json_extract(f.data, '$.message') FROM net_event f
        \\  WHERE f.run = r.id AND f.kind = 'failed' AND json_valid(f.data)
        \\  ORDER BY f.seq DESC LIMIT 1), '')
        \\ FROM net_run r JOIN net_event e ON e.run = r.id
        \\ WHERE e.kind = 'fired' AND json_valid(e.data)
        \\ ORDER BY e.at DESC, e.seq DESC LIMIT ?1
    );
    defer statement.finalize();
    try statement.bind_int(1, NET_FIRINGS_MAX);
    var ops: std.ArrayList(NetOp) = .empty;
    var rows: u32 = 0;
    while (rows < NET_FIRINGS_MAX and try statement.step()) : (rows += 1) {
        const state = std.meta.stringToEnum(protocol.XNetRunState, statement.column_text(3)) orelse
            continue;
        const run = try arena.dupe(u8, statement.column_text(0));
        const op_id = try arena.print("{s}.{d}", .{ run, statement.column_int(4) });
        var op: NetOp = .{ .worker = undefined, .net = .{
            .run = run,
            .name = try arena.dupe(u8, statement.column_text(1)),
            .state = state,
            .transition = try arena.dupe(u8, statement.column_text(5)),
            .reason = if (state == .failed) try arena.dupe(u8, statement.column_text(6)) else "",
        } };
        _ = run_module.request_run_id(&op.worker, statement.column_text(2), op_id);
        try ops.append(arena, op);
    }
    return ops.items;
}

/// The net of the worker run `run_id` among `ops`; null: no net started it.
pub fn net_of(ops: []const NetOp, run_id: []const u8) ?protocol.WorkerNet {
    for (ops) |*op| {
        if (std.mem.eql(u8, &op.worker, run_id)) return op.net;
    }
    return null;
}

/// Loads one worker's plan summary from `planner_db` (best effort; null when unavailable).
pub fn load_plan_summary(
    arena: std.mem.Allocator,
    planner_db: ?store.Db,
    plan_id: i64,
    step_n: u32,
) ?protocol.WorkerPlanSummary {
    if (plan_id <= 0) return null;
    const db = planner_db orelse return null;
    const record = (planner.load(db, arena, plan_id) catch return null) orelse return null;
    var steps_done: i64 = 0;
    var step_title: []const u8 = "";
    var step_state: []const u8 = "";
    for (record.steps) |step| {
        if (step.state == .done) steps_done += 1;
        if (step_n > 0 and step.n == step_n) {
            step_title = step.title;
            step_state = @tagName(step.state);
        }
    }
    return .{
        .id = record.id,
        .title = record.title,
        .state = @tagName(record.state),
        .step_title = step_title,
        .step_state = step_state,
        .steps_total = @intCast(record.steps.len),
        .steps_done = steps_done,
    };
}

/// Computes the nesting depth of `run` within `runs` (0 = direct child of a supervisor session).
pub fn depth_in_slice(runs: []const Run, run: *const Run) i64 {
    var depth: i64 = 0;
    var parent = run.parent;
    while (depth < 32 and parent.len > 0 and !std.mem.startsWith(u8, parent, "sup:")) {
        const found = for (runs) |candidate| {
            if (std.mem.eql(u8, candidate.id, parent)) break candidate.parent;
        } else break;
        depth += 1;
        parent = found;
    }
    return depth;
}

/// Reads the live workers of `session_id` (`LIVE_SQL`, every one of them), or the newest
/// `ROWS_MAX` runs of the project, ended ones too, when `session_id` is null, from
/// `project_db_path`, enriching each entry with tree depth and optional plan summary. The result
/// is in start order. A live run whose parent ended has the depth of its nearest live parent.
pub fn read_workers_db(
    arena: std.mem.Allocator,
    project_db_path: [:0]const u8,
    planner_db_path: ?[:0]const u8,
    session_id: ?[]const u8,
) ReadError![]const protocol.WorkerInfo {
    var refusal: store.Refusal = .{};
    var db = store.open(.project, project_db_path, .read_only, &refusal) catch |err| switch (err) {
        error.CantOpen => return &.{},
        else => |other| return other,
    };
    defer db.close();

    var planner_db: ?store.Db = null;
    if (planner_db_path) |p_path| {
        var p_refusal: store.Refusal = .{};
        planner_db = store.open(.planner, p_path, .read_only, &p_refusal) catch null;
    }
    defer if (planner_db) |*p| p.close();

    var statement = if (session_id != null)
        try db.prepare(LIVE_SQL)
    else
        try db.prepare(
            \\SELECT id, state, data FROM (SELECT id, state, data, created FROM run
            \\ WHERE json_valid(data)
            \\ ORDER BY created DESC, id DESC LIMIT ?1) ORDER BY created, id
        );
    defer statement.finalize();
    if (session_id) |sid| {
        try statement.bind_text(1, sid);
        try statement.bind_int(2, LIVE_RUNS_MAX + 1);
    } else {
        try statement.bind_int(1, db_module.ROWS_MAX);
    }

    var decoded: std.ArrayList(Run) = .empty;
    while (try statement.step()) {
        const state = std.meta.stringToEnum(run_module.State, statement.column_text(1)) orelse
            continue;
        const raw = statement.column_text(2);
        var run = Run.decode(arena, raw) catch continue;
        if (run.id.len == 0) run.id = try arena.dupe(u8, statement.column_text(0));
        run.state = state;
        try decoded.append(arena, run);
    }
    if (decoded.items.len > LIVE_RUNS_MAX) return error.TooManyRuns;

    const net_ops = try load_net_ops(arena, db);
    const out = try arena.alloc(protocol.WorkerInfo, decoded.items.len);
    for (decoded.items, out) |*run, *slot| {
        const depth = depth_in_slice(decoded.items, run);
        const summary = load_plan_summary(arena, planner_db, run.plan, run.step);
        slot.* = from_run(arena, run, depth, summary, net_of(net_ops, run.id));
    }
    return out;
}

const testing = std.testing;

// no reference test: git grep -n 'WorkerPlanSummary\|diff_ready' a0301b53d -- src (rich WorkerInfo wire builder is new in Zig server)
test "workers info: from_run maps role, phase, reason, needs_you, paused, held, diff counts, depth and plan summary" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const parent_run: Run = .{
        .id = "yw_parent",
        .parent = "sup:s_1",
        .state = .running,
    };
    const child_run: Run = .{
        .id = "yw_child",
        .parent = "yw_parent",
        .name = "lexer",
        .task = "fix lexer",
        .agent = .reviewer,
        .role = .worker,
        .model = "anthropic/claude-sonnet-4-6",
        .state = .sleeping,
        .phase = .idle,
        .reason = .paused,
        .activity = .writing,
        .wait_kind = .paused,
        .cleanup = .waiting,
        .cleanup_why = run_module.CleanupWhy.NEEDS_YOU ++ "the worktree holds files",
        .started_ms = 1000,
        .ended_ms = 2500,
        .wt_path = "/repo/.ymir/local/worktrees/yw_child",
        .wt_base = "main",
        .of = "yw_parent",
        .plan = 3,
        .step = 2,
        .input = 100,
        .output = 50,
        .context_tokens = 61_200,
        .report_git = "{\"head\":\"abc\",\"branch\":\"ymir/yw_child\",\"base\":\"main\",\"diff_add\":12,\"diff_del\":4,\"diff_files\":3}",
    };
    const runs = [_]Run{ parent_run, child_run };
    const depth = depth_in_slice(&runs, &child_run);
    try testing.expectEqual(@as(i64, 1), depth);

    const summary: protocol.WorkerPlanSummary = .{
        .id = 3,
        .title = "S8",
        .state = "active",
        .step_title = "Wire gaps",
        .step_state = "running",
        .steps_total = 4,
        .steps_done = 1,
    };
    const info = from_run(arena, &child_run, depth, summary, null);
    try testing.expectEqualStrings("yw_child", info.session);
    try testing.expectEqualStrings("worker", info.role);
    try testing.expectEqualStrings("reviewer", info.agent);
    try testing.expectEqualStrings("idle", info.phase);
    try testing.expectEqualStrings("paused", info.reason);
    try testing.expectEqualStrings("writing", info.activity);
    try testing.expect(info.needs_you);
    try testing.expect(info.paused);
    try testing.expectEqualStrings("user", info.held_by);
    try testing.expectEqualStrings("the worktree holds files", info.held_reason);
    try testing.expect(info.diff_ready);
    try testing.expectEqual(@as(i64, 12), info.diff_add);
    try testing.expectEqual(@as(i64, 4), info.diff_del);
    try testing.expectEqual(@as(i64, 3), info.diff_files);
    try testing.expectEqualStrings("yw_parent", info.parent_id);
    try testing.expectEqual(@as(i64, 1), info.depth);
    try testing.expectEqual(@as(i64, 1000), info.started_ms);
    try testing.expectEqual(@as(i64, 2500), info.ended_ms);
    try testing.expectEqualStrings("S8", info.plan_summary.?.title);
    try testing.expectEqual(@as(i64, 61_200), info.context_tokens);
    try testing.expectEqual(@as(i64, 100), info.usage.?.input);
}

/// Writes `run` of session `session` to a test project.db, created `index` seconds after a
/// fixed time.
fn put_test_run(db: store.Db, session: []const u8, run: Run, index: usize) !void {
    var row = run;
    row.created_ms = 1_700_000_000_000 + @as(i64, @intCast(index)) * 1000;
    try db_module.run_put(db, testing.allocator, &row, session, null);
}

fn test_db_path(buffer: []u8, tmp: *const testing.TmpDir) ![:0]const u8 {
    return std.mem.printSentinel(buffer, ".zig-cache/tmp/{s}/project.db", .{&tmp.sub_path}, 0);
}

// no reference test: the live-only list is new (user request 2026-12-04).
test "workers info: the session list has the 3 live runs among 1000 ended ones" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try test_db_path(&buffer, &tmp);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, path, .read_write, &refusal);
    defer db.close();

    // The live runs are the oldest: a cut that keeps the newest rows drops them first.
    const live = [_]Run{
        .{ .id = "yw_live_queued", .parent = "sup:s_live", .state = .queued },
        .{ .id = "yw_live_running", .parent = "sup:s_live", .state = .running },
        .{ .id = "yw_live_sleeping", .parent = "yw_live_running", .state = .sleeping },
    };
    try db.exec("BEGIN");
    for (live, 0..) |run, index| try put_test_run(db, "s_live", run, index);
    for (0..1000) |index| {
        var id_buffer: [32]u8 = undefined;
        const id = try std.mem.print(&id_buffer, "yw_ended_{d:0>4}", .{index});
        const state: run_module.State = switch (index % 3) {
            0 => .done,
            1 => .failed,
            else => .cancelled,
        };
        const run: Run = .{ .id = id, .parent = "sup:s_live", .state = state, .cleanup = .done };
        try put_test_run(db, "s_live", run, live.len + index);
    }
    try db.exec("COMMIT");

    const workers = try read_workers_db(arena, path, null, "s_live");
    try testing.expectEqual(3, workers.len);
    for (live, workers) |run, worker| try testing.expectEqualStrings(run.id, worker.session);
    try testing.expectEqual(1, workers[2].depth);
}

// no reference test: the live-only list is new (user request 2026-12-04).
test "workers info: the session list keeps a retry and a cleanup that needs you, not the rest" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try test_db_path(&buffer, &tmp);
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, path, .read_write, &refusal);
    defer db.close();

    const CleanupWhy = run_module.CleanupWhy;
    const rows = [_]struct { session: []const u8, run: Run }{
        .{ .session = "s_live", .run = .{ .id = "yw_retry", .state = .failed, .retry_at = 5 } },
        .{ .session = "s_live", .run = .{
            .id = "yw_needs_you",
            .state = .done,
            .cleanup = .waiting,
            .cleanup_why = CleanupWhy.NEEDS_YOU ++ "the worktree holds files",
        } },
        .{ .session = "s_live", .run = .{
            .id = "yw_physical",
            .state = .done,
            .cleanup = .waiting,
            .cleanup_why = CleanupWhy.PHYSICAL,
        } },
        .{ .session = "s_live", .run = .{
            .id = "yw_approved",
            .state = .done,
            .cleanup = .approved,
            .cleanup_why = CleanupWhy.APPROVED,
        } },
        .{ .session = "s_live", .run = .{
            .id = "yw_kept",
            .state = .done,
            .cleanup = .done,
            .cleanup_why = CleanupWhy.NEEDS_YOU ++ "the worktree holds files",
        } },
        .{ .session = "s_live", .run = .{ .id = "yw_failed", .state = .failed } },
        .{ .session = "s_other", .run = .{ .id = "yw_other", .state = .running } },
    };
    for (rows, 0..) |row, index| try put_test_run(db, row.session, row.run, index);

    const workers = try read_workers_db(arena, path, null, "s_live");
    try testing.expectEqual(2, workers.len);
    try testing.expectEqualStrings("yw_retry", workers[0].session);
    try testing.expectEqualStrings("yw_needs_you", workers[1].session);
    try testing.expect(workers[1].needs_you);
}

// no reference test: git grep -n 'net_event' a0301b53d -- src (the net of a worker is new)
test "workers info: load_net_ops names the net, transition and failure of a net's worker" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try std.mem.printSentinel(
        &buffer,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, path, .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(0, (try load_net_ops(arena, db)).len);

    try db.exec(
        \\CREATE TABLE net_run (id TEXT PRIMARY KEY, name TEXT NOT NULL, owner TEXT NOT NULL,
        \\ state TEXT NOT NULL, started INTEGER NOT NULL, updated INTEGER NOT NULL);
        \\CREATE TABLE net_event (run TEXT NOT NULL, seq INTEGER NOT NULL, at INTEGER NOT NULL,
        \\ kind TEXT NOT NULL, data TEXT NOT NULL, PRIMARY KEY (run, seq)) WITHOUT ROWID;
        \\INSERT INTO net_run VALUES ('nr_1', 'review', 's_main', 'running', 10, 20);
        \\INSERT INTO net_event VALUES ('nr_1', 1, 10, 'started', '{}');
        \\INSERT INTO net_event VALUES
        \\ ('nr_1', 2, 20, 'fired', '{"number":3,"transition":"build"}');
    );
    var id_buffer: [19]u8 = undefined;
    const worker = run_module.request_run_id(&id_buffer, "s_main", "nr_1.3");
    const ops = try load_net_ops(arena, db);
    const running = net_of(ops, worker) orelse return error.NoNet;
    try testing.expectEqualStrings("nr_1", running.run);
    try testing.expectEqualStrings("review", running.name);
    try testing.expectEqual(protocol.XNetRunState.running, running.state);
    try testing.expectEqualStrings("build", running.transition);
    try testing.expectEqualStrings("", running.reason);
    try testing.expectEqual(null, net_of(ops, "yw_0000000000000000"));

    try db.exec(
        \\UPDATE net_run SET state = 'failed', updated = 30 WHERE id = 'nr_1';
        \\INSERT INTO net_event VALUES
        \\ ('nr_1', 3, 30, 'failed', '{"message":"the check failed"}');
    );
    const failed = net_of(try load_net_ops(arena, db), worker) orelse return error.NoNet;
    try testing.expectEqual(protocol.XNetRunState.failed, failed.state);
    try testing.expectEqualStrings("the check failed", failed.reason);
    const info = from_run(arena, &.{ .id = worker, .state = .running }, 0, null, failed);
    try testing.expectEqualStrings("build", info.net.?.transition);
}

test "workers info: from_run carries effort on the wire" {
    const codec = @import("../wire/codec.zig");
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_effort: Run = .{
        .id = "yw_eff",
        .state = .running,
        .model = "anthropic/claude-opus-5-5",
        .thinking = .medium,
    };
    const info = from_run(arena, &with_effort, 0, null, null);
    try testing.expectEqual(protocol.WorkerEffort.medium, info.effort);
    var encoded_out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&encoded_out.writer, info);
    const encoded = encoded_out.written();
    try testing.expect(std.mem.find(u8, encoded, "\"effort\":\"medium\"") != null);
    const decoded = try codec.decode(protocol.WorkerInfo, arena, encoded, null);
    try testing.expectEqual(protocol.WorkerEffort.medium, decoded.effort);

    const without_effort: Run = .{
        .id = "yw_unset",
        .state = .running,
        .model = "anthropic/claude-opus-5-5",
        .thinking = .unset,
    };
    const unset_info = from_run(arena, &without_effort, 0, null, null);
    try testing.expectEqual(@as(?protocol.WorkerEffort, null), unset_info.effort);
    var unset_out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&unset_out.writer, unset_info);
    try testing.expect(std.mem.find(u8, unset_out.written(), "\"effort\"") == null);
}
