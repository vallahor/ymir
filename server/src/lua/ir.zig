//! The linear IR of a Lua function and its lowering from the syntax tree (docs/lua-ir.md).
//! One `Fn` per proto: a flat list of instructions in SoA form. The registers are the frame's
//! slots: the locals first (`Var.slot`), then the temporaries. Each instruction keeps the node
//! it comes from (`src`), so the error texts, lines and names read the same nodes as before.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");
const eval_ast = @import("eval_ast.zig");

const Code = eval_ast.Code;
const NodeId = ast.NodeId;
const Value = value.Value;

/// The instruction kinds. `a`, `b` and `c` are registers unless the comment says otherwise.
pub const Tag = enum(u8) {
    /// R[a .. a+b] = nil.
    nil,
    true,
    false,
    /// R[a] = consts[b].
    konst,
    /// R[a .. a+b] = the first b varargs, nil padded.
    vararg_n,
    /// The open list = the varargs.
    vararg_open,
    /// R[a] = a closure of proto b.
    closure,
    /// R[a] = R[b].
    move,
    /// R[a] = the captured local var b.
    get_var,
    /// R[a] = upvalue b.
    get_upval,
    /// R[a] = the global of node src.
    get_global,
    /// R[a] = R[b][string c] (StrId), R[a] = R[b][R[c]]: src is the index node.
    get_field,
    get_index,
    /// R[a] = a new table with room for b items.
    new_table,
    /// Table constructor items: R[a][string b] = R[c]; R[a][R[b]] = R[c] (src: the key node);
    /// R[a][c] = R[b] (c: the position); R[a][b + i] = the open list's value i (from 1).
    init_field,
    init_index,
    init_pos,
    init_list,
    /// R[a] = R[a+1][name b]: a method call's function.
    self,
    /// A call of R[a] with the arguments R[a+1 ..] (b: their count, with the ARGS_OPEN and
    /// CALL_TAIL bits). c results to R[a ..], nil padded; c = OPEN: they are the open list.
    call,
    /// Return R[a .. a+n] then the open list (b: n with RET_OPEN, RET_DIRECT); c: the index in
    /// `extra` of the marks to close (a count, then the registers).
    ret,
    // R[a] = R[b] op R[c]; src is the binary node.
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
    band,
    bor,
    bxor,
    shl,
    shr,
    // R[a] = op R[b]; src is the unary node.
    neg,
    not,
    len,
    bnot,
    /// pc = a.
    jump,
    /// pc = b when R[a] is true (jump_if) or false (jump_if_not).
    jump_if,
    jump_if_not,
    /// A loop's next iteration: the tick at the line of src, then pc = a.
    loop,
    /// The captured local var a gets R[b]: in a new cell (c = 0), else in its cell.
    bind,
    /// The assignment target node src gets R[a] (a captured local, an upvalue or a global).
    assign,
    /// R[a][string b] = R[c]; R[a][R[b]] = R[c]: src is the index node.
    set_field,
    set_index,
    /// The numeric for at R[a ..]: start, limit, step. for_prep checks them and jumps to b when
    /// the loop does not run; for_loop ticks and jumps to b while it runs.
    for_prep,
    for_loop,
    /// The generic for at R[a ..]: function, state, control, closing value, then b results.
    /// Calls the function; a nil first result jumps to c.
    gfor_call,
    /// R[a] goes to the `<close>` list: the value of the `<close>` var b, or of a generic for
    /// (b = 0). src is the declaration.
    tbc,
    /// R[a] = R[b][name], R[a][name] = R[b]: the global node src with an _ENV expression.
    get_env,
    set_env,
    /// The tick of a taken goto.
    tick,
    /// R[a] = the length of the `<close>` list; close: close the values above R[a].
    mark,
    close,
    /// The running line is the line of the statement src.
    line,
    /// The main chunk's statement a (src) starts: in chunk mode (`exec_chunk`) the evaluator
    /// sets its index and line and calls `on_stmt`; a loaded chunk's call skips it.
    top,
    /// A backward goto in a streamed main block: the values of the `<close>` vars
    /// extra[b+1 ..][0..extra[b]] that went to the `<close>` list close (close.zig `tbc_goto`).
    close_vars,
    /// `try(expr)` with the base library's `try` (lib.zig `lib_try`) in the global of node src:
    /// the instructions to the `try_leave` at pc b are the expression, and they run as a
    /// protected call in this frame (eval.zig `try_region`). Its first value, or the failure
    /// value of an error, is the call's c results at R[a ..] (as `call`), then pc = b + 2. A
    /// global that holds another value goes to R[a]: the instructions run as the arguments of
    /// the ordinary call at b + 1.
    try_enter,
    /// The end of a `try(expr)` expression (b: the argument count bits of its call). The
    /// protected run of `try_enter` stops here; the ordinary call passes it.
    try_leave,
    /// A `read` item of `workflow.start{context={...}}`: R[a] = the value of the instructions to
    /// the `try_leave` at pc b, which run as in `try_enter`, then pc = b + 1. A failed item is a
    /// value, so it does not stop the start.
    item_enter,
    /// Fused data-helper pipeline (`xs:filter(...):map(...):take(n)` or `filter(xs, ...):take(n)`).
    /// R[a] gets c results (or OPEN); R[a+1] is base; R[a+2..] are stage args packed in order.
    /// `extra[b]` holds stage_count, flags (bit 0: first_is_global, bit 1: tail), then 3 words per
    /// stage: `(stage_tag << 8) | arg_count`, name StrId, call NodeId. Falls back to unfused calls
    /// when `ev.on_pipe` is null or declines.
    pipe,
};

/// Data helpers eligible for compile-time pipeline fusion (`Tag.pipe`).
pub const PipeStage = enum(u8) {
    filter,
    where,
    map,
    take,
    first,
    count,
    sort_by,
    count_by,
    uniq,
    sum,
    stats,
    join,
};

pub const PIPE_STAGES_MAX: usize = 8;
pub const PIPE_ARGS_MAX: usize = 3;

pub const Inst = struct {
    tag: Tag,
    a: u32 = 0,
    b: u32 = 0,
    c: u32 = 0,
    src: NodeId = 0,
};

/// The global whose one-argument call is `try(expr)`.
const TRY_NAME = "try";
/// The call whose table field holds items that may fail (`Tag.item_enter`).
const CONTEXT_CALL: struct { base: []const u8, name: []const u8, field: []const u8 } = .{
    .base = "workflow",
    .name = "start",
    .field = "context",
};
/// The only item that runs at once: the other queries are lazy.
const CONTEXT_READ = "read";
/// A call's results are the open list; a call's argument count bits.
pub const OPEN: u32 = std.math.maxInt(u32);
pub const ARGS_OPEN: u32 = 1 << 31;
pub const CALL_TAIL: u32 = 1 << 30;
pub const COUNT_MASK: u32 = CALL_TAIL - 1;
pub const RET_OPEN: u32 = 1 << 31;
/// The open list is a call's results that the return gives as they are.
pub const RET_DIRECT: u32 = 1 << 30;

/// The instructions of one function, SoA. No instruction: a streamed main chunk's own proto (its
/// batches run from Stream).
pub const Fn = struct {
    tags: []const Tag = &.{},
    a: []const u32 = &.{},
    b: []const u32 = &.{},
    c: []const u32 = &.{},
    src: []const NodeId = &.{},
    consts: []const Value = &.{},
    extra: []const u32 = &.{},
    /// The frame size: the locals, then the temporaries.
    nregs: u32 = 0,
    /// The main chunk's: the pc of each top statement's `top`, then the pc of the block's end.
    top_pcs: []const u32 = &.{},
    /// The main block's own mark register (it declares `<close>` locals), else OPEN. Chunk mode
    /// leaves its values to the run's end (close.zig `tbc_end`), which closes them with the
    /// run's error when it fails.
    chunk_mark: u32 = OPEN,

    pub fn lowered(f: *const Fn) bool {
        return f.tags.len > 0;
    }
};

/// The bound of a function's instructions. A goto or a break emits one close (to the outermost
/// mark it leaves), but the count still has no proven bound from the node count: a function
/// over it is refused where the code comes in (a run, load, a plugin entry).
pub const INSTS_MAX = 8 * ast.NODES_MAX;

pub const Error = error{ OutOfMemory, TooLarge };
const Fail = Error;

/// The IR of each proto of `c`.
pub fn lower_all(arena: Allocator, c: *const Code) Error![]const Fn {
    const protos = c.tree.protos.items;
    const fns = try arena.alloc(Fn, protos.len);
    @memset(fns, .{});
    for (fns, 0..) |*f, i| {
        if (i == 0) continue; // proto 0 is none
        f.* = try lower_proto(arena, c, @intCast(i));
    }
    return fns;
}

/// The lowering of a streamed main chunk (engine.zig `run_streamed`): each batch of top
/// statements is lowered when it runs, after the instructions of the earlier batches, so a
/// backward goto to an earlier batch's label resolves. The functions of a batch are lowered with
/// it. The main chunk's locals take the dynamic path (get_var, bind, assign): a later batch can
/// move one into a cell (eval.zig `stream_capture`) after earlier code ran with it.
pub const Stream = struct {
    l: Lower,
    fns: std.ArrayList(Fn) = .empty,

    pub fn init(arena: Allocator) Stream {
        return .{ .l = .{
            .arena = arena,
            .c = undefined,
            .nslots = 0,
            .top = 0,
            .max = 0,
            .chunk = true,
            .stream = true,
        } };
    }

    /// Lowers `list[start..]`, the new statements of `c`'s main block, with `nslots` locals;
    /// `c.fns` gets the new functions. After an error the stream ends.
    pub fn batch(s: *Stream, c: *Code, list: []const NodeId, start: usize, nslots: u32) Error!Fn {
        assert(start <= list.len);
        const arena = s.l.arena;
        const protos = c.tree.protos.items.len;
        if (s.fns.items.len < protos) {
            try s.fns.ensureTotalCapacity(arena, protos);
            for (s.fns.items.len..protos) |i| {
                var f: Fn = .{};
                // proto 0 is none; the main one runs from the batches
                if (i != 0 and i != c.tree.main) f = try lower_proto(arena, c, @intCast(i));
                s.fns.appendAssumeCapacity(f);
            }
            c.fns = s.fns.items;
        }
        try s.lower_batch(c, list, start, nslots);
        return s.l.fn_of();
    }

    fn lower_batch(
        s: *Stream,
        c: *const Code,
        list: []const NodeId,
        start: usize,
        nslots: u32,
    ) Fail!void {
        const l = &s.l;
        l.c = c;
        l.nslots = nslots;
        l.top = nslots;
        l.max = @max(l.max, nslots);
        if (l.extra.items.len == 0) try l.extra.append(l.arena, 0); // c = 0: no marks
        if (l.scopes.items.len == 0) try l.scopes.append(
            l.arena,
            .{ .list = list, .marks_len = 0 },
        );
        assert(l.scopes.items.len == 1);
        l.scopes.items[0].list = list;
        try l.top_pcs.ensureTotalCapacity(l.arena, list.len);
        for (list[start..], start..) |st, i| try l.block_stmt(st, i, 0, true);
        // the parser holds a main-block goto until its label comes
        assert(l.gotos.items.len == 0);
    }
};

fn lower_proto(arena: Allocator, c: *const Code, pid: ast.ProtoId) Fail!Fn {
    const p = eval_ast.proto_of(c, pid);
    const nslots: u32 = @intCast(p.nslots);
    var l: Lower = .{
        .arena = arena,
        .c = c,
        .nslots = nslots,
        .top = nslots,
        .max = nslots,
        .chunk = pid == c.tree.main,
    };
    try l.extra.append(arena, 0); // c = 0: no marks
    try l.block(p.body);
    _ = try l.emit(.ret, 0, 0, 0, p.body);
    return l.fn_of();
}

const Lower = struct {
    arena: Allocator,
    c: *const Code,
    insts: std.MultiArrayList(Inst) = .empty,
    consts: std.ArrayList(Value) = .empty,
    extra: std.ArrayList(u32) = .empty,
    nslots: u32,
    /// The next free register and the most used.
    top: u32,
    max: u32,
    /// The pending breaks (jump pcs), and where each running loop's ones start.
    breaks: std.ArrayList(u32) = .empty,
    /// The mark registers of the generic fors and of the blocks with `<close>` locals in scope,
    /// outermost first.
    marks: std.ArrayList(u32) = .empty,
    /// The length of `marks` at the body of each loop in scope: a break closes the ones above.
    loop_marks: std.ArrayList(u32) = .empty,
    /// The blocks in scope, the labels lowered in them, and the gotos waiting for a label.
    scopes: std.ArrayList(Scope) = .empty,
    labels: std.ArrayList(Label) = .empty,
    gotos: std.ArrayList(Label) = .empty,
    /// The main proto: its block's statements get `top` instructions.
    chunk: bool = false,
    /// A streamed main chunk (Stream).
    stream: bool = false,
    top_pcs: std.ArrayList(u32) = .empty,
    chunk_mark: u32 = OPEN,
    /// The `context` table of the call that is lowered now (`context_table`), or 0.
    context: NodeId = 0,

    fn emit(l: *Lower, tag: Tag, a: u32, b: u32, c: u32, src: NodeId) Fail!u32 {
        const pc: u32 = @intCast(l.insts.len);
        if (pc >= INSTS_MAX) return error.TooLarge;
        try l.insts.append(l.arena, .{ .tag = tag, .a = a, .b = b, .c = c, .src = src });
        return pc;
    }

    fn fn_of(l: *const Lower) Fn {
        const s = l.insts.slice();
        return .{
            .tags = s.items(.tag),
            .a = s.items(.a),
            .b = s.items(.b),
            .c = s.items(.c),
            .src = s.items(.src),
            .consts = l.consts.items,
            .extra = l.extra.items,
            .nregs = l.max,
            .top_pcs = l.top_pcs.items,
            .chunk_mark = l.chunk_mark,
        };
    }

    /// A local that lives as a plain value in its register: not captured, and not a streamed
    /// main chunk's (Stream).
    fn plain(l: *const Lower, lv: *const ast.Var) bool {
        if (lv.flags.captured) return false;
        return !(l.stream and lv.proto == l.c.tree.main);
    }

    fn here(l: *const Lower) u32 {
        return @intCast(l.insts.len);
    }

    fn alloc(l: *Lower, n: u32) u32 {
        const r = l.top;
        l.top += n;
        l.max = @max(l.max, l.top);
        return r;
    }

    fn konst(l: *Lower, dst: u32, v: Value, src: NodeId) Fail!void {
        const k: u32 = @intCast(l.consts.items.len);
        try l.consts.append(l.arena, v);
        _ = try l.emit(.konst, dst, k, 0, src);
    }

    fn kind(l: *const Lower, id: NodeId) ast.NodeKind {
        return l.c.nodes.items(.kind)[id];
    }

    fn data(l: *const Lower, id: NodeId) ast.Data {
        return l.c.nodes.items(.data)[id];
    }

    fn kids(l: *const Lower, id: NodeId, comptime f: ast.Field) []const NodeId {
        return eval_ast.kids(l.c, eval_ast.field(l.c, id, f));
    }

    fn var_of(l: *const Lower, v: ast.VarId) *const ast.Var {
        return eval_ast.var_of(l.c, v);
    }

    /// An uncaptured local's register, else null.
    fn plain_local(l: *const Lower, id: NodeId) ?u32 {
        if (l.kind(id) != .local) return null;
        const v = l.var_of(l.data(id).lhs);
        if (!l.plain(v)) return null;
        return @intCast(v.slot);
    }

    fn is_multi(l: *const Lower, id: NodeId) bool {
        const k = l.kind(id);
        return k == .call or k == .method_call or k == .vararg;
    }

    // ---- expressions

    /// The register that holds the value of id: an uncaptured local's own, else a new one.
    fn operand(l: *Lower, id: NodeId) Fail!u32 {
        var e = id;
        while (l.kind(e) == .paren) e = l.data(e).lhs;
        if (l.plain_local(e)) |r| return r;
        const r = l.alloc(1);
        try l.expr(e, r);
        return r;
    }

    /// The value of id in register dst.
    fn expr(l: *Lower, id: NodeId, dst: u32) Fail!void {
        const c = l.c;
        const d = l.data(id);
        const mark = l.top;
        defer l.top = mark;
        switch (l.kind(id)) {
            .nil => _ = try l.emit(.nil, dst, 1, 0, id),
            .true => _ = try l.emit(.true, dst, 0, 0, id),
            .false => _ = try l.emit(.false, dst, 0, 0, id),
            .int => try l.konst(
                dst,
                value.int_value(eval_ast.int_of(eval_ast.field(c, id, .v))),
                id,
            ),
            .float => try l.konst(
                dst,
                value.float_value(eval_ast.float_of(eval_ast.field(c, id, .v))),
                id,
            ),
            .string => try l.konst(dst, eval_ast.str_of(c, @intCast(d.lhs)), id),
            .vararg => _ = try l.emit(.vararg_n, dst, 1, 0, id),
            .function => _ = try l.emit(.closure, dst, d.lhs, 0, id),
            .local => {
                const v = l.var_of(d.lhs);
                if (!l.plain(v)) {
                    _ = try l.emit(.get_var, dst, d.lhs, 0, id);
                } else if (@as(u32, @intCast(v.slot)) != dst) {
                    _ = try l.emit(.move, dst, @intCast(v.slot), 0, id);
                }
            },
            .upvalue => _ = try l.emit(.get_upval, dst, d.lhs, 0, id),
            .global => {
                if (d.lhs != 0) {
                    const env = try l.operand(d.lhs);
                    _ = try l.emit(.get_env, dst, env, 0, id);
                } else {
                    _ = try l.emit(.get_global, dst, 0, 0, id);
                }
            },
            .index => {
                const t = try l.operand(d.lhs);
                if (l.kind(d.rhs) == .string) {
                    _ = try l.emit(.get_field, dst, t, l.data(d.rhs).lhs, id);
                } else {
                    const k = try l.operand(d.rhs);
                    _ = try l.emit(.get_index, dst, t, k, id);
                }
            },
            .call, .method_call => try l.call(id, dst, 1, false),
            .paren => try l.expr(d.lhs, dst),
            .table => try l.table(id, dst),
            .binary => {
                const op = c.nodes.items(.op)[id];
                if (op == .@"and" or op == .@"or") {
                    try l.expr(d.lhs, dst);
                    const j = try l.emit(
                        if (op == .@"and") .jump_if_not else .jump_if,
                        dst,
                        0,
                        0,
                        id,
                    );
                    try l.expr(d.rhs, dst);
                    l.insts.items(.b)[j] = l.here();
                    return;
                }
                const x = try l.operand(d.lhs);
                const y = try l.operand(d.rhs);
                _ = try l.emit(op_tag(op), dst, x, y, id);
            },
            .unary => {
                const x = try l.operand(d.lhs);
                _ = try l.emit(op_tag(c.nodes.items(.op)[id]), dst, x, 0, id);
            },
            else => unreachable, // the parser makes no other kind here
        }
    }

    /// The expression writes dst only at its end, after it read every operand: it may go
    /// straight to the register of a local it reads.
    fn simple(l: *const Lower, id: NodeId) bool {
        return switch (l.kind(id)) {
            .table => false,
            .binary => switch (l.c.nodes.items(.op)[id]) {
                .@"and", .@"or" => false,
                else => true,
            },
            .paren => l.simple(l.data(id).lhs),
            else => true,
        };
    }

    /// `try(expr)` in the source: a call of the global `try` (no `_ENV` expression) with one
    /// argument. A local, a parameter or an upvalue of that name is not a global node.
    fn try_site(l: *const Lower, id: NodeId) bool {
        if (l.kind(id) != .call) return false;
        if (l.kids(id, .list).len != 1) return false;
        const callee = l.data(id).lhs;
        if (l.kind(callee) != .global or l.data(callee).lhs != 0) return false;
        return std.mem.eql(u8, eval_ast.name_text(l.c, l.data(callee).rhs), TRY_NAME);
    }

    /// Side-effect-free expression check for pipeline stage arguments (depth-bounded).
    /// `allow_local` is only true for stage 0: later stages cannot read locals upfront because
    /// earlier callbacks or custom methods may mutate captured locals before the later stage runs.
    fn is_pure_expr(l: *const Lower, id: NodeId, depth: u32, allow_local: bool) bool {
        if (depth >= 16) return false;
        const d = l.data(id);
        return switch (l.kind(id)) {
            .nil, .true, .false, .int, .float, .string, .function => true,
            .local => allow_local,
            .paren => l.is_pure_expr(d.lhs, depth + 1, allow_local),
            .unary => l.c.nodes.items(.op)[id] == .neg and
                (l.kind(d.lhs) == .int or l.kind(d.lhs) == .float),
            .table => blk: {
                const vals = l.kids(id, .list);
                const keys = l.kids(id, .list2);
                for (vals, keys, 0..) |v, k, i| {
                    if (k == 0 and i == vals.len - 1 and l.is_multi(v)) break :blk false;
                    if (k != 0 and !l.is_pure_expr(k, depth + 1, allow_local)) break :blk false;
                    if (!l.is_pure_expr(v, depth + 1, allow_local)) break :blk false;
                }
                break :blk true;
            },
            else => false,
        };
    }

    const CollectedStage = struct {
        stage: PipeStage,
        name: u32,
        call_node: NodeId,
        args: []const NodeId,
    };

    /// The table of `workflow.start{context={...}}`, or 0.
    fn context_table(l: *const Lower, id: NodeId) NodeId {
        const list = l.kids(id, .list);
        if (list.len != 1 or l.kind(list[0]) != .table) return 0;
        const callee = l.data(id).lhs;
        if (l.kind(callee) != .index) return 0;
        const d = l.data(callee);
        if (!l.is_global(d.lhs, CONTEXT_CALL.base)) return 0;
        if (!l.is_text(d.rhs, CONTEXT_CALL.name)) return 0;
        for (l.kids(list[0], .list), l.kids(list[0], .list2)) |v, k| {
            if (k != 0 and l.is_text(k, CONTEXT_CALL.field) and l.kind(v) == .table) return v;
        }
        return 0;
    }

    /// `read{...}`, with or without methods after it.
    fn is_context_read(l: *const Lower, id: NodeId) bool {
        var e = id;
        while (l.kind(e) == .method_call or l.kind(e) == .paren) e = l.data(e).lhs;
        return l.kind(e) == .call and l.is_global(l.data(e).lhs, CONTEXT_READ);
    }

    fn is_global(l: *const Lower, id: NodeId, name: []const u8) bool {
        return l.kind(id) == .global and l.data(id).lhs == 0 and
            std.mem.eql(u8, eval_ast.name_text(l.c, l.data(id).rhs), name);
    }

    fn is_text(l: *const Lower, id: NodeId, text: []const u8) bool {
        return l.kind(id) == .string and
            std.mem.eql(u8, eval_ast.str_text(l.c, @intCast(l.data(id).lhs)), text);
    }

    /// Recognizes a chain of 2..PIPE_STAGES_MAX fusible helper calls and emits one `Tag.pipe`.
    fn try_pipe(l: *Lower, id: NodeId, dst: ?u32, want: u32, tail: bool) Fail!bool {
        if (l.kind(id) != .method_call) return false;
        var rev_stages: [PIPE_STAGES_MAX]CollectedStage = undefined;
        var count: usize = 0;
        var cur: NodeId = id;
        var base_expr: NodeId = 0;
        var first_is_global = false;
        var first_global_node: NodeId = 0;

        while (true) {
            if (count >= PIPE_STAGES_MAX) return false;
            if (l.kind(cur) == .method_call) {
                const name_id = eval_ast.field(l.c, cur, .name);
                const name = eval_ast.name_text(l.c, name_id);
                const st = std.meta.stringToEnum(PipeStage, name) orelse break;
                const args = l.kids(cur, .list);
                if (args.len > PIPE_ARGS_MAX) return false;
                if (args.len > 0 and l.is_multi(args[args.len - 1])) return false;
                rev_stages[count] = .{
                    .stage = st,
                    .name = name_id,
                    .call_node = cur,
                    .args = args,
                };
                count += 1;
                cur = l.data(cur).lhs;
                while (l.kind(cur) == .paren) cur = l.data(cur).lhs;
                continue;
            }
            if (l.kind(cur) == .call and count >= 1) {
                const callee = l.data(cur).lhs;
                if (l.kind(callee) == .global and l.data(callee).lhs == 0) {
                    const name_id = l.data(callee).rhs;
                    const name = eval_ast.name_text(l.c, name_id);
                    if (std.meta.stringToEnum(PipeStage, name)) |st| {
                        const args = l.kids(cur, .list);
                        if (args.len >= 1 and args.len <= PIPE_ARGS_MAX + 1 and
                            !l.is_multi(args[args.len - 1]))
                        {
                            rev_stages[count] = .{
                                .stage = st,
                                .name = name_id,
                                .call_node = cur,
                                .args = args[1..],
                            };
                            count += 1;
                            base_expr = args[0];
                            first_is_global = true;
                            first_global_node = callee;
                            break;
                        }
                    }
                }
            }
            break;
        }
        if (count < 2) return false;
        if (!first_is_global) base_expr = cur;
        // Stage 0 args may read locals (no side effects or errors before lookup). Later stages
        // must be pure literals/closures so callbacks or custom methods cannot invalidate them.
        for (rev_stages[count - 1].args) |e| {
            if (!l.is_pure_expr(e, 0, true)) return false;
        }
        for (rev_stages[0 .. count - 1]) |s| {
            for (s.args) |e| {
                if (!l.is_pure_expr(e, 0, false)) return false;
            }
        }

        const mark = l.top;
        var base: u32 = undefined;
        if (dst != null and dst.? >= l.nslots and want != OPEN and dst.? + @max(want, 1) == l.top) {
            base = dst.?;
            l.top = base + 1;
        } else {
            if (want > 1 and want != OPEN) assert(dst == null);
            base = l.alloc(1);
        }
        if (first_is_global) try l.expr(first_global_node, base);
        try l.expr(base_expr, l.alloc(1));

        const extra_idx: u32 = @intCast(l.extra.items.len);
        const flags: u32 = @as(u32, @intFromBool(first_is_global)) |
            (@as(u32, @intFromBool(tail)) << 1);
        try l.extra.append(l.arena, @intCast(count));
        try l.extra.append(l.arena, flags);
        var idx = count;
        while (idx > 0) {
            idx -= 1;
            const s = rev_stages[idx];
            for (s.args) |e| {
                try l.expr(e, l.alloc(1));
            }
            const stage_bits = @as(u32, @backingInt(s.stage)) << 8;
            const packed_meta = stage_bits | @as(u32, @intCast(s.args.len));
            try l.extra.append(l.arena, packed_meta);
            try l.extra.append(l.arena, s.name);
            try l.extra.append(l.arena, s.call_node);
        }
        _ = try l.emit(.pipe, base, extra_idx, want, id);
        l.top = mark;
        if (dst) |r| {
            if (r != base and want == 1) _ = try l.emit(.move, r, base, 0, id);
        }
        return true;
    }

    /// A call. dst null: the results go nowhere or to the open list (want OPEN). want > 1:
    /// dst is the first of `want` registers at the top.
    fn call(l: *Lower, id: NodeId, dst: ?u32, want: u32, tail: bool) Fail!void {
        if (try l.try_pipe(id, dst, want, tail)) return;
        const d = l.data(id);
        const outer = l.context;
        defer l.context = outer;
        if (l.kind(id) == .call) {
            const table_id = l.context_table(id);
            if (table_id != 0) l.context = table_id;
        }
        const list = l.kids(id, .list);
        const mark = l.top;
        var base: u32 = undefined;
        if (dst != null and dst.? >= l.nslots and want != OPEN and dst.? + @max(want, 1) == l.top) {
            base = dst.?;
            l.top = base + 1; // the result registers hold nothing yet
        } else {
            if (want > 1 and want != OPEN) assert(dst == null);
            base = l.alloc(1);
        }
        var nargs: u32 = 0;
        // `try(expr)`: `try_enter` reads the global when it runs; the argument's instructions
        // are the protected expression.
        const guarded = l.try_site(id);
        var enter: u32 = 0;
        if (l.kind(id) == .method_call) {
            try l.expr(d.lhs, l.alloc(1));
            _ = try l.emit(.self, base, eval_ast.field(l.c, id, .name), 0, id);
            nargs = 1;
        } else if (guarded) {
            enter = try l.emit(.try_enter, base, 0, want, d.lhs);
        } else {
            try l.expr(d.lhs, base);
        }
        var flags: u32 = if (tail) CALL_TAIL else 0;
        for (list, 0..) |e, i| {
            if (i == list.len - 1 and l.is_multi(e)) {
                try l.open(e);
                flags |= ARGS_OPEN;
                break;
            }
            const r = l.alloc(1);
            assert(r == base + 1 + nargs);
            try l.expr(e, r);
            nargs += 1;
        }
        if (guarded) {
            assert(nargs + @intFromBool(flags & ARGS_OPEN != 0) == 1);
            const leave = try l.emit(.try_leave, base, nargs | (flags & ARGS_OPEN), 0, id);
            l.insts.items(.b)[enter] = leave;
        }
        _ = try l.emit(.call, base, nargs | flags, want, id);
        l.top = mark;
        if (dst) |r| {
            if (r != base and want == 1) _ = try l.emit(.move, r, base, 0, id);
        }
    }

    /// The values of a call or `...` as the open list.
    fn open(l: *Lower, id: NodeId) Fail!void {
        if (l.kind(id) == .vararg) {
            _ = try l.emit(.vararg_open, 0, 0, 0, id);
        } else {
            try l.call(id, null, OPEN, false);
        }
    }

    /// The values of `list` in the n registers from `at` (the top registers), nil padded; the
    /// expressions past n run for their effects.
    fn list_into(l: *Lower, list: []const NodeId, at: u32, n: u32) Fail!void {
        assert(at + n == l.top);
        for (list, 0..) |e, i_| {
            const i: u32 = @intCast(i_);
            if (i == list.len - 1 and l.is_multi(e)) {
                const want = if (i < n) n - i else 0;
                if (l.kind(e) == .vararg) {
                    if (want > 0) _ = try l.emit(.vararg_n, at + i, want, 0, e);
                } else {
                    try l.call(e, if (want > 0) at + i else null, want, false);
                }
                return;
            }
            if (i < n) {
                try l.expr(e, at + i);
            } else {
                const mark = l.top;
                try l.expr(e, l.alloc(1));
                l.top = mark;
            }
        }
        if (list.len < n) _ = try l.emit(
            .nil,
            at + @as(u32, @intCast(list.len)),
            n - @as(u32, @intCast(list.len)),
            0,
            0,
        );
    }

    fn context_item(l: *Lower, id: NodeId) Fail!u32 {
        const r = l.alloc(1);
        const enter = try l.emit(.item_enter, r, 0, 0, id);
        const mark = l.top;
        try l.expr(id, l.alloc(1));
        l.top = mark;
        const leave = try l.emit(.try_leave, r, 1, 0, id);
        l.insts.items(.b)[enter] = leave;
        return r;
    }

    fn table(l: *Lower, id: NodeId, dst: u32) Fail!void {
        const vals = l.kids(id, .list);
        const keys = l.kids(id, .list2);
        _ = try l.emit(.new_table, dst, @intCast(vals.len), 0, id);
        var pos: u32 = 0;
        for (vals, keys, 0..) |v, k, i| {
            const mark = l.top;
            defer l.top = mark;
            if (k != 0) {
                if (l.kind(k) == .string) {
                    const guarded = id == l.context and l.is_context_read(v);
                    const r = if (guarded) try l.context_item(v) else try l.operand(v);
                    _ = try l.emit(.init_field, dst, l.data(k).lhs, r, id);
                } else {
                    const kr = try l.operand(k);
                    const r = try l.operand(v);
                    _ = try l.emit(.init_index, dst, kr, r, k);
                }
            } else if (i == vals.len - 1 and l.is_multi(v)) {
                try l.open(v);
                _ = try l.emit(.init_list, dst, pos, 0, id);
            } else {
                const r = try l.operand(v);
                pos += 1;
                _ = try l.emit(.init_pos, dst, r, pos, id);
            }
        }
    }

    // ---- statements

    /// A block that declares `<close>` locals closes them at its end (and at a break, goto or
    /// return out of it) down to the length its mark register keeps.
    fn block(l: *Lower, b: NodeId) Fail!void {
        const list = l.kids(b, .list);
        var mark: ?u32 = null;
        if (l.has_close(list)) {
            const m = l.alloc(1);
            _ = try l.emit(.mark, m, 0, 0, b);
            try l.marks.append(l.arena, m);
            mark = m;
        }
        const scope: u32 = @intCast(l.scopes.items.len);
        const top_level = l.chunk and scope == 0;
        if (top_level) {
            if (mark) |m| l.chunk_mark = m;
            try l.top_pcs.ensureTotalCapacity(l.arena, list.len + 1);
        }
        try l.scopes.append(l.arena, .{ .list = list, .marks_len = @intCast(l.marks.items.len) });
        const labels_len = l.labels.items.len;
        for (list, 0..) |s, i| try l.block_stmt(s, i, scope, top_level);
        if (top_level) l.top_pcs.appendAssumeCapacity(l.here());
        for (l.gotos.items) |g| assert(g.scope < scope); // the parser checked every label
        l.labels.shrinkRetainingCapacity(labels_len);
        _ = l.scopes.pop();
        if (mark) |m| {
            _ = l.marks.pop();
            _ = try l.emit(.close, m, 0, 0, b);
        }
    }

    /// Statement s, the i-th of the block `scope`: a label is its place for the gotos.
    fn block_stmt(l: *Lower, s: NodeId, i: usize, scope: u32, top_level: bool) Fail!void {
        l.scopes.items[scope].stmt = s;
        if (top_level) {
            l.top_pcs.appendAssumeCapacity(l.here());
            _ = try l.emit(.top, @intCast(i), 0, 0, s);
        }
        if (l.kind(s) != .label) return l.stmt(s);
        // A goto lands on the mark, past the line: the running line stays the goto's.
        _ = try l.emit(.line, 0, 0, 0, s);
        var label: Label = .{ .name = l.data(s).rhs, .scope = scope, .pc = l.here(), .mark = OPEN };
        // A streamed main block's later local can take a label's register: no mark there.
        if (!(l.stream and scope == 0)) {
            label.mark = l.alloc(1);
            _ = try l.emit(.mark, label.mark, 0, 0, s);
        }
        try l.labels.append(l.arena, label);
        var kept: usize = 0;
        for (l.gotos.items) |g| {
            if (g.scope == scope and g.name == label.name) {
                l.insts.items(.a)[g.pc] = label.pc;
            } else {
                l.gotos.items[kept] = g;
                kept += 1;
            }
        }
        l.gotos.shrinkRetainingCapacity(kept);
    }

    /// A backward goto in a streamed main block: the `<close>` vars declared between the label
    /// and the statement that holds the goto close (`close_vars`).
    fn close_vars(l: *Lower, sc: Scope, name: ast.NameId, src: NodeId) Fail!void {
        var from: usize = 0;
        var to: usize = 0;
        for (sc.list, 0..) |s, i| {
            if (l.kind(s) == .label and l.data(s).rhs == name) from = i;
            if (s == sc.stmt) to = i;
        }
        assert(from < to);
        const at: u32 = @intCast(l.extra.items.len);
        try l.extra.append(l.arena, 0);
        for (sc.list[from + 1 .. to]) |s| {
            if (l.kind(s) != .local_decl) continue;
            for (l.kids(s, .vars)) |v| {
                if (l.var_of(v).attrib != .close) continue;
                try l.extra.append(l.arena, v);
                l.extra.items[at] += 1;
            }
        }
        if (l.extra.items[at] > 0) _ = try l.emit(.close_vars, 0, at, 0, src);
    }

    fn has_close(l: *const Lower, list: []const NodeId) bool {
        for (list) |s| {
            if (l.kind(s) != .local_decl) continue;
            for (l.kids(s, .vars)) |v| {
                if (l.var_of(v).attrib == .close) return true;
            }
        }
        return false;
    }

    /// Closes the marks from `from` up: one close to the outermost of them closes the values
    /// of the inner ones too, innermost first (`tbc_close`). The main block's mark is never
    /// among them: a scope's marks start after it.
    fn close_marks(l: *Lower, from: usize, src: NodeId) Fail!void {
        if (from < l.marks.items.len) _ = try l.emit(.close, l.marks.items[from], 0, 0, src);
    }

    /// A goto (manual §3.3.4): a label of the innermost block that has it. The blocks it leaves
    /// close their values; a backward goto closes the ones declared after the label.
    fn goto(l: *Lower, id: NodeId) Fail!void {
        const name = l.data(id).rhs;
        var si = l.scopes.items.len;
        while (si > 0) {
            si -= 1;
            if (l.label_in(l.scopes.items[si].list, name)) break;
        }
        const scope: u32 = @intCast(si);
        try l.close_marks(l.scopes.items[si].marks_len, id);
        // the tick takes the line of the label block's statement that holds the goto
        _ = try l.emit(.tick, 0, 0, 0, l.scopes.items[si].stmt);
        for (l.labels.items) |label| {
            if (label.scope != scope or label.name != name) continue;
            if (label.mark == OPEN) {
                try l.close_vars(l.scopes.items[si], name, id);
            } else {
                _ = try l.emit(.close, label.mark, 0, 0, id);
            }
            _ = try l.emit(.jump, label.pc, 0, 0, id);
            return;
        }
        const pc = try l.emit(.jump, 0, 0, 0, id);
        try l.gotos.append(l.arena, .{ .name = name, .scope = scope, .pc = pc, .mark = 0 });
    }

    fn label_in(l: *const Lower, list: []const NodeId, name: ast.NameId) bool {
        for (list) |s| {
            if (l.kind(s) == .label and l.data(s).rhs == name) return true;
        }
        return false;
    }

    /// Var v (a new binding) gets R[r].
    fn bind(l: *Lower, v: ast.VarId, r: u32, src: NodeId) Fail!void {
        const lv = l.var_of(v);
        if (!l.plain(lv)) {
            _ = try l.emit(.bind, v, r, 0, src);
        } else if (@as(u32, @intCast(lv.slot)) != r) {
            _ = try l.emit(.move, @intCast(lv.slot), r, 0, src);
        }
    }

    fn stmt(l: *Lower, id: NodeId) Fail!void {
        if (l.kind(id) == .empty_stmt) return;
        const d = l.data(id);
        const mark = l.top;
        defer l.top = mark;
        _ = try l.emit(.line, 0, 0, 0, id);
        switch (l.kind(id)) {
            .local_decl => {
                const vars = l.kids(id, .vars);
                const list = l.kids(id, .list);
                const n: u32 = @intCast(vars.len);
                var at: u32 = undefined;
                if (n == 1 and list.len == 1 and l.plain(l.var_of(vars[0]))) {
                    at = @intCast(l.var_of(vars[0]).slot);
                    try l.expr(list[0], at);
                } else {
                    at = l.alloc(n);
                    try l.list_into(list, at, n);
                }
                for (vars, 0..) |v, i| {
                    const r = at + @as(u32, @intCast(i));
                    try l.bind(v, r, id);
                    if (l.var_of(v).attrib == .close) _ = try l.emit(.tbc, r, v, 0, id);
                }
            },
            .local_function => {
                const v = l.kids(id, .vars)[0];
                const lv = l.var_of(v);
                if (l.plain(lv)) {
                    _ = try l.emit(.closure, @intCast(lv.slot), d.lhs, 0, id);
                    return;
                }
                // The function sees its own variable: a new cell first, then the closure.
                const r = l.alloc(1);
                _ = try l.emit(.nil, r, 1, 0, id);
                _ = try l.emit(.bind, v, r, 0, id);
                _ = try l.emit(.closure, r, d.lhs, 0, id);
                try l.assign_to(LV_NODE_NONE, v, r, id);
            },
            .assign => try l.assign(id),
            .call_stmt => try l.call(d.lhs, null, 0, false),
            .do_stmt => try l.block(d.lhs),
            .while_stmt => {
                const start = l.here();
                const cond = try l.operand(d.lhs);
                const j = try l.emit(.jump_if_not, cond, 0, 0, id);
                l.top = mark;
                const breaks = try l.loop_enter();
                try l.block(d.rhs);
                _ = try l.emit(.loop, start, 0, 0, id);
                l.insts.items(.b)[j] = l.here();
                l.patch_breaks(breaks);
            },
            .repeat_stmt => {
                const start = l.here();
                const breaks = try l.loop_enter();
                try l.block(d.rhs);
                const cond = try l.operand(d.lhs);
                const j = try l.emit(.jump_if, cond, 0, 0, id);
                _ = try l.emit(.loop, start, 0, 0, id);
                l.insts.items(.b)[j] = l.here();
                l.patch_breaks(breaks);
            },
            .if_stmt => {
                const blocks = l.kids(id, .list2);
                const else_block = eval_ast.field(l.c, id, .d);
                var ends: std.ArrayList(u32) = .empty;
                for (l.kids(id, .list), blocks) |cond_node, b| {
                    const cond = try l.operand(cond_node);
                    const j = try l.emit(.jump_if_not, cond, 0, 0, id);
                    l.top = mark;
                    try l.block(b);
                    try ends.append(l.arena, try l.emit(.jump, 0, 0, 0, id));
                    l.insts.items(.b)[j] = l.here();
                }
                if (else_block != 0) try l.block(else_block);
                for (ends.items) |j| l.insts.items(.a)[j] = l.here();
            },
            .num_for => {
                const base = l.alloc(3);
                try l.expr(d.lhs, base);
                try l.expr(eval_ast.field(l.c, id, .b), base + 1);
                const step = eval_ast.field(l.c, id, .c);
                if (step != 0) {
                    try l.expr(step, base + 2);
                } else {
                    try l.konst(base + 2, value.int_value(1), id);
                }
                const prep = try l.emit(.for_prep, base, 0, 0, id);
                const body = l.here();
                try l.bind(l.kids(id, .vars)[0], base, id);
                const breaks = try l.loop_enter();
                try l.block(eval_ast.field(l.c, id, .d));
                _ = try l.emit(.for_loop, base, body, 0, id);
                l.insts.items(.b)[prep] = l.here();
                l.patch_breaks(breaks);
            },
            .gen_for => {
                const m = l.alloc(1);
                _ = try l.emit(.mark, m, 0, 0, id);
                const vars = l.kids(id, .vars);
                const base = l.alloc(4);
                try l.list_into(l.kids(id, .list), base, 4);
                const res = l.alloc(@intCast(vars.len));
                assert(res == base + 4);
                _ = try l.emit(.tbc, base + 3, 0, 0, id);
                const start = try l.emit(.gfor_call, base, @intCast(vars.len), 0, id);
                for (vars, 0..) |v, i| try l.bind(v, res + @as(u32, @intCast(i)), id);
                try l.marks.append(l.arena, m);
                const breaks = try l.loop_enter();
                try l.block(eval_ast.field(l.c, id, .d));
                _ = try l.emit(.loop, start, 0, 0, id);
                _ = l.marks.pop();
                l.insts.items(.c)[start] = l.here();
                l.patch_breaks(breaks);
                _ = try l.emit(.close, m, 0, 0, id);
            },
            .return_stmt => try l.ret(id),
            .break_stmt => {
                try l.close_marks(l.loop_marks.items[l.loop_marks.items.len - 1], id);
                try l.breaks.append(l.arena, try l.emit(.jump, 0, 0, 0, id));
            },
            .goto_stmt => try l.goto(id),
            else => unreachable, // the parser makes no other kind here
        }
    }

    /// A loop body starts: its breaks from the returned index, its marks from here.
    fn loop_enter(l: *Lower) Fail!usize {
        try l.loop_marks.append(l.arena, @intCast(l.marks.items.len));
        return l.breaks.items.len;
    }

    /// A loop ends at the next instruction: its breaks jump there.
    fn patch_breaks(l: *Lower, from: usize) void {
        for (l.breaks.items[from..]) |j| l.insts.items(.a)[j] = l.here();
        l.breaks.shrinkRetainingCapacity(from);
        _ = l.loop_marks.pop();
    }

    fn ret(l: *Lower, id: NodeId) Fail!void {
        const list = l.kids(id, .list);
        var marks: u32 = 0;
        if (l.marks.items.len > 0) {
            // The outermost mark closes the values of the inner ones too. The second one is for
            // a return of the main chunk, whose own mark (the first) closes at the run's end.
            const kept = @min(l.marks.items.len, 2);
            marks = @intCast(l.extra.items.len);
            try l.extra.append(l.arena, kept);
            // innermost first
            var i: usize = kept;
            while (i > 0) {
                i -= 1;
                try l.extra.append(l.arena, l.marks.items[i]);
            }
        }
        if (list.len == 1 and (l.kind(list[0]) == .call or l.kind(list[0]) == .method_call)) {
            try l.call(list[0], null, OPEN, true);
            _ = try l.emit(.ret, 0, RET_OPEN | RET_DIRECT, marks, id);
            return;
        }
        const base = l.top;
        var n: u32 = 0;
        var flags: u32 = 0;
        for (list, 0..) |e, i| {
            if (i == list.len - 1 and l.is_multi(e)) {
                try l.open(e);
                flags = RET_OPEN;
                break;
            }
            try l.expr(e, l.alloc(1));
            n += 1;
        }
        _ = try l.emit(.ret, base, n | flags, marks, id);
    }

    /// Lua evaluates the tables and keys of the targets, then the values, then assigns from the
    /// last target to the first.
    fn assign(l: *Lower, id: NodeId) Fail!void {
        const targets = l.kids(id, .list2);
        const list = l.kids(id, .list);
        if (targets.len == 1 and list.len == 1) {
            const t = targets[0];
            const e = list[0];
            switch (l.kind(t)) {
                .index => {
                    const td = l.data(t);
                    const tr = try l.operand(td.lhs);
                    if (l.kind(td.rhs) == .string) {
                        const r = try l.operand(e);
                        _ = try l.emit(.set_field, tr, l.data(td.rhs).lhs, r, t);
                    } else {
                        const kr = try l.operand(td.rhs);
                        const r = try l.operand(e);
                        _ = try l.emit(.set_index, tr, kr, r, t);
                    }
                },
                .local => {
                    const v = l.data(t).lhs;
                    if (l.plain_local(t)) |slot| {
                        if (l.simple(e)) return l.expr(e, slot);
                    }
                    try l.assign_to(t, v, try l.operand(e), t);
                },
                .upvalue, .global => try l.assign_to(t, 0, try l.operand(e), t),
                else => unreachable, // the parser makes no other kind here
            }
            return;
        }
        const places = try l.arena.alloc([2]u32, targets.len);
        for (targets, places) |t, *p| {
            p.* = .{ 0, 0 };
            if (l.kind(t) != .index) continue;
            const td = l.data(t);
            p[0] = l.alloc(1);
            try l.expr(td.lhs, p[0]);
            if (l.kind(td.rhs) != .string) {
                p[1] = l.alloc(1);
                try l.expr(td.rhs, p[1]);
            }
        }
        const n: u32 = @intCast(targets.len);
        const at = l.alloc(n);
        try l.list_into(list, at, n);
        var i = targets.len;
        while (i > 0) {
            i -= 1;
            const t = targets[i];
            const r = at + @as(u32, @intCast(i));
            switch (l.kind(t)) {
                .index => {
                    const td = l.data(t);
                    if (l.kind(td.rhs) == .string) {
                        _ = try l.emit(.set_field, places[i][0], l.data(td.rhs).lhs, r, t);
                    } else {
                        _ = try l.emit(.set_index, places[i][0], places[i][1], r, t);
                    }
                },
                .local => try l.assign_to(t, l.data(t).lhs, r, t),
                .upvalue, .global => try l.assign_to(t, 0, r, t),
                else => unreachable, // the parser makes no other kind here
            }
        }
    }

    /// Target node t (or var v when t is none) gets R[r]: a plain local by a move, else by the
    /// assign instruction.
    fn assign_to(l: *Lower, t: NodeId, v: ast.VarId, r: u32, src: NodeId) Fail!void {
        if (t != LV_NODE_NONE) {
            if (l.kind(t) == .global and l.data(t).lhs != 0) {
                // the _ENV expression is read when the assignment happens
                const env = try l.operand(l.data(t).lhs);
                _ = try l.emit(.set_env, env, r, 0, t);
                return;
            }
            if (l.kind(t) == .local) {
                const lv = l.var_of(v);
                if (l.plain(lv)) {
                    if (@as(u32, @intCast(lv.slot)) != r) _ = try l.emit(
                        .move,
                        @intCast(lv.slot),
                        r,
                        0,
                        src,
                    );
                    return;
                }
            }
            _ = try l.emit(.assign, r, 0, 0, t);
            return;
        }
        // a local function's captured variable: its cell gets the closure
        _ = try l.emit(.bind, v, r, 1, src);
    }
};

const Scope = struct {
    list: []const NodeId,
    /// The marks of the enclosing blocks and loops, and the block's own one.
    marks_len: u32,
    /// The statement of `list` that is lowered now.
    stmt: NodeId = 0,
};

/// A label lowered in a scope (pc: its mark), or a goto waiting for one (pc: its jump).
const Label = struct {
    name: ast.NameId,
    scope: u32,
    pc: u32,
    mark: u32,
};

/// assign_to without a target node.
const LV_NODE_NONE: NodeId = 0;

fn op_tag(op: ast.Op) Tag {
    return switch (op) {
        .@"and", .@"or" => unreachable,
        inline else => |o| @field(Tag, @tagName(o)),
    };
}

test "lua ir: every function of a chunk is lowered" {
    const Parser = @import("parser.zig");
    const gpa = std.testing.allocator;
    var p: Parser = undefined;
    p.init(gpa);
    defer p.deinit();
    const source =
        \\local function f(t, ...)
        \\  local s = 0
        \\  for i = 1, #t do s = s + t[i] end
        \\  for k, v in pairs(t) do if k == 'x' then return v end end
        \\  while s > 10 do s = s - 1 end
        \\  repeat s = s + 1 until s > 3
        \\  local a, b = ..., {1, 2, x = 3, [4] = 5, ...}
        \\  a, b.y = b, a and s or -s
        \\  return t:m(s, ...)
        \\end
        \\local function g() ::top:: goto top end
        \\return f, g, _ENV
    ;
    try std.testing.expect(try p.parse(source, .{}));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var o = try value.Objects.init(arena);
    const c = try eval_ast.code_init(&o, arena, p.ast);
    try std.testing.expectEqual(p.ast.protos.items.len, c.fns.len);
    var lowered: u32 = 0;
    for (c.fns, 0..) |f, i| {
        if (!f.lowered()) continue;
        lowered += 1;
        // the main chunk's statements and its end have a pc each; the other protos have none
        const body = c.tree.protos.items[i].body;
        const tops: usize = if (i == c.tree.main) eval_ast.kids(
            &c,
            eval_ast.field(&c, body, .list),
        ).len + 1 else 0;
        try std.testing.expectEqual(tops, f.top_pcs.len);
        for (f.top_pcs) |pc| try std.testing.expect(pc < f.tags.len);
        try std.testing.expectEqual(Tag.ret, f.tags[f.tags.len - 1]);
        try std.testing.expect(f.nregs >= c.tree.protos.items[i].nslots);
        // every jump stays in the function
        for (f.tags, f.a, f.b, f.c) |t, a, b, cc| {
            const target: ?u32 = switch (t) {
                .jump, .loop => a,
                .jump_if, .jump_if_not, .for_prep, .for_loop, .try_enter, .item_enter => b,
                .gfor_call => cc,
                else => null,
            };
            if (target) |x| try std.testing.expect(x <= f.tags.len);
        }
    }
    try std.testing.expectEqual(@as(u32, @intCast(c.fns.len - 1)), lowered);
}

test "lua ir: a break or a goto out of nested close blocks emits one close" {
    const Parser = @import("parser.zig");
    const gpa = std.testing.allocator;
    var p: Parser = undefined;
    p.init(gpa);
    defer p.deinit();
    const source =
        \\local function f()
        \\  while true do
        \\    local a <close> = nil
        \\    do
        \\      local b <close> = nil
        \\      do local c <close> = nil break end
        \\    end
        \\  end
        \\  do
        \\    local a <close> = nil
        \\    do local b <close> = nil goto out end
        \\  end
        \\  ::out::
        \\end
    ;
    try std.testing.expect(try p.parse(source, .{}));
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var o = try value.Objects.init(arena);
    const c = try eval_ast.code_init(&o, arena, p.ast);
    for (c.fns, 0..) |f, i| {
        // proto 0 is none
        if (i == 0 or i == c.tree.main) continue;
        var closes: u32 = 0;
        for (f.tags) |t| closes += @intFromBool(t == .close);
        // 5 block ends, 1 for the break and 1 for the goto (not 1 per block they leave)
        try std.testing.expectEqual(@as(u32, 7), closes);
    }
}
