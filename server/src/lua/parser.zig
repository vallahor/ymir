//! The Lua 5.4 parser (manual sections 3.2 to 3.5 and 9), on the design of lparser.c:
//! recursive descent with lparser.c's subexpr priorities, one pass that resolves scopes, slots
//! and upvalues and folds constants by lcode.c's rules. Errors are lparser.c's messages; the first
//! one ends the parse. Recursion is bounded by LUAI_MAXCCALLS (64 C levels, "C stack overflow").
//!
//! One parser: its arena owns the Ast of the last parse. Pair init with deinit; the parser must
//! not move while it parses (the lexer points into it).

const Parser = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_mod = @import("ast.zig");
const Lexer = @import("lexer.zig");

/// The C library's pow, as lvm.c luai_numpow.
extern "c" fn pow(x: f64, y: f64) f64;

const Ast = ast_mod.Ast;
const Node = ast_mod.Node;
const NodeId = ast_mod.NodeId;
const NodeKind = ast_mod.NodeKind;
const VarId = ast_mod.VarId;
const ProtoId = ast_mod.ProtoId;
const NameId = ast_mod.NameId;
const Span = ast_mod.Span;
const Op = ast_mod.Op;
const Attrib = ast_mod.Attrib;
const UpvalDesc = ast_mod.UpvalDesc;
const Options = ast_mod.Options;
const Token = Lexer.Token;
const Tk = Lexer.Tk;
const ch = Lexer.ch;
const Fail = Lexer.Fail;

arena_state: std.heap.ArenaAllocator,
arena: Allocator,
options: Options,
lx: Lexer,
t: Token,
ahead: Token,
has_ahead: bool,
lastline: i32,
ast: Ast,
// Parse state.
stack: std.ArrayList(u32),
actvar: std.ArrayList(VarId),
labels: std.ArrayList(LabelDesc),
gotos: std.ArrayList(LabelDesc),
funcs: [FUNCS_MAX]FuncState,
func_count: u32,
blocks: [BLOCKS_MAX]BlockState,
block_count: u32,
ccalls: u32,
name_env: NameId,
name_break: NameId,
name_self: NameId,
/// Streamed parse: the source offset where the last `stream_next` began.
batch_start: u32,
/// Streamed parse: a main-block `return` ran as its own batch; only the end may follow.
after_return: bool,
/// The end of the last token consumed.
last_end: u32,

const LUAI_MAXCCALLS = ast_mod.LUAI_MAXCCALLS;
const MAXVARS = ast_mod.MAXVARS;
const MAXUPVAL = ast_mod.MAXUPVAL;
const UNARY_PRIORITY: u8 = 12;
/// Each nested function costs a C level.
const FUNCS_MAX: u32 = LUAI_MAXCCALLS + 2;
/// A statement level opens at most three blocks.
const BLOCKS_MAX: u32 = 4 * LUAI_MAXCCALLS + 4;

/// lparser.c priority[], by Op (left, right); unary operators have no entry.
const PRIORITY_LEFT = std.enums.directEnumArray(Op, u8, 0, .{
    .add = 10,
    .sub = 10,
    .mul = 11,
    .mod = 11,
    .pow = 14,
    .div = 11,
    .idiv = 11,
    .band = 6,
    .bor = 4,
    .bxor = 5,
    .shl = 7,
    .shr = 7,
    .concat = 9,
    .eq = 3,
    .lt = 3,
    .le = 3,
    .ne = 3,
    .gt = 3,
    .ge = 3,
    .@"and" = 2,
    .@"or" = 1,
    .neg = 0,
    .not = 0,
    .len = 0,
    .bnot = 0,
});
const PRIORITY_RIGHT = std.enums.directEnumArray(Op, u8, 0, .{
    .add = 10,
    .sub = 10,
    .mul = 11,
    .mod = 11,
    .pow = 13,
    .div = 11,
    .idiv = 11,
    .band = 6,
    .bor = 4,
    .bxor = 5,
    .shl = 7,
    .shr = 7,
    .concat = 8,
    .eq = 3,
    .lt = 3,
    .le = 3,
    .ne = 3,
    .gt = 3,
    .ge = 3,
    .@"and" = 2,
    .@"or" = 1,
    .neg = 0,
    .not = 0,
    .len = 0,
    .bnot = 0,
});

const ExpKind = enum(u8) {
    value,
    variable, // assignable (lparser.c vkisvar)
    call, // a call that is not parenthesized
    vararg,
};

const Exp = struct {
    node: NodeId,
    k: ExpKind = .value,
    cvar: VarId = 0, // a compile-time constant variable read (lparser.c VCONST): its value is node
};

const LabelDesc = struct {
    name: NameId,
    line: i32,
    nactvar: u32,
};

const BlockState = struct {
    nactvar: u32,
    first_label: u32,
    first_goto: u32,
    is_loop: bool,
};

const FuncState = struct {
    proto: ProtoId,
    first_block: u32, // its outermost block in Parser.blocks
    first_local: u32, // into Parser.actvar
    nactvar: u32,
    first_label: u32,
    nslots: i32,
    upvals: std.ArrayList(UpvalDesc), // kept between functions at the same depth
    vararg: bool,
};

const ResolvedKind = enum(u8) { global, local, upval, constant };

const Resolved = struct {
    kind: ResolvedKind,
    variable: VarId = 0,
    index: i32 = 0,
};

/// One owner supplies the same backing allocator and serializes access to its idle arenas.
/// A checked-out parser is private to its run. Only allocation capacity goes back.
pub const Pool = struct {
    const idle_max = 4;
    const retained_bytes_max = 64 * 1024;
    idle: [idle_max]std.heap.ArenaAllocator.State = undefined,
    count: u8 = 0,

    pub fn take(pool: *Pool, gpa: Allocator, parser: *Parser) void {
        parser.init(gpa);
        if (pool.count == 0) return;
        pool.count -= 1;
        parser.arena_state.state = pool.idle[pool.count];
        pool.idle[pool.count] = undefined;
    }

    pub fn give(pool: *Pool, parser: *Parser) void {
        if (pool.count == idle_max) return parser.deinit();
        if (!parser.arena_state.reset(.{ .retain_with_limit = retained_bytes_max })) {
            return parser.deinit();
        }
        pool.idle[pool.count] = parser.arena_state.state;
        pool.count += 1;
        parser.* = undefined;
    }

    pub fn deinit(pool: *Pool, gpa: Allocator) void {
        assert(pool.count <= idle_max);
        for (pool.idle[0..pool.count]) |state| state.promote(gpa).deinit();
        pool.* = undefined;
    }
};

test "lua parser pool reuses storage without names from the previous run" {
    const testing = std.testing;
    var pool: Pool = .{};
    defer pool.deinit(testing.allocator);
    var parser: Parser = undefined;
    pool.take(testing.allocator, &parser);
    // Preheat a single block so its first node array has the same address on reuse.
    _ = try parser.arena.alloc(u8, Pool.retained_bytes_max / 2);
    try testing.expect(try parser.parse("local first = 1", .{}));
    const name_count = parser.ast.names.items.len;
    try testing.expectEqualStrings("first", parser.ast.names.items[name_count - 1].text);
    const address = @intFromPtr(parser.ast.nodes.bytes);
    pool.give(&parser);
    try testing.expectEqual(1, pool.count);
    pool.take(testing.allocator, &parser);
    defer pool.give(&parser);
    try testing.expect(try parser.parse("local other = 2", .{}));
    try testing.expectEqual(address, @intFromPtr(parser.ast.nodes.bytes));
    try testing.expectEqualStrings("local other = 2", parser.ast.source);
    try testing.expectEqual(name_count, parser.ast.names.items.len);
    try testing.expectEqualStrings("other", parser.ast.names.items[name_count - 1].text);

    // A large run must not pin its peak. Excess idle arenas go back to the allocator.
    const leases_max = Pool.idle_max + 1;
    var leases: [leases_max]Parser = undefined;
    for (&leases) |*lease| {
        pool.take(testing.allocator, lease);
        _ = try lease.arena.alloc(u8, Pool.retained_bytes_max * 2);
    }
    for (&leases) |*lease| pool.give(lease);
    try testing.expectEqual(Pool.idle_max, pool.count);
    for (pool.idle) |state| {
        try testing.expect(state.promote(testing.allocator).queryCapacity() <=
            Pool.retained_bytes_max);
    }
}

pub fn init(p: *Parser, gpa: Allocator) void {
    p.* = undefined;
    p.arena_state = .init(gpa);
    p.arena = p.arena_state.allocator();
}

pub fn deinit(p: *Parser) void {
    p.arena_state.deinit();
    p.* = undefined;
}

/// The parse error after `parse` returned false.
pub fn err(p: *const Parser) ast_mod.Error {
    assert(p.lx.err.kind != .none);
    return p.lx.err;
}

/// The token the parse error names, when it names one.
pub fn error_token(p: *const Parser) ?Token {
    assert(p.lx.err.kind != .none);
    return p.lx.err_at;
}

/// Starts the lexer on `src` alone: the caller reads the tokens with `p.lx.scan()`.
pub fn lex_only(p: *Parser, src: []const u8) Allocator.Error!void {
    _ = p.arena_state.reset(.retain_capacity);
    p.arena = p.arena_state.allocator();
    try p.begin(src, .{});
}

/// Parses a whole chunk into `p.ast` (valid until the next parse). false: `p.err()` holds the
/// VM's message. The arena of the previous parse is reused.
pub fn parse(p: *Parser, src: []const u8, options: Options) Allocator.Error!bool {
    _ = p.arena_state.reset(.retain_capacity);
    p.arena = p.arena_state.allocator();
    try p.begin(src, options);
    p.chunk() catch |e| switch (e) {
        error.ParseFailed => {
            assert(p.lx.err.kind != .none);
            return false;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    assert(p.lx.err.kind == .none);
    assert(p.func_count == 0);
    assert(p.block_count == 0);
    return true;
}

fn begin(p: *Parser, src: []const u8, options: Options) Allocator.Error!void {
    const a = p.arena;
    p.options = options;
    p.ast = .{ .source = src };
    // First capacities from the source size: an arena keeps a grown array's old block. The
    // ratios are above the largest counts per source byte that `zig build bench_lua_parse --
    // 1 tools/*.lua` gave (2026-11-21: nodes 0.132, ids 0.082, vars 0.012, strs 0.024); the
    // constant covers the short scripts (vm_golden: up to 0.45 nodes per byte).
    try p.ast.nodes.ensureTotalCapacity(a, src.len / 7 + 32);
    try p.ast.ids.ensureTotalCapacity(a, src.len / 12 + 16);
    try p.ast.vars.ensureTotalCapacity(a, src.len / 64 + 8);
    try p.ast.strs.ensureTotalCapacity(a, src.len / 32 + 8);
    try p.ast.protos.ensureTotalCapacity(a, 16);
    try p.ast.upvals.ensureTotalCapacity(a, 16);
    try p.ast.names.ensureTotalCapacity(a, 64);
    p.ast.name_table = try a.alloc(u32, 128);
    @memset(p.ast.name_table, 0);
    // Index 0 of each list is "none".
    p.ast.nodes.appendAssumeCapacity(.{ .kind = .none, .line = 0 });
    p.ast.vars.appendAssumeCapacity(.{ .name = 0, .slot = 0, .proto = 0, .line = 0 });
    p.ast.protos.appendAssumeCapacity(.{ .line = 0, .parent = 0 });
    p.ast.strs.appendAssumeCapacity(.{ .offset = 0, .len = 0, .decoded = false });
    p.ast.names.appendAssumeCapacity(.{ .text = "", .hash = 0 });
    p.stack = .empty;
    try p.stack.ensureTotalCapacity(a, 64);
    p.actvar = .empty;
    try p.actvar.ensureTotalCapacity(a, 64);
    p.labels = .empty;
    p.gotos = .empty;
    for (&p.funcs) |*fs| fs.upvals = .empty;
    p.func_count = 0;
    p.block_count = 0;
    p.ccalls = 0;
    p.has_ahead = false;
    p.lastline = 1;
    p.last_end = 0;
    p.lx.init(src, &p.ast, a, try chunk_id(a, options.chunk));
    p.t = .{ .kind = .eos, .start = 0, .end = 0, .line = 1 };
    p.ahead = p.t;
    p.name_env = try p.ast.intern(a, "_ENV");
    p.name_break = try p.ast.intern(a, "break");
    p.name_self = try p.ast.intern(a, "self");
}

/// lparser.c mainfunc: a vararg function with the upvalue _ENV, then statements up to <eof>.
fn chunk(p: *Parser) Fail!void {
    try p.chunk_open();
    // Each statement consumes at least one token: bounded by the source.
    while (true) {
        if (p.block_follow(true)) break;
        const is_return = p.t.kind == .kw_return;
        try p.top_statement();
        if (is_return) break;
    }
    try p.chunk_close();
}

/// A main-block statement: each node it pushes spans its source bytes.
fn top_statement(p: *Parser) Fail!void {
    const start = p.t.start;
    const mark = p.stack.items.len;
    assert(p.ast.top_spans.items.len == mark);
    if (p.options.top_empty and p.t.kind == ch(';')) {
        const id = try p.new_node(.empty_stmt, p.t.line);
        try p.statement();
        try p.push(id);
    } else {
        try p.statement();
    }
    for (mark..p.stack.items.len) |_| {
        try p.ast.top_spans.append(p.arena, .{ .start = start, .end = p.last_end });
        try p.ast.top_nodes_end.append(p.arena, @intCast(p.ast.nodes.len));
    }
}

/// The main function before its first statement; its statements go on `stack` from 0.
fn chunk_open(p: *Parser) Fail!void {
    assert(p.stack.items.len == 0);
    p.ast.main = try p.add_proto(0);
    try p.open_func(p.ast.main);
    p.funcs[0].vararg = true;
    p.ast.protos.items[p.ast.main].vararg = true;
    try p.funcs[0].upvals.append(p.arena, .{ .from_local = true, .name = p.name_env });
    try p.next();
}

fn chunk_close(p: *Parser) Fail!void {
    try p.check(.eos);
    try p.close_func();
    const b = try p.new_node(.block, 1);
    p.set(b, .list, try p.flush(0));
    p.ast.body = b;
    p.ast.protos.items[p.ast.main].body = b;
}

/// Starts the parse of a source that grows (engine.zig `run_streamed`): `stream_next`
/// parses the main chunk's next statements. false: `p.err()` holds the message.
pub fn stream_begin(p: *Parser, source: Lexer.Source, options: Options) Allocator.Error!bool {
    _ = p.arena_state.reset(.retain_capacity);
    p.arena = p.arena_state.allocator();
    try p.begin("", options);
    p.options.top_empty = true;
    p.lx.source = source;
    p.batch_start = 0;
    p.after_return = false;
    p.chunk_open() catch |e| switch (e) {
        error.ParseFailed => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    return true;
}

pub const Streamed = enum {
    /// More statements can run: `stream_statements` has them.
    statements,
    /// The chunk ended: `p.ast` is the whole parse.
    done,
    /// A syntax error: `p.err()` holds the message.
    failed,
};

/// Parses up to the next statements that can run. A main-block goto without its label
/// keeps its statement and the next ones waiting. A `return` can run once the token after
/// it is read; a token other than the end after it is a syntax error of the next step.
pub fn stream_next(p: *Parser) Allocator.Error!Streamed {
    const step = p.stream_step() catch |e| switch (e) {
        error.ParseFailed => {
            assert(p.lx.err.kind != .none);
            return .failed;
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (step == .done) {
        assert(p.func_count == 0);
        assert(p.block_count == 0);
    }
    return step;
}

fn stream_step(p: *Parser) Fail!Streamed {
    assert(p.func_count == 1);
    p.batch_start = p.t.start;
    // Each statement consumes at least one token: bounded by the source.
    while (true) {
        if (p.after_return or p.block_follow(true)) break;
        const is_return = p.t.kind == .kw_return;
        try p.top_statement();
        p.after_return = is_return;
        if (p.gotos.items.len > 0) continue;
        if (is_return and p.block_follow(true)) break;
        return .statements;
    }
    try p.chunk_close();
    return .done;
}

/// The main chunk's statements parsed so far: valid until the next `stream_next`.
pub fn stream_statements(p: *const Parser) []const NodeId {
    if (p.ast.body != 0) return p.ast.span_ids(p.ast.get(p.ast.body, .list));
    return p.stack.items;
}

/// The slots of the main function's locals declared so far.
pub fn stream_slots(p: *const Parser) u32 {
    if (p.ast.body != 0) return @intCast(p.ast.protos.items[p.ast.main].nslots);
    assert(p.func_count == 1);
    return @intCast(p.funcs[0].nslots);
}

// ---- storage

fn new_node(p: *Parser, kind: NodeKind, line: i32) Allocator.Error!NodeId {
    return p.ast.add_node(p.arena, kind, line);
}

inline fn set(
    p: *Parser,
    id: NodeId,
    comptime field: ast_mod.Field,
    value: @FieldType(ast_mod.Full, @tagName(field)),
) void {
    p.ast.set(id, field, value);
}

inline fn get(
    p: *const Parser,
    id: NodeId,
    comptime field: ast_mod.Field,
) @FieldType(ast_mod.Full, @tagName(field)) {
    return p.ast.get(id, field);
}

inline fn push(p: *Parser, id: u32) Allocator.Error!void {
    try p.stack.append(p.arena, id);
}

/// The ids pushed since mark become a span of Ast.ids.
fn flush(p: *Parser, mark: usize) Allocator.Error!Span {
    assert(mark <= p.stack.items.len);
    const s: Span = .{
        .start = @intCast(p.ast.ids.items.len),
        .len = @intCast(p.stack.items.len - mark),
    };
    try p.ast.ids.appendSlice(p.arena, p.stack.items[mark..]);
    p.stack.shrinkRetainingCapacity(mark);
    return s;
}

fn one(p: *Parser, id: u32) Allocator.Error!Span {
    try p.ast.ids.append(p.arena, id);
    return .{ .start = @intCast(p.ast.ids.items.len - 1), .len = 1 };
}

inline fn fs_top(p: *Parser) *FuncState {
    assert(p.func_count > 0);
    return &p.funcs[p.func_count - 1];
}

inline fn bl_top(p: *Parser) *BlockState {
    assert(p.block_count > 0);
    return &p.blocks[p.block_count - 1];
}

// ---- tokens and errors

/// llex.c luaX_next.
fn next(p: *Parser) Fail!void {
    p.lastline = p.lx.line;
    p.last_end = p.t.end;
    if (p.has_ahead) {
        p.t = p.ahead;
        p.has_ahead = false;
    } else {
        p.t = try p.lx.scan();
    }
}

fn lookahead(p: *Parser) Fail!Tk {
    assert(!p.has_ahead);
    p.ahead = try p.lx.scan();
    p.has_ahead = true;
    return p.ahead.kind;
}

/// llex.c luaX_syntaxerror: near the current token (none for a zero byte, as lexerror's
/// `if (token)`).
fn syntax_error(p: *Parser, msg: []const u8) Fail {
    const near = if (p.t.kind == ch(0)) "" else try p.lx.token_near(p.t);
    p.lx.err_at = p.t;
    return p.lx.fail(.syntax, msg, near);
}

/// lcode.c luaK_semerror: no "near".
fn sem_error(p: *Parser, msg: []const u8) Fail {
    return p.lx.fail(.syntax, msg, "");
}

fn print(p: *Parser, comptime format: []const u8, args: anytype) Allocator.Error![]const u8 {
    return p.arena.print(format, args);
}

fn error_expected(p: *Parser, k: Tk) Fail {
    return p.syntax_error(try p.print("{s} expected", .{try p.lx.token_str(k)}));
}

fn error_limit(p: *Parser, fs: *const FuncState, limit: u32, what: []const u8) Fail {
    const line = p.ast.protos.items[fs.proto].line;
    const where = if (line == 0)
        "main function"
    else
        try p.print("function at line {d}", .{line});
    return p.syntax_error(
        try p.print("too many {s} (limit is {d}) in {s}", .{ what, limit, where }),
    );
}

inline fn enter_level(p: *Parser) Fail!void {
    p.ccalls += 1;
    if (p.ccalls == LUAI_MAXCCALLS) return p.lx.fail(.runtime, "C stack overflow", "");
    assert(p.ccalls < LUAI_MAXCCALLS);
}

inline fn leave_level(p: *Parser) void {
    assert(p.ccalls > 0);
    p.ccalls -= 1;
}

inline fn test_next(p: *Parser, k: Tk) Fail!bool {
    if (p.t.kind == k) {
        try p.next();
        return true;
    }
    return false;
}

fn check(p: *Parser, k: Tk) Fail!void {
    if (p.t.kind != k) return p.error_expected(k);
}

fn check_next(p: *Parser, k: Tk) Fail!void {
    try p.check(k);
    try p.next();
}

fn check_match(p: *Parser, what: Tk, who: Tk, where: i32) Fail!void {
    if (try p.test_next(what)) return;
    if (where == p.lx.line) return p.error_expected(what);
    return p.syntax_error(try p.print(
        "{s} expected (to close {s} at line {d})",
        .{ try p.lx.token_str(what), try p.lx.token_str(who), where },
    ));
}

/// The name token (its NameId in value).
fn check_name(p: *Parser) Fail!Token {
    try p.check(.name);
    const t = p.t;
    try p.next();
    return t;
}

fn block_follow(p: *const Parser, with_until: bool) bool {
    return switch (p.t.kind) {
        .kw_else, .kw_elseif, .kw_end, .eos => true,
        .kw_until => with_until,
        else => false,
    };
}

// ---- functions, blocks and variables

fn add_proto(p: *Parser, line: i32) Allocator.Error!ProtoId {
    const parent: ProtoId = if (p.func_count > 0) p.fs_top().proto else 0;
    const id: ProtoId = @intCast(p.ast.protos.items.len);
    try p.ast.protos.append(p.arena, .{ .line = line, .parent = parent });
    return id;
}

fn open_func(p: *Parser, proto: ProtoId) Fail!void {
    if (p.func_count == FUNCS_MAX) return p.lx.fail(.runtime, "C stack overflow", "");
    const fs = &p.funcs[p.func_count];
    p.func_count += 1;
    fs.proto = proto;
    fs.first_block = p.block_count;
    fs.first_local = @intCast(p.actvar.items.len);
    fs.nactvar = 0;
    fs.first_label = @intCast(p.labels.items.len);
    fs.nslots = 0;
    fs.upvals.clearRetainingCapacity();
    fs.vararg = false;
    try p.enter_block(false);
}

fn close_func(p: *Parser) Fail!void {
    const fs = p.fs_top();
    try p.leave_block();
    assert(p.block_count == fs.first_block);
    const pr = &p.ast.protos.items[fs.proto];
    pr.nslots = fs.nslots;
    pr.vararg = fs.vararg;
    pr.upvals = .{
        .start = @intCast(p.ast.upvals.items.len),
        .len = @intCast(fs.upvals.items.len),
    };
    try p.ast.upvals.appendSlice(p.arena, fs.upvals.items);
    p.func_count -= 1;
}

fn enter_block(p: *Parser, is_loop: bool) Fail!void {
    if (p.block_count == BLOCKS_MAX) return p.lx.fail(.runtime, "C stack overflow", "");
    p.blocks[p.block_count] = .{
        .nactvar = p.fs_top().nactvar,
        .first_label = @intCast(p.labels.items.len),
        .first_goto = @intCast(p.gotos.items.len),
        .is_loop = is_loop,
    };
    p.block_count += 1;
}

fn leave_block(p: *Parser) Fail!void {
    const fs = p.fs_top();
    const bl = p.bl_top().*;
    p.actvar.shrinkRetainingCapacity(fs.first_local + bl.nactvar);
    fs.nactvar = bl.nactvar;
    if (bl.is_loop) try p.create_label(p.name_break, 0, false);
    p.labels.shrinkRetainingCapacity(bl.first_label);
    p.block_count -= 1;
    const has_previous = p.block_count > fs.first_block;
    if (has_previous) {
        for (p.gotos.items[bl.first_goto..]) |*gt| gt.nactvar = bl.nactvar;
    } else if (bl.first_goto < p.gotos.items.len) {
        const gt = p.gotos.items[bl.first_goto];
        if (gt.name == p.name_break) {
            return p.sem_error(try p.print("break outside loop at line {d}", .{gt.line}));
        }
        return p.sem_error(try p.print(
            "no visible label '{s}' for <goto> at line {d}",
            .{ p.ast.name_text(gt.name), gt.line },
        ));
    }
}

fn find_label(p: *Parser, name: NameId) ?LabelDesc {
    for (p.labels.items[p.fs_top().first_label..]) |lb| {
        if (lb.name == name) return lb;
    }
    return null;
}

fn create_label(p: *Parser, name: NameId, line: i32, last: bool) Fail!void {
    const fs = p.fs_top();
    const bl = p.bl_top();
    const lb: LabelDesc = .{
        .name = name,
        .line = line,
        .nactvar = if (last) bl.nactvar else fs.nactvar,
    };
    try p.labels.append(p.arena, lb);
    var i: usize = bl.first_goto;
    while (i < p.gotos.items.len) {
        const gt = p.gotos.items[i];
        if (gt.name != name) {
            i += 1;
            continue;
        }
        if (gt.nactvar < lb.nactvar) {
            const v = p.actvar.items[fs.first_local + gt.nactvar];
            const vname = if (v != 0)
                p.ast.name_text(p.ast.vars.items[v].name)
            else
                "(for state)";
            return p.sem_error(try p.print(
                "<goto {s}> at line {d} jumps into the scope of local '{s}'",
                .{ p.ast.name_text(gt.name), gt.line, vname },
            ));
        }
        _ = p.gotos.orderedRemove(i);
    }
}

fn new_goto(p: *Parser, name: NameId, line: i32) Allocator.Error!void {
    try p.gotos.append(p.arena, .{ .name = name, .line = line, .nactvar = p.fs_top().nactvar });
}

fn new_localvar(p: *Parser, name: NameId, line: i32) Fail!VarId {
    const fs = p.fs_top();
    if (p.actvar.items.len + 1 - fs.first_local > MAXVARS) {
        return p.error_limit(fs, MAXVARS, "local variables");
    }
    const v: VarId = @intCast(p.ast.vars.items.len);
    try p.ast.vars.append(p.arena, .{
        .name = name,
        .slot = fs.nslots,
        .proto = fs.proto,
        .line = line,
    });
    fs.nslots += 1;
    try p.actvar.append(p.arena, v);
    return v;
}

/// A for loop's hidden state variable: counts toward the limit, holds no name.
fn new_hidden(p: *Parser) Fail!void {
    const fs = p.fs_top();
    if (p.actvar.items.len + 1 - fs.first_local > MAXVARS) {
        return p.error_limit(fs, MAXVARS, "local variables");
    }
    try p.actvar.append(p.arena, 0);
}

fn adjust_localvars(p: *Parser, n: u32) void {
    const fs = p.fs_top();
    assert(fs.first_local + fs.nactvar + n <= p.actvar.items.len);
    fs.nactvar += n;
}

/// lparser.c singlevaraux over the open functions 0 .. level-1 (level 0: a global). The
/// recursion is bounded by FUNCS_MAX.
fn resolve(p: *Parser, level: u32, name: NameId, base: bool) Fail!Resolved {
    assert(level <= p.func_count);
    if (level == 0) return .{ .kind = .global };
    const fs = &p.funcs[level - 1];
    var i = fs.nactvar;
    while (i > 0) {
        i -= 1;
        const v = p.actvar.items[fs.first_local + i];
        if (v == 0) continue;
        const variable = &p.ast.vars.items[v];
        if (variable.name != name) continue;
        if (variable.attrib == .compile_const) return .{ .kind = .constant, .variable = v };
        if (!base) variable.flags.captured = true;
        return .{ .kind = .local, .variable = v };
    }
    for (fs.upvals.items, 0..) |u, idx| {
        if (u.name == name) {
            return .{ .kind = .upval, .variable = u.variable, .index = @intCast(idx) };
        }
    }
    const r = try p.resolve(level - 1, name, false);
    if (r.kind != .local and r.kind != .upval) return r;
    if (fs.upvals.items.len + 1 > MAXUPVAL) return p.error_limit(fs, MAXUPVAL, "upvalues");
    var d: UpvalDesc = .{ .from_local = false, .name = name, .variable = r.variable };
    if (r.kind == .local) {
        d.from_local = true;
        d.index = p.ast.vars.items[r.variable].slot;
        d.attrib = p.ast.vars.items[r.variable].attrib;
    } else {
        d.index = r.index;
        d.attrib = p.funcs[level - 2].upvals.items[@intCast(r.index)].attrib;
    }
    try fs.upvals.append(p.arena, d);
    return .{
        .kind = .upval,
        .variable = r.variable,
        .index = @intCast(fs.upvals.items.len - 1),
    };
}

fn name_node(p: *Parser, r: Resolved, name: NameId, line: i32) Allocator.Error!Exp {
    switch (r.kind) {
        .local => {
            const n = try p.new_node(.local, line);
            p.set(n, .v, r.variable);
            p.set(n, .name, name);
            return .{ .node = n, .k = .variable };
        },
        .upval => {
            const n = try p.new_node(.upvalue, line);
            p.set(n, .v, @intCast(r.index));
            p.set(n, .name, name);
            return .{ .node = n, .k = .variable };
        },
        .constant => {
            const n = try p.copy_const(p.ast.vars.items[r.variable].value, line);
            return .{ .node = n, .k = .variable, .cvar = r.variable };
        },
        .global => unreachable,
    }
}

/// lparser.c singlevar.
fn single_var(p: *Parser) Fail!Exp {
    const tok = try p.check_name();
    const name: NameId = @intCast(tok.value);
    const r = try p.resolve(p.func_count, name, true);
    if (r.kind != .global) return p.name_node(r, name, tok.line);
    const env = try p.resolve(p.func_count, p.name_env, true);
    var envn: NodeId = 0;
    if (env.kind == .constant or env.variable != 0) {
        envn = (try p.name_node(env, p.name_env, tok.line)).node;
    }
    const n = try p.new_node(.global, tok.line);
    p.set(n, .name, name);
    p.set(n, .a, envn);
    return .{ .node = n, .k = .variable };
}

// ---- expressions

fn str_node(p: *Parser, t: Token) Allocator.Error!NodeId {
    assert(t.kind == .string);
    const n = try p.new_node(.string, t.line);
    p.set(n, .v, t.value);
    return n;
}

/// A field name as a constant string key.
fn key_node(p: *Parser) Fail!NodeId {
    const t = try p.check_name();
    const n = try p.new_node(.string, t.line);
    p.set(n, .v, try p.ast.add_str(p.arena, t.start, t.end));
    return n;
}

fn index_node(p: *Parser, tab: Exp, key: NodeId, line: i32) Allocator.Error!Exp {
    const n = try p.new_node(.index, line);
    p.set(n, .a, tab.node);
    p.set(n, .b, key);
    return .{ .node = n, .k = .variable };
}

fn field_sel(p: *Parser, e: Exp) Fail!Exp {
    const line = p.t.line;
    try p.next();
    const key = try p.key_node();
    return p.index_node(e, key, line);
}

fn y_index(p: *Parser) Fail!NodeId {
    try p.next();
    const e = try p.expr();
    try p.check_next(ch(']'));
    return e.node;
}

/// lparser.c funcargs: f is a call or method_call node.
fn func_args(p: *Parser, f: NodeId, line: i32) Fail!void {
    const mark = p.stack.items.len;
    switch (p.t.kind) {
        ch('(') => {
            try p.next();
            if (p.t.kind != ch(')')) _ = try p.explist();
            try p.check_match(ch(')'), ch('('), line);
        },
        ch('{') => try p.push((try p.constructor()).node),
        .string => {
            try p.push(try p.str_node(p.t));
            try p.next();
        },
        else => return p.syntax_error("function arguments expected"),
    }
    p.set(f, .list, try p.flush(mark));
    p.set(f, .line, line);
}

fn primary_exp(p: *Parser) Fail!Exp {
    switch (p.t.kind) {
        ch('(') => {
            const line = p.lx.line;
            try p.next();
            const e = try p.expr();
            try p.check_match(ch(')'), ch('('), line);
            if (e.k == .call or e.k == .vararg) {
                return p.parenthesized(e);
            }
            if (p.options.preserve_expressions) return p.parenthesized(e);
            return .{ .node = e.node };
        },
        .name => return p.single_var(),
        .string => {
            if (try p.lookahead() != ch(':')) return p.syntax_error("unexpected symbol");
            const n = try p.str_node(p.t);
            try p.next();
            return .{ .node = n };
        },
        else => return p.syntax_error("unexpected symbol"),
    }
}

fn parenthesized(p: *Parser, e: Exp) Allocator.Error!Exp {
    const n = try p.new_node(.paren, p.get(e.node, .line));
    p.set(n, .a, e.node);
    return .{ .node = n };
}

fn suffixed_exp(p: *Parser) Fail!Exp {
    // The call's line is where the expression starts.
    const line = if (p.t.kind == .string) p.t.line else p.lx.line;
    return p.exp_suffix(try p.primary_exp(), line);
}

/// Whether the `(` of the current token starts a statement of its own. The manual (section 3.3.1)
/// joins it to the line above; here a `(` that starts its line and whose `)` takes `.`, `:` or
/// `(` starts a new statement, so `({1, 2}):map(f)` needs no `;` before it.
fn starts_statement(p: *Parser) bool {
    const between = p.lx.src[p.last_end..p.t.start];
    if (std.mem.findScalar(u8, between, '\n') == null) return false;
    return p.lx.paren_takes_suffix(p.t.start);
}

fn exp_suffix(p: *Parser, base: Exp, line: i32) Fail!Exp {
    var e = base;
    // Each turn consumes a token: bounded by the source.
    while (true) {
        switch (p.t.kind) {
            ch('.') => e = try p.field_sel(e),
            ch('[') => {
                const kline = p.t.line;
                const key = try p.y_index();
                e = try p.index_node(e, key, kline);
            },
            ch(':') => {
                try p.next();
                const tok = try p.check_name();
                const n = try p.new_node(.method_call, line);
                p.set(n, .a, e.node);
                p.set(n, .name, @intCast(tok.value));
                try p.func_args(n, line);
                e = .{ .node = n, .k = .call };
            },
            ch('('), .string, ch('{') => {
                if (p.t.kind == ch('(') and p.starts_statement()) return e;
                const n = try p.new_node(.call, line);
                p.set(n, .a, e.node);
                try p.func_args(n, line);
                e = .{ .node = n, .k = .call };
            },
            else => return e,
        }
    }
}

fn simple_exp(p: *Parser) Fail!Exp {
    const t = p.t;
    var n: NodeId = 0;
    switch (t.kind) {
        .float => {
            n = try p.new_node(.float, t.line);
            p.set(n, .v, t.value);
        },
        .int => {
            n = try p.new_node(.int, t.line);
            p.set(n, .v, t.value);
            if (p.options.preserve_expressions) {
                const token = p.ast.source[t.start..t.end];
                const hex = token.len >= 2 and token[0] == '0' and
                    (token[1] == 'x' or token[1] == 'X');
                p.set(n, .flags, .{ .non_decimal = hex or t.value > std.math.maxInt(i64) });
            }
        },
        .string => {
            const e: Exp = .{ .node = try p.str_node(t) };
            try p.next();
            // Only a method call can start a suffix on an unparenthesized string.
            if (p.t.kind == ch(':')) return p.exp_suffix(e, t.line);
            return e;
        },
        .kw_nil => n = try p.new_node(.nil, t.line),
        .kw_true => n = try p.new_node(.true, t.line),
        .kw_false => n = try p.new_node(.false, t.line),
        .dots => {
            if (!p.fs_top().vararg) {
                return p.syntax_error("cannot use '...' outside a vararg function");
            }
            try p.next();
            return .{ .node = try p.new_node(.vararg, t.line), .k = .vararg };
        },
        ch('{') => return p.constructor(),
        .kw_function => {
            try p.next();
            return p.body(false, p.lx.line, t.line);
        },
        else => return p.suffixed_exp(),
    }
    try p.next();
    return .{ .node = n };
}

fn unary_op(k: Tk) ?Op {
    return switch (k) {
        .kw_not => .not,
        ch('-') => .neg,
        ch('~') => .bnot,
        ch('#') => .len,
        else => null,
    };
}

fn binary_op(k: Tk) ?Op {
    return switch (k) {
        ch('+') => .add,
        ch('-') => .sub,
        ch('*') => .mul,
        ch('%') => .mod,
        ch('^') => .pow,
        ch('/') => .div,
        .idiv => .idiv,
        ch('&') => .band,
        ch('|') => .bor,
        ch('~') => .bxor,
        .shl => .shl,
        .shr => .shr,
        .concat => .concat,
        .ne => .ne,
        .eq => .eq,
        ch('<') => .lt,
        .le => .le,
        ch('>') => .gt,
        .ge => .ge,
        .kw_and => .@"and",
        .kw_or => .@"or",
        else => null,
    };
}

const SubExp = struct { e: Exp, op: ?Op };

/// lparser.c subexpr: precedence climbing; returns the first operator it did not take.
fn subexpr(p: *Parser, limit: u8) Fail!SubExp {
    try p.enter_level();
    var e: Exp = undefined;
    if (unary_op(p.t.kind)) |uop| {
        const line = p.lx.line;
        try p.next();
        const sub = try p.subexpr(UNARY_PRIORITY);
        e = try p.prefix(uop, sub.e, line);
    } else {
        e = try p.simple_exp();
    }
    var op = binary_op(p.t.kind);
    while (op) |o| {
        if (PRIORITY_LEFT[@backingInt(o)] <= limit) break;
        const line = p.lx.line;
        try p.next();
        const sub = try p.subexpr(PRIORITY_RIGHT[@backingInt(o)]);
        e = try p.posfix(o, e, sub.e, line);
        op = sub.op;
    }
    p.leave_level();
    return .{ .e = e, .op = op };
}

fn expr(p: *Parser) Fail!Exp {
    return (try p.subexpr(0)).e;
}

const ExpList = struct { last: Exp, n: u32 };

/// Pushes every expression's node; returns the last one and the count.
fn explist(p: *Parser) Fail!ExpList {
    var last = try p.expr();
    var n: u32 = 1;
    while (try p.test_next(ch(','))) {
        try p.push(last.node);
        last = try p.expr();
        n += 1;
    }
    try p.push(last.node);
    return .{ .last = last, .n = n };
}

/// lparser.c constructor: values and keys (0 for a positional field) as two spans.
fn constructor(p: *Parser) Fail!Exp {
    const line = p.lx.line;
    const n = try p.new_node(.table, p.t.line);
    try p.check_next(ch('{'));
    const mark = p.stack.items.len;
    while (p.t.kind != ch('}')) {
        var key: NodeId = 0;
        const is_rec = switch (p.t.kind) {
            .name => (try p.lookahead()) == ch('='),
            ch('[') => true,
            else => false,
        };
        if (is_rec) {
            key = if (p.t.kind == .name) try p.key_node() else try p.y_index();
            try p.check_next(ch('='));
        }
        const val = (try p.expr()).node;
        try p.push(key);
        try p.push(val);
        if (!try p.test_next(ch(',')) and !try p.test_next(ch(';'))) break;
    }
    try p.check_match(ch('}'), ch('{'), line);
    const pairs = p.stack.items[mark..];
    assert(pairs.len % 2 == 0);
    const count: u32 = @intCast(pairs.len / 2);
    try p.ast.ids.ensureUnusedCapacity(p.arena, pairs.len);
    const values_start: u32 = @intCast(p.ast.ids.items.len);
    for (0..count) |i| p.ast.ids.appendAssumeCapacity(pairs[2 * i + 1]);
    const keys_start: u32 = @intCast(p.ast.ids.items.len);
    for (0..count) |i| p.ast.ids.appendAssumeCapacity(pairs[2 * i]);
    p.set(n, .list, .{ .start = values_start, .len = count });
    p.set(n, .list2, .{ .start = keys_start, .len = count });
    p.stack.shrinkRetainingCapacity(mark);
    return .{ .node = n };
}

/// lparser.c body: '(' parlist ')' block END.
fn body(p: *Parser, is_method: bool, line: i32, node_line: i32) Fail!Exp {
    const proto = try p.add_proto(line);
    try p.open_func(proto);
    const fs = p.fs_top();
    const mark = p.stack.items.len;
    if (is_method) {
        try p.push(try p.new_localvar(p.name_self, p.lx.line));
        p.adjust_localvars(1);
    }
    try p.check_next(ch('('));
    var nparams: u32 = 0;
    if (p.t.kind != ch(')')) {
        // Each turn consumes a token: bounded by the source.
        while (true) {
            switch (p.t.kind) {
                .name => {
                    const t = try p.check_name();
                    try p.push(try p.new_localvar(@intCast(t.value), t.line));
                    nparams += 1;
                },
                .dots => {
                    try p.next();
                    fs.vararg = true;
                },
                else => return p.syntax_error("<name> or '...' expected"),
            }
            if (fs.vararg or !try p.test_next(ch(','))) break;
        }
    }
    p.adjust_localvars(nparams);
    const params = try p.flush(mark);
    try p.check_next(ch(')'));
    const smark = p.stack.items.len;
    try p.statlist();
    const b = try p.new_node(.block, line);
    p.set(b, .list, try p.flush(smark));
    p.ast.protos.items[proto].last_line = p.lx.line;
    try p.check_match(.kw_end, .kw_function, line);
    try p.close_func();
    const pr = &p.ast.protos.items[proto];
    pr.params = params;
    pr.method = is_method;
    pr.body = b;
    const n = try p.new_node(.function, node_line);
    p.set(n, .v, proto);
    return .{ .node = n };
}

// ---- statements

fn statlist(p: *Parser) Fail!void {
    while (!p.block_follow(true)) {
        if (p.t.kind == .kw_return) {
            try p.statement();
            return;
        }
        try p.statement();
    }
}

fn block(p: *Parser) Fail!NodeId {
    const line = p.t.line;
    try p.enter_block(false);
    const mark = p.stack.items.len;
    try p.statlist();
    try p.leave_block();
    const n = try p.new_node(.block, line);
    p.set(n, .list, try p.flush(mark));
    return n;
}

/// Pushes the statement's nodes (none for ';'; a label also pushes the no-op statements after
/// it).
fn statement(p: *Parser) Fail!void {
    const line = p.lx.line;
    const tline = p.t.line;
    try p.enter_level();
    switch (p.t.kind) {
        ch(';') => try p.next(),
        .kw_if => try p.if_stat(line, tline),
        .kw_while => {
            try p.next();
            const cond = (try p.expr()).node;
            try p.enter_block(true);
            try p.check_next(.kw_do);
            const b = try p.block();
            try p.check_match(.kw_end, .kw_while, line);
            try p.leave_block();
            const n = try p.new_node(.while_stmt, tline);
            p.set(n, .a, cond);
            p.set(n, .b, b);
            try p.push(n);
        },
        .kw_do => {
            try p.next();
            const b = try p.block();
            try p.check_match(.kw_end, .kw_do, line);
            const n = try p.new_node(.do_stmt, tline);
            p.set(n, .a, b);
            try p.push(n);
        },
        .kw_for => try p.for_stat(line, tline),
        .kw_repeat => {
            try p.enter_block(true);
            try p.enter_block(false);
            try p.next();
            const mark = p.stack.items.len;
            try p.statlist();
            try p.check_match(.kw_until, .kw_repeat, line);
            const cond = (try p.expr()).node;
            try p.leave_block();
            try p.leave_block();
            const b = try p.new_node(.block, tline);
            p.set(b, .list, try p.flush(mark));
            const n = try p.new_node(.repeat_stmt, tline);
            p.set(n, .a, cond);
            p.set(n, .b, b);
            try p.push(n);
        },
        .kw_function => try p.func_stat(line, tline),
        .kw_local => {
            try p.next();
            if (try p.test_next(.kw_function)) {
                try p.local_func(tline);
            } else {
                try p.local_stat(tline);
            }
        },
        .dbcolon => {
            try p.next();
            const tok = try p.check_name();
            try p.label_stat(@intCast(tok.value), line, tline);
        },
        .kw_return => {
            try p.next();
            const mark = p.stack.items.len;
            if (!p.block_follow(true) and p.t.kind != ch(';')) _ = try p.explist();
            _ = try p.test_next(ch(';'));
            const n = try p.new_node(.return_stmt, tline);
            p.set(n, .list, try p.flush(mark));
            try p.push(n);
        },
        .kw_break => {
            const bline = p.lx.line;
            try p.next();
            try p.new_goto(p.name_break, bline);
            try p.push(try p.new_node(.break_stmt, tline));
        },
        .kw_goto => {
            try p.next();
            const gline = p.lx.line;
            const tok = try p.check_name();
            const name: NameId = @intCast(tok.value);
            if (p.find_label(name) == null) try p.new_goto(name, gline);
            const n = try p.new_node(.goto_stmt, tline);
            p.set(n, .name, name);
            try p.push(n);
        },
        else => try p.expr_stat(tline),
    }
    p.leave_level();
}

fn if_stat(p: *Parser, line: i32, tline: i32) Fail!void {
    const mark = p.stack.items.len;
    try p.test_then_block();
    while (p.t.kind == .kw_elseif) try p.test_then_block();
    var els: NodeId = 0;
    if (try p.test_next(.kw_else)) els = try p.block();
    try p.check_match(.kw_end, .kw_if, line);
    const pairs = p.stack.items[mark..];
    assert(pairs.len % 2 == 0);
    const count: u32 = @intCast(pairs.len / 2);
    const n = try p.new_node(.if_stmt, tline);
    try p.ast.ids.ensureUnusedCapacity(p.arena, pairs.len);
    const conds_start: u32 = @intCast(p.ast.ids.items.len);
    for (0..count) |i| p.ast.ids.appendAssumeCapacity(pairs[2 * i]);
    const blocks_start: u32 = @intCast(p.ast.ids.items.len);
    for (0..count) |i| p.ast.ids.appendAssumeCapacity(pairs[2 * i + 1]);
    p.set(n, .list, .{ .start = conds_start, .len = count });
    p.set(n, .list2, .{ .start = blocks_start, .len = count });
    p.set(n, .d, els);
    p.stack.shrinkRetainingCapacity(mark);
    try p.push(n);
}

/// lparser.c test_then_block, with its 'if x then break' path (no statement level for that
/// break).
fn test_then_block(p: *Parser) Fail!void {
    try p.next();
    const cond = (try p.expr()).node;
    if (p.t.kind == .kw_then or p.t.kind == .kw_do) {
        try p.next();
    } else {
        return p.error_expected(.kw_then);
    }
    const bline = p.t.line;
    const mark = p.stack.items.len;
    if (p.t.kind == .kw_break) {
        const line = p.lx.line;
        try p.next();
        try p.enter_block(false);
        try p.new_goto(p.name_break, line);
        try p.push(try p.new_node(.break_stmt, bline));
        while (try p.test_next(ch(';'))) {}
        if (p.block_follow(false)) {
            try p.leave_block();
            const b = try p.new_node(.block, bline);
            p.set(b, .list, try p.flush(mark));
            try p.push(cond);
            try p.push(b);
            return;
        }
    } else {
        try p.enter_block(false);
    }
    try p.statlist();
    try p.leave_block();
    const b = try p.new_node(.block, bline);
    p.set(b, .list, try p.flush(mark));
    try p.push(cond);
    try p.push(b);
}

fn for_body(p: *Parser, nvars: u32) Fail!NodeId {
    try p.check_next(.kw_do);
    try p.enter_block(false);
    p.adjust_localvars(nvars);
    const b = try p.block();
    try p.leave_block();
    return b;
}

fn for_stat(p: *Parser, line: i32, tline: i32) Fail!void {
    try p.enter_block(true);
    try p.next();
    const tok = try p.check_name();
    switch (p.t.kind) {
        ch('=') => {
            const attrib: Attrib = if (p.options.loop_const) .loop else .regular;
            // lparser.c fornum: 3 internal slots.
            for (0..3) |_| try p.new_hidden();
            const v = try p.new_localvar(@intCast(tok.value), tok.line);
            p.ast.vars.items[v].attrib = attrib;
            try p.next();
            const a = (try p.expr()).node;
            try p.check_next(ch(','));
            const b = (try p.expr()).node;
            var c: NodeId = 0;
            if (try p.test_next(ch(','))) c = (try p.expr()).node;
            p.adjust_localvars(3);
            const d = try p.for_body(1);
            const n = try p.new_node(.num_for, tline);
            p.set(n, .vars, try p.one(v));
            p.set(n, .a, a);
            p.set(n, .b, b);
            p.set(n, .c, c);
            p.set(n, .d, d);
            try p.push(n);
        },
        ch(','), .kw_in => {
            // The iterator has its own control slot; its results are ordinary locals.
            // lparser.c forlist: 4 internal slots.
            for (0..4) |_| try p.new_hidden();
            const mark = p.stack.items.len;
            const v = try p.new_localvar(@intCast(tok.value), tok.line);
            try p.push(v);
            while (try p.test_next(ch(','))) {
                const nt = try p.check_name();
                const w = try p.new_localvar(@intCast(nt.value), nt.line);
                try p.push(w);
            }
            const nvars: u32 = @intCast(p.stack.items.len - mark);
            try p.check_next(.kw_in);
            const emark = p.stack.items.len;
            _ = try p.explist();
            const exprs = try p.flush(emark);
            const vars = try p.flush(mark);
            p.adjust_localvars(4);
            const d = try p.for_body(nvars);
            const n = try p.new_node(.gen_for, tline);
            p.set(n, .vars, vars);
            p.set(n, .list, exprs);
            p.set(n, .d, d);
            try p.push(n);
        },
        else => return p.syntax_error("'=' or 'in' expected"),
    }
    try p.check_match(.kw_end, .kw_for, line);
    try p.leave_block();
}

/// lparser.c check_readonly; numeric loop variables are read-only under Options.loop_const.
fn check_readonly(p: *Parser, e: Exp) Fail!void {
    var name: NameId = 0;
    var attrib: Attrib = .regular;
    if (e.cvar != 0) {
        name = p.ast.vars.items[e.cvar].name;
        attrib = p.ast.vars.items[e.cvar].attrib;
    } else {
        switch (p.get(e.node, .kind)) {
            .local => {
                const v = p.ast.vars.items[@intCast(p.get(e.node, .v))];
                if (v.attrib != .regular) {
                    name = v.name;
                    attrib = v.attrib;
                }
            },
            .upvalue => {
                const u = p.fs_top().upvals.items[@intCast(p.get(e.node, .v))];
                if (u.attrib != .regular) {
                    name = u.name;
                    attrib = u.attrib;
                }
            },
            else => {},
        }
    }
    if (name == 0) return;
    const msg = try p.print(
        "attempt to assign to const variable '{s}'",
        .{p.ast.name_text(name)},
    );
    const failure = p.sem_error(msg);
    p.lx.err.loop_const = attrib == .loop;
    return failure;
}

/// An assignment target: a script variable read becomes assigned.
fn mark_assigned(p: *Parser, e: Exp) void {
    const v: VarId = switch (p.get(e.node, .kind)) {
        .local => @intCast(p.get(e.node, .v)),
        .upvalue => p.fs_top().upvals.items[@intCast(p.get(e.node, .v))].variable,
        else => 0,
    };
    if (v != 0) p.ast.vars.items[v].flags.assigned = true;
}

fn func_stat(p: *Parser, line: i32, tline: i32) Fail!void {
    try p.next();
    var e = try p.single_var();
    var is_method = false;
    while (p.t.kind == ch('.')) e = try p.field_sel(e);
    if (p.t.kind == ch(':')) {
        is_method = true;
        e = try p.field_sel(e);
    }
    p.mark_assigned(e);
    const f = try p.body(is_method, line, tline);
    try p.check_readonly(e);
    const n = try p.new_node(.assign, tline);
    p.set(n, .list2, try p.one(e.node));
    p.set(n, .list, try p.one(f.node));
    try p.push(n);
}

fn local_func(p: *Parser, tline: i32) Fail!void {
    const tok = try p.check_name();
    const v = try p.new_localvar(@intCast(tok.value), tok.line);
    p.adjust_localvars(1);
    const f = try p.body(false, p.lx.line, tline);
    const n = try p.new_node(.local_function, tline);
    p.set(n, .vars, try p.one(v));
    p.set(n, .v, p.get(f.node, .v));
    try p.push(n);
}

fn get_attrib(p: *Parser) Fail!Attrib {
    if (!try p.test_next(ch('<'))) return .regular;
    const tok = try p.check_name();
    try p.check_next(ch('>'));
    const text = p.ast.name_text(@intCast(tok.value));
    const attributes = std.StaticStringMap(Attrib).initComptime(.{
        .{ "const", .constant },
        .{ "close", .close },
    });
    return attributes.get(text) orelse
        p.sem_error(try p.print("unknown attribute '{s}'", .{text}));
}

/// lexp2const without jumps: a literal (folded by the rules of lcode.c, not by the `..`
/// extension).
fn is_lua_const(p: *const Parser, n: NodeId) bool {
    return switch (p.get(n, .kind)) {
        .nil, .true, .false, .int, .float => true,
        .string => !p.get(n, .flags).folded,
        else => false,
    };
}

fn local_stat(p: *Parser, tline: i32) Fail!void {
    const fs = p.fs_top();
    var toclose: ?u32 = null;
    var nvars: u32 = 0;
    const vmark = p.stack.items.len;
    var last_var: VarId = 0;
    // Each turn consumes a token: bounded by the source.
    while (true) {
        const tok = try p.check_name();
        const v = try p.new_localvar(@intCast(tok.value), tok.line);
        last_var = v;
        const kind = try p.get_attrib();
        p.ast.vars.items[v].attrib = kind;
        if (kind == .close) {
            if (toclose != null) {
                return p.sem_error("multiple to-be-closed variables in local list");
            }
            toclose = fs.nactvar + nvars;
        }
        nvars += 1;
        try p.push(v);
        if (!try p.test_next(ch(','))) break;
    }
    const emark = p.stack.items.len;
    var nexps: u32 = 0;
    var last: Exp = .{ .node = 0 };
    if (try p.test_next(ch('='))) {
        const list = try p.explist();
        last = list.last;
        nexps = list.n;
    }
    if (!p.options.preserve_expressions and nvars == nexps and
        p.ast.vars.items[last_var].attrib == .constant and
        p.is_lua_const(last.node))
    {
        p.ast.vars.items[last_var].attrib = .compile_const;
    }
    p.adjust_localvars(nvars);
    const values = try p.flush(emark);
    const vars = try p.flush(vmark);
    // A literal initial value per variable (the last value of a shorter list spreads).
    const count = @min(vars.len, values.len);
    for (0..count) |i| {
        if (i == values.len - 1 and values.len < vars.len) break;
        const v = p.ast.ids.items[vars.start + i];
        const val = p.ast.ids.items[values.start + i];
        switch (p.get(val, .kind)) {
            .nil, .true, .false, .int, .float, .string => p.ast.vars.items[v].value = val,
            else => {},
        }
    }
    const n = try p.new_node(.local_decl, tline);
    p.set(n, .vars, vars);
    p.set(n, .list, values);
    try p.push(n);
}

fn label_stat(p: *Parser, name: NameId, line: i32, tline: i32) Fail!void {
    try p.check_next(.dbcolon);
    const n = try p.new_node(.label, tline);
    p.set(n, .name, name);
    try p.push(n);
    while (p.t.kind == ch(';') or p.t.kind == .dbcolon) try p.statement();
    if (p.find_label(name)) |lb| {
        return p.sem_error(try p.print(
            "label '{s}' already defined on line {d}",
            .{ p.ast.name_text(name), lb.line },
        ));
    }
    try p.create_label(name, line, p.block_follow(false));
}

fn compound_op(k: Tk) ?Op {
    return switch (k) {
        .add_assign => .add,
        .sub_assign => .sub,
        .mul_assign => .mul,
        .div_assign => .div,
        .mod_assign => .mod,
        .concat_assign => .concat,
        else => null,
    };
}

fn is_literal(kind: NodeKind) bool {
    return switch (kind) {
        .nil, .true, .false, .int, .float, .string => true,
        else => false,
    };
}

fn clone_var_node(p: *Parser, id: NodeId, line: i32) Allocator.Error!NodeId {
    const kind = p.get(id, .kind);
    const n = try p.new_node(kind, line);
    switch (kind) {
        .local, .upvalue => {
            p.set(n, .v, p.get(id, .v));
            p.set(n, .name, p.get(id, .name));
        },
        .global => {
            assert(p.get(id, .a) == 0);
            p.set(n, .name, p.get(id, .name));
            p.set(n, .a, 0);
        },
        else => unreachable,
    }
    return n;
}

fn temp_local_node(p: *Parser, v: VarId, line: i32) Allocator.Error!NodeId {
    const n = try p.new_node(.local, line);
    p.set(n, .v, v);
    p.set(n, .name, 0);
    return n;
}

fn temp_decl(
    p: *Parser,
    line: i32,
    vars: []const VarId,
    exprs: []const NodeId,
) Allocator.Error!NodeId {
    const vmark = p.stack.items.len;
    for (vars) |v| try p.push(v);
    const vspan = try p.flush(vmark);
    const emark = p.stack.items.len;
    for (exprs) |e| try p.push(e);
    const espan = try p.flush(emark);
    const n = try p.new_node(.local_decl, line);
    p.set(n, .vars, vspan);
    p.set(n, .list, espan);
    return n;
}

fn single_assign(p: *Parser, line: i32, target: NodeId, value: NodeId) Allocator.Error!NodeId {
    const tspan = try p.one(target);
    const vspan = try p.one(value);
    const n = try p.new_node(.assign, line);
    p.set(n, .list2, tspan);
    p.set(n, .list, vspan);
    return n;
}

/// Desugars `lh op= rhs` into `lh = lh op (rhs)` while evaluating any target table, key, or
/// custom `_ENV` expression once before `rhs`.
fn compound_assign(p: *Parser, lh: Exp, op: Op, tline: i32) Fail!void {
    if (lh.k != .variable) return p.syntax_error("syntax error");
    try p.check_readonly(lh);
    p.mark_assigned(lh);
    const op_line = p.lx.line;
    try p.next();
    const rhs = try p.expr();
    const kind = p.get(lh.node, .kind);
    const lline = p.get(lh.node, .line);
    if (kind == .local or kind == .upvalue or (kind == .global and p.get(lh.node, .a) == 0)) {
        const read_node = try p.clone_var_node(lh.node, lline);
        const val = try p.posfix(op, .{ .node = read_node }, rhs, op_line);
        try p.push(try p.single_assign(tline, lh.node, val.node));
        return;
    }
    try p.enter_block(false);
    const bmark = p.stack.items.len;
    if (kind == .global) {
        const env_expr = p.get(lh.node, .a);
        const env_var = try p.new_localvar(0, lline);
        p.adjust_localvars(1);
        const decl = try p.temp_decl(tline, &.{env_var}, &.{env_expr});
        const read_g = try p.new_node(.global, lline);
        p.set(read_g, .name, p.get(lh.node, .name));
        p.set(read_g, .a, try p.temp_local_node(env_var, lline));
        const write_g = try p.new_node(.global, lline);
        p.set(write_g, .name, p.get(lh.node, .name));
        p.set(write_g, .a, try p.temp_local_node(env_var, lline));
        const val = try p.posfix(op, .{ .node = read_g }, rhs, op_line);
        try p.push(decl);
        try p.push(try p.single_assign(tline, write_g, val.node));
    } else {
        assert(kind == .index);
        const tab_expr = p.get(lh.node, .a);
        const key_expr = p.get(lh.node, .b);
        const const_key = is_literal(p.get(key_expr, .kind));
        const tab_var = try p.new_localvar(0, lline);
        var key_var: VarId = 0;
        var decl: NodeId = 0;
        if (const_key) {
            p.adjust_localvars(1);
            decl = try p.temp_decl(tline, &.{tab_var}, &.{tab_expr});
        } else {
            key_var = try p.new_localvar(0, lline);
            p.adjust_localvars(2);
            decl = try p.temp_decl(tline, &.{ tab_var, key_var }, &.{ tab_expr, key_expr });
        }
        const kline = p.get(key_expr, .line);
        const read_key = if (const_key)
            try p.copy_const(key_expr, kline)
        else
            try p.temp_local_node(key_var, lline);
        const read_idx = (try p.index_node(
            .{ .node = try p.temp_local_node(tab_var, lline) },
            read_key,
            lline,
        )).node;
        const write_key = if (const_key)
            try p.copy_const(key_expr, kline)
        else
            try p.temp_local_node(key_var, lline);
        const write_idx = (try p.index_node(
            .{ .node = try p.temp_local_node(tab_var, lline) },
            write_key,
            lline,
        )).node;
        const val = try p.posfix(op, .{ .node = read_idx }, rhs, op_line);
        try p.push(decl);
        try p.push(try p.single_assign(tline, write_idx, val.node));
    }
    try p.leave_block();
    const blk = try p.new_node(.block, tline);
    p.set(blk, .list, try p.flush(bmark));
    const do_n = try p.new_node(.do_stmt, tline);
    p.set(do_n, .a, blk);
    try p.push(do_n);
}

fn expr_stat(p: *Parser, tline: i32) Fail!void {
    const e = try p.suffixed_exp();
    if (compound_op(p.t.kind)) |op| return p.compound_assign(e, op, tline);
    if (p.t.kind != ch('=') and p.t.kind != ch(',')) {
        if (e.k != .call) return p.syntax_error("syntax error");
        const n = try p.new_node(.call_stmt, tline);
        p.set(n, .a, e.node);
        try p.push(n);
        return;
    }
    const tmark = p.stack.items.len;
    var extra: u32 = 0;
    var lh = e;
    // Each target costs a C level: bounded by LUAI_MAXCCALLS.
    while (true) {
        if (lh.k != .variable) return p.syntax_error("syntax error");
        try p.check_readonly(lh);
        p.mark_assigned(lh);
        try p.push(lh.node);
        if (!try p.test_next(ch(','))) break;
        lh = try p.suffixed_exp();
        try p.enter_level();
        extra += 1;
    }
    try p.check_next(ch('='));
    const vmark = p.stack.items.len;
    _ = try p.explist();
    const values = try p.flush(vmark);
    const targets = try p.flush(tmark);
    assert(p.ccalls >= extra);
    p.ccalls -= extra;
    const n = try p.new_node(.assign, tline);
    p.set(n, .list, values);
    p.set(n, .list2, targets);
    try p.push(n);
}

// ---- constant folding: lcode.c constfolding, validop, luaO_rawarith; `not` of a
// constant (lcode.c codenot). NaN and zero float results stay unfolded, as lcode.c. One
// extension, flagged folded and never a compile-time constant for <const>: `..` of two
// string constants.

fn copy_const(p: *Parser, value: NodeId, line: i32) Allocator.Error!NodeId {
    assert(value != 0);
    const n = try p.new_node(p.get(value, .kind), line);
    p.set(n, .v, p.get(value, .v));
    p.set(n, .flags, p.get(value, .flags));
    return n;
}

fn numeral(p: *const Parser, n: NodeId) ?Num {
    return switch (p.get(n, .kind)) {
        .int => .{ .is_int = true, .i = @bitCast(p.get(n, .v)) },
        .float => .{ .is_int = false, .f = @bitCast(p.get(n, .v)) },
        else => null,
    };
}

fn num_node(p: *Parser, r: Num, line: i32) Allocator.Error!NodeId {
    const n = try p.new_node(if (r.is_int) .int else .float, line);
    p.set(n, .v, if (r.is_int) @bitCast(r.i) else @bitCast(r.f));
    p.set(n, .flags, .{ .folded = true });
    return n;
}

/// lcode.c luaK_prefix.
fn prefix(p: *Parser, op: Op, e: Exp, line: i32) Allocator.Error!Exp {
    if (!p.options.preserve_expressions) switch (op) {
        .neg, .bnot => {
            if (p.numeral(e.node)) |a| {
                if (arith(op, a, .{ .is_int = true })) |r| {
                    return .{ .node = try p.num_node(r, line) };
                }
            }
        },
        .not => switch (p.get(e.node, .kind)) {
            .nil, .false => return .{ .node = try p.new_node(.true, line) },
            .true, .int, .float, .string => return .{ .node = try p.new_node(.false, line) },
            else => {},
        },
        else => {},
    };
    const n = try p.new_node(.unary, line);
    p.set(n, .op, op);
    p.set(n, .a, e.node);
    return .{ .node = n };
}

/// lcode.c luaK_posfix.
fn posfix(p: *Parser, op: Op, e1: Exp, e2: Exp, line: i32) Allocator.Error!Exp {
    if (!p.options.preserve_expressions) switch (op) {
        .add, .sub, .mul, .div, .idiv, .mod, .pow, .band, .bor, .bxor, .shl, .shr => {
            if (p.numeral(e1.node)) |a| {
                if (p.numeral(e2.node)) |b| {
                    if (arith(op, a, b)) |r| return .{ .node = try p.num_node(r, line) };
                }
            }
        },
        .concat => {
            if (p.get(e1.node, .kind) == .string and p.get(e2.node, .kind) == .string) {
                const offset: u32 = @intCast(p.ast.bytes.items.len);
                const x: ast_mod.StrId = @intCast(p.get(e1.node, .v));
                const y: ast_mod.StrId = @intCast(p.get(e2.node, .v));
                // Decoded texts live in the bytes being appended to: copy by offsets.
                try p.append_str(x);
                try p.append_str(y);
                const id: ast_mod.StrId = @intCast(p.ast.strs.items.len);
                try p.ast.strs.append(p.arena, .{
                    .offset = offset,
                    .len = @intCast(p.ast.bytes.items.len - offset),
                    .decoded = true,
                });
                const n = try p.new_node(.string, line);
                p.set(n, .v, id);
                p.set(n, .flags, .{ .folded = true });
                return .{ .node = n };
            }
        },
        else => {},
    };
    const n = try p.new_node(.binary, line);
    p.set(n, .op, op);
    p.set(n, .a, e1.node);
    p.set(n, .b, e2.node);
    return .{ .node = n };
}

fn append_str(p: *Parser, id: ast_mod.StrId) Allocator.Error!void {
    const s = p.ast.strs.items[id];
    if (s.decoded) {
        try p.ast.bytes.ensureUnusedCapacity(p.arena, s.len);
        const from = p.ast.bytes.items[s.offset..][0..s.len];
        p.ast.bytes.appendSliceAssumeCapacity(from);
    } else {
        try p.ast.bytes.appendSlice(p.arena, p.ast.source[s.offset..][0..s.len]);
    }
}

const Num = struct {
    is_int: bool,
    i: i64 = 0,
    f: f64 = 0,
};

fn to_float(a: Num) f64 {
    return if (a.is_int) @floatFromInt(a.i) else a.f;
}

/// lvm.c luaV_flttointns with F2Ieq: an exact conversion only.
fn to_int(a: Num) ?i64 {
    if (a.is_int) return a.i;
    const f = a.f;
    if (@floor(f) != f) return null;
    // 2^63: the i64 range, as lvm.c luaV_flttointns.
    if (f >= -9223372036854775808.0 and f < 9223372036854775808.0) return @intFromFloat(f);
    return null;
}

fn shift_left(x: i64, y: i64) i64 {
    if (y < 0) {
        if (y <= -64) return 0;
        return @bitCast(@as(u64, @bitCast(x)) >> @intCast(-y));
    }
    if (y >= 64) return 0; // Bits in a Lua integer (lvm.c luaV_shiftl).
    return @bitCast(@as(u64, @bitCast(x)) << @intCast(y));
}

/// luaO_rawarith after validop; null: not folded.
fn arith(op: Op, a: Num, b: Num) ?Num {
    switch (op) {
        .band, .bor, .bxor, .shl, .shr, .bnot => {
            const x = to_int(a) orelse return null;
            const y = to_int(b) orelse return null;
            const r: i64 = switch (op) {
                .band => x & y,
                .bor => x | y,
                .bxor => x ^ y,
                .shl => shift_left(x, y),
                .shr => shift_left(x, -%y),
                .bnot => ~x,
                else => unreachable,
            };
            return .{ .is_int = true, .i = r };
        },
        .div, .idiv, .mod => if (to_float(b) == 0) return null,
        else => {},
    }
    if (a.is_int and b.is_int and op != .div and op != .pow) {
        const x = a.i;
        const y = b.i;
        const r: i64 = switch (op) {
            .add => x +% y,
            .sub => x -% y,
            .mul => x *% y,
            .neg => 0 -% x,
            .mod => blk: {
                if (y == -1) break :blk 0;
                var m = @rem(x, y);
                if (m != 0 and (m ^ y) < 0) m += y;
                break :blk m;
            },
            .idiv => blk: {
                if (y == -1) break :blk 0 -% x;
                var q = @divTrunc(x, y);
                if ((x ^ y) < 0 and @rem(x, y) != 0) q -= 1;
                break :blk q;
            },
            else => return null,
        };
        return .{ .is_int = true, .i = r };
    }
    const x = to_float(a);
    const y = to_float(b);
    const r: f64 = switch (op) {
        .add => x + y,
        .sub => x - y,
        .mul => x * y,
        .div => x / y,
        .pow => if (y == 2) x * x else pow(x, y),
        .idiv => @floor(x / y),
        .neg => -x,
        .mod => blk: {
            var m = @rem(x, y);
            const adjust = if (m > 0) y < 0 else (m < 0 and y != m);
            if (adjust) m += y;
            break :blk m;
        },
        else => return null,
    };
    if (std.math.isNan(r) or r == 0) return null;
    return .{ .is_int = false, .f = r };
}

/// lobject.c luaO_chunkid for a string source.
pub fn chunk_id(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    // LUA_IDSIZE 60 (lobject.c luaO_chunkid).
    const idsize: usize = 60;
    if (name.len > 0 and name[0] == '=') {
        return arena.dupe(u8, name[1..@min(name.len, idsize)]);
    }
    if (name.len > 0 and name[0] == '@') {
        if (name.len - 1 <= idsize - 1) return arena.dupe(u8, name[1..]);
        return arena.print("...{s}", .{name[name.len - 56 ..]});
    }
    const bufflen = idsize - 15;
    const nl = std.mem.findScalar(u8, name, '\n');
    if (name.len < bufflen and nl == null) {
        return arena.print("[string \"{s}\"]", .{name});
    }
    const n = @min(nl orelse name.len, bufflen);
    return arena.print("[string \"{s}...\"]", .{name[0..n]});
}

/// What a script that does not run gives: the source bound,
/// the parse error, or the node bound. null: the script parses within the bounds.
pub fn refusal(p: *Parser, src: []const u8, options: Options) Allocator.Error!?[]const u8 {
    if (src.len > ast_mod.SOURCE_MAX) return "source exceeds 1 MiB";
    if (!try p.parse(src, options)) return p.err().message;
    if (p.ast.nodes.len > ast_mod.NODES_MAX) {
        return try p.arena.print(
            "the script is over {d} syntax nodes; split it into more runs",
            .{ast_mod.NODES_MAX},
        );
    }
    return null;
}

comptime {
    assert(FUNCS_MAX > LUAI_MAXCCALLS);
    assert(BLOCKS_MAX > 3 * LUAI_MAXCCALLS);
}
