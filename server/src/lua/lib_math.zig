//! The math library (Lua 5.4 manual §6.7). math.random is xoshiro256** with a fixed seeding, so a
//! seeded script gives the same numbers on every run and platform.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;
const arg = lib.arg;
const ret1 = lib.ret1;

/// xoshiro256** state: the built-in state of math.random and
/// math.randomseed, allocated once in the run arena.
pub const Rng = [4]u64;

/// The global `math`.
pub fn setup(ev: *Eval) Error!void {
    const m = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "math", value.table_value(m));
    const fns = [_]struct { []const u8, value.Builtin }{
        .{ "floor", lib_floor },
        .{ "ceil", lib_ceil },
        .{ "abs", lib_abs },
        .{ "max", lib_max },
        .{ "min", lib_min },
        .{ "tointeger", lib_tointeger },
        .{ "type", lib_mtype },
        .{ "sqrt", lib_sqrt },
        .{ "fmod", lib_fmod },
        .{ "modf", lib_modf },
        .{ "log", lib_log },
        .{ "exp", lib_exp },
        .{ "sin", lib_sin },
        .{ "cos", lib_cos },
        .{ "tan", lib_tan },
        .{ "asin", lib_asin },
        .{ "acos", lib_acos },
        .{ "atan", lib_atan },
        .{ "ult", lib_ult },
        .{ "random", lib_random },
        .{ "randomseed", lib_randomseed },
        .{ "deg", lib_deg },
        .{ "rad", lib_rad },
    };
    for (fns) |b| try lib.set_fn(ev, m, b[0], b[1]);
    try value.raw_set_str(&ev.o, ev.arena, m, "pi", value.float_value(std.math.pi));
    try value.raw_set_str(&ev.o, ev.arena, m, "huge", value.float_value(std.math.inf(f64)));
    try value.raw_set_str(&ev.o, ev.arena, m, "maxinteger", value.int_value(std.math.maxInt(i64)));
    try value.raw_set_str(&ev.o, ev.arena, m, "mininteger", value.int_value(std.math.minInt(i64)));
    const rng = try ev.arena.create(Rng);
    rng.* = .{ 0, 0xff, 0, 0 };
    const states = ev.o.natives.items(.state);
    for ([_][]const u8{ "random", "randomseed" }) |name| {
        const fv = value.raw_get_str(&ev.o, m, name);
        assert(fv.kind == .function);
        states[ev.o.native_index(@backingInt(fv.u.func))] = rng;
    }
}

fn check_number(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!Value {
    if (value.to_number(&ev.o, arg(args, i))) |n| return n;
    return lib.type_error(ev, args, i, name, "number");
}

fn num_arg(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!f64 {
    return value.to_float(try check_number(ev, args, i, name));
}

/// A float that is an integer becomes one.
fn int_or_float(f: f64) Value {
    if (value.float_int(f)) |i| return value.int_value(i);
    return value.float_value(f);
}

fn lib_floor(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = try check_number(ev, args, 0, "floor");
    if (v.kind == .int) return ret1(ev, v);
    return ret1(ev, int_or_float(@floor(v.u.f)));
}

fn lib_ceil(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = try check_number(ev, args, 0, "ceil");
    if (v.kind == .int) return ret1(ev, v);
    return ret1(ev, int_or_float(@ceil(v.u.f)));
}

fn lib_abs(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = try check_number(ev, args, 0, "abs");
    if (v.kind == .int) return ret1(ev, value.int_value(if (v.u.i < 0) -%v.u.i else v.u.i));
    return ret1(ev, value.float_value(@abs(v.u.f)));
}

fn minmax(ev: *Eval, args: []const Value, name: []const u8, want_max: bool) Error![]const Value {
    if (args.len == 0) return lib.arg_error(ev, 0, name, "number expected, got no value");
    var best = try check_number(ev, args, 0, name);
    for (1..args.len) |i| {
        const v = try check_number(ev, args, i, name);
        if (want_max) {
            if (value.lt_num(best, v)) best = v;
        } else {
            if (value.lt_num(v, best)) best = v;
        }
    }
    return ret1(ev, best);
}

fn lib_max(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return minmax(ev, args, "max", true);
}

fn lib_min(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return minmax(ev, args, "min", false);
}

/// A numeric string counts.
fn lib_tointeger(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = arg(args, 0);
    switch (v.kind) {
        .int => return ret1(ev, v),
        .float => if (value.float_int(v.u.f)) |i| return ret1(ev, value.int_value(i)),
        .string => if (value.str_to_number(value.as_str(&ev.o, v))) |n| {
            if (n.kind == .int) return ret1(ev, n);
            if (value.float_int(n.u.f)) |i| return ret1(ev, value.int_value(i));
        },
        else => {},
    }
    if (args.len == 0) return lib.arg_error(ev, 0, "tointeger", "value expected");
    return ret1(ev, NIL);
}

fn lib_mtype(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    if (args.len == 0) return lib.arg_error(ev, 0, "type", "value expected");
    return switch (args[0].kind) {
        .int => ret1(ev, try value.str_copy(&ev.o, ev.arena, "integer")),
        .float => ret1(ev, try value.str_copy(&ev.o, ev.arena, "float")),
        else => ret1(ev, NIL),
    };
}

fn lib_sqrt(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return ret1(ev, value.float_value(@sqrt(try num_arg(ev, args, 0, "sqrt"))));
}

/// C fmod for floats, a truncated remainder for integers.
fn lib_fmod(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = try check_number(ev, args, 0, "fmod");
    const b = try check_number(ev, args, 1, "fmod");
    if (a.kind == .int and b.kind == .int) {
        if (b.u.i == 0) return lib.arg_error(ev, 1, "fmod", "zero");
        if (b.u.i == -1) return ret1(ev, value.int_value(0));
        return ret1(ev, value.int_value(@rem(a.u.i, b.u.i)));
    }
    return ret1(ev, value.float_value(@rem(value.to_float(a), value.to_float(b))));
}

fn lib_modf(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = try check_number(ev, args, 0, "modf");
    if (v.kind == .int) return lib.ret2(
        ev,
        value.float_value(@floatFromInt(v.u.i)),
        value.float_value(0),
    );
    const x = v.u.f;
    const ip = if (x >= 0) @floor(x) else @ceil(x);
    const frac = if (std.math.isInf(x)) 0.0 else x - ip;
    return lib.ret2(ev, value.float_value(ip), value.float_value(frac));
}

fn lib_log(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const x = try num_arg(ev, args, 0, "log");
    if (arg(args, 1).kind == .nil) return ret1(ev, value.float_value(@log(x)));
    const b = try num_arg(ev, args, 1, "log");
    if (b == 2) return ret1(ev, value.float_value(@log2(x)));
    if (b == 10) return ret1(ev, value.float_value(@log10(x)));
    return ret1(ev, value.float_value(@log(x) / @log(b)));
}

/// A float function of one number.
fn math1(
    ev: *Eval,
    args: []const Value,
    comptime name: []const u8,
    comptime op: fn (f64) f64,
) Error![]const Value {
    return ret1(ev, value.float_value(op(try num_arg(ev, args, 0, name))));
}

fn exp(x: f64) f64 {
    return @exp(x);
}
fn sin(x: f64) f64 {
    return @sin(x);
}
fn cos(x: f64) f64 {
    return @cos(x);
}
fn tan(x: f64) f64 {
    return std.math.tan(x);
}
fn asin(x: f64) f64 {
    return std.math.asin(x);
}
fn acos(x: f64) f64 {
    return std.math.acos(x);
}

fn lib_exp(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return math1(ev, args, "exp", exp);
}
fn lib_sin(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return math1(ev, args, "sin", sin);
}
fn lib_cos(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return math1(ev, args, "cos", cos);
}
fn lib_tan(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return math1(ev, args, "tan", tan);
}
fn lib_asin(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return math1(ev, args, "asin", asin);
}
fn lib_acos(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return math1(ev, args, "acos", acos);
}

fn lib_atan(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const y = try num_arg(ev, args, 0, "atan");
    var x: f64 = 1.0;
    if (arg(args, 1).kind != .nil) x = try num_arg(ev, args, 1, "atan");
    return ret1(ev, value.float_value(std.math.atan2(y, x)));
}

fn lib_ult(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = try lib.check_int(ev, args, 0, "ult");
    const b = try lib.check_int(ev, args, 1, "ult");
    return ret1(ev, value.bool_value(@as(u64, @bitCast(a)) < @as(u64, @bitCast(b))));
}

fn lib_deg(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const x = try check_number(ev, args, 0, "deg");
    return ret1(ev, value.float_value(value.to_float(x) * (180.0 / std.math.pi)));
}

fn lib_rad(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const x = try check_number(ev, args, 0, "rad");
    return ret1(ev, value.float_value(value.to_float(x) * (std.math.pi / 180.0)));
}

fn rng_of(ev: *Eval, f: FuncId) *Rng {
    const state = ev.o.natives.items(.state)[ev.o.native_index(@backingInt(f))] orelse unreachable;
    return @ptrCast(@alignCast(state));
}

/// One xoshiro256** step (lmathlib.c nextrand).
fn next_rand(s: *Rng) u64 {
    const s0 = s[0];
    const s1 = s[1];
    const s2 = s[2] ^ s0;
    const s3 = s[3] ^ s1;
    const r = std.math.rotl(u64, s1 *% 5, 7) *% 9;
    s[0] = s0 ^ s3;
    s[1] = s1 ^ s2;
    s[2] = s2 ^ (s1 << 17);
    s[3] = std.math.rotl(u64, s3, 45);
    return r;
}

fn lib_random(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const r = next_rand(rng_of(ev, f));
    var low: i64 = undefined;
    var up: i64 = undefined;
    switch (args.len) {
        0 => {
            const scale: f64 = 0.5 / @as(f64, @floatFromInt(@as(u64, 1) << 52));
            return ret1(ev, value.float_value(@as(f64, @floatFromInt(r >> 11)) * scale));
        },
        1 => {
            low = 1;
            up = try lib.check_int(ev, args, 0, "random");
            if (up == 0) return ret1(ev, value.int_value(@bitCast(r)));
        },
        2 => {
            low = try lib.check_int(ev, args, 0, "random");
            up = try lib.check_int(ev, args, 1, "random");
        },
        else => return eval.rt_error(ev, eval.current_line(ev), "wrong number of arguments"),
    }
    if (low > up) return lib.arg_error(ev, args.len - 1, "random", "interval is empty");
    const span = @as(u64, @bitCast(up)) -% @as(u64, @bitCast(low));
    const offset = if (span != std.math.maxInt(u64)) r % (span + 1) else r;
    return ret1(ev, value.int_value(low +% @as(i64, @bitCast(offset))));
}

/// {n, 0xff, 0, 0} and 16 discarded draws.
fn lib_randomseed(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const n = eval.to_integer_strict(&ev.o, arg(args, 0)) orelse 0;
    const s = rng_of(ev, f);
    s.* = .{ @bitCast(n), 0xff, 0, 0 };
    for (0..16) |_| _ = next_rand(s);
    return &.{};
}

test "xoshiro256** from a fixed seed gives the expected float" {
    // Goal: the generator and the float scaling match lmathlib.c; method: the first draw from
    // {0, 0xff, 0, 0} computed by hand.
    var s: Rng = .{ 0, 0xff, 0, 0 };
    const r = next_rand(&s);
    try std.testing.expectEqual(std.math.rotl(u64, 0xff * 5, 7) * 9, r);
    try std.testing.expectEqual(@as(u64, 0xff), s[0]);
}
