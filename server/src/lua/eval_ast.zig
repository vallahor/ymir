//! The evaluator's view of a parse: a `Code` is one parsed chunk (the script or a loaded chunk) with its node accessors.
//! The nodes stay the parser's struct of arrays; names and string literals are put into the run's
//! byte store once per Code, so a literal is offset + length.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");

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
    /// Each name's bytes in the byte store, by NameId.
    names: []const Str,
    /// An _ENV upvalue of this chunk may hold another table than the globals.
    env_moved: bool = false,
};

/// The Code of a parse: its source, decoded strings and names go to the byte store once.
pub fn code_init(o: *value.Objects, arena: Allocator, tree: ast.Ast) Allocator.Error!Code {
    assert(tree.names.items.len >= 2);
    const bytes_len = o.bytes.items.len + tree.source.len + tree.bytes.items.len;
    if (bytes_len > std.math.maxInt(u32)) return error.OutOfMemory;
    const source_base: u32 = @intCast(o.bytes.items.len);
    try o.ensure_bytes(arena, tree.source.len + tree.bytes.items.len);
    o.bytes.appendSliceAssumeCapacity(tree.source);
    const decoded_base: u32 = @intCast(o.bytes.items.len);
    o.bytes.appendSliceAssumeCapacity(tree.bytes.items);
    const names = try arena.alloc(Str, tree.names.items.len);
    const src_start = @intFromPtr(tree.source.ptr);
    var name_env: NameId = 0;
    for (tree.names.items, names, 0..) |n, *s, i| {
        const at = @intFromPtr(n.text.ptr);
        if (n.text.len > 0 and at >= src_start and at + n.text.len <= src_start + tree.source.len) {
            const offset: u32 = @intCast(at - src_start);
            s.* = .{ .id = @fromBackingInt(source_base + offset), .n = @intCast(n.text.len) };
        } else {
            // A name the parser interned from a literal ("_ENV", "self"): copied.
            s.* = value.str_of(try value.str_copy(o, arena, n.text));
        }
        if (name_env == 0 and std.mem.eql(u8, n.text, "_ENV")) name_env = @intCast(i);
    }
    assert(name_env != 0);
    return .{
        .tree = tree,
        .nodes = tree.nodes.slice(),
        .name_env = name_env,
        .source_base = source_base,
        .decoded_base = decoded_base,
        .names = names,
    };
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
    return value.str_value(c.names[id]);
}

/// The value of a String node, or a constant string key of an Index node, in the byte store.
pub inline fn str_of(c: *const Code, id: ast.StrId) value.Value {
    const s = c.tree.strs.items[id];
    const base = if (s.decoded) c.decoded_base else c.source_base;
    return value.str_value(.{ .id = @fromBackingInt(base + s.offset), .n = s.len });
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
    const parser = @import("parser.zig");
    const gpa = std.testing.allocator;
    var p: parser.Parser = undefined;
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
    for (c.nodes.items(.kind), c.nodes.items(.v)) |k, v| {
        if (k != .string) continue;
        const s = str_of(&c, @intCast(v));
        const t = value.as_str(&o, s);
        if (std.mem.eql(u8, t, "a\tb") or std.mem.eql(u8, t, "plain")) found += 1;
    }
    try std.testing.expectEqual(@as(u32, 2), found);
    try std.testing.expectEqual(used, o.bytes.items.len);
    try std.testing.expectEqualStrings("_ENV", name_text(&c, c.name_env));
}
