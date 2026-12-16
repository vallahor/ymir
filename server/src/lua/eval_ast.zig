//! The evaluator's view of a parse: a `Code` is one parsed chunk (the script or a loaded chunk)
//! with its node accessors. The nodes stay the parser's struct of arrays; names and string literals
//! are put into the run's byte store once per Code, so a literal is offset + length.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");
const ir = @import("ir.zig");

pub const Node = ast.Node;
pub const NodeId = ast.NodeId;
pub const NodeKind = ast.NodeKind;
pub const Op = ast.Op;
pub const Var = ast.Var;
pub const NameId = ast.NameId;
pub const Proto = ast.Proto;
pub const ProtoId = ast.ProtoId;
pub const Span = ast.Span;
pub const Str = value.Str;

pub const NODES_MAX = ast.NODES_MAX;

/// One parsed chunk. The parse's lists are read-only after the parse
/// and live as long as the run (the parser outlives the run's evaluation): `nodes` is the std
/// container's own view of them (skill rule 4: input data that nothing grows or frees).
pub const Code = struct {
    tree: ast.Ast,
    nodes: std.MultiArrayList(Node).Slice,
    /// A loaded chunk's name in messages (luaO_chunkid's form); "": the script's.
    chunk: []const u8 = "",
    /// A loaded chunk's name as load got it (debug.getinfo's source).
    source: []const u8 = "",
    /// The id of the name "_ENV".
    name_env: NameId,
    /// Where the source and the decoded string bytes start in the run's byte store.
    source_base: u32,
    decoded_base: u32,
    /// Each name's bytes in the byte store and their hash, by NameId: a global or a method name
    /// is hashed once per Code, not at each lookup.
    names: []const value.StrKey,
    /// The hash of each string literal's bytes, by StrId: a constant key (`t.x`, `{x = 1}`).
    str_hashes: []const u64,
    /// An _ENV upvalue of this chunk may hold another table than the globals.
    env_moved: bool = false,
    /// The IR of each proto, by ProtoId (ir.zig); a proto without one runs on the tree.
    fns: []const ir.Fn = &.{},
};

/// The Code of a parse: its source, decoded strings and names go to the byte store once, and
/// each function is lowered (error.TooLarge: one is over `ir.INSTS_MAX` instructions).
pub fn code_init(o: *value.Objects, arena: Allocator, tree: ast.Ast) ir.Error!Code {
    assert(tree.names.items.len >= 2);
    const bytes_len = o.bytes.items.len + tree.source.len + tree.bytes.items.len;
    if (bytes_len > std.math.maxInt(u32)) return error.OutOfMemory;
    const source_base: u32 = @intCast(o.bytes.items.len);
    try o.ensure_bytes(arena, tree.source.len + tree.bytes.items.len);
    o.bytes.appendSliceAssumeCapacity(tree.source);
    const decoded_base: u32 = @intCast(o.bytes.items.len);
    o.bytes.appendSliceAssumeCapacity(tree.bytes.items);
    const names = try arena.alloc(value.StrKey, tree.names.items.len);
    const name_env = try map_names(o, arena, tree, source_base, names, 0);
    assert(name_env != 0);
    const str_hashes = try arena.alloc(u64, tree.strs.items.len);
    hash_strs(tree, str_hashes, 0);
    var c: Code = .{
        .tree = tree,
        .nodes = tree.nodes.slice(),
        .name_env = name_env,
        .source_base = source_base,
        .decoded_base = decoded_base,
        .names = names,
        .str_hashes = str_hashes,
    };
    c.fns = try ir.lower_all(arena, &c);
    return c;
}

/// The hash of each string literal of `tree` from `from`. StrId 0 is no literal.
fn hash_strs(tree: ast.Ast, hashes: []u64, from: usize) void {
    assert(hashes.len == tree.strs.items.len);
    for (hashes[from..], from..) |*h, i| {
        h.* = if (i == 0) 0 else value.str_hash(tree.str_text(@intCast(i)));
    }
}

/// Each name of `tree` from `from` as bytes of the store: a name in the source is its offset
/// there, another one is copied. The id of "_ENV" among them, else 0.
fn map_names(
    o: *value.Objects,
    arena: Allocator,
    tree: ast.Ast,
    source_base: u32,
    names: []value.StrKey,
    from: usize,
) Allocator.Error!NameId {
    assert(names.len == tree.names.items.len);
    const src_start = @intFromPtr(tree.source.ptr);
    var name_env: NameId = 0;
    for (tree.names.items[from..], names[from..], from..) |n, *s, i| {
        const at = @intFromPtr(n.text.ptr);
        if (n.text.len > 0 and at >= src_start and at + n.text.len <= src_start + tree.source.len) {
            const offset: u32 = @intCast(at - src_start);
            s.s = .{ .id = @fromBackingInt(source_base + offset), .n = @intCast(n.text.len) };
        } else {
            // A name the parser interned from a literal ("_ENV", "self"): copied.
            s.s = value.str_of(try value.str_copy(o, arena, n.text));
        }
        s.hash = value.str_hash(n.text);
        if (name_env == 0 and std.mem.eql(u8, n.text, "_ENV")) name_env = @intCast(i);
    }
    return name_env;
}

/// The Code of a parse that grows while it runs (engine.zig `run_streamed`). The byte store
/// keeps room for the largest source and for as many decoded bytes, so `code_grow` copies each
/// new byte once and the offsets of the literals stay valid.
pub fn code_open(o: *value.Objects, arena: Allocator, tree: ast.Ast) Allocator.Error!Code {
    const room: usize = 2 * @as(usize, ast.SOURCE_MAX);
    if (o.bytes.items.len + room > std.math.maxInt(u32)) return error.OutOfMemory;
    const source_base: u32 = @intCast(o.bytes.items.len);
    try o.ensure_bytes(arena, room);
    o.bytes.appendNTimesAssumeCapacity(0, room);
    var c: Code = .{
        .tree = .{},
        .nodes = tree.nodes.slice(),
        .name_env = 0,
        .source_base = source_base,
        .decoded_base = source_base + ast.SOURCE_MAX,
        .names = &.{},
        .str_hashes = &.{},
    };
    try code_grow(o, arena, &c, tree);
    assert(c.name_env != 0);
    return c;
}

/// `c` after its parse grew to `tree`: the new source and decoded bytes and the new names go
/// to the store. The caller checks the source against `ast.SOURCE_MAX`.
pub fn code_grow(
    o: *value.Objects,
    arena: Allocator,
    c: *Code,
    tree: ast.Ast,
) Allocator.Error!void {
    const old = c.tree;
    assert(tree.source.len <= ast.SOURCE_MAX);
    assert(tree.bytes.items.len <= ast.SOURCE_MAX);
    assert(tree.source.len >= old.source.len);
    assert(tree.bytes.items.len >= old.bytes.items.len);
    if (old.source.len > 0) assert(tree.source.ptr == old.source.ptr);
    const source = o.bytes.items[c.source_base..][0..ast.SOURCE_MAX];
    @memcpy(source[old.source.len..tree.source.len], tree.source[old.source.len..]);
    const decoded = o.bytes.items[c.decoded_base..][0..ast.SOURCE_MAX];
    const bytes = tree.bytes.items;
    @memcpy(decoded[old.bytes.items.len..bytes.len], bytes[old.bytes.items.len..]);
    if (tree.names.items.len > c.names.len) {
        const names = try arena.alloc(value.StrKey, tree.names.items.len);
        @memcpy(names[0..c.names.len], c.names);
        const name_env = try map_names(o, arena, tree, c.source_base, names, c.names.len);
        if (c.name_env == 0) c.name_env = name_env;
        c.names = names;
    }
    if (tree.strs.items.len > c.str_hashes.len) {
        const hashes = try arena.alloc(u64, tree.strs.items.len);
        @memcpy(hashes[0..c.str_hashes.len], c.str_hashes);
        hash_strs(tree, hashes, c.str_hashes.len);
        c.str_hashes = hashes;
    }
    c.tree = tree;
    c.nodes = tree.nodes.slice();
}

/// `c` with its own copy of the source when its parse reads `buffer`, a text that goes before
/// `c` does (a streamed run's source, freed with the stream): the tree's source, the names and
/// the chunk texts that are slices of it then read the copy in `arena`.
pub fn rebase_source(arena: Allocator, c: *Code, buffer: []const u8) Allocator.Error!void {
    const old = c.tree.source;
    if (old.len == 0 or !inside(old, buffer)) return;
    const owned = try arena.dupe(u8, old);
    for (c.tree.names.items) |*n| n.text = rebased(n.text, old, owned);
    c.chunk = rebased(c.chunk, old, owned);
    c.source = rebased(c.source, old, owned);
    c.tree.source = owned;
    assert(c.tree.source.ptr != old.ptr);
}

/// `text` lies in `buffer`.
fn inside(text: []const u8, buffer: []const u8) bool {
    const start = @intFromPtr(buffer.ptr);
    const at = @intFromPtr(text.ptr);
    return at >= start and at + text.len <= start + buffer.len;
}

/// `text` at the same offset in `owned` when it is a slice of `old`, else `text`.
fn rebased(text: []const u8, old: []const u8, owned: []const u8) []const u8 {
    assert(old.len == owned.len);
    if (text.len == 0 or !inside(text, old)) return text;
    return owned[@intFromPtr(text.ptr) - @intFromPtr(old.ptr) ..][0..text.len];
}

/// Field f of node id (ast.field): 0 or an empty span when its kind has none.
pub inline fn field(c: *const Code, id: NodeId, comptime f: ast.Field) @FieldType(
    ast.Full,
    @tagName(f),
) {
    return ast.field(c.nodes, c.tree.ids.items, id, f);
}

/// Every field of node id.
pub fn full(c: *const Code, id: NodeId) ast.Full {
    return ast.full_of(c.nodes, c.tree.ids.items, id);
}

/// The node ids of a span (a list of children).
pub inline fn kids(c: *const Code, s: Span) []const NodeId {
    return c.tree.ids.items[s.start..][0..s.len];
}

pub inline fn var_of(c: *const Code, id: u32) *const Var {
    assert(id != 0);
    return &c.tree.vars.items[id];
}

pub inline fn proto_of(c: *const Code, id: ProtoId) *const Proto {
    assert(id != 0);
    return &c.tree.protos.items[id];
}

/// A name's text (the parser's slice: source or a literal).
pub inline fn name_text(c: *const Code, id: NameId) []const u8 {
    return c.tree.names.items[id].text;
}

/// A name as a string value in the byte store.
pub inline fn name_value(c: *const Code, id: NameId) value.Value {
    return value.str_value(c.names[id].s);
}

/// A name as a table key with its hash.
pub inline fn name_key(c: *const Code, id: NameId) value.StrKey {
    return c.names[id];
}

/// The value of a String node, or a constant string key of an Index node, in the byte store.
pub inline fn str_of(c: *const Code, id: ast.StrId) value.Value {
    const s = c.tree.strs.items[id];
    const base = if (s.decoded) c.decoded_base else c.source_base;
    return value.str_value(.{ .id = @fromBackingInt(base + s.offset), .n = s.len });
}

/// A String node's value as a table key with its hash.
pub inline fn str_key(c: *const Code, id: ast.StrId) value.StrKey {
    return .{ .s = value.str_of(str_of(c, id)), .hash = c.str_hashes[id] };
}

/// A String node's text (the parser's bytes).
pub inline fn str_text(c: *const Code, id: ast.StrId) []const u8 {
    return c.tree.str_text(id);
}

pub inline fn int_of(v: u64) i64 {
    return @bitCast(v);
}

pub inline fn float_of(v: u64) f64 {
    return @bitCast(v);
}

test "code_init puts literals and names in the byte store once" {
    const Parser = @import("parser.zig");
    const gpa = std.testing.allocator;
    var p: Parser = undefined;
    p.init(gpa);
    defer p.deinit();
    try std.testing.expect(try p.parse("local s = 'a\\tb' x = s .. 'plain'", .{}));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var o = try value.Objects.init(arena);
    const c = try code_init(&o, arena, p.ast);
    const used = o.bytes.items.len;
    var found: u32 = 0;
    for (c.nodes.items(.kind), c.nodes.items(.data)) |k, d| {
        if (k != .string) continue;
        const s = str_of(&c, d.lhs);
        const t = value.as_str(&o, s);
        if (std.mem.eql(u8, t, "a\tb") or std.mem.eql(u8, t, "plain")) found += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), found);
    try std.testing.expectEqual(used, o.bytes.items.len);
    try std.testing.expectEqualStrings("_ENV", name_text(&c, c.name_env));
}
