//! Metatables and metamethods (Lua 5.4 manual §2.4). A table's metatable is its `mt`; every
//! string shares `Eval.string_mt` ({__index = string}); other types have none. The engine's own
//! metatables (JSON arrays and objects, text-like tables) stay tags (`Table.meta`): getmetatable
//! gives what the VM gives for them (meta_of_tag) and setmetatable replaces the tag. Each check
//! here runs only after the raw operation found nil or failed, so a table without a metatable costs
//! nothing more. __gc and __mode are accepted and never run: the run allocator frees nothing before
//! the run ends, so no value is collected (a finalizer never runs; a weak table keeps its entries).
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const ast = @import("ast.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const TableId = value.TableId;
const Error = value.Error;
const NIL = value.NIL;
const Site = eval.Site;

/// lvm.c MAXTAGLOOP: the longest __index, __newindex or __call chain.
pub const MAXTAGLOOP = 2000;

pub const Event = enum(u8) {
    index,
    newindex,
    len,
    eq,
    add,
    sub,
    mul,
    mod,
    pow,
    div,
    idiv,
    band,
    bor,
    bxor,
    shl,
    shr,
    unm,
    bnot,
    lt,
    le,
    concat,
    call,
    close,
    tostring,
    name,
    pairs,
    metatable,

    pub fn text(e: Event) []const u8 {
        return switch (e) {
            inline else => |t| "__" ++ @tagName(t),
        };
    }
};

/// The event of an operator.
pub fn op_event(op: ast.Op) Event {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .mod => .mod,
        .pow => .pow,
        .div => .div,
        .idiv => .idiv,
        .band => .band,
        .bor => .bor,
        .bxor => .bxor,
        .shl => .shl,
        .shr => .shr,
        .neg => .unm,
        .bnot => .bnot,
        .len => .len,
        .concat => .concat,
        else => .index,
    };
}

pub inline fn table_mt(ev: *const Eval, t: TableId) TableId {
    return ev.o.tables.items(.mt)[@backingInt(t)];
}

/// The metatable of v, or none.
pub fn metatable(ev: *const Eval, v: Value) TableId {
    return switch (v.kind) {
        .table => table_mt(ev, v.u.t),
        .string => ev.string_mt,
        else => .none,
    };
}

/// luaT_gettmbyobj: the metamethod of v for e, or nil.
pub fn metamethod(ev: *const Eval, v: Value, e: Event) Value {
    const mt = metatable(ev, v);
    if (mt == .none) return NIL;
    return value.raw_get_str(&ev.o, mt, e.text());
}

/// The metamethod of a binary operation: the first operand's, else the second's.
pub fn bin_mm(ev: *const Eval, e: Event, a: Value, b: Value) Value {
    const h = metamethod(ev, a, e);
    if (h.kind != .nil) return h;
    return metamethod(ev, b, e);
}

pub const Target = struct { f: FuncId, args: []const Value };

/// The function a call of v reaches: v itself, or the __call chain with the callee put first in
/// the arguments each time. null: not callable.
pub fn call_target(ev: *Eval, v: Value, args: []const Value) Error!?Target {
    var f = v;
    var a = args;
    for (0..MAXTAGLOOP) |_| {
        if (f.kind == .function) return .{ .f = f.u.func, .args = a };
        const h = metamethod(ev, f, .call);
        if (h.kind == .nil) return null;
        const b = try ev.arena.alloc(Value, a.len + 1);
        b[0] = f;
        @memcpy(b[1..], a);
        f = h;
        a = b;
    }
    return null;
}

/// Calls metamethod h as Lua code does (error level 2 names the operation's line); every result
/// is returned.
pub fn mm_call(ev: *Eval, h: Value, args: []const Value) Error![]const Value {
    const mark = ev.cs.vtop;
    defer ev.cs.vtop = mark;
    const copy = try eval.vals_push(ev, args.len);
    @memcpy(copy, args);
    const t = try call_target(ev, h, copy) orelse
        return eval.rt_errorf(
            ev,
            eval.current_line(ev),
            "attempt to call a {s} value",
            .{value.type_name(h)},
        );
    assert(t.args.len >= args.len);
    ev.lua_call = true;
    return eval.call_function(ev, t.f, t.args);
}

pub fn mm_call1(ev: *Eval, h: Value, args: []const Value) Error!Value {
    const r = try mm_call(ev, h, args);
    return if (r.len > 0) r[0] else NIL;
}

/// t[k] when the raw get found nil and t has a metatable (lvm.c luaV_finishget).
pub fn index_meta(ev: *Eval, t: Value, k: Value, site: ?Site) Error!Value {
    var cur = t;
    for (0..MAXTAGLOOP) |i| {
        if (cur.kind != .table or table_mt(ev, cur.u.t) == .none) {
            return eval.index_value(ev, cur, k, if (i == 0) site else null);
        }
        const h = value.raw_get_str(&ev.o, table_mt(ev, cur.u.t), "__index");
        if (h.kind == .nil) return NIL;
        if (h.kind == .function) return mm_call1(ev, h, &.{ cur, k });
        cur = h;
        if (cur.kind == .table) {
            const v = value.raw_get(&ev.o, cur.u.t, k);
            if (v.kind != .nil) return v;
        }
    }
    const line = if (site) |s| s.line else eval.current_line(ev);
    return eval.rt_error(ev, line, "'__index' chain too long; possible loop");
}

/// s[k] when the string metatable's __index is no longer the string library.
pub fn string_index_meta(ev: *Eval, s: Value, k: Value, site: ?Site) Error!Value {
    const h = value.raw_get_str(&ev.o, ev.string_mt, "__index");
    if (h.kind == .function) return mm_call1(ev, h, &.{ s, k });
    if (h.kind == .nil) {
        const line = if (site) |x| x.line else eval.current_line(ev);
        const info = try eval.var_info(ev, if (site) |x| x.a else 0);
        return eval.rt_errorf(ev, line, "attempt to index a string value{s}", .{info});
    }
    return eval.index_value(ev, h, k, null);
}

/// t[k] = v when t is not a table or has a metatable (lvm.c luaV_finishset).
pub fn newindex_meta(ev: *Eval, t: Value, k: Value, v: Value, site: ?Site) Error!void {
    const line = if (site) |s| s.line else eval.current_line(ev);
    var cur = t;
    for (0..MAXTAGLOOP) |i| {
        var h = NIL;
        if (cur.kind == .table) {
            const mt = table_mt(ev, cur.u.t);
            if (mt != .none and value.raw_get(&ev.o, cur.u.t, k).kind == .nil) {
                h = value.raw_get_str(&ev.o, mt, "__newindex");
            }
            if (h.kind == .nil) {
                if (k.kind == .nil) return eval.rt_error(ev, line, "table index is nil");
                if (k.kind == .float and std.math.isNan(k.u.f)) return eval.rt_error(
                    ev,
                    line,
                    "table index is NaN",
                );
                return value.raw_set(&ev.o, ev.arena, cur.u.t, k, v);
            }
        } else {
            h = metamethod(ev, cur, .newindex);
            if (h.kind == .nil) {
                if (site != null and i == 0) {
                    const info = try eval.var_info(ev, site.?.a);
                    return @import("origin.zig").type_errorf(
                        ev,
                        line,
                        site.?.a,
                        cur,
                        "attempt to index a {s} value{s}",
                        .{ value.type_name(cur), info },
                    );
                }
                return eval.rt_errorf(
                    ev,
                    line,
                    "attempt to index a {s} value",
                    .{value.type_name(cur)},
                );
            }
        }
        if (h.kind == .function) {
            _ = try mm_call(ev, h, &.{ cur, k, v });
            return;
        }
        cur = h;
    }
    return eval.rt_error(ev, line, "'__newindex' chain too long; possible loop");
}

/// a == b with __eq (lvm.c luaV_equalobj): only two different tables look for it.
pub fn eq_values(ev: *Eval, a: Value, b: Value) Error!bool {
    if (value.raw_equal(&ev.o, a, b)) return true;
    if (a.kind != .table or b.kind != .table) return false;
    if (table_mt(ev, a.u.t) == .none and table_mt(ev, b.u.t) == .none) return false;
    const h = bin_mm(ev, .eq, a, b);
    if (h.kind == .nil) return false;
    return value.truthy(try mm_call1(ev, h, &.{ a, b }));
}

/// The text of a text-tagged table: t[text_key] (nil gives "", another value its
/// tostring), as a string value.
fn text_of(ev: *Eval, t: TableId) Error!Value {
    assert(ev.o.tables.items(.meta)[@backingInt(t)] == .text);
    const key = ev.o.tables.items(.text_key)[@backingInt(t)];
    const s = if (key.n > 0)
        value.raw_get(&ev.o, t, value.str_value(key))
    else
        value.raw_get_str(&ev.o, t, "text");
    if (s.kind == .string) return s;
    if (s.kind == .nil) return value.str_copy(&ev.o, ev.arena, "");
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return value.str_copy(&ev.o, ev.arena, value.basic_tostring(&ev.o, &buf, s));
}

/// tostring of the engine's tagged tables, as a string value: a text-tagged table gives its text.
pub fn tostring_value(ev: *Eval, v: Value) Error!Value {
    if (v.kind == .string) return v;
    if (v.kind == .table and ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) return text_of(
        ev,
        v.u.t,
    );
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return value.str_copy(&ev.o, ev.arena, value.basic_tostring(&ev.o, &buf, v));
}

/// luaL_tolstring: __tostring (a string or a number), else __name, else the plain text.
pub fn tostring_meta(ev: *Eval, v: Value) Error!Value {
    if (v.kind == .table) {
        const mt = table_mt(ev, v.u.t);
        if (mt != .none) {
            const h = value.raw_get_str(&ev.o, mt, "__tostring");
            if (h.kind != .nil) {
                const r = try mm_call1(ev, h, &.{v});
                if (r.kind == .string) return r;
                if (r.kind == .int or r.kind == .float) return tostring_value(ev, r);
                return eval.throw(ev, "'__tostring' must return a string");
            }
            const name = value.raw_get_str(&ev.o, mt, "__name");
            if (name.kind == .string) {
                var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                const addr = value.basic_tostring(&ev.o, &buf, v)["table: ".len..];
                return eval.str_fmt(ev, "{s}: {s}", .{ value.as_str(&ev.o, name), addr });
            }
        }
    }
    return tostring_value(ev, v);
}

/// A table with __tostring or __name: print shows it as tostring does.
pub fn has_tostring(ev: *const Eval, v: Value) bool {
    if (v.kind != .table) return false;
    const mt = table_mt(ev, v.u.t);
    if (mt == .none) return false;
    if (value.raw_get_str(&ev.o, mt, "__tostring").kind != .nil) return true;
    return value.raw_get_str(&ev.o, mt, "__name").kind == .string;
}

/// getmetatable's view of an engine tag: the JSON tags are protected by their __metatable text;
/// the text and handle tags give a stand-in table that setmetatable turns back into the tag.
fn meta_of_tag(ev: *Eval, m: value.Meta) Error!Value {
    switch (m) {
        .array => return value.str_copy(&ev.o, ev.arena, "json.array"),
        .object => return value.str_copy(&ev.o, ev.arena, "json.object"),
        .none => return NIL,
        else => {},
    }
    assert(m != .none);
    const slot = &ev.tag_mts[@backingInt(m)];
    if (slot.* == .none) slot.* = try value.new_table(&ev.o, ev.arena, 0, .none);
    assert(slot.* != .none);
    return value.table_value(slot.*);
}

pub fn lib_getmetatable(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len == 0) return lib.arg_error(ev, 0, "getmetatable", "value expected");
    const v = args[0];
    if (v.kind == .table and table_mt(ev, v.u.t) == .none) {
        return lib.ret1(ev, try meta_of_tag(ev, ev.o.tables.items(.meta)[@backingInt(v.u.t)]));
    }
    const mt = metatable(ev, v);
    if (mt == .none) return lib.ret1(ev, NIL);
    const p = value.raw_get_str(&ev.o, mt, "__metatable");
    if (p.kind != .nil) return lib.ret1(ev, p);
    return lib.ret1(ev, value.table_value(mt));
}

pub fn lib_setmetatable(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = try lib.check_table(ev, args, 0, "setmetatable");
    const m = lib.arg(args, 1);
    if (m.kind != .nil and m.kind != .table) return lib.type_error(
        ev,
        args,
        1,
        "setmetatable",
        "nil or table",
    );
    const ti = @backingInt(t);
    const mt = table_mt(ev, t);
    if (mt != .none) {
        if (value.raw_get_str(&ev.o, mt, "__metatable").kind != .nil) {
            return eval.rt_error(ev, eval.current_line(ev), "cannot change a protected metatable");
        }
    } else {
        const tag = ev.o.tables.items(.meta)[ti];
        if (tag == .array or tag == .object) {
            return eval.rt_error(ev, eval.current_line(ev), "cannot change a protected metatable");
        }
    }
    set_metatable(ev, t, if (m.kind == .table) m.u.t else .none);
    return lib.ret1(ev, args[0]);
}

/// Sets t's metatable: a tag stand-in (meta_of_tag) gives back the tag, any other table
/// replaces it.
pub fn set_metatable(ev: *Eval, t: TableId, mt: TableId) void {
    const ti = @backingInt(t);
    ev.o.tables.items(.mt)[ti] = .none;
    ev.o.tables.items(.meta)[ti] = .none;
    if (mt == .none) return;
    for (ev.tag_mts, 0..) |tag_mt, m| {
        if (m != 0 and tag_mt == mt) {
            ev.o.tables.items(.meta)[ti] = @fromBackingInt(@as(u8, @intCast(m)));
            assert(ev.o.tables.items(.mt)[ti] == .none);
            return;
        }
    }
    ev.o.tables.items(.mt)[ti] = mt;
    assert(ev.o.tables.items(.meta)[ti] == .none);
}

/// The string metatable, as lstrlib.c makes it: __index is the string library. Sets
/// `Eval.string_mt` and the slot of its __index value (a string key keeps its slot).
pub fn string_metatable(ev: *Eval, string_lib: TableId) Error!void {
    const mt = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, mt, "__index", value.table_value(string_lib));
    ev.string_mt = mt;
    ev.string_index = @intCast(
        value.hash_find(&ev.o, mt, try value.str_copy(&ev.o, ev.arena, "__index")).?,
    );
    assert(string_mt_index(ev).kind == .table);
}

/// The string metatable's __index value.
pub inline fn string_mt_index(ev: *const Eval) Value {
    return ev.o.tables.items(.vals)[@backingInt(ev.string_mt)].items[ev.string_index];
}

/// pairs(t) with __pairs: its first three results; null: t has no __pairs.
pub fn pairs_meta(ev: *Eval, t: Value) Error!?[]const Value {
    if (t.kind != .table) return null;
    const mt = table_mt(ev, t.u.t);
    if (mt == .none) return null;
    const h = value.raw_get_str(&ev.o, mt, "__pairs");
    if (h.kind == .nil) return null;
    const r = try mm_call(ev, h, &.{t});
    return lib.ret3(ev, lib.arg(r, 0), lib.arg(r, 1), lib.arg(r, 2));
}
