//! Lazy collection engine with predicate/projection/aggregation pushdown and shared-scan
//! batch optimizer for codemode (`files{}`, `symbols{}`).
//!
//! Sources return lightweight lazy table handles (`Table.lazy_plan != 0`, zero visible metatable,
//! `type(v) == "table"`). Pure combinators (`:filter`, `:reject`, `:pick`, `:map`, `:sort_by`,
//! `:take`, `:drop`, `:agg`, `:top`, `:count_by`, `:uniq`, `:flat_map`, `:group_by`, `:index_by`,
//! `:partition`, `:reverse`, `:compact`, `:chunk`, `:zip`, `:slice`, `:stats`, `:join_by`,
//! `:left_join`, `:semi_join`, `:anti_join`) append immutable DAG nodes in O(1) with 0 I/O.
//!
//! At the first strictness barrier (table observation, scalar sink, `return`, `try` exit, or any
//! mutating effect), `force_*` runs:
//!   1. Dead-plan elimination: unreferenced intermediate nodes are never materialized.
//!   2. Relational pushdown: fuses filter/reject -> `where`, sort -> `order`, take/drop/first/
//!      any/none/min_by/max_by -> `limit`/`offset`, agg/top/count/sum -> `group`/`agg`/`order`,
//!      pick/pluck -> `select` (eliminating `lines` / `text` I/O).
//!   3. Multi-query shared-scan batching: compatible `repo_query` plans execute in one
//!      `queries=[...]` batch sharing `ScanCache` (1 disk walk) and `AstCache` (1 AST parse).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const json = @import("../lua/json.zig");
const os_date = @import("../lua/support/os_date.zig");
const regex_call = @import("../regex/call.zig");
const helpers = @import("helpers.zig");
const data_helpers = @import("data_helpers.zig");
const unified_grep = @import("unified_grep.zig");
const model_text = @import("../harness/model_text.zig");
const repo_query = @import("../scout/repo_query.zig");
const TestScope = @import("../scout/test_scope.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const LuaFailure = value.Error;
const NIL = value.NIL;

/// Each query and each chain step of a script is one plan. Above the limit a step filters the rows
/// that Lua holds, which have fewer columns than the query engine.
pub const MAX_PLANS: u32 = 4096;
pub const MAX_CHAIN_DEPTH: u32 = 32;
pub const MAX_BATCH_SIZE: usize = 16;
const WALK_DEPTH_MAX: u32 = 32;
pub const LUA_AGG_ROWS_MAX: i64 = 65_536;
const SEMI_JOIN_PUSHDOWN_KEYS_MAX: usize = 65_536;
/// A query holds the key list of `one_of`/`not_in`, so its limits are above those of `json.encode`.
const QUERY_JSON_LIMITS: json.EncodeLimits = .{
    .nodes_max = 1_048_576,
    .array_items_max = 262_144,
};
comptime {
    assert(QUERY_JSON_LIMITS.array_items_max >= SEMI_JOIN_PUSHDOWN_KEYS_MAX);
    assert(QUERY_JSON_LIMITS.nodes_max > QUERY_JSON_LIMITS.array_items_max);
}

/// The JSON text of the query `fields`, in the arena of `ev`.
fn encode_query(ev: *Eval, fields: TableId) LuaFailure![]const u8 {
    const prev_mib = ev.json_text_max_mib;
    ev.json_text_max_mib = @max(prev_mib, unified_grep.DETAILS_MAX_MIB);
    defer ev.json_text_max_mib = prev_mib;
    const text = try json.encode_with_limits(ev, &.{value.table_value(fields)}, QUERY_JSON_LIMITS);
    return ev.arena.dupe(u8, text);
}

pub const ExecResult = struct {
    text: []const u8,
    details_json: []const u8,
    failed: bool,
};

pub const ExecuteFn = *const fn (
    ev: *Eval,
    helper: helpers.Helper,
    args_json: []const u8,
) LuaFailure!ExecResult;

pub const EnrichFn = *const fn (
    ev: *Eval,
    tbl: TableId,
    text: *[]const u8,
    helper: helpers.Helper,
    had_explicit_limit: bool,
    symbols_body: bool,
    symbols_offset: u64,
    symbols_context: u32,
) LuaFailure!void;

pub const GrepExecFn = *const fn (
    ev: *Eval,
    fields: TableId,
    agg_scan: bool,
    limit_override: ?u32,
) LuaFailure!Value;
pub const NotePartialFn = *const fn (
    ev: *Eval,
    tbl: TableId,
    fields: TableId,
    helper: helpers.Helper,
    has_post: bool,
    is_raw_source: bool,
) LuaFailure!void;
pub const SoftErrorFn = *const fn (
    ev: *Eval,
    root_id: u32,
    tool_name: []const u8,
    args_json: []const u8,
    err_msg: []const u8,
) LuaFailure!bool;

pub const Callbacks = struct {
    exec: ExecuteFn,
    enrich: EnrichFn,
    exec_grep: ?GrepExecFn = null,
    note_partial: ?NotePartialFn = null,
    /// Tells why a scan with no row could not find what its `glob` names.
    note_scope: ?*const fn (ev: *Eval, tbl: TableId, fields: TableId) LuaFailure!void = null,
    on_soft_error: ?SoftErrorFn = null,
    /// Adds a footer note on what the rows do not say.
    note: ?*const fn (ev: *Eval, text: []const u8) LuaFailure!void = null,
    /// The script has the word `test_block`, so a function of it can read the column of a symbol.
    names_test_block: bool = false,
};

pub const PlanState = enum(u8) {
    pending,
    /// In the work list of a `materialize_plan_ids`; a read of its table before its turn does it.
    queued,
    /// Its steps are being compiled or run; a read of its table now is a read of itself.
    running,
    materialized,

    /// The table of the plan has no rows yet, and a read can make them.
    fn is_open(state: PlanState) bool {
        return state == .pending or state == .queued;
    }
};

pub const ChainMethod = enum {
    where,
    where_any,
    having,
    filter,
    reject,
    select,
    rename,
    extend,
    pluck,
    map,
    flat_map,
    sort_by,
    order_by,
    take,
    limit,
    drop,
    offset,
    agg,
    top,
    count_by,
    uniq,
    distinct,
    group_by,
    index_by,
    partition,
    reverse,
    compact,
    chunk,
    zip,
    slice,
    stats,
    join_by,
    inner_join,
    left_join,
    semi_join,
    intersect,
    anti_join,
    except,
    top_per,
    window,
    extract,
    concat,
    union_all,
    @"union",
    enumerate,
    pick,
};

pub const SinkMethod = enum {
    count,
    sum,
    first,
    any,
    none,
    min_by,
    max_by,
};

const SourceSpec = struct {
    helper: helpers.Helper,
    fields_table: TableId,
    symbols_body: bool = false,
    symbols_offset: u64 = 0,
    symbols_context: u32 = 0,
    noted_note: []const u8 = "",
    had_explicit_limit: bool = false,
    is_repo_batchable: bool = false,
    is_grep: bool = false,
    is_sql: bool = false,
};

const ChainStep = struct {
    parent_id: u32, // 1-based PlanId
    method: ChainMethod,
    args: []const Value,
};

const Plan = struct {
    table_id: TableId,
    state: PlanState = .pending,
    out_degree: u32 = 0,
    root_id: u32, // 1-based PlanId of root source
    kind: union(enum) {
        source: SourceSpec,
        chain: ChainStep,
    },
};

const AdaptMode = union(enum) {
    raw_source,
    rows_list,
    pluck: []const u8,
    top_pairs: []const u8,
    agg_rows,
    scalar_count,
    scalar_sum,
    first_row,
    any_bool,
    none_bool,
};

const SinkSpec = struct {
    method: SinkMethod,
    args: []const Value,
};

const CompiledTarget = struct {
    plan_id: u32, // 1-based; 0 for ephemeral sink target
    root_id: u32 = 0, // 1-based PlanId of root source
    target_table: TableId, // .none for ephemeral sink target
    source: SourceSpec,
    args_json: []const u8,
    adapt: AdaptMode,
    post_steps: []const ChainStep,
    sink: ?SinkSpec = null,
    sink_result: Value = NIL,
    batchable: bool = false,
    grep_agg_scan: bool = false,
    grep_limit: ?u32 = null,
    wrap_grep_collection: bool = false,
    wrap_sql_collection: bool = false,
    explicit_limit: bool = false,
    /// Rows that the source skips before the ones it returns.
    offset: i64 = 0,
};

/// The answer of `test_block` for the rows of one grep{} result.
pub const GrepTests = struct {
    /// The files of the rows, by path.
    files: unified_grep.RowFiles,
    /// Null until a script reads `test_block` of a row.
    blocks: ?unified_grep.BlockMap = null,
};

pub const Store = struct {
    const CachedDistinct = struct {
        rows_t: TableId,
        complete: bool,
    };
    const CachedGrep = struct {
        val: Value,
        agg_scan: bool,
    };
    const CachedExec = struct {
        decoded: Value,
        text: []const u8,
    };

    plans: std.ArrayList(Plan) = .empty,
    chain_fns: [std.enums.values(ChainMethod).len]Value = @splat(NIL),
    sink_fns: [std.enums.values(SinkMethod).len]Value = @splat(NIL),
    distinct_key_cache: std.hash_map.String(CachedDistinct) = .empty,
    grep_source_cache: std.hash_map.Auto(u32, CachedGrep) = .empty,
    sql_result_cache: std.hash_map.String(CachedExec) = .empty,
    partial_plans: std.hash_map.Auto(TableId, u32) = .empty,
    /// One entry for each grep{} result with rows; the metatable of its rows has the index.
    grep_tests: std.ArrayList(GrepTests) = .empty,
    /// The `__index` of a row that reads columns from other rows; nil until the first one.
    source_index: Value = NIL,
    failed_roots: std.hash_map.Auto(u32, []const u8) = .empty,
    callbacks: ?Callbacks = null,
    pub fn can_add(self: *const Store) bool {
        return self.plans.items.len < MAX_PLANS;
    }

    pub fn get(self: *Store, plan_id: u32) ?*Plan {
        if (plan_id == 0 or plan_id > self.plans.items.len) return null;
        return &self.plans.items[plan_id - 1];
    }

    pub fn create_source(
        self: *Store,
        ev: *Eval,
        helper: helpers.Helper,
        fields: Value,
        symbols_body: bool,
        symbols_offset: u64,
        symbols_context: u32,
        noted_note: []const u8,
        had_explicit_limit: bool,
    ) LuaFailure!Value {
        assert(self.can_add());
        const snap = try clone_fields_table(ev, fields);
        const batchable = is_repo_batchable_source(ev, helper, snap);
        const t = try value.new_table(&ev.o, ev.arena, 0, .object);
        const plan_id: u32 = @intCast(self.plans.items.len + 1);
        try self.plans.append(ev.arena, .{
            .table_id = t,
            .state = .pending,
            .out_degree = 0,
            .root_id = plan_id,
            .kind = .{ .source = .{
                .helper = helper,
                .fields_table = snap,
                .symbols_body = symbols_body,
                .symbols_offset = symbols_offset,
                .symbols_context = symbols_context,
                .noted_note = noted_note,
                .had_explicit_limit = had_explicit_limit,
                .is_repo_batchable = batchable,
            } },
        });
        ev.o.tables.items(.lazy_plan)[@backingInt(t)] = plan_id;
        ev.lazy_created += 1;
        ev.lazy_pending += 1;
        return value.table_value(t);
    }

    pub fn create_sql_source(
        self: *Store,
        ev: *Eval,
        fields: Value,
        noted_note: []const u8,
    ) LuaFailure!Value {
        assert(self.can_add());
        const snap = try clone_fields_table(ev, fields);
        const t = try value.new_table(&ev.o, ev.arena, 0, .object);
        const plan_id: u32 = @intCast(self.plans.items.len + 1);
        try self.plans.append(ev.arena, .{
            .table_id = t,
            .state = .pending,
            .out_degree = 0,
            .root_id = plan_id,
            .kind = .{ .source = .{
                .helper = .db,
                .fields_table = snap,
                .noted_note = noted_note,
                .is_repo_batchable = false,
                .is_sql = true,
            } },
        });
        ev.o.tables.items(.lazy_plan)[@backingInt(t)] = plan_id;
        ev.lazy_created += 1;
        ev.lazy_pending += 1;
        return value.table_value(t);
    }

    pub fn create_grep_source(
        self: *Store,
        ev: *Eval,
        fields: Value,
    ) LuaFailure!Value {
        assert(self.can_add());
        const snap = try clone_fields_table(ev, fields);
        const t = try value.new_table(&ev.o, ev.arena, 0, .object);
        const plan_id: u32 = @intCast(self.plans.items.len + 1);
        try self.plans.append(ev.arena, .{
            .table_id = t,
            .state = .pending,
            .out_degree = 0,
            .root_id = plan_id,
            .kind = .{ .source = .{
                .helper = .files,
                .fields_table = snap,
                .is_repo_batchable = false,
                .is_grep = true,
            } },
        });
        ev.o.tables.items(.lazy_plan)[@backingInt(t)] = plan_id;
        ev.lazy_created += 1;
        ev.lazy_pending += 1;
        return value.table_value(t);
    }

    pub fn lookup_lazy_method(self: *Store, ev: *Eval, tbl: TableId, name: []const u8) LuaFailure!Value {
        var plan_id = ev.o.tables.items(.lazy_plan)[@backingInt(tbl)];
        if (plan_id == 0) {
            plan_id = self.partial_plans.get(tbl) orelse return NIL;
        } else {
            const plan = self.get(plan_id) orelse return NIL;
            if (!plan.state.is_open()) return NIL;
        }
        if (std.meta.stringToEnum(ChainMethod, name)) |cm| {
            if (!self.can_add()) return NIL;
            const idx = @backingInt(cm);
            if (self.chain_fns[idx].kind == .nil) {
                const f = try lib.builtin(ev, @tagName(cm), lua_lazy_chain);
                const vals = try ev.arena.alloc(Value, 1);
                vals[0] = value.int_value(@intCast(idx));
                const ni = ev.o.native_index(@backingInt(f.u.func));
                ev.o.natives.items(.vals)[ni] = vals;
                ev.o.natives.items(.state)[ni] = self;
                self.chain_fns[idx] = f;
            }
            return self.chain_fns[idx];
        }
        if (std.meta.stringToEnum(SinkMethod, name)) |sm| {
            const idx = @backingInt(sm);
            if (self.sink_fns[idx].kind == .nil) {
                const f = try lib.builtin(ev, @tagName(sm), lua_lazy_sink);
                const vals = try ev.arena.alloc(Value, 1);
                vals[0] = value.int_value(@intCast(idx));
                const ni = ev.o.native_index(@backingInt(f.u.func));
                ev.o.natives.items(.vals)[ni] = vals;
                ev.o.natives.items(.state)[ni] = self;
                self.sink_fns[idx] = f;
            }
            return self.sink_fns[idx];
        }
        return NIL;
    }

    fn is_batchable_agg_leaf(self: *Store, cand: *const Plan) bool {
        if (cand.state != .pending or cand.out_degree != 0) return false;
        const is_agg = switch (cand.kind) {
            .chain => |ch| switch (ch.method) {
                .agg, .top, .count_by => true,
                .take, .limit => blk: {
                    const parent = self.get(ch.parent_id) orelse break :blk false;
                    break :blk switch (parent.kind) {
                        .chain => |pch| pch.method == .agg or pch.method == .top or pch.method == .count_by,
                        .source => false,
                    };
                },
                else => false,
            },
            .source => false,
        };
        if (!is_agg) return false;
        const root = self.get(cand.root_id) orelse return false;
        return switch (root.kind) {
            .source => |s| s.is_repo_batchable,
            .chain => false,
        };
    }

    pub fn force_table(self: *Store, ev: *Eval, target: TableId) LuaFailure!void {
        const plan_id = ev.o.tables.items(.lazy_plan)[@backingInt(target)];
        if (plan_id == 0) return;
        const p = self.get(plan_id) orelse return;
        if (p.state == .materialized) return;

        // Materialize target + any pending repo-batchable terminal agg leaves in one shared scan!
        var ids: std.ArrayList(u32) = .empty;
        try ids.append(ev.arena, plan_id);
        for (self.plans.items, 1..) |*cand, idx| {
            const cid: u32 = @intCast(idx);
            if (cid == plan_id) continue;
            if (self.is_batchable_agg_leaf(cand)) {
                try ids.append(ev.arena, cid);
            }
        }
        _ = try self.materialize_plan_ids(ev, ids.items, null);
    }

    pub fn force_values(self: *Store, ev: *Eval, vals: []const Value) LuaFailure!void {
        if (ev.lazy_pending == 0) return;
        var ids: std.ArrayList(u32) = .empty;
        var seen: std.hash_map.Auto(TableId, void) = .empty;
        for (vals) |v| {
            try collect_lazy_ids(ev, v, 0, &seen, &ids);
        }
        if (ids.items.len == 0) return;
        _ = try self.materialize_plan_ids(ev, ids.items, null);
    }

    pub fn force_all(self: *Store, ev: *Eval) LuaFailure!void {
        if (ev.lazy_pending == 0) return;
        var ids: std.ArrayList(u32) = .empty;
        for (self.plans.items, 1..) |*cand, idx| {
            if (cand.state == .pending) try ids.append(ev.arena, @intCast(idx));
        }
        if (ids.items.len == 0) return;
        _ = try self.materialize_plan_ids(ev, ids.items, null);
    }

    fn append_plan_with_join_deps(
        self: *Store,
        ev: *Eval,
        pid: u32,
        depth: u32,
        added: *std.hash_map.Auto(u32, void),
        out: *std.ArrayList(u32),
    ) LuaFailure!void {
        if (depth >= WALK_DEPTH_MAX or added.contains(pid)) return;
        const p = self.get(pid) orelse return;
        if (p.state == .running) return eval.throw(
            ev,
            "a function of this collection reads the rows that it makes (they are not ready): " ++
                "keep its values in another table",
        );
        if (p.state == .materialized) return;
        try added.put(ev.arena, pid, {});

        // Collect pending lazy RHS plans of joins and set combinators BEFORE this LHS plan
        // so they execute in the same shared batch and are materialized before `run_post_step`.
        var cur_id = pid;
        var steps_walked: u32 = 0;
        while (steps_walked < MAX_CHAIN_DEPTH) : (steps_walked += 1) {
            const cur = self.get(cur_id) orelse break;
            switch (cur.kind) {
                .source => break,
                .chain => |ch| {
                    const has_rhs_table = ch.args.len >= 1 and ch.args[0].kind == .table;
                    const collect_rhs = switch (ch.method) {
                        .left_join, .join_by, .inner_join, .concat, .union_all, .@"union" => has_rhs_table,
                        .semi_join, .intersect, .anti_join, .except => has_rhs_table and !self.is_pushable_distinct_rhs(ev, ch.args[0].u.t),
                        else => false,
                    };
                    if (collect_rhs) {
                        const rhs_pid = ev.o.tables.items(.lazy_plan)[@backingInt(ch.args[0].u.t)];
                        if (rhs_pid != 0) {
                            try self.append_plan_with_join_deps(ev, rhs_pid, depth + 1, added, out);
                        }
                    }
                    cur_id = ch.parent_id;
                },
            }
        }
        try out.append(ev.arena, pid);
    }

    fn is_pushable_distinct_rhs(self: *Store, ev: *const Eval, rhs_tbl: TableId) bool {
        const rhs_pid = ev.o.tables.items(.lazy_plan)[@backingInt(rhs_tbl)];
        const rhs_plan = self.get(rhs_pid) orelse return false;
        if (!rhs_plan.state.is_open()) return false;
        var cur_id = rhs_pid;
        var hops: u32 = 0;
        while (hops < MAX_CHAIN_DEPTH) : (hops += 1) {
            const p = self.get(cur_id) orelse return false;
            switch (p.kind) {
                .source => |s| return !s.is_grep and !s.is_sql and (s.helper == .files or s.helper == .symbols) and !s.had_explicit_limit,
                .chain => |c| {
                    switch (c.method) {
                        .where, .where_any, .having, .filter, .reject, .select, .sort_by, .order_by, .pluck => {},
                        else => return false,
                    }
                    cur_id = c.parent_id;
                },
            }
        }
        return false;
    }

    fn materialize_plan_ids(
        self: *Store,
        ev: *Eval,
        plan_ids: []const u32,
        ephemeral_sink: ?struct {
            parent_id: u32,
            method: SinkMethod,
            args: []const Value,
        },
    ) LuaFailure!Value {
        const cbs = self.callbacks orelse return NIL;

        var expanded: std.ArrayList(u32) = .empty;
        var added: std.hash_map.Auto(u32, void) = .empty;
        for (plan_ids) |pid| {
            try self.append_plan_with_join_deps(ev, pid, 0, &added, &expanded);
        }

        var targets: std.ArrayList(CompiledTarget) = .empty;
        var queued: std.ArrayList(u32) = .empty;
        try queued.ensureTotalCapacity(ev.arena, expanded.items.len);
        // After an error, a plan of this call that did not run waits for the next read or effect
        // again. A plan that an outer call queued stays in the work list of that call.
        errdefer for (queued.items) |pid| {
            const plan = &self.plans.items[pid - 1];
            if (plan.state == .queued) plan.state = .pending;
        };
        for (expanded.items) |pid| {
            const plan = &self.plans.items[pid - 1];
            if (plan.state == .pending) queued.appendAssumeCapacity(pid);
            plan.state = .queued;
        }
        for (expanded.items) |pid| {
            // A plan compiled before it can have read this one.
            if (self.plans.items[pid - 1].state != .queued) continue;
            self.plans.items[pid - 1].state = .running;
            errdefer self.plans.items[pid - 1].state = .pending;
            const ct = try self.compile_plan(ev, pid, null);
            self.plans.items[pid - 1].state = .queued;
            try targets.append(ev.arena, ct);
        }
        var sink_idx: ?usize = null;
        if (ephemeral_sink) |es| {
            sink_idx = targets.items.len;
            const ct = try self.compile_plan(ev, es.parent_id, .{
                .method = es.method,
                .args = es.args,
            });
            try targets.append(ev.arena, ct);
        }
        if (targets.items.len == 0) return NIL;

        // Partition into repo_query-batchable targets vs individual targets.
        var batch_indices: std.ArrayList(usize) = .empty;
        var single_indices: std.ArrayList(usize) = .empty;
        for (targets.items, 0..) |*t, idx| {
            if (!self.is_due(t)) continue;
            if (t.batchable) {
                try batch_indices.append(ev.arena, idx);
            } else {
                try single_indices.append(ev.arena, idx);
            }
        }

        // Execute repo_query batchable targets in shared-scan chunks of <= MAX_BATCH_SIZE.
        if (batch_indices.items.len >= 2) {
            var pos: usize = 0;
            while (pos < batch_indices.items.len) {
                const end = @min(pos + MAX_BATCH_SIZE, batch_indices.items.len);
                const chunk = batch_indices.items[pos..end];
                if (chunk.len >= 2) {
                    try self.exec_batch_chunk(ev, cbs, targets.items, chunk);
                } else {
                    try self.exec_single_target(ev, cbs, &targets.items[chunk[0]]);
                }
                pos = end;
            }
        } else if (batch_indices.items.len == 1) {
            try self.exec_single_target(ev, cbs, &targets.items[batch_indices.items[0]]);
        }

        // If multiple targets share a grep root_id (e.g. `local g = grep{}; g:where{}; g:agg{}`),
        // promote the shared grep scan to full (`grep_agg_scan = true`) so the first execution
        // populates `grep_source_cache` with complete rows for every branch.
        if (single_indices.items.len >= 2) {
            var root_counts: std.hash_map.Auto(u32, u32) = .empty;
            var root_needs_agg: std.hash_map.Auto(u32, bool) = .empty;
            for (single_indices.items) |idx| {
                const t = &targets.items[idx];
                if (!t.source.is_grep or t.root_id == 0) continue;
                const gop = try root_counts.getOrPut(ev.arena, t.root_id);
                gop.value_ptr.* = if (gop.found_existing) gop.value_ptr.* + 1 else 1;
                if (t.grep_agg_scan) try root_needs_agg.put(ev.arena, t.root_id, true);
            }
            for (single_indices.items) |idx| {
                const t = &targets.items[idx];
                if (!t.source.is_grep or t.root_id == 0) continue;
                const cnt = root_counts.get(t.root_id) orelse 0;
                if (cnt >= 2 or (root_needs_agg.get(t.root_id) orelse false)) {
                    t.grep_agg_scan = true;
                    t.grep_limit = null;
                }
            }
        }

        // Schedule unfiltered `symbols{into=...}` targets before name-filtered ones so the
        // first execution populates the script-scoped `IntoCache` superset for all branches.
        if (single_indices.items.len >= 2) {
            var ordered: std.ArrayList(usize) = .empty;
            try ordered.ensureTotalCapacity(ev.arena, single_indices.items.len);
            for (single_indices.items) |idx| {
                const t = &targets.items[idx];
                const is_into = t.source.helper == .symbols and
                    value.raw_get_str(&ev.o, t.source.fields_table, "into").kind != .nil;
                if (is_into and std.mem.find(u8, t.args_json, "\"name\":") == null) {
                    ordered.appendAssumeCapacity(idx);
                }
            }
            if (ordered.items.len > 0 and ordered.items.len < single_indices.items.len) {
                for (single_indices.items) |idx| {
                    const t = &targets.items[idx];
                    const is_into = t.source.helper == .symbols and
                        value.raw_get_str(&ev.o, t.source.fields_table, "into").kind != .nil;
                    if (!(is_into and std.mem.find(u8, t.args_json, "\"name\":") == null)) {
                        ordered.appendAssumeCapacity(idx);
                    }
                }
                single_indices = ordered;
            }
        }
        for (single_indices.items) |idx| {
            try self.exec_single_target(ev, cbs, &targets.items[idx]);
        }

        if (sink_idx) |si| return targets.items[si].sink_result;
        return NIL;
    }
    /// Push down a distinct-key projection (`group=key, agg={_n="count"}`) on a pending
    /// lazy repo_query plan for `:semi_join`/`:anti_join` right-hand sides without mutating
    /// `target`, avoiding silent 4096-row truncation on large call/ref tables.
    pub fn materialize_distinct_keys(
        self: *Store,
        ev: *Eval,
        target: TableId,
        key: []const u8,
    ) LuaFailure!?TableId {
        return self.materialize_distinct_keys_inner(ev, target, key, null);
    }

    fn materialize_distinct_keys_inner(
        self: *Store,
        ev: *Eval,
        target: TableId,
        key: []const u8,
        complete_out: ?*bool,
    ) LuaFailure!?TableId {
        if (key.len == 0 or std.mem.findScalar(u8, key, '.') != null) return null;
        const plan_id = ev.o.tables.items(.lazy_plan)[@backingInt(target)];
        if (plan_id == 0) return null;
        const plan = self.get(plan_id) orelse return null;
        if (!plan.state.is_open()) return null;
        const cbs = self.callbacks orelse return null;

        var steps_rev: std.ArrayList(ChainStep) = .empty;
        var cur_id = plan_id;
        var hops: u32 = 0;
        const source_spec: SourceSpec = while (true) {
            if (hops >= MAX_CHAIN_DEPTH) return null;
            hops += 1;
            const p = self.get(cur_id) orelse return null;
            switch (p.kind) {
                .source => |s| break s,
                .chain => |c| {
                    try steps_rev.append(ev.arena, c);
                    cur_id = c.parent_id;
                },
            }
        };
        if (source_spec.is_grep or source_spec.is_sql) return null;
        if (source_spec.helper != .files and source_spec.helper != .symbols) return null;
        if (source_spec.had_explicit_limit) return null;

        const steps = try ev.arena.alloc(ChainStep, steps_rev.items.len);
        for (steps_rev.items, 0..) |st, idx| {
            steps[steps.len - 1 - idx] = st;
        }
        const fields = try clone_fields_table(ev, value.table_value(source_spec.fields_table));
        if (value.raw_get_str(&ev.o, fields, "limit").kind != .nil or
            value.raw_get_str(&ev.o, fields, "offset").kind != .nil or
            value.raw_get_str(&ev.o, fields, "group").kind != .nil or
            value.raw_get_str(&ev.o, fields, "agg").kind != .nil)
        {
            return null;
        }
        for (steps) |step| {
            const pushed_ok = switch (step.method) {
                .where, .filter, .having => step.args.len >= 1 and
                    try try_push_where_rich(self, ev, fields, step.args[0], true, false, false),
                .reject => step.args.len >= 1 and
                    try try_push_where_table(ev, fields, step.args[0], true, false),
                .where_any => step.args.len >= 1 and
                    try try_push_where_any(ev, fields, step.args[0]),
                .select, .sort_by, .order_by, .pluck => true,
                else => false,
            };
            if (!pushed_ok) return null;
        }
        try value.raw_set_str(&ev.o, ev.arena, fields, "select", NIL);
        try value.raw_set_str(&ev.o, ev.arena, fields, "order", NIL);
        try value.raw_set_str(&ev.o, ev.arena, fields, "group", try value.str_copy(&ev.o, ev.arena, key));
        const agg_t = try value.new_table(&ev.o, ev.arena, 1, .object);
        try value.raw_set_str(&ev.o, ev.arena, agg_t, "_n", try value.str_copy(&ev.o, ev.arena, "count"));
        try value.raw_set_str(&ev.o, ev.arena, fields, "agg", value.table_value(agg_t));
        try value.raw_set_str(&ev.o, ev.arena, fields, "_rows_limit", value.int_value(LUA_AGG_ROWS_MAX));
        if (source_spec.helper == .symbols) {
            const from_v = value.raw_get_str(&ev.o, fields, "from");
            if (from_v.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, from_v), "symbols")) {
                try helpers.normalize_defs_where_kind(ev, fields);
            }
        }
        const encoded = try encode_query(ev, fields);
        if (self.distinct_key_cache.get(encoded)) |hit| {
            if (complete_out) |co| co.* = hit.complete;
            return hit.rows_t;
        }
        const res = try cbs.exec(ev, source_spec.helper, encoded);
        if (res.failed or res.details_json.len == 0) return null;
        const prev_mib = ev.json_text_max_mib;
        ev.json_text_max_mib = @max(prev_mib, unified_grep.DETAILS_MAX_MIB);
        defer ev.json_text_max_mib = prev_mib;
        const decoded = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, res.details_json));
        if (decoded.kind != .table) return null;
        const p_v = value.raw_get_str(&ev.o, decoded.u.t, "partial");
        const m_v = value.raw_get_str(&ev.o, decoded.u.t, "more");
        const is_complete = !(p_v.kind == .bool and p_v.u.b) and !(m_v.kind == .bool and m_v.u.b);
        if (complete_out) |co| co.* = is_complete;
        if (cbs.note_partial) |np| {
            try np(ev, decoded.u.t, fields, source_spec.helper, true, false);
        }
        const rows_v = value.raw_get_str(&ev.o, decoded.u.t, "rows");
        if (rows_v.kind != .table) return null;
        try self.distinct_key_cache.put(ev.arena, encoded, .{
            .rows_t = rows_v.u.t,
            .complete = is_complete,
        });
        return rows_v.u.t;
    }

    /// Push down `:semi_join(rhs, lk, rk?)` / `:anti_join(rhs, lk, rk?)` on a lazy
    /// `repo_query` LHS into `where.{ [lk] = { one_of|not_in = keys } }` before `:agg`/`:count`.
    fn try_push_semi_anti_join(
        self: *Store,
        ev: *Eval,
        fields: TableId,
        args: []const Value,
        is_anti: bool,
    ) LuaFailure!bool {
        if (args.len < 2) return false;
        const rhs_v = args[0];
        if (rhs_v.kind != .table) return false;
        if (value.is_soft_error(&ev.o, rhs_v)) return false;
        var lk_v = args[1];
        var rk_v: Value = if (args.len >= 3) args[2] else NIL;
        // Support Drizzle/Kysely named options `{on="col"}` or `{on={lk="rk"}}` or `{lk="rk"}`.
        if (lk_v.kind == .table) {
            const on_v = value.raw_get_str(&ev.o, lk_v.u.t, "on");
            const key_src = if (on_v.kind != .nil) on_v else lk_v;
            if (key_src.kind == .string) {
                lk_v = key_src;
                rk_v = key_src;
            } else if (key_src.kind == .table and value.raw_len(&ev.o, key_src.u.t) == 0) {
                const first_e = value.table_next(&ev.o, key_src.u.t, NIL) orelse return false;
                if (first_e.k.kind != .string or first_e.v.kind != .string) return false;
                // Only push single-key join maps here; multi-key maps fall back to Lua hash join.
                const second_e = value.table_next(&ev.o, key_src.u.t, first_e.k) orelse
                    return false;
                if (second_e.k.kind != .nil) return false;
                lk_v = first_e.k;
                rk_v = first_e.v;
            } else return false;
        }
        if (lk_v.kind != .string) return false;
        const lk = value.as_str(&ev.o, lk_v);
        if (lk.len == 0 or std.mem.findScalar(u8, lk, '.') != null) return false;

        const has_explicit_rk = rk_v.kind != .nil;
        const rk: []const u8 = if (has_explicit_rk) blk: {
            if (rk_v.kind != .string) return false;
            const s = value.as_str(&ev.o, rk_v);
            if (s.len == 0 or std.mem.findScalar(u8, s, '.') != null) return false;
            break :blk s;
        } else lk;

        // Collect distinct string keys from RHS (bounded).
        var seen: std.hash_map.String(void) = .empty;
        var keys: std.ArrayList(Value) = .empty;

        if (eval.is_lazy_table(ev, rhs_v.u.t)) {
            // Rows of a scan that left files out are the same rows for a join in Lua, and the scan
            // has its own note, so a partial key list is pushed down too.
            const rows_t = try self.materialize_distinct_keys_inner(ev, rhs_v.u.t, rk, null) orelse
                return false;
            const n = value.raw_len(&ev.o, rows_t);
            if (n > @as(i64, @intCast(SEMI_JOIN_PUSHDOWN_KEYS_MAX))) return false;
            var ri: i64 = 1;
            while (ri <= n) : (ri += 1) {
                const row = value.raw_get(&ev.o, rows_t, value.int_value(ri));
                if (row.kind != .table) return false;
                const kv = value.raw_get_str(&ev.o, row.u.t, rk);
                if (kv.kind == .nil) continue;
                if (kv.kind != .string) return false;
                const ks = value.as_str(&ev.o, kv);
                if (!seen.contains(ks)) {
                    if (keys.items.len >= SEMI_JOIN_PUSHDOWN_KEYS_MAX) return false;
                    try seen.put(ev.arena, ks, {});
                    try keys.append(ev.arena, kv);
                }
            }
        } else {
            const rows_v = value.raw_get_str(&ev.o, rhs_v.u.t, "rows");
            const list_t = if (rows_v.kind == .table) rows_v.u.t else rhs_v.u.t;
            const n = value.raw_len(&ev.o, list_t);
            if (n > @as(i64, @intCast(SEMI_JOIN_PUSHDOWN_KEYS_MAX))) return false;
            var ri: i64 = 1;
            while (ri <= n) : (ri += 1) {
                const item = value.raw_get(&ev.o, list_t, value.int_value(ri));
                const kv = if (item.kind == .table)
                    value.raw_get_str(&ev.o, item.u.t, rk)
                else if (!has_explicit_rk)
                    item
                else
                    return false;
                if (kv.kind == .nil) continue;
                if (kv.kind != .string) return false;
                const ks = value.as_str(&ev.o, kv);
                if (!seen.contains(ks)) {
                    if (keys.items.len >= SEMI_JOIN_PUSHDOWN_KEYS_MAX) return false;
                    try seen.put(ev.arena, ks, {});
                    try keys.append(ev.arena, kv);
                }
            }
        }

        const existing_v = value.raw_get_str(&ev.o, fields, "where");
        const where_t: TableId = if (existing_v.kind == .table)
            existing_v.u.t
        else if (existing_v.kind == .nil) blk: {
            const nt = try value.new_table(&ev.o, ev.arena, 0, .object);
            try value.raw_set_str(&ev.o, ev.arena, fields, "where", value.table_value(nt));
            break :blk nt;
        } else return false;

        const op_name: []const u8 = if (is_anti) "not_in" else "one_of";
        const arr_t = try value.new_table(&ev.o, ev.arena, @intCast(keys.items.len), .array);
        for (keys.items, 1..) |kv, idx| {
            try value.raw_set(&ev.o, ev.arena, arr_t, value.int_value(@intCast(idx)), kv);
        }
        const op_tbl = try value.new_table(&ev.o, ev.arena, 1, .object);
        try value.raw_set_str(&ev.o, ev.arena, op_tbl, op_name, value.table_value(arr_t));

        const cur = value.raw_get(&ev.o, where_t, lk_v);
        if (cur.kind == .nil) {
            try value.raw_set(&ev.o, ev.arena, where_t, lk_v, value.table_value(op_tbl));
            return true;
        }
        if (cur.kind == .table and value.raw_get_str(&ev.o, cur.u.t, op_name).kind == .nil) {
            try value.raw_set_str(&ev.o, ev.arena, cur.u.t, op_name, value.table_value(arr_t));
            return true;
        }
        return false;
    }

    fn clone_decoded_result(ev: *Eval, src: Value) LuaFailure!Value {
        if (src.kind != .table) return src;
        const out = try value.new_table(&ev.o, ev.arena, 0, .object);
        var k = NIL;
        for (0..64) |_| {
            const e = value.table_next(&ev.o, src.u.t, k) orelse break;
            if (e.k.kind == .nil) break;
            k = e.k;
            if (e.k.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, e.k), "rows") and e.v.kind == .table) {
                const n = value.raw_len(&ev.o, e.v.u.t);
                const rows_copy = try value.new_table(&ev.o, ev.arena, @intCast(@max(n, 0)), .array);
                var ri: i64 = 1;
                while (ri <= n) : (ri += 1) {
                    const row = value.raw_get(&ev.o, e.v.u.t, value.int_value(ri));
                    try value.raw_set(&ev.o, ev.arena, rows_copy, value.int_value(ri), row);
                }
                try value.raw_set(&ev.o, ev.arena, out, e.k, value.table_value(rows_copy));
            } else {
                try value.raw_set(&ev.o, ev.arena, out, e.k, e.v);
            }
        }
        const si = @backingInt(src.u.t);
        const oi = @backingInt(out);
        ev.o.tables.items(.meta)[oi] = ev.o.tables.items(.meta)[si];
        ev.o.tables.items(.result)[oi] = ev.o.tables.items(.result)[si];
        ev.o.tables.items(.text_key)[oi] = ev.o.tables.items(.text_key)[si];
        return value.table_value(out);
    }

    fn exec_batch_chunk(
        self: *Store,
        ev: *Eval,
        cbs: Callbacks,
        all_targets: []CompiledTarget,
        chunk: []const usize,
    ) LuaFailure!void {
        // Deduplicate identical compiled repo_query payloads within the same batch chunk.
        var unique_targets: std.ArrayList(usize) = .empty;
        var seen_json: std.hash_map.String(usize) = .empty;
        const slot_of = try ev.arena.alloc(usize, chunk.len);
        const slot_uses = try ev.arena.alloc(usize, chunk.len);
        @memset(slot_uses, 0);
        for (chunk, 0..) |tidx, ci| {
            const aj = all_targets[tidx].args_json;
            if (seen_json.get(aj)) |u_idx| {
                slot_of[ci] = u_idx;
                slot_uses[u_idx] += 1;
            } else {
                const u_idx = unique_targets.items.len;
                try seen_json.put(ev.arena, aj, u_idx);
                try unique_targets.append(ev.arena, tidx);
                slot_of[ci] = u_idx;
                slot_uses[u_idx] = 1;
            }
        }

        if (unique_targets.items.len == 1) {
            const u_tidx = unique_targets.items[0];
            const res = try cbs.exec(ev, all_targets[u_tidx].source.helper, all_targets[u_tidx].args_json);
            if (res.failed) {
                if (ev.protected == 0) {
                    if (cbs.on_soft_error) |on_se| {
                        const u_t = &all_targets[u_tidx];
                        if (try on_se(
                            ev,
                            u_t.root_id,
                            @tagName(u_t.source.helper),
                            u_t.args_json,
                            res.text,
                        )) {
                            for (chunk) |tidx| {
                                const ct = &all_targets[tidx];
                                if (ct.root_id != 0) {
                                    try self.failed_roots.put(ev.arena, ct.root_id, res.text);
                                }
                                try self.fail_target_soft(ev, ct, res.text);
                            }
                            return;
                        }
                    }
                }
                for (chunk) |tidx| {
                    self.mark_done(ev, all_targets[tidx].plan_id, all_targets[tidx].target_table);
                }
                return eval.throw(ev, res.text);
            }
            const decoded = if (res.details_json.len > 0) blk: {
                const prev_mib = ev.json_text_max_mib;
                ev.json_text_max_mib = @max(prev_mib, unified_grep.DETAILS_MAX_MIB);
                defer ev.json_text_max_mib = prev_mib;
                break :blk try json.decode(ev, try value.str_copy(&ev.o, ev.arena, res.details_json));
            } else value.table_value(try value.new_table(&ev.o, ev.arena, 0, .object));
            for (chunk, 0..) |tidx, ci| {
                const sub_val = if (ci + 1 < chunk.len) try clone_decoded_result(ev, decoded) else decoded;
                try self.finish_target(ev, cbs, &all_targets[tidx], sub_val, res.text);
            }
            return;
        }

        var json_buf: std.Io.Writer.Allocating = .init(ev.arena);
        const w = &json_buf.writer;
        w.writeAll("{\"queries\":[") catch return error.OutOfMemory;
        for (unique_targets.items, 0..) |tidx, i| {
            if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
            w.writeAll(all_targets[tidx].args_json) catch return error.OutOfMemory;
        }
        w.writeAll("]}") catch return error.OutOfMemory;

        const batch_res = try cbs.exec(ev, .files, json_buf.written());
        if (batch_res.failed) {
            // Fall back to individual execution so the exact failing query reports its own error.
            for (chunk) |tidx| {
                try self.exec_single_target(ev, cbs, &all_targets[tidx]);
            }
            return;
        }
        const prev_mib = ev.json_text_max_mib;
        ev.json_text_max_mib = @max(prev_mib, unified_grep.DETAILS_MAX_MIB);
        defer ev.json_text_max_mib = prev_mib;
        const decoded = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, batch_res.details_json));
        const q_arr = if (decoded.kind == .table)
            value.raw_get_str(&ev.o, decoded.u.t, "queries")
        else
            NIL;
        if (q_arr.kind != .table or value.raw_len(&ev.o, q_arr.u.t) != @as(i64, @intCast(unique_targets.items.len))) {
            for (chunk) |tidx| {
                try self.exec_single_target(ev, cbs, &all_targets[tidx]);
            }
            return;
        }
        const texts = try split_batch_texts(ev.arena, batch_res.text, unique_targets.items.len);
        const used_so_far = try ev.arena.alloc(usize, unique_targets.items.len);
        @memset(used_so_far, 0);
        for (chunk, 0..) |tidx, ci| {
            const u_idx = slot_of[ci];
            used_so_far[u_idx] += 1;
            const raw_val = value.raw_get(&ev.o, q_arr.u.t, value.int_value(@intCast(u_idx + 1)));
            const sub_val = if (used_so_far[u_idx] < slot_uses[u_idx])
                try clone_decoded_result(ev, raw_val)
            else
                raw_val;
            try self.finish_target(ev, cbs, &all_targets[tidx], sub_val, texts[u_idx]);
        }
    }

    fn exec_single_target(
        self: *Store,
        ev: *Eval,
        cbs: Callbacks,
        target: *CompiledTarget,
    ) LuaFailure!void {
        if (!self.is_due(target)) return;
        if (target.root_id != 0) {
            if (self.failed_roots.get(target.root_id)) |cached_err| {
                try self.fail_target_soft(ev, target, cached_err);
                return;
            }
        }
        if (target.source.is_grep) {
            const grep_fn = cbs.exec_grep orelse return eval.throw(ev, "grep: executor unavailable");
            if (target.root_id != 0 and target.grep_limit == null) {
                if (self.grep_source_cache.get(target.root_id)) |cached| {
                    if (cached.agg_scan or !target.grep_agg_scan) {
                        const copy = try clone_decoded_result(ev, cached.val);
                        try self.finish_grep_target(ev, target, copy);
                        return;
                    }
                }
            }
            const grep_val = grep_fn(
                ev,
                target.source.fields_table,
                target.grep_agg_scan,
                target.grep_limit,
            ) catch |err| {
                if (err == error.LuaError and !ev.unsupported and ev.protected == 0 and
                    ev.err.kind == .string)
                {
                    if (cbs.on_soft_error) |on_se| {
                        const saved_err = ev.err;
                        const msg = value.as_str(&ev.o, saved_err);
                        ev.err = NIL;
                        const grep_arg: []const u8 = blk: {
                            const pv = value.raw_get_str(
                                &ev.o,
                                target.source.fields_table,
                                "path",
                            );
                            if (pv.kind == .string) break :blk value.as_str(&ev.o, pv);
                            const patv = value.raw_get_str(
                                &ev.o,
                                target.source.fields_table,
                                "pattern",
                            );
                            if (patv.kind == .string) break :blk value.as_str(&ev.o, patv);
                            break :blk "";
                        };
                        if (try on_se(ev, target.root_id, "grep", grep_arg, msg)) {
                            if (target.root_id != 0) {
                                try self.failed_roots.put(ev.arena, target.root_id, msg);
                            }
                            try self.fail_target_soft(ev, target, msg);
                            return;
                        }
                        ev.err = saved_err;
                    }
                }
                self.mark_done(ev, target.plan_id, target.target_table);
                return err;
            };
            if (target.root_id != 0 and target.grep_limit == null) {
                const keep = try clone_decoded_result(ev, grep_val);
                try self.grep_source_cache.put(ev.arena, target.root_id, .{
                    .val = keep,
                    .agg_scan = target.grep_agg_scan,
                });
            }
            try self.finish_grep_target(ev, target, grep_val);
            return;
        }
        const is_db = target.source.is_sql or target.source.helper == .db;
        if (is_db and target.args_json.len > 0) {
            if (self.sql_result_cache.get(target.args_json)) |cached| {
                const copy = try clone_decoded_result(ev, cached.decoded);
                try self.finish_target(ev, cbs, target, copy, cached.text);
                return;
            }
        }
        const res = try cbs.exec(ev, target.source.helper, target.args_json);
        if (res.failed) {
            if (ev.protected == 0) {
                if (cbs.on_soft_error) |on_se| {
                    if (try on_se(
                        ev,
                        target.root_id,
                        @tagName(target.source.helper),
                        target.args_json,
                        res.text,
                    )) {
                        if (target.root_id != 0) {
                            try self.failed_roots.put(ev.arena, target.root_id, res.text);
                        }
                        try self.fail_target_soft(ev, target, res.text);
                        return;
                    }
                }
            }
            self.mark_done(ev, target.plan_id, target.target_table);
            return eval.throw(ev, res.text);
        }
        const decoded = if (res.details_json.len > 0) blk: {
            const prev_mib = ev.json_text_max_mib;
            ev.json_text_max_mib = @max(prev_mib, unified_grep.DETAILS_MAX_MIB);
            defer ev.json_text_max_mib = prev_mib;
            break :blk try json.decode(ev, try value.str_copy(&ev.o, ev.arena, res.details_json));
        } else value.table_value(try value.new_table(&ev.o, ev.arena, 0, .object));
        if (is_db and target.args_json.len > 0) {
            const keep = try clone_decoded_result(ev, decoded);
            try self.sql_result_cache.put(ev.arena, target.args_json, .{
                .decoded = keep,
                .text = res.text,
            });
        }
        try self.finish_target(ev, cbs, target, decoded, res.text);
    }
    /// False for a target whose table got its rows since it was compiled: a function or a join of
    /// another target of the same list read it first.
    fn is_due(self: *Store, target: *const CompiledTarget) bool {
        const plan = self.get(target.plan_id) orelse return true;
        return plan.state == .queued;
    }

    fn set_state(self: *Store, target: *const CompiledTarget, state: PlanState) void {
        if (self.get(target.plan_id)) |plan| plan.state = state;
    }

    fn fail_target_soft(
        self: *Store,
        ev: *Eval,
        target: *CompiledTarget,
        err_msg: []const u8,
    ) LuaFailure!void {
        if (!self.is_due(target)) return;
        if (target.target_table == .none) {
            target.sink_result = if (target.sink) |s| switch (s.method) {
                .count, .sum => value.int_value(0),
                .any, .none => value.FALSE,
                .first, .min_by, .max_by => NIL,
            } else switch (target.adapt) {
                .scalar_count, .scalar_sum => value.int_value(0),
                .any_bool, .none_bool => value.FALSE,
                .first_row => NIL,
                else => try data_helpers.make_soft_error_table(ev, err_msg),
            };
            return;
        }
        _ = try data_helpers.populate_soft_error_table(ev, target.target_table, err_msg);
        if (ev.lazy_pending > 0) ev.lazy_pending -= 1;
        if (self.get(target.plan_id)) |p| p.state = .materialized;
    }

    /// Whether the script asked for all rows of the source, or for a value over all of them. The
    /// limits that the script set itself, and the db rows, tell of their own cut.
    fn needs_all_rows(target: *const CompiledTarget) bool {
        if (target.source.had_explicit_limit) return false;
        if (target.source.is_sql or target.source.helper == .db) return false;
        return switch (target.adapt) {
            // A pushed count sets its own limit of one row.
            .scalar_count, .scalar_sum => true,
            .agg_rows, .pluck => !target.explicit_limit,
            .raw_source, .rows_list, .top_pairs, .first_row, .any_bool, .none_bool => false,
        };
    }

    /// A result with `more` and no row left out comes from a scan that stopped at its own row
    /// limit: its counts are too low. It is marked partial, so that the scan note tells of it.
    fn mark_cut_scan(ev: *Eval, target: *const CompiledTarget, result: TableId) LuaFailure!void {
        if (!value.truthy(value.raw_get_str(&ev.o, result, "more"))) return;
        if (value.truthy(value.raw_get_str(&ev.o, result, "partial"))) return;
        const count = value.raw_get_str(&ev.o, result, "count");
        const total = value.raw_get_str(&ev.o, result, "total");
        if (count.kind != .int or total.kind != .int) return;
        if (total.u.i -| target.offset > count.u.i) return;
        try value.raw_set_str(&ev.o, ev.arena, result, "partial", value.bool_value(true));
        const reason = try value.str_copy(&ev.o, ev.arena, "row limit of the scan");
        try value.raw_set_str(&ev.o, ev.arena, result, "partial_reason", reason);
    }

    /// Refuses a Lua function over rows that the row limit cut: its result would look complete.
    fn refuse_cut_input(
        ev: *Eval,
        target: *const CompiledTarget,
        rows: TableId,
    ) LuaFailure!void {
        if (target.explicit_limit or target.source.had_explicit_limit) return;
        if (target.source.is_sql or target.source.helper == .db) return;
        var reads_rows = if (target.sink) |sink| takes_function(ev, sink.args) else false;
        for (target.post_steps) |step| reads_rows = reads_rows or takes_function(ev, step.args);
        const count = value.raw_get_str(&ev.o, rows, "count");
        const total = value.raw_get_str(&ev.o, rows, "total");
        if (!reads_rows or count.kind != .int or total.kind != .int) return;
        // `total` counts the rows before the offset too; the script asked to skip those.
        const wanted = total.u.i -| target.offset;
        if (wanted <= count.u.i) return;
        return eval.throw(ev, try ev.arena.print(
            "{s}{{}}: a function step needs every row, but {d} of {d} rows were read " ++
                "(the row limit). Next step: narrow path= or glob=, or put " ++
                ":where{{col=value}} before the function.",
            .{ @tagName(target.source.helper), count.u.i, wanted },
        ));
    }

    /// The rows of a grep that the row limit cut, and the first step that read them as all rows.
    const CutRows = struct {
        read: i64,
        total: i64,
        reader: ?ChainMethod = null,

        fn of(ev: *Eval, target: *const CompiledTarget, grep: TableId) ?CutRows {
            if (target.grep_limit != null or target.source.had_explicit_limit) return null;
            const rows = value.raw_get_str(&ev.o, grep, "rows");
            const total = value.raw_get_str(&ev.o, grep, "total");
            if (rows.kind != .table or total.kind != .int) return null;
            const read = value.raw_len(&ev.o, rows.u.t);
            if (!value.truthy(value.raw_get_str(&ev.o, grep, "more"))) return null;
            return if (read < total.u.i) .{ .read = read, .total = total.u.i } else null;
        }

        /// `more` of the result still shows the cut after a step that keeps each row.
        fn note_step(cut: *CutRows, method: ChainMethod) void {
            if (cut.reader != null) return;
            switch (method) {
                .select, .rename, .extend, .enumerate, .pick => {},
                .limit, .take, .offset, .drop => {},
                else => cut.reader = method,
            }
        }

        fn refuse(cut: CutRows, ev: *Eval) LuaFailure!void {
            const method = cut.reader orelse return;
            return eval.throw(ev, try ev.arena.print(
                "grep{{}}: :{t} needs every row, but {d} of {d} rows were read (the row limit). " ++
                    "Next step: put the condition in pattern=, or narrow path= or glob=.",
                .{ method, cut.read, cut.total },
            ));
        }
    };

    /// True when the first rows of the result come from the first rows of the input.
    fn is_row_filter(method: ChainMethod) bool {
        return switch (method) {
            .where, .where_any, .having, .filter, .reject, .compact, .extract => true,
            .select, .rename, .extend, .enumerate, .pick, .pluck, .map, .flat_map => true,
            .limit, .take, .offset, .drop, .semi_join, .intersect, .anti_join, .except => true,
            else => false,
        };
    }

    /// True when the sink found the row that it looks for, which the rows not read cannot change.
    fn is_sink_settled(sink: SinkMethod, result: Value) bool {
        return switch (sink) {
            .first, .any => value.truthy(result),
            .none => !value.truthy(result),
            .count, .sum, .min_by, .max_by => false,
        };
    }

    /// True when `result` has the rows that a limit asked for: no later row can change it.
    fn is_limit_met(ev: *Eval, step: ChainStep, result: Value) bool {
        if (step.method != .limit and step.method != .take) return false;
        if (result.kind != .table or step.args.len == 0 or step.args[0].kind != .int) return false;
        return value.raw_len(&ev.o, result.u.t) >= step.args[0].u.i;
    }

    /// Says in a footer note what the steps that run in Lua cannot learn from `test_block`:
    /// it is false in each row of a file with no test form, and nil where no tree gave the row.
    fn check_test_scope(
        ev: *Eval,
        cbs: Callbacks,
        target: *const CompiledTarget,
        result: TableId,
    ) LuaFailure!void {
        const names = cbs.names_test_block;
        var reads = false;
        for (target.post_steps) |step| reads = reads or args_read_test(ev, step.args, names);
        if (target.sink) |sink| reads = reads or args_read_test(ev, sink.args, names);
        const rows = value.raw_get_str(&ev.o, result, "rows");
        if (!reads or rows.kind != .table) return;
        var scope: TestScope = .{};
        var not_known: u32 = 0;
        const count = value.raw_len(&ev.o, rows.u.t);
        var i: i64 = 1;
        while (i <= count) : (i += 1) {
            const row = value.raw_get(&ev.o, rows.u.t, value.int_value(i));
            if (row.kind != .table) continue;
            const path = value.raw_get_str(&ev.o, row.u.t, "path");
            if (path.kind != .string) continue;
            scope.add(value.as_str(&ev.o, path));
            if (row_block(ev, row.u.t).kind == .nil) not_known += 1;
        }
        const note = cbs.note orelse return;
        if (try scope.note(ev.arena)) |text| try note(ev, text);
        if (not_known > 0) try note(ev, try ev.arena.print(
            TestScope.NOT_KNOWN ++ " for {d} rows: no syntax tree describes their files",
            .{not_known},
        ));
    }

    fn finish_grep_target(
        self: *Store,
        ev: *Eval,
        target: *CompiledTarget,
        grep_val: Value,
    ) LuaFailure!void {
        assert(self.is_due(target));
        self.set_state(target, .running);
        errdefer self.set_state(target, .pending);
        if (grep_val.kind == .table) {
            try refuse_cut_input(ev, target, grep_val.u.t);
        }
        var cur: Value = grep_val;
        const orig_totals: Value = if (grep_val.kind == .table)
            value.raw_get_str(&ev.o, grep_val.u.t, "totals")
        else
            NIL;
        const orig_more: Value = if (grep_val.kind == .table)
            value.raw_get_str(&ev.o, grep_val.u.t, "more")
        else
            value.bool_value(false);
        const orig_qid: Value = if (grep_val.kind == .table)
            value.raw_get_str(&ev.o, grep_val.u.t, "qid")
        else
            NIL;
        const orig_skipped: Value = if (grep_val.kind == .table)
            value.raw_get_str(&ev.o, grep_val.u.t, "skipped")
        else
            NIL;
        var post_truncated = false;
        var cut: ?CutRows = if (grep_val.kind == .table) .of(ev, target, grep_val.u.t) else null;
        for (target.post_steps) |step| {
            const before_len: i64 = if (cur.kind == .table) blk: {
                const rv = value.raw_get_str(&ev.o, cur.u.t, "rows");
                break :blk if (rv.kind == .table) value.raw_len(&ev.o, rv.u.t) else value.raw_len(&ev.o, cur.u.t);
            } else 0;
            cur = try run_post_step(ev, cur, @tagName(step.method), step.args);
            if (cut) |*rows| {
                rows.note_step(step.method);
                if (!is_row_filter(step.method)) try rows.refuse(ev);
                if (is_limit_met(ev, step, cur)) cut = null;
            }
            if ((step.method == .take or step.method == .limit) and cur.kind == .table) {
                const after_len = value.raw_len(&ev.o, cur.u.t);
                if (after_len < before_len) post_truncated = true;
            }
        }
        if (target.sink) |s| {
            cur = try run_post_step(ev, cur, @tagName(s.method), s.args);
            if (cut != null and is_sink_settled(s.method, cur)) cut = null;
        } else if (target.wrap_grep_collection and target.post_steps.len > 0 and
            cur.kind == .table and !value.is_soft_error(&ev.o, cur))
        {
            const eff_more = if (post_truncated) value.bool_value(true) else orig_more;
            var has_projection = false;
            for (target.post_steps) |step| {
                switch (step.method) {
                    .select, .extend, .rename => has_projection = true,
                    else => {},
                }
            }
            cur = try wrap_rows_as_collection(
                ev,
                cur.u.t,
                orig_totals,
                eff_more,
                orig_qid,
                orig_skipped,
                has_projection,
            );
        }
        if (cut) |rows| try rows.refuse(ev);
        if (target.target_table == .none) {
            target.sink_result = cur;
            return;
        }
        if (cur.kind == .table) {
            const is_more = value.truthy(value.raw_get_str(&ev.o, cur.u.t, "more"));
            swap_table_into(ev, target.target_table, cur.u.t);
            if (is_more and target.plan_id != 0) {
                try self.partial_plans.put(ev.arena, target.target_table, target.plan_id);
            }
        } else {
            ev.o.tables.items(.lazy_plan)[@backingInt(target.target_table)] = 0;
        }
        if (ev.lazy_pending > 0) ev.lazy_pending -= 1;
        if (self.get(target.plan_id)) |p| p.state = .materialized;
    }

    fn mark_done(self: *Store, ev: *Eval, plan_id: u32, tbl: TableId) void {
        if (tbl != .none and ev.o.tables.items(.lazy_plan)[@backingInt(tbl)] != 0) {
            ev.o.tables.items(.lazy_plan)[@backingInt(tbl)] = 0;
            if (ev.lazy_pending > 0) ev.lazy_pending -= 1;
        }
        if (self.get(plan_id)) |p| p.state = .materialized;
    }

    fn finish_target(
        self: *Store,
        ev: *Eval,
        cbs: Callbacks,
        target: *CompiledTarget,
        decoded: Value,
        raw_text: []const u8,
    ) LuaFailure!void {
        if (!self.is_due(target)) return;
        self.set_state(target, .running);
        errdefer self.set_state(target, .pending);
        var text = raw_text;
        if (target.source.noted_note.len > 0 and text.len > 0) {
            text = try std.mem.concat(ev.arena, u8, &.{ text, "\n", target.source.noted_note });
        }
        if (decoded.kind == .table) {
            try helpers.rows_without_null(ev, decoded.u.t);
            try ensure_tabular_fields(ev, decoded.u.t);
            try add_derived_columns(ev, decoded.u.t, target.source.helper);
            if (target.adapt == .raw_source or target.source.symbols_body or target.source.symbols_context > 0) {
                try cbs.enrich(
                    ev,
                    decoded.u.t,
                    &text,
                    target.source.helper,
                    target.source.had_explicit_limit,
                    target.source.symbols_body,
                    target.source.symbols_offset,
                    target.source.symbols_context,
                );
            }
            if (target.adapt == .raw_source) {
                try value.raw_set_str(&ev.o, ev.arena, decoded.u.t, "text", try value.str_copy(&ev.o, ev.arena, text));
                _ = helpers.text_result(ev, decoded.u.t);
            }
            try refuse_cut_input(ev, target, decoded.u.t);
            try check_test_scope(ev, cbs, target, decoded.u.t);
            if (cbs.note_scope) |note_fn| if (!target.source.is_grep)
                try note_fn(ev, decoded.u.t, target.source.fields_table);
            const needs_all = needs_all_rows(target);
            if (needs_all) try mark_cut_scan(ev, target, decoded.u.t);
            if (cbs.note_partial) |note_fn| {
                const has_post = target.post_steps.len > 0 or target.sink != null;
                const is_raw = target.adapt == .raw_source;
                const has_limit = target.explicit_limit or target.source.had_explicit_limit;
                // A raw result that is only printed shows its own cut; a script that reads its
                // rows does not see it.
                const script_reads = is_raw and !ev.lazy_shows and !has_limit;
                if (!is_raw or has_post or script_reads) {
                    const warn_more = script_reads or needs_all or
                        (has_post and !target.explicit_limit);
                    try note_fn(ev, decoded.u.t, target.source.fields_table, target.source.helper, warn_more, is_raw);
                }
            }
        }

        const orig_columns: Value = if (decoded.kind == .table)
            value.raw_get_str(&ev.o, decoded.u.t, "columns")
        else
            NIL;
        const orig_more: Value = if (decoded.kind == .table)
            value.raw_get_str(&ev.o, decoded.u.t, "more")
        else
            value.bool_value(false);
        if (target.source.is_sql and decoded.kind == .table and
            value.raw_get_str(&ev.o, decoded.u.t, "total").kind == .nil)
        {
            const cnt = value.raw_get_str(&ev.o, decoded.u.t, "count");
            if (cnt.kind == .int) {
                try value.raw_set_str(&ev.o, ev.arena, decoded.u.t, "total", cnt);
            }
        }

        // Adapt native result to the Lua value produced by the pushed-down stage.
        var cur: Value = try adapt_result(ev, decoded, target.adapt);

        // Execute any remaining unpushed post-stages via standard data_helpers.
        for (target.post_steps) |step| {
            cur = try run_post_step(ev, cur, @tagName(step.method), step.args);
        }
        if (target.sink) |s| {
            cur = try run_post_step(ev, cur, @tagName(s.method), s.args);
        } else if (target.wrap_sql_collection and cur.kind == .table and
            !value.is_soft_error(&ev.o, cur))
        {
            cur = try wrap_sql_rows_as_collection(
                ev,
                cur.u.t,
                orig_columns,
                orig_more,
                target.post_steps,
            );
        }
        // The row cap cut the db rows that the Lua steps read: wrap row-array outputs as a
        // Collection with more=true, or set more=true on an existing Collection object. Never
        // write "more" onto raw .array lists (breaks json.encode/store/TOON), row sinks, or maps.
        const is_db = target.source.is_sql or target.source.helper == .db;
        if (is_db and value.truthy(orig_more) and target.post_steps.len > 0 and
            target.sink == null and cur.kind == .table and !value.is_soft_error(&ev.o, cur))
        {
            const meta = ev.o.tables.items(.meta)[@backingInt(cur.u.t)];
            if (meta == .text and value.raw_get_str(&ev.o, cur.u.t, "rows").kind == .table) {
                try value.raw_set_str(&ev.o, ev.arena, cur.u.t, "more", value.TRUE);
            } else if (meta == .array) {
                var is_row_chain = true;
                for (target.post_steps) |st| switch (st.method) {
                    .pluck, .chunk, .zip, .group_by, .index_by, .partition, .stats => {
                        is_row_chain = false;
                    },
                    .map, .flat_map => is_row_chain = true,
                    else => {},
                };
                const first_v = value.raw_get(&ev.o, cur.u.t, value.int_value(1));
                const first_is_row = first_v.kind == .table and
                    ev.o.tables.items(.meta)[@backingInt(first_v.u.t)] != .array;
                const is_row_list = is_row_chain and
                    (value.raw_len(&ev.o, cur.u.t) == 0 or first_is_row);
                if (is_row_list) {
                    cur = try wrap_sql_rows_as_collection(
                        ev,
                        cur.u.t,
                        if (target.wrap_sql_collection) orig_columns else NIL,
                        value.TRUE,
                        target.post_steps,
                    );
                }
            }
        }
        if (target.target_table == .none) {
            target.sink_result = cur;
            return;
        }

        // Swap materialized result into the lazy TableId in-place.
        if (target.target_table != .none) {
            if (cur.kind == .table) {
                const is_more = value.truthy(value.raw_get_str(&ev.o, cur.u.t, "more")) or
                    ev.o.tables.items(.more)[@backingInt(cur.u.t)];
                swap_table_into(ev, target.target_table, cur.u.t);
                if (is_more and target.plan_id != 0) {
                    try self.partial_plans.put(ev.arena, target.target_table, target.plan_id);
                }
            } else {
                ev.o.tables.items(.lazy_plan)[@backingInt(target.target_table)] = 0;
            }
            if (ev.lazy_pending > 0) ev.lazy_pending -= 1;
        }
        if (self.get(target.plan_id)) |p| p.state = .materialized;
    }

    fn compile_plan(
        self: *Store,
        ev: *Eval,
        plan_id: u32,
        sink: ?SinkSpec,
    ) LuaFailure!CompiledTarget {
        // Walk lineage from plan_id up to root source.
        var rev: [MAX_CHAIN_DEPTH]ChainStep = undefined;
        var count: usize = 0;
        var cur_id = plan_id;
        var source_spec: SourceSpec = undefined;
        while (true) {
            const p = self.get(cur_id) orelse break;
            switch (p.kind) {
                .source => |src| {
                    source_spec = src;
                    break;
                },
                .chain => |ch| {
                    if (count < MAX_CHAIN_DEPTH) {
                        rev[count] = ch;
                        count += 1;
                    }
                    cur_id = ch.parent_id;
                },
            }
        }
        const steps = try ev.arena.alloc(ChainStep, count);
        for (0..count) |i| steps[i] = rev[count - 1 - i];

        // Clone source fields table for safe mutation during pushdown.
        const fields = try clone_fields_table(ev, value.table_value(source_spec.fields_table));

        if (source_spec.is_grep) {
            var grep_agg_scan = false;
            var grep_limit: ?u32 = null;
            var pushed_grep: usize = 0;
            var all_refining = true;
            for (steps) |step| {
                switch (step.method) {
                    .where, .where_any, .having, .filter, .reject, .select => {},
                    .sort_by, .order_by, .take, .limit, .drop, .offset => {},
                    else => all_refining = false,
                }
                switch (step.method) {
                    .agg,
                    .top,
                    .count_by,
                    .where,
                    .where_any,
                    .having,
                    .filter,
                    .reject,
                    .extend,
                    .rename,
                    .pluck,
                    .map,
                    .flat_map,
                    .sort_by,
                    .order_by,
                    .drop,
                    .offset,
                    .group_by,
                    .uniq,
                    .distinct,
                    .top_per,
                    .window,
                    .extract,
                    .join_by,
                    .inner_join,
                    .left_join,
                    .semi_join,
                    .intersect,
                    .anti_join,
                    .except,
                    .concat,
                    .union_all,
                    .@"union",
                    => {
                        grep_agg_scan = true;
                    },
                    else => {},
                }
            }
            if (sink != null) {
                all_refining = false;
                grep_agg_scan = true;
            }
            if (steps.len == 1 and (steps[0].method == .take or steps[0].method == .limit) and
                sink == null and
                steps[0].args.len == 1 and steps[0].args[0].kind == .int and
                steps[0].args[0].u.i > 0 and steps[0].args[0].u.i <= unified_grep.MAX_RESULTS_CAP)
            {
                grep_limit = @intCast(steps[0].args[0].u.i);
                pushed_grep = 1;
                grep_agg_scan = false;
            }
            const target_tbl: TableId = if (sink != null)
                .none
            else if (self.get(plan_id)) |p|
                p.table_id
            else
                .none;
            const root_id_val: u32 = if (self.get(plan_id)) |p| p.root_id else 0;
            return .{
                .plan_id = if (sink != null) 0 else plan_id,
                .root_id = root_id_val,
                .target_table = target_tbl,
                .source = source_spec,
                .args_json = "",
                .adapt = .raw_source,
                .post_steps = steps[pushed_grep..],
                .sink = sink,
                .batchable = false,
                .grep_agg_scan = grep_agg_scan,
                .grep_limit = grep_limit,
                .wrap_grep_collection = all_refining,
            };
        }
        if (source_spec.is_sql) {
            var all_refining = sink == null;
            for (steps) |step| {
                switch (step.method) {
                    .where, .where_any, .having, .filter, .reject, .select => {},
                    .sort_by, .order_by, .take, .limit, .drop, .offset => {},
                    else => all_refining = false,
                }
            }
            const encoded = try encode_query(ev, fields);
            const target_tbl: TableId = if (sink != null)
                .none
            else if (self.get(plan_id)) |p|
                p.table_id
            else
                .none;
            const root_id_val: u32 = if (self.get(plan_id)) |p| p.root_id else 0;
            return .{
                .plan_id = if (sink != null) 0 else plan_id,
                .root_id = root_id_val,
                .target_table = target_tbl,
                .source = source_spec,
                .args_json = encoded,
                .adapt = .raw_source,
                .post_steps = steps,
                .sink = sink,
                .batchable = false,
                .wrap_sql_collection = all_refining and steps.len > 0,
            };
        }

        var has_limit = value.raw_get_str(&ev.o, fields, "limit").kind != .nil or
            value.raw_get_str(&ev.o, fields, "offset").kind != .nil;
        var has_agg = value.raw_get_str(&ev.o, fields, "group").kind != .nil or
            value.raw_get_str(&ev.o, fields, "agg").kind != .nil;
        var has_select = value.raw_get_str(&ev.o, fields, "select").kind != .nil;

        var adapt: AdaptMode = if (sink == null) .raw_source else .rows_list;
        var pushed: usize = 0;
        var explicit_limit = source_spec.had_explicit_limit;
        const is_db_src = source_spec.is_sql or source_spec.helper == .db;

        for (steps, 0..) |step, i| {
            const is_last = (i + 1 == steps.len) and (sink == null);
            var ok = false;
            switch (step.method) {
                .where, .filter, .having => {
                    if (!has_limit and !has_agg and !has_select and step.args.len >= 1) {
                        if (try try_push_where_rich(
                            self,
                            ev,
                            fields,
                            step.args[0],
                            !is_db_src,
                            !source_spec.is_grep and !is_db_src,
                            is_db_src,
                        )) {
                            ok = true;
                        }
                    }
                },
                .reject => {
                    if (!has_limit and !has_agg and !has_select and step.args.len >= 1) {
                        if (try try_push_where_table(ev, fields, step.args[0], true, is_db_src)) {
                            ok = true;
                        }
                    }
                },
                .where_any => {
                    if (!has_limit and !has_agg and !has_select and !source_spec.is_sql and source_spec.helper != .db and step.args.len >= 1) {
                        if (try try_push_where_any(ev, fields, step.args[0])) {
                            ok = true;
                        }
                    }
                },
                .semi_join, .intersect, .anti_join, .except => {
                    if (!has_limit and !has_agg and !has_select and !source_spec.is_grep and !source_spec.is_sql) {
                        const is_anti = step.method == .anti_join or step.method == .except;
                        if (try self.try_push_semi_anti_join(ev, fields, step.args, is_anti)) {
                            ok = true;
                        }
                    }
                },
                .select => {
                    if (!has_select and !has_agg and !source_spec.symbols_body and step.args.len >= 1) {
                        if (try try_push_select(ev, fields, step.args, is_db_src)) {
                            has_select = true;
                            ok = true;
                        }
                    }
                },
                .sort_by, .order_by => {
                    if (!has_limit and !has_agg and !has_select and step.args.len >= 1) {
                        if (try try_push_sort(ev, fields, step.args, is_db_src)) {
                            ok = true;
                        }
                    }
                },
                .drop, .offset => {
                    if (!has_limit and step.args.len >= 1 and step.args[0].kind == .int and step.args[0].u.i >= 0) {
                        try value.raw_set_str(&ev.o, ev.arena, fields, "offset", step.args[0]);
                        has_limit = true;
                        ok = true;
                    }
                },
                .take, .limit => {
                    if (step.args.len >= 1 and step.args[0].kind == .int and step.args[0].u.i > 0) {
                        const existing_lim = value.raw_get_str(&ev.o, fields, "limit");
                        const extra_off: i64 = if (step.args.len >= 2 and step.args[1].kind == .int and step.args[1].u.i > 1)
                            step.args[1].u.i - 1
                        else
                            0;
                        if (existing_lim.kind == .nil and (extra_off == 0 or value.raw_get_str(&ev.o, fields, "offset").kind == .nil)) {
                            try value.raw_set_str(&ev.o, ev.arena, fields, "limit", step.args[0]);
                            if (extra_off > 0) {
                                try value.raw_set_str(&ev.o, ev.arena, fields, "offset", value.int_value(extra_off));
                            }
                            has_limit = true;
                            explicit_limit = true;
                            ok = true;
                        }
                    }
                },
                .map, .pluck => {
                    if (is_last and !has_select and !has_agg and step.args.len >= 1 and step.args[0].kind == .string) {
                        const col = value.as_str(&ev.o, step.args[0]);
                        if (col.len > 0 and std.mem.findScalar(u8, col, '.') == null) {
                            const sel = try value.new_table(&ev.o, ev.arena, 1, .array);
                            try value.raw_set(&ev.o, ev.arena, sel, value.int_value(1), step.args[0]);
                            try value.raw_set_str(&ev.o, ev.arena, fields, "select", value.table_value(sel));
                            adapt = .{ .pluck = try ev.arena.dupe(u8, col) };
                            ok = true;
                        }
                    }
                },
                .pick => {
                    // Projection pushdown hint: push `select` to skip `lines`/`text` while still
                    // running `pick` post-stage to preserve its `{items, shown, total, text}` shape.
                    if (!has_select and !has_agg and is_last) {
                        try try_push_pick_select_hint(ev, fields, step.args);
                    }
                    ok = false;
                },
                .agg => {
                    if (!has_limit and !has_agg and step.args.len >= 1) {
                        if (try try_push_agg(ev, fields, step.args, is_db_src)) {
                            try value.raw_set_str(&ev.o, ev.arena, fields, "select", NIL);
                            has_agg = true;
                            adapt = .agg_rows;
                            ok = true;
                        }
                    }
                },
                .top, .count_by => {
                    if (!has_limit and !has_agg and step.args.len >= 1 and step.args[0].kind == .string) {
                        const col = value.as_str(&ev.o, step.args[0]);
                        const default_n: ?i64 = if (step.method == .top) 15 else null;
                        const n_opt: ?i64 = if (step.args.len >= 2 and step.args[1].kind == .int)
                            step.args[1].u.i
                        else if (step.args.len >= 2 and step.args[1].kind != .nil)
                            -1
                        else
                            default_n;
                        if (col.len > 0 and std.mem.findScalar(u8, col, '.') == null and (n_opt == null or n_opt.? > 0)) {
                            try value.raw_set_str(&ev.o, ev.arena, fields, "select", NIL);
                            try value.raw_set_str(&ev.o, ev.arena, fields, "group", step.args[0]);
                            const agg_t = try value.new_table(&ev.o, ev.arena, 1, .object);
                            try value.raw_set_str(&ev.o, ev.arena, agg_t, "count", try value.str_copy(&ev.o, ev.arena, "count"));
                            try value.raw_set_str(&ev.o, ev.arena, fields, "agg", value.table_value(agg_t));
                            try value.raw_set_str(&ev.o, ev.arena, fields, "order", try value.str_copy(&ev.o, ev.arena, "-count"));
                            if (n_opt) |lim| {
                                try value.raw_set_str(&ev.o, ev.arena, fields, "limit", value.int_value(lim));
                                has_limit = true;
                            }
                            has_agg = true;
                            if (has_limit) explicit_limit = true;
                            adapt = .{ .top_pairs = try ev.arena.dupe(u8, col) };
                            ok = true;
                        }
                    }
                },
                else => {},
            }
            if (!ok) break;
            pushed = i + 1;
        }

        // Try pushing terminal scalar sink when all earlier steps were pushed!
        var rem_sink = sink;
        if (sink) |s| {
            if (pushed == steps.len) {
                switch (s.method) {
                    .count => {
                        const pred_ok = s.args.len == 0 or s.args[0].kind == .nil or
                            (!has_limit and !has_agg and
                                try try_push_where_table(ev, fields, s.args[0], false, is_db_src));
                        if (pred_ok and !has_limit and !has_agg) {
                            try value.raw_set_str(&ev.o, ev.arena, fields, "select", NIL);
                            const agg_t = try value.new_table(&ev.o, ev.arena, 1, .object);
                            try value.raw_set_str(&ev.o, ev.arena, agg_t, "c", try value.str_copy(&ev.o, ev.arena, "count"));
                            try value.raw_set_str(&ev.o, ev.arena, fields, "agg", value.table_value(agg_t));
                            adapt = .scalar_count;
                            explicit_limit = true;
                            rem_sink = null;
                        }
                    },
                    .sum => {
                        if (!has_limit and !has_agg and s.args.len >= 1 and s.args[0].kind == .string) {
                            const col = value.as_str(&ev.o, s.args[0]);
                            if (col.len > 0 and std.mem.findScalar(u8, col, '.') == null) {
                                try value.raw_set_str(&ev.o, ev.arena, fields, "select", NIL);
                                const agg_t = try value.new_table(&ev.o, ev.arena, 1, .object);
                                const expr = try ev.arena.print("sum({s})", .{col});
                                try value.raw_set_str(&ev.o, ev.arena, agg_t, "s", try value.str_copy(&ev.o, ev.arena, expr));
                                try value.raw_set_str(&ev.o, ev.arena, fields, "agg", value.table_value(agg_t));
                                adapt = .scalar_sum;
                                explicit_limit = true;
                                rem_sink = null;
                            }
                        }
                    },
                    .first, .any, .none => {
                        const pred_ok = s.args.len == 0 or s.args[0].kind == .nil or
                            (!has_limit and !has_agg and
                                try try_push_where_table(ev, fields, s.args[0], false, is_db_src));
                        if (pred_ok and !has_limit) {
                            try value.raw_set_str(&ev.o, ev.arena, fields, "limit", value.int_value(1));
                            adapt = switch (s.method) {
                                .first => .first_row,
                                .any => .any_bool,
                                .none => .none_bool,
                                else => unreachable,
                            };
                            explicit_limit = true;
                            rem_sink = null;
                        }
                    },
                    .min_by, .max_by => {
                        if (!has_limit and !has_agg and s.args.len >= 1 and s.args[0].kind == .string) {
                            const col = value.as_str(&ev.o, s.args[0]);
                            if (col.len > 0 and std.mem.findScalar(u8, col, '.') == null) {
                                const ord = if (s.method == .max_by)
                                    try ev.arena.print("-{s}", .{col})
                                else
                                    col;
                                try value.raw_set_str(&ev.o, ev.arena, fields, "order", try value.str_copy(&ev.o, ev.arena, ord));
                                try value.raw_set_str(&ev.o, ev.arena, fields, "limit", value.int_value(1));
                                adapt = .first_row;
                                explicit_limit = true;
                                rem_sink = null;
                            }
                        }
                    },
                }
            }
        }

        const has_lua_post = (pushed < steps.len) or (rem_sink != null);
        if (!explicit_limit) {
            // The script reads every row; a value that is only printed needs the first ones.
            const reads_all = has_agg or has_lua_post or adapt == .pluck or !ev.lazy_shows;
            const row_cap: i64 = if (reads_all) LUA_AGG_ROWS_MAX else unified_grep.LUA_DEFAULT_ROWS;
            try value.raw_set_str(&ev.o, ev.arena, fields, "_rows_limit", value.int_value(row_cap));
            if (is_db_src and has_lua_post and value.raw_get_str(&ev.o, fields, "limit").kind == .nil) {
                try value.raw_set_str(&ev.o, ev.arena, fields, "limit", value.int_value(@min(LUA_AGG_ROWS_MAX, 2000)));
            }
        }

        if (source_spec.helper == .symbols) {
            const from_v = value.raw_get_str(&ev.o, fields, "from");
            if (from_v.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, from_v), "symbols")) {
                try helpers.normalize_defs_where_kind(ev, fields);
            }
        }
        const offset = value.raw_get_str(&ev.o, fields, "offset");
        const encoded = try encode_query(ev, fields);
        const target_tbl: TableId = if (sink != null)
            .none
        else if (self.get(plan_id)) |p|
            p.table_id
        else
            .none;
        const root_id_val: u32 = if (self.get(plan_id)) |p| p.root_id else 0;

        return .{
            .plan_id = if (sink != null) 0 else plan_id,
            .root_id = root_id_val,
            .target_table = target_tbl,
            .source = source_spec,
            .args_json = encoded,
            .adapt = adapt,
            .post_steps = steps[pushed..],
            .sink = rem_sink,
            .batchable = source_spec.is_repo_batchable,
            .explicit_limit = explicit_limit,
            .offset = if (offset.kind == .int) offset.u.i else 0,
        };
    }
};

fn lua_lazy_chain(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const ni = ev.o.native_index(@backingInt(f));
    const store: *Store = @ptrCast(@alignCast(ev.o.natives.items(.state)[ni].?));
    const method: ChainMethod = @fromBackingInt(@intCast(@as(usize, @intCast(ev.o.natives.items(.vals)[ni][0].u.i))));
    const recv = lib.arg(args, 0);
    const parent_id: u32 = if (recv.kind == .table) blk: {
        const direct = ev.o.tables.items(.lazy_plan)[@backingInt(recv.u.t)];
        break :blk if (direct != 0) direct else (store.partial_plans.get(recv.u.t) orelse 0);
    } else 0;
    const is_ast_rename = method == .rename and lib.arg(args, 1).kind == .string;
    if (is_ast_rename and parent_id != 0 and recv.kind == .table) {
        try store.force_table(ev, recv.u.t);
    }
    if (parent_id == 0 or !store.can_add() or is_ast_rename) {
        if (is_ast_rename) {
            if (data_helpers.list_methods(ev)) |methods| {
                const pipe_fn = value.raw_get_str(&ev.o, methods, "rename");
                if (pipe_fn.kind == .function) return eval.call_value(ev, pipe_fn, args);
            }
        }
        // Fallback to eager helper if called on non-lazy table.
        const eager = value.raw_get_str(&ev.o, ev.globals, @tagName(method));
        if (eager.kind == .function) return eval.call_value(ev, eager, args);
        return lib.ret1(ev, NIL);
    }
    const parent = store.get(parent_id) orelse return lib.ret1(ev, NIL);
    const root_id = parent.root_id;
    parent.out_degree += 1;

    const rest = if (args.len > 1) try ev.arena.dupe(Value, args[1..]) else &.{};
    const child_tbl = try value.new_table(&ev.o, ev.arena, 0, .array);
    const child_id: u32 = @intCast(store.plans.items.len + 1);
    try store.plans.append(ev.arena, .{
        .table_id = child_tbl,
        .state = .pending,
        .out_degree = 0,
        .root_id = root_id,
        .kind = .{ .chain = .{
            .parent_id = parent_id,
            .method = method,
            .args = rest,
        } },
    });
    ev.o.tables.items(.lazy_plan)[@backingInt(child_tbl)] = child_id;
    ev.lazy_created += 1;
    ev.lazy_pending += 1;
    // A function of the script runs in the call that takes it, once: it can write a variable of
    // the script, and it can read one that a later statement changes.
    if (takes_function(ev, rest)) try store.force_table(ev, child_tbl);
    return lib.ret1(ev, value.table_value(child_tbl));
}

/// The nesting of a filter table that `args_read_test` reads.
const USE_DEPTH_MAX: u32 = 8;

/// Whether the arguments of one chain step read `test_block`. `names`: the script has the word, so
/// a function counts as a reader.
fn args_read_test(ev: *const Eval, args: []const Value, names: bool) bool {
    for (args) |arg| if (value_reads_test(ev, arg, names, 0)) return true;
    return false;
}

fn value_reads_test(ev: *const Eval, arg: Value, names: bool, depth: u32) bool {
    switch (arg.kind) {
        .function => return names,
        .string => return std.mem.find(u8, value.as_str(&ev.o, arg), TestScope.COLUMN) != null,
        .table => {},
        else => return false,
    }
    if (depth == USE_DEPTH_MAX) return false;
    var entries: json.Entries = .{};
    while (entries.next(&ev.o, arg.u.t)) |entry| {
        const key = if (entry.k.kind == .string) value.as_str(&ev.o, entry.k) else "";
        if (std.mem.eql(u8, key, TestScope.COLUMN)) return true;
        if (value_reads_test(ev, entry.v, names, depth + 1)) return true;
    }
    return false;
}

/// True for a function among the arguments of a chain step, also as a column of a table argument.
fn takes_function(ev: *const Eval, args: []const Value) bool {
    for (args) |arg| {
        if (arg.kind == .function) return true;
        if (arg.kind != .table) continue;
        for (ev.o.tables.items(.vals)[@backingInt(arg.u.t)].items) |column| {
            if (column.kind == .function) return true;
        }
    }
    return false;
}

fn lua_lazy_sink(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const ni = ev.o.native_index(@backingInt(f));
    const store: *Store = @ptrCast(@alignCast(ev.o.natives.items(.state)[ni].?));
    const method: SinkMethod = @fromBackingInt(@intCast(@as(usize, @intCast(ev.o.natives.items(.vals)[ni][0].u.i))));
    const recv = lib.arg(args, 0);
    const parent_id: u32 = if (recv.kind == .table) blk: {
        const direct = ev.o.tables.items(.lazy_plan)[@backingInt(recv.u.t)];
        break :blk if (direct != 0) direct else (store.partial_plans.get(recv.u.t) orelse 0);
    } else 0;
    if (parent_id == 0) {
        const eager = value.raw_get_str(&ev.o, ev.globals, @tagName(method));
        if (eager.kind == .function) return eval.call_value(ev, eager, args);
        return lib.ret1(ev, NIL);
    }
    _ = store.get(parent_id) orelse return lib.ret1(ev, NIL);
    const rest = if (args.len > 1) try ev.arena.dupe(Value, args[1..]) else &.{};

    // Include pending repo-batchable terminal agg leaves for free shared-scan batching!
    var sibling_ids: std.ArrayList(u32) = .empty;
    for (store.plans.items, 1..) |*cand, idx| {
        const cid: u32 = @intCast(idx);
        if (cid == parent_id) continue;
        if (store.is_batchable_agg_leaf(cand)) {
            try sibling_ids.append(ev.arena, cid);
        }
    }
    const res = try store.materialize_plan_ids(ev, sibling_ids.items, .{
        .parent_id = parent_id,
        .method = method,
        .args = rest,
    });
    return lib.ret1(ev, res);
}

fn collect_lazy_ids(
    ev: *const Eval,
    v: Value,
    depth: u32,
    seen: *std.hash_map.Auto(TableId, void),
    out: *std.ArrayList(u32),
) Allocator.Error!void {
    if (depth >= WALK_DEPTH_MAX or v.kind != .table) return;
    const t = v.u.t;
    if (seen.contains(t)) return;
    try seen.put(ev.arena, t, {});
    const pid = ev.o.tables.items(.lazy_plan)[@backingInt(t)];
    if (pid != 0) {
        try out.append(ev.arena, pid);
        return;
    }
    const ti = @backingInt(t);
    for (ev.o.tables.items(.arr)[ti].items) |item| {
        if (item.kind == .table) try collect_lazy_ids(ev, item, depth + 1, seen, out);
    }
    for (ev.o.tables.items(.vals)[ti].items) |val| {
        if (val.kind == .table) try collect_lazy_ids(ev, val, depth + 1, seen, out);
    }
}

fn is_repo_batchable_source(ev: *const Eval, helper: helpers.Helper, fields: TableId) bool {
    if (helper == .files) return true;
    if (helper != .symbols) return false;
    const from_v = value.raw_get_str(&ev.o, fields, "from");
    if (from_v.kind != .string) return true;
    const from_s = value.as_str(&ev.o, from_v);
    // A query with `into` is a graph query.
    if (value.raw_get_str(&ev.o, fields, "into").kind != .nil) return false;
    return std.mem.eql(u8, from_s, "symbols") or
        std.mem.eql(u8, from_s, "calls") or
        std.mem.eql(u8, from_s, "refs");
}

fn clone_fields_table(ev: *Eval, fields: Value) LuaFailure!TableId {
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    if (fields.kind != .table) return out;
    try deep_copy_into(ev, out, fields.u.t, 0);
    return out;
}

fn deep_copy_into(ev: *Eval, dst: TableId, src: TableId, depth: u32) LuaFailure!void {
    if (depth >= 8) return;
    try eval.force_if_lazy(ev, src);
    if (value.is_soft_error_table(&ev.o, src)) {
        ev.o.tables.items(.soft_error)[@backingInt(dst)] = true;
    }
    var k = NIL;
    while (true) {
        const e = value.table_next(&ev.o, src, k) orelse break;
        if (e.k.kind == .nil) break;
        const val = if (e.v.kind == .table) blk: {
            const sub = try value.new_table(&ev.o, ev.arena, 0, .none);
            try deep_copy_into(ev, sub, e.v.u.t, depth + 1);
            break :blk value.table_value(sub);
        } else e.v;
        try value.raw_set(&ev.o, ev.arena, dst, e.k, val);
        k = e.k;
    }
}

fn is_pushable_where_op(name: []const u8) bool {
    const PushOp = enum {
        ne,
        lt,
        le,
        lte,
        gt,
        ge,
        gte,
        between,
        within,
        null,
        in,
        one_of,
        any_of,
        not_in,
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
        like,
        not_like,
        match,
        not_match,
    };
    return std.meta.stringToEnum(PushOp, name) != null;
}

fn negated_where_op(name: []const u8) ?[]const u8 {
    const NegOp = enum {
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
        like,
        not_like,
        in,
        one_of,
        any_of,
        not_in,
        match,
        not_match,
    };
    const op = std.meta.stringToEnum(NegOp, name) orelse return null;
    return switch (op) {
        .contains => "not_contains",
        .not_contains => "contains",
        .icontains => "not_icontains",
        .not_icontains => "icontains",
        .prefix, .starts_with => "not_prefix",
        .not_prefix, .not_starts_with => "prefix",
        .suffix, .ends_with => "not_suffix",
        .not_suffix, .not_ends_with => "suffix",
        .like => "not_like",
        .not_like => "like",
        .in, .one_of, .any_of => "not_in",
        .not_in => "in",
        .match => "not_match",
        .not_match => "match",
    };
}

fn is_neg_list_merge_op(name: []const u8) bool {
    const MergeOp = enum {
        not_contains,
        not_icontains,
        not_prefix,
        not_starts_with,
        not_suffix,
        not_ends_with,
    };
    return std.meta.stringToEnum(MergeOp, name) != null;
}

fn append_val_items(ev: *Eval, dst: TableId, val: Value) LuaFailure!void {
    if (val.kind == .table) {
        const n = value.raw_len(&ev.o, val.u.t);
        var i: i64 = 1;
        while (i <= n) : (i += 1) {
            const elem = value.raw_get(&ev.o, val.u.t, value.int_value(i));
            if (elem.kind != .nil) {
                const next_i = value.raw_len(&ev.o, dst) + 1;
                try value.raw_set(&ev.o, ev.arena, dst, value.int_value(next_i), elem);
            }
        }
    } else if (val.kind != .nil) {
        const next_i = value.raw_len(&ev.o, dst) + 1;
        try value.raw_set(&ev.o, ev.arena, dst, value.int_value(next_i), val);
    }
}

fn can_merge_op_tables(ev: *Eval, dst: TableId, src: TableId) bool {
    var k = NIL;
    for (0..32) |_| {
        const e = value.table_next(&ev.o, src, k) orelse return false;
        if (e.k.kind == .nil) break;
        k = e.k;
        if (e.k.kind != .string) return false;
        const op_name = value.as_str(&ev.o, e.k);
        const existing = value.raw_get(&ev.o, dst, e.k);
        if (existing.kind == .nil) continue;
        if (!is_neg_list_merge_op(op_name)) return false;
        if (existing.kind != .string and existing.kind != .table) return false;
        if (e.v.kind != .string and e.v.kind != .table) return false;
    }
    return true;
}

fn merge_op_tables(ev: *Eval, dst: TableId, src: TableId) LuaFailure!void {
    var k = NIL;
    for (0..32) |_| {
        const e = value.table_next(&ev.o, src, k) orelse break;
        if (e.k.kind == .nil) break;
        k = e.k;
        const existing = value.raw_get(&ev.o, dst, e.k);
        if (existing.kind == .nil) {
            const copy_v = if (e.v.kind == .table) blk: {
                const sub = try value.new_table(&ev.o, ev.arena, 0, .none);
                try deep_copy_into(ev, sub, e.v.u.t, 0);
                break :blk value.table_value(sub);
            } else e.v;
            try value.raw_set(&ev.o, ev.arena, dst, e.k, copy_v);
        } else {
            const merged = try value.new_table(&ev.o, ev.arena, 2, .array);
            try append_val_items(ev, merged, existing);
            try append_val_items(ev, merged, e.v);
            try value.raw_set(&ev.o, ev.arena, dst, e.k, value.table_value(merged));
        }
    }
}

/// A dotted column names a relation field (`plan.title`), which only a `db{}` source has.
fn is_pushable_column(col: []const u8, relations: bool) bool {
    return col.len > 0 and (relations or std.mem.findScalar(u8, col, '.') == null);
}

/// A column's condition as the queries know it: `neq` and `not_eq` as `ne`, a lone
/// `{eq = v}` as the plain value. Null when it has no such form: the filter runs in memory.
fn query_condition(ev: *Eval, condition: Value) LuaFailure!?Value {
    if (condition.kind != .table) return condition;
    const ops = condition.u.t;
    const eq = value.raw_get_str(&ev.o, ops, "eq");
    const neq = value.raw_get_str(&ev.o, ops, "neq");
    const not_eq = value.raw_get_str(&ev.o, ops, "not_eq");
    if (eq.kind == .nil and neq.kind == .nil and not_eq.kind == .nil) return condition;
    const first = value.table_next(&ev.o, ops, NIL) orelse return null;
    const rest = value.table_next(&ev.o, ops, first.k) orelse return null;
    if (rest.k.kind != .nil) return null;
    if (eq.kind != .nil) return if (eq.kind == .table) null else eq;
    const out = try value.new_table(&ev.o, ev.arena, 1, .object);
    try value.raw_set_str(&ev.o, ev.arena, out, "ne", first.v);
    return value.table_value(out);
}

/// A `match` with a Lua class (`%w`) stays out of the engine: the filter over the rows tells
/// whether it matched, and the run adds a note when it did not.
fn has_lua_class_match(ev: *Eval, op: Value, arg: Value) bool {
    const name = value.as_str(&ev.o, op);
    if (!std.mem.eql(u8, name, "match") and !std.mem.eql(u8, name, "not_match")) return false;
    return arg.kind == .string and regex_call.has_lua_class(value.as_str(&ev.o, arg));
}

fn normalize_where_clause(
    ev: *Eval,
    pred_v: Value,
    negate: bool,
    relations: bool,
) LuaFailure!?TableId {
    if (pred_v.kind != .table) return null;
    const pred_t = pred_v.u.t;
    var clause_count: usize = 0;

    // Validate all clauses first before constructing the normalized clause map.
    var k = NIL;
    for (0..64) |_| {
        var e = value.table_next(&ev.o, pred_t, k) orelse return null;
        if (e.k.kind == .nil) break;
        k = e.k;
        e.v = try query_condition(ev, e.v) orelse return null;
        if (e.k.kind != .string) return null;
        const col = value.as_str(&ev.o, e.k);
        if (!is_pushable_column(col, relations)) return null;
        if (std.mem.eql(u8, col, "any") or std.mem.eql(u8, col, "not")) return null;
        if (e.v.kind == .table and value.is_soft_error(&ev.o, e.v)) return null;
        if (negate) {
            // Only push single-column negation (De Morgan on multi-column would be OR).
            if (clause_count > 0) return null;
            switch (e.v.kind) {
                .string, .int, .bool => {},
                .table => {
                    var op_count: usize = 0;
                    var ok_k = NIL;
                    for (0..8) |_| {
                        const oe = value.table_next(&ev.o, e.v.u.t, ok_k) orelse return null;
                        if (oe.k.kind == .nil) break;
                        ok_k = oe.k;
                        if (oe.k.kind != .string) return null;
                        const op_name = value.as_str(&ev.o, oe.k);
                        const ok_ne = std.mem.eql(u8, op_name, "ne") and
                            (oe.v.kind == .string or oe.v.kind == .int or oe.v.kind == .bool);
                        if (!ok_ne and negated_where_op(op_name) == null) return null;
                        if (!relations and has_lua_class_match(ev, oe.k, oe.v)) return null;
                        if (oe.v.kind == .table and value.is_soft_error(&ev.o, oe.v)) return null;
                        op_count += 1;
                        if (op_count > 1) return null;
                    }
                    if (op_count != 1) return null;
                },
                else => return null,
            }
        } else {
            switch (e.v.kind) {
                .string, .int, .bool => {},
                .table => {
                    var ok_ops: usize = 0;
                    var ok_k = NIL;
                    for (0..32) |_| {
                        const oe = value.table_next(&ev.o, e.v.u.t, ok_k) orelse return null;
                        if (oe.k.kind == .nil) break;
                        ok_k = oe.k;
                        if (oe.k.kind != .string) return null;
                        if (!is_pushable_where_op(value.as_str(&ev.o, oe.k))) return null;
                        if (!relations and has_lua_class_match(ev, oe.k, oe.v)) return null;
                        if (oe.v.kind == .table and value.is_soft_error(&ev.o, oe.v)) return null;
                        ok_ops += 1;
                    }
                    if (ok_ops == 0) return null;
                },
                else => return null,
            }
        }
        clause_count += 1;
    }
    if (clause_count == 0) return null;

    const norm_t = try value.new_table(&ev.o, ev.arena, @intCast(clause_count), .object);
    k = NIL;
    for (0..64) |_| {
        var e = value.table_next(&ev.o, pred_t, k) orelse break;
        if (e.k.kind == .nil) break;
        k = e.k;
        e.v = try query_condition(ev, e.v) orelse return null;
        if (negate) {
            if (e.v.kind == .table) {
                const oe = value.table_next(&ev.o, e.v.u.t, NIL) orelse return null;
                const op_name = value.as_str(&ev.o, oe.k);
                if (std.mem.eql(u8, op_name, "ne")) {
                    try value.raw_set(&ev.o, ev.arena, norm_t, e.k, oe.v);
                } else if (std.mem.eql(u8, op_name, "within")) {
                    if (oe.v.kind != .string) return null;
                    const secs = data_helpers.parse_within_seconds(value.as_str(&ev.o, oe.v)) orelse return null;
                    const op_tbl = try value.new_table(&ev.o, ev.arena, 1, .object);
                    try value.raw_set_str(&ev.o, ev.arena, op_tbl, "lt", value.int_value(os_date.now() - secs));
                    try value.raw_set(&ev.o, ev.arena, norm_t, e.k, value.table_value(op_tbl));
                } else {
                    const neg_name = negated_where_op(op_name) orelse return null;
                    const op_tbl = try value.new_table(&ev.o, ev.arena, 1, .object);
                    const copy_v = if (oe.v.kind == .table) blk: {
                        const sub = try value.new_table(&ev.o, ev.arena, 0, .none);
                        try deep_copy_into(ev, sub, oe.v.u.t, 0);
                        if (value.is_soft_error(&ev.o, oe.v)) return null;
                        break :blk value.table_value(sub);
                    } else oe.v;
                    try value.raw_set_str(&ev.o, ev.arena, op_tbl, neg_name, copy_v);
                    try value.raw_set(&ev.o, ev.arena, norm_t, e.k, value.table_value(op_tbl));
                }
            } else {
                const ne_tbl = try value.new_table(&ev.o, ev.arena, 1, .object);
                try value.raw_set_str(&ev.o, ev.arena, ne_tbl, "ne", e.v);
                try value.raw_set(&ev.o, ev.arena, norm_t, e.k, value.table_value(ne_tbl));
            }
        } else {
            const copy_v = if (e.v.kind == .table) blk: {
                const sub = try value.new_table(&ev.o, ev.arena, 0, .none);
                var ok_k = NIL;
                for (0..32) |_| {
                    const oe = value.table_next(&ev.o, e.v.u.t, ok_k) orelse break;
                    if (oe.k.kind == .nil) break;
                    ok_k = oe.k;
                    if (oe.k.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, oe.k), "within")) {
                        if (oe.v.kind != .string) return null;
                        const secs = data_helpers.parse_within_seconds(value.as_str(&ev.o, oe.v)) orelse return null;
                        try value.raw_set_str(&ev.o, ev.arena, sub, "ge", value.int_value(os_date.now() - secs));
                    } else {
                        const ov = if (oe.v.kind == .table) blk2: {
                            const sub2 = try value.new_table(&ev.o, ev.arena, 0, .none);
                            try deep_copy_into(ev, sub2, oe.v.u.t, 0);
                            if (value.is_soft_error(&ev.o, oe.v)) return null;
                            break :blk2 value.table_value(sub2);
                        } else oe.v;
                        try value.raw_set(&ev.o, ev.arena, sub, oe.k, ov);
                    }
                }
                break :blk value.table_value(sub);
            } else e.v;
            try value.raw_set(&ev.o, ev.arena, norm_t, e.k, copy_v);
        }
    }
    return norm_t;
}

fn try_push_where_table(
    ev: *Eval,
    fields: TableId,
    pred_v: Value,
    negate: bool,
    relations: bool,
) LuaFailure!bool {
    const norm_t = try normalize_where_clause(ev, pred_v, negate, relations) orelse return false;

    const existing_v = value.raw_get_str(&ev.o, fields, "where");
    const where_t: TableId = if (existing_v.kind == .table)
        existing_v.u.t
    else if (existing_v.kind == .nil) blk: {
        const nt = try value.new_table(&ev.o, ev.arena, 0, .object);
        try value.raw_set_str(&ev.o, ev.arena, fields, "where", value.table_value(nt));
        break :blk nt;
    } else return false;

    // Check for column conflicts with existing where clauses (allow merging op tables).
    var k = NIL;
    for (0..64) |_| {
        const e = value.table_next(&ev.o, norm_t, k) orelse return false;
        if (e.k.kind == .nil) break;
        k = e.k;
        const cur = value.raw_get(&ev.o, where_t, e.k);
        if (cur.kind == .nil) continue;
        if (cur.kind == .table and e.v.kind == .table and can_merge_op_tables(ev, cur.u.t, e.v.u.t)) {
            continue;
        }
        return false;
    }

    // Merge normalized clauses into `where_t`.
    k = NIL;
    for (0..64) |_| {
        const e = value.table_next(&ev.o, norm_t, k) orelse break;
        if (e.k.kind == .nil) break;
        k = e.k;
        const cur = value.raw_get(&ev.o, where_t, e.k);
        if (cur.kind == .table and e.v.kind == .table) {
            try merge_op_tables(ev, cur.u.t, e.v.u.t);
        } else {
            try value.raw_set(&ev.o, ev.arena, where_t, e.k, e.v);
        }
    }
    return true;
}

/// Rich `:where{...}` pushdown supporting:
/// - Normal column/op clauses
/// - Subquery predicates `{ col = { one_of = lazy_defs:pluck("name") } }` / `{ not_in = ... }`
///   (compiles automatically to server-side semi_join / anti_join pushdown!)
/// - Inline `any = { pred1, pred2, ... }` and `not_`/`none`/`not` = pred.
fn try_push_where_rich(
    self: *Store,
    ev: *Eval,
    fields: TableId,
    pred_v: Value,
    allow_any: bool,
    allow_subquery: bool,
    relations: bool,
) LuaFailure!bool {
    if (pred_v.kind != .table) return false;
    const pred_t = pred_v.u.t;
    // Fast path: plain predicate without special keys or lazy subquery tables.
    var has_special = false;
    var k = NIL;
    for (0..64) |_| {
        const e = value.table_next(&ev.o, pred_t, k) orelse return false;
        if (e.k.kind == .nil) break;
        k = e.k;
        if (e.k.kind != .string) return false;
        const col = value.as_str(&ev.o, e.k);
        if (std.mem.eql(u8, col, "any") or std.mem.eql(u8, col, "not_") or
            std.mem.eql(u8, col, "none") or std.mem.eql(u8, col, "not"))
        {
            has_special = true;
            break;
        }
        if (e.v.kind == .table) {
            var ok_k = NIL;
            for (0..16) |_| {
                const oe = value.table_next(&ev.o, e.v.u.t, ok_k) orelse break;
                if (oe.k.kind == .nil) break;
                ok_k = oe.k;
                if (oe.v.kind == .table and value.is_soft_error(&ev.o, oe.v)) return false;
                if (oe.k.kind == .string and oe.v.kind == .table and eval.is_lazy_table(ev, oe.v.u.t)) {
                    has_special = true;
                    break;
                }
            }
            if (has_special) break;
        }
    }
    if (!has_special) {
        return try_push_where_table(ev, fields, pred_v, false, relations);
    }

    // Split into plain clauses, `any`, `not_`/`none`, and lazy `one_of`/`not_in` subqueries.
    const plain_t = try value.new_table(&ev.o, ev.arena, 0, .object);
    var plain_n: usize = 0;
    var any_val: Value = NIL;
    var not_val: Value = NIL;
    const Subq = struct { col: Value, rhs: TableId, rk: []const u8, is_anti: bool };
    var subqs: std.ArrayList(Subq) = .empty;

    k = NIL;
    for (0..64) |_| {
        const e = value.table_next(&ev.o, pred_t, k) orelse return false;
        if (e.k.kind == .nil) break;
        k = e.k;
        const col = value.as_str(&ev.o, e.k);
        if (std.mem.eql(u8, col, "any")) {
            if (!allow_any or any_val.kind != .nil) return false;
            any_val = e.v;
            continue;
        }
        if (std.mem.eql(u8, col, "not_") or std.mem.eql(u8, col, "none") or std.mem.eql(u8, col, "not")) {
            if (not_val.kind != .nil) return false;
            not_val = e.v;
            continue;
        }
        if (e.v.kind == .table) {
            var sub_ops: ?TableId = null;
            var ok_k = NIL;
            var had_lazy = false;
            for (0..16) |_| {
                const oe = value.table_next(&ev.o, e.v.u.t, ok_k) orelse return false;
                if (oe.k.kind == .nil) break;
                ok_k = oe.k;
                if (oe.k.kind != .string) return false;
                const opn = value.as_str(&ev.o, oe.k);
                const is_one_of = std.mem.eql(u8, opn, "one_of") or std.mem.eql(u8, opn, "in") or std.mem.eql(u8, opn, "any_of");
                const is_not_in = std.mem.eql(u8, opn, "not_in");
                if ((is_one_of or is_not_in) and oe.v.kind == .table and eval.is_lazy_table(ev, oe.v.u.t)) {
                    if (!allow_subquery) return false;
                    // Expect lazy `:pluck("col")` or `:map("col")` chain!
                    const rpid = ev.o.tables.items(.lazy_plan)[@backingInt(oe.v.u.t)];
                    const rplan = self.get(rpid) orelse return false;
                    switch (rplan.kind) {
                        .chain => |ch| {
                            if ((ch.method == .pluck or ch.method == .map) and ch.args.len >= 1 and ch.args[0].kind == .string) {
                                const parent_p = self.get(ch.parent_id) orelse return false;
                                try subqs.append(ev.arena, .{
                                    .col = e.k,
                                    .rhs = parent_p.table_id,
                                    .rk = value.as_str(&ev.o, ch.args[0]),
                                    .is_anti = is_not_in,
                                });
                                had_lazy = true;
                                continue;
                            }
                            return false;
                        },
                        else => return false,
                    }
                }
                if (sub_ops == null) sub_ops = try value.new_table(&ev.o, ev.arena, 1, .object);
                try value.raw_set(&ev.o, ev.arena, sub_ops.?, oe.k, oe.v);
            }
            if (had_lazy) {
                if (sub_ops) |so| {
                    try value.raw_set(&ev.o, ev.arena, plain_t, e.k, value.table_value(so));
                    plain_n += 1;
                }
                continue;
            }
        }
        try value.raw_set(&ev.o, ev.arena, plain_t, e.k, e.v);
        plain_n += 1;
    }

    // Validate/push all pieces (if any piece fails, leave fields unchanged by working cleanly).
    if (plain_n > 0) {
        const plain_v = value.table_value(plain_t);
        if (!try try_push_where_table(ev, fields, plain_v, false, relations)) return false;
    }
    if (any_val.kind != .nil) {
        if (!try try_push_where_any(ev, fields, any_val)) return false;
    }
    if (not_val.kind != .nil) {
        if (!try try_push_where_table(ev, fields, not_val, true, relations)) return false;
    }
    for (subqs.items) |sq| {
        const rk_v = try value.str_copy(&ev.o, ev.arena, sq.rk);
        const sj_args = [_]Value{ value.table_value(sq.rhs), sq.col, rk_v };
        if (!try self.try_push_semi_anti_join(ev, fields, &sj_args, sq.is_anti)) return false;
    }
    return true;
}

fn try_push_where_any(ev: *Eval, fields: TableId, list_v: Value) LuaFailure!bool {
    if (list_v.kind != .table) return false;
    const n = value.raw_len(&ev.o, list_v.u.t);
    if (n <= 0 or n > 32) return false;

    const existing_v = value.raw_get_str(&ev.o, fields, "where");
    if (existing_v.kind == .table) {
        if (value.raw_get_str(&ev.o, existing_v.u.t, "any").kind != .nil) return false;
    } else if (existing_v.kind != .nil) {
        return false;
    }

    const any_arr = try value.new_table(&ev.o, ev.arena, @intCast(n), .array);
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        const item = value.raw_get(&ev.o, list_v.u.t, value.int_value(i));
        const norm = try normalize_where_clause(ev, item, false, false) orelse return false;
        try value.raw_set(&ev.o, ev.arena, any_arr, value.int_value(i), value.table_value(norm));
    }

    const where_t: TableId = if (existing_v.kind == .table)
        existing_v.u.t
    else blk: {
        const nt = try value.new_table(&ev.o, ev.arena, 1, .object);
        try value.raw_set_str(&ev.o, ev.arena, fields, "where", value.table_value(nt));
        break :blk nt;
    };
    try value.raw_set_str(&ev.o, ev.arena, where_t, "any", value.table_value(any_arr));
    return true;
}

fn try_push_sort(
    ev: *Eval,
    fields: TableId,
    args: []const Value,
    relations: bool,
) LuaFailure!bool {
    if (args.len == 0) return false;
    var default_desc = false;
    if (args.len >= 2 and args[1].kind != .nil) {
        if (args[1].kind == .string) {
            const ds = value.as_str(&ev.o, args[1]);
            if (std.mem.eql(u8, ds, "desc")) {
                default_desc = true;
            } else if (std.mem.eql(u8, ds, "asc")) {
                default_desc = false;
            } else return false;
        } else if (args[1].kind == .bool) {
            default_desc = args[1].u.b;
        } else return false;
    }
    if (args[0].kind == .table) {
        const n = value.raw_len(&ev.o, args[0].u.t);
        if (n <= 0 or n > 16) return false;
        const arr = try value.new_table(&ev.o, ev.arena, @intCast(n), .array);
        var i: i64 = 1;
        while (i <= n) : (i += 1) {
            const kv = value.raw_get(&ev.o, args[0].u.t, value.int_value(i));
            if (kv.kind != .string) return false;
            const raw = value.as_str(&ev.o, kv);
            if (!is_pushable_column(raw, relations)) return false;
            var desc = default_desc;
            var col = raw;
            if (raw.len > 1 and raw[0] == '-') {
                desc = true;
                col = raw[1..];
            } else if (raw.len > 1 and raw[0] == '+') {
                desc = false;
                col = raw[1..];
            }
            const ord = if (desc) try ev.arena.print("-{s}", .{col}) else col;
            try value.raw_set(&ev.o, ev.arena, arr, value.int_value(i), try value.str_copy(&ev.o, ev.arena, ord));
        }
        try value.raw_set_str(&ev.o, ev.arena, fields, "order", value.table_value(arr));
        return true;
    }
    if (args[0].kind != .string) return false;
    const raw = value.as_str(&ev.o, args[0]);
    if (!is_pushable_column(raw, relations)) return false;
    var desc = default_desc;
    var col = raw;
    if (raw.len > 1 and raw[0] == '-') {
        desc = true;
        col = raw[1..];
    } else if (raw.len > 1 and raw[0] == '+') {
        desc = false;
        col = raw[1..];
    }
    const ord = if (desc) try ev.arena.print("-{s}", .{col}) else col;
    try value.raw_set_str(&ev.o, ev.arena, fields, "order", try value.str_copy(&ev.o, ev.arena, ord));
    return true;
}

fn try_push_pick_select_hint(ev: *Eval, fields: TableId, args: []const Value) LuaFailure!void {
    if (args.len == 0) return;
    var cols: std.ArrayList(Value) = .empty;
    if (args[0].kind == .string) {
        for (args) |a| {
            if (a.kind != .string) break;
            const s = value.as_str(&ev.o, a);
            if (s.len == 0 or std.mem.findScalar(u8, s, '.') != null) return;
            try cols.append(ev.arena, a);
        }
    } else if (args[0].kind == .table) {
        const n = value.raw_len(&ev.o, args[0].u.t);
        if (n <= 0 or n > 32) return;
        var i: i64 = 1;
        while (i <= n) : (i += 1) {
            const v = value.raw_get(&ev.o, args[0].u.t, value.int_value(i));
            if (v.kind != .string) return;
            const s = value.as_str(&ev.o, v);
            if (s.len == 0 or std.mem.findScalar(u8, s, '.') != null) return;
            try cols.append(ev.arena, v);
        }
    } else return;
    if (cols.items.len == 0) return;
    const sel = try value.new_table(&ev.o, ev.arena, @intCast(cols.items.len), .array);
    for (cols.items, 1..) |c, idx| {
        try value.raw_set(&ev.o, ev.arena, sel, value.int_value(@intCast(idx)), c);
    }
    try value.raw_set_str(&ev.o, ev.arena, fields, "select", value.table_value(sel));
}

fn try_push_select(
    ev: *Eval,
    fields: TableId,
    args: []const Value,
    relations: bool,
) LuaFailure!bool {
    if (args.len == 0 or args[0].kind != .table) return false;
    const n = value.raw_len(&ev.o, args[0].u.t);
    if (n <= 0 or n > 32) return false;
    // Reject hash aliases (`file="name"`, `kb=fn`) from pushdown so Lua `lib_select` handles them.
    var hk = NIL;
    for (0..64) |_| {
        const he = value.table_next(&ev.o, args[0].u.t, hk) orelse break;
        if (he.k.kind == .nil) break;
        hk = he.k;
        if (he.k.kind != .int) return false;
    }
    var cols: std.ArrayList(Value) = .empty;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        const v = value.raw_get(&ev.o, args[0].u.t, value.int_value(i));
        if (v.kind != .string) return false;
        const s = value.as_str(&ev.o, v);
        if (!is_pushable_column(s, relations)) return false;
        try cols.append(ev.arena, v);
    }
    if (cols.items.len == 0) return false;
    const sel = try value.new_table(&ev.o, ev.arena, @intCast(cols.items.len), .array);
    for (cols.items, 1..) |c, idx| {
        try value.raw_set(&ev.o, ev.arena, sel, value.int_value(@intCast(idx)), c);
    }
    try value.raw_set_str(&ev.o, ev.arena, fields, "select", value.table_value(sel));
    return true;
}

fn wrap_rows_as_collection(
    ev: *Eval,
    rows_tbl: TableId,
    orig_totals: Value,
    orig_more: Value,
    orig_qid: Value,
    orig_skipped: Value,
    has_projection: bool,
) LuaFailure!Value {
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    const n = value.raw_len(&ev.o, rows_tbl);
    try value.raw_set_str(&ev.o, ev.arena, out, "rows", value.table_value(rows_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(n));
    try value.raw_set_str(&ev.o, ev.arena, out, "total", value.int_value(n));
    try value.raw_set_str(&ev.o, ev.arena, out, "more", orig_more);
    var seen_files: std.hash_map.String(void) = .empty;
    const paths_tbl = try value.new_table(&ev.o, ev.arena, 0, .array);
    var pi: i64 = 0;
    var ri: i64 = 1;
    while (ri <= n) : (ri += 1) {
        const row = value.raw_get(&ev.o, rows_tbl, value.int_value(ri));
        if (row.kind != .table) continue;
        const pv = value.raw_get_str(&ev.o, row.u.t, "path");
        if (pv.kind == .string) {
            const ps = value.as_str(&ev.o, pv);
            const gop = try seen_files.getOrPut(ev.arena, try ev.arena.dupe(u8, ps));
            if (!gop.found_existing) {
                pi += 1;
                try value.raw_set(&ev.o, ev.arena, paths_tbl, value.int_value(pi), pv);
            }
        }
    }
    try value.raw_set_str(&ev.o, ev.arena, out, "paths", value.table_value(paths_tbl));
    const totals = try value.new_table(&ev.o, ev.arena, 0, .object);
    try value.raw_set_str(&ev.o, ev.arena, totals, "rows", value.int_value(n));
    try value.raw_set_str(&ev.o, ev.arena, totals, "files", value.int_value(pi));
    if (orig_totals.kind == .table) {
        const orig_r = value.raw_get_str(&ev.o, orig_totals.u.t, "rows");
        const orig_f = value.raw_get_str(&ev.o, orig_totals.u.t, "files");
        const narrowed = (orig_r.kind == .int and orig_r.u.i > n) or (orig_f.kind == .int and orig_f.u.i > pi);
        if (orig_r.kind == .int and orig_r.u.i > n) {
            try value.raw_set_str(&ev.o, ev.arena, totals, "source_rows", orig_r);
        }
        if (!narrowed and orig_qid.kind == .string) {
            try value.raw_set_str(&ev.o, ev.arena, out, "qid", orig_qid);
        } else {
            try value.raw_set_str(&ev.o, ev.arena, out, "qid", try value.str_copy(&ev.o, ev.arena, ""));
        }
    } else if (orig_qid.kind == .string) {
        try value.raw_set_str(&ev.o, ev.arena, out, "qid", orig_qid);
    } else {
        try value.raw_set_str(&ev.o, ev.arena, out, "qid", try value.str_copy(&ev.o, ev.arena, ""));
    }
    try value.raw_set_str(&ev.o, ev.arena, out, "totals", value.table_value(totals));
    // Render bounded edit-ready .text with line#tag whenever rows include line + text.
    var txt: std.Io.Writer.Allocating = .init(ev.arena);
    const w = &txt.writer;
    if (n > 0 and pi == 0) {
        w.print("summary: grep ({d} rows)\n", .{n}) catch return error.OutOfMemory;
    } else {
        w.print("summary: grep ({d} rows in {d} files)\n", .{ n, pi }) catch return error.OutOfMemory;
    }
    const show_max: i64 = @min(n, 50);
    var si: i64 = 1;
    while (si <= show_max) : (si += 1) {
        const row = value.raw_get(&ev.o, rows_tbl, value.int_value(si));
        if (row.kind != .table) continue;
        const pv = value.raw_get_str(&ev.o, row.u.t, "path");
        const lv = value.raw_get_str(&ev.o, row.u.t, "line");
        const tv = value.raw_get_str(&ev.o, row.u.t, "text");
        const ps = if (pv.kind == .string) value.as_str(&ev.o, pv) else "";
        if (lv.kind == .int and tv.kind == .string) {
            const ts = value.as_str(&ev.o, tv);
            const tag = model_text.line_tag(ts);
            if (ps.len > 0) {
                w.print("  {s}:{d}#{s}", .{ ps, lv.u.i, &tag }) catch return error.OutOfMemory;
            } else {
                w.print("  {d}#{s}", .{ lv.u.i, &tag }) catch return error.OutOfMemory;
            }
            if (has_projection) {
                var extra_first = true;
                var it: @import("../lua/json.zig").Entries = .{};
                while (it.next(&ev.o, row.u.t)) |entry| {
                    if (entry.k.kind != .string) continue;
                    const k = value.as_str(&ev.o, entry.k);
                    const BaseCol = enum { path, line, text };
                    if (std.meta.stringToEnum(BaseCol, k) != null) continue;
                    w.writeAll(if (extra_first) " [" else ", ") catch return error.OutOfMemory;
                    extra_first = false;
                    var num_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                    const vs = value.basic_tostring(&ev.o, &num_buf, entry.v);
                    w.print("{s}={s}", .{ k, vs }) catch return error.OutOfMemory;
                }
                if (!extra_first) w.writeByte(']') catch return error.OutOfMemory;
            }
            w.print("\t{s}\n", .{ts}) catch return error.OutOfMemory;
        } else {
            // Render all present selected columns cleanly instead of dropping non-path/line/text fields.
            w.writeAll("  ") catch return error.OutOfMemory;
            var first_col = true;
            var it: @import("../lua/json.zig").Entries = .{};
            while (it.next(&ev.o, row.u.t)) |entry| {
                if (entry.k.kind != .string) continue;
                if (!first_col) w.writeAll(", ") catch return error.OutOfMemory;
                first_col = false;
                const k = value.as_str(&ev.o, entry.k);
                var num_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                const vs = value.basic_tostring(&ev.o, &num_buf, entry.v);
                w.print("{s}={s}", .{ k, vs }) catch return error.OutOfMemory;
            }
            w.writeByte('\n') catch return error.OutOfMemory;
        }
    }
    if (orig_skipped.kind == .table) {
        try value.raw_set_str(&ev.o, ev.arena, out, "skipped", orig_skipped);
        const note = value.raw_get_str(&ev.o, orig_skipped.u.t, "text");
        if (note.kind == .string) {
            w.print("{s}\n", .{value.as_str(&ev.o, note)}) catch return error.OutOfMemory;
        }
    }
    try value.raw_set_str(&ev.o, ev.arena, out, "text", try value.str_copy(&ev.o, ev.arena, txt.written()));
    ev.o.tables.items(.meta)[@backingInt(out)] = .text;
    return value.table_value(out);
}

fn wrap_sql_rows_as_collection(
    ev: *Eval,
    rows_tbl: TableId,
    orig_columns: Value,
    orig_more: Value,
    post_steps: []const ChainStep,
) LuaFailure!Value {
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    const n = value.raw_len(&ev.o, rows_tbl);
    try value.raw_set_str(&ev.o, ev.arena, out, "rows", value.table_value(rows_tbl));
    try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(n));
    try value.raw_set_str(&ev.o, ev.arena, out, "total", value.int_value(n));
    try value.raw_set_str(&ev.o, ev.arena, out, "more", orig_more);

    var eff_cols: Value = orig_columns;
    for (post_steps) |step| {
        if (step.method == .select and step.args.len >= 1 and step.args[0].kind == .table) {
            eff_cols = step.args[0];
        }
    }
    if (eff_cols.kind == .table) {
        try value.raw_set_str(&ev.o, ev.arena, out, "columns", eff_cols);
    }

    var txt: std.Io.Writer.Allocating = .init(ev.arena);
    const w = &txt.writer;
    w.print("summary: db ({d} rows)\n", .{n}) catch return error.OutOfMemory;
    const show_max: i64 = @min(n, 50);
    var si: i64 = 1;
    while (si <= show_max) : (si += 1) {
        const row = value.raw_get(&ev.o, rows_tbl, value.int_value(si));
        if (row.kind != .table) continue;
        w.writeAll("  ") catch return error.OutOfMemory;
        var first_col = true;
        var it: @import("../lua/json.zig").Entries = .{};
        while (it.next(&ev.o, row.u.t)) |entry| {
            if (entry.k.kind != .string) continue;
            if (!first_col) w.writeAll(", ") catch return error.OutOfMemory;
            first_col = false;
            const k = value.as_str(&ev.o, entry.k);
            var num_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            const vs = value.basic_tostring(&ev.o, &num_buf, entry.v);
            w.print("{s}={s}", .{ k, vs }) catch return error.OutOfMemory;
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    }
    try value.raw_set_str(&ev.o, ev.arena, out, "text", try value.str_copy(&ev.o, ev.arena, txt.written()));
    ev.o.tables.items(.meta)[@backingInt(out)] = .text;
    return value.table_value(out);
}

fn is_pushable_agg_spec(ev: *const Eval, spec_t: TableId, is_sql: bool) bool {
    var count: usize = 0;
    var k = NIL;
    for (0..32) |_| {
        const e = value.table_next(&ev.o, spec_t, k) orelse return false;
        if (e.k.kind == .nil) break;
        k = e.k;
        if (e.k.kind != .string or e.v.kind != .string) return false;
        const expr = std.mem.trim(u8, value.as_str(&ev.o, e.v), " \t");
        if (std.mem.eql(u8, expr, "count") or std.mem.eql(u8, expr, "count(*)")) {
            count += 1;
            continue;
        }
        const open_p = std.mem.findScalar(u8, expr, '(') orelse return false;
        if (expr[expr.len - 1] != ')') return false;
        const op_s = std.mem.trim(u8, expr[0..open_p], " \t");
        const col_s = std.mem.trim(u8, expr[open_p + 1 .. expr.len - 1], " \t");
        const PushAgg = enum {
            count,
            count_if,
            count_distinct,
            count_distinct_if,
            sum,
            avg,
            min,
            max,
            first,
            collect,
            collect_distinct,
        };
        const push_op = std.meta.stringToEnum(PushAgg, op_s) orelse return false;
        if (is_sql) {
            switch (push_op) {
                .count, .sum, .avg, .min, .max => {},
                .count_if,
                .count_distinct,
                .count_distinct_if,
                .first,
                .collect,
                .collect_distinct,
                => return false,
            }
        }
        if (push_op == .count_if) {
            const parsed = data_helpers.parse_count_if_expr(col_s) orelse return false;
            if (parsed.field.len == 0 or std.mem.findScalar(u8, parsed.field, '.') != null) return false;
        } else if (push_op == .count_distinct_if) {
            const cm = std.mem.findScalar(u8, col_s, ',') orelse return false;
            const base_col = std.mem.trim(u8, col_s[0..cm], " \t");
            const cond_s = std.mem.trim(u8, col_s[cm + 1 ..], " \t");
            if (base_col.len == 0 or std.mem.findScalar(u8, base_col, '.') != null) return false;
            const parsed = data_helpers.parse_count_if_expr(cond_s) orelse return false;
            if (parsed.field.len == 0 or std.mem.findScalar(u8, parsed.field, '.') != null) return false;
        } else if (push_op == .collect or push_op == .collect_distinct) {
            const base_col = if (std.mem.findScalar(u8, col_s, ',')) |cm| blk: {
                const lim_s = std.mem.trim(u8, col_s[cm + 1 ..], " \t");
                _ = std.fmt.parseInt(u32, lim_s, 10) catch return false;
                break :blk std.mem.trim(u8, col_s[0..cm], " \t");
            } else col_s;
            if (base_col.len == 0 or std.mem.findScalar(u8, base_col, '.') != null) return false;
        } else {
            if (col_s.len == 0 or std.mem.findScalar(u8, col_s, '.') != null) return false;
        }
        count += 1;
    }
    return count > 0;
}

fn try_push_agg(ev: *Eval, fields: TableId, args: []const Value, is_sql: bool) LuaFailure!bool {
    const a0 = if (args.len > 0) args[0] else NIL;
    const a1 = if (args.len > 1) args[1] else NIL;
    const multi_group = a0.kind == .table and a1.kind == .table;
    const ungrouped = a0.kind == .table and !multi_group;
    const group_v = if (ungrouped) NIL else a0;
    const spec_v = if (ungrouped) a0 else a1;
    const raw_order = if (ungrouped) a1 else (if (args.len > 2) args[2] else NIL);
    const order_v = data_helpers.agg_order_value(ev, raw_order) orelse return false;

    if (spec_v.kind != .table) return false;
    if (!is_pushable_agg_spec(ev, spec_v.u.t, is_sql)) return false;
    if (group_v.kind == .string) {
        const gs = value.as_str(&ev.o, group_v);
        if (gs.len == 0 or std.mem.findScalar(u8, gs, '.') != null) return false;
    } else if (group_v.kind == .table) {
        const gn = value.raw_len(&ev.o, group_v.u.t);
        if (gn <= 0 or gn > 16) return false;
        var gi: i64 = 1;
        while (gi <= gn) : (gi += 1) {
            const gv = value.raw_get(&ev.o, group_v.u.t, value.int_value(gi));
            if (gv.kind != .string) return false;
            const gs = value.as_str(&ev.o, gv);
            if (gs.len == 0 or std.mem.findScalar(u8, gs, '.') != null) return false;
        }
        // A named group beside the listed ones ({pkg = fn, "callee"}) is computed in memory.
        const last = value.table_next(&ev.o, group_v.u.t, value.int_value(gn)) orelse return false;
        if (last.k.kind != .nil) return false;
    } else if (group_v.kind != .nil) {
        return false;
    }

    if (order_v.kind == .table) {
        const on = value.raw_len(&ev.o, order_v.u.t);
        if (on <= 0 or on > 16) return false;
        var oi: i64 = 1;
        while (oi <= on) : (oi += 1) {
            const ov = value.raw_get(&ev.o, order_v.u.t, value.int_value(oi));
            if (ov.kind != .string or value.as_str(&ev.o, ov).len == 0) return false;
        }
    } else if (order_v.kind != .nil and order_v.kind != .string) {
        return false;
    }

    if (group_v.kind != .nil) {
        const gcopy = if (group_v.kind == .table) blk: {
            const sub = try value.new_table(&ev.o, ev.arena, 0, .array);
            try deep_copy_into(ev, sub, group_v.u.t, 0);
            break :blk value.table_value(sub);
        } else group_v;
        try value.raw_set_str(&ev.o, ev.arena, fields, "group", gcopy);
    }
    const scopy = try value.new_table(&ev.o, ev.arena, 0, .object);
    try deep_copy_into(ev, scopy, spec_v.u.t, 0);
    try value.raw_set_str(&ev.o, ev.arena, fields, "agg", value.table_value(scopy));
    if (order_v.kind == .string) {
        try value.raw_set_str(&ev.o, ev.arena, fields, "order", order_v);
    } else if (order_v.kind == .table) {
        const ocopy = try value.new_table(&ev.o, ev.arena, 0, .array);
        try deep_copy_into(ev, ocopy, order_v.u.t, 0);
        try value.raw_set_str(&ev.o, ev.arena, fields, "order", value.table_value(ocopy));
    }
    return true;
}

fn ensure_tabular_fields(ev: *Eval, tbl: TableId) LuaFailure!void {
    if (value.raw_get_str(&ev.o, tbl, "rows").kind == .nil) {
        const empty = try value.new_table(&ev.o, ev.arena, 0, .array);
        try value.raw_set_str(&ev.o, ev.arena, tbl, "rows", value.table_value(empty));
    }
    if (value.raw_get_str(&ev.o, tbl, "count").kind == .nil) {
        const rows = value.raw_get_str(&ev.o, tbl, "rows");
        const n: i64 = if (rows.kind == .table) value.raw_len(&ev.o, rows.u.t) else 0;
        try value.raw_set_str(&ev.o, ev.arena, tbl, "count", value.int_value(n));
    }
    if (value.raw_get_str(&ev.o, tbl, "total").kind == .nil) {
        try value.raw_set_str(&ev.o, ev.arena, tbl, "total", value.raw_get_str(&ev.o, tbl, "count"));
    }
    if (value.raw_get_str(&ev.o, tbl, "more").kind == .nil) {
        try value.raw_set_str(&ev.o, ev.arena, tbl, "more", value.bool_value(false));
    }
}
/// Columns that a filter computes and that a default row does not print.
const DerivedColumn = enum {
    dir,
    name,
    leaf,
    receiver,
    is_external,
    resolved_path,
    kind,
    ignored,
    depth,
};

/// Lets a callback read the derived columns of the rows in `tbl`: `r.leaf` has the value that
/// `:where{leaf=...}` compares. The rows print as before, because no key is added to them. The
/// `resolved_path` and `test_block` of a row move from their hidden keys to the metatable: one
/// for each pair of values.
pub fn add_derived_columns(ev: *Eval, tbl: TableId, helper: helpers.Helper) LuaFailure!void {
    const rows = value.raw_get_str(&ev.o, tbl, "rows");
    if (rows.kind != .table) return;
    const count = value.raw_len(&ev.o, rows.u.t);
    if (count == 0) return;
    const index = try lib.builtin(ev, "__index", derived_index);
    const hidden_key = repo_query.HIDDEN_PATH_KEY;
    const block_key = repo_query.HIDDEN_BLOCK_KEY;
    // One group for each `test_block`: not known, false, true.
    var bare: [3]TableId = undefined;
    var by_path: [3]TableId = undefined;
    for (&bare, &by_path, 0..) |*mt, *group, state| {
        mt.* = try derived_metatable(ev, index, state, helper);
        group.* = try value.new_table(&ev.o, ev.arena, 0, .none);
    }
    var i: i64 = 1;
    while (i <= count) : (i += 1) {
        const row = value.raw_get(&ev.o, rows.u.t, value.int_value(i));
        if (row.kind != .table) continue;
        const import = value.raw_get_str(&ev.o, row.u.t, hidden_key);
        if (import.kind != .nil) try value.raw_set_str(&ev.o, ev.arena, row.u.t, hidden_key, NIL);
        const block = value.raw_get_str(&ev.o, row.u.t, block_key);
        if (block.kind != .nil) try value.raw_set_str(&ev.o, ev.arena, row.u.t, block_key, NIL);
        if (value.raw_get_str(&ev.o, row.u.t, "path").kind != .string) continue;
        const state: usize = if (block.kind != .bool) 0 else if (block.u.b) 2 else 1;
        var row_mt = bare[state];
        if (import.kind == .string) {
            const known = value.raw_get(&ev.o, by_path[state], import);
            if (known.kind == .table) {
                row_mt = known.u.t;
            } else {
                row_mt = try derived_metatable(ev, index, state, helper);
                try value.raw_set_str(&ev.o, ev.arena, row_mt, hidden_key, import);
                const entry = value.table_value(row_mt);
                try value.raw_set(&ev.o, ev.arena, by_path[state], import, entry);
            }
        }
        ev.o.tables.items(.mt)[@backingInt(row.u.t)] = row_mt;
    }
}

/// `state` is the `test_block` of the rows: 0 not known, 1 false, 2 true.
fn derived_metatable(
    ev: *Eval,
    index: Value,
    state: usize,
    helper: helpers.Helper,
) LuaFailure!TableId {
    const mt = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, mt, "__index", index);
    try value.raw_set_str(&ev.o, ev.arena, mt, DEFINED_KEY, value.bool_value(false));
    if (helper == .symbols)
        try value.raw_set_str(&ev.o, ev.arena, mt, SYMBOL_KEY, value.bool_value(true));
    if (state > 0) {
        const block = value.bool_value(state == 2);
        try value.raw_set_str(&ev.o, ev.arena, mt, repo_query.HIDDEN_BLOCK_KEY, block);
    }
    return mt;
}

/// The `test_block` of a row; nil when no syntax tree gave the row.
fn row_block(ev: *Eval, row: TableId) Value {
    const own = value.raw_get_str(&ev.o, row, TestScope.COLUMN);
    if (own.kind != .nil) return own;
    const mt = ev.o.tables.items(.mt)[@backingInt(row)];
    // A script can call the metamethod on a table of its own.
    if (mt == .none) return NIL;
    return value.raw_get_str(&ev.o, mt, repo_query.HIDDEN_BLOCK_KEY);
}

/// In a derived metatable: false, or the metatable with the same values for a row with a column
/// that the script defined under a removed name.
const DEFINED_KEY = "_defined";
/// In the metatable of a symbols{} row: `test_block` is a column of it, also when not known.
const SYMBOL_KEY = "_symbol";

/// The script gave `row` a column under a removed name, and its value is nil: a read of it gives
/// nil, not the refusal of the removed name.
pub fn accept_defined_column(ev: *Eval, row: TableId) LuaFailure!void {
    const mt = ev.o.tables.items(.mt)[@backingInt(row)];
    if (mt == .none) return;
    const known = value.raw_get_str(&ev.o, mt, DEFINED_KEY);
    // Nil: a metatable of the script, or one that accepts the column already.
    if (known.kind == .nil) return;
    const accepts = if (known.kind == .table) known.u.t else made: {
        const index = try lib.builtin(ev, "__index", defined_index);
        const made = try value.new_table(&ev.o, ev.arena, 0, .none);
        try value.raw_set_str(&ev.o, ev.arena, made, "__index", index);
        for ([_][]const u8{
            repo_query.HIDDEN_BLOCK_KEY,
            repo_query.HIDDEN_PATH_KEY,
            SYMBOL_KEY,
        }) |key| {
            const held = value.raw_get_str(&ev.o, mt, key);
            if (held.kind != .nil) try value.raw_set_str(&ev.o, ev.arena, made, key, held);
        }
        try value.raw_set_str(&ev.o, ev.arena, mt, DEFINED_KEY, value.table_value(made));
        break :made made;
    };
    ev.o.tables.items(.mt)[@backingInt(row)] = accepts;
}

/// The key of the metatable of grep rows with the index of their result in `Store.grep_tests`.
pub const GREP_TESTS_KEY = "_tests";
/// In the metatable of a row made from other rows: the row that gives the columns it computes.
const LEFT_KEY = "_left";
/// The row of the other side of a join, and the name that its `test_block` has in this row.
const RIGHT_KEY = "_right";
const RIGHT_NAME_KEY = "_right_name";

/// Whether `test_block` is a column of `row`, also when its value is not known.
fn has_test_column(ev: *Eval, row: TableId) bool {
    var at = row;
    // Bounded: each step goes to a row that is older than the one before it.
    while (true) {
        if (value.raw_get_str(&ev.o, at, TestScope.COLUMN).kind != .nil) return true;
        const mt = ev.o.tables.items(.mt)[@backingInt(at)];
        if (mt == .none) return false;
        for ([_][]const u8{ GREP_TESTS_KEY, SYMBOL_KEY }) |key| {
            if (value.raw_get_str(&ev.o, mt, key).kind != .nil) return true;
        }
        const name = value.raw_get_str(&ev.o, mt, RIGHT_NAME_KEY);
        if (name.kind == .string and
            std.mem.eql(u8, value.as_str(&ev.o, name), TestScope.COLUMN)) return true;
        const left = value.raw_get_str(&ev.o, mt, LEFT_KEY);
        if (left.kind != .table) return false;
        at = left.u.t;
    }
}

/// Gives `row` the columns that `left` computes and `test_block` of `right` under `right_name`.
/// Nothing is computed before a read.
fn set_sources(
    ev: *Eval,
    row: TableId,
    left: TableId,
    right: TableId,
    right_name: []const u8,
) LuaFailure!void {
    const store: *Store = @ptrCast(@alignCast(ev.lazy_store orelse return));
    if (store.source_index.kind == .nil)
        store.source_index = try lib.builtin(ev, "__index", source_index);
    const mt = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, mt, "__index", store.source_index);
    if (left != .none)
        try value.raw_set_str(&ev.o, ev.arena, mt, LEFT_KEY, value.table_value(left));
    if (right != .none) {
        const name = try value.str_copy(&ev.o, ev.arena, right_name);
        try value.raw_set_str(&ev.o, ev.arena, mt, RIGHT_KEY, value.table_value(right));
        try value.raw_set_str(&ev.o, ev.arena, mt, RIGHT_NAME_KEY, name);
    }
    ev.o.tables.items(.mt)[@backingInt(row)] = mt;
}

fn source_index(ev: *Eval, args: []const Value, _: FuncId) LuaFailure![]const Value {
    const row = lib.arg(args, 0);
    const key = lib.arg(args, 1);
    if (row.kind != .table or key.kind != .string) return lib.ret1(ev, NIL);
    const mt = ev.o.tables.items(.mt)[@backingInt(row.u.t)];
    // A script can call the metamethod on a table of its own.
    if (mt == .none) return lib.ret1(ev, NIL);
    const right_name = value.raw_get_str(&ev.o, mt, RIGHT_NAME_KEY);
    if (right_name.kind == .string and
        std.mem.eql(u8, value.as_str(&ev.o, right_name), value.as_str(&ev.o, key)))
    {
        const right = value.raw_get_str(&ev.o, mt, RIGHT_KEY);
        const column = try value.str_copy(&ev.o, ev.arena, TestScope.COLUMN);
        return lib.ret1(ev, try eval.index_value(ev, right, column, null));
    }
    const left = value.raw_get_str(&ev.o, mt, LEFT_KEY);
    if (left.kind != .table) return lib.ret1(ev, NIL);
    // A key that the source row holds itself was a key of this row too: the script took it out.
    if (value.raw_get(&ev.o, left.u.t, key).kind != .nil) return lib.ret1(ev, NIL);
    return lib.ret1(ev, try eval.index_value(ev, left, key, null));
}

/// Gives the row of a join the columns that its two rows compute. `right_name` is the name of
/// `test_block` of the right row in the joined one; null: the join leaves that column out. With
/// `is_named` the script asked for the column by name, so its value is a key of the row now.
pub fn keep_joined_columns(
    ev: *Eval,
    row: TableId,
    left: ?TableId,
    right: ?TableId,
    right_name: ?[]const u8,
    is_named: bool,
) LuaFailure!void {
    const left_mt = if (left) |t| ev.o.tables.items(.mt)[@backingInt(t)] else .none;
    ev.o.tables.items(.mt)[@backingInt(row)] = left_mt;
    const name = right_name orelse return;
    const from = right orelse return;
    // A row with the column as a key of its own gave it to the joined row as each other key.
    if (ev.o.tables.items(.mt)[@backingInt(from)] == .none or !has_test_column(ev, from)) return;
    if (value.raw_get_str(&ev.o, row, name).kind != .nil) return;
    if (std.mem.eql(u8, name, TestScope.COLUMN)) {
        if (left) |t| if (has_test_column(ev, t)) return;
    }
    if (is_named) {
        const column = try value.str_copy(&ev.o, ev.arena, TestScope.COLUMN);
        const block = try eval.index_value(ev, value.table_value(from), column, null);
        if (block.kind != .nil) return value.raw_set_str(&ev.o, ev.arena, row, name, block);
    }
    try set_sources(ev, row, if (left_mt == .none) .none else left.?, from, name);
}

/// `copy` is a changed copy of `row`. When the change took the file or the line of the row away,
/// `test_block` of the copy still comes from `row`.
pub fn keep_test_column(ev: *Eval, copy: TableId, row: TableId) LuaFailure!void {
    if (ev.o.tables.items(.mt)[@backingInt(row)] == .none or !has_test_column(ev, row)) return;
    for ([_][]const u8{ "path", "line" }) |key| {
        const old = value.raw_get_str(&ev.o, row, key);
        if (value.raw_equal(&ev.o, old, value.raw_get_str(&ev.o, copy, key))) continue;
        return set_sources(ev, copy, row, .none, "");
    }
}

/// Adds to `out` the `test_block` of each row inside `v`: store() keeps keys alone, and a row that
/// load() gives back has no file or tree to ask.
pub fn stored_columns(
    ev: *Eval,
    v: Value,
    out: *std.ArrayList(eval.StoredColumn),
) LuaFailure!void {
    if (v.kind != .table) return;
    try eval.force_values_lazy(ev, &.{v});
    var seen: std.hash_map.Auto(TableId, void) = .empty;
    var pending: std.ArrayList(TableId) = .empty;
    try pending.append(ev.arena, v.u.t);
    try seen.put(ev.arena, v.u.t, {});
    var not_known: u32 = 0;
    while (pending.pop()) |table| {
        // The encoder refuses a value with more tables.
        if (seen.count() > STORED_TABLES_MAX) return;
        var entries: json.Entries = .{};
        while (entries.next(&ev.o, table)) |entry| {
            if (entry.v.kind != .table) continue;
            const found = try seen.getOrPut(ev.arena, entry.v.u.t);
            if (!found.found_existing) try pending.append(ev.arena, entry.v.u.t);
        }
        const mt = ev.o.tables.items(.mt)[@backingInt(table)];
        if (mt == .none) continue;
        const right_name = value.raw_get_str(&ev.o, mt, RIGHT_NAME_KEY);
        if (right_name.kind == .string) try add_stored(ev, table, right_name, out);
        if (!has_test_column(ev, table)) continue;
        const column = try value.str_copy(&ev.o, ev.arena, TestScope.COLUMN);
        try add_stored(ev, table, column, out);
        // The read of a grep row gives its own note.
        if (value.raw_get_str(&ev.o, mt, DEFINED_KEY).kind != .nil and
            row_block(ev, table).kind == .nil) not_known += 1;
    }
    const store: *Store = @ptrCast(@alignCast(ev.lazy_store orelse return));
    const note = (store.callbacks orelse return).note orelse return;
    if (not_known > 0) try note(ev, try ev.arena.print(
        TestScope.NOT_KNOWN ++ " for {d} rows: no syntax tree describes their files",
        .{not_known},
    ));
}

const STORED_TABLES_MAX: u32 = json.NODES_MAX * 4;

fn add_stored(
    ev: *Eval,
    row: TableId,
    key: Value,
    out: *std.ArrayList(eval.StoredColumn),
) LuaFailure!void {
    if (value.raw_get(&ev.o, row, key).kind != .nil) return;
    const block = try eval.index_value(ev, value.table_value(row), key, null);
    if (block.kind == .nil) return;
    for (out.items[out.items.len -| 1..]) |last| {
        if (last.row == row and value.raw_equal(&ev.o, last.key, key)) return;
    }
    try out.append(ev.arena, .{ .row = row, .key = key, .value = block });
}

fn derived_index(ev: *Eval, args: []const Value, func: FuncId) LuaFailure![]const Value {
    const row = lib.arg(args, 0);
    const key = lib.arg(args, 1);
    if (row.kind == .table and key.kind == .string) {
        // A nil here would keep or drop every row of a callback.
        if (TestScope.RemovedColumn.of(value.as_str(&ev.o, key))) |removed| {
            const has_block = value.raw_get_str(&ev.o, row.u.t, "ext").kind == .nil;
            return eval.throw(ev, removed.next_step(has_block));
        }
    }
    return defined_index(ev, args, func);
}

fn defined_index(ev: *Eval, args: []const Value, _: FuncId) LuaFailure![]const Value {
    const row = lib.arg(args, 0);
    const key = lib.arg(args, 1);
    if (row.kind != .table or key.kind != .string) return lib.ret1(ev, NIL);
    const name = value.as_str(&ev.o, key);
    if (std.mem.eql(u8, name, TestScope.COLUMN)) return lib.ret1(ev, row_block(ev, row.u.t));
    const column = std.meta.stringToEnum(DerivedColumn, name) orelse return lib.ret1(ev, NIL);
    // Only a files{} row has `ext`; the name of another row is not the name of its file.
    if (column == .name and value.raw_get_str(&ev.o, row.u.t, "ext").kind == .nil)
        return lib.ret1(ev, NIL);
    if (column == .kind or column == .ignored or column == .depth) {
        // A row of a query that names one of these columns has all of them as keys. Any other
        // files{} row is a file that no rule ignores.
        if (value.raw_get_str(&ev.o, row.u.t, "ext").kind == .nil) return lib.ret1(ev, NIL);
        if (column == .ignored) return lib.ret1(ev, value.bool_value(false));
        if (column == .kind) return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, "file"));
        return eval.throw(ev, "files{}: this row has no `depth`. Give it in the call or in " ++
            "the filter: files{path=, depth=N} or :where{depth={le=N}}");
    }
    if (column == .resolved_path) {
        if (value.raw_get_str(&ev.o, row.u.t, "resolved_callee").kind != .string) {
            return lib.ret1(ev, NIL);
        }
        const mt = ev.o.tables.items(.mt)[@backingInt(row.u.t)];
        // A script can call this function on a table of its own.
        if (mt == .none) return lib.ret1(ev, NIL);
        return lib.ret1(ev, value.raw_get_str(&ev.o, mt, repo_query.HIDDEN_PATH_KEY));
    }
    const source = value.raw_get_str(&ev.o, row.u.t, switch (column) {
        .dir, .name => "path",
        .leaf, .receiver => "callee",
        .is_external => "resolved_callee",
        .resolved_path, .kind, .ignored, .depth => unreachable,
    });
    if (source.kind != .string) return lib.ret1(ev, NIL);
    const text = value.as_str(&ev.o, source);
    return lib.ret1(ev, switch (column) {
        .is_external => value.bool_value(repo_query.is_external_callee(text)),
        .resolved_path, .kind, .ignored, .depth => unreachable,
        .dir => try value.str_copy(&ev.o, ev.arena, repo_query.file_dir(text)),
        .name => try value.str_copy(&ev.o, ev.arena, std.fs.path.basename(text)),
        .leaf => try value.str_copy(&ev.o, ev.arena, repo_query.split_callee_parts(text).leaf),
        .receiver => try value.str_copy(
            &ev.o,
            ev.arena,
            repo_query.split_callee_parts(text).receiver,
        ),
    });
}

fn rows_of(ev: *const Eval, decoded: Value) ?TableId {
    if (decoded.kind != .table) return null;
    const r = value.raw_get_str(&ev.o, decoded.u.t, "rows");
    if (r.kind == .table) return r.u.t;
    return null;
}

fn adapt_result(ev: *Eval, decoded: Value, mode: AdaptMode) LuaFailure!Value {
    switch (mode) {
        .raw_source => return decoded,
        .rows_list, .agg_rows => {
            if (rows_of(ev, decoded)) |rt| {
                // Rows of a decoded result are a list as those of a helper are.
                const ti = @backingInt(rt);
                const tag = &ev.o.tables.items(.meta)[ti];
                if (tag.* == .none) tag.* = .array;
                const mv = value.raw_get_str(&ev.o, decoded.u.t, "more");
                if (value.truthy(mv)) ev.o.tables.items(.more)[ti] = true;
                const tv = value.raw_get_str(&ev.o, decoded.u.t, "total");
                if (tv.kind == .int and tv.u.i >= 0 and tag.* == .array) {
                    value.set_array_total(&ev.o, rt, tv.u.i);
                }
                return value.table_value(rt);
            }
            return value.table_value(try value.new_table(&ev.o, ev.arena, 0, .array));
        },
        .pluck => |col| {
            const out = try value.new_table(&ev.o, ev.arena, 0, .array);
            const rt = rows_of(ev, decoded) orelse return value.table_value(out);
            const n = value.raw_len(&ev.o, rt);
            var out_i: i64 = 1;
            var i: i64 = 1;
            while (i <= n) : (i += 1) {
                const row = value.raw_get(&ev.o, rt, value.int_value(i));
                if (row.kind != .table) continue;
                const v = value.raw_get_str(&ev.o, row.u.t, col);
                if (v.kind == .nil) continue;
                try value.raw_set(&ev.o, ev.arena, out, value.int_value(out_i), v);
                out_i += 1;
            }
            return value.table_value(out);
        },
        .top_pairs => |col| {
            const out = try value.new_table(&ev.o, ev.arena, 0, .array);
            const rt = rows_of(ev, decoded) orelse return value.table_value(out);
            const n = value.raw_len(&ev.o, rt);
            var out_i: i64 = 1;
            var i: i64 = 1;
            while (i <= n) : (i += 1) {
                const row = value.raw_get(&ev.o, rt, value.int_value(i));
                if (row.kind != .table) continue;
                const pair = try value.new_table(&ev.o, ev.arena, 2, .object);
                try value.raw_set_str(&ev.o, ev.arena, pair, "key", value.raw_get_str(&ev.o, row.u.t, col));
                try value.raw_set_str(&ev.o, ev.arena, pair, "count", value.raw_get_str(&ev.o, row.u.t, "count"));
                try value.raw_set(&ev.o, ev.arena, out, value.int_value(out_i), value.table_value(pair));
                out_i += 1;
            }
            return value.table_value(out);
        },
        .scalar_count => {
            const rt = rows_of(ev, decoded) orelse return value.int_value(0);
            const row = value.raw_get(&ev.o, rt, value.int_value(1));
            if (row.kind != .table) return value.int_value(0);
            const cv = value.raw_get_str(&ev.o, row.u.t, "c");
            return if (cv.kind == .int or cv.kind == .float) cv else value.int_value(0);
        },
        .scalar_sum => {
            const rt = rows_of(ev, decoded) orelse return value.int_value(0);
            const row = value.raw_get(&ev.o, rt, value.int_value(1));
            if (row.kind != .table) return value.int_value(0);
            const sv = value.raw_get_str(&ev.o, row.u.t, "s");
            return if (sv.kind == .int or sv.kind == .float) sv else value.int_value(0);
        },
        .first_row => {
            const rt = rows_of(ev, decoded) orelse return NIL;
            return value.raw_get(&ev.o, rt, value.int_value(1));
        },
        .any_bool => {
            const rt = rows_of(ev, decoded) orelse return value.bool_value(false);
            return value.bool_value(value.raw_len(&ev.o, rt) > 0);
        },
        .none_bool => {
            const rt = rows_of(ev, decoded) orelse return value.bool_value(true);
            return value.bool_value(value.raw_len(&ev.o, rt) == 0);
        },
    }
}

fn run_post_step(ev: *Eval, recv: Value, method_name: []const u8, args: []const Value) LuaFailure!Value {
    const fn_val: Value = blk: {
        if (data_helpers.list_methods(ev)) |methods| {
            const m = value.raw_get_str(&ev.o, methods, method_name);
            if (m.kind == .function) break :blk m;
        }
        break :blk value.raw_get_str(&ev.o, ev.globals, method_name);
    };
    if (fn_val.kind != .function) return recv;
    const call_args = try ev.arena.alloc(Value, 1 + args.len);
    call_args[0] = recv;
    for (args, 0..) |a, i| call_args[1 + i] = a;
    const res = try eval.call_value(ev, fn_val, call_args);
    return if (res.len > 0) res[0] else NIL;
}

fn swap_table_into(ev: *Eval, dst: TableId, src: TableId) void {
    const di = @backingInt(dst);
    const si = @backingInt(src);
    if (di == si) {
        ev.o.tables.items(.lazy_plan)[di] = 0;
        return;
    }
    ev.o.tables.items(.arr)[di] = ev.o.tables.items(.arr)[si];
    ev.o.tables.items(.keys)[di] = ev.o.tables.items(.keys)[si];
    ev.o.tables.items(.vals)[di] = ev.o.tables.items(.vals)[si];
    ev.o.tables.items(.index)[di] = ev.o.tables.items(.index)[si];
    ev.o.tables.items(.meta)[di] = ev.o.tables.items(.meta)[si];
    ev.o.tables.items(.result)[di] = ev.o.tables.items(.result)[si];
    ev.o.tables.items(.soft_error)[di] = ev.o.tables.items(.soft_error)[si];
    ev.o.tables.items(.mt)[di] = ev.o.tables.items(.mt)[si];
    ev.o.tables.items(.text_key)[di] = ev.o.tables.items(.text_key)[si];
    ev.o.tables.items(.handle)[di] = ev.o.tables.items(.handle)[si];
    ev.o.tables.items(.lazy_plan)[di] = 0;
    ev.o.tables.items(.more)[di] = ev.o.tables.items(.more)[si];

    ev.o.tables.items(.arr)[si] = .empty;
    ev.o.tables.items(.keys)[si] = .empty;
    ev.o.tables.items(.vals)[si] = .empty;
    ev.o.tables.items(.index)[si] = .empty;
    ev.o.tables.items(.lazy_plan)[si] = 0;
    ev.o.tables.items(.soft_error)[si] = false;
    ev.o.tables.items(.more)[si] = false;
    ev.o.tables.items(.handle)[si] = 0;
}

fn split_batch_texts(arena: Allocator, full_text: []const u8, count: usize) Allocator.Error![][]const u8 {
    const out = try arena.alloc([]const u8, count);
    @memset(out, "");
    var pos: usize = 0;
    for (0..count) |i| {
        const hdr = try std.fmt.allocPrint(arena, "=== q{d} ===\n", .{i + 1});
        const start_hdr = std.mem.findPos(u8, full_text, pos, hdr) orelse break;
        const body_start = start_hdr + hdr.len;
        const body_end = if (i + 1 < count) blk: {
            const next_hdr = try std.fmt.allocPrint(arena, "\n=== q{d} ===\n", .{i + 2});
            break :blk std.mem.findPos(u8, full_text, body_start, next_hdr) orelse full_text.len;
        } else full_text.len;
        out[i] = full_text[body_start..body_end];
        pos = body_end;
    }
    return out;
}
