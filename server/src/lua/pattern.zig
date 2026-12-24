//! string.find, string.match, re.find and re.match on this engine: support/regex.zig's
//! pattern_call on the values themselves. `setup`
//! registers the whole pattern area (this file and string_pattern.zig).
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const cm_regex = @import("support/regex.zig");
const string_pattern = @import("string_pattern.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

/// The pattern functions of the string and re tables, string.trim and string.replace, and
/// pattern_setup: the string library's pattern functions and the global `re`.
pub fn setup(ev: *Eval) Error!void {
    const s = ev.string_lib;
    assert(s != .none);
    try lib.set_fn(ev, s, "gmatch", string_pattern.lib_gmatch);
    try lib.set_fn(ev, s, "gsub", string_pattern.lib_gsub);
    try lib.set_fn(ev, s, "lines", string_pattern.lib_lines);
    try lib.set_fn(ev, s, "trim", string_pattern.lib_trim);
    try lib.set_fn(ev, s, "replace", string_pattern.lib_replace);
    try lib.set_fn(ev, s, "starts_with", string_pattern.lib_starts_with);
    try lib.set_fn(ev, s, "ends_with", string_pattern.lib_ends_with);
    try lib.set_fn(ev, s, "contains", string_pattern.lib_contains);
    try lib.set_fn(ev, s, "find", lib_string_find);
    try lib.set_fn(ev, s, "match", lib_string_match);
    try lib.set_fn(ev, s, "re_find_all", string_pattern.lib_re_find_all);
    try lib.set_fn(ev, s, "re_gsub", string_pattern.lib_re_gsub1);
    try lib.set_fn(ev, s, "re_find", lib_re_find);
    try lib.set_fn(ev, s, "re_match", lib_re_match);
    const re = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "re", value.table_value(re));
    try lib.set_fn(ev, re, "gmatch", string_pattern.lib_re_gmatch);
    try lib.set_fn(ev, re, "find_all", string_pattern.lib_re_find_all);
    try lib.set_fn(ev, re, "gsub", string_pattern.lib_re_gsub);
    try lib.set_fn(ev, re, "find", lib_re_find);
    try lib.set_fn(ev, re, "match", lib_re_match);
    try lib.set_fn(ev, re, "unescape", string_pattern.lib_re_unescape);
}

fn lib_string_find(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return pattern_run(ev, .string_find, args);
}
fn lib_string_match(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return pattern_run(ev, .string_match, args);
}
fn lib_re_find(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return pattern_run(ev, .re_find, args);
}
fn lib_re_match(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return pattern_run(ev, .re_match, args);
}

/// A value as a pattern argument. A string's slice lives until the next append to the byte
/// store: take every argument after the last conversion.
fn value_arg(ev: *const Eval, v: Value) cm_regex.PatternArg {
    return switch (v.kind) {
        .nil => .{ .kind = .nil },
        .bool => .{ .kind = .bool, .i = @intFromBool(v.u.b) },
        .int => .{ .kind = .int, .i = v.u.i },
        .float => .{ .kind = .float, .f = v.u.f },
        .string => .{ .kind = .string, .s = value.as_str(&ev.o, v) },
        .table => .{ .kind = .array },
        else => .{ .kind = .other, .s = value.type_name(v) },
    };
}

/// The call as registry_run makes it: the string functions take a text-like table as its text,
/// and an error at the caller has no position when a builtin (pcall) called the function.
fn pattern_run(ev: *Eval, op: cm_regex.PatternOp, args: []const Value) Error![]const Value {
    const from_lua = ev.builtin_lua;
    try eval.check_stop(ev, 0);
    const first = try string_pattern.as_text(ev, lib.arg(args, 0));
    var a: [4]cm_regex.PatternArg = undefined;
    for (&a, 0..) |*x, n| x.* = value_arg(ev, lib.arg(args, n));
    a[0] = value_arg(ev, first);
    var scratch = ev.take_scratch();
    defer ev.give_scratch(&scratch);
    const c = try cm_regex.pattern_call(scratch.allocator(), op, a);
    if (c.err) |e| {
        if (ev.unsupported) return error.LuaError;
        return if (c.at_caller and from_lua) eval.throw_at_caller(ev, e) else eval.throw(ev, e);
    }
    if ((op == .re_find or op == .re_match) and a[1].kind == .string) {
        try string_pattern.regex_used(ev, a[1].s, c.r.n > 1 or c.r.v[0] != .nil);
    }
    const out = try ev.arena.alloc(Value, c.r.n);
    // A result slice is of the subject: in the byte store (not copied) or the scratch.
    for (c.r.v[0..c.r.n], out) |v, *o| o.* = switch (v) {
        .nil => NIL,
        .int => |i| value.int_value(i),
        .str => |s| try value.str_copy(&ev.o, ev.arena, s),
    };
    return out;
}
