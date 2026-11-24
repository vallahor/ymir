//! string.pack, string.unpack and string.packsize (lstrlib.c, Lua 5.4: the same options, sizes,
//! alignment and messages).
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const lib_string = @import("lib_string.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;
const arg = lib.arg;

/// lstrlib.c MAXINTSIZE: the most bytes of an integer option.
const PACK_MAXINT = 16;
/// offsetof(struct cD, u): the default maximum alignment ('!' with no size).
const PACK_NATIVE_ALIGN = 8;
/// The bytes of a lua_Integer.
const INT_SIZE = 8;

pub const lib_pack = wrapped("pack", str_pack);
pub const lib_unpack = wrapped("unpack", str_unpack);
pub const lib_packsize = wrapped("packsize", str_packsize);

const Inner = fn (ev: *Eval, args: []const Value) Error![]const Value;

// The string wrapper calls the inner function as `f` at this line of ymir-prelude.
const STRING_WRAP_LINE = 2297;

fn wrapped(comptime name: []const u8, comptime inner: Inner) value.Builtin {
    return struct {
        fn call(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
            _ = f;
            const first = [1]Value{NIL};
            return inner(ev, if (args.len > 0) args else &first) catch |err| {
                if (err != error.LuaError or ev.err.kind != .string) return err;
                if (!ev.prelude_sites) return err;
                const text = value.as_str(&ev.o, ev.err);
                var msg = text;
                if (std.mem.cutPrefix(u8, text, eval.runtime_chunk(ev))) |rest| {
                    if (std.mem.find(u8, rest, ": ")) |sep| msg = rest[sep + 2 ..];
                }
                if (std.mem.startsWith(u8, msg, "bad argument #")) {
                    msg = try std.mem.replaceOwned(u8, ev.arena, msg, "to '" ++ name ++ "' (", "to 'f' (");
                }
                ev.err = try eval.str_fmt(ev, "[string \"ymir-prelude\"]:{d}: {s}", .{ STRING_WRAP_LINE, msg });
                return error.LuaError;
            };
        }
    }.call;
}

const Kind =
    enum(u8) { int, uint, float, number, double, char, string, zstr, padding, paddalign, nop };

const Header = struct {
    little: bool = true,
    maxalign: i64 = 1,
};

/// The format and the position of the next option in it.
const Format = struct {
    s: []const u8,
    at: usize = 0,
};

const Option = struct { kind: Kind, size: i64 };

/// lstrlib.c getnum: the size after an option, or df when none.
fn pack_num(f: *Format, df: i64) i64 {
    if (f.at >= f.s.len or !std.ascii.isDigit(f.s[f.at])) return df;
    var a: i64 = 0;
    while (f.at < f.s.len and std.ascii.isDigit(f.s[f.at]) and a <= @divTrunc(
        std.math.maxInt(i32) - 9,
        10,
    )) {
        a = a * 10 + (f.s[f.at] - '0');
        f.at += 1;
    }
    return a;
}

/// lstrlib.c getnumlimit.
fn pack_num_limit(ev: *Eval, f: *Format, df: i64) Error!i64 {
    const sz = pack_num(f, df);
    if (sz > PACK_MAXINT or sz <= 0) {
        return eval.rt_errorf(
            ev,
            eval.current_line(ev),
            "integral size ({d}) out of limits [1,{d}]",
            .{ sz, PACK_MAXINT },
        );
    }
    return sz;
}

/// lstrlib.c getoption: the next option and its size.
fn pack_option(ev: *Eval, h: *Header, f: *Format) Error!Option {
    assert(f.at < f.s.len);
    const c = f.s[f.at];
    f.at += 1;
    return switch (c) {
        'b' => .{ .kind = .int, .size = 1 },
        'B' => .{ .kind = .uint, .size = 1 },
        'h' => .{ .kind = .int, .size = 2 },
        'H' => .{ .kind = .uint, .size = 2 },
        'l', 'j' => .{ .kind = .int, .size = 8 },
        'L', 'J', 'T' => .{ .kind = .uint, .size = 8 },
        'f' => .{ .kind = .float, .size = 4 },
        'n' => .{ .kind = .number, .size = 8 },
        'd' => .{ .kind = .double, .size = 8 },
        'i' => .{ .kind = .int, .size = try pack_num_limit(ev, f, 4) },
        'I' => .{ .kind = .uint, .size = try pack_num_limit(ev, f, 4) },
        's' => .{ .kind = .string, .size = try pack_num_limit(ev, f, 8) },
        'c' => {
            const n = pack_num(f, -1);
            if (n == -1) return eval.rt_error(
                ev,
                eval.current_line(ev),
                "missing size for format option 'c'",
            );
            return .{ .kind = .char, .size = n };
        },
        'z' => .{ .kind = .zstr, .size = 0 },
        'x' => .{ .kind = .padding, .size = 1 },
        'X' => .{ .kind = .paddalign, .size = 0 },
        ' ' => .{ .kind = .nop, .size = 0 },
        '<', '=' => {
            h.little = true;
            return .{ .kind = .nop, .size = 0 };
        },
        '>' => {
            h.little = false;
            return .{ .kind = .nop, .size = 0 };
        },
        '!' => {
            h.maxalign = try pack_num_limit(ev, f, PACK_NATIVE_ALIGN);
            return .{ .kind = .nop, .size = 0 };
        },
        // the option as a code point: a byte over 0x7F is its UTF-8 sequence
        else => eval.rt_errorf(
            ev,
            eval.current_line(ev),
            "invalid format option '{u}'",
            .{@as(u21, c)},
        ),
    };
}

const Details = struct { kind: Kind, size: i64, ntoalign: i64 };

/// lstrlib.c getdetails: the option, its size and the padding before it at total.
fn pack_details(ev: *Eval, h: *Header, total: i64, f: *Format, name: []const u8) Error!Details {
    const o = try pack_option(ev, h, f);
    var alignment = o.size;
    if (o.kind == .paddalign) {
        if (f.at >= f.s.len) return lib.arg_error(
            ev,
            0,
            name,
            "invalid next option for option 'X'",
        );
        const next = try pack_option(ev, h, f);
        alignment = next.size;
        if (next.kind == .char or alignment == 0) return lib.arg_error(
            ev,
            0,
            name,
            "invalid next option for option 'X'",
        );
    }
    if (alignment <= 1 or o.kind == .char) return .{
        .kind = o.kind,
        .size = o.size,
        .ntoalign = 0,
    };
    if (alignment > h.maxalign) alignment = h.maxalign;
    if (alignment & (alignment - 1) != 0) return lib.arg_error(
        ev,
        0,
        name,
        "format asks for alignment not power of 2",
    );
    return .{
        .kind = o.kind,
        .size = o.size,
        .ntoalign = (alignment - (total & (alignment - 1))) & (alignment - 1),
    };
}

fn check_number(ev: *Eval, args: []const Value, i: usize, name: []const u8) Error!Value {
    return value.to_number(&ev.o, arg(args, i)) orelse lib.type_error(ev, args, i, name, "number");
}

/// lstrlib.c packint: size bytes of n, the bytes past a lua_Integer's 0xff when negative.
fn pack_int(
    ev: *Eval,
    b: *std.ArrayList(u8),
    n: u64,
    little: bool,
    size: usize,
    neg: bool,
) Error!void {
    assert(size <= PACK_MAXINT);
    var buf: [PACK_MAXINT]u8 = undefined;
    var v = n;
    for (0..@min(size, INT_SIZE)) |i| {
        buf[i] = @truncate(v);
        v >>= 8;
    }
    for (INT_SIZE..@max(size, INT_SIZE)) |i| buf[i] = if (neg) 0xff else 0;
    if (!little) std.mem.reverse(u8, buf[0..size]);
    try b.appendSlice(ev.arena, buf[0..size]);
}

/// The native bytes of a number, in the format's order.
fn pack_bytes(ev: *Eval, b: *std.ArrayList(u8), src: []const u8, little: bool) Error!void {
    const at = b.items.len;
    try b.appendSlice(ev.arena, src);
    if (!little) std.mem.reverse(u8, b.items[at..]);
}

fn str_pack(ev: *Eval, args: []const Value) Error![]const Value {
    var fbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var h: Header = .{};
    var f: Format = .{ .s = try lib.check_str(ev, args, 0, "pack", &fbuf) };
    var b: std.ArrayList(u8) = .empty;
    var a: usize = 0;
    var total: i64 = 0;
    while (f.at < f.s.len) {
        const d = try pack_details(ev, &h, total, &f, "pack");
        total += d.ntoalign + d.size;
        try b.appendNTimes(ev.arena, 0, @intCast(d.ntoalign));
        a += 1;
        const size: usize = @intCast(@max(d.size, 0));
        switch (d.kind) {
            .int => {
                const n = try lib.check_int(ev, args, a, "pack");
                if (size < INT_SIZE) {
                    const lim = @as(i64, 1) << @intCast(size * 8 - 1);
                    if (!(-lim <= n and n < lim)) return lib.arg_error(
                        ev,
                        a,
                        "pack",
                        "integer overflow",
                    );
                }
                try pack_int(ev, &b, @bitCast(n), h.little, size, n < 0);
            },
            .uint => {
                const n = try lib.check_int(ev, args, a, "pack");
                if (size < INT_SIZE and @as(u64, @bitCast(n)) >= @as(u64, 1) << @intCast(
                    size * 8,
                )) {
                    return lib.arg_error(ev, a, "pack", "unsigned overflow");
                }
                try pack_int(ev, &b, @bitCast(n), h.little, size, false);
            },
            .float => {
                const x: f32 = @floatCast(value.to_float(try check_number(ev, args, a, "pack")));
                try pack_bytes(ev, &b, std.mem.asBytes(&x), h.little);
            },
            .number, .double => {
                const x: f64 = value.to_float(try check_number(ev, args, a, "pack"));
                try pack_bytes(ev, &b, std.mem.asBytes(&x), h.little);
            },
            .char => {
                var sbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                const s = try lib.check_str(ev, args, a, "pack", &sbuf);
                if (s.len > size) return lib.arg_error(
                    ev,
                    a,
                    "pack",
                    "string longer than given size",
                );
                try b.appendSlice(ev.arena, s);
                try b.appendNTimes(ev.arena, 0, size - s.len);
            },
            .string => {
                var sbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                const s = try lib.check_str(ev, args, a, "pack", &sbuf);
                if (size < INT_SIZE and s.len >= @as(u64, 1) << @intCast(size * 8)) {
                    return lib.arg_error(ev, a, "pack", "string length does not fit in given size");
                }
                try pack_int(ev, &b, s.len, h.little, size, false);
                try b.appendSlice(ev.arena, s);
                total += @intCast(s.len);
            },
            .zstr => {
                var sbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                const s = try lib.check_str(ev, args, a, "pack", &sbuf);
                if (std.mem.findScalar(u8, s, 0) != null) return lib.arg_error(
                    ev,
                    a,
                    "pack",
                    "string contains zeros",
                );
                try b.appendSlice(ev.arena, s);
                try b.append(ev.arena, 0);
                total += @intCast(s.len + 1);
            },
            .padding => {
                try b.append(ev.arena, 0);
                a -= 1;
            },
            .paddalign, .nop => a -= 1,
        }
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, b.items));
}

fn str_packsize(ev: *Eval, args: []const Value) Error![]const Value {
    var fbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var h: Header = .{};
    var f: Format = .{ .s = try lib.check_str(ev, args, 0, "packsize", &fbuf) };
    var total: i64 = 0;
    while (f.at < f.s.len) {
        const d = try pack_details(ev, &h, total, &f, "packsize");
        if (d.kind == .string or d.kind == .zstr) return lib.arg_error(
            ev,
            0,
            "packsize",
            "variable-length format",
        );
        const size = d.size + d.ntoalign;
        if (total > std.math.maxInt(i32) - size) return lib.arg_error(
            ev,
            0,
            "packsize",
            "format result too large",
        );
        total += size;
    }
    return lib.ret1(ev, value.int_value(total));
}

/// lstrlib.c unpackint: an integer of size bytes; a wider one must fit in a lua_Integer.
fn unpack_int(ev: *Eval, s: []const u8, little: bool, size: usize, signed: bool) Error!i64 {
    assert(size <= s.len);
    var res: u64 = 0;
    const limit = @min(size, INT_SIZE);
    var i = limit;
    while (i > 0) {
        i -= 1;
        res <<= 8;
        res |= s[if (little) i else size - 1 - i];
    }
    if (size < INT_SIZE) {
        if (signed) {
            const mask = @as(u64, 1) << @intCast(size * 8 - 1);
            res = (res ^ mask) -% mask;
        }
    } else if (size > INT_SIZE) {
        const mask: u8 = if (signed and @as(i64, @bitCast(res)) < 0) 0xff else 0;
        for (limit..size) |k| {
            if (s[if (little) k else size - 1 - k] != mask) {
                return eval.rt_errorf(
                    ev,
                    eval.current_line(ev),
                    "{d}-byte integer does not fit into Lua Integer",
                    .{size},
                );
            }
        }
    }
    return @bitCast(res);
}

/// N bytes of s in native order.
fn pack_read(comptime N: usize, s: []const u8, little: bool) [N]u8 {
    var out: [N]u8 = undefined;
    for (0..N) |i| out[i] = s[if (little) i else N - 1 - i];
    return out;
}

fn str_unpack(ev: *Eval, args: []const Value) Error![]const Value {
    var fbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var dbuf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var fs = try lib.check_str(ev, args, 0, "unpack", &fbuf);
    var data = try lib.check_str(ev, args, 1, "unpack", &dbuf);
    // the results are substrings of data: data in the store, so no result copies (and grows) it
    var dv = args[1];
    if (dv.kind != .string) {
        dv = try value.str_copy(&ev.o, ev.arena, data);
        if (args[0].kind == .string) fs = value.as_str(&ev.o, args[0]);
        data = value.as_str(&ev.o, dv);
    }
    const ld: i64 = @intCast(data.len);
    const p = try lib.opt_int(ev, args, 2, "unpack", 1);
    var pos = lib_string.str_start(p, data.len) - 1;
    if (pos > ld) return lib.arg_error(ev, 2, "unpack", "initial position out of string");
    var h: Header = .{};
    var f: Format = .{ .s = fs };
    var out: std.ArrayList(Value) = .empty;
    while (f.at < f.s.len) {
        const d = try pack_details(ev, &h, pos, &f, "unpack");
        if (d.ntoalign + d.size > ld - pos) return lib.arg_error(
            ev,
            1,
            "unpack",
            "data string too short",
        );
        pos += d.ntoalign;
        const at = data[@intCast(pos)..];
        const size: usize = @intCast(d.size);
        switch (d.kind) {
            .int, .uint => try out.append(
                ev.arena,
                value.int_value(try unpack_int(ev, at, h.little, size, d.kind == .int)),
            ),
            .float => {
                const x: f32 = @bitCast(pack_read(4, at, h.little));
                try out.append(ev.arena, value.float_value(x));
            },
            .number, .double => {
                const x: f64 = @bitCast(pack_read(8, at, h.little));
                try out.append(ev.arena, value.float_value(x));
            },
            .char => try out.append(ev.arena, try value.str_copy(&ev.o, ev.arena, at[0..size])),
            .string => {
                const n = try unpack_int(ev, at, h.little, size, false);
                if (@as(u64, @bitCast(n)) > @as(
                    u64,
                    @intCast(ld - pos - d.size),
                )) return lib.arg_error(ev, 1, "unpack", "data string too short");
                try out.append(
                    ev.arena,
                    try value.str_copy(&ev.o, ev.arena, at[size..][0..@intCast(n)]),
                );
                pos += n;
            },
            .zstr => {
                const n = std.mem.findScalar(u8, at, 0) orelse return lib.arg_error(
                    ev,
                    1,
                    "unpack",
                    "unfinished string for format 'z'",
                );
                try out.append(ev.arena, try value.str_copy(&ev.o, ev.arena, at[0..n]));
                pos += @intCast(n + 1);
            },
            .paddalign, .padding, .nop => {},
        }
        pos += d.size;
    }
    try out.append(ev.arena, value.int_value(pos + 1));
    return out.items;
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

test "pack, unpack and packsize" {
    try expect_run(
        \\local s = string.pack("<i4 z s1", 7, "ab", "xyz") print(#s, string.unpack("<i4 z s1", s))
        \\print(string.packsize("i4i8"), string.packsize("!i4i8"), string.unpack(">h", string.pack(">h", -2)))
        \\print(select(2, pcall(string.pack, "q")))
        \\print(select(2, pcall(string.unpack, "i4", "ab")))
    ,
        \\11 7 ab xyz 12
        \\12 16 -2 3
        \\[string "ymir-prelude"]:2297: invalid format option 'q'
        \\[string "ymir-prelude"]:2297: bad argument #2 to 'f' (data string too short)
        \\
    );
}
