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
const json = @import("../lua/json.zig");
const lib = @import("../lua/lib.zig");
const meta = @import("../lua/meta.zig");
const table_meta = @import("../lua/table_meta.zig");
const string_pattern = @import("../lua/string_pattern.zig");
const os_date = @import("../lua/support/os_date.zig");
const regex = @import("../regex/regex.zig");
const pipe = @import("data_helpers_pipe.zig");
const def_kind = @import("../scout/def_kind.zig");
const repo_query = @import("../scout/repo_query.zig");
const TestScope = @import("../scout/test_scope.zig");
const lazy_collection = @import("lazy_collection.zig");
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
pub const JOIN_BYTES_MAX: usize = 16 << 20;

pub const HELPER_NAMES = [_][]const u8{
    "where",    "where_any", "having",     "filter",     "reject",    "select",    "rename",    "extend",
    "pluck",    "map",       "flat_map",   "each",       "reduce",    "partition", "or_else",   "count",
    "count_by", "top",       "uniq",       "distinct",   "group_by",  "sort_by",   "order_by",  "take",
    "limit",    "drop",      "offset",     "slice",      "sum",       "stats",     "first",     "last",
    "min_by",   "max_by",    "any",        "every",      "none",      "reverse",   "compact",   "chunk",
    "zip",      "pipe",      "join_by",    "inner_join", "left_join", "semi_join", "intersect", "anti_join",
    "except",   "index_by",  "contains",   "agg",        "top_per",   "window",    "extract",   "union",
    "concat",   "union_all", "keys",       "values",     "entries",   "enumerate", "split",     "join",
    "range",    "iterate",   "take_while", "scan",
};

const RAW_BUILTINS = [_]value.Builtin{
    lib_where,      lib_where_any,  lib_having,    lib_filter,    lib_reject,    lib_select,
    lib_rename,     lib_extend,     lib_pluck,     lib_map,       lib_flat_map,  lib_each,
    lib_reduce,     lib_partition,  lib_or_else,   lib_count,     lib_count_by,  lib_top,
    lib_uniq,       lib_distinct,   lib_group_by,  lib_sort_by,   lib_order_by,  lib_take,
    lib_limit,      lib_drop,       lib_offset,    lib_slice,     lib_sum,       lib_stats,
    lib_first,      lib_last,       lib_min_by,    lib_max_by,    lib_any,       lib_every,
    lib_none,       lib_reverse,    lib_compact,   lib_chunk,     lib_zip,       lib_pipe,
    lib_join_by,    lib_inner_join, lib_left_join, lib_semi_join, lib_intersect, lib_anti_join,
    lib_except,     lib_index_by,   lib_contains,  lib_agg,       lib_top_per,   lib_window,
    lib_extract,    lib_union,      lib_concat,    lib_union_all, lib_keys,      lib_values,
    lib_entries,    lib_enumerate,  lib_split,     lib_join,      lib_range,     lib_iterate,
    lib_take_while, lib_scan,
};

pub const BUILTINS: [HELPER_NAMES.len]value.Builtin = blk: {
    var out: [HELPER_NAMES.len]value.Builtin = undefined;
    for (0..HELPER_NAMES.len) |i| {
        out[i] = soft_wrap(@fromBackingInt(@intCast(i)), RAW_BUILTINS[i]);
    }
    break :blk out;
};

comptime {
    assert(HELPER_NAMES.len == RAW_BUILTINS.len);
}

/// Compacts a multiline error message into a single line (<= 180 B), preserving a short hint.
pub fn compact_error_text(
    arena: std.mem.Allocator,
    raw: []const u8,
) std.mem.Allocator.Error![]const u8 {
    var head: []const u8 = "";
    var hint: []const u8 = "";
    var it = std.mem.splitScalar(u8, raw, '\n');
    while (it.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (head.len == 0) {
            head = trimmed;
            continue;
        }
        if (hint.len == 0 and (std.mem.startsWith(u8, trimmed, "Next step:") or
            std.mem.startsWith(u8, trimmed, "hint:")))
        {
            hint = trimmed;
            break;
        }
    }
    if (head.len == 0) return "read failed";
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, head);
    if (hint.len > 0 and buf.items.len + 2 + hint.len <= 180) {
        try buf.appendSlice(arena, "; ");
        try buf.appendSlice(arena, hint);
    }
    for (buf.items) |*ch| {
        if (ch.* == '\n' or ch.* == '\r' or ch.* == '\t') ch.* = ' ';
    }
    if (buf.items.len > 180) {
        buf.items.len = truncate_utf8(buf.items, 177).len;
        try buf.appendSlice(arena, "...");
    }
    return buf.items;
}

/// Returns a prefix of `s` of at most `max_bytes` bytes that ends on a UTF-8 codepoint boundary.
pub fn truncate_utf8(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var n = max_bytes;
    while (n > 0 and (s[n] & 0xC0) == 0x80) n -= 1;
    return s[0..n];
}

/// Populates `tbl` in-place as a write-tainted soft-error sentinel table matching `try()` shape.
pub fn populate_soft_error_table(ev: *Eval, tbl: TableId, raw_msg: []const u8) Error!Value {
    const ti = @backingInt(tbl);
    ev.o.tables.items(.arr)[ti] = .empty;
    ev.o.tables.items(.keys)[ti] = .empty;
    ev.o.tables.items(.vals)[ti] = .empty;
    ev.o.tables.items(.index)[ti] = .empty;
    ev.o.tables.items(.lazy_plan)[ti] = 0;
    ev.o.tables.items(.soft_error)[ti] = true;
    ev.soft_read_count +|= 1;

    const compact = try compact_error_text(ev.arena, raw_msg);
    const text_bytes = try std.fmt.allocPrint(ev.arena, "error: {s}", .{compact});
    const taint: u16 = eval.TAINT_READ_ERR_MASK | 1;
    var err_val = try value.str_copy(&ev.o, ev.arena, raw_msg);
    err_val.taint_err = taint;
    var text_val = try value.str_copy(&ev.o, ev.arena, text_bytes);
    text_val.taint_err = taint;

    try value.raw_set_str(&ev.o, ev.arena, tbl, "ok", value.FALSE);
    try value.raw_set_str(&ev.o, ev.arena, tbl, "error", err_val);
    try value.raw_set_str(&ev.o, ev.arena, tbl, "text", text_val);
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        tbl,
        "content",
        value.tainted_str_value(.empty, taint),
    );
    for ([_][]const u8{ "rows", "items", "lines" }) |key| {
        const empty_list = try value.new_table(&ev.o, ev.arena, 0, .array);
        try value.raw_set_str(&ev.o, ev.arena, tbl, key, value.table_value(empty_list));
    }
    try value.raw_set_str(&ev.o, ev.arena, tbl, "count", value.int_value(0));

    const tk = try value.str_copy(&ev.o, ev.arena, "text");
    ev.o.tables.items(.meta)[ti] = .text;
    ev.o.tables.items(.result)[ti] = true;
    ev.o.tables.items(.text_key)[ti] = .{ .id = tk.u.s, .n = tk.n };
    return value.table_value(tbl);
}

/// Allocates a new write-tainted soft-error sentinel table.
pub fn make_soft_error_table(ev: *Eval, raw_msg: []const u8) Error!Value {
    const tbl = try value.new_table(&ev.o, ev.arena, 0, .object);
    return populate_soft_error_table(ev, tbl, raw_msg);
}

/// Checks a `:where`/`:filter`/`:having` predicate table for soft-error subquery RHS values
/// (e.g. `not_in=bad:pluck("leaf")` or `one_of=bad`) so they propagate instead of acting as `{}`.
pub fn find_soft_error_in_pred(ev: *Eval, v: Value, depth: u8) Error!?Value {
    if (depth > 8 or v.kind != .table) return null;
    try eval.force_value_lazy(ev, v);
    if (value.is_soft_error(&ev.o, v)) return v;
    var k = NIL;
    for (0..64) |_| {
        const e = value.table_next(&ev.o, v.u.t, k) orelse break;
        if (e.k.kind == .nil) break;
        k = e.k;
        if (e.v.kind == .table) {
            if (try find_soft_error_in_pred(ev, e.v, depth + 1)) |se| return se;
        }
    }
    return null;
}

fn soft_wrap(comptime h: Helper, comptime inner: value.Builtin) value.Builtin {
    return struct {
        fn call(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
            switch (h) {
                .or_else, .pipe, .range, .iterate => {
                    return inner(ev, args, f);
                },
                else => {},
            }
            if (args.len > 0) {
                try eval.force_value_lazy(ev, args[0]);
                if (value.is_soft_error(&ev.o, args[0])) {
                    return switch (h) {
                        .count, .sum => lib.ret1(ev, value.int_value(0)),
                        .any, .every, .none, .contains => lib.ret1(ev, value.FALSE),
                        .first, .last, .min_by, .max_by => lib.ret1(ev, NIL),
                        .join => lib.ret1(
                            ev,
                            value.tainted_str_value(.empty, eval.TAINT_READ_ERR_MASK | 1),
                        ),
                        else => lib.ret1(ev, args[0]),
                    };
                }
            }
            switch (h) {
                .join_by,
                .inner_join,
                .left_join,
                .@"union",
                .concat,
                .union_all,
                .zip,
                => {
                    if (args.len >= 2) {
                        try eval.force_value_lazy(ev, args[1]);
                        if (value.is_soft_error(&ev.o, args[1])) return lib.ret1(ev, args[1]);
                    }
                },
                .semi_join,
                .intersect,
                .anti_join,
                .except,
                => {
                    if (args.len >= 2 and value.is_soft_error(&ev.o, args[1])) {
                        return lib.ret1(ev, args[1]);
                    }
                    const res = try inner(ev, args, f);
                    if (args.len >= 2 and value.is_soft_error(&ev.o, args[1])) {
                        return lib.ret1(ev, args[1]);
                    }
                    return res;
                },
                .where, .where_any, .having, .filter, .reject => {
                    if (args.len >= 2 and args[1].kind == .table) {
                        if (try find_soft_error_in_pred(ev, args[1], 0)) |se| {
                            return lib.ret1(ev, se);
                        }
                    }
                },
                else => {},
            }
            return inner(ev, args, f);
        }
    }.call;
}

/// The characters that make a Lua pattern more than a literal text.
const PATTERN_MAGIC = "^$()%.[]*+-?";

/// The helpers a table takes as methods: `xs:fn(...)` is `fn(xs, ...)` (Eval.on_table_method).
/// `keys`, `values`, and `split` are globals rather than list methods.
pub const METHOD_NAMES = [_][]const u8{
    "where",    "where_any", "having",   "filter",     "reject",    "select",     "rename",    "extend",
    "pluck",    "map",       "flat_map", "each",       "reduce",    "partition",  "or_else",   "count",
    "count_by", "top",       "uniq",     "distinct",   "group_by",  "sort_by",    "order_by",  "take",
    "limit",    "drop",      "offset",   "slice",      "sum",       "stats",      "first",     "last",
    "min_by",   "max_by",    "any",      "every",      "none",      "reverse",    "compact",   "chunk",
    "zip",      "pipe",      "join_by",  "inner_join", "left_join", "semi_join",  "intersect", "anti_join",
    "except",   "index_by",  "contains", "agg",        "top_per",   "window",     "extract",   "union",
    "concat",   "union_all", "entries",  "enumerate",  "join",      "take_while", "scan",
};
/// Sets the helpers as globals of `ev`. Each helper keeps the table of methods as its native's
/// first value (list_methods); a result list has no metatable.
pub fn register(ev: *Eval) Error!void {
    const methods = try value.new_table(&ev.o, ev.arena, 0, .none);
    ev.list_methods = methods;
    ev.on_pipe = pipe.exec_pipe;
    ev.nil_str_false = try lib.builtin(ev, "nil_str_false", lib_nil_str_false);
    ev.nil_str_nil = try lib.builtin(ev, "nil_str_nil", lib_nil_str_nil);
    ev.nil_str_empty = try lib.builtin(ev, "nil_str_empty", lib_nil_str_empty);
    ev.nil_str_gsub = try lib.builtin(ev, "nil_str_gsub", lib_nil_str_gsub);
    const vals = try ev.arena.dupe(Value, &.{value.table_value(methods)});
    for (HELPER_NAMES, BUILTINS) |name, builtin| {
        const f = try lib.builtin(ev, name, builtin);
        ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f.u.func))] = vals;
        if (!std.mem.eql(u8, name, "select")) try value.raw_set_str(&ev.o, ev.arena, ev.globals, name, f);
        if (is_method(name)) try value.raw_set_str(&ev.o, ev.arena, methods, name, f);
    }
}

fn is_method(name: []const u8) bool {
    for (METHOD_NAMES) |m| if (std.mem.eql(u8, m, name)) return true;
    return false;
}

/// The table of methods `register` made, read off the cached slot or global `filter` at setup.
/// An embedder adds its own list helpers (pick) to it.
pub fn list_methods(ev: *Eval) ?TableId {
    if (ev.list_methods != .none) return ev.list_methods;
    const f = value.raw_get_str(&ev.o, ev.globals, "filter");
    if (f.kind != .function) return null;
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f.u.func))];
    return if (vals.len > 0 and vals[0].kind == .table) vals[0].u.t else null;
}

/// t:KEY(...) of a table with no KEY (Eval.on_table_method): the helper KEY of `list_methods`,
/// nil for any other name.
pub fn table_method(ev: *Eval, t: TableId, k: Value) Error!Value {
    _ = t;
    if (k.kind != .string) return NIL;
    const methods = list_methods(ev) orelse return NIL;
    const m = value.raw_get(&ev.o, methods, k);
    return if (m.kind == .function) m else NIL;
}

const NilDataMethod = enum {
    where,
    where_any,
    having,
    select,
    rename,
    extend,
    pluck,
    filter,
    reject,
    map,
    flat_map,
    each,
    reduce,
    partition,
    count,
    count_by,
    top,
    uniq,
    distinct,
    group_by,
    sort_by,
    order_by,
    take,
    limit,
    drop,
    offset,
    slice,
    sum,
    stats,
    first,
    last,
    min_by,
    max_by,
    any,
    every,
    none,
    reverse,
    compact,
    chunk,
    zip,
    pipe,
    join_by,
    inner_join,
    left_join,
    semi_join,
    intersect,
    anti_join,
    except,
    index_by,
    agg,
    top_per,
    window,
    extract,
    union_all,
    concat,
    enumerate,
    join,
    split,
    pick,
    take_while,
    scan,
    fn fallback_desc(self: NilDataMethod) []const u8 {
        return switch (self) {
            .count, .sum => "0",
            .first, .last, .min_by, .max_by, .each => "nil",
            .any => "false",
            .every, .none => "true",
            .reduce => "init",
            .join, .slice => "\"\"",
            .partition => "{ok={},err={}}",
            .stats => "{count=0,sum=0}",
            else => "{}",
        };
    }
};

const NilStringMethod = enum {
    starts_with,
    ends_with,
    contains,
    find,
    match,
    trim,
    replace,
    sub,
    lower,
    upper,
    reverse,
    gsub,

    fn fallback_desc(self: NilStringMethod) []const u8 {
        return switch (self) {
            .starts_with, .ends_with, .contains => "false",
            .find, .match => "nil",
            .gsub => "\"\", 0",
            else => "\"\"",
        };
    }
};

fn lib_nil_str_false(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    _ = f;
    return lib.ret1(ev, value.bool_value(false));
}

fn lib_nil_str_nil(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    _ = f;
    return lib.ret1(ev, NIL);
}

fn lib_nil_str_empty(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    _ = f;
    return lib.ret1(ev, value.tainted_str_value(.empty, ev.last_soft_nil_taint));
}

fn lib_nil_str_gsub(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    _ = f;
    const out = try eval.vals_result(ev, 2);
    out[0] = value.tainted_str_value(.empty, ev.last_soft_nil_taint);
    out[1] = value.int_value(0);
    return out;
}

/// `v:KEY(...)` on a non-table, non-nil value (Eval.on_value_method): exposes `:or_else(fb)` on
/// strings, numbers, and booleans so `try(json.decode(s)):or_else(fb)` works uniformly.
pub fn value_method(ev: *Eval, obj: Value, k: Value) Error!Value {
    _ = obj;
    if (k.kind != .string) return NIL;
    if (!std.mem.eql(u8, value.as_str(&ev.o, k), "or_else")) return NIL;
    const methods = list_methods(ev) orelse return NIL;
    const m = value.raw_get_str(&ev.o, methods, "or_else");
    return if (m.kind == .function) m else NIL;
}

/// `nil:KEY(...)` on a non-global receiver (Eval.on_nil_method):
/// - `:or_else(fb)` always resolves silently (intentional nil recovery).
/// - Data helpers (`:filter`, `:map`, `:take`, `:count`, `:split`, `:pick`, ...) return their
///   built-in (which already treats nil as empty) and record a deduped `soft-nil-method` note
///   when outside pcall.
/// - Pure string methods (`:trim`, `:starts_with`, `:sub`, `:gsub`, ...) outside pcall return a
///   safe empty/false/nil stub (with write-tainting on empty strings) + deduped note.
pub fn nil_method(ev: *Eval, k: Value, site: eval.Site) Error!Value {
    if (k.kind != .string) return NIL;
    const name = value.as_str(&ev.o, k);
    if (std.mem.eql(u8, name, "or_else")) {
        const methods = list_methods(ev) orelse return NIL;
        const m = value.raw_get_str(&ev.o, methods, "or_else");
        return if (m.kind == .function) m else NIL;
    }
    if (std.meta.stringToEnum(NilDataMethod, name)) |dm| {
        const m = blk: {
            if (dm == .split) {
                break :blk value.raw_get_str(&ev.o, ev.globals, "split");
            }
            const methods = list_methods(ev) orelse return NIL;
            break :blk value.raw_get(&ev.o, methods, k);
        };
        if (m.kind != .function) return NIL;
        if (ev.protected == 0) {
            _ = try eval.record_soft_nil(ev, site, name, dm.fallback_desc());
            if (dm == .join or dm == .slice) return ev.nil_str_empty;
        }
        return m;
    }
    if (ev.protected == 0) {
        if (std.meta.stringToEnum(NilStringMethod, name)) |sm| {
            _ = try eval.record_soft_nil(ev, site, name, sm.fallback_desc());
            return switch (sm) {
                .starts_with, .ends_with, .contains => ev.nil_str_false,
                .find, .match => ev.nil_str_nil,
                .gsub => ev.nil_str_gsub,
                .trim, .replace, .sub, .lower, .upper, .reverse => ev.nil_str_empty,
            };
        }
    }
    return NIL;
}

// ---- arguments

/// The helpers, each with the call form that its argument errors show.
pub const Helper = enum {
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
    each,
    reduce,
    partition,
    or_else,
    count,
    count_by,
    top,
    uniq,
    distinct,
    group_by,
    sort_by,
    order_by,
    take,
    limit,
    drop,
    offset,
    slice,
    sum,
    stats,
    first,
    last,
    min_by,
    max_by,
    any,
    every,
    none,
    reverse,
    compact,
    chunk,
    zip,
    pipe,
    join_by,
    inner_join,
    left_join,
    semi_join,
    intersect,
    anti_join,
    except,
    index_by,
    contains,
    agg,
    top_per,
    window,
    extract,
    @"union",
    concat,
    union_all,
    keys,
    values,
    entries,
    enumerate,
    split,
    join,
    range,
    iterate,
    take_while,
    scan,

    pub fn usage(helper: Helper) []const u8 {
        return switch (helper) {
            .where, .having => "where(list|str, {k=v|op}|op|\"key\"|fn)",
            .where_any => "where_any(list, {pred1, pred2, ...})",
            .filter => "filter(list|str, {k=v|op}|op|\"key\"|fn)",
            .reject => "reject(list|str, {k=v|op}|op|\"key\"|fn)",
            .select => "select(list, {\"col\", alias=\"col\"|fn, ...})",
            .rename => "rename(list|row, {old=\"new\", ...})",
            .extend => "extend(list|row, {col=val|fn, ...}|fn)",
            .pluck => "pluck(list, \"col\")",
            .map => "map(list, \"key\"|fn)",
            .flat_map => "flat_map(list, \"key\"|fn?)",
            .each => "each(list, fn)",
            .reduce => "reduce(list, init, fn) | reduce(list, fn, init)",
            .partition => "partition(list, pred?)",
            .or_else => "or_else(val, fallback_or_fn)",
            .count => "count(list, {k=v|op}|\"key\"|fn?) | count(str|result, pat, plain?)",
            .count_by => "count_by(list, \"key\"|fn?, top?)",
            .top => "top(list, \"key\"|fn?, n?) | top(list, n?)",
            .uniq, .distinct => "uniq(list, \"key\"|fn?)",
            .group_by => "group_by(list, \"key\"|fn?)",
            .sort_by, .order_by => "sort_by(list, key|fn?, \"asc\"|\"desc\"|bool?)",
            .take, .limit => "take(list|str, n, offset?)",
            .drop, .offset => "drop(list|str, n)",
            .slice => "slice(read|list|str, first, last?)",
            .sum => "sum(list, \"key\"|fn?)",
            .stats => "stats(list, \"key\"|fn?)",
            .first => "first(list, {k=v|op}|op|\"key\"|fn?)",
            .last => "last(list, {k=v|op}|op|\"key\"|fn?)",
            .min_by => "min_by(list, \"key\"|fn)",
            .max_by => "max_by(list, \"key\"|fn)",
            .any => "any(list, pred?)",
            .every => "every(list, pred)",
            .none => "none(list, pred?)",
            .reverse => "reverse(list)",
            .compact => "compact(list)",
            .chunk => "chunk(list, size)",
            .zip => "zip(list1, list2)",
            .pipe => "pipe(val, fn, ...)",
            .join_by, .inner_join => "join_by(left, right, key|{on=,prefix?,select?,drop_rk?}, right_key?, opts?)",
            .left_join => "left_join(left, right, key|{on=,prefix?,select?,drop_rk?}, right_key?, opts?)",
            .semi_join, .intersect => "semi_join(left, right, key|{on=}?, right_key?)",
            .anti_join, .except => "anti_join(left, right, key|{on=}?, right_key?)",
            .index_by => "index_by(list, \"key\"|fn, \"val\"|fn?)",
            .contains => "contains(list|str, val)",
            .agg => "agg(list, group?, {col=\"count\"|\"count_if(expr)\"|\"count_distinct(f)\"|\"count_distinct_if(f,expr)\"|\"sum(f)\"|\"avg(f)\"|\"min(f)\"|\"max(f)\"|\"first(f)\"|\"collect(f,N?)\"|\"collect_distinct(f,N?)\"}, order?)",
            .top_per => "top_per(list, group, order, n)",
            .window => "window(list, {partition?, order?, limit?, row_number?, rank?, pct?, running_sum?})",
            .extract => "extract(list, \"col\", pattern, {keep?}?)",
            .@"union" => "union(list1, list2, ...)",
            .concat, .union_all => "concat(list1, list2, ...)",
            .keys => "keys(tbl)",
            .values => "values(tbl)",
            .entries => "entries(tbl, {leaves=true}?)",
            .enumerate => "enumerate(list|read|str, start?)",
            .split => "split(str, sep?)",
            .join => "join(list, sep?)",
            .range => "range(a, b?, step?)",
            .iterate => "iterate(init, fn, max?)",
            .take_while => "take_while(list, pred)",
            .scan => "scan(list, init, fn) | scan(list, fn, init)",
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

pub fn too_many(ev: *Eval, name: []const u8, n: i64) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print(
        "{s}: {d} items, over the {d} one call takes; do the work in parts",
        .{ name, n, ITEMS_MAX },
    );
    return eval.throw_at_caller(ev, msg);
}

/// The list fields of a tool result, in the order a helper looks for them.
const ResultField = enum { rows, items, lines, entries };

/// The table a list helper reads for t. A tool result (a text-like table with no item 1) gives
/// its rows, items or lines list; if none is a table (e.g. `read{}`/`run{}` where `.lines` is a
/// line count), splits `.content` or `.text` into lines. Any other table is the list itself.
pub fn unwrap_result(ev: *Eval, t: TableId) Error!TableId {
    try eval.force_if_lazy(ev, t);
    if (ev.o.tables.items(.meta)[@backingInt(t)] != .text) return t;
    if (value.raw_get(&ev.o, t, value.int_value(1)).kind != .nil) return t;
    var lines_is_count = false;
    inline for (std.enums.values(ResultField)) |result_field| {
        const list = value.raw_get_str(&ev.o, t, @tagName(result_field));
        if (list.kind == .table) return list.u.t;
        if (result_field == .lines and list.kind == .int) lines_is_count = true;
    }
    if (lines_is_count) {
        inline for (.{ "content", "text" }) |field_name| {
            const s = value.raw_get_str(&ev.o, t, field_name);
            if (s.kind == .string) return split_lines_table(ev, value.as_str(&ev.o, s));
        }
    }
    return t;
}

fn split_lines_table(ev: *Eval, raw: []const u8) Error!TableId {
    const copied = try ev.arena.dupe(u8, raw);
    var est: usize = 0;
    if (copied.len > 0) {
        est = 1 + std.mem.count(u8, copied, "\n");
        if (copied[copied.len - 1] == '\n') est -= 1;
    }
    if (est > @as(usize, @intCast(ITEMS_MAX))) return too_many(ev, "lines", @intCast(est));
    const out = try value.new_table(&ev.o, ev.arena, est, .array);
    var rest = copied;
    while (rest.len != 0) {
        const cut = std.mem.findScalar(u8, rest, '\n') orelse rest.len;
        const line = if (cut > 0 and rest[cut - 1] == '\r') rest[0 .. cut - 1] else rest[0..cut];
        const lv = try value.str_copy(&ev.o, ev.arena, line);
        const arr = &ev.o.tables.items(.arr)[@backingInt(out)];
        try arr.append(ev.arena, lv);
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
        .string => {
            const t = try split_lines_table(ev, value.as_str(&ev.o, v));
            const n = try table_meta.tlen(ev, t);
            if (n < 0) return negative_length(ev, i, helper);
            if (n > ITEMS_MAX) return too_many(ev, @tagName(helper), n);
            return .{ .t = t, .n = n };
        },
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

const KeyPart = struct {
    val: Value,
    hash: u64,
};

/// A string or integer key with pre-computed string hash(es). `parts` are the parts of a dotted
/// string key ("a.b"), read when the item has no field of the whole name; a key with no dot has
/// none. They live for one call.
const Key = struct {
    whole: Value,
    hash: u64 = 0,
    parts: []const KeyPart = &.{},
};

fn key_of(ev: *Eval, helper: Helper, v: Value) Error!Key {
    assert(v.kind == .string or v.kind == .int);
    if (v.kind != .string) return .{ .whole = v };
    const whole_bytes = value.as_str(&ev.o, v);
    const whole_hash = value.str_hash(whole_bytes);
    if (std.mem.findScalar(u8, whole_bytes, '.') == null) {
        return .{ .whole = v, .hash = whole_hash };
    }
    // a copy: a new string can move the byte store
    const path = try ev.arena.dupe(u8, whole_bytes);
    var parts: std.ArrayList(KeyPart) = try .initCapacity(ev.arena, KEY_PARTS_MAX);
    var rest: []const u8 = path;
    while (true) {
        if (parts.items.len >= KEY_PARTS_MAX) {
            const msg = try ev.arena.print("{s}: the key path has over {d} parts", .{
                helper.usage(), KEY_PARTS_MAX,
            });
            return eval.throw_at_caller(ev, msg);
        }
        const dot = std.mem.findScalar(u8, rest, '.') orelse rest.len;
        const seg = rest[0..dot];
        parts.appendAssumeCapacity(.{
            .val = try value.str_copy(&ev.o, ev.arena, seg),
            .hash = value.str_hash(seg),
        });
        if (dot == rest.len) break;
        rest = rest[dot + 1 ..];
    }
    return .{ .whole = v, .hash = whole_hash, .parts = parts.items };
}

inline fn raw_table_get_key(ev: *Eval, t: TableId, key_val: Value, key_hash: u64) Error!Value {
    const ti = @backingInt(t);
    if (meta.table_mt(ev, t) == .none and ev.o.tables.items(.meta)[ti] != .text) {
        if (key_val.kind == .string) {
            return value.raw_get_known(&ev.o, t, value.as_str(&ev.o, key_val), key_hash);
        }
        return value.raw_get(&ev.o, t, key_val);
    }
    return eval.index_value(ev, value.table_value(t), key_val, null);
}

/// `item[key]`; for a dotted key that is not a field of item, the value at the end of the path.
fn field(ev: *Eval, item: Value, key: Key) Error!Value {
    if (item.kind != .table) return NIL;
    const direct = try raw_table_get_key(ev, item.u.t, key.whole, key.hash);
    if (direct.kind != .nil) return direct;
    if (key.parts.len == 0) return NIL;
    var at = item;
    for (key.parts) |part| {
        if (at.kind != .table) return NIL;
        at = try raw_table_get_key(ev, at.u.t, part.val, part.hash);
    }
    return at;
}

/// How a helper gets a value from an item: the item, a field of it, or a callback's result.
pub const Selector = union(enum) { identity, key: Key, func: Value };

pub fn selector_arg(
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

pub fn select(ev: *Eval, selector: Selector, item: Value, index: i64) Error!Value {
    switch (selector) {
        .identity => return item,
        .key => |key| return field(ev, item, key),
        .func => |func| return call_item(ev, func, item, index),
    }
}

/// Which items a helper keeps: all, the ones a match pattern matches, the ones with a truthy
/// field, or a callback's choice.
pub const Predicate = union(enum) { all, pattern: TableId, key: Key, func: Value };

pub fn predicate_arg(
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
pub const FilterOp = enum {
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
    ne,
    not_eq,
    neq,
    eq,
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
};

const FILTER_OP_LIST =
    "contains, not_contains, icontains, not_icontains, prefix, starts_with, not_prefix, " ++
    "not_starts_with, suffix, ends_with, not_suffix, not_ends_with, like, not_like, match, " ++
    "not_match, " ++
    "ne, lt, le, lte, gt, ge, gte, between, within, null, in, one_of, any_of, not_in";

/// Parses a relative duration literal like `"30m"`, `"24h"`, `"7d"`, `"2w"`, `"60s"` into seconds.
pub fn parse_within_seconds(raw: []const u8) ?i64 {
    const s = std.mem.trim(u8, raw, " \t");
    if (s.len < 2) return null;
    const unit = s[s.len - 1];
    const mult: i64 = switch (unit) {
        's', 'S' => 1,
        'm', 'M' => 60,
        'h', 'H' => 3600,
        'd', 'D' => 86400,
        'w', 'W' => 604800,
        else => return null,
    };
    const n = std.fmt.parseInt(i64, s[0 .. s.len - 1], 10) catch return null;
    if (n < 0) return null;
    const prod = @mulWithOverflow(n, mult);
    if (prod[1] != 0) return null;
    return prod[0];
}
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

/// If `t` is a non-empty string-keyed table (no integer keys) containing an unknown key, returns
/// that key name so `compile_predicate` can reject typoed filter operators instead of returning {}.
fn unknown_op_key(ev: *Eval, t: TableId) Error!?[]const u8 {
    var key = NIL;
    var bad: ?[]const u8 = null;
    var count: u32 = 0;
    for (0..KEYS_MAX + 1) |_| {
        const entry = value.table_next(&ev.o, t, key) orelse
            return eval.throw_at_caller(ev, "the filter operator table changed during the call");
        if (entry.k.kind == .nil) return if (count > 0) bad else null;
        if (entry.k.kind != .string) return null;
        const name = value.as_str(&ev.o, entry.k);
        if (bad == null and std.meta.stringToEnum(FilterOp, name) == null) bad = name;
        count += 1;
        key = entry.k;
    }
    return null;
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

const MatchOp = struct {
    pat: Value,
    matcher: ?regex.Matcher = null,

    fn deinit(self: *MatchOp) void {
        if (self.matcher) |*m| {
            m.deinit();
            self.matcher = null;
        }
    }
};

pub const CompiledOp = union(enum) {
    contains: []const Value,
    not_contains: []const Value,
    icontains: []const Value,
    not_icontains: []const Value,
    prefix: []const Value,
    not_prefix: []const Value,
    suffix: []const Value,
    not_suffix: []const Value,
    like: []const Value,
    not_like: []const Value,
    match: MatchOp,
    not_match: MatchOp,
    ne: Value,
    eq: Value,
    lt: Value,
    le: Value,
    gt: Value,
    ge: Value,
    between: struct { lo: Value, hi: Value },
    is_null: bool,
    in: []const Value,
    not_in: []const Value,

    fn deinit(self: *CompiledOp) void {
        switch (self.*) {
            .match, .not_match => |*m| m.deinit(),
            else => {},
        }
    }
};

const CompiledClause = struct {
    key_val: Value,
    key: ?Key,
    check: union(enum) {
        equal: Value,
        ops: []CompiledOp,
        any_preds: []CompiledPredicate,
        not_pred: *CompiledPredicate,
    },

    fn deinit(self: *CompiledClause) void {
        switch (self.check) {
            .ops => |ops| for (ops) |*op| op.deinit(),
            .any_preds => |preds| for (preds) |*p| p.deinit(),
            .not_pred => |np| np.deinit(),
            .equal => {},
        }
    }
};

const CompiledPattern = struct {
    clauses: []CompiledClause = &.{},
    scalar_ops: ?[]CompiledOp = null,

    fn deinit(self: *CompiledPattern) void {
        for (self.clauses) |*c| c.deinit();
        if (self.scalar_ops) |ops| {
            for (ops) |*op| op.deinit();
        }
    }
};

pub const CompiledPredicate = union(enum) {
    all,
    pattern: CompiledPattern,
    key: Key,
    func: Value,

    pub fn deinit(self: *CompiledPredicate) void {
        switch (self.*) {
            .pattern => |*p| p.deinit(),
            else => {},
        }
    }
};

fn compile_list_op(ev: *Eval, v: Value, op_name: []const u8) Error![]const Value {
    if (v.kind != .table) {
        const msg = try ev.arena.print("filter: {{{s} = {{...}}}} expects a list", .{op_name});
        return eval.throw_at_caller(ev, msg);
    }
    const src_t = try unwrap_result(ev, v.u.t);
    const list_n = try table_meta.tlen(ev, src_t);
    if (list_n > ITEMS_MAX) return too_many(ev, "filter", list_n);
    const count: usize = if (list_n > 0) @intCast(list_n) else 0;
    const elems = try ev.arena.alloc(Value, count);
    var j: i64 = 1;
    while (j <= list_n) : (j += 1) {
        elems[@intCast(j - 1)] = try table_meta.tget(ev, src_t, j);
    }
    return elems;
}

fn compile_str_or_list(ev: *Eval, v: Value, op_name: []const u8) Error![]const Value {
    if (v.kind == .table) return compile_list_op(ev, v, op_name);
    const one = try ev.arena.alloc(Value, 1);
    one[0] = v;
    return one;
}

fn compile_between_op(ev: *Eval, v: Value) Error!struct { lo: Value, hi: Value } {
    if (v.kind != .table) return eval.throw_at_caller(ev, "filter: {between = {lo, hi}} expects a 2-element list");
    const list_n = try table_meta.tlen(ev, v.u.t);
    if (list_n != 2) return eval.throw_at_caller(ev, "filter: {between = {lo, hi}} expects a 2-element list");
    return .{
        .lo = try table_meta.tget(ev, v.u.t, 1),
        .hi = try table_meta.tget(ev, v.u.t, 2),
    };
}

fn compile_op_table(ev: *Eval, ops_tbl: TableId) Error![]CompiledOp {
    var ops: std.ArrayList(CompiledOp) = .empty;
    errdefer for (ops.items) |*op| op.deinit();
    var key = NIL;
    for (0..KEYS_MAX + 1) |_| {
        const entry = value.table_next(&ev.o, ops_tbl, key) orelse
            return eval.throw_at_caller(ev, "the filter operator table changed during the call");
        if (entry.k.kind == .nil) return ops.items;
        const raw_name = value.as_str(&ev.o, entry.k);
        const op = std.meta.stringToEnum(FilterOp, raw_name).?;
        const compiled: CompiledOp = switch (op) {
            .contains => .{ .contains = try compile_str_or_list(ev, entry.v, raw_name) },
            .not_contains => .{ .not_contains = try compile_str_or_list(ev, entry.v, raw_name) },
            .icontains => .{ .icontains = try compile_str_or_list(ev, entry.v, raw_name) },
            .not_icontains => .{ .not_icontains = try compile_str_or_list(ev, entry.v, raw_name) },
            .prefix, .starts_with => .{ .prefix = try compile_str_or_list(ev, entry.v, raw_name) },
            .not_prefix, .not_starts_with => .{ .not_prefix = try compile_str_or_list(ev, entry.v, raw_name) },
            .suffix, .ends_with => .{ .suffix = try compile_str_or_list(ev, entry.v, raw_name) },
            .not_suffix, .not_ends_with => .{ .not_suffix = try compile_str_or_list(ev, entry.v, raw_name) },
            .like => .{ .like = try compile_str_or_list(ev, entry.v, raw_name) },
            .not_like => .{ .not_like = try compile_str_or_list(ev, entry.v, raw_name) },
            .match => .{ .match = .{ .pat = entry.v } },
            .not_match => .{ .not_match = .{ .pat = entry.v } },
            .ne, .not_eq, .neq => .{ .ne = entry.v },
            .eq => .{ .eq = entry.v },
            .lt => .{ .lt = entry.v },
            .le, .lte => .{ .le = entry.v },
            .gt => .{ .gt = entry.v },
            .ge, .gte => .{ .ge = entry.v },
            .between => blk_b: {
                const pair = try compile_between_op(ev, entry.v);
                break :blk_b .{ .between = .{ .lo = pair.lo, .hi = pair.hi } };
            },
            .within => blk_w: {
                if (entry.v.kind != .string) {
                    return eval.throw_at_caller(ev, "filter: {within = \"7d\"|\"24h\"|\"30m\"} expects a duration string");
                }
                const secs = parse_within_seconds(value.as_str(&ev.o, entry.v)) orelse {
                    return eval.throw_at_caller(ev, "filter: invalid within duration (use e.g. \"30m\", \"24h\", \"7d\", \"2w\")");
                };
                const cutoff = os_date.now() - secs;
                break :blk_w .{ .ge = value.int_value(cutoff) };
            },
            .null => .{ .is_null = value.truthy(entry.v) },
            .in, .one_of, .any_of => .{ .in = try compile_list_op(ev, entry.v, raw_name) },
            .not_in => .{ .not_in = try compile_list_op(ev, entry.v, raw_name) },
        };
        try ops.append(ev.arena, compiled);
        key = entry.k;
    }
    const msg = try ev.arena.print("the filter operator table has over {d} keys", .{KEYS_MAX});
    return eval.throw_at_caller(ev, msg);
}

pub fn compile_predicate(ev: *Eval, predicate: Predicate) Error!CompiledPredicate {
    return switch (predicate) {
        .all => .all,
        .key => |k| .{ .key = k },
        .func => |f| .{ .func = f },
        .pattern => |pat_tbl| blk: {
            var cp: CompiledPattern = .{};
            errdefer cp.deinit();
            if (try is_op_table(ev, pat_tbl)) {
                cp.scalar_ops = try compile_op_table(ev, pat_tbl);
            }
            var clauses: std.ArrayList(CompiledClause) = .empty;
            errdefer for (clauses.items) |*c| c.deinit();
            var key = NIL;
            var done = false;
            for (0..KEYS_MAX + 1) |_| {
                const entry = value.table_next(&ev.o, pat_tbl, key) orelse
                    return eval.throw_at_caller(ev, "the match pattern changed during the call");
                if (entry.k.kind == .nil) {
                    done = true;
                    break;
                }
                const key_str: ?[]const u8 = if (entry.k.kind == .string) value.as_str(&ev.o, entry.k) else null;
                if (key_str) |ks| {
                    if (std.mem.eql(u8, ks, "any") and entry.v.kind == .table) {
                        const an = try table_meta.tlen(ev, entry.v.u.t);
                        if (an > 0) {
                            if (an > 64) return eval.throw_at_caller(ev, "where: any={...} takes at most 64 predicates");
                            var sub_preds = try ev.arena.alloc(CompiledPredicate, @intCast(an));
                            var built: usize = 0;
                            errdefer for (sub_preds[0..built]) |*sp| sp.deinit();
                            var ai: i64 = 1;
                            while (ai <= an) : (ai += 1) {
                                const pv = try table_meta.tget(ev, entry.v.u.t, ai);
                                const raw_p: Predicate = switch (pv.kind) {
                                    .table => .{ .pattern = pv.u.t },
                                    .function => .{ .func = pv },
                                    .string => .{ .key = try key_of(ev, .where, pv) },
                                    else => return eval.throw_at_caller(ev, "where: any={...} expects a list of predicate tables/functions"),
                                };
                                sub_preds[built] = try compile_predicate(ev, raw_p);
                                built += 1;
                            }
                            try clauses.append(ev.arena, .{
                                .key_val = entry.k,
                                .key = null,
                                .check = .{ .any_preds = sub_preds },
                            });
                            key = entry.k;
                            continue;
                        }
                    }
                    if ((std.mem.eql(u8, ks, "not_") or std.mem.eql(u8, ks, "none") or std.mem.eql(u8, ks, "not")) and
                        (entry.v.kind == .table or entry.v.kind == .function))
                    {
                        const raw_p: Predicate = if (entry.v.kind == .table)
                            .{ .pattern = entry.v.u.t }
                        else
                            .{ .func = entry.v };
                        const sub = try ev.arena.create(CompiledPredicate);
                        sub.* = try compile_predicate(ev, raw_p);
                        try clauses.append(ev.arena, .{
                            .key_val = entry.k,
                            .key = null,
                            .check = .{ .not_pred = sub },
                        });
                        key = entry.k;
                        continue;
                    }
                }
                const parsed_key: ?Key = if (entry.k.kind == .string)
                    try key_of(ev, .filter, entry.k)
                else
                    null;
                const check: @FieldType(CompiledClause, "check") = if (entry.v.kind == .table) blk_v: {
                    if (try is_op_table(ev, entry.v.u.t)) {
                        break :blk_v .{ .ops = try compile_op_table(ev, entry.v.u.t) };
                    }
                    if (try unknown_op_key(ev, entry.v.u.t)) |bad| {
                        const msg = try ev.arena.print(
                            "filter: unknown operator \"{s}\" (valid: " ++ FILTER_OP_LIST ++ ")",
                            .{bad},
                        );
                        return eval.throw_at_caller(ev, msg);
                    }
                    break :blk_v .{ .equal = entry.v };
                } else .{ .equal = entry.v };
                try clauses.append(ev.arena, .{
                    .key_val = entry.k,
                    .key = parsed_key,
                    .check = check,
                });
                key = entry.k;
            }
            if (!done) {
                const msg = try ev.arena.print("the match pattern has over {d} keys", .{KEYS_MAX});
                return eval.throw_at_caller(ev, msg);
            }
            cp.clauses = clauses.items;
            break :blk .{ .pattern = cp };
        },
    };
}

fn eval_compiled_regex(ev: *Eval, s: []const u8, op: *MatchOp) Error!bool {
    if (op.pat.kind != .string) {
        return eval.throw_at_caller(ev, "filter: {match = ...} expects a string regex");
    }
    const pat = value.as_str(&ev.o, op.pat);
    if (op.matcher == null) {
        op.matcher = regex.Matcher.compile(ev.arena, pat, .{ .hash_comments = false }) catch |err| {
            return regex_compile_error(ev, pat, err);
        };
    }
    const matched = op.matcher.?.is_match(s) catch |err| return regex_compile_error(ev, pat, err);
    try string_pattern.regex_used(ev, pat, matched);
    return matched;
}

fn regex_compile_error(
    ev: *Eval,
    pat: []const u8,
    err: (regex.ExecError || std.mem.Allocator.Error),
) Error {
    @branchHint(.cold);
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
}

inline fn fast_contains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    if (needle.len == 1) return std.mem.findScalar(u8, haystack, needle[0]) != null;
    const first = needle[0];
    const last = needle[needle.len - 1];
    const limit = haystack.len - needle.len + 1;
    var i: usize = 0;
    while (std.mem.findScalarPos(u8, haystack[0..limit], i, first)) |hit| {
        if (haystack[hit + needle.len - 1] == last and
            std.mem.eql(u8, haystack[hit + 1 .. hit + needle.len - 1], needle[1 .. needle.len - 1]))
        {
            return true;
        }
        i = hit + 1;
    }
    return false;
}

inline fn fast_icontains(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const first_lo = std.ascii.toLower(needle[0]);
    const limit = haystack.len - needle.len + 1;
    for (0..limit) |i| {
        if (std.ascii.toLower(haystack[i]) != first_lo) continue;
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

fn sql_like(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;
    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '_' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '%') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '%') pi += 1;
    return pi == pattern.len;
}

inline fn any_str_op(
    ev: *const Eval,
    s: []const u8,
    needles: []const Value,
    comptime mode: enum { contains, icontains, prefix, suffix, like },
) bool {
    for (needles) |v| {
        if (v.kind != .string) continue;
        const n = value.as_str(&ev.o, v);
        const hit = switch (mode) {
            .contains => fast_contains(s, n),
            .icontains => fast_icontains(s, n),
            .prefix => std.mem.startsWith(u8, s, n),
            .suffix => std.mem.endsWith(u8, s, n),
            .like => sql_like(n, s),
        };
        if (hit) return true;
    }
    return false;
}

fn eval_compiled_ops(ev: *Eval, got: Value, ops: []CompiledOp) Error!bool {
    for (ops) |*op| {
        const ok = switch (op.*) {
            .contains => |vs| got.kind == .string and any_str_op(ev, value.as_str(&ev.o, got), vs, .contains),
            .not_contains => |vs| got.kind != .string or !any_str_op(ev, value.as_str(&ev.o, got), vs, .contains),
            .icontains => |vs| got.kind == .string and any_str_op(ev, value.as_str(&ev.o, got), vs, .icontains),
            .not_icontains => |vs| got.kind != .string or !any_str_op(ev, value.as_str(&ev.o, got), vs, .icontains),
            .prefix => |vs| got.kind == .string and any_str_op(ev, value.as_str(&ev.o, got), vs, .prefix),
            .not_prefix => |vs| got.kind != .string or !any_str_op(ev, value.as_str(&ev.o, got), vs, .prefix),
            .suffix => |vs| got.kind == .string and any_str_op(ev, value.as_str(&ev.o, got), vs, .suffix),
            .not_suffix => |vs| got.kind != .string or !any_str_op(ev, value.as_str(&ev.o, got), vs, .suffix),
            .like => |vs| got.kind == .string and any_str_op(ev, value.as_str(&ev.o, got), vs, .like),
            .not_like => |vs| got.kind != .string or !any_str_op(ev, value.as_str(&ev.o, got), vs, .like),
            .match => |*m| blk: {
                if (m.pat.kind != .string) {
                    return eval.throw_at_caller(ev, "filter: {match = ...} expects a string regex");
                }
                if (got.kind != .string) break :blk false;
                break :blk try eval_compiled_regex(ev, value.as_str(&ev.o, got), m);
            },
            .not_match => |*m| blk: {
                if (m.pat.kind != .string) {
                    const why = "filter: {not_match = ...} expects a string regex";
                    return eval.throw_at_caller(ev, why);
                }
                if (got.kind != .string) break :blk true;
                break :blk !try eval_compiled_regex(ev, value.as_str(&ev.o, got), m);
            },
            .ne => |v| !value.raw_equal(&ev.o, got, v),
            .eq => |v| value.raw_equal(&ev.o, got, v),
            .lt => |v| eval_order(ev, .lt, got, v),
            .le => |v| eval_order(ev, .le, got, v),
            .gt => |v| eval_order(ev, .gt, got, v),
            .ge => |v| eval_order(ev, .ge, got, v),
            .between => |b| eval_order(ev, .ge, got, b.lo) and eval_order(ev, .le, got, b.hi),
            .is_null => |want_null| blk: {
                const is_n = got.kind == .nil or
                    (got.kind == .table and ev.json_null != .none and got.u.t == ev.json_null);
                break :blk is_n == want_null;
            },
            .in => |elems| blk: {
                for (elems) |elem| {
                    if (value.raw_equal(&ev.o, got, elem)) break :blk true;
                }
                break :blk false;
            },
            .not_in => |elems| blk: {
                for (elems) |elem| {
                    if (value.raw_equal(&ev.o, got, elem)) break :blk false;
                }
                break :blk true;
            },
        };
        if (!ok) return false;
    }
    return true;
}

/// Evaluates compiled scalar ops directly on a raw line slice without allocating a Lua string.
pub fn eval_compiled_ops_bytes(ev: *Eval, line: []const u8, ops: []CompiledOp) Error!bool {
    for (ops) |*op| {
        const ok = switch (op.*) {
            .contains => |vs| any_str_op(ev, line, vs, .contains),
            .not_contains => |vs| !any_str_op(ev, line, vs, .contains),
            .icontains => |vs| any_str_op(ev, line, vs, .icontains),
            .not_icontains => |vs| !any_str_op(ev, line, vs, .icontains),
            .prefix => |vs| any_str_op(ev, line, vs, .prefix),
            .not_prefix => |vs| !any_str_op(ev, line, vs, .prefix),
            .suffix => |vs| any_str_op(ev, line, vs, .suffix),
            .not_suffix => |vs| !any_str_op(ev, line, vs, .suffix),
            .like => |vs| any_str_op(ev, line, vs, .like),
            .not_like => |vs| !any_str_op(ev, line, vs, .like),
            .match => |*m| try eval_compiled_regex(ev, line, m),
            .not_match => |*m| !try eval_compiled_regex(ev, line, m),
            .ne => |v| !(v.kind == .string and std.mem.eql(u8, line, value.as_str(&ev.o, v))),
            .eq => |v| v.kind == .string and std.mem.eql(u8, line, value.as_str(&ev.o, v)),
            .lt => |v| v.kind == .string and std.mem.order(u8, line, value.as_str(&ev.o, v)) == .lt,
            .le => |v| v.kind == .string and std.mem.order(u8, line, value.as_str(&ev.o, v)) != .gt,
            .gt => |v| v.kind == .string and std.mem.order(u8, line, value.as_str(&ev.o, v)) == .gt,
            .ge => |v| v.kind == .string and std.mem.order(u8, line, value.as_str(&ev.o, v)) != .lt,
            .between => |b| b.lo.kind == .string and b.hi.kind == .string and
                std.mem.order(u8, line, value.as_str(&ev.o, b.lo)) != .lt and
                std.mem.order(u8, line, value.as_str(&ev.o, b.hi)) != .gt,
            .is_null => |want_null| !want_null,
            .in => |elems| blk: {
                for (elems) |elem| {
                    if (elem.kind == .string and std.mem.eql(u8, line, value.as_str(&ev.o, elem))) {
                        break :blk true;
                    }
                }
                break :blk false;
            },
            .not_in => |elems| blk: {
                for (elems) |elem| {
                    if (elem.kind == .string and std.mem.eql(u8, line, value.as_str(&ev.o, elem))) {
                        break :blk false;
                    }
                }
                break :blk true;
            },
        };
        if (!ok) return false;
    }
    return true;
}

/// The text of `got` when `key` is the `kind` column, which also accepts the short kind names.
fn short_kind(ev: *const Eval, key: ?Key, got: Value) ?[]const u8 {
    const whole = (key orelse return null).whole;
    if (whole.kind != .string or got.kind != .string) return null;
    if (!std.mem.eql(u8, value.as_str(&ev.o, whole), "kind")) return null;
    return value.as_str(&ev.o, got);
}

fn is_kind_value(ev: *const Eval, got: []const u8, want: Value) bool {
    return want.kind == .string and def_kind.is_kind_of(got, value.as_str(&ev.o, want));
}
pub fn matches_compiled(
    ev: *Eval,
    predicate: *CompiledPredicate,
    item: Value,
    index: i64,
) Error!bool {
    switch (predicate.*) {
        .all => return true,
        .pattern => |*cp| {
            if (item.kind != .table) {
                if (cp.scalar_ops) |ops| return eval_compiled_ops(ev, item, ops);
                return false;
            }
            for (cp.clauses) |*clause| {
                switch (clause.check) {
                    .any_preds => |preds| {
                        var hit = false;
                        for (preds) |*sp| {
                            if (try matches_compiled(ev, sp, item, index)) {
                                hit = true;
                                break;
                            }
                        }
                        if (!hit) return false;
                        continue;
                    },
                    .not_pred => |np| {
                        if (try matches_compiled(ev, np, item, index)) return false;
                        continue;
                    },
                    else => {},
                }
                const got = if (clause.key) |k|
                    try field(ev, item, k)
                else
                    try eval.index_value(ev, item, clause.key_val, null);
                switch (clause.check) {
                    .ops => |ops| if (!try eval_compiled_ops(ev, got, ops)) {
                        const kind = short_kind(ev, clause.key, got) orelse return false;
                        if (ops.len != 1 or ops[0] != .in) return false;
                        for (ops[0].in) |want| {
                            if (is_kind_value(ev, kind, want)) break;
                        } else return false;
                    },
                    .equal => |want| if (!value.raw_equal(&ev.o, got, want)) {
                        const kind = short_kind(ev, clause.key, got) orelse return false;
                        if (!is_kind_value(ev, kind, want)) return false;
                    },
                    .any_preds, .not_pred => unreachable,
                }
            }
            return true;
        },
        .key => |key| return value.truthy(try field(ev, item, key)),
        .func => |func| return value.truthy(try call_item(ev, func, item, index)),
    }
}

// ---- results

/// A result list and its length.
pub const Out = struct { t: TableId, n: i64 = 0 };

pub fn new_out(ev: *Eval) Error!Out {
    return .{ .t = try value.new_table(&ev.o, ev.arena, 0, .array) };
}

pub fn new_out_cap(ev: *Eval, cap: usize) Error!Out {
    const t = try value.new_table(&ev.o, ev.arena, 0, .array);
    if (cap > 0) {
        try ev.o.tables.items(.arr)[@backingInt(t)].ensureTotalCapacityPrecise(ev.arena, cap);
    }
    return .{ .t = t };
}

/// Appends v directly to a fresh dense `.array` table (empty hash part); nil is not stored.
pub inline fn push(ev: *Eval, out: *Out, name: []const u8, v: Value) Error!void {
    if (v.kind == .nil) return;
    if (out.n >= ITEMS_MAX) return too_many(ev, name, out.n + 1);
    out.n += 1;
    try ev.o.tables.items(.arr)[@backingInt(out.t)].append(ev.arena, v);
}

pub inline fn fast_get(ev: *Eval, t: TableId, has_mt: bool, i: i64) Error!Value {
    if (!has_mt) {
        const arr = ev.o.tables.items(.arr)[@backingInt(t)].items;
        const idx: usize = @intCast(i - 1);
        if (idx < arr.len) return arr[idx];
        return value.raw_get(&ev.o, t, value.int_value(i));
    }
    return table_meta.tget(ev, t, i);
}

fn val_more(ev: *const Eval, v: Value) bool {
    if (v.kind != .table) return false;
    const ti = @backingInt(v.u.t);
    if (ev.o.tables.items(.more)[ti]) return true;
    return value.truthy(value.raw_get_str(&ev.o, v.u.t, "more"));
}

fn val_total(ev: *const Eval, v: Value) i64 {
    if (v.kind != .table) return -1;
    if (value.array_total(&ev.o, v.u.t)) |tr| return @intCast(tr);
    const tv = value.raw_get_str(&ev.o, v.u.t, "total");
    if (tv.kind == .int and tv.u.i >= 0) return tv.u.i;
    return -1;
}

fn carry_more(ev: *Eval, out: Out, src: Value) void {
    if (val_more(ev, src)) ev.o.tables.items(.more)[@backingInt(out.t)] = true;
}

fn ret_out(ev: *Eval, out: Out) []const Value {
    return lib.ret1(ev, value.table_value(out.t));
}

pub fn is_nan(v: Value) bool {
    return v.kind == .float and std.math.isNan(v.u.f);
}

// ---- filter, map, flat_map

/// Filter lines of a string (`'\n'` separated, trailing `'\r'` trimmed) with `predicate`.
fn filter_text_lines(
    ev: *Eval,
    text: Value,
    predicate: *CompiledPredicate,
) Error![]const Value {
    const name = "filter";
    var out = try new_out(ev);
    var at: usize = 0;
    var line_no: i64 = 1;
    const direct_ops: ?[]CompiledOp = switch (predicate.*) {
        .pattern => |cp| cp.scalar_ops,
        else => null,
    };
    const match_never = switch (predicate.*) {
        .pattern => |cp| cp.scalar_ops == null,
        .key => true,
        else => false,
    };
    if (match_never) return ret_out(ev, out);
    // Bounded by ITEMS_MAX; each iteration advances past `\n` or breaks at end.
    while (true) {
        try eval.tick(ev, 0);
        const bytes = value.as_str(&ev.o, text);
        const hit = std.mem.findScalarPos(u8, bytes, at, '\n');
        const raw_end = hit orelse bytes.len;
        const end = if (raw_end > at and bytes[raw_end - 1] == '\r') raw_end - 1 else raw_end;
        if (direct_ops) |ops| {
            if (try eval_compiled_ops_bytes(ev, bytes[at..end], ops)) {
                const line_val = try value.str_copy(&ev.o, ev.arena, bytes[at..end]);
                try push(ev, &out, name, line_val);
            }
        } else {
            const line_val = try value.str_copy(&ev.o, ev.arena, bytes[at..end]);
            if (try matches_compiled(ev, predicate, line_val, line_no)) {
                try push(ev, &out, name, line_val);
            }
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
fn lib_where(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return filter_impl(ev, args, .where);
}

fn lib_filter(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return filter_impl(ev, args, .filter);
}

fn filter_impl(ev: *Eval, args: []const Value, helper: Helper) Error![]const Value {
    const name = @tagName(helper);
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    const raw_pred = try predicate_arg(ev, args, 1, helper, false);
    switch (source.kind) {
        .nil => return ret_out(ev, try new_out(ev)),
        .string => {
            var compiled = try compile_predicate(ev, raw_pred);
            defer compiled.deinit();
            return filter_text_lines(ev, source, &compiled);
        },
        .table => {},
        .int, .float => {
            @branchHint(.cold);
            const msg = try ev.arena.print(
                "{s}: argument 1 is number, not a table or a string " ++
                    "(on read{{}}/run{{}}, .lines is a line count; " ++
                    "pass r directly or r.text)",
                .{helper.usage()},
            );
            return eval.throw_at_caller(ev, msg);
        },
        .function => {
            @branchHint(.cold);
            const msg = try ev.arena.print(
                "{s}: argument 1 is function, not a table or a string " ++
                    "(on results without a lines field, r.lines is the string.lines " ++
                    "iterator method; pass r.text or split(r.text, \"\\n\"))",
                .{helper.usage()},
            );
            return eval.throw_at_caller(ev, msg);
        },
        else => return usage_error(ev, args, 0, helper, "a table or a string"),
    }
    const unwrapped = try unwrap_result(ev, source.u.t);
    if (unwrapped == source.u.t and
        ev.o.tables.items(.meta)[@backingInt(source.u.t)] == .text and
        value.raw_get(&ev.o, source.u.t, value.int_value(1)).kind == .nil)
    {
        const text = try string_pattern.as_text(ev, source);
        if (text.kind == .string) {
            var compiled = try compile_predicate(ev, raw_pred);
            defer compiled.deinit();
            return filter_text_lines(ev, text, &compiled);
        }
    }
    const n = try table_meta.tlen(ev, unwrapped);
    if (n < 0) return negative_length(ev, 0, helper);
    if (n > ITEMS_MAX) return too_many(ev, name, n);
    var out = try new_out(ev);
    if (n == 0) {
        carry_more(ev, out, source);
        return ret_out(ev, out);
    }
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, unwrapped) != .none;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, unwrapped, has_mt, i);
        if (try matches_compiled(ev, &compiled, item, i)) try push(ev, &out, name, item);
    }
    carry_more(ev, out, source);
    return ret_out(ev, out);
}

fn lib_having(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_where(ev, args, f);
}

fn lib_select(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "select";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .select);
    const cols_v = arg(args, 1);
    if (cols_v.kind != .table) return usage_error(ev, args, 1, .select, "a list/map of columns");
    const col_n = try table_meta.tlen(ev, cols_v.u.t);
    if (col_n > 256) return usage_error(ev, args, 1, .select, "at most 256 column names");
    const SelectEntry = struct {
        out_name: Value,
        src: union(enum) { col: Key, func: Value },
    };
    var entries: std.ArrayList(SelectEntry) = .empty;
    for (0..@intCast(col_n)) |ci| {
        const cv = value.raw_get(&ev.o, cols_v.u.t, value.int_value(@intCast(ci + 1)));
        if (cv.kind != .string) return usage_error(ev, args, 1, .select, "string column names");
        const k = try key_of(ev, .select, cv);
        try entries.append(ev.arena, .{ .out_name = k.whole, .src = .{ .col = k } });
    }
    var aliases: std.ArrayList(SelectEntry) = .empty;
    var hk = NIL;
    for (0..257) |_| {
        const e = value.table_next(&ev.o, cols_v.u.t, hk) orelse break;
        if (e.k.kind == .nil) break;
        hk = e.k;
        if (e.k.kind == .int) continue;
        if (e.k.kind != .string) return usage_error(ev, args, 1, .select, "string alias keys");
        if (e.v.kind == .string) {
            try aliases.append(ev.arena, .{ .out_name = e.k, .src = .{ .col = try key_of(ev, .select, e.v) } });
        } else if (e.v.kind == .function) {
            try aliases.append(ev.arena, .{ .out_name = e.k, .src = .{ .func = e.v } });
        } else {
            return usage_error(ev, args, 1, .select, "string column name or fn(r,i) for alias");
        }
    }
    if (aliases.items.len > 1) {
        const Cmp = struct {
            o: *const value.Objects,
            fn less(ctx: @This(), a: SelectEntry, b: SelectEntry) bool {
                return std.mem.order(u8, value.as_str(ctx.o, a.out_name), value.as_str(ctx.o, b.out_name)) == .lt;
            }
        };
        std.mem.sort(SelectEntry, aliases.items, Cmp{ .o = &ev.o }, Cmp.less);
    }
    try entries.appendSlice(ev.arena, aliases.items);
    if (entries.items.len == 0) return usage_error(ev, args, 1, .select, "a non-empty list/map of columns");

    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    if (l.n == 0) return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind != .table) continue;
        const proj = try value.new_table(&ev.o, ev.arena, @intCast(entries.items.len), .object);
        for (entries.items) |ent| {
            const v = switch (ent.src) {
                .col => |ck| try field(ev, item, ck),
                .func => |fn_v| try call_item(ev, fn_v, item, i),
            };
            if (v.kind != .nil) try value.raw_set(&ev.o, ev.arena, proj, ent.out_name, v);
        }
        try push(ev, &out, name, value.table_value(proj));
    }
    return ret_out(ev, out);
}

/// A copy of a row keeps the derived columns that the metatable of the row computes.
fn keep_metatable(ev: *Eval, copy: TableId, row: TableId) void {
    ev.o.tables.items(.mt)[@backingInt(copy)] = ev.o.tables.items(.mt)[@backingInt(row)];
}
pub fn lib_rename_pub(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_rename(ev, args, f);
}

fn lib_rename(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const map_v = arg(args, 1);
    if (map_v.kind != .table) return usage_error(ev, args, 1, .rename, "{old=\"new\", ...}");
    const list = try list_arg(ev, args, 0, .rename);
    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    if (l.n == 0) return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind != .table) {
            try push(ev, &out, "rename", item);
            continue;
        }
        const copy = try value.new_table(&ev.o, ev.arena, 0, .object);
        keep_metatable(ev, copy, item.u.t);
        var k = NIL;
        for (0..KEYS_MAX + 1) |_| {
            const e = value.table_next(&ev.o, item.u.t, k) orelse break;
            if (e.k.kind == .nil) break;
            k = e.k;
            const mapped = value.raw_get(&ev.o, map_v.u.t, e.k);
            const target_k = if (mapped.kind == .string) mapped else e.k;
            try value.raw_set(&ev.o, ev.arena, copy, target_k, e.v);
        }
        try lazy_collection.keep_test_column(ev, copy, item.u.t);
        try push(ev, &out, "rename", value.table_value(copy));
    }
    return ret_out(ev, out);
}

fn lib_pluck(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .pluck);
    const col_v = arg(args, 1);
    if (col_v.kind != .string) return usage_error(ev, args, 1, .pluck, "a column name string");
    const key = try key_of(ev, .pluck, col_v);
    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    if (l.n == 0) return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        const v = try field(ev, item, key);
        if (v.kind != .nil) try push(ev, &out, "pluck", v);
    }
    return ret_out(ev, out);
}
/// everything else into `ok`. With `pred` (same forms as `filter`), matching items go to `ok`
/// and non-matching items go to `err`.
fn lib_partition(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "partition";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .partition);
    const has_pred = arg(args, 1).kind != .nil;
    const raw_pred: Predicate = if (has_pred)
        try predicate_arg(ev, args, 1, .partition, false)
    else
        .all;
    var ok_out = try new_out(ev);
    var err_out = try new_out(ev);
    if (list) |l| {
        if (l.n > 0) {
            const has_mt = meta.table_mt(ev, l.t) != .none;
            if (has_pred) {
                var compiled = try compile_predicate(ev, raw_pred);
                defer compiled.deinit();
                var i: i64 = 1;
                while (i <= l.n) : (i += 1) {
                    try eval.tick(ev, 0);
                    const item = try fast_get(ev, l.t, has_mt, i);
                    if (try matches_compiled(ev, &compiled, item, i)) {
                        try push(ev, &ok_out, name, item);
                    } else {
                        try push(ev, &err_out, name, item);
                    }
                }
            } else {
                var i: i64 = 1;
                while (i <= l.n) : (i += 1) {
                    try eval.tick(ev, 0);
                    const item = try fast_get(ev, l.t, has_mt, i);
                    const is_err = item.kind == .table and blk: {
                        const ok_v = value.raw_get_str(&ev.o, item.u.t, "ok");
                        break :blk ok_v.kind == .bool and !ok_v.u.b;
                    };
                    if (is_err) {
                        try push(ev, &err_out, name, item);
                    } else {
                        try push(ev, &ok_out, name, item);
                    }
                }
            }
        }
    }
    const res = try value.new_table(&ev.o, ev.arena, 0, .object);
    try value.raw_set_str(&ev.o, ev.arena, res, "ok", value.table_value(ok_out.t));
    try value.raw_set_str(&ev.o, ev.arena, res, "err", value.table_value(err_out.t));
    return lib.ret1(ev, value.table_value(res));
}
/// or_else(val, fallback_or_fn): returns `val` unless `val` is `nil` or a failure table
/// (`val.ok == false`, e.g. from `try(...)` or `expect="any"`). On failure/nil, returns
/// `fallback_or_fn` directly, or calls `fallback_or_fn(val)` when it is a function.
fn lib_or_else(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    if (args.len < 2) return usage_error(ev, args, 1, .or_else, "fallback value or function");
    const v = args[0];
    const fallback = args[1];
    const is_failed = switch (v.kind) {
        .nil => true,
        .table => blk: {
            if (ev.json_null != .none and v.u.t == ev.json_null) break :blk true;
            const ok_v = value.raw_get_str(&ev.o, v.u.t, "ok");
            break :blk ok_v.kind == .bool and !ok_v.u.b;
        },
        else => false,
    };
    if (!is_failed) return lib.ret1(ev, v);
    if (fallback.kind == .function) {
        const res = try eval.call_function(ev, fallback.u.func, &.{v});
        return lib.ret1(ev, if (res.len > 0) res[0] else NIL);
    }
    return lib.ret1(ev, fallback);
}

/// map(list, key_or_fn): `item[key]` or `fn(item, i)` of each item; a nil is left out.
fn lib_map(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "map";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .map);
    const selector = try selector_arg(ev, args, 1, .map, false);
    const l = list orelse return ret_out(ev, try new_out(ev));
    var out = try new_out_cap(ev, @intCast(l.n));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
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
    _ = f;
    const name = "flat_map";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .flat_map);
    const selector = try selector_arg(ev, args, 1, .flat_map, true);
    var out = try new_out(ev);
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
    const raw_pred = try predicate_arg(ev, args, 1, .count, true);
    const n = try table_meta.tlen(ev, t);
    if (raw_pred == .all) return if (n > 0) n else count_entries(ev, t);
    if (n > ITEMS_MAX) return too_many(ev, "count", n);
    if (n == 0) return 0;
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, t) != .none;
    var hits: i64 = 0;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, t, has_mt, i);
        if (try matches_compiled(ev, &compiled, item, i)) hits += 1;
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
    try eval.force_if_lazy(ev, t);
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
    if (target.kind == .table and ev.json_null != .none and target.u.t == ev.json_null) {
        target = NIL;
    }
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
    _ = f;
    const name = "uniq";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .uniq);
    const selector = try selector_arg(ev, args, 1, .uniq, true);
    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    const seen = try value.new_table(&ev.o, ev.arena, 0, .none);
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try table_meta.tget(ev, l.t, i);
        const selected = try select(ev, selector, item, i);
        if (selected.kind == .nil or is_nan(selected)) continue;
        // Two rows with the same content are equal, also when they are not the same table. The NUL
        // keeps the text of a row apart from a string item.
        const content = if (selected.kind == .table) try json.content_text(ev, selected) else null;
        const key = if (content) |text|
            try value.str_copy(&ev.o, ev.arena, try ev.arena.print("\x00{s}", .{text}))
        else
            selected;
        if (value.raw_get(&ev.o, seen, key).kind != .nil) continue;
        try value.raw_set(&ev.o, ev.arena, seen, key, value.TRUE);
        try push(ev, &out, name, item);
    }
    return ret_out(ev, out);
}

/// Converts a group/index key (string, number, boolean) into a string key; nil and NaN return
/// null so the item is skipped; any other value throws a clear error naming `helper_name`.
pub fn stringify_group_key(ev: *Eval, key: Value, helper_name: []const u8, i: i64) Error!?Value {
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

/// Lets `map[7]` and `map[true]` find the entries of the keys "7" and "true": the keys of a
/// group or an index are strings, and the script holds the value of the column.
fn add_key_lookup(ev: *Eval, map: value.TableId) Error!void {
    const mt = try value.new_table(&ev.o, ev.arena, 0, .none);
    const index = try lib.builtin(ev, "__index", key_lookup);
    try value.raw_set_str(&ev.o, ev.arena, mt, "__index", index);
    ev.o.tables.items(.mt)[@backingInt(map)] = mt;
}

fn key_lookup(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const map = arg(args, 0);
    const key = arg(args, 1);
    const missing = lib.ret1(ev, value.NIL);
    if (map.kind != .table) return missing;
    switch (key.kind) {
        .int, .float, .bool => {
            const text = (try stringify_group_key(ev, key, "index_by", 1)) orelse return missing;
            return lib.ret1(ev, value.raw_get(&ev.o, map.u.t, text));
        },
        else => return missing,
    }
}

pub const Bucket = struct { key: Value, count: i64 };

pub fn bucket_desc(_: void, a: Bucket, b: Bucket) bool {
    return a.count > b.count;
}

/// count_by(list, key_or_fn?, top?): frequency table `{{key=..., count=n}, ...}` sorted by
/// count descending (ties keep first-seen order), optionally limited to `top` rows.
fn lib_count_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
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
    const l = list orelse return ret_out(ev, try new_out(ev));
    const seen = try value.new_table(&ev.o, ev.arena, 0, .none);
    var buckets: std.ArrayList(Bucket) = .empty;
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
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
    var out = try new_out_cap(ev, limit);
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
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var other_key = false;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const raw = try select(ev, selector, item, i);
        const key = (try stringify_group_key(ev, raw, "group_by", i)) orelse continue;
        other_key = other_key or raw.kind != .string;
        var group = value.raw_get(&ev.o, groups, key);
        if (group.kind == .nil) {
            group = value.table_value(try value.new_table(&ev.o, ev.arena, 8, .array));
            try value.raw_set(&ev.o, ev.arena, groups, key, group);
        }
        try ev.o.tables.items(.arr)[@backingInt(group.u.t)].append(ev.arena, item);
    }
    if (other_key) try add_key_lookup(ev, groups);
    return lib.ret1(ev, value.table_value(groups));
}

// ---- sort_by, keys

/// The order of the kinds of sort keys: numbers, strings, false then true, any other value (in
/// the order of the input), and nil last in both directions.
const KeyClass = enum(u8) { number, string, boolean, other, nil };

pub fn key_class(v: Value) KeyClass {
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

pub const Entry = struct { key: Value, item: Value, class: KeyClass };

/// The sort order. The objects pointer lives for one sort, during which no string is made.
pub const Order = struct { o: *const value.Objects, desc: bool };

pub fn entry_less(order: Order, a: Entry, b: Entry) bool {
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
    _ = f;
    const name = "sort_by";
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .sort_by);
    const key_arg = arg(args, 1);
    if (key_arg.kind == .table) {
        const default_desc = if (arg(args, 2).kind != .nil) try order_arg(ev, args, 2) else false;
        const kn = value.raw_len(&ev.o, key_arg.u.t);
        if (kn <= 0 or kn > 16) return usage_error(ev, args, 1, .sort_by, "a string, table of 1..16 keys, or function");
        const KeySpec = struct { sel: Selector, desc: bool };
        var specs: [16]KeySpec = undefined;
        const spec_len: usize = @intCast(kn);
        var ki: usize = 0;
        while (ki < spec_len) : (ki += 1) {
            const kv = try table_meta.tget(ev, key_arg.u.t, @intCast(ki + 1));
            var desc = default_desc;
            var sel_val = kv;
            if (kv.kind == .string) {
                const raw = value.as_str(&ev.o, kv);
                if (raw.len > 1 and raw[0] == '-') {
                    sel_val = try value.str_copy(&ev.o, ev.arena, raw[1..]);
                    desc = true;
                } else if (raw.len > 1 and raw[0] == '+') {
                    sel_val = try value.str_copy(&ev.o, ev.arena, raw[1..]);
                    desc = false;
                }
            }
            const kargs = [2]Value{ arg(args, 0), sel_val };
            specs[ki] = .{ .sel = try selector_arg(ev, &kargs, 1, .sort_by, false), .desc = desc };
        }
        const l = list orelse return ret_out(ev, try new_out(ev));
        const MultiEntry = struct { keys: []const Entry, item: Value };
        var entries: std.ArrayList(MultiEntry) = .empty;
        try entries.ensureTotalCapacity(ev.arena, @intCast(l.n));
        const has_mt = meta.table_mt(ev, l.t) != .none;
        var i: i64 = 1;
        while (i <= l.n) : (i += 1) {
            try eval.tick(ev, 0);
            const item = try fast_get(ev, l.t, has_mt, i);
            if (item.kind == .nil) continue;
            const kslice = try ev.arena.alloc(Entry, spec_len);
            for (specs[0..spec_len], 0..) |sp, idx| {
                const k = try select(ev, sp.sel, item, i);
                kslice[idx] = .{ .key = k, .item = NIL, .class = key_class(k) };
            }
            entries.appendAssumeCapacity(.{ .keys = kslice, .item = item });
        }
        const MultiOrder = struct {
            o: *const value.Objects,
            specs: []const KeySpec,
            fn less(ctx: @This(), a: MultiEntry, b: MultiEntry) bool {
                for (ctx.specs, 0..) |sp, idx| {
                    const ord = Order{ .o = ctx.o, .desc = sp.desc };
                    if (entry_less(ord, a.keys[idx], b.keys[idx])) return true;
                    if (entry_less(ord, b.keys[idx], a.keys[idx])) return false;
                }
                return false;
            }
        };
        std.sort.block(MultiEntry, entries.items, MultiOrder{ .o = &ev.o, .specs = specs[0..spec_len] }, MultiOrder.less);
        var out = try new_out_cap(ev, entries.items.len);
        for (entries.items) |entry| try push(ev, &out, name, entry.item);
        carry_more(ev, out, arg(args, 0));
        const vt = val_total(ev, arg(args, 0));
        if (vt >= 0) value.set_array_total(&ev.o, out.t, vt);
        return ret_out(ev, out);
    }
    var desc_shorthand = false;
    var key_args = [2]Value{ arg(args, 0), key_arg };
    if (key_args[1].kind == .string) {
        const raw = value.as_str(&ev.o, key_args[1]);
        if (raw.len > 1 and raw[0] == '-') {
            key_args[1] = try value.str_copy(&ev.o, ev.arena, raw[1..]);
            desc_shorthand = true;
        }
    }
    const sel_slice: []const Value = if (desc_shorthand) &key_args else args;
    const selector = try selector_arg(ev, sel_slice, 1, .sort_by, true);
    const desc = if (arg(args, 2).kind != .nil)
        try order_arg(ev, args, 2)
    else
        desc_shorthand;
    const l = list orelse return ret_out(ev, try new_out(ev));
    var entries: std.ArrayList(Entry) = .empty;
    try entries.ensureTotalCapacity(ev.arena, @intCast(l.n));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const key = try select(ev, selector, item, i);
        entries.appendAssumeCapacity(.{ .key = key, .item = item, .class = key_class(key) });
    }
    std.sort.block(Entry, entries.items, Order{ .o = &ev.o, .desc = desc }, entry_less);
    var out = try new_out_cap(ev, entries.items.len);
    for (entries.items) |entry| try push(ev, &out, name, entry.item);
    return ret_out(ev, out);
}

/// keys(t): the keys of t, numbers in rising order, then strings in byte order, then any other
/// key in the table's order.
fn lib_keys(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "keys";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    var out = try new_out(ev);
    switch (source.kind) {
        .nil => return ret_out(ev, out),
        .table => try eval.force_if_lazy(ev, source.u.t),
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
    _ = f;
    const name = "split";
    try eval.check_stop(ev, 0);
    const raw_text = arg(args, 0);
    const is_jnull = raw_text.kind == .table and ev.json_null != .none and
        raw_text.u.t == ev.json_null;
    const text = if (is_jnull)
        NIL
    else
        try string_pattern.as_text(ev, raw_text);
    const sep = arg(args, 1);
    var out = try new_out(ev);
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
    _ = f;
    const name = "take";
    try eval.check_stop(ev, 0);
    const first_val = arg(args, 0);
    const n_val = arg(args, 1);
    const off_val = arg(args, 2);
    if (first_val.kind == .string) {
        if (n_val.kind != .int) return usage_error(ev, args, 1, .take, "an integer");
        const n = n_val.u.i;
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
        if (n >= 0) {
            var out = try new_out_cap(ev, @intCast(@min(n, ITEMS_MAX)));
            if (n == 0) return ret_out(ev, out);
            var at: usize = 0;
            var line_no: i64 = 0;
            while (true) {
                const bytes = value.as_str(&ev.o, first_val);
                if (at >= bytes.len) break;
                try eval.tick(ev, 0);
                const hit = std.mem.findScalarPos(u8, bytes, at, '\n');
                const raw_end = hit orelse bytes.len;
                line_no += 1;
                if (line_no > ITEMS_MAX) return too_many(ev, "lines", line_no);
                if (line_no >= offset) {
                    const end = if (raw_end > at and bytes[raw_end - 1] == '\r')
                        raw_end - 1
                    else
                        raw_end;
                    try push(ev, &out, name, try value.str_copy(&ev.o, ev.arena, bytes[at..end]));
                    if (out.n >= n) break;
                }
                if (hit == null) break;
                at = raw_end + 1;
            }
            return ret_out(ev, out);
        }
    }
    const list: ?List = if (first_val.kind == .string) blk: {
        const lines_tbl = try split_lines_table(ev, value.as_str(&ev.o, first_val));
        break :blk .{ .t = lines_tbl, .n = value.raw_len(&ev.o, lines_tbl) };
    } else try list_arg(ev, args, 0, .take);
    if (n_val.kind != .int) return usage_error(ev, args, 1, .take, "an integer");
    const n = n_val.u.i;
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
    const l = list orelse return ret_out(ev, try new_out(ev));
    const src_total = val_total(ev, first_val);
    const known_total: i64 = if (src_total >= 0) src_total else l.n;
    if (n == 0 or l.n == 0) {
        const empty_out = try new_out(ev);
        carry_more(ev, empty_out, first_val);
        if (l.n > 0) ev.o.tables.items(.more)[@backingInt(empty_out.t)] = true;
        value.set_array_total(&ev.o, empty_out.t, known_total);
        return ret_out(ev, empty_out);
    }
    var start: i64 = 1;
    var end: i64 = 0;
    if (n > 0) {
        if (offset > l.n) {
            const empty_out = try new_out(ev);
            carry_more(ev, empty_out, first_val);
            ev.o.tables.items(.more)[@backingInt(empty_out.t)] = true;
            value.set_array_total(&ev.o, empty_out.t, known_total);
            return ret_out(ev, empty_out);
        }
        start = offset;
        const span = l.n - start + 1;
        end = start + @min(n, span) - 1;
    } else {
        const want: u64 = @abs(n);
        const total: u64 = @intCast(l.n);
        start = if (want >= total) 1 else l.n - @as(i64, @intCast(want)) + 1;
        end = l.n;
    }
    var out = try new_out_cap(ev, @intCast(end - start + 1));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i = start;
    while (i <= end) : (i += 1) {
        try eval.tick(ev, 0);
        try push(ev, &out, name, try fast_get(ev, l.t, has_mt, i));
    }
    carry_more(ev, out, first_val);
    if (start > 1 or end < l.n) ev.o.tables.items(.more)[@backingInt(out.t)] = true;
    value.set_array_total(&ev.o, out.t, known_total);
    return ret_out(ev, out);
}

pub const NumericSummary = struct {
    count: i64 = 0,
    int_sum: i64 = 0,
    float_sum: f64 = 0,
    is_float: bool = false,
    min_val: Value = NIL,
    max_val: Value = NIL,

    pub fn add(summary: *NumericSummary, v: Value) void {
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

    pub fn sum_value(summary: NumericSummary) Value {
        return if (summary.is_float)
            value.float_value(summary.float_sum)
        else
            value.int_value(summary.int_sum);
    }

    pub fn sum_f64(summary: NumericSummary) f64 {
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
    const raw_pred = try predicate_arg(ev, args, 1, .first, true);
    const l = list orelse return lib.ret1(ev, NIL);
    if (l.n == 0) return lib.ret1(ev, NIL);
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (compiled == .all) {
            if (item.kind != .nil) return lib.ret1(ev, item);
        } else if (try matches_compiled(ev, &compiled, item, i)) {
            return lib.ret1(ev, item);
        }
    }
    return lib.ret1(ev, NIL);
}
/// each(list, fn): calls `fn(item, i)` for each non-nil item, stopping early if `fn` returns
/// explicit `false`, and returns the receiver.
fn lib_each(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .each);
    const func_v = arg(args, 1);
    if (func_v.kind != .function) return usage_error(ev, args, 1, .each, "a function");
    const l = list orelse return lib.ret1(ev, arg(args, 0));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const ret = try eval.call_value(ev, func_v, &.{ item, value.int_value(i) });
        if (ret.len > 0 and ret[0].kind == .bool and !ret[0].u.b) break;
    }
    return lib.ret1(ev, arg(args, 0));
}

fn exact_int(v: Value) ?i64 {
    return switch (v.kind) {
        .int => v.u.i,
        .float => blk: {
            const x = v.u.f;
            if (!std.math.isFinite(x) or @trunc(x) != x) break :blk null;
            if (x < -9223372036854775808.0 or x >= 9223372036854775808.0) break :blk null;
            break :blk @intFromFloat(x);
        },
        else => null,
    };
}

/// range(n) -> {1..n}; range(a, b, step?) -> {a, a+step, ...} inclusive, capped at ITEMS_MAX.
fn lib_range(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const a_val = arg(args, 0);
    const first_int = exact_int(a_val) orelse return usage_error(ev, args, 0, .range, "an integer");
    var start: i64 = 1;
    var stop: i64 = first_int;
    var step: i64 = 1;
    if (args.len >= 2 and args[1].kind != .nil) {
        start = first_int;
        stop = exact_int(args[1]) orelse return usage_error(ev, args, 1, .range, "an integer");
    }
    if (args.len >= 3 and args[2].kind != .nil) {
        step = exact_int(args[2]) orelse return usage_error(ev, args, 2, .range, "an integer");
    }
    if (step == 0) return eval.throw_at_caller(ev, "range(a, b?, step?): step must not be 0");
    var out = try new_out(ev);
    var cur: i128 = start;
    const stop_wide: i128 = stop;
    const step_wide: i128 = step;
    while ((step_wide > 0 and cur <= stop_wide) or (step_wide < 0 and cur >= stop_wide)) : (cur += step_wide) {
        try eval.tick(ev, 0);
        try push(ev, &out, "range", value.int_value(@intCast(cur)));
    }
    return ret_out(ev, out);
}

const ITERATE_DEFAULT_MAX: i64 = 1024;

/// iterate(init, fn, max?): generates `{init, fn(init, 1), ...}` while non-nil up to `max` items.
fn lib_iterate(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const init = arg(args, 0);
    const func_v = arg(args, 1);
    if (func_v.kind != .function and meta.metamethod(ev, func_v, .call).kind == .nil) {
        return usage_error(ev, args, 1, .iterate, "a function");
    }
    var limit: i64 = ITERATE_DEFAULT_MAX;
    if (args.len >= 3 and args[2].kind != .nil) {
        limit = exact_int(args[2]) orelse return usage_error(ev, args, 2, .iterate, "an integer");
        if (limit < 0) return negative_length(ev, 2, .iterate);
        if (limit > ITEMS_MAX) limit = ITEMS_MAX;
    }
    var out = try new_out(ev);
    if (init.kind == .nil or limit == 0) return ret_out(ev, out);
    var cur = init;
    var step: i64 = 1;
    while (step <= limit) : (step += 1) {
        try eval.tick(ev, 0);
        try push(ev, &out, "iterate", cur);
        if (step == limit) break;
        const next = try eval.call_value(ev, func_v, &.{ cur, value.int_value(step) });
        cur = if (next.len > 0) next[0] else NIL;
        if (cur.kind == .nil) break;
    }
    return ret_out(ev, out);
}

/// take_while(list, pred): returns the leading prefix of items matching `pred` (stops on first miss).
fn lib_take_while(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .take_while);
    const raw_pred = try predicate_arg(ev, args, 1, .take_while, false);
    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (!try matches_compiled(ev, &compiled, item, i)) break;
        try push(ev, &out, "take_while", item);
    }
    return ret_out(ev, out);
}

/// scan(list, init, fn) or scan(list, fn, init): prefix fold returning each successive `fn(acc, item, i)`.
fn lib_scan(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .scan);
    const a1 = arg(args, 1);
    const a2 = arg(args, 2);
    const fn_first = a2.kind != .function and a1.kind == .function;
    var acc = if (fn_first) a2 else a1;
    const func_v = if (fn_first) a1 else a2;
    if (func_v.kind != .function) return usage_error(ev, args, 2, .scan, "a function");
    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const next = try eval.call_value(ev, func_v, &.{ acc, item, value.int_value(i) });
        acc = if (next.len > 0) next[0] else NIL;
        try push(ev, &out, "scan", acc);
    }
    return ret_out(ev, out);
}

/// reduce(list, init, fn) or reduce(list, fn, init): folds `acc = fn(acc, item, i)` across non-nil
/// items; nil/empty returns `init`.
fn lib_reduce(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .reduce);
    const a1 = arg(args, 1);
    const a2 = arg(args, 2);
    const fn_first = a2.kind != .function and a1.kind == .function;
    var acc = if (fn_first) a2 else a1;
    const func_v = if (fn_first) a1 else a2;
    if (func_v.kind != .function) return usage_error(ev, args, 2, .reduce, "a function");
    const l = list orelse return lib.ret1(ev, acc);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const res = try eval.call_value(ev, func_v, &.{ acc, item, value.int_value(i) });
        acc = lib.arg(res, 0);
    }
    return lib.ret1(ev, acc);
}

/// index_by(list, key_or_fn, val_or_fn?): lookup object `{[key] = item|val}` (last wins on duplicate
/// keys; nil/NaN keys are skipped).
fn lib_index_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .index_by);
    const selector = try selector_arg(ev, args, 1, .index_by, false);
    const raw_val_arg = arg(args, 2);
    const const_val: ?Value = if (raw_val_arg.kind == .bool) raw_val_arg else null;
    const val_selector: ?Selector = if (raw_val_arg.kind != .nil and const_val == null)
        try selector_arg(ev, args, 2, .index_by, false)
    else
        null;
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    const l = list orelse return lib.ret1(ev, value.table_value(out));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var other_key = false;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const raw = try select(ev, selector, item, i);
        const key = (try stringify_group_key(ev, raw, "index_by", i)) orelse continue;
        other_key = other_key or raw.kind != .string;
        const val = if (const_val) |cv| cv else if (val_selector) |vs| try select(ev, vs, item, i) else item;
        try value.raw_set(&ev.o, ev.arena, out, key, val);
    }
    if (other_key) try add_key_lookup(ev, out);
    return lib.ret1(ev, value.table_value(out));
}

/// values(t): the values of `t`, in the deterministic `keys(t)` order.
fn lib_values(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "values";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    var out = try new_out(ev);
    switch (source.kind) {
        .nil => return ret_out(ev, out),
        .table => try eval.force_if_lazy(ev, source.u.t),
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

/// entries(t) / t:entries(): list of `{key = k, value = v}` in deterministic `keys(t)` order.
/// Bridges `group_by` maps directly into method chains (`xs:group_by("k"):entries():map(...)`).
/// With `{leaves=true}` each `key` is the path of a value that is not a table with entries.
fn lib_entries(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "entries";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    var out = try new_out(ev);
    switch (source.kind) {
        .nil => return ret_out(ev, out),
        .table => try eval.force_if_lazy(ev, source.u.t),
        else => return usage_error(ev, args, 0, .entries, "a table"),
    }
    if (try entries_leaves(ev, args)) {
        try push_leaves(ev, &out, source.u.t);
        return ret_out(ev, out);
    }
    const list = try sorted_entries(ev, name, source.u.t);
    for (list) |entry| {
        try push(ev, &out, name, try entry_pair(ev, entry.key, entry.item));
    }
    return ret_out(ev, out);
}

/// The nested tables that `entries(t, {leaves=true})` goes into; a table below is an error.
const LEAVES_DEPTH_MAX = 32;

/// The option of `entries`; only a table is one, so `xs:map(entries)` can pass its index.
fn entries_leaves(ev: *Eval, args: []const Value) Error!bool {
    const options = arg(args, 1);
    if (options.kind != .table) return false;
    var key = NIL;
    while (value.table_next(&ev.o, options.u.t, key)) |entry| {
        if (entry.k.kind == .nil) break;
        key = entry.k;
        if (key.kind != .string or !std.mem.eql(u8, value.as_str(&ev.o, key), "leaves")) {
            return eval.throw_at_caller(ev, "entries: the only option is leaves=true");
        }
    }
    return value.truthy(value.raw_get_str(&ev.o, options.u.t, "leaves"));
}

fn entry_pair(ev: *Eval, key: Value, item: Value) Error!Value {
    const pair = try value.new_table(&ev.o, ev.arena, 2, .object);
    try value.raw_set_str(&ev.o, ev.arena, pair, "key", key);
    try value.raw_set_str(&ev.o, ev.arena, pair, "value", item);
    return value.table_value(pair);
}

/// The entries of `t` in the order of `keys(t)`.
fn sorted_entries(ev: *Eval, name: []const u8, t: TableId) Error![]const Entry {
    var list: std.ArrayList(Entry) = .empty;
    var key = NIL;
    while (true) {
        try eval.tick(ev, 0);
        const entry = value.table_next(&ev.o, t, key) orelse break;
        if (entry.k.kind == .nil) break;
        key = entry.k;
        if (list.items.len >= ITEMS_MAX) {
            return too_many(ev, name, @intCast(list.items.len + 1));
        }
        try list.append(ev.arena, .{ .key = key, .item = entry.v, .class = key_class(key) });
    }
    std.sort.block(Entry, list.items, Order{ .o = &ev.o, .desc = false }, entry_less);
    return list.items;
}

/// One row for each value below `root` that is not a table with entries; `key` is its path.
/// An empty table and JSON null are values. A limit is an error, never a mark on a row: a filter
/// or a count would drop the mark.
fn push_leaves(ev: *Eval, out: *Out, root: TableId) Error!void {
    const name = "entries";
    const Level = struct { rest: []const Entry, path: []const u8 };
    var levels_buffer: [LEAVES_DEPTH_MAX]Level = undefined;
    var levels: std.ArrayList(Level) = .initBuffer(&levels_buffer);
    levels.appendAssumeCapacity(.{ .rest = try sorted_entries(ev, name, root), .path = "" });
    while (levels.items.len > 0) {
        try eval.tick(ev, 0);
        const level = &levels.items[levels.items.len - 1];
        if (level.rest.len == 0) {
            _ = levels.pop();
            continue;
        }
        const entry = level.rest[0];
        level.rest = level.rest[1..];
        const path = try leaf_path(ev, level.path, entry.key);
        if (entry.item.kind == .table and entry.item.u.t != ev.json_null) {
            try eval.force_if_lazy(ev, entry.item.u.t);
            const below = try sorted_entries(ev, name, entry.item.u.t);
            if (below.len > 0) {
                if (levels.items.len == LEAVES_DEPTH_MAX) {
                    const msg = try ev.arena.print("{s}: leaves=true goes {d} tables deep, " ++
                        "and {s} has more; call it on an inner table", .{
                        name, LEAVES_DEPTH_MAX, path,
                    });
                    return eval.throw_at_caller(ev, msg);
                }
                levels.appendAssumeCapacity(.{ .rest = below, .path = path });
                continue;
            }
        }
        const path_value = try value.str_copy(&ev.o, ev.arena, path);
        try push(ev, out, name, try entry_pair(ev, path_value, entry.item));
    }
}

/// `labels.paste`, `items[1]`; a key that holds a character of the path form is quoted.
fn leaf_path(ev: *Eval, parent: []const u8, key: Value) Error![]const u8 {
    return switch (key.kind) {
        .int => ev.arena.print("{s}[{d}]", .{ parent, key.u.i }),
        .float => ev.arena.print("{s}[{d}]", .{ parent, key.u.f }),
        .bool => ev.arena.print("{s}[{}]", .{ parent, key.u.b }),
        .string => blk: {
            const word = value.as_str(&ev.o, key);
            if (word.len == 0 or std.mem.findAny(u8, word, ".[]\"\n") != null) {
                break :blk ev.arena.print("{s}[{f}]", .{ parent, std.json.fmt(word, .{}) });
            }
            const dot = if (parent.len > 0) "." else "";
            break :blk ev.arena.print("{s}{s}{s}", .{ parent, dot, word });
        },
        else => ev.arena.print("{s}[{t}]", .{ parent, key.kind }),
    };
}
// ---- top, slice, contains, agg, union

/// top(list, key_or_fn?, n?) | top(list, n?): alias of count_by with default top=15.
fn lib_top(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    if (args.len <= 1) {
        const fwd = [_]Value{ arg(args, 0), value.int_value(15) };
        return lib_count_by(ev, &fwd, f);
    }
    if (args.len == 2 and arg(args, 1).kind != .int and arg(args, 1).kind != .float) {
        const fwd = [_]Value{ arg(args, 0), arg(args, 1), value.int_value(15) };
        return lib_count_by(ev, &fwd, f);
    }
    return lib_count_by(ev, args, f);
}

/// slice(read|list|str, first, last?): 1-based inclusive line slice joined by "\n"; a list of rows
/// gives the list of these rows.
/// Respects read{}.first when given a read{} result table; clamps to valid bounds; disjoint -> "".
fn lib_slice(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const target = arg(args, 0);
    if (target.kind == .nil or
        (target.kind == .table and ev.json_null != .none and target.u.t == ev.json_null))
    {
        return lib.ret1(ev, value.str_value(.empty));
    }
    const first_v = arg(args, 1);
    if (first_v.kind != .int) return usage_error(ev, args, 1, .slice, "an integer");
    const last_v = arg(args, 2);
    const last_line: i64 = switch (last_v.kind) {
        .nil => first_v.u.i,
        .int => last_v.u.i,
        else => return usage_error(ev, args, 2, .slice, "an integer"),
    };
    const first_line = first_v.u.i;
    var base_first: i64 = 1;
    if (target.kind == .table) try eval.force_if_lazy(ev, target.u.t);
    if (target.kind == .table and ev.o.tables.items(.meta)[@backingInt(target.u.t)] == .text) {
        const rf = value.raw_get_str(&ev.o, target.u.t, "first");
        if (rf.kind == .int and rf.u.i >= 1) base_first = rf.u.i;
    }
    const list = (try list_arg(ev, args, 0, .slice)) orelse
        return lib.ret1(ev, value.str_value(.empty));
    if (list.n <= 0 or last_line < first_line) return lib.ret1(ev, value.str_value(.empty));
    const lo = @max(@as(i64, 1), first_line -| base_first +| 1);
    const hi = @min(list.n, last_line -| base_first +| 1);
    if (hi < lo) return lib.ret1(ev, value.str_value(.empty));
    // Rows have no text to join: a text result would drop them.
    if ((try table_meta.tget(ev, list.t, lo)).kind == .table) {
        const rows = try value.new_table(&ev.o, ev.arena, 0, .array);
        var row: i64 = lo;
        while (row <= hi) : (row += 1) {
            try eval.tick(ev, 0);
            const item = try table_meta.tget(ev, list.t, row);
            try value.raw_set(&ev.o, ev.arena, rows, value.int_value(row - lo + 1), item);
        }
        return lib.ret1(ev, value.table_value(rows));
    }
    var buf: std.ArrayList(u8) = .empty;
    var i: i64 = lo;
    while (i <= hi) : (i += 1) {
        try eval.tick(ev, 0);
        if (i > lo) try buf.append(ev.arena, '\n');
        const item = try table_meta.tget(ev, list.t, i);
        var num_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const s: ?[]const u8 = switch (item.kind) {
            .string => value.as_str(&ev.o, item),
            .int, .float, .bool => value.basic_tostring(&ev.o, &num_buf, item),
            else => null,
        };
        if (s) |piece| {
            if (buf.items.len + piece.len > JOIN_BYTES_MAX) {
                return eval.throw_at_caller(ev, "slice: result exceeds byte limit");
            }
            try buf.appendSlice(ev.arena, piece);
        }
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, buf.items));
}

/// contains(list|str, val): substring check on strings, exact raw-equal membership on lists/results.
fn lib_contains(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const target = arg(args, 0);
    const needle = arg(args, 1);
    if (target.kind == .nil or
        (target.kind == .table and ev.json_null != .none and target.u.t == ev.json_null))
    {
        return lib.ret1(ev, value.bool_value(false));
    }
    if (target.kind == .string) {
        if (needle.kind != .string) return usage_error(ev, args, 1, .contains, "a string");
        const hay = value.as_str(&ev.o, target);
        const sub = value.as_str(&ev.o, needle);
        return lib.ret1(ev, value.bool_value(std.mem.find(u8, hay, sub) != null));
    }
    const list = (try list_arg(ev, args, 0, .contains)) orelse
        return lib.ret1(ev, value.bool_value(false));
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = 1;
    while (i <= list.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        if (value.raw_equal(&ev.o, item, needle)) {
            return lib.ret1(ev, value.bool_value(true));
        }
    }
    return lib.ret1(ev, value.bool_value(false));
}

const AggOp = enum { count, count_if, count_distinct, count_distinct_if, sum, avg, min, max, first, collect, collect_distinct };

pub const CountIfPred = union(enum) {
    truthy,
    falsy,
    eq_str: []const u8,
    ne_str: []const u8,
    eq_int: i64,
    ne_int: i64,
    lt_num: f64,
    le_num: f64,
    gt_num: f64,
    ge_num: f64,
    eq_bool: bool,
    ne_bool: bool,
    starts_with: []const u8,
    not_starts_with: []const u8,
    ends_with: []const u8,
    not_ends_with: []const u8,
    contains: []const u8,
    not_contains: []const u8,
};

pub const COUNT_IF_TERMS_MAX: usize = 8;

pub const CountIfAtom = struct {
    field: []const u8,
    pred: CountIfPred,
};

pub const CountIfClause = struct {
    atoms: [COUNT_IF_TERMS_MAX]CountIfAtom = undefined,
    len: usize = 0,
};

pub const CountIfCompound = struct {
    clauses: [COUNT_IF_TERMS_MAX]CountIfClause = undefined,
    len: usize = 0,
};

const CompiledCountIfAtom = struct {
    key: Key,
    pred: CountIfPred,
};

const CompiledCountIfClause = struct {
    atoms: [COUNT_IF_TERMS_MAX]CompiledCountIfAtom = undefined,
    len: usize = 0,
};

const CompiledCountIf = struct {
    clauses: [COUNT_IF_TERMS_MAX]CompiledCountIfClause = undefined,
    len: usize = 0,
};

const AggCol = struct {
    out_name: []const u8,
    op: AggOp,
    key: ?Key,
    count_if_expr: CompiledCountIf = .{},
    collect_limit: u32 = 0, // 0 = unlimited
};
fn unquote_agg_lit(raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len >= 2 and ((t[0] == '\'' and t[t.len - 1] == '\'') or (t[0] == '"' and t[t.len - 1] == '"'))) {
        const inner = t[1 .. t.len - 1];
        if (std.mem.findScalar(u8, inner, t[0]) != null) return null;
        return inner;
    }
    return null;
}

fn is_valid_agg_field(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '.')) return false;
    }
    return true;
}

fn is_bare_ident(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

pub fn parse_count_if_expr(raw_inner: []const u8) ?struct { field: []const u8, pred: CountIfPred } {
    const inner = std.mem.trim(u8, raw_inner, " \t");
    if (inner.len == 0) return null;
    if (is_valid_agg_field(inner)) return .{ .field = inner, .pred = .truthy };

    var negated = false;
    var body = inner;
    if (repo_query.count_if_negated(body)) |rest| {
        negated = true;
        body = rest;
        if (body.len == 0) return null;
        if (is_valid_agg_field(body)) return .{ .field = body, .pred = .falsy };
    }
    if (repo_query.count_if_infix(body)) |term| {
        if (!is_valid_agg_field(term.field)) return null;
        return .{
            .field = term.field,
            .pred = repo_query.count_if_text_pred(CountIfPred, term.op, negated, term.lit),
        };
    }
    // Method predicates: [!]col:starts_with('p'), [!]col:ends_with('s'), [!]col:contains('x')
    if (std.mem.findScalar(u8, body, ':')) |colon| {
        const col = std.mem.trim(u8, body[0..colon], " \t");
        if (!is_valid_agg_field(col)) return null;
        const rest = std.mem.trim(u8, body[colon + 1 ..], " \t");
        const lp = std.mem.findScalar(u8, rest, '(') orelse return null;
        if (rest[rest.len - 1] != ')') return null;
        const mname = std.mem.trim(u8, rest[0..lp], " \t");
        const lit = unquote_agg_lit(rest[lp + 1 .. rest.len - 1]) orelse return null;
        if (std.mem.eql(u8, mname, "starts_with")) {
            return .{ .field = col, .pred = if (negated) .{ .not_starts_with = lit } else .{ .starts_with = lit } };
        }
        if (std.mem.eql(u8, mname, "ends_with")) {
            return .{ .field = col, .pred = if (negated) .{ .not_ends_with = lit } else .{ .ends_with = lit } };
        }
        if (std.mem.eql(u8, mname, "contains")) {
            return .{ .field = col, .pred = if (negated) .{ .not_contains = lit } else .{ .contains = lit } };
        }
        return null;
    }
    // Function-call predicates matching :where{} op names:
    // [!]prefix/not_prefix/starts_with/suffix/not_suffix/ends_with/contains/not_contains(col,'s')
    if (std.mem.findScalar(u8, body, '(')) |lp| {
        if (body[body.len - 1] == ')') {
            const fname = std.mem.trim(u8, body[0..lp], " \t");
            if (std.meta.stringToEnum(repo_query.CountIfText, fname)) |op| {
                const args_body = body[lp + 1 .. body.len - 1];
                if (std.mem.findScalar(u8, args_body, ',')) |comma| {
                    const col = std.mem.trim(u8, args_body[0..comma], " \t");
                    if (is_valid_agg_field(col)) {
                        if (unquote_agg_lit(args_body[comma + 1 ..])) |lit| {
                            return .{
                                .field = col,
                                .pred = repo_query.count_if_text_pred(
                                    CountIfPred,
                                    op,
                                    negated,
                                    lit,
                                ),
                            };
                        }
                    }
                }
            }
        }
    }

    if (negated) return null;

    // Comparison predicates: col == / != / ~= / >= / <= / > / < lit
    const CmpOp = enum { eq, ne, ge, le, gt, lt };
    const op_info: ?struct { pos: usize, len: usize, op: CmpOp } = if (std.mem.find(u8, body, "==")) |p|
        .{ .pos = p, .len = 2, .op = .eq }
    else if (std.mem.find(u8, body, "!=")) |p|
        .{ .pos = p, .len = 2, .op = .ne }
    else if (std.mem.find(u8, body, "~=")) |p|
        .{ .pos = p, .len = 2, .op = .ne }
    else if (std.mem.find(u8, body, ">=")) |p|
        .{ .pos = p, .len = 2, .op = .ge }
    else if (std.mem.find(u8, body, "<=")) |p|
        .{ .pos = p, .len = 2, .op = .le }
    else if (std.mem.findScalar(u8, body, '>')) |p|
        .{ .pos = p, .len = 1, .op = .gt }
    else if (std.mem.findScalar(u8, body, '<')) |p|
        .{ .pos = p, .len = 1, .op = .lt }
    else
        null;
    const oi = op_info orelse return null;
    const col = std.mem.trim(u8, body[0..oi.pos], " \t");
    if (!is_valid_agg_field(col)) return null;
    const rhs = std.mem.trim(u8, body[oi.pos + oi.len ..], " \t");
    switch (oi.op) {
        .ge, .le, .gt, .lt => {
            const num = std.fmt.parseFloat(f64, rhs) catch return null;
            if (std.math.isNan(num)) return null;
            return .{ .field = col, .pred = switch (oi.op) {
                .ge => .{ .ge_num = num },
                .le => .{ .le_num = num },
                .gt => .{ .gt_num = num },
                .lt => .{ .lt_num = num },
                else => unreachable,
            } };
        },
        .eq, .ne => {
            const neg = oi.op == .ne;
            if (unquote_agg_lit(rhs)) |s| {
                return .{ .field = col, .pred = if (neg) .{ .ne_str = s } else .{ .eq_str = s } };
            }
            if (std.mem.eql(u8, rhs, "true")) {
                return .{ .field = col, .pred = if (neg) .{ .ne_bool = true } else .{ .eq_bool = true } };
            }
            if (std.mem.eql(u8, rhs, "false")) {
                return .{ .field = col, .pred = if (neg) .{ .ne_bool = false } else .{ .eq_bool = false } };
            }
            if (std.fmt.parseInt(i64, rhs, 10)) |n| {
                return .{ .field = col, .pred = if (neg) .{ .ne_int = n } else .{ .eq_int = n } };
            } else |_| {}
            if (repo_query.count_if_is_nil(rhs)) return null;
            if (is_bare_ident(rhs)) {
                return .{ .field = col, .pred = if (neg) .{ .ne_str = rhs } else .{ .eq_str = rhs } };
            }
            return null;
        },
    }
}

fn find_bool_sep(s: []const u8, word: []const u8, sym: []const u8) ?struct { pos: usize, len: usize } {
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        if (c == '\'' or c == '"') {
            quote = c;
            continue;
        }
        if (i + sym.len <= s.len and std.mem.eql(u8, s[i .. i + sym.len], sym)) {
            return .{ .pos = i, .len = sym.len };
        }
        if (i + word.len <= s.len and std.mem.eql(u8, s[i .. i + word.len], word)) {
            const prev_ok = i == 0 or s[i - 1] == ' ' or s[i - 1] == '\t' or s[i - 1] == ')';
            const next_i = i + word.len;
            const next_ok = next_i == s.len or s[next_i] == ' ' or s[next_i] == '\t' or s[next_i] == '(' or s[next_i] == '!';
            if (prev_ok and next_ok) return .{ .pos = i, .len = word.len };
        }
    }
    return null;
}

pub fn parse_count_if_compound(raw_inner: []const u8) ?CountIfCompound {
    var out: CountIfCompound = .{};
    var rem_or = std.mem.trim(u8, raw_inner, " \t");
    if (rem_or.len == 0) return null;
    while (true) {
        if (out.len >= COUNT_IF_TERMS_MAX) return null;
        const or_sep = find_bool_sep(rem_or, "or", "||");
        const part_or = if (or_sep) |sp| rem_or[0..sp.pos] else rem_or;
        var clause: CountIfClause = .{};
        var rem_and = std.mem.trim(u8, part_or, " \t");
        if (rem_and.len == 0) return null;
        while (true) {
            if (clause.len >= COUNT_IF_TERMS_MAX) return null;
            const and_sep = find_bool_sep(rem_and, "and", "&&");
            const part_and = if (and_sep) |sp| rem_and[0..sp.pos] else rem_and;
            const atom = parse_count_if_expr(part_and) orelse return null;
            clause.atoms[clause.len] = .{ .field = atom.field, .pred = atom.pred };
            clause.len += 1;
            if (and_sep) |sp| {
                rem_and = std.mem.trim(u8, rem_and[sp.pos + sp.len ..], " \t");
            } else break;
        }
        out.clauses[out.len] = clause;
        out.len += 1;
        if (or_sep) |sp| {
            rem_or = std.mem.trim(u8, rem_or[sp.pos + sp.len ..], " \t");
        } else break;
    }
    return if (out.len > 0) out else null;
}

fn eval_count_if_pred(ev: *const Eval, v: Value, pred: CountIfPred) bool {
    return switch (pred) {
        .truthy => has_value(ev, v),
        .falsy => !has_value(ev, v),
        .eq_str => |s| v.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, v), s),
        .ne_str => |s| v.kind != .string or !std.mem.eql(u8, value.as_str(&ev.o, v), s),
        .eq_int => |n| v.kind == .int and v.u.i == n,
        .ne_int => |n| v.kind != .int or v.u.i != n,
        .lt_num => |n| if (as_number(v)) |x| x < n else false,
        .le_num => |n| if (as_number(v)) |x| x <= n else false,
        .gt_num => |n| if (as_number(v)) |x| x > n else false,
        .ge_num => |n| if (as_number(v)) |x| x >= n else false,
        .eq_bool => |b| v.kind == .bool and v.u.b == b,
        .ne_bool => |b| v.kind != .bool or v.u.b != b,
        .starts_with => |p| v.kind == .string and std.mem.startsWith(u8, value.as_str(&ev.o, v), p),
        .not_starts_with => |p| v.kind != .string or !std.mem.startsWith(u8, value.as_str(&ev.o, v), p),
        .ends_with => |s| v.kind == .string and std.mem.endsWith(u8, value.as_str(&ev.o, v), s),
        .not_ends_with => |s| v.kind != .string or !std.mem.endsWith(u8, value.as_str(&ev.o, v), s),
        .contains => |sub| v.kind == .string and fast_contains(value.as_str(&ev.o, v), sub),
        .not_contains => |sub| v.kind != .string or !fast_contains(value.as_str(&ev.o, v), sub),
    };
}
/// Whether `count_if(f)` counts the value: nil, JSON null, false, `""`, 0 and an empty list do
/// not (`!f` counts them).
fn has_value(ev: *const Eval, v: Value) bool {
    return switch (v.kind) {
        .nil => false,
        .bool => v.u.b,
        .int => v.u.i != 0,
        .float => v.u.f != 0,
        .string => value.as_str(&ev.o, v).len > 0,
        .table => if (ev.json_null != .none and v.u.t == ev.json_null)
            false
        else if (value.table_next(&ev.o, v.u.t, NIL)) |entry|
            entry.k.kind != .nil
        else
            false,
        else => true,
    };
}

fn eval_count_if_compiled(ev: *Eval, item: Value, expr: CompiledCountIf) Error!bool {
    for (expr.clauses[0..expr.len]) |clause| {
        var all_ok = true;
        for (clause.atoms[0..clause.len]) |atom| {
            const v = try field(ev, item, atom.key);
            const hit = if (short_kind(ev, atom.key, v)) |got| switch (atom.pred) {
                .eq_str => |want| def_kind.is_kind_of(got, want),
                .ne_str => |want| !def_kind.is_kind_of(got, want),
                else => eval_count_if_pred(ev, v, atom.pred),
            } else eval_count_if_pred(ev, v, atom.pred);
            if (!hit) {
                all_ok = false;
                break;
            }
        }
        if (all_ok) return true;
    }
    return false;
}

fn parse_agg_spec_expr(raw: []const u8) ?struct {
    op: AggOp,
    field: []const u8,
    count_if_compound: CountIfCompound = .{},
    collect_limit: u32 = 0,
} {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (std.mem.eql(u8, trimmed, "count") or std.mem.eql(u8, trimmed, "count(*)")) {
        return .{ .op = .count, .field = "" };
    }
    const lp = std.mem.findScalar(u8, trimmed, '(') orelse return null;
    if (trimmed[trimmed.len - 1] != ')') return null;
    const op_name = std.mem.trim(u8, trimmed[0..lp], " \t");
    const col_field = std.mem.trim(u8, trimmed[lp + 1 .. trimmed.len - 1], " \t");
    const op = std.meta.stringToEnum(AggOp, op_name) orelse return null;
    if (op == .count_if) {
        const ci = parse_count_if_compound(col_field) orelse return null;
        return .{ .op = .count_if, .field = "", .count_if_compound = ci };
    }
    if (op == .count_distinct_if) {
        const comma = std.mem.findScalar(u8, col_field, ',') orelse return null;
        const fname = std.mem.trim(u8, col_field[0..comma], " \t");
        const cond_raw = std.mem.trim(u8, col_field[comma + 1 ..], " \t");
        if (!is_valid_agg_field(fname)) return null;
        const ci = parse_count_if_compound(cond_raw) orelse return null;
        return .{ .op = .count_distinct_if, .field = fname, .count_if_compound = ci };
    }
    if (op == .collect or op == .collect_distinct) {
        if (std.mem.findScalar(u8, col_field, ',')) |comma| {
            const fname = std.mem.trim(u8, col_field[0..comma], " \t");
            const lim_str = std.mem.trim(u8, col_field[comma + 1 ..], " \t");
            if (!is_valid_agg_field(fname)) return null;
            const lim = std.fmt.parseInt(u32, lim_str, 10) catch return null;
            return .{ .op = op, .field = fname, .collect_limit = lim };
        }
    }
    if (op != .count and !is_valid_agg_field(col_field)) return null;
    return .{ .op = op, .field = col_field };
}

fn agg_num(v: Value) ?f64 {
    return switch (v.kind) {
        .int => @floatFromInt(v.u.i),
        .float => if (std.math.isNan(v.u.f)) null else v.u.f,
        .bool => if (v.u.b) 1.0 else 0.0,
        else => null,
    };
}

const AggState = struct {
    count: i64 = 0,
    sum_f: f64 = 0,
    sum_i: i64 = 0,
    sum_is_float: bool = false,
    num_count: i64 = 0,
    min_v: ?f64 = null,
    max_v: ?f64 = null,
    min_s: ?Value = null,
    max_s: ?Value = null,
    first_v: ?Value = null,
    distinct: std.hash_map.String(void) = .empty,
    collected: std.ArrayList(Value) = .empty,

    fn update(self: *AggState, ev: *Eval, col: AggCol, item: Value, idx: i64) Error!void {
        switch (col.op) {
            .count => self.count += 1,
            .count_if => {
                if (try eval_count_if_compiled(ev, item, col.count_if_expr)) self.count += 1;
            },
            .count_distinct => {
                const v = try field(ev, item, col.key.?);
                if (try stringify_group_key(ev, v, "agg", idx)) |k| {
                    const ks = try ev.arena.dupe(u8, value.as_str(&ev.o, k));
                    try self.distinct.put(ev.arena, ks, {});
                }
            },
            .count_distinct_if => {
                if (try eval_count_if_compiled(ev, item, col.count_if_expr)) {
                    const v = try field(ev, item, col.key.?);
                    if (try stringify_group_key(ev, v, "agg", idx)) |k| {
                        const ks = try ev.arena.dupe(u8, value.as_str(&ev.o, k));
                        try self.distinct.put(ev.arena, ks, {});
                    }
                }
            },
            .sum, .avg => {
                const v = try field(ev, item, col.key.?);
                if (v.kind == .int) {
                    if (!self.sum_is_float) {
                        const res = @addWithOverflow(self.sum_i, v.u.i);
                        if (res[1] == 0) {
                            self.sum_i = res[0];
                        } else {
                            self.sum_is_float = true;
                            self.sum_f = @as(f64, @floatFromInt(self.sum_i)) +
                                @as(f64, @floatFromInt(v.u.i));
                        }
                    } else {
                        self.sum_f += @as(f64, @floatFromInt(v.u.i));
                    }
                    self.num_count += 1;
                } else if (v.kind == .bool) {
                    const b_i: i64 = if (v.u.b) 1 else 0;
                    if (!self.sum_is_float) {
                        self.sum_i += b_i;
                    } else {
                        self.sum_f += @as(f64, @floatFromInt(b_i));
                    }
                    self.num_count += 1;
                } else if (agg_num(v)) |num| {
                    if (!self.sum_is_float) {
                        self.sum_f = @as(f64, @floatFromInt(self.sum_i));
                        self.sum_is_float = true;
                    }
                    self.sum_f += num;
                    self.num_count += 1;
                }
            },
            .min => {
                const v = try field(ev, item, col.key.?);
                if (agg_num(v)) |num| {
                    self.min_v = if (self.min_v) |cur| @min(cur, num) else num;
                } else if (v.kind == .string) {
                    const s = value.as_str(&ev.o, v);
                    if (self.min_s) |cur| {
                        if (std.mem.order(u8, s, value.as_str(&ev.o, cur)) == .lt) self.min_s = v;
                    } else {
                        self.min_s = v;
                    }
                }
            },
            .max => {
                const v = try field(ev, item, col.key.?);
                if (agg_num(v)) |num| {
                    self.max_v = if (self.max_v) |cur| @max(cur, num) else num;
                } else if (v.kind == .string) {
                    const s = value.as_str(&ev.o, v);
                    if (self.max_s) |cur| {
                        if (std.mem.order(u8, s, value.as_str(&ev.o, cur)) == .gt) self.max_s = v;
                    } else {
                        self.max_s = v;
                    }
                }
            },
            .first => {
                if (self.first_v == null) {
                    const v = try field(ev, item, col.key.?);
                    if (v.kind != .nil) self.first_v = v;
                }
            },
            .collect => {
                const v = try field(ev, item, col.key.?);
                const non_empty = v.kind != .nil and !(v.kind == .string and value.as_str(&ev.o, v).len == 0);
                if (non_empty) {
                    const cap: usize = if (col.collect_limit > 0) col.collect_limit else @intCast(ITEMS_MAX);
                    if (self.collected.items.len < cap) {
                        try self.collected.append(ev.arena, v);
                    }
                    self.count += 1;
                }
            },
            .collect_distinct => {
                const v = try field(ev, item, col.key.?);
                if (v.kind == .string and value.as_str(&ev.o, v).len == 0) return;
                if (try stringify_group_key(ev, v, "agg", idx)) |k| {
                    const ks = try ev.arena.dupe(u8, value.as_str(&ev.o, k));
                    if (!self.distinct.contains(ks)) {
                        try self.distinct.put(ev.arena, ks, {});
                        const cap: usize = if (col.collect_limit > 0) col.collect_limit else @intCast(ITEMS_MAX);
                        if (self.collected.items.len < cap) {
                            try self.collected.append(ev.arena, v);
                        }
                    }
                }
            },
        }
    }

    fn finish(self: *const AggState, ev: *Eval, op: AggOp) Error!Value {
        return switch (op) {
            .count, .count_if => value.int_value(self.count),
            .count_distinct, .count_distinct_if => value.int_value(@intCast(self.distinct.count())),
            .sum => if (self.sum_is_float) value.float_value(self.sum_f) else value.int_value(self.sum_i),
            .avg => blk: {
                if (self.num_count == 0) break :blk NIL;
                const tot = if (self.sum_is_float) self.sum_f else @as(f64, @floatFromInt(self.sum_i));
                break :blk value.float_value(tot / @as(f64, @floatFromInt(self.num_count)));
            },
            .min => if (self.min_v) |m| value.float_value(m) else (self.min_s orelse NIL),
            .max => if (self.max_v) |m| value.float_value(m) else (self.max_s orelse NIL),
            .first => self.first_v orelse NIL,
            .collect, .collect_distinct => blk: {
                const arr = try value.new_table(&ev.o, ev.arena, @intCast(self.collected.items.len), .array);
                for (self.collected.items, 1..) |v, idx| {
                    try value.raw_set(&ev.o, ev.arena, arr, value.int_value(@intCast(idx)), v);
                }
                break :blk value.table_value(arr);
            },
        };
    }
};

/// The key of a keyed order argument of agg: `{order = "-calls"}`.
const AggOrderKey = enum { order };

/// The order argument of agg: a string or a list of strings as it is, and the value of a table
/// whose one key is `order` (`{order = "-calls"}`). null: a keyed table with another key.
pub fn agg_order_value(ev: *Eval, v: Value) ?Value {
    if (v.kind != .table or value.raw_len(&ev.o, v.u.t) > 0) return v;
    const first = value.table_next(&ev.o, v.u.t, NIL) orelse return null;
    if (first.k.kind == .nil) return v;
    if (first.k.kind != .string) return null;
    const key = value.as_str(&ev.o, first.k);
    if (std.meta.stringToEnum(AggOrderKey, key) == null) return null;
    const next = value.table_next(&ev.o, v.u.t, first.k) orelse return null;
    return if (next.k.kind == .nil) first.v else null;
}
/// agg(list, group_key_or_fn?, spec): in-memory SQL-style aggregation returning a dense list of
/// `{[group_col]=key, <spec cols...>}` rows in first-seen key order. If `group_key_or_fn` is nil,
/// returns a 1-row summary table.
fn lib_agg(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .agg);
    const multi_group = arg(args, 1).kind == .table and arg(args, 2).kind == .table;
    const ungrouped_shorthand = arg(args, 1).kind == .table and !multi_group;
    const group_v = if (ungrouped_shorthand) NIL else arg(args, 1);
    const spec_idx: usize = if (ungrouped_shorthand) 1 else 2;
    const order_idx: usize = if (ungrouped_shorthand) 2 else 3;
    const spec_v = arg(args, spec_idx);
    const order_v = agg_order_value(ev, arg(args, order_idx)) orelse return usage_error(
        ev,
        args,
        order_idx,
        .agg,
        "an order string like \"-calls\", a list of order strings, or {order=\"-calls\"}",
    );
    if (spec_v.kind != .table) return usage_error(ev, args, spec_idx, .agg, "an aggregation spec table");
    const AggOrderSpec = struct { col: []const u8, desc: bool };
    var order_specs: [16]AggOrderSpec = undefined;
    var order_len: usize = 0;
    if (order_v.kind == .string) {
        const raw_ord = value.as_str(&ev.o, order_v);
        if (raw_ord.len > 1 and raw_ord[0] == '-') {
            order_specs[0] = .{ .col = raw_ord[1..], .desc = true };
            order_len = 1;
        } else if (raw_ord.len > 0) {
            order_specs[0] = .{ .col = raw_ord, .desc = false };
            order_len = 1;
        }
    } else if (order_v.kind == .table) {
        const on = value.raw_len(&ev.o, order_v.u.t);
        if (on <= 0 or on > 16) return usage_error(ev, args, order_idx, .agg, "an order string like \"-calls\" or table of 1..16 order strings");
        var oi: usize = 0;
        while (oi < @as(usize, @intCast(on))) : (oi += 1) {
            const ov = try table_meta.tget(ev, order_v.u.t, @intCast(oi + 1));
            if (ov.kind != .string) return usage_error(ev, args, order_idx, .agg, "an order string like \"-calls\" or table of order strings");
            const raw_ord = value.as_str(&ev.o, ov);
            if (raw_ord.len > 1 and raw_ord[0] == '-') {
                order_specs[order_len] = .{ .col = raw_ord[1..], .desc = true };
                order_len += 1;
            } else if (raw_ord.len > 0) {
                order_specs[order_len] = .{ .col = raw_ord, .desc = false };
                order_len += 1;
            }
        }
    } else if (order_v.kind != .nil) {
        return usage_error(ev, args, order_idx, .agg, "an order column string like \"-calls\" or table of order strings");
    }

    const GroupCol = struct {
        name: []const u8,
        from: Selector,
    };
    const GROUP_COLS_MAX: usize = 16;
    var multi_cols: std.ArrayList(GroupCol) = .empty;
    var group_col_name: ?[]const u8 = null;
    var selector: ?Selector = null;

    if (multi_group) {
        // Each entry is one group column: "col", alias = "col" or alias = fn.
        const gt = group_v.u.t;
        const usage = "a non-empty table of group columns: \"col\", alias = \"col\" or alias = fn";
        var gk = NIL;
        for (0..GROUP_COLS_MAX + 1) |_| {
            const entry = value.table_next(&ev.o, gt, gk) orelse break;
            if (entry.k.kind == .nil) break;
            gk = entry.k;
            if (multi_cols.items.len == GROUP_COLS_MAX) {
                return eval.throw_at_caller(ev, "agg: at most 16 group columns");
            }
            const named = entry.k.kind == .string;
            if (entry.v.kind != .string and !(named and entry.v.kind == .function)) {
                return usage_error(ev, args, 1, .agg, usage);
            }
            const name = value.as_str(&ev.o, if (named) entry.k else entry.v);
            if (name.len == 0 or
                (entry.v.kind == .string and value.as_str(&ev.o, entry.v).len == 0))
            {
                return usage_error(ev, args, 1, .agg, usage);
            }
            for (multi_cols.items) |col| if (std.mem.eql(u8, col.name, name)) {
                return eval.throw_at_caller(
                    ev,
                    try ev.arena.print("agg: two group columns are named \"{s}\"", .{name}),
                );
            };
            try multi_cols.append(ev.arena, .{
                .name = try ev.arena.dupe(u8, name),
                .from = if (entry.v.kind == .function)
                    .{ .func = entry.v }
                else
                    .{ .key = try key_of(ev, .agg, entry.v) },
            });
        }
        if (multi_cols.items.len == 0) return usage_error(ev, args, 1, .agg, usage);
        if (multi_cols.items.len == 1 and multi_cols.items[0].from == .func) {
            group_col_name = multi_cols.items[0].name;
            selector = multi_cols.items[0].from;
            multi_cols.clearRetainingCapacity();
        }
    } else {
        group_col_name = switch (group_v.kind) {
            .nil => null,
            .string => try ev.arena.dupe(u8, value.as_str(&ev.o, group_v)),
            .function => "key",
            else => return usage_error(ev, args, 1, .agg, "a field name, list of field names, function, {alias = fn}, or nil"),
        };
        selector = if (group_v.kind == .nil)
            null
        else
            try selector_arg(ev, args, 1, .agg, false);
    }

    var cols: std.ArrayList(AggCol) = .empty;
    var sk = NIL;
    while (true) {
        const entry = value.table_next(&ev.o, spec_v.u.t, sk) orelse break;
        if (entry.k.kind == .nil) break;
        sk = entry.k;
        if (entry.k.kind != .string or entry.v.kind != .string) {
            return usage_error(ev, args, spec_idx, .agg, "{col=\"count\"|\"sum(f)\"|...}");
        }
        const raw_expr = value.as_str(&ev.o, entry.v);
        const parsed = parse_agg_spec_expr(raw_expr) orelse {
            const msg = try ev.arena.print(
                "agg: unsupported expression '{s}'; use count, count_distinct(f), " ++
                    "count_distinct_if(f, expr), sum(f), " ++
                    "avg(f), min(f), max(f), first(f), collect(f,N), collect_distinct(f,N), or " ++
                    "count_if(expr) with f, !f (nil/false/\"\"/0), ==, !=, <, <=, >, >=, " ++
                    "f prefix 's' (infix: [not_]prefix/suffix/contains), f:starts_with('s'), " ++
                    "f:ends_with('s'), f:contains('s'), prefix/not_prefix/suffix/not_suffix/" ++
                    "contains/not_contains(f,'s'), and, or; write !f, not f == nil",
                .{raw_expr},
            );
            return eval.throw_at_caller(ev, msg);
        };
        const col_key: ?Key = if (parsed.field.len > 0)
            try key_of(ev, .agg, try value.str_copy(&ev.o, ev.arena, parsed.field))
        else
            null;
        var compiled_ci: CompiledCountIf = .{};
        if (parsed.op == .count_if or parsed.op == .count_distinct_if) {
            compiled_ci.len = parsed.count_if_compound.len;
            for (parsed.count_if_compound.clauses[0..parsed.count_if_compound.len], 0..) |cl, ci_idx| {
                var ccl: CompiledCountIfClause = .{ .len = cl.len };
                for (cl.atoms[0..cl.len], 0..) |at, ai_idx| {
                    const ak = try key_of(ev, .agg, try value.str_copy(&ev.o, ev.arena, at.field));
                    const cp: CountIfPred = switch (at.pred) {
                        .eq_str => |s| .{ .eq_str = try ev.arena.dupe(u8, s) },
                        .ne_str => |s| .{ .ne_str = try ev.arena.dupe(u8, s) },
                        .starts_with => |s| .{ .starts_with = try ev.arena.dupe(u8, s) },
                        .not_starts_with => |s| .{ .not_starts_with = try ev.arena.dupe(u8, s) },
                        .ends_with => |s| .{ .ends_with = try ev.arena.dupe(u8, s) },
                        .not_ends_with => |s| .{ .not_ends_with = try ev.arena.dupe(u8, s) },
                        .contains => |s| .{ .contains = try ev.arena.dupe(u8, s) },
                        .not_contains => |s| .{ .not_contains = try ev.arena.dupe(u8, s) },
                        else => |other| other,
                    };
                    ccl.atoms[ai_idx] = .{ .key = ak, .pred = cp };
                }
                compiled_ci.clauses[ci_idx] = ccl;
            }
        }
        try cols.append(ev.arena, .{
            .out_name = try ev.arena.dupe(u8, value.as_str(&ev.o, entry.k)),
            .op = parsed.op,
            .key = col_key,
            .count_if_expr = compiled_ci,
            .collect_limit = parsed.collect_limit,
        });
    }
    if (cols.items.len == 0) {
        return eval.throw_at_caller(ev, "agg: spec table must have at least one aggregation");
    }

    const AggBucket = struct {
        key_val: Value,
        key_vals: []Value = &.{},
        states: []AggState,
    };
    var buckets: std.ArrayList(AggBucket) = .empty;
    var index: std.hash_map.String(usize) = .empty;
    var composite_buf: std.Io.Writer.Allocating = .init(ev.arena);
    var cur_vals_buf: [GROUP_COLS_MAX]Value = undefined;

    if (list) |l| {
        const has_mt = meta.table_mt(ev, l.t) != .none;
        var i: i64 = 1;
        while (i <= l.n) : (i += 1) {
            try eval.tick(ev, 0);
            const item = try fast_get(ev, l.t, has_mt, i);
            if (item.kind == .nil) continue;
            const is_multi_col = multi_cols.items.len > 0;
            const bucket_idx: usize = if (is_multi_col) blk: {
                composite_buf.clearRetainingCapacity();
                const cw = &composite_buf.writer;
                for (multi_cols.items, 0..) |gc, gi| {
                    const raw_k = try select(ev, gc.from, item, i);
                    if (raw_k.kind == .nil) {
                        cw.writeAll("N|") catch return error.OutOfMemory;
                    } else if (try stringify_group_key(ev, raw_k, "agg", i)) |key_str_val| {
                        const ks = value.as_str(&ev.o, key_str_val);
                        cw.print("V{d}:{s}|", .{ ks.len, ks }) catch return error.OutOfMemory;
                    } else {
                        cw.writeAll("N|") catch return error.OutOfMemory;
                    }
                    cur_vals_buf[gi] = raw_k;
                }
                const ck = composite_buf.written();
                if (index.get(ck)) |bi| break :blk bi;
                const dup_k = try ev.arena.dupe(u8, ck);
                const key_vals = try ev.arena.dupe(Value, cur_vals_buf[0..multi_cols.items.len]);
                const states = try ev.arena.alloc(AggState, cols.items.len);
                @memset(states, .{});
                const bi = buckets.items.len;
                try buckets.append(ev.arena, .{ .key_val = NIL, .key_vals = key_vals, .states = states });
                try index.put(ev.arena, dup_k, bi);
                break :blk bi;
            } else if (selector) |sel| blk: {
                const raw_k = try select(ev, sel, item, i);
                composite_buf.clearRetainingCapacity();
                const cw = &composite_buf.writer;
                if (raw_k.kind == .nil) {
                    cw.writeAll("N") catch return error.OutOfMemory;
                } else if (try stringify_group_key(ev, raw_k, "agg", i)) |key_str_val| {
                    const ks = value.as_str(&ev.o, key_str_val);
                    cw.print("V{s}", .{ks}) catch return error.OutOfMemory;
                } else {
                    cw.writeAll("N") catch return error.OutOfMemory;
                }
                const ck = composite_buf.written();
                if (index.get(ck)) |bi| break :blk bi;
                const dup_k = try ev.arena.dupe(u8, ck);
                const states = try ev.arena.alloc(AggState, cols.items.len);
                @memset(states, .{});
                const bi = buckets.items.len;
                try buckets.append(ev.arena, .{ .key_val = raw_k, .states = states });
                try index.put(ev.arena, dup_k, bi);
                break :blk bi;
            } else blk: {
                if (buckets.items.len == 0) {
                    const states = try ev.arena.alloc(AggState, cols.items.len);
                    @memset(states, .{});
                    try buckets.append(ev.arena, .{ .key_val = NIL, .states = states });
                }
                break :blk 0;
            };
            const states = buckets.items[bucket_idx].states;
            for (cols.items, 0..) |col, ci| {
                try states[ci].update(ev, col, item, i);
            }
        }
    }

    if (multi_cols.items.len == 0 and selector == null and buckets.items.len == 0) {
        const states = try ev.arena.alloc(AggState, cols.items.len);
        @memset(states, .{});
        try buckets.append(ev.arena, .{ .key_val = NIL, .states = states });
    }

    var out = try new_out_cap(ev, buckets.items.len);
    for (buckets.items) |*b| {
        const row = try value.new_table(&ev.o, ev.arena, 0, .object);
        if (multi_cols.items.len > 0) {
            for (multi_cols.items, 0..) |gc, gi| {
                try value.raw_set_str(&ev.o, ev.arena, row, gc.name, b.key_vals[gi]);
            }
        } else if (group_col_name) |gname| {
            try value.raw_set_str(&ev.o, ev.arena, row, gname, b.key_val);
        }
        for (cols.items, 0..) |col, ci| {
            try value.raw_set_str(&ev.o, ev.arena, row, col.out_name, try b.states[ci].finish(ev, col.op));
        }
        try push(ev, &out, "agg", value.table_value(row));
    }
    if (order_len > 0 and out.n > 1) {
        const arr = ev.o.tables.items(.arr)[@backingInt(out.t)].items;
        if (order_len == 1) {
            var entries: std.ArrayList(Entry) = .empty;
            try entries.ensureTotalCapacity(ev.arena, @intCast(out.n));
            for (arr) |row_v| {
                const kv = if (row_v.kind == .table) value.raw_get_str(&ev.o, row_v.u.t, order_specs[0].col) else NIL;
                entries.appendAssumeCapacity(.{ .key = kv, .item = row_v, .class = key_class(kv) });
            }
            std.sort.block(Entry, entries.items, Order{ .o = &ev.o, .desc = order_specs[0].desc }, entry_less);
            var sorted = try new_out_cap(ev, entries.items.len);
            for (entries.items) |entry| try push(ev, &sorted, "agg", entry.item);
            carry_more(ev, sorted, arg(args, 0));
            return ret_out(ev, sorted);
        }
        const MultiEntry = struct { keys: []const Entry, item: Value };
        var entries: std.ArrayList(MultiEntry) = .empty;
        try entries.ensureTotalCapacity(ev.arena, @intCast(out.n));
        for (arr) |row_v| {
            const ks = try ev.arena.alloc(Entry, order_len);
            for (order_specs[0..order_len], 0..) |sp, idx| {
                const kv = if (row_v.kind == .table) value.raw_get_str(&ev.o, row_v.u.t, sp.col) else NIL;
                ks[idx] = .{ .key = kv, .item = NIL, .class = key_class(kv) };
            }
            entries.appendAssumeCapacity(.{ .keys = ks, .item = row_v });
        }
        const MultiOrder = struct {
            o: *const value.Objects,
            specs: []const AggOrderSpec,
            fn less(ctx: @This(), a: MultiEntry, b: MultiEntry) bool {
                for (ctx.specs, 0..) |sp, idx| {
                    const ord = Order{ .o = ctx.o, .desc = sp.desc };
                    if (entry_less(ord, a.keys[idx], b.keys[idx])) return true;
                    if (entry_less(ord, b.keys[idx], a.keys[idx])) return false;
                }
                return false;
            }
        };
        std.sort.block(MultiEntry, entries.items, MultiOrder{ .o = &ev.o, .specs = order_specs[0..order_len] }, MultiOrder.less);
        var sorted = try new_out_cap(ev, entries.items.len);
        for (entries.items) |entry| try push(ev, &sorted, "agg", entry.item);
        carry_more(ev, sorted, arg(args, 0));
        return ret_out(ev, sorted);
    }
    carry_more(ev, out, arg(args, 0));
    return ret_out(ev, out);
}

/// enumerate(list|read|str, start?): returns `{{index=i, value=v}, ...}` (1-based by default,
/// or starting at `read.first` when given a sliced `read{}` result).
fn lib_enumerate(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .enumerate);
    var start: i64 = 1;
    const start_v = arg(args, 1);
    if (start_v.kind == .int) {
        start = start_v.u.i;
    } else if (start_v.kind != .nil) {
        return usage_error(ev, args, 1, .enumerate, "an integer start index");
    } else if (arg(args, 0).kind == .table) {
        const t = arg(args, 0).u.t;
        if (value.raw_get_str(&ev.o, t, "lines").kind == .table) {
            const first_v = value.raw_get_str(&ev.o, t, "first");
            if (first_v.kind == .int and first_v.u.i >= 1) start = first_v.u.i;
        }
    }
    const l = list orelse return ret_out(ev, try new_out(ev));
    var out = try new_out_cap(ev, @intCast(@max(l.n, 0)));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        const row = try value.new_table(&ev.o, ev.arena, 0, .object);
        try value.raw_set_str(&ev.o, ev.arena, row, "index", value.int_value(start + i - 1));
        try value.raw_set_str(&ev.o, ev.arena, row, "value", item);
        try push(ev, &out, "enumerate", value.table_value(row));
    }
    return ret_out(ev, out);
}

/// where_any(list, {pred1, pred2, ...}): keeps items matching ANY predicate in the list (OR).
/// Each predicate follows `#ref:where` rules (table `{col=v|op}`, string key, or function).
fn lib_where_any(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .where_any);
    const preds_v = arg(args, 1);
    if (preds_v.kind != .table) return usage_error(ev, args, 1, .where_any, "a list of predicates {pred1, pred2, ...}");
    const pn = try table_meta.tlen(ev, preds_v.u.t);
    if (pn < 0 or pn > KEYS_MAX) return usage_error(ev, args, 1, .where_any, "a list of 1..256 predicates");
    const l = list orelse return ret_out(ev, try new_out(ev));
    if (pn == 0) return ret_out(ev, try new_out(ev));

    var compiled: std.ArrayList(CompiledPredicate) = .empty;
    defer for (compiled.items) |*cp| cp.deinit();
    var pi: i64 = 1;
    while (pi <= pn) : (pi += 1) {
        const pv = try table_meta.tget(ev, preds_v.u.t, pi);
        const raw_pred = switch (pv.kind) {
            .table => Predicate{ .pattern = pv.u.t },
            .string => Predicate{ .key = try key_of(ev, .where_any, pv) },
            .function => Predicate{ .func = pv },
            else => return usage_error(ev, args, 1, .where_any, "a list of table, string, or function predicates"),
        };
        try compiled.append(ev.arena, try compile_predicate(ev, raw_pred));
    }

    var out = try new_out(ev);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        for (compiled.items) |*cp| {
            if (try matches_compiled(ev, cp, item, i)) {
                try push(ev, &out, "where_any", item);
                break;
            }
        }
    }
    return ret_out(ev, out);
}

fn extend_one_row(ev: *Eval, item: Value, spec_v: Value, idx: i64) Error!Value {
    const copy = try value.new_table(&ev.o, ev.arena, 0, .object);
    if (item.kind == .table) {
        keep_metatable(ev, copy, item.u.t);
        var k = NIL;
        for (0..KEYS_MAX + 1) |_| {
            const e = value.table_next(&ev.o, item.u.t, k) orelse break;
            if (e.k.kind == .nil) break;
            k = e.k;
            try value.raw_set(&ev.o, ev.arena, copy, e.k, e.v);
        }
    }
    if (spec_v.kind == .function) {
        const patch = try call_item(ev, spec_v, item, idx);
        if (patch.kind == .table) {
            var pk = NIL;
            for (0..KEYS_MAX + 1) |_| {
                const pe = value.table_next(&ev.o, patch.u.t, pk) orelse break;
                if (pe.k.kind == .nil) break;
                pk = pe.k;
                try value.raw_set(&ev.o, ev.arena, copy, pe.k, pe.v);
            }
        }
    } else {
        var sk = NIL;
        for (0..KEYS_MAX + 1) |_| {
            const se = value.table_next(&ev.o, spec_v.u.t, sk) orelse break;
            if (se.k.kind == .nil) break;
            sk = se.k;
            const val = if (se.v.kind == .function)
                try call_item(ev, se.v, item, idx)
            else
                se.v;
            try value.raw_set(&ev.o, ev.arena, copy, se.k, val);
            if (val.kind == .nil and se.k.kind == .string and
                TestScope.RemovedColumn.of(value.as_str(&ev.o, se.k)) != null)
            {
                try lazy_collection.accept_defined_column(ev, copy);
            }
        }
    }
    if (item.kind == .table) try lazy_collection.keep_test_column(ev, copy, item.u.t);
    return value.table_value(copy);
}

/// extend(list|row, {col=val|fn, ...}|fn): returns an immutable shallow copy of each row
/// (or a single record row, e.g. after `:first()`) with derived or constant columns applied.
fn lib_extend(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const src = arg(args, 0);
    const spec_v = arg(args, 1);
    if (spec_v.kind != .table and spec_v.kind != .function) {
        return usage_error(ev, args, 1, .extend, "a column spec table {col=val|fn} or patch function");
    }
    if (src.kind == .nil) return ret_out(ev, try new_out(ev));

    // Support extending a single record table (e.g. `:agg(...):first():extend{...}`).
    if (src.kind == .table and value.raw_len(&ev.o, src.u.t) == 0 and
        value.raw_get_str(&ev.o, src.u.t, "rows").kind == .nil and
        value.raw_get_str(&ev.o, src.u.t, "items").kind == .nil and
        value.raw_get_str(&ev.o, src.u.t, "lines").kind == .nil and
        value.raw_get_str(&ev.o, src.u.t, "entries").kind == .nil)
    {
        if (value.table_next(&ev.o, src.u.t, NIL)) |first_e| {
            if (first_e.k.kind != .nil) {
                return lib.ret1(ev, try extend_one_row(ev, src, spec_v, 1));
            }
        }
    }

    const list = try list_arg(ev, args, 0, .extend);
    const l = list orelse return ret_out(ev, try new_out(ev));
    var out = try new_out_cap(ev, @intCast(@max(l.n, 0)));
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        try push(ev, &out, "extend", try extend_one_row(ev, item, spec_v, i));
    }
    return ret_out(ev, out);
}
/// union(a, b, ...): splices multiple lists or tool results (auto-unwrapping .rows/.items/.lines/.entries;
/// skips nil, json.null, and try() failure tables `{ok=false}`).
fn lib_union(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return lib_concat_impl(ev, args, .@"union", "union");
}

fn lib_concat(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return lib_concat_impl(ev, args, .concat, "concat");
}

fn lib_concat_impl(ev: *Eval, args: []const Value, helper: Helper, op_name: []const u8) Error![]const Value {
    try eval.check_stop(ev, 0);
    var out = try new_out(ev);
    for (0..args.len) |ai| {
        const v = args[ai];
        if (v.kind == .nil) continue;
        if (v.kind == .table) {
            try eval.force_if_lazy(ev, v.u.t);
            if (ev.json_null != .none and v.u.t == ev.json_null) continue;
            const ok_v = value.raw_get_str(&ev.o, v.u.t, "ok");
            if (ok_v.kind == .bool and !ok_v.u.b) continue;
        }
        const list = (try list_arg(ev, args, ai, helper)) orelse continue;
        carry_more(ev, out, v);
        const has_mt = meta.table_mt(ev, list.t) != .none;
        var i: i64 = 1;
        while (i <= list.n) : (i += 1) {
            try eval.tick(ev, 0);
            const item = try fast_get(ev, list.t, has_mt, i);
            if (item.kind == .nil) continue;
            try push(ev, &out, op_name, item);
        }
    }
    return ret_out(ev, out);
}
/// reject(list|str, pred): inverse of filter — keeps items/lines that do NOT match `pred`.
fn lib_reject(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const name = "reject";
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    const raw_pred = try predicate_arg(ev, args, 1, .reject, false);
    if (source.kind == .nil) return ret_out(ev, try new_out(ev));
    if (source.kind == .string) {
        var compiled = try compile_predicate(ev, raw_pred);
        defer compiled.deinit();
        const raw = try ev.arena.dupe(u8, value.as_str(&ev.o, source));
        var out = try new_out(ev);
        if (raw.len == 0) return ret_out(ev, out);
        var it = std.mem.splitScalar(u8, raw, '\n');
        var i: i64 = 1;
        while (it.next()) |line| : (i += 1) {
            try eval.tick(ev, 0);
            const item = try value.str_copy(&ev.o, ev.arena, line);
            if (!try matches_compiled(ev, &compiled, item, i)) try push(ev, &out, name, item);
        }
        return ret_out(ev, out);
    }
    if (source.kind != .table) return usage_error(ev, args, 0, .reject, "a table or a string");
    const unwrapped = try unwrap_result(ev, source.u.t);
    const n = try table_meta.tlen(ev, unwrapped);
    if (n < 0) return negative_length(ev, 0, .reject);
    if (n > ITEMS_MAX) return too_many(ev, name, n);
    var out = try new_out(ev);
    if (n == 0) return ret_out(ev, out);
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, unwrapped) != .none;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, unwrapped, has_mt, i);
        if (!try matches_compiled(ev, &compiled, item, i)) try push(ev, &out, name, item);
    }
    return ret_out(ev, out);
}

/// any(list, pred?): true iff at least one item matches `pred` (short-circuits; omitted pred = non-empty).
fn lib_any(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .any)) orelse return lib.ret1(ev, value.bool_value(false));
    const raw_pred = try predicate_arg(ev, args, 1, .any, true);
    if (list.n == 0) return lib.ret1(ev, value.bool_value(false));
    if (raw_pred == .all) return lib.ret1(ev, value.bool_value(true));
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = 1;
    while (i <= list.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        if (try matches_compiled(ev, &compiled, item, i)) return lib.ret1(ev, value.bool_value(true));
    }
    return lib.ret1(ev, value.bool_value(false));
}

/// every(list, pred): true iff every item matches `pred` (short-circuits; empty list is vacuously true).
fn lib_every(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .every)) orelse return lib.ret1(ev, value.bool_value(true));
    const raw_pred = try predicate_arg(ev, args, 1, .every, false);
    if (list.n == 0) return lib.ret1(ev, value.bool_value(true));
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = 1;
    while (i <= list.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        if (!try matches_compiled(ev, &compiled, item, i)) return lib.ret1(ev, value.bool_value(false));
    }
    return lib.ret1(ev, value.bool_value(true));
}

/// none(list, pred?): true iff no item matches `pred` (short-circuits; omitted pred = empty).
fn lib_none(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .none)) orelse return lib.ret1(ev, value.bool_value(true));
    const raw_pred = try predicate_arg(ev, args, 1, .none, true);
    if (list.n == 0) return lib.ret1(ev, value.bool_value(true));
    if (raw_pred == .all) return lib.ret1(ev, value.bool_value(false));
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = 1;
    while (i <= list.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        if (try matches_compiled(ev, &compiled, item, i)) return lib.ret1(ev, value.bool_value(false));
    }
    return lib.ret1(ev, value.bool_value(true));
}

/// last(list, pred?): last item (or last matching `pred`), or nil if none.
fn lib_last(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .last)) orelse return lib.ret1(ev, NIL);
    const raw_pred = try predicate_arg(ev, args, 1, .last, true);
    if (list.n == 0) return lib.ret1(ev, NIL);
    const has_mt = meta.table_mt(ev, list.t) != .none;
    if (raw_pred == .all) return lib.ret1(ev, try fast_get(ev, list.t, has_mt, list.n));
    var compiled = try compile_predicate(ev, raw_pred);
    defer compiled.deinit();
    var i: i64 = list.n;
    while (i >= 1) : (i -= 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        if (try matches_compiled(ev, &compiled, item, i)) return lib.ret1(ev, item);
    }
    return lib.ret1(ev, NIL);
}

fn extreme_by(ev: *Eval, args: []const Value, helper: Helper, pick_max: bool) Error![]const Value {
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, helper)) orelse return lib.ret1(ev, NIL);
    const selector = try selector_arg(ev, args, 1, helper, false);
    if (list.n == 0) return lib.ret1(ev, NIL);
    const has_mt = meta.table_mt(ev, list.t) != .none;
    const ord = Order{ .o = &ev.o, .desc = pick_max };
    var has_best = false;
    var best: Entry = undefined;
    var i: i64 = 1;
    while (i <= list.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        const key = try select(ev, selector, item, i);
        if (key.kind == .nil) continue;
        const cand: Entry = .{ .key = key, .item = item, .class = key_class(key) };
        if (!has_best or entry_less(ord, cand, best)) {
            best = cand;
            has_best = true;
        }
    }
    return lib.ret1(ev, if (has_best) best.item else NIL);
}

fn lib_min_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return extreme_by(ev, args, .min_by, false);
}

fn lib_max_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return extreme_by(ev, args, .max_by, true);
}

/// drop(list|str, n): skips first `n` items (or drops last `|n|` when `n < 0`).
fn lib_drop(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const source = arg(args, 0);
    const nv = arg(args, 1);
    if (nv.kind != .int) return usage_error(ev, args, 1, .drop, "an integer");
    const n_drop = nv.u.i;
    if (source.kind == .nil) return ret_out(ev, try new_out(ev));
    const list = (try list_arg(ev, args, 0, .drop)) orelse return ret_out(ev, try new_out(ev));
    var out = try new_out(ev);
    if (list.n == 0) return ret_out(ev, out);
    const start: i64 = if (n_drop >= 0) n_drop +| 1 else 1;
    const stop: i64 = if (n_drop >= 0) list.n else list.n +| n_drop;
    if (start > stop or stop < 1) return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = @max(@as(i64, 1), start);
    while (i <= @min(list.n, stop)) : (i += 1) {
        try eval.tick(ev, 0);
        try push(ev, &out, "drop", try fast_get(ev, list.t, has_mt, i));
    }
    return ret_out(ev, out);
}

/// reverse(list): returns items in reverse order.
fn lib_reverse(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .reverse)) orelse return ret_out(ev, try new_out(ev));
    var out = try new_out_cap(ev, @intCast(list.n));
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = list.n;
    while (i >= 1) : (i -= 1) {
        try eval.tick(ev, 0);
        try push(ev, &out, "reverse", try fast_get(ev, list.t, has_mt, i));
    }
    return ret_out(ev, out);
}

/// compact(list): drops nil, json.null, empty strings "", and failed try() tables `{ok=false}`.
fn lib_compact(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .compact)) orelse return ret_out(ev, try new_out(ev));
    var out = try new_out(ev);
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = 1;
    while (i <= list.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, list.t, has_mt, i);
        if (item.kind == .nil) continue;
        if (item.kind == .string and item.n == 0) continue;
        if (item.kind == .table) {
            if (ev.json_null != .none and item.u.t == ev.json_null) continue;
            const ok_v = value.raw_get_str(&ev.o, item.u.t, "ok");
            if (ok_v.kind == .bool and !ok_v.u.b) continue;
        }
        try push(ev, &out, "compact", item);
    }
    return ret_out(ev, out);
}

/// chunk(list, size): splits list into sub-lists of at most `size` items.
fn lib_chunk(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = (try list_arg(ev, args, 0, .chunk)) orelse return ret_out(ev, try new_out(ev));
    const sz_v = arg(args, 1);
    if (sz_v.kind != .int or sz_v.u.i < 1) return usage_error(ev, args, 1, .chunk, "a positive integer");
    const size = sz_v.u.i;
    var out = try new_out(ev);
    if (list.n == 0) return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, list.t) != .none;
    var i: i64 = 1;
    while (i <= list.n) {
        const end = @min(list.n, i +| size -| 1);
        var grp = try new_out_cap(ev, @intCast(end - i + 1));
        while (i <= end) : (i += 1) {
            try eval.tick(ev, 0);
            try push(ev, &grp, "chunk", try fast_get(ev, list.t, has_mt, i));
        }
        try push(ev, &out, "chunk", value.table_value(grp.t));
    }
    return ret_out(ev, out);
}

/// zip(list1, list2): pairs items `{{x1, y1}, ...}` up to `min(#list1, #list2)`.
fn lib_zip(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const left = (try list_arg(ev, args, 0, .zip)) orelse return ret_out(ev, try new_out(ev));
    const right = (try list_arg(ev, args, 1, .zip)) orelse return ret_out(ev, try new_out(ev));
    const n = @min(left.n, right.n);
    var out = try new_out_cap(ev, @intCast(n));
    const l_mt = meta.table_mt(ev, left.t) != .none;
    const r_mt = meta.table_mt(ev, right.t) != .none;
    var i: i64 = 1;
    while (i <= n) : (i += 1) {
        try eval.tick(ev, 0);
        const pair = try value.new_table(&ev.o, ev.arena, 2, .array);
        try value.raw_set(&ev.o, ev.arena, pair, value.int_value(1), try fast_get(ev, left.t, l_mt, i));
        try value.raw_set(&ev.o, ev.arena, pair, value.int_value(2), try fast_get(ev, right.t, r_mt, i));
        try push(ev, &out, "zip", value.table_value(pair));
    }
    return ret_out(ev, out);
}

/// pipe(val, fn, ...): functional pipeline composition `x:pipe(f, a, b)` == `f(x, a, b)`.
fn lib_pipe(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const val = arg(args, 0);
    const func = arg(args, 1);
    if (func.kind != .function and meta.metamethod(ev, func, .call).kind == .nil) {
        return usage_error(ev, args, 1, .pipe, "a function");
    }
    const extra = if (args.len > 2) args[2..] else &.{};
    const call_args = try ev.arena.alloc(Value, 1 + extra.len);
    call_args[0] = val;
    for (extra, 0..) |a, idx| call_args[1 + idx] = a;
    return eval.call_value(ev, func, call_args);
}

const JoinMode = enum { inner, left, semi, anti };

fn join_key_bytes(ev: *Eval, raw: Value, buf: *[value.NUMBER_TEXT_MAX]u8) ?[]const u8 {
    return switch (raw.kind) {
        .nil => null,
        .string => value.as_str(&ev.o, raw),
        .int => value.int_text(buf, raw.u.i),
        .float => value.fmt_float(buf, raw.u.f),
        .bool => if (raw.u.b) "true" else "false",
        else => null,
    };
}

const JoinOpts = struct {
    prefix: []const u8 = "",
    select_cols: ?[]const []const u8 = null,
    /// null: a left join keeps the right key, which tells a row with no match (nil).
    drop_rk: ?bool = null,
    drop_rkeys: []const []const u8 = &.{},
    /// The name of `test_block` of the right rows, with the prefix.
    tests_name: []const u8 = TestScope.COLUMN,
};

fn is_in_list(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn merge_row_tables(ev: *Eval, left_item: Value, right_item: Value, opts: JoinOpts) Error!Value {
    const out = try value.new_table(&ev.o, ev.arena, 0, .object);
    if (left_item.kind == .table) {
        var k = NIL;
        for (0..KEYS_MAX + 1) |_| {
            const e = value.table_next(&ev.o, left_item.u.t, k) orelse break;
            if (e.k.kind == .nil) break;
            try value.raw_set(&ev.o, ev.arena, out, e.k, e.v);
            k = e.k;
        }
    }
    if (right_item.kind == .table) {
        var k = NIL;
        for (0..KEYS_MAX + 1) |_| {
            const e = value.table_next(&ev.o, right_item.u.t, k) orelse break;
            if (e.k.kind == .nil) break;
            k = e.k;
            if (e.k.kind == .string) {
                const kname = value.as_str(&ev.o, e.k);
                if (opts.select_cols) |sc| {
                    if (!is_in_list(sc, kname)) continue;
                } else if (is_in_list(opts.drop_rkeys, kname)) {
                    continue;
                }
                const out_k = if (opts.prefix.len > 0)
                    try value.str_copy(&ev.o, ev.arena, try std.fmt.allocPrint(ev.arena, "{s}{s}", .{ opts.prefix, kname }))
                else
                    e.k;
                if (value.raw_get(&ev.o, out, out_k).kind == .nil) {
                    try value.raw_set(&ev.o, ev.arena, out, out_k, e.v);
                }
            } else if (opts.select_cols == null and value.raw_get(&ev.o, out, e.k).kind == .nil) {
                try value.raw_set(&ev.o, ev.arena, out, e.k, e.v);
            }
        }
    }
    const takes_tests = if (opts.select_cols) |sc|
        is_in_list(sc, TestScope.COLUMN)
    else
        !is_in_list(opts.drop_rkeys, TestScope.COLUMN);
    try lazy_collection.keep_joined_columns(
        ev,
        out,
        if (left_item.kind == .table) left_item.u.t else null,
        if (right_item.kind == .table) right_item.u.t else null,
        if (takes_tests) opts.tests_name else null,
        opts.select_cols != null,
    );
    return value.table_value(out);
}

fn parse_join_opts_tbl(ev: *Eval, t: TableId, opts: *JoinOpts) Error!void {
    var k = NIL;
    for (0..32) |_| {
        const e = value.table_next(&ev.o, t, k) orelse break;
        if (e.k.kind == .nil) break;
        k = e.k;
        if (e.k.kind != .string) continue;
        const name = value.as_str(&ev.o, e.k);
        if (std.mem.eql(u8, name, "prefix") and e.v.kind == .string) {
            opts.prefix = value.as_str(&ev.o, e.v);
        } else if (std.mem.eql(u8, name, "drop_rk") and e.v.kind == .bool) {
            opts.drop_rk = e.v.u.b;
        } else if (std.mem.eql(u8, name, "select") and e.v.kind == .table) {
            const sn = try table_meta.tlen(ev, e.v.u.t);
            if (sn > 0 and sn <= 64) {
                var cols = try ev.arena.alloc([]const u8, @intCast(sn));
                var si: i64 = 1;
                while (si <= sn) : (si += 1) {
                    const sv = try table_meta.tget(ev, e.v.u.t, si);
                    if (sv.kind != .string) return eval.throw_at_caller(ev, "join: select={...} expects string column names");
                    cols[@intCast(si - 1)] = value.as_str(&ev.o, sv);
                }
                opts.select_cols = cols;
            }
        } else if (!std.mem.eql(u8, name, "on")) {
            const msg = try ev.arena.print("join: unknown option \"{s}\" (valid: on, prefix, select, drop_rk)", .{name});
            return eval.throw_at_caller(ev, msg);
        }
    }
}

fn build_composite_join_key(
    ev: *Eval,
    sels: []const Selector,
    item: Value,
    idx: i64,
    out_buf: *std.Io.Writer.Allocating,
    num_buf: *[value.NUMBER_TEXT_MAX]u8,
) Error!?[]const u8 {
    if (sels.len == 1) {
        const raw = try select(ev, sels[0], item, idx);
        return join_key_bytes(ev, raw, num_buf);
    }
    out_buf.clearRetainingCapacity();
    for (sels, 0..) |sel, si| {
        if (si > 0) try out_buf.writer.writeByte(0x1f);
        const raw = try select(ev, sel, item, idx);
        const piece = join_key_bytes(ev, raw, num_buf) orelse return null;
        try out_buf.writer.writeAll(piece);
    }
    return out_buf.written();
}

fn exec_hash_join(ev: *Eval, args: []const Value, helper: Helper, mode: JoinMode) Error![]const Value {
    try eval.check_stop(ev, 0);
    const left = (try list_arg(ev, args, 0, helper)) orelse return ret_out(ev, try new_out(ev));
    const is_set_mode = mode == .semi or mode == .anti;

    var l_sels: std.ArrayList(Selector) = .empty;
    var r_sels: std.ArrayList(Selector) = .empty;
    var drop_rkeys: std.ArrayList([]const u8) = .empty;
    var opts: JoinOpts = .{};
    var has_right_key = false;

    const a2 = arg(args, 2);
    const a3 = arg(args, 3);
    const a4 = arg(args, 4);

    if (a2.kind == .table) {
        const on_v = value.raw_get_str(&ev.o, a2.u.t, "on");
        if (on_v.kind != .nil) {
            // Drizzle/Kysely named options form: join(rhs, {on=..., prefix?, select?, drop_rk?})
            try parse_join_opts_tbl(ev, a2.u.t, &opts);
            if (on_v.kind == .string) {
                const s = try selector_arg(ev, &.{ arg(args, 0), on_v }, 1, helper, false);
                try l_sels.append(ev.arena, s);
                try r_sels.append(ev.arena, s);
            } else if (on_v.kind == .table) {
                const on_len = try table_meta.tlen(ev, on_v.u.t);
                if (on_len > 0) {
                    var i: i64 = 1;
                    while (i <= on_len) : (i += 1) {
                        const kv = try table_meta.tget(ev, on_v.u.t, i);
                        const s = try selector_arg(ev, &.{ arg(args, 0), kv }, 1, helper, false);
                        try l_sels.append(ev.arena, s);
                        try r_sels.append(ev.arena, s);
                    }
                } else {
                    var mk = NIL;
                    for (0..17) |_| {
                        const me = value.table_next(&ev.o, on_v.u.t, mk) orelse break;
                        if (me.k.kind == .nil) break;
                        mk = me.k;
                        const ls = try selector_arg(ev, &.{ arg(args, 0), me.k }, 1, helper, false);
                        const rs = try selector_arg(ev, &.{ arg(args, 1), me.v }, 1, helper, false);
                        try l_sels.append(ev.arena, ls);
                        try r_sels.append(ev.arena, rs);
                        has_right_key = true;
                        if (me.k.kind == .string and me.v.kind == .string and
                            !std.mem.eql(u8, value.as_str(&ev.o, me.k), value.as_str(&ev.o, me.v)))
                        {
                            try drop_rkeys.append(ev.arena, value.as_str(&ev.o, me.v));
                        }
                    }
                }
            } else {
                return usage_error(ev, args, 2, helper, "{on=\"col\"|{\"a\",\"b\"}|{lk=\"rk\"}}");
            }
        } else {
            const tlen = try table_meta.tlen(ev, a2.u.t);
            if (tlen > 0) {
                // Array of left keys: {"a","b"}
                var i: i64 = 1;
                while (i <= tlen) : (i += 1) {
                    const kv = try table_meta.tget(ev, a2.u.t, i);
                    try l_sels.append(ev.arena, try selector_arg(ev, &.{ arg(args, 0), kv }, 1, helper, false));
                }
                if (a3.kind == .table and (try table_meta.tlen(ev, a3.u.t)) > 0) {
                    const rlen = try table_meta.tlen(ev, a3.u.t);
                    if (rlen != tlen) return eval.throw_at_caller(ev, "join: left and right key lists must have equal length");
                    var j: i64 = 1;
                    while (j <= rlen) : (j += 1) {
                        const rkv = try table_meta.tget(ev, a3.u.t, j);
                        const lkv = try table_meta.tget(ev, a2.u.t, j);
                        try r_sels.append(ev.arena, try selector_arg(ev, &.{ arg(args, 1), rkv }, 1, helper, false));
                        if (lkv.kind == .string and rkv.kind == .string and
                            !std.mem.eql(u8, value.as_str(&ev.o, lkv), value.as_str(&ev.o, rkv)))
                        {
                            try drop_rkeys.append(ev.arena, value.as_str(&ev.o, rkv));
                        }
                    }
                    has_right_key = true;
                    if (a4.kind == .table) try parse_join_opts_tbl(ev, a4.u.t, &opts);
                } else {
                    try r_sels.appendSlice(ev.arena, l_sels.items);
                    if (a3.kind == .table) try parse_join_opts_tbl(ev, a3.u.t, &opts);
                }
            } else {
                // Map form: {left_col="right_col"}
                var mk = NIL;
                for (0..17) |_| {
                    const me = value.table_next(&ev.o, a2.u.t, mk) orelse break;
                    if (me.k.kind == .nil) break;
                    mk = me.k;
                    try l_sels.append(ev.arena, try selector_arg(ev, &.{ arg(args, 0), me.k }, 1, helper, false));
                    try r_sels.append(ev.arena, try selector_arg(ev, &.{ arg(args, 1), me.v }, 1, helper, false));
                    has_right_key = true;
                    if (me.k.kind == .string and me.v.kind == .string and
                        !std.mem.eql(u8, value.as_str(&ev.o, me.k), value.as_str(&ev.o, me.v)))
                    {
                        try drop_rkeys.append(ev.arena, value.as_str(&ev.o, me.v));
                    }
                }
                if (a3.kind == .table) try parse_join_opts_tbl(ev, a3.u.t, &opts) else if (a4.kind == .table) try parse_join_opts_tbl(ev, a4.u.t, &opts);
            }
        }
    } else {
        const has_left_key = a2.kind != .nil;
        if (has_left_key or !is_set_mode) {
            const ls = try selector_arg(ev, args, 2, helper, false);
            try l_sels.append(ev.arena, ls);
            if (a3.kind == .table) {
                try r_sels.append(ev.arena, ls);
                try parse_join_opts_tbl(ev, a3.u.t, &opts);
            } else if (a3.kind != .nil) {
                has_right_key = true;
                try r_sels.append(ev.arena, try selector_arg(ev, args, 3, helper, false));
                if (a2.kind == .string and a3.kind == .string and
                    !std.mem.eql(u8, value.as_str(&ev.o, a2), value.as_str(&ev.o, a3)))
                {
                    try drop_rkeys.append(ev.arena, value.as_str(&ev.o, a3));
                }
                if (a4.kind == .table) try parse_join_opts_tbl(ev, a4.u.t, &opts);
            } else {
                try r_sels.append(ev.arena, ls);
            }
        }
    }
    if (opts.drop_rk orelse (mode != .left)) opts.drop_rkeys = drop_rkeys.items;
    if (opts.prefix.len > 0)
        opts.tests_name = try ev.arena.print("{s}{s}", .{ opts.prefix, TestScope.COLUMN });

    var right_opt: ?List = null;
    if (is_set_mode and r_sels.items.len == 1 and arg(args, 1).kind == .table and eval.is_lazy_table(ev, arg(args, 1).u.t)) {
        if (ev.on_lazy_distinct_keys) |dk_fn| {
            const rk_str_opt: ?[]const u8 = switch (r_sels.items[0]) {
                .key => |k| value.as_str(&ev.o, k.whole),
                else => null,
            };
            if (rk_str_opt) |rk_str| {
                if (try dk_fn(ev, arg(args, 1).u.t, rk_str)) |dt| {
                    right_opt = .{ .t = dt, .n = value.raw_len(&ev.o, dt) };
                }
            }
        }
    }
    if (right_opt == null) {
        right_opt = try list_arg(ev, args, 1, helper);
    }

    var out = try new_out(ev);
    if (left.n == 0) return ret_out(ev, out);
    const l_mt = meta.table_mt(ev, left.t) != .none;

    if (right_opt == null or right_opt.?.n == 0) {
        if (mode == .left or mode == .anti) {
            var i: i64 = 1;
            while (i <= left.n) : (i += 1) {
                try eval.tick(ev, 0);
                try push(ev, &out, @tagName(helper), try fast_get(ev, left.t, l_mt, i));
            }
        }
        return ret_out(ev, out);
    }

    const right = right_opt.?;
    const r_mt = meta.table_mt(ev, right.t) != .none;
    var index: std.hash_map.String(std.ArrayList(Value)) = .empty;
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var comp_buf: std.Io.Writer.Allocating = .init(ev.arena);

    var ri: i64 = 1;
    while (ri <= right.n) : (ri += 1) {
        try eval.tick(ev, 0);
        const r_item = try fast_get(ev, right.t, r_mt, ri);
        const k_slice = if (r_sels.items.len == 0 or (is_set_mode and r_item.kind != .table and !has_right_key))
            join_key_bytes(ev, r_item, &buf)
        else
            try build_composite_join_key(ev, r_sels.items, r_item, ri, &comp_buf, &buf);
        const ks = k_slice orelse continue;
        const owned_k = try ev.arena.dupe(u8, ks);
        const gop = try index.getOrPut(ev.arena, owned_k);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        if (mode == .inner or mode == .left) {
            try gop.value_ptr.append(ev.arena, r_item);
        }
    }

    var li: i64 = 1;
    while (li <= left.n) : (li += 1) {
        try eval.tick(ev, 0);
        const l_item = try fast_get(ev, left.t, l_mt, li);
        const k_slice = if (l_sels.items.len == 0 or (is_set_mode and l_item.kind != .table))
            join_key_bytes(ev, l_item, &buf)
        else
            try build_composite_join_key(ev, l_sels.items, l_item, li, &comp_buf, &buf);
        const matched = if (k_slice) |ks| index.get(ks) else null;
        switch (mode) {
            .semi => if (matched != null) try push(ev, &out, @tagName(helper), l_item),
            .anti => if (matched == null) try push(ev, &out, @tagName(helper), l_item),
            .inner => if (matched) |matches| {
                for (matches.items) |r_item| {
                    try push(ev, &out, @tagName(helper), try merge_row_tables(ev, l_item, r_item, opts));
                }
            },
            .left => if (matched) |matches| {
                for (matches.items) |r_item| {
                    try push(ev, &out, @tagName(helper), try merge_row_tables(ev, l_item, r_item, opts));
                }
            } else {
                try push(ev, &out, @tagName(helper), l_item);
            },
        }
    }
    carry_more(ev, out, arg(args, 0));
    carry_more(ev, out, arg(args, 1));
    return ret_out(ev, out);
}

fn lib_join_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .join_by, .inner);
}

fn lib_inner_join(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .inner_join, .inner);
}

fn lib_left_join(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .left_join, .left);
}

fn lib_semi_join(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .semi_join, .semi);
}

fn lib_intersect(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .intersect, .semi);
}

fn lib_anti_join(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .anti_join, .anti);
}

fn lib_except(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return exec_hash_join(ev, args, .except, .anti);
}

fn lib_distinct(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_uniq(ev, args, f);
}

fn lib_order_by(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_sort_by(ev, args, f);
}

fn lib_limit(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_take(ev, args, f);
}

fn lib_offset(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_drop(ev, args, f);
}

fn lib_union_all(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    return lib_concat(ev, args, f);
}

const WinOrderSpec = struct { sel: Selector, desc: bool };

fn parse_win_order(ev: *Eval, v: Value, helper: Helper) Error![]WinOrderSpec {
    var specs: std.ArrayList(WinOrderSpec) = .empty;
    if (v.kind == .nil) return specs.items;
    if (v.kind == .string) {
        const raw = value.as_str(&ev.o, v);
        var desc = false;
        var col = raw;
        if (raw.len > 1 and raw[0] == '-') {
            desc = true;
            col = raw[1..];
        } else if (raw.len > 1 and raw[0] == '+') {
            col = raw[1..];
        }
        const cv = try value.str_copy(&ev.o, ev.arena, col);
        try specs.append(ev.arena, .{ .sel = try selector_arg(ev, &.{ NIL, cv }, 1, helper, false), .desc = desc });
        return specs.items;
    }
    if (v.kind == .function) {
        try specs.append(ev.arena, .{ .sel = .{ .func = v }, .desc = false });
        return specs.items;
    }
    if (v.kind == .table) {
        const n = try table_meta.tlen(ev, v.u.t);
        if (n <= 0 or n > 16) return eval.throw_at_caller(ev, "window: order table expects 1..16 keys");
        var i: i64 = 1;
        while (i <= n) : (i += 1) {
            const ov = try table_meta.tget(ev, v.u.t, i);
            const sub = try parse_win_order(ev, ov, helper);
            try specs.appendSlice(ev.arena, sub);
        }
        return specs.items;
    }
    return eval.throw_at_caller(ev, "window: order expects \"-col\", {\"-a\",\"b\"}, or fn");
}

fn exec_window(
    ev: *Eval,
    list_opt: ?List,
    part_v: Value,
    order_v: Value,
    limit_n: ?i64,
    rn_col: ?[]const u8,
    rank_col: ?[]const u8,
    pct_src: ?[]const u8,
    pct_col: ?[]const u8,
    rsum_src: ?[]const u8,
    rsum_col: ?[]const u8,
    helper: Helper,
) Error![]const Value {
    var out = try new_out(ev);
    const l = list_opt orelse return ret_out(ev, out);
    if (l.n == 0) return ret_out(ev, out);
    const order_specs = try parse_win_order(ev, order_v, helper);
    var part_sels: std.ArrayList(Selector) = .empty;
    if (part_v.kind == .string or part_v.kind == .function) {
        try part_sels.append(ev.arena, try selector_arg(ev, &.{ NIL, part_v }, 1, helper, false));
    } else if (part_v.kind == .table) {
        const pn = try table_meta.tlen(ev, part_v.u.t);
        var pi: i64 = 1;
        while (pi <= pn and pi <= 16) : (pi += 1) {
            const pv = try table_meta.tget(ev, part_v.u.t, pi);
            try part_sels.append(ev.arena, try selector_arg(ev, &.{ NIL, pv }, 1, helper, false));
        }
    }
    const rsum_key: ?Key = if (rsum_src) |rs| try key_of(ev, helper, try value.str_copy(&ev.o, ev.arena, rs)) else null;

    const WinItem = struct {
        item: Value,
        keys: []const Entry,
    };
    const PartBucket = struct {
        items: std.ArrayList(WinItem) = .empty,
    };
    var buckets: std.ArrayList(PartBucket) = .empty;
    var index: std.hash_map.String(usize) = .empty;
    var comp_buf: std.Io.Writer.Allocating = .init(ev.arena);
    var num_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const has_mt = meta.table_mt(ev, l.t) != .none;

    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind == .nil) continue;
        const pkey: []const u8 = if (part_sels.items.len == 0)
            ""
        else blk: {
            comp_buf.clearRetainingCapacity();
            for (part_sels.items, 0..) |ps, psi| {
                if (psi > 0) try comp_buf.writer.writeByte(0x1f);
                const raw = try select(ev, ps, item, i);
                const piece = join_key_bytes(ev, raw, &num_buf) orelse "\x00nil";
                try comp_buf.writer.writeAll(piece);
            }
            break :blk comp_buf.written();
        };
        const b_idx = if (index.get(pkey)) |existing| existing else blk: {
            const ni = buckets.items.len;
            try buckets.append(ev.arena, .{});
            try index.put(ev.arena, try ev.arena.dupe(u8, pkey), ni);
            break :blk ni;
        };
        const kslice = try ev.arena.alloc(Entry, order_specs.len);
        for (order_specs, 0..) |sp, si| {
            const kv = try select(ev, sp.sel, item, i);
            kslice[si] = .{ .key = kv, .item = NIL, .class = key_class(kv) };
        }
        try buckets.items[b_idx].items.append(ev.arena, .{ .item = item, .keys = kslice });
    }

    const WinSort = struct {
        o: *const value.Objects,
        specs: []const WinOrderSpec,
        fn less(ctx: @This(), a: WinItem, b: WinItem) bool {
            for (ctx.specs, 0..) |sp, si| {
                const ord: Order = .{ .o = ctx.o, .desc = sp.desc };
                if (entry_less(ord, a.keys[si], b.keys[si])) return true;
                if (entry_less(ord, b.keys[si], a.keys[si])) return false;
            }
            return false;
        }
        fn eq(ctx: @This(), a: WinItem, b: WinItem) bool {
            for (ctx.specs, 0..) |sp, si| {
                const ord: Order = .{ .o = ctx.o, .desc = sp.desc };
                if (entry_less(ord, a.keys[si], b.keys[si]) or entry_less(ord, b.keys[si], a.keys[si])) return false;
            }
            return true;
        }
    };
    const wsort: WinSort = .{ .o = &ev.o, .specs = order_specs };
    var eff_pct_src = pct_src;
    var eff_pct_col = pct_col;
    if (eff_pct_src == null and eff_pct_col != null) {
        for (buckets.items) |b| {
            if (b.items.items.len > 0 and b.items.items[0].item.kind == .table) {
                const probe = value.raw_get_str(&ev.o, b.items.items[0].item.u.t, eff_pct_col.?);
                if (probe.kind != .nil) {
                    eff_pct_src = eff_pct_col;
                    eff_pct_col = try std.fmt.allocPrint(ev.arena, "pct_{s}", .{eff_pct_src.?});
                }
                break;
            }
        }
    }
    const pct_key: ?Key = if (eff_pct_src) |ps|
        try key_of(ev, helper, try value.str_copy(&ev.o, ev.arena, ps))
    else
        null;
    const need_copy = rn_col != null or rank_col != null or eff_pct_col != null or rsum_col != null;

    for (buckets.items) |*b| {
        if (order_specs.len > 0) {
            std.mem.sort(WinItem, b.items.items, wsort, WinSort.less);
        }
        var part_total: f64 = 0;
        if (eff_pct_col != null and (pct_key != null or order_specs.len > 0)) {
            for (b.items.items) |wi| {
                const pv = if (pct_key) |pk| try field(ev, wi.item, pk) else wi.keys[0].key;
                if (agg_num(pv)) |nv| part_total += nv;
            }
        }
        var running: f64 = 0;
        var cur_rank: i64 = 1;
        const max_rows: usize = if (limit_n) |ln| @min(b.items.items.len, if (ln > 0) @as(usize, @intCast(ln)) else 0) else b.items.items.len;
        for (b.items.items[0..max_rows], 0..) |wi, idx| {
            try eval.tick(ev, 0);
            if (idx > 0 and order_specs.len > 0 and !wsort.eq(b.items.items[idx - 1], wi)) {
                cur_rank = @intCast(idx + 1);
            }
            if (!need_copy or wi.item.kind != .table) {
                try push(ev, &out, @tagName(helper), wi.item);
                continue;
            }
            const copy = try value.new_table(&ev.o, ev.arena, 0, .object);
            keep_metatable(ev, copy, wi.item.u.t);
            var ck = NIL;
            for (0..KEYS_MAX + 1) |_| {
                const e = value.table_next(&ev.o, wi.item.u.t, ck) orelse break;
                if (e.k.kind == .nil) break;
                ck = e.k;
                try value.raw_set(&ev.o, ev.arena, copy, e.k, e.v);
            }
            if (rn_col) |c| try value.raw_set_str(&ev.o, ev.arena, copy, c, value.int_value(@intCast(idx + 1)));
            if (rank_col) |c| try value.raw_set_str(&ev.o, ev.arena, copy, c, value.int_value(cur_rank));
            if (eff_pct_col) |c| {
                const has_pct_src = pct_key != null or order_specs.len > 0;
                const pct_v: f64 = if (part_total > 0 and has_pct_src) blk: {
                    const pv = if (pct_key) |pk| try field(ev, wi.item, pk) else wi.keys[0].key;
                    const num = agg_num(pv) orelse 0;
                    break :blk @round(num * 1000.0 / part_total) / 10.0;
                } else 0;
                try value.raw_set_str(&ev.o, ev.arena, copy, c, value.float_value(pct_v));
            }
            if (rsum_col) |c| {
                if (rsum_key) |rk| {
                    if (agg_num(try field(ev, wi.item, rk))) |nv| running += nv;
                }
                try value.raw_set_str(&ev.o, ev.arena, copy, c, value.float_value(running));
            }
            try push(ev, &out, @tagName(helper), value.table_value(copy));
        }
    }
    return ret_out(ev, out);
}

fn lib_top_per(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .top_per);
    const part_v = arg(args, 1);
    const order_v = arg(args, 2);
    const n_v = arg(args, 3);
    if (part_v.kind == .nil) return usage_error(ev, args, 1, .top_per, "group column(s)");
    if (order_v.kind == .nil) return usage_error(ev, args, 2, .top_per, "order spec (e.g. \"-lines\")");
    if (n_v.kind != .int) return usage_error(ev, args, 3, .top_per, "an integer limit N");
    return exec_window(
        ev,
        list,
        part_v,
        order_v,
        n_v.u.i,
        null,
        null,
        null,
        null,
        null,
        null,
        .top_per,
    );
}

fn lib_window(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .window);
    const spec_v = arg(args, 1);
    if (spec_v.kind != .table) return usage_error(ev, args, 1, .window, "{partition?, order?, limit?, row_number?, rank?, pct?, running_sum?}");
    const part_v = value.raw_get_str(&ev.o, spec_v.u.t, "partition");
    const order_v = value.raw_get_str(&ev.o, spec_v.u.t, "order");
    const lim_v = value.raw_get_str(&ev.o, spec_v.u.t, "limit");
    const lim_n: ?i64 = if (lim_v.kind == .int) lim_v.u.i else null;
    const rn_v = value.raw_get_str(&ev.o, spec_v.u.t, "row_number");
    const rank_v = value.raw_get_str(&ev.o, spec_v.u.t, "rank");
    const pct_v = value.raw_get_str(&ev.o, spec_v.u.t, "pct");
    const rs_v = value.raw_get_str(&ev.o, spec_v.u.t, "running_sum");
    const rn_col: ?[]const u8 = if (rn_v.kind == .string)
        value.as_str(&ev.o, rn_v)
    else if (rn_v.kind == .bool and rn_v.u.b)
        "row_number"
    else
        null;
    const rank_col: ?[]const u8 = if (rank_v.kind == .string)
        value.as_str(&ev.o, rank_v)
    else if (rank_v.kind == .bool and rank_v.u.b)
        "rank"
    else
        null;
    var pct_src: ?[]const u8 = null;
    var pct_col: ?[]const u8 = null;
    if (pct_v.kind == .string) {
        pct_col = value.as_str(&ev.o, pct_v);
    } else if (pct_v.kind == .bool and pct_v.u.b) {
        pct_col = "pct";
    } else if (pct_v.kind == .table) {
        const cv = value.raw_get_str(&ev.o, pct_v.u.t, "col");
        const av = value.raw_get_str(&ev.o, pct_v.u.t, "as");
        if (cv.kind == .string) {
            pct_src = value.as_str(&ev.o, cv);
            pct_col = if (av.kind == .string)
                value.as_str(&ev.o, av)
            else
                try std.fmt.allocPrint(ev.arena, "pct_{s}", .{pct_src.?});
        }
    }
    var rsum_src: ?[]const u8 = null;
    var rsum_col: ?[]const u8 = null;
    if (rs_v.kind == .string) {
        rsum_src = value.as_str(&ev.o, rs_v);
        rsum_col = try std.fmt.allocPrint(ev.arena, "running_{s}", .{rsum_src.?});
    } else if (rs_v.kind == .table) {
        const cv = value.raw_get_str(&ev.o, rs_v.u.t, "col");
        const av = value.raw_get_str(&ev.o, rs_v.u.t, "as");
        if (cv.kind == .string) {
            rsum_src = value.as_str(&ev.o, cv);
            rsum_col = if (av.kind == .string) value.as_str(&ev.o, av) else rsum_src;
        }
    }
    return exec_window(
        ev,
        list,
        part_v,
        order_v,
        lim_n,
        rn_col,
        rank_col,
        pct_src,
        pct_col,
        rsum_src,
        rsum_col,
        .window,
    );
}

fn lib_extract(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const list = try list_arg(ev, args, 0, .extract);
    const col_v = arg(args, 1);
    const pat_v = arg(args, 2);
    const opts_v = arg(args, 3);
    if (col_v.kind != .string) return usage_error(ev, args, 1, .extract, "column name string");
    if (pat_v.kind != .string) return usage_error(ev, args, 2, .extract, "regex pattern string");
    var keep = false;
    if (opts_v.kind == .table) {
        const kv = value.raw_get_str(&ev.o, opts_v.u.t, "keep");
        if (kv.kind == .bool) keep = kv.u.b;
    }
    const key = try key_of(ev, .extract, col_v);
    const pat = value.as_str(&ev.o, pat_v);
    var matcher = regex.Matcher.compile(ev.arena, pat, .{ .hash_comments = false }) catch |err| {
        return regex_compile_error(ev, pat, err);
    };
    defer matcher.deinit();
    var cache = regex.Cache.init(ev.arena);
    defer cache.deinit();
    const names = matcher.group_names();

    var out = try new_out(ev);
    const l = list orelse return ret_out(ev, out);
    if (l.n == 0) return ret_out(ev, out);
    const has_mt = meta.table_mt(ev, l.t) != .none;
    var cap_buf: std.ArrayList(i64) = .empty;
    var i: i64 = 1;
    while (i <= l.n) : (i += 1) {
        try eval.tick(ev, 0);
        const item = try fast_get(ev, l.t, has_mt, i);
        if (item.kind != .table) continue;
        const fv = try field(ev, item, key);
        if (fv.kind != .string) {
            if (keep) try push(ev, &out, "extract", item);
            continue;
        }
        const subj = value.as_str(&ev.o, fv);
        cap_buf.clearRetainingCapacity();
        const groups = regex.exec_cached_options(
            ev.arena,
            subj,
            pat,
            "",
            0,
            1,
            &cap_buf,
            false,
            128,
            -1,
            &cache,
            .{ .hash_comments = false, .dotall = false },
        ) catch |err| return regex_compile_error(ev, pat, err);
        const matched = cap_buf.items.len >= 2 and cap_buf.items[0] >= 0;
        try string_pattern.regex_used(ev, pat, matched);
        if (!matched) {
            if (keep) try push(ev, &out, "extract", item);
            continue;
        }
        const copy = try value.new_table(&ev.o, ev.arena, 0, .object);
        keep_metatable(ev, copy, item.u.t);
        var ck = NIL;
        for (0..KEYS_MAX + 1) |_| {
            const e = value.table_next(&ev.o, item.u.t, ck) orelse break;
            if (e.k.kind == .nil) break;
            ck = e.k;
            try value.raw_set(&ev.o, ev.arena, copy, e.k, e.v);
        }
        var wrote_named = false;
        for (1..groups) |gi| {
            const gname_opt = if (gi < names.len) names[gi] else null;
            const gname = gname_opt orelse continue;
            const s_off = cap_buf.items[gi * 2];
            const e_off = cap_buf.items[gi * 2 + 1];
            if (s_off >= 0 and e_off >= s_off and @as(usize, @intCast(e_off)) <= subj.len) {
                try value.raw_set_str(
                    &ev.o,
                    ev.arena,
                    copy,
                    gname,
                    try value.str_copy(&ev.o, ev.arena, subj[@intCast(s_off)..@intCast(e_off)]),
                );
                wrote_named = true;
            }
        }
        if (!wrote_named) {
            const gi: usize = if (groups > 1 and cap_buf.items[2] >= 0) 1 else 0;
            const s_off = cap_buf.items[gi * 2];
            const e_off = cap_buf.items[gi * 2 + 1];
            if (s_off >= 0 and e_off >= s_off and @as(usize, @intCast(e_off)) <= subj.len) {
                try value.raw_set_str(
                    &ev.o,
                    ev.arena,
                    copy,
                    "match",
                    try value.str_copy(&ev.o, ev.arena, subj[@intCast(s_off)..@intCast(e_off)]),
                );
            }
        }
        try lazy_collection.keep_test_column(ev, copy, item.u.t);
        try push(ev, &out, "extract", value.table_value(copy));
    }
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
    ev.on_table_method = table_method;
    ev.on_nil_method = nil_method;
    ev.on_value_method = value_method;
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

test "data helpers: distinct with no key compares the content of the rows" {
    try expect_output(
        \\local rows = {{a = 1, b = {2}}, {b = {2}, a = 1}, {a = 1, b = {3}}, '{"a":1}', {a = 1}}
        \\print(#distinct(rows), #uniq(rows))
        \\print(#distinct({{f = print}, {f = print}}))
    ,
        \\4 4
        \\2
        \\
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
        \\print(table.concat(map(groups.b, "n"), ","), #groups.a, groups["7"][1].n,
        \\  groups[7][1].n, groups[8])
        \\local by_fn = group_by(rows, function(r) return r.n > 2 end)
        \\print(#by_fn["true"], #by_fn["false"], #rows)
        \\print(group_by({{code = 200}, {code = 1.5}, {code = 200}}, "code"))
    ,
        \\3,a,1.5,true
        \\1,2,5
        \\1,2
        \\7,a,b
        \\1,3 1 5 5 nil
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

test "data helpers: re.find_all and re.gsub with lookaround patterns" {
    try expect_output(
        \\local src = [[
        \\  vim.keymap.set("n", "x", fn)
        \\  vim.cmd "write"
        \\  vim.api.nvim_create_autocmd({ "BufEnter" })
        \\  local opt = vim.opt.number
        \\]]
        \\local pat = [=[vim\.[a-zA-Z0-9_]+(?:\.[a-zA-Z0-9_]+)*(?=\s*[\(\{"'])]=]
        \\local calls = re.find_all(src, pat)
        \\print(join(calls, ","))
        \\print(join(re.find_all("abcd", "(?=(\\w\\w))"), ","))
        \\local out, n = re.gsub("a_foo b_bar foo", "(?<=_)\\w+", "X")
        \\print(out, n)
    ,
        \\vim.keymap.set,vim.cmd,vim.api.nvim_create_autocmd
        \\ab,bc,cd
        \\a_X b_X foo 2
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

test "data helpers: filter aliases (one_of, any_of, not_in, gte, lte, starts_with, ends_with) and unknown op error" {
    try expect_output(
        \\local rows = {
        \\  {name = "alpha", n = 10},
        \\  {name = "beta", n = 20},
        \\  {name = "gamma", n = 30},
        \\}
        \\print(join(map(filter(rows, {name = {one_of = {"alpha", "gamma"}}}), "name"), ","))
        \\print(join(map(filter(rows, {name = {any_of = {"beta"}}}), "name"), ","))
        \\print(join(map(filter(rows, {name = {not_in = {"beta"}}}), "name"), ","))
        \\print(join(map(filter(rows, {n = {gte = 20, lte = 30}}), "name"), ","))
        \\print(join(map(filter(rows, {name = {starts_with = "al"}}), "name"), ","))
        \\print(join(map(filter(rows, {name = {ends_with = "ma"}}), "name"), ","))
        \\local ok, err = pcall(filter, rows, {name = {bogus_op = "x"}})
        \\print(ok, err:find("unknown operator", 1, true) ~= nil)
    ,
        \\alpha,gamma
        \\beta
        \\alpha,gamma
        \\beta,gamma
        \\alpha
        \\gamma
        \\false true
        \\
    );
}
test "data helpers: partition splits try results and predicate matches" {
    try expect_output(
        \\local items = {
        \\  {ok = true, path = "a.zig"},
        \\  {ok = false, error = "missing"},
        \\  {path = "b.zig"},
        \\  {ok = false, error = "denied"},
        \\}
        \\local p = items:partition()
        \\print(#p.ok .. "," .. #p.err .. "," .. p.ok[1].path .. "," .. p.ok[2].path .. "," .. p.err[1].error)
        \\local by_n = ({{n = 1}, {n = 10}, {n = 2}, {n = 20}}):partition({n = {gte = 10}})
        \\print(#by_n.ok .. "," .. #by_n.err .. "," .. by_n.ok[1].n .. "," .. by_n.err[2].n)
        \\local empty = partition(nil)
        \\print(#empty.ok .. "," .. #empty.err)
    ,
        \\2,2,a.zig,b.zig,missing
        \\2,2,10,2
        \\0,0
        \\
    );
}
test "data helpers: or_else recovers nil and ok=false with value or lazy fn" {
    try expect_output(
        \\local ok_tbl = {ok = true, data = "live"}
        \\local err_tbl = {ok = false, error = "enoent"}
        \\local plain = {name = "keep"}
        \\local calls = 0
        \\local r1 = ok_tbl:or_else(function() calls = calls + 1; return {data = "fb"} end)
        \\local r2 = err_tbl:or_else({data = "default"})
        \\local r3 = err_tbl:or_else(function(e) calls = calls + 1; return {why = e.error} end)
        \\local r4 = plain:or_else({name = "unused"})
        \\local r5 = or_else(nil, "empty")
        \\local r6 = or_else(nil, function(v) return v == nil and "lazy_nil" or "other" end)
        \\local r7 = or_else(false, "not_nil")
        \\print(r1.data .. "," .. r2.data .. "," .. r3.why .. "," .. r4.name .. "," .. calls)
        \\print(r5 .. "," .. r6 .. "," .. r7)
        \\local ok_err, msg = pcall(or_else, err_tbl)
        \\print(ok_err, msg:find("or_else(val, fallback_or_fn)", 1, true) ~= nil)
    ,
        \\live,default,enoent,keep,1
        \\empty,lazy_nil,false
        \\false true
        \\
    );
}
test "data helpers: string starts_with, ends_with, contains and filter lookaround" {
    try expect_output(
        \\local p = "server/src/foo_test.zig"
        \\print(
        \\  p:starts_with("server/"), p:starts_with("ui/"), p:ends_with("_test.zig"),
        \\  p:ends_with(".lua"), p:contains("/src/"), p:contains("nope")
        \\)
        \\local kept = ({"a_test.zig", "b.zig"}):filter({match = "^(?!.*_test\\.zig$)"})
        \\print(#kept, kept[1])
    ,
        \\true false true false true false
        \\1 b.zig
        \\
    );
}
test "data helpers: nil-safe method helpers, universal or_else, global guard, and taint" {
    try expect_output(
        \\local x = nil
        \\local t = { text = "hello", items = nil }
        \\print(x:or_else("fb"), ("ok"):or_else("fb"), (42):or_else(0), (false):or_else(true))
        \\print(#x:filter({k = 1}), #x:map("a"), #x:filter({k = 1}):map("a"):take(3))
        \\print(x:count(), x:sum("n"), x:first(), x:join(","), #x:split(","))
        \\print(
        \\  t.items:take(5):count(), t.txet:trim() == "",
        \\  t.txet:starts_with(""), t.txet:contains("")
        \\)
        \\print(t.txet:ends_with("x"), t.txet:find("a"), t.txet:match("a"))
        \\local g, n = t.txet:gsub("a", "b")
        \\print(g == "", n)
        \\local ok_glob, err_glob = pcall(function() return missing_global:filter({}) end)
        \\local ok_glob_oe, _ = pcall(function() return missing_global:or_else("fb") end)
        \\local ok_field, _ = pcall(function() return x.missing end)
        \\local ok_badm, _ = pcall(function() return x:not_a_helper() end)
        \\print(
        \\  ok_glob, err_glob:contains("global 'missing_global'"),
        \\  ok_glob_oe, ok_field, ok_badm
        \\)
    ,
        \\fb ok 42 false
        \\0 0 0
        \\0 0 nil  0
        \\0 true false false
        \\false nil nil
        \\true 0
        \\false true false false false
        \\
    );

    // Verify soft-nil diagnostics record near-field suggestion and taint blocks side effects.
    const gpa = testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var writer_host: host.WriterHost = .{
        .text = &out.writer,
        .console = &out.writer,
        .err = &out.writer,
    };
    const S = struct {
        fn check_write(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
            try eval.check_tainted_args(ev, args);
            return lib.ret1(ev, value.bool_value(true));
        }
        fn setup(ev: *Eval) Error!void {
            try register_for_test(ev);
            try lib.set_fn(ev, ev.globals, "write_mock", check_write);
        }
    };
    _ = try engine.run(
        gpa,
        writer_host.host(),
        \\local t = { text = "hi" }
        \\local s = t.txet:replace("a", "b")
        \\local ok, err = pcall(write_mock, s)
        \\print(ok, err:contains("tainted nil-method result"))
    ,
        .{ .setup = S.setup },
    );
    try testing.expectEqualStrings("false true\n", out.written());
}
test "data helpers: entries() and named captures in re.find_all" {
    try expect_output(
        \\local rows = {
        \\  {grp = "b", v = 2},
        \\  {grp = "a", v = 1},
        \\  {grp = "a", v = 3},
        \\}
        \\local out = rows:group_by("grp"):entries():map(function(e)
        \\  return e.key .. "=" .. #e.value
        \\end)
        \\print(out:join(","))
        \\print(#entries(nil))
        \\local ms = re.find_all("TODO(alice): fix\nFIXME: bar", [=[\b(?<tag>TODO|FIXME)(?:\((?<owner>[^)]+)\))?]=])
        \\print(ms:map(function(m) return m.tag .. ":" .. (m.owner or "-") end):join(","))
        \\local hex = re.find_all("a\x1bb", [=[(?i)\x1b[[:alpha:]]]=])
        \\print(#hex)
    ,
        "a=2,b=1\n0\nTODO:alice,FIXME:-\n1\n",
    );
}
test "data helpers: sort_by -col shorthand and flat_map scalar indexed filter" {
    try expect_output(
        \\local rows = {
        \\  {name = "a", total = 5},
        \\  {name = "b", total = 12},
        \\  {name = "c", total = 3},
        \\}
        \\print(rows:sort_by("-total"):map("name"):join(","))
        \\local text = "ok\nFAIL: one\npass\nerror: two"
        \\local hits = flat_map(text, function(l, i)
        \\  if re.find(l, "FAIL|error:") then return i .. ":" .. l end
        \\end)
        \\print(hits:join(" | "))
    ,
        "b,a,c\n2:FAIL: one | 4:error: two\n",
    );
}
test "data helpers: top, slice, contains, agg, and union" {
    try expect_output(
        \\local r = result({ first = 10, lines = {"a", "b", "c", "d", "e"} })
        \\print(r:slice(11, 13))
        \\print(r:slice(8, 11))
        \\print(r:slice(20, 25))
        \\local names = {"x", "y", "x", "z", "x", "y"}
        \\print(names:top(2):map(function(e) return e.key .. "=" .. e.count end):join(","))
        \\print(names:contains("y"), names:contains("w"))
        \\local rows = {
        \\  {tool = "read", err = false, ms = 10},
        \\  {tool = "read", err = true,  ms = 30},
        \\  {tool = "grep", err = false, ms = 50},
        \\}
        \\local g = rows:agg("tool", {calls = "count", errs = "count_if(err)", avg_ms = "avg(ms)", sum_err = "sum(err)"}):sort_by("-calls")
        \\print(g:map(function(x) return x.tool .. ":" .. x.calls .. "/" .. x.errs .. "/" .. x.sum_err end):join(","))
        \\local u = union(result({ rows = {1, 2} }), nil, { ok = false, error = "boom" }, {3, 4})
        \\print(u:join(","))
    ,
        "b\nc\nd\na\nb\n\nx=3,y=2\ntrue false\nread:2/1/1,grep:1/0/0\n1,2,3,4\n",
    );
}
test "data helpers: each, reduce, index_by value, sort_by -col with order, and agg shorthand" {
    try expect_output(
        \\local rows = {
        \\  {k = "a", v = 2, ok = true},
        \\  {k = "b", v = 10, ok = false},
        \\  {k = "a", v = 3, ok = true},
        \\  {k = "c", v = 1, ok = true},
        \\}
        \\local seen = {}
        \\local ret = rows:each(function(r) seen[#seen + 1] = r.k end)
        \\print(#ret, table.concat(seen, ","))
        \\local sum_a = rows:reduce(0, function(acc, r) return acc + (r.k == "a" and r.v or 0) end)
        \\print(sum_a)
        \\local m = rows:index_by("k", "v")
        \\print(m.a, m.b, m.c)
        \\local s1 = rows:agg("k", {tot = "sum(v)", n = "count"}, "-tot")
        \\print(s1:map(function(x) return x.k .. "=" .. x.tot end):join(","))
        \\local s2 = s1:sort_by("-tot", "desc")
        \\print(s2:map("k"):join(","))
        \\local s3 = s1:sort_by("-tot", "asc")
        \\print(s3:map("k"):join(","))
        \\local u = rows:agg({n = "count", ok_n = "count_if(ok)", tot = "sum(v)"}):first()
        \\print(u.n, u.ok_n, u.tot)
        \\local mrows = {
        \\  {canon = "vim.keymap.set", raw = "keymap", path = "a.lua"},
        \\  {canon = "vim.keymap.set", raw = "keymap", path = "b.lua"},
        \\  {canon = "vim.keymap.set", raw = "map", path = "a.lua"},
        \\}
        \\local mg = mrows:agg({"canon", "raw"}, {calls = "count", files = "count_distinct(path)"}, "-calls")
        \\print(mg:map(function(x) return x.canon .. "|" .. x.raw .. "=" .. x.calls .. "/" .. x.files end):join(","))
    ,
        "4 a,b,a,c\n5\n3 10 1\nb=10,a=5,c=1\nb,a,c\nc,a,b\n4 3 16\nvim.keymap.set|keymap=2/2,vim.keymap.set|map=1/1\n",
    );
}
test "data helpers: relational joins, quantifiers, extremes, structural ops, and FilterOp parity" {
    try expect_output(
        \\local defs = {
        \\  {name = "alpha", path = "a.zig", lines = 120},
        \\  {name = "beta", path = "b.zig", lines = 40},
        \\  {name = "gamma", path = "c.zig", lines = 300},
        \\}
        \\local calls = {
        \\  {leaf = "alpha", count = 5},
        \\  {leaf = "gamma", count = 2},
        \\}
        \\local dead = defs:anti_join(calls, "name", "leaf"):map("name"):join(",")
        \\local live = defs:semi_join(calls, "name", "leaf"):map("name"):join(",")
        \\local inner = defs:join_by(calls, "name", "leaf"):map(function(r) return r.name .. ":" .. r.count end):join(",")
        \\local left = defs:left_join(calls, "name", "leaf"):map(function(r) return r.name .. ":" .. (r.count or 0) end):join(",")
        \\local sdiff = ({"a","b","c"}):anti_join({"b"}):join(",")
        \\local sinter = ({"a","b","c"}):semi_join({"b","c"}):join(",")
        \\print(dead, live, inner, left, sdiff, sinter)
        \\print(defs:any({lines = {gt = 200}}), defs:every({lines = {gt = 10}}), defs:none({name = "zzz"}))
        \\print(defs:min_by("lines").name, defs:max_by("lines").name, defs:last().name)
        \\print(defs:reject({name = "beta"}):map("name"):join(","))
        \\print(defs:drop(1):map("name"):join(","), defs:reverse():map("name"):join(","))
        \\local cmp = ({"x", "", {ok = false}, "y"}):compact():join(",")
        \\local chk = ({1,2,3,4,5}):chunk(2):map(function(g) return #g end):join(",")
        \\local zp = ({"a","b"}):zip({1,2,3}):map(function(p) return p[1] .. p[2] end):join(",")
        \\local pp = defs:pipe(function(xs, mult) return #xs * mult end, 10)
        \\print(cmp, chk, zp, pp)
        \\-- FilterOp parity: icontains, between, null, list-OR on contains/prefix
        \\local items = {
        \\  {p = "src/Foo.zig", n = 50, tag = "ok"},
        \\  {p = "vendor/Bar.zig", n = 150},
        \\  {p = "src/baz.zig", n = 250, tag = "ok"},
        \\}
        \\print(items:filter({p = {icontains = "foo"}}):count())
        \\print(items:filter({n = {between = {40, 160}}}):count())
        \\print(items:filter({tag = {null = true}}):count())
        \\print(items:filter({p = {not_prefix = {"vendor/", "tmp/"}}}):count())
        \\print(items:filter({p = {not_match = "^src/"}}):count(),
        \\  items:filter({tag = {not_match = "ok"}}):count())
    ,
        "beta alpha,gamma alpha:5,gamma:2 alpha:5,beta:0,gamma:2 a,c b,c\n" ++
            "true true true\n" ++
            "beta gamma gamma\n" ++
            "alpha,gamma\n" ++
            "beta,gamma gamma,beta,alpha\n" ++
            "x,y 2,2,1 a1,b2 30\n" ++
            "1\n2\n1\n2\n1 1\n",
    );
}
test "data helpers: agg count_if supports ==, !=, starts_with, ends_with, contains and rejects invalid expr" {
    try expect_output(
        \\local imps = {
        \\  {p = "a.zig", target = "std", ok = true},
        \\  {p = "a.zig", target = "./foo.zig", ok = false},
        \\  {p = "a.zig", target = "../bar.zig", ok = true},
        \\}
        \\local ia = imps:agg("p", {
        \\  tot = "count",
        \\  ok_n = "count_if(ok)",
        \\  s = "count_if(target == 'std')",
        \\  non_s = "count_if(target != 'std')",
        \\  rel = "count_if(target:ends_with('.zig'))",
        \\  up = "count_if(target:starts_with('..'))",
        \\}):first()
        \\print(ia.tot, ia.ok_n, ia.s, ia.non_s, ia.rel, ia.up)
    ,
        "3 2 1 2 2 1\n",
    );
}
test "data helpers: count_if negated methods, unquoted enum RHS, :union method, and index_by bool" {
    try expect_output(
        \\local rows = {
        \\  {p = "ui/ymui/titan/a.zig", role = "def"},
        \\  {p = "ui/app/b.zig", role = "call"},
        \\  {p = "ui/gui/c.txt", role = "call"},
        \\}
        \\local a = rows:agg({
        \\  ext = "count_if(!p:starts_with('ui/ymui/titan/'))",
        \\  non_zig = "count_if(!p:ends_with('.zig'))",
        \\  no_gui = "count_if(!p:contains('/gui/'))",
        \\  calls = "count_if(role==call)",
        \\  not_gui = "count_if(not p:contains('/gui/') and not missing)",
        \\}):first()
        \\local merged = ({"a","b"}):union({"b","c"}):join(",")
        \\local set = rows:index_by("p", true)
        \\print(a.ext, a.non_zig, a.no_gui, a.calls, a.not_gui, merged, set["ui/app/b.zig"])
    ,
        "2 1 2 2 2 a,b,b,c true\n",
    );
}
test "data helpers: count_if takes infix text tests and counts \"\" and 0 as falsy" {
    try expect_output(
        \\local rows = {
        \\  {path = "server/a.zig", enclosing = "", line = 0, tags = {}},
        \\  {path = "ui/b.zig", enclosing = "run", line = 4, tags = {"x"}},
        \\  {path = "ui/c.txt", line = 7},
        \\}
        \\local a = rows:agg({
        \\  outside = "count_if(path not_prefix 'server')",
        \\  zig = "count_if(path suffix '.zig')",
        \\  top = "count_if(!enclosing)",
        \\  inside = "count_if(enclosing)",
        \\  no_line = "count_if(!line)",
        \\  empty_tags = "count_if(!tags)",
        \\  has_tags = "count_if(tags)",
        \\  both = "count_if(path prefix 'ui' and !enclosing)",
        \\}):first()
        \\local bad = try(rows:agg({n = "count_if(enclosing == nil)"}))
        \\print(a.outside, a.zig, a.top, a.inside, a.no_line,
        \\  a.empty_tags, a.has_tags, a.both, bad.ok == false)
    ,
        "2 2 2 1 1 2 1 1 true\n",
    );
}

test "data helpers: where supports like and not_like on tables and string lists" {
    try expect_output(
        \\local rows = {
        \\  {name = "alpha_1.zig"},
        \\  {name = "beta_22.zig"},
        \\  {name = "gamma.txt"},
        \\}
        \\print(rows:where({name = {like = "%_?.zig"}}):count())
        \\print(rows:where({name = {like = "%__.zig"}}):count())
        \\print(rows:where({name = {like = "alpha_1.zig"}}):count())
        \\print(rows:where({name = {like = {"alpha%", "gamma%"}}}):count())
        \\print(rows:where({name = {not_like = "%.zig"}}):count())
        \\local names = {"src/foo_a.zig", "src/bar_ab.zig", "docs/readme.md"}
        \\print(names:where({like = "src/%_.zig"}):count())
        \\print(names:where({not_like = "docs/%"}):count())
    ,
        "0\n2\n1\n2\n1\n2\n2\n",
    );
}

test "data helpers: agg supports string min/max and preserves nil group keys" {
    try expect_output(
        \\local rows = {
        \\  {a = "x", b = nil, path = "z.zig"},
        \\  {a = "x", b = "1", path = "a.zig"},
        \\  {a = nil, b = "1", path = "m.zig"},
        \\}
        \\local mm = rows:agg(nil, {mn = "min(path)", mx = "max(path)"}):first()
        \\local mg = rows:agg({"a", "b"}, {c = "count"})
        \\local sg = rows:agg("a", {c = "count"})
        \\local sum_mg = mg:sum("c")
        \\local sum_sg = sg:sum("c")
        \\print(mm.mn, mm.mx, #mg, sum_mg, #sg, sum_sg)
    ,
        "a.zig z.zig 3 3 2 3\n",
    );
}
test "data helpers: agg collect/collect_distinct and enumerate on list and read slice" {
    try expect_output(
        \\local rows = {
        \\  {term = "a", line = 10},
        \\  {term = "a", line = 10},
        \\  {term = "a", line = 25},
        \\  {term = "b", line = 4},
        \\}
        \\local agg = rows:agg("term", {all = "collect(line)", uniq = "collect_distinct(line)"}, "term")
        \\print(agg[1].term, agg[1].all:join(","), agg[1].uniq:join(","))
        \\print(agg[2].term, agg[2].uniq:join(","))
        \\local en = ({"alpha", "beta", "gamma"}):enumerate(480):where{index = {ge = 481}, value = {icontains = "a"}}
        \\print(en[1].index, en[1].value, en[2].index, en[2].value)
        \\local sl = enumerate("x\ny")
        \\print(sl[1].index, sl[1].value, sl[2].index, sl[2].value)
    ,
        "a 10,10,25 10,25\nb 4\n481 beta 482 gamma\n1 x 2 y\n",
    );
}

test "data helpers: where_any, extend (list and single row), within, named agg group, and compound count_if" {
    const now = os_date.now();
    const script = try std.fmt.allocPrint(
        testing.allocator,
        \\local now = {d}
        \\local rows = {{
        \\  {{name = "zig", owned = false, rss_kb = 80000, mtime = now - 3600, path = "a/codemode.zig", line = 500}},
        \\  {{name = "ymir", owned = true, rss_kb = 60000, mtime = now - 10 * 86400, path = "a/codemode.zig", line = 100}},
        \\  {{name = nil, owned = true, rss_kb = 70000, mtime = now - 2 * 86400, path = "b/system.zig", line = 50}},
        \\  {{name = "bash", owned = false, rss_kb = 90000, mtime = now - 40 * 86400, path = "b/other.txt", line = 600}},
        \\}}
        \\local matched = rows:where{{rss_kb = {{gt = 50000}}}}:where_any{{{{owned = true}}, {{name = {{icontains = {{"zig", "ymir"}}}}}}}}
        \\print(#matched)
        \\local recent = rows:where{{mtime = {{within = "7d"}}}}
        \\print(#recent)
        \\local ext_rows = matched:extend{{rank = 1, rss_mb = function(r) return r.rss_kb // 1024 end}}
        \\print(ext_rows[1].rank, ext_rows[1].rss_mb, matched[1].rank == nil)
        \\local patch_rows = matched:extend(function(r) return {{tag = r.owned and "own" or "ext"}} end)
        \\print(patch_rows[1].tag, patch_rows[2].tag)
        \\local summary = rows:agg(nil, {{
        \\  total = "count",
        \\  cm_late = "count_if(path:ends_with('codemode.zig') and line >= 482)",
        \\  hi_or_own = "count_if(owned == true or rss_kb >= 90000)",
        \\  bytes_like = "sum(rss_kb)",
        \\}}):first():extend{{mb = function(r) return r.bytes_like // 1024 end}}
        \\print(summary.total, summary.cm_late, summary.hi_or_own, summary.mb)
        \\local by_dir = rows:agg({{dir = function(r) return r.path:match("^(.-)/") end}}, {{n = "count"}}, "-n")
        \\print(by_dir[1].dir, by_dir[1].n)
    ,
        .{now},
    );
    defer testing.allocator.free(script);
    try expect_output(script, "3\n2\n1 78 true\next own\n4 1 3 292\na 2\n");
}

test "data helpers: Drizzle/Kysely ORM suite (named joins, select alias, pluck, top_per, window, extract, nested where, bounded collect, string regex)" {
    try expect_output(
        \\local defs = {
        \\  { path = "ui/ymui/a.zig", name = "hex", line = 10, lines = 20 },
        \\  { path = "ui/ymui/b.zig", name = "div", line = 40, lines = 50 },
        \\  { path = "ui/ymui/b.zig", name = "span", line = 90, lines = 15 },
        \\}
        \\local calls = {
        \\  { path = "ui/app/x.zig", leaf = "hex", n = 5 },
        \\  { path = "ui/app/y.zig", leaf = "hex", n = 3 },
        \\  { path = "ui/app/z.zig", leaf = "hex", n = 1 },
        \\  { path = "ui/app/x.zig", leaf = "div", n = 4 },
        \\  { path = "ui/app/x.zig", leaf = "other", n = 2 },
        \\}
        \\local names = defs:pluck("name")
        \\local top = calls
        \\  :where{leaf = {one_of = names}, any = {{n = {ge = 3}}, {path = {contains = "z.zig"}}}, not_ = {path = {contains = "nope"}}}
        \\  :agg("leaf", {total = "sum(n)", files = "collect_distinct(path, 2)"}, "-total")
        \\  :having{total = {ge = 4}}
        \\  :left_join(defs, {on = {leaf = "name"}, prefix = "def_", select = {"path", "line"}})
        \\  :order_by{"-total", "leaf"}
        \\  :limit(5)
        \\print(#top, top[1].leaf, top[1].total, #top[1].files, top[1].def_path, top[1].def_line, top[1].name == nil)
        \\local sel = defs:select{"name", loc = "path", dbl = function(r) return r.lines * 2 end}:order_by("-dbl")
        \\print(sel[1].name, sel[1].loc, sel[1].dbl)
        \\local ren = defs:rename{name = "fn_name"}:limit(1)
        \\print(ren[1].fn_name, ren[1].name == nil)
        \\local tp = defs:top_per("path", "-lines", 1):order_by("-lines")
        \\print(#tp, tp[1].name, tp[2].name)
        \\local win = defs:window{partition = "path", order = "-lines", row_number = "rn", rank = "rk"}:where{path = "ui/ymui/b.zig"}
        \\print(win[1].name, win[1].rn, win[2].name, win[2].rn)
        \\local ext = defs:extract("path", [=r[^ui/(?<pkg>[^/]+)/(?<file>[^/]+)$]=r])
        \\print(#ext, ext[1].pkg, ext[1].file)
        \\local s = "a\\nb\\t\\\"c\\\""
        \\print(#re.unescape(s), ("foo-12 bar-34"):re_gsub([=r[\d+]=r], "X"))
    ,
        "2 hex 9 2 ui/ymui/a.zig 10 true\ndiv ui/ymui/b.zig 100\nhex true\n2 div hex\ndiv 1 span 2\n3 ymui a.zig\n7 foo-X bar-X\n",
    );
}
test {
    _ = pipe;
}
