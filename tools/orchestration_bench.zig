//! Native Zig Orchestration Fine-Tuning Benchmark Harness (A0-A4, T1-T4).
//!
//!   zig build bench_orchestration -- plan [--arms a0,a1,...] [--tasks t1,t2,t3,t4] [--reps 3]
//!       [--json]
//!   zig build bench_orchestration -- score <project.db> --arm <a0..a4> --task <t1..t4>
//!       [--session <id>] [--json]
//!   zig build bench_orchestration -- compare <base_summary.json> <cand_summary.json>
//!       --arm <a1..a4> [--json]
//!
//! Exit 0 on success or keep, exit 1 on reject, exit 2 on insufficient_data or usage/db error.

const std = @import("std");
const sqlite = @import("sqlite");

pub const DEFAULT_REPS: u32 = 3;
pub const MIN_REPS_PER_ARM: u32 = 3;
pub const SCHEDULE_MAX: u32 = 10_000;
pub const ROWS_MAX: u32 = 16_384;
pub const COLS_MAX: u32 = 128;
pub const FIXPOINT_MAX: u32 = 64;
pub const JSON_BYTES_MAX: usize = 8 * 1024 * 1024;
const EPS: f64 = 1e-9;

const USAGE =
    \\usage:
    \\  zig build bench_orchestration -- plan [--arms a0,a1,...] [--tasks t1,t2,t3,t4]
    \\      [--reps 3] [--json]
    \\  zig build bench_orchestration -- score <project.db> --arm <a0..a4> --task <t1..t4>
    \\      [--session <id>] [--json]
    \\  zig build bench_orchestration -- compare <base_summary.json> <cand_summary.json>
    \\      --arm <a1..a4> [--json]
;

pub const Arm = enum {
    a0,
    a1,
    a2,
    a3,
    a4,

    pub fn spec(arm: Arm) ArmSpec {
        return switch (arm) {
            .a0 => .{
                .arm = .a0,
                .id = "a0",
                .label = "Baseline",
                .description = "main + done{} auto-fill",
            },
            .a1 => .{
                .arm = .a1,
                .id = "a1",
                .label = "Runtime Plumbing",
                .description = "Guide.Context.route, subagent.<verb> workflow aliases, " ++
                    "guide.zig, dotted SIGNATURES",
            },
            .a2 => .{
                .arm = .a2,
                .id = "a2",
                .label = "Prompt & Description Routing",
                .description = "PROMPT_MAIN, roles/orchestrator.txt, roles/subagent.txt, " ++
                    "description.zig",
            },
            .a3 => .{
                .arm = .a3,
                .id = "a3",
                .label = "3-Tier Workflows + Starter Blueprints",
                .description = "3-tier workflows + ~/.ymir/AGENTS.md + starter blueprints",
            },
            .a4 => .{
                .arm = .a4,
                .id = "a4",
                .label = "Deliver/Workflow Parity + Native Blueprints",
                .description = "deliver{}/workflow.* parity + native blueprints + " ++
                    "strategy.resolve()",
            },
        };
    }

    pub fn previous(arm: Arm) ?Arm {
        return switch (arm) {
            .a0 => null,
            .a1 => .a0,
            .a2 => .a1,
            .a3 => .a2,
            .a4 => .a3,
        };
    }

    pub fn parse(text: []const u8) ?Arm {
        return ARM_MAP.get(text);
    }
};

pub const ALL_ARMS = [_]Arm{ .a0, .a1, .a2, .a3, .a4 };

const ARM_MAP = std.StaticStringMap(Arm).initComptime(.{
    .{ "a0", .a0 },
    .{ "A0", .a0 },
    .{ "a1", .a1 },
    .{ "A1", .a1 },
    .{ "a2", .a2 },
    .{ "A2", .a2 },
    .{ "a3", .a3 },
    .{ "A3", .a3 },
    .{ "a4", .a4 },
    .{ "A4", .a4 },
});

pub const ArmSpec = struct {
    arm: Arm,
    id: []const u8,
    label: []const u8,
    description: []const u8,
};

pub const TaskSize = enum { s, m2, l };

pub const ExpectedPrimitive = enum {
    inline_deliver,
    workflow_start,
    workflow_rework,
    agent_orchestrator,
};

pub const Task = enum {
    t1,
    t2,
    t3,
    t4,

    pub fn spec(task: Task) TaskSpec {
        return switch (task) {
            .t1 => .{
                .task = .t1,
                .id = "t1",
                .size = .s,
                .title = "S-size inline edit + deliver{}",
                .expected_primitive = .inline_deliver,
                .requires_review = false,
            },
            .t2 => .{
                .task = .t2,
                .id = "t2",
                .size = .m2,
                .title = "M2 3-slice parallel code + review w1-three-slices",
                .expected_primitive = .workflow_start,
                .requires_review = true,
            },
            .t3 => .{
                .task = .t3,
                .id = "t3",
                .size = .m2,
                .title = "M2 bugfix requiring red/green + review rework loop",
                .expected_primitive = .workflow_rework,
                .requires_review = true,
            },
            .t4 => .{
                .task = .t4,
                .id = "t4",
                .size = .l,
                .title = "L-size open-ended multi-file goal delegated to agent.orchestrator",
                .expected_primitive = .agent_orchestrator,
                .requires_review = true,
            },
        };
    }

    pub fn parse(text: []const u8) ?Task {
        return TASK_MAP.get(text);
    }
};

pub const ALL_TASKS = [_]Task{ .t1, .t2, .t3, .t4 };

const TASK_MAP = std.StaticStringMap(Task).initComptime(.{
    .{ "t1", .t1 },
    .{ "T1", .t1 },
    .{ "t2", .t2 },
    .{ "T2", .t2 },
    .{ "t3", .t3 },
    .{ "T3", .t3 },
    .{ "t4", .t4 },
    .{ "T4", .t4 },
});

pub const TaskSpec = struct {
    task: Task,
    id: []const u8,
    size: TaskSize,
    title: []const u8,
    expected_primitive: ExpectedPrimitive,
    requires_review: bool,
};

pub const Violation = enum {
    v1_loose_fanout,
    v2_status_polling,
    v3_retry_churn,
    v4_unreviewed_risky_code,
    v5_orphan_residue,
};

pub const ViolationCounts = struct {
    v1_loose_fanout: u32 = 0,
    v2_status_polling: u32 = 0,
    v3_retry_churn: u32 = 0,
    v4_unreviewed_risky_code: u32 = 0,
    v5_orphan_residue: u32 = 0,

    pub fn add(counts: *ViolationCounts, kind: Violation, delta: u32) void {
        switch (kind) {
            .v1_loose_fanout => counts.v1_loose_fanout += delta,
            .v2_status_polling => counts.v2_status_polling += delta,
            .v3_retry_churn => counts.v3_retry_churn += delta,
            .v4_unreviewed_risky_code => counts.v4_unreviewed_risky_code += delta,
            .v5_orphan_residue => counts.v5_orphan_residue += delta,
        }
    }

    pub fn get(counts: ViolationCounts, kind: Violation) u32 {
        return switch (kind) {
            .v1_loose_fanout => counts.v1_loose_fanout,
            .v2_status_polling => counts.v2_status_polling,
            .v3_retry_churn => counts.v3_retry_churn,
            .v4_unreviewed_risky_code => counts.v4_unreviewed_risky_code,
            .v5_orphan_residue => counts.v5_orphan_residue,
        };
    }

    pub fn merge(counts: *ViolationCounts, other: ViolationCounts) void {
        inline for (std.enums.values(Violation)) |kind| {
            counts.add(kind, other.get(kind));
        }
    }

    pub fn total(counts: ViolationCounts) u32 {
        var sum: u32 = 0;
        inline for (std.enums.values(Violation)) |kind| {
            sum += counts.get(kind);
        }
        return sum;
    }
};

pub const GateVerdict = enum { keep, reject, insufficient_data };
pub const Subcommand = enum { plan, score, compare };

const PlanFlag = enum { @"--arms", @"--tasks", @"--reps", @"--json" };
const ScoreFlag = enum { @"--arm", @"--task", @"--session", @"--json" };
const CompareFlag = enum { @"--arm", @"--json" };

const RunColumn = enum {
    id,
    parent,
    name,
    state,
    created,
    ended,
    data,
    session,
    orchestrator,
    cost,
    cost_reported,
    cost_estimate,
};
const EventColumn = enum { seq, at, run, kind, text, data };
const MailColumn = enum { id, at, sender, recipient, text, kind, run, status, verdict };

const RunRole = enum {
    main,
    orchestrator,
    oracle,
    subagent,
    reviewer,
    specialist,
    consultant,
    workflow,
    unknown,
};

const RUN_ROLE_MAP = std.StaticStringMap(RunRole).initComptime(.{
    .{ "main", .main },               .{ "orchestrator", .orchestrator },
    .{ "supervisor", .orchestrator }, .{ "oracle", .oracle },
    .{ "subagent", .subagent },       .{ "worker", .subagent },
    .{ "reviewer", .reviewer },       .{ "specialist", .specialist },
    .{ "consultant", .consultant },   .{ "workflow", .workflow },
});

const RunState = enum {
    queued,
    running,
    sleeping,
    done,
    failed,
    cancelled,
    died,
    unknown,

    fn terminal(state: RunState) bool {
        return switch (state) {
            .done, .failed, .cancelled, .died => true,
            .queued, .running, .sleeping, .unknown => false,
        };
    }
};

const RunCleanup = enum { none, waiting, approved, asked, done, unknown };
const RunReport = enum { none, pass, issues, blocked, fail, unknown };
const TaskKind = enum {
    code,
    fix,
    review,
    investigate,
    design,
    docs,
    integrate,
    eval,
    summarize,
    unknown,
};

const EventKind = enum {
    start,
    done,
    failed,
    cancelled,
    died,
    status,
    cleanup,
    limit,
    adopted,
    deliver,
    redo,
    round,
    main_round,
    turn,
    wait,
    blocked,
    main_blocked,
    refusal,
    coord_refusal,
    coord_retry,
    workflow_start,
    workflow_run,
    workflow_rework,
    rework,
    review,
    verdict,
    status_poll,
    poll,
    unknown,
};

const MailKind = enum { status_poll, poll, redo, verdict, review, done, other };
const MailVerdict = enum { approve, changes, pass, fail, none };
const DeliveryStatus = enum { pass, issues, blocked, fail, unknown };

const CoordPrimitive = enum {
    done,
    deliver,
    workflow,
    subagent,
    agent_orchestrator,
    other,

    fn is_coordination(primitive: CoordPrimitive) bool {
        return switch (primitive) {
            .done, .deliver, .workflow, .subagent, .agent_orchestrator => true,
            .other => false,
        };
    }
};

const COORD_EXACT_MAP = std.StaticStringMap(CoordPrimitive).initComptime(.{
    .{ "done", .done },
    .{ "done{}", .done },
    .{ "deliver", .deliver },
    .{ "deliver{}", .deliver },
    .{ "workflow", .workflow },
    .{ "subagent", .subagent },
    .{ "agent.orchestrator", .agent_orchestrator },
    .{ "agent_orchestrator", .agent_orchestrator },
    .{ "orchestrator", .agent_orchestrator },
});

const CoordPrefix = struct {
    prefix: []const u8,
    primitive: CoordPrimitive,
};

const COORD_PREFIXES = [_]CoordPrefix{
    .{ .prefix = "workflow.", .primitive = .workflow },
    .{ .prefix = "subagent.", .primitive = .subagent },
    .{ .prefix = "agent.orchestrator", .primitive = .agent_orchestrator },
    .{ .prefix = "deliver", .primitive = .deliver },
    .{ .prefix = "done", .primitive = .done },
};

fn parse_coord_primitive(text: []const u8) CoordPrimitive {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) return .other;
    if (COORD_EXACT_MAP.get(trimmed)) |prim| return prim;
    for (COORD_PREFIXES) |entry| {
        if (std.mem.startsWith(u8, trimmed, entry.prefix)) return entry.primitive;
    }
    return .other;
}

pub const ScheduleEntry = struct {
    seq: u32,
    rep: u32,
    task: Task,
    arm: Arm,
};

pub const ScheduleError = error{
    OutOfMemory,
    EmptyInput,
    ScheduleTooLarge,
};

/// Generates a deterministic interleaved benchmark schedule across `arms`, `tasks`, and `reps`.
/// Inside each `(rep, task)` block, all arms run once with start offset `(rep + task_idx) % arms`
/// to neutralize time-of-day and provider cache ordering bias.
pub fn build_schedule(
    gpa: std.mem.Allocator,
    arms: []const Arm,
    tasks: []const Task,
    reps: u32,
) ScheduleError![]ScheduleEntry {
    if (arms.len == 0 or tasks.len == 0 or reps == 0) return error.EmptyInput;
    const total_u64: u64 = @as(u64, reps) * @as(u64, @intCast(tasks.len)) *
        @as(u64, @intCast(arms.len));
    if (total_u64 > SCHEDULE_MAX) return error.ScheduleTooLarge;
    const total: usize = @intCast(total_u64);
    const entries = try gpa.alloc(ScheduleEntry, total);
    var idx: usize = 0;
    for (0..reps) |rep_idx| {
        for (tasks, 0..) |task, task_idx| {
            const offset = (rep_idx + task_idx) % arms.len;
            for (0..arms.len) |arm_pos| {
                const arm = arms[(offset + arm_pos) % arms.len];
                entries[idx] = .{
                    .seq = @intCast(idx + 1),
                    .rep = @intCast(rep_idx + 1),
                    .task = task,
                    .arm = arm,
                };
                idx += 1;
            }
        }
    }
    return entries;
}

pub const RunScore = struct {
    arm: Arm,
    task: Task,
    // Priority 1: First-delivery pass rate
    first_delivery_pass: bool = false,
    redo_rounds: u32 = 0,
    // Priority 2: main rounds & main blocked wall time
    main_rounds: u32 = 0,
    main_blocked_ms: i64 = 0,
    // Priority 3: Coordination retry count
    coord_retries: u32 = 0,
    // Priority 4: Primitive adoption & V1-V5 violations
    expected_primitive: ExpectedPrimitive = .inline_deliver,
    expected_primitive_adopted: bool = false,
    workflow_used: bool = false,
    workflow_first_try: bool = false,
    orchestrator_used: bool = false,
    violations: ViolationCounts = .{},
    violations_total: u32 = 0,
    // Priority 5: Total wall time & total tree tokens/cost
    wall_ms: i64 = 0,
    tree_tokens: i64 = 0,
    tree_cost: f64 = 0,
};

pub const MetricStats = struct {
    mean: f64 = 0,
    median: f64 = 0,
    total: f64 = 0,
};

pub const ArmSummary = struct {
    arm: Arm,
    samples: u32 = 0,
    // Priority 1
    first_delivery_passes: u32 = 0,
    first_delivery_pass_rate: f64 = 0,
    redo_rounds: MetricStats = .{},
    // Priority 2
    main_rounds: MetricStats = .{},
    main_blocked_ms: MetricStats = .{},
    // Priority 3
    coord_retries: MetricStats = .{},
    // Priority 4
    expected_primitive_adopted: u32 = 0,
    expected_primitive_rate: f64 = 0,
    m2_runs: u32 = 0,
    m2_workflow_runs: u32 = 0,
    m2_workflow_adoption: f64 = 0,
    l_runs: u32 = 0,
    l_orchestrator_runs: u32 = 0,
    l_orchestrator_adoption: f64 = 0,
    workflow_attempts: u32 = 0,
    workflow_first_try_passes: u32 = 0,
    workflow_first_try_rate: f64 = 0,
    violations: ViolationCounts = .{},
    violations_total: u32 = 0,
    violations_per_run: MetricStats = .{},
    // Priority 5
    wall_ms: MetricStats = .{},
    tree_tokens: MetricStats = .{},
    tree_cost: MetricStats = .{},
};

pub const ScoreReport = struct {
    summary: ArmSummary,
    runs: []const RunScore,
};

pub const PriorityDeltas = struct {
    // Priority 1
    first_delivery_pass_delta: f64 = 0,
    // Priority 2
    main_rounds_delta: f64 = 0,
    main_rounds_change_pct: f64 = 0,
    main_blocked_ms_delta: f64 = 0,
    // Priority 3
    coord_retries_delta: f64 = 0,
    coord_retries_change_pct: f64 = 0,
    // Priority 4
    workflow_first_try_delta: f64 = 0,
    m2_workflow_adoption_delta: f64 = 0,
    l_orchestrator_adoption_delta: f64 = 0,
    violations_delta: f64 = 0,
    // Priority 5
    wall_ms_delta: f64 = 0,
    tree_tokens_delta: f64 = 0,
    tree_cost_delta: f64 = 0,
};

pub const GateDecision = struct {
    arm: Arm,
    verdict: GateVerdict,
    reason: []const u8,
    priority_deltas: PriorityDeltas,
};

pub const ScoreError = sqlite.Error || error{
    OutOfMemory,
    TooManyRows,
    TooManyColumns,
    MissingRunTable,
    SqlBufferOverflow,
};

pub const ParseSummaryError = std.json.ParseError(std.json.Scanner) || error{
    OutOfMemory,
    InvalidSummary,
};

pub const RunError = ScoreError || ScheduleError || ParseSummaryError || std.Io.Writer.Error ||
    std.Io.Dir.ReadFileAllocError || error{Usage};

const RunRow = struct {
    id: []const u8,
    parent: []const u8,
    name: []const u8,
    session: []const u8,
    orchestrator: []const u8,
    state: RunState,
    created: i64,
    ended: i64,
    role: RunRole,
    kind: TaskKind,
    cleanup: RunCleanup,
    report: RunReport,
    workflow_name: []const u8,
    of_run: []const u8,
    verdict: MailVerdict,
    tokens: i64,
    cost: f64,
    turns: u32,
    calls: u32,
    restarts: u32,
    attempts: u32,
    retry_n: u32,
    active_ms: i64,
    blocked_ms: i64,
    redo_rounds: u32,
    coord_retries: u32,
    no_done_nudged: bool,
    explicit_first_pass: ?bool,
    delivered: bool,
    rework: bool,
    has_red_green: bool,
    has_worktree: bool,
};

const EventRow = struct {
    at: i64,
    run: []const u8,
    kind: EventKind,
    text: []const u8,
    tool: []const u8,
    status: DeliveryStatus,
    pass_flag: ?bool,
    blocked_ms: i64,
    verdict: MailVerdict,
    redo_count: u32,
};

const MailRow = struct {
    sender: []const u8,
    recipient: []const u8,
    run: []const u8,
    kind: MailKind,
    status: DeliveryStatus,
    verdict: MailVerdict,
};

fn table_exists(db: sqlite.Db, name: []const u8) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return stmt.step();
}

fn inspect_columns(
    comptime ColEnum: type,
    db: sqlite.Db,
    table_name: []const u8,
) ScoreError!std.EnumSet(ColEnum) {
    var sql_buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    w.print("PRAGMA table_info({s})", .{table_name}) catch return error.SqlBufferOverflow;
    var stmt = try db.prepare(w.buffered());
    defer stmt.finalize();
    var set: std.EnumSet(ColEnum) = .empty;
    for (0..COLS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (stmt.column_count() < 2) continue;
        const col_name = stmt.column_text(1);
        if (std.meta.stringToEnum(ColEnum, col_name)) |col| {
            set.insert(col);
        }
    } else {
        return error.TooManyColumns;
    }
    return set;
}

fn parse_bool_column(stmt: sqlite.Statement, col: u32) ?bool {
    return switch (stmt.column_type(col)) {
        .null => null,
        .integer => stmt.column_int(col) != 0,
        .float => stmt.column_float(col) != 0.0,
        .text => blk: {
            const raw = std.mem.trim(u8, stmt.column_text(col), " \t\r\n");
            break :blk BOOL_MAP.get(raw);
        },
        .blob => null,
    };
}

const BOOL_MAP = std.StaticStringMap(bool).initComptime(.{
    .{ "1", true },
    .{ "true", true },
    .{ "TRUE", true },
    .{ "0", false },
    .{ "false", false },
    .{ "FALSE", false },
});

fn parse_u32_clamped(val: i64) u32 {
    if (val <= 0) return 0;
    return std.math.cast(u32, val) orelse std.math.maxInt(u32);
}

fn load_runs(
    db: sqlite.Db,
    arena: std.mem.Allocator,
) ScoreError![]RunRow {
    if (!try table_exists(db, "run")) return error.MissingRunTable;
    const cols = try inspect_columns(RunColumn, db, "run");

    const session_expr = if (cols.contains(.session)) "coalesce(session, '')" else "''";
    const orch_expr = if (cols.contains(.orchestrator)) "coalesce(orchestrator, '')" else "''";
    const cost_rep_expr = if (cols.contains(.cost_reported))
        "coalesce(cost_reported, 0.0)"
    else if (cols.contains(.cost))
        "coalesce(cost, 0.0)"
    else
        "0.0";
    const cost_est_expr = if (cols.contains(.cost_estimate)) "cost_estimate" else "NULL";
    const has_data = cols.contains(.data);

    var sql_buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    const d_expr = if (has_data) "CASE WHEN json_valid(data) THEN data ELSE '{}' END" else "'{}'";
    w.print(
        \\SELECT
        \\  coalesce(id, ''), coalesce(parent, ''), coalesce(name, ''),
        \\  coalesce(state, ''), coalesce(created, 0), coalesce(ended, 0),
        \\  {s}, {s}, {s}, {s},
        \\  coalesce(json_extract(d, '$.role'), json_extract(d, '$.agent'), ''),
        \\  coalesce(json_extract(d, '$.kind'), ''),
        \\  coalesce(json_extract(d, '$.cleanup'), ''),
        \\  coalesce(json_extract(d, '$.report'), ''),
        \\  coalesce(json_extract(d, '$.workflow_name'),
        \\           json_extract(d, '$.native_workflow'), ''),
        \\  coalesce(json_extract(d, '$.of'), ''),
        \\  coalesce(json_extract(d, '$.verdict'), ''),
        \\  coalesce(json_extract(d, '$.input'), 0) +
        \\    coalesce(json_extract(d, '$.output'), 0) +
        \\    coalesce(json_extract(d, '$.cache_read'), 0) +
        \\    coalesce(json_extract(d, '$.cache_write'), 0),
        \\  coalesce(json_extract(d, '$.tokens'), 0),
        \\  coalesce(json_extract(d, '$.cost_reported'),
        \\           json_extract(d, '$.cost'), 0.0),
        \\  json_extract(d, '$.cost_estimate'),
        \\  coalesce(json_extract(d, '$.turns'), 0),
        \\  coalesce(json_extract(d, '$.calls'), 0),
        \\  coalesce(json_extract(d, '$.restarts'), 0),
        \\  coalesce(json_extract(d, '$.attempts'), 0),
        \\  coalesce(json_extract(d, '$.retry_n'), 0),
        \\  coalesce(json_extract(d, '$.active_ms'), 0),
        \\  coalesce(json_extract(d, '$.main_blocked_ms'),
        \\           json_extract(d, '$.blocked_ms'),
        \\           json_extract(d, '$.stall_ms'), 0),
        \\  coalesce(json_extract(d, '$.redo_rounds'), 0),
        \\  coalesce(json_extract(d, '$.coord_retries'), 0),
        \\  coalesce(json_extract(d, '$.no_done_nudged'), 0),
        \\  json_extract(d, '$.first_delivery_pass'),
        \\  coalesce(json_extract(d, '$.delivered'), 0),
        \\  coalesce(json_extract(d, '$.rework'),
        \\           json_extract(d, '$.rework_rounds'), 0),
        \\  coalesce(json_extract(d, '$.report_red_green'), ''),
        \\  coalesce(json_extract(d, '$.worktree'), 0),
        \\  coalesce(json_extract(d, '$.wt_branch'), '')
        \\FROM (SELECT *, {s} AS d FROM run) ORDER BY created, id LIMIT ?1
    ,
        .{ session_expr, orch_expr, cost_rep_expr, cost_est_expr, d_expr },
    ) catch return error.SqlBufferOverflow;

    var stmt = try db.prepare(w.buffered());
    defer stmt.finalize();
    try stmt.bind_int(1, @as(i64, ROWS_MAX) + 1);

    var list: std.ArrayList(RunRow) = .empty;
    for (0..ROWS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (list.items.len >= ROWS_MAX) return error.TooManyRows;

        const id = try arena.dupe(u8, stmt.column_text(0));
        const parent = try arena.dupe(u8, stmt.column_text(1));
        const name = try arena.dupe(u8, stmt.column_text(2));
        const state = std.meta.stringToEnum(RunState, stmt.column_text(3)) orelse .unknown;
        const created = stmt.column_int(4);
        const ended = stmt.column_int(5);
        const session = try arena.dupe(u8, stmt.column_text(6));
        const orchestrator = try arena.dupe(u8, stmt.column_text(7));
        const col_cost_rep = stmt.column_float(8);
        const col_cost_est: ?f64 = if (stmt.column_type(9) == .null)
            null
        else
            stmt.column_float(9);

        const role_text = stmt.column_text(10);
        const role: RunRole = if (role_text.len != 0)
            RUN_ROLE_MAP.get(role_text) orelse .unknown
        else if (RUN_ROLE_MAP.get(name)) |r|
            r
        else if (RUN_ROLE_MAP.get(id)) |r|
            r
        else
            .subagent;

        const kind = std.meta.stringToEnum(TaskKind, stmt.column_text(11)) orelse .unknown;
        const cleanup_text = stmt.column_text(12);
        const cleanup: RunCleanup = if (cleanup_text.len == 0)
            .none
        else
            std.meta.stringToEnum(RunCleanup, cleanup_text) orelse .unknown;
        const report_text = stmt.column_text(13);
        const report: RunReport = if (report_text.len == 0)
            .none
        else
            std.meta.stringToEnum(RunReport, report_text) orelse .unknown;
        const workflow_name = try arena.dupe(u8, stmt.column_text(14));
        const of_run = try arena.dupe(u8, stmt.column_text(15));
        const verdict = std.meta.stringToEnum(MailVerdict, stmt.column_text(16)) orelse .none;

        const usage_tokens = stmt.column_int(17);
        const fallback_tokens = stmt.column_int(18);
        const tokens = if (usage_tokens > 0) usage_tokens else @max(fallback_tokens, 0);

        const data_cost_rep = stmt.column_float(19);
        const data_cost_est: ?f64 = if (stmt.column_type(20) == .null)
            null
        else
            stmt.column_float(20);
        const cost: f64 = if (col_cost_rep > 0)
            col_cost_rep
        else if (data_cost_rep > 0)
            data_cost_rep
        else if (col_cost_est) |est|
            est
        else if (data_cost_est) |est|
            est
        else
            0.0;

        const wt_branch = stmt.column_text(36);
        try list.append(arena, .{
            .id = id,
            .parent = parent,
            .name = name,
            .session = session,
            .orchestrator = orchestrator,
            .state = state,
            .created = created,
            .ended = ended,
            .role = role,
            .kind = kind,
            .cleanup = cleanup,
            .report = report,
            .workflow_name = workflow_name,
            .of_run = of_run,
            .verdict = verdict,
            .tokens = tokens,
            .cost = if (std.math.isFinite(cost) and cost >= 0) cost else 0.0,
            .turns = parse_u32_clamped(stmt.column_int(21)),
            .calls = parse_u32_clamped(stmt.column_int(22)),
            .restarts = parse_u32_clamped(stmt.column_int(23)),
            .attempts = parse_u32_clamped(stmt.column_int(24)),
            .retry_n = parse_u32_clamped(stmt.column_int(25)),
            .active_ms = @max(stmt.column_int(26), 0),
            .blocked_ms = @max(stmt.column_int(27), 0),
            .redo_rounds = parse_u32_clamped(stmt.column_int(28)),
            .coord_retries = parse_u32_clamped(stmt.column_int(29)),
            .no_done_nudged = stmt.column_int(30) != 0,
            .explicit_first_pass = parse_bool_column(stmt, 31),
            .delivered = stmt.column_int(32) != 0,
            .rework = stmt.column_int(33) != 0,
            .has_red_green = stmt.column_text(34).len != 0,
            .has_worktree = stmt.column_int(35) != 0 or wt_branch.len != 0,
        });
    }
    return list.toOwnedSlice(arena);
}

fn load_events(
    db: sqlite.Db,
    arena: std.mem.Allocator,
) ScoreError![]EventRow {
    if (!try table_exists(db, "event")) return &.{};
    const cols = try inspect_columns(EventColumn, db, "event");

    const payload_col = if (cols.contains(.data))
        "CASE WHEN json_valid(data) THEN data WHEN json_valid(text) THEN text ELSE '{}' END"
    else if (cols.contains(.text))
        "CASE WHEN json_valid(text) THEN text ELSE '{}' END"
    else
        "'{}'";
    const text_expr = if (cols.contains(.text)) "coalesce(text, '')" else "''";
    const at_expr = if (cols.contains(.at)) "coalesce(at, 0)" else "0";
    const run_expr = if (cols.contains(.run)) "coalesce(run, '')" else "''";
    const kind_expr = if (cols.contains(.kind)) "coalesce(kind, '')" else "''";
    const order_expr = if (cols.contains(.seq)) "seq" else "rowid";

    var sql_buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    w.print(
        \\SELECT
        \\  {s}, {s}, {s}, {s},
        \\  coalesce(json_extract(p, '$.tool'), json_extract(p, '$.primitive'),
        \\           json_extract(p, '$.op'), ''),
        \\  coalesce(json_extract(p, '$.status'), ''),
        \\  json_extract(p, '$.pass'),
        \\  coalesce(json_extract(p, '$.blocked_ms'), json_extract(p, '$.ms'), 0),
        \\  coalesce(json_extract(p, '$.verdict'), ''),
        \\  coalesce(json_extract(p, '$.redo'), json_extract(p, '$.redo_rounds'), 0)
        \\FROM (SELECT *, {s} AS p FROM event) ORDER BY {s} LIMIT ?1
    ,
        .{ at_expr, run_expr, kind_expr, text_expr, payload_col, order_expr },
    ) catch return error.SqlBufferOverflow;

    var stmt = try db.prepare(w.buffered());
    defer stmt.finalize();
    try stmt.bind_int(1, @as(i64, ROWS_MAX) + 1);

    var list: std.ArrayList(EventRow) = .empty;
    for (0..ROWS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (list.items.len >= ROWS_MAX) return error.TooManyRows;
        const raw_text = stmt.column_text(3);
        const status_text = stmt.column_text(5);
        const status: DeliveryStatus = if (status_text.len != 0)
            std.meta.stringToEnum(DeliveryStatus, status_text) orelse .unknown
        else
            std.meta.stringToEnum(DeliveryStatus, std.mem.trim(u8, raw_text, " \t\r\n")) orelse
                .unknown;
        const tool_raw = stmt.column_text(4);
        const tool = if (tool_raw.len != 0) tool_raw else raw_text;

        try list.append(arena, .{
            .at = stmt.column_int(0),
            .run = try arena.dupe(u8, stmt.column_text(1)),
            .kind = std.meta.stringToEnum(EventKind, stmt.column_text(2)) orelse .unknown,
            .text = try arena.dupe(u8, raw_text),
            .tool = try arena.dupe(u8, tool),
            .status = status,
            .pass_flag = parse_bool_column(stmt, 6),
            .blocked_ms = @max(stmt.column_int(7), 0),
            .verdict = std.meta.stringToEnum(MailVerdict, stmt.column_text(8)) orelse .none,
            .redo_count = parse_u32_clamped(stmt.column_int(9)),
        });
    }
    return list.toOwnedSlice(arena);
}

fn load_mail(
    db: sqlite.Db,
    arena: std.mem.Allocator,
) ScoreError![]MailRow {
    if (!try table_exists(db, "mail")) return &.{};
    const cols = try inspect_columns(MailColumn, db, "mail");

    const sender_expr = if (cols.contains(.sender)) "coalesce(sender, '')" else "''";
    const recipient_expr = if (cols.contains(.recipient)) "coalesce(recipient, '')" else "''";
    const run_expr = if (cols.contains(.run)) "coalesce(run, '')" else "''";
    const kind_expr = if (cols.contains(.kind)) "coalesce(kind, '')" else "''";
    const status_expr = if (cols.contains(.status)) "coalesce(status, '')" else "''";
    const verdict_expr = if (cols.contains(.verdict)) "coalesce(verdict, '')" else "''";

    var sql_buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    w.print(
        "SELECT {s}, {s}, {s}, {s}, {s}, {s} FROM mail ORDER BY rowid LIMIT ?1",
        .{ sender_expr, recipient_expr, run_expr, kind_expr, status_expr, verdict_expr },
    ) catch return error.SqlBufferOverflow;

    var stmt = try db.prepare(w.buffered());
    defer stmt.finalize();
    try stmt.bind_int(1, @as(i64, ROWS_MAX) + 1);

    var list: std.ArrayList(MailRow) = .empty;
    for (0..ROWS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (list.items.len >= ROWS_MAX) return error.TooManyRows;
        try list.append(arena, .{
            .sender = try arena.dupe(u8, stmt.column_text(0)),
            .recipient = try arena.dupe(u8, stmt.column_text(1)),
            .run = try arena.dupe(u8, stmt.column_text(2)),
            .kind = std.meta.stringToEnum(MailKind, stmt.column_text(3)) orelse .other,
            .status = std.meta.stringToEnum(DeliveryStatus, stmt.column_text(4)) orelse .unknown,
            .verdict = std.meta.stringToEnum(MailVerdict, stmt.column_text(5)) orelse .none,
        });
    }
    return list.toOwnedSlice(arena);
}

fn matches_session_id(candidate: []const u8, sid: []const u8) bool {
    if (std.mem.eql(u8, candidate, sid)) return true;
    const sup_prefix = "sup:";
    if (std.mem.startsWith(u8, candidate, sup_prefix)) {
        return std.mem.eql(u8, candidate[sup_prefix.len..], sid);
    }
    return false;
}

fn is_root_parent(parent: []const u8, main_id: ?[]const u8) bool {
    if (parent.len == 0) return true;
    if (std.mem.startsWith(u8, parent, "sup:")) return true;
    if (main_id) |mid| {
        if (std.mem.eql(u8, parent, mid)) return true;
    }
    return false;
}

/// Scores a single run tree (optionally filtered to `session_filter`) from a SQLite `project.db`.
pub fn score_run_tree(
    db: sqlite.Db,
    gpa: std.mem.Allocator,
    arm: Arm,
    task: Task,
    session_filter: ?[]const u8,
) ScoreError!RunScore {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all_runs = try load_runs(db, arena);
    const all_events = try load_events(db, arena);
    const all_mail = try load_mail(db, arena);

    return score_loaded_rows(arena, all_runs, all_events, all_mail, arm, task, session_filter);
}

/// Scores all distinct sessions in `project.db` (or the single `session_filter` when given) and
/// returns both the per-run scores and the aggregated `ArmSummary`.
pub fn score_db(
    db: sqlite.Db,
    gpa: std.mem.Allocator,
    arm: Arm,
    task: Task,
    session_filter: ?[]const u8,
) ScoreError!ScoreReport {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const all_runs = try load_runs(db, arena);
    const all_events = try load_events(db, arena);
    const all_mail = try load_mail(db, arena);

    if (session_filter) |sid| {
        const single = try score_loaded_rows(
            arena,
            all_runs,
            all_events,
            all_mail,
            arm,
            task,
            sid,
        );
        const runs_slice = try gpa.alloc(RunScore, 1);
        errdefer gpa.free(runs_slice);
        runs_slice[0] = single;
        const summary = try summarize_runs(gpa, arm, runs_slice);
        return .{ .summary = summary, .runs = runs_slice };
    }

    // Collect distinct non-empty session ids across runs; if <= 1, score the whole DB as 1 sample.
    var sessions: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (all_runs) |row| {
        const sid = if (row.session.len != 0)
            row.session
        else if (row.orchestrator.len != 0)
            row.orchestrator
        else
            "";
        if (sid.len == 0) continue;
        if (!seen.contains(sid)) {
            try seen.put(arena, sid, {});
            try sessions.append(arena, sid);
        }
    }

    if (sessions.items.len <= 1) {
        const single = try score_loaded_rows(
            arena,
            all_runs,
            all_events,
            all_mail,
            arm,
            task,
            null,
        );
        const runs_slice = try gpa.alloc(RunScore, 1);
        errdefer gpa.free(runs_slice);
        runs_slice[0] = single;
        const summary = try summarize_runs(gpa, arm, runs_slice);
        return .{ .summary = summary, .runs = runs_slice };
    }

    const runs_slice = try gpa.alloc(RunScore, sessions.items.len);
    errdefer gpa.free(runs_slice);
    for (sessions.items, 0..) |sid, idx| {
        runs_slice[idx] = try score_loaded_rows(
            arena,
            all_runs,
            all_events,
            all_mail,
            arm,
            task,
            sid,
        );
    }
    const summary = try summarize_runs(gpa, arm, runs_slice);
    return .{ .summary = summary, .runs = runs_slice };
}

fn score_loaded_rows(
    arena: std.mem.Allocator,
    all_runs: []const RunRow,
    all_events: []const EventRow,
    all_mail: []const MailRow,
    arm: Arm,
    task: Task,
    session_filter: ?[]const u8,
) ScoreError!RunScore {
    // 1. Filter runs belonging to the requested session tree (including transitive descendants).
    var run_ids: std.StringHashMapUnmanaged(RunRole) = .empty;
    var matched_runs: std.ArrayList(RunRow) = .empty;

    if (session_filter) |sid| {
        const included = try arena.alloc(bool, all_runs.len);
        @memset(included, false);
        for (all_runs, 0..) |row, idx| {
            if (matches_session_id(row.session, sid) or
                matches_session_id(row.orchestrator, sid) or
                matches_session_id(row.parent, sid) or
                matches_session_id(row.id, sid))
            {
                included[idx] = true;
                try run_ids.put(arena, row.id, row.role);
            }
        }
        // Propagate membership to child runs through parent -> id links.
        for (0..FIXPOINT_MAX) |_| {
            var changed = false;
            for (all_runs, 0..) |row, idx| {
                if (included[idx]) continue;
                if (row.parent.len != 0 and run_ids.contains(row.parent)) {
                    included[idx] = true;
                    try run_ids.put(arena, row.id, row.role);
                    changed = true;
                }
            }
            if (!changed) break;
        }
        for (all_runs, 0..) |row, idx| {
            if (included[idx]) try matched_runs.append(arena, row);
        }
    } else {
        for (all_runs) |row| {
            try run_ids.put(arena, row.id, row.role);
            try matched_runs.append(arena, row);
        }
    }

    const runs = matched_runs.items;

    // 2. Identify main run, workflow runs, orchestrator runs, reviewer runs, and code runs.
    var main_run: ?RunRow = null;
    var workflow_runs: u32 = 0;
    var orchestrator_runs: u32 = 0;
    var reviewer_runs: u32 = 0;
    var code_runs: u32 = 0;
    var rework_seen = false;
    var red_green_seen = false;
    var orphan_residue: u32 = 0;
    var tree_tokens: i64 = 0;
    var tree_cost: f64 = 0;
    var min_created: ?i64 = null;
    var max_ended: ?i64 = null;
    var coord_retries: u32 = 0;
    var run_redo_rounds: u32 = 0;
    var excessive_restarts: u32 = 0;
    var any_run_failed = false;
    var any_delivered = false;

    for (runs) |row| {
        if (row.role == .main and main_run == null) main_run = row;
        switch (row.role) {
            .workflow => workflow_runs += 1,
            .orchestrator => orchestrator_runs += 1,
            .reviewer => reviewer_runs += 1,
            .subagent => code_runs += 1,
            .main, .oracle, .specialist, .consultant, .unknown => {},
        }
        if (row.workflow_name.len != 0 and row.role != .workflow) workflow_runs += 1;
        if (row.kind == .review or row.of_run.len != 0) reviewer_runs += 1;
        if (row.kind == .code or row.kind == .fix or row.has_worktree) code_runs += 1;
        if (row.rework or row.verdict == .changes) rework_seen = true;
        if (row.has_red_green) red_green_seen = true;
        if (row.delivered) any_delivered = true;

        tree_tokens += row.tokens;
        tree_cost += row.cost;
        coord_retries += row.coord_retries;
        if (row.no_done_nudged) coord_retries += 1;
        run_redo_rounds += row.redo_rounds;

        if (row.created > 0) {
            min_created = if (min_created) |cur| @min(cur, row.created) else row.created;
        }
        if (row.ended > 0) {
            max_ended = if (max_ended) |cur| @max(cur, row.ended) else row.ended;
        }
        switch (row.state) {
            .failed, .died, .cancelled => any_run_failed = true,
            .done, .queued, .running, .sleeping, .unknown => {},
        }
        // V5: orphan uncleaned worktrees/branches or live non-terminal child runs.
        const uncleaned = switch (row.cleanup) {
            .waiting, .asked => true,
            .none, .approved, .done, .unknown => false,
        };
        const live_orphan = !row.state.terminal() and row.role != .main;
        if (uncleaned or live_orphan) orphan_residue += 1;

        const restart_count = @max(row.restarts, row.retry_n);
        if (restart_count >= 2) {
            excessive_restarts += restart_count - 1;
        }
    }

    // 3. Check direct loose fan-out from main / sup: (V1).
    const main_id: ?[]const u8 = if (main_run) |m| m.id else null;
    var direct_loose_subagents: u32 = 0;
    for (runs) |row| {
        if (row.role != .subagent) continue;
        if (is_root_parent(row.parent, main_id)) {
            direct_loose_subagents += 1;
        } else if (run_ids.get(row.parent)) |parent_role| {
            switch (parent_role) {
                .workflow, .orchestrator => {},
                else => direct_loose_subagents += 1,
            }
        }
    }

    // 4. Scan events belonging to this tree.
    var deliver_events: u32 = 0;
    var first_deliver_pass: ?bool = null;
    var event_redo_rounds: u32 = 0;
    var main_round_events: u32 = 0;
    var event_blocked_ms: i64 = 0;
    var workflow_coord_retries: u32 = 0;
    var workflow_event_seen = false;
    var review_event_seen = false;
    var status_poll_events: u32 = 0;
    var repeated_status_events: u32 = 0;
    var min_event_at: ?i64 = null;
    var max_event_at: ?i64 = null;

    for (all_events) |ev| {
        if (session_filter) |sid| {
            const belongs = run_ids.contains(ev.run) or matches_session_id(ev.run, sid);
            if (!belongs) continue;
        }
        if (ev.at > 0) {
            min_event_at = if (min_event_at) |cur| @min(cur, ev.at) else ev.at;
            max_event_at = if (max_event_at) |cur| @max(cur, ev.at) else ev.at;
        }
        switch (ev.kind) {
            .deliver => {
                deliver_events += 1;
                any_delivered = true;
                if (ev.redo_count > 0) event_redo_rounds += ev.redo_count;
                if (deliver_events == 1) {
                    if (ev.pass_flag) |p| {
                        first_deliver_pass = p;
                    } else switch (ev.status) {
                        .pass => first_deliver_pass = true,
                        .issues, .blocked, .fail => first_deliver_pass = false,
                        .unknown => first_deliver_pass = true,
                    }
                }
            },
            .redo => {
                event_redo_rounds += if (ev.redo_count > 0) ev.redo_count else 1;
            },
            .round, .main_round, .turn => {
                const is_main_ev = ev.run.len == 0 or
                    (main_id != null and std.mem.eql(u8, ev.run, main_id.?)) or
                    (session_filter != null and matches_session_id(ev.run, session_filter.?)) or
                    (run_ids.get(ev.run) == .main);
                if (is_main_ev) main_round_events += 1;
                event_blocked_ms += ev.blocked_ms;
            },
            .wait, .blocked, .main_blocked => {
                event_blocked_ms += ev.blocked_ms;
            },
            .refusal => {
                const prim = parse_coord_primitive(ev.tool);
                if (prim.is_coordination()) {
                    coord_retries += 1;
                    if (prim == .workflow) workflow_coord_retries += 1;
                }
            },
            .coord_refusal, .coord_retry => {
                const prim = parse_coord_primitive(ev.tool);
                coord_retries += 1;
                if (prim == .workflow) workflow_coord_retries += 1;
            },
            .workflow_start, .workflow_run => {
                workflow_event_seen = true;
            },
            .workflow_rework, .rework => {
                workflow_event_seen = true;
                rework_seen = true;
            },
            .review, .verdict => {
                review_event_seen = true;
                if (ev.verdict == .changes) rework_seen = true;
            },
            .status_poll, .poll => {
                status_poll_events += 1;
            },
            .status => {
                const is_main_status = ev.run.len == 0 or
                    (main_id != null and std.mem.eql(u8, ev.run, main_id.?)) or
                    (session_filter != null and matches_session_id(ev.run, session_filter.?)) or
                    (run_ids.get(ev.run) == .main);
                if (is_main_status) repeated_status_events += 1;
            },
            .start, .done, .failed, .cancelled, .died, .cleanup, .limit, .adopted, .unknown => {},
        }
    }

    // 5. Scan optional mail rows belonging to this tree.
    var mail_review_seen = false;
    var mail_redo_rounds: u32 = 0;
    for (all_mail) |m| {
        if (session_filter) |sid| {
            const belongs = run_ids.contains(m.sender) or
                run_ids.contains(m.recipient) or
                run_ids.contains(m.run) or
                matches_session_id(m.sender, sid) or
                matches_session_id(m.recipient, sid);
            if (!belongs) continue;
        }
        switch (m.kind) {
            .status_poll, .poll => status_poll_events += 1,
            .redo => mail_redo_rounds += 1,
            .review, .verdict => mail_review_seen = true,
            .done, .other => {},
        }
        switch (m.verdict) {
            .approve, .pass => mail_review_seen = true,
            .changes, .fail => {
                mail_review_seen = true;
                rework_seen = true;
            },
            .none => {},
        }
    }

    // 6. Combine into Priority 1-5 metrics.
    const extra_deliveries: u32 = if (deliver_events > 1) deliver_events - 1 else 0;
    const redo_rounds: u32 = run_redo_rounds + event_redo_rounds + mail_redo_rounds +
        extra_deliveries;

    const base_passed: bool = blk: {
        if (main_run) |m| {
            if (m.explicit_first_pass) |explicit| break :blk explicit;
            if (first_deliver_pass) |dp| break :blk dp;
            const report_ok = switch (m.report) {
                .none, .pass => true,
                .issues, .blocked, .fail, .unknown => false,
            };
            break :blk m.state == .done and report_ok;
        }
        if (first_deliver_pass) |dp| break :blk dp;
        if (runs.len == 0) break :blk false;
        break :blk !any_run_failed;
    };
    const first_delivery_pass = base_passed and redo_rounds == 0;

    // Priority 2: main rounds & main blocked wall time.
    const main_rounds: u32 = blk: {
        if (main_run) |m| {
            if (m.turns > 0) break :blk m.turns;
            if (m.calls > 0) break :blk m.calls;
        }
        if (main_round_events > 0) break :blk main_round_events;
        var root_turns: u32 = 0;
        for (runs) |row| {
            if (is_root_parent(row.parent, main_id)) {
                root_turns += if (row.turns > 0) row.turns else row.calls;
            }
        }
        if (root_turns > 0) break :blk root_turns;
        break :blk if (runs.len > 0 or deliver_events > 0) 1 else 0;
    };

    const main_blocked_ms: i64 = blk: {
        if (main_run) |m| {
            if (m.blocked_ms > 0) break :blk m.blocked_ms;
            if (event_blocked_ms > 0) break :blk event_blocked_ms;
            if (m.created > 0 and m.ended > m.created and m.active_ms > 0) {
                break :blk @max((m.ended - m.created) - m.active_ms, 0);
            }
            break :blk 0;
        }
        break :blk event_blocked_ms;
    };

    // Priority 4: Primitive adoption & V1-V5 violations.
    const workflow_used = workflow_runs > 0 or workflow_event_seen;
    const orchestrator_used = orchestrator_runs > 0;
    const workflow_first_try = workflow_used and workflow_coord_retries == 0 and
        first_delivery_pass;
    const reviewed = reviewer_runs > 0 or review_event_seen or mail_review_seen;

    const spec = task.spec();
    const expected_adopted: bool = switch (spec.expected_primitive) {
        .inline_deliver => (any_delivered or (main_run != null and main_run.?.state == .done)) and
            direct_loose_subagents == 0 and !workflow_used and !orchestrator_used,
        .workflow_start => workflow_used,
        .workflow_rework => workflow_used and (rework_seen or red_green_seen),
        .agent_orchestrator => orchestrator_used,
    };

    var violations: ViolationCounts = .{};
    // V1: Loose fan-out without workflow/orchestrator (or any loose subagent on T1).
    const loose_fanout = switch (task) {
        .t1 => direct_loose_subagents >= 1,
        .t2, .t3, .t4 => direct_loose_subagents >= 2,
    };
    if (loose_fanout) violations.add(.v1_loose_fanout, 1);

    // V2: Status polling instead of pushed mail / wait{}.
    if (status_poll_events > 0) {
        violations.add(.v2_status_polling, status_poll_events);
    } else if (repeated_status_events >= 3) {
        violations.add(.v2_status_polling, repeated_status_events - 2);
    }

    // V3: Coordination retry churn (repeated refusals or excessive restarts).
    if (coord_retries >= 2) {
        violations.add(.v3_retry_churn, coord_retries - 1);
    }
    if (excessive_restarts > 0) {
        violations.add(.v3_retry_churn, excessive_restarts);
    }

    // V4: Unreviewed risky code on tasks requiring review (T2-T4).
    if (spec.requires_review and !reviewed and (code_runs > 0 or runs.len > 0)) {
        violations.add(.v4_unreviewed_risky_code, 1);
    }

    // V5: Orphan uncleaned worktrees/branches or live child runs.
    if (orphan_residue > 0) {
        violations.add(.v5_orphan_residue, orphan_residue);
    }

    // Priority 5: Total wall time.
    const wall_ms: i64 = blk: {
        if (min_created != null and max_ended != null and max_ended.? >= min_created.?) {
            break :blk max_ended.? - min_created.?;
        }
        if (min_event_at != null and max_event_at != null and max_event_at.? >= min_event_at.?) {
            break :blk max_event_at.? - min_event_at.?;
        }
        break :blk 0;
    };

    return .{
        .arm = arm,
        .task = task,
        .first_delivery_pass = first_delivery_pass,
        .redo_rounds = redo_rounds,
        .main_rounds = main_rounds,
        .main_blocked_ms = main_blocked_ms,
        .coord_retries = coord_retries,
        .expected_primitive = spec.expected_primitive,
        .expected_primitive_adopted = expected_adopted,
        .workflow_used = workflow_used,
        .workflow_first_try = workflow_first_try,
        .orchestrator_used = orchestrator_used,
        .violations = violations,
        .violations_total = violations.total(),
        .wall_ms = wall_ms,
        .tree_tokens = tree_tokens,
        .tree_cost = tree_cost,
    };
}

fn compute_stats(gpa: std.mem.Allocator, values: []const f64) error{OutOfMemory}!MetricStats {
    if (values.len == 0) return .{};
    const sorted = try gpa.dupe(f64, values);
    defer gpa.free(sorted);
    std.mem.sort(f64, sorted, {}, struct {
        fn less_than(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.less_than);

    var sum: f64 = 0;
    for (sorted) |v| sum += v;
    const mid = sorted.len / 2;
    const median: f64 = if (sorted.len % 2 == 1)
        sorted[mid]
    else
        (sorted[mid - 1] + sorted[mid]) * 0.5;
    return .{
        .mean = sum / @as(f64, @floatFromInt(sorted.len)),
        .median = median,
        .total = sum,
    };
}

/// Aggregates a slice of per-run scores into an `ArmSummary` with mean and median metrics.
pub fn summarize_runs(
    gpa: std.mem.Allocator,
    arm: Arm,
    runs: []const RunScore,
) error{OutOfMemory}!ArmSummary {
    var summary: ArmSummary = .{
        .arm = arm,
        .samples = @intCast(runs.len),
    };
    if (runs.len == 0) return summary;

    const n = runs.len;
    const redo_vals = try gpa.alloc(f64, n);
    defer gpa.free(redo_vals);
    const rounds_vals = try gpa.alloc(f64, n);
    defer gpa.free(rounds_vals);
    const blocked_vals = try gpa.alloc(f64, n);
    defer gpa.free(blocked_vals);
    const retry_vals = try gpa.alloc(f64, n);
    defer gpa.free(retry_vals);
    const viol_vals = try gpa.alloc(f64, n);
    defer gpa.free(viol_vals);
    const wall_vals = try gpa.alloc(f64, n);
    defer gpa.free(wall_vals);
    const token_vals = try gpa.alloc(f64, n);
    defer gpa.free(token_vals);
    const cost_vals = try gpa.alloc(f64, n);
    defer gpa.free(cost_vals);

    for (runs, 0..) |r, idx| {
        if (r.first_delivery_pass) summary.first_delivery_passes += 1;
        if (r.expected_primitive_adopted) summary.expected_primitive_adopted += 1;

        switch (r.task.spec().size) {
            .m2 => {
                summary.m2_runs += 1;
                if (r.workflow_used) summary.m2_workflow_runs += 1;
            },
            .l => {
                summary.l_runs += 1;
                if (r.orchestrator_used) summary.l_orchestrator_runs += 1;
            },
            .s => {},
        }

        if (r.workflow_used or r.task.spec().size == .m2) {
            summary.workflow_attempts += 1;
            if (r.workflow_first_try) summary.workflow_first_try_passes += 1;
        }

        summary.violations.merge(r.violations);

        redo_vals[idx] = @floatFromInt(r.redo_rounds);
        rounds_vals[idx] = @floatFromInt(r.main_rounds);
        blocked_vals[idx] = @floatFromInt(r.main_blocked_ms);
        retry_vals[idx] = @floatFromInt(r.coord_retries);
        viol_vals[idx] = @floatFromInt(r.violations_total);
        wall_vals[idx] = @floatFromInt(r.wall_ms);
        token_vals[idx] = @floatFromInt(r.tree_tokens);
        cost_vals[idx] = r.tree_cost;
    }

    const n_f: f64 = @floatFromInt(n);
    summary.first_delivery_pass_rate = @as(f64, @floatFromInt(summary.first_delivery_passes)) / n_f;
    summary.expected_primitive_rate =
        @as(f64, @floatFromInt(summary.expected_primitive_adopted)) / n_f;
    summary.m2_workflow_adoption = if (summary.m2_runs > 0)
        @as(f64, @floatFromInt(summary.m2_workflow_runs)) /
            @as(f64, @floatFromInt(summary.m2_runs))
    else
        0;
    summary.l_orchestrator_adoption = if (summary.l_runs > 0)
        @as(f64, @floatFromInt(summary.l_orchestrator_runs)) /
            @as(f64, @floatFromInt(summary.l_runs))
    else
        0;
    summary.workflow_first_try_rate = if (summary.workflow_attempts > 0)
        @as(f64, @floatFromInt(summary.workflow_first_try_passes)) /
            @as(f64, @floatFromInt(summary.workflow_attempts))
    else
        0;
    summary.violations_total = summary.violations.total();

    summary.redo_rounds = try compute_stats(gpa, redo_vals);
    summary.main_rounds = try compute_stats(gpa, rounds_vals);
    summary.main_blocked_ms = try compute_stats(gpa, blocked_vals);
    summary.coord_retries = try compute_stats(gpa, retry_vals);
    summary.violations_per_run = try compute_stats(gpa, viol_vals);
    summary.wall_ms = try compute_stats(gpa, wall_vals);
    summary.tree_tokens = try compute_stats(gpa, token_vals);
    summary.tree_cost = try compute_stats(gpa, cost_vals);
    return summary;
}

fn pct_change(prev: f64, cand: f64) f64 {
    if (prev == 0.0) return 0.0;
    return ((cand - prev) / prev) * 100.0;
}

fn compute_deltas(prev: ArmSummary, cand: ArmSummary) PriorityDeltas {
    return .{
        .first_delivery_pass_delta = cand.first_delivery_pass_rate - prev.first_delivery_pass_rate,
        .main_rounds_delta = cand.main_rounds.mean - prev.main_rounds.mean,
        .main_rounds_change_pct = pct_change(prev.main_rounds.mean, cand.main_rounds.mean),
        .main_blocked_ms_delta = cand.main_blocked_ms.mean - prev.main_blocked_ms.mean,
        .coord_retries_delta = cand.coord_retries.mean - prev.coord_retries.mean,
        .coord_retries_change_pct = pct_change(prev.coord_retries.mean, cand.coord_retries.mean),
        .workflow_first_try_delta = cand.workflow_first_try_rate - prev.workflow_first_try_rate,
        .m2_workflow_adoption_delta = cand.m2_workflow_adoption - prev.m2_workflow_adoption,
        .l_orchestrator_adoption_delta = cand.l_orchestrator_adoption -
            prev.l_orchestrator_adoption,
        .violations_delta = cand.violations_per_run.mean - prev.violations_per_run.mean,
        .wall_ms_delta = cand.wall_ms.mean - prev.wall_ms.mean,
        .tree_tokens_delta = cand.tree_tokens.mean - prev.tree_tokens.mean,
        .tree_cost_delta = cand.tree_cost.mean - prev.tree_cost.mean,
    };
}

/// Evaluates the Section 5.2 keep gate for `arm` comparing `prev` (baseline arm) vs `cand`.
/// Never accepts an arm that regresses Priority 1 (`first_delivery_pass_rate`), even when wall
/// time or tree tokens improve.
pub fn evaluate_keep_gate(arm: Arm, prev: ArmSummary, cand: ArmSummary) GateDecision {
    const deltas = compute_deltas(prev, cand);
    if (arm == .a0) {
        return .{
            .arm = arm,
            .verdict = .insufficient_data,
            .reason = "a0 is the baseline arm and has no prior arm gate",
            .priority_deltas = deltas,
        };
    }
    if (prev.samples < MIN_REPS_PER_ARM or cand.samples < MIN_REPS_PER_ARM) {
        return .{
            .arm = arm,
            .verdict = .insufficient_data,
            .reason = "fewer than 3 samples in baseline or candidate summary",
            .priority_deltas = deltas,
        };
    }

    // Priority 1 invariant: never accept any first-delivery pass regression.
    if (cand.first_delivery_pass_rate + EPS < prev.first_delivery_pass_rate) {
        return .{
            .arm = arm,
            .verdict = .reject,
            .reason = "priority 1 regression: first_delivery_pass_rate dropped below baseline",
            .priority_deltas = deltas,
        };
    }

    return switch (arm) {
        .a0 => unreachable,
        .a1 => blk: {
            if (prev.coord_retries.mean <= EPS) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a1 gate: baseline coord_retries is 0; cannot verify >= 50% drop",
                    .priority_deltas = deltas,
                };
            }
            if (cand.coord_retries.mean <= prev.coord_retries.mean * 0.50 + EPS) {
                break :blk .{
                    .arm = arm,
                    .verdict = .keep,
                    .reason = "a1 keep: coord_retries dropped >= 50% with 0 pass regression",
                    .priority_deltas = deltas,
                };
            }
            break :blk .{
                .arm = arm,
                .verdict = .reject,
                .reason = "a1 gate: coord_retries did not drop by at least 50%",
                .priority_deltas = deltas,
            };
        },
        .a2 => blk: {
            if (prev.main_rounds.mean <= EPS) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a2 gate: baseline main_rounds is 0; cannot verify >= 25% drop",
                    .priority_deltas = deltas,
                };
            }
            if (cand.main_rounds.mean <= prev.main_rounds.mean * 0.75 + EPS) {
                break :blk .{
                    .arm = arm,
                    .verdict = .keep,
                    .reason = "a2 keep: main_rounds dropped >= 25% with 0 pass regression",
                    .priority_deltas = deltas,
                };
            }
            break :blk .{
                .arm = arm,
                .verdict = .reject,
                .reason = "a2 gate: main_rounds did not drop by at least 25%",
                .priority_deltas = deltas,
            };
        },
        .a3 => blk: {
            if (cand.workflow_first_try_rate + EPS < 0.95) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a3 gate: workflow_first_try_rate below 0.95 threshold",
                    .priority_deltas = deltas,
                };
            }
            if (!(cand.tree_tokens.mean + EPS < prev.tree_tokens.mean)) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a3 gate: tree_tokens did not improve below baseline",
                    .priority_deltas = deltas,
                };
            }
            break :blk .{
                .arm = arm,
                .verdict = .keep,
                .reason = "a3 keep: workflow_first_try >= 0.95, tree_tokens dropped, " ++
                    "0 pass regression",
                .priority_deltas = deltas,
            };
        },
        .a4 => blk: {
            if (cand.first_delivery_pass_rate + EPS < 0.90) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a4 gate: first_delivery_pass_rate below 0.90 threshold",
                    .priority_deltas = deltas,
                };
            }
            if (cand.violations_per_run.mean > prev.violations_per_run.mean + EPS) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a4 gate: V1-V5 violations regressed above baseline",
                    .priority_deltas = deltas,
                };
            }
            const approaching_zero = cand.violations_per_run.mean <= 0.25 + EPS or
                cand.violations_per_run.mean + EPS < prev.violations_per_run.mean;
            if (!approaching_zero) {
                break :blk .{
                    .arm = arm,
                    .verdict = .reject,
                    .reason = "a4 gate: V1-V5 violations remain elevated and did not drop",
                    .priority_deltas = deltas,
                };
            }
            break :blk .{
                .arm = arm,
                .verdict = .keep,
                .reason = "a4 keep: pass_rate >= 0.90 and V1-V5 violations <= baseline",
                .priority_deltas = deltas,
            };
        },
    };
}

/// Parses an `ArmSummary` from JSON produced either directly from `ArmSummary` or wrapped inside
/// a `ScoreReport` (`{"summary": {...}, "runs": [...]}`).
pub fn parse_summary_json(
    gpa: std.mem.Allocator,
    json_bytes: []const u8,
) ParseSummaryError!ArmSummary {
    const root_parsed = try std.json.parseFromSlice(std.json.Value, gpa, json_bytes, .{});
    defer root_parsed.deinit();
    const obj = switch (root_parsed.value) {
        .object => |o| o,
        else => return error.InvalidSummary,
    };
    const target_val = obj.get("summary") orelse root_parsed.value;
    const summary_parsed = try std.json.parseFromValue(
        ArmSummary,
        gpa,
        target_val,
        .{ .ignore_unknown_fields = true },
    );
    defer summary_parsed.deinit();
    return summary_parsed.value;
}

fn parse_arm_list(gpa: std.mem.Allocator, csv: []const u8) ![]Arm {
    var list: std.ArrayList(Arm) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t\r\n");
        if (token.len == 0) continue;
        const arm = Arm.parse(token) orelse return error.Usage;
        try list.append(gpa, arm);
    }
    if (list.items.len == 0) return error.Usage;
    return list.toOwnedSlice(gpa);
}

fn parse_task_list(gpa: std.mem.Allocator, csv: []const u8) ![]Task {
    var list: std.ArrayList(Task) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const token = std.mem.trim(u8, raw, " \t\r\n");
        if (token.len == 0) continue;
        const task = Task.parse(token) orelse return error.Usage;
        try list.append(gpa, task);
    }
    if (list.items.len == 0) return error.Usage;
    return list.toOwnedSlice(gpa);
}

fn write_plan_human(
    out: *std.Io.Writer,
    arms: []const Arm,
    tasks: []const Task,
    reps: u32,
    entries: []const ScheduleEntry,
) std.Io.Writer.Error!void {
    try out.print(
        "Orchestration Fine-Tuning Benchmark Plan (arms={d}, tasks={d}, reps={d}, total={d})\n\n",
        .{ arms.len, tasks.len, reps, entries.len },
    );
    try out.writeAll("Arms:\n");
    for (arms) |arm| {
        const s = arm.spec();
        try out.print("  {s}  {s}: {s}\n", .{ s.id, s.label, s.description });
    }
    try out.writeAll("\nTasks:\n");
    for (tasks) |task| {
        const s = task.spec();
        try out.print(
            "  {s}  [{t}]  expected={t}  {s}\n",
            .{ s.id, s.size, s.expected_primitive, s.title },
        );
    }
    try out.writeAll("\nInterleaved Schedule:\n");
    try out.writeAll("  SEQ  REP  TASK  ARM  EXPECTED_PRIMITIVE\n");
    for (entries) |entry| {
        try out.print(
            "  {d:>3}  {d:>3}  {s:<4}  {s:<3}  {t}\n",
            .{
                entry.seq,
                entry.rep,
                entry.task.spec().id,
                entry.arm.spec().id,
                entry.task.spec().expected_primitive,
            },
        );
    }
}

fn write_score_human(out: *std.Io.Writer, report: ScoreReport) std.Io.Writer.Error!void {
    const s = report.summary;
    try out.print(
        "Orchestration Bench Score: arm={t} ({s}) samples={d}\n",
        .{ s.arm, s.arm.spec().label, s.samples },
    );
    try out.print(
        "  P1 first_delivery_pass_rate : {d:.3} ({d}/{d})  redo_mean={d:.2} redo_med={d:.2}\n",
        .{
            s.first_delivery_pass_rate,
            s.first_delivery_passes,
            s.samples,
            s.redo_rounds.mean,
            s.redo_rounds.median,
        },
    );
    try out.print(
        "  P2 main_rounds              : mean={d:.2} median={d:.2}  " ++
            "main_blocked_ms mean={d:.1} median={d:.1}\n",
        .{
            s.main_rounds.mean,
            s.main_rounds.median,
            s.main_blocked_ms.mean,
            s.main_blocked_ms.median,
        },
    );
    try out.print(
        "  P3 coord_retries            : mean={d:.2} median={d:.2} total={d:.0}\n",
        .{ s.coord_retries.mean, s.coord_retries.median, s.coord_retries.total },
    );
    try out.print(
        "  P4 adoption                 : m2_wf={d:.3} l_orch={d:.3} wf_first_try={d:.3} " ++
            "expected={d:.3}\n",
        .{
            s.m2_workflow_adoption,
            s.l_orchestrator_adoption,
            s.workflow_first_try_rate,
            s.expected_primitive_rate,
        },
    );
    try out.print(
        "  P4 violations (V1-V5)       : total={d} mean={d:.2} median={d:.2} " ++
            "[V1={d} V2={d} V3={d} V4={d} V5={d}]\n",
        .{
            s.violations_total,
            s.violations_per_run.mean,
            s.violations_per_run.median,
            s.violations.v1_loose_fanout,
            s.violations.v2_status_polling,
            s.violations.v3_retry_churn,
            s.violations.v4_unreviewed_risky_code,
            s.violations.v5_orphan_residue,
        },
    );
    try out.print(
        "  P5 wall/tokens/cost         : wall_ms mean={d:.1} med={d:.1}  " ++
            "tokens mean={d:.0} med={d:.0}  cost mean={d:.4}\n",
        .{
            s.wall_ms.mean,
            s.wall_ms.median,
            s.tree_tokens.mean,
            s.tree_tokens.median,
            s.tree_cost.mean,
        },
    );
}

fn write_compare_human(
    out: *std.Io.Writer,
    prev: ArmSummary,
    cand: ArmSummary,
    decision: GateDecision,
) std.Io.Writer.Error!void {
    const d = decision.priority_deltas;
    try out.print(
        "Orchestration Keep-Gate Comparison: {t} (n={d}) -> {t} (n={d})\n",
        .{ prev.arm, prev.samples, cand.arm, cand.samples },
    );
    try out.print("  VERDICT : {t}\n  REASON  : {s}\n\n", .{ decision.verdict, decision.reason });
    try out.writeAll("  PRIORITY  METRIC                   BASE        CAND        DELTA\n");
    try out.print(
        "  P1        first_delivery_pass_rate {d:>10.3}  {d:>10.3}  {d:>10.3}\n",
        .{
            prev.first_delivery_pass_rate,
            cand.first_delivery_pass_rate,
            d.first_delivery_pass_delta,
        },
    );
    try out.print(
        "  P2        main_rounds (mean)       {d:>10.2}  {d:>10.2}  {d:>10.2} ({d:.1}%)\n",
        .{
            prev.main_rounds.mean,
            cand.main_rounds.mean,
            d.main_rounds_delta,
            d.main_rounds_change_pct,
        },
    );
    try out.print(
        "  P2        main_blocked_ms (mean)   {d:>10.1}  {d:>10.1}  {d:>10.1}\n",
        .{ prev.main_blocked_ms.mean, cand.main_blocked_ms.mean, d.main_blocked_ms_delta },
    );
    try out.print(
        "  P3        coord_retries (mean)     {d:>10.2}  {d:>10.2}  {d:>10.2} ({d:.1}%)\n",
        .{
            prev.coord_retries.mean,
            cand.coord_retries.mean,
            d.coord_retries_delta,
            d.coord_retries_change_pct,
        },
    );
    try out.print(
        "  P4        workflow_first_try_rate  {d:>10.3}  {d:>10.3}  {d:>10.3}\n",
        .{
            prev.workflow_first_try_rate,
            cand.workflow_first_try_rate,
            d.workflow_first_try_delta,
        },
    );
    try out.print(
        "  P4        violations/run (mean)    {d:>10.2}  {d:>10.2}  {d:>10.2}\n",
        .{ prev.violations_per_run.mean, cand.violations_per_run.mean, d.violations_delta },
    );
    try out.print(
        "  P5        wall_ms (mean)           {d:>10.1}  {d:>10.1}  {d:>10.1}\n",
        .{ prev.wall_ms.mean, cand.wall_ms.mean, d.wall_ms_delta },
    );
    try out.print(
        "  P5        tree_tokens (mean)       {d:>10.0}  {d:>10.0}  {d:>10.0}\n",
        .{ prev.tree_tokens.mean, cand.tree_tokens.mean, d.tree_tokens_delta },
    );
    try out.print(
        "  P5        tree_cost (mean)         {d:>10.4}  {d:>10.4}  {d:>10.4}\n",
        .{ prev.tree_cost.mean, cand.tree_cost.mean, d.tree_cost_delta },
    );
}

fn cmd_plan(
    arena: std.mem.Allocator,
    args: []const []const u8,
    out: *std.Io.Writer,
) RunError!u8 {
    var arms: []const Arm = &ALL_ARMS;
    var tasks: []const Task = &ALL_TASKS;
    var reps: u32 = DEFAULT_REPS;
    var as_json = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const flag = std.meta.stringToEnum(PlanFlag, args[i]) orelse return error.Usage;
        switch (flag) {
            .@"--json" => as_json = true,
            .@"--arms" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                arms = try parse_arm_list(arena, args[i]);
            },
            .@"--tasks" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                tasks = try parse_task_list(arena, args[i]);
            },
            .@"--reps" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                reps = std.fmt.parseInt(u32, args[i], 10) catch return error.Usage;
            },
        }
    }

    const entries = try build_schedule(arena, arms, tasks, reps);
    if (as_json) {
        const Payload = struct {
            arms: []const Arm,
            tasks: []const Task,
            reps: u32,
            total: usize,
            schedule: []const ScheduleEntry,
        };
        const payload: Payload = .{
            .arms = arms,
            .tasks = tasks,
            .reps = reps,
            .total = entries.len,
            .schedule = entries,
        };
        try out.print("{f}\n", .{std.json.fmt(payload, .{ .whitespace = .indent_2 })});
    } else {
        try write_plan_human(out, arms, tasks, reps, entries);
    }
    return 0;
}

fn cmd_score(
    arena: std.mem.Allocator,
    args: []const []const u8,
    out: *std.Io.Writer,
) RunError!u8 {
    if (args.len < 1) return error.Usage;
    const db_arg = args[0];
    var arm_opt: ?Arm = null;
    var task_opt: ?Task = null;
    var session_opt: ?[]const u8 = null;
    var as_json = false;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = std.meta.stringToEnum(ScoreFlag, args[i]) orelse return error.Usage;
        switch (flag) {
            .@"--json" => as_json = true,
            .@"--arm" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                arm_opt = Arm.parse(args[i]) orelse return error.Usage;
            },
            .@"--task" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                task_opt = Task.parse(args[i]) orelse return error.Usage;
            },
            .@"--session" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                session_opt = args[i];
            },
        }
    }

    const arm = arm_opt orelse return error.Usage;
    const task = task_opt orelse return error.Usage;
    const db_path = try std.mem.concatWithSentinel(arena, u8, &.{db_arg}, 0);
    var db = try sqlite.Db.open(db_path, .read_only);
    defer db.close();

    const report = try score_db(db, arena, arm, task, session_opt);
    if (as_json) {
        try out.print("{f}\n", .{std.json.fmt(report, .{ .whitespace = .indent_2 })});
    } else {
        try write_score_human(out, report);
    }
    return 0;
}

fn cmd_compare(
    io: std.Io,
    arena: std.mem.Allocator,
    args: []const []const u8,
    out: *std.Io.Writer,
) RunError!u8 {
    if (args.len < 2) return error.Usage;
    const base_path = args[0];
    const cand_path = args[1];
    var arm_opt: ?Arm = null;
    var as_json = false;

    var i: usize = 2;
    while (i < args.len) : (i += 1) {
        const flag = std.meta.stringToEnum(CompareFlag, args[i]) orelse return error.Usage;
        switch (flag) {
            .@"--json" => as_json = true,
            .@"--arm" => {
                if (i + 1 >= args.len) return error.Usage;
                i += 1;
                arm_opt = Arm.parse(args[i]) orelse return error.Usage;
            },
        }
    }

    const arm = arm_opt orelse return error.Usage;
    if (arm == .a0) return error.Usage;

    const cwd = std.Io.Dir.cwd();
    const base_bytes = try cwd.readFileAlloc(io, base_path, arena, .limited(JSON_BYTES_MAX));
    const cand_bytes = try cwd.readFileAlloc(io, cand_path, arena, .limited(JSON_BYTES_MAX));
    const base_summary = try parse_summary_json(arena, base_bytes);
    const cand_summary = try parse_summary_json(arena, cand_bytes);

    const decision = evaluate_keep_gate(arm, base_summary, cand_summary);
    if (as_json) {
        try out.print("{f}\n", .{std.json.fmt(decision, .{ .whitespace = .indent_2 })});
    } else {
        try write_compare_human(out, base_summary, cand_summary, decision);
    }

    return switch (decision.verdict) {
        .keep => 0,
        .reject => 1,
        .insufficient_data => 2,
    };
}

pub fn main(init: std.process.Init) u8 {
    return run_cli(init) catch |err| {
        if (err == error.Usage) {
            std.log.err("{s}", .{USAGE});
        } else {
            std.log.err("orchestration_bench: {t}", .{err});
        }
        return 2;
    };
}

fn run_cli(init: std.process.Init) RunError!u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.Usage;

    const sub = std.meta.stringToEnum(Subcommand, args[1]) orelse return error.Usage;
    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;

    const code: u8 = switch (sub) {
        .plan => try cmd_plan(arena, args[2..], out),
        .score => try cmd_score(arena, args[2..], out),
        .compare => try cmd_compare(init.io, arena, args[2..], out),
    };
    try out.flush();
    return code;
}

// ---- Unit Tests ------------------------------------------------------------------------------

fn create_full_schema(db: sqlite.Db) sqlite.Error!void {
    try db.exec(
        \\CREATE TABLE run (
        \\  id TEXT PRIMARY KEY,
        \\  parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL,
        \\  created INTEGER NOT NULL DEFAULT 0,
        \\  ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}',
        \\  answer TEXT NOT NULL DEFAULT '',
        \\  metadata TEXT,
        \\  session TEXT NOT NULL DEFAULT '',
        \\  orchestrator TEXT NOT NULL DEFAULT '',
        \\  plan TEXT NOT NULL DEFAULT '',
        \\  step INTEGER NOT NULL DEFAULT 0,
        \\  cost_reported REAL NOT NULL DEFAULT 0,
        \\  cost_estimate REAL
        \\);
        \\CREATE TABLE event (
        \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  run TEXT NOT NULL,
        \\  kind TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT ''
        \\);
        \\CREATE TABLE mail (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  sender TEXT NOT NULL,
        \\  recipient TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT '',
        \\  kind TEXT,
        \\  run TEXT,
        \\  status TEXT,
        \\  verdict TEXT
        \\);
    );
}

test "orchestration_bench: interleaved schedule count, balance, and rotation" {
    const gpa = std.testing.allocator;
    const entries = try build_schedule(gpa, &ALL_ARMS, &ALL_TASKS, DEFAULT_REPS);
    defer gpa.free(entries);

    // 3 reps * 5 arms * 4 tasks = 60 runs.
    try std.testing.expectEqual(@as(usize, 60), entries.len);

    // Every arm runs 12 times total (3 reps * 4 tasks).
    var arm_counts: [ALL_ARMS.len]u32 = @splat(0);
    for (entries, 0..) |entry, idx| {
        try std.testing.expectEqual(@as(u32, @intCast(idx + 1)), entry.seq);
        arm_counts[@backingInt(entry.arm)] += 1;
    }
    for (arm_counts) |c| {
        try std.testing.expectEqual(@as(u32, 12), c);
    }

    // Inside each (rep, task) block of 5 entries, all 5 arms appear once with rotated start.
    for (0..DEFAULT_REPS) |rep_idx| {
        for (0..ALL_TASKS.len) |task_idx| {
            const base = (rep_idx * ALL_TASKS.len + task_idx) * ALL_ARMS.len;
            const expected_first = ALL_ARMS[(rep_idx + task_idx) % ALL_ARMS.len];
            try std.testing.expectEqual(expected_first, entries[base].arm);

            var seen: std.EnumSet(Arm) = .empty;
            for (0..ALL_ARMS.len) |k| {
                const e = entries[base + k];
                try std.testing.expectEqual(@as(u32, @intCast(rep_idx + 1)), e.rep);
                try std.testing.expectEqual(ALL_TASKS[task_idx], e.task);
                try std.testing.expect(!seen.contains(e.arm));
                seen.insert(e.arm);
            }
            try std.testing.expectEqual(@as(usize, 5), seen.count());
        }
    }

    // Reject empty inputs cleanly.
    try std.testing.expectError(error.EmptyInput, build_schedule(gpa, &.{}, &ALL_TASKS, 3));
    try std.testing.expectError(error.EmptyInput, build_schedule(gpa, &ALL_ARMS, &ALL_TASKS, 0));
}

test "orchestration_bench: SQLite scorer covers T1-T4, redo penalty, retries, and adoption" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // T1 (s1): Clean S-size inline edit + deliver{}, 0 retries, 0 violations.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, cost_reported)
        \\VALUES ('r_t1', 'sup:s1', 'main', 'done', 1000, 3500,
        \\  '{"role":"main","turns":2,"active_ms":2000,"input":1000,"output":400,"delivered":1}',
        \\  's1', 0.012);
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (3400, 'r_t1', 'deliver', '{"pass":true,"status":"pass"}'),
        \\  (3410, 'r_t1', 'refusal', '{"tool":"edit"}');
    );
    const t1 = try score_run_tree(db, gpa, .a4, .t1, "s1");
    try std.testing.expect(t1.first_delivery_pass);
    try std.testing.expectEqual(@as(u32, 0), t1.redo_rounds);
    try std.testing.expectEqual(@as(u32, 2), t1.main_rounds);
    try std.testing.expectEqual(@as(i64, 500), t1.main_blocked_ms);
    try std.testing.expectEqual(@as(u32, 0), t1.coord_retries);
    try std.testing.expect(t1.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 0), t1.violations_total);
    try std.testing.expectEqual(@as(i64, 2500), t1.wall_ms);
    try std.testing.expectEqual(@as(i64, 1400), t1.tree_tokens);

    // T2 (s2): M2 3-slice parallel workflow + review, clean first-delivery pass.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, cost_reported)
        \\VALUES
        \\  ('r_t2_main', 'sup:s2', 'main', 'done', 10000, 22000,
        \\   '{"role":"main","turns":3,"blocked_ms":7000,"input":1500,"output":500}', 's2', 0.02),
        \\  ('r_t2_wf', 'r_t2_main', 'w1', 'done', 10500, 21000,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":200}',
        \\   's2', 0.01),
        \\  ('r_t2_w1', 'r_t2_wf', 's1', 'done', 11000, 17000,
        \\   '{"role":"subagent","kind":"code","cleanup":"done","input":2000,"output":800}',
        \\   's2', 0.03),
        \\  ('r_t2_w2', 'r_t2_wf', 's2', 'done', 11000, 17500,
        \\   '{"role":"subagent","kind":"code","cleanup":"done","input":2000,"output":700}',
        \\   's2', 0.03),
        \\  ('r_t2_rev', 'r_t2_wf', 'rev', 'done', 18000, 20500,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve","input":1000,"output":300}',
        \\   's2', 0.01);
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (10500, 'r_t2_wf', 'workflow_start', 'w1-three-slices'),
        \\  (21500, 'r_t2_main', 'deliver', '{"pass":true}');
    );
    const t2 = try score_run_tree(db, gpa, .a3, .t2, "s2");
    try std.testing.expect(t2.first_delivery_pass);
    try std.testing.expect(t2.workflow_used);
    try std.testing.expect(t2.workflow_first_try);
    try std.testing.expect(t2.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 3), t2.main_rounds);
    try std.testing.expectEqual(@as(i64, 7000), t2.main_blocked_ms);
    try std.testing.expectEqual(@as(u32, 0), t2.violations_total);
    try std.testing.expectEqual(@as(i64, 9500), t2.tree_tokens);
    try std.testing.expectApproxEqAbs(@as(f64, 0.10), t2.tree_cost, 1e-6);

    // T3 (s3): M2 bugfix workflow with red/green + review rework + 1 redo round (fails P1!).
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session)
        \\VALUES
        \\  ('r_t3_main', 'sup:s3', 'main', 'done', 30000, 48000,
        \\   '{"role":"main","turns":5,"blocked_ms":9000,"input":1200,"output":300}', 's3'),
        \\  ('r_t3_wf', 'r_t3_main', 'wf', 'done', 30500, 47000,
        \\   '{"role":"workflow","workflow_name":"fix-rework","rework":1,"input":400,"output":100}',
        \\   's3'),
        \\  ('r_t3_fix', 'r_t3_wf', 'fix', 'done', 31000, 42000,
        \\   '{"role":"subagent","kind":"fix","report_red_green":"red->green",' ||
        \\   '"input":1800,"output":600}', 's3'),
        \\  ('r_t3_rev', 'r_t3_wf', 'rev', 'done', 42500, 46000,
        \\   '{"role":"reviewer","kind":"review","input":800,"output":200}', 's3');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (35000, 'r_t3_main', 'refusal', '{"tool":"workflow.run"}'),
        \\  (43000, 'r_t3_wf', 'workflow_rework', '{"verdict":"changes"}'),
        \\  (46500, 'r_t3_main', 'redo', '1'),
        \\  (47500, 'r_t3_main', 'deliver', '{"pass":true}');
        \\INSERT INTO mail (at, sender, recipient, kind, run, verdict) VALUES
        \\  (43000, 'r_t3_rev', 'r_t3_wf', 'verdict', 'r_t3_fix', 'changes'),
        \\  (46000, 'r_t3_rev', 'r_t3_wf', 'verdict', 'r_t3_fix', 'approve');
    );
    const t3 = try score_run_tree(db, gpa, .a2, .t3, "s3");
    try std.testing.expect(!t3.first_delivery_pass);
    try std.testing.expectEqual(@as(u32, 1), t3.redo_rounds);
    try std.testing.expectEqual(@as(u32, 1), t3.coord_retries);
    try std.testing.expect(t3.workflow_used);
    try std.testing.expect(!t3.workflow_first_try);
    try std.testing.expect(t3.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 0), t3.violations_total);

    // T4 (s4): L-size delegated to agent.orchestrator with review, clean pass.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session)
        \\VALUES
        \\  ('r_t4_main', 'sup:s4', 'main', 'done', 50000, 75000,
        \\   '{"role":"main","turns":2,"blocked_ms":20000,"input":800,"output":200}', 's4'),
        \\  ('r_t4_orch', 'r_t4_main', 'orch', 'done', 50500, 74000,
        \\   '{"role":"orchestrator","turns":4,"input":3000,"output":1000}', 's4'),
        \\  ('r_t4_w1', 'r_t4_orch', 'w1', 'done', 51000, 68000,
        \\   '{"role":"subagent","kind":"code","cleanup":"done","input":4000,"output":1200}', 's4'),
        \\  ('r_t4_rev', 'r_t4_orch', 'rev', 'done', 69000, 73000,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve","input":1000,"output":300}',
        \\   's4');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (74500, 'r_t4_main', 'deliver', '{"pass":true}');
    );
    const t4 = try score_run_tree(db, gpa, .a4, .t4, "s4");
    try std.testing.expect(t4.first_delivery_pass);
    try std.testing.expect(t4.orchestrator_used);
    try std.testing.expect(t4.expected_primitive_adopted);
    try std.testing.expectEqual(@as(u32, 0), t4.violations_total);
    try std.testing.expectEqual(@as(i64, 11500), t4.tree_tokens);
}

test "orchestration_bench: detects positive and negative cases for V1-V5 and legacy schema" {
    const gpa = std.testing.allocator;
    // Legacy minimal schema: no mail table, no session/orchestrator/cost_reported columns.
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec(
        \\CREATE TABLE run (
        \\  id TEXT PRIMARY KEY,
        \\  parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL,
        \\  created INTEGER NOT NULL DEFAULT 0,
        \\  ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}'
        \\);
        \\CREATE TABLE event (
        \\  seq INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  run TEXT NOT NULL,
        \\  kind TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT ''
        \\);
        \\INSERT INTO run (id, parent, name, state, created, ended, data) VALUES
        \\  ('main', '', 'main', 'done', 100, 9100,
        \\   '{"role":"main","turns":8,"blocked_ms":3000,"tokens":2000,"no_done_nudged":1}'),
        \\  ('w1', 'main', 'w1', 'done', 200, 5000,
        \\   '{"role":"subagent","kind":"code","cleanup":"waiting","tokens":3000}'),
        \\  ('w2', 'main', 'w2', 'running', 200, 0,
        \\   '{"role":"subagent","kind":"code","cleanup":"none","tokens":1500}');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (1000, 'main', 'status_poll', 'subagent.status'),
        \\  (1500, 'main', 'status_poll', 'subagent.status'),
        \\  (2000, 'main', 'refusal', '{"tool":"subagent.start"}'),
        \\  (2500, 'main', 'refusal', '{"tool":"done"}'),
        \\  (3000, 'main', 'refusal', '{"tool":"deliver"}');
    );

    // Positive cases for ALL 5 violations on T2:
    // - V1: 2 loose subagents spawned directly from main without workflow.
    // - V2: 2 status_poll events.
    // - V3: 4 coord_retries (1 no_done_nudged + 3 coordination refusals) -> 3 churn hits.
    // - V4: T2 code runs completed with 0 reviewers/reviews.
    // - V5: w1 has cleanup='waiting' and w2 is still 'running' -> 2 orphan residue hits.
    const bad = try score_run_tree(db, gpa, .a0, .t2, null);
    try std.testing.expectEqual(@as(u32, 1), bad.violations.get(.v1_loose_fanout));
    try std.testing.expectEqual(@as(u32, 2), bad.violations.get(.v2_status_polling));
    try std.testing.expectEqual(@as(u32, 3), bad.violations.get(.v3_retry_churn));
    try std.testing.expectEqual(@as(u32, 1), bad.violations.get(.v4_unreviewed_risky_code));
    try std.testing.expectEqual(@as(u32, 2), bad.violations.get(.v5_orphan_residue));
    try std.testing.expectEqual(@as(u32, 9), bad.violations_total);
    try std.testing.expectEqual(@as(u32, 4), bad.coord_retries);
    try std.testing.expectEqual(@as(i64, 6500), bad.tree_tokens);

    // Negative check: summarize_runs computes exact mean and median.
    const sample_runs = [_]RunScore{
        .{
            .arm = .a1,
            .task = .t2,
            .first_delivery_pass = true,
            .main_rounds = 2,
            .coord_retries = 0,
            .workflow_used = true,
            .workflow_first_try = true,
            .wall_ms = 1000,
            .tree_tokens = 1000,
        },
        .{
            .arm = .a1,
            .task = .t2,
            .first_delivery_pass = true,
            .main_rounds = 4,
            .coord_retries = 1,
            .workflow_used = true,
            .workflow_first_try = true,
            .wall_ms = 2000,
            .tree_tokens = 2000,
        },
        .{
            .arm = .a1,
            .task = .t2,
            .first_delivery_pass = false,
            .redo_rounds = 1,
            .main_rounds = 9,
            .coord_retries = 2,
            .workflow_used = true,
            .workflow_first_try = false,
            .wall_ms = 9000,
            .tree_tokens = 9000,
        },
    };
    const summary = try summarize_runs(gpa, .a1, &sample_runs);
    try std.testing.expectEqual(@as(u32, 3), summary.samples);
    try std.testing.expectApproxEqAbs(@as(f64, 5.0), summary.main_rounds.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), summary.main_rounds.median, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), summary.coord_retries.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), summary.coord_retries.median, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 4000.0), summary.tree_tokens.mean, 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 2000.0), summary.tree_tokens.median, 1e-6);
}

test "orchestration_bench: JSON round-trip and keep-gate evaluation across A1-A4" {
    const gpa = std.testing.allocator;

    const a0: ArmSummary = .{
        .arm = .a0,
        .samples = 3,
        .first_delivery_passes = 2,
        .first_delivery_pass_rate = 0.75,
        .main_rounds = .{ .mean = 8.0, .median = 8.0, .total = 24.0 },
        .coord_retries = .{ .mean = 4.0, .median = 4.0, .total = 12.0 },
        .workflow_first_try_rate = 0.60,
        .violations_per_run = .{ .mean = 3.0, .median = 3.0, .total = 9.0 },
        .wall_ms = .{ .mean = 60_000, .median = 60_000, .total = 180_000 },
        .tree_tokens = .{ .mean = 50_000, .median = 50_000, .total = 150_000 },
    };

    // JSON round-trip (direct ArmSummary and wrapped ScoreReport).
    var buf: std.Io.Writer.Allocating = .init(gpa);
    defer buf.deinit();
    try buf.writer.print("{f}", .{std.json.fmt(a0, .{})});
    const decoded = try parse_summary_json(gpa, buf.written());
    try std.testing.expectEqual(a0.arm, decoded.arm);
    try std.testing.expectEqual(a0.samples, decoded.samples);
    try std.testing.expectApproxEqAbs(
        a0.first_delivery_pass_rate,
        decoded.first_delivery_pass_rate,
        1e-9,
    );
    try std.testing.expectApproxEqAbs(a0.coord_retries.mean, decoded.coord_retries.mean, 1e-9);

    var wrapped_buf: std.Io.Writer.Allocating = .init(gpa);
    defer wrapped_buf.deinit();
    const report: ScoreReport = .{ .summary = a0, .runs = &.{} };
    try wrapped_buf.writer.print("{f}", .{std.json.fmt(report, .{})});
    const decoded_wrapped = try parse_summary_json(gpa, wrapped_buf.written());
    try std.testing.expectEqual(a0.samples, decoded_wrapped.samples);

    // Insufficient data (< 3 samples).
    var small = a0;
    small.samples = 2;
    const d_insuff = evaluate_keep_gate(.a1, a0, small);
    try std.testing.expectEqual(GateVerdict.insufficient_data, d_insuff.verdict);

    // A1 keep: coord_retries drops 4.0 -> 1.5 (-62.5%) with 0 pass regression.
    var a1 = a0;
    a1.arm = .a1;
    a1.coord_retries = .{ .mean = 1.5, .median = 1.0, .total = 4.5 };
    try std.testing.expectEqual(GateVerdict.keep, evaluate_keep_gate(.a1, a0, a1).verdict);

    // A1 reject: coord_retries drops only 25% (4.0 -> 3.0).
    var a1_weak = a1;
    a1_weak.coord_retries = .{ .mean = 3.0, .median = 3.0, .total = 9.0 };
    try std.testing.expectEqual(GateVerdict.reject, evaluate_keep_gate(.a1, a0, a1_weak).verdict);

    // Priority-order rejection: wall time and tokens plummet, retries drop 75%,
    // BUT first_delivery_pass_rate regresses -> MUST reject!
    var a1_regress = a1;
    a1_regress.first_delivery_pass_rate = 0.70;
    a1_regress.coord_retries = .{ .mean = 1.0, .median = 1.0, .total = 3.0 };
    a1_regress.wall_ms = .{ .mean = 10_000, .median = 10_000, .total = 30_000 };
    a1_regress.tree_tokens = .{ .mean = 10_000, .median = 10_000, .total = 30_000 };
    const d_regress = evaluate_keep_gate(.a1, a0, a1_regress);
    try std.testing.expectEqual(GateVerdict.reject, d_regress.verdict);
    try std.testing.expect(std.mem.find(u8, d_regress.reason, "priority 1") != null);

    // A2 keep: pass >= prev and main_rounds drops 8.0 -> 5.5 (-31.25%).
    var a2 = a1;
    a2.arm = .a2;
    a2.first_delivery_pass_rate = 0.85;
    a2.main_rounds = .{ .mean = 5.5, .median = 5.0, .total = 16.5 };
    try std.testing.expectEqual(GateVerdict.keep, evaluate_keep_gate(.a2, a1, a2).verdict);

    // A2 reject: main_rounds drops only 12.5% (8.0 -> 7.0).
    var a2_weak = a2;
    a2_weak.main_rounds = .{ .mean = 7.0, .median = 7.0, .total = 21.0 };
    try std.testing.expectEqual(GateVerdict.reject, evaluate_keep_gate(.a2, a1, a2_weak).verdict);

    // A3 keep: workflow_first_try_rate >= 0.95, tree_tokens < prev, 0 pass regression.
    var a3 = a2;
    a3.arm = .a3;
    a3.workflow_first_try_rate = 0.96;
    a3.tree_tokens = .{ .mean = 42_000, .median = 41_000, .total = 126_000 };
    try std.testing.expectEqual(GateVerdict.keep, evaluate_keep_gate(.a3, a2, a3).verdict);

    // A3 reject: workflow_first_try_rate >= 0.95 but tree_tokens did not drop.
    var a3_heavy = a3;
    a3_heavy.tree_tokens = a2.tree_tokens;
    try std.testing.expectEqual(GateVerdict.reject, evaluate_keep_gate(.a3, a2, a3_heavy).verdict);

    // A4 keep: first_delivery_pass_rate >= 0.90 and violations drop 3.0 -> 0.0.
    var a4 = a3;
    a4.arm = .a4;
    a4.first_delivery_pass_rate = 0.95;
    a4.violations_per_run = .{ .mean = 0.0, .median = 0.0, .total = 0.0 };
    try std.testing.expectEqual(GateVerdict.keep, evaluate_keep_gate(.a4, a3, a4).verdict);

    // A4 reject: pass_rate < 0.90 even with 0 violations.
    var a4_low_pass = a4;
    a4_low_pass.first_delivery_pass_rate = 0.88;
    try std.testing.expectEqual(
        GateVerdict.reject,
        evaluate_keep_gate(.a4, a3, a4_low_pass).verdict,
    );

    // A4 reject: violations regressed above A3.
    var a4_more_viol = a4;
    a4_more_viol.violations_per_run = .{ .mean = 4.0, .median = 4.0, .total = 12.0 };
    try std.testing.expectEqual(
        GateVerdict.reject,
        evaluate_keep_gate(.a4, a3, a4_more_viol).verdict,
    );
}

test "orchestration_bench: multi-session score_db aggregation and OOM propagation" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try create_full_schema(db);

    // Three distinct T2 sessions in one project.db -> samples = 3.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session) VALUES
        \\  ('m1', 'sup:rep1', 'main', 'done', 1000, 5000,
        \\   '{"role":"main","turns":3,"blocked_ms":2000,"input":1000,"output":200}', 'rep1'),
        \\  ('wf1', 'm1', 'wf', 'done', 1100, 4800,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":100}',
        \\   'rep1'),
        \\  ('rv1', 'wf1', 'rev', 'done', 4000, 4700,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 'rep1'),
        \\  ('m2', 'sup:rep2', 'main', 'done', 10000, 16000,
        \\   '{"role":"main","turns":4,"blocked_ms":3000,"input":1200,"output":300}', 'rep2'),
        \\  ('wf2', 'm2', 'wf', 'done', 10100, 15800,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":100}',
        \\   'rep2'),
        \\  ('rv2', 'wf2', 'rev', 'done', 15000, 15700,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 'rep2'),
        \\  ('m3', 'sup:rep3', 'main', 'done', 20000, 29000,
        \\   '{"role":"main","turns":5,"blocked_ms":4000,"input":1400,"output":400}', 'rep3'),
        \\  ('wf3', 'm3', 'wf', 'done', 20100, 28800,
        \\   '{"role":"workflow","workflow_name":"w1-three-slices","input":500,"output":100}',
        \\   'rep3'),
        \\  ('rv3', 'wf3', 'rev', 'done', 28000, 28700,
        \\   '{"role":"reviewer","kind":"review","verdict":"approve"}', 'rep3');
        \\INSERT INTO event (at, run, kind, text) VALUES
        \\  (4900, 'm1', 'deliver', '{"pass":true}'),
        \\  (15900, 'm2', 'deliver', '{"pass":true}'),
        \\  (28900, 'm3', 'deliver', '{"pass":true}');
    );

    const report = try score_db(db, gpa, .a4, .t2, null);
    defer gpa.free(report.runs);
    try std.testing.expectEqual(@as(usize, 3), report.runs.len);
    try std.testing.expectEqual(@as(u32, 3), report.summary.samples);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), report.summary.first_delivery_pass_rate, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), report.summary.m2_workflow_adoption, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), report.summary.workflow_first_try_rate, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), report.summary.main_rounds.mean, 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 4.0), report.summary.main_rounds.median, 1e-9);
    try std.testing.expectEqual(@as(u32, 0), report.summary.violations_total);

    // Verify OOM propagation with zero leaks on schedule generation and summary aggregation.
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run_alloc(alloc: std.mem.Allocator) !void {
            const sched = try build_schedule(alloc, &ALL_ARMS, &ALL_TASKS, 2);
            defer alloc.free(sched);
        }
    }.run_alloc, .{});
    try std.testing.checkAllAllocationFailures(gpa, struct {
        fn run_sum(alloc: std.mem.Allocator, runs_in: []const RunScore) !void {
            _ = try summarize_runs(alloc, .a4, runs_in);
        }
    }.run_sum, .{report.runs});
}
