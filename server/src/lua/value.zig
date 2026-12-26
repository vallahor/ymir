//! Values, tables and functions. A value is 16 bytes: a kind, a string length and an 8-byte
//! payload. Strings, tables, functions, coroutines and upvalue cells are u32 handles into the run's
//! `Objects` store, not pointers: a string is its offset in the run's byte store and its length
//! `n`.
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
    taint_err: u16 = 0, // non-zero: soft-concat [err#N] taint marker for string values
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

/// A table's hash part index: each item is an entry (a position in the table's `keys` and
/// `vals`), found by its key's hash. The entries keep the insertion order and the index only
/// finds them (std.ArrayHashMap's shape): 4 bytes per slot, for every kind of key. The keys are
/// handles, not slices: a slice into the byte store dangles when the store grows (design.md
/// 3.9), so every call gives the store's current bytes and the table's keys as the context.
pub const KeyIndex = std.hash_map.Custom(
    u32,
    void,
    IndexContext,
    std.hash_map.default_max_load_percentage,
);

/// Hashes an entry of a `KeyIndex` again when the index grows.
pub const IndexContext = struct {
    bytes: []const u8,
    keys: []const Value,

    pub fn hash(c: IndexContext, j: u32) u64 {
        const k = c.keys[j];
        if (k.kind == .string) return str_hash(c.bytes[@backingInt(k.u.s)..][0..k.n]);
        return other_hash(hash_key(k));
    }
    pub fn eql(_: IndexContext, a: u32, b: u32) bool {
        return a == b;
    }
};

/// The hash of a string key's bytes.
pub inline fn str_hash(bytes: []const u8) u64 {
    return std.hash_map.hashString(bytes);
}

/// The hash of a key that is not a string.
fn other_hash(k: HashKey) u64 {
    return std.hash.int(k.bits ^ (@as(u64, @backingInt(k.kind)) *% 0x9e37_79b9_7f4a_7c15));
}

/// A string key with its hash: the constant keys of the code are hashed once (eval_ast.Code).
pub const StrKey = struct { s: Str, hash: u64 };

/// Finds a string key, given by its bytes and its hash, in a `KeyIndex`.
const StrAdapter = struct {
    bytes: []const u8,
    keys: []const Value,
    key_hash: u64,

    /// The lookup key this adapter finds.
    const Key = []const u8;

    pub fn hash(c: StrAdapter, _: []const u8) u64 {
        return c.key_hash;
    }
    pub fn eql(c: StrAdapter, a: []const u8, j: u32) bool {
        const k = c.keys[j];
        if (k.kind != .string or k.n != a.len) return false;
        return std.mem.eql(u8, a, c.bytes[@backingInt(k.u.s)..][0..k.n]);
    }
};

/// Finds a key that is not a string in a `KeyIndex`.
const OtherAdapter = struct {
    keys: []const Value,

    /// The lookup key this adapter finds.
    const Key = HashKey;

    pub fn hash(_: OtherAdapter, k: HashKey) u64 {
        return other_hash(k);
    }
    pub fn eql(c: OtherAdapter, a: HashKey, j: u32) bool {
        const k = c.keys[j];
        if (k.kind != a.kind) return false;
        return hash_key(k).bits == a.bits;
    }
};

/// An array part for the keys 1..len(arr) and a hash part in insertion order (a nil value is a
/// removed key). Kept as `std.MultiArrayList(Table)` in `Objects`.
pub const Table = struct {
    arr: std.ArrayList(Value) = .empty,
    keys: std.ArrayList(Value) = .empty,
    vals: std.ArrayList(Value) = .empty,
    index: KeyIndex = .empty,
    meta: Meta = .none,
    /// A table in a helper's text-like result: tostring and .. give it as text() shows it.
    result: bool = false,
    /// Soft-failed read stub table: propagates through relational ops and write-taints effects.
    soft_error: bool = false,
    /// Set by setmetatable (meta.zig); the engine's own metatables are the meta tag.
    mt: TableId = .none,
    /// Meta.text: the field that holds the text ("text").
    text_key: Str = .empty,
    /// Meta.handle: host object handle (0 = none). Meta.array: total_rows + 1 (0 = unset).
    handle: u32 = 0,
    /// Pending lazy collection plan ID (1-based; 0 = materialized/normal table). Fits in tail pad.
    lazy_plan: u32 = 0,
    /// Array-collection truncation flag (true when scan or :limit/:take cut rows). Fits in pad.
    more: bool = false,
};

pub fn array_total(o: *const Objects, t: TableId) ?u32 {
    const ti = @backingInt(t);
    if (o.tables.items(.meta)[ti] != .array) return null;
    const raw = o.tables.items(.handle)[ti];
    return if (raw == 0) null else raw - 1;
}

pub fn set_array_total(o: *Objects, t: TableId, total: i64) void {
    const ti = @backingInt(t);
    assert(o.tables.items(.meta)[ti] == .array);
    if (total < 0) return;
    const clamped: u32 = @intCast(@min(@as(u64, @intCast(total)), std.math.maxInt(u32) - 1));
    o.tables.items(.handle)[ti] = clamped + 1;
}
pub fn is_soft_error(o: *const Objects, v: Value) bool {
    return v.kind == .table and o.tables.items(.soft_error)[@backingInt(v.u.t)];
}

pub fn is_soft_error_table(o: *const Objects, t: TableId) bool {
    return t != .none and o.tables.items(.soft_error)[@backingInt(t)];
}

/// The evaluator state (eval.zig).
pub const Eval = @import("eval.zig").Eval;

/// A Lua error: the error value is in `Eval` (design.md 3.7, 3.8b).
pub const LuaError = error{LuaError};
/// What the evaluator returns: a Lua error, or a failure of the host process (no memory from the
/// system, the output stream failed) that ends the run.
pub const Error = error{ LuaError, OutOfMemory, WriteFailed };

/// A call's function and arguments. The function is given by its handle: a `*Func` would go stale
/// when the built-in makes a new function. `args` is never written by the callee and stays valid
/// for the whole call (the run arena or the caller's frame); the result is the callee's (run
/// arena).
pub const Builtin = *const fn (ev: *Eval, args: []const Value, f: FuncId) Error![]const Value;

/// A built-in's entry in `Objects.natives`; 0 is reserved: a Lua function.
pub const NativeId = enum(u32) { none = 0, _ };

/// A function: a closure (a proto with its upvalue cells) or a built-in (`native`). Kept as
/// `std.MultiArrayList(Func)` in `Objects`; a closure does not carry the built-in's part.
pub const Func = struct {
    proto: ast.ProtoId = 0,
    code: CodeId = .none, // the chunk proto belongs to
    upvals: []CellId = &.{},
    native: NativeId = .none,
};

/// A built-in's part of a function: a Zig function with optional state.
pub const Native = struct {
    builtin: Builtin,
    /// A built-in's name in Lua's argument errors: a Zig literal, not a runtime string.
    name: []const u8 = "",
    /// A built-in's own state, allocated once in the run arena: it is not a
    /// runtime object and does not move (skill rule 4).
    state: ?*anyopaque = null,
    vals: []Value = &.{},
};

comptime {
    // The 3 lists are 24 bytes each and the index 16; safe builds add a lock to each (32, 24).
    // The other fields take 24 bytes.
    assert(@sizeOf(Table) == 3 * @sizeOf(std.ArrayList(Value)) + @sizeOf(KeyIndex) + 24);
    assert(@sizeOf(Func) == 32);
    assert(@sizeOf(Native) == 48);
}

/// The run's objects (design.md 3.5, 3.9): every string's bytes, table, function and upvalue
/// cell, allocated from the run allocator and never freed before the run ends. A slice or
/// pointer into a store lives until the next append to it: resolve the handle at the use.
pub const Objects = struct {
    /// Grown through `ensure_bytes` only.
    bytes: std.ArrayList(u8) = .empty,
    tables: std.MultiArrayList(Table) = .empty,
    funcs: std.MultiArrayList(Func) = .empty,
    natives: std.MultiArrayList(Native) = .empty,
    cells: std.ArrayList(Value) = .empty,

    /// The object arrays with their reserved index 0.
    pub fn init(arena: Allocator) Allocator.Error!Objects {
        var o: Objects = .{};
        try o.tables.append(arena, .{});
        try o.funcs.append(arena, .{});
        try o.natives.append(arena, .{ .builtin = no_builtin });
        try o.cells.append(arena, NIL);
        return o;
    }

    /// A new built-in function.
    pub fn new_native(o: *Objects, arena: Allocator, n: Native) Allocator.Error!FuncId {
        try o.funcs.ensureUnusedCapacity(arena, 1);
        try o.natives.ensureUnusedCapacity(arena, 1);
        const native: NativeId = @fromBackingInt(@as(u32, @intCast(o.natives.len)));
        const id: FuncId = @fromBackingInt(@as(u32, @intCast(o.funcs.len)));
        o.natives.appendAssumeCapacity(n);
        o.funcs.appendAssumeCapacity(.{ .native = native });
        return id;
    }

    /// The index in `natives` of built-in function fi.
    pub inline fn native_index(o: *const Objects, fi: usize) usize {
        const n = o.funcs.items(.native)[fi];
        assert(n != .none);
        return @backingInt(n);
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

/// The reserved entry 0 of `natives`: no function names it.
fn no_builtin(_: *Eval, _: []const Value, _: FuncId) Error![]const Value {
    unreachable;
}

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
pub inline fn tainted_str_value(s: Str, err_num: u16) Value {
    return .{ .kind = .string, .taint_err = err_num, .n = s.n, .u = .{ .s = s.id } };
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
        return str_value(
            .{ .id = @fromBackingInt(@as(u32, @intCast(at - base))), .n = @intCast(s.len) },
        );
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
/// 1.5 and 1.7 are the same key: the codemode surface defines it so, and `pairs` and lookups
/// observe it. Spelled out because `@intFromFloat` is illegal out of range (design.md 3.8b).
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
            const bytes = as_str(o, k);
            const j = find_str(o, ti, bytes, str_hash(bytes)) orelse return NIL;
            return s.items(.vals)[ti].items[j];
        },
        .nil => return NIL,
        else => {},
    }
    const j = find_other(o, ti, hash_key(k)) orelse return NIL;
    return s.items(.vals)[ti].items[j];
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
    const j = find_str(o, ti, key, hash) orelse return NIL;
    return o.tables.items(.vals)[ti].items[j];
}

/// The entry of a string key in table ti's hash part.
fn find_str(o: *const Objects, ti: usize, key: []const u8, hash: u64) ?u32 {
    const s = o.tables.slice();
    const adapter: StrAdapter = .{
        .bytes = o.bytes.items,
        .keys = s.items(.keys)[ti].items,
        .key_hash = hash,
    };
    return s.items(.index)[ti].getKeyAdapted(key, adapter);
}

/// The entry of a key that is not a string in table ti's hash part.
fn find_other(o: *const Objects, ti: usize, k: HashKey) ?u32 {
    const s = o.tables.slice();
    const adapter: OtherAdapter = .{ .keys = s.items(.keys)[ti].items };
    return s.items(.index)[ti].getKeyAdapted(k, adapter);
}

/// The entry of key k in t's hash part.
pub fn hash_find(o: *const Objects, t: TableId, k: Value) ?u32 {
    const ti = table_index(o, t);
    if (k.kind == .string) {
        const bytes = as_str(o, k);
        return find_str(o, ti, bytes, str_hash(bytes));
    }
    return find_other(o, ti, hash_key(k));
}

/// Removes key k (not a string) from t's index; its entry stays with a nil value, so `next`
/// keeps the order. The entry's old value, or null: no such key.
fn take_other(o: *Objects, ti: usize, k: HashKey) ?Value {
    const s = o.tables.slice();
    const adapter: OtherAdapter = .{ .keys = s.items(.keys)[ti].items };
    const index = &s.items(.index)[ti];
    const p = index.getKeyPtrAdapted(k, adapter) orelse return null;
    const j = p.*;
    index.removeByPtr(p);
    const vals = s.items(.vals)[ti].items;
    defer vals[j] = NIL;
    return vals[j];
}

/// Sets t[key] = v. The key is not nil or NaN (callers check: "table index is nil").
pub fn raw_set(
    o: *Objects,
    arena: Allocator,
    t: TableId,
    key: Value,
    v: Value,
) Allocator.Error!void {
    assert(key.kind != .nil);
    const ti = table_index(o, t);
    const k = norm_key(key);
    if (k.kind == .int) {
        const arr = &o.tables.items(.arr)[ti];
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
            _ = take_other(o, ti, hash_key(k));
            try arr.append(arena, v);
            // move the keys that follow from the hash part
            // Each pass takes one key out of the hash part: bounded by its size.
            while (true) {
                const next = int_value(@as(i64, @intCast(arr.items.len)) + 1);
                const w = take_other(o, ti, hash_key(next)) orelse break;
                if (w.kind == .nil) break;
                try arr.append(arena, w);
            }
            return;
        }
    }
    if (k.kind == .string) return raw_set_key(
        o,
        arena,
        t,
        .{ .s = str_of(k), .hash = str_hash(as_str(o, k)) },
        v,
    );
    const adapter: OtherAdapter = .{ .keys = o.tables.items(.keys)[ti].items };
    _ = try set_entry(o, arena, ti, OtherAdapter, hash_key(k), adapter, k, v, .set);
}

/// raw_set for a string key whose hash is known: the key is hashed once.
pub fn raw_set_key(
    o: *Objects,
    arena: Allocator,
    t: TableId,
    k: StrKey,
    v: Value,
) Allocator.Error!void {
    const ti = table_index(o, t);
    const bytes = o.bytes.items[@backingInt(k.s.id)..][0..k.s.n];
    const adapter: StrAdapter = .{
        .bytes = o.bytes.items,
        .keys = o.tables.items(.keys)[ti].items,
        .key_hash = k.hash,
    };
    _ = try set_entry(o, arena, ti, StrAdapter, bytes, adapter, str_value(k.s), v, .set);
}

/// Adds string key k with value v (not nil) to t with one index lookup: json.decode's object
/// keys. false: t has the key already and nothing changes.
pub fn raw_add_key(
    o: *Objects,
    arena: Allocator,
    t: TableId,
    k: StrKey,
    v: Value,
) Allocator.Error!bool {
    assert(v.kind != .nil);
    const ti = table_index(o, t);
    const bytes = o.bytes.items[@backingInt(k.s.id)..][0..k.s.n];
    const adapter: StrAdapter = .{
        .bytes = o.bytes.items,
        .keys = o.tables.items(.keys)[ti].items,
        .key_hash = k.hash,
    };
    return set_entry(o, arena, ti, StrAdapter, bytes, adapter, str_value(k.s), v, .add);
}

/// What set_entry does with a key that is there: `set` gives it the value, `add` keeps it.
const SetMode = enum { set, add };

/// Sets the value of key k in table ti's hash part; `lookup` and `adapter` find k in the index.
/// A new key with a nil value is not added. true: k was not in the index.
fn set_entry(
    o: *Objects,
    arena: Allocator,
    ti: usize,
    comptime Adapter: type,
    lookup: Adapter.Key,
    adapter_given: Adapter,
    k: Value,
    v: Value,
    mode: SetMode,
) Allocator.Error!bool {
    const s = o.tables.slice();
    const vals = &s.items(.vals)[ti];
    const keys = &s.items(.keys)[ti];
    const index = &s.items(.index)[ti];
    var adapter = adapter_given;
    if (v.kind == .nil) {
        const j = index.getKeyAdapted(lookup, adapter) orelse return true;
        if (mode == .set) vals.items[j] = v;
        return false;
    }
    // Room first: an index entry never names a missing key. The index's own growth hashes the
    // keys again from `keys`.
    if (keys.items.len >= std.math.maxInt(u32)) return error.OutOfMemory;
    try keys.ensureUnusedCapacity(arena, 1);
    try vals.ensureUnusedCapacity(arena, 1);
    // The room can move the keys: the adapter reads them from their new place.
    adapter.keys = keys.items;
    const context: IndexContext = .{ .bytes = o.bytes.items, .keys = keys.items };
    const gop = try index.getOrPutContextAdapted(arena, lookup, adapter, context);
    if (gop.found_existing) {
        if (mode == .set) vals.items[gop.key_ptr.*] = v;
        return false;
    }
    gop.key_ptr.* = @intCast(keys.items.len);
    keys.appendAssumeCapacity(k);
    vals.appendAssumeCapacity(v);
    return true;
}

/// t[key] = v for a string key. The key's bytes go to the byte store.
pub fn raw_set_str(
    o: *Objects,
    arena: Allocator,
    t: TableId,
    key: []const u8,
    v: Value,
) Allocator.Error!void {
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
    return std.mem.print(buf, "{d}", .{i}) catch unreachable;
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
    return std.mem.print(buf, "{s}0x{X}", .{ prefix, address }) catch unreachable;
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
            if (o.funcs.items(.native)[id] != .none) {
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
        .string => a.n == b.n and (a.u.s == b.u.s or std.mem.eql(u8, as_str(o, a), as_str(o, b))),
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
    // Each pass takes one key of t: bounded by its size.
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
    try testing.expectEqual(@as(u32, 0), f.o.tables.items(.index)[ti].count());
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
        const k = try f.str(std.mem.print(&kb, "k{d}", .{i}) catch unreachable);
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
    const context: IndexContext = .{
        .bytes = f.o.bytes.items,
        .keys = f.o.tables.items(.keys)[hi].items,
    };
    try f.o.tables.items(.index)[hi].putContext(a, 1, {}, context);
    try testing.expectEqual(@as(i64, 2), raw_len(&f.o, h));
}

test "one index finds every kind of key and keeps the insertion order" {
    var f: Fixture = undefined;
    try f.init();
    defer f.arena_state.deinit();
    const t = try f.table();
    const other = try f.table();
    const keys = [_]Value{
        try f.str("a"),     int_value(-5), float_value(2.5), TRUE,
        table_value(other), try f.str(""), int_value(100),   FALSE,
    };
    for (keys, 0..) |k, i| try f.set(t, k, int_value(@intCast(i)));
    // The index grows many times: every key stays found, the strings and the others alike.
    for (0..300) |i| try f.set(
        t,
        float_value(@as(f64, @floatFromInt(i)) + 1000.5),
        int_value(@intCast(i)),
    );
    var kb: [16]u8 = undefined;
    for (0..300) |i| try f.set(
        t,
        try f.str(std.mem.print(&kb, "s{d}", .{i}) catch unreachable),
        int_value(@intCast(i)),
    );
    for (keys, 0..) |k, i| try testing.expectEqual(@as(i64, @intCast(i)), raw_get(&f.o, t, k).u.i);
    try testing.expectEqual(@as(i64, 299), raw_get(&f.o, t, float_value(1299.5)).u.i);
    try testing.expectEqual(@as(i64, 299), raw_get_str(&f.o, t, "s299").u.i);
    // An int key and a float key with the same bits are two keys; an int and a bool too.
    try testing.expectEqual(Kind.nil, raw_get(&f.o, t, int_value(1)).kind);
    try f.set(t, int_value(-5), NIL);
    try f.set(t, TRUE, NIL);
    var buf: [700]Value = undefined;
    const ks = keys_of(&f.o, t, &buf);
    try testing.expectEqual(@as(usize, 6 + 600), ks.len);
    try testing.expect(raw_equal(&f.o, ks[0], keys[0]));
    try testing.expect(raw_equal(&f.o, ks[1], keys[2]));
    try testing.expect(raw_equal(&f.o, ks[2], keys[4]));
    try testing.expect(raw_equal(&f.o, ks[5], keys[7]));
    // A removed key set again keeps its first position.
    try f.set(t, TRUE, int_value(9));
    try testing.expect(raw_equal(&f.o, keys_of(&f.o, t, &buf)[2], TRUE));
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
    try testing.expectEqualStrings(
        "table: 0x500000010",
        basic_tostring(&f.o, &buf, table_value(t)),
    );
}
