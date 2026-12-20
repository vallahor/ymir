//! The string library without patterns and the utf8 library. `fmt` / `string.format` are in
//! format.zig, `string.pack`, `unpack` and `packsize` in lib_pack.zig.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const host = @import("host.zig");
const meta = @import("meta.zig");
const lib = @import("lib.zig");
const format = @import("format.zig");
const lib_pack = @import("lib_pack.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;
const arg = lib.arg;
const MIB = host.MIB;
const TextBuf = [value.NUMBER_TEXT_MAX]u8;

/// The longest text upper, lower and reverse build.
pub const STRING_MAX: usize = 16 * MIB;
/// The argument limit of the bounded functions (rep, char, byte ranges).
const ARGUMENT_MAX: i64 = 1048576;
/// The range limit of byte and utf8.codepoint.
const RANGE_MAX: i64 = 4096;
/// lutf8lib.c MAXUTF: the largest code point utf8.char takes.
const UTF8_MAX: u64 = 0x7FFFFFFF;
/// The continuation bytes of a value up to UTF8_MAX (31 bits): at most 5.
const UTF8_CONTINUATION_BYTES_MAX = 5;

/// The string functions of this file, format.zig and lib_pack.zig,
/// the global `fmt` and the utf8 table.
pub fn setup(ev: *Eval) Error!void {
    const strs = [_]struct { []const u8, value.Builtin }{
        .{ "sub", lib_sub },
        .{ "len", lib_len },
        .{ "byte", lib_byte },
        .{ "rep", lib_rep },
        .{ "char", lib_char },
        .{ "lower", lib_lower },
        .{ "upper", lib_upper },
        .{ "reverse", lib_reverse },
        .{ "format", format.lib_fmt },
        .{ "pack", lib_pack.lib_pack },
        .{ "unpack", lib_pack.lib_unpack },
        .{ "packsize", lib_pack.lib_packsize },
    };
    for (strs) |b| try lib.set_fn(ev, ev.string_lib, b[0], b[1]);
    try lib.set_fn(ev, ev.globals, "fmt", format.lib_fmt);

    const u = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "utf8", value.table_value(u));
    const utfs = [_]struct { []const u8, value.Builtin }{
        .{ "len", lib_utf8_len },
        .{ "char", lib_utf8_char },
        .{ "codepoint", lib_codepoint },
        .{ "offset", lib_utf8_offset },
        .{ "codes", lib_codes },
    };
    for (utfs) |b| try lib.set_fn(ev, u, b[0], b[1]);
    const pattern = try value.str_copy(&ev.o, ev.arena, "[\x00-\x7F\xC2-\xFD][\x80-\xBF]*");
    try value.raw_set_str(&ev.o, ev.arena, u, "charpattern", pattern);
}

// ---- helpers

/// A text-like result table gives its text.
pub fn as_text(ev: *Eval, v: Value) Error!Value {
    if (v.kind == .table and ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) {
        return meta.tostring_value(ev, v);
    }
    return v;
}

/// The arguments with the first one as_text: a copy only when it changes.
fn text_args(ev: *Eval, args: []const Value) Error![]const Value {
    if (args.len == 0) return args;
    const first = try as_text(ev, args[0]);
    if (first.kind == args[0].kind) return args;
    const a = try ev.arena.dupe(Value, args);
    a[0] = first;
    return a;
}

/// A new string of n bytes at the end of the byte store, its bytes to be written by the
/// caller. Slices of the store taken before this call are stale: resolve them again.
fn new_str(ev: *Eval, n: usize) Error!Value {
    const at = ev.o.bytes.items.len;
    if (at + n > std.math.maxInt(u32)) return error.OutOfMemory;
    try ev.o.ensure_bytes(ev.arena, n);
    ev.o.bytes.items.len += n;
    return value.str_value(.{ .id = @fromBackingInt(@as(u32, @intCast(at))), .n = @intCast(n) });
}

/// The bytes of a new string from new_str.
inline fn str_bytes(ev: *Eval, v: Value) []u8 {
    return ev.o.bytes.items[@backingInt(v.u.s)..][0..v.n];
}

/// A string argument's bytes again after the store grew (a number's text stays in its buffer).
inline fn resolve(ev: *const Eval, v: Value, old: []const u8) []const u8 {
    return if (v.kind == .string) value.as_str(&ev.o, v) else old;
}

/// posrelat for sub and byte: a negative position counts from the end.
pub fn str_start(pos: i64, n: usize) i64 {
    const len: i64 = @intCast(n);
    if (pos > 0) return pos;
    if (pos == 0) return 1;
    if (pos < -len) return 1;
    return len + pos + 1;
}

pub fn str_end(pos: i64, n: usize) i64 {
    const len: i64 = @intCast(n);
    if (pos > len) return len;
    if (pos >= 0) return pos;
    if (pos < -len) return 0;
    return len + pos + 1;
}

/// The argument limit check of the bounded functions.
fn bounded_check(ev: *Eval, args: []const Value) Error!void {
    for (args) |v| {
        switch (v.kind) {
            .string => if (v.n > MIB) {
                const msg = try ev.arena.print(
                    "string limit (1 MiB, got {d} bytes): work on parts: {s}",
                    .{ v.n, try host.parts_hint(ev, v.n) },
                );
                return eval.throw(ev, msg);
            },
            .float => if (std.math.isNan(v.u.f) or @abs(v.u.f) > ARGUMENT_MAX) return eval.throw(
                ev,
                "argument limit",
            ),
            .int => if (v.u.i > ARGUMENT_MAX or v.u.i < -ARGUMENT_MAX) return eval.throw(
                ev,
                "argument limit",
            ),
            else => {},
        }
    }
}

fn bounded_result(ev: *Eval, n: usize) Error!void {
    if (n > MIB) return eval.throw(
        ev,
        try ev.arena.print("string limit (1 MiB, got a {d}-byte result)", .{n}),
    );
}

// ---- string

/// string.sub, with its errors at the caller's line.
fn lib_sub(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const s = try as_text(ev, arg(args, 0));
    var buf: TextBuf = undefined;
    const text = switch (s.kind) {
        .string => value.as_str(&ev.o, s),
        .int, .float => value.basic_tostring(&ev.o, &buf, s),
        else => {
            const msg = try ev.arena.print(
                "bad argument #1 to 'sub' (string expected, got {s})",
                .{value.type_name(s)},
            );
            return eval.throw_at_caller(ev, msg);
        },
    };
    const n: i64 = @intCast(text.len);
    var a: i64 = eval.to_integer_strict(&ev.o, arg(args, 1)) orelse 1;
    if (a < 0) a = @max(n + a + 1, 1) else if (a == 0) a = 1;
    var b: i64 = eval.to_integer_strict(&ev.o, arg(args, 2)) orelse -1;
    if (b < 0) b = n + b + 1 else if (b > n) b = n;
    if (a <= b and a <= n and b >= 1 and (b - a + 1) > MIB) {
        const msg = try ev.arena.print(
            "string.sub: a result over 1 MiB ({d} bytes): take parts, s:sub(i, i+999999)",
            .{b - a + 1},
        );
        return eval.throw(ev, msg);
    }
    const iv = arg(args, 1);
    const i = eval.to_integer_strict(&ev.o, iv) orelse {
        if (value.to_number(&ev.o, iv) != null) return eval.throw_at_caller(
            ev,
            "bad argument #2 to 'sub' (number has no integer representation)",
        );
        const msg = try ev.arena.print(
            "bad argument #2 to 'sub' (number expected, got {s})",
            .{value.type_name(iv)},
        );
        return eval.throw_at_caller(ev, msg);
    };
    var j: i64 = -1;
    const jv = arg(args, 2);
    if (jv.kind != .nil) {
        j = eval.to_integer_strict(&ev.o, jv) orelse {
            const msg = try ev.arena.print(
                "bad argument #3 to 'sub' (number expected, got {s})",
                .{value.type_name(jv)},
            );
            return eval.throw_at_caller(ev, msg);
        };
    }
    const l = str_start(i, text.len);
    const e = str_end(j, text.len);
    if (l > e) {
        var empty = try value.str_copy(&ev.o, ev.arena, "");
        if (s.taint_err != 0) empty.taint_err = s.taint_err;
        return lib.ret1(ev, empty);
    }
    const part = resolve(ev, s, text)[@intCast(l - 1)..@intCast(e)];
    var out = try value.str_copy(&ev.o, ev.arena, part);
    if (s.taint_err != 0) out.taint_err = s.taint_err;
    return lib.ret1(ev, out);
}

fn lib_len(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = [1]Value{try as_text(ev, arg(args, 0))};
    var buf: TextBuf = undefined;
    const s = try lib.check_str(ev, &a, 0, "len", &buf);
    return lib.ret1(ev, value.int_value(@intCast(s.len)));
}

/// string.byte, with its range limit.
fn lib_byte(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = try text_args(ev, args);
    const iv = arg(a, 1);
    const jv = arg(a, 2);
    if ((iv.kind == .int or iv.kind == .nil) and (jv.kind == .int or jv.kind == .nil)) {
        const hi: i64 = if (jv.kind == .int) jv.u.i else if (iv.kind == .int) iv.u.i else 1;
        const lo: i64 = if (iv.kind == .int) iv.u.i else 1;
        if (hi -% lo > RANGE_MAX) return eval.throw(ev, "byte range limit");
    }
    var buf: TextBuf = undefined;
    const s = try lib.check_str(ev, a, 0, "rawbyte", &buf);
    const i = try lib.opt_int(ev, a, 1, "rawbyte", 1);
    const j = try lib.opt_int(ev, a, 2, "rawbyte", i);
    const l = str_start(i, s.len);
    const e = str_end(j, s.len);
    if (l > e) return &.{};
    const out = try ev.arena.alloc(Value, @intCast(e - l + 1));
    for (out, s[@intCast(l - 1)..@intCast(e)]) |*o, c| o.* = value.int_value(c);
    return out;
}

/// One unit (s and sep) copied in doubling blocks.
fn lib_rep(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = try text_args(ev, args);
    var sbuf: TextBuf = undefined;
    var sepbuf: TextBuf = undefined;
    var s = try lib.check_str(ev, a, 0, "f", &sbuf);
    const n = try lib.check_int(ev, a, 1, "f");
    var sep: []const u8 = "";
    if (arg(a, 2).kind != .nil) sep = try lib.check_str(ev, a, 2, "f", &sepbuf);
    if (n <= 0 or (s.len == 0 and sep.len == 0)) {
        return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, ""));
    }
    try bounded_check(ev, a);
    const count: usize = @intCast(n);
    const unit = s.len + sep.len;
    const prod = std.math.mul(usize, unit, count) catch
        return eval.throw(ev, "resulting string too large");
    const total = prod - sep.len;
    if (total > 1 << 31) return eval.throw(ev, "resulting string too large");
    try eval.mem_check(ev, total);
    try bounded_result(ev, total);
    const r = try new_str(ev, total);
    s = resolve(ev, a[0], s);
    if (sep.len > 0) sep = resolve(ev, a[2], sep);
    const out = str_bytes(ev, r);
    @memcpy(out[0..s.len], s);
    if (count > 1) @memcpy(out[s.len..][0..sep.len], sep);
    var filled = @min(unit, total);
    while (filled < total) {
        const k = @min(filled, total - filled);
        @memcpy(out[filled..][0..k], out[0..k]);
        filled += k;
    }
    return lib.ret1(ev, r);
}

fn lib_char(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try bounded_check(ev, args);
    for (0..args.len) |i| {
        const c = try lib.check_int(ev, args, i, "f");
        if (c < 0 or c > 255) return lib.arg_error(ev, i, "f", "value out of range");
    }
    const r = try new_str(ev, args.len);
    for (str_bytes(ev, r), args) |*b, v| b.* = @intCast(eval.to_integer_strict(&ev.o, v).?);
    return lib.ret1(ev, r);
}

const CaseOp = enum { lower, upper, reverse };

fn case_map(ev: *Eval, args: []const Value, comptime op: CaseOp) Error![]const Value {
    const s = try as_text(ev, arg(args, 0));
    var buf: TextBuf = undefined;
    var text: []const u8 = undefined;
    if (s.kind == .string and s.n > MIB) {
        if (s.n > STRING_MAX) {
            const msg = try ev.arena.print("string.{s}: the text is {s}, over the {s} it takes; " ++
                "work on parts: {s}", .{
                @tagName(op),                 try host.size_text(ev, s.n),
                try host.size_text(
                    ev,
                    STRING_MAX,
                ),
                try host.parts_hint(ev, s.n),
            });
            return eval.throw(ev, msg);
        }
        text = value.as_str(&ev.o, s);
    } else {
        const a = [1]Value{s};
        try bounded_check(ev, &a);
        text = try lib.check_str(ev, &a, 0, "f", &buf);
    }
    var r = try new_str(ev, text.len);
    text = resolve(ev, s, text);
    const out = str_bytes(ev, r);
    switch (op) {
        .lower => for (out, text) |*o, c| {
            o.* = if (c >= 'A' and c <= 'Z') c + 32 else c;
        },
        .upper => for (out, text) |*o, c| {
            o.* = if (c >= 'a' and c <= 'z') c - 32 else c;
        },
        .reverse => for (text, 0..) |c, i| {
            out[text.len - 1 - i] = c;
        },
    }
    if (s.taint_err != 0) r.taint_err = s.taint_err;
    return lib.ret1(ev, r);
}

fn lib_lower(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return case_map(ev, args, .lower);
}

fn lib_upper(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return case_map(ev, args, .upper);
}

fn lib_reverse(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return case_map(ev, args, .reverse);
}

// ---- utf8

const Decoded = struct { r: u32, size: usize };

/// lutf8lib.c utf8_decode: null when s[i..] is not a
/// sequence (strict: no surrogates, nothing over U+10FFFF).
fn utf8_decode(s: []const u8, i: usize, strict: bool) ?Decoded {
    assert(i < s.len);
    const c = s[i];
    if (c < 0x80) return .{ .r = c, .size = 1 };
    const limits = [6]u32{ ~@as(u32, 0), 0x80, 0x800, 0x10000, 0x200000, 0x4000000 };
    var res: u32 = 0;
    var count: usize = 0;
    var cc: u32 = c;
    while (cc & 0x40 != 0) {
        count += 1;
        if (i + count >= s.len) return null;
        const nc: u32 = s[i + count];
        if (nc & 0xC0 != 0x80) return null;
        res = (res << 6) | (nc & 0x3F);
        cc <<= 1;
    }
    // The shift is count * 5 in u32 (0 past 31 bits); a count over 5 fails anyway.
    if (count > 5) return null;
    res |= (cc & 0x7F) << @intCast(count * 5);
    if (res > 0x7FFFFFFF or res < limits[count]) return null;
    if (strict and (res > 0x10FFFF or (res >= 0xD800 and res <= 0xDFFF))) return null;
    return .{ .r = res, .size = count + 1 };
}

/// A negative utf8 position counts from the end; past the start it is 0 (lutf8lib.c u_posrelat).
fn utf8_pos(pos: i64, len: i64) i64 {
    if (pos >= 0) return pos;
    if (0 -% pos <= len) return len + pos + 1;
    return 0;
}

/// utf8.len.
fn lib_utf8_len(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = try text_args(ev, args);
    const sv = arg(a, 0);
    if (sv.kind == .string and sv.n > MIB) return eval.throw(ev, "string limit (1 MiB)");
    if (sv.kind != .string and sv.kind != .int and sv.kind != .float) {
        const msg = try ev.arena.print(
            "attempt to get length of a {s} value (local 's')",
            .{value.type_name(sv)},
        );
        return eval.throw_at_caller(ev, msg);
    }
    var buf: TextBuf = undefined;
    const s = try lib.check_str(ev, a, 0, "len", &buf);
    const i = try lib.opt_int(ev, args, 1, "len", 1);
    const j = try lib.opt_int(ev, args, 2, "len", -1);
    const lax = value.truthy(arg(args, 3));
    const len: i64 = @intCast(s.len);
    const posi = utf8_pos(i, len);
    const posj = utf8_pos(j, len);
    if (!(1 <= posi and posi - 1 <= len)) return eval.throw_at_caller(
        ev,
        "bad argument #2 to 'len' (initial position out of bounds)",
    );
    if (posj > len) return eval.throw_at_caller(
        ev,
        "bad argument #3 to 'len' (final position out of bounds)",
    );
    var n: i64 = 0;
    var p: usize = @intCast(posi - 1);
    while (@as(i64, @intCast(p)) < posj) {
        const d = utf8_decode(s, p, !lax) orelse return lib.ret2(
            ev,
            NIL,
            value.int_value(@intCast(p + 1)),
        );
        p += d.size;
        n += 1;
    }
    return lib.ret1(ev, value.int_value(n));
}

/// lutf8lib.c luaO_utf8esc: the bytes of x in the end of buf.
fn utf8_encode(buf: *[8]u8, x: u32) []const u8 {
    assert(x <= UTF8_MAX);
    if (x < 0x80) {
        buf[7] = @intCast(x);
        return buf[7..];
    }
    var n: usize = 1;
    var mfb: u32 = 0x3f;
    var xx = x;
    for (0..UTF8_CONTINUATION_BYTES_MAX) |_| {
        buf[8 - n] = @intCast(0x80 | (xx & 0x3f));
        n += 1;
        xx >>= 6;
        mfb >>= 1;
        if (xx <= mfb) break;
    } else unreachable;
    buf[8 - n] = @truncate((~mfb << 1) | xx);
    return buf[8 - n ..];
}

fn lib_utf8_char(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var out: std.ArrayList(u8) = try .initCapacity(ev.arena, args.len);
    for (0..args.len) |i| {
        const c = try lib.check_int(ev, args, i, "char");
        if (@as(u64, @bitCast(c)) > UTF8_MAX) return lib.arg_error(
            ev,
            i,
            "char",
            "value out of range",
        );
        var buf: [8]u8 = undefined;
        try out.appendSlice(ev.arena, utf8_encode(&buf, @intCast(c)));
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, out.items));
}

/// utf8.codepoint.
fn lib_codepoint(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const a = try text_args(ev, args);
    const sv = arg(a, 0);
    const iv = arg(a, 1);
    const jv = arg(a, 2);
    if (sv.kind == .string) {
        const hi: i64 = if (jv.kind == .int) jv.u.i else if (iv.kind == .int) iv.u.i else 1;
        const lo: i64 = if (iv.kind == .int) iv.u.i else 1;
        if (sv.n > MIB or hi -% lo > RANGE_MAX) return eval.throw(ev, "UTF-8 range limit");
    }
    var buf: TextBuf = undefined;
    const s = try lib.check_str(ev, a, 0, "rawcodepoint", &buf);
    const i = try lib.opt_int(ev, args, 1, "rawcodepoint", 1);
    const posi: i64 = if (i != 0) str_start(i, s.len) else 0;
    const j = try lib.opt_int(ev, args, 2, "rawcodepoint", posi);
    const pose: i64 = if (j >= 0) str_end(j, s.len) else str_start(j, s.len);
    const lax = value.truthy(arg(args, 3));
    if (posi < 1) return lib.arg_error(ev, 1, "rawcodepoint", "out of bounds");
    if (pose > @as(i64, @intCast(s.len))) return lib.arg_error(
        ev,
        2,
        "rawcodepoint",
        "out of bounds",
    );
    if (posi > pose) return &.{};
    var out: std.ArrayList(Value) = .empty;
    var p: usize = @intCast(posi - 1);
    const end: usize = @intCast(pose);
    while (p < end) {
        const d = utf8_decode(s, p, !lax) orelse return eval.rt_error(
            ev,
            eval.current_line(ev),
            "invalid UTF-8 code",
        );
        try out.append(ev.arena, value.int_value(d.r));
        p += d.size;
    }
    return out.items;
}

inline fn is_cont(s: []const u8, p: i64) bool {
    return p < s.len and s[@intCast(p)] & 0xC0 == 0x80;
}

/// utf8.offset.
fn lib_utf8_offset(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const sv = arg(args, 0);
    const nv = arg(args, 1);
    if (sv.kind == .string and nv.kind == .int) {
        // The wrapping abs of the smallest integer is itself (negative): not over the limit
        const big = nv.u.i > ARGUMENT_MAX or (nv.u.i < -ARGUMENT_MAX and nv.u.i != std.math.minInt(
            i64,
        ));
        if (sv.n > MIB or big) return eval.throw(ev, "UTF-8 work limit");
    }
    var buf: TextBuf = undefined;
    const s = try lib.check_str(ev, args, 0, "rawoffset", &buf);
    var n = try lib.check_int(ev, args, 1, "rawoffset");
    const ls: i64 = @intCast(s.len);
    const defi: i64 = if (n >= 0) 1 else ls + 1;
    var i = try lib.opt_int(ev, args, 2, "rawoffset", defi);
    if (i < 0) i = if (0 -% i <= ls) ls + i + 1 else 0;
    if (!(1 <= i and i - 1 <= ls)) return lib.arg_error(
        ev,
        2,
        "rawoffset",
        "position out of bounds",
    );
    var posi = i - 1;
    if (n == 0) {
        while (posi > 0 and is_cont(s, posi)) posi -= 1;
        return lib.ret1(ev, value.int_value(posi + 1));
    }
    if (is_cont(s, posi)) return eval.rt_error(
        ev,
        eval.current_line(ev),
        "initial position is a continuation byte",
    );
    if (n < 0) {
        while (n < 0 and posi > 0) {
            posi -= 1;
            while (posi > 0 and is_cont(s, posi)) posi -= 1;
            n += 1;
        }
    } else {
        n -= 1;
        while (n > 0 and posi < ls) {
            posi += 1;
            while (is_cont(s, posi)) posi += 1;
            n -= 1;
        }
    }
    if (n == 0) return lib.ret1(ev, value.int_value(posi + 1));
    return lib.ret1(ev, NIL);
}

/// The code point after the one at i.
fn codes_step(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const strict = !(vals.len > 0 and value.truthy(vals[0]));
    const sv = arg(args, 0);
    const s: []const u8 = if (sv.kind == .string) value.as_str(&ev.o, sv) else "";
    const i = eval.to_integer_strict(&ev.o, arg(args, 1)) orelse 0;
    if (i < 0) return lib.ret1(ev, NIL);
    var p: usize = @intCast(i);
    if (p > 0) {
        while (p < s.len and s[p] & 0xC0 == 0x80) p += 1;
    }
    if (p >= s.len) return lib.ret1(ev, NIL);
    const d = utf8_decode(s, p, strict) orelse return eval.rt_error(
        ev,
        eval.current_line(ev),
        "invalid UTF-8 code",
    );
    return lib.ret2(ev, value.int_value(@intCast(p + 1)), value.int_value(d.r));
}

/// A new step function per call.
fn lib_codes(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    var buf: TextBuf = undefined;
    const s = try lib.check_str(ev, args, 0, "codes", &buf);
    const sv = if (args[0].kind == .string) args[0] else try value.str_copy(&ev.o, ev.arena, s);
    const lax = value.truthy(arg(args, 1));
    const step = try lib.builtin(ev, "for iterator", codes_step);
    ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(step.u.func))] =
        try ev.arena.dupe(Value, &.{value.bool_value(lax)});
    return lib.ret3(ev, step, sv, value.int_value(0));
}

// ---- tests

const testing = std.testing;
const engine = @import("engine.zig");

fn expect_run(source: []const u8, expected: []const u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(testing.allocator);
    defer console.deinit();
    _ = try engine.run_to(testing.allocator, source, &out.writer, &console.writer);
    try testing.expectEqualStrings(expected, out.written());
}

test "string functions without patterns" {
    try expect_run(
        \\print(("hello"):sub(2, 4), ("hello"):sub(-3), string.sub(12345, 2, 3), ("x"):rep(3, ","), ("ab"):rep(0))
        \\print(("hello"):byte(1, -1))
        \\print(string.char(72, 105), ("aBc"):upper(), ("aBc"):lower(), ("abc"):reverse(), #("abc"):rep(5))
        \\print(pcall(string.rep, "x", 1 << 40))
        \\print(pcall(string.char, 256))
    ,
        \\ell llo 23 x,x,x 
        \\104 101 108 108 111
        \\Hi ABC abc cba 15
        \\false argument limit
        \\false [string "codemode"]:5: bad argument #1 to 'f' (value out of range)
        \\
    );
}

test "utf8 functions" {
    try expect_run(
        \\print(utf8.len("héllo"), utf8.char(72, 233, 8364, 128512), utf8.codepoint("hé", 1, -1))
        \\for p, c in utf8.codes("aé€") do io_write = p .. ":" .. c print(io_write) end
        \\print(utf8.offset("aé€b", 3), utf8.offset("aé€b", -1), utf8.len("\xff"))
    ,
        \\5 Hé€😀 104 233
        \\1:97
        \\2:233
        \\4:8364
        \\4 7 nil 1
        \\
    );
}

test "string and utf8: Loop-2C regressions (utf8.codes lax, string.sub mininteger, format %s NUL)" {
    try expect_run(
        \\local p_lax, c_lax
        \\for p, c in utf8.codes(utf8.char(0xD800), true) do p_lax, c_lax = p, c end
        \\local ok_strict = pcall(function() for _ in utf8.codes(utf8.char(0xD800)) do end end)
        \\local sub_empty = string.sub("hello", 2000000, math.mininteger)
        \\local fmt_nul = string.format("%s", "a\0b")
        \\local ok_prec_nul = pcall(string.format, "%.5s", "a\0bcde")
        \\print(p_lax, c_lax, ok_strict, #sub_empty, #fmt_nul, ok_prec_nul)
    ,
        "1 55296 false 0 3 false\n",
    );
}
