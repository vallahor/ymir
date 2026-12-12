//! Deterministic orchestration compliance and violation checker (V1-V5).
//!
//! Reads SQLite `project.db` (`run`, `event`, and `mail` tables) and reports deterministic
//! violations across closed `ViolationKind` categories without touching external processes or git.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const run_module = @import("run.zig");
const db_module = @import("db.zig");

const Run = run_module.Run;
const Db = sqlite.Db;

pub const Error = sqlite.Error || Allocator.Error || error{BadRow};

/// Closed set of deterministic orchestration compliance violations (V1-V5).
pub const ViolationKind = enum {
    /// V1: `main` starts >= 2 non-review `subagent.*` runs without a parent workflow/orchestrator.
    loose_fanout,
    /// V2: >= 2 `subagent.status` calls before any mail/completion arrives.
    status_polling,
    /// V3: >= 1 `coord_refusal` event (`done`, `deliver`, `workflow.*`, `agent.orchestrator`).
    retry_churn,
    /// V4: ended `code`/`fix` run with zero `review`/`eval` child or sibling targeting it.
    unreviewed_risky_code,
    /// V5: ended run still holding uncleaned worktree/branch metadata.
    orphan_residue,

    pub fn code(kind: ViolationKind) []const u8 {
        return switch (kind) {
            .loose_fanout => "V1",
            .status_polling => "V2",
            .retry_churn => "V3",
            .unreviewed_risky_code => "V4",
            .orphan_residue => "V5",
        };
    }
};

/// One deterministic compliance violation detected in `project.db`.
pub const Violation = struct {
    kind: ViolationKind,
    /// Session or run identifier that triggered this violation.
    subject: []const u8,
    /// Deterministic explanation of the violation.
    detail: []const u8,
    /// Timestamp in milliseconds of the triggering run or event (0 if unset).
    at_ms: i64 = 0,
};

/// Aggregated compliance check report. Free with `Report.deinit(gpa)`.
pub const Report = struct {
    violations: []Violation = &.{},
    counts: std.enums.EnumArray(ViolationKind, u32) = .initFill(0),

    pub fn total(report: Report) u32 {
        return @intCast(report.violations.len);
    }

    pub fn clean(report: Report) bool {
        return report.violations.len == 0;
    }

    pub fn count_of(report: Report, kind: ViolationKind) u32 {
        return report.counts.get(kind);
    }

    pub fn deinit(report: *Report, gpa: Allocator) void {
        for (report.violations) |v| {
            gpa.free(v.subject);
            gpa.free(v.detail);
        }
        if (report.violations.len > 0) gpa.free(report.violations);
        report.* = .{};
    }
};

pub const Options = struct {
    /// Optional session filter. Empty checks all sessions in `project.db`.
    session: []const u8 = "",
};

const ChurnTool = enum {
    done,
    deliver,
    workflow,
    agent_orchestrator,
};

const CHURN_TOOLS = std.StaticStringMap(ChurnTool).initComptime(.{
    .{ "done", .done },
    .{ "deliver", .deliver },
    .{ "workflow", .workflow },
    .{ "workflow.start", .workflow },
    .{ "workflow.run", .workflow },
    .{ "workflow.resume", .workflow },
    .{ "workflow.patch", .workflow },
    .{ "agent.orchestrator", .agent_orchestrator },
});

const LoadedRun = struct {
    run: Run,
    session: []const u8,
};

const SUP_PREFIX = "sup:";
const MAX_ANCESTOR_DEPTH: usize = 16;

/// Runs all V1-V5 deterministic compliance checks against `db`.
pub fn check(db: Db, gpa: Allocator, options: Options) Error!Report {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const runs = try load_all_runs(db, arena);
    var by_id: std.StringHashMapUnmanaged(LoadedRun) = .empty;
    for (runs) |item| try by_id.put(arena, item.run.id, item);

    var out: std.ArrayList(Violation) = .empty;
    errdefer {
        for (out.items) |v| {
            gpa.free(v.subject);
            gpa.free(v.detail);
        }
        out.deinit(gpa);
    }
    var counts = std.enums.EnumArray(ViolationKind, u32).initFill(0);

    try check_v1_loose_fanout(arena, gpa, runs, &by_id, options.session, &out, &counts);
    try check_v2_status_polling(db, arena, gpa, runs, &by_id, options.session, &out, &counts);
    try check_v3_retry_churn(db, arena, gpa, &by_id, options.session, &out, &counts);
    try check_v4_unreviewed_code(gpa, runs, options.session, &out, &counts);
    try check_v5_orphan_residue(gpa, runs, options.session, &out, &counts);

    return .{
        .violations = try out.toOwnedSlice(gpa),
        .counts = counts,
    };
}

fn append_violation(
    gpa: Allocator,
    out: *std.ArrayList(Violation),
    counts: *std.enums.EnumArray(ViolationKind, u32),
    kind: ViolationKind,
    subject: []const u8,
    detail: []const u8,
    at_ms: i64,
) Allocator.Error!void {
    const owned_subject = try gpa.dupe(u8, subject);
    errdefer gpa.free(owned_subject);
    const owned_detail = try gpa.dupe(u8, detail);
    errdefer gpa.free(owned_detail);
    try out.append(gpa, .{
        .kind = kind,
        .subject = owned_subject,
        .detail = owned_detail,
        .at_ms = at_ms,
    });
    counts.set(kind, counts.get(kind) + 1);
}

fn load_all_runs(db: Db, arena: Allocator) Error![]LoadedRun {
    var stmt = try db.prepare(
        "SELECT data, coalesce(session, '') FROM run ORDER BY created, id",
    );
    defer stmt.finalize();
    var list: std.ArrayList(LoadedRun) = .empty;
    while (try stmt.step()) {
        const parsed = try Run.decode(arena, stmt.column_text(0));
        const sess = try arena.dupe(u8, stmt.column_text(1));
        try list.append(arena, .{ .run = parsed, .session = sess });
    }
    return list.items;
}

fn session_matches(
    filter: []const u8,
    subject: []const u8,
    by_id: *const std.StringHashMapUnmanaged(LoadedRun),
) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, subject, filter)) return true;
    if (std.mem.startsWith(u8, subject, SUP_PREFIX) and
        std.mem.eql(u8, subject[SUP_PREFIX.len..], filter))
    {
        return true;
    }
    if (by_id.get(subject)) |loaded| {
        if (std.mem.eql(u8, loaded.session, filter)) return true;
    }
    return false;
}

fn run_in_session(filter: []const u8, item: LoadedRun) bool {
    if (filter.len == 0) return true;
    if (std.mem.eql(u8, item.session, filter)) return true;
    if (std.mem.startsWith(u8, item.run.parent, SUP_PREFIX) and
        std.mem.eql(u8, item.run.parent[SUP_PREFIX.len..], filter))
    {
        return true;
    }
    return false;
}

fn has_workflow_or_orchestrator_ancestor(
    run: Run,
    by_id: *const std.StringHashMapUnmanaged(LoadedRun),
) bool {
    if (run.workflow_id.len > 0) return true;
    var parent_id = run.parent;
    var depth: usize = 0;
    while (depth < MAX_ANCESTOR_DEPTH) : (depth += 1) {
        if (parent_id.len == 0 or std.mem.startsWith(u8, parent_id, SUP_PREFIX)) return false;
        const parent = by_id.get(parent_id) orelse return false;
        if (parent.run.workflow_id.len > 0) return true;
        const is_coord = switch (parent.run.role) {
            .workflow, .orchestrator => true,
            .main, .subagent, .reviewer, .specialist, .consultant, .oracle => false,
        };
        if (is_coord) return true;
        if (std.mem.eql(u8, parent.run.parent, parent_id)) return false;
        parent_id = parent.run.parent;
    }
    return false;
}

fn started_by_main(
    run: Run,
    by_id: *const std.StringHashMapUnmanaged(LoadedRun),
) bool {
    if (run.parent.len == 0) return true;
    if (std.mem.startsWith(u8, run.parent, SUP_PREFIX)) return true;
    const parent = by_id.get(run.parent) orelse return false;
    return switch (parent.run.role) {
        .main => true,
        .orchestrator, .oracle, .subagent, .reviewer, .specialist, .consultant, .workflow => false,
    };
}

fn is_loose_subagent(run: Run, by_id: *const std.StringHashMapUnmanaged(LoadedRun)) bool {
    const is_sub = switch (run.role) {
        .subagent, .specialist => true,
        .main, .orchestrator, .reviewer, .consultant, .oracle, .workflow => false,
    };
    if (!is_sub) return false;
    const is_review_kind = switch (run.kind) {
        .review, .eval => true,
        .code, .fix, .investigate, .design, .docs, .integrate, .summarize => false,
    };
    if (is_review_kind) return false;
    if (!started_by_main(run, by_id)) return false;
    return !has_workflow_or_orchestrator_ancestor(run, by_id);
}

/// V1: `main` starts >= 2 non-review `subagent.*` runs in a session without a parent
/// `workflow` or `orchestrator`.
fn check_v1_loose_fanout(
    arena: Allocator,
    gpa: Allocator,
    runs: []const LoadedRun,
    by_id: *const std.StringHashMapUnmanaged(LoadedRun),
    session_filter: []const u8,
    out: *std.ArrayList(Violation),
    counts: *std.enums.EnumArray(ViolationKind, u32),
) Error!void {
    const Bucket = struct {
        count: u32 = 0,
        second_at_ms: i64 = 0,
    };
    var buckets: std.StringArrayHashMapUnmanaged(Bucket) = .empty;
    for (runs) |item| {
        if (!run_in_session(session_filter, item)) continue;
        if (!is_loose_subagent(item.run, by_id)) continue;
        const key = if (item.session.len > 0)
            item.session
        else if (std.mem.startsWith(u8, item.run.parent, SUP_PREFIX))
            item.run.parent[SUP_PREFIX.len..]
        else
            item.run.parent;
        const gop = try buckets.getOrPut(arena, key);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        gop.value_ptr.count += 1;
        if (gop.value_ptr.count == 2) gop.value_ptr.second_at_ms = item.run.created_ms;
    }
    var it = buckets.iterator();
    while (it.next()) |entry| {
        if (entry.value_ptr.count < 2) continue;
        const detail = try std.fmt.allocPrint(
            arena,
            "{d} non-review subagent runs started by main without a workflow or orchestrator",
            .{entry.value_ptr.count},
        );
        try append_violation(
            gpa,
            out,
            counts,
            .loose_fanout,
            entry.key_ptr.*,
            detail,
            entry.value_ptr.second_at_ms,
        );
    }
}

const StatusTool = enum { subagent_status };
const STATUS_TOOLS = std.StaticStringMap(StatusTool).initComptime(.{
    .{ "subagent.status", .subagent_status },
});

fn parse_status_poll(arena: Allocator, text: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, text, "subagent.status")) return "";
    const parsed = std.json.parseFromSliceLeaky(
        struct {
            tool: []const u8 = "",
            target: []const u8 = "",
        },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch return null;
    if (STATUS_TOOLS.get(parsed.tool) != .subagent_status) return null;
    return parsed.target;
}

fn caller_names(
    arena: Allocator,
    caller: []const u8,
) Allocator.Error!struct { bare: []const u8, prefixed: []const u8 } {
    const bare = if (std.mem.startsWith(u8, caller, SUP_PREFIX))
        caller[SUP_PREFIX.len..]
    else
        caller;
    const prefixed = if (std.mem.startsWith(u8, caller, SUP_PREFIX))
        caller
    else
        try std.fmt.allocPrint(arena, SUP_PREFIX ++ "{s}", .{caller});
    return .{ .bare = bare, .prefixed = prefixed };
}

fn child_belongs_to_caller(item: LoadedRun, bare: []const u8, prefixed: []const u8) bool {
    return std.mem.eql(u8, item.run.parent, bare) or
        std.mem.eql(u8, item.run.parent, prefixed) or
        std.mem.eql(u8, item.session, bare);
}

fn first_arrival_for_target(
    db: Db,
    arena: Allocator,
    caller: []const u8,
    target: []const u8,
) Error!?i64 {
    const names = try caller_names(arena, caller);
    var earliest: ?i64 = null;

    {
        var stmt = try db.prepare(
            "SELECT min(at) FROM mail " ++
                "WHERE (recipient = ?1 OR recipient = ?2) AND sender = ?3",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, names.bare);
        try stmt.bind_text(2, names.prefixed);
        try stmt.bind_text(3, target);
        if (try stmt.step() and stmt.column_type(0) != .null) {
            earliest = stmt.column_int(0);
        }
    }

    {
        var stmt = try db.prepare(
            "SELECT min(at) FROM event " ++
                "WHERE run = ?1 AND kind IN ('done', 'failed', 'cancelled', 'died')",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, target);
        if (try stmt.step() and stmt.column_type(0) != .null) {
            const at_ms = stmt.column_int(0);
            if (earliest == null or at_ms < earliest.?) earliest = at_ms;
        }
    }

    return earliest;
}

const CallerArrivalData = struct {
    arrivals: []i64,
    child_ends: std.StringHashMapUnmanaged(i64),
};

fn arrivals_for_caller(
    db: Db,
    arena: Allocator,
    caller: []const u8,
    runs: []const LoadedRun,
) Error!CallerArrivalData {
    const names = try caller_names(arena, caller);
    var list: std.ArrayList(i64) = .empty;
    var child_ends: std.StringHashMapUnmanaged(i64) = .empty;

    {
        var stmt = try db.prepare(
            "SELECT at FROM mail WHERE recipient = ?1 OR recipient = ?2 ORDER BY at",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, names.bare);
        try stmt.bind_text(2, names.prefixed);
        while (try stmt.step()) {
            try list.append(arena, stmt.column_int(0));
        }
    }

    {
        var stmt = try db.prepare(
            "SELECT run, min(at) FROM event " ++
                "WHERE kind IN ('done', 'failed', 'cancelled', 'died') GROUP BY run",
        );
        defer stmt.finalize();
        while (try stmt.step()) {
            const child_id = stmt.column_text(0);
            const at_ms = stmt.column_int(1);
            var belongs = false;
            for (runs) |item| {
                if (!std.mem.eql(u8, item.run.id, child_id)) continue;
                belongs = child_belongs_to_caller(item, names.bare, names.prefixed);
                break;
            }
            if (!belongs) continue;
            try list.append(arena, at_ms);
            try child_ends.put(arena, try arena.dupe(u8, child_id), at_ms);
        }
    }

    std.mem.sort(i64, list.items, {}, std.sort.asc(i64));
    return .{ .arrivals = list.items, .child_ends = child_ends };
}

fn caller_has_live_child_at(
    bare: []const u8,
    prefixed: []const u8,
    runs: []const LoadedRun,
    child_ends: *const std.StringHashMapUnmanaged(i64),
    at_ms: i64,
) bool {
    var has_any_child = false;
    for (runs) |item| {
        if (!child_belongs_to_caller(item, bare, prefixed)) continue;
        has_any_child = true;
        if (item.run.created_ms > at_ms) continue;
        if (!item.run.state.terminal()) return true;
        const end_ms: i64 = if (item.run.ended_ms > 0)
            item.run.ended_ms
        else
            child_ends.get(item.run.id) orelse 0;
        if (end_ms > 0 and at_ms < end_ms) return true;
    }
    return !has_any_child;
}

/// V2: >= 2 `subagent.status` calls before mail/completion arrives.
fn check_v2_status_polling(
    db: Db,
    arena: Allocator,
    gpa: Allocator,
    runs: []const LoadedRun,
    by_id: *const std.StringHashMapUnmanaged(LoadedRun),
    session_filter: []const u8,
    out: *std.ArrayList(Violation),
    counts: *std.enums.EnumArray(ViolationKind, u32),
) Error!void {
    const TargetedBucket = struct {
        caller: []const u8,
        target: []const u8,
        times: std.ArrayList(i64) = .empty,
    };
    var stmt = try db.prepare(
        "SELECT at, run, text FROM event WHERE kind = ?1 ORDER BY at, seq",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(db_module.EventKind.status));

    var targeted: std.StringArrayHashMapUnmanaged(TargetedBucket) = .empty;
    var untargeted: std.StringArrayHashMapUnmanaged(std.ArrayList(i64)) = .empty;
    while (try stmt.step()) {
        const at_ms = stmt.column_int(0);
        const caller = stmt.column_text(1);
        const text = stmt.column_text(2);
        const target = parse_status_poll(arena, text) orelse continue;
        if (!session_matches(session_filter, caller, by_id)) continue;
        const owned_caller = try arena.dupe(u8, caller);
        if (target.len > 0) {
            const owned_target = try arena.dupe(u8, target);
            const key = try std.fmt.allocPrint(
                arena,
                "{s}\x00{s}",
                .{ owned_caller, owned_target },
            );
            const gop = try targeted.getOrPut(arena, key);
            if (!gop.found_existing) {
                gop.value_ptr.* = .{ .caller = owned_caller, .target = owned_target };
            }
            try gop.value_ptr.times.append(arena, at_ms);
        } else {
            const gop = try untargeted.getOrPut(arena, owned_caller);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, at_ms);
        }
    }

    var t_it = targeted.iterator();
    while (t_it.next()) |entry| {
        const bucket = entry.value_ptr.*;
        if (bucket.times.items.len < 2) continue;
        const arrival = try first_arrival_for_target(db, arena, bucket.caller, bucket.target);
        var before_count: u32 = 0;
        var second_at: i64 = 0;
        for (bucket.times.items) |t| {
            if (arrival) |first_ms| {
                if (t >= first_ms) continue;
            }
            before_count += 1;
            if (before_count == 2) second_at = t;
        }
        if (before_count < 2) continue;
        const detail = try std.fmt.allocPrint(
            arena,
            "{d} subagent.status calls for {s} before mail or completion arrived",
            .{ before_count, bucket.target },
        );
        try append_violation(
            gpa,
            out,
            counts,
            .status_polling,
            bucket.caller,
            detail,
            second_at,
        );
    }

    var u_it = untargeted.iterator();
    while (u_it.next()) |entry| {
        const caller = entry.key_ptr.*;
        const times = entry.value_ptr.items;
        if (times.len < 2) continue;
        const names = try caller_names(arena, caller);
        const data = try arrivals_for_caller(db, arena, caller, runs);
        var arr_idx: usize = 0;
        var streak: u32 = 0;
        var second_at: i64 = 0;
        for (times) |t| {
            var arrived = false;
            while (arr_idx < data.arrivals.len and data.arrivals[arr_idx] <= t) : (arr_idx += 1) {
                arrived = true;
            }
            if (arrived) {
                if (streak >= 2) {
                    const detail = try std.fmt.allocPrint(
                        arena,
                        "{d} consecutive subagent.status calls before mail or completion arrived",
                        .{streak},
                    );
                    try append_violation(
                        gpa,
                        out,
                        counts,
                        .status_polling,
                        caller,
                        detail,
                        second_at,
                    );
                }
                streak = 0;
                second_at = 0;
            }
            if (!caller_has_live_child_at(
                names.bare,
                names.prefixed,
                runs,
                &data.child_ends,
                t,
            )) continue;
            streak += 1;
            if (streak == 2) second_at = t;
        }
        if (streak >= 2) {
            const detail = try std.fmt.allocPrint(
                arena,
                "{d} consecutive subagent.status calls before mail or completion arrived",
                .{streak},
            );
            try append_violation(
                gpa,
                out,
                counts,
                .status_polling,
                caller,
                detail,
                second_at,
            );
        }
    }
}

fn parse_churn_tool(arena: Allocator, text: []const u8) ?struct {
    tool: ChurnTool,
    name: []const u8,
} {
    const parsed = std.json.parseFromSliceLeaky(
        struct { tool: []const u8 = "" },
        arena,
        text,
        .{ .ignore_unknown_fields = true },
    ) catch null;
    if (parsed) |p| {
        if (CHURN_TOOLS.get(p.tool)) |tool| return .{ .tool = tool, .name = p.tool };
        return null;
    }
    const end = std.mem.indexOfAny(u8, text, ": \t\n") orelse text.len;
    const prefix = text[0..end];
    if (CHURN_TOOLS.get(prefix)) |tool| return .{ .tool = tool, .name = prefix };
    return null;
}

/// V3: >= 1 `coord_refusal` event (`done`, `deliver`, `workflow.*`, `agent.orchestrator`) on a run.
fn check_v3_retry_churn(
    db: Db,
    arena: Allocator,
    gpa: Allocator,
    by_id: *const std.StringHashMapUnmanaged(LoadedRun),
    session_filter: []const u8,
    out: *std.ArrayList(Violation),
    counts: *std.enums.EnumArray(ViolationKind, u32),
) Error!void {
    var stmt = try db.prepare(
        "SELECT at, run, text FROM event WHERE kind = ?1 ORDER BY at, seq",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(db_module.EventKind.coord_refusal));

    const ChurnBucket = struct {
        count: u32 = 0,
        first_at_ms: i64 = 0,
        first_tool: []const u8 = "",
    };
    var buckets: std.StringArrayHashMapUnmanaged(ChurnBucket) = .empty;

    while (try stmt.step()) {
        const at_ms = stmt.column_int(0);
        const run_id = stmt.column_text(1);
        const text = stmt.column_text(2);
        if (!session_matches(session_filter, run_id, by_id)) continue;
        const matched = parse_churn_tool(arena, text) orelse continue;
        const owned_run = try arena.dupe(u8, run_id);
        const gop = try buckets.getOrPut(arena, owned_run);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .count = 0,
                .first_at_ms = at_ms,
                .first_tool = try arena.dupe(u8, matched.name),
            };
        }
        gop.value_ptr.count += 1;
    }

    var it = buckets.iterator();
    while (it.next()) |entry| {
        const detail = try std.fmt.allocPrint(
            arena,
            "{d} coordination refusal(s) (first: {s})",
            .{ entry.value_ptr.count, entry.value_ptr.first_tool },
        );
        try append_violation(
            gpa,
            out,
            counts,
            .retry_churn,
            entry.key_ptr.*,
            detail,
            entry.value_ptr.first_at_ms,
        );
    }
}

fn is_review_or_eval(run: Run) bool {
    if (run.role == .reviewer) return true;
    return switch (run.kind) {
        .review, .eval => true,
        .code, .fix, .investigate, .design, .docs, .integrate, .summarize => false,
    };
}

/// V4: ended/merged `code`/`fix` run with zero `review`/`eval` child or sibling targeting it.
fn check_v4_unreviewed_code(
    gpa: Allocator,
    runs: []const LoadedRun,
    session_filter: []const u8,
    out: *std.ArrayList(Violation),
    counts: *std.enums.EnumArray(ViolationKind, u32),
) Error!void {
    for (runs) |item| {
        if (!run_in_session(session_filter, item)) continue;
        const run = item.run;
        if (run.state != .done) continue;
        const risky_kind = switch (run.kind) {
            .code, .fix => true,
            .review, .investigate, .design, .docs, .integrate, .eval, .summarize => false,
        };
        if (!risky_kind) continue;
        const is_sub = switch (run.role) {
            .subagent, .specialist => true,
            .main, .orchestrator, .reviewer, .consultant, .oracle, .workflow => false,
        };
        if (!is_sub) continue;

        var reviewed = false;
        for (runs) |other| {
            if (std.mem.eql(u8, other.run.id, run.id)) continue;
            if (!is_review_or_eval(other.run)) continue;
            const same_workflow = other.run.of.len == 0 and
                run.workflow_id.len > 0 and
                std.mem.eql(u8, other.run.workflow_id, run.workflow_id);
            if (std.mem.eql(u8, other.run.of, run.id) or
                std.mem.eql(u8, other.run.parent, run.id) or
                same_workflow)
            {
                reviewed = true;
                break;
            }
        }
        if (reviewed) continue;
        const at_ms = if (run.ended_ms > 0) run.ended_ms else run.created_ms;
        try append_violation(
            gpa,
            out,
            counts,
            .unreviewed_risky_code,
            run.id,
            "completed code/fix run has no targeting review or eval run",
            at_ms,
        );
    }
}

/// V5: ended run still holding uncleaned worktree/branch metadata.
fn check_v5_orphan_residue(
    gpa: Allocator,
    runs: []const LoadedRun,
    session_filter: []const u8,
    out: *std.ArrayList(Violation),
    counts: *std.enums.EnumArray(ViolationKind, u32),
) Error!void {
    for (runs) |item| {
        if (!run_in_session(session_filter, item)) continue;
        const run = item.run;
        if (!run.state.terminal()) continue;
        if (run.wt_path.len == 0 and run.wt_branch.len == 0) continue;
        const cleaned = switch (run.cleanup) {
            .done, .deleted => true,
            .none, .waiting, .approved, .asked => false,
        };
        if (cleaned) continue;
        const at_ms = if (run.ended_ms > 0) run.ended_ms else run.created_ms;
        try append_violation(
            gpa,
            out,
            counts,
            .orphan_residue,
            run.id,
            "ended run still holds uncleaned worktree or branch metadata",
            at_ms,
        );
    }
}

// ---- tests --------------------------------------------------------------------------------

const testing = std.testing;

fn open_test_db() !Db {
    var db = try Db.open(":memory:", .read_write_create);
    errdefer db.close();
    try db.exec(
        \\CREATE TABLE run (
        \\  id TEXT PRIMARY KEY,
        \\  parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '',
        \\  state TEXT NOT NULL DEFAULT 'done',
        \\  created INTEGER NOT NULL DEFAULT 0,
        \\  ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}',
        \\  answer TEXT NOT NULL DEFAULT '',
        \\  session TEXT NOT NULL DEFAULT '',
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
        \\  text TEXT NOT NULL
        \\);
        \\CREATE TABLE mail (
        \\  id INTEGER PRIMARY KEY AUTOINCREMENT,
        \\  at INTEGER NOT NULL,
        \\  sender TEXT NOT NULL,
        \\  recipient TEXT NOT NULL,
        \\  text TEXT NOT NULL DEFAULT '',
        \\  urgent INTEGER NOT NULL DEFAULT 0,
        \\  call INTEGER NOT NULL DEFAULT 0,
        \\  reply_to INTEGER NOT NULL DEFAULT 0,
        \\  read INTEGER NOT NULL DEFAULT 0,
        \\  delivered INTEGER NOT NULL DEFAULT 0
        \\);
    );
    return db;
}

fn insert_mail(db: Db, at_ms: i64, sender: []const u8, recipient: []const u8) !void {
    var stmt = try db.prepare(
        "INSERT INTO mail (at, sender, recipient, text) VALUES (?1, ?2, ?3, 'done')",
    );
    defer stmt.finalize();
    try stmt.bind_int(1, at_ms);
    try stmt.bind_text(2, sender);
    try stmt.bind_text(3, recipient);
    _ = try stmt.step();
}

test "compliance V1 loose_fanout: flags >=2 loose subagents and clears workflow parent" {
    const gpa = testing.allocator;

    // Positive: main spawns 2 non-review subagent runs directly without workflow/orchestrator.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_a",
            .parent = "sup:s1",
            .role = .subagent,
            .kind = .investigate,
            .state = .done,
            .created_ms = 100,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_b",
            .parent = "sup:s1",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 200,
        }, "s1", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), report.count_of(.loose_fanout));
        try testing.expectEqual(@as(u32, 1), report.total());
        try testing.expectEqualStrings("s1", report.violations[0].subject);
        try testing.expectEqual(@as(i64, 200), report.violations[0].at_ms);
    }

    // Negative: runs parented by workflow or orchestrator, or review runs, produce 0 violations.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_wf",
            .parent = "sup:s1",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_c1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 100,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_c2",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .investigate,
            .state = .done,
            .created_ms = 120,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_rev1",
            .parent = "sup:s1",
            .role = .reviewer,
            .kind = .review,
            .state = .done,
            .created_ms = 130,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_rev2",
            .parent = "sup:s1",
            .role = .reviewer,
            .kind = .eval,
            .state = .done,
            .created_ms = 140,
        }, "s1", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }

    // Negative: orchestrator grandchildren (workflow_id == "") produce 0 violations.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_orch",
            .parent = "sup:s1",
            .role = .orchestrator,
            .state = .done,
            .created_ms = 50,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_sub",
            .parent = "yw_orch",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 80,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_gc1",
            .parent = "yw_sub",
            .role = .subagent,
            .kind = .investigate,
            .state = .done,
            .created_ms = 100,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_gc2",
            .parent = "yw_sub",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 120,
        }, "s1", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }

    // Negative: 1 main subagent spawning 1 child produces 0 violations.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_top",
            .parent = "sup:s1",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 100,
        }, "s1", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_nested",
            .parent = "yw_top",
            .role = .subagent,
            .kind = .investigate,
            .state = .done,
            .created_ms = 150,
        }, "s1", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }
}

test "compliance V2 status_polling: flags >=2 polls before mail and clears after arrival" {
    const gpa = testing.allocator;

    // Positive: 2 subagent.status calls before mail arrives at t=500.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.event_add(
            db,
            100,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_1\"}",
        );
        try db_module.event_add(
            db,
            200,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_1\"}",
        );
        try insert_mail(db, 500, "yw_1", "sup:s2");

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), report.count_of(.status_polling));
        try testing.expectEqual(@as(u32, 1), report.total());
        try testing.expectEqualStrings("sup:s2", report.violations[0].subject);
        try testing.expectEqual(@as(i64, 200), report.violations[0].at_ms);
    }

    // Negative: 1 status poll before mail, 1 after; scheduler status rows are ignored.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.event_add(
            db,
            100,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_1\"}",
        );
        try insert_mail(db, 150, "yw_1", "sup:s2");
        try db_module.event_add(
            db,
            200,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_1\"}",
        );
        try db_module.event_add(db, 110, "yw_1", .status, "running: working");
        try db_module.event_add(db, 120, "yw_1", .status, "running: checking");

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }

    // Positive (multi-wave targeted): Wave 1 completes, then Wave 2 is polled >=2 times.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.event_add(
            db,
            100,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_w1\"}",
        );
        try insert_mail(db, 150, "yw_w1", "sup:s2");
        try db_module.event_add(
            db,
            300,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_w2\"}",
        );
        try db_module.event_add(
            db,
            400,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"yw_w2\"}",
        );
        try insert_mail(db, 600, "yw_w2", "sup:s2");

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), report.count_of(.status_polling));
        try testing.expectEqual(@as(u32, 1), report.total());
        try testing.expectEqualStrings("sup:s2", report.violations[0].subject);
        try testing.expectEqual(@as(i64, 400), report.violations[0].at_ms);
    }

    // Positive (multi-wave untargeted): Wave 1 completes, then Wave 2 polls reset and flag.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_wf",
            .parent = "sup:s2",
            .role = .workflow,
            .state = .done,
            .created_ms = 10,
            .ended_ms = 650,
        }, "s2", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_w1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 50,
            .ended_ms = 150,
        }, "s2", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_w2",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 200,
            .ended_ms = 600,
        }, "s2", null);
        try db_module.event_add(
            db,
            100,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"\"}",
        );
        try insert_mail(db, 150, "yw_w1", "sup:s2");
        try db_module.event_add(
            db,
            300,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"\"}",
        );
        try db_module.event_add(
            db,
            400,
            "sup:s2",
            .status,
            "{\"tool\":\"subagent.status\",\"target\":\"\"}",
        );
        try insert_mail(db, 600, "yw_w2", "sup:s2");

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), report.count_of(.status_polling));
        try testing.expectEqual(@as(i64, 400), report.violations[0].at_ms);
    }
}

test "compliance V3 retry_churn: flags coord_refusal on coordination tools and clears clean" {
    const gpa = testing.allocator;

    // Positive: coord_refusal events on done and workflow.start.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.event_add(
            db,
            100,
            "yw_r1",
            .coord_refusal,
            "{\"tool\":\"done\",\"kind\":\"no_checks\"}",
        );
        try db_module.event_add(
            db,
            200,
            "sup:s3",
            .coord_refusal,
            "{\"tool\":\"workflow.start\",\"kind\":\"not_found\"}",
        );
        try db_module.event_add(
            db,
            300,
            "sup:s3",
            .coord_refusal,
            "{\"tool\":\"agent.orchestrator\",\"kind\":\"role_gate\"}",
        );

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), report.count_of(.retry_churn));
        try testing.expectEqual(@as(u32, 2), report.total());
    }

    // Negative: no coord_refusal on V3 tools (non-churn refusal or unrelated events only).
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.event_add(
            db,
            100,
            "sup:s3",
            .workflow_resolved,
            "{\"tier\":\"native\",\"workflow\":\"lane\"}",
        );
        try db_module.event_add(
            db,
            120,
            "sup:s3",
            .coord_refusal,
            "{\"tool\":\"subagent.status\",\"kind\":\"missing_field\"}",
        );

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }
}

test "compliance V4 unreviewed_risky_code: flags unreviewed code/fix and clears reviewed" {
    const gpa = testing.allocator;

    // Positive: ended code and fix runs with no targeting review/eval.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_wf",
            .parent = "sup:s4",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
            .ended_ms = 500,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_code1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .code,
            .state = .done,
            .created_ms = 100,
            .ended_ms = 300,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_fix1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .fix,
            .state = .done,
            .created_ms = 150,
            .ended_ms = 350,
        }, "s4", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), report.count_of(.unreviewed_risky_code));
        try testing.expectEqual(@as(u32, 2), report.total());
    }

    // Negative: sibling review (of), child eval (parent), docs, and live code are clean.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_wf",
            .parent = "sup:s4",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_code1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .code,
            .state = .done,
            .created_ms = 100,
            .ended_ms = 200,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_rev1",
            .parent = "yw_wf",
            .of = "yw_code1",
            .role = .reviewer,
            .kind = .review,
            .state = .done,
            .created_ms = 210,
            .ended_ms = 250,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_fix1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .fix,
            .state = .done,
            .created_ms = 300,
            .ended_ms = 400,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_eval1",
            .parent = "yw_fix1",
            .role = .reviewer,
            .kind = .eval,
            .state = .done,
            .created_ms = 410,
            .ended_ms = 450,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_docs1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 460,
            .ended_ms = 480,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_live",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .code,
            .state = .running,
            .created_ms = 490,
        }, "s4", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }

    // Negative: native lane workflow review sibling with matching workflow_id and empty `of`.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_lane",
            .parent = "sup:s4",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_code_lane",
            .parent = "yw_lane",
            .workflow_id = "yw_lane",
            .role = .subagent,
            .kind = .code,
            .state = .done,
            .created_ms = 100,
            .ended_ms = 200,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_rev_lane",
            .parent = "yw_lane",
            .workflow_id = "yw_lane",
            .role = .reviewer,
            .kind = .review,
            .state = .done,
            .created_ms = 210,
            .ended_ms = 250,
        }, "s4", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }

    // Positive: sibling review with matching workflow_id but explicit `of` targeting another run.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_lane",
            .parent = "sup:s4",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_code_a",
            .parent = "yw_lane",
            .workflow_id = "yw_lane",
            .role = .subagent,
            .kind = .code,
            .state = .done,
            .created_ms = 100,
            .ended_ms = 200,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_code_b",
            .parent = "yw_lane",
            .workflow_id = "yw_lane",
            .role = .subagent,
            .kind = .code,
            .state = .done,
            .created_ms = 110,
            .ended_ms = 210,
        }, "s4", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_rev_a",
            .parent = "yw_lane",
            .workflow_id = "yw_lane",
            .of = "yw_code_a",
            .role = .reviewer,
            .kind = .review,
            .state = .done,
            .created_ms = 220,
            .ended_ms = 250,
        }, "s4", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 1), report.count_of(.unreviewed_risky_code));
        try testing.expectEqualStrings("yw_code_b", report.violations[0].subject);
    }
}

test "compliance V5 orphan_residue: flags ended runs with worktree residue and clears clean" {
    const gpa = testing.allocator;

    // Positive: ended run still holding wt_path/wt_branch with cleanup != .deleted.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_wf",
            .parent = "sup:s5",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
            .ended_ms = 250,
        }, "s5", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_orph1",
            .parent = "sup:s5",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .wt_path = "/repo/.ymir/local/worktrees/yw_orph1",
            .wt_branch = "ymir/yw_orph1",
            .cleanup = .waiting,
            .created_ms = 100,
            .ended_ms = 200,
        }, "s5", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_orph2",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .failed,
            .wt_branch = "ymir/yw_orph2",
            .cleanup = .none,
            .created_ms = 110,
            .ended_ms = 210,
        }, "s5", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expectEqual(@as(u32, 2), report.count_of(.orphan_residue));
        try testing.expectEqual(@as(u32, 2), report.total());
    }

    // Negative: deleted cleanup, empty wt metadata, or live running run produce 0 violations.
    {
        var db = try open_test_db();
        defer db.close();
        try db_module.run_put(db, gpa, &.{
            .id = "yw_wf",
            .parent = "sup:s5",
            .role = .workflow,
            .state = .done,
            .created_ms = 50,
            .ended_ms = 250,
        }, "s5", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_clean1",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .wt_path = "/repo/.ymir/local/worktrees/yw_clean1",
            .wt_branch = "ymir/yw_clean1",
            .cleanup = .deleted,
            .created_ms = 100,
            .ended_ms = 200,
        }, "s5", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_clean_done",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .wt_path = "/repo/.ymir/local/worktrees/yw_clean_done",
            .wt_branch = "ymir/yw_clean_done",
            .cleanup = .done,
            .created_ms = 105,
            .ended_ms = 205,
        }, "s5", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_clean2",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .done,
            .created_ms = 110,
            .ended_ms = 210,
        }, "s5", null);
        try db_module.run_put(db, gpa, &.{
            .id = "yw_live",
            .parent = "yw_wf",
            .role = .subagent,
            .kind = .docs,
            .state = .running,
            .wt_path = "/repo/.ymir/local/worktrees/yw_live",
            .wt_branch = "ymir/yw_live",
            .cleanup = .none,
            .created_ms = 120,
        }, "s5", null);

        var report = try check(db, gpa, .{});
        defer report.deinit(gpa);
        try testing.expect(report.clean());
    }
}

test "compliance: Options.session filters V1-V5 to matching session only" {
    const gpa = testing.allocator;
    var db = try open_test_db();
    defer db.close();

    // Session s_keep: V1 loose fanout + V3 refusal.
    try db_module.run_put(db, gpa, &.{
        .id = "yw_k1",
        .parent = "sup:s_keep",
        .role = .subagent,
        .kind = .docs,
        .state = .done,
        .created_ms = 100,
    }, "s_keep", null);
    try db_module.run_put(db, gpa, &.{
        .id = "yw_k2",
        .parent = "sup:s_keep",
        .role = .subagent,
        .kind = .investigate,
        .state = .done,
        .created_ms = 120,
    }, "s_keep", null);
    try db_module.event_add(
        db,
        130,
        "yw_k1",
        .coord_refusal,
        "{\"tool\":\"done\",\"kind\":\"no_checks\"}",
    );

    // Session s_other: V2 status polling + V4 unreviewed code + V5 orphan residue.
    try db_module.run_put(db, gpa, &.{
        .id = "yw_o_wf",
        .parent = "sup:s_other",
        .role = .workflow,
        .state = .done,
        .created_ms = 50,
    }, "s_other", null);
    try db_module.run_put(db, gpa, &.{
        .id = "yw_o_code",
        .parent = "yw_o_wf",
        .workflow_id = "yw_o_wf",
        .role = .subagent,
        .kind = .code,
        .state = .done,
        .wt_path = "/repo/.ymir/local/worktrees/yw_o_code",
        .wt_branch = "ymir/yw_o_code",
        .cleanup = .waiting,
        .created_ms = 100,
        .ended_ms = 200,
    }, "s_other", null);
    try db_module.event_add(
        db,
        110,
        "sup:s_other",
        .status,
        "{\"tool\":\"subagent.status\",\"target\":\"yw_o_code\"}",
    );
    try db_module.event_add(
        db,
        120,
        "sup:s_other",
        .status,
        "{\"tool\":\"subagent.status\",\"target\":\"yw_o_code\"}",
    );

    var keep = try check(db, gpa, .{ .session = "s_keep" });
    defer keep.deinit(gpa);
    try testing.expectEqual(@as(u32, 1), keep.count_of(.loose_fanout));
    try testing.expectEqual(@as(u32, 0), keep.count_of(.status_polling));
    try testing.expectEqual(@as(u32, 1), keep.count_of(.retry_churn));
    try testing.expectEqual(@as(u32, 0), keep.count_of(.unreviewed_risky_code));
    try testing.expectEqual(@as(u32, 0), keep.count_of(.orphan_residue));
    try testing.expectEqual(@as(u32, 2), keep.total());

    var other = try check(db, gpa, .{ .session = "s_other" });
    defer other.deinit(gpa);
    try testing.expectEqual(@as(u32, 0), other.count_of(.loose_fanout));
    try testing.expectEqual(@as(u32, 1), other.count_of(.status_polling));
    try testing.expectEqual(@as(u32, 0), other.count_of(.retry_churn));
    try testing.expectEqual(@as(u32, 1), other.count_of(.unreviewed_risky_code));
    try testing.expectEqual(@as(u32, 1), other.count_of(.orphan_residue));
    try testing.expectEqual(@as(u32, 3), other.total());

    var empty = try check(db, gpa, .{ .session = "s_none" });
    defer empty.deinit(gpa);
    try testing.expect(empty.clean());
}
