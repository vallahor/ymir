//! Data helpers of codemode scripts: filter, map, flat_map, count, count_by, uniq, group_by,
//! sort_by, take, sum, stats, first, index_by, keys, values, split and join. Each one is a pure
//! built-in that makes a new value and never changes its input, so a script shapes rows for a
//! TOON table without a loop of its own.
//!
//! Shared rules:
//! - A nil list (or nil text) is an empty input: the result is `{}` or 0, so a pipeline of helpers
//!   does not fail on a missing field. Any other value that is not a table is an argument error.
//! - A result list is dense: a nil element or a nil result of a callback is not stored.
//! - A callback is called as `fn(item, i)` with the 1-based index of the item in the input.
//! - A field is read as `item[key]` does (with `__index`); an item that is not a table has no
//!   field. A string key with a dot ("a.b") that is not a field of the item is a path: each part
//!   is read from the table before it, and a part that is not there gives nil. A match pattern
//!   `{k = v, ...}` matches a table item when each `item[k]` is raw-equal to `v`.
//! - A tool result (a text-like table with no item 1) in the place of a list gives its `rows`,
//!   `items` or `lines` list, so `filter(query{...}, ...)` needs no `.rows`. `keys` does not do
//!   this, and `count` with a string chooses between the text and the rows (see `lib_count`).
//! - An argument error starts with the call form of the helper.
//! - A list of more than `ITEMS_MAX` items is an error, on input and on output.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const meta = @import("../lua/meta.zig");
const table_meta = @import("../lua/table_meta.zig");
const string_pattern = @import("../lua/string_pattern.zig");
const regex = @import("../regex/regex.zig");
const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const TableId = value.TableId;
const NIL = value.NIL;
const arg = lib.arg;

pub const Error = value.Error;

/// The most items one helper reads from a list or puts in a result.
pub const ITEMS_MAX: i64 = 262144;
/// The most matches `count` counts in a text.
pub const MATCHES_MAX: i64 = 1048576;
/// The most keys of a match pattern.
pub const KEYS_MAX: u32 = 256;
/// The longest text `join` builds.
const JOIN_BYTES_MAX: usize = 16 << 20;

pub const HELPER_NAMES = [_][]const u8{
    "filter",   "map",     "flat_map", "count", "count_by", "uniq",
    "group_by", "sort_by", "take",     "sum",   "stats",    "first",
    "index_by", "keys",    "values",   "split", "join",
};

const BUILTINS = [_]value.Builtin{
    lib_filter,   lib_map,     lib_flat_map, lib_count, lib_count_by, lib_uniq,
    lib_group_by, lib_sort_by, lib_take,     lib_sum,   lib_stats,    lib_first,
    lib_index_by, lib_keys,    lib_values,   lib_split, lib_join,
};
comptime {
    assert(HELPER_NAMES.len == BUILTINS.len);
}

/// The characters that make a Lua pattern more than a literal text.
const PATTERN_MAGIC = "^$()%.[]*+-?";

/// The helpers a list takes as methods: `xs:fn(...)` is `fn(xs, ...)`. `keys`, `values` and
/// `split` give lists but take no list, so they are no methods.
pub const METHOD_NAMES = [_][]const u8{
    "filter",  "map",  "flat_map", "count", "count_by", "uniq",     "group_by",
    "sort_by", "take", "sum",      "stats", "first",    "index_by", "join",
};

/// Sets the helpers as globals of `ev`. Each helper keeps the list metatable (its native's
/// first value): the lists it gives read a missing key from the table of methods, so pairs,
/// ipairs, # and the raw items stay as they are.
pub fn register(ev: *Eval) Error!void {
    const methods = try value.new_table(&ev.o, ev.arena, 0, .none);
    const list_mt = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, list_mt, "__index", value.table_value(methods));
    const vals = try ev.arena.dupe(Value, &.{value.table_value(list_mt)});
    for (HELPER_NAMES, BUILTINS) |name, builtin| {
        const f = try lib.builtin(ev, name, builtin);
        ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f.u.func))] = vals;
        try value.raw_set_str(&ev.o, ev.arena, ev.globals, name, f);
        if (is_method(name)) try value.raw_set_str(&ev.o, ev.arena, methods, name, f);
    }
}

fn is_method(name: []const u8) bool {
    for (METHOD_NAMES) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

/// The table of list methods `register` made, read off the global `filter` (null when the
/// global is not the helper). An embedder adds its own list helpers (pick) to it at setup.
pub fn list_methods(ev: *Eval) ?TableId {
    const f = value.raw_get_str(&ev.o, ev.globals, "filter");
    if (f.kind != .function) return null;
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f.u.func))];
    if (vals.len == 0 or vals[0].kind != .table) return null;
    const index = value.raw_get_str(&ev.o, vals[0].u.t, "__index");
    return if (index.kind == .table) index.u.t else null;
}

// ---- arguments

/// The helpers, each with the call form that its argument errors show.
const Helper = enum {
    filter,
    map,
    flat_map,
    count,
    count_by,
    uniq,
    group_by,
    sort_by,
    take,
    sum,
    stats,
    first,
    index_by,
    keys,
    values,
    split,
    join,

    fn usage(helper: Helper) []const u8 {
        return switch (helper) {
            .filter => "filter(list|str, {k=v|op}|op|\"key\"|fn)",
            .map => "map(list, \"key\"|fn)",
            .flat_map => "flat_map(list, \"key\"|fn?)",
            .count => "count(list, {k=v|op}|\"key\"|fn?) | count(str|result, pat, plain?)",
            .count_by => "count_by(list, \"key\"|fn?, top?)",
            .uniq => "uniq(list, \"key\"|fn?)",
            .group_by => "group_by(list, \"key\"|fn?)",
            .sort_by => "sort_by(list, key|fn?, \"asc\"|\"desc\"|bool?)",
            .take => "take(list|str, n, offset?)",
            .sum => "sum(list, \"key\"|fn?)",
            .stats => "stats(list, \"key\"|fn?)",
            .first => "first(list, {k=v|op}|op|\"key\"|fn?)",
            .index_by => "index_by(list, \"key\"|fn)",
            .keys => "keys(tbl)",
            .values => "values(tbl)",
            .split => "split(str, sep?)",
            .join => "join(list, sep?)",
        };
    }
};

comptime {
    for (HELPER_NAMES, std.enums.values(Helper)) |name, helper| {
        assert(std.mem.eql(u8, name, @tagName(helper)));
    }
}

/// An argument error with the call form of the helper: argument i is not `want`.
fn usage_error(
    ev: *Eval,
    args: []const Value,
    i: usize,
    helper: Helper,
    want: []const u8,
) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print("{s}: argument {d} is {s}, not {s}", .{
        helper.usage(), i + 1, lib.arg_type(args, i), want,
    });
    return eval.throw_at_caller(ev, msg);
}

fn negative_length(ev: *Eval, i: usize, helper: Helper) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print("{s}: argument {d} has a negative length", .{
        helper.usage(), i + 1,
    });
    return eval.throw_at_caller(ev, msg);
}

const List = struct { t: TableId, n: i64 };

fn too_many(ev: *Eval, name: []const u8, n: i64) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print(
        "{s}: {d} items, over the {d} one call takes; do the work in parts",
        .{ name, n, ITEMS_MAX },
    );
    return eval.throw_at_caller(ev, msg);
}

/// The list fields of a tool result, in the order a helper looks for them.
const ResultField = enum { rows, items, lines };

/// The table a list helper reads for t. A tool result (a text-like table with no item 1) gives
/// its rows, items or lines list; if none is a table (e.g. `read{}`/`run{}` where `.lines` is a
/// line count), splits `.content` or `.text` into lines. Any other table is the list itself.
fn unwrap_result(ev: *Eval, t: TableId) Error!TableId {
    if (ev.o.tables.items(.meta)[@backingInt(t)] != .text) return t;
    if (value.raw_get(&ev.o, t, value.int_value(1)).kind != .nil) return t;
    var lines_is_count = false;
    for (std.enums.values(ResultField)) |result_field| {
        const key = try value.str_copy(&ev.o, ev.arena, @tagName(result_field));
        const list = value.raw_get(&ev.o, t, key);
        if (list.kind == .table) return list.u.t;
        if (result_field == .lines and list.kind == .int) lines_is_count = true;
    }
    if (lines_is_count) {
        inline for (.{ "content", "text" }) |field_name| {
            const key = try value.str_copy(&ev.o, ev.arena, field_name);
            const s = value.raw_get(&ev.o, t, key);
            if (s.kind == .string) return split_lines_table(ev, value.as_str(&ev.o, s));
        }
    }
    return t;
}

fn split_lines_table(ev: *Eval, raw: []const u8) Error!TableId {
    const copied = try ev.arena.dupe(u8, raw);
    const out = try value.new_table(&ev.o, ev.arena, 0, .array);
    var rest = copied;
    var i: i64 = 0;
    while (rest.len != 0) {
        if (i >= ITEMS_MAX) return too_many(ev, "lines", i + 1);
        const cut = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = if (cut > 0 and rest[cut - 1] == '\r') rest[0 .. cut - 1] else rest[0..cut];
        i += 1;
        const lv = try value.str_copy(&ev.o, ev.arena, line);
        try value.raw_set(&ev.o, ev.arena, out, value.int_value(i), lv);
        rest = if (cut < rest.len) rest[cut + 1 ..] else rest[rest.len..];
    }
    return out;
}

/// The list argument i with its length; null for nil.
fn list_arg(ev: *Eval, args: []const Value, i: usize, helper: Helper) Error!?List {
    const v = arg(args, i);
    switch (v.kind) {
        .nil => return null,
        .table => {},
        .int, .float => {
            @branchHint(.cold);
            const msg = try ev.arena.print(
                "{s}: argument {d} is number, not a table " ++
                    "(on read{{}}/run{{}}, .lines is a line count; " ++
                    "pass r directly or split(r.text, \"\\n\"))",
                .{ helper.usage(), i + 1 },
            );
            return eval.throw_at_caller(ev, msg);
        },
        .function => {
            @branchHint(.cold);
            const msg = try ev.arena.print(
                "{s}: argument {d} is function, not a table " ++
                    "(on results without a lines field, r.lines is the string.lines " ++
                    "iterator method; pass r.text or split(r.text, \"\\n\"))",
                .{ helper.usage(), i + 1 },
            );
            return eval.throw_at_caller(ev, msg);
        },
        else => return usage_error(ev, args, i, helper, "a table"),
    }
    const t = try unwrap_result(ev, v.u.t);
    const n = try table_meta.tlen(ev, t);
    if (n < 0) return negative_length(ev, i, helper);
    if (n > ITEMS_MAX) return too_many(ev, @tagName(helper), n);
    return .{ .t = t, .n = n };
}

/// The most parts of a dotted key path.
const KEY_PARTS_MAX: u32 = 16;

/// A string or integer key. `parts` are the parts of a dotted string key ("a.b"), read when the
/// item has no field of the whole name; a key with no dot has none. They live for one call.
const Key = struct { whole: Value, parts: []const Value = &.{} };

fn key_of(ev: *Eval, helper: Helper, v: Value) Error!Key {
    assert(v.kind == .string or v.kind == .int);
    if (v.kind != .string) return .{ .whole = v };
    if (std.mem.findScalar(u8, value.as_str(&ev.o, v), '.') == null) return .{ .whole = v };
    // a copy: a new string can move the byte store
    const path = try ev.arena.dupe(u8, value.as_str(&ev.o, v));
    var parts: std.ArrayList(Value) = try .initCapacity(ev.arena, KEY_PARTS_MAX);
    var rest: []const u8 = path;
    while (true) {
        if (parts.items.len >= KEY_PARTS_MAX) {
            const msg = try ev.arena.print("{s}: the key path has over {d} parts", .{
                helper.usage(), KEY_PARTS_MAX,
            });
            return eval.throw_at_caller(ev, msg);
        }
        const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
        parts.appendAssumeCapacity(try value.str_copy(&ev.o, ev.arena, rest[0..dot]));
        if (dot == rest.len) break;
        rest = rest[dot + 1 ..];
    }
    return .{ .whole = v, .parts = parts.items };
}

/// `item[key]`; for a dotted key that is not a field of item, the value at the end of the path.
fn field(ev: *Eval, item: Value, key: Key) Error!Value {
    if (item.kind != .table) return NIL;
    const direct = try eval.index_value(ev, item, key.whole, null);
    if (direct.kind != .nil) return direct;
    if (key.parts.len == 0) return NIL;
    var at = item;
    for (key.parts) |part| {
        if (at.kind != .table) return NIL;
        at = try eval.index_value(ev, at, part, null);
    }
    return at;
}

/// How a helper gets a value from an item: the item, a field of it, or a callback's result.
const Selector = union(enum) { identity, key: Key, func: Value };

fn selector_arg(
    ev: *Eval,
    args: []const Value,
    i: usize,
    helper: Helper,
    optional: bool,
) Error!Selector {
    const v = arg(args, i);
    switch (v.kind) {
        .string, .int => return .{ .key = try key_of(ev, helper, v) },
        .function => return .{ .func = v },
        .nil => if (optional) return .identity,
        else => {},
    }
    return usage_error(ev, args, i, helper, "a string, an integer or a function");
}

fn call_item(ev: *Eval, func: Value, item: Value, index: i64) Error!Value {
    const pair = [2]Value{ item, value.int_value(index) };
    const results = try eval.call_value(ev, func, &pair);
    return if (results.len > 0) results[0] else NIL;
}

fn select(ev: *Eval, selector: Selector, item: Value, index: i64) Error!Value {
    switch (selector) {
        .identity => return item,
        .key => |key| return field(ev, item, key),
        .func => |func| return call_item(ev, func, item, index),
    }
}

/// Which items a helper keeps: all, the ones a match pattern matches, the ones with a truthy
/// field, or a callback's choice.
const Predicate = union(enum) { all, pattern: TableId, key: Key, func: Value };

fn predicate_arg(
    ev: *Eval,
    args: []const Value,
    i: usize,
    helper: Helper,
    optional: bool,
) Error!Predicate {
    const v = arg(args, i);
    switch (v.kind) {
        .table => return .{ .pattern = v.u.t },
        .string => return .{ .key = try key_of(ev, helper, v) },
        .function => return .{ .func = v },
        .nil => if (optional) return .all,
        else => {},
    }
    return usage_error(ev, args, i, helper, "a table, a string or a function");
}

/// Filter operators matching `query{where=...}` syntax, usable inside `{k = {op = val}}`
/// or directly on scalar/string lists (`filter(paths, {contains = "test"})`).
const FilterOp = enum {
    contains,
    prefix,
    suffix,
    match,
    ne,
    lt,
    le,
    gt,
    ge,
    in,
};

fn is_op_table(ev: *Eval, t: TableId) Error!bool {
    var key = NIL;
    var count: u32 = 0;
    for (0..KEYS_MAX + 1) |_| {
        const entry = value.table_next(&ev.o, t, key) orelse
            return eval.throw_at_caller(ev, "the filter operator table changed during the call");
        if (entry.k.kind == .nil) return count > 0;
        if (entry.k.kind != .string) return false;
        const name = value.as_str(&ev.o, entry.k);
        if (std.meta.stringToEnum(FilterOp, name) == null) return false;
        count += 1;
        key = entry.k;
    }
    return false;
}

fn as_number(v: Value) ?f64 {
    return switch (v.kind) {
        .int => @floatFromInt(v.u.i),
        .float => if (std.math.isNan(v.u.f)) null else v.u.f,
        else => null,
    };
}

fn eval_order(ev: *const Eval, op: FilterOp, got: Value, want: Value) bool {
    if (as_number(got)) |a| {
        const b = as_number(want) orelse return false;
        return switch (op) {
            .lt => a < b,
            .le => a <= b,
            .gt => a > b,
            .ge => a >= b,
            else => unreachable,
        };
    }
    if (got.kind == .string and want.kind == .string) {
        const ord = std.mem.order(u8, value.as_str(&ev.o, got), value.as_str(&ev.o, want));
        return switch (op) {
            .lt => ord == .lt,
            .le => ord == .lt or ord == .eq,
            .gt => ord == .gt,
            .ge => ord == .gt or ord == .eq,
            else => unreachable,
        };
    }
    return false;
}

fn eval_regex_match(ev: *Eval, s: []const u8, pat: []const u8, cache: *regex.Cache) Error!bool {
    var out: std.ArrayList(i64) = .empty;
    defer out.deinit(ev.arena);
    _ = regex.exec_cached_options(
        ev.arena,
        s,
        pat,
        "",
        0,
        1,
        &out,
        false,
        32,
        -1,
        cache,
        .{ .hash_comments = false },
    ) catch |err| {
        const extra = regex.pattern_mistake_hint(pat);
        const msg = if (extra) |hint|
            try ev.arena.print(
                "filter: invalid match regex \"{s}\": {t} ({s}); use {{contains=\"...\"}} for " ++
                    "literal match",
                .{ pat, err, hint },
            )
        else
            try ev.arena.print(
                "filter: invalid match regex \"{s}\": {t}; use {{contains=\"...\"}} for literal " ++
                    "match, or \\\\ (not Lua %) for regex escapes",
                .{ pat, err },
            );
        return eval.throw_at_caller(ev, msg);
    };
    return out.items.len > 0;
}

fn eval_op_table(
    ev: *Eval,
    got: Value,
    ops: TableId,
    rx_cache: *regex.Cache,
) Error!bool {
    var key = NIL;
    for (0..KEYS_MAX + 1) |_| {
        const entry = value.table_next(&ev.o, ops, key) orelse
            return eval.throw_at_caller(ev, "the filter operator table changed during the call");
        if (entry.k.kind == .nil) return true;
        const op = std.meta.stringToEnum(FilterOp, value.as_str(&ev.o, entry.k)).?;
        const ok = switch (op) {
            .contains => got.kind == .string and entry.v.kind == .string and
                std.mem.find(u8, value.as_str(&ev.o, got), value.as_str(&ev.o, entry.v)) != null,
            .prefix => got.kind == .string and entry.v.kind == .string and
                std.mem.startsWith(u8, value.as_str(&ev.o, got), value.as_str(&ev.o, entry.v)),
            .suffix => got.kind == .string and entry.v.kind == .string and
                std.mem.endsWith(u8, value.as_str(&ev.o, got), value.as_str(&ev.o, entry.v)),
            .match => blk: {
                if (entry.v.kind != .string) {
                    return eval.throw_at_caller(ev, "filter: {match = ...} expects a string regex");
                }
                if (got.kind != .string) break :blk false;
                break :blk try eval_regex_match(
                    ev,
                    value.as_str(&ev.o, got),
                    value.as_str(&ev.o, entry.v),
                    rx_cache,
                );
            },
            .ne => !value.raw_equal(&ev.o, got, entry.v),
            .lt, .le, .gt, .ge => eval_order(ev, op, got, entry.v),
            .in => blk: {
                if (entry.v.kind != .table) {
                    return eval.throw_at_caller(ev, "filter: {[\"in\"] = {...}} expects a list");
                }
                const list_n = try table_meta.tlen(ev, entry.v.u.t);
                if (list_n > ITEMS_MAX) return too_many(ev, "filter", list_n);
                var j: i64 = 1;
                while (j <= list_n) : (j += 1) {
                    const elem = try table_meta.tget(ev, entry.v.u.t, j);
                    if (value.raw_equal(&ev.o, got, elem)) break :blk true;
                }
                break :blk false;
            },
        };
        if (!ok) return false;
        key = entry.k;
    }
    const msg = try ev.arena.print("the filter operator table has over {d} keys", .{KEYS_MAX});
    return eval.throw_at_caller(ev, msg);
}

fn pattern_matches(
    ev: *Eval,
    pattern: TableId,
    item: Value,
    rx_cache: *regex.Cache,
) Error!bool {
    if (item.kind != .table) {
        if (try is_op_table(ev, pattern)) {
            return eval_op_table(ev, item, pattern, rx_cache);
        }
        return false;
    }
    var key = NIL;
    for (0..KEYS_MAX + 1) |_| {
        const entry = value.table_next(&ev.o, pattern, key) orelse
            return eval.throw_at_caller(ev, "the match pattern changed during the call");
        if (entry.k.kind == .nil) return true;
        const got = if (entry.k.kind == .string)
            try field(ev, item, try key_of(ev, .filter, entry.k))
        else
            try eval.index_value(ev, item, entry.k, null);
        if (entry.v.kind == .table and try is_op_table(ev, entry.v.u.t)) {
            if (!try eval_op_table(ev, got, entry.v.u.t, rx_cache)) return false;
        } else if (!value.raw_equal(&ev.o, got, entry.v)) {
            return false;
        }
        key = entry.k;
    }
    const msg = try ev.arena.print("the match pattern has over {d} keys", .{KEYS_MAX});
    return eval.throw_at_caller(ev, msg);
}

fn matches(
    ev: *Eval,
    predicate: Predicate,
    item: Value,
    index: i64,
    rx_cache: *regex.Cache,
) Error!bool {
    switch (predicate) {
        .all => return true,
        .pattern => |pattern| return pattern_matches(ev, pattern, item, rx_cache),
        .key => |key| return value.truthy(try field(ev, item, key)),
        .func => |func| return value.truthy(try call_item(ev, func, item, index)),
    }
}

// ---- results

/// A result list and its length.
const Out = struct { t: TableId, n: i64 = 0 };

/// An empty result list of the helper `f`: its metatable is the list metatable that `register`
/// keeps on the helper, so the list takes the helpers as methods (xs:filter(...):take(3)).
fn new_out(ev: *Eval, f: FuncId) Error!Out {
    const t = try value.new_table(&ev.o, ev.arena, 0, .array);
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    if (vals.len > 0 and vals[0].kind == .table) {
        ev.o.tables.items(.mt)[@backingInt(t)] = vals[0].u.t;
    }
    return .{ .t = t };
}

/// Appends v; a nil is not stored, so the list stays dense.
fn push(ev: *Eval, out: *Out, name: []const u8, v: Value) Error!void {
    if (v.kind == .nil) return;
    if (out.n >= ITEMS_MAX) return too_many(ev, name, out.n + 1);
    out.n += 1;
    try value.raw_set(&ev.o, ev.arena, out.t, value.int_value(out.n), v);
}

fn ret_out(ev: *Eval, out: Out) []const Value {
    return lib.ret1(ev, value.table_value(out.t));
}

fn is_nan(v: Value) bool {
    return v.kind == .float and std.math.isNan(v.u.f);
}

// ---- filter, map, flat_map

/// Filter lines of a string (`'\n'` separated, trailing `'\r'` trimmed) with `predicate`.
fn filter_text_lines(
    ev: *Eval,
    text: Value,
    predicate: Predicate,
    rx_cache: *regex.Cache,
    f: FuncId,
) Error![]const Value {
    const name = "filter";
    var out = try new_out(ev, f);
    var at: usize = 0;
    var line_no: i64 = 1;
    // Bounded by ITEMS_MAX; each iteration advances past `\n` or breaks at end.
    while (true) {
        try eval.tick(ev, 0);
        const bytes = value.as_str(&ev.o, text);
        const hit = std.mem.findScalarPos(u8, bytes, at, '\n');
        const raw_end = hit orelse bytes.len;
        const end = if (raw_end > at and bytes[raw_end - 1] == '\r') raw_end - 1 else raw_end;
        const line_val = try value.str_copy(&ev.o, ev.arena, bytes[at..end]);
        if (try matches(ev, predicate, line_val, line_no, rx_cache)) {
            try push(ev, &out, name, line_val);
        }
        if (hit == null) break;
        at = raw_end + 1;
        if (at == bytes.len) break;
        line_no += 1;
        if (line_no > ITEMS_MAX) return too_many(ev, name, line_no);
    }
    return ret_out(ev, out);
}

/// filter(list|str, pred): the items (or lines of a string / text tool result) that a match
/// pattern `{k=v|op}` or operator table `{contains|prefix|suffix|match|ne|lt|le|gt|ge|in}` matches,
/// that have a truthy field of a string key, or that a callback accepts.
fn lib_filter(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "filter";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    const predicate = try predicate_arg(ev, args, 1, .filter, false);
    var rx_cache = regex.Cache.init(ev.arena);
    defer rx_cache.deinit();
    var out = try new_out(ev, f);
    switch (source.kind) {
        .nil => return ret_out(ev, out),
        .string => return filter_text_lines(ev, source, predicate, &rx_cache, f),
        .table => {},
        .int, .float => {
            @branchHint(.cold);
            const msg = try ev.arena.print(
                "{s}: argument 1 is number, not a table or a string " ++
                    "(on read{{}}/run{{}}, .lines is a line count; " ++
                    "pass r directly or r.text)",
                .{Helper.filter.usage()},
            );
            return eval.throw_at_caller(ev, msg);
        },
        .function => {
            @branchHint(.cold);
            const msg = try ev.arena.print(
                "{s}: argument 1 is function, not a table or a string " ++
                    "(on results without a lines field, r.lines is the string.lines " ++
                    "iterator method; pass r.text or split(r.text, \"\\n\"))",
                .{Helper.filter.usage()},
            );
            return eval.throw_at_caller(ev, msg);
        },
        else => return usage_error(ev, args, 0, .filter, "a table or a string"),
    }
    const unwrapped = try unwrap_result(ev, source.u.t);
    if (unwrapped == source.u.t and
        ev.o.tables.items(.meta)[@backingInt(source.u.t)] == .text and
        value.raw_get(&ev.o, source.u.t, value.int_value(1)).kind == .nil)
    {
        const text = try string_pattern.as_text(ev, source);
        if (text.kind == .string) return filter_text_lines(ev, text, predicate, &rx_cache, f);
    }
    const n = try table_meta.tlen(ev, unwrapped);
    if (n < 0) return negative_length(ev, 0, .filter);
    if (n > ITEMS_MAX) return too_many(ev, name, n);
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, unwrapped, i);
        if (try matches(ev, predicate, item, i, &rx_cache)) try push(ev, &out, name, item);
    }
    return ret_out(ev, out);
}

/// map(list, key_or_fn): `item[key]` or `fn(item, i)` of each item; a nil is left out.
fn lib_map(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "map";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .map);
    const selector = try selector_arg(ev, args, 1, .map, false);
    var out = try new_out(ev, f);
    const l = list orelse return ret_out(ev, out);
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        try push(ev, &out, name, try select(ev, selector, item, i));
    }
    return ret_out(ev, out);
}

/// True when t has one or more entries.
fn has_entries(ev: *const Eval, t: TableId) bool {
    const entry = value.table_next(&ev.o, t, NIL) orelse return false;
    return entry.k.kind != .nil;
}

/// flat_map(list, key_or_fn?): as map, with each list result (or tool result's rows/items/lines)
/// spliced in (omitting key_or_fn flattens one level). A plain table with no item 1 that has
/// fields is one object and is appended whole; an empty table or empty tool result adds nothing.
fn lib_flat_map(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "flat_map";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .flat_map);
    const selector = try selector_arg(ev, args, 1, .flat_map, true);
    var out = try new_out(ev, f);
    const l = list orelse return ret_out(ev, out);
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        const sub = try select(ev, selector, item, i);
        if (sub.kind != .table) {
            try push(ev, &out, name, sub);
            continue;
        }
        const sub_t = try unwrap_result(ev, sub.u.t);
        const sub_n = try table_meta.tlen(ev, sub_t);
        if (sub_n < 0) return negative_length(ev, 1, .flat_map);
        if (sub_n > ITEMS_MAX) return too_many(ev, name, sub_n);
        if (sub_n == 0) {
            if (sub_t == sub.u.t and has_entries(ev, sub.u.t)) try push(ev, &out, name, sub);
            continue;
        }
        var j: i64 = 1;
        while (j <= sub_n) : (j += 1) {
            try eval.tick(ev, 0);
            try push(ev, &out, name, try table_meta.tget(ev, sub_t, j));
        }
    }
    return ret_out(ev, out);
}

// ---- count

fn too_many_matches(ev: *Eval) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print(
        "count: over {d} matches, the most one call counts; count parts of the text",
        .{MATCHES_MAX},
    );
    return eval.throw_at_caller(ev, msg);
}

/// The error of a pattern that string.gsub refused, with the call form of count in the place of
/// the string.gsub prefix.
fn count_pattern_error(ev: *Eval) Error {
    @branchHint(.cold);
    if (ev.unsupported) return error.LuaError;
    try eval.check_stop(ev, 0);
    const text = value.as_str(&ev.o, try meta.tostring_value(ev, ev.err));
    const prefix = "string.gsub: ";
    const at = std.mem.find(u8, text, prefix) orelse return error.LuaError;
    const msg = try std.mem.concat(ev.arena, u8, &.{
        "count(str, pat): ", text[at + prefix.len ..],
    });
    return eval.throw_at_caller(ev, msg);
}

/// The third argument of count: true, false, or null when it is not there.
fn plain_arg(ev: *Eval, args: []const Value) Error!?bool {
    const v = arg(args, 2);
    return switch (v.kind) {
        .nil => null,
        .bool => v.u.b,
        else => usage_error(ev, args, 2, .count, "a boolean"),
    };
}

/// The matches of argument 2 in text, not overlapping. With `plain` it is literal text. Without,
/// it is a Lua pattern: one with no magic character is counted as literal text; any other one is
/// counted by string.gsub, and a pattern error of it is given as an error of count.
fn count_text(ev: *Eval, args: []const Value, text: Value, plain: bool, f: FuncId) Error!i64 {
    assert(text.kind == .string);
    const pattern = arg(args, 1);
    if (pattern.kind != .string) return usage_error(ev, args, 1, .count, "a string pattern");
    const needle = value.as_str(&ev.o, pattern);
    if (plain and needle.len == 0) return eval.throw_at_caller(
        ev,
        "count: the plain text is empty; give one or more characters",
    );
    if (plain or (needle.len > 0 and std.mem.findAny(u8, needle, PATTERN_MAGIC) == null)) {
        const haystack = value.as_str(&ev.o, text);
        var n: i64 = 0;
        var at: usize = 0;
        while (std.mem.findPos(u8, haystack, at, needle)) |hit| {
            if (n >= MATCHES_MAX) return too_many_matches(ev);
            n += 1;
            at = hit + needle.len;
        }
        return n;
    }
    const empty = try value.str_copy(&ev.o, ev.arena, "");
    const gsub_args = [4]Value{ text, pattern, empty, value.int_value(MATCHES_MAX + 1) };
    const results = string_pattern.lib_gsub(ev, &gsub_args, f) catch |err| switch (err) {
        error.LuaError => return count_pattern_error(ev),
        else => |rest| return rest,
    };
    assert(results.len == 2);
    assert(results[1].kind == .int);
    const n = results[1].u.i;
    if (n > MATCHES_MAX) return too_many_matches(ev);
    return n;
}

/// The entries of t; more than `ITEMS_MAX` is an error.
fn count_entries(ev: *Eval, t: TableId) Error!i64 {
    var n: i64 = 0;
    var key = NIL;
    while (n <= ITEMS_MAX) : (n += 1) {
        try eval.tick(ev, 0);
        const entry = value.table_next(&ev.o, t, key) orelse return n;
        if (entry.k.kind == .nil) return n;
        key = entry.k;
    }
    return too_many(ev, "count", n);
}

fn count_table(ev: *Eval, args: []const Value, t: TableId) Error!i64 {
    const predicate = try predicate_arg(ev, args, 1, .count, true);
    const n = try table_meta.tlen(ev, t);
    if (predicate == .all) return if (n > 0) n else count_entries(ev, t);
    if (n > ITEMS_MAX) return too_many(ev, "count", n);
    var rx_cache = regex.Cache.init(ev.arena);
    defer rx_cache.deinit();
    var hits: i64 = 0;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, t, i);
        if (try matches(ev, predicate, item, i, &rx_cache)) hits += 1;
    }
    return hits;
}

/// The fields of a tool result whose rows `count` tests for a field named by a string.
const RowsField = enum { rows, items };

/// What count reads for a table in argument 1: a list (a table), or a text (a string).
/// A table that is not a tool result is the list itself. A tool result with no string in
/// argument 2 is its rows, items or lines list, or its text with no such list. With a string:
/// - its `content` (the bytes of a file that read{} gives), when it has one;
/// - else, with no `plain` argument, its `rows` or `items` list: the string is a field of a row;
/// - else its text. A `plain` argument (true or false) always asks for the text.
fn count_target(ev: *Eval, args: []const Value, target: Value, plain_given: bool) Error!Value {
    assert(target.kind == .table);
    const t = target.u.t;
    if (ev.o.tables.items(.meta)[@backingInt(t)] != .text) return target;
    if (arg(args, 1).kind != .string) {
        const list = try unwrap_result(ev, t);
        return if (list != t) value.table_value(list) else string_pattern.as_text(ev, target);
    }
    const content = value.raw_get_str(&ev.o, t, "content");
    if (content.kind == .string) return content;
    if (!plain_given and value.raw_get(&ev.o, t, value.int_value(1)).kind == .nil) {
        for (std.enums.values(RowsField)) |rows_field| {
            const list = value.raw_get_str(&ev.o, t, @tagName(rows_field));
            if (list.kind == .table) return list;
        }
    }
    return string_pattern.as_text(ev, target);
}

/// count(text, pattern, plain?): the matches of a Lua pattern, or of the literal text when
/// `plain` is true. count(t): `#t`, or the entries of a table with no item 1. count(list, pred):
/// the items filter(list, pred) keeps. count(nil): 0. A tool result (a text-like table) with no
/// string is its rows, items or lines list, or its text with no such list; with a string,
/// `count_target` chooses its text or its rows.
fn lib_count(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    try eval.check_stop(ev, 0);
    const plain = try plain_arg(ev, args);
    var target = arg(args, 0);
    if (target.kind == .table) target = try count_target(ev, args, target, plain != null);
    const n: i64 = switch (target.kind) {
        .nil => 0,
        .string => try count_text(ev, args, target, plain orelse false, f),
        .table => blk: {
            if (plain != null) return eval.throw_at_caller(ev, try ev.arena.print(
                "{s}: argument 3 (plain) counts in a text; argument 1 is a list with no text",
                .{Helper.count.usage()},
            ));
            break :blk try count_table(ev, args, target.u.t);
        },
        else => return usage_error(ev, args, 0, .count, "a string or a table"),
    };
    return lib.ret1(ev, value.int_value(n));
}

// ---- uniq, group_by

/// uniq(list, key_or_fn?): the first item of each distinct value (or `item[key]`, or
/// `fn(item, i)`), in the order of the input. An item with a nil or NaN key is left out.
fn lib_uniq(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "uniq";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .uniq);
    const selector = try selector_arg(ev, args, 1, .uniq, true);
    var out = try new_out(ev, f);
    const l = list orelse return ret_out(ev, out);
    const seen = try value.new_table(&ev.o, ev.arena, 0, .none);
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        const key = try select(ev, selector, item, i);
        if (key.kind == .nil or is_nan(key)) continue;
        if (value.raw_get(&ev.o, seen, key).kind != .nil) continue;
        try value.raw_set(&ev.o, ev.arena, seen, key, value.TRUE);
        try push(ev, &out, name, item);
    }
    return ret_out(ev, out);
}

/// Converts a group/index key (string, number, boolean) into a string key; nil and NaN return
/// null so the item is skipped; any other value throws a clear error naming `helper_name`.
fn stringify_group_key(ev: *Eval, key: Value, helper_name: []const u8, i: i64) Error!?Value {
    return switch (key.kind) {
        .nil => null,
        .string => key,
        .int => try meta.tostring_value(ev, key),
        .float => if (is_nan(key)) null else try meta.tostring_value(ev, key),
        .bool => try value.str_copy(&ev.o, ev.arena, if (key.u.b) "true" else "false"),
        else => {
            const msg = try ev.arena.print(
                "{s}: the group key of item {d} is a {s}; use a string or a number",
                .{ helper_name, i, value.type_name(key) },
            );
            return eval.throw_at_caller(ev, msg);
        },
    };
}

const Bucket = struct { key: Value, count: i64 };

fn bucket_desc(_: void, a: Bucket, b: Bucket) bool {
    return a.count > b.count;
}

/// count_by(list, key_or_fn?, top?): frequency table `{{key=..., count=n}, ...}` sorted by
/// count descending (ties keep first-seen order), optionally limited to `top` rows.
fn lib_count_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "count_by";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .count_by);
    const a1 = arg(args, 1);
    const selector: Selector = if (a1.kind == .int or (a1.kind == .string and a1.n == 0))
        .identity
    else
        try selector_arg(ev, args, 1, .count_by, true);
    const top_idx: usize = if (a1.kind == .int) 1 else 2;
    const top_val = arg(args, top_idx);
    const top: ?usize = switch (top_val.kind) {
        .nil => null,
        .int => blk: {
            if (top_val.u.i < 0) {
                return usage_error(ev, args, top_idx, .count_by, "a non-negative integer");
            }
            break :blk @intCast(top_val.u.i);
        },
        else => return usage_error(ev, args, top_idx, .count_by, "a non-negative integer"),
    };
    var out = try new_out(ev, f);
    const l = list orelse return ret_out(ev, out);
    const seen = try value.new_table(&ev.o, ev.arena, 0, .none);
    var buckets: std.ArrayList(Bucket) = .empty;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (item.kind == .nil) continue;
        const raw = try select(ev, selector, item, i);
        const key = (try stringify_group_key(ev, raw, name, i)) orelse continue;
        const pos = value.raw_get(&ev.o, seen, key);
        if (pos.kind == .int) {
            buckets.items[@intCast(pos.u.i)].count += 1;
        } else {
            if (buckets.items.len >= ITEMS_MAX) {
                return too_many(ev, name, @intCast(buckets.items.len + 1));
            }
            const idx: i64 = @intCast(buckets.items.len);
            try buckets.append(ev.arena, .{ .key = key, .count = 1 });
            try value.raw_set(&ev.o, ev.arena, seen, key, value.int_value(idx));
        }
    }
    std.sort.block(Bucket, buckets.items, {}, bucket_desc);
    const limit = if (top) |t| @min(buckets.items.len, t) else buckets.items.len;
    const k_key = try value.str_copy(&ev.o, ev.arena, "key");
    const k_count = try value.str_copy(&ev.o, ev.arena, "count");
    for (buckets.items[0..limit]) |bucket| {
        try eval.tick(ev, 0);
        const row = try value.new_table(&ev.o, ev.arena, 0, .object);
        try value.raw_set(&ev.o, ev.arena, row, k_key, bucket.key);
        try value.raw_set(&ev.o, ev.arena, row, k_count, value.int_value(bucket.count));
        try push(ev, &out, name, value.table_value(row));
    }
    return ret_out(ev, out);
}

/// group_by(list, key_or_fn?): an object from each group key to the list of its items; the
/// groups are in the order of their first item. With no key the item is its own group key, so
/// `group_by(map(rows, "ext"))` groups equal values. Each group key is a string, so the result
/// is a JSON object: a string key is kept, a number key is its text ("7", "1.5"), a boolean key
/// is "true" or "false", an item with a nil or NaN key is left out, any other key is an error.
fn lib_group_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .group_by);
    const selector = try selector_arg(ev, args, 1, .group_by, true);
    const groups = try value.new_table(&ev.o, ev.arena, 0, .object);
    const l = list orelse return lib.ret1(ev, value.table_value(groups));
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (item.kind == .nil) continue;
        const raw = try select(ev, selector, item, i);
        const key = (try stringify_group_key(ev, raw, "group_by", i)) orelse continue;
        var group = value.raw_get(&ev.o, groups, key);
        if (group.kind == .nil) {
            group = value.table_value(try value.new_table(&ev.o, ev.arena, 0, .array));
            try value.raw_set(&ev.o, ev.arena, groups, key, group);
        }
        const at = value.raw_len(&ev.o, group.u.t) + 1;
        try value.raw_set(&ev.o, ev.arena, group.u.t, value.int_value(at), item);
    }
    return lib.ret1(ev, value.table_value(groups));
}

// ---- sort_by, keys

/// The order of the kinds of sort keys: numbers, strings, false then true, any other value (in
/// the order of the input), and nil last in both directions.
const KeyClass = enum(u8) { number, string, boolean, other, nil };

fn key_class(v: Value) KeyClass {
    return switch (v.kind) {
        .nil => .nil,
        .int => .number,
        // NaN has no place among the numbers
        .float => if (std.math.isNan(v.u.f)) .other else .number,
        .string => .string,
        .bool => .boolean,
        else => .other,
    };
}

const Entry = struct { key: Value, item: Value, class: KeyClass };

/// The sort order. The objects pointer lives for one sort, during which no string is made.
const Order = struct { o: *const value.Objects, desc: bool };

fn entry_less(order: Order, a: Entry, b: Entry) bool {
    if (a.class != b.class) {
        if (a.class == .nil or b.class == .nil) return b.class == .nil;
        const less = @backingInt(a.class) < @backingInt(b.class);
        return if (order.desc) !less else less;
    }
    const x = if (order.desc) b.key else a.key;
    const y = if (order.desc) a.key else b.key;
    return switch (a.class) {
        .number => value.lt_num(x, y),
        .string => std.mem.order(u8, value.as_str(order.o, x), value.as_str(order.o, y)) == .lt,
        .boolean => !x.u.b and y.u.b,
        .other, .nil => false,
    };
}

const SortOrder = enum { asc, desc };

/// True for a descending order: true or "desc". nil, false and "asc" are ascending.
fn order_arg(ev: *Eval, args: []const Value, i: usize) Error!bool {
    const v = arg(args, i);
    switch (v.kind) {
        .nil => return false,
        .bool => return v.u.b,
        .string => if (std.meta.stringToEnum(SortOrder, value.as_str(&ev.o, v))) |order| {
            return order == .desc;
        },
        else => {},
    }
    return usage_error(ev, args, i, .sort_by, "\"asc\", \"desc\" or a boolean");
}

/// sort_by(list, key_or_fn?, order?): a new list in the order of `item[key]`, `fn(item, i)` or
/// the item itself; `list` stays as it is. The order is "asc" (or nil, false) or "desc" (or
/// true). Numbers come before strings, a nil key is last, and items with equal keys keep the
/// order of the input.
fn lib_sort_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "sort_by";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .sort_by);
    const selector = try selector_arg(ev, args, 1, .sort_by, true);
    const desc = try order_arg(ev, args, 2);
    var out = try new_out(ev, f);
    const l = list orelse return ret_out(ev, out);
    var entries: std.ArrayList(Entry) = .empty;
    try entries.ensureTotalCapacity(ev.arena, @intCast(l.n));
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (item.kind == .nil) continue;
        const key = try select(ev, selector, item, i);
        entries.appendAssumeCapacity(.{ .key = key, .item = item, .class = key_class(key) });
    }
    std.sort.block(Entry, entries.items, Order{ .o = &ev.o, .desc = desc }, entry_less);
    for (entries.items) |entry| try push(ev, &out, name, entry.item);
    return ret_out(ev, out);
}

/// keys(t): the keys of t, numbers in rising order, then strings in byte order, then any other
/// key in the table's order.
fn lib_keys(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "keys";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    var out = try new_out(ev, f);
    switch (source.kind) {
        .nil => return ret_out(ev, out),
        .table => {},
        else => return usage_error(ev, args, 0, .keys, "a table"),
    }
    var entries: std.ArrayList(Entry) = .empty;
    var key = NIL;
    while (true) {
        try eval.tick(ev, 0);
        const entry = value.table_next(&ev.o, source.u.t, key) orelse break;
        if (entry.k.kind == .nil) break;
        key = entry.k;
        if (entries.items.len >= ITEMS_MAX) {
            return too_many(ev, name, @intCast(entries.items.len + 1));
        }
        try entries.append(ev.arena, .{ .key = key, .item = key, .class = key_class(key) });
    }
    std.sort.block(Entry, entries.items, Order{ .o = &ev.o, .desc = false }, entry_less);
    for (entries.items) |entry| try push(ev, &out, name, entry.item);
    return ret_out(ev, out);
}

// ---- split

/// split(text, sep?): the parts of text between each literal `sep` (default "\n"). Two
/// separators in a row, or one at an end, give an empty part; text with no separator is one part.
fn lib_split(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "split";
    try eval.check_stop(ev, 0);
    const text = try string_pattern.as_text(ev, arg(args, 0));
    const sep = arg(args, 1);
    var out = try new_out(ev, f);
    switch (text.kind) {
        .nil, .string => {},
        else => return usage_error(ev, args, 0, .split, "a string"),
    }
    switch (sep.kind) {
        .nil, .string => {},
        else => return usage_error(ev, args, 1, .split, "a string"),
    }
    if (sep.kind == .string and sep.n == 0) return eval.throw_at_caller(
        ev,
        "split: the separator is empty; give one or more characters (the default is \"\\n\")",
    );
    if (text.kind == .nil) return ret_out(ev, out);
    var at: usize = 0;
    // Bounded by ITEMS_MAX: the part after it throws.
    while (true) {
        try eval.tick(ev, 0);
        // read again each time: a new string can move the byte store
        const bytes = value.as_str(&ev.o, text);
        const needle = if (sep.kind == .string) value.as_str(&ev.o, sep) else "\n";
        const hit = std.mem.findPos(u8, bytes, at, needle);
        const end = hit orelse bytes.len;
        if (out.n >= ITEMS_MAX) return too_many(ev, name, out.n + 1);
        try push(ev, &out, name, try value.str_copy(&ev.o, ev.arena, bytes[at..end]));
        if (hit == null) break;
        at = end + needle.len;
    }
    return ret_out(ev, out);
}

/// join(list, sep?): joins the string/number items of list (or a tool result's rows/items/lines)
/// with sep (default "\n"), skipping nil items.
fn lib_join(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .join);
    const sep_val = arg(args, 1);
    switch (sep_val.kind) {
        .nil, .string => {},
        else => return usage_error(ev, args, 1, .join, "a string"),
    }
    const l = list orelse return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, ""));
    var buf: std.ArrayList(u8) = .empty;
    var written: i64 = 0;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (item.kind == .nil) continue;
        const piece: Value = switch (item.kind) {
            .string => item,
            .int, .float => try meta.tostring_value(ev, item),
            .table => blk: {
                if (ev.o.tables.items(.meta)[@backingInt(item.u.t)] == .text) {
                    break :blk try meta.tostring_value(ev, item);
                }
                const msg = try ev.arena.print(
                    "{s}: item {d} is table, not a string or number",
                    .{ Helper.join.usage(), i },
                );
                return eval.throw_at_caller(ev, msg);
            },
            else => {
                const msg = try ev.arena.print(
                    "{s}: item {d} is {s}, not a string or number",
                    .{ Helper.join.usage(), i, value.type_name(item) },
                );
                return eval.throw_at_caller(ev, msg);
            },
        };
        const sep = if (sep_val.kind == .string) value.as_str(&ev.o, sep_val) else "\n";
        const s = value.as_str(&ev.o, piece);
        const add_len = (if (written > 0) sep.len else 0) + s.len;
        if (buf.items.len + add_len > JOIN_BYTES_MAX) {
            return eval.throw_at_caller(ev, "join: result exceeds 16 MiB");
        }
        if (written > 0) try buf.appendSlice(ev.arena, sep);
        try buf.appendSlice(ev.arena, s);
        written += 1;
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, buf.items));
}

// ---- take, sum, stats, first, index_by, values

/// take(list, n, offset?): slices `list` (or a tool result's rows/items/lines). For `n >= 0`,
/// takes up to `n` items starting at 1-based `offset` (default 1). For `n < 0`, takes the last
/// `-n` items (`offset` must be omitted).
fn lib_take(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "take";
    try eval.check_stop(ev, 0);
    const first_val = arg(args, 0);
    const list: ?List = if (first_val.kind == .string) blk: {
        const lines_tbl = try split_lines_table(ev, value.as_str(&ev.o, first_val));
        break :blk .{ .t = lines_tbl, .n = value.raw_len(&ev.o, lines_tbl) };
    } else try list_arg(ev, args, 0, .take);
    const n_val = arg(args, 1);
    if (n_val.kind != .int) return usage_error(ev, args, 1, .take, "an integer");
    const n = n_val.u.i;
    const off_val = arg(args, 2);
    const offset: i64 = switch (off_val.kind) {
        .nil => 1,
        .int => blk: {
            if (n < 0) return eval.throw_at_caller(
                ev,
                "take(list, n, offset?): offset cannot be combined with a negative n",
            );
            if (off_val.u.i < 1) return usage_error(ev, args, 2, .take, "a positive integer");
            break :blk off_val.u.i;
        },
        else => return usage_error(ev, args, 2, .take, "a positive integer"),
    };
    var out = try new_out(ev, f);
    const l = list orelse return ret_out(ev, out);
    if (n == 0 or l.n == 0) return ret_out(ev, out);
    var start: i64 = 1;
    var end: i64 = 0;
    if (n > 0) {
        if (offset > l.n) return ret_out(ev, out);
        start = offset;
        const span = l.n - start + 1;
        end = start + @min(n, span) - 1;
    } else {
        const want: u64 = @abs(n);
        const total: u64 = @intCast(l.n);
        start = if (want >= total) 1 else l.n - @as(i64, @intCast(want)) + 1;
        end = l.n;
    }
    var i = start;
    while (i <= end) : (i += 1) {
        try eval.tick(ev, 0);
        try push(ev, &out, name, try table_meta.tget(ev, l.t, i));
    }
    return ret_out(ev, out);
}

const NumericSummary = struct {
    count: i64 = 0,
    int_sum: i64 = 0,
    float_sum: f64 = 0,
    is_float: bool = false,
    min_val: Value = NIL,
    max_val: Value = NIL,

    fn add(summary: *NumericSummary, v: Value) void {
        if (summary.count == 0) {
            summary.min_val = v;
            summary.max_val = v;
        } else {
            if (value.lt_num(v, summary.min_val)) summary.min_val = v;
            if (value.lt_num(summary.max_val, v)) summary.max_val = v;
        }
        summary.count += 1;
        switch (v.kind) {
            .int => {
                if (summary.is_float) {
                    summary.float_sum += @floatFromInt(v.u.i);
                } else {
                    const res = @addWithOverflow(summary.int_sum, v.u.i);
                    if (res[1] != 0) {
                        summary.float_sum = @as(f64, @floatFromInt(summary.int_sum)) +
                            @as(f64, @floatFromInt(v.u.i));
                        summary.is_float = true;
                    } else {
                        summary.int_sum = res[0];
                    }
                }
            },
            .float => {
                if (!summary.is_float) {
                    summary.float_sum = @floatFromInt(summary.int_sum);
                    summary.is_float = true;
                }
                summary.float_sum += v.u.f;
            },
            else => unreachable,
        }
    }

    fn sum_value(summary: NumericSummary) Value {
        return if (summary.is_float)
            value.float_value(summary.float_sum)
        else
            value.int_value(summary.int_sum);
    }

    fn sum_f64(summary: NumericSummary) f64 {
        return if (summary.is_float) summary.float_sum else @floatFromInt(summary.int_sum);
    }
};

fn summarize_numbers(ev: *Eval, args: []const Value, helper: Helper) Error!NumericSummary {
    const list = try list_arg(ev, args, 0, helper);
    const selector = try selector_arg(ev, args, 1, helper, true);
    var summary: NumericSummary = .{};
    const l = list orelse return summary;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (item.kind == .nil) continue;
        const v = try select(ev, selector, item, i);
        switch (v.kind) {
            .nil => continue,
            .int => summary.add(v),
            .float => {
                if (is_nan(v)) continue;
                summary.add(v);
            },
            else => {
                const msg = try ev.arena.print(
                    "{s}: item {d} is {s}, not a number",
                    .{ helper.usage(), i, value.type_name(v) },
                );
                return eval.throw_at_caller(ev, msg);
            },
        }
    }
    return summary;
}

/// sum(list, key_or_fn?): sums numeric values (or `item[key]`, or `fn(item, i)`), skipping nil.
fn lib_sum(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const summary = try summarize_numbers(ev, args, .sum);
    return lib.ret1(ev, summary.sum_value());
}

/// stats(list, key_or_fn?): single-pass numeric summary `{count, sum, min, max, avg}` (`{count=0,
/// sum=0}` when empty).
fn lib_stats(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const summary = try summarize_numbers(ev, args, .stats);
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    try value.raw_set(
        &ev.o,
        ev.arena,
        out,
        try value.str_copy(&ev.o, ev.arena, "count"),
        value.int_value(summary.count),
    );
    try value.raw_set(
        &ev.o,
        ev.arena,
        out,
        try value.str_copy(&ev.o, ev.arena, "sum"),
        summary.sum_value(),
    );
    if (summary.count > 0) {
        try value.raw_set(
            &ev.o,
            ev.arena,
            out,
            try value.str_copy(&ev.o, ev.arena, "min"),
            summary.min_val,
        );
        try value.raw_set(
            &ev.o,
            ev.arena,
            out,
            try value.str_copy(&ev.o, ev.arena, "max"),
            summary.max_val,
        );
        const avg = summary.sum_f64() / @as(f64, @floatFromInt(summary.count));
        try value.raw_set(
            &ev.o,
            ev.arena,
            out,
            try value.str_copy(&ev.o, ev.arena, "avg"),
            value.float_value(avg),
        );
    }
    return lib.ret1(ev, value.table_value(out));
}

/// first(list, pred?): returns the first non-nil item, or the first item matching `pred`
/// (same forms as `filter`), or nil.
fn lib_first(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .first);
    const predicate = try predicate_arg(ev, args, 1, .first, true);
    const l = list orelse return lib.ret1(ev, NIL);
    var rx_cache = regex.Cache.init(ev.arena);
    defer rx_cache.deinit();
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (predicate == .all) {
            if (item.kind != .nil) return lib.ret1(ev, item);
        } else if (try matches(ev, predicate, item, i, &rx_cache)) {
            return lib.ret1(ev, item);
        }
    }
    return lib.ret1(ev, NIL);
}
/// index_by(list, key_or_fn): lookup object `{[key] = item}` (last item wins on duplicate keys;
/// nil/NaN keys are skipped).
fn lib_index_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .index_by);
    const selector = try selector_arg(ev, args, 1, .index_by, false);
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    const l = list orelse return lib.ret1(ev, value.table_value(out));
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        if (item.kind == .nil) continue;
        const raw = try select(ev, selector, item, i);
        const key = (try stringify_group_key(ev, raw, "index_by", i)) orelse continue;
        try value.raw_set(&ev.o, ev.arena, out, key, item);
    }
    return lib.ret1(ev, value.table_value(out));
}

/// values(t): the values of `t`, in the deterministic `keys(t)` order.
fn lib_values(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const name = "values";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    var out = try new_out(ev, f);
    switch (source.kind) {
        .nil => return ret_out(ev, out),
        .table => {},
        else => return usage_error(ev, args, 0, .values, "a table"),
    }
    var entries: std.ArrayList(Entry) = .empty;
    var key = NIL;
    while (true) {
        try eval.tick(ev, 0);
        const entry = value.table_next(&ev.o, source.u.t, key) orelse break;
        if (entry.k.kind == .nil) break;
        key = entry.k;
        if (entries.items.len >= ITEMS_MAX) {
            return too_many(ev, name, @intCast(entries.items.len + 1));
        }
        try entries.append(ev.arena, .{ .key = key, .item = entry.v, .class = key_class(key) });
    }
    std.sort.block(Entry, entries.items, Order{ .o = &ev.o, .desc = false }, entry_less);
    for (entries.items) |entry| try push(ev, &out, name, entry.item);
    return ret_out(ev, out);
}

// ---- tests

const testing = std.testing;
const engine = @import("../lua/engine.zig");
const host = @import("../lua/host.zig");

/// Marks a table as a text-like tool result, as the host does for the result of a tool call.
fn test_result(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = try lib.check_table(ev, args, 0, "result");
    ev.o.tables.items(.meta)[@backingInt(t)] = .text;
    return lib.ret1(ev, args[0]);
}

fn register_for_test(ev: *Eval) Error!void {
    try register(ev);
    try lib.set_fn(ev, ev.globals, "result", test_result);
}

/// Runs script with the helpers set and compares all its output (text, results and the error).
fn expect_output(script: []const u8, expected: []const u8) !void {
    const gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer_host: host.WriterHost = .{
        .text = &out.writer,
        .console = &out.writer,
        .err = &out.writer,
    };
    _ = try engine.run(gpa, writer_host.host(), script, .{ .setup = register_for_test });
    try testing.expectEqualStrings(expected, out.written());
}

test "data helpers: register sets each name as a global function" {
    inline for (HELPER_NAMES) |name| {
        try expect_output("print(type(" ++ name ++ "))", "function\n");
    }
}

test "data helpers: the tool call pipeline gives a TOON table" {
    try expect_output(
        \\local rows = {
        \\  {role = "user", content = "hi"},
        \\  {role = "assistant", content = {
        \\    {type = "text", text = "ok"},
        \\    {type = "toolCall", name = "codemode", code = "a\nb\nc"}}},
        \\  {role = "assistant", content = {{type = "toolCall", name = "read", code = "x"}}},
        \\  {role = "toolResult", content = {{type = "toolCall", name = "no", code = ""}}},
        \\}
        \\local calls = filter(flat_map(filter(rows, {role = "assistant"}), "content"),
        \\  {type = "toolCall"})
        \\print(map(calls, function(c, i)
        \\  return {n = i, tool = c.name, lines = count(c.code, "\n") + 1}
        \\end))
    ,
        \\[2]{lines,n,tool}:
        \\  3,1,codemode
        \\  1,2,read
        \\
    );
}

test "data helpers: filter, map and flat_map" {
    try expect_output(
        \\local list = {5, 6, 7, 8}
        \\print(table.concat(filter(list, function(v, i) return v % 2 == 0 and i > 2 end), ","))
        \\local rows = {{k = "a", v = 1}, "text", {k = "b"}, {k = "a", v = 3}}
        \\print(#filter(rows, {k = "a"}), #filter(rows, {k = "a", v = 3}), #filter(rows, {}))
        \\print(table.concat(map(rows, "v"), ","))
        \\print(table.concat(map(rows, function(r, i) if i ~= 2 then return r.k .. i end end), ","))
        \\local nested = {{t = {1, 2}}, {t = "s"}, {}, {t = {}}, {t = {x = 1}}, {t = {3}}}
        \\local flat = flat_map(nested, "t")
        \\print(#flat, flat[1], flat[2], flat[3], flat[4].x, flat[5])
        \\print(table.concat(flat_map({1, 2}, function(v) return {v, v * 10} end), ","))
        \\print(#list, #rows)
    ,
        \\8
        \\2 1 3
        \\1,3
        \\a1,b3,a4
        \\5 1 2 s 1 3
        \\1,10,2,20
        \\4 4
        \\
    );
}

test "data helpers: count" {
    try expect_output(
        \\print(count("a\nb\nc", "\n"), count("aXbXXc", "X"), count("a1b22c333", "%d+"))
        \\print(count("abc", ""), count("", "x"), count("a.b.c", "%."))
        \\local list = {{ok = true}, {ok = false}, {ok = true}, 4}
        \\print(count(list), count({x = 1, y = 2}), count({}), count(nil))
        \\print(count(list, {ok = true}), count(list, function(v, i) return i > 1 end))
    ,
        \\2 3 3
        \\4 0 2
        \\4 2 0 0
        \\2 3
        \\
    );
}

test "data helpers: count with a string reads the content, the rows or the text of a result" {
    try expect_output(
        \\local r = result({rows = {{error = "x", path = "a"}, {path = "b"}, {error = "y"}},
        \\  text = "a: error x\nb: ok\nc: error y, error z"})
        \\print(count(r), count(r, {path = "a"}), count(r, function(row) return row.error end))
        \\print(count(r, "error"), count(r, "path"), count(r, "%a: "), count(r, "absent"))
        \\print(count(r, "error", false), count(r, "%a: ", false), count(r, "error", true),
        \\  count(r, "%a: ", true))
        \\print(count(r.rows, "error"), count(r.rows, "path"), count(r.rows, "absent"))
        \\local file = result({content = "TODO a\nx TODO\n", lines = "1-2",
        \\  text = "1\tTODO a\n2\tx TODO", rows = {{TODO = true}}})
        \\print(count(file, "TODO"), count(file, "\n"), count(file, "a\nx", true),
        \\  count(file, ".", true), count(file, "TODO", false))
        \\local items = result({items = {{a = {b = 1}}, {a = {}}, {a = {b = false}}, {a = {b = 0}}},
        \\  text = "a.b axb"})
        \\print(count(items, "a.b"), count(items, "a.b", true), count(items, "a.b", false),
        \\  count(items, "a"))
        \\local plain = result({text = "x.y x-y (x)", lines = {"x.y x-y (x)"}})
        \\print(count(plain, "x"), count(plain, "(x)", true), count(plain, "x-y", true),
        \\  count(plain, ".", true), count(plain), count(result({lines = {"a", "b"}})))
    ,
        \\3 1 2
        \\2 2 0 0
        \\3 3 3 0
        \\2 2 0
        \\2 2 1 0 2
        \\2 1 2 4
        \\3 1 1 1 1 2
        \\
    );
}

test "data helpers: count with plain counts literal text that does not overlap" {
    try expect_output(
        \\print(count("a.b.c", ".", true), count("a.b.c", "."), count("a.b.c", ".", false))
        \\print(count("a-b--c", "-", true), count("f(x) f(x)", "f(x)", true),
        \\  count("50% of 100%", "%", true), count("[a] [a]", "[a]", true))
        \\print(count("aaaa", "aa", true), count("abc", "b", false), count("abc", "x", true),
        \\  count("", "x", true), count(nil, "x", true))
        \\print(count("a^b$c*d+e?", "^", true), count("a^b$c*d+e?", "$c*d+e?", true))
    ,
        \\2 5 5
        \\3 2 2 2
        \\2 1 0 0 0
        \\1 1
        \\
    );
}

test "data helpers: group_by with no key groups each item by its own value" {
    try expect_output(
        \\local groups = group_by({"zig", "md", "zig", 7, 7.5, true, false, "zig", 0/0})
        \\print(table.concat(keys(groups), ","))
        \\print(#groups.zig, #groups.md, groups["7"][1], groups["7.5"][1], groups["true"][1],
        \\  groups["false"][1])
        \\local r = result({rows = {{ext = "zig"}, {ext = "md"}, {ext = "zig"}}})
        \\print(group_by(map(r, "ext")))
        \\print(count(group_by(nil)), count(group_by({})))
        \\print(pcall(group_by, {{}}))
    ,
        "7,7.5,false,md,true,zig\n" ++
            "3 1 7 7.5 true false\n" ++
            "md[1]: md\n" ++
            "zig[2]: zig,zig\n" ++
            "0 0\n" ++
            "false [string \"codemode\"]:8: group_by: the group key of item 1 is a table; " ++
            "use a string or a number\n",
    );
}

test "data helpers: uniq and group_by" {
    try expect_output(
        \\print(table.concat(uniq({3, "a", 3, 1.5, "a", 1.5, 3.0, true, true}), ","))
        \\local rows = {{k = "b", n = 1}, {k = "a", n = 2}, {k = "b", n = 3}, {n = 4},
        \\  {k = 7, n = 5}}
        \\print(table.concat(map(uniq(rows, "k"), "n"), ","))
        \\print(table.concat(map(uniq(rows, function(r) return r.n % 2 end), "n"), ","))
        \\local groups = group_by(rows, "k")
        \\print(table.concat(keys(groups), ","))
        \\print(table.concat(map(groups.b, "n"), ","), #groups.a, groups["7"][1].n, groups[7])
        \\local by_fn = group_by(rows, function(r) return r.n > 2 end)
        \\print(#by_fn["true"], #by_fn["false"], #rows)
        \\print(group_by({{code = 200}, {code = 1.5}, {code = 200}}, "code"))
    ,
        \\3,a,1.5,true
        \\1,2,5
        \\1,2
        \\7,a,b
        \\1,3 1 5 nil
        \\3 2 5
        \\"1.5"[1]{code}:
        \\  1.5
        \\"200"[2]{code}:
        \\  200
        \\  200
        \\
    );
}

test "data helpers: sort_by, keys and split" {
    try expect_output(
        \\local rows = {{k = "b", n = 2}, {k = "a", n = 10}, {n = 0}, {k = "c", n = 2.5},
        \\  {k = "a", n = 2}}
        \\print(table.concat(map(sort_by(rows, "n"), "n"), ","))
        \\print(table.concat(map(sort_by(rows, "n", true), "n"), ","))
        \\print(table.concat(map(sort_by(rows, "k"), "n"), ","))
        \\print(table.concat(map(sort_by(rows, "k", true), "n"), ","))
        \\print(table.concat(map(sort_by(rows, function(r) return -r.n end), "n"), ","))
        \\print(table.concat(map(rows, "n"), ","))
        \\print(table.concat(sort_by({3, "b", 1, "a", 2}), ","))
        \\print(table.concat(keys({b = 1, [10] = 1, a = 1, [2] = 1, "x"}), ","))
        \\print(table.concat(split("a\nb\n\nc"), "|"), #split("a\n"), #split(""))
        \\print(table.concat(split("a, b, c", ", "), "|"), table.concat(split("a.b", "."), "|"))
    ,
        \\0,2,2,2.5,10
        \\10,2.5,2,2,0
        \\10,2,2,2.5,0
        \\2.5,2,10,2,0
        \\10,2.5,2,2,0
        \\2,10,0,2.5,2
        \\1,2,3,a,b
        \\1,2,10,a,b
        \\a|b||c 2 1
        \\a|b|c a|b
        \\
    );
}

test "data helpers: nil inputs give empty results" {
    try expect_output(
        \\print(#filter(nil, {}), #map(nil, "k"), #flat_map(nil, "k"))
        \\print(count(nil), #uniq(nil), count(group_by(nil, "k")), #sort_by(nil, "k"))
        \\print(#keys(nil), #split(nil), #keys({}), #sort_by({}))
    ,
        \\0 0 0
        \\0 0 0 0
        \\0 0 0 0
        \\
    );
}

test "data helpers: a tool result in the place of a list gives its rows, items or lines" {
    try expect_output(
        \\local r = result({rows = {{ext = "zig", path = "a", n = 2},
        \\  {ext = "md", path = "b", n = 1}}, total = 2})
        \\print(#filter(r, {ext = "zig"}), table.concat(map(r, "path"), ","), count(r),
        \\  count(r, {ext = "md"}))
        \\print(#uniq(r, "ext"), #group_by(r, "ext").zig, sort_by(r, "n")[1].path,
        \\  #flat_map(r, "path"))
        \\print(#filter(result({items = {1, 2}}), function() return true end),
        \\  #map(result({lines = {"x"}}), function(v) return v end))
        \\print(table.concat(keys(r), ","))
    ,
        \\1 a,b 2 1
        \\2 1 b 2
        \\2 1
        \\rows,total
        \\
    );
}

test "data helpers: sort_by takes asc, desc or a boolean as its order" {
    try expect_output(
        \\local rows = {{n = 1}, {n = 3}, {n = 2}}
        \\local function ns(list) return table.concat(map(list, "n"), ",") end
        \\print(ns(sort_by(rows, "n", "asc")), ns(sort_by(rows, "n", "desc")),
        \\  ns(sort_by(rows, "n", false)), ns(sort_by(rows, "n", true)), ns(sort_by(rows, "n")))
        \\print(pcall(sort_by, rows, "n", "up"))
        \\print(pcall(sort_by, rows, "n", 1))
    ,
        "1,2,3 3,2,1 1,2,3 3,2,1 1,2,3\n" ++
            "false [string \"codemode\"]:5: sort_by(list, key|fn?, \"asc\"|\"desc\"|bool?): " ++
            "argument 3 is string, not \"asc\", \"desc\" or a boolean\n" ++
            "false [string \"codemode\"]:6: sort_by(list, key|fn?, \"asc\"|\"desc\"|bool?): " ++
            "argument 3 is number, not \"asc\", \"desc\" or a boolean\n",
    );
}

test "data helpers: a dotted key is a path, and a string key is a truthy test" {
    try expect_output(
        \\local calls = {{arguments = {code = "x"}}, {arguments = {}},
        \\  {["a.b"] = "whole", a = {b = "part"}}, "text", {arguments = "s"}, {a = {b = "deep"}}}
        \\print(table.concat(map(calls, "arguments.code"), ","), #filter(calls, "arguments.code"),
        \\  count(calls, "arguments.code"))
        \\print(table.concat(map(calls, "a.b"), ","), #filter(calls, "arguments"),
        \\  count({{ok = false}, {ok = true}}, "ok"), #map(calls, "arguments.code.deep"))
        \\print(#uniq(calls, "a.b"), group_by(calls, "a.b").deep[1].a.b,
        \\  sort_by(calls, "a.b", "desc")[1]["a.b"])
        \\print(pcall(map, calls, string.rep("a.", 16) .. "a"))
    ,
        "x 1 1\n" ++
            "whole,deep 3 1 0\n" ++
            "2 deep whole\n" ++
            "false [string \"codemode\"]:9: map(list, \"key\"|fn): " ++
            "the key path has over 16 parts\n",
    );
}

test "data helpers: argument errors" {
    const prefix = "false [string \"codemode\"]:1: ";
    const count_usage = "count(list, {k=v|op}|\"key\"|fn?) | count(str|result, pat, plain?): ";
    const filter_usage = "filter(list|str, {k=v|op}|op|\"key\"|fn): ";
    const cases = [_]struct { script: []const u8, message: []const u8 }{
        .{
            .script = "print(pcall(filter, 5, {}))",
            .message = filter_usage ++ "argument 1 is number, not a table or a string " ++
                "(on read{}/run{}, .lines is a line count; pass r directly or r.text)",
        },
        .{
            .script = "print(pcall(filter, {}))",
            .message = filter_usage ++ "argument 2 is no value, " ++
                "not a table, a string or a function",
        },
        .{
            .script = "print(pcall(map, {}, true))",
            .message = "map(list, \"key\"|fn): argument 2 is boolean, " ++
                "not a string, an integer or a function",
        },
        .{
            .script = "print(pcall(sort_by, setmetatable({}, {__len = function() return -1 end})))",
            .message = "sort_by(list, key|fn?, \"asc\"|\"desc\"|bool?): " ++
                "argument 1 has a negative length",
        },
        .{
            .script = "print(pcall(count, 'abc'))",
            .message = count_usage ++ "argument 2 is no value, not a string pattern",
        },
        .{
            .script = "print(pcall(count, 5))",
            .message = count_usage ++ "argument 1 is number, not a string or a table",
        },
        .{
            .script = "print(pcall(count, result({text = 'abc'})))",
            .message = count_usage ++ "argument 2 is no value, not a string pattern",
        },
        .{
            .script = "print(pcall(count, 'abc', 'b', 1))",
            .message = count_usage ++ "argument 3 is number, not a boolean",
        },
        .{
            .script = "print(pcall(count, {1, 2}, 'k', true))",
            .message = count_usage ++ "argument 3 (plain) counts in a text; " ++
                "argument 1 is a list with no text",
        },
        .{
            .script = "print(pcall(count, 'abc', '', true))",
            .message = "count: the plain text is empty; give one or more characters",
        },
        .{
            .script = "print(pcall(count, 'abc', '%'))",
            .message = "count(str, pat): malformed pattern (ends with '%')",
        },
        .{
            .script = "print(pcall(group_by, {{k = {}}}, 'k'))",
            .message = "group_by: the group key of item 1 is a table; use a string or a number",
        },
        .{
            .script = "print(pcall(split, 'a', ''))",
            .message = "split: the separator is empty; give one or more characters " ++
                "(the default is \"\\n\")",
        },
        .{
            .script = "print(pcall(split, string.rep('\\n', 262144)))",
            .message = "split: 262145 items, over the 262144 one call takes; " ++
                "do the work in parts",
        },
        .{
            .script = "print(pcall(keys, 'x'))",
            .message = "keys(tbl): argument 1 is string, not a table",
        },
        .{
            .script = "print(pcall(filter, {'a'}, {match = '['}))",
            .message = "filter: invalid match regex \"[\": BadRegex (unclosed '[' or '(' - " ++
                "escape literal brackets); use {contains=\"...\"} for literal match",
        },
    };
    for (cases) |case| {
        var buffer: [256]u8 = undefined;
        const expected = try std.mem.print(&buffer, "{s}{s}\n", .{ prefix, case.message });
        try expect_output(case.script, expected);
    }
}

test "data helpers: a list with __len and __index is read through its metatable" {
    try expect_output(
        \\local list = setmetatable({}, {
        \\  __len = function() return 3 end,
        \\  __index = function(t, i) return i * 10 end})
        \\print(table.concat(sort_by(list, nil, true), ","))
    ,
        \\30,20,10
        \\
    );
}

test "data helpers: filter supports operators on table fields, string lists, and text lines" {
    try expect_output(
        \\local rows = {
        \\  {path = "src/a_test.zig", lines = 120, role = "def", meta = {tag = "core"}},
        \\  {path = "src/b.zig", lines = 40, role = "comment", meta = {tag = "aux"}},
        \\  {path = "docs/guide.md", lines = 300, role = "ref", meta = {tag = "core"}},
        \\}
        \\local r1 = filter(rows, {path = {contains = "src/"}, role = {ne = "comment"}})
        \\print(join(map(r1, "path"), ","))
        \\local r2 = filter(rows, {path = {suffix = ".zig"}, lines = {ge = 100}})
        \\print(join(map(r2, "path"), ","))
        \\print(join(map(filter(rows, {["meta.tag"] = "core", lines = {gt = 200}}), "path"), ","))
        \\print(join(map(filter(rows, {role = {["in"] = {"def", "ref"}}}), "role"), ","))
        \\print(count(rows, {path = {match = "test|guide"}}))
        \\print(join(filter({"a_test.zig", "b.zig", "c_test.zig"}, {contains = "test"}), ","))
        \\print(join(filter("ok 1\nFAIL: bad\nwarn: slow\r\nok 2\n", {match = "FAIL|warn"}), " | "))
        \\local res = result({text = "pass\nerror: boom\nfail: x"})
        \\print(join(filter(res, {match = "error|fail"}), ";"))
    ,
        \\src/a_test.zig
        \\src/a_test.zig
        \\docs/guide.md
        \\def,ref
        \\2
        \\a_test.zig,c_test.zig
        \\FAIL: bad | warn: slow
        \\error: boom;fail: x
        \\
    );
}

test "data helpers: join unwraps tool results, skips nil, and defaults to newline" {
    try expect_output(
        \\print(join({"a", 2, "c"}, "-"))
        \\print(join({"x", "y"}))
        \\print(join(nil, ","))
        \\local sparse = setmetatable({[1] = "p", [3] = "q"}, {__len = function() return 3 end})
        \\print(join(sparse, ":"))
        \\local r = result({lines = {"first", "second"}})
        \\print(join(r, "/"))
    ,
        \\a-2-c
        \\x
        \\y
        \\
        \\p:q
        \\first/second
        \\
    );
}

test "data helpers: re.find_all collects full matches, single captures, and capture tables" {
    try expect_output(
        \\print(join(re.find_all("a=1 b=22 c=333", "\\d+"), ","))
        \\print(join(re.find_all("k:foo k:bar", "k:(\\w+)"), ","))
        \\local pairs_out = re.find_all("x=1 y=2", "(\\w+)=(\\d+)")
        \\print(join(map(pairs_out, function(p) return p[1] .. ":" .. p[2] end), " "))
        \\print(#re.find_all("nothing", "\\d+"))
        \\local r = result({text = "err: alpha\nerr: beta"})
        \\print(join(re.find_all(r, "err: (\\w+)"), ","))
    ,
        \\1,22,333
        \\foo,bar
        \\x:1 y:2
        \\0
        \\alpha,beta
        \\
    );
}

test "data helpers: count_by, take, sum, stats, first, index_by, values, and 1-arg flat_map" {
    try expect_output(
        \\local rows = {
        \\  {id = "a", kind = "err", cost = 2},
        \\  {id = "b", kind = "ok", cost = 5},
        \\  {id = "c", kind = "err", cost = 3},
        \\  {id = "d", kind = "warn", cost = 10},
        \\  {id = "e", kind = "err", cost = 4},
        \\}
        \\local top = count_by(rows, "kind", 2)
        \\print(join(map(top, function(x) return x.key .. "=" .. x.count end), ","))
        \\local cb2 = count_by({"x", "y", "x"})
        \\print(join(map(cb2, function(x) return x.key .. ":" .. x.count end), ","))
        \\local c1, c2 = count_by({"x", "y", "x"}, 1)[1], count_by({"x", "y", "x"}, "", 1)[1]
        \\print(c1.key .. ":" .. c2.count)
        \\print(join(map(take(rows, 2), "id"), ","))
        \\print(join(map(take(rows, 2, 3), "id"), ","))
        \\print(join(map(take(rows, -2), "id"), ","))
        \\print(sum(rows, "cost"))
        \\print(sum({1.5, 2.5, 1}))
        \\local st = stats(rows, "cost")
        \\print(st.count .. " " .. st.sum .. " " .. st.min .. " " .. st.max .. " " .. st.avg)
        \\local hit = first(rows, {cost = {ge = 5}})
        \\print(hit.id, first(rows).id, first(rows, {kind = "missing"}) == nil)
        \\local by_id = index_by(rows, "id")
        \\print(by_id.d.kind, by_id.d.cost)
        \\print(join(values({b = 2, a = 1, c = 3}), ","))
        \\print(join(flat_map({{"p", "q"}, {"r"}, "s"}), "-"))
    ,
        \\err=3,ok=1
        \\x:2,y:1
        \\x:2
        \\a,b
        \\c,d
        \\d,e
        \\24
        \\5.0
        \\5 24 2 10 4.8
        \\b a true
        \\warn 10
        \\1,2,3
        \\p-q-r-s
        \\
    );
}

test "data helpers: new helpers unwrap tool results and tolerate nil" {
    try expect_output(
        \\local r = result({items = {
        \\  {tool = "read", ms = 10}, {tool = "read", ms = 20}, {tool = "edit", ms = 30},
        \\}})
        \\local top = count_by(r, "tool")[1]
        \\print(top.key .. ":" .. top.count)
        \\print(#take(r, 2) .. ":" .. #take(nil, 5))
        \\print(sum(r, "ms") .. ":" .. sum(nil))
        \\print(stats(nil).count .. ":" .. stats(nil).sum)
        \\print(first(r, {tool = "edit"}).ms, first(nil, {tool = "x"}) == nil)
        \\print(index_by(r, "tool").read.ms)
        \\print(#values(nil))
        \\local batches = {
        \\  result({items = {{id = "a"}, {id = "b"}}}),
        \\  result({items = {}}),
        \\  result({rows = {{id = "c"}}}),
        \\  {id = "d"},
        \\}
        \\print(join(map(flat_map(batches, function(b) return b end), "id"), ","))
        \\print(join(map(flat_map(batches), "id"), ","))
    ,
        \\read:2
        \\2:0
        \\60:0
        \\0:0
        \\30 true
        \\20
        \\0
        \\a,b,c,d
        \\a,b,c,d
        \\
    );
}

test "data helpers: take unwraps tool results whose lines field is a count and hints on numbers" {
    try expect_output(
        \\local r = result({lines = 3, content = "a\nb\nc"})
        \\print(join(take(r, -2), ","))
        \\local ok, err = pcall(take, r.lines, -2)
        \\print(ok, err:find("line count", 1, true) ~= nil)
    ,
        \\b,c
        \\false true
        \\
    );
}

test "data helpers: take accepts strings and filter/take hint on function (string.lines)" {
    try expect_output(
        \\print(join(take("l1\nl2\nl3\nl4", 2), ","))
        \\print(join(take("l1\nl2\nl3\nl4", -2), ","))
        \\print(join(take("l1\nl2\nl3\nl4", 2, 2), ","))
        \\local f = function() end
        \\local ok1, e1 = pcall(filter, f, {match = "x"})
        \\local ok2, e2 = pcall(take, f, 2)
        \\print(ok1, e1:find("string.lines", 1, true) ~= nil)
        \\print(ok2, e2:find("string.lines", 1, true) ~= nil)
    ,
        \\l1,l2
        \\l3,l4
        \\l2,l3
        \\false true
        \\false true
        \\
    );
}
