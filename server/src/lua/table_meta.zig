//! The table library on a table with a metatable (ltablib.c lua_geti, lua_seti and luaL_len),
//! reads go through __index, writes
//! through __newindex and the length through __len. A table without a metatable takes the raw
//! path.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const meta = @import("meta.zig");
const lib_table = @import("lib_table.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const Error = value.Error;

/// luaL_len: #t with __len, which must give an integer.
pub fn tlen(ev: *Eval, t: TableId) Error!i64 {
    try eval.force_if_lazy(ev, t);
    const mt = meta.table_mt(ev, t);
    if (mt == .none) return value.raw_len(&ev.o, t);
    const h = value.raw_get_str(&ev.o, mt, "__len");
    if (h.kind == .nil) return value.raw_len(&ev.o, t);
    const r = try meta.mm_call1(ev, h, &.{value.table_value(t)});
    if (r.kind == .int) return r.u.i;
    if (r.kind == .float) {
        if (value.float_int(r.u.f)) |i| return i;
    }
    return eval.throw(ev, "object length is not an integer");
}

/// lua_geti: t[i].
pub inline fn tget(ev: *Eval, t: TableId, i: i64) Error!Value {
    try eval.force_if_lazy(ev, t);
    if (meta.table_mt(ev, t) == .none) return value.raw_get(&ev.o, t, value.int_value(i));
    return eval.index_value(ev, value.table_value(t), value.int_value(i), null);
}

/// lua_seti: t[i] = v.
pub inline fn tset(ev: *Eval, t: TableId, i: i64, v: Value) Error!void {
    try eval.force_if_lazy(ev, t);
    if (meta.table_mt(ev, t) == .none) return value.raw_set(
        &ev.o,
        ev.arena,
        t,
        value.int_value(i),
        v,
    );
    return eval.set_index(ev, value.table_value(t), value.int_value(i), v, null);
}

/// table.sort of a table with a metatable: its items are read (lua_geti), sorted and written
/// back (lua_seti).
pub fn sort_meta(ev: *Eval, t: TableId, n: i64, cmp: Value) Error!void {
    assert(n > 1);
    const tmp = try value.new_table(&ev.o, ev.arena, @intCast(n), .none);
    var i: i64 = 1;
    while (i <= n) : (i += 1) try value.raw_set(
        &ev.o,
        ev.arena,
        tmp,
        value.int_value(i),
        try tget(ev, t, i),
    );
    const s: lib_table.SortState = .{ .ev = ev, .t = tmp, .cmp = cmp };
    try lib_table.auxsort(&s, 1, n, 0);
    i = 1;
    while (i <= n) : (i += 1) try tset(ev, t, i, value.raw_get(&ev.o, tmp, value.int_value(i)));
}
