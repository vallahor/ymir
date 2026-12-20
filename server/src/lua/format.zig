//! `fmt` and `string.format` (lstrlib.c str_format). Conversions go through the C library's
//! snprintf, so the texts are those of stock Lua by construction.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const meta = @import("meta.zig");
const lib = @import("lib.zig");
const json = @import("json.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const arg = lib.arg;

extern "c" fn snprintf(buf: [*]u8, size: usize, format: [*:0]const u8, ...) c_int;

/// The longest format text.
const FORMAT_MAX = 4096;
/// The limit of the string arguments' total size.
const STRING_ARGS_MAX = 1048576;
/// lstrlib.c: a %s of 100 bytes or more without a precision is added whole.
const LONG_STRING = 100;
/// The buffer of one conversion.
const ITEM_MAX = 512;

/// fmt(format, ...). The text is built above the end of `ev.line_buf` and dropped
/// after, as print's line (lib.zig show_line): a __tostring that prints or formats builds its
/// own text above this one.
const FormatBuiltin = enum { fmt, format };

pub fn lib_fmt(ev: *Eval, args_in: []const Value, f: FuncId) Error![]const Value {
    const fn_name = ev.o.natives.items(.name)[ev.o.native_index(@backingInt(f))];
    const is_fmt = (std.meta.stringToEnum(FormatBuiltin, fn_name) orelse .format) == .fmt;
    var fv = arg(args_in, 0);
    if (fv.kind != .string or fv.n > FORMAT_MAX) return eval.throw_at_caller(
        ev,
        "fmt: the format must be a string up to 4096 bytes",
    );
    var args: []const Value = if (args_in.len > 1) args_in[1..] else &.{};
    const fmt_slice = value.as_str(&ev.o, fv);
    const has_v = std.mem.find(u8, fmt_slice, "%v") != null;
    const needs_nil_rewrite = is_fmt and has_nil_arg(args) and
        std.mem.findScalar(u8, fmt_slice, '%') != null;
    if (has_v or needs_nil_rewrite) {
        const copy = try ev.arena.dupe(Value, args);
        const fmt_text = try fmt_v(ev, try ev.arena.dupe(u8, fmt_slice), copy, is_fmt);
        fv = try value.str_copy(&ev.o, ev.arena, fmt_text);
        args = copy;
    }
    var size: usize = 0;
    for (args) |v| {
        if (v.kind == .string) size += v.n;
    }
    if (size > STRING_ARGS_MAX) return eval.throw_at_caller(ev, "fmt: string arguments over 1 MiB");
    const start = ev.line_buf.items.len;
    defer ev.line_buf.shrinkRetainingCapacity(start);
    str_format(ev, fv, args) catch |e| {
        if (e != error.LuaError or ev.unsupported) return e;
        const msg = try meta.tostring_value(ev, ev.err);
        return eval.rt_errorf(ev, eval.current_line(ev), "fmt: {s}", .{value.as_str(&ev.o, msg)});
    };
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, ev.line_buf.items[start..]));
}

fn has_nil_arg(args: []const Value) bool {
    for (args) |v| {
        if (v.kind == .nil) return true;
    }
    return false;
}

fn is_numeric_conv(conv: u8) bool {
    return switch (conv) {
        'd', 'i', 'u', 'x', 'X', 'o', 'a', 'A', 'f', 'F', 'e', 'E', 'g', 'G' => true,
        else => false,
    };
}

/// %v is %s of any value, a table as JSON. For `fmt()` (`nil_numeric_to_s`), a nil argument to a
/// numeric specifier rewrites the conversion to `%s` (preserving `-` and width) with `"nil"`.
/// The new format is in the arena; `args` take the texts.
fn fmt_v(ev: *Eval, f: []const u8, args: []Value, nil_numeric_to_s: bool) Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(ev.arena, f.len);
    var i: usize = 0;
    var s: usize = 0;
    while (std.mem.findScalar(u8, f[s..], '%')) |found| {
        const a = s + found;
        // '^%%([-+ #0]*%d*%.?%d*)(.)' at a
        var k = a + 1;
        const flag_start = k;
        while (k < f.len and std.mem.findScalar(u8, "-+ #0", f[k]) != null) k += 1;
        const flag_end = k;
        const width_start = k;
        while (k < f.len and std.ascii.isDigit(f[k])) k += 1;
        const width_end = k;
        var prec_digits: usize = 0;
        if (k < f.len and f[k] == '.') {
            k += 1;
            while (k < f.len and std.ascii.isDigit(f[k])) : (prec_digits += 1) k += 1;
        }
        if (k >= f.len) break;
        const flags = f[a + 1 .. k];
        const conv = f[k];
        const e = k;
        if (conv != '%') {
            i += 1;
            if (conv == 'v') {
                if (i - 1 < args.len) {
                    const x = args[i - 1];
                    const tag =
                        if (x.kind ==
                        .table) ev.o.tables.items(.meta)[@backingInt(x.u.t)] else .none;
                    if (x.kind == .table and tag != .text and tag != .handle) {
                        args[i - 1] = try value.str_copy(
                            &ev.o,
                            ev.arena,
                            try json.encode(ev, &.{x}),
                        );
                    } else {
                        args[i - 1] = try meta.tostring_value(ev, x);
                    }
                }
                try out.appendSlice(ev.arena, f[s..a]);
                try out.append(ev.arena, '%');
                try out.appendSlice(ev.arena, flags);
                try out.append(ev.arena, 's');
                s = e + 1;
            } else if (nil_numeric_to_s and is_numeric_conv(conv) and prec_digits <= 2 and
                i - 1 < args.len and args[i - 1].kind == .nil)
            {
                args[i - 1] = try value.str_copy(&ev.o, ev.arena, "nil");
                try out.appendSlice(ev.arena, f[s..a]);
                try out.append(ev.arena, '%');
                if (std.mem.findScalar(u8, f[flag_start..flag_end], '-') != null) {
                    try out.append(ev.arena, '-');
                }
                try out.appendSlice(ev.arena, f[width_start..width_end]);
                try out.append(ev.arena, 's');
                s = e + 1;
            }
        }
        if (s <= a) {
            try out.appendSlice(ev.arena, f[s .. e + 1]);
            s = e + 1;
        }
    }
    try out.appendSlice(ev.arena, f[s..]);
    return out.items;
}

/// luaL_argerror inside the C format: its name is '?'.
fn fmt_arg_error(ev: *Eval, i: usize, msg: []const u8) Error {
    @branchHint(.cold);
    return eval.throw(ev, try ev.arena.print("bad argument #{d} to '?' ({s})", .{ i + 2, msg }));
}

fn fmt_int_error(ev: *Eval, i: usize, v: Value) Error {
    @branchHint(.cold);
    if (value.to_number(&ev.o, v) != null) return fmt_arg_error(
        ev,
        i,
        "number has no integer representation",
    );
    return fmt_arg_error(
        ev,
        i,
        try ev.arena.print("number expected, got {s}", .{value.type_name(v)}),
    );
}

fn bad_conversion(ev: *Eval, spec: []const u8) Error {
    @branchHint(.cold);
    return eval.throw(ev, try ev.arena.print("invalid conversion '%{s}' to 'format'", .{spec}));
}

/// The C format "%" ++ spec without its conversion ++ tail, NUL-terminated, in buf or the arena.
fn c_format(ev: *Eval, buf: []u8, spec: []const u8, tail: []const u8) Error![*:0]const u8 {
    const n = 1 + spec.len - 1 + tail.len;
    const out = if (n + 1 <= buf.len) buf[0 .. n + 1] else try ev.arena.alloc(u8, n + 1);
    out[0] = '%';
    @memcpy(out[1..][0 .. spec.len - 1], spec[0 .. spec.len - 1]);
    @memcpy(out[spec.len..][0..tail.len], tail);
    out[n] = 0;
    return out[0..n :0].ptr;
}

/// The bytes snprintf wrote in item.
fn item_text(item: *[ITEM_MAX]u8, n: c_int) []const u8 {
    assert(n >= 0);
    const len: usize = @intCast(n);
    assert(len < item.len);
    return item[0..len];
}

/// The formatted text, appended to `ev.line_buf`. The format is a string in the
/// store, read again after anything that may grow the store (a __tostring).
fn str_format(ev: *Eval, fv: Value, args: []const Value) Error!void {
    const b = &ev.line_buf;
    var f = value.as_str(&ev.o, fv);
    try b.ensureUnusedCapacity(ev.arena, f.len);
    var argi: usize = 0;
    var i: usize = 0;
    var cbuf: [64]u8 = undefined;
    var item: [ITEM_MAX]u8 = undefined;
    while (i < f.len) {
        const ch = f[i];
        if (ch != '%') {
            // the run of plain bytes at once
            const end = std.mem.findScalarPos(u8, f, i, '%') orelse f.len;
            try b.appendSlice(ev.arena, f[i..end]);
            i = end;
            continue;
        }
        i += 1;
        if (i < f.len and f[i] == '%') {
            try b.append(ev.arena, '%');
            i += 1;
            continue;
        }
        argi += 1;
        const start = i;
        // the spec: flags, at most 2 digits of width, '.', at most 2 digits of precision
        while (i < f.len and std.mem.findScalar(u8, "-+ #0", f[i]) != null) i += 1;
        const flags = f[start..i];
        var wd: usize = 0;
        while (i < f.len and std.ascii.isDigit(f[i])) : (wd += 1) i += 1;
        var has_prec = false;
        var pd: usize = 0;
        if (i < f.len and f[i] == '.') {
            has_prec = true;
            i += 1;
            while (i < f.len and std.ascii.isDigit(f[i])) : (pd += 1) i += 1;
        }
        const conv: u8 = if (i < f.len) f[i] else 0;
        var spec = f[start..@min(i + 1, f.len)];
        const ai = argi - 1;
        var allowed: []const u8 = "";
        var prec_ok = true;
        switch (conv) {
            'c' => {
                allowed = "-";
                prec_ok = false;
            },
            'd', 'i' => allowed = "-+0 ",
            'u' => allowed = "-0",
            'o', 'x', 'X' => allowed = "-#0",
            'a', 'A', 'f', 'F', 'e', 'E', 'g', 'G' => allowed = "-+#0 ",
            's' => allowed = "-",
            'p' => {
                allowed = "-";
                prec_ok = false;
            },
            'q' => {
                if (!std.mem.eql(u8, spec, "q")) return eval.throw(
                    ev,
                    "specifier '%q' cannot have modifiers",
                );
                i += 1;
                if (ai >= args.len) return fmt_arg_error(ev, ai, "no value");
                try add_quoted(ev, args[ai]);
                continue;
            },
            else => return bad_conversion(ev, spec),
        }
        if (wd > 2 or pd > 2 or (has_prec and !prec_ok)) return bad_conversion(ev, spec);
        for (flags) |fl| {
            if (std.mem.findScalar(u8, allowed, fl) == null) return bad_conversion(ev, spec);
        }
        i += 1;
        if (ai >= args.len) return fmt_arg_error(ev, ai, "no value");
        const v = args[ai];
        switch (conv) {
            'c' => {
                const x = eval.to_integer_strict(&ev.o, v) orelse return fmt_int_error(ev, ai, v);
                const c: c_int = @truncate(x);
                const n = snprintf(&item, item.len, try c_format(ev, &cbuf, spec, "c"), c);
                try b.appendSlice(ev.arena, item_text(&item, n));
            },
            'd', 'i', 'u', 'o', 'x', 'X' => {
                const x = eval.to_integer_strict(&ev.o, v) orelse return fmt_int_error(ev, ai, v);
                const tail = [3]u8{ 'l', 'l', conv };
                const n = snprintf(
                    &item,
                    item.len,
                    try c_format(ev, &cbuf, spec, &tail),
                    @as(c_longlong, x),
                );
                try b.appendSlice(ev.arena, item_text(&item, n));
            },
            'a', 'A', 'f', 'F', 'e', 'E', 'g', 'G' => {
                const x = value.to_number(&ev.o, v) orelse {
                    return fmt_arg_error(
                        ev,
                        ai,
                        try ev.arena.print("number expected, got {s}", .{value.type_name(v)}),
                    );
                };
                const tail = [1]u8{conv};
                const n = snprintf(
                    &item,
                    item.len,
                    try c_format(ev, &cbuf, spec, &tail),
                    value.to_float(x),
                );
                try b.appendSlice(ev.arena, item_text(&item, n));
            },
            'p' => {
                // lstrlib.c: lua_topointer of a collectable value; any other value prints "(null)".
                // A handle is not an address: a stable fake one (value.zig address_text).
                const id: ?u32 = switch (v.kind) {
                    .table => @backingInt(v.u.t),
                    .function => @backingInt(v.u.func),
                    .thread => @backingInt(v.u.co),
                    .string => @backingInt(v.u.s),
                    else => null,
                };
                const n = if (id) |h| blk: {
                    const address = (@as(usize, @backingInt(v.kind)) << 32) | (@as(usize, h) << 4);
                    const p: *const anyopaque = @ptrFromInt(address);
                    break :blk snprintf(&item, item.len, try c_format(ev, &cbuf, spec, "p"), p);
                } else snprintf(
                    &item,
                    item.len,
                    try c_format(ev, &cbuf, spec, "s"),
                    @as([*:0]const u8, "(null)"),
                );
                try b.appendSlice(ev.arena, item_text(&item, n));
            },
            's' => {
                const sv = try meta.tostring_meta(ev, v);
                f = value.as_str(&ev.o, fv); // the store may have grown
                spec = f[start..i];
                const s = value.as_str(&ev.o, sv);
                if (std.mem.eql(u8, spec, "s")) {
                    try b.appendSlice(ev.arena, s);
                    continue;
                }
                if (std.mem.findScalar(u8, s, 0) != null) return fmt_arg_error(
                    ev,
                    ai,
                    "string contains zeros",
                );
                if (!has_prec and s.len >= LONG_STRING) {
                    try b.appendSlice(ev.arena, s);
                    continue;
                }
                // C reads at most the precision (2 digits) or the whole string (under 100 bytes)
                var cs: [LONG_STRING + 1]u8 = undefined;
                const k = @min(s.len, LONG_STRING);
                @memcpy(cs[0..k], s[0..k]);
                cs[k] = 0;
                const n = snprintf(
                    &item,
                    item.len,
                    try c_format(ev, &cbuf, spec, "s"),
                    @as([*:0]const u8, cs[0..k :0].ptr),
                );
                try b.appendSlice(ev.arena, item_text(&item, n));
            },
            else => unreachable,
        }
    }
}

/// lstrlib.c addliteral and addquoted (%q).
fn add_quoted(ev: *Eval, v: Value) Error!void {
    const b = &ev.line_buf;
    switch (v.kind) {
        .string => {
            const s = value.as_str(&ev.o, v);
            try b.append(ev.arena, '"');
            for (s, 0..) |ch, k| {
                if (ch == '"' or ch == '\\' or ch == '\n') {
                    try b.appendSlice(ev.arena, &.{ '\\', ch });
                } else if (ch < 32 or ch == 127) {
                    const next_digit = k + 1 < s.len and std.ascii.isDigit(s[k + 1]);
                    if (next_digit) {
                        try b.print(ev.arena, "\\{d:0>3}", .{ch});
                    } else {
                        try b.print(ev.arena, "\\{d}", .{ch});
                    }
                } else {
                    try b.append(ev.arena, ch);
                }
            }
            try b.append(ev.arena, '"');
        },
        .int => {
            if (v.u.i == std.math.minInt(i64)) {
                try b.appendSlice(ev.arena, "0x8000000000000000");
            } else {
                try b.print(ev.arena, "{d}", .{v.u.i});
            }
        },
        .float => {
            const x = v.u.f;
            if (std.math.isPositiveInf(x)) {
                try b.appendSlice(ev.arena, "1e9999");
            } else if (std.math.isNegativeInf(x)) {
                try b.appendSlice(ev.arena, "-1e9999");
            } else if (std.math.isNan(x)) {
                try b.appendSlice(ev.arena, "(0/0)");
            } else {
                // quotefloat: hexadecimal, exact
                var item: [ITEM_MAX]u8 = undefined;
                const n = snprintf(&item, item.len, "%a", x);
                try b.appendSlice(ev.arena, item_text(&item, n));
            }
        },
        .nil, .bool => {
            var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            try b.appendSlice(ev.arena, value.basic_tostring(&ev.o, &buf, v));
        },
        .table, .function, .pending, .thread => return eval.throw(
            ev,
            "bad argument #2 to '?' (value has no literal form)",
        ),
    }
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

test "fmt and string.format" {
    try expect_run(
        \\print(fmt("%d|%5d|%-5d|%05d|%+d|%x|%#x|%5.2f|%g", 42, 42, 42, 42, 42, 255, 255, 3.14159, 1e20))
        \\print(fmt("%5s|%-5s|%.2s|%%|%c%c", "ab", "ab", "abcdef", 65, 66), fmt("%q", "a\nb\0"), fmt("%q", 1/0))
        \\print(fmt("%v %v", {1, 2}, nil), fmt("%p", 1))
        \\print(pcall(fmt, "%d", 1.5))
        \\print(pcall(fmt, "%y", 1))
        \\print(pcall(string.format, "%d"))
    ,
        \\42|   42|42   |00042|+42|ff|0xff| 3.14|1e+20
        \\   ab|ab   |ab|%|AB "a\
        \\b\0" 1e9999
        \\[1,2] nil (null)
        \\false [string "codemode"]:4: fmt: bad argument #2 to '?' (number has no integer representation)
        \\false [string "codemode"]:5: fmt: invalid conversion '%y' to 'format'
        \\false [string "codemode"]:6: fmt: bad argument #2 to '?' (no value)
        \\
    );
}

test "fmt rewrites nil numeric conversions while string.format stays strict" {
    try expect_run(
        \\print(fmt("exit=%d f=%.2f x=%x", nil, nil, nil))
        \\print(fmt("%i|%u|%X|%o|%e|%E|%g|%G", nil, nil, nil, nil, nil, nil, nil, nil))
        \\print(fmt("%05d|%-5d|%+d", nil, nil, nil))
        \\print(fmt("%% %d %s", nil, "ok"))
        \\print(pcall(string.format, "%d", nil))
        \\print(pcall(string.format, "%.2f", nil))
        \\print(pcall(fmt, "%d"))
        \\print(pcall(fmt, "%d", "abc"))
    ,
        \\exit=nil f=nil x=nil
        \\nil|nil|nil|nil|nil|nil|nil|nil
        \\  nil|nil  |nil
        \\% nil ok
        \\false [string "codemode"]:5: fmt: bad argument #2 to '?' (number expected, got nil)
        \\false [string "codemode"]:6: fmt: bad argument #2 to '?' (number expected, got nil)
        \\false [string "codemode"]:7: fmt: bad argument #2 to '?' (no value)
        \\false [string "codemode"]:8: fmt: bad argument #2 to '?' (number expected, got string)
        \\
    );
}
