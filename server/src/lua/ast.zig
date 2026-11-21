//! The parser's output: nodes as a struct of arrays
//! (`std.MultiArrayList`) addressed by `u32` ids, children as spans of one id array, interned
//! names, string values as source slices or decoded bytes, and the proto tree with its scopes,
//! slots and upvalue descriptors. Everything lives in the arena of one parse.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

pub const NodeId = u32; // 0: none
pub const VarId = u32; // 0: none (a hidden for-loop state variable)
pub const ProtoId = u32; // 0: none; 1: the main chunk
pub const StrId = u32; // 0: none
pub const NameId = u32; // 0: none

/// llimits.h as ymir's Lua builds it (stock: 200): the C levels the parser may use.
pub const LUAI_MAXCCALLS: u32 = 64;
/// lparser.c: locals per function.
pub const MAXVARS: u32 = 200;
/// lfunc.h: upvalues per function.
pub const MAXUPVAL: u32 = 255;
/// A script over this many nodes is refused.
pub const NODES_MAX: u32 = 1_000_000;
/// codemode LUA_SOURCE_MAX: a script over 1 MiB is refused before the parse.
pub const SOURCE_MAX: u32 = 1 << 20;

/// A run of ids in `Ast.ids` (node or var ids by context).
pub const Span = struct {
    start: u32 = 0,
    len: u32 = 0,
};

pub const Op = enum(u8) {
    add,
    sub,
    mul,
    div,
    idiv,
    mod,
    pow,
    concat,
    eq,
    ne,
    lt,
    le,
    gt,
    ge,
    @"and",
    @"or",
    band,
    bor,
    bxor,
    shl,
    shr,
    neg,
    not,
    len,
    bnot,
};

pub const NodeKind = enum(u8) {
    none,
    // Expressions.
    nil,
    true,
    false,
    int,
    float,
    string,
    vararg,
    function,
    local,
    upvalue,
    global,
    index,
    call,
    method_call,
    table,
    binary,
    unary,
    paren,
    // Statements.
    block,
    local_decl,
    assign,
    call_stmt,
    do_stmt,
    while_stmt,
    repeat_stmt,
    if_stmt,
    num_for,
    gen_for,
    return_stmt,
    break_stmt,
    local_function,
    goto_stmt,
    label,
};

pub const NodeFlags = packed struct(u8) {
    /// A constant the parser computed (lcode.c folding, or `..` of two string constants).
    folded: bool = false,
    padding: u7 = 0,
};

/// One AST node. Field use by kind (line: the line the VM gives the node's errors: the operator
/// for binary/unary, the argument list for call/method_call, else the first token):
///   int v=i64 bits; float v=f64 bits; string v=StrId; function v=ProtoId
///   local v=VarId, name; upvalue v=index into the proto's upvalues, name; global name,
///   a=the _ENV expression when a script local or upvalue named _ENV is in scope (0: the chunk's)
///   index a=table b=key v=StrId of a constant string key; call a=callee list=args;
///   method_call a=receiver name list=args; table list=values list2=keys (0: positional);
///   binary op a b; unary op a; paren a (a call or '...' truncated to one value)
///   block list=statements; local_decl vars list=values; assign list2=targets list=values;
///   call_stmt a=call; do_stmt a=block; while_stmt a=cond b=block; repeat_stmt b=block
///   a=cond (inside the block's scope); if_stmt list=conds list2=blocks d=else block;
///   num_for vars(1) a=start b=limit c=step (0: none) d=block; gen_for vars list=exprs d=block;
///   return_stmt list=values; local_function vars(1) v=ProtoId; goto_stmt name; label name
pub const Node = struct {
    kind: NodeKind,
    op: Op = .add,
    flags: NodeFlags = .{},
    line: i32,
    name: NameId = 0,
    a: NodeId = 0,
    b: NodeId = 0,
    c: NodeId = 0,
    d: NodeId = 0,
    list: Span = .{},
    list2: Span = .{},
    vars: Span = .{},
    v: u64 = 0,
};

pub const Attrib = enum(u8) {
    regular,
    constant, // <const> kept in a slot
    close, // <close>
    compile_const, // <const> with a constant value: every use is the value (lparser.c RDKCTC)
    loop, // a for-loop control variable: read-only (Lua 5.5 rule, Options.loop_const)
};

pub const VarFlags = packed struct(u8) {
    captured: bool = false, // an upvalue of some inner function
    assigned: bool = false, // assigned after its declaration
    padding: u6 = 0,
};

pub const Var = struct {
    name: NameId,
    slot: i32, // per function, never reused
    proto: ProtoId, // the declaring function
    line: i32,
    attrib: Attrib = .regular,
    flags: VarFlags = .{},
    value: NodeId = 0, // a literal initial value (compile_const: the value of every use)
};

pub const UpvalDesc = struct {
    from_local: bool, // the enclosing function's local (index: its slot), else its upvalue
    attrib: Attrib = .regular,
    index: i32 = 0,
    name: NameId,
    variable: VarId = 0, // the variable at the end of the chain (0: the chunk's _ENV)
};

pub const Proto = struct {
    params: Span = .{}, // var ids
    vararg: bool = false,
    method: bool = false, // function a:b(): self is params[0]
    body: NodeId = 0,
    nslots: i32 = 0,
    upvals: Span = .{}, // into Ast.upvals
    line: i32,
    last_line: i32 = 0,
    parent: ProtoId,
};

pub const Str = struct {
    offset: u32,
    len: u32,
    decoded: bool, // in Ast.bytes, else in the source
};

pub const Name = struct {
    text: []const u8, // a slice of the source or a static string
    hash: u32,
};

pub const ErrorKind = enum(u8) {
    none,
    syntax, // LUA_ERRSYNTAX
    runtime, // LUA_ERRRUN raised while parsing ("C stack overflow")
};

pub const Error = struct {
    kind: ErrorKind = .none,
    message: []const u8 = "", // as the VM gives it
    line: i32 = 0,
    loop_const: bool = false, // the Lua 5.5 rule (read-only for-loop variables) raised it
};

pub const Options = struct {
    chunk: []const u8 = "codemode", // the chunk name as luaL_loadbuffer gets it
    loop_const: bool = true, // reject assignments of for-loop control variables (Lua 5.5)
};

/// The parse of one chunk. Every list is allocated in the parse's arena.
/// The source bytes of one top-level statement: from its first token to the end of its last.
pub const TopSpan = struct { start: u32, end: u32 };

pub const Ast = struct {
    source: []const u8 = "",
    nodes: std.MultiArrayList(Node) = .empty,
    ids: std.ArrayList(u32) = .empty,
    vars: std.ArrayList(Var) = .empty,
    protos: std.ArrayList(Proto) = .empty,
    upvals: std.ArrayList(UpvalDesc) = .empty,
    strs: std.ArrayList(Str) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    names: std.ArrayList(Name) = .empty,
    name_table: []u32 = &.{}, // open addressing: NameId, 0 empty
    main: ProtoId = 0,
    body: NodeId = 0, // the chunk's block, when done
    /// The source bytes of each main-block statement node, in the order of the chunk's list.
    top_spans: std.ArrayList(TopSpan) = .empty,

    pub fn span_ids(ast: *const Ast, span: Span) []const u32 {
        return ast.ids.items[span.start..][0..span.len];
    }

    pub fn name_text(ast: *const Ast, id: NameId) []const u8 {
        assert(id != 0);
        return ast.names.items[id].text;
    }

    /// A string value; a decoded one stays valid until the next string is added.
    pub fn str_text(ast: *const Ast, id: StrId) []const u8 {
        assert(id != 0);
        const s = ast.strs.items[id];
        if (s.decoded) return ast.bytes.items[s.offset..][0..s.len];
        return ast.source[s.offset..][0..s.len];
    }

    pub fn add_str(ast: *Ast, arena: Allocator, from: u32, to: u32) Allocator.Error!StrId {
        assert(from <= to);
        assert(to <= ast.source.len);
        const id: StrId = @intCast(ast.strs.items.len);
        try ast.strs.append(arena, .{ .offset = from, .len = to - from, .decoded = false });
        return id;
    }

    pub fn add_bytes(ast: *Ast, arena: Allocator, b: []const u8) Allocator.Error!StrId {
        const offset: u32 = @intCast(ast.bytes.items.len);
        try ast.bytes.appendSlice(arena, b);
        const id: StrId = @intCast(ast.strs.items.len);
        try ast.strs.append(arena, .{
            .offset = offset,
            .len = @intCast(b.len),
            .decoded = true,
        });
        return id;
    }

    /// The id of a name, added on first use. `text` must outlive the Ast (source or static).
    pub fn intern(ast: *Ast, arena: Allocator, text: []const u8) Allocator.Error!NameId {
        assert(ast.name_table.len >= 2);
        assert(std.math.isPowerOfTwo(ast.name_table.len));
        const hash = name_hash(text);
        const mask: u32 = @intCast(ast.name_table.len - 1);
        var i: u32 = hash & mask;
        // The table is at most half full: the probe ends at an empty slot.
        while (ast.name_table[i] != 0) : (i = (i + 1) & mask) {
            const id = ast.name_table[i];
            const n = ast.names.items[id];
            if (n.hash == hash and std.mem.eql(u8, n.text, text)) return id;
        }
        const id: NameId = @intCast(ast.names.items.len);
        try ast.names.append(arena, .{ .text = text, .hash = hash });
        ast.name_table[i] = id;
        if (ast.names.items.len * 2 > ast.name_table.len) try ast.grow_names(arena);
        return id;
    }

    fn grow_names(ast: *Ast, arena: Allocator) Allocator.Error!void {
        const table = try arena.alloc(u32, ast.name_table.len * 2);
        @memset(table, 0);
        const mask: u32 = @intCast(table.len - 1);
        for (ast.name_table) |id| {
            if (id == 0) continue;
            var j: u32 = ast.names.items[id].hash & mask;
            while (table[j] != 0) j = (j + 1) & mask;
            table[j] = id;
        }
        ast.name_table = table;
    }
};

/// FNV-1a.
pub fn name_hash(text: []const u8) u32 {
    var h: u32 = 2166136261;
    for (text) |c| h = (h ^ c) *% 16777619;
    return h;
}

comptime {
    assert(@sizeOf(Span) == 8);
    assert(@sizeOf(Node) == 64);
    assert(@sizeOf(Var) <= 24);
    assert(@sizeOf(UpvalDesc) <= 16);
    assert(NODES_MAX < std.math.maxInt(u32));
}
