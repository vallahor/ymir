//! Lua's os library of the script library, on the real file system, or through `Io.effects`
//! (codemode). os.execute is there only with the effects (the bash tool); else proc.run runs
//! programs, never through a shell. os.time, os.clock, os.date and os.difftime
//! as in the manual (libc).
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const io_lib = @import("io_lib.zig");
const cm_io = @import("support/io.zig");
const os_date = @import("support/os_date.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

pub fn setup(ev: *Eval) Error!void {
    const o = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "os", value.table_value(o));
    const fns = [_]struct { []const u8, value.Builtin }{
        .{ "remove", os_remove },   .{ "rename", os_rename }, .{ "getenv", os_getenv },
        .{ "tmpname", os_tmpname }, .{ "exit", os_exit },     .{ "time", os_time },
        .{ "clock", os_clock },     .{ "date", os_date_fn },  .{ "difftime", os_difftime },
    };
    for (fns) |f| try lib.set_fn(ev, o, f[0], f[1]);
    if (ev.io.core.effects != null) try lib.set_fn(ev, o, "execute", os_execute);
}

/// os.execute(command): the bash tool runs it; its text goes to stdout (with a final line
/// feed), then true or nil, "exit", the code. No command: true (a shell is there).
fn os_execute(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    if (lib.arg(args, 0).kind == .nil) return lib.ret1(ev, value.TRUE);
    try eval.check_tainted_args(ev, args);
    const command = try check_text(ev, args, 0, "execute");
    switch (try cm_io.os_execute(&ev.io.core, ev.arena, command)) {
        .fail => |fl| return result_fail(ev, fl),
        .ran => |ran| {
            if (ran.text.len > 0) {
                const ends = std.mem.endsWith(u8, ran.text, "\n");
                const text = if (ends) ran.text else try std.mem.concat(
                    ev.arena,
                    u8,
                    &.{ ran.text, "\n" },
                );
                try io_lib.write_stdout(ev, text);
            }
            return lib.ret3(
                ev,
                if (ran.code == 0) value.TRUE else NIL,
                try value.str_copy(&ev.o, ev.arena, "exit"),
                value.int_value(ran.code),
            );
        },
    }
}

fn check_text(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error![]const u8 {
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    return ev.arena.dupe(u8, try lib.check_str(ev, args, i, name, &buf));
}

fn result_fail(ev: *Eval, fl: cm_io.Fail) Error![]const Value {
    const msg = try value.str_copy(&ev.o, ev.arena, fl.msg);
    return lib.ret3(ev, NIL, msg, value.int_value(fl.errno));
}

fn os_remove(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    try eval.check_tainted_args(ev, args);
    const path = try check_text(ev, args, 0, "remove");
    if (try cm_io.os_remove(&ev.io.core, ev.arena, path)) |fl| return result_fail(ev, fl);
    return lib.ret1(ev, value.TRUE);
}

fn os_rename(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    try eval.check_tainted_args(ev, args);
    const from = try check_text(ev, args, 0, "rename");
    const to = try check_text(ev, args, 1, "rename");
    if (try cm_io.os_rename(&ev.io.core, ev.arena, from, to)) |fl| return result_fail(ev, fl);
    return lib.ret1(ev, value.TRUE);
}

fn os_getenv(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const name = try check_text(ev, args, 0, "getenv");
    switch (try cm_io.os_getenv(&ev.io.core, ev.arena, name)) {
        .refused => |line| return eval.throw_at_caller(ev, line),
        .value => |found| {
            const text = found orelse return lib.ret1(ev, NIL);
            return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, text));
        },
    }
}

fn os_tmpname(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = args;
    const name = try cm_io.os_tmpname(&ev.io.core, ev.arena);
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, name));
}

/// os.exit([code [, close]]): true = 0, false = 1, an integer that code. The open files are
/// written, then the run stops with an error pcall does not catch; the engine returns the code
/// (engine.End.exited).
fn os_exit(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const v = lib.arg(args, 0);
    const code: i64 = switch (v.kind) {
        .nil => 0,
        .bool => if (v.u.b) 0 else 1,
        else => try lib.check_int(ev, args, 0, "exit"),
    };
    try io_lib.end(ev);
    ev.exit_code = code;
    ev.unsupported = true;
    ev.err = NIL;
    return error.LuaError;
}

fn os_clock(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    _ = args;
    return lib.ret1(ev, value.float_value(os_date.cpu_seconds()));
}

fn os_difftime(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const t1 = try lib.check_int(ev, args, 0, "difftime");
    const t2 = try lib.check_int(ev, args, 1, "difftime");
    return lib.ret1(ev, value.float_value(@floatFromInt(t1 -% t2)));
}

/// setallfields (loslib.c): the fields of tm into t.
fn date_fields(ev: *Eval, t: TableId, tm: *const os_date.Tm) Error!void {
    for (os_date.tm_fields(tm)) |f| try value.raw_set_str(
        &ev.o,
        ev.arena,
        t,
        f.name,
        value.int_value(f.value),
    );
    if (tm.tm_isdst >= 0) try value.raw_set_str(
        &ev.o,
        ev.arena,
        t,
        "isdst",
        value.bool_value(tm.tm_isdst > 0),
    );
}

fn os_time(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    const v = lib.arg(args, 0);
    if (v.kind == .nil) return lib.ret1(ev, value.int_value(os_date.now()));
    if (v.kind != .table) return lib.type_error(ev, args, 0, "time", "table");
    var fields: [6]c_int = undefined;
    for (os_date.TIME_FIELDS, 0..) |f, i| {
        const fv = value.raw_get_str(&ev.o, v.u.t, f.name);
        const state: os_date.FieldValue = if (eval.to_integer_strict(&ev.o, fv)) |n| .{
            .int = n,
        } else if (fv.kind == .nil) .absent else .other;
        switch (try os_date.time_field(ev.arena, f, state)) {
            .err => |e| return eval.throw_at_caller(ev, e),
            .ok => |n| fields[i] = n,
        }
    }
    const dst = value.raw_get_str(&ev.o, v.u.t, "isdst");
    const isdst: c_int = if (dst.kind == .nil) -1 else @intFromBool(value.truthy(dst));
    switch (os_date.make_time(fields, isdst)) {
        .err => |e| return eval.throw_at_caller(ev, e),
        .time => |r| {
            try date_fields(ev, v.u.t, &r.tm);
            return lib.ret1(ev, value.int_value(r.t));
        },
    }
}

fn os_date_fn(ev: *Eval, args: []const Value, _: FuncId) Error![]const Value {
    var format: []const u8 = "%c";
    if (lib.arg(args, 0).kind != .nil) format = try check_text(ev, args, 0, "date");
    var t = os_date.now();
    if (lib.arg(args, 1).kind != .nil) t = try lib.check_int(ev, args, 1, "date");
    switch (try os_date.date(ev.arena, format, t)) {
        .bad_arg => |m| return lib.arg_error(ev, 0, "date", m),
        .err => |e| return eval.throw_at_caller(ev, e),
        .table => |tm| {
            const r = try value.new_table(&ev.o, ev.arena, 0, .none);
            try date_fields(ev, r, &tm);
            return lib.ret1(ev, value.table_value(r));
        },
        .text => |s| return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, s)),
    }
}
