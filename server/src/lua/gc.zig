//! collectgarbage (Lua 5.4 manual §6.1, lbaselib.c luaB_collectgarbage). The run's memory is an
//! arena freed at its end: "collect" and "step" free nothing. "count" is the run arena's used bytes
//! in KB; "step" says a cycle finished (true), so a loop until it does ends; "stop"/"restart",
//! "isrunning", the mode and the old setpause/setstepmul keep their settings and give the previous
//! ones.
const std = @import("std");
const value = @import("value.zig");
const eval = @import("eval.zig");
const engine = @import("engine.zig");
const lib = @import("lib.zig");

const Eval = eval.Eval;
const Value = value.Value;
const Error = value.Error;

/// lgc.h LUAI_GCPAUSE and LUAI_GCMUL.
const PAUSE_DEFAULT: i64 = 200;
const STEPMUL_DEFAULT: i64 = 100;
const KB: f64 = 1024;

pub const State = struct {
    stopped: bool = false,
    generational: bool = false,
    pause: i64 = PAUSE_DEFAULT,
    stepmul: i64 = STEPMUL_DEFAULT,
};

const Option =
    enum {
        collect,
        stop,
        restart,
        count,
        step,
        isrunning,
        incremental,
        generational,
        setpause,
        setstepmul,
    };

pub fn lib_collectgarbage(ev: *Eval, args: []const Value, f: value.FuncId) Error![]const Value {
    _ = f;
    const g = &ev.gc;
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var name: []const u8 = "collect";
    if (lib.arg(args, 0).kind != .nil) name = try lib.check_str(
        ev,
        args,
        0,
        "collectgarbage",
        &buf,
    );
    const opt = std.meta.stringToEnum(Option, name) orelse {
        const msg = try ev.arena.print("invalid option '{s}'", .{name});
        return lib.arg_error(ev, 0, "collectgarbage", msg);
    };
    switch (opt) {
        .collect => return lib.ret1(ev, value.int_value(0)),
        .stop, .restart => {
            g.stopped = opt == .stop;
            return lib.ret1(ev, value.int_value(0));
        },
        .count => {
            const used: usize = if (engine.mem_guard(ev.arena)) |m| m.used else 0;
            return lib.ret1(ev, value.float_value(@as(f64, @floatFromInt(used)) / KB));
        },
        .step => {
            _ = try lib.opt_int(ev, args, 1, "collectgarbage", 0);
            return lib.ret1(ev, value.TRUE);
        },
        .isrunning => return lib.ret1(ev, value.bool_value(!g.stopped)),
        .incremental, .generational => {
            const was: []const u8 = if (g.generational) "generational" else "incremental";
            g.generational = opt == .generational;
            return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, was));
        },
        .setpause, .setstepmul => {
            const v = try lib.opt_int(ev, args, 1, "collectgarbage", 0);
            const p = if (opt == .setpause) &g.pause else &g.stepmul;
            const was = p.*;
            p.* = v;
            return lib.ret1(ev, value.int_value(was));
        },
    }
}
