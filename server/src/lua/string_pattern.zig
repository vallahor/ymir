//! The string pattern glue between values and the regex and pattern engines (regex/call.zig):
//! re.gmatch, re.gsub, string.gmatch, string.gsub, string.lines, string.trim and string.replace.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const meta = @import("meta.zig");
const origin = @import("origin.zig");
const call = @import("../regex/call.zig");
const cm_regex = @import("support/regex.zig");
const regex = @import("../regex/regex.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

/// The longest text a join builds.
const STRING_MAX: usize = 16 << 20;

/// A text-like table as its text.
pub fn as_text(ev: *Eval, v: Value) Error!Value {
    if (v.kind == .table and
        ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text) return meta.tostring_value(ev, v);
    return v;
}

const Kind = enum { lua, regex };
const Op = enum { gmatch, gsub, find_all };
const FIND_ALL_MAX: i64 = 262144;

/// "" for nil (null), else tostring as a string value.
fn arg_text(ev: *Eval, v: Value) Error!?Value {
    if (v.kind == .nil) return null;
    return try meta.tostring_value(ev, v);
}

fn text_of(ev: *const Eval, v: ?Value) []const u8 {
    const x = v orelse return "";
    return value.as_str(&ev.o, x);
}

const ReCall = struct {
    r: []const Value,
    /// The subject as a string value.
    s: Value,
};

/// Tells the embedder the outcome of a regex that has a Lua class. Every regex helper calls it.
pub fn regex_used(ev: *Eval, pattern: []const u8, matched: bool) Error!void {
    const hook = ev.on_lua_class orelse return;
    if (call.has_lua_class(pattern)) try hook(ev, pattern, matched);
}

/// The regex request; the result as a list of values. repl: a string value
/// or nil.
fn re_call(
    ev: *Eval,
    op: u8,
    kind: Kind,
    sv: Value,
    pv: Value,
    repl: Value,
    flags: Value,
    init: Value,
    n: Value,
    last: Value,
) Error!ReCall {
    assert(op == 'g' or op == 'G' or op == 's' or op == 'l');
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var sx = sv;
    var px = pv;
    if (sx.kind == .int or sx.kind == .float) sx = try value.str_copy(
        &ev.o,
        ev.arena,
        value.basic_tostring(&ev.o, &buf, sx),
    );
    if (px.kind == .int or px.kind == .float) px = try value.str_copy(
        &ev.o,
        ev.arena,
        value.basic_tostring(&ev.o, &buf, px),
    );
    if (sx.kind != .string or px.kind != .string) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "subject and pattern must be strings, got {s} and {s}",
                .{ value.type_name(sx), value.type_name(px) },
            ),
        );
    }
    if (flags.kind != .nil and flags.kind != .string) return eval.throw(
        ev,
        "flags must be a string of i (ignore case), m (per line), x (ignore spaces)",
    );
    // every text first: a conversion appends to the byte store, so slices come after
    const init_v = try arg_text(ev, init);
    const n_v = try arg_text(ev, n);
    const last_v = try arg_text(ev, last);
    const s = value.as_str(&ev.o, sx);
    const p = value.as_str(&ev.o, px);
    const r = if (repl.kind == .string) value.as_str(&ev.o, repl) else "";
    if (s.len + p.len + r.len > cm_regex.CALL_BYTES_MAX) {
        return eval.throw(ev, try cm_regex.too_long_text(ev.arena, "", s.len));
    }
    const req: call.Request = .{
        .op = op,
        .lua = kind == .lua,
        .flags = if (flags.kind == .string) value.as_str(&ev.o, flags) else "",
        .init = text_of(ev, init_v),
        .n = text_of(ev, n_v),
        .last = text_of(ev, last_v),
        .pattern = p,
        .repl = r,
        .s = s,
    };
    try eval.check_stop(ev, 0);
    var scratch = ev.take_scratch();
    defer ev.give_scratch(&scratch);
    var res: call.Result = .{};
    var diagnostics: call.Diagnostics = .{};
    call.run(scratch.allocator(), req, &res, &diagnostics) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return eval.throw(
            ev,
            try call.describe_with_pattern(ev.arena, e, diagnostics, p),
        ),
    };
    if (kind != .lua and op != 'l') try regex_used(ev, p, res.count > 0 or res.ints.items.len > 0);
    if (op == 's' or op == 'l') {
        const out = try ev.arena.alloc(Value, 3);
        out[0] = try value.str_copy(&ev.o, ev.arena, res.out);
        out[1] = value.int_value(@intCast(res.count));
        out[2] = value.int_value(res.first);
        return .{ .r = out, .s = sx };
    }
    const ints = res.ints.items;
    const out = try ev.arena.alloc(Value, ints.len + @as(usize, if (res.more < 0) 1 else 2));
    out[0] = value.int_value(@intCast(res.groups));
    for (ints, out[1 .. ints.len + 1]) |v, *o| o.* = value.int_value(v);
    if (res.more >= 0) out[out.len - 1] = value.int_value(res.more);
    return .{ .r = out, .s = sx };
}

inline fn ri(r: []const Value, i: usize) i64 {
    return if (i - 1 < r.len) r[i - 1].u.i else 0;
}

/// string.sub on valid positions (1-based, inclusive), as a string value.
fn sub_bytes(ev: *Eval, sv: Value, i: i64, j: i64) Error!Value {
    const s = value.as_str(&ev.o, sv);
    const n: i64 = @intCast(s.len);
    const l: i64 = if (i > 0) i else if (i == 0) 1 else if (i < -n) 1 else n + i + 1;
    const e: i64 = if (j > n) n else if (j >= 0) j else if (j < -n) 0 else n + j + 1;
    assert(l >= 1);
    assert(e <= n);
    if (l > e) return value.str_copy(&ev.o, ev.arena, "");
    return value.str_copy(&ev.o, ev.arena, s[@intCast(l - 1)..@intCast(e)]);
}

/// The captures of match k of a batch (the whole match when none).
fn captures(ev: *Eval, s: Value, r: []const Value, k: usize) Error![]const Value {
    const g: usize = @intCast(ri(r, 1));
    // the whole match is a group
    assert(g >= 1);
    const base = 2 + k * 2 * g;
    if (g == 1) {
        const out = try ev.arena.alloc(Value, 1);
        out[0] = try sub_bytes(ev, s, ri(r, base) + 1, ri(r, base + 1));
        return out;
    }
    const out = try ev.arena.alloc(Value, g - 1);
    for (1..g, out) |i, *o| {
        const a = ri(r, base + 2 * i);
        const b = ri(r, base + 2 * i + 1);
        if (b == -2) {
            o.* = value.int_value(a + 1);
        } else if (b == -3) {
            return eval.throw(ev, "unfinished capture");
        } else if (a >= 0) {
            o.* = try sub_bytes(ev, s, a + 1, b);
        } else o.* = NIL;
    }
    return out;
}

fn batch_count(r: []const Value) usize {
    return (r.len - 2) / (2 * @as(usize, @intCast(ri(r, 1))));
}
fn batch_end(r: []const Value, count: usize) i64 {
    return ri(r, 2 + (count - 1) * 2 * @as(usize, @intCast(ri(r, 1))) + 1);
}

/// A gmatch iterator's state, kept in the iterator's `vals` (no state pointer): the subject, the
/// pattern, the flags, the kind, k, the count, then the batch.
const GM_S = 0;
const GM_P = 1;
const GM_FLAGS = 2;
const GM_KIND = 3;
const GM_K = 4;
const GM_COUNT = 5;
const GM_BATCH = 6;

fn gmatch_step(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    var st = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    st[GM_K].u.i += 1;
    const count: usize = @intCast(st[GM_COUNT].u.i);
    if (st[GM_K].u.i >= count and count > 0 and st[st.len - 1].u.i == 1) {
        const e = batch_end(st[GM_BATCH..], count);
        const kind: Kind = if (st[GM_KIND].u.i == 0) .lua else .regex;
        const nr = try re_call(
            ev,
            'g',
            kind,
            st[GM_S],
            st[GM_P],
            NIL,
            st[GM_FLAGS],
            value.int_value(e + 1),
            NIL,
            value.int_value(e),
        );
        const next = try ev.arena.alloc(Value, GM_BATCH + nr.r.len);
        @memcpy(next[0..GM_BATCH], st[0..GM_BATCH]);
        @memcpy(next[GM_BATCH..], nr.r);
        next[GM_K] = value.int_value(0);
        next[GM_COUNT] = value.int_value(@intCast(batch_count(nr.r)));
        ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))] = next;
        st = next;
    }
    const k: usize = @intCast(st[GM_K].u.i);
    if (k < st[GM_COUNT].u.i) {
        const caps = try captures(ev, st[GM_S], st[GM_BATCH..], k);
        // A non-participating first capture group must not yield nil to Lua's generic `for`,
        // which terminates iteration on a nil control value.
        if (caps.len >= 1 and caps[0].kind == .nil) {
            const copy = try ev.arena.dupe(Value, caps);
            copy[0] = value.FALSE;
            return copy;
        }
        return caps;
    }
    return &.{};
}

fn re_gmatch(ev: *Eval, kind: Kind, s: Value, p: Value, flags_in: Value) Error![]const Value {
    var init = NIL;
    var flags = flags_in;
    if (kind == .lua) {
        init = flags;
        flags = NIL;
    }
    const r = try re_call(ev, 'g', kind, s, p, NIL, flags, init, NIL, NIL);
    const st = try ev.arena.alloc(Value, GM_BATCH + r.r.len);
    st[GM_S] = r.s;
    st[GM_P] = p;
    st[GM_FLAGS] = flags;
    st[GM_KIND] = value.int_value(if (kind == .lua) 0 else 1);
    st[GM_K] = value.int_value(-1);
    st[GM_COUNT] = value.int_value(@intCast(batch_count(r.r)));
    @memcpy(st[GM_BATCH..], r.r);
    const it = try lib.builtin(ev, "for iterator", gmatch_step);
    ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(it.u.func))] = st;
    return lib.ret1(ev, it);
}

fn re_gsub(
    ev: *Eval,
    kind: Kind,
    s: Value,
    p: Value,
    repl: Value,
    n: Value,
    flags: Value,
) Error![]const Value {
    switch (repl.kind) {
        .string, .int, .float => {
            const rs = try meta.tostring_value(ev, repl);
            const r = try re_call(ev, 's', kind, s, p, rs, flags, NIL, n, NIL);
            var out_s = r.r[0];
            const taint = if (s.taint_err != 0) s.taint_err else rs.taint_err;
            if (out_s.kind == .string and taint != 0) out_s.taint_err = taint;
            return lib.ret2(ev, out_s, r.r[1]);
        },
        .table, .function => {},
        else => return eval.throw(ev, "replacement must be a string, table or function"),
    }
    var b: std.ArrayList(u8) = .empty;
    var pos: i64 = 0;
    var count: i64 = 0;
    var init = NIL;
    var last = NIL;
    var want = n;
    var str = s;
    // bounded: each batch moves past its matches of a finite subject
    while (true) {
        const rc = try re_call(ev, 'G', kind, s, p, NIL, flags, init, want, last);
        const r = rc.r;
        str = rc.s;
        const c = batch_count(r);
        for (0..c) |k| {
            const caps = try captures(ev, str, r, k);
            const first = if (caps.len > 0) caps[0] else NIL;
            var v = if (repl.kind == .table) try eval.index_value(ev, repl, first, null) else blk: {
                const out = try eval.call_value(ev, repl, caps);
                break :blk if (out.len > 0) out[0] else NIL;
            };
            if (v.kind == .int or v.kind == .float) v = try meta.tostring_value(ev, v);
            if (value.truthy(v) and v.kind != .string) {
                return eval.throw(
                    ev,
                    try ev.arena.print("invalid replacement value (a {s})", .{value.type_name(v)}),
                );
            }
            const base = 2 + k * 2 * @as(usize, @intCast(ri(r, 1)));
            try b.appendSlice(
                ev.arena,
                value.as_str(&ev.o, try sub_bytes(ev, str, pos + 1, ri(r, base))),
            );
            const piece = if (value.truthy(v)) v else try sub_bytes(
                ev,
                str,
                ri(r, base) + 1,
                ri(r, base + 1),
            );
            try b.appendSlice(ev.arena, value.as_str(&ev.o, piece));
            pos = ri(r, base + 1);
        }
        count += @intCast(c);
        const more = r[r.len - 1];
        if (more.kind != .int or more.u.i != 1 or c == 0) break;
        if (n.kind != .nil) {
            const nn = value.to_number(&ev.o, n) orelse NIL;
            if (nn.kind == .int) {
                if (nn.u.i - count <= 0) break;
                want = value.int_value(nn.u.i - count);
            } else {
                const left = nn.u.f - @as(f64, @floatFromInt(count));
                if (left <= 0) break;
                want = value.float_value(left);
            }
        }
        init = value.int_value(pos + 1);
        last = value.int_value(pos);
    }
    if (count == 0) return lib.ret2(ev, str, value.int_value(0));
    try b.appendSlice(ev.arena, value.as_str(&ev.o, try sub_bytes(ev, str, pos + 1, -1)));
    var out_s = try value.str_copy(&ev.o, ev.arena, b.items);
    if (str.taint_err != 0) out_s.taint_err = str.taint_err;
    return lib.ret2(ev, out_s, value.int_value(count));
}

/// The regex-escape guard of a Lua pattern, then the call; an error gets
/// the function's prefix at the caller's line.
fn re_wrap(
    ev: *Eval,
    comptime prefix: []const u8,
    op: Op,
    kind: Kind,
    args: []const Value,
) Error![]const Value {
    if (kind == .lua) {
        const p = lib.arg(args, 1);
        if (p.kind == .string) {
            if (cm_regex.regex_escape(value.as_str(&ev.o, p))) |esc| {
                return eval.throw_at_caller(
                    ev,
                    try cm_regex.regex_escape_text(ev.arena, prefix, esc),
                );
            }
        }
    }
    const a = lib.arg;
    const r = switch (op) {
        .gmatch => re_gmatch(ev, kind, a(args, 0), a(args, 1), a(args, 2)),
        .gsub => re_gsub(ev, kind, a(args, 0), a(args, 1), a(args, 2), a(args, 3), a(args, 4)),
        .find_all => re_find_all(ev, kind, a(args, 0), a(args, 1), a(args, 2)),
    } catch |err| {
        if (err != error.LuaError or ev.unsupported) return err;
        try eval.check_stop(ev, 0);
        const e = value.as_str(&ev.o, try meta.tostring_value(ev, ev.err));
        const hint = if (std.mem.find(
            u8,
            e,
            "invalid use of '%' in replacement",
        ) != null) "; for a literal replacement use string.replace(s, old, new)" else "";
        return eval.throw_at_caller(ev, try std.mem.concat(ev.arena, u8, &.{ prefix, e, hint }));
    };
    return r;
}

fn re_find_all(ev: *Eval, kind: Kind, s: Value, p: Value, flags: Value) Error![]const Value {
    const out_t = try value.new_table(&ev.o, ev.arena, 0, .array);
    var out_n: i64 = 0;
    var init = NIL;
    var last = NIL;
    var group_names: regex.GroupNames = @splat(null);
    var has_named = false;
    if (kind == .regex and p.kind == .string) {
        const pat_str = value.as_str(&ev.o, p);
        const flag_str = if (flags.kind == .string) value.as_str(&ev.o, flags) else "";
        const opts: regex.ExecOptions = .{
            .hash_comments = regex.hash_comments_enabled(pat_str, flag_str),
        };
        var scratch = ev.take_scratch();
        defer ev.give_scratch(&scratch);
        if (regex.extract_group_names(scratch.allocator(), pat_str, flag_str, opts)) |gm| {
            group_names = gm.names;
            has_named = gm.has_named;
        } else |_| {}
    }
    // Bounded by FIND_ALL_MAX; each batch moves past its matches of a finite subject.
    while (true) {
        try eval.tick(ev, 0);
        const rc = try re_call(ev, 'g', kind, s, p, NIL, flags, init, NIL, last);
        const r = rc.r;
        const c = batch_count(r);
        for (0..c) |k| {
            if (out_n >= FIND_ALL_MAX) {
                return eval.throw(
                    ev,
                    try ev.arena.print("over {d} matches; narrow the pattern", .{FIND_ALL_MAX}),
                );
            }
            const caps = try captures(ev, rc.s, r, k);
            const item: Value = if (!has_named and caps.len <= 1)
                (if (caps.len == 1) (if (caps[0].kind == .nil) value.FALSE else caps[0]) else value.FALSE)
            else blk: {
                // Without names the groups are a list: a group with no match is false, as above.
                const shape: value.Meta = if (has_named) .object else .array;
                const sub = try value.new_table(&ev.o, ev.arena, @intCast(caps.len), shape);
                for (caps, 0..) |cap, idx| {
                    const k_val = value.int_value(@intCast(idx + 1));
                    const item = if (!has_named and cap.kind == .nil) value.FALSE else cap;
                    try value.raw_set(&ev.o, ev.arena, sub, k_val, item);
                    if (has_named and idx + 1 < group_names.len) {
                        if (group_names[idx + 1]) |nm| {
                            try value.raw_set_str(&ev.o, ev.arena, sub, nm, cap);
                        }
                    }
                }
                break :blk value.table_value(sub);
            };
            out_n += 1;
            try value.raw_set(&ev.o, ev.arena, out_t, value.int_value(out_n), item);
        }
        const more = r[r.len - 1];
        if (more.kind != .int or more.u.i != 1 or c == 0) break;
        const e = batch_end(r, c);
        init = value.int_value(e + 1);
        last = value.int_value(e);
    }
    return lib.ret1(ev, value.table_value(out_t));
}

pub fn lib_re_gmatch(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return re_wrap(ev, "re.gmatch: ", .gmatch, .regex, try text_args(ev, args));
}

pub fn lib_re_find_all(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return re_wrap(ev, "re.find_all: ", .find_all, .regex, try text_args(ev, args));
}

pub fn lib_re_gsub(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return re_wrap(ev, "re.gsub: ", .gsub, .regex, try text_args(ev, args));
}

pub fn lib_re_gsub1(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const vals = try re_wrap(ev, "string.re_gsub: ", .gsub, .regex, try text_args(ev, args));
    return lib.ret1(ev, if (vals.len > 0) vals[0] else NIL);
}

fn hex_val(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Decodes common C/Zig/Lua backslash escapes (`\n \r \t \\ \" \' \xHH \u{H+}`).
pub fn lib_re_unescape(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    try eval.check_stop(ev, 0);
    const v = try as_text(ev, lib.arg(args, 0));
    if (v.kind == .nil) return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, ""));
    if (v.kind != .string) return registry_fail(ev, ev.builtin_lua, "re.unescape: expected string");
    const src = value.as_str(&ev.o, v);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(ev.arena, src.len);
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] != '\\' or i + 1 >= src.len) {
            out.appendAssumeCapacity(src[i]);
            i += 1;
            continue;
        }
        const next = src[i + 1];
        switch (next) {
            'n' => {
                out.appendAssumeCapacity('\n');
                i += 2;
            },
            'r' => {
                out.appendAssumeCapacity('\r');
                i += 2;
            },
            't' => {
                out.appendAssumeCapacity('\t');
                i += 2;
            },
            '\\' => {
                out.appendAssumeCapacity('\\');
                i += 2;
            },
            '"' => {
                out.appendAssumeCapacity('"');
                i += 2;
            },
            '\'' => {
                out.appendAssumeCapacity('\'');
                i += 2;
            },
            '0' => {
                out.appendAssumeCapacity(0);
                i += 2;
            },
            'x' => {
                if (i + 3 < src.len) {
                    if (hex_val(src[i + 2])) |hi| if (hex_val(src[i + 3])) |lo| {
                        out.appendAssumeCapacity((hi << 4) | lo);
                        i += 4;
                        continue;
                    };
                }
                out.appendAssumeCapacity(src[i]);
                i += 1;
            },
            'u' => {
                if (i + 3 < src.len and src[i + 2] == '{') {
                    var j: usize = i + 3;
                    var cp: u32 = 0;
                    var digits: usize = 0;
                    while (j < src.len and src[j] != '}' and digits < 6) : (j += 1) {
                        const d = hex_val(src[j]) orelse break;
                        cp = (cp << 4) | d;
                        digits += 1;
                    }
                    if (digits > 0 and j < src.len and src[j] == '}' and cp <= 0x10FFFF) {
                        var ubuf: [4]u8 = undefined;
                        if (std.unicode.utf8Encode(@intCast(cp), &ubuf)) |ulen| {
                            try out.appendSlice(ev.arena, ubuf[0..ulen]);
                            i = j + 1;
                            continue;
                        } else |_| {}
                    }
                }
                out.appendAssumeCapacity(src[i]);
                i += 1;
            },
            else => {
                out.appendAssumeCapacity(src[i]);
                i += 1;
            },
        }
    }
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, out.items));
}

/// args with the first as its text.
fn text_args(ev: *Eval, args: []const Value) Error![]const Value {
    if (args.len == 0) return args;
    const a = try ev.arena.dupe(Value, args);
    a[0] = try as_text(ev, a[0]);
    return a;
}

pub fn lib_gmatch(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return re_wrap(ev, "string.gmatch: ", .gmatch, .lua, try text_args(ev, args));
}

pub fn lib_gsub(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return re_wrap(ev, "string.gsub: ", .gsub, .lua, try text_args(ev, args));
}

/// Vals are the string and the next line's start (1-based).
fn lines_step(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = args;
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    const s = value.as_str(&ev.o, vals[0]);
    const start: usize = @intCast(vals[1].u.i);
    assert(start >= 1);
    if (start > s.len) return lib.ret1(ev, NIL);
    var last = start;
    while (last <= s.len and s[last - 1] != '\n') last += 1;
    assert(last >= start);
    var finish = last - 1;
    if (last <= s.len and finish >= start and s[finish - 1] == '\r') finish -= 1;
    const line = if (finish >= start) s[start - 1 .. finish] else "";
    vals[1] = value.int_value(@intCast(last + 1));
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, line));
}

pub fn lib_lines(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const s = try as_text(ev, lib.arg(args, 0));
    if (s.kind != .string) {
        const e = eval.throw(
            ev,
            try ev.arena.print(
                "string.lines: a string is required, got {s}",
                .{value.type_name(s)},
            ),
        );
        // After the error: the note belongs to its message.
        try origin.call_arg(ev, "string.lines", 0, s);
        return e;
    }
    const it = try lib.builtin(ev, "?", lines_step);
    const vals = try ev.arena.alloc(Value, 2);
    vals[0] = s;
    vals[1] = value.int_value(1);
    ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(it.u.func))] = vals;
    return lib.ret1(ev, it);
}

/// A registry entry's error: at the caller's line when Lua
/// called the function, else as it is.
fn registry_fail(ev: *Eval, from_lua: bool, msg: []const u8) Error {
    return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
}

fn text_like(v: Value) bool {
    return v.kind == .string or v.kind == .int or v.kind == .float;
}

/// S without the spaces at both ends.
pub fn lib_trim(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const from_lua = ev.builtin_lua;
    const s = try as_text(ev, lib.arg(args, 0));
    if (!text_like(s)) {
        return registry_fail(
            ev,
            from_lua,
            try ev.arena.print("string.trim(s): s is a string, got {s}", .{value.type_name(s)}),
        );
    }
    const t = value.as_str(&ev.o, try meta.tostring_value(ev, s));
    var out = try value.str_copy(&ev.o, ev.arena, std.mem.trim(u8, t, " \t\n\x0b\x0c\r"));
    if (s.taint_err != 0) out.taint_err = s.taint_err;
    return lib.ret1(ev, out);
}

/// S with every old as new, plain text; the text and the count.
pub fn lib_replace(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const from_lua = ev.builtin_lua;
    const s = try as_text(ev, lib.arg(args, 0));
    const old = lib.arg(args, 1);
    const new = lib.arg(args, 2);
    if (!text_like(s) or old.kind != .string or !text_like(new)) {
        return registry_fail(
            ev,
            from_lua,
            try ev.arena.print(
                "string.replace(s, old, new): s, old and new are strings, got {s}, {s} and {s}",
                .{ value.type_name(s), value.type_name(old), value.type_name(new) },
            ),
        );
    }
    const sv = try meta.tostring_value(ev, s);
    const wv = try meta.tostring_value(ev, new);
    const str_s = value.as_str(&ev.o, sv);
    const o = value.as_str(&ev.o, old);
    const w = value.as_str(&ev.o, wv);
    var n: i64 = 0;
    if (o.len == 0) return lib.ret2(ev, sv, value.int_value(0));
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var size: usize = 0;
    // bounded: i moves past each match
    while (std.mem.find(u8, str_s[i..], o)) |k| {
        size += k + w.len;
        if (size > STRING_MAX) {
            return registry_fail(
                ev,
                from_lua,
                try ev.arena.print(
                    "string.replace: the result passes {s} at replacement {d}; replace in " ++
                        "parts: {s}",
                    .{
                        try cm_regex.size_text(ev.arena, STRING_MAX),
                        n + 1,
                        try cm_regex.parts_hint(ev.arena, str_s.len),
                    },
                ),
            );
        }
        try b.appendSlice(ev.arena, str_s[i .. i + k]);
        try b.appendSlice(ev.arena, w);
        i += k + o.len;
        assert(i <= str_s.len);
        n += 1;
    }
    try b.appendSlice(ev.arena, str_s[i..]);
    var out = try value.str_copy(&ev.o, ev.arena, b.items);
    const taint = if (sv.taint_err != 0) sv.taint_err else wv.taint_err;
    if (taint != 0) out.taint_err = taint;
    return lib.ret2(ev, out, value.int_value(n));
}
fn lib_string_pred(
    ev: *Eval,
    args: []const Value,
    name: []const u8,
    comptime op: enum { starts_with, ends_with, contains },
) Error![]const Value {
    const from_lua = ev.builtin_lua;
    const s = try as_text(ev, lib.arg(args, 0));
    const needle = lib.arg(args, 1);
    if (!text_like(s) or needle.kind != .string) {
        return registry_fail(
            ev,
            from_lua,
            try ev.arena.print(
                "string.{s}(s, sub): s and sub are strings, got {s} and {s}",
                .{ name, value.type_name(s), value.type_name(needle) },
            ),
        );
    }
    const sv = try meta.tostring_value(ev, s);
    const hay = value.as_str(&ev.o, sv);
    const sub = value.as_str(&ev.o, needle);
    const hit = switch (op) {
        .starts_with => std.mem.startsWith(u8, hay, sub),
        .ends_with => std.mem.endsWith(u8, hay, sub),
        .contains => std.mem.find(u8, hay, sub) != null,
    };
    return lib.ret1(ev, value.bool_value(hit));
}

pub fn lib_starts_with(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return lib_string_pred(ev, args, "starts_with", .starts_with);
}

pub fn lib_ends_with(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return lib_string_pred(ev, args, "ends_with", .ends_with);
}

pub fn lib_contains(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return lib_string_pred(ev, args, "contains", .contains);
}
