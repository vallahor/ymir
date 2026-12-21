//! Imperative pipeline fusion engine for compiled codemode data-helper chains (`ir.Tag.pipe`).
//!
//! Runs chains like `xs:filter(p):map(k):take(n)`, `xs:filter(p):sort_by(k, "desc"):take(n)`,
//! `xs:filter(p):count()`, `xs:filter(p):first()`, and `str:filter(ops):take(n)` in a single
//! imperative Zig pass with zero intermediate tables, early exit on `take`/`first`, bounded
//! top-K heap on `sort_by:take`, and zero-copy byte matching on string lines.
//!
//! Returning `null` falls back seamlessly to the VM's unfused call loop whenever any stage uses
//! a Lua callback, raw field shadowing, custom metatable, override, or unsupported helper form.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const ir = @import("../lua/ir.zig");
const meta = @import("../lua/meta.zig");
const table_meta = @import("../lua/table_meta.zig");
const dh = @import("data_helpers.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const NIL = value.NIL;
const Error = value.Error;

const TopEntry = struct {
    entry: dh.Entry,
    seq: u32,
};

fn top_better(order: dh.Order, a: TopEntry, b: TopEntry) bool {
    if (dh.entry_less(order, a.entry, b.entry)) return true;
    if (dh.entry_less(order, b.entry, a.entry)) return false;
    return a.seq < b.seq;
}

/// Max-heap comparator: returns true when `a` is WORSE than `b`, so the worst kept item stays at
/// index 0 for O(1) rejection of incoming items.
fn top_worse(order: dh.Order, a: TopEntry, b: TopEntry) bool {
    return top_better(order, b, a);
}

fn heap_sift_up(items: []TopEntry, order: dh.Order, start: usize) void {
    var i = start;
    while (i > 0) {
        const p = (i - 1) / 2;
        if (!top_worse(order, items[i], items[p])) break;
        std.mem.swap(TopEntry, &items[i], &items[p]);
        i = p;
    }
}

fn heap_sift_down(items: []TopEntry, order: dh.Order, start: usize) void {
    var i = start;
    const len = items.len;
    while (true) {
        const left = i * 2 + 1;
        if (left >= len) break;
        const right = left + 1;
        var worst = left;
        if (right < len and top_worse(order, items[right], items[left])) worst = right;
        if (!top_worse(order, items[worst], items[i])) break;
        std.mem.swap(TopEntry, &items[i], &items[worst]);
        i = worst;
    }
}

fn stage_to_helper(s: ir.PipeStage) dh.Helper {
    return switch (s) {
        .where => .where,
        .filter => .filter,
        .map => .map,
        .take => .take,
        .first => .first,
        .count => .count,
        .sort_by => .sort_by,
        .count_by => .count_by,
        .uniq => .uniq,
        .sum => .sum,
        .stats => .stats,
        .join => .join,
    };
}

fn is_builtin_fn(ev: *const Eval, fv: Value, helper: dh.Helper) bool {
    if (fv.kind != .function) return false;
    const n = ev.o.funcs.items(.native)[@backingInt(fv.u.func)];
    if (n == .none) return false;
    const native_fn = ev.o.natives.items(.builtin)[@backingInt(n)];
    return native_fn == dh.BUILTINS[@backingInt(helper)];
}

fn parse_selector_pure(
    ev: *Eval,
    args: []const Value,
    helper: dh.Helper,
    optional: bool,
) Error!?dh.Selector {
    const v = if (args.len > 0) args[0] else NIL;
    switch (v.kind) {
        .string, .int => return try dh.selector_arg(ev, args, 0, helper, optional),
        .nil => return if (optional) .identity else null,
        else => return null,
    }
}

fn parse_predicate_pure(
    ev: *Eval,
    args: []const Value,
    helper: dh.Helper,
    optional: bool,
) Error!?dh.Predicate {
    const v = if (args.len > 0) args[0] else NIL;
    switch (v.kind) {
        .table => return .{ .pattern = v.u.t },
        .string => return try dh.predicate_arg(ev, args, 0, helper, optional),
        .nil => return if (optional) .all else null,
        else => return null,
    }
}

const TakeSpec = struct {
    n: i64,
    offset: i64,
};

fn parse_take(args: []const Value) ?TakeSpec {
    if (args.len == 0 or args[0].kind != .int) return null;
    const n = args[0].u.i;
    if (args.len < 2 or args[1].kind == .nil) return .{ .n = n, .offset = 1 };
    if (n < 0 or args[1].kind != .int or args[1].u.i < 1) return null;
    return .{ .n = n, .offset = args[1].u.i };
}

const PipeOrder = enum { asc, desc };

fn parse_order(ev: *const Eval, args: []const Value) ?bool {
    if (args.len < 2 or args[1].kind == .nil) return false;
    const v = args[1];
    return switch (v.kind) {
        .bool => v.u.b,
        .string => if (std.meta.stringToEnum(PipeOrder, value.as_str(&ev.o, v))) |o|
            o == .desc
        else
            null,
        else => null,
    };
}
fn parse_sort_pure(ev: *Eval, args: []const Value) Error!?struct { sel: dh.Selector, desc: bool } {
    var key_args_buf: [2]Value = .{ NIL, NIL };
    var neg_shorthand = false;
    const raw_key = if (args.len > 0) args[0] else NIL;
    if (raw_key.kind == .string) {
        const s = value.as_str(&ev.o, raw_key);
        if (s.len > 1 and s[0] == '-') {
            neg_shorthand = true;
            key_args_buf[0] = try value.str_copy(&ev.o, ev.arena, s[1..]);
        } else {
            key_args_buf[0] = raw_key;
        }
    } else {
        key_args_buf[0] = raw_key;
    }
    const sel = (try parse_selector_pure(ev, key_args_buf[0..1], .sort_by, true)) orelse return null;
    const desc = if (args.len < 2 or args[1].kind == .nil)
        neg_shorthand
    else
        (parse_order(ev, args) orelse return null);
    return .{ .sel = sel, .desc = desc };
}

const MidStage = union(enum) {
    filter: struct { pred: dh.CompiledPredicate, in_idx: i64 = 0 },
    map: struct { sel: dh.Selector, in_idx: i64 = 0 },
    uniq: struct { sel: dh.Selector, seen: TableId, in_idx: i64 = 0 },
    take: struct { offset: i64, limit: i64, seen: i64 = 0, taken: i64 = 0 },

    fn deinit(self: *MidStage) void {
        switch (self.*) {
            .filter => |*f| f.pred.deinit(),
            else => {},
        }
    }
};

const Sink = union(enum) {
    collect: struct { out: dh.Out, cap_hint: usize = 0 },
    count: struct { pred: dh.CompiledPredicate, hits: i64 = 0, in_idx: i64 = 0 },
    first: struct { pred: dh.CompiledPredicate, in_idx: i64 = 0 },
    sum: struct { sel: dh.Selector, summary: dh.NumericSummary = .{}, in_idx: i64 = 0 },
    stats: struct { sel: dh.Selector, summary: dh.NumericSummary = .{}, in_idx: i64 = 0 },
    join: struct { sep: Value, buf: std.ArrayList(u8) = .empty, written: i64 = 0 },
    count_by: struct {
        sel: dh.Selector,
        top: ?usize,
        seen: TableId,
        buckets: std.ArrayList(dh.Bucket) = .empty,
        in_idx: i64 = 0,
    },
    sort_by: struct {
        sel: dh.Selector,
        desc: bool,
        entries: std.ArrayList(dh.Entry) = .empty,
        in_idx: i64 = 0,
    },
    top_k: struct {
        sel: dh.Selector,
        desc: bool,
        k: usize,
        heap: std.ArrayList(TopEntry) = .empty,
        seq: u32 = 0,
        in_idx: i64 = 0,
    },
    take_tail: struct {
        want: usize,
        ring: []Value,
        head: usize = 0,
        count: usize = 0,
    },

    fn deinit(self: *Sink) void {
        switch (self.*) {
            .count => |*c| c.pred.deinit(),
            .first => |*f| f.pred.deinit(),
            else => {},
        }
    }
};

const SinkAction = union(enum) {
    keep_going,
    done: Value,
};

fn feed_sink(ev: *Eval, sink: *Sink, item: Value) Error!SinkAction {
    switch (sink.*) {
        .collect => |*c| {
            try dh.push(ev, &c.out, "pipe", item);
            return .keep_going;
        },
        .count => |*c| {
            c.in_idx += 1;
            if (try dh.matches_compiled(ev, &c.pred, item, c.in_idx)) c.hits += 1;
            return .keep_going;
        },
        .first => |*f| {
            f.in_idx += 1;
            if (f.pred == .all) {
                if (item.kind != .nil) return .{ .done = item };
            } else if (try dh.matches_compiled(ev, &f.pred, item, f.in_idx)) {
                return .{ .done = item };
            }
            return .keep_going;
        },
        .sum => |*s| {
            s.in_idx += 1;
            if (item.kind == .nil) return .keep_going;
            const v = try dh.select(ev, s.sel, item, s.in_idx);
            try add_number(ev, &s.summary, v, .sum, s.in_idx);
            return .keep_going;
        },
        .stats => |*s| {
            s.in_idx += 1;
            if (item.kind == .nil) return .keep_going;
            const v = try dh.select(ev, s.sel, item, s.in_idx);
            try add_number(ev, &s.summary, v, .stats, s.in_idx);
            return .keep_going;
        },
        .join => |*j| {
            if (item.kind == .nil) return .keep_going;
            const piece: Value = switch (item.kind) {
                .string => item,
                .int, .float => try meta.tostring_value(ev, item),
                .table => blk: {
                    if (ev.o.tables.items(.meta)[@backingInt(item.u.t)] == .text) {
                        break :blk try meta.tostring_value(ev, item);
                    }
                    const msg = try ev.arena.print(
                        "{s}: item {d} is table, not a string or number",
                        .{ dh.Helper.join.usage(), j.written + 1 },
                    );
                    return eval.throw_at_caller(ev, msg);
                },
                else => {
                    const msg = try ev.arena.print(
                        "{s}: item {d} is {s}, not a string or number",
                        .{ dh.Helper.join.usage(), j.written + 1, value.type_name(item) },
                    );
                    return eval.throw_at_caller(ev, msg);
                },
            };
            const sep = if (j.sep.kind == .string) value.as_str(&ev.o, j.sep) else "\n";
            const s = value.as_str(&ev.o, piece);
            const add_len = (if (j.written > 0) sep.len else 0) + s.len;
            if (j.buf.items.len + add_len > dh.JOIN_BYTES_MAX) {
                return eval.throw_at_caller(ev, "join: result exceeds 16 MiB");
            }
            if (j.written > 0) try j.buf.appendSlice(ev.arena, sep);
            try j.buf.appendSlice(ev.arena, s);
            j.written += 1;
            return .keep_going;
        },
        .count_by => |*cb| {
            cb.in_idx += 1;
            if (item.kind == .nil) return .keep_going;
            const raw = try dh.select(ev, cb.sel, item, cb.in_idx);
            const key = (try dh.stringify_group_key(ev, raw, "count_by", cb.in_idx)) orelse
                return .keep_going;
            const pos = value.raw_get(&ev.o, cb.seen, key);
            if (pos.kind == .int) {
                cb.buckets.items[@intCast(pos.u.i)].count += 1;
            } else {
                if (cb.buckets.items.len >= dh.ITEMS_MAX) {
                    return dh.too_many(ev, "count_by", @intCast(cb.buckets.items.len + 1));
                }
                const idx: i64 = @intCast(cb.buckets.items.len);
                try cb.buckets.append(ev.arena, .{ .key = key, .count = 1 });
                try value.raw_set(&ev.o, ev.arena, cb.seen, key, value.int_value(idx));
            }
            return .keep_going;
        },
        .sort_by => |*sb| {
            sb.in_idx += 1;
            if (item.kind == .nil) return .keep_going;
            const key = try dh.select(ev, sb.sel, item, sb.in_idx);
            try sb.entries.append(ev.arena, .{
                .key = key,
                .item = item,
                .class = dh.key_class(key),
            });
            return .keep_going;
        },
        .top_k => |*tk| {
            tk.in_idx += 1;
            if (item.kind == .nil or tk.k == 0) return .keep_going;
            const key = try dh.select(ev, tk.sel, item, tk.in_idx);
            const cand: TopEntry = .{
                .entry = .{ .key = key, .item = item, .class = dh.key_class(key) },
                .seq = tk.seq,
            };
            tk.seq += 1;
            const order: dh.Order = .{ .o = &ev.o, .desc = tk.desc };
            if (tk.heap.items.len < tk.k) {
                tk.heap.appendAssumeCapacity(cand);
                heap_sift_up(tk.heap.items, order, tk.heap.items.len - 1);
            } else if (top_better(order, cand, tk.heap.items[0])) {
                tk.heap.items[0] = cand;
                heap_sift_down(tk.heap.items, order, 0);
            }
            return .keep_going;
        },
        .take_tail => |*tt| {
            if (item.kind == .nil or tt.want == 0) return .keep_going;
            tt.ring[tt.head] = item;
            tt.head = (tt.head + 1) % tt.want;
            if (tt.count < tt.want) tt.count += 1;
            return .keep_going;
        },
    }
}

fn add_number(
    ev: *Eval,
    summary: *dh.NumericSummary,
    v: Value,
    helper: dh.Helper,
    idx: i64,
) Error!void {
    switch (v.kind) {
        .nil => return,
        .int => summary.add(v),
        .float => {
            if (dh.is_nan(v)) return;
            summary.add(v);
        },
        else => {
            const msg = try ev.arena.print(
                "{s}: item {d} is {s}, not a number",
                .{ helper.usage(), idx, value.type_name(v) },
            );
            return eval.throw_at_caller(ev, msg);
        },
    }
}

fn finish_sink(ev: *Eval, sink: *Sink) Error!Value {
    switch (sink.*) {
        .collect => |c| return value.table_value(c.out.t),
        .count => |c| return value.int_value(c.hits),
        .first => return NIL,
        .sum => |s| return s.summary.sum_value(),
        .stats => |s| {
            const out = try value.new_table(&ev.o, ev.arena, 0, .object);
            try value.raw_set_str(&ev.o, ev.arena, out, "count", value.int_value(s.summary.count));
            try value.raw_set_str(&ev.o, ev.arena, out, "sum", s.summary.sum_value());
            if (s.summary.count > 0) {
                try value.raw_set_str(&ev.o, ev.arena, out, "min", s.summary.min_val);
                try value.raw_set_str(&ev.o, ev.arena, out, "max", s.summary.max_val);
                const avg = s.summary.sum_f64() / @as(f64, @floatFromInt(s.summary.count));
                try value.raw_set_str(&ev.o, ev.arena, out, "avg", value.float_value(avg));
            }
            return value.table_value(out);
        },
        .join => |j| return value.str_copy(&ev.o, ev.arena, j.buf.items),
        .count_by => |*cb| {
            std.sort.block(dh.Bucket, cb.buckets.items, {}, dh.bucket_desc);
            const limit = if (cb.top) |t| @min(cb.buckets.items.len, t) else cb.buckets.items.len;
            var out = try dh.new_out_cap(ev, limit);
            const k_key = try value.str_copy(&ev.o, ev.arena, "key");
            const k_count = try value.str_copy(&ev.o, ev.arena, "count");
            for (cb.buckets.items[0..limit]) |bucket| {
                const row = try value.new_table(&ev.o, ev.arena, 0, .object);
                try value.raw_set(&ev.o, ev.arena, row, k_key, bucket.key);
                try value.raw_set(&ev.o, ev.arena, row, k_count, value.int_value(bucket.count));
                try dh.push(ev, &out, "count_by", value.table_value(row));
            }
            return value.table_value(out.t);
        },
        .sort_by => |*sb| {
            std.sort.block(
                dh.Entry,
                sb.entries.items,
                dh.Order{ .o = &ev.o, .desc = sb.desc },
                dh.entry_less,
            );
            var out = try dh.new_out_cap(ev, sb.entries.items.len);
            for (sb.entries.items) |entry| try dh.push(ev, &out, "sort_by", entry.item);
            return value.table_value(out.t);
        },
        .top_k => |*tk| {
            const order: dh.Order = .{ .o = &ev.o, .desc = tk.desc };
            std.sort.block(TopEntry, tk.heap.items, order, top_better);
            var out = try dh.new_out_cap(ev, tk.heap.items.len);
            for (tk.heap.items) |te| try dh.push(ev, &out, "take", te.entry.item);
            return value.table_value(out.t);
        },
        .take_tail => |tt| {
            var out = try dh.new_out_cap(ev, tt.count);
            if (tt.count == 0) return value.table_value(out.t);
            const start = if (tt.count < tt.want) 0 else tt.head;
            for (0..tt.count) |i| {
                try dh.push(ev, &out, "take", tt.ring[(start + i) % tt.want]);
            }
            return value.table_value(out.t);
        },
    }
}

/// Fused execution hook (`Eval.on_pipe`). Returns `null` whenever any guard declines so `eval.zig`
/// executes the exact unfused call sequence.
pub fn exec_pipe(
    ev: *Eval,
    base: Value,
    first_is_global: bool,
    first_callee: Value,
    stages: []const eval.PipeStageDesc,
    all_args: []const Value,
) Error!?Value {
    assert(stages.len >= 2 and stages.len <= ir.PIPE_STAGES_MAX);
    try eval.check_stop(ev, 0);

    if (value.is_soft_error(&ev.o, base)) return null;
    for (all_args) |a| {
        if (value.is_soft_error(&ev.o, a)) return null;
    }
    // 1. Verify runtime bindings are intact (no user override or raw field shadowing).
    const methods = dh.list_methods(ev) orelse return null;
    if (first_is_global) {
        if (!is_builtin_fn(ev, first_callee, stage_to_helper(stages[0].stage))) return null;
    } else {
        if (ev.on_table_method == null) return null;
        if (base.kind == .table) {
            if (eval.is_lazy_table(ev, base.u.t) or value.truthy(value.raw_get_str(&ev.o, base.u.t, "more"))) return null;
            if (meta.table_mt(ev, base.u.t) != .none) return null;
            const raw = value.raw_get_str(&ev.o, base.u.t, @tagName(stages[0].stage));
            if (raw.kind != .nil and
                (raw.kind == .function or meta.metamethod(ev, raw, .call).kind != .nil))
            {
                return null;
            }
        } else if (base.kind == .string) {
            if (ev.on_string_field == null) return null;
            if (stages[0].stage != .filter and stages[0].stage != .where and stages[0].stage != .take) return null;
            const st_name = @tagName(stages[0].stage);
            // User-defined `string.<name>` takes precedence over `on_string_field`.
            const str_lib = value.raw_get_str(&ev.o, ev.globals, "string");
            if (str_lib.kind == .table and
                value.raw_get_str(&ev.o, str_lib.u.t, st_name).kind != .nil)
            {
                return null;
            }
            // String methods dispatch through globals (`codemode.zig:text_method`).
            const gv = value.raw_get_str(&ev.o, ev.globals, st_name);
            if (!is_builtin_fn(ev, gv, stage_to_helper(stages[0].stage))) return null;
        } else {
            return null;
        }
    }
    const start_method_check: usize = if (first_is_global or base.kind == .string) 1 else 0;
    for (stages[start_method_check..]) |st| {
        const helper = stage_to_helper(st.stage);
        const mv = value.raw_get_str(&ev.o, methods, @tagName(st.stage));
        if (!is_builtin_fn(ev, mv, helper)) return null;
    }

    // Slice per-stage argument windows.
    var stage_args: [ir.PIPE_STAGES_MAX][]const Value = undefined;
    var off: usize = 0;
    for (stages, 0..) |st, i| {
        stage_args[i] = all_args[off .. off + st.arg_count];
        off += st.arg_count;
    }

    // 2. Inspect source: either a plain/unwrapped table OR a string with filter stage 0.
    const Source = union(enum) {
        table: struct { t: TableId, start: i64, end: i64 },
        string_lines: Value,
    };
    const source: Source = switch (base.kind) {
        .table => blk: {
            const t = try dh.unwrap_result(ev, base.u.t);
            // If `.text` tool result had no rows/items/lines list, fall back to standard path.
            if (t == base.u.t and
                ev.o.tables.items(.meta)[@backingInt(base.u.t)] == .text and
                value.raw_get(&ev.o, base.u.t, value.int_value(1)).kind == .nil)
            {
                return null;
            }
            if (meta.table_mt(ev, t) != .none) return null;
            const n = value.raw_len(&ev.o, t);
            if (n <= 0 or n > dh.ITEMS_MAX) return null;
            break :blk .{ .table = .{ .t = t, .start = 1, .end = n } };
        },
        .string => blk: {
            if (stages[0].stage != .filter and stages[0].stage != .where) return null;
            break :blk .{ .string_lines = base };
        },
        else => return null,
    };

    // 3. Plan middle stages + terminal sink (including fused sort_by + take => top_k).
    var mid: [ir.PIPE_STAGES_MAX]MidStage = undefined;
    var mid_len: usize = 0;
    defer for (mid[0..mid_len]) |*m| m.deinit();

    const last = stages.len - 1;
    var sink_start: usize = last;
    var fused_top_k = false;
    var top_k_take: TakeSpec = .{ .n = 0, .offset = 1 };
    if (stages.len >= 2 and
        stages[last - 1].stage == .sort_by and
        stages[last].stage == .take)
    {
        if (parse_take(stage_args[last])) |tk| {
            if (tk.n >= 0 and tk.offset == 1) {
                sink_start = last - 1;
                fused_top_k = true;
                top_k_take = tk;
            }
        }
    }

    // Check if the final stage itself is a streaming stage (collect sink).
    const last_is_collect = !fused_top_k and switch (stages[last].stage) {
        .where, .filter, .map, .uniq => true,
        .take => if (parse_take(stage_args[last])) |tk| tk.n >= 0 else false,
        else => false,
    };
    const mid_end = if (last_is_collect) stages.len else sink_start;

    var early_empty = false;
    var cap_hint: usize = 0;
    for (0..mid_end) |i| {
        if (ev.cs.top != .none) ev.cs.line = stages[i].line;
        const sargs = stage_args[i];
        switch (stages[i].stage) {
            .where, .filter => {
                const helper = stage_to_helper(stages[i].stage);
                const raw_pred = (try parse_predicate_pure(ev, sargs, helper, false)) orelse
                    return null;
                mid[mid_len] = .{ .filter = .{ .pred = try dh.compile_predicate(ev, raw_pred) } };
                mid_len += 1;
            },
            .map => {
                const sel = (try parse_selector_pure(ev, sargs, .map, false)) orelse
                    return null;
                mid[mid_len] = .{ .map = .{ .sel = sel } };
                mid_len += 1;
            },
            .uniq => {
                const sel = (try parse_selector_pure(ev, sargs, .uniq, true)) orelse
                    return null;
                const seen = try value.new_table(&ev.o, ev.arena, 0, .none);
                mid[mid_len] = .{ .uniq = .{ .sel = sel, .seen = seen } };
                mid_len += 1;
            },
            .take => {
                const tk = parse_take(sargs) orelse return null;
                if (tk.n < 0) return null;
                if (tk.n == 0) early_empty = true;
                const lim: usize = @intCast(@min(tk.n, dh.ITEMS_MAX));
                cap_hint = if (cap_hint == 0) lim else @min(cap_hint, lim);
                mid[mid_len] = .{ .take = .{ .offset = tk.offset, .limit = tk.n } };
                mid_len += 1;
            },
            else => return null,
        }
    }

    // String source requires stage 0 to be a pure scalar-ops filter (e.g. `{contains=...}`).
    if (source == .string_lines) {
        if (mid_len == 0 or mid[0] != .filter) return null;
        switch (mid[0].filter.pred) {
            .pattern => |cp| if (cp.scalar_ops == null) return null,
            else => return null,
        }
    }

    var sink: Sink = blk: {
        if (last_is_collect) {
            const out = try dh.new_out_cap(ev, cap_hint);
            break :blk .{ .collect = .{ .out = out, .cap_hint = cap_hint } };
        }
        if (fused_top_k) {
            if (ev.cs.top != .none) ev.cs.line = stages[sink_start].line;
            const sargs = stage_args[sink_start];
            const parsed_sort = (try parse_sort_pure(ev, sargs)) orelse return null;
            const sel = parsed_sort.sel;
            const desc = parsed_sort.desc;
            const k: usize = @intCast(@min(top_k_take.n, dh.ITEMS_MAX));
            var heap: std.ArrayList(TopEntry) = .empty;
            if (k > 0) try heap.ensureTotalCapacityPrecise(ev.arena, k);
            if (k == 0) early_empty = true;
            break :blk .{ .top_k = .{ .sel = sel, .desc = desc, .k = k, .heap = heap } };
        }
        if (ev.cs.top != .none) ev.cs.line = stages[last].line;
        const sargs = stage_args[last];
        switch (stages[last].stage) {
            .count => {
                if (sargs.len >= 2 and sargs[1].kind != .nil) return null;
                const raw_pred = (try parse_predicate_pure(ev, sargs, .count, true)) orelse
                    return null;
                break :blk .{ .count = .{ .pred = try dh.compile_predicate(ev, raw_pred) } };
            },
            .first => {
                const raw_pred = (try parse_predicate_pure(ev, sargs, .first, true)) orelse
                    return null;
                break :blk .{ .first = .{ .pred = try dh.compile_predicate(ev, raw_pred) } };
            },
            .sum => {
                const sel = (try parse_selector_pure(ev, sargs, .sum, true)) orelse return null;
                break :blk .{ .sum = .{ .sel = sel } };
            },
            .stats => {
                const sel = (try parse_selector_pure(ev, sargs, .stats, true)) orelse return null;
                break :blk .{ .stats = .{ .sel = sel } };
            },
            .join => {
                const sep = if (sargs.len > 0) sargs[0] else NIL;
                if (sep.kind != .nil and sep.kind != .string) return null;
                break :blk .{ .join = .{ .sep = sep } };
            },
            .count_by => {
                const a0 = if (sargs.len > 0) sargs[0] else NIL;
                const sel: dh.Selector = if (a0.kind == .int or (a0.kind == .string and a0.n == 0))
                    .identity
                else
                    (try parse_selector_pure(ev, sargs, .count_by, true)) orelse return null;
                const top_idx: usize = if (a0.kind == .int) 0 else 1;
                const top_val = if (sargs.len > top_idx) sargs[top_idx] else NIL;
                const top: ?usize = switch (top_val.kind) {
                    .nil => null,
                    .int => if (top_val.u.i >= 0) @intCast(top_val.u.i) else return null,
                    else => return null,
                };
                const seen = try value.new_table(&ev.o, ev.arena, 0, .none);
                break :blk .{ .count_by = .{ .sel = sel, .top = top, .seen = seen } };
            },
            .sort_by => {
                const parsed_sort = (try parse_sort_pure(ev, sargs)) orelse return null;
                const sel = parsed_sort.sel;
                const desc = parsed_sort.desc;
                break :blk .{ .sort_by = .{ .sel = sel, .desc = desc } };
            },
            .take => {
                const tk = parse_take(sargs) orelse return null;
                assert(tk.n < 0);
                const max_want: u64 = switch (source) {
                    .table => |src| @intCast(src.end),
                    .string_lines => @intCast(dh.ITEMS_MAX),
                };
                const want: usize = @intCast(@min(@abs(tk.n), max_want));
                const ring = try ev.arena.alloc(Value, want);
                break :blk .{ .take_tail = .{ .want = want, .ring = ring } };
            },
            else => return null,
        }
    };
    defer sink.deinit();

    if (early_empty) return try finish_sink(ev, &sink);

    // 4. Execute the single imperative loop!
    switch (source) {
        .table => |src| {
            var i = src.start;
            outer: while (i <= src.end) : (i += 1) {
                try eval.tick(ev, 0);
                var cur = try dh.fast_get(ev, src.t, false, i);
                var stop_after = false;
                for (mid[0..mid_len], 0..) |*st, mi| {
                    if (ev.cs.top != .none) ev.cs.line = stages[mi].line;
                    switch (st.*) {
                        .filter => |*f| {
                            f.in_idx += 1;
                            if (!try dh.matches_compiled(ev, &f.pred, cur, f.in_idx)) {
                                continue :outer;
                            }
                            if (cur.kind == .nil) continue :outer;
                        },
                        .map => |*m| {
                            m.in_idx += 1;
                            cur = try dh.select(ev, m.sel, cur, m.in_idx);
                            if (cur.kind == .nil) continue :outer;
                        },
                        .uniq => |*u| {
                            u.in_idx += 1;
                            const key = try dh.select(ev, u.sel, cur, u.in_idx);
                            if (key.kind == .nil or dh.is_nan(key)) continue :outer;
                            if (value.raw_get(&ev.o, u.seen, key).kind != .nil) continue :outer;
                            try value.raw_set(&ev.o, ev.arena, u.seen, key, value.TRUE);
                        },
                        .take => |*tk| {
                            tk.seen += 1;
                            if (tk.seen < tk.offset) continue :outer;
                            if (tk.taken >= tk.limit) break :outer;
                            tk.taken += 1;
                            if (tk.taken >= tk.limit) stop_after = true;
                            if (cur.kind == .nil) {
                                if (stop_after) break :outer;
                                continue :outer;
                            }
                        },
                    }
                }
                if (ev.cs.top != .none) ev.cs.line = stages[sink_start].line;
                switch (try feed_sink(ev, &sink, cur)) {
                    .keep_going => {},
                    .done => |res| return res,
                }
                if (stop_after) break :outer;
            }
        },
        .string_lines => |text| {
            const ops = mid[0].filter.pred.pattern.scalar_ops.?;
            const count_only = mid_len == 1 and sink == .count and sink.count.pred == .all;
            var at: usize = 0;
            var line_no: i64 = 1;
            outer_str: while (true) {
                try eval.tick(ev, 0);
                const bytes = value.as_str(&ev.o, text);
                const hit = std.mem.findScalarPos(u8, bytes, at, '\n');
                const raw_end = hit orelse bytes.len;
                const end = if (raw_end > at and bytes[raw_end - 1] == '\r')
                    raw_end - 1
                else
                    raw_end;
                if (ev.cs.top != .none) ev.cs.line = stages[0].line;
                if (try dh.eval_compiled_ops_bytes(ev, bytes[at..end], ops)) {
                    if (count_only) {
                        sink.count.hits += 1;
                    } else {
                        var cur = try value.str_copy(&ev.o, ev.arena, bytes[at..end]);
                        var keep = true;
                        var stop_after = false;
                        for (mid[1..mid_len], 1..) |*st, mi| {
                            if (ev.cs.top != .none) ev.cs.line = stages[mi].line;
                            switch (st.*) {
                                .filter => |*f| {
                                    f.in_idx += 1;
                                    if (!try dh.matches_compiled(ev, &f.pred, cur, f.in_idx)) {
                                        keep = false;
                                        break;
                                    }
                                },
                                .map => |*m| {
                                    m.in_idx += 1;
                                    cur = try dh.select(ev, m.sel, cur, m.in_idx);
                                    if (cur.kind == .nil) {
                                        keep = false;
                                        break;
                                    }
                                },
                                .uniq => |*u| {
                                    u.in_idx += 1;
                                    const key = try dh.select(ev, u.sel, cur, u.in_idx);
                                    if (key.kind == .nil or dh.is_nan(key)) {
                                        keep = false;
                                        break;
                                    }
                                    if (value.raw_get(&ev.o, u.seen, key).kind != .nil) {
                                        keep = false;
                                        break;
                                    }
                                    try value.raw_set(&ev.o, ev.arena, u.seen, key, value.TRUE);
                                },
                                .take => |*tk| {
                                    tk.seen += 1;
                                    if (tk.seen < tk.offset) {
                                        keep = false;
                                        break;
                                    }
                                    if (tk.taken >= tk.limit) {
                                        keep = false;
                                        break :outer_str;
                                    }
                                    tk.taken += 1;
                                    if (tk.taken >= tk.limit) stop_after = true;
                                },
                            }
                        }
                        if (keep) {
                            if (ev.cs.top != .none) ev.cs.line = stages[sink_start].line;
                            switch (try feed_sink(ev, &sink, cur)) {
                                .keep_going => {},
                                .done => |res| return res,
                            }
                        }
                        if (stop_after) break :outer_str;
                    }
                }
                if (hit == null) break;
                at = raw_end + 1;
                if (at == bytes.len) break;
                line_no += 1;
                if (line_no > dh.ITEMS_MAX) return dh.too_many(ev, "filter", line_no);
            }
        },
    }

    return try finish_sink(ev, &sink);
}

const testing = std.testing;
const engine = @import("../lua/engine.zig");
const host = @import("../lua/host.zig");

fn setup_pipe_test(ev: *Eval) Error!void {
    try dh.register(ev);
    ev.on_table_method = dh.table_method;
}

fn expect_pipe(script: []const u8, expected: []const u8) !void {
    const gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var wh: host.WriterHost = .{
        .text = &out.writer,
        .console = &out.writer,
        .err = &out.writer,
    };
    _ = try engine.run(gpa, wh.host(), script, .{ .setup = setup_pipe_test });
    try testing.expectEqualStrings(expected, out.written());
}

test "data helpers pipe: fused filter/map/take/first/count/join/top-k/ring-tail match semantics" {
    try expect_pipe(
        \\local rows = {
        \\  {id="a", k="zig", n=10},
        \\  {id="b", k="md",  n=99},
        \\  {id="c", k="zig", n=30},
        \\  {id="d", k="zig", n=30},
        \\  {id="e", k="zig", n=20},
        \\  {id="f", k="zig", n=30},
        \\}
        \\print(rows:filter({k="zig"}):map("id"):take(3):join(","))
        \\print(rows:filter({k="zig"}):map("id"):take(2, 2):join(","))
        \\print(rows:filter({k="zig"}):map("id"):take(-2):join(","))
        \\print(rows:filter({k="zig"}):sort_by("n", "desc"):take(3):map("id"):join(","))
        \\print(rows:filter({k="zig"}):count())
        \\print(rows:filter({k="zig"}):first().id)
        \\print(rows:filter({k="zig"}):sum("n"))
        \\print(rows:filter({k="zig"}):uniq("n"):take(2):map("id"):join(","))
        \\print(rows:filter({k="zig"}):map(function(r, i) return i .. ":" .. r.id end):join(","))
        \\local log = "INFO a\nERROR one\nINFO b\nERROR two\nFATAL three\n"
        \\print(filter(log, {match="ERROR|FATAL"}):take(2):join("|"))
        \\print(filter(log, {contains="ERROR"}):count())
    ,
        \\a,c,d
        \\c,d
        \\e,f
        \\c,d,f
        \\5
        \\a
        \\120
        \\a,c
        \\1:a,2:c,3:d,4:e,5:f
        \\ERROR one|ERROR two
        \\2
        \\
    );
}

test "data helpers pipe: raw shadowing, global override, and callbacks stay exact" {
    try expect_pipe(
        \\-- 1) Raw field shadows helper method
        \\local custom = { filter = function() return {"shadow"} end }
        \\print(custom:filter({}):take(1)[1])
        \\-- 2) Callback before take preserves full side-effect count (no premature short-circuit)
        \\local seen = 0
        \\local xs = {{v=1},{v=2},{v=3},{v=4}}
        \\local out = xs:filter(function(r) seen = seen + 1; return r.v >= 2 end):take(1)
        \\print(seen .. "," .. out[1].v)
        \\-- 3) Global override respected for global-start chains
        \\local orig = filter
        \\filter = function() return {"g1", "g2"} end
        \\print(filter(xs, {}):take(1)[1])
        \\filter = orig
        \\-- 4) Negative take + sort_by top-K with n=0
        \\print(#xs:filter({v={gt=0}}):sort_by("v", "desc"):take(0))
        \\-- 5) String source with chained filter/uniq/take/count drops rejected lines
        \\local log = "ERROR one\nERROR two\nERROR two\nINFO three\nERROR four\n"
        \\print(filter(log, {contains="ERROR"}):filter({contains="two"}):count())
        \\print(filter(log, {contains="ERROR"}):uniq():count())
        \\print(filter(log, {contains="ERROR"}):filter({contains="two"}):uniq():take(2):join("|"))
        \\-- 6) Later-stage local read after earlier callback mutation
        \\local lim = 1
        \\local got = xs:filter(function(r) lim = lim + 1; return true end):take(lim)
        \\print(#got)
        \\-- 7) Multi-return & zero-return preserved on user objects with helper-named methods
        \\local q = {
        \\  filter = function(self) return self end,
        \\  first = function() return "x", "y" end,
        \\  count = function() end,
        \\}
        \\local a, b = q:filter():first()
        \\print(a .. "," .. b)
        \\local z = { q:filter():count() }
        \\print(#z)
        \\-- 8) Multi-line statement reports chain's own line, not statement start or prior call
        \\local ss = {{s="abc"}}
        \\local ok_err, err_msg = pcall(function()
        \\  return {
        \\    a = 1,
        \\    b = ss:filter({s = {match = "[unclosed"}}):take(1),
        \\  }
        \\end)
        \\print(ok_err .. "," .. (err_msg:find(":40:", 1, true) ~= nil))
        \\-- 9) Nil holes before take:count + sort_by(fn):take(0) still runs key callback
        \\local holey = {"a", "b", "c", "d"}
        \\holey[2] = nil
        \\print(holey:take(3):count())
        \\local key_calls = 0
        \\local _ = xs:sort_by(function(r) key_calls = key_calls + 1; return r.v end):take(0)
        \\print(key_calls)
        \\-- 10) Final-stage callback mutating source table does not interleave with earlier stage
        \\local q2 = {1,2,3,4,5,6}
        \\print(q2:take(3):map(function(x) q2[2] = nil; q2[3] = nil; return x end):join(","))
        \\-- 11) Non-callable raw field falls back to data helper in both single and fused calls
        \\local nc = { filter = "not a fn", count = 99, {v=1}, {v=2}, {v=3} }
        \\print(nc.filter .. "," .. nc.count .. "," .. nc:count() .. "," .. nc:filter({v={ge=2}}):count())
    ,
        \\shadow
        \\4,2
        \\g1
        \\0
        \\2
        \\3
        \\ERROR two
        \\4
        \\x,y
        \\0
        \\false,true
        \\2
        \\4
        \\1,2,3
        \\not a fn,99,3,2
        \\
    );
}
