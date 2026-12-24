//! The base library. Every
//! built-in is a `Builtin` called through eval.call_function.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const host = @import("host.zig");
const meta = @import("meta.zig");
const close = @import("close.zig");
const xpcall = @import("xpcall.zig");
const json = @import("json.zig");
const gc = @import("gc.zig");
const origin = @import("origin.zig");
const lib_table = @import("lib_table.zig");
const lib_math = @import("lib_math.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const TableId = value.TableId;
const Error = value.Error;
const NIL = value.NIL;

pub inline fn arg(args: []const Value, i: usize) Value {
    return if (i < args.len) args[i] else NIL;
}

/// The result list is the coroutine's `ret_buf`, not a new slice.
pub inline fn ret1(ev: *Eval, v: Value) []const Value {
    ev.cs.ret_buf[0] = v;
    return ev.cs.ret_buf[0..1];
}

/// Two results, in `ret_buf` as ret1.
pub inline fn ret2(ev: *Eval, a: Value, b: Value) []const Value {
    ev.cs.ret_buf[0] = a;
    ev.cs.ret_buf[1] = b;
    return ev.cs.ret_buf[0..2];
}

/// Three results, in `ret_buf` as ret1.
pub inline fn ret3(ev: *Eval, a: Value, b: Value, c: Value) []const Value {
    ev.cs.ret_buf = .{ a, b, c };
    return ev.cs.ret_buf[0..3];
}

/// LuaL_typename of argument i, "no value" past the end.
pub fn arg_type(args: []const Value, i: usize) []const u8 {
    if (i >= args.len) return "no value";
    return value.type_name(args[i]);
}

/// LuaL_argerror at the line of the call.
pub fn arg_error(ev: *Eval, i: usize, name: []const u8, msg: []const u8) Error {
    @branchHint(.cold);
    return eval.rt_errorf(
        ev,
        eval.current_line(ev),
        "bad argument #{d} to '{s}' ({s})",
        .{ i + 1, name, msg },
    );
}

pub fn type_error(
    ev: *Eval,
    args: []const Value,
    i: usize,
    name: []const u8,
    want: []const u8,
) Error {
    @branchHint(.cold);
    const msg = try ev.arena.print("{s} expected, got {s}", .{ want, arg_type(args, i) });
    return arg_error(ev, i, name, msg);
}

pub fn check_table(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!TableId {
    const v = arg(args, i);
    if (v.kind != .table) return type_error(ev, args, i, name, "table");
    try eval.force_if_lazy(ev, v.u.t);
    return v.u.t;
}

/// LuaL_checkinteger.
pub fn check_int(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!i64 {
    const v = arg(args, i);
    if (eval.to_integer_strict(&ev.o, v)) |n| return n;
    if (value.to_number(&ev.o, v) != null) return arg_error(
        ev,
        i,
        name,
        "number has no integer representation",
    );
    return type_error(ev, args, i, name, "number");
}

pub fn opt_int(ev: *Eval, args: []const Value, i: usize, name: []const u8, def: i64) Error!i64 {
    if (arg(args, i).kind == .nil) return def;
    return check_int(ev, args, i, name);
}

/// LuaL_checklstring, a string or a number as text (in `buf`).
pub fn check_str(
    ev: *Eval,
    args: []const Value,
    i: usize,
    name: []const u8,
    buf: *[value.NUMBER_TEXT_MAX]u8,
) Error![]const u8 {
    const v = arg(args, i);
    switch (v.kind) {
        .string => return value.as_str(&ev.o, v),
        .int, .float => return value.basic_tostring(&ev.o, buf, v),
        else => return type_error(ev, args, i, name, "string"),
    }
}

pub fn builtin(ev: *Eval, name: []const u8, f: value.Builtin) Error!Value {
    return value.func_value(try ev.o.new_native(ev.arena, .{ .builtin = f, .name = name }));
}

pub fn set_fn(ev: *Eval, t: TableId, name: []const u8, f: value.Builtin) Error!void {
    try value.raw_set_str(&ev.o, ev.arena, t, name, try builtin(ev, name, f));
}

/// The output globals a script calls next to the base library.
pub const OUTPUT = [_]struct { []const u8, value.Builtin }{
    .{ "text", lib_text },
    .{ "print", lib_print },
};

/// The globals of the base library.
pub fn setup(ev: *Eval) Error!void {
    const g = try value.new_table(&ev.o, ev.arena, 0, .none);
    ev.globals = g;
    try value.raw_set_str(&ev.o, ev.arena, g, "_G", value.table_value(g));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        g,
        "_VERSION",
        try value.str_copy(&ev.o, ev.arena, "Lua 5.4"),
    );
    for (OUTPUT) |b| try set_fn(ev, g, b[0], b[1]);
    const base = [_]struct { []const u8, value.Builtin }{
        .{ "type", lib_type },
        .{ "tostring", lib_tostring },
        .{ "tonumber", lib_tonumber },
        .{ "select", lib_select },
        .{ "rawget", lib_rawget },
        .{ "rawset", lib_rawset },
        .{ "rawequal", lib_rawequal },
        .{ "rawlen", lib_rawlen },
        .{ "next", lib_next },
        .{ "pairs", lib_pairs },
        .{ "ipairs", lib_ipairs },
        .{ "error", lib_error },
        .{ "assert", lib_assert },
        .{ "pcall", lib_pcall },
        .{ "xpcall", xpcall.lib_xpcall },
        .{ "getmetatable", meta.lib_getmetatable },
        .{ "setmetatable", meta.lib_setmetatable },
    };
    for (base) |b| try set_fn(ev, g, b[0], b[1]);
    ev.next_fn = value.raw_get_str(&ev.o, g, "next");
    ev.try_fn = try builtin(ev, "try", lib_try);
    try value.raw_set_str(&ev.o, ev.arena, g, "try", ev.try_fn);
    ev.ipairs_step = try builtin(ev, "ipairs", ipairs_step);
    const console = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, g, "console", value.table_value(console));
    for ([_][]const u8{ "log", "info", "warn", "error", "debug" }) |k| try set_fn(
        ev,
        console,
        k,
        lib_log,
    );
    // The string library's functions come with the string library; its table and the string
    // metatable are here, as indexing a string needs them.
    ev.string_lib = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, g, "string", value.table_value(ev.string_lib));
    try meta.string_metatable(ev, ev.string_lib);
    for (&ev.type_names, 0..) |*name, k| {
        const kind: value.Kind = @fromBackingInt(@intCast(k));
        name.* = try value.str_copy(&ev.o, ev.arena, value.type_name(.{ .kind = kind }));
    }
    try json.setup(ev);
    try set_fn(ev, g, "collectgarbage", gc.lib_collectgarbage);
    try @import("lib_string.zig").setup(ev);
    try lib_table.setup(ev);
    try lib_math.setup(ev);
    try @import("coroutine.zig").setup(ev);
    try @import("debug_lib.zig").setup(ev);
    try @import("pattern.zig").setup(ev);
    try @import("load.zig").setup(ev);
}

/// The values shown and joined by spaces, out as one line of kind. The line is built above the end
/// of `ev.line_buf` and dropped after: a __tostring that prints builds its own line above this one.
fn show_line(ev: *Eval, args: []const Value, kind: host.Kind) Error!void {
    const start = ev.line_buf.items.len;
    defer ev.line_buf.shrinkRetainingCapacity(start);
    for (args, 0..) |v, i| {
        if (i > 0) try ev.line_buf.append(ev.arena, ' ');
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const s = try host.show(ev, v, &buf);
        try ev.line_buf.appendSlice(ev.arena, s);
    }
    try host.out(ev, kind, ev.line_buf.items[start..]);
}

fn lib_print(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try show_line(ev, args, .text);
    return &.{};
}

/// console.log, info, warn, error and debug: out kind 1 (the console stream).
fn lib_log(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try show_line(ev, args, .console);
    return &.{};
}

/// The values shown, out as one text output. One value, or values that each show as one line with
/// at most one text-like table (a tool result) among them: joined by spaces, as print joins them.
/// A shown value with a line break, or two text-like tables: joined by line breaks, so two results
/// never share a line. The separator is known only after the last show: each shown value goes
/// above the end of `ev.line_buf` after its length, then the values move down over the lengths.
fn lib_text(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len < 2) {
        if (args.len == 1) {
            try eval.force_value_lazy(ev, args[0]);
            if (value.is_soft_error(&ev.o, args[0])) return &.{};
        }
        try show_line(ev, args, .text);
        return &.{};
    }
    const LEN_BYTES = @sizeOf(usize);
    const start = ev.line_buf.items.len;
    defer ev.line_buf.shrinkRetainingCapacity(start);
    var text_tables: u32 = 0;
    var line_break = false;
    for (args) |v| {
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        const s = try host.show(ev, v, &buf);
        if (v.kind == .table and ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) {
            text_tables += 1;
        }
        if (std.mem.findScalar(u8, s, '\n') != null) line_break = true;
        const len: [LEN_BYTES]u8 = @bitCast(s.len);
        try ev.line_buf.appendSlice(ev.arena, &len);
        try ev.line_buf.appendSlice(ev.arena, s);
    }
    const separator: u8 = if (line_break or text_tables >= 2) '\n' else ' ';
    const line = ev.line_buf.items[start..];
    var from: usize = 0;
    var to: usize = 0;
    for (0..args.len) |i| {
        const n: usize = @bitCast(line[from..][0..LEN_BYTES].*);
        from += LEN_BYTES;
        if (i > 0) {
            line[to] = separator;
            to += 1;
        }
        // A length is longer than a separator: the moved bytes never pass the next length.
        assert(to < from);
        @memmove(line[to..][0..n], line[from..][0..n]);
        from += n;
        to += n;
    }
    assert(from == line.len);
    try host.out(ev, .text, line[0..to]);
    return &.{};
}

fn lib_tonumber(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = arg(args, 0);
    if (v.kind == .string and v.n > host.MIB) return eval.throw(ev, "number text limit");
    if (arg(args, 1).kind == .nil) {
        if (args.len == 0) return arg_error(ev, 0, "tonumber", "value expected");
        switch (v.kind) {
            .int, .float => return ret1(ev, v),
            .string => if (value.str_to_number(value.as_str(&ev.o, v))) |n| return ret1(ev, n),
            else => {},
        }
        return ret1(ev, NIL);
    }
    const base = try check_int(ev, args, 1, "tonumber");
    if (v.kind != .string) return type_error(ev, args, 0, "tonumber", "string");
    if (base < 2 or base > 36) return arg_error(ev, 1, "tonumber", "base out of range");
    return ret1(ev, int_in_base(value.as_str(&ev.o, v), @intCast(base)));
}

/// tonumber(s, base): an integer in base (2..36) with an optional '-', spaces around; wraps
/// past 64 bits in u64. nil when s is not one.
fn int_in_base(text: []const u8, base: u8) Value {
    assert(base >= 2 and base <= 36);
    var s = std.mem.trim(u8, text, " \t\n\r\x0c\x0b");
    var neg = false;
    if (s.len > 0 and s[0] == '-') {
        neg = true;
        s = s[1..];
    }
    if (s.len == 0) return NIL;
    var n: u64 = 0;
    for (s) |c| {
        const d: u8 = switch (c) {
            '0'...'9' => c - '0',
            'a'...'z' => c - 'a' + 10,
            'A'...'Z' => c - 'A' + 10,
            else => return NIL,
        };
        if (d >= base) return NIL;
        n = n *% base +% d;
    }
    const r: i64 = @bitCast(n);
    return value.int_value(if (neg) -%r else r);
}

fn lib_type(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len == 0) return arg_error(ev, 0, "type", "value expected");
    return ret1(ev, ev.type_names[@backingInt(args[0].kind)]);
}

fn lib_tostring(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len == 0) return arg_error(ev, 0, "tostring", "value expected");
    return ret1(ev, try meta.tostring_meta(ev, args[0]));
}

fn lib_select(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = arg(args, 0);
    if (a.kind == .string and std.mem.eql(u8, value.as_str(&ev.o, a), "#")) {
        return ret1(ev, value.int_value(@intCast(args.len -| 1)));
    }
    var n = try check_int(ev, args, 0, "select");
    const rest: i64 = @intCast(args.len -| 1);
    if (n < 0) {
        n = rest + n;
        if (n < 0) return arg_error(ev, 0, "select", "index out of range");
        return args[@intCast(1 + n)..];
    }
    if (n == 0) return arg_error(ev, 0, "select", "index out of range");
    if (n > rest) return &.{};
    return args[@intCast(n)..];
}

fn lib_rawget(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = try check_table(ev, args, 0, "rawget");
    return ret1(ev, value.raw_get(&ev.o, t, arg(args, 1)));
}

fn lib_rawset(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = try check_table(ev, args, 0, "rawset");
    const k = arg(args, 1);
    if (k.kind == .nil) return eval.rt_error(ev, eval.current_line(ev), "table index is nil");
    if (k.kind == .float and std.math.isNan(k.u.f)) return eval.rt_error(
        ev,
        eval.current_line(ev),
        "table index is NaN",
    );
    try value.raw_set(&ev.o, ev.arena, t, k, arg(args, 2));
    return ret1(ev, args[0]);
}

fn lib_rawequal(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return ret1(ev, value.bool_value(value.raw_equal(&ev.o, arg(args, 0), arg(args, 1))));
}

fn lib_rawlen(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = arg(args, 0);
    switch (v.kind) {
        .table => {
            try eval.force_if_lazy(ev, v.u.t);
            return ret1(ev, value.int_value(value.raw_len(&ev.o, v.u.t)));
        },
        .string => return ret1(ev, value.int_value(v.n)),
        else => return arg_error(ev, 0, "rawlen", "table or string expected"),
    }
}

/// next(t, k). Its name in errors is the name it is called by ("for
/// iterator" in a generic for).
fn lib_next(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const t = try check_table(
        ev,
        args,
        0,
        ev.o.natives.items(.name)[ev.o.native_index(@backingInt(f))],
    );
    const n = value.table_next(&ev.o, t, arg(args, 1)) orelse
        return eval.rt_error(ev, eval.current_line(ev), "invalid key to 'next'");
    if (n.k.kind == .nil) return ret1(ev, NIL);
    return ret2(ev, n.k, n.v);
}

fn lib_pairs(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len == 0) return arg_error(ev, 0, "pairs", "value expected");
    if (args[0].kind == .table) try eval.force_if_lazy(ev, args[0].u.t);
    if (try meta.pairs_meta(ev, args[0])) |r| return r;
    return ret3(ev, ev.next_fn, args[0], NIL);
}

/// Whether `t[i]` is a row of a collection. `xs[N]` reads it; ipairs reads only a list, which is
/// `xs.rows`.
fn is_row(ev: *Eval, t: Value, i: i64) bool {
    if (t.kind != .table or ev.o.tables.items(.meta)[@backingInt(t.u.t)] != .text) return false;
    return value.raw_get(&ev.o, t.u.t, value.int_value(i)).kind == .nil and
        value.raw_get_str(&ev.o, t.u.t, "items").kind != .table and
        value.raw_get_str(&ev.o, t.u.t, "rows").kind == .table;
}

/// T[i + 1] through __index.
fn ipairs_step(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = arg(args, 0);
    const i = (eval.to_integer_strict(&ev.o, arg(args, 1)) orelse 0) +% 1;
    const v = try eval.index_value(ev, t, value.int_value(i), null);
    if (v.kind == .nil or is_row(ev, t, i)) return ret1(ev, NIL);
    return ret2(ev, value.int_value(i), v);
}

/// ipairs over an iterator function: i, v of what it yields. State: the function, the count.
fn ipairs_fn_step(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    const state = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    // The native iterator stands for the callback at line 1851 of the prelude. With no prelude,
    // the step stands for the loop's own call: error(msg, 2) gets the loop line.
    const r = if (ev.prelude_sites)
        try eval.call_function_at_prelude(ev, state[0].u.func, &.{}, 1851)
    else loop: {
        ev.lua_call = ev.builtin_lua;
        break :loop try eval.call_function(ev, state[0].u.func, &.{});
    };
    const v = if (r.len > 0) r[0] else NIL;
    if (v.kind == .nil) return ret1(ev, NIL);
    // resolved again: the call may have added functions
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    vals[1].u.i += 1;
    return ret2(ev, vals[1], v);
}

pub const IPAIRS_TEXT_ERROR =
    "ipairs got text, not a table: NAME{...} returns text; loop with for l in " ++
    "string.lines(s) do ... end, or take NAME(args,{structured=true}).items";

fn lib_ipairs(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = arg(args, 0);
    switch (t.kind) {
        .nil => {
            const e = eval.throw_at_caller(
                ev,
                "ipairs got nil: the value or field to loop over is missing",
            );
            // After the error: the note belongs to its message.
            try origin.call_arg(ev, "ipairs", 0, t);
            return e;
        },
        .string => return eval.throw_at_caller(
            ev,
            IPAIRS_TEXT_ERROR,
        ),
        .function => {
            const step = try builtin(ev, "for iterator", ipairs_fn_step);
            const vals = try ev.arena.alloc(Value, 2);
            vals[0] = t;
            vals[1] = value.int_value(0);
            ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(step.u.func))] = vals;
            return ret1(ev, step);
        },
        else => return ret3(ev, ev.ipairs_step, t, value.int_value(0)),
    }
}

/// error(msg, level). Level 1: where error was called; 2: where that function was
/// called, no position when a built-in (pcall) or the host (the main chunk) called it (Lua 5.4
/// manual §6.1 error, luaL_where).
fn lib_error(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var v = arg(args, 0);
    const level = try opt_int(ev, args, 1, "error", 1);
    if (v.kind == .string and level > 0) {
        const s = ev.cs.frames.slice();
        const n: i64 = @intCast(s.len);
        var at = n - level;
        var pos = at >= 1;
        if (level == 1) pos = n >= 1;
        if (level == 2) {
            // a tail-called function's caller has no frame in Lua: level 2 is the caller of
            // the first not tail-called one
            var i = n - 1;
            while (i >= 1 and s.items(.tail)[@intCast(i)]) i -= 1;
            at = i - 1;
            pos = i >= 1 and s.items(.from_lua)[@intCast(i)];
            if (i >= 0) {
                const site = s.items(.prelude_caller_line)[@intCast(i)];
                if (site > 0) {
                    v = try eval.str_at_prelude(ev, site, value.as_str(&ev.o, v));
                    pos = false;
                }
            }
        }
        if (pos) {
            assert(at >= 0 and at < n);
            v = try eval.str_at_frame(ev, @intCast(at), value.as_str(&ev.o, v));
        }
    }
    ev.err = v;
    return error.LuaError;
}

/// LuaB_assert calls luaB_error at level 1, so a string message
/// gets the caller's position.
fn lib_assert(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len == 0) return arg_error(ev, 0, "assert", "value expected");
    if (value.truthy(args[0])) return args;
    if (args.len < 2) return eval.rt_error(ev, eval.current_line(ev), "assertion failed!");
    const msg = args[1];
    if (msg.kind == .string) return eval.rt_error(
        ev,
        eval.current_line(ev),
        value.as_str(&ev.o, msg),
    );
    ev.err = msg;
    return error.LuaError;
}

/// pcall(f, ...). The frames and the depth go back by the callee's defers.
fn lib_pcall(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const fv = arg(args, 0);
    const target = try meta.call_target(ev, fv, if (args.len > 0) args[1..] else args) orelse
        return type_error(ev, args, 0, "pcall", "function");
    const nframes = ev.cs.frames.len;
    const depth = ev.depth;
    const tbase = ev.cs.tbc.items.len;
    const lazy_mark = ev.lazy_created;
    ev.protected += 1;
    const r = pcall_body(ev, target, lazy_mark) catch |e| {
        ev.protected -= 1;
        // the engine's own limits are not Lua errors
        if (e != error.LuaError or ev.unsupported) return e;
        try eval.check_stop(ev, 0);
        assert(ev.cs.frames.len == nframes);
        assert(ev.depth == depth);
        var err = ev.err;
        ev.err = NIL;
        if (ev.cs.tbc.items.len > tbase) {
            err = (try close.tbc_close(ev, tbase, err, true)).err;
            if (ev.unsupported) return error.LuaError;
            ev.err = NIL;
        }
        return ret2(ev, value.FALSE, err);
    };
    ev.protected -= 1;
    try eval.check_stop(ev, 0);
    const out = try eval.vals_result(ev, r.len + 1);
    // r may be above the value stack's top too: @memmove takes the overlap
    @memmove(out[1..], r);
    out[0] = value.TRUE;
    return out;
}

fn pcall_body(ev: *Eval, target: meta.Target, lazy_mark: u32) Error![]const Value {
    const r = try eval.call_function(ev, target.f, target.args);
    if (ev.lazy_created > lazy_mark) {
        const saved = try ev.arena.dupe(Value, r);
        if (ev.on_force_values) |force_vals| {
            try force_vals(ev, saved);
        } else {
            try eval.force_all_lazy(ev);
        }
        return saved;
    }
    return r;
}

/// The global `try`. A call site `try(expr)` does not call it: it runs the expression as a
/// protected one (eval.zig `try_region`) while the global holds this function. A call that
/// reaches it has its values already (`local t = try; t(v)`): one value gives what a
/// `try(expr)` that did not fail gives; no value, or more than one, is an error, because
/// `try(f, x)` would run nothing.
fn lib_try(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len != 1) return eval.throw(
        ev,
        "try(expr) takes one expression: try(f(x)), not try(f, x); pcall(f, x) calls a function",
    );
    return ret1(ev, try eval.try_value(ev, args[0]));
}

const testing = std.testing;

/// as_result(s): a text-like table whose text is s (codemode's text result).
fn test_as_result(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const t = try value.new_table(&ev.o, ev.arena, 0, .text);
    try value.raw_set_str(&ev.o, ev.arena, t, "text", arg(args, 0));
    ev.o.tables.items(.mt)[@backingInt(t)] = ev.string_mt;
    return ret1(ev, value.table_value(t));
}

fn test_setup(ev: *Eval) Error!void {
    try set_fn(ev, ev.globals, "as_result", test_as_result);
}

test "text joins one-line values by spaces, and lines or two text-like tables by line breaks" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: host.WriterHost = .{ .text = &out.writer, .console = &out.writer, .err = &out.writer };
    _ = try @import("engine.zig").run(testing.allocator, w.host(),
        \\text("a", 1, true)
        \\text("hdr:", "l1\nl2")
        \\local one, two = as_result("one"), as_result("two")
        \\text(one, two)
        \\text("path:", one, 2)
        \\text(one, "x", two)
        \\text("hdr:", as_result("l1\nl2"))
        \\text(one)
        \\text()
        \\text("", "")
        \\text(setmetatable({}, { __tostring = function() print("shown") return "x" end }), "y")
        \\print("a", "l1\nl2")
        \\print(one, two)
        \\
    , .{ .setup = test_setup });
    try testing.expectEqualStrings(
        \\a 1 true
        \\hdr:
        \\l1
        \\l2
        \\one
        \\two
        \\path: one 2
        \\one
        \\x
        \\two
        \\hdr:
        \\l1
        \\l2
        \\one
        \\
        \\ 
        \\shown
        \\x y
        \\a l1
        \\l2
        \\one two
        \\
    , out.written());
}
