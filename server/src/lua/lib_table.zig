//! The table library: insert, remove, concat, unpack, pack, move, and sort with ltablib.c's
//! quicksort. Reads and writes go through table_meta (lua_geti, lua_seti, luaL_len) as in
//! ltablib.c.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const meta = @import("meta.zig");
const host = @import("host.zig");
const lib = @import("lib.zig");
const table_meta = @import("table_meta.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const TableId = value.TableId;
const Error = value.Error;
const NIL = value.NIL;
const arg = lib.arg;

pub const TABLE_MAX: i64 = 1048576;
pub const SORT_MAX: i64 = 262144;
const STRING_MAX: usize = 16 * host.MIB;
/// lua_checkstack's bound of table.unpack.
const UNPACK_MAX: i64 = 1000000;
/// auxsort recurses on the smaller part only: its depth is at most log2(SORT_MAX) + 1.
const SORT_DEPTH_MAX: u32 = 64;

/// The global `table`.
pub fn setup(ev: *Eval) Error!void {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "table", value.table_value(t));
    const fns = [_]struct { []const u8, value.Builtin }{
        .{ "insert", lib_insert },
        .{ "remove", lib_remove },
        .{ "concat", lib_concat },
        .{ "unpack", lib_unpack },
        .{ "pack", lib_pack },
        .{ "move", lib_move },
        .{ "sort", lib_sort },
    };
    for (fns) |b| try lib.set_fn(ev, t, b[0], b[1]);
}

inline fn unsigned(i: i64) u64 {
    return @bitCast(i);
}

fn lib_insert(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const tv = arg(args, 0);
    if (tv.kind != .table) {
        return arg_type_error(ev, 1, "insert", "table", tv);
    }
    const t = tv.u.t;
    const n = try table_meta.tlen(ev, t);
    if (n >= TABLE_MAX) {
        const msg = try ev.arena.print(
            "table.insert: the table has {d} items, the most one takes; keep the rest in " ++
                "another table",
            .{n},
        );
        return eval.throw(ev, msg);
    }
    switch (args.len) {
        2 => try table_meta.tset(ev, t, n + 1, args[1]),
        3 => {
            const pos = eval.to_integer_strict(&ev.o, args[1]) orelse {
                if (value.to_number(&ev.o, args[1]) != null) {
                    return eval.throw_at_caller(
                        ev,
                        "bad argument #2 to 'insert' (number has no integer representation)",
                    );
                }
                const msg = try ev.arena.print(
                    "bad argument #2 to 'insert' (number expected, got {s})",
                    .{value.type_name(args[1])},
                );
                return eval.throw_at_caller(ev, msg);
            };
            if (unsigned(pos) -% 1 >= unsigned(n) + 1) {
                return eval.throw_at_caller(
                    ev,
                    "bad argument #2 to 'insert' (position out of bounds)",
                );
            }
            var i = n + 1;
            while (i > pos) : (i -= 1) try table_meta.tset(
                ev,
                t,
                i,
                try table_meta.tget(ev, t, i - 1),
            );
            try table_meta.tset(ev, t, pos, args[2]);
        },
        else => return eval.throw_at_caller(ev, "wrong number of arguments to 'insert'"),
    }
    return &.{};
}

/// luaL_typeerror's text for argument n of function name, at the line of the call.
fn arg_type_error(ev: *Eval, n: u32, name: []const u8, want: []const u8, v: Value) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print(
        "bad argument #{d} to '{s}' ({s} expected, got {s})",
        .{ n, name, want, value.type_name(v) },
    );
    return eval.throw_at_caller(ev, msg);
}

fn lib_remove(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const tv = arg(args, 0);
    if (tv.kind != .table) {
        return arg_type_error(ev, 1, "remove", "table", tv);
    }
    const t = tv.u.t;
    const size = try table_meta.tlen(ev, t);
    if (size > TABLE_MAX) {
        const msg = try ev.arena.print(
            "table.remove: the table has {d} items, over {d}",
            .{ size, TABLE_MAX },
        );
        return eval.throw(ev, msg);
    }
    var pos = size;
    const has_pos = arg(args, 1).kind != .nil;
    if (has_pos) {
        pos = eval.to_integer_strict(&ev.o, args[1]) orelse {
            const msg = try ev.arena.print(
                "bad argument #2 to 'remove' (number expected, got {s})",
                .{value.type_name(args[1])},
            );
            return eval.throw_at_caller(ev, msg);
        };
        if (pos != size and unsigned(pos) -% 1 > unsigned(size)) {
            return eval.throw_at_caller(ev, "bad argument #2 to 'remove' (position out of bounds)");
        }
    }
    const v = try table_meta.tget(ev, t, pos);
    while (pos < size) : (pos += 1) try table_meta.tset(
        ev,
        t,
        pos,
        try table_meta.tget(ev, t, pos + 1),
    );
    if (pos >= 1 or has_pos) try table_meta.tset(ev, t, pos, NIL);
    return lib.ret1(ev, v);
}

/// table.concat over an iterator function: its values up to the first nil, in a new table
///.
fn collect(ev: *Eval, fv: Value) Error!Value {
    const list = try value.new_table(&ev.o, ev.arena, 0, .none);
    var n: i64 = 0;
    // Bounded by TABLE_MAX: the item after it throws.
    while (true) : (n += 1) {
        const r = try eval.call_value(ev, fv, &.{});
        const v = if (r.len > 0) r[0] else NIL;
        if (v.kind == .nil) break;
        if (n >= TABLE_MAX) {
            const msg = try ev.arena.print(
                "table.concat: the iterator yields over {d} items",
                .{TABLE_MAX},
            );
            return eval.throw_at_caller(ev, msg);
        }
        try value.raw_set(&ev.o, ev.arena, list, value.int_value(n + 1), v);
    }
    return value.table_value(list);
}

fn concat_size_error(ev: *Eval, k: i64, i: i64, j: i64) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print(
        "table.concat: the text passes {s} at item {d} of {d}; join parts: table.concat(t, sep, " ++
            "{d}, {d}) then from {d}",
        .{ try host.size_text(ev, STRING_MAX), k, j, i, k - 1, k },
    );
    return eval.throw(ev, msg);
}

/// An optional integer argument of table.concat.
fn concat_bound(ev: *Eval, args: []const Value, index: usize, def: i64) Error!i64 {
    const v = arg(args, index);
    if (v.kind == .nil) return def;
    return eval.to_integer_strict(&ev.o, v) orelse {
        const msg = try ev.arena.print(
            "bad argument #{d} to 'concat' (number expected, got {s})",
            .{ index + 1, value.type_name(v) },
        );
        return eval.throw_at_caller(ev, msg);
    };
}

/// table.concat. The text is built above the end of `ev.line_buf` (a stack:
/// a nested print through __index builds its own line above this one and drops it).
fn lib_concat(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var tv = arg(args, 0);
    if (tv.kind == .function) tv = try collect(ev, tv);
    if (tv.kind != .table) {
        const msg = try ev.arena.print(
            "table.concat: the first argument is the list to join (a table), got {s}",
            .{value.type_name(tv)},
        );
        return eval.throw_at_caller(ev, msg);
    }
    const t = tv.u.t;
    var sep_buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const sv = arg(args, 1);
    // the separator as a value: a string's bytes move when the byte store grows
    const sep: Value = switch (sv.kind) {
        .nil => NIL,
        .string => sv,
        .int, .float => try value.str_copy(
            &ev.o,
            ev.arena,
            value.basic_tostring(&ev.o, &sep_buf, sv),
        ),
        else => return arg_type_error(ev, 2, "concat", "string", sv),
    };
    const sep_len: usize = if (sep.kind == .nil) 0 else sep.n;
    const i = try concat_bound(ev, args, 2, 1);
    const j = try concat_bound(ev, args, 3, try table_meta.tlen(ev, t));
    if (j -% i >= TABLE_MAX) {
        const msg = try ev.arena.print(
            "table.concat: {d} items, over the {d} one join takes; join parts: table.concat(t, " ++
                "sep, 1, {d}) then from {d}",
            .{ j -% i +% 1, TABLE_MAX, TABLE_MAX, TABLE_MAX + 1 },
        );
        return eval.throw(ev, msg);
    }
    const start = ev.line_buf.items.len;
    defer ev.line_buf.shrinkRetainingCapacity(start);
    var size: usize = 0;
    var k = i;
    while (k <= j) {
        const v = try table_meta.tget(ev, t, k);
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const s: []const u8 = switch (v.kind) {
            .string => value.as_str(&ev.o, v),
            .bool => if (v.u.b) "true" else "false",
            .int, .float => value.basic_tostring(&ev.o, &buf, v),
            .table => blk: {
                if (ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) {
                    const ts = try meta.tostring_value(ev, v);
                    break :blk value.as_str(&ev.o, ts);
                }
                const ts = try meta.tostring_value(ev, v);
                size += ts.n + sep_len;
                if (size > STRING_MAX) return concat_size_error(ev, k, i, j);
                const msg = try ev.arena.print(
                    "invalid value ({s}) at index {d} in table for 'concat'",
                    .{ value.type_name(v), k },
                );
                return eval.prelude_error(ev, 2326, msg);
            },
            else => {
                // the size check runs tostring first, then rawconcat fails on the value
                const ts = try meta.tostring_value(ev, v);
                size += ts.n + sep_len;
                if (size > STRING_MAX) return concat_size_error(ev, k, i, j);
                const msg = try ev.arena.print(
                    "invalid value ({s}) at index {d} in table for 'concat'",
                    .{ value.type_name(v), k },
                );
                return eval.prelude_error(ev, 2326, msg);
            },
        };
        if (size > STRING_MAX) return concat_size_error(ev, k, i, j);
        if (k > i and sep_len > 0) try ev.line_buf.appendSlice(ev.arena, value.as_str(&ev.o, sep));
        try ev.line_buf.appendSlice(ev.arena, s);
        if (k == j) break; // j may be maxinteger
        k += 1;
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, ev.line_buf.items[start..]));
}

fn lib_unpack(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const tv = arg(args, 0);
    const i = try lib.opt_int(ev, args, 1, "unpack", 1);
    var j: i64 = undefined;
    if (arg(args, 2).kind == .nil) {
        if (tv.kind != .table) {
            return eval.rt_errorf(
                ev,
                eval.current_line(ev),
                "attempt to get length of a {s} value",
                .{value.type_name(tv)},
            );
        }
        j = try table_meta.tlen(ev, tv.u.t);
    } else {
        j = try lib.check_int(ev, args, 2, "unpack");
    }
    if (i > j) return &.{};
    const span: i128 = @as(i128, j) - i;
    if (span >= UNPACK_MAX) return eval.rt_error(
        ev,
        eval.current_line(ev),
        "too many results to unpack",
    );
    const out = try ev.arena.alloc(Value, @intCast(span + 1));
    for (out, 0..) |*slot, k| {
        slot.* = try eval.index_value(ev, tv, value.int_value(i + @as(i64, @intCast(k))), null);
    }
    return out;
}

fn lib_pack(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = try value.new_table(&ev.o, ev.arena, args.len, .none);
    for (args, 1..) |v, i| try value.raw_set(&ev.o, ev.arena, t, value.int_value(@intCast(i)), v);
    try value.raw_set_str(&ev.o, ev.arena, t, "n", value.int_value(@intCast(args.len)));
    return lib.ret1(ev, value.table_value(t));
}

fn lib_move(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a1 = try lib.check_table(ev, args, 0, "rawmove");
    const from = try lib.check_int(ev, args, 1, "rawmove");
    const end = try lib.check_int(ev, args, 2, "rawmove");
    const to = try lib.check_int(ev, args, 3, "rawmove");
    var dst = a1;
    if (arg(args, 4).kind != .nil) dst = try lib.check_table(ev, args, 4, "rawmove");
    const span = end -% from;
    if (span >= TABLE_MAX) {
        const msg = try ev.arena.print(
            "table.move: {d} items, over the {d} one move takes; move parts",
            .{ span +% 1, TABLE_MAX },
        );
        return eval.throw(ev, msg);
    }
    if (end >= from) {
        if (to > end or to <= from or dst != a1) {
            var i: i64 = 0;
            while (i <= span) : (i += 1) try table_meta.tset(
                ev,
                dst,
                to +% i,
                try table_meta.tget(ev, a1, from +% i),
            );
        } else {
            var i = span;
            while (i >= 0) : (i -= 1) try table_meta.tset(
                ev,
                dst,
                to +% i,
                try table_meta.tget(ev, a1, from +% i),
            );
        }
    }
    return lib.ret1(ev, value.table_value(dst));
}

// ---- table.sort: Lua 5.4's auxsort (ltablib.c), so equal elements land where the VM puts them.

pub const SortState = struct {
    ev: *Eval,
    t: TableId,
    cmp: Value,
};

fn sort_lt(s: *const SortState, a: Value, b: Value) Error!bool {
    const ev = s.ev;
    if (s.cmp.kind == .nil) {
        const a_num = a.kind == .int or a.kind == .float;
        const b_num = b.kind == .int or b.kind == .float;
        if (a_num and b_num) return value.lt_num(a, b);
        if (a.kind == .string and b.kind == .string) {
            return std.mem.order(u8, value.as_str(&ev.o, a), value.as_str(&ev.o, b)) == .lt;
        }
        const h = meta.bin_mm(ev, .lt, a, b);
        if (h.kind != .nil) return value.truthy(try meta.mm_call1(ev, h, &.{ a, b }));
        const ta = value.type_name(a);
        const tb = value.type_name(b);
        if (std.mem.eql(u8, ta, tb)) {
            return eval.throw(ev, try ev.arena.print("attempt to compare two {s} values", .{ta}));
        }
        return eval.throw(ev, try ev.arena.print("attempt to compare {s} with {s}", .{ ta, tb }));
    }
    const pair = [2]Value{ a, b };
    const r = try eval.call_value(ev, s.cmp, &pair);
    return r.len > 0 and value.truthy(r[0]);
}

inline fn sget(s: *const SortState, i: i64) Value {
    return value.raw_get(&s.ev.o, s.t, value.int_value(i));
}

inline fn sset(s: *const SortState, i: i64, v: Value) Error!void {
    try value.raw_set(&s.ev.o, s.ev.arena, s.t, value.int_value(i), v);
}

inline fn swap(s: *const SortState, i: i64, j: i64) Error!void {
    const x = sget(s, i);
    try sset(s, i, sget(s, j));
    try sset(s, j, x);
}

/// The pivot is at up - 1.
fn sort_partition(s: *const SortState, lo: i64, up: i64) Error!i64 {
    var i = lo;
    var j = up - 1;
    const p = sget(s, up - 1);
    // i only grows and j only falls, and each stops at a range end: bounded by up - lo.
    while (true) {
        // i only grows; the throw at up - 1 ends it.
        while (true) {
            i += 1;
            if (!try sort_lt(s, sget(s, i), p)) break;
            if (i == up - 1) return eval.throw(s.ev, "invalid order function for sorting");
        }
        // j only falls; the throw below i ends it.
        while (true) {
            j -= 1;
            if (!try sort_lt(s, p, sget(s, j))) break;
            if (j < i) return eval.throw(s.ev, "invalid order function for sorting");
        }
        if (j < i) {
            try swap(s, up - 1, i);
            return i;
        }
        try swap(s, i, j);
    }
}

pub fn auxsort(s: *const SortState, lo_start: i64, up_start: i64, depth: u32) Error!void {
    assert(depth <= SORT_DEPTH_MAX);
    var lo = lo_start;
    var up = up_start;
    while (lo < up) {
        try eval.check_stop(s.ev, 0);
        if (try sort_lt(s, sget(s, up), sget(s, lo))) try swap(s, lo, up);
        if (up - lo == 1) break;
        var p = lo + @divTrunc(up - lo, 2);
        if (try sort_lt(s, sget(s, p), sget(s, lo))) {
            try swap(s, p, lo);
        } else if (try sort_lt(s, sget(s, up), sget(s, p))) {
            try swap(s, p, up);
        }
        if (up - lo == 2) break;
        try swap(s, p, up - 1);
        p = try sort_partition(s, lo, up);
        if (p - lo < up - p) {
            try auxsort(s, lo, p - 1, depth + 1);
            lo = p + 1;
        } else {
            try auxsort(s, p + 1, up, depth + 1);
            up = p - 1;
        }
    }
}

fn lib_sort(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const tv = arg(args, 0);
    if (tv.kind != .table) {
        return arg_type_error(ev, 1, "sort", "table", tv);
    }
    const n = try table_meta.tlen(ev, tv.u.t);
    if (n > SORT_MAX) {
        const msg = try ev.arena.print(
            "table.sort: {d} items, over the {d} one sort takes; sort parts and merge them, or " ++
                "sort lines with run{{cmd=\"sort ...\"}}",
            .{ n, SORT_MAX },
        );
        return eval.throw(ev, msg);
    }
    const cmp = arg(args, 1);
    if (cmp.kind != .nil and cmp.kind != .function) {
        const msg = try ev.arena.print(
            "bad argument #2 to 'sort' (function expected, got {s})",
            .{value.type_name(cmp)},
        );
        return eval.throw_at_caller(ev, msg);
    }
    if (n <= 1) return &.{};
    if (meta.table_mt(ev, tv.u.t) != .none) {
        try table_meta.sort_meta(ev, tv.u.t, n, cmp);
        return &.{};
    }
    const s: SortState = .{ .ev = ev, .t = tv.u.t, .cmp = cmp };
    try auxsort(&s, 1, n, 0);
    return &.{};
}
