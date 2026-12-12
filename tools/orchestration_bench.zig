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
const RunResultColumn = enum { run, at, data };
const RunSummaryColumn = enum {
    run,
    parent_session,
    of,
    agent,
    state,
    result,
    created_ms,
    started_ms,
    ended_ms,
    restarts,
    input,
    output,
    cache_read,
    cache_write,
    cost,
    verdicts_json,
    cleanup_outcome,
    kind,
    strategy,
    turns,
    stall_ms,
    false_pass,
};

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

const RunCleanup = enum { none, waiting, approved, asked, done, deleted, unknown };

const RunReport = enum {
    none,
    pass,
    issues,
    blocked,
    fail,
    failed,
    cancelled,
    unknown,

    fn is_ok(report: RunReport) bool {
        return switch (report) {
            .none, .pass => true,
            .issues, .blocked, .fail, .failed, .cancelled, .unknown => false,
        };
    }

    fn is_explicit_failure(report: RunReport) bool {
        return switch (report) {
            .issues, .blocked, .fail, .failed, .cancelled => true,
            .none, .pass, .unknown => false,
        };
    }
};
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
    route_guide_fired,
    workflow_resolved,
    autofill_applied,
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

const StatusTool = enum { subagent_status, other };

const STATUS_TOOL_MAP = std.StaticStringMap(StatusTool).initComptime(.{
    .{ "subagent.status", .subagent_status },
});

const RouteGuideKind = enum { route_status, other };

const WorkflowTier = enum { project_lua, user_lua, native, unknown };

const CoordRefusalKind = enum {
    live_children,
    no_checks,
    not_found,
    policy,
    role_gate,
    missing_field,
    bad_value,
    other,
};

const MailKind = enum { child_end, status_poll, poll, redo, verdict, review, done, other };
const MailVerdict = enum { approve, changes, pass, fail, none };

const DeliveryStatus = enum {
    pass,
    issues,
    blocked,
    fail,
    failed,
    cancelled,
    unknown,

    fn is_pass(status: DeliveryStatus) bool {
        return switch (status) {
            .pass => true,
            .issues, .blocked, .fail, .failed, .cancelled, .unknown => false,
        };
    }

    fn is_explicit_failure(status: DeliveryStatus) bool {
        return switch (status) {
            .issues, .blocked, .fail, .failed, .cancelled => true,
            .pass, .unknown => false,
        };
    }
};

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
    if (reps > SCHEDULE_MAX or tasks.len > SCHEDULE_MAX or arms.len > SCHEDULE_MAX) {
        return error.ScheduleTooLarge;
    }
    const r_t = std.math.mul(u64, @as(u64, reps), @as(u64, @intCast(tasks.len))) catch
        return error.ScheduleTooLarge;
    const total_u64 = std.math.mul(u64, r_t, @as(u64, @intCast(arms.len))) catch
        return error.ScheduleTooLarge;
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
    tool: []const u8,
    status_tool: StatusTool,
    route_guide_kind: RouteGuideKind,
    workflow_tier: WorkflowTier,
    workflow_name: []const u8,
    coord_refusal_kind: CoordRefusalKind,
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

const RunResultRow = struct {
    run: []const u8,
    at: i64,
    status: DeliveryStatus,
    pass_flag: ?bool,
    verdict: MailVerdict,
    redo_count: u32,
};

const RunSummaryRow = struct {
    run: []const u8,
    parent_session: []const u8,
    of_run: []const u8,
    role: RunRole,
    state: RunState,
    result: RunReport,
    created_ms: i64,
    ended_ms: i64,
    restarts: u32,
    tokens: i64,
    cost: f64,
    verdicts_review: bool,
    verdicts_rework: bool,
    cleanup: RunCleanup,
    kind: TaskKind,
    strategy: []const u8,
    turns: u32,
    stall_ms: i64,
    false_pass: ?bool,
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
    comptime table_name: []const u8,
) ScoreError!std.EnumSet(ColEnum) {
    var stmt = try db.prepare("PRAGMA table_info(" ++ table_name ++ ")");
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

fn parse_retries_column(arena: std.mem.Allocator, stmt: sqlite.Statement, col: u32) u32 {
    return switch (stmt.column_type(col)) {
        .integer => parse_u32_clamped(stmt.column_int(col)),
        .text => blk: {
            const raw = std.mem.trim(u8, stmt.column_text(col), " \t\r\n");
            if (raw.len == 0) break :blk 0;
            const parsed = std.json.parseFromSlice(std.json.Value, arena, raw, .{}) catch
                break :blk 0;
            const obj = switch (parsed.value) {
                .object => |o| o,
                .integer => |n| break :blk parse_u32_clamped(n),
                else => break :blk 0,
            };
            var total: u32 = 0;
            var it = obj.iterator();
            for (0..COLS_MAX) |_| {
                const entry = it.next() orelse break;
                const v = switch (entry.value_ptr.*) {
                    .integer => |n| parse_u32_clamped(n),
                    else => 0,
                };
                total = std.math.add(u32, total, v) catch std.math.maxInt(u32);
            }
            break :blk total;
        },
        .null, .float, .blob => 0,
    };
}

const VerdictSummary = struct {
    review: bool = false,
    rework: bool = false,
};

fn parse_verdicts_json(arena: std.mem.Allocator, raw: []const u8) VerdictSummary {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len < 2) return .{};
    const parsed = std.json.parseFromSlice(std.json.Value, arena, trimmed, .{}) catch
        return .{};
    const arr = switch (parsed.value) {
        .array => |a| a,
        else => return .{},
    };
    var out: VerdictSummary = .{};
    const limit = @min(arr.items.len, ROWS_MAX);
    for (arr.items[0..limit]) |item| {
        const verdict_text: []const u8 = switch (item) {
            .string => |s| s,
            .object => |obj| blk: {
                const v = obj.get("verdict") orelse obj.get("status") orelse break :blk "";
                break :blk switch (v) {
                    .string => |s| s,
                    else => "",
                };
            },
            else => "",
        };
        const verdict = std.meta.stringToEnum(MailVerdict, verdict_text) orelse .none;
        switch (verdict) {
            .approve, .pass => out.review = true,
            .changes, .fail => {
                out.review = true;
                out.rework = true;
            },
            .none => {},
        }
    }
    return out;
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
        \\           json_extract(d, '$.native_workflow'),
        \\           json_extract(d, '$.workflow_id'), ''),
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
        \\  json_extract(d, '$.retries'),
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
            .restarts = @max(
                parse_u32_clamped(stmt.column_int(23)),
                parse_retries_column(arena, stmt, 24),
            ),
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

    const payload_col = if (cols.contains(.data) and cols.contains(.text))
        "CASE WHEN json_valid(data) THEN data WHEN json_valid(text) THEN text ELSE '{}' END"
    else if (cols.contains(.data))
        "CASE WHEN json_valid(data) THEN data ELSE '{}' END"
    else if (cols.contains(.text))
        "CASE WHEN json_valid(text) THEN text ELSE '{}' END"
    else
        "'{}'";
    const text_expr = if (cols.contains(.text)) "coalesce(text, '')" else "''";
    const at_expr = if (cols.contains(.at)) "coalesce(at, 0)" else "0";
    const run_expr = if (cols.contains(.run)) "coalesce(run, '')" else "''";
    const kind_expr = if (cols.contains(.kind)) "coalesce(kind, '')" else "''";
    const order_expr = if (cols.contains(.seq)) "seq" else "_rid";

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
        \\  coalesce(json_extract(p, '$.redo'), json_extract(p, '$.redo_rounds'), 0),
        \\  coalesce(json_extract(p, '$.tool'), ''),
        \\  coalesce(json_extract(p, '$.kind'), ''),
        \\  coalesce(json_extract(p, '$.tier'), ''),
        \\  coalesce(json_extract(p, '$.workflow'), '')
        \\FROM (SELECT rowid AS _rid, *, {s} AS p FROM event) ORDER BY {s} LIMIT ?1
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
        const exact_json_tool = stmt.column_text(10);
        const payload_kind = stmt.column_text(11);
        const tier_text = stmt.column_text(12);

        try list.append(arena, .{
            .at = stmt.column_int(0),
            .run = try arena.dupe(u8, stmt.column_text(1)),
            .kind = std.meta.stringToEnum(EventKind, stmt.column_text(2)) orelse .unknown,
            .tool = try arena.dupe(u8, tool),
            .status_tool = STATUS_TOOL_MAP.get(exact_json_tool) orelse .other,
            .route_guide_kind = std.meta.stringToEnum(RouteGuideKind, payload_kind) orelse .other,
            .workflow_tier = std.meta.stringToEnum(WorkflowTier, tier_text) orelse .unknown,
            .workflow_name = try arena.dupe(u8, stmt.column_text(13)),
            .coord_refusal_kind = std.meta.stringToEnum(CoordRefusalKind, payload_kind) orelse
                .other,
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

fn load_run_results(
    db: sqlite.Db,
    arena: std.mem.Allocator,
) ScoreError![]RunResultRow {
    if (!try table_exists(db, "run_result")) return &.{};
    const cols = try inspect_columns(RunResultColumn, db, "run_result");

    const run_expr = if (cols.contains(.run)) "coalesce(run, '')" else "''";
    const at_expr = if (cols.contains(.at)) "coalesce(at, 0)" else "0";
    const data_expr = if (cols.contains(.data))
        "CASE WHEN json_valid(data) THEN data ELSE '{}' END"
    else
        "'{}'";

    var sql_buf: [1024]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    w.print(
        \\SELECT
        \\  {s}, {s},
        \\  coalesce(json_extract(p, '$.status'), ''),
        \\  json_extract(p, '$.pass'),
        \\  coalesce(json_extract(p, '$.verdict'), ''),
        \\  coalesce(json_extract(p, '$.redo'), json_extract(p, '$.redo_rounds'), 0)
        \\FROM (SELECT *, {s} AS p FROM run_result) ORDER BY {s}, {s} LIMIT ?1
    ,
        .{ run_expr, at_expr, data_expr, at_expr, run_expr },
    ) catch return error.SqlBufferOverflow;

    var stmt = try db.prepare(w.buffered());
    defer stmt.finalize();
    try stmt.bind_int(1, @as(i64, ROWS_MAX) + 1);

    var list: std.ArrayList(RunResultRow) = .empty;
    for (0..ROWS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (list.items.len >= ROWS_MAX) return error.TooManyRows;
        try list.append(arena, .{
            .run = try arena.dupe(u8, stmt.column_text(0)),
            .at = stmt.column_int(1),
            .status = std.meta.stringToEnum(DeliveryStatus, stmt.column_text(2)) orelse .unknown,
            .pass_flag = parse_bool_column(stmt, 3),
            .verdict = std.meta.stringToEnum(MailVerdict, stmt.column_text(4)) orelse .none,
            .redo_count = parse_u32_clamped(stmt.column_int(5)),
        });
    }
    return list.toOwnedSlice(arena);
}

fn load_run_summaries(
    db: sqlite.Db,
    arena: std.mem.Allocator,
) ScoreError![]RunSummaryRow {
    if (!try table_exists(db, "run_summary")) return &.{};
    const cols = try inspect_columns(RunSummaryColumn, db, "run_summary");

    const run_expr = if (cols.contains(.run)) "coalesce(run, '')" else "''";
    const parent_expr = if (cols.contains(.parent_session))
        "coalesce(parent_session, '')"
    else
        "''";
    const of_expr = if (cols.contains(.of)) "coalesce(of, '')" else "''";
    const agent_expr = if (cols.contains(.agent)) "coalesce(agent, '')" else "''";
    const state_expr = if (cols.contains(.state)) "coalesce(state, '')" else "''";
    const result_expr = if (cols.contains(.result)) "coalesce(result, '')" else "''";
    const created_expr = if (cols.contains(.created_ms))
        "coalesce(created_ms, 0)"
    else if (cols.contains(.started_ms))
        "coalesce(started_ms, 0)"
    else
        "0";
    const ended_expr = if (cols.contains(.ended_ms)) "coalesce(ended_ms, 0)" else "0";
    const restarts_expr = if (cols.contains(.restarts)) "coalesce(restarts, 0)" else "0";
    const in_expr = if (cols.contains(.input)) "coalesce(input, 0)" else "0";
    const out_expr = if (cols.contains(.output)) "coalesce(output, 0)" else "0";
    const cr_expr = if (cols.contains(.cache_read)) "coalesce(cache_read, 0)" else "0";
    const cw_expr = if (cols.contains(.cache_write)) "coalesce(cache_write, 0)" else "0";
    const cost_expr = if (cols.contains(.cost)) "coalesce(cost, 0.0)" else "0.0";
    const verdicts_expr = if (cols.contains(.verdicts_json))
        "coalesce(verdicts_json, '[]')"
    else
        "'[]'";
    const cleanup_expr = if (cols.contains(.cleanup_outcome))
        "coalesce(cleanup_outcome, '')"
    else
        "''";
    const kind_expr = if (cols.contains(.kind)) "coalesce(kind, '')" else "''";
    const strategy_expr = if (cols.contains(.strategy)) "coalesce(strategy, '')" else "''";
    const turns_expr = if (cols.contains(.turns)) "coalesce(turns, 0)" else "0";
    const stall_expr = if (cols.contains(.stall_ms)) "coalesce(stall_ms, 0)" else "0";
    const fp_expr = if (cols.contains(.false_pass)) "false_pass" else "NULL";

    var sql_buf: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&sql_buf);
    w.print(
        \\SELECT
        \\  {s}, {s}, {s}, {s}, {s}, {s}, {s}, {s}, {s},
        \\  {s} + {s} + {s} + {s}, {s}, {s}, {s}, {s}, {s}, {s}, {s}, {s}
        \\FROM run_summary ORDER BY rowid LIMIT ?1
    ,
        .{
            run_expr,     parent_expr, of_expr,       agent_expr,   state_expr, result_expr,
            created_expr, ended_expr,  restarts_expr, in_expr,      out_expr,   cr_expr,
            cw_expr,      cost_expr,   verdicts_expr, cleanup_expr, kind_expr,  strategy_expr,
            turns_expr,   stall_expr,  fp_expr,
        },
    ) catch return error.SqlBufferOverflow;

    var stmt = try db.prepare(w.buffered());
    defer stmt.finalize();
    try stmt.bind_int(1, @as(i64, ROWS_MAX) + 1);

    var list: std.ArrayList(RunSummaryRow) = .empty;
    for (0..ROWS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (list.items.len >= ROWS_MAX) return error.TooManyRows;
        const agent_text = stmt.column_text(3);
        const role: RunRole = if (agent_text.len != 0)
            RUN_ROLE_MAP.get(agent_text) orelse .unknown
        else
            .unknown;
        const res_text = std.mem.trim(u8, stmt.column_text(5), " \t\r\n");
        const res_report: RunReport = if (res_text.len == 0)
            .none
        else
            std.meta.stringToEnum(RunReport, res_text) orelse .unknown;
        const cost_raw = stmt.column_float(10);
        const verdicts = parse_verdicts_json(arena, stmt.column_text(11));
        const cleanup_text = stmt.column_text(12);
        const cleanup: RunCleanup = if (cleanup_text.len == 0)
            .none
        else
            std.meta.stringToEnum(RunCleanup, cleanup_text) orelse .unknown;

        try list.append(arena, .{
            .run = try arena.dupe(u8, stmt.column_text(0)),
            .parent_session = try arena.dupe(u8, stmt.column_text(1)),
            .of_run = try arena.dupe(u8, stmt.column_text(2)),
            .role = role,
            .state = std.meta.stringToEnum(RunState, stmt.column_text(4)) orelse .unknown,
            .result = res_report,
            .created_ms = stmt.column_int(6),
            .ended_ms = stmt.column_int(7),
            .restarts = parse_u32_clamped(stmt.column_int(8)),
            .tokens = @max(stmt.column_int(9), 0),
            .cost = if (std.math.isFinite(cost_raw) and cost_raw >= 0) cost_raw else 0.0,
            .verdicts_review = verdicts.review,
            .verdicts_rework = verdicts.rework,
            .cleanup = cleanup,
            .kind = std.meta.stringToEnum(TaskKind, stmt.column_text(13)) orelse .unknown,
            .strategy = try arena.dupe(u8, stmt.column_text(14)),
            .turns = parse_u32_clamped(stmt.column_int(15)),
            .stall_ms = @max(stmt.column_int(16), 0),
            .false_pass = parse_bool_column(stmt, 17),
        });
    }
    return list.toOwnedSlice(arena);
}

fn canonical_session_id(raw: []const u8) []const u8 {
    const sup_prefix = "sup:";
    if (std.mem.startsWith(u8, raw, sup_prefix)) {
        return raw[sup_prefix.len..];
    }
    return raw;
}

fn result_owner_id(result_run: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, result_run, '/')) |slash| {
        return result_run[0..slash];
    }
    return result_run;
}

fn matches_session_id(candidate: []const u8, sid: []const u8) bool {
    const target = canonical_session_id(sid);
    if (target.len == 0) return false;
    return std.mem.eql(u8, canonical_session_id(candidate), target);
}

fn is_root_parent(parent: []const u8, main_id: ?[]const u8) bool {
    if (parent.len == 0) return true;
    if (std.mem.startsWith(u8, parent, "sup:")) return true;
    if (main_id) |mid| {
        if (std.mem.eql(u8, parent, mid)) return true;
    }
    return false;
}

const LoadedTables = struct {
    runs: []const RunRow,
    events: []const EventRow,
    mail: []const MailRow,
    results: []const RunResultRow,
    summaries: []const RunSummaryRow,
};

fn load_all_tables(db: sqlite.Db, arena: std.mem.Allocator) ScoreError!LoadedTables {
    return .{
        .runs = try load_runs(db, arena),
        .events = try load_events(db, arena),
        .mail = try load_mail(db, arena),
        .results = try load_run_results(db, arena),
        .summaries = try load_run_summaries(db, arena),
    };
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

    const tables = try load_all_tables(db, arena);
    const maybe = try score_loaded_rows_opt(arena, tables, arm, task, session_filter);
    return maybe orelse .{
        .arm = arm,
        .task = task,
        .expected_primitive = task.spec().expected_primitive,
    };
}

/// Scores all distinct sessions in `project.db` (or the single `session_filter` when given) and
/// returns both the per-run scores and the aggregated `ArmSummary`. Returns `samples = 0` and an
/// empty `runs` slice when no matching runs, events, results, or summaries exist.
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

    const tables = try load_all_tables(db, arena);
    const empty_report: ScoreReport = .{ .summary = .{ .arm = arm, .samples = 0 }, .runs = &.{} };

    if (session_filter) |sid| {
        const single = (try score_loaded_rows_opt(arena, tables, arm, task, sid)) orelse
            return empty_report;
        const runs_slice = try gpa.alloc(RunScore, 1);
        errdefer gpa.free(runs_slice);
        runs_slice[0] = single;
        const summary = try summarize_runs(gpa, arm, runs_slice);
        return .{ .summary = summary, .runs = runs_slice };
    }

    var all_run_ids: std.StringHashMapUnmanaged(void) = .empty;
    for (tables.runs) |row| {
        if (row.id.len != 0) try all_run_ids.put(arena, row.id, {});
    }

    // Collect distinct canonical session ids across runs, summaries, and inline results.
    var sessions: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (tables.runs) |row| {
        const raw_sid = if (row.session.len != 0)
            row.session
        else if (row.orchestrator.len != 0)
            row.orchestrator
        else
            "";
        const sid = canonical_session_id(raw_sid);
        if (sid.len == 0) continue;
        if (!seen.contains(sid)) {
            try seen.put(arena, sid, {});
            try sessions.append(arena, sid);
        }
    }
    for (tables.summaries) |s| {
        if (s.parent_session.len == 0 or all_run_ids.contains(s.parent_session)) continue;
        const sid = canonical_session_id(s.parent_session);
        if (sid.len == 0) continue;
        if (!seen.contains(sid)) {
            try seen.put(arena, sid, {});
            try sessions.append(arena, sid);
        }
    }
    for (tables.results) |rr| {
        if (std.mem.indexOfScalar(u8, rr.run, '/') == null) continue;
        const owner = result_owner_id(rr.run);
        if (owner.len == 0 or all_run_ids.contains(owner)) continue;
        const sid = canonical_session_id(owner);
        if (sid.len == 0) continue;
        if (!seen.contains(sid)) {
            try seen.put(arena, sid, {});
            try sessions.append(arena, sid);
        }
    }

    if (sessions.items.len <= 1) {
        const single = (try score_loaded_rows_opt(arena, tables, arm, task, null)) orelse
            return empty_report;
        const runs_slice = try gpa.alloc(RunScore, 1);
        errdefer gpa.free(runs_slice);
        runs_slice[0] = single;
        const summary = try summarize_runs(gpa, arm, runs_slice);
        return .{ .summary = summary, .runs = runs_slice };
    }

    var scored: std.ArrayList(RunScore) = .empty;
    errdefer scored.deinit(gpa);
    for (sessions.items) |sid| {
        if (try score_loaded_rows_opt(arena, tables, arm, task, sid)) |entry| {
            try scored.append(gpa, entry);
        }
    }
    if (scored.items.len == 0) {
        scored.deinit(gpa);
        return empty_report;
    }
    const runs_slice = try scored.toOwnedSlice(gpa);
    errdefer gpa.free(runs_slice);
    const summary = try summarize_runs(gpa, arm, runs_slice);
    return .{ .summary = summary, .runs = runs_slice };
}

fn score_loaded_rows_opt(
    arena: std.mem.Allocator,
    tables: LoadedTables,
    arm: Arm,
    task: Task,
    session_filter: ?[]const u8,
) ScoreError!?RunScore {
    // 1. Filter runs belonging to the requested session tree (including transitive descendants).
    var run_ids: std.StringHashMapUnmanaged(RunRole) = .empty;
    var matched_runs: std.ArrayList(RunRow) = .empty;

    if (session_filter) |sid| {
        const included = try arena.alloc(bool, tables.runs.len);
        @memset(included, false);
        for (tables.runs, 0..) |row, idx| {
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
            for (tables.runs, 0..) |row, idx| {
                if (included[idx]) continue;
                if (row.parent.len != 0 and run_ids.contains(row.parent)) {
                    included[idx] = true;
                    try run_ids.put(arena, row.id, row.role);
                    changed = true;
                }
            }
            if (!changed) break;
        }
        for (tables.runs, 0..) |row, idx| {
            if (included[idx]) try matched_runs.append(arena, row);
        }
    } else {
        for (tables.runs) |row| {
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
    var all_runs_passed = true;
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
        if (row.state != .done or !row.report.is_ok()) {
            all_runs_passed = false;
        }
        // V5: orphan uncleaned worktrees/branches or live non-terminal child runs.
        const uncleaned = switch (row.cleanup) {
            .waiting, .asked => true,
            .none, .approved, .done, .deleted, .unknown => false,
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
    var matched_events: u32 = 0;
    var deliver_events: u32 = 0;
    var first_deliver_pass: ?bool = null;
    var event_redo_rounds: u32 = 0;
    var main_round_events: u32 = 0;
    var event_blocked_ms: i64 = 0;
    var workflow_coord_retries: u32 = 0;
    var workflow_event_seen = false;
    var review_event_seen = false;
    var status_poll_events: u32 = 0;
    var min_event_at: ?i64 = null;
    var max_event_at: ?i64 = null;

    for (tables.events) |ev| {
        if (session_filter) |sid| {
            const belongs = run_ids.contains(ev.run) or matches_session_id(ev.run, sid);
            if (!belongs) continue;
        }
        matched_events += 1;
        if (ev.at > 0) {
            min_event_at = if (min_event_at) |cur| @min(cur, ev.at) else ev.at;
            max_event_at = if (max_event_at) |cur| @max(cur, ev.at) else ev.at;
        }
        const is_main_ev = ev.run.len == 0 or
            (main_id != null and std.mem.eql(u8, ev.run, main_id.?)) or
            (session_filter != null and matches_session_id(ev.run, session_filter.?)) or
            (run_ids.get(ev.run) == .main) or
            std.mem.startsWith(u8, ev.run, "sup:");
        switch (ev.kind) {
            .deliver => {
                deliver_events += 1;
                any_delivered = true;
                if (ev.redo_count > 0) event_redo_rounds += ev.redo_count;
                if (deliver_events == 1) {
                    if (ev.pass_flag) |p| {
                        first_deliver_pass = p;
                    } else {
                        first_deliver_pass = ev.status.is_pass();
                    }
                }
            },
            .redo => {
                event_redo_rounds += if (ev.redo_count > 0) ev.redo_count else 1;
            },
            .round, .main_round, .turn => {
                if (is_main_ev) {
                    main_round_events += 1;
                    event_blocked_ms += ev.blocked_ms;
                }
            },
            .wait, .blocked, .main_blocked => {
                if (is_main_ev) event_blocked_ms += ev.blocked_ms;
            },
            .refusal => {
                const prim = parse_coord_primitive(ev.tool);
                if (prim.is_coordination()) {
                    coord_retries += 1;
                    if (prim == .workflow) workflow_coord_retries += 1;
                }
            },
            .coord_refusal => {
                const prim = parse_coord_primitive(ev.tool);
                switch (ev.coord_refusal_kind) {
                    .live_children,
                    .no_checks,
                    .not_found,
                    .policy,
                    .role_gate,
                    .missing_field,
                    .bad_value,
                    .other,
                    => {
                        coord_retries += 1;
                        if (prim == .workflow) workflow_coord_retries += 1;
                    },
                }
            },
            .coord_retry => {
                const prim = parse_coord_primitive(ev.tool);
                coord_retries += 1;
                if (prim == .workflow) workflow_coord_retries += 1;
            },
            .route_guide_fired => {
                switch (ev.route_guide_kind) {
                    .route_status => status_poll_events += 1,
                    .other => {},
                }
            },
            .workflow_resolved => {
                switch (ev.workflow_tier) {
                    .project_lua, .user_lua, .native => workflow_event_seen = true,
                    .unknown => if (ev.workflow_name.len != 0) {
                        workflow_event_seen = true;
                    },
                }
            },
            .autofill_applied => {},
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
                switch (ev.status_tool) {
                    .subagent_status => status_poll_events += 1,
                    .other => {},
                }
            },
            .start, .done, .failed, .cancelled, .died, .cleanup, .limit, .adopted, .unknown => {},
        }
    }

    // 5. Scan optional run_result rows belonging to this tree.
    var matched_results: u32 = 0;
    var main_result_count: u32 = 0;
    var first_main_result_pass: ?bool = null;
    var child_result_pass_seen = false;
    var child_result_failed = false;
    var result_review_seen = false;
    var result_redo_rounds: u32 = 0;

    for (tables.results) |rr| {
        const owner = result_owner_id(rr.run);
        if (session_filter) |sid| {
            const belongs = run_ids.contains(rr.run) or
                run_ids.contains(owner) or
                matches_session_id(rr.run, sid) or
                matches_session_id(owner, sid);
            if (!belongs) continue;
        }
        matched_results += 1;
        if (rr.at > 0) {
            min_event_at = if (min_event_at) |cur| @min(cur, rr.at) else rr.at;
            max_event_at = if (max_event_at) |cur| @max(cur, rr.at) else rr.at;
        }
        if (rr.redo_count > 0) result_redo_rounds += rr.redo_count;
        switch (rr.verdict) {
            .approve, .pass => result_review_seen = true,
            .changes, .fail => {
                result_review_seen = true;
                rework_seen = true;
            },
            .none => {},
        }
        const rr_passed: bool = if (rr.pass_flag) |p| p else rr.status.is_pass();
        const has_slash = std.mem.indexOfScalar(u8, rr.run, '/') != null;
        const is_main_result = has_slash or
            (main_id != null and std.mem.eql(u8, owner, main_id.?)) or
            (session_filter != null and matches_session_id(owner, session_filter.?)) or
            (run_ids.get(owner) == .main) or
            std.mem.startsWith(u8, owner, "sup:");
        if (is_main_result) {
            main_result_count += 1;
            any_delivered = true;
            if (first_main_result_pass == null) first_main_result_pass = rr_passed;
        } else {
            if (rr_passed) {
                child_result_pass_seen = true;
            } else {
                child_result_failed = true;
            }
        }
    }

    // 6. Scan optional run_summary rows belonging to this tree.
    var matched_summaries: u32 = 0;
    var summary_review_seen = false;
    var any_false_pass = false;
    var all_summaries_passed = true;
    var summary_pass_seen = false;
    var summary_main_turns: u32 = 0;
    var summary_main_stall_ms: i64 = 0;
    var archived_root_turns: u32 = 0;

    for (tables.summaries) |s| {
        if (session_filter) |sid| {
            const belongs = run_ids.contains(s.run) or
                matches_session_id(s.parent_session, sid) or
                matches_session_id(s.run, sid);
            if (!belongs) continue;
        }
        matched_summaries += 1;
        if (s.verdicts_review) summary_review_seen = true;
        if (s.verdicts_rework) rework_seen = true;
        if (s.false_pass == true) any_false_pass = true;
        const summary_ok = s.state == .done and s.false_pass != true and
            !s.result.is_explicit_failure();
        if (!summary_ok) all_summaries_passed = false;
        if (summary_ok and (s.result == .pass or s.result == .none)) summary_pass_seen = true;

        const is_main_summary = s.role == .main or
            (main_id != null and std.mem.eql(u8, s.run, main_id.?)) or
            (session_filter != null and matches_session_id(s.run, session_filter.?));
        if (is_main_summary) {
            summary_main_turns += s.turns;
            summary_main_stall_ms += s.stall_ms;
        }

        if (!run_ids.contains(s.run)) {
            switch (s.role) {
                .workflow => workflow_runs += 1,
                .orchestrator => orchestrator_runs += 1,
                .reviewer => reviewer_runs += 1,
                .subagent => code_runs += 1,
                .main, .oracle, .specialist, .consultant, .unknown => {},
            }
            if (s.kind == .review or s.of_run.len != 0) reviewer_runs += 1;
            if (s.kind == .code or s.kind == .fix) code_runs += 1;
            tree_tokens += s.tokens;
            tree_cost += s.cost;
            if (s.created_ms > 0) {
                min_created = if (min_created) |cur| @min(cur, s.created_ms) else s.created_ms;
            }
            if (s.ended_ms > 0) {
                max_ended = if (max_ended) |cur| @max(cur, s.ended_ms) else s.ended_ms;
            }
            if (s.restarts >= 2) {
                excessive_restarts += s.restarts - 1;
            }
            const s_uncleaned = switch (s.cleanup) {
                .waiting, .asked => true,
                .none, .approved, .done, .deleted, .unknown => false,
            };
            if (s_uncleaned) orphan_residue += 1;
            if (is_root_parent(s.parent_session, main_id)) {
                archived_root_turns += s.turns;
            }
        }
    }

    if (runs.len == 0 and matched_events == 0 and matched_results == 0 and matched_summaries == 0) {
        return null;
    }

    // 7. Scan optional mail rows belonging to this tree.
    var mail_review_seen = false;
    var mail_redo_rounds: u32 = 0;
    var child_end_failed = false;
    for (tables.mail) |m| {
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
            .child_end => {
                if (m.status.is_explicit_failure()) child_end_failed = true;
            },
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

    // 8. Combine into Priority 1-5 metrics.
    const total_deliveries: u32 = @max(deliver_events, main_result_count);
    const extra_deliveries: u32 = if (total_deliveries > 1) total_deliveries - 1 else 0;
    const redo_rounds: u32 = run_redo_rounds + event_redo_rounds + result_redo_rounds +
        mail_redo_rounds + extra_deliveries;

    const base_passed: bool = blk: {
        if (any_false_pass) break :blk false;
        if (main_run) |m| {
            if (m.explicit_first_pass) |explicit| break :blk explicit;
            if (first_deliver_pass) |dp| break :blk dp;
            if (first_main_result_pass) |rp| break :blk rp;
            break :blk m.state == .done and m.report.is_ok();
        }
        if (first_deliver_pass) |dp| break :blk dp;
        if (first_main_result_pass) |rp| break :blk rp;
        if (runs.len == 0 and matched_summaries == 0 and !child_result_pass_seen) break :blk false;
        if (child_result_failed or child_end_failed) break :blk false;
        if (runs.len > 0 and !all_runs_passed) break :blk false;
        if (matched_summaries > 0 and !all_summaries_passed) break :blk false;
        if (runs.len == 0 and matched_summaries > 0 and !summary_pass_seen) break :blk false;
        break :blk true;
    };
    const first_delivery_pass = base_passed and redo_rounds == 0;

    // Priority 2: main rounds & main blocked wall time.
    const main_rounds: u32 = blk: {
        if (main_run) |m| {
            if (m.turns > 0) break :blk m.turns;
            if (m.calls > 0) break :blk m.calls;
        }
        if (summary_main_turns > 0) break :blk summary_main_turns;
        if (main_round_events > 0) break :blk main_round_events;
        var root_turns: u32 = archived_root_turns;
        for (runs) |row| {
            if (is_root_parent(row.parent, main_id)) {
                root_turns += if (row.turns > 0) row.turns else row.calls;
            }
        }
        if (root_turns > 0) break :blk root_turns;
        break :blk if (runs.len > 0 or matched_summaries > 0 or total_deliveries > 0) 1 else 0;
    };

    const main_blocked_ms: i64 = blk: {
        if (main_run) |m| {
            if (m.blocked_ms > 0) break :blk m.blocked_ms;
            if (event_blocked_ms > 0) break :blk event_blocked_ms;
            if (summary_main_stall_ms > 0) break :blk summary_main_stall_ms;
            if (m.created > 0 and m.ended > m.created and m.active_ms > 0) {
                break :blk @max((m.ended - m.created) - m.active_ms, 0);
            }
            break :blk 0;
        }
        if (event_blocked_ms > 0) break :blk event_blocked_ms;
        break :blk summary_main_stall_ms;
    };

    // Priority 4: Primitive adoption & V1-V5 violations.
    const workflow_used = workflow_runs > 0 or workflow_event_seen;
    const orchestrator_used = orchestrator_runs > 0;
    const workflow_first_try = workflow_used and workflow_coord_retries == 0 and
        first_delivery_pass;
    const reviewed = reviewer_runs > 0 or review_event_seen or result_review_seen or
        summary_review_seen or mail_review_seen;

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
    }

    // V3: Coordination retry churn (repeated refusals or excessive restarts).
    if (coord_retries >= 2) {
        violations.add(.v3_retry_churn, coord_retries - 1);
    }
    if (excessive_restarts > 0) {
        violations.add(.v3_retry_churn, excessive_restarts);
    }

    // V4: Unreviewed risky code on tasks requiring review (T2-T4).
    if (spec.requires_review and !reviewed and
        (code_runs > 0 or runs.len > 0 or matched_summaries > 0))
    {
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
    const sorted = try gpa.alloc(f64, values.len);
    defer gpa.free(sorted);
    for (values, 0..) |v, idx| {
        sorted[idx] = if (std.math.isFinite(v)) v else 0.0;
    }
    std.mem.sort(f64, sorted, {}, struct {
        fn less_than(_: void, a: f64, b: f64) bool {
            return a < b;
        }
    }.less_than);

    var sum: f64 = 0;
    for (sorted) |v| sum += v;
    const mid = sorted.len / 2;
    const median_raw: f64 = if (sorted.len % 2 == 1)
        sorted[mid]
    else
        (sorted[mid - 1] + sorted[mid]) * 0.5;
    const mean_raw = sum / @as(f64, @floatFromInt(sorted.len));
    return .{
        .mean = if (std.math.isFinite(mean_raw)) mean_raw else 0.0,
        .median = if (std.math.isFinite(median_raw)) median_raw else 0.0,
        .total = if (std.math.isFinite(sum)) sum else 0.0,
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

fn finite_diff(cand: f64, prev: f64) f64 {
    if (!std.math.isFinite(cand) or !std.math.isFinite(prev)) return 0.0;
    const diff = cand - prev;
    return if (std.math.isFinite(diff)) diff else 0.0;
}

fn pct_change(prev: f64, cand: f64) f64 {
    if (!std.math.isFinite(prev) or !std.math.isFinite(cand) or prev == 0.0) return 0.0;
    const delta = ((cand - prev) / prev) * 100.0;
    return if (std.math.isFinite(delta)) delta else 0.0;
}

fn stats_finite(st: MetricStats) bool {
    return std.math.isFinite(st.mean) and
        std.math.isFinite(st.median) and
        std.math.isFinite(st.total);
}

fn summary_metrics_finite(s: ArmSummary) bool {
    return std.math.isFinite(s.first_delivery_pass_rate) and
        std.math.isFinite(s.expected_primitive_rate) and
        std.math.isFinite(s.m2_workflow_adoption) and
        std.math.isFinite(s.l_orchestrator_adoption) and
        std.math.isFinite(s.workflow_first_try_rate) and
        stats_finite(s.redo_rounds) and
        stats_finite(s.main_rounds) and
        stats_finite(s.main_blocked_ms) and
        stats_finite(s.coord_retries) and
        stats_finite(s.violations_per_run) and
        stats_finite(s.wall_ms) and
        stats_finite(s.tree_tokens) and
        stats_finite(s.tree_cost);
}

fn compute_deltas(prev: ArmSummary, cand: ArmSummary) PriorityDeltas {
    return .{
        .first_delivery_pass_delta = finite_diff(
            cand.first_delivery_pass_rate,
            prev.first_delivery_pass_rate,
        ),
        .main_rounds_delta = finite_diff(cand.main_rounds.mean, prev.main_rounds.mean),
        .main_rounds_change_pct = pct_change(prev.main_rounds.mean, cand.main_rounds.mean),
        .main_blocked_ms_delta = finite_diff(cand.main_blocked_ms.mean, prev.main_blocked_ms.mean),
        .coord_retries_delta = finite_diff(cand.coord_retries.mean, prev.coord_retries.mean),
        .coord_retries_change_pct = pct_change(prev.coord_retries.mean, cand.coord_retries.mean),
        .workflow_first_try_delta = finite_diff(
            cand.workflow_first_try_rate,
            prev.workflow_first_try_rate,
        ),
        .m2_workflow_adoption_delta = finite_diff(
            cand.m2_workflow_adoption,
            prev.m2_workflow_adoption,
        ),
        .l_orchestrator_adoption_delta = finite_diff(
            cand.l_orchestrator_adoption,
            prev.l_orchestrator_adoption,
        ),
        .violations_delta = finite_diff(cand.violations_per_run.mean, prev.violations_per_run.mean),
        .wall_ms_delta = finite_diff(cand.wall_ms.mean, prev.wall_ms.mean),
        .tree_tokens_delta = finite_diff(cand.tree_tokens.mean, prev.tree_tokens.mean),
        .tree_cost_delta = finite_diff(cand.tree_cost.mean, prev.tree_cost.mean),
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
    if (!summary_metrics_finite(prev) or !summary_metrics_finite(cand)) {
        return .{
            .arm = arm,
            .verdict = .reject,
            .reason = "non-finite metric in baseline or candidate summary",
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
    const expected_prev = arm.previous() orelse return error.Usage;

    const cwd = std.Io.Dir.cwd();
    const base_bytes = try cwd.readFileAlloc(io, base_path, arena, .limited(JSON_BYTES_MAX));
    const cand_bytes = try cwd.readFileAlloc(io, cand_path, arena, .limited(JSON_BYTES_MAX));
    const base_summary = try parse_summary_json(arena, base_bytes);
    const cand_summary = try parse_summary_json(arena, cand_bytes);
    if (base_summary.arm != expected_prev or cand_summary.arm != arm) return error.Usage;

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

/// Dispatches CLI arguments (`args` excluding argv[0]) and returns the process exit code:
/// 0 on success or keep, 1 on reject, 2 on insufficient_data (or `error.Usage` on invalid args).
pub fn run_args(
    io: std.Io,
    arena: std.mem.Allocator,
    args: []const []const u8,
    out: *std.Io.Writer,
) RunError!u8 {
    if (args.len < 1) return error.Usage;
    const sub = std.meta.stringToEnum(Subcommand, args[0]) orelse return error.Usage;
    return switch (sub) {
        .plan => try cmd_plan(arena, args[1..], out),
        .score => try cmd_score(arena, args[1..], out),
        .compare => try cmd_compare(io, arena, args[1..], out),
    };
}

fn run_cli(init: std.process.Init) RunError!u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 2) return error.Usage;

    var out_buf: [8192]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;

    const code = try run_args(init.io, arena, args[1..], out);
    try out.flush();
    return code;
}

test {
    _ = @import("orchestration_bench_test.zig");
}
