//! Builds wire `SubagentInfo` views from persisted or live `Run` rows and optional `planner.db`
//! state. Shared by `subagents/list`, `subagent.updated`, session snapshots, and
//! `x-ymir/host/summary`.

const std = @import("std");
const protocol = @import("../wire/protocol.zig");
const store = @import("../store/store.zig");
const db_module = @import("db.zig");
const run_module = @import("run.zig");
const status_module = @import("status.zig");
const git_facts = @import("git_facts.zig");
const planner = @import("planner.zig");
const journal = @import("../workflow/journal.zig");
const subagent_name = @import("subagent_name.zig");

const Run = run_module.Run;

pub const ReadError = store.OpenError || db_module.Error || error{ OutOfMemory, TooManyRuns };

/// The most live runs one session list reads; one more fails with TooManyRuns. No scheduler
/// keeps this many runs alive, so the list never cuts a live run.
pub const LIVE_RUNS_MAX: u32 = db_module.RUNS_ALL_MAX;

/// The live runs of session ?1 (`schema.RUN_LIVE_WHERE`) in creation order, at most ?2 rows.
/// `run_put` writes the session id in `session`.
pub const LIVE_SQL = "SELECT id, state, data FROM run WHERE session = ?1" ++
    " AND " ++ store.schema.RUN_LIVE_WHERE ++ " AND json_valid(data) ORDER BY created, id LIMIT ?2";

comptime {
    // The live condition names the prefix of a cleanup that waits for a person.
    const needs_you = run_module.CleanupWhy.NEEDS_YOU;
    const term = std.fmt.comptimePrint("1, {d}) = '{s}'", .{ needs_you.len, needs_you });
    std.debug.assert(std.mem.find(u8, store.schema.RUN_LIVE_WHERE, term) != null);
}

fn effort_of(thinking: run_module.Thinking) ?protocol.SubagentEffort {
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

/// Converts one `Run` into the wire `SubagentInfo` shape.
pub fn from_run(
    arena: std.mem.Allocator,
    run: *const Run,
    depth: i64,
    plan_summary: ?protocol.SubagentPlanSummary,
    workflow: ?protocol.SubagentWorkflow,
) protocol.SubagentInfo {
    const resolved = status_module.read(run, .{}).status;
    const phase = resolved.phase;
    const reason = resolved.reason;
    const needs_you = run.needs_you();
    const paused = run.state == .sleeping and run.wait_kind == .paused;

    var held_by: []const u8 = "";
    var held_reason: []const u8 = "";
    if (run.held != .none) {
        held_by = @tagName(run.held);
        held_reason = if (run.wait_arg.len > 0) run.wait_arg else "subagents-at-once limit";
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
    const wire_name: []const u8 = blk: {
        if (run.role == .workflow) {
            const generic = run.name.len == 0 or
                std.ascii.eqlIgnoreCase(run.name, "workflow") or
                (run.workflow_name.len > 0 and
                    std.ascii.eqlIgnoreCase(run.name, run.workflow_name));
            if (generic and run.task.len > 0) {
                break :blk subagent_name.resolve_workflow(
                    arena,
                    "",
                    run.workflow_name,
                    run.task,
                ) catch run.name;
            }
        } else if (run.name.len == 0 and run.task.len > 0) {
            const inferred_name = subagent_name.resolve(arena, "", run.task) catch null;
            if (inferred_name) |n| if (n.source != .fallback) break :blk n.text;
        }
        break :blk run.name;
    };

    return .{
        .session = run.id,
        .state = @tagName(run.state),
        .plan = if (run.plan > 0) run.plan else null,
        .step = if (run.step > 0) @as(i64, run.step) else null,
        .model = run.model,
        .effort = effort_of(run.thinking),
        .usage = usage_of(run.usage()),
        .name = wire_name,
        .task = run.task,
        .agent = @tagName(run.role),
        .role = @tagName(run.role),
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
        .workflow = if (run.role == .workflow) workflow else null,
    };
}

/// The last journaled step of one workflow run, from `workflow_step` in `project.db`.
pub const WorkflowStep = struct {
    run: []const u8,
    step: u32,
    verb: journal.Verb,
    state: journal.State,
    reason: []const u8,
};

fn failed_step_reason(
    arena: std.mem.Allocator,
    cause: journal.Cause,
    result_text: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (result_text.len > 0) {
        if (std.json.parseFromSliceLeaky(
            struct { @"error": []const u8 = "" },
            arena,
            result_text,
            .{ .ignore_unknown_fields = true },
        )) |parsed| {
            if (parsed.@"error".len > 0) return parsed.@"error";
        } else |_| {}
    }
    const cause_name = cause.to_sql();
    if (cause_name.len > 0) return try arena.dupe(u8, cause_name);
    return "";
}

/// Why the workflow is where it is: the failure of its last step, else what its last `check`
/// step found when it did not pass.
fn workflow_reason(
    arena: std.mem.Allocator,
    state: journal.State,
    cause: journal.Cause,
    result_text: []const u8,
    check_n: i64,
    check_result: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (state == .failed) return failed_step_reason(arena, cause, result_text);
    return journal.check_note(arena, std.math.cast(u32, check_n) orelse 0, check_result);
}

fn workflow_step_table_exists(db: store.Db) db_module.Error!bool {
    var exists = try db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'workflow_step'",
    );
    defer exists.finalize();
    return try exists.step();
}

/// Loads the last `workflow_step` row per run in one query for an info batch.
/// A `project.db` without `workflow_step` returns an empty slice.
pub fn load_workflow_steps(
    arena: std.mem.Allocator,
    db: store.Db,
) ReadError![]const WorkflowStep {
    if (!try workflow_step_table_exists(db)) return &.{};
    var statement = try db.prepare(
        \\SELECT s.run, s.n, s.verb, s.state, s.cause, coalesce(s.result, ''),
        \\ coalesce(c.n, 0), coalesce(c.result, '')
        \\ FROM workflow_step s
        \\ JOIN (SELECT run, max(n) AS max_n FROM workflow_step GROUP BY run) last
        \\   ON s.run = last.run AND s.n = last.max_n
        \\ LEFT JOIN workflow_step c ON c.run = s.run AND c.n = (SELECT max(n)
        \\   FROM workflow_step WHERE run = s.run AND verb = 'check' AND state = 'done')
        \\ LIMIT ?1
    );
    defer statement.finalize();
    try statement.bind_int(1, LIVE_RUNS_MAX);
    var steps: std.ArrayList(WorkflowStep) = .empty;
    var rows: u32 = 0;
    while (rows < LIVE_RUNS_MAX and try statement.step()) : (rows += 1) {
        const verb = std.meta.stringToEnum(journal.Verb, statement.column_text(2)) orelse
            continue;
        const state = std.meta.stringToEnum(journal.State, statement.column_text(3)) orelse
            continue;
        const cause = journal.Cause.from_sql(statement.column_text(4)) catch .none;
        const step_n_raw = statement.column_int(1);
        const step_n: u32 = if (step_n_raw > 0) @intCast(step_n_raw) else 0;
        const reason = try workflow_reason(
            arena,
            state,
            cause,
            statement.column_text(5),
            statement.column_int(6),
            statement.column_text(7),
        );
        try steps.append(arena, .{
            .run = try arena.dupe(u8, statement.column_text(0)),
            .step = step_n,
            .verb = verb,
            .state = state,
            .reason = reason,
        });
    }
    return steps.items;
}

/// Loads the wire `SubagentWorkflow` for one workflow run from `project.db`.
pub fn load_workflow_for_run(
    arena: std.mem.Allocator,
    db: store.Db,
    run: *const Run,
) ReadError!?protocol.SubagentWorkflow {
    if (run.role != .workflow) return null;
    if (!try workflow_step_table_exists(db)) {
        return if (run.workflow_name.len > 0) .{ .name = run.workflow_name } else null;
    }
    var statement = try db.prepare(
        \\SELECT s.n, s.verb, s.state, s.cause, coalesce(s.result, ''),
        \\ coalesce(c.n, 0), coalesce(c.result, '')
        \\ FROM workflow_step s
        \\ LEFT JOIN workflow_step c ON c.run = s.run AND c.n = (SELECT max(n)
        \\   FROM workflow_step WHERE run = s.run AND verb = 'check' AND state = 'done')
        \\ WHERE s.run = ?1 ORDER BY s.n DESC LIMIT 1
    );
    defer statement.finalize();
    try statement.bind_text(1, run.id);
    if (!try statement.step()) {
        return if (run.workflow_name.len > 0) .{ .name = run.workflow_name } else null;
    }
    const verb = std.meta.stringToEnum(journal.Verb, statement.column_text(1)) orelse {
        return if (run.workflow_name.len > 0) .{ .name = run.workflow_name } else null;
    };
    const state = std.meta.stringToEnum(journal.State, statement.column_text(2)) orelse {
        return if (run.workflow_name.len > 0) .{ .name = run.workflow_name } else null;
    };
    const cause = journal.Cause.from_sql(statement.column_text(3)) catch .none;
    const step_n_raw = statement.column_int(0);
    const step_n: u32 = if (step_n_raw > 0) @intCast(step_n_raw) else 0;
    const reason = try workflow_reason(
        arena,
        state,
        cause,
        statement.column_text(4),
        statement.column_int(5),
        statement.column_text(6),
    );
    return .{
        .name = run.workflow_name,
        .step = step_n,
        .verb = @tagName(verb),
        .state = @tagName(state),
        .reason = reason,
    };
}

/// Builds `SubagentWorkflow` for `run` from the batch's `steps`; null for non-workflow runs.
pub fn workflow_of(steps: []const WorkflowStep, run: *const Run) ?protocol.SubagentWorkflow {
    if (run.role != .workflow) return null;
    for (steps) |*step| {
        if (std.mem.eql(u8, step.run, run.id)) {
            return .{
                .name = run.workflow_name,
                .step = step.step,
                .verb = @tagName(step.verb),
                .state = @tagName(step.state),
                .reason = step.reason,
            };
        }
    }
    return if (run.workflow_name.len > 0) .{ .name = run.workflow_name } else null;
}

/// Loads one subagent's plan summary from `planner_db` (best effort; null when unavailable).
pub fn load_plan_summary(
    arena: std.mem.Allocator,
    planner_db: ?store.Db,
    plan_id: i64,
    step_n: u32,
) ?protocol.SubagentPlanSummary {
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

/// Computes the nesting depth of `run` within `runs` (0 = direct child of a orchestrator session).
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

/// Reads the live subagents of `session_id` (`LIVE_SQL`, every one of them), or the newest
/// `ROWS_MAX` runs of the project, ended ones too, when `session_id` is null, from
/// `project_db_path`, enriching each entry with tree depth and optional plan summary. The result
/// is in start order. A live run whose parent ended has the depth of its nearest live parent.
pub fn read_subagents_db(
    arena: std.mem.Allocator,
    project_db_path: [:0]const u8,
    planner_db_path: ?[:0]const u8,
    session_id: ?[]const u8,
) ReadError![]const protocol.SubagentInfo {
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

    var has_workflow = false;
    for (decoded.items) |*run| {
        if (run.role == .workflow) {
            has_workflow = true;
            break;
        }
    }
    const wf_steps = if (has_workflow) try load_workflow_steps(arena, db) else &.{};
    const out = try arena.alloc(protocol.SubagentInfo, decoded.items.len);
    for (decoded.items, out) |*run, *slot| {
        const depth = depth_in_slice(decoded.items, run);
        const summary = load_plan_summary(arena, planner_db, run.plan, run.step);
        slot.* = from_run(arena, run, depth, summary, workflow_of(wf_steps, run));
    }
    return out;
}

const testing = std.testing;

// no reference test: git grep -n 'SubagentPlanSummary\|diff_ready' a0301b53d -- src
// (rich SubagentInfo wire builder is new in Zig server)
test "subagents info: from_run maps role, phase, reason, flags, diff counts, depth, plan" {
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
        .role = .reviewer,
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

    const summary: protocol.SubagentPlanSummary = .{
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
    try testing.expectEqualStrings("reviewer", info.role);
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
test "subagents info: the session list has the 3 live runs among 1000 ended ones" {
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

    const subagents = try read_subagents_db(arena, path, null, "s_live");
    try testing.expectEqual(3, subagents.len);
    for (live, subagents) |run, subagent| try testing.expectEqualStrings(run.id, subagent.session);
    try testing.expectEqual(1, subagents[2].depth);
}

// no reference test: the live-only list is new (user request 2026-12-04).
test "subagents info: the session list keeps a retry and a cleanup that needs you, not the rest" {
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

    const subagents = try read_subagents_db(arena, path, null, "s_live");
    try testing.expectEqual(2, subagents.len);
    try testing.expectEqualStrings("yw_retry", subagents[0].session);
    try testing.expectEqualStrings("yw_needs_you", subagents[1].session);
    try testing.expect(subagents[1].needs_you);
}

test "subagents info: from_run carries effort on the wire" {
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
    try testing.expectEqual(protocol.SubagentEffort.medium, info.effort);
    var encoded_out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&encoded_out.writer, info);
    const encoded = encoded_out.written();
    try testing.expect(std.mem.find(u8, encoded, "\"effort\":\"medium\"") != null);
    const decoded = try codec.decode(protocol.SubagentInfo, arena, encoded, null);
    try testing.expectEqual(protocol.SubagentEffort.medium, decoded.effort);

    const without_effort: Run = .{
        .id = "yw_unset",
        .state = .running,
        .model = "anthropic/claude-opus-5-5",
        .thinking = .unset,
    };
    const unset_info = from_run(arena, &without_effort, 0, null, null);
    try testing.expectEqual(@as(?protocol.SubagentEffort, null), unset_info.effort);
    var unset_out: std.Io.Writer.Allocating = .init(arena);
    try codec.encode(&unset_out.writer, unset_info);
    try testing.expect(std.mem.find(u8, unset_out.written(), "\"effort\"") == null);
}

test "subagents info: workflow run carries name, step, verb and state of its last row" {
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

    try put_test_run(db, "s_wf", .{
        .id = "yw_wf1",
        .parent = "sup:s_wf",
        .state = .running,
        .role = .workflow,
        .workflow_name = "deploy",
    }, 1);
    const s1 = try journal.journal_begin(db, "yw_wf1", .code, "{}", 10);
    try journal.journal_end(db, s1, .{ .done = "{\"ok\":true}" }, 20);
    _ = try journal.journal_begin(db, "yw_wf1", .check, "{}", 30);

    const subagents = try read_subagents_db(arena, path, null, "s_wf");
    try testing.expectEqual(@as(usize, 1), subagents.len);
    const wf = subagents[0].workflow orelse return error.MissingWorkflow;
    try testing.expectEqualStrings("deploy", wf.name);
    try testing.expectEqual(@as(u32, 2), wf.step);
    try testing.expectEqualStrings("check", wf.verb);
    try testing.expectEqualStrings("running", wf.state);
    try testing.expectEqualStrings("", wf.reason);
}

test "subagents info: failed workflow step carries its reason" {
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

    try put_test_run(db, "s_wf", .{
        .id = "yw_wf_err",
        .parent = "sup:s_wf",
        .state = .running,
        .role = .workflow,
        .workflow_name = "review",
    }, 1);
    const s1 = try journal.journal_begin(db, "yw_wf_err", .check, "{}", 10);
    const fail_json = "{\"ok\":false,\"error\":\"the check failed\"}";
    try journal.journal_end(db, s1, .{
        .failed = .{ .cause = .@"error", .result = fail_json },
    }, 20);

    try put_test_run(db, "s_wf", .{
        .id = "yw_wf_cause",
        .parent = "sup:s_wf",
        .state = .running,
        .role = .workflow,
        .workflow_name = "gate",
    }, 2);
    const s2 = try journal.journal_begin(db, "yw_wf_cause", .gate, "{}", 20);
    try journal.journal_end(db, s2, .{
        .failed = .{ .cause = .host_restart, .result = "{}" },
    }, 30);

    const subagents = try read_subagents_db(arena, path, null, "s_wf");
    try testing.expectEqual(@as(usize, 2), subagents.len);
    const wf_err = subagents[0].workflow orelse return error.MissingWorkflow;
    try testing.expectEqualStrings("review", wf_err.name);
    try testing.expectEqual(@as(u32, 1), wf_err.step);
    try testing.expectEqualStrings("check", wf_err.verb);
    try testing.expectEqualStrings("failed", wf_err.state);
    try testing.expectEqualStrings("the check failed", wf_err.reason);

    const wf_cause = subagents[1].workflow orelse return error.MissingWorkflow;
    try testing.expectEqualStrings("gate", wf_cause.name);
    try testing.expectEqual(@as(u32, 1), wf_cause.step);
    try testing.expectEqualStrings("gate", wf_cause.verb);
    try testing.expectEqualStrings("failed", wf_cause.state);
    try testing.expectEqualStrings("host_restart", wf_cause.reason);
}

test "subagents info: non-workflow run has no workflow field" {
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

    try put_test_run(db, "s_plain", .{
        .id = "yw_plain",
        .parent = "sup:s_plain",
        .state = .running,
        .role = .subagent,
    }, 1);
    _ = try journal.journal_begin(db, "yw_plain", .check, "{}", 10);

    const subagents = try read_subagents_db(arena, path, null, "s_plain");
    try testing.expectEqual(@as(usize, 1), subagents.len);
    try testing.expectEqual(@as(?protocol.SubagentWorkflow, null), subagents[0].workflow);
}

test "subagents info: from_run ignores stale phase on parked sleeping and reactivated queued runs" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Parked sleeping run with stale running/stalled phase projects as idle/waiting_children.
    const parked: Run = .{
        .id = "yw_parked",
        .parent = "sup:s_1",
        .state = .sleeping,
        .wait_kind = .children,
        .phase = .running,
        .reason = .stalled,
    };
    const parked_info = from_run(arena, &parked, 0, null, null);
    try testing.expectEqualStrings("sleeping", parked_info.state);
    try testing.expectEqualStrings("idle", parked_info.phase);
    try testing.expectEqualStrings("waiting_children", parked_info.reason);
    try testing.expect(!parked_info.paused);
    try testing.expectEqualStrings("", parked_info.held_by);

    // Reactivated queued run with stale idle/waiting_message phase projects as queued/resume.
    const waking: Run = .{
        .id = "yw_waking",
        .parent = "sup:s_1",
        .state = .queued,
        .attempts = 1,
        .phase = .idle,
        .reason = .waiting_message,
    };
    const waking_info = from_run(arena, &waking, 0, null, null);
    try testing.expectEqualStrings("queued", waking_info.state);
    try testing.expectEqualStrings("queued", waking_info.phase);
    try testing.expectEqualStrings("resume", waking_info.reason);
}
test "subagents info: from_run derives names for generic workflow and blank worker" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const wf: Run = .{
        .id = "yw_wf1",
        .parent = "sup:s_1",
        .role = .workflow,
        .name = "lane",
        .workflow_name = "lane",
        .task = "Load `zig-lang` skill before writing code.\nFix sidebar worker names",
        .state = .running,
    };
    const wf_info = from_run(arena, &wf, 0, null, .{ .name = "lane" });
    try testing.expectEqualStrings("Fix sidebar worker names", wf_info.name);

    const worker: Run = .{
        .id = "yw_w1",
        .parent = "yw_wf1",
        .role = .subagent,
        .name = "",
        .task = "Fix scroll follow-tail on stream",
        .state = .running,
    };
    const w_info = from_run(arena, &worker, 1, null, null);
    try testing.expectEqualStrings("Fix scroll follow-tail on stream", w_info.name);
}
