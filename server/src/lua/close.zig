//! To-be-closed variables (Lua 5.4 manual §3.3.8). `CallStack.tbc` holds the values of the `<close>` variables and
//! of the generic-for closing values in scope, in declaration order (one list per coroutine). A
//! block that ends normally (its end, break, return, goto out) closes the values it declared,
//! last first, with a nil error (tbc_leave). An error does not close at the block: the code that
//! catches it closes with the error object, as lua_pcall does (pcall, xpcall, the run's end).
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const eval_ast = @import("eval_ast.zig");
const meta = @import("meta.zig");

const Eval = eval.Eval;
const Value = value.Value;
const NodeId = eval_ast.NodeId;
const Error = value.Error;
const NIL = value.NIL;

/// The index of a generic for's closing value in its explist values.
pub const FOR_CLOSING = 3;

pub fn tbc_push(ev: *Eval, v: Value, name: []const u8, line: i32) Error!void {
    if (!value.truthy(v)) return; // nil and false are not closed
    if (meta.metamethod(ev, v, .close).kind == .nil) {
        return eval.rt_errorf(ev, line, "variable '{s}' got a non-closable value", .{name});
    }
    try ev.cs.tbc.append(ev.arena, v);
}

pub const Closed = struct { err: Value, failed: bool };

/// lfunc.c luaF_close: each value above base, last first, gets __close(value, error) (error
/// nil while failed is false); an error in one replaces the error the next ones get.
pub fn tbc_close(ev: *Eval, base: usize, err: Value, failed: bool) Error!Closed {
    assert(base <= ev.cs.tbc.items.len);
    var out: Closed = .{ .err = err, .failed = failed };
    // Bounded: each pass pops one value.
    while (ev.cs.tbc.items.len > base) {
        const v = ev.cs.tbc.pop().?;
        if (ev.unsupported) continue;
        const h = meta.metamethod(ev, v, .close);
        if (h.kind == .nil) {
            const e = eval.rt_error(ev, eval.current_line(ev), "attempt to call a nil value (metamethod 'close')");
            if (e != error.LuaError) return e;
            out = .{ .err = ev.err, .failed = true };
            continue;
        }
        const args = [2]Value{ v, if (out.failed) out.err else NIL };
        if (eval.call_value(ev, h, &args)) |_| {} else |e| {
            if (e != error.LuaError) return e;
            out = .{ .err = ev.err, .failed = true };
        }
    }
    return out;
}

/// A backward goto from list[at] to the label list[label] (manual §3.3.4) leaves the scope of
/// the locals declared between them: their `<close>` values close. A `<close>` local is
/// constant, so its slot still holds the value tbc_push took (nil and false were not pushed).
pub fn tbc_goto(ev: *Eval, list: []const NodeId, label: usize, at: usize) Error!void {
    assert(label < at);
    const c = ev.cur();
    const kinds = c.nodes.items(.kind);
    const vars = c.tree.vars.items;
    var n: usize = 0;
    for (list[label + 1 .. at]) |s| {
        if (kinds[s] != .local_decl) continue;
        for (eval_ast.kids(c, eval_ast.field(c, s, .vars))) |v| {
            const lv = &vars[v];
            if (lv.attrib != .close) continue;
            if (value.truthy(eval.get_local(ev, lv))) n += 1;
        }
    }
    return tbc_close_last(ev, n);
}

/// Closes the last n values of the list (a backward goto's), as a block's normal end does.
pub fn tbc_close_last(ev: *Eval, n: usize) Error!void {
    if (n == 0) return;
    assert(n <= ev.cs.tbc.items.len);
    const r = try tbc_close(ev, ev.cs.tbc.items.len - n, NIL, false);
    if (ev.unsupported) return error.LuaError;
    if (r.failed) {
        ev.err = r.err;
        return error.LuaError;
    }
}

/// A block's normal end with values to close above base: a close error is the block's error.
pub fn tbc_leave(ev: *Eval, base: usize, flow: eval.Flow) Error!eval.Flow {
    // A builtin's results may be its ret_buf, which a __close call reuses.
    const ret = if (flow == .ret) try ev.arena.dupe(Value, ev.ret) else ev.ret;
    const r = try tbc_close(ev, base, NIL, false);
    if (ev.unsupported) return error.LuaError;
    if (r.failed) {
        ev.err = r.err;
        return error.LuaError;
    }
    ev.ret = ret;
    return flow;
}

/// The run's end: the main chunk's values, with its error (ev.err) when it failed.
pub fn tbc_end(ev: *Eval, ret: []const Value, failed: bool) Error![]const Value {
    if (ev.cs.tbc.items.len == 0) {
        if (failed) return error.LuaError;
        return ret;
    }
    const saved = try ev.arena.dupe(Value, ret);
    const r = try tbc_close(ev, 0, ev.err, failed);
    if (ev.unsupported) return error.LuaError;
    if (r.failed) {
        ev.err = r.err;
        return error.LuaError;
    }
    return saved;
}
