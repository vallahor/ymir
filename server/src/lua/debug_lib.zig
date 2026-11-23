//! The debug library subset (Lua 5.4 manual §6.10). Levels count the Lua functions of the running
//! coroutine (its call stack): level 1 is the function that calls debug.*, the main chunk the last.
//! Library functions take no level, except level 0 (the debug function itself).
//! - traceback([thread,] [msg [, level]]): stock Lua's text; a frame is named as stock names it
//!   (a global function 'name', then the call's local/upvalue/global/field/method name, else
//!   main chunk or function <src:line>); the library functions in between are not listed; the
//!   main coroutine's last line is "[C]: in ?" (the host's call).
//! - getinfo([thread,] f [, what]): options S l u n r t f L; activelines (L) holds every line of
//!   the function's span.
//! - getlocal([thread,] f, n): a function's parameter names; at a level its parameters and
//!   varargs (n < 0), not the other locals (nil).
//! - sethook sets no hook; gethook gives nil.
//! Another coroutine than the running one: a suspended one shows its frames; a dead, normal or
//! unstarted one has none here.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const eval_ast = @import("eval_ast.zig");
const lib = @import("lib.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const TableId = value.TableId;
const Error = value.Error;
const NIL = value.NIL;
const CallStack = eval.CallStack;

/// lauxlib.c LEVELS1: the first levels a long traceback shows.
const TRACE_HEAD = 10;
/// LEVELS2: and the last.
const TRACE_TAIL = 11;
const GETINFO_OPTIONS = "SlnrutfL";
const SCRIPT_ID = "[string \"codemode\"]";

pub fn setup(ev: *Eval) Error!void {
    const d = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "debug", value.table_value(d));
    try lib.set_fn(ev, d, "traceback", lib_traceback);
    try lib.set_fn(ev, d, "getinfo", lib_getinfo);
    try lib.set_fn(ev, d, "getlocal", lib_getlocal);
    try lib.set_fn(ev, d, "sethook", lib_sethook);
    try lib.set_fn(ev, d, "gethook", lib_gethook);
}

/// A thread's stack as the debug functions see it: the frames stock Lua has, as indices into
/// the call stack (the running one's, or a suspended coroutine's saved one). Valid while no
/// coroutine is made (the saved stacks live in the coroutine list): a View lives within one
/// debug call, in which nothing makes a coroutine (skill rule 4).
const View = struct {
    cs: *const CallStack,
    /// Visible frames, the main chunk (or the body) first.
    frames: []const u32,
    /// Another coroutine than the running one.
    other: bool,
};

/// The leading thread argument: the arguments after it and that thread's stack.
fn debug_thread(ev: *Eval, args: []const Value, rest: *[]const Value) Error!View {
    rest.* = args;
    var cs: *const CallStack = &ev.cs;
    var other = false;
    var has_frames = true;
    if (args.len > 0 and args[0].kind == .thread) {
        const running = if (ev.co.running != .none) ev.co.running else ev.co.main;
        const id = args[0].u.co;
        if (id != running) {
            other = true;
            const i = @backingInt(id);
            const s = ev.co.list.slice();
            has_frames = s.items(.status)[i] == .suspended and s.items(.lane)[i] != .none;
            cs = &s.items(.saved)[i].cs;
        }
        rest.* = args[1..];
    }
    if (!has_frames) return .{ .cs = cs, .frames = &.{}, .other = other };
    return .{ .cs = cs, .frames = try visible(ev, cs), .other = other };
}

/// The frames stock Lua has: a function that made a tail call (return f()) keeps its frame
/// here, not there.
fn visible(ev: *Eval, cs: *const CallStack) Error![]const u32 {
    const tail = cs.frames.items(.tail);
    const out = try ev.arena.alloc(u32, tail.len);
    var n: usize = 0;
    for (0..tail.len) |i| {
        if (i + 1 < tail.len and tail[i + 1]) continue;
        out[n] = @intCast(i);
        n += 1;
    }
    // the top frame made no tail call yet: it is always visible
    if (tail.len > 0) assert(n > 0);
    return out[0..n];
}

/// The position in view.frames of the frame at level (1: the caller of the debug function, or
/// another thread's top function), or null.
fn level_frame(view: View, level: i64) ?usize {
    const n: i64 = @intCast(view.frames.len);
    if (level < 1 or level > n) return null;
    const at: usize = @intCast(n - level);
    assert(at < view.frames.len);
    return at;
}

fn frame_line(cs: *const CallStack, k: u32) i32 {
    if (k == @backingInt(cs.top)) return cs.line;
    return cs.frames.items(.line)[k];
}

fn code_of(ev: *const Eval, f: FuncId) *const eval_ast.Code {
    return &ev.codes.items[@backingInt(ev.o.funcs.items(.code)[@backingInt(f)])];
}

fn is_main(ev: *const Eval, f: FuncId) bool {
    return ev.o.funcs.items(.proto)[@backingInt(f)] == code_of(ev, f).tree.main;
}

fn proto(ev: *const Eval, f: FuncId) *const eval_ast.Proto {
    return eval_ast.proto_of(code_of(ev, f), ev.o.funcs.items(.proto)[@backingInt(f)]);
}

const Source = struct { source: []const u8, short: []const u8 };

/// The chunk's source as debug.getinfo gives it, and its id in messages.
fn func_source(ev: *const Eval, f: FuncId) Source {
    const c = code_of(ev, f);
    if (c.chunk.len > 0) return .{ .source = c.source, .short = c.chunk };
    return .{ .source = "codemode", .short = SCRIPT_ID };
}

/// The global name of f (pushglobalfuncname over _G), or "".
fn global_name(ev: *const Eval, f: FuncId) []const u8 {
    const g = @backingInt(ev.globals);
    const keys = ev.o.tables.items(.keys)[g].items;
    const vals = ev.o.tables.items(.vals)[g].items;
    for (keys, vals) |k, v| {
        if (k.kind == .string and v.kind == .function and v.u.func == f) return value.as_str(
            &ev.o,
            k,
        );
    }
    return "";
}

const CallName = struct { name: []const u8 = "", what: []const u8 = "" };

/// The name the call gave the function of view.frames[at] (getfuncname), or none.
fn call_name(ev: *const Eval, view: View, at: usize) CallName {
    assert(at < view.frames.len);
    const s = view.cs.frames.slice();
    const k = view.frames[at];
    const site = s.items(.site)[k];
    // a tail call's caller is gone (getfuncname)
    if (site == 0 or at == 0 or s.items(.tail)[k]) return .{};
    const c = code_of(ev, s.items(.func)[view.frames[at - 1]]);
    const kinds = c.nodes.items(.kind);
    if (kinds[site] == .method_call) return .{
        .name = eval_ast.name_text(c, eval_ast.field(c, site, .name)),
        .what = "method",
    };
    const callee = c.nodes.items(.data)[site].lhs;
    switch (kinds[callee]) {
        .local => return .{
            .name = eval_ast.name_text(c, c.nodes.items(.data)[callee].rhs),
            .what = "local",
        },
        .upvalue => return .{
            .name = eval_ast.name_text(c, c.nodes.items(.data)[callee].rhs),
            .what = "upvalue",
        },
        .global => return .{
            .name = eval_ast.name_text(c, c.nodes.items(.data)[callee].rhs),
            .what = "global",
        },
        .index => {
            const b = c.nodes.items(.data)[callee].rhs;
            if (kinds[b] == .string) return .{
                .name = eval_ast.str_text(c, @intCast(c.nodes.items(.data)[b].lhs)),
                .what = "field",
            };
        },
        else => {},
    }
    return .{};
}

fn lib_traceback(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: []const Value = undefined;
    const view = try debug_thread(ev, args, &a);
    const msg = lib.arg(a, 0);
    switch (msg.kind) {
        .nil, .string, .int, .float => {},
        else => return lib.ret1(ev, msg),
    }
    // another thread starts at level 0 (lauxlib.c: its top function, or the yield it waits in)
    const level = try lib.opt_int(ev, a, 1, "traceback", if (view.other) 0 else 1);
    var b: std.ArrayList(u8) = .empty;
    if (msg.kind != .nil) {
        var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
        try b.appendSlice(ev.arena, value.basic_tostring(&ev.o, &buf, msg));
        try b.append(ev.arena, '\n');
    }
    try b.appendSlice(ev.arena, "stack traceback:");
    var lines: std.ArrayList([]const u8) = .empty;
    const n: i64 = @intCast(view.frames.len);
    var top: i64 = n - @max(level, 1);
    if (view.other) {
        top = n - 1 - @max(level - 1, 0);
        if (level == 0 and n > 0) try lines.append(ev.arena, "[C]: in function 'coroutine.yield'");
    } else if (level == 0) {
        try lines.append(ev.arena, "[C]: in function 'debug.traceback'");
    }
    assert(top < n);
    var i = top;
    while (i >= 0) : (i -= 1) {
        const at: usize = @intCast(i);
        const k = view.frames[at];
        const func = view.cs.frames.items(.func)[k];
        const short = func_source(ev, func).short;
        const g = global_name(ev, func);
        const name = call_name(ev, view, at);
        const what = if (g.len > 0)
            try ev.arena.print("function '{s}'", .{g})
        else if (name.what.len > 0)
            try ev.arena.print("{s} '{s}'", .{ name.what, name.name })
        else if (is_main(ev, func))
            "main chunk"
        else
            try ev.arena.print("function <{s}:{d}>", .{ short, proto(ev, func).line });
        const tail = if (view.cs.frames.items(.tail)[k]) "\n\t(...tail calls...)" else "";
        try lines.append(
            ev.arena,
            try ev.arena.print(
                "{s}:{d}: in {s}{s}",
                .{ short, frame_line(view.cs, k), what, tail },
            ),
        );
    }
    // a coroutine's stack ends with its body; the main one with the host's call
    if (!view.other and ev.co.running == .none) try lines.append(ev.arena, "[C]: in ?");
    const total = lines.items.len;
    const long = total > TRACE_HEAD + TRACE_TAIL + 1;
    for (lines.items, 0..) |l, j| {
        if (long and j >= TRACE_HEAD and j < total - TRACE_TAIL) {
            // lauxlib.c counts one level fewer than it skips
            if (j == TRACE_HEAD) {
                const skip = try ev.arena.print(
                    "\n\t...\t(skipping {d} levels)",
                    .{total - TRACE_HEAD - TRACE_TAIL - 1},
                );
                try b.appendSlice(ev.arena, skip);
            }
            continue;
        }
        try b.appendSlice(ev.arena, "\n\t");
        try b.appendSlice(ev.arena, l);
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, b.items));
}

fn set_str(ev: *Eval, t: TableId, k: []const u8, s: []const u8) Error!void {
    try value.raw_set_str(&ev.o, ev.arena, t, k, try value.str_copy(&ev.o, ev.arena, s));
}

fn set(ev: *Eval, t: TableId, k: []const u8, v: Value) Error!void {
    try value.raw_set_str(&ev.o, ev.arena, t, k, v);
}

fn lib_getinfo(ev: *Eval, args: []const Value, self: FuncId) Error![]const Value {
    var a: []const Value = undefined;
    const view = try debug_thread(ev, args, &a);
    var what: []const u8 = "flnSrtu";
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    if (lib.arg(a, 1).kind != .nil) what = try lib.check_str(ev, a, 1, "getinfo", &buf);
    if (std.mem.startsWith(u8, what, ">")) return lib.arg_error(
        ev,
        1,
        "getinfo",
        "invalid option '>'",
    );
    for (what) |ch| {
        if (std.mem.findScalar(u8, GETINFO_OPTIONS, ch) == null) return lib.arg_error(
            ev,
            1,
            "getinfo",
            "invalid option",
        );
    }
    // copied: the option text may be a string the table's keys below move
    what = try ev.arena.dupe(u8, what);
    var f: FuncId = undefined;
    var at: ?usize = null;
    const v = lib.arg(a, 0);
    switch (v.kind) {
        .function => f = v.u.func,
        .int, .float => {
            const level = eval.to_integer_strict(&ev.o, v) orelse
                return lib.type_error(ev, a, 0, "getinfo", "function or level");
            if (level == 0 and (!view.other or view.frames.len > 0)) {
                // getinfo itself, or the yield another thread waits in: a library function
                f = self;
            } else {
                at = level_frame(view, level) orelse return lib.ret1(ev, NIL);
                f = view.cs.frames.items(.func)[view.frames[at.?]];
            }
        },
        else => return lib.arg_error(ev, 0, "getinfo", "function or level expected"),
    }
    const k: ?u32 = if (at) |p| view.frames[p] else null;
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    const lua = ev.o.funcs.items(.proto)[@backingInt(f)] != 0;
    for (what) |ch| switch (ch) {
        'S' => {
            if (!lua) {
                try set_str(ev, t, "source", "=[C]");
                try set_str(ev, t, "short_src", "[C]");
                try set_str(ev, t, "what", "C");
                try set(ev, t, "linedefined", value.int_value(-1));
                try set(ev, t, "lastlinedefined", value.int_value(-1));
                continue;
            }
            const src = func_source(ev, f);
            const main = is_main(ev, f);
            const p = proto(ev, f);
            try set_str(ev, t, "source", src.source);
            try set_str(ev, t, "short_src", src.short);
            try set_str(ev, t, "what", if (main) "main" else "Lua");
            try set(ev, t, "linedefined", value.int_value(if (main) 0 else p.line));
            try set(ev, t, "lastlinedefined", value.int_value(if (main) 0 else p.last_line));
        },
        'l' => try set(
            ev,
            t,
            "currentline",
            value.int_value(if (k) |x| frame_line(view.cs, x) else -1),
        ),
        'u' => {
            const nups: i64 = if (lua) @intCast(
                ev.o.funcs.items(.upvals)[@backingInt(f)].len,
            ) else 0;
            const nparams: i64 = if (lua) proto(ev, f).params.len else 0;
            try set(ev, t, "nups", value.int_value(nups));
            try set(ev, t, "nparams", value.int_value(nparams));
            try set(
                ev,
                t,
                "isvararg",
                value.bool_value(!lua or proto(ev, f).vararg or is_main(ev, f)),
            );
        },
        'n' => {
            const name: CallName = if (at) |p| call_name(ev, view, p) else .{};
            if (name.what.len > 0) try set_str(ev, t, "name", name.name);
            try set_str(ev, t, "namewhat", name.what);
        },
        'r' => {
            try set(ev, t, "ftransfer", value.int_value(0));
            try set(ev, t, "ntransfer", value.int_value(0));
        },
        't' => try set(
            ev,
            t,
            "istailcall",
            value.bool_value(if (k) |x| view.cs.frames.items(.tail)[x] else false),
        ),
        'f' => try set(ev, t, "func", value.func_value(f)),
        'L' => {
            if (!lua) continue;
            // every line of the function's span: a superset of stock's lines with code
            const p = proto(ev, f);
            var first: i64 = p.line + 1; // the function's own line is not one of its body's
            var last: i64 = p.last_line;
            if (is_main(ev, f)) {
                first = 1;
                last = @intCast(std.mem.count(u8, code_of(ev, f).tree.source, "\n") + 1);
            }
            const lines = try value.new_table(&ev.o, ev.arena, 0, .none);
            var l = first;
            while (l <= last) : (l += 1) try value.raw_set(
                &ev.o,
                ev.arena,
                lines,
                value.int_value(l),
                value.TRUE,
            );
            try set(ev, t, "activelines", value.table_value(lines));
        },
        else => unreachable, // checked above
    };
    return lib.ret1(ev, value.table_value(t));
}

fn lib_getlocal(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var a: []const Value = undefined;
    const view = try debug_thread(ev, args, &a);
    const n = try lib.check_int(ev, a, 1, "getlocal");
    const v = lib.arg(a, 0);
    if (v.kind == .function) {
        const func = v.u.func;
        if (ev.o.funcs.items(.proto)[@backingInt(func)] == 0) return lib.ret1(ev, NIL);
        const params = proto(ev, func).params;
        if (n < 1 or n > params.len) return lib.ret1(ev, NIL);
        const c = code_of(ev, func);
        const x = eval_ast.var_of(c, eval_ast.kids(c, params)[@intCast(n - 1)]);
        return lib.ret1(ev, eval_ast.name_value(c, x.name));
    }
    const level = try lib.check_int(ev, a, 0, "getlocal");
    const at = level_frame(view, level) orelse
        return lib.arg_error(ev, if (a.len == args.len) 0 else 1, "getlocal", "level out of range");
    const s = view.cs.frames.slice();
    const k = view.frames[at];
    const base = s.items(.base)[k];
    if (n < 0) {
        const nva = s.items(.nvarargs)[k];
        if (n < -@as(i64, nva)) return lib.ret1(ev, NIL);
        assert(-n - 1 < @as(i64, nva));
        const slot = base + s.items(.nslots)[k] + @as(u32, @intCast(-n - 1));
        const name = try value.str_copy(&ev.o, ev.arena, "(vararg)");
        return lib.ret2(ev, name, view.cs.slots.items[slot]);
    }
    const func = s.items(.func)[k];
    const params = proto(ev, func).params;
    if (n < 1 or n > params.len) return lib.ret1(ev, NIL);
    const c = code_of(ev, func);
    const x = eval_ast.var_of(c, eval_ast.kids(c, params)[@intCast(n - 1)]);
    var val = view.cs.slots.items[base + @as(u32, @intCast(x.slot))];
    if (x.flags.captured) {
        const cell = val.u.cell;
        val = if (cell != .none) ev.o.cells.items[@backingInt(cell)] else NIL;
    }
    return lib.ret2(ev, eval_ast.name_value(c, x.name), val);
}

/// No hook runs here: a hook function is accepted and never called.
fn lib_sethook(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = ev;
    _ = args;
    _ = f;
    return &.{};
}

fn lib_gethook(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    _ = f;
    return lib.ret1(ev, NIL);
}

const testing = std.testing;

test "debug.traceback and getinfo name frames" {
    // Goal: frame names, tail calls and another coroutine's stack. Method: a script through
    // engine.run_to with the leak-checking allocator.
    const engine = @import("engine.zig");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(testing.allocator);
    defer console.deinit();
    _ = try engine.run_to(testing.allocator,
        \\local function f() return debug.traceback("m") end
        \\local function g() return f() end
        \\print(g())
        \\local co = coroutine.create(function(a) coroutine.yield() end)
        \\coroutine.resume(co, 7)
        \\print(debug.traceback(co), debug.getlocal(co, 1, 1), debug.getinfo(1, "l").currentline)
    , &out.writer, &console.writer);
    try testing.expectEqualStrings("m\nstack traceback:\n" ++
        "\t[string \"codemode\"]:1: in function <[string \"codemode\"]:1>\n\t(...tail " ++
        "calls...)\n" ++
        "\t[string \"codemode\"]:3: in main chunk\n\t[C]: in ?\nstack traceback:\n" ++
        "\t[C]: in function 'coroutine.yield'\n" ++
        "\t[string \"codemode\"]:4: in function <[string \"codemode\"]:4> a 6\n", out.written());
}
