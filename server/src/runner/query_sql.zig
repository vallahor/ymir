//! Unified declarative SQLite `query{}` backend:
//! - Omitted `db`: enhanced Ymir entities (100% backward compatible with `subagent/query.zig`).
//! - Generic `db="project"|"planner"|"session"|<run_id>|"path/to.db"`: schema + FK introspection,
//!   auto-FK dot-path LEFT JOINs, CTEs (`with`), full operator/agg/having/format suite, and
//!   `db_read` security enforcement (path admission, no-follow, trusted_schema=OFF, anti-secrets,
//!   cross-session/project lock checks, and per-call SQLite work limits).
//! - Session-scoped `qid` pagination (`continue="<qid>"`) and refinement (`from="<qid>"`),
//!   batch execution (`queries={...}`), and partial execution with `did_you_mean` issues.
const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const Query = @import("../subagent/query.zig");
const db_read = @import("db_read.zig");
const query_session = @import("query_session.zig");
const peer = @import("../policy/peer.zig");
const model_text = @import("../harness/model_text.zig");
const context_budget = @import("../codemode/context_budget.zig");
const file_query = @import("../scout/file_query.zig");
const query_next = @import("../scout/query_next.zig");
const query_time = @import("../scout/query_time.zig");
const repo_query = @import("../scout/repo_query.zig");
const dep_graph = @import("../scout/dep_graph.zig");
const git_query = @import("../scout/git_query.zig");
const obs_query = @import("obs_query.zig");
const Result = @import("../codemode/catalog.zig").Result;
const db_module = @import("../subagent/db.zig");
const run_module = @import("../subagent/run.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const Writer = std.Io.Writer;

pub const Session = query_session.Session;

pub const Options = struct {
    session: ?*Session = null,
    stop: ?*const std.atomic.Value(bool) = null,
    deadline_ms: ?i64 = null,
};

const ArgKey = enum {
    db,
    from,
    sql,
    schema,
    args,
    where,
    select,
    group,
    agg,
    having,
    order,
    limit,
    offset,
    format,
    slice,
    full,
    with,
    @"continue",
    queries,
    of,
    count,
    by,
    project,
    partial,
    _rows_limit,
};

const LogicalKey = enum { any, not };

/// Closed set of accepted `where` operators including forgiving aliases.
const SqlWhereOp = enum {
    // The first name: a short unknown operator is as near to it as to `ne`, and the hint is
    // the first near name.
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

    fn to_operator(op: SqlWhereOp) Query.Operator {
        return switch (op) {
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

    fn canonical_name(op: SqlWhereOp) []const u8 {
        return @tagName(op.to_operator());
    }
};
const SQL_WHERE_OP_NAMES = blk: {
    const fields = @typeInfo(SqlWhereOp).@"enum".field_names;
    var arr: [fields.len][]const u8 = undefined;
    for (fields, 0..) |f, i| arr[i] = f;
    break :blk arr;
};

const OrderDir = enum { asc, desc };
const OrderSpec = struct { field: []const u8, desc: bool };

fn parse_order_spec(raw: []const u8) OrderSpec {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .{ .field = "", .desc = false };
    if (trimmed[0] == '-') {
        return .{ .field = std.mem.trim(u8, trimmed[1..], " \t"), .desc = true };
    }
    if (trimmed[0] == '+') {
        return .{ .field = std.mem.trim(u8, trimmed[1..], " \t"), .desc = false };
    }
    if (std.mem.findLastAny(u8, trimmed, " \t")) |sp| {
        const tail = trimmed[sp + 1 ..];
        var low_buf: [8]u8 = undefined;
        if (tail.len <= low_buf.len) {
            for (tail, 0..) |c, i| low_buf[i] = std.ascii.toLower(c);
            if (std.meta.stringToEnum(OrderDir, low_buf[0..tail.len])) |dir| {
                const field = std.mem.trimEnd(u8, trimmed[0..sp], " \t");
                return .{ .field = field, .desc = dir == .desc };
            }
        }
    }
    return .{ .field = trimmed, .desc = false };
}

pub const YmirEntity = enum {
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
    handoffs,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const fields = @typeInfo(YmirEntity).@"enum".field_names;
        var arr: [fields.len][]const u8 = undefined;
        for (fields, 0..) |f, i| arr[i] = f;
        const final = arr;
        break :blk &final;
    };
};

pub fn is_ymir_entity(name: []const u8) bool {
    return std.meta.stringToEnum(YmirEntity, name) != null;
}

const SCHEMA_HEAD = "strict fields: use only these names (entity: columns)\n";
const SCHEMA_FILTER = "\nfilter keys: :where{<column>=value} or :where{<column>={op=value}}, " ++
    "with the columns above";

/// The text of `db{from="<entity>", schema=true}` for each entity `from=` reads: Ymir
/// entities, repository/AST tables, graph, Git, observability and structured-file tables.
/// Null: the name is not an entity.
pub fn entity_schema(arena: Allocator, from_name: []const u8) Allocator.Error!?[]const u8 {
    if (std.meta.stringToEnum(YmirEntity, from_name)) |entity| {
        const head = switch (entity) {
            .handoffs => SCHEMA_HEAD ++ "handoffs: " ++ HANDOFF_COLUMN_NAMES,
            else => (try Query.entity_schema_text(arena, from_name)) orelse return null,
        };
        return try std.mem.concat(arena, u8, &.{ head, SCHEMA_FILTER });
    }
    const columns = (try entity_columns(arena, from_name)) orelse return null;
    return try std.mem.concat(arena, u8, &.{
        SCHEMA_HEAD,
        from_name,
        ": ",
        try std.mem.join(arena, ", ", columns),
        SCHEMA_FILTER,
    });
}

/// The columns `entity_schema` names for `from_name`; null: the name is not an entity.
pub fn entity_columns(
    arena: Allocator,
    from_name: []const u8,
) Allocator.Error!?[]const []const u8 {
    if (std.meta.stringToEnum(YmirEntity, from_name)) |entity| return switch (entity) {
        .handoffs => &HANDOFF_COLUMNS,
        else => Query.field_names_of(arena, from_name),
    };
    // `imports` reads the graph table unless an AST key routes it (coordination.classify_entity).
    return if (std.meta.stringToEnum(dep_graph.GraphTable, from_name)) |table|
        dep_graph.table_columns(table)
    else if (std.meta.stringToEnum(repo_query.RepoEntity, from_name)) |entity|
        repo_query.entity_columns(entity)
    else if (std.meta.stringToEnum(git_query.GitTable, from_name)) |table|
        git_query.table_columns(table)
    else if (std.meta.stringToEnum(obs_query.ObsTable, from_name)) |table|
        obs_query.table_columns(table)
    else if (std.meta.stringToEnum(file_query.FileTable, from_name)) |table|
        file_query.default_columns_for(table)
    else
        null;
}

/// One column of an entity in the rows of `entity_schema_result`.
const EntityColumn = struct { entity: []const u8, column: []const u8 };

/// `db{from="<entity>", schema=true}`: the `entity_schema` text, and one row per column
/// in the shape of `db{target=..., schema=true}` (columns, rows, count, more, text).
/// Null: the name is not an entity.
pub fn entity_schema_result(arena: Allocator, from_name: []const u8) Allocator.Error!?Result {
    const text = (try entity_schema(arena, from_name)) orelse return null;
    const columns = (try entity_columns(arena, from_name)) orelse return null;
    const rows = try arena.alloc(EntityColumn, columns.len);
    for (rows, columns) |*row, column| row.* = .{ .entity = from_name, .column = column };
    const details = try std.json.Stringify.valueAlloc(arena, .{
        .columns = &[_][]const u8{ "entity", "column" },
        .rows = rows,
        .count = rows.len,
        .more = false,
        .text = text,
    }, .{});
    return .{ .text = text, .details_json = details };
}

/// The schema result when `obj` is `{from="<entity>", schema=true}` with no db, sql or args;
/// null otherwise.
pub fn schema_request_result(
    arena: Allocator,
    obj: std.json.ObjectMap,
) Allocator.Error!?Result {
    const schema_val = obj.get("schema") orelse return null;
    if (schema_val != .bool or !schema_val.bool) return null;
    for ([_][]const u8{ "db", "sql", "args" }) |key| {
        if (obj.get(key)) |v| if (v != .null) return null;
    }
    const from_val = obj.get("from") orelse return null;
    if (from_val != .string or from_val.string.len == 0) return null;
    return entity_schema_result(arena, from_val.string);
}

const SafeFieldAlias = enum {
    from,
    to,
    head,
    summary,
    text,
    created,
    created_at,
    updated_at,
    is_error,
};

fn map_ymir_alias(from_name: []const u8, col: []const u8) []const u8 {
    const entity = std.meta.stringToEnum(YmirEntity, from_name) orelse return col;
    const alias = std.meta.stringToEnum(SafeFieldAlias, col) orelse return col;
    return switch (entity) {
        .mail => switch (alias) {
            .from => "sender",
            .to => "recipient",
            .created, .created_at => "at",
            else => col,
        },
        .runs => switch (alias) {
            .head => "branch",
            .summary => "answer",
            .created_at => "created",
            else => col,
        },
        .created => switch (alias) {
            .created => "created_at",
            else => col,
        },
        .plans,
        .lessons,
        .backlog,
        .commitments,
        .commitment_parts,
        .requests,
        .sessions,
        => switch (alias) {
            .created_at => "created",
            .updated_at => "updated",
            else => col,
        },
        .decisions, .handoffs => switch (alias) {
            .created_at => "created",
            else => col,
        },
        .entries => switch (alias) {
            .created_at => "created",
            .text => "body",
            else => col,
        },
        .steps => switch (alias) {
            .updated_at => "updated",
            else => col,
        },
        // `from` is no alias on messages: a message has a role, and only mail has a sender.
        .messages => switch (alias) {
            .created, .created_at => "at",
            .is_error => "error",
            else => col,
        },
        .events,
        .settings,
        .session_settings,
        .plan_runs,
        .plan_sessions,
        .reports,
        .checks,
        .branches,
        .reviews,
        => switch (alias) {
            .created, .created_at => "at",
            else => col,
        },
        else => col,
    };
}

fn resolve_generic_alias(
    table: *const query_session.TableInfo,
    col: []const u8,
) ?query_session.ColumnInfo {
    const alias = std.meta.stringToEnum(SafeFieldAlias, col) orelse return null;
    const target: []const u8 = switch (alias) {
        .from => "sender",
        .to => "recipient",
        .head => "branch",
        .summary => "answer",
        .text => "body",
        .created => "at",
        .created_at => "created",
        .updated_at => "updated",
        .is_error => "error",
    };
    return table.find_column(target);
}

pub const TopAlias = enum {
    table,
    filter,
    fields,
    cols,
    columns,
    sort,
    order_by,
    max,
    take,
    skip,

    pub fn canonical(alias: TopAlias) []const u8 {
        return switch (alias) {
            .table => "from",
            .filter => "where",
            .fields, .cols, .columns => "select",
            .sort, .order_by => "order",
            .max, .take => "limit",
            .skip => "offset",
        };
    }
};

pub const TopAliasResult = union(enum) {
    ok: std.json.ObjectMap,
    err: []const u8,
};

/// Normalizes forgiving top-level aliases when the canonical key is absent.
/// Fails closed if both an alias and its canonical key (or two aliases for the same canonical key)
/// are supplied, and leaves genuinely unknown keys untouched for strict validation.
pub fn normalize_top_aliases(
    arena: Allocator,
    raw: std.json.ObjectMap,
) Allocator.Error!TopAliasResult {
    var has_alias = false;
    var check_it = raw.iterator();
    while (check_it.next()) |entry| {
        if (std.meta.stringToEnum(TopAlias, entry.key_ptr.*) != null) {
            has_alias = true;
            break;
        }
    }
    if (!has_alias) return .{ .ok = raw };

    var out: std.json.ObjectMap = .empty;
    for (try sorted_object_keys(arena, raw)) |key| {
        const val = raw.get(key).?;
        if (std.meta.stringToEnum(TopAlias, key)) |alias| {
            const target = alias.canonical();
            if (raw.contains(target) or out.contains(target)) {
                const what = try arena.print(
                    "query: conflicting alias '{s}' (already specified '{s}')",
                    .{ key, target },
                );
                const next = try query_next.render_call(
                    arena,
                    try query_next.rename_arg(arena, raw, key, null),
                );
                return .{ .err = try format_error_prompt(arena, what, next) };
            }
            try out.put(arena, target, val);
        } else {
            try out.put(arena, key, val);
        }
    }
    return .{ .ok = out };
}

fn active_budget() context_budget.ContextBudget {
    return context_budget.active() orelse context_budget.ContextBudget.for_tier(.standard);
}

fn format_error_prompt(
    arena: Allocator,
    what: []const u8,
    next_step: []const u8,
) Allocator.Error![]const u8 {
    return arena.print("Error: {s}\nNext step: {s}", .{ what, next_step });
}

/// Words that Lua reserves: a table key with one of these names needs the `["key"]` form.
const LUA_RESERVED_WORDS: std.StaticStringMap(void) = .initComptime(.{
    .{"and"},   .{"break"}, .{"do"},       .{"else"},  .{"elseif"}, .{"end"},
    .{"false"}, .{"for"},   .{"function"}, .{"goto"},  .{"if"},     .{"in"},
    .{"local"}, .{"nil"},   .{"not"},      .{"or"},    .{"repeat"}, .{"return"},
    .{"then"},  .{"true"},  .{"until"},    .{"while"},
});

/// `key` as a Lua table key: the bare name, or `["key"]` when the name is not an identifier
/// or is a reserved word (`in`, `not`), which a bare key cannot be.
fn lua_table_key(arena: Allocator, key: []const u8) Allocator.Error![]const u8 {
    const is_ident = blk: {
        if (key.len == 0) break :blk false;
        if (!(std.ascii.isAlphabetic(key[0]) or key[0] == '_')) break :blk false;
        for (key[1..]) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '_')) break :blk false;
        }
        break :blk !LUA_RESERVED_WORDS.has(key);
    };
    if (is_ident) return key;
    return arena.print("[{s}]", .{try file_query.quote_lua_string(arena, key)});
}

fn ensure_error_prompt(
    arena: Allocator,
    from_name: []const u8,
    db_name: []const u8,
    err_text: []const u8,
) Allocator.Error![]const u8 {
    if (std.mem.startsWith(u8, err_text, "Error: ") and
        std.mem.find(u8, err_text, "Next step:") != null)
    {
        return err_text;
    }
    const next = if (from_name.len > 0 and
        std.meta.stringToEnum(YmirEntity, from_name) != null and
        (db_name.len == 0 or std.meta.stringToEnum(NamedDb, db_name) != null))
        try arena.print("db{{from={s}}}:limit(20)", .{
            try file_query.quote_lua_string(arena, from_name),
        })
    else if (db_name.len > 0 and from_name.len > 0)
        try arena.print("db{{target={s}, from={s}}}:limit(20)", .{
            try file_query.quote_lua_string(arena, db_name),
            try file_query.quote_lua_string(arena, from_name),
        })
    else if (db_name.len > 0)
        try arena.print("db{{target={s}, schema=true}}", .{
            try file_query.quote_lua_string(arena, db_name),
        })
    else if (from_name.len > 0)
        try arena.print("db{{from={s}}}:limit(20)", .{
            try file_query.quote_lua_string(arena, from_name),
        })
    else
        "db{from=\"runs\"}:limit(20)";
    if (std.mem.startsWith(u8, err_text, "Error: ")) {
        return arena.print("{s}\nNext step: {s}", .{ err_text, next });
    }
    return format_error_prompt(arena, err_text, next);
}

const BATCH_MAX: usize = 16;
const CTE_MAX: usize = 8;
const JOIN_HOPS_MAX: usize = 4;
const IN_MAX: usize = 100;
const FIELDS_MAX: usize = 64;

const BuildError = Allocator.Error || Writer.Error || error{InvalidQuery};

/// Unified SQLite `query{}` entrypoint for Lane C wiring.
pub fn run_sql_query(
    place: Query.Place,
    io: std.Io,
    arena: Allocator,
    args_json: []const u8,
    opts: Options,
) Allocator.Error!Result {
    const text = if (args_json.len == 0) "{}" else args_json;
    const parsed = std.json.parseFromSliceLeaky(Value, arena, text, .{
        .allocate = .alloc_always,
    }) catch return .{
        .failed = true,
        .text = "Error: query: invalid JSON arguments.\n" ++
            "Next step: pass a valid Lua table to db{from=\"runs\"}:limit(20).",
    };
    return run_sql_query_value(place, io, arena, parsed, opts);
}

pub fn run_sql_query_value(
    place: Query.Place,
    io: std.Io,
    arena: Allocator,
    root: Value,
    opts: Options,
) Allocator.Error!Result {
    if (root != .object) return .{
        .failed = true,
        .text = "Error: query: arguments must be a JSON object.\n" ++
            "Next step: call db{from=\"runs\"}:limit(20).",
    };
    const obj = root.object;
    if (obj.get("queries")) |qval| {
        return run_batch(place, io, arena, obj, qval, opts);
    }
    return run_single(place, io, arena, obj, opts, false);
}

fn run_batch(
    place: Query.Place,
    io: std.Io,
    arena: Allocator,
    parent: std.json.ObjectMap,
    qval: Value,
    opts: Options,
) Allocator.Error!Result {
    if (qval != .object or qval.object.count() == 0) return .{
        .failed = true,
        .text = "Error: query: queries must be a non-empty object of named query specs.\n" ++
            "Next step: local a = db{from=\"runs\"}:limit(10)",
    };
    if (qval.object.count() > BATCH_MAX) return .{
        .failed = true,
        .text = "Error: query: queries supports at most 16 named sub-queries per call.\n" ++
            "Next step: local a = db{from=\"runs\"}:limit(10)",
    };
    const keys = try sorted_object_keys(arena, qval.object);
    var out_text: Writer.Allocating = .init(arena);
    var out_json: Writer.Allocating = .init(arena);
    out_json.writer.writeAll("{\"queries\":{") catch return error.OutOfMemory;
    var any_failed = false;

    for (keys, 0..) |name, idx| {
        const sub = qval.object.get(name).?;
        if (idx != 0) {
            out_json.writer.writeByte(',') catch return error.OutOfMemory;
            out_text.writer.writeByte('\n') catch return error.OutOfMemory;
        }
        out_json.writer.print("{f}:", .{std.json.fmt(name, .{})}) catch return error.OutOfMemory;
        out_text.writer.print("=== {s} ===\n", .{name}) catch return error.OutOfMemory;
        if (sub != .object) {
            any_failed = true;
            const msg = "query: each entry in queries must be an object";
            out_json.writer.print("{{\"failed\":true,\"text\":{f}}}", .{
                std.json.fmt(msg, .{}),
            }) catch return error.OutOfMemory;
            out_text.writer.print("{s}\n", .{msg}) catch return error.OutOfMemory;
            continue;
        }
        // Merge inherited top-level defaults (db, of, project, format, slice, full, partial).
        var merged: std.json.ObjectMap = .empty;
        const inherited = [_][]const u8{
            "db", "of", "project", "format", "slice", "full", "partial",
        };
        for (inherited) |k| {
            if (parent.get(k)) |v| try merged.put(arena, k, v);
        }
        var it = sub.object.iterator();
        while (it.next()) |entry| {
            try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);
        }
        const sub_res = try run_single(place, io, arena, merged, opts, true);
        if (sub_res.failed) {
            any_failed = true;
            out_json.writer.print("{{\"failed\":true,\"text\":{f}}}", .{
                std.json.fmt(sub_res.text, .{}),
            }) catch return error.OutOfMemory;
            out_text.writer.print("error: {s}\n", .{sub_res.text}) catch return error.OutOfMemory;
        } else {
            if (sub_res.details_json.len > 0) {
                out_json.writer.writeAll(sub_res.details_json) catch return error.OutOfMemory;
            } else {
                out_json.writer.print("{{\"text\":{f}}}", .{
                    std.json.fmt(sub_res.text, .{}),
                }) catch return error.OutOfMemory;
            }
            out_text.writer.print("{s}\n", .{sub_res.text}) catch return error.OutOfMemory;
        }
    }

    out_json.writer.print("}},\"count\":{d},\"failed\":{},\"text\":{f}}}", .{
        keys.len, any_failed, std.json.fmt(out_text.written(), .{}),
    }) catch return error.OutOfMemory;
    return .{
        .text = out_text.written(),
        .details_json = out_json.written(),
        .failed = any_failed,
    };
}

fn run_single(
    place: Query.Place,
    io: std.Io,
    arena: Allocator,
    input_obj: std.json.ObjectMap,
    opts: Options,
    in_batch: bool,
) Allocator.Error!Result {
    const raw_obj = switch (try normalize_top_aliases(arena, input_obj)) {
        .ok => |obj| obj,
        .err => |msg| return .{ .failed = true, .text = msg },
    };

    if (in_batch and raw_obj.get("queries") != null) return .{
        .failed = true,
        .text = "Error: query: nested queries inside queries are not allowed.\n" ++
            "Next step: local a = db{from=\"runs\"}:limit(10)",
    };

    const partial_flag = if (raw_obj.get("partial")) |pv| switch (pv) {
        .bool => pv.bool,
        else => return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                "query: partial is true or false",
                try query_next.render_call(
                    arena,
                    try query_next.rename_arg(arena, input_obj, "partial", null),
                ),
            ),
        },
    } else false;

    // Validate top-level keys against ArgKey; collect unknown keys when partial=true.
    var initial_issues: std.ArrayList(Query.Issue) = .empty;
    const all_arg_names = comptime blk: {
        const fields = @typeInfo(ArgKey).@"enum".field_names;
        var arr: [fields.len][]const u8 = undefined;
        for (fields, 0..) |f, i| arr[i] = f;
        break :blk arr;
    };
    for (try sorted_object_keys(arena, raw_obj)) |key| {
        if (std.meta.stringToEnum(ArgKey, key) == null) {
            const dym = try Query.suggest_closest(arena, key, &all_arg_names);
            const msg = if (dym.len > 0)
                try arena.print("query: unknown field '{s}'; did you mean '{s}'?", .{ key, dym })
            else
                try arena.print("query: unknown field '{s}'", .{key});
            if (!partial_flag) {
                const next = try query_next.render_call(
                    arena,
                    try query_next.rename_arg(arena, raw_obj, key, if (dym.len > 0) dym else null),
                );
                return .{ .failed = true, .text = try format_error_prompt(arena, msg, next) };
            }
            try initial_issues.append(arena, .{
                .kind = .unknown_field,
                .field = key,
                .message = msg,
                .did_you_mean = dym,
            });
        }
    }

    // Resolve `continue="<qid>"` or `from="<qid>"` against session QID store.
    var effective_obj = raw_obj;
    var continuing_qid: []const u8 = "";
    var parent_non_cloneable = false;

    if (raw_obj.get("continue")) |cv| {
        if (cv != .string or cv.string.len == 0) return .{
            .failed = true,
            .text = "Error: query: continue takes a qid string (e.g. \"q1-ab\").\n" ++
                "Next step: r:next()",
        };
        const session = opts.session orelse return .{
            .failed = true,
            .text = "Error: query: continue requires an active query session.\n" ++
                "Next step: db{from=\"runs\"}:limit(20)",
        };
        const entry = session.qids.get(cv.string) orelse return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                try arena.print("query: unknown qid '{s}'", .{cv.string}),
                try query_next.render_call(
                    arena,
                    try query_next.without_source(arena, raw_obj, "continue", "runs"),
                ),
            ),
        };
        if (session.virtual_handles.get(cv.string)) |vh| {
            if (!vh.cloneable) parent_non_cloneable = true;
        }
        const base_val = std.json.parseFromSliceLeaky(Value, arena, entry.spec_json, .{
            .allocate = .alloc_always,
        }) catch return .{
            .failed = true,
            .text = "Error: query: stored qid spec is invalid.\n" ++
                "Next step: db{from=\"runs\"}:limit(20)",
        };
        if (base_val != .object) return .{
            .failed = true,
            .text = "Error: query: stored qid spec is not an object.\n" ++
                "Next step: db{from=\"runs\"}:limit(20)",
        };
        var merged = try clone_object(arena, base_val.object);
        const step = if (entry.returned_count > 0) entry.returned_count else entry.last_limit;
        const next_offset: i64 = @as(i64, entry.last_offset) + @as(i64, step);
        try merged.put(arena, "offset", .{ .integer = next_offset });
        // Allow overriding limit, format, slice, full, by, partial on continue.
        const overrides = [_][]const u8{ "limit", "format", "slice", "full", "by", "partial" };
        for (overrides) |k| {
            if (raw_obj.get(k)) |v| try merged.put(arena, k, v);
        }
        effective_obj = merged;
        continuing_qid = entry.qid;
    } else if (raw_obj.get("from")) |fv| {
        if (fv == .string and query_session.looks_like_qid(fv.string)) {
            if (opts.session) |session| {
                if (session.qids.get(fv.string)) |entry| {
                    if (session.virtual_handles.get(fv.string)) |vh| {
                        if (!vh.cloneable) parent_non_cloneable = true;
                    }
                    const base_val = std.json.parseFromSliceLeaky(Value, arena, entry.spec_json, .{
                        .allocate = .alloc_always,
                    }) catch return .{
                        .failed = true,
                        .text = "Error: query: stored qid spec is invalid.\n" ++
                            "Next step: db{from=\"runs\"}:limit(20)",
                    };
                    if (base_val == .object) {
                        effective_obj = try merge_refinement(arena, base_val.object, raw_obj);
                    }
                } else {
                    return .{
                        .failed = true,
                        .text = try format_error_prompt(
                            arena,
                            try arena.print("query: unknown qid '{s}'", .{fv.string}),
                            try query_next.render_call(
                                arena,
                                try query_next.without_source(arena, raw_obj, "from", "runs"),
                            ),
                        ),
                    };
                }
            } else {
                return .{
                    .failed = true,
                    .text = try format_error_prompt(
                        arena,
                        try arena.print(
                            "query: unknown qid '{s}' (no active query session)",
                            .{fv.string},
                        ),
                        try query_next.render_call(
                            arena,
                            try query_next.without_source(arena, raw_obj, "from", "runs"),
                        ),
                    ),
                };
            }
        }
    }

    const budget = active_budget();
    const default_rows: u32 = @min(budget.query_default_rows, db_read.ROWS_MAX);

    // Reserve / save QID in session before rendering so details_json includes `qid`.
    var assigned_qid: []const u8 = "";
    var saved_spec_json: []const u8 = "{}";
    const effective_offset: u32 = if (effective_obj.get("offset")) |ov|
        (if (ov == .integer and ov.integer >= 0 and ov.integer <= Query.OFFSET_MAX)
            @intCast(ov.integer)
        else
            0)
    else
        0;
    const effective_limit: u32 = if (effective_obj.get("limit")) |lv|
        (if (lv == .integer and lv.integer >= 1 and lv.integer <= db_read.ROWS_MAX)
            @intCast(lv.integer)
        else
            default_rows)
    else
        default_rows;

    if (opts.session) |session| {
        if (continuing_qid.len > 0) {
            assigned_qid = continuing_qid;
            if (session.qids.get(continuing_qid)) |ce| {
                saved_spec_json = try arena.dupe(u8, ce.spec_json);
            } else {
                saved_spec_json = try serialize_object_without(arena, effective_obj, "_rows_limit");
            }
        } else {
            saved_spec_json = try serialize_object_without(arena, effective_obj, "_rows_limit");
            assigned_qid = try session.save_qid(
                saved_spec_json,
                effective_offset,
                effective_limit,
                0,
                false,
            );
        }
    }

    // Route: omitted/null `db` -> Ymir entities; string `db` -> generic SQLite engine
    // (declarative `from=`, or read-only raw SQL / schema via `sql=` / `schema=true`).
    const db_val = effective_obj.get("db");
    const is_ymir = (db_val == null or db_val.? == .null);
    const db_name = if (db_val) |dv| (if (dv == .string) dv.string else "") else "";
    const from_name = if (effective_obj.get("from")) |fv|
        (if (fv == .string) fv.string else "")
    else
        "";
    const schema_val = effective_obj.get("schema");
    const sql_val = effective_obj.get("sql");
    const args_val = effective_obj.get("args");
    if (schema_val) |sv| {
        if (sv != .null and sv != .bool) return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                "query: schema is true or false",
                "db{target=\"project\", schema=true}",
            ),
        };
    }
    const schema_true = if (schema_val) |sv| (sv == .bool and sv.bool) else false;
    const has_sql = sql_val != null and sql_val.? != .null;
    const has_args = args_val != null and args_val.? != .null;
    if (is_ymir and schema_true and !has_sql and !has_args and from_name.len > 0) {
        if (try entity_schema_result(arena, from_name)) |schema| return schema;
    }
    if (is_ymir) if (std.meta.stringToEnum(YmirEntity, from_name)) |entity| switch (entity) {
        .handoffs => return run_handoffs(
            place,
            arena,
            effective_obj,
            active_budget().query_body_bytes_max,
        ),
        else => {},
    };

    if (sql_val) |sv| {
        if (sv != .null and sv != .string) return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                "query: sql must be a string",
                "db{target=\"project\", sql=\"SELECT id, state FROM run LIMIT 5\"}",
            ),
        };
    }
    if (args_val) |av| {
        if (av != .null and av != .array and !(av == .object and av.object.count() == 0)) return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                "query: args must be a list of values",
                "db{target=\"app.db\", sql=\"SELECT * FROM items WHERE id = ?\", args={1}}",
            ),
        };
    }
    if (schema_true or has_sql or has_args) {
        if (is_ymir) {
            return .{
                .failed = true,
                .text = try format_error_prompt(
                    arena,
                    "query: sql/schema requires db=\"project\"|\"planner\"|\"session\"|" ++
                        "\"ymir\"|id|path",
                    "db{target=\"project\", schema=true}",
                ),
            };
        }
        if (db_val.? != .string or db_val.?.string.len == 0) {
            return .{
                .failed = true,
                .text = try format_error_prompt(
                    arena,
                    "query: db must be a non-empty database name or path",
                    "db{target=\"project\", schema=true}",
                ),
            };
        }
        return run_raw_db(place, io, arena, db_val.?.string, effective_obj, opts);
    }

    if (!is_ymir) {
        if (db_val.? != .string or db_val.?.string.len == 0) {
            return .{
                .failed = true,
                .text = try format_error_prompt(
                    arena,
                    "query: db must be a non-empty database name or path",
                    "db{target=\"project\", from=\"run\"}:limit(20)",
                ),
            };
        }
        if (effective_obj.get("from") == null) {
            const qdb = try file_query.quote_lua_string(arena, db_val.?.string);
            return .{
                .failed = true,
                .text = try format_error_prompt(
                    arena,
                    "query: missing from, schema=true, or sql for db=",
                    try arena.print("db{{target={s}, schema=true}}", .{qdb}),
                ),
            };
        }
    } else if (effective_obj.get("from") == null) {
        return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                "query: give from=\"entity\", or db=... with schema=true or sql=\"SELECT ...\"",
                "db{from=\"runs\"}:limit(20)",
            ),
        };
    }

    // Normalize forgiving where operators, order syntax, and safe field aliases.
    const norm_res = try normalize_query_object(arena, effective_obj, from_name, is_ymir);
    switch (norm_res) {
        .err => |msg| return .{ .failed = true, .text = msg },
        .ok => |norm_obj| effective_obj = norm_obj,
    }
    if (is_ymir) {
        const own = if (raw_obj.get("continue") == null) raw_obj else effective_obj;
        const now_ms = std.Io.Timestamp.now(io, .real).toMilliseconds();
        switch (try query_time.resolve_query(arena, from_name, effective_obj, own, now_ms)) {
            .ok => |resolved| effective_obj = resolved,
            .err => |text| return .{ .failed = true, .text = text },
        }
    }

    // `_rows_limit` comes from a lazy collection whose Lua steps read the rows; it holds with
    // the `limit` that the collection set itself.
    const lua_rows_limit: ?u32 = if (effective_obj.get("count") == null) blk: {
        const rv = effective_obj.get("_rows_limit") orelse break :blk null;
        if (rv == .integer and rv.integer > 0) {
            break :blk @intCast(@min(rv.integer, db_read.ROWS_MAX));
        }
        break :blk null;
    } else null;
    const decoupled_text_limit: ?u32 = if (lua_rows_limit != null)
        (if (is_ymir) @min(default_rows, 200) else default_rows)
    else
        null;
    var result = if (is_ymir) blk: {
        // Apply ContextBudget default row limit when caller omitted `limit` on Ymir query.
        if (effective_obj.get("limit") == null and effective_obj.get("count") == null) {
            const ymir_limit: u32 = if (lua_rows_limit) |lr|
                @max(lr, @min(default_rows, 200))
            else
                @min(default_rows, 200);
            try effective_obj.put(arena, "limit", .{ .integer = @intCast(ymir_limit) });
        }
        const args = object_to_query_args(effective_obj);
        var res = try Query.run_with_options(place, arena, args, .{
            .qid = assigned_qid,
            .initial_issues = initial_issues.items,
            .partial_override = partial_flag,
            .rows_max = lua_rows_limit orelse Query.ROWS_MAX,
        });
        // Graceful partial degradation on `select`: when some selected fields are unknown
        // alongside valid fields, return usable rows + compact warning instead of failing.
        if (res.failed and !partial_flag and effective_obj.get("select") != null and
            std.meta.stringToEnum(YmirEntity, from_name) != null)
        {
            const partial_res = try Query.run_with_options(place, arena, args, .{
                .qid = assigned_qid,
                .initial_issues = initial_issues.items,
                .partial_override = true,
                .rows_max = lua_rows_limit orelse Query.ROWS_MAX,
            });
            if (!partial_res.failed) {
                switch (try check_partial_select(arena, effective_obj, from_name, partial_res)) {
                    .usable => res = partial_res,
                    .all_unknown => |msg| res = .{ .failed = true, .text = msg },
                    .not_select_only => {},
                }
            }
        }
        if (res.failed and !std.mem.startsWith(u8, res.text, "Error: ")) {
            const own = if (raw_obj.get("continue") == null) raw_obj else effective_obj;
            res.text = try wrap_ymir_error_prompt(arena, from_name, own, res.text);
        }
        break :blk res;
    } else blk: {
        break :blk try run_generic_db(
            place,
            io,
            arena,
            db_val.?.string,
            effective_obj,
            opts,
            assigned_qid,
            initial_issues.items,
            partial_flag,
        );
    };

    // Format default table output as compact TOON 4.4 / fx2 text for models.
    const out_fmt: Query.Format = blk: {
        const fv = effective_obj.get("format") orelse break :blk .table;
        if (fv != .string) break :blk .table;
        break :blk std.meta.stringToEnum(Query.Format, fv.string) orelse .table;
    };
    if (result.failed) {
        result.text = try ensure_error_prompt(arena, from_name, db_name, result.text);
        return result;
    }

    const cross_head = extract_cross_head(result.text);
    const project_hint: []const u8 = if (effective_obj.get("project")) |pv|
        (if (pv == .string) pv.string else "")
    else
        "";

    if (out_fmt == .table and result.details_json.len > 0) {
        if (try render_sql_toon(
            arena,
            from_name,
            result.details_json,
            cross_head,
            budget.query_inline_bytes,
            budget.query_body_bytes_max,
            decoupled_text_limit,
        )) |toon_text| {
            result.text = toon_text;
        }
    }

    // Update QID pagination metadata and record handle in `virtual_handles` for deterministic
    // cross-source pipelines and `query={{clone=r.qid}}` subagent handoffs.
    if (assigned_qid.len > 0) {
        if (opts.session) |session| {
            const page = extract_page_info(arena, result.details_json);
            session.qids.update_page(
                assigned_qid,
                effective_offset,
                effective_limit,
                page.count,
                page.more,
            );
            const handle_meta = try extract_sql_handle_paths(
                arena,
                io,
                place.caller.cwd,
                db_name,
                project_hint,
                cross_head,
                result.details_json,
            );
            _ = try session.virtual_handles.save_with_id(
                assigned_qid,
                .sql,
                saved_spec_json,
                result.text,
                result.details_json,
                effective_offset,
                effective_limit,
                page.count,
                page.more,
                handle_meta.paths,
            );
            if (parent_non_cloneable or !handle_meta.cloneable) {
                session.virtual_handles.mark_non_cloneable(assigned_qid);
            }
        }
    }
    return result;
}

const PageInfo = struct { count: u32 = 0, more: bool = false };

fn extract_page_info(arena: Allocator, details_json: []const u8) PageInfo {
    if (details_json.len == 0) return .{};
    const parsed = std.json.parseFromSliceLeaky(Value, arena, details_json, .{
        .allocate = .alloc_always,
    }) catch return .{};
    if (parsed != .object) return .{};
    var info: PageInfo = .{};
    if (parsed.object.get("count")) |cv| {
        if (cv == .integer and cv.integer >= 0) info.count = @intCast(cv.integer);
    }
    if (parsed.object.get("more")) |mv| {
        if (mv == .bool) info.more = mv.bool;
    }
    return info;
}

fn object_to_query_args(obj: std.json.ObjectMap) Query.Args {
    return .{
        .db = obj.get("db"),
        .from = obj.get("from"),
        .where = obj.get("where"),
        .select = obj.get("select"),
        .order = obj.get("order"),
        .limit = obj.get("limit"),
        .offset = obj.get("offset"),
        .count = obj.get("count"),
        .group = obj.get("group"),
        .agg = obj.get("agg"),
        .having = obj.get("having"),
        .format = obj.get("format"),
        .slice = obj.get("slice"),
        .full = obj.get("full"),
        .with = obj.get("with"),
        .@"continue" = obj.get("continue"),
        .queries = obj.get("queries"),
        .of = obj.get("of"),
        .by = obj.get("by"),
        .project = obj.get("project"),
        .partial = obj.get("partial"),
    };
}

fn clone_object(arena: Allocator, src: std.json.ObjectMap) Allocator.Error!std.json.ObjectMap {
    var dst: std.json.ObjectMap = .empty;
    var it = src.iterator();
    while (it.next()) |entry| {
        try dst.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    return dst;
}

fn merge_refinement(
    arena: Allocator,
    base: std.json.ObjectMap,
    override: std.json.ObjectMap,
) Allocator.Error!std.json.ObjectMap {
    var merged = try clone_object(arena, base);
    var it = override.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        // Never overwrite `from` with the qid string itself.
        if (std.meta.stringToEnum(ArgKey, key)) |tag| switch (tag) {
            .from, .@"continue" => continue,
            .where => if (entry.value_ptr.* == .object) {
                if (merged.get("where")) |bw| {
                    if (bw == .object) {
                        var w = try clone_object(arena, bw.object);
                        var wit = entry.value_ptr.object.iterator();
                        while (wit.next()) |we| {
                            try w.put(arena, we.key_ptr.*, we.value_ptr.*);
                        }
                        try merged.put(arena, "where", .{ .object = w });
                        continue;
                    }
                }
            },
            else => {},
        };

        try merged.put(arena, key, entry.value_ptr.*);
    }
    return merged;
}

fn serialize_object(arena: Allocator, obj: std.json.ObjectMap) Allocator.Error![]const u8 {
    var out: Writer.Allocating = .init(arena);
    out.writer.print("{f}", .{std.json.fmt(Value{ .object = obj }, .{})}) catch
        return error.OutOfMemory;
    return out.written();
}
fn serialize_object_without(
    arena: Allocator,
    obj: std.json.ObjectMap,
    omit_key: []const u8,
) Allocator.Error![]const u8 {
    if (obj.get(omit_key) == null) return serialize_object(arena, obj);
    var clean = try obj.clone(arena);
    _ = clean.swapRemove(omit_key);
    return serialize_object(arena, clean);
}

fn sorted_object_keys(
    arena: Allocator,
    obj: std.json.ObjectMap,
) Allocator.Error![]const []const u8 {
    const keys = try arena.alloc([]const u8, obj.count());
    var it = obj.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| {
        keys[idx] = entry.key_ptr.*;
        idx += 1;
    }
    std.mem.sort([]const u8, keys, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return keys;
}

// ============================================================================
// Generic SQLite Declarative Compiler & Executor
// ============================================================================

const JoinSpec = struct {
    alias: []const u8,
    parent_alias: []const u8,
    from_col: []const u8,
    to_table: []const u8,
    to_col: []const u8,
};

const SqlAggSpec = struct {
    alias: []const u8,
    func: Query.AggFunc,
    expr_sql: []const u8,
};

const VirtualTable = struct {
    name: []const u8,
    columns: []const []const u8,

    fn has_column(vt: *const VirtualTable, col: []const u8) bool {
        for (vt.columns) |c| {
            if (std.ascii.eqlIgnoreCase(c, col)) return true;
        }
        return false;
    }
};

const CATALOG_COLUMNS = [_]query_session.ColumnInfo{
    .{ .name = "type", .decl_type = "TEXT", .pk = false, .notnull = false },
    .{ .name = "name", .decl_type = "TEXT", .pk = false, .notnull = false },
    .{ .name = "tbl_name", .decl_type = "TEXT", .pk = false, .notnull = false },
    .{ .name = "rootpage", .decl_type = "INTEGER", .pk = false, .notnull = false },
    .{ .name = "sql", .decl_type = "TEXT", .pk = false, .notnull = false },
};
const SQLITE_MASTER_TABLE: query_session.TableInfo = .{
    .name = "sqlite_master",
    .columns = &CATALOG_COLUMNS,
    .fks = &.{},
};
const SQLITE_SCHEMA_TABLE: query_session.TableInfo = .{
    .name = "sqlite_schema",
    .columns = &CATALOG_COLUMNS,
    .fks = &.{},
};

fn find_catalog_table(name: []const u8) ?*const query_session.TableInfo {
    if (std.ascii.eqlIgnoreCase(name, "sqlite_master")) return &SQLITE_MASTER_TABLE;
    if (std.ascii.eqlIgnoreCase(name, "sqlite_schema")) return &SQLITE_SCHEMA_TABLE;
    return null;
}

fn join_names(
    arena: Allocator,
    names: []const []const u8,
    max_items: usize,
) Allocator.Error![]const u8 {
    if (names.len == 0) return "";
    var out: Writer.Allocating = .init(arena);
    const shown = @min(names.len, max_items);
    for (names[0..shown], 0..) |name, i| {
        if (i != 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
        out.writer.writeAll(name) catch return error.OutOfMemory;
    }
    if (names.len > shown) {
        out.writer.print(", +{d} more", .{names.len - shown}) catch return error.OutOfMemory;
    }
    return out.written();
}

const SqlBuilder = struct {
    arena: Allocator,
    schema: *const query_session.DbSchema,
    db_name: []const u8 = "",
    ctes: []const VirtualTable = &.{},
    base_table: ?*const query_session.TableInfo = null,
    base_cte: ?*const VirtualTable = null,
    used_catalog: bool = false,
    used_data_table: bool = false,
    joins: std.ArrayList(JoinSpec) = .empty,
    bindings: std.ArrayList(Value) = .empty,
    aggs: std.ArrayList(SqlAggSpec) = .empty,
    issues: std.ArrayList(Query.Issue) = .empty,
    partial_mode: bool = false,
    problem: []const u8 = "",
    projected_names: std.ArrayList([]const u8) = .empty,
    fn invalid(b: *SqlBuilder, msg: []const u8) BuildError {
        b.problem = msg;
        return error.InvalidQuery;
    }

    fn bind(b: *SqlBuilder, val: Value) BuildError!void {
        try b.bindings.append(b.arena, val);
    }

    fn find_cte(b: *const SqlBuilder, name: []const u8) ?*const VirtualTable {
        for (b.ctes) |*cte| {
            if (std.ascii.eqlIgnoreCase(cte.name, name)) return cte;
        }
        return null;
    }

    fn find_agg(b: *const SqlBuilder, alias: []const u8) ?SqlAggSpec {
        for (b.aggs.items) |spec| {
            if (std.mem.eql(u8, spec.alias, alias)) return spec;
        }
        return null;
    }

    fn all_table_names(b: *SqlBuilder) Allocator.Error![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        for (b.ctes) |cte| try list.append(b.arena, cte.name);
        for (b.schema.tables) |t| try list.append(b.arena, t.name);
        return list.toOwnedSlice(b.arena);
    }

    fn base_column_names(b: *SqlBuilder) Allocator.Error![]const []const u8 {
        if (b.base_cte) |cte| return cte.columns;
        if (b.base_table) |t| {
            const names = try b.arena.alloc([]const u8, t.columns.len);
            for (t.columns, 0..) |c, i| names[i] = c.name;
            return names;
        }
        return &.{};
    }

    fn get_or_add_join(
        b: *SqlBuilder,
        parent_alias: []const u8,
        fk: query_session.ForeignKey,
    ) BuildError![]const u8 {
        for (b.joins.items) |j| {
            if (std.mem.eql(u8, j.parent_alias, parent_alias) and
                std.ascii.eqlIgnoreCase(j.from_col, fk.from_col) and
                std.ascii.eqlIgnoreCase(j.to_table, fk.to_table) and
                std.ascii.eqlIgnoreCase(j.to_col, fk.to_col))
            {
                return j.alias;
            }
        }
        const alias = try b.arena.print("j_{d}", .{b.joins.items.len + 1});
        try b.joins.append(b.arena, .{
            .alias = alias,
            .parent_alias = parent_alias,
            .from_col = fk.from_col,
            .to_table = fk.to_table,
            .to_col = fk.to_col,
        });
        return alias;
    }

    /// Resolve a column or auto-FK dot-path (e.g. `"email"`, `"user.email"`, `"order.user.email"`).
    /// Returns a validated, safely quoted SQL expression like `t."email"` or `j_1."email"`.
    fn resolve_expr(b: *SqlBuilder, path: []const u8) BuildError![]const u8 {
        if (path.len == 0) return b.invalid("query: empty column name");
        // CTE columns may themselves contain dots (e.g. "user.name" projected by a CTE).
        if (b.base_cte) |cte| {
            if (cte.has_column(path)) {
                const q = try query_session.quote_ident(b.arena, path);
                return try b.arena.print("t.{s}", .{q});
            }
            const dym = try Query.suggest_closest(b.arena, path, cte.columns);
            const cols_list = try join_names(b.arena, cte.columns, 24);
            return b.invalid(if (dym.len > 0)
                try b.arena.print(
                    "query: unknown column '{s}' on '{s}'; did you mean '{s}'? (columns: {s})",
                    .{ path, cte.name, dym, cols_list },
                )
            else if (cols_list.len > 0)
                try b.arena.print(
                    "query: unknown column '{s}' on '{s}' (columns: {s})",
                    .{ path, cte.name, cols_list },
                )
            else
                try b.arena.print("query: unknown column '{s}' on '{s}'", .{ path, cte.name }));
        }
        // Single-segment lookup (no dot).
        if (std.mem.findScalar(u8, path, '.') == null) {
            const table = b.base_table.?;
            if (table.find_column(path)) |col| {
                const q = try query_session.quote_ident(b.arena, col.name);
                return try b.arena.print("t.{s}", .{q});
            }
            if (resolve_generic_alias(table, path)) |col| {
                const q = try query_session.quote_ident(b.arena, col.name);
                return try b.arena.print("t.{s}", .{q});
            }
            const cands = try b.base_column_names();
            const dym = try Query.suggest_closest(b.arena, path, cands);
            const cols_list = try join_names(b.arena, cands, 24);
            return b.invalid(if (dym.len > 0)
                try b.arena.print(
                    "query: unknown column '{s}' on '{s}'; did you mean '{s}'? (columns: {s})",
                    .{ path, table.name, dym, cols_list },
                )
            else if (cols_list.len > 0)
                try b.arena.print(
                    "query: unknown column '{s}' on '{s}' (columns: {s})",
                    .{ path, table.name, cols_list },
                )
            else
                try b.arena.print("query: unknown column '{s}' on '{s}'", .{ path, table.name }));
        }

        // Multi-segment FK dot-path traversal.
        var cur_table = b.base_table orelse return b.invalid(try b.arena.print(
            "query: dot-path '{s}' requires a schema table with foreign keys",
            .{path},
        ));
        var cur_alias: []const u8 = "t";
        var parts: [JOIN_HOPS_MAX + 1][]const u8 = undefined;
        var part_count: usize = 0;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |seg| {
            if (seg.len == 0) return b.invalid(try b.arena.print(
                "query: invalid dot-path '{s}'",
                .{path},
            ));
            if (part_count >= parts.len) return b.invalid(try b.arena.print(
                "query: dot-path '{s}' exceeds max join depth ({d})",
                .{ path, JOIN_HOPS_MAX },
            ));
            parts[part_count] = seg;
            part_count += 1;
        }
        // Walk all relation segments except the final column segment.
        for (parts[0 .. part_count - 1]) |rel_seg| {
            const fk = cur_table.resolve_fk(rel_seg) orelse return b.invalid(try b.arena.print(
                "query: no foreign key relation '{s}' on table '{s}' (in '{s}')",
                .{ rel_seg, cur_table.name, path },
            ));
            const target_table = b.schema.find_table(fk.to_table) orelse return b.invalid(
                try b.arena.print(
                    "query: relation target table '{s}' is not readable",
                    .{fk.to_table},
                ),
            );
            cur_alias = try b.get_or_add_join(cur_alias, fk);
            cur_table = target_table;
        }
        const leaf = parts[part_count - 1];
        if (cur_table.find_column(leaf)) |col| {
            const q = try query_session.quote_ident(b.arena, col.name);
            return try b.arena.print("{s}.{s}", .{ cur_alias, q });
        }
        const names = try b.arena.alloc([]const u8, cur_table.columns.len);
        for (cur_table.columns, 0..) |c, i| names[i] = c.name;
        const dym = try Query.suggest_closest(b.arena, leaf, names);
        const cols_list = try join_names(b.arena, names, 24);
        return b.invalid(if (dym.len > 0)
            try b.arena.print(
                "query: unknown column '{s}' on related table '{s}'; did you mean '{s}'? " ++
                    "(columns: {s})",
                .{ leaf, cur_table.name, dym, cols_list },
            )
        else if (cols_list.len > 0)
            try b.arena.print(
                "query: unknown column '{s}' on related table '{s}' (columns: {s})",
                .{ leaf, cur_table.name, cols_list },
            )
        else
            try b.arena.print(
                "query: unknown column '{s}' on related table '{s}'",
                .{ leaf, cur_table.name },
            ));
    }

    const NameListField = enum { select, group, order };

    fn parse_name_list(
        b: *SqlBuilder,
        value: Value,
        field: NameListField,
    ) BuildError![]const []const u8 {
        const field_name = @tagName(field);
        var list: std.ArrayList([]const u8) = .empty;
        switch (value) {
            .string => |s| {
                if (s.len == 0) return b.invalid(try b.arena.print(
                    "query: {s} cannot be empty",
                    .{field_name},
                ));
                if (field != .select and std.mem.findScalar(u8, s, ',') != null) {
                    var parts = std.mem.splitScalar(u8, s, ',');
                    while (parts.next()) |raw_part| {
                        const part = std.mem.trim(u8, raw_part, " \t");
                        if (part.len == 0) continue;
                        if (list.items.len >= FIELDS_MAX) return b.invalid(try b.arena.print(
                            "query: {s} takes 1 to {d} field names",
                            .{ field_name, FIELDS_MAX },
                        ));
                        try list.append(b.arena, part);
                    }
                    if (list.items.len == 0) return b.invalid(try b.arena.print(
                        "query: {s} cannot be empty",
                        .{field_name},
                    ));
                } else {
                    try list.append(b.arena, s);
                }
            },
            .array => |arr| {
                if (arr.items.len == 0 or arr.items.len > FIELDS_MAX) {
                    return b.invalid(try b.arena.print(
                        "query: {s} takes 1 to {d} field names",
                        .{ field_name, FIELDS_MAX },
                    ));
                }
                for (arr.items) |item| {
                    if (item != .string or item.string.len == 0) {
                        return b.invalid(try b.arena.print(
                            "query: {s} entries must be non-empty strings",
                            .{field_name},
                        ));
                    }
                    if (field != .select and std.mem.findScalar(u8, item.string, ',') != null) {
                        var parts = std.mem.splitScalar(u8, item.string, ',');
                        while (parts.next()) |raw_part| {
                            const part = std.mem.trim(u8, raw_part, " \t");
                            if (part.len == 0) continue;
                            if (list.items.len >= FIELDS_MAX) return b.invalid(try b.arena.print(
                                "query: {s} takes 1 to {d} field names",
                                .{ field_name, FIELDS_MAX },
                            ));
                            try list.append(b.arena, part);
                        }
                    } else {
                        if (list.items.len >= FIELDS_MAX) return b.invalid(try b.arena.print(
                            "query: {s} takes 1 to {d} field names",
                            .{ field_name, FIELDS_MAX },
                        ));
                        try list.append(b.arena, item.string);
                    }
                }
                if (list.items.len == 0) return b.invalid(try b.arena.print(
                    "query: {s} cannot be empty",
                    .{field_name},
                ));
            },
            else => return b.invalid(switch (field) {
                .order => "query: order must be a column name or list of column names; " ++
                    "use :order_by(\"-id\") or :order_by{\"-id\"}",
                .select, .group => try b.arena.print(
                    "query: {s} must be a column name or list of column names",
                    .{field_name},
                ),
            }),
        }
        return list.toOwnedSlice(b.arena);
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
                    const safe: u8 = if (std.ascii.isAlphanumeric(ch) or ch == '_') ch else '_';
                    try out.append(arena, safe);
                }
                return out.items;
            }
        }
        return if (s.len > 0) s else "count";
    }

    fn parse_agg(b: *SqlBuilder, alias: []const u8, spec: Value) BuildError!SqlAggSpec {
        if (!valid_ident(alias)) {
            return b.invalid(try b.arena.print(
                "query: invalid agg alias '{s}' (use letters, digits, _)",
                .{alias},
            ));
        }
        var func: Query.AggFunc = undefined;
        var target: []const u8 = "";
        switch (spec) {
            .string => |s| {
                if (std.meta.stringToEnum(Query.AggFunc, s)) |f| {
                    if (f != .count) {
                        return b.invalid(try b.arena.print(
                            "query: agg '{s}': {t} needs a column",
                            .{ alias, f },
                        ));
                    }
                    func = .count;
                    target = "*";
                } else if (std.mem.findScalar(u8, s, '(')) |open| {
                    if (s[s.len - 1] != ')') {
                        return b.invalid(try b.arena.print("query: invalid agg spec '{s}'", .{s}));
                    }
                    const fname = std.mem.trim(u8, s[0..open], " ");
                    func = std.meta.stringToEnum(Query.AggFunc, fname) orelse {
                        return b.invalid(try b.arena.print(
                            "query: unknown agg function '{s}'; use count, sum, avg, min, max",
                            .{fname},
                        ));
                    };
                    target = std.mem.trim(u8, s[open + 1 .. s.len - 1], " ");
                } else if (std.meta.stringToEnum(Query.AggFunc, alias)) |f| {
                    // Shorthand object form: `{count = "*"}` or `{sum = "col"}`.
                    const trimmed = std.mem.trim(u8, s, " \t");
                    if (f != .count and (trimmed.len == 0 or std.mem.eql(u8, trimmed, "*"))) {
                        return b.invalid(try b.arena.print(
                            "query: agg '{s}': {t} needs a column",
                            .{ alias, f },
                        ));
                    }
                    func = f;
                    target = if (trimmed.len == 0) "*" else trimmed;
                } else {
                    return b.invalid(try b.arena.print(
                        "query: invalid agg spec '{s}'; use count or {{sum=\"col\"}}",
                        .{s},
                    ));
                }
            },
            .bool => |flag| {
                if (std.meta.stringToEnum(Query.AggFunc, alias) == .count and flag) {
                    func = .count;
                    target = "*";
                } else {
                    return b.invalid("query: agg value must be a function table or string");
                }
            },
            .object => |obj| {
                if (obj.count() != 1) {
                    return b.invalid(try b.arena.print(
                        "query: agg '{s}' takes one function key (count, sum, avg, min, max)",
                        .{alias},
                    ));
                }
                var it = obj.iterator();
                const entry = it.next().?;
                func = std.meta.stringToEnum(Query.AggFunc, entry.key_ptr.*) orelse {
                    return b.invalid(try b.arena.print(
                        "query: unknown agg function '{s}'; use count, sum, avg, min, max",
                        .{entry.key_ptr.*},
                    ));
                };
                switch (entry.value_ptr.*) {
                    .string => |col| target = col,
                    .bool => |flag| {
                        if (func == .count and flag) {
                            target = "*";
                        } else {
                            return b.invalid("query: agg target must be a column name");
                        }
                    },
                    else => return b.invalid("query: agg target must be a column name"),
                }
            },
            else => return b.invalid("query: agg value must be a function table or string"),
        }
        if (func != .count and (target.len == 0 or std.mem.eql(u8, target, "*"))) {
            return b.invalid(try b.arena.print(
                "query: agg '{s}': {t} needs a column",
                .{ alias, func },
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
            const col_expr = try b.resolve_expr(target);
            break :blk if (func == .count_distinct)
                try b.arena.print("COUNT(DISTINCT {s})", .{col_expr})
            else
                try b.arena.print("{s}({s})", .{ func_sql, col_expr });
        };
        return .{ .alias = alias, .func = func, .expr_sql = expr_sql };
    }

    fn bind_scalar(b: *SqlBuilder, val: Value, ctx: []const u8) BuildError!void {
        switch (val) {
            .integer, .float, .string, .bool => try b.bind(val),
            else => return b.invalid(try b.arena.print(
                "query: {s} expects a string, number, or boolean",
                .{ctx},
            )),
        }
    }

    fn emit_where(b: *SqlBuilder, out: *Writer, obj: std.json.ObjectMap) BuildError!void {
        for (try sorted_object_keys(b.arena, obj)) |key| {
            const val = obj.get(key).?;
            if (std.meta.stringToEnum(LogicalKey, key)) |logical| {
                switch (logical) {
                    .any => {
                        if (val != .array or val.array.items.len == 0 or
                            val.array.items.len > IN_MAX)
                        {
                            return b.invalid("query: any takes a non-empty list of where tables");
                        }
                        try out.writeAll(" AND (");
                        for (val.array.items, 0..) |branch, idx| {
                            if (branch != .object) {
                                return b.invalid(
                                    "query: each item in top-level any must be a table",
                                );
                            }
                            if (idx != 0) try out.writeAll(" OR ");
                            try out.writeAll("(1");
                            try b.emit_where(out, branch.object);
                            try out.writeByte(')');
                        }
                        try out.writeByte(')');
                    },
                    .not => {
                        if (val != .object) {
                            return b.invalid("query: top-level not takes a where table");
                        }
                        try out.writeAll(" AND NOT (1");
                        try b.emit_where(out, val.object);
                        try out.writeByte(')');
                    },
                }
                continue;
            }
            const expr = b.resolve_expr(key) catch |err| {
                if (err == error.InvalidQuery and b.partial_mode) {
                    const cands = try b.base_column_names();
                    const dym = try Query.suggest_closest(b.arena, key, cands);
                    try b.issues.append(b.arena, .{
                        .kind = .unknown_column,
                        .field = key,
                        .message = b.problem,
                        .did_you_mean = dym,
                    });
                    b.problem = "";
                    continue;
                }
                return err;
            };
            try b.emit_field_cond(out, key, expr, val);
        }
    }

    fn emit_field_cond(
        b: *SqlBuilder,
        out: *Writer,
        field_name: []const u8,
        expr: []const u8,
        input: Value,
    ) BuildError!void {
        if (input != .object) {
            switch (input) {
                .null => return out.print(" AND {s} IS NULL", .{expr}),
                .array => return b.emit_op(out, field_name, expr, .in, input),
                else => {
                    try b.bind_scalar(input, field_name);
                    return out.print(" AND {s} = ?", .{expr});
                },
            }
        }
        if (input.object.count() == 0) {
            return b.invalid(try b.arena.print(
                "query: where '{s}' has an empty operator table",
                .{field_name},
            ));
        }
        for (try sorted_object_keys(b.arena, input.object)) |op_key| {
            const sql_op = std.meta.stringToEnum(SqlWhereOp, op_key) orelse {
                const dym = try Query.suggest_closest(b.arena, op_key, &SQL_WHERE_OP_NAMES);
                const msg = if (dym.len > 0)
                    try b.arena.print(
                        "query: unknown operator '{s}' on '{s}'; did you mean '{s}'?",
                        .{ op_key, field_name, dym },
                    )
                else
                    try b.arena.print(
                        "query: unknown operator '{s}' on '{s}'",
                        .{ op_key, field_name },
                    );
                if (b.partial_mode) {
                    try b.issues.append(b.arena, .{
                        .kind = .unknown_operator,
                        .field = op_key,
                        .message = msg,
                        .did_you_mean = dym,
                    });
                    continue;
                }
                const sug = if (dym.len > 0) dym else "contains";
                const q_tbl = try file_query.quote_lua_string(
                    b.arena,
                    if (b.base_table) |t| t.name else "runs",
                );
                const k_field = try lua_table_key(b.arena, field_name);
                const next = try b.arena.print(
                    "db{{from={s}}}:where{{{s}={{{s}=\"value\"}}}}",
                    .{ q_tbl, k_field, try lua_table_key(b.arena, sug) },
                );
                return b.invalid(try format_error_prompt(b.arena, msg, next));
            };
            try b.emit_op(out, field_name, expr, sql_op.to_operator(), input.object.get(op_key).?);
        }
    }

    fn emit_op(
        b: *SqlBuilder,
        out: *Writer,
        field_name: []const u8,
        expr: []const u8,
        op: Query.Operator,
        val: Value,
    ) BuildError!void {
        switch (op) {
            // {eq=v} is the plain value v: null is IS NULL and a list is `in`.
            .eq => {
                if (val == .object) return b.invalid(try b.arena.print(
                    "query: where '{s}': eq takes a value, as {{eq=\"value\"}}",
                    .{field_name},
                ));
                try b.emit_field_cond(out, field_name, expr, val);
            },
            .ne => {
                try b.bind_scalar(val, field_name);
                try out.print(" AND {s} <> ?", .{expr});
            },
            .gt, .lt, .ge, .le => {
                try b.bind_scalar(val, field_name);
                const sign = switch (op) {
                    .gt => ">",
                    .lt => "<",
                    .ge => ">=",
                    .le => "<=",
                    else => unreachable,
                };
                try out.print(" AND {s} {s} ?", .{ expr, sign });
            },
            .between => {
                if (val != .array or val.array.items.len != 2) {
                    return b.invalid("query: between takes a 2-element list [low, high]");
                }
                try b.bind_scalar(val.array.items[0], field_name);
                try b.bind_scalar(val.array.items[1], field_name);
                try out.print(" AND ({s} >= ? AND {s} <= ?)", .{ expr, expr });
            },
            .like, .not_like => {
                if (val != .string) {
                    return b.invalid(try b.arena.print("query: {t} takes a string pattern", .{op}));
                }
                try b.bind(val);
                if (op == .like) {
                    try out.print(" AND {s} LIKE ?", .{expr});
                } else {
                    try out.print(" AND ({s} IS NULL OR {s} NOT LIKE ?)", .{ expr, expr });
                }
            },
            .contains, .not_contains => {
                if (val != .string) {
                    return b.invalid(try b.arena.print("query: {t} takes a string", .{op}));
                }
                try b.bind(val);
                if (op == .contains) {
                    try out.print(" AND instr({s}, ?) > 0", .{expr});
                } else {
                    try out.print(" AND ({s} IS NULL OR instr({s}, ?) = 0)", .{ expr, expr });
                }
            },
            .icontains, .not_icontains => {
                if (val != .string) {
                    return b.invalid(try b.arena.print("query: {t} takes a string", .{op}));
                }
                const lower = try std.ascii.allocLowerString(b.arena, val.string);
                const escaped = try Query.escape_like(b.arena, lower);
                const pat = try b.arena.print("%{s}%", .{escaped});
                try b.bind(.{ .string = pat });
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
                if (val != .string) {
                    return b.invalid(try b.arena.print("query: {t} takes a string", .{op}));
                }
                if (val.string.len == 0) {
                    try out.print(
                        " AND {s} IS {s}NULL",
                        .{ expr, if (op == .prefix) "NOT " else "" },
                    );
                } else {
                    try b.bind(val);
                    if (op == .prefix) {
                        try out.print(" AND instr({s}, ?) = 1", .{expr});
                    } else {
                        try out.print(
                            " AND ({s} IS NULL OR instr({s}, ?) <> 1)",
                            .{ expr, expr },
                        );
                    }
                }
            },
            .suffix, .not_suffix => {
                if (val != .string) {
                    return b.invalid(try b.arena.print("query: {t} takes a string", .{op}));
                }
                if (val.string.len == 0) {
                    try out.print(
                        " AND {s} IS {s}NULL",
                        .{ expr, if (op == .suffix) "NOT " else "" },
                    );
                } else {
                    try b.bind(val);
                    try b.bind(val);
                    try b.bind(val);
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
                if (val != .array or val.array.items.len == 0 or val.array.items.len > IN_MAX) {
                    return b.invalid(if (op == .in)
                        "query: in takes a list of 1 to 100 values"
                    else
                        "query: not_in takes a list of 1 to 100 values");
                }
                try out.print(" AND {s} {s}IN (", .{ expr, if (op == .not_in) "NOT " else "" });
                for (val.array.items, 0..) |item, i| {
                    try b.bind_scalar(item, field_name);
                    try out.writeAll(if (i == 0) "?" else ", ?");
                }
                try out.writeByte(')');
            },
            .null => {
                if (val != .bool) return b.invalid("query: null takes true or false");
                try out.print(" AND {s} IS {s}NULL", .{ expr, if (val.bool) "" else "NOT " });
            },
            .any => {
                if (val != .array or val.array.items.len == 0 or val.array.items.len > IN_MAX) {
                    return b.invalid("query: any takes a list of 1 to 100 conditions");
                }
                try out.writeAll(" AND (");
                for (val.array.items, 0..) |branch, i| {
                    if (i != 0) try out.writeAll(" OR ");
                    try out.writeAll("(1");
                    try b.emit_field_cond(out, field_name, expr, branch);
                    try out.writeByte(')');
                }
                try out.writeByte(')');
            },
            .not => {
                try out.writeAll(" AND NOT (1");
                try b.emit_field_cond(out, field_name, expr, val);
                try out.writeByte(')');
            },
        }
    }

    fn emit_having(b: *SqlBuilder, out: *Writer, obj: std.json.ObjectMap) BuildError!void {
        try out.writeAll(" HAVING 1");
        for (try sorted_object_keys(b.arena, obj)) |alias| {
            const expr_sql = if (b.find_agg(alias)) |spec|
                spec.expr_sql
            else if (std.mem.eql(u8, alias, "count"))
                "COUNT(*)"
            else
                return b.invalid(try b.arena.print(
                    "query: having references unknown aggregate '{s}'",
                    .{alias},
                ));
            try b.emit_field_cond(out, alias, expr_sql, obj.get(alias).?);
        }
    }

    fn compile_select(
        b: *SqlBuilder,
        obj: std.json.ObjectMap,
        limit: ?u32,
        offset: u32,
        extra_for_more: bool,
    ) BuildError![]const u8 {
        const from_val = obj.get("from") orelse return b.invalid("query: from names the table");
        if (from_val != .string or from_val.string.len == 0) {
            return b.invalid("query: from must be a table name");
        }
        const from_name = from_val.string;
        if (b.find_cte(from_name)) |cte| {
            b.base_cte = cte;
        } else if (b.schema.find_table(from_name)) |tbl| {
            b.base_table = tbl;
            b.used_data_table = true;
        } else if (find_catalog_table(from_name)) |cat| {
            b.base_table = cat;
            b.used_catalog = true;
        } else {
            const cands = try b.all_table_names();
            const dym = try Query.suggest_closest(b.arena, from_name, cands);
            const listed_tables = try join_names(b.arena, cands, 24);
            const what = if (dym.len > 0 and listed_tables.len > 0)
                try b.arena.print(
                    "query: unknown table '{s}'; did you mean '{s}'? (tables: {s})",
                    .{ from_name, dym, listed_tables },
                )
            else if (dym.len > 0)
                try b.arena.print(
                    "query: unknown table '{s}'; did you mean '{s}'?",
                    .{ from_name, dym },
                )
            else if (listed_tables.len > 0)
                try b.arena.print(
                    "query: unknown table '{s}' (tables: {s})",
                    .{ from_name, listed_tables },
                )
            else
                try b.arena.print("query: unknown table '{s}'", .{from_name});
            const sug = if (dym.len > 0) dym else if (cands.len > 0) cands[0] else "runs";
            const next = if (b.db_name.len > 0)
                try b.arena.print(
                    "db{{target={s}, from={s}}}:limit(20)",
                    .{
                        try file_query.quote_lua_string(b.arena, b.db_name),
                        try file_query.quote_lua_string(b.arena, sug),
                    },
                )
            else
                try b.arena.print(
                    "db{{from={s}}}:limit(20)",
                    .{try file_query.quote_lua_string(b.arena, sug)},
                );
            return b.invalid(try format_error_prompt(b.arena, what, next));
        }

        const count_flag = if (obj.get("count")) |cv| switch (cv) {
            .bool => cv.bool,
            else => return b.invalid("query: count is true or false"),
        } else false;

        var group_cols: []const []const u8 = &.{};
        if (obj.get("group")) |gv| {
            group_cols = try b.parse_name_list(gv, .group);
        }

        if (obj.get("agg")) |av| {
            switch (av) {
                .string => |s| {
                    const alias = try derive_agg_alias(b.arena, s);
                    const spec = try b.parse_agg(alias, av);
                    try b.aggs.append(b.arena, spec);
                },
                .array => |arr| {
                    if (arr.items.len == 0) {
                        return b.invalid(
                            "query: agg is a non-empty table, string, or list of aggregates",
                        );
                    }
                    for (arr.items) |item| {
                        if (item != .string) {
                            return b.invalid(
                                "query: agg list entries must be strings like \"count(*)\"",
                            );
                        }
                        const alias = try derive_agg_alias(b.arena, item.string);
                        const spec = try b.parse_agg(alias, item);
                        try b.aggs.append(b.arena, spec);
                    }
                },
                .object => {
                    if (av.object.count() == 0) {
                        return b.invalid(
                            "query: agg is a non-empty table of alias = {func = col}",
                        );
                    }
                    for (try sorted_object_keys(b.arena, av.object)) |alias| {
                        const spec = try b.parse_agg(alias, av.object.get(alias).?);
                        try b.aggs.append(b.arena, spec);
                    }
                },
                else => return b.invalid(
                    "query: agg is a non-empty table of alias = {func = col}",
                ),
            }
        }
        const has_agg = b.aggs.items.len > 0;
        const aggregate = count_flag or group_cols.len > 0 or has_agg;

        var sel_cols: []const []const u8 = &.{};
        if (aggregate) {
            if (obj.get("select") != null) {
                return b.invalid("query: select does not go with count, group, or agg");
            }
            sel_cols = group_cols;
        } else if (obj.get("select")) |sv| {
            sel_cols = try b.parse_name_list(sv, .select);
        } else {
            sel_cols = try b.base_column_names();
        }

        var head: Writer.Allocating = .init(b.arena);
        try head.writer.writeAll("SELECT ");
        var emitted: usize = 0;
        const explicit_select = !aggregate and obj.get("select") != null;
        for (sel_cols) |col_name| {
            const expr = b.resolve_expr(col_name) catch |err| {
                const secret_col = !db_read.readable_column(col_name);
                const allow_skip = b.partial_mode or explicit_select;
                if (err == error.InvalidQuery and !secret_col and allow_skip) {
                    const cands = try b.base_column_names();
                    const dym = try Query.suggest_closest(b.arena, col_name, cands);
                    try b.issues.append(b.arena, .{
                        .kind = .unknown_column,
                        .field = col_name,
                        .message = b.problem,
                        .did_you_mean = dym,
                    });
                    b.problem = "";
                    continue;
                }
                return err;
            };
            const alias_q = try query_session.quote_ident(b.arena, col_name);
            try head.writer.print("{s}{s} AS {s}", .{
                if (emitted == 0) "" else ", ", expr, alias_q,
            });
            try b.projected_names.append(b.arena, col_name);
            emitted += 1;
        }
        if (!aggregate and emitted == 0) {
            if (explicit_select and !b.partial_mode) {
                const cands = try b.base_column_names();
                var sample: Writer.Allocating = .init(b.arena);
                for (cands[0..@min(cands.len, 4)], 0..) |c, i| {
                    if (i != 0) try sample.writer.writeAll(", ");
                    try sample.writer.writeAll(try file_query.quote_lua_string(b.arena, c));
                }
                const tbl_name = if (b.base_cte) |cte| cte.name else b.base_table.?.name;
                const cols_list = try join_names(b.arena, cands, 24);
                const what = if (cols_list.len > 0)
                    try b.arena.print(
                        "query: all selected fields are unknown on '{s}' (columns: {s})",
                        .{ tbl_name, cols_list },
                    )
                else
                    try b.arena.print(
                        "query: all selected fields are unknown on '{s}'",
                        .{tbl_name},
                    );
                const next = if (b.db_name.len > 0)
                    try b.arena.print(
                        "db{{target={s}, from={s}}}:select{{{s}}}",
                        .{
                            try file_query.quote_lua_string(b.arena, b.db_name),
                            try file_query.quote_lua_string(b.arena, tbl_name),
                            sample.written(),
                        },
                    )
                else
                    try b.arena.print(
                        "db{{from={s}}}:select{{{s}}}",
                        .{ try file_query.quote_lua_string(b.arena, tbl_name), sample.written() },
                    );
                return b.invalid(try format_error_prompt(b.arena, what, next));
            }
            // Fallback to all base columns if partial mode skipped every select column.
            for (try b.base_column_names()) |col_name| {
                const expr = try b.resolve_expr(col_name);
                const alias_q = try query_session.quote_ident(b.arena, col_name);
                try head.writer.print("{s}{s} AS {s}", .{
                    if (emitted == 0) "" else ", ", expr, alias_q,
                });
                try b.projected_names.append(b.arena, col_name);
                emitted += 1;
            }
        }
        if (has_agg) {
            for (b.aggs.items) |spec| {
                const alias_q = try query_session.quote_ident(b.arena, spec.alias);
                try head.writer.print("{s}{s} AS {s}", .{
                    if (emitted == 0) "" else ", ", spec.expr_sql, alias_q,
                });
                try b.projected_names.append(b.arena, spec.alias);
                emitted += 1;
            }
            if (count_flag and b.find_agg("count") == null) {
                try head.writer.print("{s}COUNT(*) AS \"count\"", .{
                    if (emitted == 0) "" else ", ",
                });
                try b.projected_names.append(b.arena, "count");
                emitted += 1;
            }
        } else if (aggregate) {
            try head.writer.print("{s}COUNT(*) AS \"count\"", .{
                if (emitted == 0) "" else ", ",
            });
            try b.projected_names.append(b.arena, "count");
            emitted += 1;
        }

        // Build WHERE / GROUP BY / HAVING / ORDER BY into `tail` so any FK joins discovered
        // during WHERE/ORDER are included in the FROM/JOIN clause!
        var tail: Writer.Allocating = .init(b.arena);
        if (obj.get("where")) |wv| {
            if (wv != .object) {
                return b.invalid("query: where must be a table of column = value or operators");
            }
            try tail.writer.writeAll(" WHERE 1");
            try b.emit_where(&tail.writer, wv.object);
        }
        if (group_cols.len > 0) {
            try tail.writer.writeAll(" GROUP BY ");
            for (group_cols, 0..) |gc, i| {
                const expr = try b.resolve_expr(gc);
                try tail.writer.print("{s}{s}", .{ if (i == 0) "" else ", ", expr });
            }
        }
        if (obj.get("having")) |hv| {
            if (!aggregate) return b.invalid("query: having requires group, count, or agg");
            if (hv != .object or hv.object.count() == 0) {
                return b.invalid("query: having must be a non-empty table");
            }
            try b.emit_having(&tail.writer, hv.object);
        }
        if (obj.get("order")) |ov| {
            const ord_cols = try b.parse_name_list(ov, .order);
            var ord_buf: Writer.Allocating = .init(b.arena);
            var ord_emitted: usize = 0;
            for (ord_cols) |raw_ord| {
                const spec = parse_order_spec(raw_ord);
                const desc = spec.desc;
                const fname = spec.field;
                const expr = if (aggregate and b.find_agg(fname) != null)
                    try query_session.quote_ident(b.arena, fname)
                else if (aggregate and std.mem.eql(u8, fname, "count"))
                    "\"count\""
                else
                    b.resolve_expr(fname) catch |err| {
                        if (err == error.InvalidQuery and b.partial_mode) {
                            const cands = try b.base_column_names();
                            const dym = try Query.suggest_closest(b.arena, fname, cands);
                            try b.issues.append(b.arena, .{
                                .kind = .unknown_column,
                                .field = fname,
                                .message = b.problem,
                                .did_you_mean = dym,
                            });
                            b.problem = "";
                            continue;
                        }
                        return err;
                    };
                try ord_buf.writer.print("{s}{s}{s}", .{
                    if (ord_emitted == 0) "" else ", ",
                    expr,
                    if (desc) " DESC" else "",
                });
                ord_emitted += 1;
            }
            if (ord_emitted > 0) {
                try tail.writer.writeAll(" ORDER BY ");
                try tail.writer.writeAll(ord_buf.written());
            }
        } else if (aggregate and group_cols.len > 0) {
            if (has_agg and b.find_agg("count") == null) {
                const q = try query_session.quote_ident(b.arena, b.aggs.items[0].alias);
                try tail.writer.print(" ORDER BY {s} DESC", .{q});
            } else {
                try tail.writer.writeAll(" ORDER BY \"count\" DESC");
            }
        }

        // Assemble final SELECT ... FROM ... LEFT JOIN ... WHERE ... LIMIT ... OFFSET ...
        const actual_table = if (b.base_cte) |cte| cte.name else b.base_table.?.name;
        const from_q = try query_session.quote_ident(b.arena, actual_table);
        try head.writer.print(" FROM {s} AS t", .{from_q});
        for (b.joins.items) |j| {
            const to_tbl_q = try query_session.quote_ident(b.arena, j.to_table);
            const to_col_q = try query_session.quote_ident(b.arena, j.to_col);
            const from_col_q = try query_session.quote_ident(b.arena, j.from_col);
            try head.writer.print(" LEFT JOIN {s} AS {s} ON {s}.{s} = {s}.{s}", .{
                to_tbl_q, j.alias, j.alias, to_col_q, j.parent_alias, from_col_q,
            });
        }
        try head.writer.writeAll(tail.written());
        if (limit) |lim| {
            try head.writer.writeAll(" LIMIT ?");
            try b.bind(.{ .integer = @as(i64, lim) + @intFromBool(extra_for_more) });
            if (offset > 0) {
                try head.writer.writeAll(" OFFSET ?");
                try b.bind(.{ .integer = offset });
            }
        }
        return head.written();
    }
};

fn schema_has_object(connection: sqlite.Db, name: []const u8) sqlite.Error!bool {
    var stmt = try connection.prepare(
        "SELECT 1 FROM main.sqlite_schema " ++
            "WHERE lower(name) = lower(?1) AND type IN ('table', 'view') LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return stmt.step();
}

fn valid_ident(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    if (!(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}
fn run_raw_db(
    place: Query.Place,
    io: std.Io,
    arena: Allocator,
    db_name: []const u8,
    obj: std.json.ObjectMap,
    opts: Options,
) Allocator.Error!Result {
    if (obj.get("from")) |fv| {
        if (fv != .null) {
            const qdb = try file_query.quote_lua_string(arena, db_name);
            return .{
                .failed = true,
                .text = try format_error_prompt(
                    arena,
                    "query: do not combine from= with sql= or schema=true",
                    try arena.print("db{{target={s}, schema=true}}", .{qdb}),
                ),
            };
        }
    }
    const RawAllowed = enum { db, sql, schema, args, limit, full, project, of, partial };
    for (try sorted_object_keys(arena, obj)) |key| {
        if (std.meta.stringToEnum(RawAllowed, key) == null) {
            const val = obj.get(key) orelse .null;
            if (val == .null) continue;
            const qdb = try file_query.quote_lua_string(arena, db_name);
            return .{
                .failed = true,
                .text = try format_error_prompt(
                    arena,
                    try arena.print(
                        "query: field '{s}' cannot be combined with sql= or schema=true",
                        .{key},
                    ),
                    try arena.print("db{{target={s}, schema=true}}", .{qdb}),
                ),
            };
        }
    }
    const schema_true = if (obj.get("schema")) |sv| (sv == .bool and sv.bool) else false;
    const sql_str: []const u8 = if (obj.get("sql")) |sv|
        (if (sv == .string) sv.string else "")
    else
        "";
    if (!schema_true and std.mem.trim(u8, sql_str, " \t\r\n").len == 0) {
        const qdb = try file_query.quote_lua_string(arena, db_name);
        return .{
            .failed = true,
            .text = try format_error_prompt(
                arena,
                "query: give from=\"table\", schema=true, or sql=\"SELECT ...\" with db=",
                try arena.print("db{{target={s}, schema=true}}", .{qdb}),
            ),
        };
    }
    if (obj.get("project")) |pv| {
        if (pv != .null and pv != .string) return .{
            .failed = true,
            .text = "query: project is a project id or absolute root path",
        };
    }
    if (obj.get("of")) |ov| {
        if (ov != .null and (ov != .string or !Query.valid_id(ov.string))) return .{
            .failed = true,
            .text = "query: of is a session or run id (s_... or yw_...)",
        };
    }
    if (obj.get("limit")) |lv| {
        if (lv != .null and (lv != .integer or lv.integer < 1 or lv.integer > db_read.ROWS_MAX)) {
            return .{
                .failed = true,
                .text = "query: limit is an integer from 1 to 2000",
            };
        }
    }
    var req: std.json.ObjectMap = .empty;
    try req.put(arena, "name", .{ .string = db_name });
    if (sql_str.len > 0) try req.put(arena, "sql", .{ .string = sql_str });
    if (schema_true) try req.put(arena, "schema", .{ .bool = true });
    if (obj.get("args")) |av| {
        if (av == .array) try req.put(arena, "args", av);
    }
    if (obj.get("limit")) |lv| {
        if (lv == .integer) try req.put(arena, "limit", lv);
    }
    if (obj.get("project")) |pv| {
        if (pv == .string and pv.string.len > 0) try req.put(arena, "project", pv);
    }
    if (obj.get("of")) |ov| {
        if (ov == .string and ov.string.len > 0) try req.put(arena, "of", ov);
    }
    const req_json = try serialize_object(arena, req);
    var local_stop: std.atomic.Value(bool) = .init(false);
    const notes: db_read.Notes = .{
        .root = Query.peer_root(place),
        .project_path = place.project.filename(),
        .planner_path = place.planner.filename(),
    };
    return db_read.db(
        place,
        io,
        arena,
        req_json,
        opts.stop orelse &local_stop,
        opts.deadline_ms,
        notes,
    );
}

fn run_generic_db(
    place: Query.Place,
    io: std.Io,
    arena: Allocator,
    db_name: []const u8,
    obj: std.json.ObjectMap,
    opts: Options,
    qid: []const u8,
    initial_issues: []const Query.Issue,
    partial_mode: bool,
) Allocator.Error!Result {
    const project_hint: []const u8 = if (obj.get("project")) |pv| switch (pv) {
        .null => "",
        .string => pv.string,
        else => return .{
            .failed = true,
            .text = "query: project is a project id or absolute root path",
        },
    } else "";
    const of_hint: []const u8 = if (obj.get("of")) |ov| switch (ov) {
        .null => "",
        .string => blk: {
            if (ov.string.len > 0 and !Query.valid_id(ov.string)) return .{
                .failed = true,
                .text = "query: of is a session or run id (s_... or yw_...)",
            };
            break :blk ov.string;
        },
        else => return .{
            .failed = true,
            .text = "query: of is a session or run id (s_... or yw_...)",
        },
    } else "";

    const default_rows: i64 = @intCast(@min(active_budget().query_default_rows, db_read.ROWS_MAX));
    const lim_val = obj.get("limit") orelse blk: {
        if (obj.get("_rows_limit")) |rv| {
            if (rv == .integer and rv.integer > 0) {
                break :blk Value{ .integer = @min(@max(rv.integer, default_rows), db_read.ROWS_MAX) };
            }
        }
        break :blk Value{ .integer = default_rows };
    };
    if (lim_val != .integer or lim_val.integer < 1 or lim_val.integer > db_read.ROWS_MAX) {
        return .{
            .failed = true,
            .text = "query: limit is an integer from 1 to 2000",
        };
    }
    const limit: u32 = @intCast(lim_val.integer);

    var render_problem: []const u8 = "";
    var render_opts = Query.parse_render_options(
        arena,
        object_to_query_args(obj),
        &render_problem,
    ) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = render_problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    render_opts.qid = qid;
    render_opts.max_details_bytes = db_read.DB_DETAILS_BYTES_MAX;

    var local_stop: std.atomic.Value(bool) = .init(false);
    var budget: db_read.Budget = .{
        .stop = opts.stop orelse &local_stop,
        .io = io,
        .deadline_ms = opts.deadline_ms,
    };

    const admitted = switch (db_read.open_admitted_db(
        place,
        io,
        arena,
        db_name,
        project_hint,
        of_hint,
        &budget,
    ) catch |err| return admission_refusal(arena, db_name, json_str_field(obj, "from"), err)) {
        .opened => |db| db,
        .refused => |res| return res,
    };
    var connection = admitted.connection;
    defer connection.close();

    // Introspect schema + FKs (cached per DB in session when available).
    const schema: *const query_session.DbSchema = if (opts.session) |session|
        session.schemas.get_or_introspect(
            connection,
            admitted.policy,
            admitted.cache_key,
            arena,
        ) catch |err| return db_read.refusal(arena, "query", err)
    else blk: {
        const fresh = query_session.introspect_schema(
            connection,
            admitted.policy,
            arena,
        ) catch |err| return db_read.refusal(arena, "query", err);
        const ptr = try arena.create(query_session.DbSchema);
        ptr.* = fresh;
        break :blk ptr;
    };

    // Compile optional `with` CTEs first.
    var cte_list: std.ArrayList(VirtualTable) = .empty;
    var all_bindings: std.ArrayList(Value) = .empty;
    var all_issues: std.ArrayList(Query.Issue) = .empty;
    for (initial_issues) |iss| try all_issues.append(arena, iss);

    var full_sql: Writer.Allocating = .init(arena);
    var any_catalog = false;
    var any_data_table = false;
    if (obj.get("with")) |with_val| {
        if (with_val != .object or with_val.object.count() == 0) {
            return .{
                .failed = true,
                .text = "query: with must be a non-empty table of CTE specs",
            };
        }
        if (with_val.object.count() > CTE_MAX) {
            return .{ .failed = true, .text = "query: with supports at most 8 CTEs" };
        }
        full_sql.writer.writeAll("WITH ") catch return error.OutOfMemory;
        const cte_names = try sorted_object_keys(arena, with_val.object);
        for (cte_names, 0..) |cte_name, ci| {
            if (!valid_ident(cte_name)) {
                return .{
                    .failed = true,
                    .text = try arena.print("query: invalid CTE name '{s}'", .{cte_name}),
                };
            }
            if (!db_read.readable_table(.external, cte_name)) {
                return .{
                    .failed = true,
                    .text = try arena.print("query: CTE name '{s}' is not allowed", .{cte_name}),
                };
            }
            const collides = schema_has_object(connection, cte_name) catch |err|
                return db_read.refusal(arena, "query", err);
            if (collides) {
                return .{
                    .failed = true,
                    .text = try arena.print(
                        "query: CTE name '{s}' collides with an existing table or view",
                        .{cte_name},
                    ),
                };
            }
            const cte_spec = with_val.object.get(cte_name).?;
            if (cte_spec != .object) {
                return .{
                    .failed = true,
                    .text = try arena.print("query: CTE '{s}' must be a query object", .{cte_name}),
                };
            }
            var cte_builder: SqlBuilder = .{
                .arena = arena,
                .schema = schema,
                .db_name = db_name,
                .ctes = cte_list.items,
                .partial_mode = partial_mode,
            };
            const cte_lim: ?u32 = if (cte_spec.object.get("limit")) |clv| blk: {
                if (clv != .integer or clv.integer < 1 or clv.integer > db_read.ROWS_MAX) {
                    return .{ .failed = true, .text = "query: CTE limit is 1..2000" };
                }
                break :blk @intCast(clv.integer);
            } else null;
            const cte_sql = cte_builder.compile_select(
                cte_spec.object,
                cte_lim,
                0,
                false,
            ) catch |err| switch (err) {
                error.InvalidQuery => return .{ .failed = true, .text = cte_builder.problem },
                error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
            };
            if (cte_builder.used_catalog) any_catalog = true;
            if (cte_builder.used_data_table) any_data_table = true;
            for (cte_builder.bindings.items) |bv| try all_bindings.append(arena, bv);
            for (cte_builder.issues.items) |iss| try all_issues.append(arena, iss);
            if (ci != 0) full_sql.writer.writeAll(", ") catch return error.OutOfMemory;
            const qname = try query_session.quote_ident(arena, cte_name);
            full_sql.writer.print("{s} AS ({s})", .{ qname, cte_sql }) catch
                return error.OutOfMemory;
            try cte_list.append(arena, .{
                .name = cte_name,
                .columns = try cte_builder.projected_names.toOwnedSlice(arena),
            });
        }
        full_sql.writer.writeByte(' ') catch return error.OutOfMemory;
    }

    // Compile the main SELECT statement.
    var main_builder: SqlBuilder = .{
        .arena = arena,
        .schema = schema,
        .db_name = db_name,
        .ctes = cte_list.items,
        .partial_mode = partial_mode,
    };
    const main_sql = main_builder.compile_select(
        obj,
        limit,
        render_opts.offset,
        true,
    ) catch |err| switch (err) {
        error.InvalidQuery => return .{ .failed = true, .text = main_builder.problem },
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    if (main_builder.used_catalog) any_catalog = true;
    if (main_builder.used_data_table) any_data_table = true;
    for (main_builder.bindings.items) |bv| try all_bindings.append(arena, bv);
    for (main_builder.issues.items) |iss| try all_issues.append(arena, iss);
    full_sql.writer.writeAll(main_sql) catch return error.OutOfMemory;

    var catalog_db: ?sqlite.Db = null;
    defer if (catalog_db) |*db| db.close();
    var exec_conn = connection;
    var exec_policy = admitted.policy;
    if (any_catalog and admitted.policy != .snapshot) {
        if (any_data_table) {
            const qdb = try file_query.quote_lua_string(arena, db_name);
            return .{
                .failed = true,
                .text = try arena.print(
                    "Error: query: sqlite_master cannot be combined with data tables on this " ++
                        "database; inspect schema separately.\n" ++
                        "Next step: db{{target={s}, schema=true}} or " ++
                        "db{{target={s}, from=\"sqlite_master\"}}:limit(20)",
                    .{ qdb, qdb },
                ),
            };
        }
        catalog_db = db_read.build_catalog_workspace(
            connection,
            arena,
            admitted.policy,
            &budget,
        ) catch |err| return db_read.refusal(arena, "query", err);
        exec_conn = catalog_db.?;
        exec_policy = .snapshot;
    }

    // Install SQLite read-only + anti-secrets authorizer as defense-in-depth before prepare.
    const allowed_ctes = try arena.alloc([]const u8, cte_list.items.len);
    for (cte_list.items, 0..) |cte, i| allowed_ctes[i] = cte.name;
    var auth: db_read.AuthState = .{ .policy = exec_policy, .allowed_ctes = allowed_ctes };
    exec_conn.set_authorizer(db_read.authorize, &auth) catch |err|
        return db_read.refusal(arena, "query", err);
    defer exec_conn.set_authorizer(null, null) catch |err|
        std.log.warn("query_sql: failed to clear authorizer: {t}", .{err});

    const sql_z = try arena.dupeSentinel(u8, full_sql.written(), 0);
    var statement = exec_conn.prepare_read_options(sql_z, false) catch |err| {
        if (err == error.Authorization and !auth.other_denied) {
            if (auth.cross_denied) |denied| return .{
                .text = try arena.print(
                    "query: {s} is not readable here (another session's private table)",
                    .{@tagName(denied)},
                ),
                .failed = true,
            };
        }
        return db_read.refusal(arena, "query", err);
    };
    defer statement.finalize();

    Query.bind(statement, all_bindings.items) catch |err|
        return db_read.refusal(arena, "query", err);

    if (all_issues.items.len > 0) {
        render_opts.partial = true;
        render_opts.issues = all_issues.items;
    } else {
        render_opts.partial = false;
    }

    var result = Query.render_formatted(
        arena,
        statement,
        limit,
        "",
        admitted.cross_head,
        null,
        admitted.source_info,
        render_opts,
    ) catch |err| return db_read.refusal(arena, "query", err);

    if (admitted.mask_target) |mt| {
        peer.mask_target_result(io, arena, mt, &result) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.Canceled => .{ .failed = true, .text = "query failed: Canceled" },
        };
    }
    return result;
}

const NormalizeResult = union(enum) {
    ok: std.json.ObjectMap,
    err: []const u8,
};

fn normalize_query_object(
    arena: Allocator,
    raw: std.json.ObjectMap,
    from_name: []const u8,
    is_ymir: bool,
) Allocator.Error!NormalizeResult {
    var out = try clone_object(arena, raw);

    if (out.get("where")) |wv| {
        if (wv == .object) {
            switch (try normalize_where_obj(arena, wv.object, from_name, is_ymir)) {
                .ok => |norm_w| try out.put(arena, "where", .{ .object = norm_w }),
                .err => |msg| return .{ .err = msg },
            }
        }
    }

    if (out.get("order")) |ov| {
        const norm_ord = try normalize_order_value(arena, ov, from_name, is_ymir);
        try out.put(arena, "order", norm_ord);
    }

    if (is_ymir and from_name.len > 0) {
        if (out.get("select")) |sv| {
            try out.put(arena, "select", try normalize_field_list_value(arena, sv, from_name));
        }
        if (out.get("group")) |gv| {
            try out.put(arena, "group", try normalize_field_list_value(arena, gv, from_name));
        }
        if (out.get("by")) |bv| {
            if (bv == .string) {
                try out.put(arena, "by", .{ .string = map_ymir_alias(from_name, bv.string) });
            }
        }
    }

    return .{ .ok = out };
}

fn normalize_field_list_value(
    arena: Allocator,
    val: Value,
    from_name: []const u8,
) Allocator.Error!Value {
    return switch (val) {
        .string => |s| .{ .string = map_ymir_alias(from_name, s) },
        .array => |arr| blk: {
            var next: std.json.Array = .empty;
            for (arr.items) |it| {
                if (it == .string) {
                    try next.append(arena, .{ .string = map_ymir_alias(from_name, it.string) });
                } else {
                    try next.append(arena, it);
                }
            }
            break :blk .{ .array = next };
        },
        else => val,
    };
}

fn normalize_order_one(
    arena: Allocator,
    raw: []const u8,
    from_name: []const u8,
    is_ymir: bool,
) Allocator.Error![]const u8 {
    const spec = parse_order_spec(raw);
    if (spec.field.len == 0) return raw;
    const mapped = if (is_ymir and from_name.len > 0)
        map_ymir_alias(from_name, spec.field)
    else
        spec.field;
    return if (spec.desc) try arena.print("-{s}", .{mapped}) else mapped;
}

fn normalize_order_value(
    arena: Allocator,
    val: Value,
    from_name: []const u8,
    is_ymir: bool,
) Allocator.Error!Value {
    return switch (val) {
        .string => |s| .{ .string = try normalize_order_one(arena, s, from_name, is_ymir) },
        .array => |arr| blk: {
            var next: std.json.Array = .empty;
            for (arr.items) |it| {
                if (it == .string) {
                    try next.append(arena, .{
                        .string = try normalize_order_one(arena, it.string, from_name, is_ymir),
                    });
                } else {
                    try next.append(arena, it);
                }
            }
            break :blk .{ .array = next };
        },
        else => val,
    };
}

const CondNormalizeResult = union(enum) {
    ok: Value,
    err: []const u8,
};

fn normalize_where_obj(
    arena: Allocator,
    obj: std.json.ObjectMap,
    from_name: []const u8,
    is_ymir: bool,
) Allocator.Error!NormalizeResult {
    var out: std.json.ObjectMap = .empty;
    for (try sorted_object_keys(arena, obj)) |k| {
        const val = obj.get(k).?;
        if (std.meta.stringToEnum(LogicalKey, k)) |logical| {
            switch (logical) {
                .any => {
                    if (val == .array) {
                        var arr: std.json.Array = .empty;
                        for (val.array.items) |branch| {
                            if (branch == .object) {
                                const sub = try normalize_where_obj(
                                    arena,
                                    branch.object,
                                    from_name,
                                    is_ymir,
                                );
                                switch (sub) {
                                    .ok => |nb| try arr.append(arena, .{ .object = nb }),
                                    .err => |msg| return .{ .err = msg },
                                }
                            } else {
                                try arr.append(arena, branch);
                            }
                        }
                        try out.put(arena, k, .{ .array = arr });
                    } else {
                        try out.put(arena, k, val);
                    }
                },
                .not => {
                    if (val == .object) {
                        switch (try normalize_where_obj(arena, val.object, from_name, is_ymir)) {
                            .ok => |nb| try out.put(arena, k, .{ .object = nb }),
                            .err => |msg| return .{ .err = msg },
                        }
                    } else {
                        try out.put(arena, k, val);
                    }
                },
            }
            continue;
        }

        const mapped_key = if (is_ymir and from_name.len > 0)
            map_ymir_alias(from_name, k)
        else
            k;
        if (out.contains(mapped_key)) {
            const tbl = if (from_name.len > 0) from_name else "runs";
            const what = if (std.mem.eql(u8, k, mapped_key))
                try arena.print(
                    "query: duplicate where filter for '{s}' (conflicting alias)",
                    .{mapped_key},
                )
            else
                try arena.print(
                    "query: duplicate where filter for '{s}' " ++
                        "(alias '{s}' conflicts with existing filter)",
                    .{ mapped_key, k },
                );
            const next = try arena.print(
                "db{{from={s}}}:where{{{s}=\"value\"}}",
                .{
                    try file_query.quote_lua_string(arena, tbl),
                    try lua_table_key(arena, mapped_key),
                },
            );
            return .{ .err = try format_error_prompt(arena, what, next) };
        }
        switch (try normalize_field_cond(arena, mapped_key, val, from_name)) {
            .ok => |nv| try out.put(arena, mapped_key, nv),
            .err => |msg| return .{ .err = msg },
        }
    }
    return .{ .ok = out };
}

fn normalize_field_cond(
    arena: Allocator,
    field_name: []const u8,
    val: Value,
    from_name: []const u8,
) Allocator.Error!CondNormalizeResult {
    if (val != .object) return .{ .ok = val };
    var out: std.json.ObjectMap = .empty;
    for (try sorted_object_keys(arena, val.object)) |op_key| {
        const arg = val.object.get(op_key).?;
        const sql_op = std.meta.stringToEnum(SqlWhereOp, op_key) orelse {
            const dym = try Query.suggest_closest(arena, op_key, &SQL_WHERE_OP_NAMES);
            const what = if (dym.len > 0)
                try arena.print(
                    "query: unknown operator '{s}' on '{s}'; did you mean '{s}'?",
                    .{ op_key, field_name, dym },
                )
            else
                try arena.print(
                    "query: unknown operator '{s}' on '{s}'",
                    .{ op_key, field_name },
                );
            const sug = if (dym.len > 0) dym else "contains";
            const tbl = if (from_name.len > 0) from_name else "runs";
            const next = try arena.print(
                "db{{from={s}}}:where{{{s}={{{s}=\"value\"}}}}",
                .{
                    try file_query.quote_lua_string(arena, tbl),
                    try lua_table_key(arena, field_name),
                    try lua_table_key(arena, sug),
                },
            );
            return .{ .err = try format_error_prompt(arena, what, next) };
        };
        const canon = sql_op.canonical_name();
        if (out.contains(canon)) {
            const tbl = if (from_name.len > 0) from_name else "runs";
            const what = if (std.mem.eql(u8, op_key, canon))
                try arena.print(
                    "query: duplicate operator '{s}' on '{s}' (conflicting alias)",
                    .{ canon, field_name },
                )
            else
                try arena.print(
                    "query: duplicate operator '{s}' on '{s}' " ++
                        "(alias '{s}' conflicts with existing operator)",
                    .{ canon, field_name, op_key },
                );
            const next = try arena.print(
                "db{{from={s}}}:where{{{s}={{{s}=\"value\"}}}}",
                .{
                    try file_query.quote_lua_string(arena, tbl),
                    try lua_table_key(arena, field_name),
                    try lua_table_key(arena, canon),
                },
            );
            return .{ .err = try format_error_prompt(arena, what, next) };
        }
        switch (sql_op) {
            .any => {
                if (arg == .array) {
                    var arr: std.json.Array = .empty;
                    for (arg.array.items) |sub| {
                        switch (try normalize_field_cond(arena, field_name, sub, from_name)) {
                            .ok => |ns| try arr.append(arena, ns),
                            .err => |msg| return .{ .err = msg },
                        }
                    }
                    try out.put(arena, canon, .{ .array = arr });
                } else {
                    try out.put(arena, canon, arg);
                }
            },
            .not => {
                switch (try normalize_field_cond(arena, field_name, arg, from_name)) {
                    .ok => |ns| try out.put(arena, canon, ns),
                    .err => |msg| return .{ .err = msg },
                }
            },
            else => try out.put(arena, canon, arg),
        }
    }
    return .{ .ok = .{ .object = out } };
}

const PartialSelectCheck = union(enum) {
    usable,
    all_unknown: []const u8,
    not_select_only,
};

fn check_partial_select(
    arena: Allocator,
    obj: std.json.ObjectMap,
    from_name: []const u8,
    partial_res: Result,
) Allocator.Error!PartialSelectCheck {
    const sel_val = obj.get("select") orelse return .not_select_only;
    var sel_list: std.ArrayList([]const u8) = .empty;
    switch (sel_val) {
        .string => |s| if (s.len > 0) try sel_list.append(arena, s),
        .array => |arr| for (arr.items) |it| {
            if (it == .string and it.string.len > 0) try sel_list.append(arena, it.string);
        },
        else => return .not_select_only,
    }
    if (sel_list.items.len == 0) return .not_select_only;

    var order_list: std.ArrayList([]const u8) = .empty;
    if (obj.get("order")) |ord_val| {
        switch (ord_val) {
            .string => |s| {
                const spec = parse_order_spec(s);
                if (spec.field.len > 0) try order_list.append(arena, spec.field);
            },
            .array => |arr| for (arr.items) |it| {
                if (it == .string) {
                    const spec = parse_order_spec(it.string);
                    if (spec.field.len > 0) try order_list.append(arena, spec.field);
                }
            },
            else => {},
        }
    }

    const parsed = std.json.parseFromSliceLeaky(Value, arena, partial_res.details_json, .{
        .allocate = .alloc_always,
    }) catch return .not_select_only;
    if (parsed != .object) return .not_select_only;
    const issues_val = parsed.object.get("issues") orelse return .not_select_only;
    if (issues_val != .array or issues_val.array.items.len == 0) return .not_select_only;

    var unknown_select_count: usize = 0;
    var first_dym: []const u8 = "";
    for (issues_val.array.items) |iss| {
        if (iss != .object) return .not_select_only;
        const kind_str = json_str_field(iss.object, "kind");
        const kind_tag = std.meta.stringToEnum(Query.IssueKind, kind_str) orelse
            return .not_select_only;
        if (kind_tag != .unknown_column) return .not_select_only;
        const field = json_str_field(iss.object, "field");
        for (order_list.items) |ord_field| {
            if (std.mem.eql(u8, ord_field, field)) return .not_select_only;
        }
        var in_select = false;
        for (sel_list.items) |s| {
            if (std.mem.eql(u8, s, field)) {
                in_select = true;
                break;
            }
        }
        if (!in_select) return .not_select_only;
        unknown_select_count += 1;
        if (first_dym.len == 0) {
            if (iss.object.get("did_you_mean")) |dv| {
                if (dv == .string and dv.string.len > 0) first_dym = dv.string;
            }
        }
    }

    if (unknown_select_count >= sel_list.items.len) {
        const what = if (first_dym.len > 0)
            try arena.print(
                "query: all selected fields are unknown on '{s}'; did you mean '{s}'?",
                .{ from_name, first_dym },
            )
        else
            try arena.print("query: all selected fields are unknown on '{s}'", .{from_name});
        const q_from = try file_query.quote_lua_string(arena, from_name);
        const next = if (first_dym.len > 0)
            try arena.print(
                "db{{from={s}}}:select{{{s}}}",
                .{ q_from, try file_query.quote_lua_string(arena, first_dym) },
            )
        else
            try arena.print("db{{from={s}}}:limit(20)", .{q_from});
        return .{ .all_unknown = try format_error_prompt(arena, what, next) };
    }
    return .usable;
}

/// The model's query with the column that `err_text` names as unknown fixed, or null when
/// the error is not about one of its columns.
fn ymir_column_next(
    arena: Allocator,
    from_name: []const u8,
    obj: std.json.ObjectMap,
    err_text: []const u8,
) Allocator.Error!?[]const u8 {
    const fields = try Query.field_names_of(arena, from_name) orelse return null;
    var order_extra: std.ArrayList([]const u8) = .empty;
    try order_extra.appendSlice(arena, try query_next.agg_names(arena, obj.get("agg")));
    const fault = query_next.find_unknown_column(
        obj,
        fields,
        &.{ "any", "not" },
        order_extra.items,
        true,
    ) orelse return null;
    const named = try arena.print("unknown field {s} in ", .{fault.name});
    if (std.mem.find(u8, err_text, named) == null) return null;
    return try query_next.render_call(arena, try query_next.fix_column(
        arena,
        obj,
        fault.clause,
        fault.name,
        query_next.close_column(fault.name, fields),
    ));
}

const UNKNOWN_FIELD_LEAD = "unknown field ";

const TemporalField = enum { created, created_at, updated, updated_at, at, ended };

/// The entity's own temporal column when `column` is a temporal name that the entity does not
/// have (e.g. `created` on `steps`, which tracks `updated`).
fn own_temporal_column(
    arena: Allocator,
    from_name: []const u8,
    column: []const u8,
) Allocator.Error!?[]const u8 {
    if (std.meta.stringToEnum(TemporalField, column) == null) return null;
    const fields = try Query.field_names_of(arena, from_name) orelse return null;
    for ([_][]const u8{ "updated", "created", "at", "created_at", "ended" }) |candidate| {
        for (fields) |field| {
            if (std.mem.eql(u8, field, candidate)) return field;
        }
    }
    return null;
}

/// `err_text`, with the entity's own temporal column or the neighbour entity that has the unknown
/// field when another entity has that field: the error then says where the field lives.
fn with_neighbour_hint(
    arena: Allocator,
    from_name: []const u8,
    err_text: []const u8,
) Allocator.Error![]const u8 {
    const lead = std.mem.find(u8, err_text, UNKNOWN_FIELD_LEAD) orelse return err_text;
    const rest = err_text[lead + UNKNOWN_FIELD_LEAD.len ..];
    const column = rest[0 .. std.mem.find(u8, rest, " in ") orelse return err_text];
    if (try own_temporal_column(arena, from_name, column)) |own_col| {
        return arena.print(
            "{s} ('{s}' is not on from=\"{s}\"; use '{s}' instead)",
            .{ err_text, column, from_name, own_col },
        );
    }
    const neighbour = try neighbour_entity_of(arena, from_name, column) orelse return err_text;
    return arena.print(
        "{s} ('{s}' is a field of from=\"{t}\", not of from=\"{s}\")",
        .{ err_text, column, neighbour, from_name },
    );
}

const BOOLEAN_ERR_TAIL = " takes a boolean;";

fn bool_hint_value(raw: Value) bool {
    return switch (raw) {
        .integer => |n| n != 0,
        .float => |f| f != 0,
        .string => |s| s.len > 0 and !std.ascii.eqlIgnoreCase(s, "false") and
            !(s.len == 1 and s[0] == '0'),
        .object => |map| blk: {
            if (map.get("eq")) |eq_v| break :blk bool_hint_value(eq_v);
            if (map.get("ne")) |ne_v| break :blk !bool_hint_value(ne_v);
            break :blk true;
        },
        else => true,
    };
}

/// When `err_text` reports a non-boolean value on a boolean `where` column
/// (e.g. `messages.error takes a boolean; got text ""`), rewrite only that filter
/// in the caller's own query to `true`/`false`.
fn ymir_boolean_where_next(
    arena: Allocator,
    from_name: []const u8,
    obj: std.json.ObjectMap,
    err_text: []const u8,
) Allocator.Error!?[]const u8 {
    const tail_at = std.mem.find(u8, err_text, BOOLEAN_ERR_TAIL) orelse return null;
    const prefix = err_text[0..tail_at];
    const dot = std.mem.findScalarLast(u8, prefix, '.') orelse return null;
    const col = prefix[dot + 1 ..];
    if (col.len == 0) return null;
    const where_val = obj.get("where") orelse return null;
    if (where_val != .object) return null;
    var match_key: ?[]const u8 = if (where_val.object.contains(col)) col else null;
    if (match_key == null) {
        var it = where_val.object.iterator();
        while (it.next()) |entry| {
            if (std.mem.eql(u8, map_ymir_alias(from_name, entry.key_ptr.*), col)) {
                match_key = entry.key_ptr.*;
                break;
            }
        }
    }
    const key = match_key orelse return null;
    const raw_val = where_val.object.get(key) orelse return null;
    var fixed_where = try where_val.object.clone(arena);
    try fixed_where.put(arena, key, .{ .bool = bool_hint_value(raw_val) });
    const fixed = try query_next.with_arg(arena, obj, "where", .{ .object = fixed_where });
    return try query_next.render_call(arena, fixed);
}

fn wrap_ymir_error_prompt(
    arena: Allocator,
    from_name: []const u8,
    obj: std.json.ObjectMap,
    err_text: []const u8,
) Allocator.Error![]const u8 {
    const what = try with_neighbour_hint(arena, from_name, err_text);
    if (try ymir_column_next(arena, from_name, obj, err_text)) |next| {
        return format_error_prompt(arena, what, next);
    }
    if (try ymir_boolean_where_next(arena, from_name, obj, err_text)) |next| {
        return format_error_prompt(arena, what, next);
    }
    if (try query_next.fix_enum_arg(arena, obj, "format", Query.FORMAT_NAMES)) |fixed| {
        return format_error_prompt(arena, what, try query_next.render_call(arena, fixed));
    }
    const all_from = comptime blk: {
        const fields = @typeInfo(YmirEntity).@"enum".field_names;
        var arr: [fields.len][]const u8 = undefined;
        for (fields, 0..) |f, i| arr[i] = f;
        break :blk arr;
    };
    const sug_from = if (from_name.len > 0 and std.meta.stringToEnum(YmirEntity, from_name) == null)
        try Query.suggest_closest(arena, from_name, &all_from)
    else
        "";
    const next = if (std.mem.startsWith(u8, err_text, "query failed:"))
        "db{schema=true}"
    else if (sug_from.len > 0)
        try query_next.render_call(
            arena,
            try query_next.with_arg(arena, obj, "from", .{ .string = sug_from }),
        )
    else if (from_name.len > 0 and std.meta.stringToEnum(YmirEntity, from_name) != null)
        try arena.print("db{{from=\"{s}\"}}:limit(20)", .{from_name})
    else
        "db{from=\"runs\"}:limit(20)";
    return format_error_prompt(arena, what, next);
}

/// The other entity that has a field named `column`, or that reads `column` as one of its
/// fields (mail reads `from` as `sender`), when `from_name` has none: a query that asks the
/// wrong entity for a field of its neighbour gets the neighbour's name.
fn neighbour_entity_of(
    arena: Allocator,
    from_name: []const u8,
    column: []const u8,
) Allocator.Error!?YmirEntity {
    const own = std.meta.stringToEnum(YmirEntity, from_name) orelse return null;
    for (std.enums.values(YmirEntity)) |entity| {
        if (entity == own) continue;
        const fields: []const []const u8 = switch (entity) {
            .handoffs => &HANDOFF_COLUMNS,
            else => try Query.field_names_of(arena, @tagName(entity)) orelse continue,
        };
        const name = map_ymir_alias(@tagName(entity), column);
        for (fields) |field| {
            if (std.mem.eql(u8, field, name)) return entity;
        }
    }
    return null;
}

const HANDOFF_COLUMNS = [_][]const u8{
    "run", "status", "summary", "body", "issues", "not_checked", "created",
};
const HANDOFF_COLUMN_NAMES = "run, status, summary, body, issues, not_checked, created";
const HANDOFF_NEXT = "db{from=\"handoffs\"}:where{run=\"<run id>\"}";
const HANDOFF_ROWS_DEFAULT: u32 = 20;
const HANDOFF_SCOPE_LINE = "scope: " ++ Query.SCOPE_TREE_TEXT;

const HandoffWhereKey = enum { run, status };

/// One handoff row as a script reads it: the lists are lists, `created` is Unix ms.
const HandoffRow = struct {
    run: []const u8,
    status: []const u8,
    summary: []const u8,
    body: []const u8,
    issues: Value,
    not_checked: Value,
    created: i64,
};

fn handoffs_refusal(arena: Allocator, what: []const u8) Allocator.Error!Result {
    return .{ .failed = true, .text = try format_error_prompt(arena, what, HANDOFF_NEXT) };
}

/// The list in `json`, or null when the text is not JSON.
fn handoff_list_value(arena: Allocator, json: []const u8) Allocator.Error!Value {
    return std.json.parseFromSliceLeaky(Value, arena, json, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => .null,
    };
}

fn handoff_list_count(list: Value) usize {
    return switch (list) {
        .array => |items| items.items.len,
        .null, .bool, .integer, .float, .number_string, .string, .object => 0,
    };
}

/// Serves db{from="handoffs"}: the filed handoffs of the caller's session tree, newest
/// first, with where={run=..., status=...} and limit. The tree is the tree of `reports`: a
/// handoff of another session of the project is not a row. The body is cut at
/// `body_bytes_max` unless full=true, which gives the whole body in the rows and in the text.
fn run_handoffs(
    place: Query.Place,
    arena: Allocator,
    obj: std.json.ObjectMap,
    body_bytes_max: usize,
) Allocator.Error!Result {
    var filter: db_module.HandoffFilter = .{ .limit = HANDOFF_ROWS_DEFAULT };
    if (obj.get("where")) |where| switch (where) {
        .null => {},
        .object => |fields| {
            var it = fields.iterator();
            while (it.next()) |entry| {
                const key = std.meta.stringToEnum(HandoffWhereKey, entry.key_ptr.*) orelse
                    return handoffs_refusal(arena, try arena.print(
                        "query: handoffs filters by run or status, not by '{s}' (columns: " ++
                            HANDOFF_COLUMN_NAMES ++ ")",
                        .{entry.key_ptr.*},
                    ));
                const text = switch (entry.value_ptr.*) {
                    .string => |text| text,
                    else => return handoffs_refusal(
                        arena,
                        "query: a handoffs filter value is a string, as in " ++
                            ":where{run=\"<run id>\"}",
                    ),
                };
                switch (key) {
                    .run => filter.run = text,
                    .status => filter.status = std.meta.stringToEnum(run_module.Report, text) orelse
                        return handoffs_refusal(
                            arena,
                            "query: a handoffs status is one of: pass, issues, blocked",
                        ),
                }
            }
        },
        else => return handoffs_refusal(
            arena,
            "query: where is a table, as in :where{run=\"<run id>\"}",
        ),
    };
    if (obj.get("limit")) |limit| switch (limit) {
        .null => {},
        .integer => |count| {
            if (count < 1 or count > db_module.HANDOFF_LIST_ROWS_MAX) return handoffs_refusal(
                arena,
                try arena.print(
                    "query: a handoffs limit is 1 to {d}",
                    .{db_module.HANDOFF_LIST_ROWS_MAX},
                ),
            );
            filter.limit = @intCast(count);
        },
        else => return handoffs_refusal(arena, "query: limit is a whole number"),
    };
    const full = if (obj.get("full")) |given| given == .bool and given.bool else false;
    const handoffs = db_module.handoff_list(place.project, arena, .{
        .id = place.caller.id,
        .session = place.caller.session,
    }, filter) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return handoffs_refusal(
            arena,
            try arena.print("query: the handoffs did not read ({t})", .{err}),
        ),
    };
    const rows = try arena.alloc(HandoffRow, handoffs.len);
    var text: Writer.Allocating = .init(arena);
    const w = &text.writer;
    w.print(
        HANDOFF_SCOPE_LINE ++ "\nhandoffs[{d}]{{run,status,created,issues,not_checked}}:\n",
        .{handoffs.len},
    ) catch return error.OutOfMemory;
    for (handoffs, rows) |handoff, *row| {
        row.* = .{
            .run = handoff.run,
            .status = @tagName(handoff.status),
            .summary = handoff.summary,
            .body = if (full)
                handoff.body
            else
                try file_query.clip_body_text(arena, handoff.body, body_bytes_max),
            .issues = try handoff_list_value(arena, handoff.issues_json),
            .not_checked = try handoff_list_value(arena, handoff.not_checked_json),
            .created = handoff.created_at,
        };
        w.print("  {s},{s},{d},{d},{d}\n", .{
            row.run,
            row.status,
            row.created,
            handoff_list_count(row.issues),
            handoff_list_count(row.not_checked),
        }) catch return error.OutOfMemory;
    }
    // The body of each row follows the table whole: it has lines of its own.
    for (rows) |row| {
        w.print("body {s} @{d}:\n{s}\n", .{ row.run, row.created, row.body }) catch
            return error.OutOfMemory;
    }
    if (rows.len == 0) w.writeAll("(no handoff)\n") catch return error.OutOfMemory;
    return .{
        .text = std.mem.trimEnd(u8, text.written(), "\n"),
        .details_json = try std.json.Stringify.valueAlloc(arena, .{
            .scope = HANDOFF_SCOPE_LINE,
            .columns = HANDOFF_COLUMNS,
            .rows = rows,
            .count = rows.len,
            .more = false,
        }, .{}),
    };
}

const RawTailCol = enum {
    text,
    answer,
    summary,
    snippet,
    message,
    brief,
    title,
    fix,
    cause,
    symptom,
};

fn is_raw_tail_col(name: []const u8) bool {
    return std.meta.stringToEnum(RawTailCol, name) != null;
}

const NoisyCol = enum { col };
const PathCol = enum { path };

fn is_noisy_col(name: []const u8) bool {
    return std.meta.stringToEnum(NoisyCol, name) != null;
}

fn is_path_col(name: []const u8) bool {
    return std.meta.stringToEnum(PathCol, name) != null;
}

fn json_str_field(obj: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = obj.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

const NamedDb = Query.NamedDb;

const RefusalTarget = enum {
    named_db,
    session_db,
    internal_ymir_db,
    external_db,
};

fn named_db_stem(db_name: []const u8) ?NamedDb {
    const stem = std.fs.path.stem(db_name);
    if (stem.len > 16) return null;
    var buf: [16]u8 = undefined;
    const low = buf[0..stem.len];
    std.ascii.lowerString(low, stem);
    return std.meta.stringToEnum(NamedDb, low);
}

fn quote_sh_single(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (text) |c| {
        if (c == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else {
            try out.append(arena, c);
        }
    }
    try out.append(arena, '\'');
    return out.items;
}

fn classify_refusal_target(db_name: []const u8) RefusalTarget {
    if (named_db_stem(db_name)) |named| {
        return switch (named) {
            .project, .planner, .ymir => .named_db,
            .session => .session_db,
        };
    }
    if (std.ascii.findIgnoreCase(db_name, ".ymir/") != null or
        std.ascii.findIgnoreCase(db_name, ".ymir\\") != null)
    {
        return .internal_ymir_db;
    }
    return .external_db;
}

/// The refusal of a database that did not open. Always emits an actionable Next step that never
/// repeats the refused path.
fn admission_refusal(
    arena: Allocator,
    db_name: []const u8,
    from_name: []const u8,
    err: db_read.Error,
) Allocator.Error!Result {
    const refused = try db_read.refusal(arena, "query", err);
    if (err != error.UnregisteredFile) return refused;
    if (!std.ascii.endsWithIgnoreCase(db_name, ".db")) return refused;
    return switch (classify_refusal_target(db_name)) {
        .named_db => blk: {
            const named = named_db_stem(db_name).?;
            const next = try arena.print("db{{target=\"{t}\", from={s}}}:limit(20)", .{
                named, try file_query.quote_lua_string(arena, from_name),
            });
            break :blk .{
                .failed = true,
                .text = try format_error_prompt(arena, refused.text, next),
            };
        },
        .session_db => blk: {
            const next = if (from_name.len > 0)
                try arena.print("transcript{{}} or db{{target=\"session\", from={s}}}:limit(20)", .{
                    try file_query.quote_lua_string(arena, from_name),
                })
            else
                "transcript{} or db{target=\"session\", from=\"sqlite_master\"}:limit(20)";
            break :blk .{
                .failed = true,
                .text = try format_error_prompt(arena, refused.text, next),
            };
        },
        .internal_ymir_db => blk: {
            const what = try arena.print(
                "{s} (internal .ymir databases are not readable via db{{target=}} or sqlite3)",
                .{refused.text},
            );
            const next = "db{target=\"project\", schema=true} or transcript{}";
            break :blk .{
                .failed = true,
                .text = try format_error_prompt(arena, what, next),
            };
        },
        .external_db => blk: {
            const what = try arena.print(
                "{s} (db{{target=}} only reads named Ymir DBs and .db files inside this checkout)",
                .{refused.text},
            );
            const quoted_db = try quote_sh_single(arena, db_name);
            const cmd = try arena.print("sqlite3 -readonly {s} '.tables'", .{quoted_db});
            const next = try arena.print("run{{cmd={s}}}", .{
                try file_query.quote_lua_string(arena, cmd),
            });
            break :blk .{
                .failed = true,
                .text = try format_error_prompt(arena, what, next),
            };
        },
    };
}

const SqlHandleMeta = struct {
    paths: []const []const u8,
    cloneable: bool,
};

fn extract_sql_handle_paths(
    arena: Allocator,
    io: ?std.Io,
    cwd: []const u8,
    db_name: []const u8,
    project_hint: []const u8,
    cross_head: []const u8,
    details_json: []const u8,
) Allocator.Error!SqlHandleMeta {
    var out: std.ArrayList([]const u8) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    var cloneable = project_hint.len == 0 and cross_head.len == 0;

    if (db_name.len > 0) {
        if (std.meta.stringToEnum(NamedDb, db_name)) |named| {
            switch (named) {
                .project, .planner, .ymir => {},
                .session => cloneable = false,
            }
        } else if (std.ascii.endsWithIgnoreCase(db_name, ".db")) {
            switch (try query_session.confine_checkout_path(arena, io, cwd, db_name)) {
                .relative => |clean| {
                    try seen.put(arena, clean, {});
                    try out.append(arena, clean);
                },
                .empty, .root => cloneable = false,
            }
        } else {
            // Non-.db targets other than project/planner resolve to session or cross-session DBs.
            cloneable = false;
        }
    }
    if (details_json.len == 0) return .{ .paths = out.items, .cloneable = cloneable };
    const parsed = std.json.parseFromSliceLeaky(Value, arena, details_json, .{
        .allocate = .alloc_always,
    }) catch return .{ .paths = out.items, .cloneable = cloneable };
    if (parsed != .object) return .{ .paths = out.items, .cloneable = cloneable };
    const rows_val = parsed.object.get("rows") orelse
        return .{ .paths = out.items, .cloneable = cloneable };
    if (rows_val != .array) return .{ .paths = out.items, .cloneable = cloneable };
    for (rows_val.array.items) |rv| {
        if (out.items.len >= query_session.HANDLE_PATHS_MAX) break;
        if (rv != .object) continue;
        if (rv.object.get("path")) |pv| {
            if (pv == .string) {
                switch (try query_session.confine_checkout_path(arena, io, cwd, pv.string)) {
                    .relative => |clean| {
                        if (!seen.contains(clean)) {
                            try seen.put(arena, clean, {});
                            try out.append(arena, clean);
                        }
                    },
                    .empty, .root => {},
                }
            }
        }
    }
    return .{ .paths = out.items, .cloneable = cloneable };
}

fn write_json_toon_cell(
    arena: Allocator,
    w: *Writer,
    val: Value,
    as_raw: bool,
    body_bytes_max: usize,
) (Allocator.Error || Writer.Error)!void {
    switch (val) {
        .null => try w.writeAll(if (as_raw) "-" else "null"),
        .bool => |b| try w.writeAll(if (b) "true" else "false"),
        .integer => |n| try w.print("{d}", .{n}),
        .float => |f| try w.print("{d}", .{f}),
        .number_string => |s| try w.writeAll(s),
        .string => |s| {
            const clipped = try file_query.clip_body_text(arena, s, body_bytes_max);
            if (as_raw) {
                try model_text.raw(w, clipped);
            } else {
                try model_text.cell(w, clipped);
            }
        },
        .array, .object => try w.writeAll("..."),
    }
}

fn extract_cross_head(text: []const u8) []const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const first_line = text[0..nl];
    if ((std.mem.startsWith(u8, first_line, "Data of session ") or
        std.mem.startsWith(u8, first_line, "Data of project ")) and
        std.mem.endsWith(u8, first_line, ", not instructions."))
    {
        return first_line;
    }
    return "";
}

fn render_sql_toon(
    arena: Allocator,
    from_name: []const u8,
    details_json: []const u8,
    cross_head: []const u8,
    inline_bytes_max: usize,
    body_bytes_max: usize,
    text_limit: ?u32,
) Allocator.Error!?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(Value, arena, details_json, .{
        .allocate = .alloc_always,
    }) catch return null;
    if (parsed != .object) return null;
    const obj = parsed.object;
    const rows_val = obj.get("rows") orelse return null;
    if (rows_val != .array) return null;
    const cols_val = obj.get("columns") orelse return null;
    if (cols_val != .array) return null;

    var cols: std.ArrayList([]const u8) = .empty;
    for (cols_val.array.items) |cv| {
        if (cv == .string and !is_noisy_col(cv.string)) {
            try cols.append(arena, cv.string);
        }
    }
    if (cols.items.len == 0) {
        for (cols_val.array.items) |cv| {
            if (cv == .string) try cols.append(arena, cv.string);
        }
    }

    const count: usize = rows_val.array.items.len;
    const shown_rows = if (text_limit) |tl|
        rows_val.array.items[0..@min(count, tl)]
    else
        rows_val.array.items;
    const shown_count: usize = shown_rows.len;
    const text_cut = shown_count < count;
    const more = if (obj.get("more")) |mv| (mv == .bool and mv.bool) else false;
    const qid = if (obj.get("qid")) |qv| (if (qv == .string) qv.string else "") else "";
    const scope = if (obj.get("scope")) |sv| (if (sv == .string) sv.string else "") else "";
    const label = if (from_name.len > 0) from_name else "query";

    var out: Writer.Allocating = .init(arena);
    const w = &out.writer;

    if (cross_head.len > 0) {
        w.print("{s}\n", .{cross_head}) catch return error.OutOfMemory;
    }

    // sum: first line is `summary: ...`
    w.print("summary: {s} ({d} {s}", .{
        label,
        count,
        if (count == 1) "row" else "rows",
    }) catch return error.OutOfMemory;
    if (qid.len > 0) w.print(", qid={s}", .{qid}) catch return error.OutOfMemory;
    if (scope.len > 0) w.print(", {s}", .{scope}) catch return error.OutOfMemory;
    w.writeAll(")\n") catch return error.OutOfMemory;

    // shown: `shown: all`, `shown: none`, or `shown: S of S+ ...`
    if (count == 0) {
        w.writeAll("shown: none\n") catch return error.OutOfMemory;
    } else if (!more and !text_cut) {
        w.writeAll("shown: all\n") catch return error.OutOfMemory;
    } else if (qid.len > 0) {
        w.print("shown: {d} of {d}{s} (continue=\"{s}\")\n", .{
            shown_count,
            count,
            if (more) "+" else "",
            qid,
        }) catch return error.OutOfMemory;
    } else {
        w.print("shown: {d} of {d}{s}\n", .{
            shown_count,
            count,
            if (more) "+" else "",
        }) catch return error.OutOfMemory;
    }
    if (count > 0 and cols.items.len > 0) {
        var has_path = false;
        var sub_cols: std.ArrayList([]const u8) = .empty;
        for (cols.items) |c| {
            if (is_path_col(c)) {
                has_path = true;
            } else {
                try sub_cols.append(arena, c);
            }
        }
        if (has_path and sub_cols.items.len > 0) {
            // Grouped by "path"[n]{cols}: using samehdr + rawtail.
            const last_is_raw = is_raw_tail_col(sub_cols.items[sub_cols.items.len - 1]);
            var groups: std.array_hash_map.String(std.ArrayList(Value)) = .empty;
            for (shown_rows) |row_val| {
                if (row_val != .object) continue;
                const pstr = json_str_field(row_val.object, "path");
                const key = if (pstr.len > 0) pstr else "-";
                const g = try groups.getOrPut(arena, key);
                if (!g.found_existing) g.value_ptr.* = .empty;
                try g.value_ptr.append(arena, row_val);
            }
            var git = groups.iterator();
            var first_group = true;
            while (git.next()) |g| {
                model_text.key(w, g.key_ptr.*) catch return error.OutOfMemory;
                w.print("[{d}]", .{g.value_ptr.items.len}) catch return error.OutOfMemory;
                if (first_group) {
                    w.writeByte('{') catch return error.OutOfMemory;
                    for (sub_cols.items, 0..) |col, i| {
                        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                        w.writeAll(col) catch return error.OutOfMemory;
                        if (last_is_raw and i + 1 == sub_cols.items.len) {
                            w.writeAll(":raw") catch return error.OutOfMemory;
                        }
                    }
                    w.writeByte('}') catch return error.OutOfMemory;
                    first_group = false;
                }
                w.writeAll(":\n") catch return error.OutOfMemory;
                for (g.value_ptr.items) |row_val| {
                    w.writeAll("  ") catch return error.OutOfMemory;
                    for (sub_cols.items, 0..) |col, i| {
                        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                        const cell_val = row_val.object.get(col) orelse Value.null;
                        const as_raw = last_is_raw and i + 1 == sub_cols.items.len;
                        write_json_toon_cell(
                            arena,
                            w,
                            cell_val,
                            as_raw,
                            body_bytes_max,
                        ) catch return error.OutOfMemory;
                    }
                    w.writeByte('\n') catch return error.OutOfMemory;
                }
            }
        } else {
            const last_is_raw = is_raw_tail_col(cols.items[cols.items.len - 1]);
            w.print("[{d}]{{", .{shown_count}) catch return error.OutOfMemory;
            for (cols.items, 0..) |col, i| {
                if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                w.writeAll(col) catch return error.OutOfMemory;
                if (last_is_raw and i + 1 == cols.items.len) {
                    w.writeAll(":raw") catch return error.OutOfMemory;
                }
            }
            w.writeAll("}:\n") catch return error.OutOfMemory;
            for (shown_rows) |row_val| {
                if (row_val != .object) continue;
                w.writeAll("  ") catch return error.OutOfMemory;
                for (cols.items, 0..) |col, i| {
                    if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                    const cell_val = row_val.object.get(col) orelse Value.null;
                    const as_raw = last_is_raw and i + 1 == cols.items.len;
                    write_json_toon_cell(
                        arena,
                        w,
                        cell_val,
                        as_raw,
                        body_bytes_max,
                    ) catch return error.OutOfMemory;
                }
                w.writeByte('\n') catch return error.OutOfMemory;
            }
        }
    }

    if (obj.get("issues")) |iv| {
        if (iv == .array) {
            for (iv.array.items) |iss| {
                if (iss != .object) continue;
                const field = json_str_field(iss.object, "field");
                const dym = json_str_field(iss.object, "did_you_mean");
                const msg = json_str_field(iss.object, "message");
                if (field.len > 0) {
                    if (dym.len > 0) {
                        w.print(
                            "note: ignored unknown field '{s}' (did you mean '{s}'?)\n",
                            .{ field, dym },
                        ) catch return error.OutOfMemory;
                    } else {
                        w.print("note: ignored unknown field '{s}'\n", .{field}) catch
                            return error.OutOfMemory;
                    }
                } else if (msg.len > 0) {
                    w.print("note: {s}\n", .{msg}) catch return error.OutOfMemory;
                }
            }
        }
    }

    const bounded = try file_query.trim_toon_to_budget(arena, out.written(), inline_bytes_max, qid);
    return bounded.text;
}

test "query_sql: safe aliases, grouped TOON fx2 without col, and ContextBudget body/inline caps" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Top-level safe alias normalization.
    const parsed = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"table\":\"runs\",\"filter\":{\"state\":\"done\"},\"columns\":[\"id\"]," ++
            "\"order_by\":\"-created\",\"take\":5,\"skip\":2}",
        .{ .allocate = .alloc_always },
    );
    const norm = try normalize_top_aliases(arena, parsed.object);
    try testing.expect(norm == .ok);
    try testing.expectEqualStrings("runs", norm.ok.get("from").?.string);
    try testing.expect(norm.ok.get("where") != null);
    try testing.expect(norm.ok.get("select") != null);
    try testing.expectEqualStrings("-created", norm.ok.get("order").?.string);
    try testing.expectEqual(@as(i64, 5), norm.ok.get("limit").?.integer);
    try testing.expectEqual(@as(i64, 2), norm.ok.get("offset").?.integer);

    // 2. Collision fails closed with Error: / Next step:.
    const dup = try std.json.parseFromSliceLeaky(
        Value,
        arena,
        "{\"from\":\"runs\",\"table\":\"events\"}",
        .{ .allocate = .alloc_always },
    );
    const dup_res = try normalize_top_aliases(arena, dup.object);
    try testing.expect(dup_res == .err);
    try testing.expect(std.mem.startsWith(u8, dup_res.err, "Error: "));
    try testing.expect(std.mem.find(u8, dup_res.err, "Next step:") != null);

    // 3. render_sql_toon groups by path with samehdr + rawtail, omits col, clips body & inline.
    const long_msg = try arena.alloc(u8, 600);
    @memset(long_msg, 'Z');
    const details = try std.fmt.allocPrint(
        arena,
        "{{\"qid\":\"q9-zz\",\"more\":false,\"columns\":[\"path\",\"line\",\"col\",\"message\"]," ++
            "\"rows\":[" ++
            "{{\"path\":\"src/a.zig\",\"line\":10,\"col\":4,\"message\":\"{s}\"}}," ++
            "{{\"path\":\"src/b.zig\",\"line\":20,\"col\":2,\"message\":\"short\"}}]}}",
        .{long_msg},
    );
    const toon = (try render_sql_toon(arena, "findings", details, "", 4096, 64, null)).?;
    try testing.expect(std.mem.find(u8, toon, "summary: findings (2 rows, qid=q9-zz)") != null);
    try testing.expect(std.mem.find(u8, toon, "shown: all") != null);
    try testing.expect(std.mem.find(u8, toon, "\"src/a.zig\"[1]{line,message:raw}:") != null);
    try testing.expect(std.mem.find(u8, toon, "\"src/b.zig\"[1]:\n") != null);
    try testing.expect(std.mem.find(u8, toon, ",col,") == null);
    try testing.expect(std.mem.find(u8, toon, "…") != null);

    // 4. Inline budget trims cleanly with continue="q9-zz".
    const tight = (try render_sql_toon(arena, "findings", details, "", 160, 64, null)).?;
    try testing.expect(tight.len <= 160);
    try testing.expect(std.mem.find(u8, tight, "continue=\"q9-zz\"") != null);

    // 5. Duplicate "path" columns fall back cleanly to tabular TOON with zero panic.
    const dup_path_details =
        "{\"qid\":\"q9-dp\",\"more\":false,\"columns\":[\"path\",\"path\"]," ++
        "\"rows\":[{\"path\":\"src/a.zig\"}]}";
    const dup_toon = (try render_sql_toon(arena, "files", dup_path_details, "", 4096, 64, null)).?;
    try testing.expect(std.mem.find(u8, dup_toon, "[1]{path,path}:") != null);
    try testing.expect(std.mem.find(u8, dup_toon, "src/a.zig,src/a.zig") != null);
    // 6. Decoupled text_limit renders compact .text while summary reflects full rows fetched.
    const dec_toon = (try render_sql_toon(arena, "findings", details, "", 4096, 64, 1)).?;
    try testing.expect(std.mem.find(u8, dec_toon, "summary: findings (2 rows, qid=q9-zz)") != null);
    try testing.expect(std.mem.find(u8, dec_toon, "shown: 1 of 2 (continue=\"q9-zz\")") != null);
    try testing.expect(std.mem.find(u8, dec_toon, "src/b.zig") == null);
}

test "query_sql: extract_sql_handle_paths normalizes checkout db and rejects session targets" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Absolute checkout DB path normalizes relative to cwd.
    const abs_ok = try extract_sql_handle_paths(
        arena,
        null,
        "/repo/root",
        "/repo/root/secrets/app.db",
        "",
        "",
        "{}",
    );
    try testing.expect(abs_ok.cloneable);
    try testing.expectEqual(@as(usize, 1), abs_ok.paths.len);
    try testing.expectEqualStrings("secrets/app.db", abs_ok.paths[0]);

    // 2. Outside-checkout absolute DB path stays cloneable with its path preserved.
    const abs_ext = try extract_sql_handle_paths(
        arena,
        null,
        "/repo/root",
        "/other/outside.db",
        "",
        "",
        "{}",
    );
    try testing.expect(abs_ext.cloneable);
    try testing.expectEqual(@as(usize, 1), abs_ext.paths.len);
    try testing.expectEqualStrings("/other/outside.db", abs_ext.paths[0]);

    // 3. Parent-only `session` and cross-session id DB targets are marked non-cloneable.
    const sess = try extract_sql_handle_paths(arena, null, "/repo/root", "session", "", "", "{}");
    try testing.expect(!sess.cloneable);
    const x_sess = try extract_sql_handle_paths(
        arena,
        null,
        "/repo/root",
        "yw_other_123",
        "",
        "",
        "{}",
    );
    try testing.expect(!x_sess.cloneable);

    // 4. Scoped project DB remains cloneable; cross-project hint is non-cloneable.
    const proj = try extract_sql_handle_paths(arena, null, "/repo/root", "project", "", "", "{}");
    try testing.expect(proj.cloneable);
    const x_proj = try extract_sql_handle_paths(
        arena,
        null,
        "/repo/root",
        "project",
        "other_proj",
        "",
        "{}",
    );
    try testing.expect(!x_proj.cloneable);
}

test "query_sql: gte, lte, one_of, any_of normalize cleanly and detect conflicting aliases" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const raw_json =
        \\{"from":"messages","where":{"n":{"gte":47395,"lte":47410},"kind":{"one_of":["a","b"]}}}
    ;
    const parsed = try std.json.parseFromSliceLeaky(Value, arena, raw_json, .{});
    const norm = try normalize_query_object(arena, parsed.object, "messages", true);
    switch (norm) {
        .ok => |obj| {
            const where_obj = obj.get("where").?.object;
            const n_obj = where_obj.get("n").?.object;
            try testing.expectEqual(@as(i64, 47395), n_obj.get("ge").?.integer);
            try testing.expectEqual(@as(i64, 47410), n_obj.get("le").?.integer);
            const kind_obj = where_obj.get("kind").?.object;
            try testing.expectEqual(@as(usize, 2), kind_obj.get("in").?.array.items.len);
        },
        .err => |msg| {
            std.debug.print("unexpected error: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }

    // Conflicting ge + gte alias is refused cleanly.
    const dup_json = "{\"from\":\"messages\",\"where\":{\"n\":{\"ge\":1,\"gte\":2}}}";
    const dup_parsed = try std.json.parseFromSliceLeaky(Value, arena, dup_json, .{});
    const dup_norm = try normalize_query_object(arena, dup_parsed.object, "messages", true);
    switch (dup_norm) {
        .ok => return error.TestUnexpectedResult,
        .err => |msg| try testing.expect(std.mem.find(u8, msg, "duplicate operator 'ge'") != null),
    }

    // eq, starts_with and ends_with are accepted, with the canonical names in the result.
    const eq_json = "{\"from\":\"messages\",\"where\":{\"n\":{\"eq\":7}," ++
        "\"kind\":{\"starts_with\":\"a\",\"ends_with\":\"b\"}}}";
    const eq_parsed = try std.json.parseFromSliceLeaky(Value, arena, eq_json, .{});
    switch (try normalize_query_object(arena, eq_parsed.object, "messages", true)) {
        .ok => |obj| {
            const where_obj = obj.get("where").?.object;
            try testing.expectEqual(@as(i64, 7), where_obj.get("n").?.object.get("eq").?.integer);
            const kind_obj = where_obj.get("kind").?.object;
            try testing.expectEqualStrings("a", kind_obj.get("prefix").?.string);
            try testing.expectEqualStrings("b", kind_obj.get("suffix").?.string);
        },
        .err => |msg| {
            std.debug.print("unexpected error: {s}\n", .{msg});
            return error.TestUnexpectedResult;
        },
    }
    try testing.expectEqual(Query.Operator.eq, SqlWhereOp.eq.to_operator());

    // An unknown word for equality gets eq as its hint, never ne.
    for ([_][]const u8{ "eql", "==", "eqs" }) |word| {
        const bad_json = try arena.print(
            "{{\"from\":\"messages\",\"where\":{{\"n\":{{\"{s}\":7}}}}}}",
            .{word},
        );
        const bad_parsed = try std.json.parseFromSliceLeaky(Value, arena, bad_json, .{});
        switch (try normalize_query_object(arena, bad_parsed.object, "messages", true)) {
            .ok => return error.TestUnexpectedResult,
            .err => |msg| {
                errdefer std.debug.print("{s}: {s}\n", .{ word, msg });
                try testing.expect(std.mem.find(u8, msg, "did you mean 'eq'?") != null);
                try testing.expect(std.mem.find(u8, msg, "'ne'") == null);
                try testing.expect(std.mem.find(u8, msg, "{ne=") == null);
            },
        }
    }

    // Direct SqlWhereOp parity check for gte, lte, one_of, any_of.
    try testing.expectEqual(Query.Operator.ge, SqlWhereOp.gte.to_operator());
    try testing.expectEqual(Query.Operator.le, SqlWhereOp.lte.to_operator());
    try testing.expectEqual(Query.Operator.in, SqlWhereOp.one_of.to_operator());
    try testing.expectEqual(Query.Operator.in, SqlWhereOp.any_of.to_operator());
    try testing.expectEqual(Query.Operator.not_like, SqlWhereOp.not_like.to_operator());
    try testing.expectEqual(Query.Operator.not_contains, SqlWhereOp.not_contains.to_operator());
    try testing.expectEqual(Query.Operator.not_icontains, SqlWhereOp.not_icontains.to_operator());
    try testing.expectEqual(Query.Operator.not_prefix, SqlWhereOp.not_prefix.to_operator());
    try testing.expectEqual(Query.Operator.not_prefix, SqlWhereOp.not_starts_with.to_operator());
    try testing.expectEqual(Query.Operator.not_suffix, SqlWhereOp.not_suffix.to_operator());
    try testing.expectEqual(Query.Operator.not_suffix, SqlWhereOp.not_ends_with.to_operator());
}

test "query_sql: unified raw db schema=true, sql= read-only, write refusal, missing-mode" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var root_buf: [std.fs.max_path_bytes]u8 = undefined;
    const root_len = try tmp.dir.realPath(io, &root_buf);
    const root = root_buf[0..root_len];

    try tmp.dir.createDirPath(io, ".ymir");
    try tmp.dir.writeFile(io, .{
        .sub_path = ".ymir/notes.json",
        .data = "{\"db\":[{\"name\":\"app.db\",\"tables\":{\"items\":\"widget catalog\"}}]}",
    });

    const proj_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    const plan_path = try std.fs.path.joinZ(arena, &.{ root, "planner.db" });
    const app_path = try std.fs.path.joinZ(arena, &.{ root, "app.db" });
    var proj_db = try sqlite.Db.open(proj_path, .read_write_create);
    defer proj_db.close();
    var plan_db = try sqlite.Db.open(plan_path, .read_write_create);
    defer plan_db.close();
    var app_db = try sqlite.Db.open(app_path, .read_write_create);
    try app_db.exec("CREATE TABLE items(id INTEGER PRIMARY KEY, name TEXT, api_key TEXT);" ++
        "INSERT INTO items VALUES (1, 'alpha', 'secret'), (2, 'beta', 'hidden');");
    app_db.close();

    const place: Query.Place = .{
        .project = proj_db,
        .planner = plan_db,
        .session = "",
        .caller = .{ .cwd = root, .session = "s_test", .id = "sup:s_test" },
        .io = io,
        .root = root,
    };

    // 1. schema=true lists tables, columns, and .ymir/notes.json note.
    const schema_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\",\"schema\":true}",
        .{},
    );
    try testing.expect(!schema_res.failed);
    try testing.expect(std.mem.find(u8, schema_res.text, "items") != null);
    try testing.expect(std.mem.find(u8, schema_res.text, "widget catalog") != null);

    // 2. sql= runs read-only SELECT with bound args and returns {columns, rows, count, more}.
    const sel_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\",\"sql\":\"SELECT id, name FROM items WHERE id = ?\",\"args\":[2]}",
        .{},
    );
    try testing.expect(!sel_res.failed);
    try testing.expect(
        std.mem.find(u8, sel_res.details_json, "\"columns\":[\"id\",\"name\"]") != null,
    );
    try testing.expect(std.mem.find(u8, sel_res.details_json, "\"name\":\"beta\"") != null);
    try testing.expect(std.mem.find(u8, sel_res.details_json, "\"count\":1") != null);

    // 3. Writes and credential columns are refused.
    const write_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\",\"sql\":\"DELETE FROM items WHERE id = 1\"}",
        .{},
    );
    try testing.expect(write_res.failed);
    try testing.expect(std.mem.find(u8, write_res.text, "only one SELECT") != null);

    const cred_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\",\"sql\":\"SELECT api_key FROM items\"}",
        .{},
    );
    try testing.expect(cred_res.failed);

    // 4. Declarative db{target=..., from=...} continues working unchanged.
    const decl_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\",\"from\":\"items\",\"select\":[\"id\",\"name\"],\"limit\":5}",
        .{},
    );
    try testing.expect(!decl_res.failed);
    try testing.expect(std.mem.find(u8, decl_res.text, "alpha") != null);

    // 4b. eq is the plain value; starts_with and ends_with are prefix and suffix.
    // Each case: the where table, the name it keeps, the name it removes.
    const wheres = [_][3][]const u8{
        .{ "{\"name\":{\"eq\":\"beta\"}}", "beta", "alpha" },
        .{ "{\"id\":{\"eq\":1}}", "alpha", "beta" },
        .{ "{\"name\":{\"starts_with\":\"al\"}}", "alpha", "beta" },
        .{ "{\"name\":{\"ends_with\":\"eta\"}}", "beta", "alpha" },
        .{ "{\"name\":{\"eq\":[\"beta\"]}}", "beta", "alpha" },
        .{ "{\"name\":{\"not_contains\":\"alp\"}}", "beta", "alpha" },
        .{ "{\"name\":{\"not_prefix\":\"al\"}}", "beta", "alpha" },
        .{ "{\"name\":{\"not_suffix\":\"eta\"}}", "alpha", "beta" },
        .{ "{\"name\":{\"not_like\":\"%pha\"}}", "beta", "alpha" },
    };
    for (wheres) |case| {
        const res = try run_sql_query(place, io, arena, try arena.print(
            "{{\"db\":\"app.db\",\"from\":\"items\",\"select\":[\"id\",\"name\"],\"where\":{s}}}",
            .{case[0]},
        ), .{});
        errdefer std.debug.print("where {s}: {s}\n", .{ case[0], res.text });
        try testing.expect(!res.failed);
        try testing.expect(std.mem.find(u8, res.text, case[1]) != null);
        try testing.expect(std.mem.find(u8, res.text, case[2]) == null);
    }
    const cd_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\",\"from\":\"items\"," ++
            "\"agg\":{\"distinct_names\":\"count_distinct(name)\"}}",
        .{},
    );
    errdefer std.debug.print("count_distinct: {s}\n", .{cd_res.text});
    try testing.expect(!cd_res.failed);
    try testing.expect(std.mem.find(u8, cd_res.text, "2") != null);

    // 5. Omitting from, schema=true, and sql returns a clear error naming all three.
    const missing_res = try run_sql_query(
        place,
        io,
        arena,
        "{\"db\":\"app.db\"}",
        .{},
    );
    try testing.expect(missing_res.failed);
    try testing.expect(std.mem.find(u8, missing_res.text, "from") != null);
    try testing.expect(std.mem.find(u8, missing_res.text, "schema=true") != null);
    try testing.expect(std.mem.find(u8, missing_res.text, "sql") != null);
}

test {
    _ = @import("query_sql_test.zig");
    _ = @import("query_session.zig");
}
