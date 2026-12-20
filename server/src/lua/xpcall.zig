//! xpcall (lbaselib.c luaB_xpcall): pcall
//! with a message handler. Stock Lua calls the handler where the error is raised, before the
//! stack unwinds. Here the failing Lua function calls it before its frame goes
//! (eval.call_function), so the handler sees that function and its callers; the `<close>`
//! variables close after it. An error no Lua function raised (xpcall(error, h)) gets the
//! handler after the unwinding.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const meta = @import("meta.zig");
const close = @import("close.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

/// LUAI_MAXCCALLS / 10 * 11: a handler that keeps failing ends as "error in error handling".
pub const MSGH_TRIES = 220;
/// The call depth a handler gets: nearer call_depth_max it runs after the unwinding.
pub const MSGH_ROOM = 20;

/// The handler of one xpcall in progress (`Eval.msgh`).
pub const Msgh = struct {
    h: Value,
    /// Eval.protected inside that xpcall: an inner pcall catches its own errors.
    level: u32,
    running: bool = false,
    /// The handler ran for the error src and gave out.
    done: bool = false,
    src: Value = NIL,
    out: Value = NIL,
};

pub fn lib_xpcall(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const h = lib.arg(args, 1);
    if (h.kind != .function) return lib.type_error(ev, args, 1, "xpcall", "function");
    assert(args.len >= 2);
    const fv = args[0];
    const target = try meta.call_target(ev, fv, args[2..]);
    const tbase = ev.cs.tbc.items.len;
    const lazy_mark = ev.lazy_created;
    ev.protected += 1;
    try ev.msgh.append(ev.arena, .{ .h = h, .level = ev.protected });
    var e = NIL;
    var r: ?[]const Value = null;
    if (xpcall_body(ev, target, fv, lazy_mark)) |x| {
        r = x;
    } else |x| {
        if (x != error.LuaError) return x;
        if (!ev.unsupported) {
            e = ev.err;
            ev.err = NIL;
            // the <close> variables close under this handler
            if (ev.cs.tbc.items.len > tbase) {
                e = (try close.tbc_close(ev, tbase, e, true)).err;
                ev.err = NIL;
            }
        }
    }
    ev.protected -= 1;
    const m = ev.msgh.pop().?;
    if (ev.unsupported) return error.LuaError; // the engine's own limits are not Lua errors
    try eval.check_stop(ev, 0);
    if (r) |vals| {
        const out = try eval.vals_result(ev, vals.len + 1);
        // vals may be above the value stack's top too: @memmove takes the overlap
        @memmove(out[1..], vals);
        out[0] = value.TRUE;
        return out;
    }
    if (m.done and same_value(e, m.src)) return lib.ret2(ev, value.FALSE, m.out);
    const v = try msgh_call(ev, h, e);
    return lib.ret2(ev, value.FALSE, v);
}

fn xpcall_body(
    ev: *Eval,
    target: ?meta.Target,
    fv: Value,
    lazy_mark: u32,
) Error![]const Value {
    const vals = try call(ev, target, fv);
    if (ev.lazy_created > lazy_mark) {
        const saved = try ev.arena.dupe(Value, vals);
        if (ev.on_force_values) |force_vals| {
            try force_vals(ev, saved);
        } else {
            try eval.force_all_lazy(ev);
        }
        return saved;
    }
    return vals;
}

fn call(ev: *Eval, target: ?meta.Target, fv: Value) Error![]const Value {
    const t = target orelse {
        // from C: no position
        return eval.throw(
            ev,
            try ev.arena.print("attempt to call a {s} value", .{value.type_name(fv)}),
        );
    };
    return eval.call_function(ev, t.f, t.args);
}

/// A Lua function failed (eval.call_function): the innermost xpcall's handler runs now, while
/// the frames are there, when that xpcall catches this error (no pcall in between).
pub fn msgh_raise(ev: *Eval) Error!void {
    assert(ev.msgh.items.len > 0);
    const i = ev.msgh.items.len - 1;
    const m = ev.msgh.items[i];
    if (m.running or (m.done and same_value(ev.err, m.src)) or m.level != ev.protected) return;
    if (ev.unsupported or ev.depth > eval.CALL_DEPTH_MAX - MSGH_ROOM) return;
    const e = ev.err;
    ev.err = NIL;
    ev.msgh.items[i].running = true;
    const out = msgh_call(ev, m.h, e) catch |x| {
        ev.msgh.items[i].running = false;
        return x;
    };
    ev.msgh.items[i].running = false;
    ev.err = e;
    ev.msgh.items[i].done = true;
    ev.msgh.items[i].src = e;
    ev.msgh.items[i].out = out;
}

/// The handler's first result for error e; a failing handler gets its own error, as stock
/// calls it again. Raises only the engine's own limits.
fn msgh_call(ev: *Eval, h: Value, e0: Value) Error!Value {
    ev.protected += 1;
    defer ev.protected -= 1;
    var e = e0;
    for (0..MSGH_TRIES) |_| {
        const tbase = ev.cs.tbc.items.len;
        const args = [1]Value{e};
        if (eval.call_value(ev, h, &args)) |r| {
            return if (r.len > 0) r[0] else NIL;
        } else |x| {
            if (x != error.LuaError or ev.unsupported) return x;
        }
        e = ev.err;
        ev.err = NIL;
        if (ev.cs.tbc.items.len > tbase) {
            e = (try close.tbc_close(ev, tbase, e, true)).err;
            if (ev.unsupported) return error.LuaError;
            ev.err = NIL;
        }
    }
    return value.str_copy(&ev.o, ev.arena, "error in error handling");
}

/// The same value, not only an equal one: the error the handler saw.
fn same_value(a: Value, b: Value) bool {
    if (a.kind != b.kind or a.n != b.n) return false;
    return switch (a.kind) {
        .nil => true,
        .bool => a.u.b == b.u.b,
        .int, .float => a.u.i == b.u.i,
        .string => a.u.s == b.u.s,
        .table => a.u.t == b.u.t,
        .function => a.u.func == b.u.func,
        .thread => a.u.co == b.u.co,
        .pending => false,
    };
}
