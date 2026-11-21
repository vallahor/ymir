//! Values, tables and functions. A value is 16 bytes: a kind, a string length and an 8-byte payload. Strings, tables,
//! functions, coroutines and upvalue cells are u32 handles into the run's `Objects` store, not
//! pointers: a string is its offset in the run's byte store and its length `n`.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const text = @import("support/text.zig");
const grow = @import("grow.zig");

pub const NUMBER_TEXT_MAX = text.NUMBER_TEXT_MAX;

pub const Kind = enum(u8) {
    nil,
    bool,
    int,
    float,
    string,
    table,
    function,
    /// A tool call's pending result: the evaluator has no futures yet, so no value has this kind.
    pending,
    thread, // a coroutine (coroutine.zig)
};

/// The offset of a string's bytes in `Objects.bytes`.
pub const StrId = enum(u32) { _ };
/// Handles of tables, functions, upvalue cells and coroutines: indices into the run's object
/// arrays. Index 0 is reserved: none.
pub const TableId = enum(u32) { none = 0, _ };
pub const FuncId = enum(u32) { none = 0, _ };
pub const CellId = enum(u32) { none = 0, _ };
pub const CoId = enum(u32) { none = 0, _ };
/// The chunk a proto belongs to (eval_ast.zig).
pub const CodeId = enum(u32) { none = 0, _ };

/// The payload.
pub const Payload = extern union {
    i: i64,
    f: f64,
    b: bool,
    s: StrId, // a string: its bytes are Objects.bytes[s..][0..n]
    t: TableId,
    func: FuncId,
    co: CoId,
    /// A captured local's slot holds its cell (eval.zig set_local).
    cell: CellId,
};

pub const Value = extern struct {
    kind: Kind,
    n: u32 = 0, // a string's length
    u: Payload = .{ .i = 0 },
};

comptime {
    assert(@sizeOf(Value) == 16);
    assert(@alignOf(Value) == 8);
}

/// 2^63: the first float past the integer range (lvm.c luaV_flttointns bounds).
pub const TWO_63: f64 = 9223372036854775808.0;

pub const NIL: Value = .{ .kind = .nil };
pub const TRUE: Value = .{ .kind = .bool, .u = .{ .b = true } };
pub const FALSE: Value = .{ .kind = .bool, .u = .{ .b = false } };

/// The engine's own metatables, as a tag: a JSON array or object, a text-like
/// result (its text in `text_key`), an unawaited async handle, a structured read's page.
pub const Meta = enum(u8) { none, array, object, text, handle, page };

pub const HashKey = struct {
    kind: Kind,
    bits: u64,
};

/// A string in the byte store, as a table key or field.
pub const Str = struct {
    id: StrId,
    n: u32,

    pub const empty: Str = .{ .id = @fromBackingInt(@as(u32, 0)), .n = 0 };
};

/// A string-keyed map. The keys are `Str` handles, not slices: a slice
/// into the byte store dangles when the store grows (design.md 3.9). Every call gives the
/// store's current bytes as the context.
pub const StrMap = std.HashMapUnmanaged(Str, i32, StrContext, std.hash_map.default_max_load_percentage);

pub const StrContext = struct {
    bytes: []const u8,

    pub fn hash(c: StrContext, k: Str) u64 {
        return str_hash(c.bytes[@backingInt(k.id)..][0..k.n]);
    }
    pub fn eql(c: StrContext, a: Str, b: Str) bool {
        if (a.n != b.n) return false;
        if (a.id == b.id) return true;
        return std.mem.eql(u8, c.bytes[@backingInt(a.id)..][0..a.n], c.bytes[@backingInt(b.id)..][0..b.n]);
    }
};

/// The hash of a string key's bytes: the hash of every `StrMap`.
pub inline fn str_hash(bytes: []const u8) u64 {
    return std.hash_map.hashString(bytes);
}

/// A string key with its hash: the constant keys of the code are hashed once (eval_ast.Code).
pub const StrKey = struct { s: Str, hash: u64 };

/// Looks a `StrMap` up by bytes whose hash is known.
const KnownAdapter = struct {
    bytes: []const u8,
    key_hash: u64,

    pub fn hash(c: KnownAdapter, _: []const u8) u64 {
        return c.key_hash;
    }
    pub fn eql(c: KnownAdapter, a: []const u8, b: Str) bool {
        return std.mem.eql(u8, a, c.bytes[@backingInt(b.id)..][0..b.n]);
    }
};

/// An array part for the keys 1..len(arr) and a hash part in insertion order (a nil value is a
/// removed key). Kept as `std.MultiArrayList(Table)` in `Objects`.
pub const Table = struct {
    arr: std.ArrayListUnmanaged(Value) = .empty,
    keys: std.ArrayListUnmanaged(Value) = .empty,
    vals: std.ArrayListUnmanaged(Value) = .empty,
    skeys: StrMap = .empty,
    okeys: std.AutoHashMapUnmanaged(HashKey, i32) = .empty,
    meta: Meta = .none,
    /// A table in a helper's text-like result: tostring and .. give it as text() shows it.
    result: bool = false,
    /// Set by setmetatable (meta.zig); the engine's own metatables are the meta tag.
    mt: TableId = .none,
    /// Meta.text: the field that holds the text ("text").
    text_key: Str = .empty,
    /// Meta.handle: a host object handle, opaque; 0 is none.
    handle: u32 = 0,
};

/// How a built-in takes Pending arguments.
pub const ArgMode = enum(u8) { deep, shallow, pass, insert, drain };

/// The evaluator state (eval.zig).
pub const Eval = @import("eval.zig").Eval;

/// A Lua error: the error value is in `Eval` (design.md 3.7, 3.8b).
pub const LuaError = error{LuaError};
/// What the evaluator returns: a Lua error, or a failure of the host process (no memory from the
/// system, the output stream failed) that ends the run.
pub const Error = error{ LuaError, OutOfMemory, WriteFailed };

/// A call's function and arguments. The function is given by its handle: a `*Func` would go stale when the
/// built-in makes a new function. `args` is never written by the callee and stays valid for the
/// whole call (the run arena or the caller's frame); the result is the callee's (run arena).
pub const Builtin = *const fn (ev: *Eval, args: []const Value, f: FuncId) Error![]const Value;

/// A closure (proto and its upvalue cells) or a built-in (a Zig function with optional state).
/// A function: a proto with its upvalues, or a built-in. Kept as `std.MultiArrayList(Func)` in `Objects`.
pub const Func = struct {
    proto: ast.ProtoId = 0,
    code: CodeId = .none, // the chunk proto belongs to
    upvals: []CellId = &.{},
    builtin: ?Builtin = null,
    /// A built-in's name in Lua's argument errors: a Zig literal, not a runtime string.
    name: []const u8 = "",
    /// A built-in's own state, allocated once in the run arena: it is not a
    /// runtime object and does not move (skill rule 4).
    state: ?*anyopaque = null,
    vals: []Value = &.{},
    mode: ArgMode = .deep, // a built-in's
};

comptime {
    assert(@sizeOf(Table) == 168);
    assert(@sizeOf(Func) == 80);
}

/// The run's objects (design.md 3.5, 3.9): every string's bytes, table, function and upvalue
/// cell, allocated from the run allocator and never freed before the run ends. A slice or
/// pointer into a store lives until the next append to it: resolve the handle at the use.
pub const Objects = struct {
    /// Grown through `ensure_bytes` only.
    bytes: std.ArrayListUnmanaged(u8) = .empty,
    tables: std.MultiArrayList(Table) = .empty,
    funcs: std.MultiArrayList(Func) = .empty,
    cells: std.ArrayListUnmanaged(Value) = .empty,

    /// The object arrays with their reserved index 0.
    pub fn init(arena: Allocator) Allocator.Error!Objects {
        var o: Objects = .{};
        try o.tables.append(arena, .{});
        try o.funcs.append(arena, .{});
        try o.cells.append(arena, NIL);
        return o;
    }

    pub inline fn str_context(o: *const Objects) StrContext {
        return .{ .bytes = o.bytes.items };
    }

    /// Room for n more bytes in the store. The caller checked the u32 bound.
    pub inline fn ensure_bytes(o: *Objects, arena: Allocator, n: usize) Allocator.Error!void {
        const need = o.bytes.items.len + n;
        assert(need <= std.math.maxInt(u32));
        if (need > o.bytes.capacity) return grow_bytes(o, arena, need);
    }

    /// ArrayList's growth (remap first) through the raw calls: Allocator.alloc and free fill
    /// the new and the old buffer with `undefined` (0xaa) in safe builds, two more passes over
    /// the whole store at each growth. Doubling (ArrayList grows by 1.5) halves the copies.
    fn grow_bytes(o: *Objects, arena: Allocator, need: usize) Allocator.Error!void {
        @branchHint(.unlikely);
        const capacity = @max(need *| 2, 4096);
        const old = o.bytes.allocatedSlice();
        const ret = @returnAddress();
        const in_place = if (old.len > 0) arena.rawRemap(old, .@"1", capacity, ret) else null;
        const p = in_place orelse fresh: {
            const q = arena.rawAlloc(capacity, .@"1", ret) orelse return error.OutOfMemory;
            @memcpy(q[0..o.bytes.items.len], o.bytes.items);
            if (old.len > 0) arena.rawFree(old, .@"1", ret);
            break :fresh q;
        };
        o.bytes.items.ptr = p;
        o.bytes.capacity = capacity;
    }
};

inline fn table_index(o: *const Objects, t: TableId) usize {
    assert(t != .none);
    assert(@backingInt(t) < o.tables.len);
    return @backingInt(t);
}

pub inline fn int_value(i: i64) Value {
    return .{ .kind = .int, .u = .{ .i = i } };
}
pub inline fn float_value(f: f64) Value {
    return .{ .kind = .float, .u = .{ .f = f } };
}
pub inline fn bool_value(b: bool) Value {
    return .{ .kind = .bool, .u = .{ .b = b } };
}
pub inline fn table_value(t: TableId) Value {
    assert(t != .none);
    return .{ .kind = .table, .u = .{ .t = t } };
}
pub inline fn func_value(f: FuncId) Value {
    assert(f != .none);
    return .{ .kind = .function, .u = .{ .func = f } };
}

/// The string value of a string already in the byte store.
pub inline fn str_value(s: Str) Value {
    return .{ .kind = .string, .n = s.n, .u = .{ .s = s.id } };
}
pub inline fn str_of(v: Value) Str {
    assert(v.kind == .string);
    return .{ .id = v.u.s, .n = v.n };
}
/// A string value with the bytes of s. Bytes already in the store (a
/// substring of a string) are not copied: strings are immutable.
pub fn str_copy(o: *Objects, arena: Allocator, s: []const u8) Allocator.Error!Value {
    const base = @intFromPtr(o.bytes.items.ptr);
    const at = @intFromPtr(s.ptr);
    if (s.len > 0 and at >= base and at + s.len <= base + o.bytes.items.len) {
        return str_value(.{ .id = @fromBackingInt(@as(u32, @intCast(at - base))), .n = @intCast(s.len) });
    }
    if (o.bytes.items.len + s.len > std.math.maxInt(u32)) return error.OutOfMemory;
    const id: StrId = @fromBackingInt(@as(u32, @intCast(o.bytes.items.len)));
    try o.ensure_bytes(arena, s.len);
    o.bytes.appendSliceAssumeCapacity(s);
    return str_value(.{ .id = id, .n = @intCast(s.len) });
}
/// A string's bytes: valid until the next append to the byte store.
pub inline fn as_str(o: *const Objects, v: Value) []const u8 {
    assert(v.kind == .string);
    return o.bytes.items[@backingInt(v.u.s)..][0..v.n];
}

pub inline fn truthy(v: Value) bool {
    return !(v.kind == .nil or (v.kind == .bool and !v.u.b));
}

pub fn new_table(o: *Objects, arena: Allocator, narr: usize, meta: Meta) Allocator.Error!TableId {
    const id: TableId = @fromBackingInt(@as(u32, @intCast(o.tables.len)));
    try grow.multi_one(Table, &o.tables, arena);
    o.tables.appendAssumeCapacity(.{ .meta = meta });
    if (narr > 0) {
        const arr = &o.tables.items(.arr)[@backingInt(id)];
        try grow.list_capacity(Value, arr, arena, std.ArrayList(Value).growCapacity(narr));
    }
    return id;
}

pub fn type_name(v: Value) []const u8 {
    return switch (v.kind) {
        .nil => "nil",
        .bool => "boolean",
        .int, .float => "number",
        .string => "string",
        .table => "table",
        .function => "function",
        .pending => "pending",
        .thread => "thread",
    };
}

/// A float with an exact integer value as that integer (Lua's luaV_flttointns, F2Ieq).
pub fn float_int(f: f64) ?i64 {
    if (@floor(f) != f) return null;
    if (f >= -TWO_63 and f < TWO_63) return @intFromFloat(f);
    return null;
}

/// The bits a float key is told apart by: its value truncated to u64,
/// a value conversion, as arm64 fcvtzu does it (NaN and negatives 0, past 2^64 the maximum). So
/// 1.5 and 1.7 are the same key: the codemode surface defines it so, and `pairs` and lookups observe it.
/// Spelled out because `@intFromFloat` is illegal out of range (design.md 3.8b).
pub fn float_key_bits(f: f64) u64 {
    if (!(f > -1.0)) return 0; // NaN and -1 or less
    if (f >= 18446744073709551616.0) return std.math.maxInt(u64);
    if (f < 1.0) return 0;
    return @intFromFloat(@trunc(f));
}

pub fn hash_key(k: Value) HashKey {
    return switch (k.kind) {
        .bool => .{ .kind = .bool, .bits = @intFromBool(k.u.b) },
        .int => .{ .kind = .int, .bits = @bitCast(k.u.i) },
        .float => .{ .kind = .float, .bits = float_key_bits(k.u.f) },
        .table => .{ .kind = .table, .bits = @backingInt(k.u.t) },
        .function => .{ .kind = .function, .bits = @backingInt(k.u.func) },
        .thread => .{ .kind = .thread, .bits = @backingInt(k.u.co) },
        .nil, .string, .pending => .{ .kind = .nil, .bits = 0 },
    };
}

/// The key as Lua normalizes it: a float with an integer value is that integer.
pub inline fn norm_key(k: Value) Value {
    if (k.kind == .float) {
        if (float_int(k.u.f)) |i| return int_value(i);
    }
    return k;
}

pub fn raw_get(o: *const Objects, t: TableId, key: Value) Value {
    const ti = table_index(o, t);
    const s = o.tables.slice();
    const k = norm_key(key);
    switch (k.kind) {
        .int => {
            const arr = s.items(.arr)[ti].items;
            if (k.u.i >= 1 and k.u.i <= arr.len) return arr[@intCast(k.u.i - 1)];
        },
        .string => {
            const j = s.items(.skeys)[ti].getContext(str_of(k), o.str_context()) orelse return NIL;
            return s.items(.vals)[ti].items[@intCast(j)];
        },
        .nil => return NIL,
        else => {},
    }
    const j = s.items(.okeys)[ti].get(hash_key(k)) orelse return NIL;
    return s.items(.vals)[ti].items[@intCast(j)];
}

pub fn raw_get_str(o: *const Objects, t: TableId, key: []const u8) Value {
    return raw_get_known(o, t, key, str_hash(key));
}

/// raw_get for a string key hashed once (eval_ast.Code).
pub fn raw_get_key(o: *const Objects, t: TableId, k: StrKey) Value {
    return raw_get_known(o, t, o.bytes.items[@backingInt(k.s.id)..][0..k.s.n], k.hash);
}

/// raw_get_str with the key's hash known (`str_hash(key)`).
pub fn raw_get_known(o: *const Objects, t: TableId, key: []const u8, hash: u64) Value {
    const ti = table_index(o, t);
    const s = o.tables.slice();
    const adapter: KnownAdapter = .{ .bytes = o.bytes.items, .key_hash = hash };
    const j = s.items(.skeys)[ti].getAdapted(key, adapter) orelse return NIL;
    return s.items(.vals)[ti].items[@intCast(j)];
}

pub fn hash_find(o: *const Objects, t: TableId, k: Value) ?i32 {
    const ti = table_index(o, t);
    const s = o.tables.slice();
    if (k.kind == .string) return s.items(.skeys)[ti].getContext(str_of(k), o.str_context());
    return s.items(.okeys)[ti].get(hash_key(k));
}

/// Sets t[key] = v. The key is not nil or NaN (callers check: "table index is nil").
pub fn raw_set(o: *Objects, arena: Allocator, t: TableId, key: Value, v: Value) Allocator.Error!void {
    assert(key.kind != .nil);
    const ti = table_index(o, t);
    const s = o.tables.slice();
    const arr = &s.items(.arr)[ti];
    const vals = &s.items(.vals)[ti];
    const okeys = &s.items(.okeys)[ti];
    const k = norm_key(key);
    if (k.kind == .int) {
        const n: i64 = @intCast(arr.items.len);
        if (k.u.i >= 1 and k.u.i <= n) {
            arr.items[@intCast(k.u.i - 1)] = v;
            if (k.u.i == n and v.kind == .nil) {
                // keep the border: drop trailing nils
                while (arr.items.len > 0 and arr.items[arr.items.len - 1].kind == .nil) {
                    arr.items.len -= 1;
                }
            }
            return;
        }
        if (k.u.i == n + 1 and v.kind != .nil) {
            if (okeys.get(hash_key(k))) |j| {
                vals.items[@intCast(j)] = NIL;
                _ = okeys.remove(hash_key(k));
            }
            try arr.append(arena, v);
            // move the keys that follow from the hash part
            while (true) {
                const next = int_value(@as(i64, @intCast(arr.items.len)) + 1);
                const j = okeys.get(hash_key(next)) orelse break;
                const w = vals.items[@intCast(j)];
                vals.items[@intCast(j)] = NIL;
                _ = okeys.remove(hash_key(next));
                if (w.kind == .nil) break;
                try arr.append(arena, w);
            }
            return;
        }
    }
    if (k.kind == .string) return raw_set_key(o, arena, t, .{ .s = str_of(k), .hash = str_hash(as_str(o, k)) }, v);
    if (okeys.get(hash_key(k))) |j| {
        vals.items[@intCast(j)] = v;
        return;
    }
    if (v.kind == .nil) return;
    const keys = &s.items(.keys)[ti];
    const j: i32 = @intCast(keys.items.len);
    try keys.append(arena, k);
    try vals.append(arena, v);
    try okeys.put(arena, hash_key(k), j);
}

/// raw_set for a string key whose hash is known: the key is hashed once.
pub fn raw_set_key(o: *Objects, arena: Allocator, t: TableId, k: StrKey, v: Value) Allocator.Error!void {
    const ti = table_index(o, t);
    const s = o.tables.slice();
    const vals = &s.items(.vals)[ti];
    const skeys = &s.items(.skeys)[ti];
    const bytes = o.bytes.items[@backingInt(k.s.id)..][0..k.s.n];
    const adapter: KnownAdapter = .{ .bytes = o.bytes.items, .key_hash = k.hash };
    if (v.kind == .nil) {
        if (skeys.getAdapted(bytes, adapter)) |j| vals.items[@intCast(j)] = v;
        return;
    }
    const keys = &s.items(.keys)[ti];
    // Room first: the map entry never names a missing value.
    try keys.ensureUnusedCapacity(arena, 1);
    try vals.ensureUnusedCapacity(arena, 1);
    const gop = try skeys.getOrPutContextAdapted(arena, bytes, adapter, o.str_context());
    if (gop.found_existing) {
        vals.items[@intCast(gop.value_ptr.*)] = v;
        return;
    }
    gop.key_ptr.* = k.s;
    gop.value_ptr.* = @intCast(keys.items.len);
    keys.appendAssumeCapacity(str_value(k.s));
    vals.appendAssumeCapacity(v);
}

/// t[key] = v for a string key. The key's bytes go to the byte store.
pub fn raw_set_str(o: *Objects, arena: Allocator, t: TableId, key: []const u8, v: Value) Allocator.Error!void {
    return raw_set(o, arena, t, try str_copy(o, arena, key), v);
}

/// #t: the array part's border (a hole in it gives a border, as Lua may).
pub fn raw_len(o: *const Objects, t: TableId) i64 {
    const arr = o.tables.items(.arr)[table_index(o, t)].items;
    const n: i64 = @intCast(arr.len);
    if (n > 0 and arr[@intCast(n - 1)].kind == .nil) {
        // a border by binary search, as luaH_getn does on the array part
        var lo: i64 = 0;
        var hi: i64 = n;
        while (hi - lo > 1) {
            const m = @divTrunc(lo + hi, 2);
            if (arr[@intCast(m - 1)].kind == .nil) hi = m else lo = m;
        }
        return lo;
    }
    if (n == 0) {
        // keys 1.. only in the hash part (set out of order)
        var k: i64 = 0;
        while (raw_get(o, t, int_value(k + 1)).kind != .nil) k += 1;
        return k;
    }
    return n;
}

pub const Next = struct { k: Value, v: Value };

/// next(t, key): the array part, then the hash part in insertion order. null: key not found; a
/// nil key in the result: the end.
pub fn table_next(o: *const Objects, t: TableId, key: Value) ?Next {
    const ti = table_index(o, t);
    const s = o.tables.slice();
    const arr = s.items(.arr)[ti].items;
    const keys = s.items(.keys)[ti].items;
    const vals = s.items(.vals)[ti].items;
    var i: usize = 0;
    const k0 = norm_key(key);
    if (k0.kind == .nil) {
        i = 0;
    } else if (k0.kind == .int and k0.u.i >= 1 and k0.u.i <= arr.len) {
        i = @intCast(k0.u.i);
    } else {
        const j = hash_find(o, t, k0) orelse return null;
        i = arr.len + @as(usize, @intCast(j)) + 1;
    }
    while (i < arr.len) : (i += 1) {
        if (arr[i].kind != .nil) return .{ .k = int_value(@as(i64, @intCast(i)) + 1), .v = arr[i] };
    }
    var j = i - arr.len;
    while (j < keys.len) : (j += 1) {
        if (vals[j].kind != .nil) return .{ .k = keys[j], .v = vals[j] };
    }
    return .{ .k = NIL, .v = NIL };
}
// ---- numbers

/// Lua's "%.14g" with ".0" when the text looks like an integer.
pub const fmt_float = text.float_text;

/// `%d` of an integer.
pub fn int_text(buf: *[NUMBER_TEXT_MAX]u8, i: i64) []const u8 {
    return std.fmt.bufPrint(buf, "{d}", .{i}) catch unreachable;
}

pub inline fn is_space(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r' or c == 0x0c or c == 0x0b;
}

/// Lua's l_str2int: spaces, an optional '-', decimal or hex digits (hex wraps), spaces; a
/// decimal overflow fails.
pub fn str_to_int(s: []const u8) ?i64 {
    var i: usize = 0;
    while (i < s.len and is_space(s[i])) i += 1;
    var neg = false;
    if (i < s.len and (s[i] == '-' or s[i] == '+')) {
        neg = s[i] == '-';
        i += 1;
    }
    var a: u64 = 0;
    var empty = true;
    if (i + 1 < s.len and s[i] == '0' and (s[i + 1] == 'x' or s[i + 1] == 'X')) {
        i += 2;
        while (i < s.len) : (i += 1) {
            const d = hex_digit(s[i]) orelse break;
            a = a *% 16 +% d;
            empty = false;
        }
    } else {
        const maxby10: u64 = std.math.maxInt(i64) / 10;
        const maxlastd: u64 = std.math.maxInt(i64) % 10;
        while (i < s.len and s[i] >= '0' and s[i] <= '9') : (i += 1) {
            const d: u64 = s[i] - '0';
            if (a >= maxby10 and (a > maxby10 or d > maxlastd + @intFromBool(neg))) return null;
            a = a * 10 + d;
            empty = false;
        }
    }
    while (i < s.len and is_space(s[i])) i += 1;
    if (empty or i != s.len) return null;
    const r: i64 = @bitCast(a);
    return if (neg) 0 -% r else r;
}

pub fn hex_digit(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

extern "c" fn strtod(s: [*:0]const u8, end: *[*]u8) f64;

/// lobject.c L_MAXLENNUM: the longest numeral.
const NUMERAL_LEN_MAX = 200;

/// Lua's l_str2d: strtod (decimal and hex), no 'inf' or 'nan', spaces around.
pub fn str_to_float(s: []const u8) ?f64 {
    if (std.mem.findAny(u8, s, "nN") != null) return null;
    if (s.len == 0 or s.len > NUMERAL_LEN_MAX) return null;
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..s.len], s);
    buf[s.len] = 0;
    var end: [*]u8 = &buf;
    const f = strtod(@ptrCast(&buf), &end);
    var used: usize = @intFromPtr(end) - @intFromPtr(&buf);
    if (used == 0) return null;
    while (used < s.len and is_space(s[used])) used += 1;
    if (used != s.len) return null;
    return f;
}

/// A string as a number, as tonumber and arithmetic take it.
pub fn str_to_number(s: []const u8) ?Value {
    if (str_to_int(s)) |i| return int_value(i);
    if (str_to_float(s)) |f| return float_value(f);
    return null;
}

pub fn to_number(o: *const Objects, v: Value) ?Value {
    return switch (v.kind) {
        .int, .float => v,
        .string => str_to_number(as_str(o, v)),
        else => null,
    };
}

pub inline fn to_float(v: Value) f64 {
    return if (v.kind == .float) v.u.f else @floatFromInt(v.u.i);
}

/// An object's `%p` text: "0x" and upper-case hex digits. A handle is not an
/// address: this is a stable fake one from the kind and the handle (parity normalises
/// addresses, design.md 4.2).
fn address_text(buf: *[NUMBER_TEXT_MAX]u8, prefix: []const u8, kind: Kind, id: u32) []const u8 {
    const address = (@as(u64, @backingInt(kind)) << 32) | (@as(u64, id) << 4);
    return std.fmt.bufPrint(buf, "{s}0x{X}", .{ prefix, address }) catch unreachable;
}

/// tostring without metatables (tostring_value adds the text and handle tables). The text is
/// in `buf`, a literal or the string's bytes in the store (valid until the store grows).
pub fn basic_tostring(o: *const Objects, buf: *[NUMBER_TEXT_MAX]u8, v: Value) []const u8 {
    return switch (v.kind) {
        .nil => "nil",
        .bool => if (v.u.b) "true" else "false",
        .int => int_text(buf, v.u.i),
        .float => fmt_float(buf, v.u.f),
        .string => as_str(o, v),
        .table => address_text(buf, "table: ", .table, @backingInt(v.u.t)),
        .function => {
            const id = @backingInt(v.u.func);
            if (o.funcs.items(.builtin)[id] != null) {
                return address_text(buf, "function: builtin: ", .function, id);
            }
            return address_text(buf, "function: ", .function, id);
        },
        .thread => address_text(buf, "thread: ", .thread, @backingInt(v.u.co)),
        .pending => "",
    };
}

/// Lua's raw equality.
pub fn raw_equal(o: *const Objects, a: Value, b: Value) bool {
    if (a.kind != b.kind) {
        if (a.kind == .int and b.kind == .float) {
            const i = float_int(b.u.f) orelse return false;
            return i == a.u.i;
        }
        if (a.kind == .float and b.kind == .int) {
            const i = float_int(a.u.f) orelse return false;
            return i == b.u.i;
        }
        return false;
    }
    return switch (a.kind) {
        .nil => true,
        .bool => a.u.b == b.u.b,
        .int => a.u.i == b.u.i,
        .float => a.u.f == b.u.f,
        .string => o.str_context().eql(str_of(a), str_of(b)),
        .table => a.u.t == b.u.t,
        .function => a.u.func == b.u.func,
        .pending => unreachable, // futures are Out: no value has this kind
        .thread => a.u.co == b.u.co,
    };
}

/// i < f exactly (Lua's LTintfloat) and the others.
pub fn lt_num(a: Value, b: Value) bool {
    if (a.kind == .int and b.kind == .int) return a.u.i < b.u.i;
    if (a.kind == .float and b.kind == .float) return a.u.f < b.u.f;
    if (a.kind == .int) {
        // i < f
        const f = b.u.f;
        if (std.math.isNan(f)) return false;
        if (f >= TWO_63) return true;
        if (f < -TWO_63) return false;
        return a.u.i < @as(i64, @intFromFloat(@ceil(f)));
    }
    // f < i
    const f = a.u.f;
    if (std.math.isNan(f)) return false;
    if (f >= TWO_63) return false;
    if (f < -TWO_63) return true;
    return @as(i64, @intFromFloat(@floor(f))) < b.u.i;
}

pub fn le_num(a: Value, b: Value) bool {
    if (a.kind == .int and b.kind == .int) return a.u.i <= b.u.i;
    if (a.kind == .float and b.kind == .float) return a.u.f <= b.u.f;
    if (a.kind == .int) {
        const f = b.u.f;
        if (std.math.isNan(f)) return false;
        if (f >= TWO_63) return true;
        if (f < -TWO_63) return false;
        return a.u.i <= @as(i64, @intFromFloat(@floor(f)));
    }
    const f = a.u.f;
    if (std.math.isNan(f)) return false;
    if (f >= TWO_63) return false;
    if (f < -TWO_63) return true;
    return @as(i64, @intFromFloat(@ceil(f))) <= b.u.i;
}

// ---- tests: expected texts of small scripts (the codemode surface).

const testing = std.testing;

/// A run's arena and object store.
const Fixture = struct {
    arena_state: std.heap.ArenaAllocator,
    o: Objects,

    fn init(f: *Fixture) !void {
        f.arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        f.o = try Objects.init(f.arena_state.allocator());
    }
    fn arena(f: *Fixture) Allocator {
        return f.arena_state.allocator();
    }
    fn table(f: *Fixture) !TableId {
        return new_table(&f.o, f.arena(), 0, .none);
    }
    fn str(f: *Fixture, s: []const u8) !Value {
        return str_copy(&f.o, f.arena(), s);
    }
    fn set(f: *Fixture, t: TableId, k: Value, v: Value) !void {
        return raw_set(&f.o, f.arena(), t, k, v);
    }
};

fn keys_of(o: *const Objects, t: TableId, buf: []Value) []Value {
    var n: usize = 0;
    var k = NIL;
    while (true) {
        const r = table_next(o, t, k).?;
        if (r.k.kind == .nil) break;
        buf[n] = r.k;
        n += 1;
        k = r.k;
    }
    return buf[0..n];
}

test "raw_set appends and migrates the following integer keys" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena_state.deinit();
    const t = try f.table();
    try f.set(t, int_value(3), int_value(30));
    try f.set(t, int_value(2), int_value(20));
    const ti = @backingInt(t);
    try testing.expectEqual(@as(usize, 0), f.o.tables.items(.arr)[ti].items.len);
    try f.set(t, float_value(1.0), int_value(10));
    try testing.expectEqual(@as(usize, 3), f.o.tables.items(.arr)[ti].items.len);
    try testing.expectEqual(@as(i64, 3), raw_len(&f.o, t));
    try testing.expectEqual(@as(i64, 20), raw_get(&f.o, t, int_value(2)).u.i);
    // The migration keeps keys[j], sets vals[j] to nil and deletes the map entry.
    try testing.expectEqual(@as(usize, 2), f.o.tables.items(.keys)[ti].items.len);
    try testing.expectEqual(Kind.nil, f.o.tables.items(.vals)[ti].items[0].kind);
    try testing.expectEqual(@as(u32, 0), f.o.tables.items(.okeys)[ti].count());
    var buf: [8]Value = undefined;
    try testing.expectEqual(@as(usize, 3), keys_of(&f.o, t, &buf).len);
    // t[len] = nil pops trailing nils; holes inside stay.
    try f.set(t, int_value(2), NIL);
    try testing.expectEqual(@as(usize, 3), f.o.tables.items(.arr)[ti].items.len);
    try f.set(t, int_value(3), NIL);
    try testing.expectEqual(@as(usize, 1), f.o.tables.items(.arr)[ti].items.len);
}

test "tombstones keep the insertion order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena_state.deinit();
    const t = try f.table();
    const x = try f.str("x");
    const y = try f.str("y");
    const z = try f.str("z");
    try f.set(t, x, int_value(1));
    try f.set(t, y, int_value(2));
    try f.set(t, z, int_value(3));
    try f.set(t, x, NIL);
    var buf: [8]Value = undefined;
    var ks = keys_of(&f.o, t, &buf);
    try testing.expectEqual(@as(usize, 2), ks.len);
    try testing.expect(raw_equal(&f.o, ks[0], y));
    // A key set again keeps its old position.
    try f.set(t, x, int_value(4));
    ks = keys_of(&f.o, t, &buf);
    try testing.expectEqual(@as(usize, 3), ks.len);
    try testing.expect(raw_equal(&f.o, ks[0], x));
    // next from a removed key still works.
    try f.set(t, y, NIL);
    try testing.expect(raw_equal(&f.o, table_next(&f.o, t, y).?.k, z));
    try testing.expect(table_next(&f.o, t, try f.str("w")) == null);
    // Many keys, while the byte store grows: order and values stay.
    var kb: [16]u8 = undefined;
    for (0..200) |i| {
        const k = try f.str(std.fmt.bufPrint(&kb, "k{d}", .{i}) catch unreachable);
        try f.set(t, k, int_value(@intCast(i)));
    }
    try testing.expectEqual(@as(i64, 150), raw_get_str(&f.o, t, "k150").u.i);
    try testing.expectEqual(@as(i64, 150), raw_get(&f.o, t, try f.str("k150")).u.i);
    try testing.expect(raw_equal(&f.o, table_next(&f.o, t, NIL).?.k, x));
    try raw_set_str(&f.o, f.arena(), t, "k150", int_value(-1));
    try testing.expectEqual(@as(i64, -1), raw_get_str(&f.o, t, "k150").u.i);
    // A key with its hash finds and sets the same entry as the plain key.
    const k7 = try f.str("k7");
    const key: StrKey = .{ .s = str_of(k7), .hash = str_hash("k7") };
    try testing.expectEqual(@as(i64, 7), raw_get_key(&f.o, t, key).u.i);
    try raw_set_key(&f.o, f.arena(), t, key, int_value(70));
    try testing.expectEqual(@as(i64, 70), raw_get(&f.o, t, k7).u.i);
    const fresh: StrKey = .{ .s = str_of(try f.str("fresh")), .hash = str_hash("fresh") };
    try raw_set_key(&f.o, f.arena(), t, fresh, int_value(5));
    try testing.expectEqual(@as(i64, 5), raw_get_str(&f.o, t, "fresh").u.i);
}

test "#t border rules" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena_state.deinit();
    const a = f.arena();
    const t = try f.table();
    try testing.expectEqual(@as(i64, 0), raw_len(&f.o, t));
    for (1..6) |i| try f.set(t, int_value(@intCast(i)), TRUE);
    try testing.expectEqual(@as(i64, 5), raw_len(&f.o, t));
    try f.set(t, int_value(3), NIL);
    try testing.expectEqual(@as(i64, 5), raw_len(&f.o, t));
    // An array with a nil last item: a binary search border.
    f.o.tables.items(.arr)[@backingInt(t)].items[4] = NIL;
    try testing.expectEqual(@as(i64, 2), raw_len(&f.o, t));
    // Keys only in the hash part, as an out-of-order set leaves them: counted from 1.
    const h = try f.table();
    try f.set(h, int_value(2), TRUE);
    try testing.expectEqual(@as(i64, 0), raw_len(&f.o, h));
    const hi = @backingInt(h);
    try f.o.tables.items(.keys)[hi].append(a, int_value(1));
    try f.o.tables.items(.vals)[hi].append(a, TRUE);
    try f.o.tables.items(.okeys)[hi].put(a, hash_key(int_value(1)), 1);
    try testing.expectEqual(@as(i64, 2), raw_len(&f.o, h));
}

test "key normalisation" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena_state.deinit();
    const t = try f.table();
    try f.set(t, float_value(2.0), int_value(1));
    try testing.expectEqual(@as(i64, 1), raw_get(&f.o, t, int_value(2)).u.i);
    try testing.expectEqual(Kind.int, table_next(&f.o, t, NIL).?.k.kind);
    // Float keys: 1.5 and 1.7 are one key, -0.5 and -2.5 too (probe output "b b", "d d").
    try f.set(t, float_value(1.5), int_value(10));
    try f.set(t, float_value(1.7), int_value(11));
    try testing.expectEqual(@as(i64, 11), raw_get(&f.o, t, float_value(1.5)).u.i);
    try f.set(t, float_value(-0.5), int_value(12));
    try f.set(t, float_value(-2.5), int_value(13));
    try testing.expectEqual(@as(i64, 13), raw_get(&f.o, t, float_value(-0.5)).u.i);
    try testing.expect(raw_get(&f.o, t, float_value(2.5)).kind == .nil);
    // A string key equals its other copy (bytes, not identity).
    const long: [50]u8 = @splat('y');
    const k1 = try f.str(&long);
    const k2 = try f.str(&long);
    try testing.expect(k1.u.s != k2.u.s);
    try f.set(t, k1, int_value(7));
    try testing.expectEqual(@as(i64, 7), raw_get(&f.o, t, k2).u.i);
}

test "float keys collapse to their integer part" {
    try testing.expectEqual(float_key_bits(1.5), float_key_bits(1.7));
    try testing.expectEqual(float_key_bits(-0.5), float_key_bits(-2.5));
    try testing.expectEqual(float_key_bits(1e30), float_key_bits(2e30));
    try testing.expect(float_key_bits(1.5) != float_key_bits(2.5));
}

test "int_text" {
    var buf: [NUMBER_TEXT_MAX]u8 = undefined;
    try testing.expectEqualStrings("0", int_text(&buf, 0));
    try testing.expectEqualStrings("-9223372036854775808", int_text(&buf, std.math.minInt(i64)));
    try testing.expectEqualStrings("9223372036854775807", int_text(&buf, std.math.maxInt(i64)));
}

test "str_to_int and str_to_float edge cases" {
    try testing.expectEqual(@as(?i64, 10), str_to_int(" 10 "));
    try testing.expectEqual(@as(?i64, -1), str_to_int("0xffffffffffffffff"));
    try testing.expectEqual(@as(?i64, 16), str_to_int("0x10"));
    try testing.expectEqual(@as(?i64, std.math.minInt(i64)), str_to_int("-9223372036854775808"));
    try testing.expectEqual(@as(?i64, null), str_to_int("9223372036854775808"));
    try testing.expectEqual(@as(?i64, null), str_to_int("1e2"));
    try testing.expectEqual(@as(?i64, null), str_to_int(""));
    try testing.expectEqual(@as(?i64, null), str_to_int("0x"));
    try testing.expectEqual(@as(?f64, 100.0), str_to_float("1e2"));
    try testing.expectEqual(@as(?f64, 9223372036854775808.0), str_to_float("9223372036854775808"));
    try testing.expectEqual(@as(?f64, 0.5), str_to_float(" .5 "));
    try testing.expectEqual(@as(?f64, 1.0), str_to_float("0x.8p1"));
    try testing.expectEqual(@as(?f64, null), str_to_float("inf"));
    try testing.expectEqual(@as(?f64, null), str_to_float("nan"));
    try testing.expectEqual(@as(?f64, null), str_to_float("1e2x"));
    try testing.expectEqual(@as(?f64, null), str_to_float(""));
}

test "strings, equality, order and basic_tostring" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena_state.deinit();
    try testing.expect(lt_num(int_value(1), float_value(1.5)));
    try testing.expect(!lt_num(int_value(std.math.maxInt(i64)), float_value(TWO_63 - 1024)));
    try testing.expect(le_num(float_value(1.0), int_value(1)));
    try testing.expect(raw_equal(&f.o, int_value(1), float_value(1.0)));
    const ab = try f.str("ab");
    try testing.expect(raw_equal(&f.o, ab, try f.str("ab")));
    try testing.expect(!raw_equal(&f.o, ab, try f.str("abc")));
    // A substring of a stored string is a view, not a copy.
    const used = f.o.bytes.items.len;
    const b = try str_copy(&f.o, f.arena(), as_str(&f.o, ab)[1..]);
    try testing.expectEqual(used, f.o.bytes.items.len);
    try testing.expectEqualStrings("b", as_str(&f.o, b));
    var buf: [NUMBER_TEXT_MAX]u8 = undefined;
    try testing.expectEqualStrings("1.0", basic_tostring(&f.o, &buf, float_value(1)));
    try testing.expectEqualStrings("-7", basic_tostring(&f.o, &buf, int_value(-7)));
    try testing.expectEqualStrings("false", basic_tostring(&f.o, &buf, FALSE));
    try testing.expectEqualStrings("ab", basic_tostring(&f.o, &buf, ab));
    const t = try new_table(&f.o, f.arena(), 4, .array);
    try testing.expectEqual(Meta.array, f.o.tables.items(.meta)[@backingInt(t)]);
    try testing.expect(f.o.tables.items(.arr)[@backingInt(t)].capacity >= 4);
    try testing.expectEqualStrings("table: 0x500000010", basic_tostring(&f.o, &buf, table_value(t)));
}
