//! Typed reads of the caller's session tree. Only validated names enter generated SQL.
const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const Result = @import("../codemode/catalog.zig").Result;
const hint_module = @import("../codemode/hint.zig");
const Caller = @import("tools.zig").Caller;
const planner = @import("planner.zig");
const run_module = @import("run.zig");
const backlog = @import("backlog.zig");
const commitments = @import("commitments.zig");
const branch_ledger = @import("branch_ledger.zig");
const created_paths = @import("created_paths.zig");
const quote_alloc = @import("link.zig").quote_alloc;
const settings_layers = @import("../settings/layers.zig");
const peer = @import("../policy/peer.zig");
const SCHEDULER_ENDPOINT = @import("requests.zig").HOST;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const Bindings = std.ArrayList(Value);
const Database = enum { project, planner, session, temp };
const Kind = enum { text, integer, real, boolean };
const Coded = enum {
    plan_state,
    step_state,
    entry_kind,
    entry_verdict,
    backlog_kind,
    backlog_state,
    commitment_kind,
    commitment_source,
    commitment_state,
    commitment_part_kind,
    review_verdict,
    created_kind,
    end_cause,

    fn names(coded: Coded) []const [:0]const u8 {
        return switch (coded) {
            .plan_state => @typeInfo(planner.PlanState).@"enum".field_names,
            .step_state => @typeInfo(planner.StepState).@"enum".field_names,
            .entry_kind => @typeInfo(planner.EntryKind).@"enum".field_names,
            .entry_verdict => @typeInfo(planner.Verdict).@"enum".field_names,
            .backlog_kind => @typeInfo(backlog.Kind).@"enum".field_names,
            .backlog_state => @typeInfo(backlog.State).@"enum".field_names,
            .commitment_kind => @typeInfo(commitments.Kind).@"enum".field_names,
            .commitment_source => @typeInfo(commitments.SourceTag).@"enum".field_names,
            .commitment_state => @typeInfo(commitments.StateTag).@"enum".field_names,
            .commitment_part_kind => @typeInfo(commitments.PartKind).@"enum".field_names,
            .review_verdict => @typeInfo(branch_ledger.Verdict).@"enum".field_names,
            .created_kind => @typeInfo(created_paths.Kind).@"enum".field_names,
            .end_cause => @typeInfo(run_module.EndCause).@"enum".field_names,
        };
    }

    fn is_text(coded: Coded) bool {
        return switch (coded) {
            .backlog_kind,
            .backlog_state,
            .commitment_kind,
            .commitment_source,
            .commitment_state,
            .commitment_part_kind,
            .review_verdict,
            .created_kind,
            .end_cause,
            => true,
            .plan_state, .step_state, .entry_kind, .entry_verdict => false,
        };
    }
};
const Column = struct {
    name: Field,
    kind: Kind,
    column: ?[]const u8 = null,
    path: ?[]const u8 = null,
    coded: ?Coded = null,
    cast_integer: bool = false,
    not_null: bool = false,
};
const Relation = struct { name: Field, target: From };
const Entity = struct {
    database: Database,
    table: []const u8,
    fields: []const Column,
    relations: []const Relation = &.{},
    shown: []const Field,
    order: struct { field: Field, descending: bool = false },

    fn column(entity: Entity, field: Field) ?Column {
        for (entity.fields) |candidate| {
            if (candidate.name == field) return candidate;
        }
        return null;
    }
};

/// Strict field schema text for a named Ymir entity (`query{from="<entity>", schema=true}`).
pub fn entity_schema_text(arena: Allocator, from_name: []const u8) Allocator.Error!?[]const u8 {
    const from = std.meta.stringToEnum(From, from_name) orelse return null;
    const entity = entities.get(from);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print(
        "strict fields: use only these names (entity: columns)\n{s}: ",
        .{from_name},
    ) catch return error.OutOfMemory;
    for (entity.fields, 0..) |field, i| {
        if (i != 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(@tagName(field.name)) catch return error.OutOfMemory;
    }
    if (entity.shown.len > 0 and entity.shown.len < entity.fields.len) {
        w.writeAll("\ndefault columns: ") catch return error.OutOfMemory;
        for (entity.shown, 0..) |shown_field, i| {
            if (i != 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(@tagName(shown_field)) catch return error.OutOfMemory;
        }
        w.writeAll(" (pass select={...} for other columns)") catch return error.OutOfMemory;
    }
    var has_boolean = false;
    for (entity.fields) |field| {
        if (field.kind != .boolean) continue;
        if (!has_boolean) {
            w.writeAll("\nboolean columns: ") catch return error.OutOfMemory;
            has_boolean = true;
        } else {
            w.writeAll(", ") catch return error.OutOfMemory;
        }
        w.writeAll(@tagName(field.name)) catch return error.OutOfMemory;
    }
    if (has_boolean) {
        w.writeAll(" (use true/false)") catch return error.OutOfMemory;
    }
    if (entity.relations.len > 0) {
        w.writeAll("\nrelations: ") catch return error.OutOfMemory;
        for (entity.relations, 0..) |rel, i| {
            if (i != 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.print("{s} -> {s}", .{
                @tagName(rel.name),
                @tagName(rel.target),
            }) catch return error.OutOfMemory;
        }
    }
    return out.written();
}

const From = enum {
    runs,
    events,
    mail,
    messages,
    settings,
    session_settings,
    kv,
    lessons,
    plans,
    steps,
    criteria,
    entries,
    decisions,
    plan_runs,
    plan_sessions,
    reports,
    checks,
    projects,
    sessions,
    branches,
    reviews,
    created,
    backlog,
    requests,
    commitments,
    commitment_parts,
    strategies,
};
const Field = enum {
    id,
    name,
    state,
    parent,
    orchestrator,
    created,
    ended,
    plan,
    step,
    task,
    model,
    agent,
    cost,
    cost_reported,
    cost_estimate,
    input,
    output,
    @"error",
    branch,
    worktree,
    answer,
    seq,
    at,
    run,
    kind,
    text,
    sender,
    recipient,
    urgent,
    call,
    reply_to,
    read,
    delivered,
    n,
    role,
    tool,
    stop,
    cache_read,
    ops,
    ops_dropped,
    request_start_ms,
    request_end_ms,
    first_token_ms,
    key,
    value,
    author,
    topic,
    title,
    symptom,
    cause,
    fix,
    paths,
    updated,
    verified_commit,
    summary,
    session,
    cwd,
    who,
    brief,
    k,
    pass,
    note,
    verdict,
    body,
    what,
    why,
    evidence,
    result,
    status,
    ok,
    exit,
    passed,
    root,
    sessions,
    locked,
    project,
    tip,
    ahead,
    disposition,
    by,
    bundle,
    verdict_run,
    verdict_text,
    reason,
    need,
    done_ref,
    source,
    rank,
    decision,
    answer_ref,
    answer_by,
    lane,
    reviewer,
    path,
    created_at,
    removed_at,
    removed,
    source_tag,
    source_text,
    source_id,
    state_tag,
    commit,
    gate,
    @"test",
    by_user,
    commitment,
    strategy,
    runs,
    false_passes,
    false_pass_rate,
    median_turns,
    mean_turns,
    median_wall_ms,
    mean_wall_ms,
    median_stall_ms,
    mean_stall_ms,
    tokens,
    ready_for_comparison,
    workflow_id,
    turns,
    retries,
};
const entities = std.EnumArray(From, Entity).init(.{
    .runs = .{
        .database = .project,
        .table = "run",
        .fields = &.{
            .{ .name = .id, .kind = .text },
            .{ .name = .name, .kind = .text },
            .{ .name = .state, .kind = .text },
            .{
                .name = .cause,
                .kind = .text,
                .column = "data",
                .path = "$.cause",
                .coded = .end_cause,
            },
            .{ .name = .parent, .kind = .text },
            .{ .name = .orchestrator, .kind = .text, .column = "session" },
            .{ .name = .created, .kind = .integer },
            .{ .name = .ended, .kind = .integer },
            .{ .name = .plan, .kind = .integer, .cast_integer = true },
            .{ .name = .step, .kind = .integer },
            .{ .name = .task, .kind = .text, .column = "data", .path = "$.task" },
            .{ .name = .model, .kind = .text, .column = "data", .path = "$.model" },
            .{ .name = .agent, .kind = .text, .column = "data", .path = "$.role" },
            .{ .name = .role, .kind = .text, .column = "data", .path = "$.role" },
            .{ .name = .kind, .kind = .text, .column = "data", .path = "$.kind" },
            .{ .name = .strategy, .kind = .text, .column = "data", .path = "$.strategy" },
            .{ .name = .workflow_id, .kind = .text, .column = "data", .path = "$.workflow_id" },
            .{ .name = .turns, .kind = .integer, .column = "data", .path = "$.turns" },
            .{ .name = .retries, .kind = .integer, .column = "data", .path = "$.restarts" },
            .{ .name = .cost, .kind = .real, .column = "data", .path = "$.cost" },
            .{ .name = .cost_reported, .kind = .real },
            .{ .name = .cost_estimate, .kind = .real },
            .{ .name = .input, .kind = .integer, .column = "data", .path = "$.input" },
            .{ .name = .output, .kind = .integer, .column = "data", .path = "$.output" },
            .{ .name = .@"error", .kind = .text, .column = "data", .path = "$.error" },
            .{ .name = .branch, .kind = .text, .column = "data", .path = "$.wt_branch" },
            .{ .name = .worktree, .kind = .text, .column = "data", .path = "$.wt_path" },
            .{ .name = .answer, .kind = .text },
        },
        .relations = &.{
            .{ .name = .plan, .target = .plans },
            .{ .name = .parent, .target = .runs },
        },
        .shown = &.{ .id, .name, .state, .plan, .step, .created },
        .order = .{ .field = .created, .descending = true },
    },
    .events = .{
        .database = .project,
        .table = "event",
        .fields = &.{
            .{ .name = .seq, .kind = .integer },
            .{ .name = .at, .kind = .integer },
            .{ .name = .run, .kind = .text },
            .{ .name = .kind, .kind = .text },
            .{ .name = .text, .kind = .text },
        },
        .relations = &.{
            .{ .name = .run, .target = .runs },
        },
        .shown = &.{ .seq, .at, .run, .kind, .text },
        .order = .{ .field = .seq, .descending = true },
    },
    .mail = .{
        .database = .project,
        .table = "mail",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .at, .kind = .integer },
            .{ .name = .sender, .kind = .text },
            .{ .name = .recipient, .kind = .text },
            .{ .name = .text, .kind = .text },
            .{ .name = .urgent, .kind = .boolean },
            .{ .name = .call, .kind = .boolean },
            .{ .name = .reply_to, .kind = .integer },
            .{ .name = .read, .kind = .boolean },
            .{ .name = .delivered, .kind = .integer },
        },
        .relations = &.{
            .{ .name = .sender, .target = .runs },
            .{ .name = .recipient, .target = .runs },
            .{ .name = .reply_to, .target = .mail },
        },
        .shown = &.{ .id, .at, .sender, .recipient, .text },
        .order = .{ .field = .id, .descending = true },
    },
    .messages = .{
        .database = .session,
        .table = "agent_message",
        .fields = &.{
            .{ .name = .n, .kind = .integer },
            .{ .name = .at, .kind = .integer },
            .{ .name = .role, .kind = .text, .column = "data", .path = "$.role" },
            .{ .name = .model, .kind = .text, .column = "data", .path = "$.model" },
            .{ .name = .tool, .kind = .text, .column = "data", .path = "$.toolName" },
            .{ .name = .@"error", .kind = .boolean, .column = "data", .path = "$.isError" },
            .{ .name = .stop, .kind = .text, .column = "data", .path = "$.stopReason" },
            .{ .name = .input, .kind = .integer, .column = "data", .path = "$.usage.input" },
            .{ .name = .output, .kind = .integer, .column = "data", .path = "$.usage.output" },
            .{
                .name = .cache_read,
                .kind = .integer,
                .column = "data",
                .path = "$.usage.cacheRead",
            },
            .{
                .name = .ops,
                .kind = .text,
                .column = "data",
                .path = "$.ops",
            },
            .{
                .name = .ops_dropped,
                .kind = .integer,
                .column = "data",
                .path = "$.ops_dropped",
            },
            .{
                .name = .request_start_ms,
                .kind = .integer,
                .column = "data",
                .path = "$.request_start_ms",
            },
            .{
                .name = .request_end_ms,
                .kind = .integer,
                .column = "data",
                .path = "$.request_end_ms",
            },
            .{
                .name = .first_token_ms,
                .kind = .integer,
                .column = "data",
                .path = "$.first_token_ms",
            },
        },
        .shown = &.{ .n, .at, .role, .tool, .model },
        .order = .{ .field = .n, .descending = true },
    },
    .settings = .{
        .database = .project,
        .table = "setting",
        .fields = &.{
            .{ .name = .key, .kind = .text },
            .{ .name = .value, .kind = .text },
            .{ .name = .author, .kind = .text },
            .{ .name = .at, .kind = .integer },
        },
        .shown = &.{ .key, .value },
        .order = .{ .field = .key },
    },
    .session_settings = .{
        .database = .session,
        .table = "setting",
        .fields = &.{
            .{ .name = .key, .kind = .text },
            .{ .name = .value, .kind = .text },
            .{ .name = .author, .kind = .text },
            .{ .name = .at, .kind = .integer },
        },
        .shown = &.{ .key, .value },
        .order = .{ .field = .key },
    },
    .kv = .{
        .database = .project,
        .table = "kv",
        .fields = &.{ .{ .name = .key, .kind = .text }, .{ .name = .value, .kind = .text } },
        .shown = &.{ .key, .value },
        .order = .{ .field = .key },
    },
    .branches = .{
        .database = .project,
        .table = "branch",
        .fields = &.{
            .{ .name = .run, .kind = .text },
            .{ .name = .branch, .kind = .text },
            .{ .name = .tip, .kind = .text },
            .{ .name = .ahead, .kind = .integer },
            .{ .name = .disposition, .kind = .text },
            .{ .name = .by, .kind = .text },
            .{ .name = .at, .kind = .integer },
            .{ .name = .bundle, .kind = .text },
            .{ .name = .verdict, .kind = .text },
            .{ .name = .verdict_run, .kind = .text },
            .{ .name = .verdict_text, .kind = .text },
            .{ .name = .reason, .kind = .text },
        },
        .shown = &.{ .run, .branch, .ahead, .disposition, .verdict },
        .order = .{ .field = .at, .descending = true },
        .relations = &.{
            .{ .name = .run, .target = .runs },
            .{ .name = .verdict_run, .target = .runs },
        },
    },
    .reviews = .{
        .database = .project,
        .table = "review",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .lane, .kind = .text },
            .{ .name = .reviewer, .kind = .text },
            .{ .name = .verdict, .kind = .text, .coded = .review_verdict },
            .{ .name = .text, .kind = .text },
            .{ .name = .at, .kind = .integer },
        },
        .shown = &.{ .id, .lane, .reviewer, .verdict, .text, .at },
        .order = .{ .field = .at, .descending = false },
        .relations = &.{
            .{ .name = .lane, .target = .runs },
            .{ .name = .reviewer, .target = .runs },
        },
    },
    .created = .{
        .database = .project,
        .table = "created_path",
        .fields = &.{
            .{ .name = .run, .kind = .text },
            .{ .name = .kind, .kind = .text, .coded = .created_kind },
            .{ .name = .path, .kind = .text },
            .{ .name = .created_at, .kind = .integer },
            .{ .name = .removed_at, .kind = .integer },
            .{ .name = .removed, .kind = .boolean, .column = "removed_at", .not_null = true },
        },
        .shown = &.{ .run, .kind, .path, .created_at, .removed_at },
        .order = .{ .field = .created_at, .descending = false },
        .relations = &.{.{ .name = .run, .target = .runs }},
    },
    .lessons = .{
        .database = .project,
        .table = "lesson",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .topic, .kind = .text },
            .{ .name = .title, .kind = .text },
            .{ .name = .symptom, .kind = .text },
            .{ .name = .cause, .kind = .text },
            .{ .name = .fix, .kind = .text },
            .{ .name = .body, .kind = .text },
            .{ .name = .paths, .kind = .text },
            .{ .name = .text, .kind = .text },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
            .{ .name = .verified_commit, .kind = .text },
        },
        .shown = &.{ .id, .topic, .title },
        .order = .{ .field = .id, .descending = true },
    },
    .plans = .{
        .database = .planner,
        .table = "plan",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .title, .kind = .text },
            .{ .name = .summary, .kind = .text },
            .{ .name = .state, .kind = .text, .coded = .plan_state },
            .{ .name = .session, .kind = .text },
            .{ .name = .cwd, .kind = .text },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
        },
        .shown = &.{ .id, .title, .state },
        .order = .{ .field = .id, .descending = true },
    },
    .steps = .{
        .database = .planner,
        .table = "step",
        .fields = &.{
            .{ .name = .plan, .kind = .integer },
            .{ .name = .n, .kind = .integer },
            .{ .name = .title, .kind = .text },
            .{ .name = .summary, .kind = .text },
            .{ .name = .state, .kind = .text, .coded = .step_state },
            .{ .name = .who, .kind = .text },
            .{ .name = .brief, .kind = .text },
            .{ .name = .updated, .kind = .integer },
        },
        .relations = &.{
            .{ .name = .plan, .target = .plans },
            .{ .name = .who, .target = .runs },
        },
        .shown = &.{ .plan, .n, .title, .state, .who },
        .order = .{ .field = .n },
    },
    .criteria = .{
        .database = .planner,
        .table = "criterion",
        .fields = &.{
            .{ .name = .plan, .kind = .integer },
            .{ .name = .n, .kind = .integer },
            .{ .name = .k, .kind = .integer },
            .{ .name = .text, .kind = .text },
            .{ .name = .pass, .kind = .boolean },
            .{ .name = .note, .kind = .text },
        },
        .relations = &.{
            .{ .name = .plan, .target = .plans },
        },
        .shown = &.{ .plan, .n, .k, .text, .pass },
        .order = .{ .field = .k },
    },
    .entries = .{
        .database = .planner,
        .table = "entry",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .plan, .kind = .integer },
            .{ .name = .n, .kind = .integer },
            .{ .name = .kind, .kind = .text, .coded = .entry_kind },
            .{ .name = .verdict, .kind = .text, .coded = .entry_verdict },
            .{ .name = .body, .kind = .text },
            .{ .name = .author, .kind = .text },
            .{ .name = .created, .kind = .integer },
        },
        .relations = &.{
            .{ .name = .plan, .target = .plans },
            .{ .name = .author, .target = .runs },
        },
        .shown = &.{ .id, .plan, .n, .kind, .author },
        .order = .{ .field = .id, .descending = true },
    },
    .decisions = .{
        .database = .planner,
        .table = "decision",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .plan, .kind = .integer },
            .{ .name = .n, .kind = .integer },
            .{ .name = .what, .kind = .text },
            .{ .name = .why, .kind = .text },
            .{ .name = .evidence, .kind = .text },
            .{ .name = .result, .kind = .text },
            .{ .name = .author, .kind = .text },
            .{ .name = .created, .kind = .integer },
        },
        .relations = &.{
            .{ .name = .plan, .target = .plans },
            .{ .name = .author, .target = .runs },
        },
        .shown = &.{ .id, .plan, .n, .what, .author },
        .order = .{ .field = .id, .descending = true },
    },
    .plan_runs = .{
        .database = .planner,
        .table = "plan_runs",
        .fields = &.{
            .{ .name = .plan, .kind = .integer },
            .{ .name = .step, .kind = .integer },
            .{ .name = .run, .kind = .text },
            .{ .name = .role, .kind = .text },
            .{ .name = .at, .kind = .integer },
            .{ .name = .state, .kind = .text },
        },
        .relations = &.{ .{ .name = .plan, .target = .plans }, .{ .name = .run, .target = .runs } },
        .shown = &.{ .plan, .step, .run, .role, .state },
        .order = .{ .field = .at },
    },
    .plan_sessions = .{
        .database = .planner,
        .table = "plan_sessions",
        .fields = &.{
            .{ .name = .plan, .kind = .integer },
            .{ .name = .session, .kind = .text },
            .{ .name = .role, .kind = .text },
            .{ .name = .at, .kind = .integer },
        },
        .relations = &.{.{ .name = .plan, .target = .plans }},
        .shown = &.{ .plan, .session, .role },
        .order = .{ .field = .at },
    },
    .reports = .{
        .database = .project,
        .table = "run_result",
        .fields = &.{
            .{ .name = .run, .kind = .text },
            .{ .name = .at, .kind = .integer },
            .{ .name = .status, .kind = .text, .column = "data", .path = "$.status" },
            .{ .name = .summary, .kind = .text, .column = "data", .path = "$.summary" },
        },
        .relations = &.{.{ .name = .run, .target = .runs }},
        .shown = &.{ .run, .at, .status, .summary },
        .order = .{ .field = .at, .descending = true },
    },
    .checks = .{
        .database = .project,
        .table = "run_test",
        .fields = &.{
            .{ .name = .run, .kind = .text },
            .{ .name = .at, .kind = .integer },
            .{ .name = .kind, .kind = .text, .column = "data", .path = "$.kind" },
            .{ .name = .ok, .kind = .boolean, .column = "data", .path = "$.ok" },
            .{ .name = .exit, .kind = .integer, .column = "data", .path = "$.exit" },
            .{ .name = .passed, .kind = .integer, .column = "data", .path = "$.passed" },
        },
        .relations = &.{.{ .name = .run, .target = .runs }},
        .shown = &.{ .run, .at, .kind, .ok, .exit },
        .order = .{ .field = .at, .descending = true },
    },
    .projects = .{
        .database = .temp,
        .table = "projects",
        .fields = &.{
            .{ .name = .id, .kind = .text },
            .{ .name = .root, .kind = .text },
            .{ .name = .name, .kind = .text },
            .{ .name = .sessions, .kind = .integer },
            .{ .name = .locked, .kind = .boolean },
        },
        .shown = &.{ .id, .root, .name, .sessions, .locked },
        .order = .{ .field = .name },
    },
    .sessions = .{
        .database = .temp,
        .table = "sessions",
        .fields = &.{
            .{ .name = .id, .kind = .text },
            .{ .name = .title, .kind = .text },
            .{ .name = .project, .kind = .text },
            .{ .name = .status, .kind = .text },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
            .{ .name = .locked, .kind = .boolean },
        },
        .shown = &.{ .id, .title, .project, .status, .updated, .locked },
        .order = .{ .field = .updated, .descending = true },
    },
    .backlog = .{
        .database = .planner,
        .table = "backlog",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .kind, .kind = .text, .coded = .backlog_kind },
            .{ .name = .text, .kind = .text },
            .{ .name = .state, .kind = .text, .coded = .backlog_state },
            .{ .name = .run, .kind = .text },
            .{ .name = .rank, .kind = .integer },
            .{ .name = .session, .kind = .text },
            .{ .name = .decision, .kind = .text },
            .{ .name = .answer, .kind = .text },
            .{ .name = .answer_ref, .kind = .text },
            .{ .name = .answer_by, .kind = .text },
            .{ .name = .need, .kind = .text },
            .{ .name = .done_ref, .kind = .text },
            .{ .name = .source, .kind = .text },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
        },
        .shown = &.{ .id, .kind, .state, .run, .text, .decision, .updated },
        .order = .{ .field = .id },
    },
    .requests = .{
        .database = .planner,
        .table = "backlog",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .kind, .kind = .text, .coded = .backlog_kind },
            .{ .name = .text, .kind = .text },
            .{ .name = .state, .kind = .text, .coded = .backlog_state },
            .{ .name = .run, .kind = .text },
            .{ .name = .rank, .kind = .integer },
            .{ .name = .session, .kind = .text },
            .{ .name = .decision, .kind = .text },
            .{ .name = .answer, .kind = .text },
            .{ .name = .answer_ref, .kind = .text },
            .{ .name = .answer_by, .kind = .text },
            .{ .name = .need, .kind = .text },
            .{ .name = .done_ref, .kind = .text },
            .{ .name = .source, .kind = .text },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
        },
        .shown = &.{ .id, .kind, .state, .run, .text, .decision, .updated },
        .order = .{ .field = .id },
    },
    .commitments = .{
        .database = .project,
        .table = "commitment",
        .fields = &.{
            .{ .name = .id, .kind = .integer },
            .{ .name = .text, .kind = .text },
            .{ .name = .kind, .kind = .text, .coded = .commitment_kind },
            .{ .name = .source_tag, .kind = .text, .coded = .commitment_source },
            .{ .name = .source_text, .kind = .text },
            .{ .name = .source_id, .kind = .integer },
            .{ .name = .state_tag, .kind = .text, .coded = .commitment_state },
            .{ .name = .run, .kind = .text },
            .{ .name = .branch, .kind = .text },
            .{ .name = .commit, .kind = .text },
            .{ .name = .gate, .kind = .text },
            .{ .name = .@"test", .kind = .text },
            .{ .name = .reason, .kind = .text },
            .{ .name = .by_user, .kind = .boolean },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
        },
        .shown = &.{ .id, .kind, .state_tag, .source_tag, .run, .text, .updated },
        .order = .{ .field = .id },
        .relations = &.{.{ .name = .run, .target = .runs }},
    },
    .commitment_parts = .{
        .database = .project,
        .table = "commitment_part",
        .fields = &.{
            .{ .name = .commitment, .kind = .integer },
            .{ .name = .kind, .kind = .text, .coded = .commitment_part_kind },
            .{ .name = .state_tag, .kind = .text, .coded = .commitment_state },
            .{ .name = .run, .kind = .text },
            .{ .name = .branch, .kind = .text },
            .{ .name = .commit, .kind = .text },
            .{ .name = .gate, .kind = .text },
            .{ .name = .@"test", .kind = .text },
            .{ .name = .reason, .kind = .text },
            .{ .name = .by_user, .kind = .boolean },
            .{ .name = .created, .kind = .integer },
            .{ .name = .updated, .kind = .integer },
        },
        .shown = &.{ .commitment, .kind, .state_tag, .run, .commit, .updated },
        .order = .{ .field = .commitment },
        .relations = &.{
            .{ .name = .commitment, .target = .commitments },
            .{ .name = .run, .target = .runs },
        },
    },
    .strategies = .{
        .database = .temp,
        .table = "strategies",
        .fields = &.{
            .{ .name = .kind, .kind = .text },
            .{ .name = .strategy, .kind = .text },
            .{ .name = .runs, .kind = .integer },
            .{ .name = .passed, .kind = .integer },
            .{ .name = .false_passes, .kind = .integer },
            .{ .name = .false_pass_rate, .kind = .real },
            .{ .name = .median_turns, .kind = .real },
            .{ .name = .mean_turns, .kind = .real },
            .{ .name = .median_wall_ms, .kind = .real },
            .{ .name = .mean_wall_ms, .kind = .real },
            .{ .name = .median_stall_ms, .kind = .real },
            .{ .name = .mean_stall_ms, .kind = .real },
            .{ .name = .tokens, .kind = .integer },
            .{ .name = .cost, .kind = .real },
            .{ .name = .ready_for_comparison, .kind = .boolean },
        },
        .shown = &.{
            .kind,
            .strategy,
            .runs,
            .passed,
            .false_passes,
            .false_pass_rate,
            .median_turns,
            .mean_turns,
            .median_wall_ms,
            .mean_wall_ms,
            .median_stall_ms,
            .mean_stall_ms,
            .tokens,
            .cost,
            .ready_for_comparison,
        },
        .order = .{ .field = .kind },
    },
});
pub const Operator = enum {
    eq,
    ne,
    gt,
    lt,
    ge,
    le,
    like,
    not_like,
    in,
    not_in,
    null,
    contains,
    not_contains,
    icontains,
    not_icontains,
    prefix,
    not_prefix,
    suffix,
    not_suffix,
    between,
    any,
    not,
};

/// Closed set of accepted `where`/`having` operator keys including advertised aliases.
const InputOperator = enum {
    eq,
    ne,
    gt,
    lt,
    ge,
    gte,
    le,
    lte,
    like,
    not_like,
    in,
    one_of,
    any_of,
    not_in,
    null,
    contains,
    not_contains,
    icontains,
    not_icontains,
    prefix,
    starts_with,
    not_prefix,
    not_starts_with,
    suffix,
    ends_with,
    not_suffix,
    not_ends_with,
    between,
    any,
    not,

    fn canonical(self: InputOperator) Operator {
        return switch (self) {
            .eq => .eq,
            .ne => .ne,
            .gt => .gt,
            .lt => .lt,
            .ge, .gte => .ge,
            .le, .lte => .le,
            .like => .like,
            .not_like => .not_like,
            .in, .one_of, .any_of => .in,
            .not_in => .not_in,
            .null => .null,
            .contains => .contains,
            .not_contains => .not_contains,
            .icontains => .icontains,
            .not_icontains => .not_icontains,
            .prefix, .starts_with => .prefix,
            .not_prefix, .not_starts_with => .not_prefix,
            .suffix, .ends_with => .suffix,
            .not_suffix, .not_ends_with => .not_suffix,
            .between => .between,
            .any => .any,
            .not => .not,
        };
    }
};

fn parse_operator(key: []const u8) ?Operator {
    const input = std.meta.stringToEnum(InputOperator, key) orelse return null;
    return input.canonical();
}

pub const AggFunc = enum {
    count,
    count_distinct,
    sum,
    avg,
    min,
    max,
};

pub const Format = enum {
    table,
    rows,
    map,
    values,
    grouped,
    summary,
};

pub const FORMAT_NAMES: []const []const u8 = &std.meta.fieldNames(Format).*;

pub const IssueKind = enum {
    unknown_field,
    unknown_column,
    unknown_operator,
    invalid_value,
    unknown_table,
    unknown_relation,
};

pub const Issue = struct {
    kind: IssueKind,
    field: []const u8,
    message: []const u8,
    did_you_mean: []const u8 = "",
};

pub const RenderOptions = struct {
    format: Format = .table,
    by: []const u8 = "",
    cell_bytes_max: usize = CELL_BYTES_MAX,
    max_details_bytes: ?usize = null,
    qid: []const u8 = "",
    partial: bool = false,
    issues: []const Issue = &.{},
    offset: u32 = 0,
};

pub const Args = struct {
    db: ?Value = null,
    from: ?Value = null,
    where: ?Value = null,
    select: ?Value = null,
    order: ?Value = null,
    limit: ?Value = null,
    offset: ?Value = null,
    count: ?Value = null,
    group: ?Value = null,
    agg: ?Value = null,
    having: ?Value = null,
    format: ?Value = null,
    slice: ?Value = null,
    full: ?Value = null,
    with: ?Value = null,
    @"continue": ?Value = null,
    queries: ?Value = null,
    of: ?Value = null,
    by: ?Value = null,
    project: ?Value = null,
    partial: ?Value = null,
};

pub const Place = struct {
    project: sqlite.Db,
    planner: sqlite.Db,
    session: []const u8,
    caller: Caller,
    io: ?std.Io = null,
    /// Project root (where `.ymir/settings.json` lives); empty falls back to `caller.cwd`.
    root: []const u8 = "",
    /// Global settings file path; null: no global file is read.
    global_settings: ?[]const u8 = null,
    /// Host-backed cross-project resolution and discovery; null in standalone unit tests.
    peer_resolver: ?peer.Resolver = null,
    /// Registered project id of the caller's own project, when known.
    project_id: []const u8 = "",
    /// Project key for planner.db backlog/request rows; empty falls back to `peer_root`.
    backlog_project: []const u8 = "",
    /// The state folder's ymir.db, as the server opened it; null: this run has none.
    ymir: ?sqlite.Db = null,
};

/// The databases that query{db=} reads by name. Another name is a session or run id,
/// or the path of a .db file.
pub const NamedDb = enum { project, planner, session, ymir };

pub const ROWS_MAX = 200;
const FIELDS_MAX = 64;
const IN_MAX = 100;
pub const OFFSET_MAX: u32 = 1_000_000;
const OPERATORS = "gt, lt, ge, le, like, in, null";
const WriteError = Allocator.Error || Writer.Error;
const BuildError = WriteError || error{InvalidQuery};
pub const ReadError = WriteError || sqlite.Error;
const TREE = "SELECT id FROM tree";
/// The session tree of the caller as a statement head: ?1 is the caller's id and ?2 its
/// session. The tree holds the session, its `sup:` address and each run of the session.
pub const TREE_WITH = "WITH root(id) AS (SELECT " ++ tree_root_sql("main") ++
    "), tree(id) AS (SELECT id FROM root UNION SELECT 'sup:'||id FROM root UNION " ++
    "SELECT id FROM main.run WHERE session IN root UNION SELECT ?1 UNION SELECT ?2) ";
/// The rows of table {0s} that a run of the tree filed: `run` is a run of the tree, or a part
/// of one ("<run>/<part>"). {1s} is `TREE`. `reports` and `handoffs` have this one rule.
const RUN_PART_SCOPE_FMT = "({0s}.run IN ({1s}) OR EXISTS (SELECT 1 FROM tree WHERE " ++
    "substr({0s}.run, 1, length(tree.id) + 1) = tree.id || '/'))";
/// `RUN_PART_SCOPE_FMT` for the table `alias` of a statement that starts with `TREE_WITH`.
pub fn run_part_scope_sql(comptime alias: []const u8) []const u8 {
    return std.fmt.comptimePrint(RUN_PART_SCOPE_FMT, .{ alias, TREE });
}
/// What a read of the caller's session tree prints after "scope: ".
pub const SCOPE_TREE_TEXT = "your session tree";
const RUN_SCOPE = "(id IN (" ++ TREE ++ ") OR session IN (" ++ TREE ++ "))";
const PLAN_SCOPE = "SELECT id FROM planner.plan AS p WHERE p.session IN (" ++ TREE ++ ") " ++
    "OR EXISTS (SELECT 1 FROM tree WHERE substr(tree.id,1,3)='yw_' AND " ++
    "substr(p.session,-(length(tree.id)+17))='/runs/'||tree.id||'/session.db') " ++
    "UNION SELECT CAST(plan AS INTEGER) FROM main.run WHERE " ++ RUN_SCOPE ++
    " UNION SELECT plan FROM planner.step WHERE who IN (" ++ TREE ++ ") " ++
    "UNION SELECT plan FROM planner.entry WHERE author IN (" ++ TREE ++ ") " ++
    "UNION SELECT plan FROM planner.decision WHERE author IN (" ++ TREE ++ ")";

fn scope(from: From, alias: []const u8, arena: Allocator) Allocator.Error!?[]const u8 {
    return switch (from) {
        .runs => try arena.print("({s}.id IN ({s}) OR {s}.session IN ({s}))", .{
            alias, TREE, alias, TREE,
        }),
        .events, .checks, .created => try arena.print(
            "{s}.run IN ({s})",
            .{ alias, TREE },
        ),
        .reports => try arena.print(RUN_PART_SCOPE_FMT, .{ alias, TREE }),
        // Scheduler request and reply rows use mail for transport, not for messages.
        .mail => try arena.print(
            "({0s}.sender IN ({1s}) OR {0s}.recipient IN ({1s}))" ++
                " AND {0s}.sender <> '" ++ SCHEDULER_ENDPOINT ++ "'" ++
                " AND {0s}.recipient <> '" ++ SCHEDULER_ENDPOINT ++ "'",
            .{ alias, TREE },
        ),
        .plans => try arena.print("{s}.id IN ({s})", .{ alias, PLAN_SCOPE }),
        .steps, .criteria, .entries, .decisions, .plan_runs, .plan_sessions => try arena.print(
            "{s}.plan IN ({s})",
            .{ alias, PLAN_SCOPE },
        ),
        .kv => try arena.print("(instr({s}.key,'yw_')=0 OR EXISTS (SELECT 1 FROM tree " ++
            "WHERE substr(tree.id,1,3)='yw_' AND instr({s}.key,tree.id)>0))", .{ alias, alias }),
        .messages,
        .session_settings,
        .settings,
        .lessons,
        .projects,
        .sessions,
        .branches,
        .reviews,
        .backlog,
        .commitments,
        .commitment_parts,
        .strategies,
        => null,
        .requests => try arena.print(
            "{s}.kind IN ('request', 'said', 'constraint')",
            .{alias},
        ),
    };
}

// The two directions retain one row per role, not one row per run or session.
const OWNER_RUN = "substr(p.session,instr(p.session,'/runs/')+6," ++
    "length(p.session)-instr(p.session,'/runs/')-16)";
const PLAN_RUNS = "SELECT x.plan,x.step,x.run,x.role,min(x.at) AS at," ++
    "(SELECT r.state FROM main.run r WHERE r.id=x.run) AS state FROM (" ++
    "SELECT CAST(r.plan AS INTEGER) AS plan,r.step,r.id AS run,'subagent' AS role," ++
    "r.created AS at FROM main.run r WHERE CAST(r.plan AS INTEGER)>0 " ++
    "UNION ALL SELECT s.plan,s.n,s.who,'assignee',s.updated " ++
    "FROM planner.step s WHERE substr(s.who,1,3)='yw_' " ++
    "UNION ALL SELECT e.plan,e.n,e.author,CASE e.kind WHEN 0 THEN 'tasker' " ++
    "WHEN 1 THEN 'reporter' WHEN 2 THEN 'reviewer' ELSE 'fixer' END,e.created " ++
    "FROM planner.entry e WHERE substr(e.author,1,3)='yw_' " ++
    "UNION ALL SELECT d.plan,d.n,d.author,'decider',d.created " ++
    "FROM planner.decision d WHERE substr(d.author,1,3)='yw_' " ++
    "UNION ALL SELECT p.id,0," ++ OWNER_RUN ++ ",'owner',p.created FROM planner.plan p " ++
    "WHERE instr(p.session,'/runs/yw_')>0 AND substr(p.session,-11)='/session.db'" ++
    ") x GROUP BY x.plan,x.step,x.run,x.role";
const SCOPED_PLAN_RUNS = "SELECT x.plan,x.step,x.run,x.role," ++
    "CASE WHEN EXISTS (SELECT 1 FROM main.run WHERE id=x.run AND " ++ RUN_SCOPE ++
    ") THEN x.at END AS at,x.state FROM (" ++ PLAN_RUNS ++ ") x";
const PLAN_SESSIONS = "SELECT y.plan,y.session,y.role,min(y.at) AS at FROM (" ++
    "SELECT p.id AS plan,p.session,'owner' AS role,p.created AS at FROM planner.plan p " ++
    "WHERE p.session<>'' AND substr(p.session,-11)<>'/session.db' " ++
    "UNION ALL SELECT pr.plan,r.session,'worked',pr.at FROM (" ++ PLAN_RUNS ++ ") pr " ++
    "JOIN main.run r ON r.id=pr.run WHERE r.session<>''" ++
    ") y GROUP BY y.plan,y.session,y.role";

fn database_name(database: Database) []const u8 {
    return switch (database) {
        .project => "main",
        .planner => "planner",
        .session => "conversation",
        .temp => "temp",
    };
}

const Reference = struct {
    owner: From,
    column: Column,
    alias: []const u8,

    fn expression(ref: Reference, arena: Allocator, raw: bool) WriteError![]const u8 {
        const column = ref.column;
        const base = try arena.print("{s}.\"{s}\"", .{
            ref.alias, column.column orelse @tagName(column.name),
        });
        const is_run_actor = ref.owner == .runs and
            (column.name == .agent or column.name == .role);
        const value = if (is_run_actor) blk: {
            const safe = try arena.print(
                "CASE WHEN json_valid({s}) THEN {s} END",
                .{ base, base },
            );
            break :blk try arena.print(
                "CASE WHEN json_extract({s}, '$.agent') IN ('reviewer', 'consultant') " ++
                    "THEN json_extract({s}, '$.agent') " ++
                    "WHEN COALESCE(json_extract({s}, '$.role'), 'subagent') " ++
                    "IN ('unknown', 'subagent') " ++
                    "AND json_extract({s}, '$.agent') IS NOT NULL THEN " ++
                    "json_extract({s}, '$.agent') " ++
                    "ELSE COALESCE(json_extract({s}, '$.role'), 'subagent') END",
                .{ safe, safe, safe, safe, safe, safe },
            );
        } else if (ref.owner == .lessons and column.name == .text)
            try arena.print(
                "(COALESCE({s}.\"topic\", '') || ' ' || COALESCE({s}.\"title\", '') || ' ' || " ++
                    "COALESCE({s}.\"symptom\", '') || ' ' || " ++
                    "COALESCE({s}.\"cause\", '') || ' ' || " ++
                    "COALESCE({s}.\"fix\", '') || ' ' || COALESCE({s}.\"body\", '') || ' ' || " ++
                    "COALESCE({s}.\"paths\", ''))",
                .{
                    ref.alias, ref.alias, ref.alias, ref.alias,
                    ref.alias, ref.alias, ref.alias,
                },
            )
        else if (column.not_null)
            try arena.print("({s} IS NOT NULL)", .{base})
        else if (column.path) |path|
            // A row whose JSON is malformed reads as null, not as a failure of the whole read.
            try arena.print(
                "json_extract(CASE WHEN json_valid({s}) THEN {s} END, '{s}')",
                .{ base, base, path },
            )
        else if (column.cast_integer)
            try arena.print("CAST({s} AS INTEGER)", .{base})
        else
            base;
        if (raw) return value;
        const coded = column.coded orelse return value;
        if (coded.is_text()) return value;
        var out: Writer.Allocating = .init(arena);
        try out.writer.print("CASE {s}", .{value});
        for (coded.names(), 0..) |name, index| {
            try out.writer.print(" WHEN {d} THEN '{s}'", .{ index, name });
        }
        try out.writer.print(" ELSE {s} END", .{value});
        return out.written();
    }
};

const AggSpec = struct {
    alias: []const u8,
    func: AggFunc,
    expr_sql: []const u8,
};

const Builder = struct {
    arena: Allocator,
    from: From,
    used: std.EnumSet(Field) = .{},
    args: Bindings = .empty,
    problem: []const u8 = "",
    /// The message of the SQLite error that ended the read; "" for none.
    sql_error: []const u8 = "",
    caller: Caller,
    step: i64 = 0,
    scope_text: []const u8 = "",
    cross_read: bool = false,
    cross_head: []const u8 = "",
    source: ?peer.Source = null,
    project_unlocked: bool = false,
    backlog_project: []const u8 = "",
    render_opts: RenderOptions = .{},
    partial_mode: bool = false,
    issues: std.ArrayList(Issue) = .empty,
    aggs: std.ArrayList(AggSpec) = .empty,
    offset: u32 = 0,

    fn invalid(builder: *Builder, message: []const u8) BuildError {
        builder.problem = message;
        return error.InvalidQuery;
    }

    fn fields(builder: *Builder, from: From) Writer.Error![]const u8 {
        var out: Writer.Allocating = .init(builder.arena);
        for (entities.get(from).fields, 0..) |column, index| {
            if (index != 0) try out.writer.writeAll(", ");
            try out.writer.writeAll(@tagName(column.name));
        }
        return out.written();
    }

    fn relations(builder: *Builder, from: From) Writer.Error![]const u8 {
        var out: Writer.Allocating = .init(builder.arena);
        for (entities.get(from).relations, 0..) |relation, index| {
            if (index != 0) try out.writer.writeAll(", ");
            try out.writer.print("{t}.<field of {t}>", .{ relation.name, relation.target });
        }
        return if (out.written().len == 0) "none" else out.written();
    }

    fn resolve(builder: *Builder, name: []const u8) BuildError!Reference {
        const from = builder.from;
        const entity = entities.get(from);
        const arena = builder.arena;
        if (std.mem.cutScalar(u8, name, '.')) |parts| {
            const relation_name = std.meta.stringToEnum(Field, parts[0]);
            for (entity.relations) |relation| {
                if (relation.name != relation_name) continue;
                const column = find_column(relation.target, parts[1]) orelse
                    return builder.invalid(try arena.print(
                        "query: unknown field {s} in {t} ({t}.{t} -> {t}); fields: {s}",
                        .{
                            parts[1],
                            relation.target,
                            from,
                            relation.name,
                            relation.target,
                            try builder.fields(relation.target),
                        },
                    ));
                builder.used.insert(relation.name);
                return .{
                    .owner = relation.target,
                    .column = column,
                    .alias = try arena.print("r_{t}", .{relation.name}),
                };
            }
            return builder.invalid(try arena.print(
                "query: unknown relation {s} in {t}; relations: {s}",
                .{ parts[0], from, try builder.relations(from) },
            ));
        }
        if (find_column(from, name)) |column| {
            return .{ .owner = from, .column = column, .alias = "t" };
        }
        const suffix = if (entity.relations.len == 0) "" else try arena.print(
            "; relations: {s}",
            .{try builder.relations(from)},
        );
        const MessagesScopeField = enum { run, session };
        const of_hint = if (from == .messages and
            std.meta.stringToEnum(MessagesScopeField, name) != null)
            "; use of=\"<session_or_run_id>\" to read another session or run"
        else
            "";
        return builder.invalid(try arena.print(
            "query: unknown field {s} in {t}; fields: {s}{s}{s}",
            .{ name, from, try builder.fields(from), suffix, of_hint },
        ));
    }

    fn bind(builder: *Builder, value: Value) Allocator.Error!void {
        try builder.args.append(builder.arena, value);
    }

    fn where_value(builder: *Builder, ref: Reference, value: Value, is_like: bool) BuildError!void {
        const column = ref.column;
        if (!is_like) if (column.coded) |coded| {
            if (value == .string) for (coded.names(), 0..) |name, index| {
                if (std.mem.eql(u8, name, value.string)) {
                    return builder.bind(if (coded.is_text())
                        .{ .string = name }
                    else
                        .{ .integer = @intCast(index) });
                }
            };
            const names = try builder.arena.alloc([]const u8, coded.names().len);
            for (names, coded.names()) |*destination, source| destination.* = source;
            return builder.invalid(try builder.arena.print(
                "query: {t}.{t} is one of {s}; got {s}",
                .{
                    ref.owner,
                    column.name,
                    try std.mem.join(builder.arena, ", ", names),
                    try describe_value(builder.arena, value),
                },
            ));
        };
        switch (column.kind) {
            .text => if (value == .string) return builder.bind(value),
            .integer => {
                if (value == .integer) return builder.bind(value);
                if (value == .float and value.float >= -0x1p63 and value.float < 0x1p63) {
                    const number: i64 = @intFromFloat(value.float);
                    if (value.float == @as(f64, @floatFromInt(number))) {
                        return builder.bind(.{ .integer = number });
                    }
                }
            },
            .real => if (value == .integer or value == .float) return builder.bind(value),
            .boolean => if (value == .bool) return builder.bind(value),
        }
        return builder.invalid(try builder.arena.print("query: {t}.{t} takes {s}; got {s}", .{
            ref.owner,                                column.name, kind_text(column.kind),
            try describe_value(builder.arena, value),
        }));
    }
};

const FieldAlias = enum {
    created_at,
    updated_at,
    state,
    title,
    text,
    is_error,
};

fn alias_field(from: From, name: []const u8) ?Field {
    const alias = std.meta.stringToEnum(FieldAlias, name) orelse return null;
    return switch (from) {
        .runs => switch (alias) {
            .created_at => .created,
            else => null,
        },
        .messages => switch (alias) {
            .is_error => .@"error",
            else => null,
        },
        .lessons => switch (alias) {
            .created_at => .created,
            .updated_at => .updated,
            else => null,
        },
        .commitments => switch (alias) {
            .state => .state_tag,
            .title => .text,
            else => null,
        },
        .entries => switch (alias) {
            .text => .body,
            else => null,
        },
        .steps => switch (alias) {
            .updated_at => .updated,
            else => null,
        },
        else => null,
    };
}

fn find_column(from: From, name: []const u8) ?Column {
    const entity = entities.get(from);
    if (std.meta.stringToEnum(Field, name)) |field| {
        if (entity.column(field)) |column| return column;
    }
    const mapped = alias_field(from, name) orelse return null;
    return entity.column(mapped);
}

fn kind_text(kind: Kind) []const u8 {
    return switch (kind) {
        .text => "text",
        .integer => "an integer",
        .real => "a number",
        .boolean => "a boolean",
    };
}

fn describe_value(arena: Allocator, value: Value) Allocator.Error![]const u8 {
    return switch (value) {
        .null => "nil",
        .bool => |v| if (v) "true" else "false",
        .integer => |v| try arena.print("the integer {d}", .{v}),
        .float => |v| try arena.print("the number {d}", .{v}),
        .number_string => |v| try arena.print("the number {s}", .{v}),
        .string => |v| try arena.print("text {s}", .{try quote_alloc(arena, v)}),
        .array => "a list",
        .object => "a table",
    };
}

pub fn escape_like(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    for (raw) |ch| {
        if (ch == '\\' or ch == '%' or ch == '_') {
            out.writer.writeByte('\\') catch return error.OutOfMemory;
        }
        out.writer.writeByte(ch) catch return error.OutOfMemory;
    }
    return out.written();
}

pub fn suggest_closest(
    arena: Allocator,
    guess: []const u8,
    candidates: []const []const u8,
) Allocator.Error![]const u8 {
    const wanted = try std.ascii.allocLowerString(arena, guess);
    const limit = @max(2, wanted.len / 3);
    var best: []const u8 = "";
    var best_distance = limit + 1;
    for (candidates) |name| {
        const lower = try std.ascii.allocLowerString(arena, name);
        if (std.mem.eql(u8, lower, wanted)) return "";
        var distance = hint_module.edit_distance(wanted, lower);
        const long = lower.len >= 3 and wanted.len >= 3;
        const prefix = std.mem.startsWith(u8, wanted, lower) or
            std.mem.startsWith(u8, lower, wanted);
        if (long and prefix) distance = @min(distance, limit);
        if (distance < best_distance) {
            best = name;
            best_distance = distance;
        }
    }
    return best;
}

/// The field names of the entity `from_name`; null when it is not an entity.
pub fn field_names_of(arena: Allocator, from_name: []const u8) Allocator.Error!?[]const []const u8 {
    const from = std.meta.stringToEnum(From, from_name) orelse return null;
    const entity = entities.get(from);
    const names = try arena.alloc([]const u8, entity.fields.len);
    for (entity.fields, 0..) |col, idx| names[idx] = @tagName(col.name);
    return names;
}

/// True when `from_name` is a known Ymir query entity that declares `field_name` in its schema.
pub fn entity_has_field(from_name: []const u8, field_name: []const u8) bool {
    const from = std.meta.stringToEnum(From, from_name) orelse return false;
    const field = std.meta.stringToEnum(Field, field_name) orelse return false;
    for (entities.get(from).fields) |col| {
        if (col.name == field) return true;
    }
    return false;
}
fn entity_field_names(builder: *Builder) Allocator.Error![]const []const u8 {
    const entity = entities.get(builder.from);
    const names = try builder.arena.alloc([]const u8, entity.fields.len);
    for (entity.fields, 0..) |col, idx| names[idx] = @tagName(col.name);
    return names;
}

const LogicalKey = enum { any, not };

fn where_clauses(builder: *Builder, out: *Writer, obj: std.json.ObjectMap) BuildError!void {
    for (try sorted_keys(builder, obj)) |name| {
        const val = obj.get(name).?;
        if (std.meta.stringToEnum(LogicalKey, name)) |logical| {
            switch (logical) {
                .any => {
                    if (val != .array or val.array.items.len == 0 or val.array.items.len > IN_MAX) {
                        return builder.invalid("query: any takes a non-empty list of where tables");
                    }
                    try out.writeAll(" AND (");
                    for (val.array.items, 0..) |branch, idx| {
                        if (branch != .object) {
                            return builder.invalid(
                                "query: each item in top-level any must be a table",
                            );
                        }
                        if (idx != 0) try out.writeAll(" OR ");
                        try out.writeAll("(1");
                        try where_clauses(builder, out, branch.object);
                        try out.writeByte(')');
                    }
                    try out.writeByte(')');
                },
                .not => {
                    if (val != .object) {
                        return builder.invalid("query: top-level not takes a where table");
                    }
                    try out.writeAll(" AND NOT (1");
                    try where_clauses(builder, out, val.object);
                    try out.writeByte(')');
                },
            }
            continue;
        }
        try condition(builder, out, name, val);
    }
}

fn condition(builder: *Builder, out: *Writer, name: []const u8, input: Value) BuildError!void {
    const ref = try builder.resolve(name);
    const arena = builder.arena;
    const raw = try ref.expression(arena, true);
    try field_condition(builder, out, ref, name, raw, input);
}

fn field_condition(
    builder: *Builder,
    out: *Writer,
    ref: Reference,
    name: []const u8,
    raw: []const u8,
    input: Value,
) BuildError!void {
    const arena = builder.arena;
    if (input != .object) {
        const value = try caller_value(builder, ref, name, input);
        switch (value) {
            .null => return builder.invalid(try arena.print(
                "query: where {s}: use {{null=true}} for no value",
                .{name},
            )),
            .array => return operator(builder, out, ref, name, raw, .in, value),
            else => {},
        }
        try builder.where_value(ref, value, false);
        return out.print(" AND {s} = ?", .{raw});
    }
    if (input.object.count() == 0) return builder.invalid(try arena.print(
        "query: where {s}: an empty table; give a value or one of " ++ OPERATORS,
        .{name},
    ));
    for (try sorted_keys(builder, input.object)) |key| {
        const op = parse_operator(key) orelse return builder.invalid(
            try arena.print("query: unknown operator {s} on {t}.{t}; operators: " ++
                OPERATORS ++ " (or a value for equality)", .{ key, ref.owner, ref.column.name }),
        );
        try operator(builder, out, ref, name, raw, op, input.object.get(key).?);
    }
}

fn operator(
    builder: *Builder,
    out: *Writer,
    ref: Reference,
    name: []const u8,
    raw: []const u8,
    op: Operator,
    value: Value,
) BuildError!void {
    const arena = builder.arena;
    const column = ref.column;
    switch (op) {
        // {eq=v} is the plain value v: the same rules (a list is `in`, no null).
        .eq => {
            if (value == .object) return builder.invalid(try arena.print(
                "query: where {s}: eq takes a value, as {{eq=\"value\"}}",
                .{name},
            ));
            return field_condition(builder, out, ref, name, raw, value);
        },
        .ne => {
            const v = try caller_value(builder, ref, name, value);
            try builder.where_value(ref, v, false);
            try out.print(" AND {s} <> ?", .{raw});
        },
        .gt, .lt, .ge, .le => {
            if (column.kind == .boolean or column.coded != null) return builder.invalid(
                try arena.print(
                    "query: {t}.{t} does not compare with {t}; use a value or in",
                    .{ ref.owner, column.name, op },
                ),
            );
            try builder.where_value(ref, value, false);
            const sign = switch (op) {
                .gt => ">",
                .lt => "<",
                .ge => ">=",
                .le => "<=",
                else => unreachable,
            };
            try out.print(" AND {s} {s} ?", .{ raw, sign });
        },
        .between => {
            if (column.kind == .boolean or column.coded != null) return builder.invalid(
                try arena.print(
                    "query: {t}.{t} does not compare with between; use a value or in",
                    .{ ref.owner, column.name },
                ),
            );
            if (value != .array or value.array.items.len != 2) {
                return builder.invalid("query: between takes a 2-element list [low, high]");
            }
            try builder.where_value(ref, value.array.items[0], false);
            try builder.where_value(ref, value.array.items[1], false);
            try out.print(" AND ({s} >= ? AND {s} <= ?)", .{ raw, raw });
        },
        .like, .not_like => {
            if (column.kind != .text) return builder.invalid(try arena.print(
                "query: {t} is for text; {t}.{t} is {s}",
                .{ op, ref.owner, column.name, kind_text(column.kind) },
            ));
            try builder.where_value(ref, value, true);
            const expr = try ref.expression(arena, false);
            if (op == .like) {
                try out.print(" AND {s} LIKE ?", .{expr});
            } else {
                try out.print(" AND ({s} IS NULL OR {s} NOT LIKE ?)", .{ expr, expr });
            }
        },
        .contains, .not_contains => {
            if (column.kind != .text) return builder.invalid(try arena.print(
                "query: {t} is for text; {t}.{t} is {s}",
                .{ op, ref.owner, column.name, kind_text(column.kind) },
            ));
            if (value != .string) {
                return builder.invalid(try arena.print("query: {t} takes a string", .{op}));
            }
            try builder.bind(value);
            const expr = try ref.expression(arena, false);
            if (op == .contains) {
                try out.print(" AND instr({s}, ?) > 0", .{expr});
            } else {
                try out.print(" AND ({s} IS NULL OR instr({s}, ?) = 0)", .{ expr, expr });
            }
        },
        .icontains, .not_icontains => {
            if (column.kind != .text) return builder.invalid(try arena.print(
                "query: {t} is for text; {t}.{t} is {s}",
                .{ op, ref.owner, column.name, kind_text(column.kind) },
            ));
            if (value != .string) {
                return builder.invalid(try arena.print("query: {t} takes a string", .{op}));
            }
            const lower = try std.ascii.allocLowerString(arena, value.string);
            const escaped = try escape_like(arena, lower);
            const pattern = try arena.print("%{s}%", .{escaped});
            try builder.bind(.{ .string = pattern });
            const expr = try ref.expression(arena, false);
            if (op == .icontains) {
                try out.print(" AND lower({s}) LIKE ? ESCAPE '\\'", .{expr});
            } else {
                try out.print(
                    " AND ({s} IS NULL OR lower({s}) NOT LIKE ? ESCAPE '\\')",
                    .{ expr, expr },
                );
            }
        },
        .prefix, .not_prefix => {
            if (column.kind != .text) return builder.invalid(try arena.print(
                "query: {t} is for text; {t}.{t} is {s}",
                .{ op, ref.owner, column.name, kind_text(column.kind) },
            ));
            if (value != .string) {
                return builder.invalid(try arena.print("query: {t} takes a string", .{op}));
            }
            const expr = try ref.expression(arena, false);
            if (value.string.len == 0) {
                try out.print(
                    " AND {s} IS {s}NULL",
                    .{ expr, if (op == .prefix) "NOT " else "" },
                );
            } else {
                try builder.bind(value);
                if (op == .prefix) {
                    try out.print(" AND instr({s}, ?) = 1", .{expr});
                } else {
                    try out.print(" AND ({s} IS NULL OR instr({s}, ?) <> 1)", .{ expr, expr });
                }
            }
        },
        .suffix, .not_suffix => {
            if (column.kind != .text) return builder.invalid(try arena.print(
                "query: {t} is for text; {t}.{t} is {s}",
                .{ op, ref.owner, column.name, kind_text(column.kind) },
            ));
            if (value != .string) {
                return builder.invalid(try arena.print("query: {t} takes a string", .{op}));
            }
            const expr = try ref.expression(arena, false);
            if (value.string.len == 0) {
                try out.print(
                    " AND {s} IS {s}NULL",
                    .{ expr, if (op == .suffix) "NOT " else "" },
                );
            } else {
                try builder.bind(value);
                try builder.bind(value);
                try builder.bind(value);
                if (op == .suffix) {
                    try out.print(
                        " AND (length({s}) >= length(?) AND " ++
                            "substr({s}, length({s}) - length(?) + 1) = ?)",
                        .{ expr, expr, expr },
                    );
                } else {
                    try out.print(
                        " AND ({s} IS NULL OR length({s}) < length(?) OR " ++
                            "substr({s}, length({s}) - length(?) + 1) <> ?)",
                        .{ expr, expr, expr, expr },
                    );
                }
            }
        },
        .in, .not_in => {
            if (value != .array or value.array.items.len == 0 or value.array.items.len > IN_MAX) {
                return builder.invalid(if (op == .in)
                    "query: in takes a list of 1 to 100 values, as {[\"in\"]={...}}"
                else
                    "query: not_in takes a list of 1 to 100 values");
            }
            try out.print(" AND {s} {s}IN (", .{ raw, if (op == .not_in) "NOT " else "" });
            for (value.array.items, 0..) |item, index| {
                const v = try caller_value(builder, ref, name, item);
                try builder.where_value(ref, v, false);
                try out.writeAll(if (index == 0) "?" else ", ?");
            }
            try out.writeByte(')');
        },
        .null => {
            if (value != .bool) return builder.invalid(
                "query: null takes true (no value) or false (a value)",
            );
            try out.print(" AND {s} IS {s}NULL", .{ raw, if (value.bool) "" else "NOT " });
        },
        .any => {
            if (value != .array or value.array.items.len == 0 or value.array.items.len > IN_MAX) {
                return builder.invalid("query: any takes a list of 1 to 100 conditions");
            }
            try out.writeAll(" AND (");
            for (value.array.items, 0..) |branch, idx| {
                if (idx != 0) try out.writeAll(" OR ");
                try out.writeAll("(1");
                try field_condition(builder, out, ref, name, raw, branch);
                try out.writeByte(')');
            }
            try out.writeByte(')');
        },
        .not => {
            try out.writeAll(" AND NOT (1");
            try field_condition(builder, out, ref, name, raw, value);
            try out.writeByte(')');
        },
    }
}

fn caller_value(
    builder: *Builder,
    ref: Reference,
    name: []const u8,
    value: Value,
) BuildError!Value {
    if (value != .string or std.mem.findScalar(u8, name, '.') != null) return value;
    const word = std.meta.stringToEnum(enum { me, mine }, value.string) orelse return value;
    return switch (word) {
        .me => if (ref.column.kind != .text) value else .{ .string = if (builder.from == .mail or
            subagent_caller(builder.caller))
            builder.caller.id
        else
            caller_session(builder.caller) },
        .mine => switch (ref.column.name) {
            .plan => if (builder.caller.plan != 0)
                .{ .integer = builder.caller.plan }
            else
                builder.invalid("query: plan=\"mine\": you work on no plan"),
            .n, .step => if (builder.step != 0)
                .{ .integer = builder.step }
            else
                builder.invalid(try builder.arena.print(
                    "query: {t}=\"mine\": you work on no step",
                    .{ref.column.name},
                )),
            else => value,
        },
    };
}

fn sorted_keys(builder: *Builder, object: std.json.ObjectMap) BuildError![][]const u8 {
    if (object.count() > FIELDS_MAX) return builder.invalid("query: too many fields");
    const keys = try builder.arena.dupe([]const u8, object.keys());
    std.mem.sort([]const u8, keys, {}, less_than);
    return keys;
}

fn less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

const NameList = struct {
    names: [FIELDS_MAX][]const u8 = undefined,
    len: u32 = 0,

    const FieldKind = enum { group, select, order };

    fn parse(list: *NameList, builder: *Builder, value: Value, kind: FieldKind) BuildError!void {
        const what = @tagName(kind);
        switch (value) {
            .string => |name| {
                list.names[0] = name;
                list.len = 1;
            },
            .array => |items| {
                if (items.items.len == 0) return builder.invalid(
                    try builder.arena.print("query: {s} is empty", .{what}),
                );
                if (items.items.len > FIELDS_MAX) return builder.invalid("query: too many fields");
                for (items.items, 0..) |item, index| {
                    if (item != .string) return builder.invalid(try builder.arena.print(
                        "query: {s} is a list of field names",
                        .{what},
                    ));
                    list.names[index] = item.string;
                }
                list.len = @intCast(items.items.len);
            },
            else => return builder.invalid(switch (kind) {
                .order => "query: order is a field name or a list of them; " ++
                    "use order=\"-id\" or order={\"-id\"}",
                .group, .select => try builder.arena.print(
                    "query: {s} is a field name or a list of them",
                    .{what},
                ),
            }),
        }
    }
};

fn has_field(where: std.json.ObjectMap, field: Field) bool {
    for (where.keys()) |key| {
        const head = if (std.mem.cutScalar(u8, key, '.')) |parts| parts[0] else key;
        if (std.meta.stringToEnum(Field, head) == field) return true;
    }
    return false;
}

fn defaults(builder: *Builder, out: *Writer, where: std.json.ObjectMap) BuildError!void {
    if (builder.project_unlocked) return;
    const caller = builder.caller;
    const arena = builder.arena;
    switch (builder.from) {
        .steps, .criteria, .entries, .decisions, .plan_runs, .plan_sessions => {
            if (caller.plan == 0 or has_field(where, .plan)) return;
            if (builder.from == .plan_runs and has_field(where, .run)) return;
            if (builder.from == .plan_sessions and has_field(where, .session)) return;
            try out.writeAll(" AND t.plan = ?");
            try builder.bind(.{ .integer = caller.plan });
            const has_step = builder.from == .criteria or builder.from == .entries;
            if (subagent_caller(caller) and has_step and
                builder.step != 0 and
                !has_field(where, .n))
            {
                try out.writeAll(" AND t.n = ?");
                try builder.bind(.{ .integer = builder.step });
                builder.scope_text = try arena.print("{s}; plan {d} step {d} (yours)", .{
                    builder.scope_text, caller.plan, builder.step,
                });
            } else builder.scope_text = try arena.print("{s}; plan {d} (yours)", .{
                builder.scope_text, caller.plan,
            });
        },
        .mail => {
            if (has_field(where, .sender) or has_field(where, .recipient)) return;
            try out.writeAll(" AND (t.sender = ? OR t.recipient = ?)");
            try builder.bind(.{ .string = caller.id });
            try builder.bind(.{ .string = caller.id });
            builder.scope_text = try arena.print("{s}; to or from {s} (yours)", .{
                builder.scope_text, caller.id,
            });
        },
        .events => {
            if (!subagent_caller(caller) or has_field(where, .run)) return;
            try out.writeAll(" AND t.run = ?");
            try builder.bind(.{ .string = caller.id });
            builder.scope_text = try arena.print("{s}; run {s} (yours)", .{
                builder.scope_text, caller.id,
            });
        },
        .backlog, .requests => {
            if (builder.backlog_project.len > 0) {
                try out.writeAll(" AND t.project = ?");
                try builder.bind(.{ .string = builder.backlog_project });
            }
        },
        .runs,
        .plans,
        .messages,
        .session_settings,
        .lessons,
        .settings,
        .kv,
        .reports,
        .checks,
        .projects,
        .sessions,
        .branches,
        .reviews,
        .created,
        .commitments,
        .commitment_parts,
        .strategies,
        => {},
    }
}

fn valid_alias(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}

fn derive_agg_alias(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    const s = std.mem.trim(u8, raw, " \t");
    if (std.mem.findScalar(u8, s, '(')) |open| {
        if (s.len > 0 and s[s.len - 1] == ')') {
            const fname = std.mem.trim(u8, s[0..open], " \t");
            const col = std.mem.trim(u8, s[open + 1 .. s.len - 1], " \t");
            if (col.len == 0 or std.mem.eql(u8, col, "*")) {
                return if (fname.len > 0) fname else "count";
            }
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, fname);
            try out.append(arena, '_');
            for (col) |ch| {
                try out.append(arena, if (std.ascii.isAlphanumeric(ch) or ch == '_') ch else '_');
            }
            return out.items;
        }
    }
    return if (s.len > 0) s else "count";
}

fn parse_agg_spec(
    builder: *Builder,
    alias: []const u8,
    spec: Value,
) BuildError!AggSpec {
    const arena = builder.arena;
    if (!valid_alias(alias)) {
        return builder.invalid(try arena.print(
            "query: invalid agg alias '{s}' (use letters, digits, _)",
            .{alias},
        ));
    }
    var func: AggFunc = undefined;
    var target: []const u8 = "";
    switch (spec) {
        .string => |s| {
            if (std.meta.stringToEnum(AggFunc, s)) |f| {
                if (f != .count) {
                    return builder.invalid(try arena.print(
                        "query: agg '{s}': {t} needs a column, as {{{t}=\"col\"}}",
                        .{ alias, f, f },
                    ));
                }
                func = .count;
                target = "*";
            } else if (std.mem.findScalar(u8, s, '(')) |open| {
                if (s[s.len - 1] != ')') {
                    return builder.invalid(try arena.print("query: invalid agg spec '{s}'", .{s}));
                }
                const fname = std.mem.trim(u8, s[0..open], " ");
                func = std.meta.stringToEnum(AggFunc, fname) orelse {
                    return builder.invalid(try arena.print(
                        "query: unknown agg function '{s}'; use count, sum, avg, min, max",
                        .{fname},
                    ));
                };
                target = std.mem.trim(u8, s[open + 1 .. s.len - 1], " ");
            } else if (std.meta.stringToEnum(AggFunc, alias)) |f| {
                // Shorthand object form: `{count = "*"}` or `{sum = "col"}`.
                const trimmed = std.mem.trim(u8, s, " \t");
                if (f != .count and (trimmed.len == 0 or std.mem.eql(u8, trimmed, "*"))) {
                    return builder.invalid(try arena.print(
                        "query: agg '{s}': {t} needs a column, as {{{t}=\"col\"}}",
                        .{ alias, f, f },
                    ));
                }
                func = f;
                target = if (trimmed.len == 0) "*" else trimmed;
            } else {
                return builder.invalid(try arena.print(
                    "query: invalid agg spec '{s}'; use count or {{sum=\"col\"}}",
                    .{s},
                ));
            }
        },
        .bool => |b| {
            if (std.meta.stringToEnum(AggFunc, alias) == .count and b) {
                func = .count;
                target = "*";
            } else {
                return builder.invalid("query: agg value must be a function table or string");
            }
        },
        .object => |obj| {
            if (obj.count() != 1) {
                return builder.invalid(try arena.print(
                    "query: agg '{s}' takes one function key (count, sum, avg, min, max)",
                    .{alias},
                ));
            }
            var it = obj.iterator();
            const entry = it.next().?;
            func = std.meta.stringToEnum(AggFunc, entry.key_ptr.*) orelse {
                return builder.invalid(try arena.print(
                    "query: unknown agg function '{s}'; use count, sum, avg, min, max",
                    .{entry.key_ptr.*},
                ));
            };
            switch (entry.value_ptr.*) {
                .string => |col| target = col,
                .bool => |b| {
                    if (func == .count and b) {
                        target = "*";
                    } else {
                        return builder.invalid("query: agg target must be a column name");
                    }
                },
                else => return builder.invalid("query: agg target must be a column name"),
            }
        },
        else => return builder.invalid("query: agg value must be a function table or string"),
    }
    if (func != .count and (target.len == 0 or std.mem.eql(u8, target, "*"))) {
        return builder.invalid(try arena.print(
            "query: agg '{s}': {t} needs a column, as {{{t}=\"col\"}}",
            .{ alias, func, func },
        ));
    }
    const func_sql = switch (func) {
        .count, .count_distinct => "COUNT",
        .sum => "SUM",
        .avg => "AVG",
        .min => "MIN",
        .max => "MAX",
    };
    const expr_sql = if (func == .count and (target.len == 0 or std.mem.eql(u8, target, "*")))
        "COUNT(*)"
    else blk: {
        const ref = try builder.resolve(target);
        const col_expr = try ref.expression(arena, true);
        break :blk if (func == .count_distinct)
            try arena.print("COUNT(DISTINCT {s})", .{col_expr})
        else
            try arena.print("{s}({s})", .{ func_sql, col_expr });
    };
    return .{ .alias = alias, .func = func, .expr_sql = expr_sql };
}

fn find_agg(builder: *const Builder, name: []const u8) ?AggSpec {
    for (builder.aggs.items) |item| {
        if (std.mem.eql(u8, item.alias, name)) return item;
    }
    return null;
}

fn having_condition(
    builder: *Builder,
    out: *Writer,
    expr_sql: []const u8,
    input: Value,
) BuildError!void {
    const arena = builder.arena;
    if (input != .object) {
        switch (input) {
            .integer, .float => {
                try builder.bind(input);
                return out.print(" AND {s} = ?", .{expr_sql});
            },
            else => return builder.invalid("query: having compares numeric aggregate values"),
        }
    }
    if (input.object.count() == 0) {
        return builder.invalid("query: having operator table cannot be empty");
    }
    for (try sorted_keys(builder, input.object)) |key| {
        const op = parse_operator(key) orelse {
            return builder.invalid(try arena.print(
                "query: unknown having operator '{s}'",
                .{key},
            ));
        };
        const val = input.object.get(key).?;
        switch (op) {
            .eq, .ne, .gt, .lt, .ge, .le => {
                if (val != .integer and val != .float) {
                    return builder.invalid("query: having comparison takes a number");
                }
                const sign = switch (op) {
                    .eq => "=",
                    .ne => "<>",
                    .gt => ">",
                    .lt => "<",
                    .ge => ">=",
                    .le => "<=",
                    else => unreachable,
                };
                try builder.bind(val);
                try out.print(" AND {s} {s} ?", .{ expr_sql, sign });
            },
            .between => {
                if (val != .array or val.array.items.len != 2) {
                    return builder.invalid("query: having between takes [low, high]");
                }
                for (val.array.items) |item| {
                    if (item != .integer and item != .float) {
                        return builder.invalid("query: having between values must be numbers");
                    }
                    try builder.bind(item);
                }
                try out.print(" AND ({s} >= ? AND {s} <= ?)", .{ expr_sql, expr_sql });
            },
            .null => {
                if (val != .bool) return builder.invalid("query: having null takes true or false");
                try out.print(" AND {s} IS {s}NULL", .{ expr_sql, if (val.bool) "" else "NOT " });
            },
            else => return builder.invalid(try arena.print(
                "query: having does not support operator {t}",
                .{op},
            )),
        }
    }
}

fn projections(builder: *Builder, out: *Writer, list: []const []const u8) BuildError!usize {
    var emitted: usize = 0;
    for (list) |name| {
        const ref = builder.resolve(name) catch |err| {
            if (err == error.InvalidQuery and builder.partial_mode) {
                const candidates = try entity_field_names(builder);
                const dym = try suggest_closest(builder.arena, name, candidates);
                try builder.issues.append(builder.arena, .{
                    .kind = .unknown_column,
                    .field = name,
                    .message = builder.problem,
                    .did_you_mean = dym,
                });
                builder.problem = "";
                continue;
            }
            return err;
        };
        // resolve permits only enum names and one dot, so this alias needs no escaping.
        try out.print("{s}{s} AS \"{s}\"", .{
            if (emitted == 0) "" else ", ", try ref.expression(builder.arena, false), name,
        });
        emitted += 1;
    }
    return emitted;
}

fn build(builder: *Builder, args: Args, limit: u32) BuildError![]const u8 {
    const arena = builder.arena;
    const entity = entities.get(builder.from);
    var group: NameList = .{};
    if (args.group) |value| try group.parse(builder, value, .group);
    const count = if (args.count) |value| switch (value) {
        .bool => value.bool,
        else => return builder.invalid("query: count is true or false"),
    } else false;
    if (args.agg) |agg_val| {
        switch (agg_val) {
            .string => |s| {
                const alias = try derive_agg_alias(arena, s);
                const spec = try parse_agg_spec(builder, alias, agg_val);
                try builder.aggs.append(arena, spec);
            },
            .array => |arr| {
                if (arr.items.len == 0) {
                    return builder.invalid(
                        "query: agg is a non-empty table, string, or list of aggregates",
                    );
                }
                for (arr.items) |item| {
                    if (item != .string) {
                        return builder.invalid(
                            "query: agg list entries must be strings like \"count(*)\"",
                        );
                    }
                    const alias = try derive_agg_alias(arena, item.string);
                    const spec = try parse_agg_spec(builder, alias, item);
                    try builder.aggs.append(arena, spec);
                }
            },
            .object => {
                if (agg_val.object.count() == 0) {
                    return builder.invalid(
                        "query: agg is a non-empty table of alias = {func = col}",
                    );
                }
                for (try sorted_keys(builder, agg_val.object)) |alias| {
                    const spec = try parse_agg_spec(builder, alias, agg_val.object.get(alias).?);
                    try builder.aggs.append(arena, spec);
                }
            },
            else => return builder.invalid(
                "query: agg is a non-empty table of alias = {func = col}",
            ),
        }
    }
    const has_agg = builder.aggs.items.len > 0;
    const aggregate = count or group.len != 0 or has_agg;
    var selection: NameList = .{};
    if (aggregate) {
        if (args.select != null) return builder.invalid(
            "query: select does not go with count or group (group names the columns)",
        );
        selection = group;
    } else if (args.select) |value| {
        try selection.parse(builder, value, .select);
    } else {
        for (entity.shown, 0..) |field, index| selection.names[index] = @tagName(field);
        selection.len = @intCast(entity.shown.len);
    }
    var sql: Writer.Allocating = .init(arena);
    if (entity.database == .temp) {
        try sql.writer.writeAll("SELECT ");
    } else if (builder.project_unlocked) {
        try sql.writer.writeAll(
            "WITH tree(id) AS (SELECT id FROM temp.ymir_unlocked UNION " ++
                "SELECT id FROM main.run WHERE session IN " ++
                "(SELECT id FROM temp.ymir_unlocked)) SELECT ",
        );
    } else {
        try sql.writer.writeAll(TREE_WITH ++ "SELECT ");
        try builder.bind(.{ .string = builder.caller.id });
        try builder.bind(.{ .string = builder.caller.session });
    }
    var emitted = try projections(builder, &sql.writer, selection.names[0..selection.len]);
    if (!aggregate and emitted == 0) {
        // Fallback to default shown fields when partial mode skipped all requested select columns.
        var fallback: NameList = .{};
        for (entity.shown, 0..) |field, index| fallback.names[index] = @tagName(field);
        fallback.len = @intCast(entity.shown.len);
        emitted = try projections(builder, &sql.writer, fallback.names[0..fallback.len]);
    }
    if (has_agg) {
        for (builder.aggs.items) |spec| {
            try sql.writer.print("{s}{s} AS \"{s}\"", .{
                if (emitted == 0) "" else ", ", spec.expr_sql, spec.alias,
            });
            emitted += 1;
        }
        if (count and find_agg(builder, "count") == null) {
            try sql.writer.print("{s}count(*) AS \"count\"", .{
                if (emitted == 0) "" else ", ",
            });
            emitted += 1;
        }
    } else if (aggregate) {
        try sql.writer.print("{s}count(*) AS \"count\"", .{
            if (emitted == 0) "" else ", ",
        });
    }
    switch (builder.from) {
        .plan_runs => try sql.writer.writeAll(" FROM (" ++ SCOPED_PLAN_RUNS ++ ") AS t"),
        .plan_sessions => try sql.writer.writeAll(" FROM (" ++ PLAN_SESSIONS ++ ") AS t"),
        .runs,
        .events,
        .mail,
        .messages,
        .settings,
        .session_settings,
        .kv,
        .lessons,
        .plans,
        .steps,
        .criteria,
        .entries,
        .decisions,
        .reports,
        .checks,
        .projects,
        .sessions,
        .branches,
        .reviews,
        .created,
        .backlog,
        .requests,
        .commitments,
        .commitment_parts,
        .strategies,
        => try sql.writer.print(" FROM {s}.\"{s}\" AS t", .{
            database_name(entity.database), entity.table,
        }),
    }
    var tail: Writer.Allocating = .init(arena);
    const condition_text = if (builder.from == .kv and builder.cross_read)
        "t.key IN (SELECT key FROM temp.ymir_kv_ok)"
    else
        try scope(builder.from, "t", arena);
    try tail.writer.print(" WHERE {s}", .{condition_text orelse "1"});
    if (builder.cross_read and (builder.from == .session_settings or builder.from == .settings)) {
        try tail.writer.writeAll(" AND lower(t.\"key\") NOT IN ('env', 'secrets')");
    }
    if (builder.scope_text.len == 0) builder.scope_text = if (condition_text == null)
        "project-wide"
    else
        SCOPE_TREE_TEXT;
    const where = if (args.where) |value| switch (value) {
        .object => value.object,
        else => return builder.invalid("query: where is a table of field = value or " ++
            "operators, as where={state=\"done\", created={gt=0}}"),
    } else std.json.ObjectMap.empty;
    try where_clauses(builder, &tail.writer, where);
    if (!builder.cross_read) try defaults(builder, &tail.writer, where);
    if (group.len != 0) {
        try tail.writer.writeAll(" GROUP BY ");
        for (group.names[0..group.len], 0..) |name, index| {
            try tail.writer.print("{s}\"{s}\"", .{ if (index == 0) "" else ", ", name });
        }
    }
    if (args.having) |having_val| {
        if (!aggregate) {
            return builder.invalid("query: having requires group, count, or agg");
        }
        if (having_val != .object or having_val.object.count() == 0) {
            return builder.invalid("query: having is a table of aggregate alias = condition");
        }
        try tail.writer.writeAll(" HAVING 1");
        for (try sorted_keys(builder, having_val.object)) |alias| {
            const expr_sql = if (find_agg(builder, alias)) |spec|
                spec.expr_sql
            else if (std.mem.eql(u8, alias, "count"))
                "count(*)"
            else
                return builder.invalid(try arena.print(
                    "query: having references unknown aggregate '{s}'",
                    .{alias},
                ));
            try having_condition(builder, &tail.writer, expr_sql, having_val.object.get(alias).?);
        }
    }
    try ordering(builder, &tail.writer, args.order, &group, aggregate);
    for (entity.relations) |relation| {
        if (!builder.used.contains(relation.name)) continue;
        const target = entities.get(relation.target);
        const local: Reference = .{
            .owner = builder.from,
            .column = entity.column(relation.name).?,
            .alias = "t",
        };
        const alias = try arena.print("r_{t}", .{relation.name});
        try sql.writer.print(" LEFT JOIN {s}.\"{s}\" AS {s} ON {s}.id = {s}", .{
            database_name(target.database),    target.table, alias, alias,
            try local.expression(arena, true),
        });
        if (try scope(relation.target, alias, arena)) |guard| {
            try sql.writer.print(" AND {s}", .{guard});
        }
    }
    try sql.writer.writeAll(tail.written());
    try sql.writer.writeAll(" LIMIT ?");
    try builder.bind(.{ .integer = limit + 1 });
    if (builder.offset > 0) {
        try sql.writer.writeAll(" OFFSET ?");
        try builder.bind(.{ .integer = builder.offset });
    }
    return sql.written();
}

fn ordering(
    builder: *Builder,
    out: *Writer,
    order: ?Value,
    group: *const NameList,
    aggregate: bool,
) BuildError!void {
    var names: NameList = .{};
    if (order) |value| {
        try names.parse(builder, value, .order);
    } else if (aggregate) {
        if (group.len == 0) return;
        if (builder.aggs.items.len > 0 and find_agg(builder, "count") == null) {
            names.names[0] = try builder.arena.print("-{s}", .{builder.aggs.items[0].alias});
            names.len = 1;
        } else {
            names.names[0] = "-count";
            names.len = 1;
        }
    } else {
        if (builder.from == .requests or builder.from == .backlog) {
            try out.writeAll(
                " ORDER BY CASE t.state WHEN 'open' THEN 0 WHEN 'queued' THEN 1 " ++
                    "WHEN 'in_lane' THEN 2 WHEN 'approved' THEN 3 WHEN 'blocked' THEN 4 " ++
                    "WHEN 'done' THEN 5 WHEN 'dropped' THEN 6 ELSE 7 END, t.rank DESC, t.id ASC",
            );
            return;
        }
        const default = entities.get(builder.from).order;
        names.names[0] = try builder.arena.print("{s}{t}", .{
            if (default.descending) "-" else "", default.field,
        });
        names.len = 1;
    }
    var emitted: usize = 0;
    var order_buf: Writer.Allocating = .init(builder.arena);
    for (names.names[0..names.len]) |name| {
        const descending = std.mem.startsWith(u8, name, "-");
        const field = name[@intFromBool(descending)..];
        const expr = if (aggregate and find_agg(builder, field) != null)
            try builder.arena.print("\"{s}\"", .{field})
        else if (aggregate and std.mem.eql(u8, field, "count"))
            "\"count\""
        else expr: {
            if (aggregate) {
                const groups = group.names[0..group.len];
                for (groups) |item| {
                    if (std.mem.eql(u8, field, item)) break;
                } else return builder.invalid(try builder.arena.print(
                    "query: order with group is by count or a group field ({s})",
                    .{try std.mem.join(builder.arena, ", ", groups)},
                ));
            }
            const ref = builder.resolve(field) catch |err| {
                if (err == error.InvalidQuery and builder.partial_mode) {
                    const candidates = try entity_field_names(builder);
                    const dym = try suggest_closest(builder.arena, field, candidates);
                    try builder.issues.append(builder.arena, .{
                        .kind = .unknown_column,
                        .field = field,
                        .message = builder.problem,
                        .did_you_mean = dym,
                    });
                    builder.problem = "";
                    continue;
                }
                return err;
            };
            break :expr try ref.expression(builder.arena, false);
        };
        try order_buf.writer.print("{s}{s}{s}", .{
            if (emitted == 0) "" else ", ", expr, if (descending) " DESC" else "",
        });
        emitted += 1;
    }
    if (emitted > 0) {
        try out.writeAll(" ORDER BY ");
        try out.writeAll(order_buf.written());
    }
}

pub fn attach(db: sqlite.Db, sql: []const u8, path: []const u8) sqlite.Error!void {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, path);
    _ = try statement.step();
}

pub fn bind(statement: sqlite.Statement, arguments: []const Value) sqlite.Error!void {
    for (arguments, 1..) |value, index| {
        const slot: u32 = @intCast(index);
        switch (value) {
            .integer => |v| try statement.bind_int(slot, v),
            .string => |v| try statement.bind_text(slot, v),
            .float => |v| try statement.bind_float(slot, v),
            .bool => |v| try statement.bind_int(slot, @intFromBool(v)),
            .null, .array, .object, .number_string => return error.Mismatch,
        }
    }
}

/// The trusted caller's address (?1) names a main or an oracle's source, or a subagent.
pub fn tree_root_sql(comptime database: []const u8) []const u8 {
    return "CASE WHEN substr(?1,1,4)='sup:' THEN substr(?1,5) ELSE " ++
        "coalesce(nullif((SELECT session FROM " ++ database ++
        ".run WHERE id=?1),''),?1) END";
}

fn tree_id_actor(place: Place, actor: []const u8) sqlite.Error!bool {
    if (actor.len == 0) return false;
    if (std.mem.eql(u8, actor, place.caller.session)) return true;
    if (std.mem.eql(u8, actor, place.caller.id)) return true;
    const bare = if (std.mem.startsWith(u8, actor, "sup:")) actor["sup:".len..] else actor;
    if (bare.len != 0 and std.mem.eql(u8, bare, place.caller.session)) return true;
    var statement = try place.project.prepare("WITH root(id) AS (SELECT " ++
        (comptime tree_root_sql("main")) ++ ") SELECT 1 WHERE ?2 IN root OR " ++
        "EXISTS (SELECT 1 FROM main.run WHERE id=?2 AND session IN root)");
    defer statement.finalize();
    try statement.bind_text(1, place.caller.id);
    try statement.bind_text(2, bare);
    return statement.step();
}

pub fn tree_id(place: Place, id: []const u8) sqlite.Error!bool {
    return tree_id_actor(place, id);
}

/// Project rows have a common orchestrator. A subagent's conversation grant follows parent
/// links instead: sharing the orchestrator does not make two subagents parent and child.
pub fn conversation_id(place: Place, id: []const u8) sqlite.Error!bool {
    // An oracle acts for its source address; its role does not confer a wider tree.
    if (std.mem.startsWith(u8, place.caller.id, "sup:")) return tree_id(place, id);
    if (std.mem.eql(u8, id, place.caller.id) or std.mem.eql(u8, id, place.caller.session)) {
        return true;
    }
    var row = try place.project.prepare(
        \\WITH RECURSIVE chain(parent,depth) AS (
        \\ SELECT parent,1 FROM main.run WHERE id=?1
        \\ UNION ALL SELECT r.parent,c.depth+1 FROM main.run r JOIN chain c ON r.id=c.parent
        \\ WHERE c.depth<?3
        \\) SELECT 1 FROM chain WHERE parent=?2 LIMIT 1
    );
    defer row.finalize();
    try row.bind_text(1, id);
    try row.bind_text(2, place.caller.id);
    try row.bind_int(3, @import("actor.zig").DEPTH_MAX);
    return row.step();
}

/// The path and run tree authorize an id, not the file contents. Require the writer's
/// owner row in the same database snapshot that supplies the conversation.
pub fn session_owner(db: sqlite.Db, comptime schema: []const u8, id: []const u8) sqlite.Error!bool {
    var meta = try db.prepare("SELECT type FROM pragma_table_list " ++
        "WHERE schema='" ++ schema ++ "' AND name='meta' COLLATE NOCASE");
    defer meta.finalize();
    if (!try meta.step()) return false;
    if (!std.mem.eql(u8, meta.column_text(0), "table")) return false;
    var owner = try db.prepare("SELECT 1 FROM " ++ schema ++ ".meta WHERE k=0 AND id=?1");
    defer owner.finalize();
    try owner.bind_text(1, id);
    return owner.step();
}

pub fn valid_id(id: []const u8) bool {
    if (id.len < 3 or id.len > 128) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return std.mem.startsWith(u8, id, "s_") or std.mem.startsWith(u8, id, "yw_");
}

pub fn session_path(place: Place, arena: Allocator, id: []const u8) Allocator.Error![]const u8 {
    if (id.len == 0 or std.mem.eql(u8, id, place.caller.id)) return place.session;
    const folder = std.fs.path.dirname(place.project.filename()) orelse return "";
    const kind = if (std.mem.startsWith(u8, id, "yw_")) "runs" else "sessions";
    return std.fs.path.join(arena, &.{ folder, kind, id, "session.db" });
}

/// Resolves a session or run id to its owning session id; empty when a run has no owner row.
fn session_of_actor(place: Place, arena: Allocator, actor: []const u8) ReadError![]const u8 {
    const bare = if (std.mem.startsWith(u8, actor, "sup:")) actor["sup:".len..] else actor;
    if (std.mem.startsWith(u8, bare, "s_")) return arena.dupe(u8, bare);
    var statement = try place.project.prepare(
        "SELECT session FROM main.run WHERE id=?1 LIMIT 1",
    );
    defer statement.finalize();
    try statement.bind_text(1, bare);
    if (!try statement.step()) return "";
    const raw = statement.column_text(0);
    if (raw.len == 0) return "";
    const trimmed = if (std.mem.startsWith(u8, raw, "sup:")) raw["sup:".len..] else raw;
    return arena.dupe(u8, trimmed);
}

pub fn session_of_id(place: Place, arena: Allocator, id: []const u8) ReadError![]const u8 {
    return session_of_actor(place, arena, id);
}

/// The project root of `place`: explicit `root`, or derived from `<root>/.ymir/local/project.db`,
/// else `caller.cwd`.
pub fn peer_root(place: Place) []const u8 {
    if (place.root.len != 0) return place.root;
    const project_file = place.project.filename();
    if (std.fs.path.dirname(project_file)) |local_dir| {
        if (std.ascii.eqlIgnoreCase(std.fs.path.basename(local_dir), "local")) {
            if (std.fs.path.dirname(local_dir)) |ymir_dir| {
                if (std.ascii.eqlIgnoreCase(std.fs.path.basename(ymir_dir), ".ymir")) {
                    if (std.fs.path.dirname(ymir_dir)) |root| {
                        if (root.len != 0) return root;
                    }
                }
            }
        }
    }
    return place.caller.cwd;
}

pub const PeerAccess = union(enum) {
    own,
    cross: struct { session: []const u8, root: []const u8 },
    locked: peer.LockedBy,
};

pub const PeerError = ReadError || std.Io.Cancelable;

/// True when the caller is a `/btw` side session (`b_...`) and `target_session` matches its
/// `meta.parent` in the caller's `session.db`.
fn is_btw_parent(place: Place, arena: Allocator, target_session: []const u8) bool {
    if (!std.mem.startsWith(u8, place.caller.session, "b_")) return false;
    const raw_path = if (place.session.len > 0)
        place.session
    else
        session_path(place, arena, place.caller.session) catch return false;
    if (raw_path.len == 0) return false;
    const path_z = arena.dupeSentinel(u8, raw_path, 0) catch return false;
    var db = sqlite.Db.open(path_z, .read_only) catch return false;
    defer db.close();
    var stmt = db.prepare("SELECT parent FROM meta WHERE k = 0") catch return false;
    defer stmt.finalize();
    if (!(stmt.step() catch return false)) return false;
    return std.mem.eql(u8, stmt.column_text(0), target_session);
}

/// Shared read admission for another session or run id. Calls `policy/peer.peer_access`.
pub fn check_peer_read(
    place: Place,
    arena: Allocator,
    target_id: []const u8,
    own_tree: bool,
) PeerError!PeerAccess {
    if (own_tree) return .own;
    const target_session = try session_of_id(place, arena, target_id);
    if (target_session.len > 0 and is_btw_parent(place, arena, target_session)) return .own;
    const io = place.io orelse return .{ .locked = .session };
    const root = peer_root(place);
    const local = std.fs.path.dirname(place.project.filename()) orelse "";
    if (target_session.len == 0) {
        // Owning session is unknown: check project/global locks, then fail closed.
        const project_decision = try peer.peer_access(
            io,
            arena,
            .{
                .id = place.caller.id,
                .session = place.caller.session,
                .root = root,
                .same_tree = false,
            },
            .{
                .root = root,
                .session = "",
                .local = local,
                .global = place.global_settings,
            },
            .read,
        );
        return switch (project_decision) {
            .locked => |layer| .{ .locked = layer },
            .allow, .ask => .{ .locked = .session },
        };
    }
    const decision = try peer.peer_access(
        io,
        arena,
        .{
            .id = place.caller.id,
            .session = place.caller.session,
            .root = root,
            .same_tree = false,
        },
        .{
            .root = root,
            .session = target_session,
            .local = local,
            .global = place.global_settings,
        },
        .read,
    );
    return switch (decision) {
        .allow => .{ .cross = .{ .session = target_session, .root = root } },
        .locked => |layer| .{ .locked = layer },
        .ask => .{ .locked = .session },
    };
}

fn open_checked(io: ?std.Io, arena: Allocator, raw_path: []const u8) ReadError!sqlite.Db {
    const path = try arena.dupeSentinel(u8, raw_path, 0);
    const active_io = io orelse {
        var db = try sqlite.Db.open(path, .read_only);
        errdefer db.close();
        try db.busy_timeout(2_000);
        return db;
    };
    const before = std.Io.Dir.cwd().statFile(
        active_io,
        raw_path,
        .{ .follow_symlinks = false },
    ) catch return error.Sqlite;
    if (before.kind != .file or before.nlink != 1) return error.Sqlite;
    var db = try sqlite.Db.open_read_only_no_follow(path);
    errdefer db.close();
    const after = std.Io.Dir.cwd().statFile(
        active_io,
        raw_path,
        .{ .follow_symlinks = false },
    ) catch return error.Sqlite;
    if (after.kind != .file or after.nlink != 1 or
        after.inode != before.inode or !std.meta.eql(after.ctime, before.ctime))
    {
        return error.Sqlite;
    }
    try db.exec("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY");
    try db.busy_timeout(2_000);
    return db;
}

fn read(
    place: Place,
    builder: *Builder,
    args: Args,
    sql: []const u8,
    limit: u32,
    unlocked_sessions: []const []const u8,
) ReadError!Result {
    const arena = builder.arena;
    var db = try open_checked(
        if (builder.cross_read) place.io else null,
        arena,
        place.project.filename(),
    );
    defer db.close();
    const planner_path = place.planner.filename();
    if (planner_path.len > 0) {
        try attach(db, "ATTACH DATABASE ? AS planner", planner_path);
    }
    if (builder.project_unlocked) {
        try populate_unlocked(db, arena, unlocked_sessions);
    }
    var in_txn = false;
    if (entities.get(builder.from).database == .session) {
        const id = if (args.of) |value| value.string else "";
        const session = try session_path(place, arena, id);
        if (session.len == 0) return .{ .failed = true, .text = NO_SESSION };
        try attach(db, "ATTACH DATABASE ? AS conversation", session);
        if (id.len != 0) {
            try db.exec("BEGIN");
            in_txn = true;
            if (!try session_owner(db, "conversation", id)) return owner_refusal(arena, id);
        }
    }
    if (builder.cross_read and !in_txn) {
        try db.exec("BEGIN");
    }
    if (builder.from == .kv and builder.cross_read) {
        if (builder.project_unlocked) {
            try populate_kv_ok(
                db,
                arena,
                "main",
                "SELECT id FROM temp.ymir_unlocked UNION " ++
                    "SELECT id FROM main.run WHERE session IN " ++
                    "(SELECT id FROM temp.ymir_unlocked)",
                &.{},
            );
        } else {
            try populate_kv_ok(
                db,
                arena,
                "main",
                "WITH root(id) AS (SELECT " ++ (comptime tree_root_sql("main")) ++
                    ") SELECT id FROM root UNION SELECT 'sup:'||id FROM root " ++
                    "UNION SELECT id FROM main.run WHERE session IN root " ++
                    "UNION SELECT ?1 UNION SELECT ?2",
                &.{ builder.caller.id, builder.caller.session },
            );
        }
    }
    var statement = db.prepare(sql) catch |err| {
        if (builder.from == .messages and err == error.Sqlite and
            std.mem.eql(u8, db.error_message(), "no such table: conversation.agent_message"))
        {
            try db.exec("CREATE TEMP TABLE empty_messages (n, at, data)");
            const empty = try std.mem.replaceOwned(
                u8,
                arena,
                sql,
                "conversation.\"agent_message\"",
                "temp.empty_messages",
            );
            return read_sql(db, builder, empty, limit);
        }
        const empty_definition = switch (builder.from) {
            .lessons => "id,topic,title,symptom,cause,fix,body,paths," ++
                "created,updated,verified_commit",
            .branches => "run,branch,tip,ahead,disposition,by,at,bundle," ++
                "verdict,verdict_run,verdict_text,reason",
            .reviews => "id,lane,reviewer,verdict,text,at",
            .created => "run,kind,path,created_at,removed_at",
            .commitments => "id,text,kind,source_tag,source_text,source_id,state_tag," ++
                "run,branch,\"commit\",gate,test,reason,by_user,created,updated",
            .commitment_parts => "commitment,kind,state_tag,run,branch,\"commit\"," ++
                "gate,test,reason,by_user,created,updated",
            .reports, .checks => "run,at,data",
            .runs,
            .events,
            .mail,
            .messages,
            .settings,
            .session_settings,
            .kv,
            .plans,
            .steps,
            .criteria,
            .entries,
            .decisions,
            .plan_runs,
            .plan_sessions,
            .projects,
            .sessions,
            .backlog,
            .requests,
            .strategies,
            => "",
        };
        const table = entities.get(builder.from).table;
        if (empty_definition.len != 0 and err == error.Sqlite and
            std.mem.eql(
                u8,
                db.error_message(),
                try arena.print("no such table: main.{s}", .{table}),
            ))
        {
            try db.exec(try arena.printSentinel(
                "CREATE TEMP TABLE empty_entity ({s})",
                .{empty_definition},
                0,
            ));
            const source = try arena.print("main.\"{s}\"", .{table});
            const empty = try std.mem.replaceOwned(u8, arena, sql, source, "temp.empty_entity");
            return read_sql(db, builder, empty, limit);
        }
        note_sql_error(builder, db, err);
        return err;
    };
    defer statement.finalize();
    bind(statement, builder.args.items) catch |err| {
        note_sql_error(builder, db, err);
        return err;
    };
    var opts = builder.render_opts;
    if (builder.issues.items.len > 0) {
        opts.partial = true;
        opts.issues = builder.issues.items;
    }
    return render_formatted(
        arena,
        statement,
        limit,
        builder.scope_text,
        builder.cross_head,
        builder.from,
        builder.source,
        opts,
    ) catch |err| {
        note_sql_error(builder, db, err);
        return err;
    };
}

/// Keeps the message of a SQLite error of `db` for the failure text of the read.
fn note_sql_error(builder: *Builder, db: sqlite.Db, err: ReadError) void {
    if (err != error.Sqlite) return;
    builder.sql_error = builder.arena.dupe(u8, db.error_message()) catch "";
}

fn read_sql(db: sqlite.Db, builder: *Builder, sql: []const u8, limit: u32) ReadError!Result {
    var statement = db.prepare(sql) catch |err| {
        note_sql_error(builder, db, err);
        return err;
    };
    defer statement.finalize();
    bind(statement, builder.args.items) catch |err| {
        note_sql_error(builder, db, err);
        return err;
    };
    var opts = builder.render_opts;
    if (builder.issues.items.len > 0) {
        opts.partial = true;
        opts.issues = builder.issues.items;
    }
    return render_formatted(
        builder.arena,
        statement,
        limit,
        builder.scope_text,
        builder.cross_head,
        builder.from,
        builder.source,
        opts,
    ) catch |err| {
        note_sql_error(builder, db, err);
        return err;
    };
}

fn run_projects(
    place: Place,
    builder: *Builder,
    args: Args,
    limit: u32,
) Allocator.Error!Result {
    const arena = builder.arena;
    const rows = if (place.peer_resolver) |resolver|
        try resolver.projects(arena)
    else blk: {
        const root = peer_root(place);
        const raw_id = if (place.project_id.len > 0)
            place.project_id
        else
            peer.project_name(root);
        const raw_name = peer.project_name(root);
        const one = try arena.alloc(peer.ProjectRow, 1);
        if (place.io) |io| {
            var known = peer.load_target_secrets(io, arena, .{
                .root = root,
                .global = place.global_settings,
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => @import("../agent/secret_mask.zig").Known{},
            };
            one[0] = .{
                .id = try peer.mask_text(arena, raw_id, &known),
                .root = try peer.mask_text(arena, root, &known),
                .name = try peer.mask_text(arena, raw_name, &known),
                .sessions = 0,
                .locked = false,
            };
        } else {
            one[0] = .{
                .id = raw_id,
                .root = root,
                .name = raw_name,
                .sessions = 0,
                .locked = false,
            };
        }
        break :blk one;
    };
    builder.scope_text = "projects on this machine";
    const sql = build(builder, args, limit) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = builder.problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return query_temp_projects(builder, rows, sql, limit) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        else => read_failure(arena, err),
    };
}

fn query_temp_projects(
    builder: *Builder,
    rows: []const peer.ProjectRow,
    sql: []const u8,
    limit: u32,
) ReadError!Result {
    var db = try sqlite.Db.open_workspace();
    defer db.close();
    try db.exec(
        "CREATE TEMP TABLE projects(" ++
            "id TEXT, root TEXT, name TEXT, sessions INTEGER, locked INTEGER)",
    );
    var ins = try db.prepare("INSERT INTO temp.projects VALUES (?1, ?2, ?3, ?4, ?5)");
    defer ins.finalize();
    for (rows) |row| {
        try ins.bind_text(1, row.id);
        try ins.bind_text(2, row.root);
        try ins.bind_text(3, row.name);
        try ins.bind_int(4, row.sessions);
        try ins.bind_int(5, @intFromBool(row.locked));
        _ = try ins.step();
        ins.reset();
    }
    return read_sql(db, builder, sql, limit);
}

fn run_sessions(
    place: Place,
    builder: *Builder,
    args: Args,
    project_hint: []const u8,
    limit: u32,
) Allocator.Error!Result {
    const arena = builder.arena;
    const rows = if (place.peer_resolver) |resolver| blk: {
        const res = try resolver.sessions(arena, project_hint);
        switch (res.status) {
            .ok => break :blk res.rows,
            .state_root => return peer.state_root_refusal(arena, "query", project_hint),
            .unregistered_project, .not_found, .ambiguous => {
                return peer.unregistered_project_refusal(arena, "query", project_hint);
            },
        }
    } else blk: {
        if (project_hint.len > 0) {
            return peer.unregistered_project_refusal(arena, "query", project_hint);
        }
        break :blk &[_]peer.SessionRow{};
    };
    builder.scope_text = if (project_hint.len > 0)
        try arena.print("sessions of project {s}", .{project_hint})
    else
        "sessions on this machine";
    const sql = build(builder, args, limit) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = builder.problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return query_temp_sessions(builder, rows, sql, limit) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        else => read_failure(arena, err),
    };
}

fn query_temp_sessions(
    builder: *Builder,
    rows: []const peer.SessionRow,
    sql: []const u8,
    limit: u32,
) ReadError!Result {
    var db = try sqlite.Db.open_workspace();
    defer db.close();
    try db.exec(
        "CREATE TEMP TABLE sessions(" ++
            "id TEXT, title TEXT, project TEXT, status TEXT, " ++
            "created INTEGER, updated INTEGER, locked INTEGER)",
    );
    var ins = try db.prepare(
        "INSERT INTO temp.sessions VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
    );
    defer ins.finalize();
    for (rows) |row| {
        try ins.bind_text(1, row.id);
        if (row.title) |t| try ins.bind_text(2, t) else try ins.bind_null(2);
        try ins.bind_text(3, row.project);
        if (row.status) |s| try ins.bind_text(4, @tagName(s)) else try ins.bind_null(4);
        if (row.created) |c| try ins.bind_int(5, c) else try ins.bind_null(5);
        if (row.updated) |u| try ins.bind_int(6, u) else try ins.bind_null(6);
        try ins.bind_int(7, @intFromBool(row.locked));
        _ = try ins.step();
        ins.reset();
    }
    return read_sql(db, builder, sql, limit);
}

/// Minimum instances per `(kind, strategy)` arm before comparison (design section 7.3).
pub const STRATEGY_COMPARISON_MIN: u32 = 20;
/// Maximum `run_summary` rows scanned in one `query{from="strategies"}` call.
pub const STRATEGY_SUMMARY_ROWS_MAX: u32 = 100_000;
/// Maximum distinct `(kind, strategy)` arms aggregated in one `query{from="strategies"}` call.
pub const STRATEGY_ARMS_MAX: usize = 4_096;

const SummaryState = enum { done, passed, ready };
const SummaryPassResult = enum { pass, passed, ready };

fn is_summary_passed(state_text: []const u8, result_text: []const u8) bool {
    const state = std.meta.stringToEnum(SummaryState, state_text) orelse return false;
    return switch (state) {
        .passed, .ready => true,
        .done => result_text.len == 0 or
            std.meta.stringToEnum(SummaryPassResult, result_text) != null,
    };
}

const StrategyArmAccum = struct {
    kind: []const u8,
    strategy: []const u8,
    runs: u32 = 0,
    passed: u32 = 0,
    false_passes: u32 = 0,
    turns_sum: i128 = 0,
    wall_sum: i128 = 0,
    stall_sum: i128 = 0,
    tokens: i64 = 0,
    cost: f64 = 0,
    turns: std.ArrayList(i64) = .empty,
    wall_ms: std.ArrayList(i64) = .empty,
    stall_ms: std.ArrayList(i64) = .empty,
};

fn median_i64(values: []i64) f64 {
    if (values.len == 0) return 0;
    std.mem.sort(i64, values, {}, std.sort.asc(i64));
    const mid = values.len / 2;
    if (values.len % 2 == 1) {
        return @floatFromInt(values[mid]);
    }
    const lo: f64 = @floatFromInt(values[mid - 1]);
    const hi: f64 = @floatFromInt(values[mid]);
    return (lo + hi) / 2.0;
}

fn mean_i128(sum: i128, count: u32) f64 {
    if (count == 0) return 0;
    return @as(f64, @floatFromInt(sum)) / @as(f64, @floatFromInt(count));
}

fn populate_unlocked(
    db: sqlite.Db,
    arena: Allocator,
    unlocked_sessions: []const []const u8,
) ReadError!void {
    try db.exec("CREATE TEMP TABLE ymir_unlocked(id TEXT PRIMARY KEY)");
    var ins = try db.prepare("INSERT OR IGNORE INTO temp.ymir_unlocked VALUES (?1)");
    defer ins.finalize();
    for (unlocked_sessions) |sid| {
        try ins.bind_text(1, sid);
        _ = try ins.step();
        ins.reset();
        const sup = try arena.print("sup:{s}", .{sid});
        try ins.bind_text(1, sup);
        _ = try ins.step();
        ins.reset();
    }
}

fn query_temp_strategies(
    place: Place,
    builder: *Builder,
    sql: []const u8,
    limit: u32,
    unlocked_sessions: []const []const u8,
) ReadError!Result {
    const arena = builder.arena;
    var arms: std.ArrayList(StrategyArmAccum) = .empty;
    var by_key: std.hash_map.String(usize) = .empty;

    var src_db = try open_checked(
        if (builder.cross_read) place.io else null,
        arena,
        place.project.filename(),
    );
    defer src_db.close();
    if (builder.project_unlocked) {
        try populate_unlocked(src_db, arena, unlocked_sessions);
    }
    if (builder.cross_read) {
        try src_db.exec("BEGIN");
    }

    const scan_sql: [:0]const u8 = if (builder.project_unlocked)
        "WITH tree(id) AS (" ++
            "SELECT id FROM temp.ymir_unlocked UNION " ++
            "SELECT id FROM main.run WHERE session IN " ++
            "(SELECT id FROM temp.ymir_unlocked)" ++
            ") SELECT rs.kind, rs.strategy, rs.state, rs.result, rs.created_ms, " ++
            "rs.started_ms, rs.ended_ms, rs.input, rs.output, rs.cache_read, " ++
            "rs.cache_write, rs.cost, rs.turns, rs.stall_ms, rs.false_pass " ++
            "FROM main.run_summary rs " ++
            "WHERE rs.run IN (SELECT id FROM tree) " ++
            "OR (rs.parent_session <> '' AND rs.parent_session IN (SELECT id FROM tree)) " ++
            "ORDER BY rs.kind, rs.strategy"
    else
        "WITH root(id) AS (SELECT " ++ (comptime tree_root_sql("main")) ++ "), " ++
            "tree(id) AS (" ++
            "SELECT id FROM root UNION SELECT 'sup:'||id FROM root UNION " ++
            "SELECT id FROM main.run WHERE session IN root UNION " ++
            "SELECT ?1 UNION SELECT ?2" ++
            ") SELECT rs.kind, rs.strategy, rs.state, rs.result, rs.created_ms, " ++
            "rs.started_ms, rs.ended_ms, rs.input, rs.output, rs.cache_read, " ++
            "rs.cache_write, rs.cost, rs.turns, rs.stall_ms, rs.false_pass " ++
            "FROM main.run_summary rs " ++
            "WHERE rs.run IN (SELECT id FROM tree) " ++
            "OR (rs.parent_session <> '' AND rs.parent_session IN (SELECT id FROM tree)) " ++
            "ORDER BY rs.kind, rs.strategy";

    var scan = try src_db.prepare(scan_sql);
    defer scan.finalize();
    if (!builder.project_unlocked) {
        try scan.bind_text(1, builder.caller.id);
        try scan.bind_text(2, builder.caller.session);
    }

    var row_count: u32 = 0;
    while (try scan.step()) {
        if (row_count >= STRATEGY_SUMMARY_ROWS_MAX) return error.TooBig;
        row_count += 1;

        const row_kind = scan.column_text(0);
        const strategy_text = scan.column_text(1);
        const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ row_kind, strategy_text });
        const idx = if (by_key.get(key)) |existing| existing else blk: {
            if (arms.items.len >= STRATEGY_ARMS_MAX) return error.TooBig;
            const new_idx = arms.items.len;
            try arms.append(arena, .{
                .kind = try arena.dupe(u8, row_kind),
                .strategy = try arena.dupe(u8, strategy_text),
            });
            try by_key.put(arena, key, new_idx);
            break :blk new_idx;
        };
        const arm = &arms.items[idx];
        arm.runs += 1;
        if (is_summary_passed(scan.column_text(2), scan.column_text(3))) {
            arm.passed += 1;
        }
        if (scan.column_type(14) != .null and scan.column_int(14) != 0) {
            arm.false_passes += 1;
        }
        const created_ms = scan.column_int(4);
        const started_ms = scan.column_int(5);
        const ended_ms = scan.column_int(6);
        const start = if (started_ms > 0) started_ms else created_ms;
        const wall_ms: i64 = if (start > 0 and ended_ms > start) ended_ms - start else 0;

        const turns: i64 = @max(0, scan.column_int(12));
        const stall_ms: i64 = @max(0, scan.column_int(13));
        const tokens_row: i64 = @max(0, scan.column_int(7)) +|
            @max(0, scan.column_int(8)) +|
            @max(0, scan.column_int(9)) +|
            @max(0, scan.column_int(10));

        arm.turns_sum += turns;
        arm.wall_sum += wall_ms;
        arm.stall_sum += stall_ms;
        arm.tokens +|= tokens_row;
        arm.cost += scan.column_float(11);
        try arm.turns.append(arena, turns);
        try arm.wall_ms.append(arena, wall_ms);
        try arm.stall_ms.append(arena, stall_ms);
    }

    var db = try sqlite.Db.open_workspace();
    defer db.close();
    try db.exec(
        "CREATE TEMP TABLE strategies(" ++
            "kind TEXT, strategy TEXT, runs INTEGER, passed INTEGER, " ++
            "false_passes INTEGER, false_pass_rate REAL, " ++
            "median_turns REAL, mean_turns REAL, " ++
            "median_wall_ms REAL, mean_wall_ms REAL, " ++
            "median_stall_ms REAL, mean_stall_ms REAL, " ++
            "tokens INTEGER, cost REAL, ready_for_comparison INTEGER)",
    );
    var ins = try db.prepare(
        "INSERT INTO temp.strategies VALUES (" ++
            "?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15)",
    );
    defer ins.finalize();
    for (arms.items) |*arm| {
        const denom: f64 = if (arm.passed > 0)
            @floatFromInt(arm.passed)
        else if (arm.runs > 0)
            @floatFromInt(arm.runs)
        else
            1.0;
        const fp_rate: f64 = if (arm.false_passes == 0)
            0.0
        else
            @as(f64, @floatFromInt(arm.false_passes)) / denom;
        const ready = arm.runs >= STRATEGY_COMPARISON_MIN;

        try ins.bind_text(1, arm.kind);
        try ins.bind_text(2, arm.strategy);
        try ins.bind_int(3, arm.runs);
        try ins.bind_int(4, arm.passed);
        try ins.bind_int(5, arm.false_passes);
        try ins.bind_float(6, fp_rate);
        try ins.bind_float(7, median_i64(arm.turns.items));
        try ins.bind_float(8, mean_i128(arm.turns_sum, arm.runs));
        try ins.bind_float(9, median_i64(arm.wall_ms.items));
        try ins.bind_float(10, mean_i128(arm.wall_sum, arm.runs));
        try ins.bind_float(11, median_i64(arm.stall_ms.items));
        try ins.bind_float(12, mean_i128(arm.stall_sum, arm.runs));
        try ins.bind_int(13, arm.tokens);
        try ins.bind_float(14, arm.cost);
        try ins.bind_int(15, @intFromBool(ready));
        _ = try ins.step();
        ins.reset();
    }
    return read_sql(db, builder, sql, limit);
}

/// Parsed key kind at the `kv` db edge for cross-session and cross-project filtering.
/// Unknown key kinds are excluded on cross reads.
pub const KvKey = union(enum) {
    request: []const u8,
    read: []const u8,
    oracle_handler: []const u8,
    fwd: i64,
    route: i64,
    unknown,
};

pub fn parse_kv_key(key: []const u8) KvKey {
    if (std.mem.startsWith(u8, key, "request:")) {
        const rest = key["request:".len..];
        const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse return .unknown;
        if (tab == 0) return .unknown;
        return .{ .request = rest[0..tab] };
    }
    if (std.mem.startsWith(u8, key, "read:")) {
        const owner = key["read:".len..];
        if (owner.len == 0) return .unknown;
        return .{ .read = owner };
    }
    if (std.mem.startsWith(u8, key, "oracle_handler:")) {
        const owner = key["oracle_handler:".len..];
        if (owner.len == 0) return .unknown;
        return .{ .oracle_handler = owner };
    }
    if (std.mem.startsWith(u8, key, "fwd:")) {
        const id = std.fmt.parseInt(i64, key["fwd:".len..], 10) catch return .unknown;
        return .{ .fwd = id };
    }
    if (std.mem.startsWith(u8, key, "route:")) {
        const id = std.fmt.parseInt(i64, key["route:".len..], 10) catch return .unknown;
        return .{ .route = id };
    }
    return .unknown;
}

/// Populates `temp.ymir_kv_ok(key TEXT PRIMARY KEY)` with only those `kv` keys from
/// `source_schema` whose owning session/run is in the allowed `scope_query` set.
pub fn populate_kv_ok(
    db: sqlite.Db,
    arena: Allocator,
    source_schema: []const u8,
    scope_query: []const u8,
    scope_args: []const []const u8,
) ReadError!void {
    try db.exec(
        "CREATE TEMP TABLE IF NOT EXISTS ymir_kv_ok(key TEXT PRIMARY KEY); " ++
            "DELETE FROM temp.ymir_kv_ok",
    );
    var scope_ids: std.hash_map.String(void) = .empty;
    {
        var st = try db.prepare(scope_query);
        defer st.finalize();
        for (scope_args, 1..) |arg, idx| {
            try st.bind_text(@intCast(idx), arg);
        }
        while (try st.step()) {
            const id = st.column_text(0);
            if (id.len > 0) try scope_ids.put(arena, try arena.dupe(u8, id), {});
        }
    }
    const kv_sql = try arena.print("SELECT key FROM {s}.kv", .{source_schema});
    var kv_stmt = db.prepare(kv_sql) catch |err| switch (err) {
        error.Sqlite => return,
        else => return err,
    };
    defer kv_stmt.finalize();

    const mail_sql = try arena.print(
        "SELECT sender, recipient FROM {s}.mail WHERE id = ?1 LIMIT 1",
        .{source_schema},
    );
    var mail_stmt: ?sqlite.Statement = db.prepare(mail_sql) catch null;
    defer if (mail_stmt) |*ms| ms.finalize();

    var ins = try db.prepare("INSERT OR IGNORE INTO temp.ymir_kv_ok VALUES (?1)");
    defer ins.finalize();

    while (try kv_stmt.step()) {
        const key = kv_stmt.column_text(0);
        const allowed = switch (parse_kv_key(key)) {
            .request, .read, .oracle_handler => |owner| scope_ids.contains(owner),
            .fwd, .route => |mail_id| blk: {
                const ms = if (mail_stmt) |*s| s else break :blk false;
                ms.reset();
                try ms.bind_int(1, mail_id);
                if (!try ms.step()) break :blk false;
                const sender = ms.column_text(0);
                const recipient = ms.column_text(1);
                break :blk scope_ids.contains(sender) and scope_ids.contains(recipient);
            },
            .unknown => false,
        };
        if (allowed) {
            try ins.bind_text(1, key);
            _ = try ins.step();
            ins.reset();
        }
    }
}

pub const NO_SESSION = "db: this agent keeps no session.db (a jsonl session); " ++
    "give a session or run id, or a path";

fn locked_refusal(arena: Allocator, id: []const u8, layer: peer.LockedBy) Allocator.Error!Result {
    return .{ .failed = true, .text = try arena.print(
        "query: of={s} is locked by its {s} settings (cross_read); " ++
            "another session cannot read it",
        .{ id, layer.name() },
    ) };
}

fn owner_refusal(arena: Allocator, id: []const u8) Allocator.Error!Result {
    return .{ .failed = true, .text = try arena.print(
        "query: of={s} is not a readable session database",
        .{id},
    ) };
}

pub const ExtraOptions = struct {
    qid: []const u8 = "",
    initial_issues: []const Issue = &.{},
    partial_override: bool = false,
    rows_max: u32 = ROWS_MAX,
};

pub fn parse_render_options(
    arena: Allocator,
    args: Args,
    problem: *[]const u8,
) BuildError!RenderOptions {
    var opts: RenderOptions = .{};
    if (args.format) |fv| {
        if (fv != .string) {
            problem.* = "query: format is one of table, rows, map, values, grouped, summary";
            return error.InvalidQuery;
        }
        opts.format = std.meta.stringToEnum(Format, fv.string) orelse {
            const fmts = comptime @typeInfo(Format).@"enum".field_names;
            var cand: [fmts.len][]const u8 = undefined;
            for (fmts, 0..) |f, i| cand[i] = f;
            const dym = try suggest_closest(arena, fv.string, &cand);
            problem.* = if (dym.len > 0)
                try arena.print(
                    "query: unknown format '{s}'; did you mean '{s}'? " ++
                        "(table, rows, map, values, grouped, summary)",
                    .{ fv.string, dym },
                )
            else
                try arena.print(
                    "query: unknown format '{s}'; use table, rows, map, values, grouped, summary",
                    .{fv.string},
                );
            return error.InvalidQuery;
        };
    }
    if (args.by) |bv| {
        if (bv != .string or bv.string.len == 0) {
            problem.* = "query: by is a non-empty column name";
            return error.InvalidQuery;
        }
        opts.by = bv.string;
    }
    const want_full = if (args.full) |fv| switch (fv) {
        .bool => fv.bool,
        else => {
            problem.* = "query: full is true or false";
            return error.InvalidQuery;
        },
    } else false;
    if (want_full) opts.cell_bytes_max = FULL_CELL_BYTES_MAX;
    if (args.slice) |sv| {
        const cap_val: i64 = switch (sv) {
            .integer => |n| n,
            .object => |obj| blk: {
                const len_v = obj.get("len") orelse obj.get("limit") orelse {
                    problem.* = "query: slice is an integer (1..4000) or {len=N}";
                    return error.InvalidQuery;
                };
                if (len_v != .integer) {
                    problem.* = "query: slice.len must be an integer";
                    return error.InvalidQuery;
                }
                break :blk len_v.integer;
            },
            else => {
                problem.* = "query: slice is an integer (1..4000)";
                return error.InvalidQuery;
            },
        };
        if (cap_val < 1 or cap_val > CELL_BYTES_MAX) {
            problem.* = "query: slice must be between 1 and 4000 bytes";
            return error.InvalidQuery;
        }
        opts.cell_bytes_max = @intCast(cap_val);
    }
    if (args.offset) |ov| {
        if (ov != .integer or ov.integer < 0 or ov.integer > OFFSET_MAX) {
            problem.* = "query: offset is an integer from 0 to 1000000";
            return error.InvalidQuery;
        }
        opts.offset = @intCast(ov.integer);
    }
    if (args.partial) |pv| {
        if (pv != .bool) {
            problem.* = "query: partial is true or false";
            return error.InvalidQuery;
        }
        opts.partial = pv.bool;
    }
    return opts;
}

pub fn run(place: Place, arena: Allocator, args: Args) Allocator.Error!Result {
    return run_with_options(place, arena, args, .{});
}

pub fn run_with_options(
    place: Place,
    arena: Allocator,
    args: Args,
    extra: ExtraOptions,
) Allocator.Error!Result {
    const names = comptime blk: {
        var list: []const u8 = "";
        for (@typeInfo(From).@"enum".field_names, 0..) |name, index| {
            list = list ++ (if (index == 0) "" else ", ") ++ name;
        }
        break :blk list;
    };
    const source = args.from orelse Value.null;
    if (source != .string) return .{
        .failed = true,
        .text = "query: from names the entity; entities: " ++ names,
    };
    const name = source.string;
    const from = std.meta.stringToEnum(From, name) orelse return .{
        .failed = true,
        .text = try arena.print("query: unknown entity {s}; entities: " ++ names, .{name}),
    };
    const backlog_project = if (place.backlog_project.len > 0)
        place.backlog_project
    else
        peer_root(place);
    var problem: []const u8 = "";
    var render_opts = parse_render_options(arena, args, &problem) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    render_opts.qid = extra.qid;
    const partial_mode = render_opts.partial or extra.partial_override;
    render_opts.partial = extra.partial_override or extra.initial_issues.len > 0;
    var builder: Builder = .{
        .arena = arena,
        .from = from,
        .caller = place.caller,
        .backlog_project = if (from == .backlog or from == .requests) backlog_project else "",
        .render_opts = render_opts,
        .partial_mode = partial_mode,
        .offset = render_opts.offset,
    };
    for (extra.initial_issues) |iss| {
        try builder.issues.append(arena, iss);
    }
    const cap = args.limit orelse Value{ .integer = 20 };
    if (cap != .integer or cap.integer < 1) return .{
        .failed = true,
        .text = "query: limit is an integer from 1 to 200",
    };
    // A limit above the cap gets the cap: the rows stay bounded and `more` says that rows remain.
    const rows_cap: u32 = @max(extra.rows_max, ROWS_MAX);
    const limit: u32 = @intCast(@min(cap.integer, @as(i64, rows_cap)));
    const project_hint: []const u8 = if (args.project) |value| switch (value) {
        .string => value.string,
        else => return .{
            .failed = true,
            .text = "query: project is a project id or absolute root path",
        },
    } else "";

    if (from == .projects) {
        if (args.of != null or project_hint.len > 0) return .{
            .failed = true,
            .text = "query: from=\"projects\" does not take of= or project=",
        };
        return run_projects(place, &builder, args, limit);
    }
    if (from == .sessions) {
        if (args.of != null) return .{
            .failed = true,
            .text = "query: from=\"sessions\" takes project=, not of=",
        };
        return run_sessions(place, &builder, args, project_hint, limit);
    }
    var target_place = place;
    var opened_project: ?sqlite.Db = null;
    defer if (opened_project) |*d| d.close();
    var opened_planner: ?sqlite.Db = null;
    defer if (opened_planner) |*d| d.close();
    var mask_target: ?peer.Target = null;
    var unlocked_sessions: std.ArrayList([]const u8) = .empty;
    const caller_root = peer_root(place);

    if (args.of) |value| {
        if (value != .string or !valid_id(value.string)) return .{
            .failed = true,
            .text = "query: of is a session or run id (s_... or yw_...)",
        };
        const target_id = value.string;
        const is_session = entities.get(from).database == .session;
        const local_own = if (project_hint.len == 0)
            (if (is_session)
                conversation_id(place, target_id)
            else
                tree_id(place, target_id)) catch |err| return read_failure(arena, err)
        else
            false;

        if (local_own) {
            if (is_session) {
                builder.scope_text = try arena.print(
                    "session {s} (of your tree)",
                    .{target_id},
                );
            }
        } else if (project_hint.len > 0 or place.peer_resolver != null) {
            const resolver = place.peer_resolver orelse
                return peer.unregistered_project_refusal(arena, "query", project_hint);
            const resolved = try resolver.resolve(arena, target_id, project_hint);
            switch (resolved.status) {
                .state_root => return peer.state_root_refusal(arena, "query", project_hint),
                .unregistered_project => return peer.unregistered_project_refusal(
                    arena,
                    "query",
                    project_hint,
                ),
                .ambiguous => {
                    return peer.ambiguous_refusal(arena, "query", target_id, resolved.matches);
                },
                .not_found => {
                    if (project_hint.len > 0) {
                        return .{
                            .failed = true,
                            .text = try arena.print(
                                "query: no session or run {s} in project {s}",
                                .{ target_id, project_hint },
                            ),
                        };
                    }
                    // Fall back to local S1 check (may be locked or missing).
                    const access = check_peer_read(
                        place,
                        arena,
                        target_id,
                        false,
                    ) catch |err| switch (err) {
                        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                        error.Canceled => return .{
                            .failed = true,
                            .text = "query failed: Canceled",
                        },
                        else => |e| return read_failure(arena, e),
                    };
                    switch (access) {
                        .locked => |layer| return locked_refusal(arena, target_id, layer),
                        .own => {},
                        .cross => |info| {
                            builder.cross_read = true;
                            builder.cross_head = try peer.data_head(arena, info.session, info.root);
                            builder.scope_text = try arena.print(
                                "session {s}'s tree (another session, read-only)",
                                .{info.session},
                            );
                            builder.source = .{
                                .session = info.session,
                                .project = if (place.project_id.len > 0)
                                    place.project_id
                                else
                                    peer.project_name(info.root),
                            };
                            mask_target = .{
                                .root = info.root,
                                .session = info.session,
                                .global = place.global_settings,
                            };
                            target_place.caller = .{
                                .id = try arena.print("sup:{s}", .{info.session}),
                                .session = info.session,
                                .cwd = place.caller.cwd,
                                .role = .main,
                            };
                            builder.caller = target_place.caller;
                        },
                    }
                },
                .ok => {
                    const same_project = peer.roots_equal(caller_root, resolved.root);
                    const io = place.io orelse return locked_refusal(arena, target_id, .session);
                    const target_local = try std.fs.path.join(
                        arena,
                        &.{ resolved.root, ".ymir", "local" },
                    );
                    const target_info: peer.Target = .{
                        .root = resolved.root,
                        .session = resolved.session,
                        .local = target_local,
                        .global = place.global_settings,
                    };
                    const decision = peer.peer_access(
                        io,
                        arena,
                        .{
                            .id = place.caller.id,
                            .session = place.caller.session,
                            .root = caller_root,
                            .same_tree = false,
                        },
                        target_info,
                        .read,
                    ) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.Canceled => return .{
                            .failed = true,
                            .text = "query failed: Canceled",
                        },
                    };
                    switch (decision) {
                        .locked => |layer| return locked_refusal(arena, target_id, layer),
                        .ask => return locked_refusal(arena, target_id, .session),
                        .allow => if (resolved.session.len == 0)
                            return locked_refusal(arena, target_id, .session),
                    }
                    if (!same_project) {
                        const proj_path = try std.fs.path.join(
                            arena,
                            &.{ target_local, "project.db" },
                        );
                        opened_project = open_checked(place.io, arena, proj_path) catch |err|
                            return read_failure(arena, err);
                        target_place.project = opened_project.?;
                        const plan_path = try std.fs.path.join(
                            arena,
                            &.{ target_local, "planner.db" },
                        );
                        opened_planner = open_checked(place.io, arena, plan_path) catch |err|
                            return read_failure(arena, err);
                        target_place.planner = opened_planner.?;
                        target_place.root = resolved.root;
                    }
                    builder.cross_read = true;
                    builder.cross_head = try peer.data_head(arena, resolved.session, resolved.root);
                    builder.scope_text = if (same_project)
                        try arena.print(
                            "session {s}'s tree (another session, read-only)",
                            .{resolved.session},
                        )
                    else
                        try arena.print(
                            "session {s} of project {s} (another session, read-only)",
                            .{ resolved.session, peer.project_name(resolved.root) },
                        );
                    builder.source = .{
                        .session = resolved.session,
                        .project = resolved.project,
                    };
                    mask_target = target_info;
                    target_place.caller = .{
                        .id = try arena.print("sup:{s}", .{resolved.session}),
                        .session = resolved.session,
                        .cwd = resolved.root,
                        .role = .main,
                    };
                    builder.caller = target_place.caller;
                },
            }
        } else {
            const access = check_peer_read(
                place,
                arena,
                target_id,
                false,
            ) catch |err| switch (err) {
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
                error.Canceled => return .{ .failed = true, .text = "query failed: Canceled" },
                else => |e| return read_failure(arena, e),
            };
            switch (access) {
                .own => {
                    if (is_session) {
                        builder.scope_text = try arena.print(
                            "session {s} (of your tree)",
                            .{target_id},
                        );
                    }
                },
                .locked => |layer| return locked_refusal(arena, target_id, layer),
                .cross => |info| {
                    builder.cross_read = true;
                    builder.cross_head = try peer.data_head(arena, info.session, info.root);
                    builder.scope_text = try arena.print(
                        "session {s}'s tree (another session, read-only)",
                        .{info.session},
                    );
                    builder.source = .{
                        .session = info.session,
                        .project = if (place.project_id.len > 0)
                            place.project_id
                        else
                            peer.project_name(info.root),
                    };
                    mask_target = .{
                        .root = info.root,
                        .session = info.session,
                        .global = place.global_settings,
                    };
                    target_place.caller = .{
                        .id = try arena.print("sup:{s}", .{info.session}),
                        .session = info.session,
                        .cwd = place.caller.cwd,
                        .role = .main,
                    };
                    builder.caller = target_place.caller;
                },
            }
        }
    } else if (project_hint.len > 0) {
        if (entities.get(from).database == .session) {
            return .{
                .failed = true,
                .text = try arena.print(
                    "query: from=\"{s}\" with project= requires of=<session id>",
                    .{name},
                ),
            };
        }
        const resolver = place.peer_resolver orelse
            return peer.unregistered_project_refusal(arena, "query", project_hint);
        const resolved = try resolver.resolve(arena, "", project_hint);
        switch (resolved.status) {
            .state_root => return peer.state_root_refusal(arena, "query", project_hint),
            .unregistered_project, .not_found, .ambiguous => {
                return peer.unregistered_project_refusal(arena, "query", project_hint);
            },
            .ok => {},
        }
        const io = place.io orelse
            return peer.project_locked_refusal(arena, "query", project_hint, .project);
        const same_project = peer.roots_equal(caller_root, resolved.root);
        const target_local = try std.fs.path.join(arena, &.{ resolved.root, ".ymir", "local" });
        const target_info: peer.Target = .{
            .root = resolved.root,
            .session = "",
            .local = target_local,
            .global = place.global_settings,
        };
        if (!same_project) {
            const decision = peer.peer_access(
                io,
                arena,
                .{
                    .id = place.caller.id,
                    .session = place.caller.session,
                    .root = caller_root,
                    .same_tree = false,
                },
                target_info,
                .read,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return .{ .failed = true, .text = "query failed: Canceled" },
            };
            switch (decision) {
                .locked => |layer| return peer.project_locked_refusal(
                    arena,
                    "query",
                    project_hint,
                    layer,
                ),
                .ask => return peer.project_locked_refusal(
                    arena,
                    "query",
                    project_hint,
                    .project,
                ),
                .allow => {},
            }
            const proj_path = try std.fs.path.join(arena, &.{ target_local, "project.db" });
            opened_project = open_checked(place.io, arena, proj_path) catch |err|
                return read_failure(arena, err);
            target_place.project = opened_project.?;
            const plan_path = try std.fs.path.join(arena, &.{ target_local, "planner.db" });
            opened_planner = open_checked(place.io, arena, plan_path) catch |err|
                return read_failure(arena, err);
            target_place.planner = opened_planner.?;
            target_place.root = resolved.root;
        }
        const sess_res = try resolver.sessions(arena, resolved.project);
        var locked_count: usize = 0;
        if (sess_res.status == .ok) {
            for (sess_res.rows) |srow| {
                if (srow.locked) {
                    locked_count += 1;
                } else {
                    try unlocked_sessions.append(arena, srow.id);
                }
            }
        }
        builder.cross_read = true;
        builder.project_unlocked = true;
        builder.cross_head = try peer.project_data_head(arena, resolved.root);
        builder.scope_text = if (locked_count > 0)
            try arena.print(
                "project {s} (another project, read-only; {d} locked session{s} left out)",
                .{
                    peer.project_name(resolved.root),
                    locked_count,
                    if (locked_count == 1) "" else "s",
                },
            )
        else
            try arena.print(
                "project {s} (another project, read-only)",
                .{peer.project_name(resolved.root)},
            );
        builder.source = .{
            .session = null,
            .project = resolved.project,
        };
        mask_target = target_info;
    } else if (entities.get(from).database == .session) {
        builder.scope_text = "your session";
    } else if (from == .strategies) {
        builder.scope_text = "your session tree";
    }

    if (!builder.cross_read) {
        caller_step(target_place, &builder) catch |err| return read_failure(arena, err);
    }
    if (from == .backlog or from == .requests) {
        backlog.ensure(target_place.planner) catch |err| return .{
            .failed = true,
            .text = try arena.print("query: backlog table unavailable: {t}", .{err}),
        };
    }
    const sql = build(&builder, args, limit) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = builder.problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    var result = if (from == .strategies)
        query_temp_strategies(
            target_place,
            &builder,
            sql,
            limit,
            unlocked_sessions.items,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return read_failure(arena, err),
        }
    else
        read(
            target_place,
            &builder,
            args,
            sql,
            limit,
            unlocked_sessions.items,
        ) catch |err| switch (err) {
            error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            else => return read_failure_detail(arena, err, builder.sql_error),
        };
    if (mask_target) |mt| {
        if (place.io) |io| {
            peer.mask_target_result(io, arena, mt, &result) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => return .{ .failed = true, .text = "query failed: Canceled" },
            };
        }
    }
    return result;
}

fn subagent_caller(caller: Caller) bool {
    return switch (caller.role) {
        .main, .oracle => false,
        .orchestrator, .subagent, .reviewer, .specialist, .consultant, .workflow => true,
    };
}

fn caller_session(caller: Caller) []const u8 {
    if (caller.role == .oracle and std.mem.startsWith(u8, caller.id, "sup:")) {
        return caller.id["sup:".len..];
    }
    return caller.session;
}

fn caller_step(place: Place, builder: *Builder) sqlite.Error!void {
    const caller = place.caller;
    if (subagent_caller(caller)) {
        var run_row = try place.project.prepare(
            "SELECT CAST(plan AS INTEGER), step FROM run WHERE id=? AND CAST(plan AS INTEGER)>0",
        );
        defer run_row.finalize();
        try run_row.bind_text(1, caller.id);
        if (try run_row.step()) {
            builder.caller.plan = run_row.column_int(0);
            builder.step = run_row.column_int(1);
            return;
        }
        var assignment = try place.planner.prepare("SELECT p.id, s.n FROM step s JOIN plan p " ++
            "ON p.id=s.plan WHERE p.state=0 AND s.state=1 AND s.who=? " ++
            "ORDER BY p.updated DESC, s.n LIMIT 1");
        defer assignment.finalize();
        try assignment.bind_text(1, caller.id);
        if (try assignment.step()) {
            builder.caller.plan = assignment.column_int(0);
            builder.step = assignment.column_int(1);
            return;
        }
    }
    try caller_plan(place.planner, builder, caller);
}

fn caller_plan(planner_db: sqlite.Db, builder: *Builder, caller: Caller) sqlite.Error!void {
    var owned = try planner_db.prepare("SELECT id FROM plan WHERE cwd=? AND session=? " ++
        "AND session<>'' AND state=0 ORDER BY id DESC LIMIT 2");
    defer owned.finalize();
    try owned.bind_text(1, caller.cwd);
    try owned.bind_text(2, caller.session);
    const newest = if (try owned.step()) owned.column_int(0) else 0;
    builder.caller.plan = newest;
    if (newest != 0 and try owned.step()) return;
    var own = newest;
    if (caller.plan != 0) {
        var selected = try planner_db.prepare("SELECT session FROM plan WHERE id=? AND state=0");
        defer selected.finalize();
        try selected.bind_int(1, caller.plan);
        if (try selected.step()) {
            builder.caller.plan = caller.plan;
            if (std.mem.eql(u8, selected.column_text(0), caller.session)) own = caller.plan;
        }
    }
    if (own == 0 or own != builder.caller.plan or subagent_caller(caller)) return;
    var active = try planner_db.prepare("SELECT n, who IN ('', 'main') AS mine FROM step " ++
        "WHERE plan=? AND state=1 ORDER BY mine DESC, n LIMIT 2");
    defer active.finalize();
    try active.bind_int(1, own);
    if (!try active.step()) return;
    const first = active.column_int(0);
    if (active.column_int(1) != 0 or !try active.step()) builder.step = first;
}

fn read_failure(arena: Allocator, err: ReadError) Allocator.Error!Result {
    return read_failure_detail(arena, err, "");
}

/// The failure of a read, with the message of the SQLite error when there is one.
fn read_failure_detail(
    arena: Allocator,
    err: ReadError,
    detail: []const u8,
) Allocator.Error!Result {
    const text = if (detail.len == 0)
        try arena.print("query failed: {t}", .{err})
    else
        try arena.print("query failed: {t}: {s}", .{ err, detail });
    return .{ .failed = true, .text = text };
}

pub const CELL_BYTES_MAX: usize = 4_000;
pub const FULL_CELL_BYTES_MAX: usize = 32 * 1024;
const ROW_BYTES_MAX = 1 << 20;
const COLUMNS_MAX = 256;

pub fn render(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
) ReadError!Result {
    return render_rows(arena, statement, limit, scope_text, "", null, null, null);
}

pub fn render_with_head(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
    cross_head: []const u8,
) ReadError!Result {
    return render_rows(arena, statement, limit, scope_text, cross_head, null, null, null);
}

pub fn render_with_source(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
    cross_head: []const u8,
    source_info: ?peer.Source,
) ReadError!Result {
    return render_rows(arena, statement, limit, scope_text, cross_head, null, source_info, null);
}

pub fn render_bounded(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
    cross_head: []const u8,
    source_info: ?peer.Source,
    max_details_bytes: usize,
) ReadError!Result {
    return render_rows(
        arena,
        statement,
        limit,
        scope_text,
        cross_head,
        null,
        source_info,
        max_details_bytes,
    );
}

fn json_escaped_len(s: []const u8) usize {
    var n: usize = 0;
    for (s) |byte| {
        n += switch (byte) {
            '"', '\\', '\n', '\r', '\t', 0x08, 0x0c => 2,
            0x00...0x07, 0x0b, 0x0e...0x1f => 6,
            else => 1,
        };
    }
    return n;
}

fn render_rows(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
    cross_head: []const u8,
    source: ?From,
    source_info: ?peer.Source,
    max_details_bytes: ?usize,
) ReadError!Result {
    return render_formatted(
        arena,
        statement,
        limit,
        scope_text,
        cross_head,
        source,
        source_info,
        .{ .max_details_bytes = max_details_bytes },
    );
}

fn write_issues_json(out: *Writer, issues: []const Issue) WriteError!void {
    try out.writeByte('[');
    for (issues, 0..) |iss, i| {
        if (i != 0) try out.writeByte(',');
        try out.print(
            "{{\"kind\":{f},\"field\":{f},\"message\":{f},\"did_you_mean\":{f}}}",
            .{
                std.json.fmt(@tagName(iss.kind), .{}),
                std.json.fmt(iss.field, .{}),
                std.json.fmt(iss.message, .{}),
                std.json.fmt(iss.did_you_mean, .{}),
            },
        );
    }
    try out.writeByte(']');
}

fn key_column_text(
    arena: Allocator,
    statement: sqlite.Statement,
    idx: u32,
    max_bytes: usize,
) WriteError![]const u8 {
    return switch (statement.column_type(idx)) {
        .integer => try arena.print("{d}", .{statement.column_int(idx)}),
        .float => try arena.print("{d}", .{statement.column_float(idx)}),
        .null => "null",
        .blob => try arena.print("(blob {d} bytes)", .{statement.column_blob(idx).len}),
        .text => blk: {
            const value = statement.column_text(idx);
            if (value.len <= max_bytes) break :blk try arena.dupe(u8, value);
            var cut: usize = max_bytes;
            while (cut > 0 and value[cut] & 0xc0 == 0x80) cut -= 1;
            break :blk try arena.print("{s}…", .{value[0..cut]});
        },
    };
}

pub fn render_formatted(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
    cross_head: []const u8,
    source: ?From,
    source_info: ?peer.Source,
    opts: RenderOptions,
) ReadError!Result {
    const max_details_bytes = opts.max_details_bytes;
    const cell_max = opts.cell_bytes_max;
    const columns = statement.column_count();
    if (columns > COLUMNS_MAX) return error.TooBig;
    var header: [COLUMNS_MAX][]const u8 = undefined;
    var text: Writer.Allocating = .init(arena);
    var rows: Writer.Allocating = .init(arena);
    var ops_column: ?usize = null;
    var locked_column: ?usize = null;
    var full_verdict_column: ?usize = null;
    if (cross_head.len != 0) try text.writer.print("{s}\n", .{cross_head});
    if (scope_text.len != 0) try text.writer.print("scope: {s}\n", .{scope_text});
    for (0..columns) |index| {
        if (index != 0) try text.writer.writeByte('\t');
        // A first step can reprepare the statement and free its column names.
        header[index] = try arena.dupe(u8, statement.column_name(@intCast(index)));
        if (source == .messages and std.meta.stringToEnum(Field, header[index]) == .ops) {
            ops_column = index;
        }
        const field_tag = std.meta.stringToEnum(Field, header[index]);
        if (((source == .projects or source == .sessions) and field_tag == .locked) or
            (source == .strategies and field_tag == .ready_for_comparison))
        {
            locked_column = index;
        }
        if (source == .reviews and std.meta.stringToEnum(Field, header[index]) == .text) {
            full_verdict_column = index;
        }
        try text.writer.writeAll(header[index]);
    }
    try text.writer.writeByte('\n');
    try rows.writer.writeByte('[');
    var columns_buf: Writer.Allocating = .init(arena);
    try columns_buf.writer.print("{f}", .{std.json.fmt(header[0..columns], .{})});
    var meta_extra: Writer.Allocating = .init(arena);
    if (scope_text.len != 0) try meta_extra.writer.print("\"scope\":{f},", .{
        std.json.fmt(try arena.print("scope: {s}", .{scope_text}), .{}),
    });
    if (source_info) |src| {
        try meta_extra.writer.writeAll("\"source\":{\"session\":");
        if (src.session) |sid| {
            try meta_extra.writer.print("{f}", .{std.json.fmt(sid, .{})});
        } else {
            try meta_extra.writer.writeAll("null");
        }
        try meta_extra.writer.print(",\"project\":{f}}},", .{std.json.fmt(src.project, .{})});
    }
    if (source) |src_from| {
        try meta_extra.writer.print("\"entity\":{f},", .{std.json.fmt(@tagName(src_from), .{})});
    }
    if (opts.qid.len != 0) {
        try meta_extra.writer.print("\"qid\":{f},", .{std.json.fmt(opts.qid, .{})});
    }
    if (opts.offset > 0) {
        try meta_extra.writer.print("\"offset\":{d},", .{opts.offset});
    }
    if (opts.format != .table) {
        try meta_extra.writer.print("\"format\":{f},", .{std.json.fmt(@tagName(opts.format), .{})});
    }
    if (opts.partial or opts.issues.len > 0) {
        try meta_extra.writer.writeAll("\"partial\":true,\"issues\":");
        try write_issues_json(&meta_extra.writer, opts.issues);
        try meta_extra.writer.writeByte(',');
    }

    // Locate `by` column for map/values/grouped formats (defaults to column 0).
    var by_index: usize = 0;
    if (opts.by.len > 0) {
        for (header[0..columns], 0..) |col_name, idx| {
            if (std.ascii.eqlIgnoreCase(col_name, opts.by)) {
                by_index = idx;
                break;
            }
        }
    }

    // Collect format-specific projections while streaming rows.
    const RowEntry = struct {
        key: []const u8,
        json: []const u8,
        val_json: []const u8,
        val_text: []const u8,
    };
    var collected: std.ArrayList(RowEntry) = .empty;
    const need_collected = opts.format != .table and opts.format != .rows;

    // Fixed JSON framing + count/more/truncated + closing footer reserve.
    const DETAILS_FRAME_RESERVE: usize = 256;
    const base_overhead = columns_buf.written().len + meta_extra.written().len +
        DETAILS_FRAME_RESERVE;
    var extra_json_len: usize = switch (opts.format) {
        .table, .rows => 0,
        .values, .map, .grouped => 16,
        .summary => columns_buf.written().len + 64,
    };
    var final_text_json_len: usize = switch (opts.format) {
        .table => json_escaped_len(text.written()),
        .rows => 2,
        .values, .map, .grouped => 0,
        .summary => columns_buf.written().len + 64,
    };
    var row_json: Writer.Allocating = .init(arena);
    var row_text: Writer.Allocating = .init(arena);
    var vj: Writer.Allocating = .init(arena);
    var vt: Writer.Allocating = .init(arena);
    var count: u32 = 0;
    var more = false;
    var truncated = false;
    while (try statement.step()) : (count += 1) {
        if (count == limit or text.written().len > ROW_BYTES_MAX) {
            more = true;
            break;
        }
        try write_row(
            arena,
            &row_json,
            &row_text,
            statement,
            header[0..columns],
            ops_column,
            locked_column,
            full_verdict_column,
            cell_max,
        );
        var key_str: []const u8 = "";
        vj.clearRetainingCapacity();
        vt.clearRetainingCapacity();
        if (need_collected and columns > 0) {
            key_str = try key_column_text(arena, statement, @intCast(by_index), cell_max);
            try cell(arena, &vj.writer, &vt.writer, statement, @intCast(by_index), cell_max);
        }
        const comma_len: usize = if (count != 0) 1 else 0;
        var row_extra: usize = 0;
        var row_final_text: usize = 0;
        switch (opts.format) {
            .table => {
                row_final_text = json_escaped_len(row_text.written()) + 2;
            },
            .rows => {
                row_final_text = json_escaped_len(row_json.written()) + comma_len;
            },
            .values => {
                row_extra = vj.written().len + comma_len;
                row_final_text = json_escaped_len(vt.written()) + 2;
            },
            .map => {
                const key_esc = json_escaped_len(key_str);
                row_extra = key_esc + 3 + row_json.written().len + comma_len;
                row_final_text = key_esc + 4 + json_escaped_len(row_json.written());
            },
            .grouped => {
                const key_esc = json_escaped_len(key_str);
                row_extra = key_esc + 5 + row_json.written().len + comma_len;
                row_final_text = key_esc + 20 + json_escaped_len(row_json.written());
            },
            .summary => {
                if (count < 3) {
                    row_extra = row_json.written().len + 1;
                    row_final_text = json_escaped_len(row_json.written()) + 4;
                }
            },
        }
        if (max_details_bytes) |cap_bytes| {
            const projected = base_overhead + rows.written().len + comma_len +
                row_json.written().len + extra_json_len + row_extra +
                final_text_json_len + row_final_text;
            if (projected > cap_bytes) {
                if (count > 0) {
                    more = true;
                    truncated = true;
                    break;
                }
                // Each truncated cell carries column name, quotes, and truncation note in both
                // rows JSON and text (~160 bytes per column). Non-table formats repeat rows/keys.
                const copies: usize = switch (opts.format) {
                    .map, .grouped => 6,
                    .rows, .values, .summary => 3,
                    .table => 2,
                };
                const avail = cap_bytes -| base_overhead -| columns_buf.written().len -|
                    (columns * 160);
                const per_copy = avail / copies;
                const cell_cap = @max(@as(usize, 32), per_copy / @max(@as(usize, 1), columns));
                try write_row(
                    arena,
                    &row_json,
                    &row_text,
                    statement,
                    header[0..columns],
                    ops_column,
                    locked_column,
                    full_verdict_column,
                    cell_cap,
                );
                if (need_collected and columns > 0) {
                    key_str = try key_column_text(arena, statement, @intCast(by_index), cell_cap);
                    vj.clearRetainingCapacity();
                    vt.clearRetainingCapacity();
                    try cell(
                        arena,
                        &vj.writer,
                        &vt.writer,
                        statement,
                        @intCast(by_index),
                        cell_cap,
                    );
                }
                truncated = true;
            }
        }
        if (need_collected) {
            try collected.append(arena, .{
                .key = key_str,
                .json = try arena.dupe(u8, row_json.written()),
                .val_json = try arena.dupe(u8, vj.written()),
                .val_text = try arena.dupe(u8, vt.written()),
            });
        }
        if (count != 0) try rows.writer.writeByte(',');
        try rows.writer.writeAll(row_json.written());
        try text.writer.writeAll(row_text.written());
        try text.writer.writeByte('\n');
        extra_json_len += row_extra;
        final_text_json_len += row_final_text;
    }
    try rows.writer.writeByte(']');
    if (truncated) {
        try text.writer.print(
            "… more rows (truncated at {d} row{s} to fit output cap; " ++
                "use LIMIT/OFFSET or select fewer columns)",
            .{ count, if (count == 1) "" else "s" },
        );
    } else if (more) {
        try text.writer.print("… more rows (limit={d}, or offset=...)", .{
            @min(limit * 2, @max(limit, ROWS_MAX)),
        });
    } else {
        try text.writer.print("({d} row{s})", .{ count, if (count == 1) "" else "s" });
    }
    // Format-specific extra JSON field & text representation.
    var format_extra: Writer.Allocating = .init(arena);
    var final_text: []const u8 = text.written();
    switch (opts.format) {
        .table => {},
        .rows => {
            final_text = rows.written();
        },
        .values => {
            var vals_json: Writer.Allocating = .init(arena);
            var vals_text: Writer.Allocating = .init(arena);
            try vals_json.writer.writeByte('[');
            for (collected.items, 0..) |entry, i| {
                if (i != 0) {
                    try vals_json.writer.writeByte(',');
                    try vals_text.writer.writeByte('\n');
                }
                try vals_json.writer.writeAll(entry.val_json);
                try vals_text.writer.writeAll(entry.val_text);
            }
            try vals_json.writer.writeByte(']');
            try format_extra.writer.print("\"values\":{s},", .{vals_json.written()});
            final_text = vals_text.written();
        },
        .map => {
            var map_json: Writer.Allocating = .init(arena);
            var map_text: Writer.Allocating = .init(arena);
            try map_json.writer.writeByte('{');
            var seen: std.hash_map.String(void) = .empty;
            var emitted_keys: usize = 0;
            for (collected.items) |entry| {
                if (seen.contains(entry.key)) continue;
                try seen.put(arena, entry.key, {});
                if (emitted_keys != 0) {
                    try map_json.writer.writeByte(',');
                    try map_text.writer.writeByte('\n');
                }
                try map_json.writer.print("{f}:{s}", .{ std.json.fmt(entry.key, .{}), entry.json });
                try map_text.writer.print("{s}: {s}", .{ entry.key, entry.json });
                emitted_keys += 1;
            }
            try map_json.writer.writeByte('}');
            try format_extra.writer.print("\"map\":{s},", .{map_json.written()});
            final_text = map_text.written();
        },
        .grouped => {
            var group_order: std.ArrayList([]const u8) = .empty;
            var groups: std.hash_map.String(std.ArrayList([]const u8)) = .empty;
            for (collected.items) |entry| {
                const gop = try groups.getOrPut(arena, entry.key);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .empty;
                    try group_order.append(arena, entry.key);
                }
                try gop.value_ptr.append(arena, entry.json);
            }
            var grp_json: Writer.Allocating = .init(arena);
            var grp_text: Writer.Allocating = .init(arena);
            try grp_json.writer.writeByte('{');
            for (group_order.items, 0..) |gkey, gi| {
                if (gi != 0) {
                    try grp_json.writer.writeByte(',');
                    try grp_text.writer.writeByte('\n');
                }
                const list = groups.get(gkey).?;
                try grp_json.writer.print("{f}:[", .{std.json.fmt(gkey, .{})});
                try grp_text.writer.print("{s} ({d}):", .{ gkey, list.items.len });
                for (list.items, 0..) |rj, ri| {
                    if (ri != 0) try grp_json.writer.writeByte(',');
                    try grp_json.writer.writeAll(rj);
                    try grp_text.writer.print("\n  {s}", .{rj});
                }
                try grp_json.writer.writeByte(']');
            }
            try grp_json.writer.writeByte('}');
            try format_extra.writer.print("\"grouped\":{s},", .{grp_json.written()});
            final_text = grp_text.written();
        },
        .summary => {
            var sum_text: Writer.Allocating = .init(arena);
            const sample_n = @min(collected.items.len, 3);
            try sum_text.writer.print("count: {d} (more: {}) columns: ", .{ count, more });
            for (header[0..columns], 0..) |col_name, ci| {
                if (ci != 0) try sum_text.writer.writeAll(", ");
                try sum_text.writer.writeAll(col_name);
            }
            if (sample_n > 0) {
                try sum_text.writer.writeAll("\nsample:");
                for (collected.items[0..sample_n]) |entry| {
                    try sum_text.writer.print("\n  {s}", .{entry.json});
                }
            }
            try format_extra.writer.print(
                "\"summary\":{{\"count\":{d},\"more\":{},\"columns\":{s},\"sample\":[",
                .{ count, more, columns_buf.written() },
            );
            for (collected.items[0..sample_n], 0..) |entry, si| {
                if (si != 0) try format_extra.writer.writeByte(',');
                try format_extra.writer.writeAll(entry.json);
            }
            try format_extra.writer.writeAll("]},");
            final_text = sum_text.written();
        },
    }

    var details: Writer.Allocating = .init(arena);
    try details.writer.writeAll("{\"columns\":");
    try details.writer.print("{s},\"rows\":{s},\"count\":{d},\"more\":{},", .{
        columns_buf.written(), rows.written(), count, more,
    });
    if (truncated) {
        try details.writer.writeAll("\"truncated\":true,");
    }
    try details.writer.writeAll(format_extra.written());
    try details.writer.writeAll(meta_extra.written());
    try details.writer.print("\"text\":{f}", .{std.json.fmt(final_text, .{})});
    try details.writer.writeByte('}');
    return .{ .text = final_text, .details_json = details.written() };
}

fn write_row(
    arena: Allocator,
    row_json: *Writer.Allocating,
    row_text: *Writer.Allocating,
    statement: sqlite.Statement,
    header: []const []const u8,
    ops_column: ?usize,
    locked_column: ?usize,
    full_verdict_column: ?usize,
    default_cell_max: usize,
) ReadError!void {
    row_json.clearRetainingCapacity();
    row_text.clearRetainingCapacity();
    try row_json.writer.writeByte('{');
    for (header, 0..) |name, index| {
        if (index != 0) {
            try row_json.writer.writeByte(',');
            try row_text.writer.writeByte('\t');
        }
        try row_json.writer.print("{f}:", .{std.json.fmt(name, .{})});
        if (ops_column == index and statement.column_type(@intCast(index)) == .text) {
            // json_extract returns arrays as SQL text. Only the typed query may unwrap one;
            // a db() column aliased as "ops" must stay an ordinary bounded cell.
            const value = statement.column_text(@intCast(index));
            const OPS_BYTES_MAX = 16 * 1024;
            if (value.len > OPS_BYTES_MAX) return error.TooBig;
            if (value.len == 0 or value[0] != '[' or !try std.json.validate(arena, value)) {
                return error.Sqlite;
            }
            try row_json.writer.writeAll(value);
            try row_text.writer.writeAll(value);
        } else if (locked_column == index and
            statement.column_type(@intCast(index)) == .integer)
        {
            const flag = statement.column_int(@intCast(index)) != 0;
            const word = if (flag) "true" else "false";
            try row_json.writer.writeAll(word);
            try row_text.writer.writeAll(word);
        } else {
            const max_bytes: usize = if (full_verdict_column == index)
                branch_ledger.VERDICT_TEXT_BYTES_MAX
            else
                default_cell_max;
            try cell(
                arena,
                &row_json.writer,
                &row_text.writer,
                statement,
                @intCast(index),
                max_bytes,
            );
        }
    }
    try row_json.writer.writeByte('}');
}

fn cell(
    arena: Allocator,
    json: *Writer,
    text: *Writer,
    statement: sqlite.Statement,
    index: u32,
    max_bytes: usize,
) WriteError!void {
    const string = switch (statement.column_type(index)) {
        .integer => {
            const value = statement.column_int(index);
            try json.print("{d}", .{value});
            return text.print("{d}", .{value});
        },
        .float => {
            const value = statement.column_float(index);
            try json.print("{f}", .{std.json.fmt(value, .{})});
            return text.print("{d}", .{value});
        },
        .null => {
            try json.writeAll("null");
            return text.writeAll("NULL");
        },
        .blob => try arena.print("(blob {d} bytes)", .{statement.column_blob(index).len}),
        .text => str: {
            const value = statement.column_text(index);
            if (value.len <= max_bytes) break :str value;
            var cut: usize = max_bytes;
            while (cut > 0 and value[cut] & 0xc0 == 0x80) cut -= 1;
            break :str try arena.print("{s}… ({d} bytes; substr(col, {d}, N) reads on)", .{
                value[0..cut], value.len, cut + 1,
            });
        },
    };
    try json.print("{f}", .{std.json.fmt(string, .{})});
    for (string) |byte| switch (byte) {
        '\n' => try text.writeAll("\\n"),
        '\t' => try text.writeAll("\\t"),
        else => try text.writeByte(byte),
    };
}

const testing = std.testing;

/// A test value of one bound argument.
const Arg = union(enum) { int: i64, text: []const u8, boolean: bool };

const Built = struct {
    sql: []const u8 = "",
    /// The bound values after the two of the session-tree root (the caller id and session).
    args: []const Value = &.{},
    scope_text: []const u8 = "",
    problem: []const u8 = "",
};

const MAIN_CALLER: Caller = .{ .id = "sup:s1", .session = "s1", .cwd = "/p" };
const SUBAGENT_CALLER: Caller = .{
    .id = "yw_w",
    .session = "s_m",
    .cwd = "/p",
    .role = .subagent,
    .plan = 7,
};
const PLAN_CALLER: Caller = .{ .id = "sup:s_m", .session = "s_m", .cwd = "/p", .plan = 7 };

fn parse_args(arena: Allocator, request: []const u8) !Args {
    return std.json.parseFromSliceLeaky(Args, arena, request, .{ .allocate = .alloc_always });
}

/// Builds the SQL of `request` as `run` does after its checks of from, limit and of.
fn build_text(arena: Allocator, request: []const u8, caller: Caller, step: i64) !Built {
    const args = try parse_args(arena, request);
    const from = std.meta.stringToEnum(From, args.from.?.string).?;
    var builder: Builder = .{ .arena = arena, .from = from, .caller = caller, .step = step };
    const limit: u32 = if (args.limit) |value| @intCast(value.integer) else 20;
    const sql = build(&builder, args, limit) catch |err| switch (err) {
        error.InvalidQuery => return .{ .problem = builder.problem },
        else => |rest| return rest,
    };
    if (entities.get(from).database == .temp) {
        try testing.expect(builder.args.items.len >= 1);
        return .{ .sql = sql, .args = builder.args.items, .scope_text = builder.scope_text };
    }
    try testing.expect(builder.args.items.len >= 3);
    try testing.expectEqualStrings(caller.id, builder.args.items[0].string);
    try testing.expectEqualStrings(caller.session, builder.args.items[1].string);
    return .{ .sql = sql, .args = builder.args.items[2..], .scope_text = builder.scope_text };
}

/// The SQL after the session-tree root, with the entity's scope as <scope> and the scope
/// guards of the joins removed; the scope test checks them.
fn unscoped(arena: Allocator, from: From, sql: []const u8) ![]const u8 {
    const root_end = "?2) SELECT ";
    const start = std.mem.find(u8, sql, root_end) orelse return error.TestUnexpectedResult;
    var out = sql[start + root_end.len - "SELECT ".len ..];
    if (try scope(from, "t", arena)) |on| {
        out = try std.mem.replaceOwned(u8, arena, out, on, "<scope>");
    }
    for (entities.get(from).relations) |relation| {
        const alias = try arena.print("r_{t}", .{relation.name});
        const guard = try scope(relation.target, alias, arena) orelse continue;
        out = try std.mem.replaceOwned(u8, arena, out, try arena.print(" AND {s}", .{guard}), "");
    }
    return out;
}

fn expect_args(expected: []const Arg, actual: []const Value) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| switch (want) {
        .int => |v| {
            try testing.expect(got == .integer);
            try testing.expectEqual(v, got.integer);
        },
        .text => |v| {
            try testing.expect(got == .string);
            try testing.expectEqualStrings(v, got.string);
        },
        .boolean => |v| {
            try testing.expect(got == .bool);
            try testing.expectEqual(v, got.bool);
        },
    };
}

const Good = struct { request: []const u8, sql: []const u8, args: []const Arg };

const STEP_STATE_CASE = "CASE t.\"state\" WHEN 0 THEN 'todo' WHEN 1 THEN 'active' " ++
    "WHEN 2 THEN 'done' WHEN 3 THEN 'skipped' WHEN 4 THEN 'blocked' ELSE t.\"state\" END";

const GOOD = [_]Good{
    // 1. Defaults: the shown fields, the default order, LIMIT 20 (+1 to see more).
    .{
        .request = "{\"from\":\"kv\"}",
        .sql = "SELECT t.\"key\" AS \"key\", t.\"value\" AS \"value\" FROM main.\"kv\" AS t " ++
            "WHERE <scope> ORDER BY t.\"key\" LIMIT ?",
        .args = &.{.{ .int = 21 }},
    },
    // 2. Equality; a JSON path field; order descending; limit.
    .{
        .request = "{\"from\":\"runs\",\"where\":{\"state\":\"done\",\"plan\":896}," ++
            "\"select\":[\"id\",\"cost\"],\"order\":\"-created\",\"limit\":2}",
        .sql = "SELECT t.\"id\" AS \"id\", " ++
            "json_extract(CASE WHEN json_valid(t.\"data\") THEN t.\"data\" END, '$.cost') " ++
            "AS \"cost\" " ++
            "FROM main.\"run\" AS t WHERE <scope> AND CAST(t.\"plan\" AS INTEGER) = ? " ++
            "AND t.\"state\" = ? ORDER BY t.\"created\" DESC LIMIT ?",
        .args = &.{ .{ .int = 896 }, .{ .text = "done" }, .{ .int = 3 } },
    },
    // 3. Select as one name.
    .{
        .request = "{\"from\":\"kv\",\"select\":\"key\",\"order\":\"key\"}",
        .sql = "SELECT t.\"key\" AS \"key\" FROM main.\"kv\" AS t WHERE <scope> " ++
            "ORDER BY t.\"key\" LIMIT ?",
        .args = &.{.{ .int = 21 }},
    },
    // 4. gt, lt, ge, le (each ANDed, in name order).
    .{
        .request = "{\"from\":\"events\",\"select\":\"seq\",\"where\":{\"seq\":{\"gt\":1," ++
            "\"lt\":9},\"at\":{\"ge\":2,\"le\":8}}}",
        .sql = "SELECT t.\"seq\" AS \"seq\" FROM main.\"event\" AS t WHERE <scope> " ++
            "AND t.\"at\" >= ? AND t.\"at\" <= ? AND t.\"seq\" > ? AND t.\"seq\" < ? " ++
            "ORDER BY t.\"seq\" DESC LIMIT ?",
        .args = &.{ .{ .int = 2 }, .{ .int = 8 }, .{ .int = 1 }, .{ .int = 9 }, .{ .int = 21 } },
    },
    // 5. like, in.
    .{
        .request = "{\"from\":\"kv\",\"select\":\"key\",\"where\":{\"key\":{\"like\":\"bus%\"}," ++
            "\"value\":{\"in\":[\"a\",\"b\"]}}}",
        .sql = "SELECT t.\"key\" AS \"key\" FROM main.\"kv\" AS t WHERE <scope> " ++
            "AND t.\"key\" LIKE ? AND t.\"value\" IN (?, ?) ORDER BY t.\"key\" LIMIT ?",
        .args = &.{ .{ .text = "bus%" }, .{ .text = "a" }, .{ .text = "b" }, .{ .int = 21 } },
    },
    // 6. null.
    .{
        .request = "{\"from\":\"criteria\",\"select\":\"k\",\"where\":{\"pass\":{\"null\":true}," ++
            "\"note\":{\"null\":false}}}",
        .sql = "SELECT t.\"k\" AS \"k\" FROM planner.\"criterion\" AS t WHERE <scope> " ++
            "AND t.\"note\" IS NOT NULL AND t.\"pass\" IS NULL ORDER BY t.\"k\" LIMIT ?",
        .args = &.{.{ .int = 21 }},
    },
    // 7. A boolean; an integer field takes a whole float. Mail keeps its caller default.
    .{
        .request = "{\"from\":\"mail\",\"select\":\"id\",\"where\":{\"urgent\":true,\"id\":3.0}," ++
            "\"order\":\"id\"}",
        .sql = "SELECT t.\"id\" AS \"id\" FROM main.\"mail\" AS t WHERE <scope> " ++
            "AND t.\"id\" = ? AND t.\"urgent\" = ? AND (t.sender = ? OR t.recipient = ?) " ++
            "ORDER BY t.\"id\" LIMIT ?",
        .args = &.{
            .{ .int = 3 },         .{ .boolean = true }, .{ .text = "sup:s1" },
            .{ .text = "sup:s1" }, .{ .int = 21 },
        },
    },
    // 8. A number field takes an integer.
    .{
        .request = "{\"from\":\"runs\",\"select\":\"id\",\"where\":{\"cost\":{\"gt\":1}}," ++
            "\"order\":\"id\"}",
        .sql = "SELECT t.\"id\" AS \"id\" FROM main.\"run\" AS t WHERE <scope> " ++
            "AND json_extract(CASE WHEN json_valid(t.\"data\") THEN t.\"data\" END, '$.cost') " ++
            "> ? ORDER BY t.\"id\" LIMIT ?",
        .args = &.{ .{ .int = 1 }, .{ .int = 21 } },
    },
    // 9. An integer-coded field: its names in and out.
    .{
        .request = "{\"from\":\"steps\",\"select\":[\"n\",\"state\"],\"where\":{\"state\":" ++
            "{\"in\":[\"done\",\"blocked\"]},\"plan\":900}}",
        .sql = "SELECT t.\"n\" AS \"n\", " ++ STEP_STATE_CASE ++ " AS \"state\" " ++
            "FROM planner.\"step\" AS t WHERE <scope> AND t.\"plan\" = ? " ++
            "AND t.\"state\" IN (?, ?) ORDER BY t.\"n\" LIMIT ?",
        .args = &.{ .{ .int = 900 }, .{ .int = 2 }, .{ .int = 4 }, .{ .int = 21 } },
    },
    // 10. An integer-coded field: equality with its name.
    .{
        .request = "{\"from\":\"plans\",\"select\":\"id\",\"where\":{\"state\":\"open\"}}",
        .sql = "SELECT t.\"id\" AS \"id\" FROM planner.\"plan\" AS t WHERE <scope> " ++
            "AND t.\"state\" = ? ORDER BY t.\"id\" DESC LIMIT ?",
        .args = &.{ .{ .int = 0 }, .{ .int = 21 } },
    },
    // 11. A relation in the same database.
    .{
        .request = "{\"from\":\"events\",\"select\":[\"run\",\"run.name\"]," ++
            "\"where\":{\"run.state\":\"done\"}}",
        .sql = "SELECT t.\"run\" AS \"run\", r_run.\"name\" AS \"run.name\" " ++
            "FROM main.\"event\" AS t LEFT JOIN main.\"run\" AS r_run ON r_run.id = t.\"run\" " ++
            "WHERE <scope> AND r_run.\"state\" = ? ORDER BY t.\"seq\" DESC LIMIT ?",
        .args = &.{ .{ .text = "done" }, .{ .int = 21 } },
    },
    // 12. A relation to another database (planner.db is attached as planner).
    .{
        .request = "{\"from\":\"runs\",\"select\":[\"id\",\"plan.title\"]," ++
            "\"where\":{\"plan.state\":\"open\"},\"order\":\"id\"}",
        .sql = "SELECT t.\"id\" AS \"id\", r_plan.\"title\" AS \"plan.title\" " ++
            "FROM main.\"run\" AS t LEFT JOIN planner.\"plan\" AS r_plan " ++
            "ON r_plan.id = CAST(t.\"plan\" AS INTEGER) WHERE <scope> " ++
            "AND r_plan.\"state\" = ? ORDER BY t.\"id\" LIMIT ?",
        .args = &.{ .{ .int = 0 }, .{ .int = 21 } },
    },
    // 13. count.
    .{
        .request = "{\"from\":\"runs\",\"count\":true,\"where\":{\"state\":\"done\"}}",
        .sql = "SELECT count(*) AS \"count\" FROM main.\"run\" AS t WHERE <scope> " ++
            "AND t.\"state\" = ? LIMIT ?",
        .args = &.{ .{ .text = "done" }, .{ .int = 21 } },
    },
    // 14. group (ordered by count, most first).
    .{
        .request = "{\"from\":\"runs\",\"group\":\"state\"}",
        .sql = "SELECT t.\"state\" AS \"state\", count(*) AS \"count\" FROM main.\"run\" AS t " ++
            "WHERE <scope> GROUP BY \"state\" ORDER BY \"count\" DESC LIMIT ?",
        .args = &.{.{ .int = 21 }},
    },
    // 15. group by two fields, ordered by a group field.
    .{
        .request = "{\"from\":\"steps\",\"group\":[\"plan\",\"state\"],\"order\":\"plan\"," ++
            "\"limit\":5}",
        .sql = "SELECT t.\"plan\" AS \"plan\", " ++ STEP_STATE_CASE ++ " AS \"state\", " ++
            "count(*) AS \"count\" FROM planner.\"step\" AS t WHERE <scope> " ++
            "GROUP BY \"plan\", \"state\" ORDER BY t.\"plan\" LIMIT ?",
        .args = &.{.{ .int = 6 }},
    },
    // 16. A value never goes into the SQL.
    .{
        .request = "{\"from\":\"kv\",\"select\":\"key\",\"where\":{\"key\":\"x' OR 1=1 --\"}}",
        .sql = "SELECT t.\"key\" AS \"key\" FROM main.\"kv\" AS t WHERE <scope> " ++
            "AND t.\"key\" = ? ORDER BY t.\"key\" LIMIT ?",
        .args = &.{ .{ .text = "x' OR 1=1 --" }, .{ .int = 21 } },
    },
    // 17. limit at its max.
    .{
        .request = "{\"from\":\"kv\",\"select\":\"key\",\"limit\":200}",
        .sql = "SELECT t.\"key\" AS \"key\" FROM main.\"kv\" AS t WHERE <scope> " ++
            "ORDER BY t.\"key\" LIMIT ?",
        .args = &.{.{ .int = 201 }},
    },
};

fn expect_good(good: Good) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const built = try build_text(arena, good.request, MAIN_CALLER, 0);
    try testing.expectEqualStrings("", built.problem);
    const args = try parse_args(arena, good.request);
    const from = std.meta.stringToEnum(From, args.from.?.string).?;
    try testing.expectEqualStrings(good.sql, try unscoped(arena, from, built.sql));
    try expect_args(good.args, built.args);
}

/// project.db and planner.db files with the run, plan and step columns that `run` reads for the
/// caller's plan and step; the session database is in memory.
const TestPlace = struct {
    tmp: testing.TmpDir,
    project: sqlite.Db,
    planner: sqlite.Db,

    fn init(fixture: *TestPlace) !void {
        fixture.tmp = testing.tmpDir(.{});
        errdefer fixture.tmp.cleanup();
        var buffer: [256]u8 = undefined;
        fixture.project = try sqlite.Db.open(try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/project.db",
            .{&fixture.tmp.sub_path},
            0,
        ), .read_write_create);
        errdefer fixture.project.close();
        try fixture.project.exec("CREATE TABLE run (id TEXT, plan, step, session)");
        fixture.planner = try sqlite.Db.open(try std.mem.printSentinel(
            &buffer,
            ".zig-cache/tmp/{s}/planner.db",
            .{&fixture.tmp.sub_path},
            0,
        ), .read_write_create);
        errdefer fixture.planner.close();
        try fixture.planner.exec("CREATE TABLE step (plan, n, who, state);" ++
            "CREATE TABLE plan (id, cwd, session, state, updated)");
    }

    fn deinit(fixture: *TestPlace) void {
        fixture.planner.close();
        fixture.project.close();
        fixture.tmp.cleanup();
    }

    fn place(fixture: *TestPlace, caller: Caller) Place {
        return .{
            .project = fixture.project,
            .planner = fixture.planner,
            .session = ":memory:",
            .caller = caller,
        };
    }
};

const BAD = [_][2][]const u8{
    .{ "{}", "query: from names the entity; entities: runs, events, mail, messages, " ++
        "settings, session_settings, kv, lessons, plans, steps, criteria, entries" },
    .{ "{\"from\":\"run\"}", "query: unknown entity run; entities: runs, events," },
    .{ "{\"from\":\"runs\",\"select\":[\"id\",\"cots\"]}", "query: unknown field cots in runs; " ++
        "fields: id, name, state, cause, parent, orchestrator, created, ended, plan, step, " ++
        "task, model, agent, role, kind, strategy, workflow_id, turns, retries, cost, " ++
        "cost_reported, cost_estimate, input, output, error, branch, worktree, " ++
        "answer; relations: plan.<field of plans>, parent.<field of runs>" },
    .{ "{\"from\":\"kv\",\"where\":{\"nope\":1}}", "query: unknown field nope in kv; " ++
        "fields: key, value" },
    .{
        "{\"from\":\"messages\",\"where\":{\"run\":\"yw_1\"}}",
        "query: unknown field run in messages; fields: n, at, role, model, tool, error, " ++
            "stop, input, output, cache_read, ops, ops_dropped, request_start_ms, " ++
            "request_end_ms, first_token_ms; use of=\"<session_or_run_id>\" to read another " ++
            "session or run",
    },
    .{ "{\"from\":\"kv\",\"order\":\"-nope\"}", "query: unknown field nope in kv" },
    .{ "{\"from\":\"kv\",\"group\":\"nope\"}", "query: unknown field nope in kv" },
    .{ "{\"from\":\"runs\",\"select\":\"plan.nope\"}", "query: unknown field nope in plans " ++
        "(runs.plan -> plans); fields: id, title, summary, state, session, cwd, created, updated" },
    .{ "{\"from\":\"runs\",\"select\":\"model.id\"}", "query: unknown relation model in runs; " ++
        "relations: plan.<field of plans>, parent.<field of runs>" },
    .{ "{\"from\":\"kv\",\"select\":\"key.x\"}", "query: unknown relation key in kv; " ++
        "relations: none" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":{\"is\":1}}}", "query: unknown operator is on " ++
        "runs.plan; operators: gt, lt, ge, le, like, in, null (or a value for equality)" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":\"900\"}}", "query: runs.plan takes an integer; " ++
        "got text \"900\"" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":1.5}}", "query: runs.plan takes an integer; " ++
        "got the number 1.5" },
    .{ "{\"from\":\"runs\",\"where\":{\"state\":1}}", "query: runs.state takes text; " ++
        "got the integer 1" },
    .{ "{\"from\":\"runs\",\"where\":{\"cost\":\"1\"}}", "query: runs.cost takes a number; " ++
        "got text \"1\"" },
    .{ "{\"from\":\"mail\",\"where\":{\"urgent\":1}}", "query: mail.urgent takes a boolean; " ++
        "got the integer 1" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan.title\":7}}", "query: plans.title takes text; " ++
        "got the integer 7" },
    .{ "{\"from\":\"steps\",\"where\":{\"state\":\"finished\"}}", "query: steps.state is one " ++
        "of todo, active, done, skipped, blocked; got text \"finished\"" },
    .{ "{\"from\":\"steps\",\"where\":{\"state\":{\"gt\":\"todo\"}}}", "query: steps.state " ++
        "does not compare with gt; use a value or in" },
    .{ "{\"from\":\"mail\",\"where\":{\"urgent\":{\"lt\":true}}}", "query: mail.urgent does " ++
        "not compare with lt" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":{\"like\":\"9%\"}}}", "query: like is for text; " ++
        "runs.plan is an integer" },
    .{ "{\"from\":\"runs\",\"where\":{\"id\":{\"in\":[]}}}", "query: in takes a list of 1 to " ++
        "100 values" },
    .{ "{\"from\":\"runs\",\"where\":{\"id\":{\"in\":\"yw_a\"}}}", "query: in takes a list of " ++
        "1 to 100 values" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":{\"in\":[1,\"2\"]}}}", "query: runs.plan takes " ++
        "an integer; got text \"2\"" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":{\"null\":1}}}", "query: null takes true " ++
        "(no value) or false (a value)" },
    .{ "{\"from\":\"runs\",\"where\":{\"plan\":{}}}", "query: where plan: an empty table; " ++
        "give a value or one of gt, lt, ge, le, like, in, null" },
    .{ "{\"from\":\"runs\",\"where\":{\"id\":[]}}", "query: in takes a list of 1 to 100 " ++
        "values, as {[\"in\"]={...}}" },
    .{ "{\"from\":\"runs\",\"where\":{\"id\":null}}", "query: where id: use {null=true} for " ++
        "no value" },
    .{ "{\"from\":\"runs\",\"where\":[\"id\"]}", "query: where is a table of field = value or " ++
        "operators" },
    .{ "{\"from\":\"runs\",\"select\":[]}", "query: select is empty" },
    .{ "{\"from\":\"runs\",\"select\":[1]}", "query: select is a list of field names" },
    .{ "{\"from\":\"runs\",\"select\":7}", "query: select is a field name or a list of them" },
    .{ "{\"from\":\"runs\",\"count\":true,\"select\":\"id\"}", "query: select does not go " ++
        "with count or group" },
    .{ "{\"from\":\"runs\",\"count\":1}", "query: count is true or false" },
    .{ "{\"from\":\"runs\",\"group\":\"state\",\"order\":\"id\"}", "query: order with group " ++
        "is by count or a group field (state)" },
    .{ "{\"from\":\"runs\",\"limit\":0}", "query: limit is an integer from 1 to 200" },
    .{ "{\"from\":\"runs\",\"limit\":\"5\"}", "query: limit is an integer from 1 to 200" },
    .{ "{\"from\":\"messages\",\"of\":\"../x\"}", "query: of is a session or run id" },
};

test "query map: rules: each good request makes its SQL; each bad request is refused with the valid names" {
    for (GOOD) |good| try expect_good(good);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();
    for (BAD) |bad| {
        const result = try run(fixture.place(MAIN_CALLER), arena, try parse_args(arena, bad[0]));
        try testing.expect(result.failed);
        if (!std.mem.startsWith(u8, result.text, bad[1])) {
            std.debug.print("{s}:\n got {s}\nwant {s}\n", .{ bad[0], result.text, bad[1] });
            return error.TestUnexpectedResult;
        }
    }
}

test "query map: scope: each scoped entity's condition comes first in WHERE; a joined row outside the tree is not joined" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (std.enums.values(From)) |from| {
        const built = try build_text(arena, try arena.print("{{\"from\":\"{t}\"}}", .{from}), .{
            .id = "sup:s1",
            .session = "s1",
            .cwd = "/p",
        }, 0);
        switch (from) {
            .settings,
            .lessons,
            .messages,
            .session_settings,
            .projects,
            .sessions,
            .branches,
            .reviews,
            .backlog,
            .commitments,
            .commitment_parts,
            .strategies,
            => {
                try testing.expect(try scope(from, "t", arena) == null);
                try testing.expect(std.mem.find(u8, built.sql, " WHERE 1 ORDER BY") != null);
            },
            else => {
                const on = (try scope(from, "t", arena)).?;
                const where = try arena.print(" AS t WHERE {s}", .{on});
                try testing.expect(std.mem.find(u8, built.sql, where) != null);
            },
        }
    }
    const joined = try build_text(
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\",\"plan.title\",\"parent.name\"]}",
        MAIN_CALLER,
        0,
    );
    const plan_join = try arena.print("ON r_plan.id = CAST(t.\"plan\" AS INTEGER) AND {s}", .{
        (try scope(.plans, "r_plan", arena)).?,
    });
    try testing.expect(std.mem.find(u8, joined.sql, plan_join) != null);
    const parent_join = try arena.print("ON r_parent.id = t.\"parent\" AND {s}", .{
        (try scope(.runs, "r_parent", arena)).?,
    });
    try testing.expect(std.mem.find(u8, joined.sql, parent_join) != null);
    // A where cannot replace the scope.
    const other = try build_text(
        arena,
        "{\"from\":\"runs\",\"where\":{\"orchestrator\":\"s_other\"}}",
        MAIN_CALLER,
        0,
    );
    const kept = try arena.print(" WHERE {s} AND t.\"session\" = ?", .{
        (try scope(.runs, "t", arena)).?,
    });
    try testing.expect(std.mem.find(u8, other.sql, kept) != null);
}

const Case = struct {
    request: []const u8,
    caller: Caller,
    step: i64,
    /// In the SQL ("": none) and not in it ("": none).
    has: []const u8,
    not: []const u8,
    scope_text: []const u8,
};

const NO_PLAN_CALLER: Caller = .{ .id = "sup:s_m", .session = "s_m", .cwd = "/p" };

const CASES = [_]Case{
    .{
        .request = "{\"from\":\"steps\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.plan = ?",
        .not = "t.n = ?",
        .scope_text = "your session tree; plan 7 (yours)",
    },
    .{
        .request = "{\"from\":\"entries\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.plan = ? AND t.n = ?",
        .not = "",
        .scope_text = "your session tree; plan 7 step 2 (yours)",
    },
    .{
        .request = "{\"from\":\"criteria\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.plan = ? AND t.n = ?",
        .not = "",
        .scope_text = "your session tree; plan 7 step 2 (yours)",
    },
    .{ .request = "{\"from\":\"entries\"}", .caller = PLAN_CALLER, .step = 2, .has = " AND t.plan = ?", .not = "t.n = ?", .scope_text = "your session tree; plan 7 (yours)" },
    .{
        .request = "{\"from\":\"entries\",\"where\":{\"plan\":8}}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.\"plan\" = ?",
        .not = "t.n = ?",
        .scope_text = "your session tree",
    },
    .{
        .request = "{\"from\":\"entries\",\"where\":{\"n\":1}}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.\"n\" = ? AND t.plan = ?",
        .not = "t.n = ?",
        .scope_text = "your session tree; plan 7 (yours)",
    },
    .{
        .request = "{\"from\":\"decisions\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.plan = ?",
        .not = "t.n = ?",
        .scope_text = "your session tree; plan 7 (yours)",
    },
    .{ .request = "{\"from\":\"plan_runs\"}", .caller = PLAN_CALLER, .step = 2, .has = " AND t.plan = ?", .not = "", .scope_text = "your session tree; plan 7 (yours)" },
    .{ .request = "{\"from\":\"plan_runs\",\"where\":{\"run\":\"yw_a\"}}", .caller = PLAN_CALLER, .step = 2, .has = " AND t.\"run\" = ?", .not = "t.plan = ?", .scope_text = "your session tree" },
    .{ .request = "{\"from\":\"plan_sessions\",\"where\":{\"session\":\"s_m\"}}", .caller = PLAN_CALLER, .step = 2, .has = " AND t.\"session\" = ?", .not = "t.plan = ?", .scope_text = "your session tree" },
    .{
        .request = "{\"from\":\"mail\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND (t.sender = ? OR t.recipient = ?)",
        .not = "",
        .scope_text = "your session tree; to or from yw_w (yours)",
    },
    .{ .request = "{\"from\":\"mail\"}", .caller = PLAN_CALLER, .step = 2, .has = " AND (t.sender = ? OR t.recipient = ?)", .not = "", .scope_text = "to or from sup:s_m (yours)" },
    .{ .request = "{\"from\":\"mail\",\"where\":{\"sender\":\"me\"}}", .caller = PLAN_CALLER, .step = 2, .has = " AND t.\"sender\" = ?", .not = "t.recipient = ?", .scope_text = "your session tree" },
    .{
        .request = "{\"from\":\"events\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " AND t.run = ?",
        .not = "",
        .scope_text = "your session tree; run yw_w (yours)",
    },
    .{ .request = "{\"from\":\"events\"}", .caller = PLAN_CALLER, .step = 2, .has = "", .not = "t.run = ?", .scope_text = "your session tree" },
    .{ .request = "{\"from\":\"runs\"}", .caller = PLAN_CALLER, .step = 2, .has = "", .not = "t.id = ?", .scope_text = "your session tree" },
    .{
        .request = "{\"from\":\"settings\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " WHERE 1 ORDER BY",
        .not = "",
        .scope_text = "project-wide",
    },
    // Messages: `run` names the session scope; the test below reads it through `run`.
    .{
        .request = "{\"from\":\"messages\"}",
        .caller = SUBAGENT_CALLER,
        .step = 2,
        .has = " WHERE 1 ORDER BY",
        .not = "",
        .scope_text = "",
    },
    .{ .request = "{\"from\":\"steps\"}", .caller = NO_PLAN_CALLER, .step = 0, .has = "", .not = "t.plan = ?", .scope_text = "your session tree" },
};

fn expect_case(case: Case) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const built = try build_text(arena, case.request, case.caller, case.step);
    if (built.problem.len != 0) {
        std.debug.print("{s}: {s}\n", .{ case.request, built.problem });
        return error.TestUnexpectedResult;
    }
    if (case.has.len > 0) try testing.expect(std.mem.find(u8, built.sql, case.has) != null);
    if (case.not.len > 0) try testing.expect(std.mem.find(u8, built.sql, case.not) == null);
    if (std.mem.find(u8, built.scope_text, case.scope_text) == null) {
        std.debug.print("{s}: scope {s}, want {s}\n", .{
            case.request, built.scope_text, case.scope_text,
        });
        return error.TestUnexpectedResult;
    }
}

test "query map: defaults, me/mine caller values, messages scope, and plan_runs" {
    for (CASES) |case| try expect_case(case);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();
    const msg_result = try run(
        fixture.place(SUBAGENT_CALLER),
        arena,
        try parse_args(arena, "{\"from\":\"messages\"}"),
    );
    try testing.expect(!msg_result.failed);
    try testing.expect(std.mem.startsWith(u8, msg_result.text, "scope: your session\n"));
    const mail = try build_text(arena, "{\"from\":\"mail\",\"where\":{\"sender\":\"me\"}}", PLAN_CALLER, 2);
    try expect_args(&.{ .{ .text = "sup:s_m" }, .{ .int = 21 } }, mail.args);
    const runs = try build_text(
        arena,
        "{\"from\":\"runs\",\"where\":{\"id\":\"me\"}}",
        SUBAGENT_CALLER,
        2,
    );
    try expect_args(&.{ .{ .text = "yw_w" }, .{ .int = 21 } }, runs.args);
    const mine = try build_text(
        arena,
        "{\"from\":\"steps\",\"where\":{\"plan\":\"mine\",\"n\":\"mine\"}}",
        SUBAGENT_CALLER,
        2,
    );
    try expect_args(&.{ .{ .int = 2 }, .{ .int = 7 }, .{ .int = 21 } }, mine.args);
    const no_plan = try build_text(
        arena,
        "{\"from\":\"steps\",\"where\":{\"plan\":\"mine\"}}",
        NO_PLAN_CALLER,
        0,
    );
    try testing.expectEqualStrings("query: plan=\"mine\": you work on no plan", no_plan.problem);
    // A relation entity reads its derived rows from main.run and the planner tables.
    const plan_runs = try build_text(arena, "{\"from\":\"plan_runs\"}", NO_PLAN_CALLER, 0);
    try testing.expect(std.mem.find(u8, plan_runs.sql, "FROM (SELECT x.plan,x.step,x.run") != null);
    try testing.expect(std.mem.find(u8, plan_runs.sql, "FROM main.run r") != null);
}

test "query map: consistent: each entity has fields; each shown, order and relation field exists; a relation's entity and key exist" {
    for (std.enums.values(From)) |from| {
        const entity = entities.get(from);
        try testing.expect(entity.fields.len > 0);
        try testing.expect(entity.table.len > 0);
        try testing.expect(entity.shown.len <= FIELDS_MAX);
        for (entity.fields, 0..) |field, index| {
            // A field name is the entity's one column of that name.
            for (entity.fields[0..index]) |before| try testing.expect(before.name != field.name);
            if (field.path != null) try testing.expect(field.column != null);
        }
        for (entity.shown) |name| try testing.expect(entity.column(name) != null);
        try testing.expect(entity.column(entity.order.field) != null);
        for (entity.relations) |relation| {
            try testing.expect(entity.column(relation.name) != null);
            const target = entities.get(relation.target);
            // A join reads the target's id.
            try testing.expect(target.column(.id) != null);
            // A relation into a session database cannot be attached.
            try testing.expect(target.database != .session);
        }
    }
}

test "query: runs exposes cost_reported and cost_estimate with null for unpriced" {
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.project.exec(
        \\DROP TABLE run;
        \\CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL,
        \\ name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL,
        \\ created INTEGER NOT NULL, ended INTEGER NOT NULL DEFAULT 0,
        \\ data TEXT NOT NULL, answer TEXT NOT NULL DEFAULT '', metadata TEXT,
        \\ session TEXT NOT NULL DEFAULT '',
        \\ plan TEXT NOT NULL DEFAULT '', step INTEGER NOT NULL DEFAULT 0,
        \\ cost_reported REAL NOT NULL DEFAULT 0, cost_estimate REAL);
        \\INSERT INTO run (id, parent, state, created, data, session,
        \\ cost_reported, cost_estimate)
        \\ VALUES ('yw_sub', 'sup:s1', 'done', 1, '{"cost":0}', 's1', 0, 0.45),
        \\        ('yw_rep', 'sup:s1', 'done', 2, '{"cost":0.52}', 's1', 0.52, 0.45),
        \\        ('yw_unk', 'sup:s1', 'done', 3, '{"cost":0}', 's1', 0, NULL);
    );
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const args = try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\",\"cost\",\"cost_reported\",\"cost_estimate\"]," ++
            "\"order\":\"id\"}",
        .{},
    );
    const result = try run(
        fixture.place(.{ .id = "s1", .session = "s1", .cwd = "" }),
        arena,
        args,
    );
    try testing.expect(!result.failed);
    const rows_json = result.details_json;
    try testing.expect(std.mem.find(
        u8,
        rows_json,
        "{\"id\":\"yw_rep\",\"cost\":0.52,\"cost_reported\":0.52,\"cost_estimate\":0.45}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        rows_json,
        "{\"id\":\"yw_sub\",\"cost\":0,\"cost_reported\":0,\"cost_estimate\":0.45}",
    ) != null);
    try testing.expect(std.mem.find(
        u8,
        rows_json,
        "{\"id\":\"yw_unk\",\"cost\":0,\"cost_reported\":0,\"cost_estimate\":null}",
    ) != null);
}

test "query: runs filters by cause and refuses an unknown cause name" {
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();
    try fixture.project.exec(
        \\DROP TABLE run;
        \\CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL,
        \\ name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL,
        \\ created INTEGER NOT NULL, ended INTEGER NOT NULL DEFAULT 0,
        \\ data TEXT NOT NULL, answer TEXT NOT NULL DEFAULT '', metadata TEXT,
        \\ session TEXT NOT NULL DEFAULT '',
        \\ plan TEXT NOT NULL DEFAULT '', step INTEGER NOT NULL DEFAULT 0);
        \\INSERT INTO run (id, parent, state, created, data, session)
        \\ VALUES ('yw_q', 'sup:s1', 'failed', 1, '{"cause":"quota"}', 's1'),
        \\        ('yw_d', 'sup:s1', 'done', 2, '{"cause":"done"}', 's1');
    );
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const ok_args = try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\",\"cause\"],\"where\":{\"cause\":\"quota\"}}",
        .{},
    );
    const ok = try run(fixture.place(.{ .id = "s1", .session = "s1", .cwd = "" }), arena, ok_args);
    try testing.expect(!ok.failed);
    try testing.expect(
        std.mem.find(u8, ok.details_json, "{\"id\":\"yw_q\",\"cause\":\"quota\"}") != null,
    );
    try testing.expect(std.mem.find(u8, ok.details_json, "yw_d") == null);

    const bad_args = try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"where\":{\"cause\":\"nope\"}}",
        .{},
    );
    const bad = try run(
        fixture.place(.{ .id = "s1", .session = "s1", .cwd = "" }),
        arena,
        bad_args,
    );
    try testing.expect(bad.failed);
    try testing.expect(std.mem.find(u8, bad.text, "query: runs.cause is one of ") != null);
    try testing.expect(std.mem.find(u8, bad.text, "quota") != null);
    try testing.expect(std.mem.find(u8, bad.text, "got text \"nope\"") != null);
}

test "query: safe field aliases and where list sugar" {
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();

    // Seed rows across runs, lessons, commitments, and steps.
    try fixture.project.exec(
        \\DROP TABLE run;
        \\CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL,
        \\  created INTEGER NOT NULL, ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL, answer TEXT NOT NULL DEFAULT '', metadata TEXT,
        \\  session TEXT NOT NULL DEFAULT '',
        \\  plan TEXT NOT NULL DEFAULT '', step INTEGER NOT NULL DEFAULT 0);
        \\CREATE TABLE lesson (id INTEGER PRIMARY KEY, topic TEXT, title TEXT,
        \\  symptom TEXT, cause TEXT, fix TEXT, body TEXT DEFAULT '', paths TEXT DEFAULT '',
        \\  created INTEGER, updated INTEGER, verified_commit TEXT DEFAULT '');
        \\CREATE TABLE commitment (id INTEGER PRIMARY KEY, text TEXT, kind TEXT,
        \\  source_tag TEXT, source_text TEXT DEFAULT '', source_id TEXT DEFAULT '',
        \\  state_tag TEXT, run TEXT DEFAULT '', created INTEGER, updated INTEGER);
        \\INSERT INTO run(id, name, state, session, created, data) VALUES
        \\  ('yw_a', 'alpha', 'done', 's1', 100, '{"role":"subagent","agent":"subagent"}'),
        \\  ('yw_b', 'beta', 'running', 's1', 200, '{"role":"subagent","agent":"reviewer"}');
        \\INSERT INTO lesson(id, topic, title, symptom, cause, fix, body,
        \\  paths, created, updated) VALUES
        \\  (1, 'lua', 't1', 's', 'c', 'f', 'extra note', 'src/lua.zig', 10, 20),
        \\  (2, 'git', 'Git flags', 'raw flag failed', 'missing parser',
        \\   'use StaticStringMap', 'body-only-token', 'server/src/git/ops.zig', 30, 40);
        \\INSERT INTO commitment(id, text, kind, source_tag, state_tag, created, updated) VALUES
        \\  (7, 'ship cm3', 'bug', 'user', 'open', 11, 22);
    );
    try fixture.planner.exec(
        \\DROP TABLE plan;
        \\DROP TABLE step;
        \\CREATE TABLE plan (id INTEGER PRIMARY KEY, title TEXT, summary TEXT, state INTEGER,
        \\  session TEXT, cwd TEXT, created INTEGER, updated INTEGER);
        \\CREATE TABLE step (plan INTEGER, n INTEGER, title TEXT, summary TEXT, state INTEGER,
        \\  who TEXT, brief TEXT, updated INTEGER);
        \\CREATE TABLE entry (id INTEGER, plan INTEGER, n INTEGER,
        \\  body TEXT DEFAULT '', author TEXT);
        \\CREATE TABLE decision (id INTEGER, plan INTEGER, author TEXT);
        \\INSERT INTO plan(id, title, summary, state, session, cwd, created, updated) VALUES
        \\  (1, 'p1', '', 1, 's1', '/p', 1, 2);
        \\INSERT INTO step(plan, n, title, summary, state, who, brief, updated) VALUES
        \\  (1, 1, 's1', '', 1, 'yw_a', '', 55);
        \\INSERT INTO entry(id, plan, n, body, author) VALUES
        \\  (1, 1, 1, 'entry body hit', 'yw_a');
    );
    const caller: Caller = .{ .id = "s1", .session = "s1", .cwd = "/p" };
    const place = fixture.place(caller);

    // runs: role -> agent, created_at -> created
    const runs_alias = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\",\"role\",\"created_at\"]," ++
            "\"where\":{\"role\":\"reviewer\"},\"order\":\"-created_at\"}",
        .{},
    ));
    try testing.expect(!runs_alias.failed);
    try testing.expect(std.mem.find(u8, runs_alias.details_json, "\"id\":\"yw_b\"") != null);
    try testing.expect(std.mem.find(u8, runs_alias.details_json, "\"role\":\"reviewer\"") != null);
    try testing.expect(std.mem.find(u8, runs_alias.details_json, "\"created_at\":200") != null);
    try testing.expect(std.mem.find(u8, runs_alias.details_json, "yw_a") == null);

    // lessons: created_at -> created, updated_at -> updated, plus computed text & body
    const lessons_alias = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"lessons\",\"select\":[\"id\",\"created_at\",\"updated_at\"," ++
            "\"body\",\"text\"],\"where\":{\"updated_at\":20}}",
        .{},
    ));
    try testing.expect(!lessons_alias.failed);
    try testing.expect(std.mem.find(u8, lessons_alias.details_json, "\"created_at\":10") != null);
    try testing.expect(std.mem.find(u8, lessons_alias.details_json, "\"updated_at\":20") != null);
    try testing.expect(
        std.mem.find(u8, lessons_alias.details_json, "\"body\":\"extra note\"") != null,
    );
    try testing.expect(std.mem.find(u8, lessons_alias.details_json, "src/lua.zig") != null);

    // lessons: where={text={contains=...}} and icontains match across all text fields
    const lessons_text = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"lessons\",\"where\":{\"text\":{\"contains\":\"body-only-token\"}}}",
        .{},
    ));
    try testing.expect(!lessons_text.failed);
    try testing.expect(std.mem.find(u8, lessons_text.details_json, "\"id\":2") != null);
    try testing.expect(std.mem.find(u8, lessons_text.details_json, "\"id\":1") == null);

    const lessons_itext = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"lessons\",\"where\":{\"text\":{\"icontains\":\"STATICSTRINGMAP\"}}}",
        .{},
    ));
    try testing.expect(!lessons_itext.failed);
    try testing.expect(std.mem.find(u8, lessons_itext.details_json, "\"id\":2") != null);
    try testing.expect(std.mem.find(u8, lessons_itext.details_json, "\"id\":1") == null);

    // entries: text -> body alias
    const entries_text = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"entries\",\"select\":[\"id\",\"text\"]," ++
            "\"where\":{\"text\":{\"contains\":\"body hit\"}}}",
        .{},
    ));
    try testing.expect(!entries_text.failed);
    try testing.expect(
        std.mem.find(u8, entries_text.details_json, "\"text\":\"entry body hit\"") != null,
    );
    // commitments: state -> state_tag, title -> text
    const comm_alias = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"commitments\",\"select\":[\"id\",\"state\",\"title\"]," ++
            "\"where\":{\"state\":\"open\"}}",
        .{},
    ));
    try testing.expect(!comm_alias.failed);
    try testing.expect(std.mem.find(u8, comm_alias.details_json, "\"state\":\"open\"") != null);
    try testing.expect(std.mem.find(u8, comm_alias.details_json, "\"title\":\"ship cm3\"") != null);

    // steps: updated_at -> updated
    const steps_alias = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"steps\",\"select\":[\"n\",\"updated_at\"],\"where\":{\"updated_at\":55}}",
        .{},
    ));
    try testing.expect(!steps_alias.failed);
    try testing.expect(std.mem.find(u8, steps_alias.details_json, "\"updated_at\":55") != null);

    // where list sugar: plain array equals {["in"]={...}}
    const list_sugar = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\"],\"where\":{\"id\":[\"yw_a\",\"yw_b\"]}}",
        .{},
    ));
    try testing.expect(!list_sugar.failed);
    try testing.expect(std.mem.find(u8, list_sugar.details_json, "\"yw_a\"") != null);
    try testing.expect(std.mem.find(u8, list_sugar.details_json, "\"yw_b\"") != null);

    // Explicit {["in"]={...}} continues to work identically
    const explicit_in = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\"],\"where\":{\"id\":{\"in\":[\"yw_a\"]}}}",
        .{},
    ));
    try testing.expect(!explicit_in.failed);
    try testing.expect(std.mem.find(u8, explicit_in.details_json, "\"yw_a\"") != null);
    try testing.expect(std.mem.find(u8, explicit_in.details_json, "\"yw_b\"") == null);

    // Empty and invalid-element lists remain rejected
    const empty_list = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"where\":{\"id\":[]}}",
        .{},
    ));
    try testing.expect(empty_list.failed);
    try testing.expect(
        std.mem.find(u8, empty_list.text, "query: in takes a list of 1 to 100") != null,
    );

    const bad_elem = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"where\":{\"plan\":[1,\"2\"]}}",
        .{},
    ));
    try testing.expect(bad_elem.failed);
    try testing.expect(
        std.mem.find(u8, bad_elem.text, "query: runs.plan takes an integer") != null,
    );
}

test "query runs: select and where project role, kind, strategy, workflow_id, turns, retries" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();

    const Run = run_module.Run;
    try fixture.project.exec(
        \\DROP TABLE run;
        \\CREATE TABLE run (id TEXT PRIMARY KEY, parent TEXT NOT NULL DEFAULT '',
        \\  name TEXT NOT NULL DEFAULT '', state TEXT NOT NULL DEFAULT 'done',
        \\  created INTEGER NOT NULL DEFAULT 0, ended INTEGER NOT NULL DEFAULT 0,
        \\  data TEXT NOT NULL DEFAULT '{}', answer TEXT NOT NULL DEFAULT '',
        \\  session TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT '',
        \\  step INTEGER NOT NULL DEFAULT 0, cost_reported REAL NOT NULL DEFAULT 0,
        \\  cost_estimate REAL);
    );

    const wf_child: Run = .{
        .id = "yw_child1",
        .parent = "yw_wf1",
        .name = "impl",
        .state = .done,
        .role = .subagent,
        .kind = .code,
        .strategy = .one_for_all,
        .workflow_id = "yw_wf1",
        .turns = 12,
        .restarts = 2,
        .created_ms = 100,
    };
    const rev_child: Run = .{
        .id = "yw_rev1",
        .parent = "yw_wf1",
        .name = "rev",
        .state = .done,
        .role = .reviewer,
        .kind = .review,
        .strategy = .rest_for_one,
        .workflow_id = "yw_wf1",
        .turns = 4,
        .restarts = 0,
        .created_ms = 200,
    };
    const data1 = try wf_child.encode(arena);
    const data2 = try rev_child.encode(arena);
    {
        var ins = try fixture.project.prepare(
            "INSERT INTO run (id, parent, name, state, created, data, session) " ++
                "VALUES (?1, ?2, ?3, 'done', ?4, ?5, 's1')",
        );
        defer ins.finalize();
        try ins.bind_text(1, wf_child.id);
        try ins.bind_text(2, wf_child.parent);
        try ins.bind_text(3, wf_child.name);
        try ins.bind_int(4, wf_child.created_ms);
        try ins.bind_text(5, data1);
        _ = try ins.step();
    }
    {
        var ins = try fixture.project.prepare(
            "INSERT INTO run (id, parent, name, state, created, data, session) " ++
                "VALUES (?1, ?2, ?3, 'done', ?4, ?5, 's1')",
        );
        defer ins.finalize();
        try ins.bind_text(1, rev_child.id);
        try ins.bind_text(2, rev_child.parent);
        try ins.bind_text(3, rev_child.name);
        try ins.bind_int(4, rev_child.created_ms);
        try ins.bind_text(5, data2);
        _ = try ins.step();
    }

    const caller: Caller = .{ .id = "s1", .session = "s1", .cwd = "/p" };
    const place = fixture.place(caller);

    const res = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\",\"role\",\"agent\",\"kind\",\"parent\"," ++
            "\"strategy\",\"workflow_id\",\"turns\",\"retries\"]," ++
            "\"where\":{\"role\":\"subagent\",\"kind\":\"code\",\"parent\":\"yw_wf1\"," ++
            "\"strategy\":\"one_for_all\",\"workflow_id\":\"yw_wf1\"," ++
            "\"turns\":{\"ge\":10},\"retries\":{\"gt\":0}}}",
        .{},
    ));
    try testing.expect(!res.failed);
    try testing.expect(std.mem.find(u8, res.details_json, "\"id\":\"yw_child1\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"role\":\"subagent\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"agent\":\"subagent\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"kind\":\"code\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"parent\":\"yw_wf1\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"strategy\":\"one_for_all\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"workflow_id\":\"yw_wf1\"") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"turns\":12") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "\"retries\":2") != null);
    try testing.expect(std.mem.find(u8, res.details_json, "yw_rev1") == null);

    // Filter on reviewer role and zero retries selects only yw_rev1.
    const rev_res = try run(place, arena, try std.json.parseFromSliceLeaky(
        Args,
        arena,
        "{\"from\":\"runs\",\"select\":[\"id\",\"role\",\"kind\",\"turns\",\"retries\"]," ++
            "\"where\":{\"role\":\"reviewer\",\"kind\":\"review\",\"retries\":0}}",
        .{},
    ));
    try testing.expect(!rev_res.failed);
    try testing.expect(std.mem.find(u8, rev_res.details_json, "\"id\":\"yw_rev1\"") != null);
    try testing.expect(std.mem.find(u8, rev_res.details_json, "\"turns\":4") != null);
    try testing.expect(std.mem.find(u8, rev_res.details_json, "\"retries\":0") != null);
    try testing.expect(std.mem.find(u8, rev_res.details_json, "yw_child1") == null);
}

test "subagent query: gte, lte, one_of, any_of aliases and order table error format" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();

    const caller: Caller = .{ .id = "s1", .session = "s1", .cwd = "/p" };
    const place = fixture.place(caller);

    // gte / lte / one_of / any_of compile cleanly to canonical SQL operators.
    const b_ops = try build_text(
        arena,
        "{\"from\":\"messages\",\"where\":{\"n\":{\"gte\":47395,\"lte\":47410}," ++
            "\"role\":{\"one_of\":[\"user\",\"assistant\"]}}}",
        MAIN_CALLER,
        0,
    );
    try testing.expectEqualStrings("", b_ops.problem);
    try testing.expect(std.mem.find(u8, b_ops.sql, ">= ?") != null);
    try testing.expect(std.mem.find(u8, b_ops.sql, "<= ?") != null);
    try testing.expect(std.mem.find(u8, b_ops.sql, "IN (?, ?)") != null);

    const b_any_of = try build_text(
        arena,
        "{\"from\":\"runs\",\"where\":{\"state\":{\"any_of\":[\"running\",\"failed\"]}}}",
        MAIN_CALLER,
        0,
    );
    try testing.expectEqualStrings("", b_any_of.problem);
    try testing.expect(std.mem.find(u8, b_any_of.sql, "IN (?, ?)") != null);

    // eq is the plain value; starts_with and ends_with are prefix and suffix.
    const pairs = [_][2][]const u8{
        .{ "{\"state\":\"running\"}", "{\"state\":{\"eq\":\"running\"}}" },
        .{ "{\"state\":[\"running\",\"done\"]}", "{\"state\":{\"eq\":[\"running\",\"done\"]}}" },
        .{ "{\"id\":{\"prefix\":\"yw_\"}}", "{\"id\":{\"starts_with\":\"yw_\"}}" },
        .{ "{\"id\":{\"suffix\":\"9a\"}}", "{\"id\":{\"ends_with\":\"9a\"}}" },
    };
    for (pairs) |pair| {
        const plain = try build_text(arena, try arena.print(
            "{{\"from\":\"runs\",\"where\":{s}}}",
            .{pair[0]},
        ), MAIN_CALLER, 0);
        const alias = try build_text(arena, try arena.print(
            "{{\"from\":\"runs\",\"where\":{s}}}",
            .{pair[1]},
        ), MAIN_CALLER, 0);
        try testing.expectEqualStrings("", plain.problem);
        try testing.expectEqualStrings("", alias.problem);
        try testing.expectEqualStrings(plain.sql, alias.sql);
    }
    const b_eq = try build_text(
        arena,
        "{\"from\":\"runs\",\"where\":{\"id\":{\"eq\":\"yw_1\"}}}",
        MAIN_CALLER,
        0,
    );
    try testing.expectEqualStrings("", b_eq.problem);
    try testing.expect(std.mem.find(u8, b_eq.sql, " = ?") != null);
    const b_eq_table = try build_text(
        arena,
        "{\"from\":\"runs\",\"where\":{\"id\":{\"eq\":{\"gt\":\"a\"}}}}",
        MAIN_CALLER,
        0,
    );
    try testing.expectEqualStrings(
        "query: where id: eq takes a value, as {eq=\"value\"}",
        b_eq_table.problem,
    );
    const b_having = try build_text(
        arena,
        "{\"from\":\"runs\",\"group\":\"state\",\"agg\":{\"n\":\"count\"}," ++
            "\"having\":{\"n\":{\"eq\":2}}}",
        MAIN_CALLER,
        0,
    );
    try testing.expectEqualStrings("", b_having.problem);
    try testing.expect(std.mem.find(u8, b_having.sql, " = ?") != null);

    // Table value for order shows accepted order="-id" / order={"-id"} syntax.
    const r_ord = try run(place, arena, try parse_args(
        arena,
        "{\"from\":\"runs\",\"order\":{\"desc\":\"id\"}}",
    ));
    try testing.expect(r_ord.failed);
    try testing.expect(
        std.mem.find(u8, r_ord.text, "use order=\"-id\" or order={\"-id\"}") != null,
    );
}

test "fork btw: check_peer_read grants read access to parent session history" {
    const gpa = testing.allocator;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fixture: TestPlace = undefined;
    try fixture.init();
    defer fixture.deinit();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const btw_path = try std.fs.path.joinZ(gpa, &.{ root, "session.db" });
    defer gpa.free(btw_path);
    {
        var db = try sqlite.Db.open(btw_path, .read_write_create);
        defer db.close();
        try db.exec(
            "CREATE TABLE meta (k INTEGER PRIMARY KEY CHECK(k=0), id TEXT NOT NULL, " ++
                "parent TEXT NOT NULL DEFAULT '', fork_seq INTEGER NOT NULL DEFAULT 0, " ++
                "fork_item TEXT NOT NULL DEFAULT '', created INTEGER NOT NULL, " ++
                "title TEXT NOT NULL DEFAULT '');" ++
                "INSERT INTO meta (k, id, parent, created) VALUES (0, 'b_side1', 's_parent1', 1);",
        );
    }

    var place = fixture.place(.{ .id = "b_side1", .session = "b_side1", .cwd = root });
    place.session = btw_path;

    // Reading the /btw parent session is admitted as `.own`.
    const parent_access = try check_peer_read(place, arena, "s_parent1", false);
    try testing.expect(parent_access == .own);

    // An unrelated session is not admitted by the /btw parent check.
    const other_access = try check_peer_read(place, arena, "s_other9", false);
    try testing.expect(other_access != .own);
}
