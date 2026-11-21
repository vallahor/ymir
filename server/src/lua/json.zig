//! json.encode, json.decode, json.array, json.object and json.null. The values are walked twice:
//! once for the errors, in a fixed order (depth first, keys sorted), once to write the text.
const std = @import("std");
const assert = std.debug.assert;
const value = @import("value.zig");
const eval = @import("eval.zig");
const lib = @import("lib.zig");
const cm_json = @import("support/json.zig");

const Eval = eval.Eval;
const Value = value.Value;
const TableId = value.TableId;
const Objects = value.Objects;
const FuncId = value.FuncId;
const Error = value.Error;
const NIL = value.NIL;

pub const DEPTH_MAX = 64;
/// The JSON node limit, with the call's argument node.
pub const NODES_MAX = 65536;
pub const ARRAY_ITEMS_MAX = 16384;
pub const OBJECT_KEYS_MAX = 4096;
/// The longest string, key and JSON text (1 MiB).
pub const TEXT_MAX = 1 << 20;

/// A key of an object being written, in `Eval.json_pairs` (a stack shared by the nesting).
pub const Pair = struct { key: value.Str, v: Value };

/// The first walk.
const Walk = struct {
    null_table: TableId,
    nodes: u32 = 1, // the registry's node of the argument list
    ancestors: [DEPTH_MAX + 1]TableId = undefined,
    /// The first error json_from_nodes gives, in node order: it counts only when the walk
    /// passes, and only for the first argument (json_text converts that one).
    late: ?[]const u8 = null,
    record: bool = true,

    fn fail_late(w: *Walk, msg: []const u8) void {
        if (w.record and w.late == null) w.late = msg;
    }
};

/// Table entries in next() order: the array part, then the hash part in insertion order.
pub const Entries = struct {
    i: usize = 0,

    pub fn next(it: *Entries, o: *const Objects, t: TableId) ?value.Next {
        const s = o.tables.slice();
        const ti = @backingInt(t);
        const arr = s.items(.arr)[ti].items;
        while (it.i < arr.len) {
            const i = it.i;
            it.i += 1;
            if (arr[i].kind != .nil) return .{ .k = value.int_value(@as(i64, @intCast(i)) + 1), .v = arr[i] };
        }
        const keys = s.items(.keys)[ti].items;
        const vals = s.items(.vals)[ti].items;
        while (it.i - arr.len < keys.len) {
            const j = it.i - arr.len;
            it.i += 1;
            if (vals[j].kind != .nil) return .{ .k = keys[j], .v = vals[j] };
        }
        return null;
    }
};

/// The keys of a table, counted for the array or object decision.
const Census = struct { count: u32 = 0, ints: u32 = 0, max: i64 = 0, other: bool = false };

fn census(o: *const Objects, t: TableId, limit: u32) ?Census {
    var c: Census = .{};
    var it: Entries = .{};
    while (it.next(o, t)) |e| {
        c.count += 1;
        if (c.count > limit) return null;
        if (e.k.kind != .int or e.k.u.i < 1) {
            c.other = true;
        } else {
            c.ints += 1;
            c.max = @max(c.max, e.k.u.i);
        }
    }
    return c;
}

/// The errors of value v at depth, in its order. Recursion is bounded
/// by DEPTH_MAX.
fn extract(o: *const Objects, w: *Walk, v: Value, depth: u32) ?[]const u8 {
    if (depth > DEPTH_MAX) return "JSON depth limit (64)";
    if (w.nodes == NODES_MAX) return "JSON node limit (65536)";
    w.nodes += 1;
    switch (v.kind) {
        .bool, .int => return null,
        .float => {
            if (!std.math.isFinite(v.u.f)) w.fail_late("non-finite JSON number");
            return null;
        },
        .string => {
            if (v.n > TEXT_MAX) w.fail_late("oversized JSON string");
            return null;
        },
        .nil, .function, .thread, .pending => {
            w.fail_late("not a JSON value");
            return null;
        },
        .table => {},
    }
    const t = v.u.t;
    if (t == w.null_table) return null;
    for (w.ancestors[0..depth]) |a| {
        if (a == t) return "cyclic JSON value";
    }
    w.ancestors[depth] = t;
    return extract_table(o, w, t, depth);
}

fn extract_table(o: *const Objects, w: *Walk, t: TableId, depth: u32) ?[]const u8 {
    const meta = o.tables.items(.meta)[@backingInt(t)];
    const array = meta == .array;
    const c = census(o, t, ARRAY_ITEMS_MAX) orelse return "JSON cardinality limit";
    var object = meta == .object or c.other;
    if (!array and object and c.ints > 0 and c.max == c.ints) {
        // an array part and string keys: no JSON form, after the walk
        w.fail_late("object keys must be strings");
        for (1..c.ints + 1) |n| {
            if (extract(o, w, value.raw_get(o, t, value.int_value(@intCast(n))), depth + 1)) |e| return e;
        }
        var it: Entries = .{};
        while (it.next(o, t)) |e| {
            if (e.k.kind == .int and e.k.u.i >= 1) continue;
            if (e.k.kind != .string) return "object keys must be strings";
            if (extract(o, w, e.v, depth + 1)) |x| return x;
        }
        return null;
    }
    if (array and (object or c.max != c.count)) return "array must have contiguous integer keys";
    if (!array and c.count == 0) object = true;
    if (object and c.count > OBJECT_KEYS_MAX) return "JSON cardinality limit";
    if (!object and c.max != c.count) return "sparse JSON array";
    if (object) {
        var it: Entries = .{};
        while (it.next(o, t)) |e| {
            if (e.k.kind != .string) return "object keys must be strings";
            if (e.k.n > TEXT_MAX) w.fail_late("oversized JSON key");
            if (extract(o, w, e.v, depth + 1)) |x| return x;
        }
        return null;
    }
    for (1..c.count + 1) |n| {
        if (extract(o, w, value.raw_get(o, t, value.int_value(@intCast(n))), depth + 1)) |e| return e;
    }
    return null;
}

/// Whether table t (one json.encode accepts) is a JSON object, else an array.
pub fn is_object(o: *const Objects, t: TableId) bool {
    switch (o.tables.items(.meta)[@backingInt(t)]) {
        .array => return false,
        .object => return true,
        else => {},
    }
    var it: Entries = .{};
    var count: u32 = 0;
    while (it.next(o, t)) |e| {
        if (e.k.kind != .int or e.k.u.i < 1) return true;
        count += 1;
    }
    return count == 0;
}

/// json.encode of args: the text, in
/// `ev.json_buf` until the next call, or the Lua error.
pub fn encode(ev: *Eval, args: []const Value) Error![]const u8 {
    const from_lua = ev.builtin_lua; // error(msg, 2) has no position when a builtin called it
    try eval.check_stop(ev, 0);
    var w: Walk = .{ .null_table = ev.json_null };
    for (args, 0..) |a, i| {
        w.record = i == 0;
        if (extract(&ev.o, &w, a, 0)) |msg| return eval.throw(ev, msg);
    }
    const v = lib.arg(args, 0);
    switch (v.kind) {
        .nil => return "null",
        .function, .thread, .pending => {
            const msg = try std.fmt.allocPrint(ev.arena, "json.encode: {s} is not a JSON value", .{value.type_name(v)});
            return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
        },
        else => {},
    }
    if (w.late) |msg| return eval.throw(ev, msg);
    ev.json_buf.clearRetainingCapacity();
    if (!try write(ev, v)) return eval.throw(ev, "JSON value limit (1 MiB)");
    assert(ev.json_buf.items.len <= TEXT_MAX);
    return ev.json_buf.items;
}

/// Writes v (checked by extract) to `ev.json_buf`; false past the JSON value limit. Recursion is
/// bounded by DEPTH_MAX, as extract checked.
fn write(ev: *Eval, v: Value) Error!bool {
    const out = &ev.json_buf;
    switch (v.kind) {
        .bool => try out.appendSlice(ev.arena, if (v.u.b) "true" else "false"),
        .int => {
            var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            try out.appendSlice(ev.arena, value.int_text(&buf, v.u.i));
        },
        .float => {
            var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
            try out.appendSlice(ev.arena, cm_json.json_float_text(&buf, v.u.f).?);
        },
        .string => try cm_json.write_string(ev.arena, out, value.as_str(&ev.o, v)),
        .table => {
            if (v.u.t == ev.json_null) {
                try out.appendSlice(ev.arena, "null");
            } else if (is_object(&ev.o, v.u.t)) {
                if (!try write_object(ev, v.u.t)) return false;
            } else {
                if (!try write_array(ev, v.u.t)) return false;
            }
        },
        .nil, .function, .thread, .pending => unreachable, // extract refused them
    }
    return out.items.len <= TEXT_MAX;
}

fn write_array(ev: *Eval, t: TableId) Error!bool {
    try ev.json_buf.append(ev.arena, '[');
    const n = ev.o.tables.items(.arr)[@backingInt(t)].items.len;
    var i: usize = 1;
    // the items are 1..count; the array part may not hold them all (keys set out of order)
    while (true) : (i += 1) {
        const item = value.raw_get(&ev.o, t, value.int_value(@intCast(i)));
        if (item.kind == .nil) break;
        if (i > 1) try ev.json_buf.append(ev.arena, ',');
        if (!try write(ev, item)) return false;
    }
    assert(i > n);
    try ev.json_buf.append(ev.arena, ']');
    return true;
}

fn key_less(o: *const Objects, a: Pair, b: Pair) bool {
    const bytes = o.bytes.items;
    return std.mem.lessThan(u8, bytes[@backingInt(a.key.id)..][0..a.key.n], bytes[@backingInt(b.key.id)..][0..b.key.n]);
}

/// An object with its keys sorted by their bytes (unparse sort_maps_by_key); keys made equal by
/// the UTF-8 repair keep the last value.
fn write_object(ev: *Eval, t: TableId) Error!bool {
    const start = ev.json_pairs.items.len;
    defer ev.json_pairs.shrinkRetainingCapacity(start);
    var it: Entries = .{};
    while (it.next(&ev.o, t)) |e| {
        var key = value.str_of(e.k);
        if (try cm_json.valid_utf8(ev.arena, value.as_str(&ev.o, e.k))) |fixed| {
            key = value.str_of(try value.str_copy(&ev.o, ev.arena, fixed));
        }
        try ev.json_pairs.append(ev.arena, .{ .key = key, .v = e.v });
    }
    const end = ev.json_pairs.items.len;
    std.mem.sort(Pair, ev.json_pairs.items[start..end], &ev.o, key_less);
    try ev.json_buf.append(ev.arena, '{');
    var first = true;
    for (start..end) |i| {
        // resolved again each time: the nested objects push and pop above end
        const p = ev.json_pairs.items[i];
        if (i + 1 < end and !key_less(&ev.o, p, ev.json_pairs.items[i + 1])) continue;
        if (!first) try ev.json_buf.append(ev.arena, ',');
        first = false;
        try cm_json.write_string(ev.arena, &ev.json_buf, value.as_str(&ev.o, value.str_value(p.key)));
        try ev.json_buf.append(ev.arena, ':');
        if (!try write(ev, p.v)) return false;
    }
    try ev.json_buf.append(ev.arena, '}');
    return true;
}

/// json.encode(v).
pub fn lib_encode(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const s = try encode(ev, args);
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, s));
}

/// Json.array(t) and json.object(t) tag t (a new table for nil or false).
fn tag(ev: *Eval, args: []const Value, meta: value.Meta) Error![]const Value {
    var v = lib.arg(args, 0);
    if (v.kind == .nil or (v.kind == .bool and !v.u.b)) v = value.table_value(try value.new_table(&ev.o, ev.arena, 0, .none));
    if (v.kind != .table) {
        return eval.rt_errorf(ev, eval.current_line(ev), "bad argument #1 to 'setmeta' (table expected, got {s})", .{value.type_name(v)});
    }
    ev.o.tables.items(.meta)[@backingInt(v.u.t)] = meta;
    return lib.ret1(ev, v);
}

pub fn lib_array(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return tag(ev, args, .array);
}

pub fn lib_object(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return tag(ev, args, .object);
}

/// The json table and its null.
pub fn setup(ev: *Eval) Error!void {
    const j = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "json", value.table_value(j));
    try lib.set_fn(ev, j, "array", lib_array);
    try lib.set_fn(ev, j, "object", lib_object);
    ev.json_null = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, j, "null", value.table_value(ev.json_null));
    try lib.set_fn(ev, j, "encode", lib_encode);
    try lib.set_fn(ev, j, "decode", lib_decode);
}
// ---- json.decode (RFC 8259 JSON): the values are built while parsing, without a node tree. ----

const ParseError = error{ Unexpected, OutOfRange };

/// The parser over the text: a string value of the byte store, re-read at each use, as a new
/// string may move the store.
const Decoder = struct {
    ev: *Eval,
    text: Value,
    len: u32,
    at: u32,
    cur: cm_json.Token,
    prev: cm_json.TokenKind = .eof,
    integers: bool,
    nodes: u32 = 0,
    /// The first json_to_nodes error; it counts only when the parse passes.
    late: ?[]const u8 = null,

    fn src(d: *const Decoder) []const u8 {
        return value.as_str(&d.ev.o, d.text)[0..d.len];
    }

    fn advance(d: *Decoder) void {
        d.prev = d.cur.kind;
        d.cur = cm_json.next_token(d.src(), &d.at);
    }

    fn expect(d: *Decoder, kind: cm_json.TokenKind) ParseError!void {
        const k = d.cur.kind;
        if (k == .eof or k == .invalid) return error.Unexpected;
        d.advance();
        if (k != kind) return error.Unexpected;
    }

    fn node(d: *Decoder) void {
        if (d.nodes >= NODES_MAX) d.fail_late("JSON depth/node limit");
        d.nodes += 1;
    }

    fn fail_late(d: *Decoder, msg: []const u8) void {
        if (d.late == null) d.late = msg;
    }

    fn string(d: *Decoder, t: cm_json.Token) Error!Value {
        const ev = d.ev;
        const quoted = d.src()[t.start..t.end];
        if (std.mem.findScalar(u8, quoted, '\\') == null) return value.str_copy(&ev.o, ev.arena, quoted[1 .. quoted.len - 1]);
        ev.json_buf.clearRetainingCapacity();
        try cm_json.unquote(ev.arena, &ev.json_buf, quoted);
        return value.str_copy(&ev.o, ev.arena, ev.json_buf.items);
    }

    /// parse_value; recursion is bounded by the depth preflight checked.
    fn parse_value(d: *Decoder, depth: u32) (Error || ParseError)!Value {
        assert(depth <= cm_json.DECODE_DEPTH_MAX);
        const t = d.cur;
        switch (t.kind) {
            .null, .false, .true, .integer, .float, .string => {
                d.node();
                d.advance();
            },
            .open_bracket => return d.parse_array(depth),
            .open_brace => return d.parse_object(depth),
            else => return error.Unexpected,
        }
        const text = d.src()[t.start..t.end];
        switch (t.kind) {
            .null => return value.table_value(d.ev.json_null),
            .false => return value.FALSE,
            .true => return value.TRUE,
            .string => return d.string(t),
            .integer => if (d.integers) {
                const n = std.fmt.parseInt(i64, text, 10) catch return error.OutOfRange;
                return value.int_value(n);
            },
            else => {},
        }
        const f = std.fmt.parseFloat(f64, text) catch return error.OutOfRange;
        if (std.math.isNan(f) or std.math.isInf(f)) return error.OutOfRange;
        if (f == 0) {
            // Do not silently turn a nonzero mantissa into zero on underflow.
            for (text) |c| {
                if (c == 'e' or c == 'E') break;
                if (c >= '1' and c <= '9') return error.OutOfRange;
            }
        }
        // json_whole_numbers: when every number is read as a float, the whole ones within 2^53
        // become integers again.
        if (!d.integers and @abs(f) <= 1 << 53 and f == @trunc(f)) return value.int_value(@intFromFloat(f));
        return value.float_value(f);
    }

    fn parse_array(d: *Decoder, depth: u32) (Error || ParseError)!Value {
        const ev = d.ev;
        d.node();
        try d.expect(.open_bracket);
        const t = try value.new_table(&ev.o, ev.arena, 0, .array);
        var n: i64 = 0;
        // Each pass reads one value or fails.
        while (d.cur.kind != .close_bracket) {
            const v = try d.parse_value(depth + 1);
            n += 1;
            try value.raw_set(&ev.o, ev.arena, t, value.int_value(n), v);
            if (d.cur.kind != .comma) break;
            d.advance();
        }
        if (d.prev == .comma) return error.Unexpected;
        try d.expect(.close_bracket);
        if (n > ARRAY_ITEMS_MAX) d.fail_late("JSON array cardinality limit");
        return value.table_value(t);
    }

    fn parse_object(d: *Decoder, depth: u32) (Error || ParseError)!Value {
        const ev = d.ev;
        d.node();
        try d.expect(.open_brace);
        const t = try value.new_table(&ev.o, ev.arena, 0, .object);
        var n: u32 = 0;
        while (d.cur.kind != .close_brace) {
            const key_token = d.cur;
            try d.expect(.string);
            const key = try d.string(key_token);
            try d.expect(.colon);
            const v = try d.parse_value(depth + 1);
            if (value.raw_get(&ev.o, t, key).kind != .nil) return error.Unexpected; // a duplicate key
            try value.raw_set(&ev.o, ev.arena, t, key, v);
            n += 1;
            if (d.cur.kind != .comma) break;
            d.advance();
        }
        if (d.prev == .comma) return error.Unexpected;
        try d.expect(.close_brace);
        if (n > OBJECT_KEYS_MAX) d.fail_late("JSON object cardinality limit");
        return value.table_value(t);
    }
};

/// json_parse and json_to_nodes on the first len bytes of string s: the value, or the error text.
fn parse(ev: *Eval, s: Value, len: u32, integers: bool) (Error || ParseError)!union(enum) { ok: Value, err: []const u8 } {
    const src = value.as_str(&ev.o, s)[0..len];
    var d: Decoder = .{ .ev = ev, .text = s, .len = len, .at = cm_json.first_offset(src), .cur = undefined, .integers = integers };
    d.cur = cm_json.next_token(src, &d.at);
    const v = try d.parse_value(0);
    if (d.cur.kind != .eof) return error.Unexpected;
    if (d.late) |msg| return .{ .err = msg };
    return .{ .ok = v };
}

/// json_decode_text: the value of the first len bytes of string s, or the error text.
pub fn decode_text(ev: *Eval, s: Value, len: u32) Error!union(enum) { ok: Value, err: []const u8 } {
    if (len > TEXT_MAX) return .{ .err = "value exceeds 1 MiB" };
    if (cm_json.preflight(value.as_str(&ev.o, s)[0..len])) |msg| return .{ .err = msg };
    const r = parse(ev, s, len, true) catch |e| switch (e) {
        // An integer past i64: every number read as a float.
        error.OutOfRange => parse(ev, s, len, false) catch |e2| switch (e2) {
            error.OutOfRange => return .{ .err = "JSON number out of supported range (past a 64-bit float)" },
            error.Unexpected => return .{ .err = "JSON decode failed" },
            else => |x| return x,
        },
        error.Unexpected => return .{ .err = "JSON decode failed" },
        else => |x| return x,
    };
    return switch (r) {
        .ok => |v| .{ .ok = v },
        .err => |m| .{ .err = m },
    };
}

/// json.decode(s) (json_decode_entry): a bash text's facts line, a cut text and tools.read's
/// numbered lines get their own errors.
pub fn decode(ev: *Eval, v: Value) Error!Value {
    const from_lua = ev.builtin_lua;
    try eval.check_stop(ev, 0);
    if (v.kind != .string) {
        return eval.throw(ev, try std.fmt.allocPrint(ev.arena, "bad argument #1 to '?' (string expected, got {s})", .{value.type_name(v)}));
    }
    const first = switch (try decode_text(ev, v, v.n)) {
        .ok => |x| return x,
        .err => |m| m,
    };
    const s = value.as_str(&ev.o, v);
    if (std.mem.find(u8, s, "[ymir: output cut here;")) |at| {
        const end = std.mem.findScalar(u8, s[at..], '\n') orelse s.len - at;
        const msg = try std.fmt.allocPrint(ev.arena, "json.decode: {s}", .{s[at..][0..end]});
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    if (db_cut(s)) {
        const msg = "json.decode: db{} cut this cell at 4000 bytes, so it is no whole JSON. Select the part you need in SQL: json_extract(data,'$.path'), json_each(data,'$.list') or substr(x, from, n)";
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    if (std.mem.findLast(u8, s, "\n[exit 0 \u{B7} ")) |last| {
        if (s.len - (last + 1) < 400) {
            switch (try decode_text(ev, v, @intCast(last + 1))) {
                .ok => |x| return x,
                .err => |m| return eval.throw(ev, m),
            }
        }
    }
    if (read_numbered(s)) {
        const msg = "json.decode: the text has tools.read's line numbers (\"     1\\t...\"): read_all(path) gives the bytes, read_json(path) and jsonl(path) the values";
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    return eval.throw(ev, first);
}

/// "… (N bytes; substr(col, K, N) reads on)" at the end.
fn db_cut(s: []const u8) bool {
    const tail = ", N) reads on)";
    const head = "\u{2026} (";
    if (!std.mem.endsWith(u8, s, tail)) return false;
    const i = std.mem.findLast(u8, s, head) orelse return false;
    if (i + head.len > s.len - tail.len) return false;
    var rest = s[i + head.len .. s.len - tail.len];
    var k = digits(rest) orelse return false;
    rest = rest[k..];
    const mid = " bytes; substr(col, ";
    if (!std.mem.startsWith(u8, rest, mid)) return false;
    rest = rest[mid.len..];
    k = digits(rest) orelse return false;
    return k == rest.len;
}

fn digits(s: []const u8) ?usize {
    var k: usize = 0;
    while (k < s.len and s[k] >= '0' and s[k] <= '9') k += 1;
    return if (k > 0) k else null;
}

/// Lua's '^%s*%d+\t', or read's page head ("path: P\nlines: ").
fn read_numbered(s: []const u8) bool {
    if (std.mem.startsWith(u8, s, "path: ")) {
        if (std.mem.findScalar(u8, s, '\n')) |nl| {
            if (std.mem.startsWith(u8, s[nl + 1 ..], "lines: ")) return true;
        }
    }
    var i: usize = 0;
    while (i < s.len and std.mem.findScalar(u8, " \t\n\x0B\x0C\r", s[i]) != null) i += 1;
    const k = i;
    while (i < s.len and s[i] >= '0' and s[i] <= '9') i += 1;
    return i > k and i < s.len and s[i] == '\t';
}

pub fn lib_decode(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    return lib.ret1(ev, try decode(ev, lib.arg(args, 0)));
}
