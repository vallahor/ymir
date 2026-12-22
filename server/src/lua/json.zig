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
/// The default of `Eval.json_text_max_mib`: the longest string, key and JSON text.
pub const TEXT_MAX_MIB: u32 = 1;
/// The most `Eval.json_text_max_mib` can be: a JSON text fits a u32 length.
pub const TEXT_MAX_MIB_MAX: u32 = 1 << 11;

fn text_max(ev: *const Eval) u32 {
    assert(ev.json_text_max_mib >= 1);
    assert(ev.json_text_max_mib < TEXT_MAX_MIB_MAX);
    return ev.json_text_max_mib << 20;
}

/// A key of an object being written, in `Eval.json_pairs` (a stack shared by the nesting).
pub const Pair = struct { key: value.Str, v: Value };

/// Cardinality limits for `encode_with_limits` (defaults match `json.encode`).
pub const EncodeLimits = struct {
    nodes_max: u32 = NODES_MAX,
    array_items_max: u32 = ARRAY_ITEMS_MAX,
    object_keys_max: u32 = OBJECT_KEYS_MAX,
};

/// The first walk.
const Walk = struct {
    null_table: TableId,
    text_max: u32,
    limits: EncodeLimits = .{},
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
            if (arr[i].kind != .nil) return .{
                .k = value.int_value(@as(i64, @intCast(i)) + 1),
                .v = arr[i],
            };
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
    if (w.nodes >= w.limits.nodes_max) return "JSON node limit (65536)";
    w.nodes += 1;
    switch (v.kind) {
        .bool, .int => return null,
        .float => {
            if (!std.math.isFinite(v.u.f)) w.fail_late("non-finite JSON number");
            return null;
        },
        .string => {
            if (v.n > w.text_max) w.fail_late("oversized JSON string");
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
    const c = census(o, t, w.limits.array_items_max) orelse return "JSON cardinality limit";
    var object = meta == .object or c.other;
    if (!array and object and c.ints > 0 and c.max == c.ints) {
        // an array part and string keys: no JSON form, after the walk
        w.fail_late("object keys must be strings");
        for (1..c.ints + 1) |n| {
            if (extract(
                o,
                w,
                value.raw_get(o, t, value.int_value(@intCast(n))),
                depth + 1,
            )) |e| return e;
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
    if (object and c.count > w.limits.object_keys_max) return "JSON cardinality limit";
    if (!object and c.max != c.count) return "sparse JSON array";
    if (object) {
        var it: Entries = .{};
        while (it.next(o, t)) |e| {
            if (e.k.kind != .string) return "object keys must be strings";
            if (e.k.n > w.text_max) w.fail_late("oversized JSON key");
            if (extract(o, w, e.v, depth + 1)) |x| return x;
        }
        return null;
    }
    for (1..c.count + 1) |n| {
        if (extract(o, w, value.raw_get(o, t, value.int_value(@intCast(n))), depth +
            1)) |e| return e;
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
    return encode_with_limits(ev, args, .{});
}

/// Like `encode`, with explicit node and cardinality limits (used by `store()`).
pub fn encode_with_limits(ev: *Eval, args: []const Value, limits: EncodeLimits) Error![]const u8 {
    const from_lua = ev.builtin_lua; // error(msg, 2) has no position when a builtin called it
    try eval.check_stop(ev, 0);
    try eval.force_values_lazy(ev, args);
    var w: Walk = .{ .null_table = ev.json_null, .text_max = text_max(ev), .limits = limits };
    for (args, 0..) |a, i| {
        w.record = i == 0;
        if (extract(&ev.o, &w, a, 0)) |msg| return eval.throw(ev, msg);
    }
    const v = lib.arg(args, 0);
    switch (v.kind) {
        .nil => return "null",
        .function, .thread, .pending => {
            const msg = try ev.arena.print(
                "json.encode: {s} is not a JSON value",
                .{value.type_name(v)},
            );
            return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
        },
        else => {},
    }
    if (w.late) |msg| return eval.throw(ev, msg);
    ev.json_buf.clearRetainingCapacity();
    if (!try write(ev, v)) return eval.throw(
        ev,
        try ev.arena.print("JSON value limit ({d} MiB)", .{ev.json_text_max_mib}),
    );
    assert(ev.json_buf.items.len <= text_max(ev));
    return ev.json_buf.items;
}

/// The JSON text of `v`, equal for values with equal content, in `ev.json_buf` until the next call.
/// Null when `v` has no JSON text (it holds a function, or it is over a limit).
pub fn content_text(ev: *Eval, v: Value) Error!?[]const u8 {
    try eval.force_values_lazy(ev, &.{v});
    var w: Walk = .{ .null_table = ev.json_null, .text_max = text_max(ev), .limits = .{} };
    if (v.kind != .table or extract(&ev.o, &w, v, 0) != null or w.late != null) return null;
    ev.json_buf.clearRetainingCapacity();
    return if (try write(ev, v)) ev.json_buf.items else null;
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
    return out.items.len <= text_max(ev);
}

fn write_array(ev: *Eval, t: TableId) Error!bool {
    try ev.json_buf.append(ev.arena, '[');
    const n = ev.o.tables.items(.arr)[@backingInt(t)].items.len;
    var i: usize = 1;
    // the items are 1..count; the array part may not hold them all (keys set out of order)
    // Bounded by the table's integer keys: the first absent one ends the loop.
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
    return std.mem.lessThan(
        u8,
        bytes[@backingInt(a.key.id)..][0..a.key.n],
        bytes[@backingInt(b.key.id)..][0..b.key.n],
    );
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
        try cm_json.write_string(
            ev.arena,
            &ev.json_buf,
            value.as_str(&ev.o, value.str_value(p.key)),
        );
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
    if (v.kind == .nil or (v.kind == .bool and !v.u.b)) v = value.table_value(
        try value.new_table(&ev.o, ev.arena, 0, .none),
    );
    if (v.kind != .table) {
        return eval.rt_errorf(
            ev,
            eval.current_line(ev),
            "bad argument #1 to 'setmeta' (table expected, got {s})",
            .{value.type_name(v)},
        );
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

/// The value of a JSON text, or the error text.
pub const Decoded = union(enum) { ok: Value, err: []const u8 };

/// The parser over the tokens of std.json.Scanner. The scanner reads a slice of the byte store:
/// `parse` reserves room in the store for every string of the text first, so the store does not
/// move while the scanner reads it. The scanner checks the grammar, the white space (SP, HT, LF
/// and CR), UTF-8 and the \u escapes (no lone surrogate); the depth, node and cardinality limits
/// and the duplicate keys are checked here.
const Decoder = struct {
    ev: *Eval,
    scanner: *std.json.Scanner,
    integers: bool,
    nodes: u32 = 0,
    /// The first json_to_nodes error; it counts only when the parse passes.
    late: ?[]const u8 = null,

    fn next(d: *Decoder) ParseError!std.json.Token {
        return d.scanner.next() catch |e| switch (e) {
            error.SyntaxError, error.UnexpectedEndOfInput => error.Unexpected,
            // The input is complete: the scanner asks for no more.
            error.BufferUnderrun => unreachable,
            // The stack has room for DEPTH_MAX + 1 levels and the depth check stops there.
            error.OutOfMemory => unreachable,
        };
    }

    fn node(d: *Decoder) void {
        const max_nodes: u32 = NODES_MAX * d.ev.json_text_max_mib;
        if (d.nodes >= max_nodes) d.fail_late("JSON depth/node limit");
        d.nodes += 1;
    }

    fn fail_late(d: *Decoder, msg: []const u8) void {
        if (d.late == null) d.late = msg;
    }

    /// The string that starts with token `first`: a string without escapes is one `.string`
    /// token, a slice of the text, so its bytes stay where they are (str_copy does not copy a
    /// part of the store). Escapes come as parts, joined in `json_buf`.
    fn string(d: *Decoder, first: std.json.Token) (Error || ParseError)!Value {
        const ev = d.ev;
        if (first == .string) return value.str_copy(&ev.o, ev.arena, first.string);
        ev.json_buf.clearRetainingCapacity();
        var t = first;
        // Each part takes at least one byte of the text: the text bounds the loop.
        while (true) {
            switch (t) {
                .partial_string => |s| try ev.json_buf.appendSlice(ev.arena, s),
                .partial_string_escaped_1 => |b| try ev.json_buf.appendSlice(ev.arena, &b),
                .partial_string_escaped_2 => |b| try ev.json_buf.appendSlice(ev.arena, &b),
                .partial_string_escaped_3 => |b| try ev.json_buf.appendSlice(ev.arena, &b),
                .partial_string_escaped_4 => |b| try ev.json_buf.appendSlice(ev.arena, &b),
                .string => |s| {
                    try ev.json_buf.appendSlice(ev.arena, s);
                    break;
                },
                else => return error.Unexpected,
            }
            t = try d.next();
        }
        return value.str_copy(&ev.o, ev.arena, ev.json_buf.items);
    }

    /// parse_value on the value that starts with token t; recursion is bounded by the depth
    /// check of parse_array and parse_object.
    fn parse_value(d: *Decoder, t: std.json.Token) (Error || ParseError)!Value {
        // An '[' or '{' token is on the stack already; `deeper` stops the next level.
        assert(d.scanner.stackHeight() <= cm_json.DECODE_DEPTH_MAX + 1);
        switch (t) {
            .array_begin => return d.parse_array(),
            .object_begin => return d.parse_object(),
            .null, .false, .true, .number => {},
            .string, .partial_string => {},
            .partial_string_escaped_1, .partial_string_escaped_2 => {},
            .partial_string_escaped_3, .partial_string_escaped_4 => {},
            else => return error.Unexpected,
        }
        d.node();
        switch (t) {
            .null => return value.table_value(d.ev.json_null),
            .false => return value.FALSE,
            .true => return value.TRUE,
            .number => |text| return d.number(text),
            else => return d.string(t),
        }
    }

    fn number(d: *Decoder, text: []const u8) ParseError!Value {
        const integer = std.mem.findAny(u8, text, ".eE") == null;
        if (integer and d.integers) {
            const n = std.fmt.parseInt(i64, text, 10) catch return error.OutOfRange;
            return value.int_value(n);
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
        if (!d.integers and @abs(f) <= 1 << 53 and f == @trunc(f)) return value.int_value(
            @intFromFloat(f),
        );
        return value.float_value(f);
    }

    /// The depth limit: the error text is preflight's, which runs when the parse fails.
    fn deeper(d: *Decoder) ParseError!void {
        if (d.scanner.stackHeight() > cm_json.DECODE_DEPTH_MAX) return error.Unexpected;
    }

    fn parse_array(d: *Decoder) (Error || ParseError)!Value {
        const ev = d.ev;
        d.node();
        try d.deeper();
        const t = try value.new_table(&ev.o, ev.arena, 0, .array);
        var n: i64 = 0;
        // Each pass reads one value or fails; the scanner checks the commas.
        while (true) {
            const first = try d.next();
            if (first == .array_end) break;
            const v = try d.parse_value(first);
            n += 1;
            try value.raw_set(&ev.o, ev.arena, t, value.int_value(n), v);
        }
        const max_items: u32 = ARRAY_ITEMS_MAX * d.ev.json_text_max_mib;
        if (n > max_items) d.fail_late("JSON array cardinality limit");
        return value.table_value(t);
    }

    fn parse_object(d: *Decoder) (Error || ParseError)!Value {
        const ev = d.ev;
        d.node();
        try d.deeper();
        const t = try value.new_table(&ev.o, ev.arena, 0, .object);
        var n: u32 = 0;
        // Each pass reads one key and its value or fails; the scanner checks ':' and ','.
        while (true) {
            const first = try d.next();
            if (first == .object_end) break;
            const key = try d.string(first);
            const v = try d.parse_value(try d.next());
            // The duplicate check comes after the value: an error in the value comes first.
            const k: value.StrKey = .{
                .s = value.str_of(key),
                .hash = value.str_hash(value.as_str(&ev.o, key)),
            };
            if (!try value.raw_add_key(&ev.o, ev.arena, t, k, v)) return error.Unexpected;
            n += 1;
        }
        if (n > OBJECT_KEYS_MAX * d.ev.json_text_max_mib) d.fail_late("JSON object cardinality limit");
        return value.table_value(t);
    }
};

/// json_parse and json_to_nodes on the first len bytes of string s: the value, or the error text.
fn parse(ev: *Eval, s: Value, len: u32, integers: bool) (Error || ParseError)!Decoded {
    // The decoded strings are no longer than the text: with this room no string moves the store.
    if (ev.o.bytes.items.len + len > std.math.maxInt(u32)) return error.OutOfMemory;
    try ev.o.ensure_bytes(ev.arena, len);
    const bytes = ev.o.bytes.items.ptr;
    defer assert(ev.o.bytes.items.ptr == bytes);
    const src = value.as_str(&ev.o, s)[0..len];
    // The nesting stack: one bit per level. ArrayList takes at least a cache line (128 bytes on
    // some targets) at its first growth.
    var stack_buffer: [256]u8 = undefined;
    var stack_memory: std.heap.FixedBufferAllocator = .init(&stack_buffer);
    var scanner: std.json.Scanner = .initCompleteInput(
        stack_memory.allocator(),
        src[cm_json.first_offset(src)..],
    );
    scanner.ensureTotalStackCapacity(cm_json.DECODE_DEPTH_MAX + 1) catch unreachable;
    var d: Decoder = .{ .ev = ev, .scanner = &scanner, .integers = integers };
    const v = try d.parse_value(try d.next());
    if (try d.next() != .end_of_document) return error.Unexpected;
    if (d.late) |msg| return .{ .err = msg };
    return .{ .ok = v };
}

/// The error text of a text that did not parse. preflight's errors (the size, UTF-8, control
/// bytes, a token, the nesting, the depth, an escape) come before the parse's in every text,
/// and the scanner does not tell them apart: preflight keeps those checks and their texts.
fn decode_error(ev: *Eval, s: Value, len: u32, parse_error: []const u8) Decoded {
    return .{ .err = cm_json.preflight(value.as_str(&ev.o, s)[0..len]) orelse parse_error };
}

/// json_decode_text: the value of the first len bytes of string s, or the error text.
pub fn decode_text(ev: *Eval, s: Value, len: u32) Error!Decoded {
    if (len > text_max(ev)) return .{
        .err = try ev.arena.print("value exceeds {d} MiB", .{ev.json_text_max_mib}),
    };
    const range = "JSON number out of supported range (past a 64-bit float)";
    return parse(ev, s, len, true) catch |e| switch (e) {
        // An integer past i64: every number read as a float.
        error.OutOfRange => parse(ev, s, len, false) catch |e2| switch (e2) {
            error.OutOfRange => decode_error(ev, s, len, range),
            error.Unexpected => decode_error(ev, s, len, "JSON decode failed"),
            else => |x| x,
        },
        error.Unexpected => decode_error(ev, s, len, "JSON decode failed"),
        else => |x| x,
    };
}

/// json.decode(s) (json_decode_entry): a run{} text's facts line, a cut text and read{}'s
/// numbered lines get their own errors.
pub fn decode(ev: *Eval, v: Value) Error!Value {
    const from_lua = ev.builtin_lua;
    try eval.check_stop(ev, 0);
    if (v.kind != .string) {
        return eval.throw(
            ev,
            try ev.arena.print(
                "bad argument #1 to '?' (string expected, got {s})",
                .{value.type_name(v)},
            ),
        );
    }
    const first = switch (try decode_text(ev, v, v.n)) {
        .ok => |x| return x,
        .err => |m| m,
    };
    const s = value.as_str(&ev.o, v);
    if (std.mem.find(u8, s, "[ymir: output cut here;")) |at| {
        const end = std.mem.findScalar(u8, s[at..], '\n') orelse (s.len - at);
        const msg = try ev.arena.print("json.decode: {s}", .{s[at..][0..end]});
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    if (db_cut(s)) {
        const msg = "json.decode: db{} cut this cell at 4000 bytes, so it is no whole JSON. " ++
            "Select the part you need in SQL: json_extract(data,'$.path'), " ++
            "json_each(data,'$.list') or substr(x, from, n)";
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
        const msg = "json.decode: the text has read{}'s line numbers (\"     1\\t...\"): " ++
            "read{path=..., whole=true} gives the bytes, read{path=..., json=true} and " ++
            "read{path=..., jsonl=true} the values";
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    if (http_summary_text(s)) {
        const msg = "json.decode: received http{} summary text (r.text), not raw JSON. " ++
            "Use r.json (auto-parsed) or json.decode(r.body); if r.truncated, raise " ++
            "max_response_bytes up to 4194304.";
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    if (cm_json.truncated_at_eof(s)) {
        const msg = try ev.arena.print(
            "json.decode: truncated JSON (unexpected end of input at {d} bytes). " ++
                "If from http{{}}, check r.truncated and raise max_response_bytes up to 4194304.",
            .{s.len},
        );
        return if (from_lua) eval.throw_at_caller(ev, msg) else eval.throw(ev, msg);
    }
    return eval.throw(ev, first);
}

/// True when `s` starts with an `http{}` summary header (`<METHOD> -> HTTP <status>...`).
fn http_summary_text(s: []const u8) bool {
    const line_end = std.mem.findScalar(u8, s, '\n') orelse s.len;
    const line = s[0..line_end];
    const arrow = std.mem.find(u8, line, " -> HTTP ") orelse return false;
    if (arrow == 0 or arrow > 12) return false;
    const after = line[arrow + " -> HTTP ".len ..];
    if (after.len < 3) return false;
    return std.ascii.isDigit(after[0]) and
        std.ascii.isDigit(after[1]) and
        std.ascii.isDigit(after[2]);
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

const testing = std.testing;

/// The output of a run of `source`.
fn expect_output(source: []const u8, expected: []const u8) !void {
    const engine = @import("engine.zig");
    const host = @import("host.zig");
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: host.WriterHost = .{ .text = &out.writer, .console = &out.writer, .err = &out.writer };
    _ = try engine.run(testing.allocator, w.host(), source, .{});
    try testing.expectEqualStrings(expected, out.written());
}

test "json.decode keeps the codec policy and its error texts" {
    // Each line: a text, then what json.decode gives (the error text, or the value's encoding).
    try expect_output(
        \\local function d(s)
        \\  local ok, v = pcall(json.decode, s)
        \\  print(ok and json.encode(v) or v)
        \\end
        \\-- the text: at most 1 MiB
        \\d(string.rep(" ", 1048576) .. "1")
        \\d(string.rep(" ", 1048575) .. "1")
        \\-- the depth: at most 64
        \\d(string.rep("[", 64) .. string.rep("]", 64))
        \\d(string.rep("[", 65) .. string.rep("]", 65))
        \\-- white space: SP, HT, LF and CR only
        \\d(" \t\r\n[1]\n")
        \\d("\v1")
        \\d("\f1")
        \\d("\u{a0}1")
        \\-- strict UTF-8: a bad byte, an overlong form, an encoded surrogate
        \\d("\"\xff\"")
        \\d("\"\xc0\xaf\"")
        \\d("\"\xed\xa0\x80\"")
        \\-- \u escapes: a pair is one code_point, a lone surrogate is rejected
        \\d("\"\\ud83d\\ude00\\u00e9\\n\\/\"")
        \\d("\"\\ud800\"")
        \\d("\"\\udc00\"")
        \\d("\"\\ud800\\u0041\"")
        \\d("\"\\'\"")
        \\-- duplicate keys
        \\d("{\"a\":1,\"b\":2}")
        \\d("{\"a\":1,\"a\":2}")
        \\-- an error in a value comes before the duplicate key
        \\d("{\"a\":1,\"a\":1e400}")
        \\-- preflight's errors come before the parse's, wherever they are
        \\d("[1,,\"\\ud800\"]")
        \\d("[1 2]")
        \\d("01")
        \\d("]")
        \\d("")
        \\-- numbers: past i64 every number is a float, past f64 an error
        \\d("[18446744073709551616, 2]")
        \\d("[1e400]")
        \\d("\u{feff}[true,false,null]")
    ,
        "value exceeds 1 MiB\n" ++
            "1\n" ++
            "[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[]]]]]]]]]]]]]]]]]]]" ++
            "]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]]\n" ++
            "JSON depth limit\n" ++
            "[1]\n" ++
            "invalid or oversized JSON text\n" ++
            "invalid or oversized JSON text\n" ++
            "invalid JSON token\n" ++
            "invalid or oversized JSON text\n" ++
            "invalid or oversized JSON text\n" ++
            "invalid or oversized JSON text\n" ++
            "\"\u{1F600}\u{e9}\\n/\"\n" ++
            "JSON Unicode/escape policy\n" ++
            "JSON Unicode/escape policy\n" ++
            "JSON Unicode/escape policy\n" ++
            "JSON Unicode/escape policy\n" ++
            "{\"a\":1,\"b\":2}\n" ++
            "JSON decode failed\n" ++
            "JSON number out of supported range (past a 64-bit float)\n" ++
            "JSON Unicode/escape policy\n" ++
            "JSON decode failed\n" ++
            "invalid JSON token\n" ++
            "invalid JSON nesting\n" ++
            "JSON decode failed\n" ++
            "[18446744073709552000.0,2]\n" ++
            "JSON number out of supported range (past a 64-bit float)\n" ++
            "[true,false,null]\n",
    );
}

test "json.decode limits the nodes, the array items and the object keys" {
    try expect_output(
        \\local function d(s)
        \\  local ok, v = pcall(json.decode, s)
        \\  print(ok and "ok" or v)
        \\end
        \\local function list(n) return "[" .. string.rep("0,", n - 1) .. "0]" end
        \\-- 1 + 5 + 5 * 13106 = 65536 nodes, then one more
        \\local five = "[" .. string.rep(list(13106) .. ",", 4) .. list(13106) .. "]"
        \\d(five)
        \\d("[" .. string.rep(list(13106) .. ",", 4) .. list(13107) .. "]")
        \\d(list(16384))
        \\d(list(16385))
        \\local keys = {}
        \\for i = 1, 4097 do keys[i] = '"k' .. i .. '":0' end
        \\d("{" .. table.concat(keys, ",", 1, 4096) .. "}")
        \\d("{" .. table.concat(keys, ",") .. "}")
    ,
        "ok\nJSON depth/node limit\nok\nJSON array cardinality limit\nok\nJSON object " ++
            "cardinality limit\n",
    );
}

test "json.decode gives actionable diagnostics for http summary text and truncated JSON" {
    try expect_output(
        \\local function d(s)
        \\  local ok, v = pcall(json.decode, s)
        \\  assert(not ok)
        \\  print(v)
        \\end
        \\d("GET -> HTTP 200 [truncated]\n{\"a\":1}")
        \\d("{\"items\":[{\"name\":\"unterminated")
        \\d("{\"items\":[1,2,3")
    ,
        "json.decode: received http{} summary text (r.text), not raw JSON. " ++
            "Use r.json (auto-parsed) or json.decode(r.body); if r.truncated, raise " ++
            "max_response_bytes up to 4194304.\n" ++
            "json.decode: truncated JSON (unexpected end of input at 31 bytes). " ++
            "If from http{}, check r.truncated and raise max_response_bytes up to 4194304.\n" ++
            "json.decode: truncated JSON (unexpected end of input at 15 bytes). " ++
            "If from http{}, check r.truncated and raise max_response_bytes up to 4194304.\n",
    );
}
