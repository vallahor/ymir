//! Typed reads of the caller's session tree. Only validated names enter generated SQL.
const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const Result = @import("../codemode/catalog.zig").Result;
const Caller = @import("tools.zig").Caller;
const planner = @import("planner.zig");
const SCHEDULER_ENDPOINT = @import("requests.zig").HOST;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;
const Bindings = std.ArrayList(Value);
const Database = enum { project, planner, session };
const Kind = enum { text, integer, real, boolean };
const Coded = enum {
    plan_state,
    step_state,
    entry_kind,
    entry_verdict,

    fn names(coded: Coded) []const [:0]const u8 {
        return switch (coded) {
            .plan_state => @typeInfo(planner.PlanState).@"enum".field_names,
            .step_state => @typeInfo(planner.StepState).@"enum".field_names,
            .entry_kind => @typeInfo(planner.EntryKind).@"enum".field_names,
            .entry_verdict => @typeInfo(planner.Verdict).@"enum".field_names,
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
};
const Field = enum {
    id,
    name,
    state,
    parent,
    supervisor,
    created,
    ended,
    plan,
    step,
    task,
    model,
    agent,
    cost,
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
};
const entities = std.EnumArray(From, Entity).init(.{
    .runs = .{
        .database = .project,
        .table = "run",
        .fields = &.{
            .{ .name = .id, .kind = .text },
            .{ .name = .name, .kind = .text },
            .{ .name = .state, .kind = .text },
            .{ .name = .parent, .kind = .text },
            .{ .name = .supervisor, .kind = .text },
            .{ .name = .created, .kind = .integer },
            .{ .name = .ended, .kind = .integer },
            .{ .name = .plan, .kind = .integer, .cast_integer = true },
            .{ .name = .step, .kind = .integer },
            .{ .name = .task, .kind = .text, .column = "data", .path = "$.task" },
            .{ .name = .model, .kind = .text, .column = "data", .path = "$.model" },
            .{ .name = .agent, .kind = .text, .column = "data", .path = "$.agent" },
            .{ .name = .cost, .kind = .real, .column = "data", .path = "$.cost" },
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
            .{ .name = .paths, .kind = .text },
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
});
pub const Args = struct {
    from: ?Value = null,
    where: ?Value = null,
    select: ?Value = null,
    order: ?Value = null,
    limit: ?Value = null,
    count: ?Value = null,
    group: ?Value = null,
    of: ?Value = null,
};

pub const Place = struct {
    project: sqlite.Db,
    planner: sqlite.Db,
    session: []const u8,
    caller: Caller,
};

const ROWS_MAX = 200;
const FIELDS_MAX = 64;
const IN_MAX = 100;
const OPERATORS = "gt, lt, ge, le, like, in, null";
const WriteError = Allocator.Error || Writer.Error;
const BuildError = WriteError || error{InvalidQuery};
pub const ReadError = WriteError || sqlite.Error;
const TREE = "SELECT id FROM tree";
const RUN_SCOPE = "(id IN (" ++ TREE ++ ") OR supervisor IN (" ++ TREE ++ "))";
const PLAN_SCOPE = "SELECT id FROM planner.plan AS p WHERE p.session IN (" ++ TREE ++ ") " ++
    "OR EXISTS (SELECT 1 FROM tree WHERE substr(tree.id,1,3)='yw_' AND " ++
    "substr(p.session,-(length(tree.id)+17))='/runs/'||tree.id||'/session.db') " ++
    "UNION SELECT CAST(plan AS INTEGER) FROM main.run WHERE " ++ RUN_SCOPE ++
    " UNION SELECT plan FROM planner.step WHERE who IN (" ++ TREE ++ ") " ++
    "UNION SELECT plan FROM planner.entry WHERE author IN (" ++ TREE ++ ") " ++
    "UNION SELECT plan FROM planner.decision WHERE author IN (" ++ TREE ++ ")";

fn scope(from: From, alias: []const u8, arena: Allocator) Allocator.Error!?[]const u8 {
    return switch (from) {
        .runs => try arena.print("({s}.id IN ({s}) OR {s}.supervisor IN ({s}))", .{
            alias, TREE, alias, TREE,
        }),
        .events, .reports, .checks => try arena.print("{s}.run IN ({s})", .{ alias, TREE }),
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
        .messages, .session_settings, .settings, .lessons => null,
    };
}

// The two directions retain one row per role, not one row per run or session.
const OWNER_RUN = "substr(p.session,instr(p.session,'/runs/')+6," ++
    "length(p.session)-instr(p.session,'/runs/')-16)";
const PLAN_RUNS = "SELECT x.plan,x.step,x.run,x.role,min(x.at) AS at," ++
    "(SELECT r.state FROM main.run r WHERE r.id=x.run) AS state FROM (" ++
    "SELECT CAST(r.plan AS INTEGER) AS plan,r.step,r.id AS run,'worker' AS role,r.created AS at " ++
    "FROM main.run r WHERE CAST(r.plan AS INTEGER)>0 " ++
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
    "UNION ALL SELECT pr.plan,r.supervisor,'worked',pr.at FROM (" ++ PLAN_RUNS ++ ") pr " ++
    "JOIN main.run r ON r.id=pr.run WHERE r.supervisor<>''" ++
    ") y GROUP BY y.plan,y.session,y.role";

fn database_name(database: Database) []const u8 {
    return switch (database) {
        .project => "main",
        .planner => "planner",
        .session => "conversation",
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
        const value = if (column.path) |path|
            try arena.print("json_extract({s}, '{s}')", .{ base, path })
        else if (column.cast_integer)
            try arena.print("CAST({s} AS INTEGER)", .{base})
        else
            base;
        if (raw) return value;
        const coded = column.coded orelse return value;
        var out: Writer.Allocating = .init(arena);
        try out.writer.print("CASE {s}", .{value});
        for (coded.names(), 0..) |name, index| {
            try out.writer.print(" WHEN {d} THEN '{s}'", .{ index, name });
        }
        try out.writer.print(" ELSE {s} END", .{value});
        return out.written();
    }
};

const Builder = struct {
    arena: Allocator,
    from: From,
    used: std.EnumSet(Field) = .{},
    args: Bindings = .empty,
    problem: []const u8 = "",
    caller: Caller,
    step: i64 = 0,
    scope_text: []const u8 = "",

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
        return builder.invalid(try arena.print(
            "query: unknown field {s} in {t}; fields: {s}{s}",
            .{ name, from, try builder.fields(from), suffix },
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
                    return builder.bind(.{ .integer = @intCast(index) });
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

fn find_column(from: From, name: []const u8) ?Column {
    return entities.get(from).column(std.meta.stringToEnum(Field, name) orelse return null);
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
        .string => |v| try arena.print("text {f}", .{std.json.fmt(v, .{})}),
        .array => "a list",
        .object => "a table",
    };
}

const Operator = enum { gt, lt, ge, le, like, in, null };
fn condition(builder: *Builder, out: *Writer, name: []const u8, input: Value) BuildError!void {
    const ref = try builder.resolve(name);
    const arena = builder.arena;
    const raw = try ref.expression(arena, true);
    if (input != .object) {
        const value = try caller_value(builder, ref, name, input);
        switch (value) {
            .null => return builder.invalid(try arena.print(
                "query: where {s}: use {{null=true}} for no value",
                .{name},
            )),
            .array => return builder.invalid(try arena.print(
                "query: where {s} takes a value or an operator table; " ++
                    "a list goes in {{[\"in\"]={{...}}}}",
                .{name},
            )),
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
        const op = std.meta.stringToEnum(Operator, key) orelse return builder.invalid(
            try arena.print("query: unknown operator {s} on {t}.{t}; operators: " ++
                OPERATORS ++ " (or a value for equality)", .{ key, ref.owner, ref.column.name }),
        );
        try operator(builder, out, ref, raw, op, input.object.get(key).?);
    }
}

fn operator(
    builder: *Builder,
    out: *Writer,
    ref: Reference,
    raw: []const u8,
    op: Operator,
    value: Value,
) BuildError!void {
    const arena = builder.arena;
    const column = ref.column;
    switch (op) {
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
                .like, .in, .null => unreachable,
            };
            try out.print(" AND {s} {s} ?", .{ raw, sign });
        },
        .like => {
            if (column.kind != .text) return builder.invalid(try arena.print(
                "query: like is for text; {t}.{t} is {s}",
                .{
                    ref.owner, column.name, kind_text(column.kind),
                },
            ));
            try builder.where_value(ref, value, true);
            try out.print(" AND {s} LIKE ?", .{try ref.expression(arena, false)});
        },
        .in => {
            if (value != .array or value.array.items.len == 0 or value.array.items.len > IN_MAX) {
                return builder.invalid("query: in takes a list of 1 to 100 values, " ++
                    "as {[\"in\"]={...}}");
            }
            try out.print(" AND {s} IN (", .{raw});
            for (value.array.items, 0..) |item, index| {
                try builder.where_value(ref, item, false);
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
            builder.caller.role != .main) builder.caller.id else builder.caller.session },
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

    fn parse(list: *NameList, builder: *Builder, value: Value, what: []const u8) BuildError!void {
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
            else => return builder.invalid(try builder.arena.print(
                "query: {s} is a field name or a list of them",
                .{what},
            )),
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
    const caller = builder.caller;
    const arena = builder.arena;
    switch (builder.from) {
        .steps, .criteria, .entries, .decisions, .plan_runs, .plan_sessions => {
            if (caller.plan == 0 or has_field(where, .plan)) return;
            if (builder.from == .plan_runs and has_field(where, .run)) return;
            if (builder.from == .plan_sessions and has_field(where, .session)) return;
            try out.writeAll(" AND t.plan = ?");
            try builder.bind(.{ .integer = caller.plan });
            if (caller.role != .main and (builder.from == .criteria or builder.from == .entries) and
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
            if (caller.role == .main or has_field(where, .run)) return;
            try out.writeAll(" AND t.run = ?");
            try builder.bind(.{ .string = caller.id });
            builder.scope_text = try arena.print("{s}; run {s} (yours)", .{
                builder.scope_text, caller.id,
            });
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
        => {},
    }
}

fn projections(builder: *Builder, out: *Writer, list: []const []const u8) BuildError!void {
    for (list, 0..) |name, index| {
        const ref = try builder.resolve(name);
        // resolve permits only enum names and one dot, so this alias needs no escaping.
        try out.print("{s}{s} AS \"{s}\"", .{
            if (index == 0) "" else ", ", try ref.expression(builder.arena, false), name,
        });
    }
}

fn build(builder: *Builder, args: Args, limit: u32) BuildError![]const u8 {
    const arena = builder.arena;
    const entity = entities.get(builder.from);
    var group: NameList = .{};
    if (args.group) |value| try group.parse(builder, value, "group");
    const count = if (args.count) |value| switch (value) {
        .bool => value.bool,
        else => return builder.invalid("query: count is true or false"),
    } else false;
    const aggregate = count or group.len != 0;
    var selection: NameList = .{};
    if (aggregate) {
        if (args.select != null) return builder.invalid(
            "query: select does not go with count or group (group names the columns)",
        );
        selection = group;
    } else if (args.select) |value| {
        try selection.parse(builder, value, "select");
    } else {
        for (entity.shown, 0..) |field, index| selection.names[index] = @tagName(field);
        selection.len = @intCast(entity.shown.len);
    }
    var sql: Writer.Allocating = .init(arena);
    try sql.writer.writeAll("WITH root(id) AS (SELECT COALESCE(NULLIF((SELECT supervisor " ++
        "FROM main.run WHERE id=?1),''),?2)), tree(id) AS (SELECT id FROM root UNION SELECT " ++
        "'sup:'||id FROM root UNION SELECT id FROM main.run WHERE supervisor IN root UNION " ++
        "SELECT ?1 UNION SELECT ?2) SELECT ");
    try builder.bind(.{ .string = builder.caller.id });
    try builder.bind(.{ .string = builder.caller.session });
    try projections(builder, &sql.writer, selection.names[0..selection.len]);
    if (aggregate) try sql.writer.print("{s}count(*) AS \"count\"", .{
        if (selection.len == 0) "" else ", ",
    });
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
        => try sql.writer.print(" FROM {s}.\"{s}\" AS t", .{
            database_name(entity.database), entity.table,
        }),
    }
    var tail: Writer.Allocating = .init(arena);
    const condition_text = try scope(builder.from, "t", arena);
    try tail.writer.print(" WHERE {s}", .{condition_text orelse "1"});
    if (builder.scope_text.len == 0) builder.scope_text = if (condition_text == null)
        "project-wide"
    else
        "your session tree";
    const where = if (args.where) |value| switch (value) {
        .object => value.object,
        else => return builder.invalid("query: where is a table of field = value or " ++
            "operators, as where={state=\"done\", created={gt=0}}"),
    } else std.json.ObjectMap.empty;
    for (try sorted_keys(builder, where)) |name| {
        try condition(builder, &tail.writer, name, where.get(name).?);
    }
    try defaults(builder, &tail.writer, where);
    if (group.len != 0) {
        try tail.writer.writeAll(" GROUP BY ");
        for (group.names[0..group.len], 0..) |name, index| {
            try tail.writer.print("{s}\"{s}\"", .{ if (index == 0) "" else ", ", name });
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
        try names.parse(builder, value, "order");
    } else if (aggregate) {
        if (group.len == 0) return;
        names.names[0] = "-count";
        names.len = 1;
    } else {
        const default = entities.get(builder.from).order;
        names.names[0] = try builder.arena.print("{s}{t}", .{
            if (default.descending) "-" else "", default.field,
        });
        names.len = 1;
    }
    try out.writeAll(" ORDER BY ");
    for (names.names[0..names.len], 0..) |name, index| {
        const descending = std.mem.startsWith(u8, name, "-");
        const field = name[@intFromBool(descending)..];
        const expr = if (aggregate and std.mem.eql(u8, field, "count")) "\"count\"" else expr: {
            if (aggregate) {
                const groups = group.names[0..group.len];
                for (groups) |item| {
                    if (std.mem.eql(u8, field, item)) break;
                } else return builder.invalid(try builder.arena.print(
                    "query: order with group is by count or a group field ({s})",
                    .{try std.mem.join(builder.arena, ", ", groups)},
                ));
            }
            const ref = try builder.resolve(field);
            break :expr try ref.expression(builder.arena, false);
        };
        try out.print("{s}{s}{s}", .{
            if (index == 0) "" else ", ", expr, if (descending) " DESC" else "",
        });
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

pub fn tree_id(place: Place, id: []const u8) sqlite.Error!bool {
    if (std.mem.eql(u8, id, place.caller.session)) return true;
    if (std.mem.eql(u8, id, place.caller.id)) return true;
    var statement = try place.project.prepare("WITH root(id) AS (SELECT " ++
        "COALESCE(NULLIF((SELECT supervisor FROM run WHERE id=?2),''),?3)) SELECT 1 " ++
        "WHERE ?1 IN root OR EXISTS (SELECT 1 FROM run WHERE id=?1 AND supervisor IN root)");
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_text(2, place.caller.id);
    try statement.bind_text(3, place.caller.session);
    return statement.step();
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

fn read(place: Place, builder: *Builder, args: Args, sql: []const u8, limit: u32) ReadError!Result {
    const arena = builder.arena;
    const path = try arena.dupeSentinel(u8, place.project.filename(), 0);
    var db = try sqlite.Db.open(path, .read_only);
    defer db.close();
    try db.busy_timeout(2_000);
    try attach(db, "ATTACH DATABASE ? AS planner", place.planner.filename());
    if (entities.get(builder.from).database == .session) {
        const id = if (args.of) |value| value.string else "";
        const session = try session_path(place, arena, id);
        if (session.len == 0) return .{ .failed = true, .text = NO_SESSION };
        try attach(db, "ATTACH DATABASE ? AS conversation", session);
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
            .lessons => "id,topic,title,symptom,cause,fix,paths,created,updated,verified_commit",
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
        return err;
    };
    defer statement.finalize();
    try bind(statement, builder.args.items);
    return render(arena, statement, limit, builder.scope_text);
}

fn read_sql(db: sqlite.Db, builder: *Builder, sql: []const u8, limit: u32) ReadError!Result {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try bind(statement, builder.args.items);
    return render(builder.arena, statement, limit, builder.scope_text);
}

pub const NO_SESSION = "db: this agent keeps no session.db (a jsonl session); " ++
    "give a session or run id, or a path";

pub fn run(place: Place, arena: Allocator, args: Args) Allocator.Error!Result {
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
    var builder: Builder = .{ .arena = arena, .from = from, .caller = place.caller };
    const cap = args.limit orelse Value{ .integer = 20 };
    if (cap != .integer or cap.integer < 1 or cap.integer > ROWS_MAX) return .{
        .failed = true,
        .text = "query: limit is an integer from 1 to 200",
    };
    const limit: u32 = @intCast(cap.integer);
    if (args.of) |value| {
        if (entities.get(from).database != .session) return .{
            .failed = true,
            .text = try arena.print(
                "query: of is for messages and session_settings; {t} is in the {t} database",
                .{ from, entities.get(from).database },
            ),
        };
        if (value != .string or !valid_id(value.string)) return .{
            .failed = true,
            .text = "query: of is a session or run id (s_... or yw_...)",
        };
        const allowed = tree_id(place, value.string) catch |err| return read_failure(arena, err);
        if (!allowed) return .{ .failed = true, .text = try arena.print(
            "query: of={s} is not of your session tree (your session and its runs)",
            .{value.string},
        ) };
        builder.scope_text = try arena.print("session {s} (of your tree)", .{value.string});
    } else if (entities.get(from).database == .session) builder.scope_text = "your session";
    caller_step(place, &builder) catch |err| return read_failure(arena, err);
    const sql = build(&builder, args, limit) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = builder.problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return read(place, &builder, args, sql, limit) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => error.OutOfMemory,
        else => read_failure(arena, err),
    };
}

fn caller_step(place: Place, builder: *Builder) sqlite.Error!void {
    if (place.caller.role != .main) {
        var row = try place.project.prepare(
            "SELECT CAST(plan AS INTEGER), step FROM run WHERE id=?",
        );
        defer row.finalize();
        try row.bind_text(1, place.caller.id);
        if (try row.step()) {
            const plan = row.column_int(0);
            if (plan != 0) builder.caller.plan = plan;
            builder.step = row.column_int(1);
        }
    }
    if (builder.step != 0 or builder.caller.plan == 0) return;
    var row = try place.planner.prepare("SELECT n FROM step WHERE plan=? AND who=? " ++
        "AND state=1 ORDER BY n LIMIT 1");
    defer row.finalize();
    try row.bind_int(1, builder.caller.plan);
    try row.bind_text(2, builder.caller.id);
    if (try row.step()) builder.step = row.column_int(0);
}

fn read_failure(arena: Allocator, err: ReadError) Allocator.Error!Result {
    return .{ .failed = true, .text = try arena.print("query failed: {t}", .{err}) };
}

const CELL_BYTES_MAX = 4_000;
const ROW_BYTES_MAX = 1 << 20;
const COLUMNS_MAX = 256;

pub fn render(
    arena: Allocator,
    statement: sqlite.Statement,
    limit: u32,
    scope_text: []const u8,
) ReadError!Result {
    const columns = statement.column_count();
    if (columns > COLUMNS_MAX) return error.TooBig;
    var header: [COLUMNS_MAX][]const u8 = undefined;
    var text: Writer.Allocating = .init(arena);
    var rows: Writer.Allocating = .init(arena);
    if (scope_text.len != 0) try text.writer.print("scope: {s}\n", .{scope_text});
    for (0..columns) |index| {
        if (index != 0) try text.writer.writeByte('\t');
        // A first step can reprepare the statement and free its column names.
        header[index] = try arena.dupe(u8, statement.column_name(@intCast(index)));
        try text.writer.writeAll(header[index]);
    }
    try text.writer.writeByte('\n');
    try rows.writer.writeByte('[');
    var count: u32 = 0;
    var more = false;
    while (try statement.step()) : (count += 1) {
        if (count == limit or text.written().len > ROW_BYTES_MAX) {
            more = true;
            break;
        }
        if (count != 0) try rows.writer.writeByte(',');
        try rows.writer.writeByte('{');
        for (header[0..columns], 0..) |name, index| {
            if (index != 0) {
                try rows.writer.writeByte(',');
                try text.writer.writeByte('\t');
            }
            try rows.writer.print("{f}:", .{std.json.fmt(name, .{})});
            try cell(arena, &rows.writer, &text.writer, statement, @intCast(index));
        }
        try rows.writer.writeByte('}');
        try text.writer.writeByte('\n');
    }
    try rows.writer.writeByte(']');
    if (more) try text.writer.print("… more rows (limit={d}, or LIMIT/OFFSET in the sql)", .{
        @min(limit * 2, 2_000),
    }) else try text.writer.print("({d} row{s})", .{ count, if (count == 1) "" else "s" });
    var details: Writer.Allocating = .init(arena);
    try details.writer.writeAll("{\"columns\":");
    try details.writer.print("{f},\"rows\":{s},\"count\":{d},\"more\":{},", .{
        std.json.fmt(header[0..columns], .{}), rows.written(), count, more,
    });
    if (scope_text.len != 0) try details.writer.print("\"scope\":{f},", .{
        std.json.fmt(try arena.print("scope: {s}", .{scope_text}), .{}),
    });
    try details.writer.print("\"text\":{f}", .{std.json.fmt(text.written(), .{})});
    try details.writer.writeByte('}');
    return .{ .text = text.written(), .details_json = details.written() };
}

fn cell(
    arena: Allocator,
    json: *Writer,
    text: *Writer,
    statement: sqlite.Statement,
    index: u32,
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
            if (value.len <= CELL_BYTES_MAX) break :str value;
            var cut: usize = CELL_BYTES_MAX;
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
