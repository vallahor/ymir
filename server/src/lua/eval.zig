//! The AST walker. A failing step returns `Error!T` with the error value in `Eval.err`. A call's
//! frame is one entry of `CallStack.frames` (SoA, parent index) and a (base, count) range of
//! `CallStack.slots`; a captured local's slot holds its cell handle.
//!
//! No value is Pending (the evaluator has no futures yet), so `eval_expr` is the one
//! expression procedure.
//!
//! Host recursion: a Lua call adds one `call_function` level, bounded by `CALL_DEPTH_MAX`
//! (asserted there); statement and operator nesting inside one function are bounded by the
//! parser's `LUAI_MAXCCALLS`. Suffix chains (`a.b.c`, `f()()`) nest without a parser bound.
//!
//! Metatables and the engine's tagged tables come with the libraries
//! that make them (setmetatable, the string library, tool results): until then no table has a
//! metatable or a tag, so the paths that would look them up go to the plain error or value.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");
const eval_ast = @import("eval_ast.zig");
const engine = @import("engine.zig");
const meta = @import("meta.zig");
const close = @import("close.zig");
const xpcall = @import("xpcall.zig");
const json = @import("json.zig");
const gc = @import("gc.zig");
const load = @import("load.zig");
const io_lib = @import("io_lib.zig");
const coroutine = @import("coroutine.zig");
const grow = @import("grow.zig");
const host = @import("host.zig");
const origin = @import("origin.zig");
const ir = @import("ir.zig");

const Value = value.Value;
const NIL = value.NIL;
const Code = eval_ast.Code;
const CodeId = value.CodeId;
const FuncId = value.FuncId;
const TableId = value.TableId;
const CellId = value.CellId;
const NodeId = ast.NodeId;
const Op = ast.Op;
pub const Error = value.Error;

extern "c" fn pow(x: f64, y: f64) f64;

/// Lua's C stack bound (LUAI_MAXCCALLS) also bounds this walker's own stack.
pub const CALL_DEPTH_MAX: u32 = 200;
/// The host's stop is asked every this many steps.
pub const STOP_EVERY: u64 = 1000;

/// A frame's index in its coroutine's `CallStack.frames`.
pub const FrameIndex = enum(u32) { none = std.math.maxInt(u32), _ };

/// One call. `slots[base..][0..nslots]` are the locals (a captured local's slot holds its
/// cell), the `nvarargs` slots after them the varargs. `line` is the line of a frame that called
/// another; the running frame's line is `CallStack.line`.
pub const Frame = struct {
    parent: FrameIndex,
    func: FuncId,
    base: u32,
    nslots: u32,
    nvarargs: u32,
    depth: u32,
    line: i32,
    /// The call in the caller's code that made this frame (debug_lib), or 0.
    site: NodeId,
    /// Called by Lua code (a call expression, a generic for), not by a builtin.
    from_lua: bool,
    /// Called by return f(...): Lua's stack has no frame for the caller.
    tail: bool,
};

comptime {
    assert(@sizeOf(Frame) == 36);
}

/// One coroutine's call state: the frames, the shared slot array, the
/// running frame's shortcuts, the value stack and the builtins' small result lists.
pub const CallStack = struct {
    frames: std.MultiArrayList(Frame) = .empty,
    slots: std.ArrayList(Value) = .empty,
    top: FrameIndex = .none,
    base: u32 = 0,
    func: FuncId = .none,
    line: i32 = 0,
    /// A builtin's result list of up to three values is this buffer, valid until the next builtin call of this coroutine
    /// (every caller copies or reads it before it calls again).
    ret_buf: [3]Value = @splat(NIL),
    /// The `<close>` values in scope (close.zig).
    tbc: std.ArrayList(Value) = .empty,
    /// The value stack: the arguments of the calls in progress and the value lists of the
    /// running statements, pushed (`vals_push`) and popped (`vtop` set back) in call order. A
    /// call's results may be above `vtop`, valid until the next push. The block does not move;
    /// a list that does not fit is in the arena (vals_push).
    vals: []Value = &.{},
    vtop: u32 = 0,
    /// A list did not fit: the next push on an empty stack takes a larger block.
    vfull: bool = false,
};

/// The first block of the value stack, and the largest (values).
const VALS_FIRST = 256;
const VALS_MAX = 1 << 16;

/// Room for n values on the value stack, pushed: the caller sets `vtop` back. A list that does
/// not fit is in the arena. The block does not move while values are on it: a larger one is
/// taken only when the stack is empty, and the old one stays (a call's results may be in it).
pub fn vals_push(ev: *Eval, n: usize) Error![]Value {
    const cs = &ev.cs;
    if (cs.vtop == 0 and (cs.vfull or cs.vals.len == 0)) try vals_block(ev);
    const top = cs.vtop;
    if (n <= cs.vals.len - top) {
        cs.vtop = top + @as(u32, @intCast(n));
        return cs.vals[top..][0..n];
    }
    cs.vfull = true;
    return grow.alloc(Value, ev.arena, n);
}

fn vals_block(ev: *Eval) Error!void {
    @branchHint(.unlikely);
    const cs = &ev.cs;
    assert(cs.vtop == 0);
    cs.vfull = false;
    const size = @min(@max(VALS_FIRST, cs.vals.len * 2), VALS_MAX);
    if (size > cs.vals.len) cs.vals = try grow.alloc(Value, ev.arena, size);
}

/// A builtin's result list of n values above the value stack's top, not pushed (valid until the
/// next push), else in the arena.
pub fn vals_result(ev: *Eval, n: usize) Error![]Value {
    const cs = &ev.cs;
    if (n <= cs.vals.len - cs.vtop) return cs.vals[cs.vtop..][0..n];
    return grow.alloc(Value, ev.arena, n);
}

/// `out` (the last list pushed, or an arena list) followed by `rest`, in one list.
fn vals_append(ev: *Eval, out: []Value, rest: []const Value) Error![]const Value {
    if (rest.len == 0) return out;
    const cs = &ev.cs;
    const top = cs.vtop;
    const on_top = out.len == 0 or (top >= out.len and out.ptr == cs.vals.ptr + (top - out.len));
    if (on_top and rest.len <= cs.vals.len - top) {
        // rest may be a call's results above the top: @memmove takes the overlap
        @memmove(cs.vals[top..][0..rest.len], rest);
        cs.vtop = top + @as(u32, @intCast(rest.len));
        return cs.vals[top - out.len .. cs.vtop];
    }
    cs.vfull = true;
    const all = try grow.alloc(Value, ev.arena, out.len + rest.len);
    @memcpy(all[0..out.len], out);
    @memcpy(all[out.len..], rest);
    return all;
}

pub const Flow = enum(u8) { normal, brk, ret, goto };

/// The node a value came from, for index errors.
pub const Site = struct {
    line: i32,
    a: NodeId,
};

/// The parts the runtime has so far (no host, futures or tool state).
pub const Eval = struct {
    /// The run allocator (engine.zig: the arena behind the memory guard).
    arena: Allocator,
    o: value.Objects,
    /// The parsed chunks by `CodeId` (0 is none).
    codes: std.ArrayList(Code) = .empty,
    /// The chunk of the running function.
    code: CodeId = .none,
    globals: TableId = .none,
    string_lib: TableId = .none,
    /// The metatable of every string (meta.zig): none until the string library exists.
    string_mt: TableId = .none,
    /// The slot of string_mt's __index value (meta.string_mt_index).
    string_index: u32 = 0,
    /// getmetatable's stand-ins for the engine's tagged tables, by tag (meta.zig meta_of_tag).
    tag_mts: [@typeInfo(value.Meta).@"enum".field_names.len]TableId = @splat(.none),
    /// pairs' iterator and ipairs' step function.
    next_fn: Value = NIL,
    ipairs_step: Value = NIL,
    /// The handlers of the xpcalls in progress, innermost last (xpcall.zig).
    msgh: std.ArrayList(xpcall.Msgh) = .empty,
    err: Value = NIL,
    /// A construct this engine does not run: pcall does not catch it.
    unsupported: bool = false,
    /// The host's stop ended the run (check_stop).
    stopped: bool = false,
    /// The running top-level statement of the main chunk: its index in the chunk and its line.
    stmt_index: u32 = 0,
    stmt_line: u32 = 0,
    /// Called before each top-level statement of the main chunk runs (codemode's record of
    /// the statements as they ran).
    on_stmt: ?*const fn (ev: *Eval) Error!void = null,
    /// A kept run (codemode's resume): when the main chunk fails, `kept_slots` gets the values
    /// of its frame's slots (a captured local's slot names its cell).
    keep: bool = false,
    kept_slots: ?[]const Value = null,
    /// A resumed main chunk starts at this top-level statement, its first slots set to
    /// `resume_slots`; exec_chunk takes both once.
    resume_from: u32 = 0,
    resume_slots: []const Value = &.{},
    /// The script library's exit ended the run with this code.
    exit_code: ?i64 = null,
    /// Called when the main chunk ends without error (the script library stores open files).
    at_end: ?*const fn (ev: *Eval) Error!void = null,
    /// The pcalls and xpcalls in progress: an xpcall handler runs
    /// only for the errors its own xpcall catches (xpcall.zig).
    protected: u32 = 0,
    /// Type errors outside pcall make a note (origin.zig); off: none is made.
    notes: bool = false,
    /// The note of the last type error outside pcall.
    note: origin.Note = .{},
    cs: CallStack = .{},
    ret: []const Value = &.{},
    /// The values of the last call or `...` of an IR list, for the next instruction (ir.zig).
    open: []const Value = &.{},
    depth: u32 = 0,
    ticks: u64 = 0,
    main: FuncId = .none,
    lua_call: bool = false,
    tail_call: bool = false,
    builtin_lua: bool = false,
    call_site: NodeId = 0,
    jump: ast.NameId = 0,
    /// The program that runs this evaluator: output, the stop poll (host.zig).
    host: host.Host,
    /// The embedder's library state (the script library's), or null.
    lib_ctx: ?*anyopaque = null,
    /// print's line, reused.
    line_buf: std.ArrayList(u8) = .empty,
    /// Bytes and outputs out() sent.
    output: usize = 0,
    outputs: usize = 0,
    /// json.null (json.zig): json.encode writes it as null.
    json_null: TableId = .none,
    /// json.encode's text and the keys of the objects it writes, reused by every call
    ///.
    json_buf: std.ArrayList(u8) = .empty,
    json_pairs: std.ArrayList(json.Pair) = .empty,
    /// collectgarbage's settings (gc.zig).
    gc: gc.State = .{},
    /// load's chunk cache, parser and string.dump's functions (load.zig).
    load: load.State = .{},
    /// io's files and os.exit's state (io_lib.zig).
    io: io_lib.State = .{},
    /// type()'s results, made once.
    type_names: [@typeInfo(value.Kind).@"enum".field_names.len]Value = @splat(NIL),
    /// The coroutines and their threads (coroutine.zig).
    co: coroutine.State = .{},

    pub fn init(ev: *Eval, arena: Allocator, h: host.Host) Error!void {
        ev.* = .{ .arena = arena, .o = try value.Objects.init(arena), .host = h };
        try ev.codes.append(arena, undefined);
    }

    /// The running function's chunk. The pointer lives until a chunk is added (load): read
    /// what is needed before a nested evaluation.
    pub inline fn cur(ev: *const Eval) *const Code {
        assert(ev.code != .none);
        return &ev.codes.items[@backingInt(ev.code)];
    }

    pub fn add_code(ev: *Eval, c: Code) Error!CodeId {
        const id: CodeId = @fromBackingInt(@as(u32, @intCast(ev.codes.items.len)));
        try ev.codes.append(ev.arena, c);
        return id;
    }
};

// ---- positions and errors

/// where_at: a loaded chunk's name, else "" for the script's `[string "codemode"]`.
fn chunk_name(ev: *const Eval) []const u8 {
    if (ev.cs.top == .none) return "";
    return func_chunk(ev, ev.cs.func);
}

fn func_chunk(ev: *const Eval, f: FuncId) []const u8 {
    const code = ev.o.funcs.items(.code)[@backingInt(f)];
    if (code == .none) return "";
    return ev.codes.items[@backingInt(code)].chunk;
}

/// The line of frame i of the running coroutine.
pub fn frame_line(ev: *const Eval, i: u32) i32 {
    assert(i < ev.cs.frames.len);
    if (i == @backingInt(ev.cs.top)) return ev.cs.line;
    return ev.cs.frames.items(.line)[i];
}

/// msg with the position of frame i at its line.
pub fn str_at_frame(ev: *Eval, i: u32, msg: []const u8) Error!Value {
    const chunk = func_chunk(ev, ev.cs.frames.items(.func)[i]);
    const line = frame_line(ev, i);
    if (chunk.len > 0) return str_fmt(ev, "{s}:{d}: {s}", .{ chunk, line, msg });
    return str_fmt(ev, "[string \"codemode\"]:{d}: {s}", .{ line, msg });
}

/// A string value of formatted text (the bytes go to the byte store).
pub fn str_fmt(ev: *Eval, comptime format: []const u8, args: anytype) Error!Value {
    // Formatted in the arena first: an argument may be a slice of the byte store.
    const s = try std.fmt.allocPrint(ev.arena, format, args);
    return value.str_copy(&ev.o, ev.arena, s);
}

/// A runtime error at line (the VM's luaG_runerror form). Returns the error to raise.
pub fn rt_error(ev: *Eval, line: i32, msg: []const u8) Error {
    @branchHint(.cold);
    const chunk = chunk_name(ev);
    ev.err = if (chunk.len > 0)
        try str_fmt(ev, "{s}:{d}: {s}", .{ chunk, line, msg })
    else
        try str_fmt(ev, "[string \"codemode\"]:{d}: {s}", .{ line, msg });
    return error.LuaError;
}

pub fn rt_errorf(ev: *Eval, line: i32, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    return rt_error(ev, line, try std.fmt.allocPrint(ev.arena, format, args));
}

/// error(msg, 0): the message as it is.
pub fn throw(ev: *Eval, msg: []const u8) Error {
    @branchHint(.cold);
    ev.err = try value.str_copy(&ev.o, ev.arena, msg);
    return error.LuaError;
}

/// An error a library function raises at the line of its caller.
pub fn throw_at_caller(ev: *Eval, msg: []const u8) Error {
    @branchHint(.cold);
    return rt_error(ev, current_line(ev), msg);
}

pub fn current_line(ev: *const Eval) i32 {
    if (ev.cs.top == .none) return 0;
    return ev.cs.line;
}

/// The variable a value came from, as luaG_typeerror names it.
pub fn var_info(ev: *Eval, id: NodeId) Error![]const u8 {
    @branchHint(.cold);
    if (id == 0) return "";
    const c = ev.cur();
    const n = eval_ast.full(c, id);
    return switch (n.kind) {
        .local => try std.fmt.allocPrint(ev.arena, " (local '{s}')", .{eval_ast.name_text(c, n.name)}),
        .upvalue => try std.fmt.allocPrint(ev.arena, " (upvalue '{s}')", .{eval_ast.name_text(c, n.name)}),
        .global => try std.fmt.allocPrint(ev.arena, " (global '{s}')", .{eval_ast.name_text(c, n.name)}),
        .index => {
            if (c.nodes.items(.kind)[n.b] == .string) {
                const key = eval_ast.str_text(c, @intCast(c.nodes.items(.data)[n.b].lhs));
                return std.fmt.allocPrint(ev.arena, " (field '{s}')", .{key});
            }
            return " (field '?')";
        },
        .string => try std.fmt.allocPrint(ev.arena, " (constant '{s}')", .{eval_ast.str_text(c, @intCast(n.v))}),
        else => "",
    };
}

/// Every loop iteration and call.
pub inline fn tick(ev: *Eval, line: i32) Error!void {
    ev.ticks += 1;
    try mem_check(ev, 0);
    if (ev.ticks % STOP_EVERY == 0) try check_stop(ev, line);
}

/// The memory check, then the host's stop: a stopped run ends with an error pcall does not
/// catch.
pub fn check_stop(ev: *Eval, line: i32) Error!void {
    _ = line;
    try mem_check(ev, 0);
    if (ev.host.stop()) {
        @branchHint(.cold);
        ev.stopped = true;
        ev.unsupported = true;
        return throw(ev, "the run was stopped");
    }
}

/// Room for n more bytes, else "not enough memory".
pub inline fn mem_check(ev: *Eval, n: usize) Error!void {
    const g = engine.mem_guard(ev.arena) orelse return;
    if (!g.over and g.used + n > g.limit) g.over = true;
    if (g.over) {
        @branchHint(.cold);
        return throw(ev, "not enough memory");
    }
}

// ---- frames and locals

/// The running frame's varargs: a slice of the slot array, valid until the next call.
pub fn varargs(ev: *const Eval) []const Value {
    const cs = &ev.cs;
    assert(cs.top != .none);
    const s = cs.frames.slice();
    const top = @backingInt(cs.top);
    const at = cs.base + s.items(.nslots)[top];
    return cs.slots.items[at..][0..s.items(.nvarargs)[top]];
}

const FrameInit = struct {
    func: FuncId,
    nslots: u32,
    line: i32,
    site: NodeId = 0,
    from_lua: bool = false,
    tail: bool = false,
};

/// A new frame on the running coroutine's stack: its slots are nil, the varargs follow them.
fn push_frame(ev: *Eval, f: FrameInit, va: []const Value) Error!void {
    const cs = &ev.cs;
    const base: u32 = @intCast(cs.slots.items.len);
    try grow.list_unused(Value, &cs.slots, ev.arena, f.nslots + va.len);
    @memset(cs.slots.addManyAsSliceAssumeCapacity(f.nslots), NIL);
    cs.slots.appendSliceAssumeCapacity(va);
    if (cs.top != .none) cs.frames.items(.line)[@backingInt(cs.top)] = cs.line;
    const index: FrameIndex = @fromBackingInt(@as(u32, @intCast(cs.frames.len)));
    try grow.multi_one(Frame, &cs.frames, ev.arena);
    cs.frames.appendAssumeCapacity(.{
        .parent = cs.top,
        .func = f.func,
        .base = base,
        .nslots = f.nslots,
        .nvarargs = @intCast(va.len),
        .depth = ev.depth,
        .line = f.line,
        .site = f.site,
        .from_lua = f.from_lua,
        .tail = f.tail,
    });
    cs.top = index;
    cs.base = base;
    cs.func = f.func;
    cs.line = f.line;
}

fn pop_frame(ev: *Eval) void {
    const cs = &ev.cs;
    assert(cs.top != .none);
    const top = @backingInt(cs.top);
    assert(top + 1 == cs.frames.len);
    const s = cs.frames.slice();
    const parent = s.items(.parent)[top];
    // not shrinkRetainingCapacity: it fills the dropped slots with 0xaa in safe builds
    const base = s.items(.base)[top];
    assert(base <= cs.slots.items.len);
    cs.slots.items.len = base;
    cs.frames.shrinkRetainingCapacity(top);
    cs.top = parent;
    if (parent == .none) return;
    const p = @backingInt(parent);
    cs.base = s.items(.base)[p];
    cs.func = s.items(.func)[p];
    cs.line = s.items(.line)[p];
}

pub fn new_cell(ev: *Eval, x: Value) Error!CellId {
    const id: CellId = @fromBackingInt(@as(u32, @intCast(ev.o.cells.items.len)));
    try ev.o.cells.append(ev.arena, x);
    return id;
}

/// A local's new binding (fresh: a new cell for a captured local, as each
/// declaration or loop iteration makes).
pub inline fn set_local(ev: *Eval, v: *const ast.Var, x: Value, fresh: bool) Error!void {
    const at = ev.cs.base + @as(u32, @intCast(v.slot));
    if (v.flags.captured) {
        const cell = ev.cs.slots.items[at].u.cell;
        if (fresh or cell == .none) {
            const id = try new_cell(ev, x);
            ev.cs.slots.items[at] = .{ .kind = .nil, .u = .{ .cell = id } };
        } else {
            ev.o.cells.items[@backingInt(cell)] = x;
        }
    } else {
        ev.cs.slots.items[at] = x;
    }
}

pub inline fn get_local(ev: *const Eval, v: *const ast.Var) Value {
    const slot = ev.cs.slots.items[ev.cs.base + @as(u32, @intCast(v.slot))];
    if (v.flags.captured) return ev.o.cells.items[@backingInt(slot.u.cell)];
    return slot;
}

inline fn upvals(ev: *const Eval) []const CellId {
    return ev.o.funcs.items(.upvals)[@backingInt(ev.cs.func)];
}

// ---- expressions

/// An expression's value: one labeled switch over
/// the node kinds; a parenthesised expression continues the switch instead of a new call.
pub fn eval_expr(ev: *Eval, start: NodeId) Error!Value {
    const c = ev.cur();
    const kinds = c.nodes.items(.kind);
    var id = start;
    dispatch: switch (kinds[id]) {
        .nil => return NIL,
        .true => return value.TRUE,
        .false => return value.FALSE,
        .int => return value.int_value(eval_ast.int_of(eval_ast.field(c, id, .v))),
        .float => return value.float_value(eval_ast.float_of(eval_ast.field(c, id, .v))),
        .string => return eval_ast.str_of(c, @intCast(c.nodes.items(.data)[id].lhs)),
        .vararg => {
            const va = varargs(ev);
            return if (va.len > 0) va[0] else NIL;
        },
        .function => return make_closure(ev, @intCast(c.nodes.items(.data)[id].lhs)),
        .local => return get_local(ev, eval_ast.var_of(c, @intCast(c.nodes.items(.data)[id].lhs))),
        .upvalue => {
            const cell = upvals(ev)[@intCast(c.nodes.items(.data)[id].lhs)];
            return ev.o.cells.items[@backingInt(cell)];
        },
        .global => return eval_global(ev, id),
        .index => {
            const site: Site = .{ .line = c.nodes.items(.line)[id], .a = c.nodes.items(.data)[id].lhs };
            const b = c.nodes.items(.data)[id].rhs;
            const t = try eval_expr(ev, site.a);
            if (kinds[b] == .string) return index_key(ev, t, eval_ast.str_key(c, @intCast(c.nodes.items(.data)[b].lhs)), site);
            const k = try eval_expr(ev, b);
            return index_value(ev, t, k, site);
        },
        .call, .method_call => {
            const out = try eval_call(ev, id, false);
            return if (out.len > 0) out[0] else NIL;
        },
        .paren => {
            id = c.nodes.items(.data)[id].lhs;
            continue :dispatch kinds[id];
        },
        .table => return eval_table(ev, id),
        .binary => return eval_binary(ev, id),
        .unary => return eval_unary(ev, id),
        .none, .block, .local_decl, .assign, .call_stmt, .do_stmt, .while_stmt, .repeat_stmt, .if_stmt => {},
        .num_for, .gen_for, .return_stmt, .break_stmt, .local_function, .goto_stmt, .label => {},
    }
    return unsupported_expr(ev, c.nodes.items(.line)[id]);
}

fn unsupported_expr(ev: *Eval, line: i32) Error {
    @branchHint(.cold);
    ev.unsupported = true;
    return rt_error(ev, line, "native engine: unsupported a statement as an expression");
}

/// A global name reads the globals table while no _ENV can hold another
/// value.
fn eval_global(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    if (c.nodes.items(.data)[id].lhs != 0 or c.env_moved) return env_get(ev, id);
    const v = value.raw_get_key(&ev.o, ev.globals, eval_ast.name_key(c, c.nodes.items(.data)[id].rhs));
    if (v.kind == .nil and ev.o.tables.items(.mt)[@backingInt(ev.globals)] != .none) {
        return env_get(ev, id); // _G's __index (setmetatable(_G, ...))
    }
    return v;
}

/// Every value of the list: the last expression gives all its values (a call or ...), the
/// others one. The list is pushed on the value stack: the caller sets `vtop` back.
pub fn eval_list(ev: *Eval, list: []const NodeId) Error![]const Value {
    return eval_args(ev, null, list);
}

/// eval_list after `recv` (a method call's receiver).
fn eval_args(ev: *Eval, recv: ?Value, list: []const NodeId) Error![]const Value {
    const head: usize = @intFromBool(recv != null);
    if (list.len == 0 and head == 0) return &.{};
    // node 0 is none: no list
    const last: NodeId = if (list.len > 0) list[list.len - 1] else 0;
    const lk = ev.cur().nodes.items(.kind)[last];
    const multi = lk == .call or lk == .method_call or lk == .vararg;
    const singles = list[0 .. list.len - @intFromBool(multi)];
    const out = try vals_push(ev, head + singles.len);
    if (recv) |r| out[0] = r;
    for (singles, out[head..]) |e, *x| x.* = try eval_expr(ev, e);
    if (!multi) return out;
    const rest = if (lk == .vararg) varargs(ev) else try eval_call(ev, last, false);
    return vals_append(ev, out, rest);
}

fn make_closure(ev: *Eval, pid: ast.ProtoId) Error!Value {
    const c = ev.cur();
    const p = eval_ast.proto_of(c, pid);
    var cells: []CellId = &.{};
    if (p.upvals.len > 0) {
        const descs = c.tree.upvals.items[p.upvals.start..][0..p.upvals.len];
        cells = try ev.arena.alloc(CellId, descs.len);
        const own = upvals(ev);
        for (descs, cells) |u, *cell| {
            const index: u32 = @intCast(u.index);
            if (u.from_local) {
                cell.* = ev.cs.slots.items[ev.cs.base + index].u.cell;
                assert(cell.* != .none);
            } else {
                cell.* = own[index];
            }
        }
    }
    const id: FuncId = @fromBackingInt(@as(u32, @intCast(ev.o.funcs.len)));
    try ev.o.funcs.append(ev.arena, .{ .proto = pid, .code = ev.code, .upvals = cells });
    return value.func_value(id);
}

fn eval_table(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    const vals_ids = eval_ast.kids(c, eval_ast.field(c, id, .list));
    const keys = eval_ast.kids(c, eval_ast.field(c, id, .list2));
    const kinds = c.nodes.items(.kind);
    const lines = c.nodes.items(.line);
    const t = try value.new_table(&ev.o, ev.arena, vals_ids.len, .none);
    var pos: i64 = 0;
    for (vals_ids, 0..) |v, i| {
        const k = keys[i];
        if (k != 0) {
            if (kinds[k] == .string) {
                const key = eval_ast.str_key(c, @intCast(c.nodes.items(.data)[k].lhs));
                try value.raw_set_key(&ev.o, ev.arena, t, key, try eval_expr(ev, v));
                continue;
            }
            const kv = try eval_expr(ev, k);
            const vv = try eval_expr(ev, v);
            if (kv.kind == .nil) return rt_error(ev, lines[k], "table index is nil");
            if (kv.kind == .float and std.math.isNan(kv.u.f)) return rt_error(ev, lines[k], "table index is NaN");
            try value.raw_set(&ev.o, ev.arena, t, kv, vv);
            continue;
        }
        const vk = kinds[v];
        if (i == vals_ids.len - 1 and (vk == .call or vk == .method_call or vk == .vararg)) {
            const vals = if (vk == .vararg) varargs(ev) else try eval_call(ev, v, false);
            for (vals) |x| {
                pos += 1;
                try value.raw_set(&ev.o, ev.arena, t, value.int_value(pos), x);
            }
            continue;
        }
        const vv = try eval_expr(ev, v);
        pos += 1;
        try value.raw_set(&ev.o, ev.arena, t, value.int_value(pos), vv);
    }
    return value.table_value(t);
}

/// t[k] with metatables. site null: no node.
pub fn index_value(ev: *Eval, t: Value, k: Value, site: ?Site) Error!Value {
    switch (t.kind) {
        .table => {
            const v = value.raw_get(&ev.o, t.u.t, k);
            if (v.kind != .nil) return v;
            if (ev.o.tables.items(.mt)[@backingInt(t.u.t)] != .none) return meta.index_meta(ev, t, k, site);
            return v;
        },
        .string => {
            assert(ev.string_mt != .none);
            const h = meta.string_mt_index(ev);
            if (h.kind != .table or h.u.t != ev.string_lib) return meta.string_index_meta(ev, t, k, site);
            return value.raw_get(&ev.o, ev.string_lib, k);
        },
        else => {},
    }
    return index_error(ev, t, site);
}

/// index_value for a constant string key, hashed once (eval_ast.Code).
fn index_key(ev: *Eval, t: Value, key: value.StrKey, site: Site) Error!Value {
    switch (t.kind) {
        .table => {
            const v = value.raw_get_key(&ev.o, t.u.t, key);
            if (v.kind != .nil) return v;
            if (ev.o.tables.items(.mt)[@backingInt(t.u.t)] != .none) return meta.index_meta(ev, t, value.str_value(key.s), site);
            return v;
        },
        .string => {
            assert(ev.string_mt != .none);
            const h = meta.string_mt_index(ev);
            if (h.kind != .table or h.u.t != ev.string_lib) return meta.string_index_meta(ev, t, value.str_value(key.s), site);
            return value.raw_get_key(&ev.o, ev.string_lib, key);
        },
        else => {},
    }
    return index_error(ev, t, site);
}

/// set_index for a constant string key, hashed once (eval_ast.Code).
fn set_key(ev: *Eval, t: Value, key: value.StrKey, v: Value, site: Site) Error!void {
    if (t.kind != .table or ev.o.tables.items(.mt)[@backingInt(t.u.t)] != .none) {
        @branchHint(.unlikely);
        return meta.newindex_meta(ev, t, value.str_value(key.s), v, site);
    }
    try value.raw_set_key(&ev.o, ev.arena, t.u.t, key, v);
}

fn index_error(ev: *Eval, t: Value, site: ?Site) Error {
    @branchHint(.cold);
    const line = if (site) |s| s.line else current_line(ev);
    const a = if (site) |s| s.a else 0;
    return origin.type_errorf(ev, line, a, t, "attempt to index a {s} value{s}", .{ value.type_name(t), try var_info(ev, a) });
}

/// t[k] = v with metatables. site null: no node.
pub fn set_index(ev: *Eval, t: Value, k: Value, v: Value, site: ?Site) Error!void {
    if (t.kind != .table or ev.o.tables.items(.mt)[@backingInt(t.u.t)] != .none) {
        @branchHint(.unlikely);
        return meta.newindex_meta(ev, t, k, v, site);
    }
    const line = if (site) |s| s.line else current_line(ev);
    if (k.kind == .nil) return rt_error(ev, line, "table index is nil");
    if (k.kind == .float and std.math.isNan(k.u.f)) return rt_error(ev, line, "table index is NaN");
    try value.raw_set(&ev.o, ev.arena, t.u.t, k, v);
}

// ---- _ENV

/// The running function's _ENV upvalue cell (the chunk's _ENV at the end of its chain); none:
/// it has none.
fn env_cell(ev: *Eval) CellId {
    const f = @backingInt(ev.cs.func);
    const c = &ev.codes.items[@backingInt(ev.o.funcs.items(.code)[f])];
    const p = eval_ast.proto_of(c, ev.o.funcs.items(.proto)[f]);
    const descs = c.tree.upvals.items[p.upvals.start..][0..p.upvals.len];
    for (descs, 0..) |u, i| {
        if (u.name == c.name_env) return ev.o.funcs.items(.upvals)[f][i];
    }
    return .none;
}

fn env_of(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    const a = c.nodes.items(.data)[id].lhs;
    if (a != 0) return eval_expr(ev, a);
    const cell = env_cell(ev);
    const env = if (cell != .none) ev.o.cells.items[@backingInt(cell)] else NIL;
    if (env.kind != .table) {
        return rt_errorf(ev, c.nodes.items(.line)[id], "attempt to index a {s} value (upvalue '_ENV')", .{value.type_name(env)});
    }
    return env;
}

fn env_get(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    const site: Site = .{ .line = c.nodes.items(.line)[id], .a = c.nodes.items(.data)[id].lhs };
    const key = eval_ast.name_value(c, c.nodes.items(.data)[id].rhs);
    const env = try env_of(ev, id);
    return index_value(ev, env, key, site);
}

fn env_set(ev: *Eval, id: NodeId, v: Value) Error!void {
    const c = ev.cur();
    const site: Site = .{ .line = c.nodes.items(.line)[id], .a = c.nodes.items(.data)[id].lhs };
    const key = eval_ast.name_value(c, c.nodes.items(.data)[id].rhs);
    const env = try env_of(ev, id);
    return set_index(ev, env, key, v, site);
}

// ---- calls

/// The arguments are on the value stack for the call: a Lua function copies them into its frame
/// (push_frame, set_local); a built-in that keeps them copies them. The results may be above
/// the stack's top (vals_result), valid until the next push.
pub fn eval_call(ev: *Eval, id: NodeId, tail: bool) Error![]const Value {
    const c = ev.cur();
    const kind = c.nodes.items(.kind)[id];
    const a = c.nodes.items(.data)[id].lhs;
    const line = c.nodes.items(.line)[id];
    const list = eval_ast.kids(c, eval_ast.field(c, id, .list));
    const mark = ev.cs.vtop;
    defer ev.cs.vtop = mark;
    var fv: Value = undefined;
    var args: []const Value = undefined;
    if (kind == .method_call) {
        const recv = try eval_expr(ev, a);
        fv = try index_key(ev, recv, eval_ast.name_key(c, eval_ast.field(c, id, .name)), .{ .line = line, .a = a });
        args = try eval_args(ev, recv, list);
    } else {
        fv = try eval_expr(ev, a);
        args = try eval_args(ev, null, list);
    }
    if (ev.cs.top != .none) ev.cs.line = line;
    var f: FuncId = undefined;
    if (fv.kind == .function) {
        f = fv.u.func;
    } else {
        const t = try meta.call_target(ev, fv, args) orelse return call_error(ev, id, fv);
        f = t.f;
        args = t.args;
    }
    try tick(ev, line);
    ev.lua_call = true;
    ev.call_site = id;
    ev.tail_call = tail;
    return call_function(ev, f, args);
}

fn call_error(ev: *Eval, id: NodeId, fv: Value) Error {
    @branchHint(.cold);
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    if (c.nodes.items(.kind)[id] == .method_call) {
        const name = eval_ast.name_text(c, eval_ast.field(c, id, .name));
        return rt_errorf(ev, line, "attempt to call a {s} value (method '{s}')", .{ value.type_name(fv), name });
    }
    const a = c.nodes.items(.data)[id].lhs;
    return origin.type_errorf(ev, line, a, fv, "attempt to call a {s} value{s}", .{ value.type_name(fv), try var_info(ev, a) });
}

pub fn call_value(ev: *Eval, fv: Value, args: []const Value) Error![]const Value {
    if (fv.kind == .function) return call_function(ev, fv.u.func, args);
    const t = try meta.call_target(ev, fv, args) orelse
        return rt_errorf(ev, current_line(ev), "attempt to call a {s} value", .{value.type_name(fv)});
    return call_function(ev, t.f, t.args);
}

/// Every call, Lua function or builtin, adds one level.
pub fn call_function(ev: *Eval, f: FuncId, args: []const Value) Error![]const Value {
    const from_lua = ev.lua_call;
    const site = ev.call_site;
    const tail = ev.tail_call;
    ev.lua_call = false;
    ev.call_site = 0;
    ev.tail_call = false;
    if (ev.depth >= CALL_DEPTH_MAX) {
        @branchHint(.cold);
        return rt_error(ev, current_line(ev), "stack overflow");
    }
    ev.depth += 1;
    defer ev.depth -= 1;
    assert(ev.depth <= CALL_DEPTH_MAX);
    const fi = @backingInt(f);
    const native = ev.o.funcs.items(.native)[fi];
    if (native != .none) {
        ev.builtin_lua = from_lua;
        return ev.o.natives.items(.builtin)[@backingInt(native)](ev, args, f);
    }
    const pid = ev.o.funcs.items(.proto)[fi];
    const saved = ev.code;
    ev.code = ev.o.funcs.items(.code)[fi];
    defer ev.code = saved;
    const c = ev.cur();
    const p = eval_ast.proto_of(c, pid);
    const code_ir: ir.Fn = if (pid < c.fns.len) c.fns[pid] else .{};
    const params = eval_ast.kids(c, p.params);
    const vars = c.tree.vars.items;
    const va = if (p.vararg and args.len > params.len) args[params.len..] else &.{};
    try push_frame(ev, .{
        .func = f,
        .nslots = if (code_ir.lowered()) code_ir.nregs else @intCast(p.nslots),
        .line = p.line,
        .site = site,
        .from_lua = from_lua,
        .tail = tail,
    }, va);
    defer pop_frame(ev);
    for (params, 0..) |v, i| {
        try set_local(ev, &vars[v], if (i < args.len) args[i] else NIL, true);
    }
    ev.ret = &.{};
    if (code_ir.lowered()) {
        const ran = run_ir(ev, code_ir, 0, false) catch |e| {
            @branchHint(.cold);
            if (e == error.LuaError and ev.msgh.items.len > 0) try xpcall.msgh_raise(ev);
            return e;
        };
        // a function's instructions end with a return
        const r = ran orelse unreachable;
        ev.ret = &.{};
        return r;
    }
    const flow = exec_block(ev, p.body) catch |e| {
        @branchHint(.cold);
        // xpcall.zig: the handler runs while this function's frame is there
        if (e == error.LuaError and ev.msgh.items.len > 0) try xpcall.msgh_raise(ev);
        return e;
    };
    if (flow == .ret) {
        const r = ev.ret;
        ev.ret = &.{};
        return r;
    }
    return &.{};
}

/// A built-in called where Lua names it so in argument errors (the generic for's iterator).
fn call_function_named(ev: *Eval, f: FuncId, args: []const Value, name: []const u8) Error![]const Value {
    const fi = @backingInt(f);
    if (ev.o.funcs.items(.native)[fi] == .none) return call_function(ev, f, args);
    const saved = ev.o.natives.items(.name)[ev.o.native_index(fi)];
    ev.o.natives.items(.name)[ev.o.native_index(fi)] = name;
    defer ev.o.natives.items(.name)[ev.o.native_index(fi)] = saved;
    return call_function(ev, f, args);
}

// ---- operators

fn eval_binary(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    const op = c.nodes.items(.op)[id];
    const a = c.nodes.items(.data)[id].lhs;
    const b = c.nodes.items(.data)[id].rhs;
    switch (op) {
        .@"and" => {
            const x = try eval_expr(ev, a);
            if (!value.truthy(x)) return x;
            return eval_expr(ev, b);
        },
        .@"or" => {
            const x = try eval_expr(ev, a);
            if (value.truthy(x)) return x;
            return eval_expr(ev, b);
        },
        else => {},
    }
    const x = try eval_expr(ev, a);
    const y = try eval_expr(ev, b);
    return binary_op(ev, op, x, y, id);
}

/// A binary operator's value, one instance per operator (`inline` cases).
pub fn binary_op(ev: *Eval, op: Op, a: Value, b: Value, id: NodeId) Error!Value {
    switch (op) {
        .eq => {
            if (a.kind != .table) return value.bool_value(value.raw_equal(&ev.o, a, b));
            return value.bool_value(try meta.eq_values(ev, a, b));
        },
        .ne => {
            if (a.kind != .table) return value.bool_value(!value.raw_equal(&ev.o, a, b));
            return value.bool_value(!try meta.eq_values(ev, a, b));
        },
        .lt => return compare(ev, a, b, false, id),
        .le => return compare(ev, a, b, true, id),
        .gt => return compare(ev, b, a, false, id),
        .ge => return compare(ev, b, a, true, id),
        .concat => return concat(ev, a, b, id),
        inline .band, .bor, .bxor, .shl, .shr => |o| return bitwise(ev, o, a, b, id),
        inline .add, .sub, .mul, .div, .idiv, .mod, .pow => |o| {
            if (a.kind == .int and b.kind == .int or a.kind == .float and b.kind == .float) {
                return arith(ev, o, a, b, id);
            }
            const x = value.to_number(&ev.o, a);
            const y = value.to_number(&ev.o, b);
            if (x == null or y == null) return arith_meta(ev, o, a, b, x != null, id);
            return arith(ev, o, x.?, y.?, id);
        },
        .@"and", .@"or", .neg, .not, .len, .bnot => unreachable,
    }
}

fn bitwise(ev: *Eval, comptime op: Op, a: Value, b: Value, id: NodeId) Error!Value {
    const x = to_integer_strict(&ev.o, a);
    const y = to_integer_strict(&ev.o, b);
    if (x == null or y == null) return bitwise_meta(ev, op, a, b, id);
    return value.int_value(switch (op) {
        .band => x.? & y.?,
        .bor => x.? | y.?,
        .bxor => x.? ^ y.?,
        .shl => shift_left(x.?, y.?),
        .shr => shift_right(x.?, y.?),
        else => comptime unreachable,
    });
}

/// A bitwise operand that is no integer: the metamethod, else the error.
fn bitwise_meta(ev: *Eval, op: Op, a: Value, b: Value, id: NodeId) Error!Value {
    @branchHint(.cold);
    const h = meta.bin_mm(ev, meta.op_event(op), a, b);
    if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ a, b });
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    const aok = value.to_number(&ev.o, a) != null;
    const bok = value.to_number(&ev.o, b) != null;
    if (aok and bok) return rt_error(ev, line, "number has no integer representation");
    const culprit = if (aok) b else a;
    const cn = if (aok) c.nodes.items(.data)[id].rhs else c.nodes.items(.data)[id].lhs;
    return origin.type_errorf(ev, line, cn, culprit, "attempt to perform bitwise operation on a {s} value{s}", .{ value.type_name(culprit), try var_info(ev, cn) });
}

/// An arithmetic operand that is no number: the metamethod, else the error.
fn arith_meta(ev: *Eval, op: Op, a: Value, b: Value, xok: bool, id: NodeId) Error!Value {
    @branchHint(.cold);
    const h = meta.bin_mm(ev, meta.op_event(op), a, b);
    if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ a, b });
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    // a string operand: the string metatable's __add (lstrlib.c trymt) raises
    if (a.kind == .string or b.kind == .string) {
        return rt_errorf(ev, line, "attempt to {s} a '{s}' with a '{s}'", .{ string_mm_name(op), value.type_name(a), value.type_name(b) });
    }
    const culprit = if (xok) b else a;
    const cn = if (xok) c.nodes.items(.data)[id].rhs else c.nodes.items(.data)[id].lhs;
    if (culprit.kind == .string) {
        return origin.type_errorf(ev, line, cn, culprit, "attempt to perform arithmetic on a string value{s}", .{try var_info(ev, cn)});
    }
    return origin.type_errorf(ev, line, cn, culprit, "attempt to perform arithmetic on a {s} value{s}", .{ value.type_name(culprit), try var_info(ev, cn) });
}

/// The metamethod name lstrlib.c trymt prints (mtname + 2).
fn string_mm_name(op: Op) []const u8 {
    return switch (op) {
        .add => "add",
        .sub => "sub",
        .mul => "mul",
        .div => "div",
        .mod => "mod",
        .pow => "pow",
        .idiv => "idiv",
        else => "unm",
    };
}

fn arith(ev: *Eval, comptime op: Op, x: Value, y: Value, id: NodeId) Error!Value {
    if (op != .div and op != .pow) {
        if (x.kind == .int and y.kind == .int) {
            const a = x.u.i;
            const b = y.u.i;
            switch (op) {
                .add => return value.int_value(a +% b),
                .sub => return value.int_value(a -% b),
                .mul => return value.int_value(a *% b),
                .idiv => {
                    if (b == 0) return rt_error(ev, ev.cur().nodes.items(.line)[id], "attempt to perform 'n//0'");
                    return value.int_value(int_idiv(a, b));
                },
                .mod => {
                    if (b == 0) return rt_error(ev, ev.cur().nodes.items(.line)[id], "attempt to perform 'n%%0'");
                    return value.int_value(int_mod(a, b));
                },
                else => comptime unreachable,
            }
        }
    }
    const a = value.to_float(x);
    const b = value.to_float(y);
    return value.float_value(switch (op) {
        .add => a + b,
        .sub => a - b,
        .mul => a * b,
        .div => a / b,
        .pow => float_pow(a, b),
        .idiv => @floor(a / b),
        .mod => float_mod(a, b),
        else => comptime unreachable,
    });
}

fn compare(ev: *Eval, a: Value, b: Value, le: bool, id: NodeId) Error!Value {
    const an = a.kind == .int or a.kind == .float;
    const bn = b.kind == .int or b.kind == .float;
    if (an and bn) return value.bool_value(if (le) value.le_num(a, b) else value.lt_num(a, b));
    if (a.kind == .string and b.kind == .string) {
        const order = std.mem.order(u8, value.as_str(&ev.o, a), value.as_str(&ev.o, b));
        return value.bool_value(if (le) order != .gt else order == .lt);
    }
    return compare_meta(ev, a, b, le, id);
}

fn compare_meta(ev: *Eval, a: Value, b: Value, le: bool, id: NodeId) Error!Value {
    @branchHint(.cold);
    const h = meta.bin_mm(ev, if (le) .le else .lt, a, b);
    if (h.kind != .nil) return value.bool_value(value.truthy(try meta.mm_call1(ev, h, &.{ a, b })));
    const line = ev.cur().nodes.items(.line)[id];
    const ta = value.type_name(a);
    const tb = value.type_name(b);
    if (std.mem.eql(u8, ta, tb)) return rt_errorf(ev, line, "attempt to compare two {s} values", .{ta});
    return rt_errorf(ev, line, "attempt to compare {s} with {s}", .{ ta, tb });
}

/// A `..` operand's text: a string in the byte store, or text in `buf` or the arena.
const Part = struct {
    str: ?value.Str = null,
    text: []const u8 = "",

    fn len(p: Part) usize {
        return if (p.str) |s| s.n else p.text.len;
    }
    fn bytes(p: Part, o: *const value.Objects) []const u8 {
        if (p.str) |s| return o.bytes.items[@backingInt(s.id)..][0..s.n];
        return p.text;
    }
};

/// A string or number, a text result's text; null: no text.
fn concat_text(v: Value, buf: *[value.NUMBER_TEXT_MAX]u8) ?Part {
    switch (v.kind) {
        .string => return .{ .str = value.str_of(v) },
        .int => return .{ .text = value.int_text(buf, v.u.i) },
        .float => return .{ .text = value.fmt_float(buf, v.u.f) },
        // A text-tagged or result table comes from tool results: none yet.
        else => {},
    }
    return null;
}

/// a .. b. The two texts go to the byte store at once.
fn concat(ev: *Eval, a: Value, b: Value, id: NodeId) Error!Value {
    var buf_a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var buf_b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const x = concat_text(a, &buf_a);
    const y = concat_text(b, &buf_b);
    if (x == null or y == null) return concat_meta(ev, a, b, x != null, id);
    const n = x.?.len() + y.?.len();
    const o = &ev.o;
    // a text past the byte store's size gives "" (the codemode surface defines it so)
    if (o.bytes.items.len + n > std.math.maxInt(u32)) return value.str_value(.empty);
    o.ensure_bytes(ev.arena, n) catch return value.str_value(.empty);
    // Resolved after the growth: the store may have moved.
    const at: u32 = @intCast(o.bytes.items.len);
    const xs = x.?.bytes(o);
    const ys = y.?.bytes(o);
    o.bytes.appendSliceAssumeCapacity(xs);
    o.bytes.appendSliceAssumeCapacity(ys);
    return value.str_value(.{ .id = @fromBackingInt(at), .n = @intCast(n) });
}

/// A `..` operand with no text: __concat, else the error.
fn concat_meta(ev: *Eval, a: Value, b: Value, xok: bool, id: NodeId) Error!Value {
    @branchHint(.cold);
    const h = meta.bin_mm(ev, .concat, a, b);
    if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ a, b });
    const c = ev.cur();
    const culprit = if (xok) b else a;
    const cn = if (xok) c.nodes.items(.data)[id].rhs else c.nodes.items(.data)[id].lhs;
    return origin.type_errorf(ev, c.nodes.items(.line)[id], cn, culprit, "attempt to concatenate a {s} value{s}", .{ value.type_name(culprit), try var_info(ev, cn) });
}

fn eval_unary(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    const op = c.nodes.items(.op)[id];
    const x = try eval_expr(ev, c.nodes.items(.data)[id].lhs);
    return unary_op(ev, op, x, id);
}

/// A unary operator's value; id is the unary node.
fn unary_op(ev: *Eval, op: Op, x: Value, id: NodeId) Error!Value {
    switch (op) {
        .not => return value.bool_value(!value.truthy(x)),
        .len => switch (x.kind) {
            .string => return value.int_value(x.n),
            .table => {
                const mt = ev.o.tables.items(.mt)[@backingInt(x.u.t)];
                if (mt != .none) {
                    const h = value.raw_get_str(&ev.o, mt, "__len");
                    if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ x, x });
                }
                return value.int_value(value.raw_len(&ev.o, x.u.t));
            },
            else => return unary_meta(ev, op, x, id),
        },
        .neg => {
            if (x.kind == .int) return value.int_value(0 -% x.u.i);
            if (x.kind == .float) return value.float_value(-x.u.f);
            const n = value.to_number(&ev.o, x) orelse return unary_meta(ev, op, x, id);
            if (n.kind == .int) return value.int_value(0 -% n.u.i);
            return value.float_value(-n.u.f);
        },
        .bnot => {
            const n = to_integer_strict(&ev.o, x) orelse return unary_meta(ev, op, x, id);
            return value.int_value(~n);
        },
        else => {
            @branchHint(.cold);
            return rt_error(ev, ev.cur().nodes.items(.line)[id], "native engine: unsupported operator");
        },
    }
}

/// An operand the operator does not take: __unm (a table) or __bnot, else the error.
fn unary_meta(ev: *Eval, op: Op, x: Value, id: NodeId) Error!Value {
    @branchHint(.cold);
    if ((op == .neg and x.kind == .table) or op == .bnot) {
        const h = meta.metamethod(ev, x, meta.op_event(op));
        if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ x, x });
    }
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    const a = c.nodes.items(.data)[id].lhs;
    switch (op) {
        .len => return origin.type_errorf(ev, line, a, x, "attempt to get length of a {s} value{s}", .{ value.type_name(x), try var_info(ev, a) }),
        .neg => {
            if (x.kind == .string) return rt_error(ev, line, "attempt to unm a 'string' with a 'string'");
            return origin.type_errorf(ev, line, a, x, "attempt to perform arithmetic on a {s} value{s}", .{ value.type_name(x), try var_info(ev, a) });
        },
        .bnot => {
            if (value.to_number(&ev.o, x) != null) return rt_error(ev, line, "number has no integer representation");
            return rt_errorf(ev, line, "attempt to perform bitwise operation on a {s} value{s}", .{ value.type_name(x), try var_info(ev, a) });
        },
        else => unreachable,
    }
}

// ---- statements

/// A normal end (its end, break, return, goto out) closes
/// the `<close>` values the block declared (close.zig).
pub fn exec_block(ev: *Eval, b: NodeId) Error!Flow {
    const base = ev.cs.tbc.items.len;
    const c = ev.cur();
    const list = eval_ast.kids(c, eval_ast.field(c, b, .list));
    const lines = c.nodes.items(.line);
    var i: usize = 0;
    while (i < list.len) : (i += 1) {
        const f = try exec_stmt(ev, list[i]);
        if (f == .normal) continue;
        // goto (manual §3.3.4): a label of this block, else the enclosing one's
        if (f == .goto) {
            if (label_at(ev, list, ev.jump)) |j| {
                try tick(ev, lines[list[i]]);
                // a backward goto leaves the scope of the <close> locals declared after the label
                if (j < i and ev.cs.tbc.items.len > base) try close.tbc_goto(ev, list, j, i);
                i = j;
                continue;
            }
        }
        if (ev.cs.tbc.items.len > base) {
            @branchHint(.unlikely);
            const jump = ev.jump; // a __close may run gotos of its own
            const flow = try close.tbc_leave(ev, base, f);
            ev.jump = jump;
            return flow;
        }
        return f;
    }
    if (ev.cs.tbc.items.len > base) {
        @branchHint(.unlikely);
        return close.tbc_leave(ev, base, .normal);
    }
    return .normal;
}

/// The index of the label statement name in a block's statements.
fn label_at(ev: *const Eval, list: []const NodeId, name: ast.NameId) ?usize {
    const c = ev.cur();
    const kinds = c.nodes.items(.kind);
    const datas = c.nodes.items(.data);
    for (list, 0..) |s, i| {
        if (kinds[s] == .label and datas[s].rhs == name) return i;
    }
    return null;
}

fn assign_target(ev: *Eval, t: NodeId, v: Value) Error!void {
    const ci = @backingInt(ev.code);
    const c = ev.cur();
    switch (c.nodes.items(.kind)[t]) {
        .local => return set_local(ev, eval_ast.var_of(c, @intCast(c.nodes.items(.data)[t].lhs)), v, false),
        .upvalue => {
            const cell = upvals(ev)[@intCast(c.nodes.items(.data)[t].lhs)];
            ev.o.cells.items[@backingInt(cell)] = v;
            if (c.nodes.items(.data)[t].rhs == c.name_env) ev.codes.items[ci].env_moved = true;
        },
        .global => {
            if (c.nodes.items(.data)[t].lhs != 0 or c.env_moved or ev.o.tables.items(.mt)[@backingInt(ev.globals)] != .none) {
                return env_set(ev, t, v);
            }
            try value.raw_set_key(&ev.o, ev.arena, ev.globals, eval_ast.name_key(c, c.nodes.items(.data)[t].rhs), v);
        },
        else => {
            @branchHint(.cold);
            return rt_error(ev, c.nodes.items(.line)[t], "native engine: unsupported assignment target");
        },
    }
}

/// The table and key of an assignment target `t[k]`.
const Place = struct { t: Value = NIL, k: Value = NIL };

fn exec_stmt(ev: *Eval, id: NodeId) Error!Flow {
    const c = ev.cur();
    const kind = c.nodes.items(.kind)[id];
    const line = c.nodes.items(.line)[id];
    ev.cs.line = line;
    // The statement's value lists; a return's values stay above the top (vals_push).
    const mark = ev.cs.vtop;
    defer ev.cs.vtop = mark;
    switch (kind) {
        .local_decl => {
            const vars = c.tree.vars.items;
            const ids = eval_ast.kids(c, eval_ast.field(c, id, .vars));
            const vals = try eval_list(ev, eval_ast.kids(c, eval_ast.field(c, id, .list)));
            for (ids, 0..) |v, i| {
                const lv = &vars[v];
                const x = if (i < vals.len) vals[i] else NIL;
                try set_local(ev, lv, x, true);
                if (lv.attrib == .close) try close.tbc_push(ev, x, eval_ast.name_text(c, lv.name), line);
            }
        },
        .local_function => {
            const v = eval_ast.var_of(c, eval_ast.kids(c, eval_ast.field(c, id, .vars))[0]);
            try set_local(ev, v, NIL, true);
            try set_local(ev, v, try make_closure(ev, @intCast(c.nodes.items(.data)[id].lhs)), false);
        },
        .assign => try exec_assign(ev, id),
        .call_stmt => _ = try eval_call(ev, c.nodes.items(.data)[id].lhs, false),
        .do_stmt => return exec_block(ev, c.nodes.items(.data)[id].lhs),
        .while_stmt => {
            const cond = c.nodes.items(.data)[id].lhs;
            const body = c.nodes.items(.data)[id].rhs;
            // A Lua loop: bounded by the script, the memory bound (tick) and nothing else.
            while (true) {
                if (!value.truthy(try eval_expr(ev, cond))) break;
                const f = try exec_block(ev, body);
                if (f == .brk) break;
                if (f != .normal) return f;
                try tick(ev, line);
            }
        },
        .repeat_stmt => {
            const cond = c.nodes.items(.data)[id].lhs;
            const body = c.nodes.items(.data)[id].rhs;
            while (true) {
                const f = try exec_block(ev, body);
                if (f == .brk) break;
                if (f != .normal) return f;
                if (value.truthy(try eval_expr(ev, cond))) break;
                try tick(ev, line);
            }
        },
        .if_stmt => {
            const blocks = eval_ast.kids(c, eval_ast.field(c, id, .list2));
            const else_block = eval_ast.field(c, id, .d);
            for (eval_ast.kids(c, eval_ast.field(c, id, .list)), 0..) |cond, i| {
                if (value.truthy(try eval_expr(ev, cond))) return exec_block(ev, blocks[i]);
            }
            if (else_block != 0) return exec_block(ev, else_block);
        },
        .num_for => return exec_num_for(ev, id),
        .gen_for => return exec_gen_for(ev, id),
        .return_stmt => {
            const list = eval_ast.kids(c, eval_ast.field(c, id, .list));
            const kinds = c.nodes.items(.kind);
            if (list.len == 1 and (kinds[list[0]] == .call or kinds[list[0]] == .method_call)) {
                ev.ret = try eval_call(ev, list[0], true);
            } else {
                ev.ret = try eval_list(ev, list);
            }
            return .ret;
        },
        .break_stmt => return .brk,
        .goto_stmt => {
            ev.jump = c.nodes.items(.data)[id].rhs;
            return .goto;
        },
        .label => {},
        else => {
            @branchHint(.cold);
            ev.unsupported = true;
            return rt_error(ev, line, "native engine: unsupported statement");
        },
    }
    return .normal;
}

/// Lua evaluates the table and key expressions of the targets, then the values, then assigns
/// from the last target to the first.
fn exec_assign(ev: *Eval, id: NodeId) Error!void {
    const c = ev.cur();
    const targets = eval_ast.kids(c, eval_ast.field(c, id, .list2));
    const kinds = c.nodes.items(.kind);
    const datas = c.nodes.items(.data);
    const lines = c.nodes.items(.line);
    const list = eval_ast.kids(c, eval_ast.field(c, id, .list));
    if (targets.len == 1 and list.len == 1) {
        // one target, one expression: the same order with no list (eval_expr keeps a call's
        // first value)
        const t = targets[0];
        var place: Place = .{};
        if (kinds[t] == .index) {
            place.t = try eval_expr(ev, datas[t].lhs);
            place.k = try eval_expr(ev, datas[t].rhs);
        }
        const v = try eval_expr(ev, list[0]);
        if (kinds[t] == .index) {
            const site: Site = .{ .line = lines[t], .a = datas[t].lhs };
            const b = datas[t].rhs;
            if (kinds[b] == .string) return set_key(ev, place.t, eval_ast.str_key(c, @intCast(c.nodes.items(.data)[b].lhs)), v, site);
            return set_index(ev, place.t, place.k, v, site);
        }
        return assign_target(ev, t, v);
    }
    // The places (table, key) and the values are on the value stack: exec_stmt sets it back.
    const places = try vals_push(ev, 2 * targets.len);
    for (targets, 0..) |t, i| {
        places[2 * i] = NIL;
        places[2 * i + 1] = NIL;
        if (kinds[t] == .index) {
            places[2 * i] = try eval_expr(ev, datas[t].lhs);
            places[2 * i + 1] = try eval_expr(ev, datas[t].rhs);
        }
    }
    const vals = try eval_list(ev, list);
    var i = targets.len;
    while (i > 0) {
        i -= 1;
        const t = targets[i];
        const v = if (i < vals.len) vals[i] else NIL;
        if (kinds[t] == .index) {
            try set_index(ev, places[2 * i], places[2 * i + 1], v, .{ .line = lines[t], .a = datas[t].lhs });
        } else {
            try assign_target(ev, t, v);
        }
    }
}

/// lvm.c forprep: luaV_tonumber_ also takes a numeric string (manual §3.3.5).
fn for_number(ev: *Eval, v: Value, what: []const u8, line: i32) Error!Value {
    if (value.to_number(&ev.o, v)) |x| return x;
    return rt_errorf(ev, line, "'for' {s} must be a number", .{what});
}

/// Lua 5.4's iteration count for integers, the float loop
/// else.
fn exec_num_for(ev: *Eval, id: NodeId) Error!Flow {
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    const body = eval_ast.field(c, id, .d);
    const step_id = eval_ast.field(c, id, .c);
    const v = eval_ast.var_of(c, eval_ast.kids(c, eval_ast.field(c, id, .vars))[0]);
    const a = try eval_expr(ev, c.nodes.items(.data)[id].lhs);
    const b = try eval_expr(ev, eval_ast.field(c, id, .b));
    const step = if (step_id != 0) try eval_expr(ev, step_id) else value.int_value(1);
    const init = try for_number(ev, a, "initial value", line);
    const limit = try for_number(ev, b, "limit", line);
    const st = try for_number(ev, step, "step", line);
    if (init.kind == .int and st.kind == .int) {
        if (st.u.i == 0) return rt_error(ev, line, "'for' step is zero");
        const si = st.u.i;
        var count = for_count(init.u.i, limit, si) orelse return .normal;
        var i = init.u.i;
        // Bounded by count (at most 2^64 - 1 iterations).
        while (true) {
            try set_local(ev, v, value.int_value(i), true);
            const f = try exec_block(ev, body);
            if (f == .brk) break;
            if (f != .normal) return f;
            try tick(ev, line);
            if (count == 0) break;
            count -= 1;
            i +%= si;
        }
        return .normal;
    }
    const fi = value.to_float(init);
    const fl = value.to_float(limit);
    const fs = value.to_float(st);
    if (fs == 0) return rt_error(ev, line, "'for' step is zero");
    var x = fi;
    while ((fs > 0 and x <= fl) or (fs < 0 and x >= fl)) : (x += fs) {
        try set_local(ev, v, value.float_value(x), true);
        const f = try exec_block(ev, body);
        if (f == .brk) break;
        if (f != .normal) return f;
        try tick(ev, line);
    }
    return .normal;
}

/// The iterations after the first of an integer for loop: the limit as an integer (forlimit),
/// then the count (forprep). Null: the loop does not run.
fn for_count(init: i64, limit: Value, si: i64) ?u64 {
    assert(si != 0);
    var lim: i64 = 0;
    if (limit.kind == .int) {
        lim = limit.u.i;
    } else {
        const f = limit.u.f;
        if (std.math.isNan(f)) return null;
        if (si > 0) {
            const fl = @floor(f);
            if (fl >= value.TWO_63) {
                lim = std.math.maxInt(i64);
            } else if (fl < -value.TWO_63) {
                return null;
            } else {
                lim = @intFromFloat(fl);
            }
        } else {
            const cl = @ceil(f);
            if (cl < -value.TWO_63) {
                lim = std.math.minInt(i64);
            } else if (cl >= value.TWO_63) {
                return null;
            } else {
                lim = @intFromFloat(cl);
            }
        }
    }
    if ((si > 0 and init > lim) or (si < 0 and init < lim)) return null;
    if (si > 0) return (@as(u64, @bitCast(lim)) -% @as(u64, @bitCast(init))) / @as(u64, @intCast(si));
    return (@as(u64, @bitCast(init)) -% @as(u64, @bitCast(lim))) / (@as(u64, @intCast(-(si + 1))) + 1);
}

/// The loop's closing value (its fourth) closes when the
/// loop ends (close.zig).
fn exec_gen_for(ev: *Eval, id: NodeId) Error!Flow {
    const base = ev.cs.tbc.items.len;
    const f = try gen_for_loop(ev, id);
    if (ev.cs.tbc.items.len > base) return close.tbc_leave(ev, base, f);
    return f;
}

fn gen_for_loop(ev: *Eval, id: NodeId) Error!Flow {
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    const body = eval_ast.field(c, id, .d);
    const vars = c.tree.vars.items;
    const ids = eval_ast.kids(c, eval_ast.field(c, id, .vars));
    const vals = try eval_list(ev, eval_ast.kids(c, eval_ast.field(c, id, .list)));
    const f = if (vals.len > 0) vals[0] else NIL;
    const st = if (vals.len > 1) vals[1] else NIL;
    var ctrl = if (vals.len > 2) vals[2] else NIL;
    if (vals.len > close.FOR_CLOSING) try close.tbc_push(ev, vals[close.FOR_CLOSING], "(for state)", line);
    const args = try vals_push(ev, 2);
    // A Lua loop: it ends when the iterator gives nil.
    while (true) {
        ev.cs.line = line;
        args[0] = st;
        args[1] = ctrl;
        var fid: FuncId = undefined;
        var a: []const Value = args;
        if (f.kind == .function) {
            fid = f.u.func;
        } else {
            const t = try meta.call_target(ev, f, args) orelse
                return rt_errorf(ev, line, "attempt to call a {s} value (for iterator 'for iterator')", .{value.type_name(f)});
            fid = t.f;
            a = t.args;
        }
        ev.lua_call = true;
        const out = try call_function_named(ev, fid, a, "for iterator");
        const first = if (out.len > 0) out[0] else NIL;
        if (first.kind == .nil) break;
        ctrl = first;
        for (ids, 0..) |v, i| try set_local(ev, &vars[v], if (i < out.len) out[i] else NIL, true);
        const flow = try exec_block(ev, body);
        if (flow == .brk) break;
        if (flow != .normal) return flow;
        try tick(ev, line);
    }
    return .normal;
}

/// The main chunk's statements in order. Futures, the
/// executed record and kept errors are Out.
pub fn exec_chunk(ev: *Eval, f: FuncId) Error![]const Value {
    const fi = @backingInt(f);
    const saved = ev.code;
    ev.code = ev.o.funcs.items(.code)[fi];
    defer ev.code = saved;
    const c = ev.cur();
    const p = eval_ast.proto_of(c, ev.o.funcs.items(.proto)[fi]);
    const list = eval_ast.kids(c, eval_ast.field(c, p.body, .list));
    const lines = c.nodes.items(.line);
    const nslots: u32 = @intCast(p.nslots);
    const pid = ev.o.funcs.items(.proto)[fi];
    const code_ir: ir.Fn = if (pid < c.fns.len) c.fns[pid] else .{};
    const nregs = if (code_ir.lowered()) code_ir.nregs else nslots;
    try push_frame(ev, .{ .func = f, .nslots = nregs, .line = 0 }, &.{});
    defer pop_frame(ev);
    const start = ev.resume_from;
    const given = ev.resume_slots;
    ev.resume_from = 0;
    ev.resume_slots = &.{};
    assert(given.len <= nslots);
    assert(start <= list.len);
    @memcpy(ev.cs.slots.items[ev.cs.base..][0..given.len], given);
    // The run's end closes the <close> values left, with the error when it failed.
    const run = if (code_ir.lowered())
        chunk_ir(ev, code_ir, start)
    else
        chunk_from(ev, list, lines, start, ev.cs.tbc.items.len);
    const r = run catch |e| {
        // Only the main frame is left after an error: its slots are the chunk's locals.
        if (ev.keep and e == error.LuaError and ev.cs.frames.len == 1) {
            ev.kept_slots = try ev.arena.dupe(Value, ev.cs.slots.items[ev.cs.base..][0..nslots]);
        }
        if (e != error.LuaError or ev.unsupported) return e;
        return close.tbc_end(ev, &.{}, true);
    };
    return close.tbc_end(ev, r orelse &.{}, false);
}

/// The lowered main chunk from its statement `start`: its returned values.
fn chunk_ir(ev: *Eval, f: ir.Fn, start: usize) Error!?[]const Value {
    if (start >= f.top_pcs.len) return null;
    // a streamed batch's instructions run to their end
    const out = try run_ir(ev, f, f.top_pcs[start], true) orelse return null;
    // the values may be above the value stack's top: the run's end calls Lua again
    return try ev.arena.dupe(Value, out);
}

/// The main chunk's statements from `start`: its returned values, or null at the end of `list`.
/// `tbase`: the `<close>` values before the chunk.
fn chunk_from(ev: *Eval, list: []const NodeId, lines: []const i32, start: usize, tbase: usize) Error!?[]const Value {
    var i: usize = start;
    while (i < list.len) : (i += 1) {
        ev.stmt_index = @intCast(i);
        ev.stmt_line = @intCast(@max(lines[list[i]], 0));
        if (ev.on_stmt) |on_stmt| try on_stmt(ev);
        switch (try exec_stmt(ev, list[i])) {
            .normal => {},
            .goto => {
                // a label of the chunk's block (the parser checked it exists)
                const j = label_at(ev, list, ev.jump) orelse unreachable;
                try tick(ev, lines[list[i]]);
                // a backward goto leaves the scope of the <close> locals declared after the label
                if (j < i and ev.cs.tbc.items.len > tbase) try close.tbc_goto(ev, list, j, i);
                i = j;
            },
            // a break outside a loop does not compile on the VM
            .brk => {},
            // the values may be above the value stack's top: the run's end calls Lua again
            .ret => return try ev.arena.dupe(Value, ev.ret),
        }
    }
    return null;
}

/// A main chunk that grows while it runs (engine.zig `run_streamed`): `stream_open` pushes its
/// frame, each `stream_run` runs the new statements, `stream_close` or `stream_fail` ends it as
/// `exec_chunk` does. Between two runs no other frame is on the main stack, so the frame grows
/// in place and the locals of the earlier statements stay.
pub fn stream_open(ev: *Eval, f: FuncId) Error!void {
    assert(ev.cs.top == .none);
    assert(ev.cs.tbc.items.len == 0);
    ev.code = ev.o.funcs.items(.code)[@backingInt(f)];
    try push_frame(ev, .{ .func = f, .nslots = 0, .line = 0 }, &.{});
}

/// Runs `list[start..]` with the frame grown to `nslots` locals: the chunk's returned values, or
/// null at the end of `list`. `code_ir`: the chunk's IR with the batch (ir.zig `Stream`); null:
/// the batch runs on the tree.
pub fn stream_run(ev: *Eval, list: []const NodeId, start: usize, nslots: u32, code_ir: ?ir.Fn) Error!?[]const Value {
    const cs = &ev.cs;
    assert(cs.frames.len == 1);
    const have = cs.frames.items(.nslots)[0];
    assert(cs.slots.items.len == cs.base + have);
    const want = @max(have, nslots, if (code_ir) |f| f.nregs else 0);
    try grow.list_unused(Value, &cs.slots, ev.arena, want - have);
    @memset(cs.slots.addManyAsSliceAssumeCapacity(want - have), NIL);
    cs.frames.items(.nslots)[0] = want;
    if (code_ir) |f| return chunk_ir(ev, f, start);
    return chunk_from(ev, list, ev.cur().nodes.items(.line), start, 0);
}

/// Moves the main chunk's local in `slot` from a plain value to a new cell: a function of a
/// later batch captures a local that an earlier batch set.
pub fn stream_capture(ev: *Eval, slot: u32) Error!void {
    const cs = &ev.cs;
    assert(cs.frames.len == 1);
    assert(slot < cs.frames.items(.nslots)[0]);
    const at = cs.base + slot;
    const id = try new_cell(ev, cs.slots.items[at]);
    cs.slots.items[at] = .{ .kind = .nil, .u = .{ .cell = id } };
}

/// The end of a streamed chunk that returned `ret` (or ran to its end).
pub fn stream_close(ev: *Eval, ret: []const Value) Error![]const Value {
    defer pop_frame(ev);
    return close.tbc_end(ev, ret, false);
}

/// The end of a streamed chunk that failed with `ev.err`: the `<close>` values left get it.
pub fn stream_fail(ev: *Eval) Error!void {
    defer pop_frame(ev);
    _ = try close.tbc_end(ev, &.{}, true);
    return error.LuaError;
}

// ---- the IR (ir.zig)

/// The running frame's registers (its slots). Read again after anything that can call: a
/// call grows the slot array.
inline fn regs_of(ev: *Eval) []Value {
    return ev.cs.slots.items[ev.cs.base..];
}

inline fn site_at(lines: []const i32, datas: []const ast.Data, src: NodeId) Site {
    return .{ .line = lines[src], .a = datas[src].lhs };
}

/// Runs the running frame's function from its IR at `start`: its returned values, valid until
/// the next push of the value stack, or null at the end of the instructions (a streamed batch's
/// end). `chunk`: the main chunk's run (`exec_chunk`, `stream_run`).
fn run_ir(ev: *Eval, f: ir.Fn, start: u32, chunk: bool) Error!?[]const Value {
    const cs = &ev.cs;
    const entry_vtop = cs.vtop;
    defer cs.vtop = entry_vtop;
    // The tree does not grow while a function runs (a streamed batch grows it between runs).
    const nodes = ev.cur().nodes;
    const lines = nodes.items(.line);
    const datas = nodes.items(.data);
    var pc: u32 = start;
    // Bounded by the script: each backward jump ticks (loop, for_loop, the calls).
    while (pc < f.tags.len) {
        const a = f.a[pc];
        const b = f.b[pc];
        const c = f.c[pc];
        const src = f.src[pc];
        const tag = f.tags[pc];
        pc += 1;
        const r = regs_of(ev);
        switch (tag) {
            .nil => @memset(r[a..][0..b], NIL),
            .true => r[a] = value.TRUE,
            .false => r[a] = value.FALSE,
            .konst => r[a] = f.consts[b],
            .vararg_n => {
                const va = varargs(ev);
                for (r[a..][0..b], 0..) |*x, i| x.* = if (i < va.len) va[i] else NIL;
            },
            .vararg_open => ev.open = varargs(ev),
            .closure => {
                const v = try make_closure(ev, b);
                regs_of(ev)[a] = v;
            },
            .move => r[a] = r[b],
            .get_var => r[a] = get_local(ev, eval_ast.var_of(ev.cur(), b)),
            .get_upval => r[a] = ev.o.cells.items[@backingInt(upvals(ev)[b])],
            .get_global => {
                const v = try eval_global(ev, src);
                regs_of(ev)[a] = v;
            },
            .get_field => {
                const v = try index_key(ev, r[b], eval_ast.str_key(ev.cur(), c), site_at(lines, datas, src));
                regs_of(ev)[a] = v;
            },
            .get_index => {
                const v = try index_value(ev, r[b], r[c], site_at(lines, datas, src));
                regs_of(ev)[a] = v;
            },
            .new_table => {
                const t = try value.new_table(&ev.o, ev.arena, b, .none);
                regs_of(ev)[a] = value.table_value(t);
            },
            .init_field => try value.raw_set_key(&ev.o, ev.arena, r[a].u.t, eval_ast.str_key(ev.cur(), b), r[c]),
            .init_index => {
                const k = r[b];
                if (k.kind == .nil) return rt_error(ev, lines[src], "table index is nil");
                if (k.kind == .float and std.math.isNan(k.u.f)) return rt_error(ev, lines[src], "table index is NaN");
                try value.raw_set(&ev.o, ev.arena, r[a].u.t, k, r[c]);
            },
            .init_pos => try value.raw_set(&ev.o, ev.arena, r[a].u.t, value.int_value(c), r[b]),
            .init_list => for (ev.open, 0..) |x, i| {
                const pos = @as(i64, b) + @as(i64, @intCast(i)) + 1;
                try value.raw_set(&ev.o, ev.arena, r[a].u.t, value.int_value(pos), x);
            },
            .self => {
                const v = try index_key(ev, r[a + 1], eval_ast.name_key(ev.cur(), b), site_at(lines, datas, src));
                regs_of(ev)[a] = v;
            },
            .call => try ir_call(ev, a, b, c, src, lines[src]),
            .ret => {
                ev.ret = try ir_values(ev, a, b);
                if (c != 0) {
                    // the `<close>` values of the blocks it leaves, innermost first
                    for (f.extra[c + 1 ..][0..f.extra[c]]) |m| {
                        if (chunk and m == f.chunk_mark) continue;
                        const base: usize = @intCast(regs_of(ev)[m].u.i);
                        if (cs.tbc.items.len > base) _ = try close.tbc_leave(ev, base, .ret);
                    }
                }
                return ev.ret;
            },
            inline .add, .sub, .mul, .div, .idiv, .mod, .pow, .concat, .eq, .ne, .lt, .le, .gt, .ge, .band, .bor, .bxor, .shl, .shr => |t| {
                const v = try binary_op(ev, @field(Op, @tagName(t)), r[b], r[c], src);
                regs_of(ev)[a] = v;
            },
            inline .neg, .not, .len, .bnot => |t| {
                const v = try unary_op(ev, @field(Op, @tagName(t)), r[b], src);
                regs_of(ev)[a] = v;
            },
            .jump => pc = a,
            .jump_if => if (value.truthy(r[a])) {
                pc = b;
            },
            .jump_if_not => if (!value.truthy(r[a])) {
                pc = b;
            },
            .loop => {
                try tick(ev, lines[src]);
                pc = a;
            },
            .bind => try set_local(ev, eval_ast.var_of(ev.cur(), a), r[b], c == 0),
            .assign => try assign_target(ev, src, r[a]),
            .set_field => try set_key(ev, r[a], eval_ast.str_key(ev.cur(), b), r[c], site_at(lines, datas, src)),
            .set_index => try set_index(ev, r[a], r[b], r[c], site_at(lines, datas, src)),
            .for_prep => if (!try for_prep(ev, r[a..][0..3], lines[src])) {
                pc = b;
            },
            .for_loop => {
                try tick(ev, lines[src]);
                if (for_next(regs_of(ev)[a..][0..3])) pc = b;
            },
            .gfor_call => if (!try gfor_call(ev, a, b, lines[src])) {
                pc = c;
            },
            .tbc => {
                const name = if (b == 0) "(for state)" else eval_ast.name_text(ev.cur(), eval_ast.var_of(ev.cur(), b).name);
                try close.tbc_push(ev, r[a], name, lines[src]);
            },
            .get_env => {
                const key = eval_ast.name_value(ev.cur(), datas[src].rhs);
                const v = try index_value(ev, r[b], key, site_at(lines, datas, src));
                regs_of(ev)[a] = v;
            },
            .set_env => try set_index(ev, r[a], eval_ast.name_value(ev.cur(), datas[src].rhs), r[b], site_at(lines, datas, src)),
            .tick => try tick(ev, lines[src]),
            .mark => r[a] = value.int_value(@intCast(cs.tbc.items.len)),
            .close => if (!chunk or a != f.chunk_mark) {
                // A resumed chunk starts past the marks of its earlier labels; its `<close>`
                // list starts empty, so such a mark is 0.
                const base: usize = if (r[a].kind == .int) @intCast(r[a].u.i) else 0;
                if (cs.tbc.items.len > base) _ = try close.tbc_leave(ev, base, .normal);
            },
            .line => cs.line = lines[src],
            .top => if (chunk) {
                ev.stmt_index = a;
                ev.stmt_line = @intCast(@max(lines[src], 0));
                if (ev.on_stmt) |on_stmt| try on_stmt(ev);
            },
            .close_vars => {
                var n: usize = 0;
                for (f.extra[b + 1 ..][0..f.extra[b]]) |v| {
                    if (value.truthy(get_local(ev, eval_ast.var_of(ev.cur(), v)))) n += 1;
                }
                try close.tbc_close_last(ev, n);
            },
        }
    }
    return null;
}

/// A call instruction: the function in R[a], the arguments after it and the open list.
fn ir_call(ev: *Eval, a: u32, b: u32, want: u32, src: NodeId, line: i32) Error!void {
    const cs = &ev.cs;
    const n = b & ir.COUNT_MASK;
    const rest: []const Value = if (b & ir.ARGS_OPEN != 0) ev.open else &.{};
    const mark = cs.vtop;
    defer cs.vtop = mark;
    var args: []const Value = &.{};
    if (n + rest.len > 0) {
        const out = try vals_push(ev, n + rest.len);
        // rest may be a call's results above the top: @memmove takes the overlap
        @memmove(out[n..], rest);
        @memcpy(out[0..n], regs_of(ev)[a + 1 ..][0..n]);
        args = out;
    }
    const fv = regs_of(ev)[a];
    if (cs.top != .none) cs.line = line;
    var f: FuncId = undefined;
    if (fv.kind == .function) {
        f = fv.u.func;
    } else {
        const t = try meta.call_target(ev, fv, args) orelse return call_error(ev, src, fv);
        f = t.f;
        args = t.args;
    }
    try tick(ev, line);
    ev.lua_call = true;
    ev.call_site = src;
    ev.tail_call = b & ir.CALL_TAIL != 0;
    const out = try call_function(ev, f, args);
    if (want == ir.OPEN) {
        ev.open = out;
        return;
    }
    for (regs_of(ev)[a..][0..want], 0..) |*x, i| x.* = if (i < out.len) out[i] else NIL;
}

/// A return's values: R[a ..] then the open list, on the value stack above its top.
fn ir_values(ev: *Eval, a: u32, b: u32) Error![]const Value {
    if (b & ir.RET_DIRECT != 0) return ev.open;
    const n = b & ir.COUNT_MASK;
    const rest: []const Value = if (b & ir.RET_OPEN != 0) ev.open else &.{};
    if (n + rest.len == 0) return &.{};
    const mark = ev.cs.vtop;
    defer ev.cs.vtop = mark;
    const out = try vals_push(ev, n + rest.len);
    @memmove(out[n..], rest);
    @memcpy(out[0..n], regs_of(ev)[a..][0..n]);
    return out;
}

/// lvm.c forprep on r (start, limit, step): false when the loop does not run. An integer loop
/// keeps the count of the iterations left in r[1].
fn for_prep(ev: *Eval, r: []Value, line: i32) Error!bool {
    const init = try for_number(ev, r[0], "initial value", line);
    const limit = try for_number(ev, r[1], "limit", line);
    const st = try for_number(ev, r[2], "step", line);
    if (init.kind == .int and st.kind == .int) {
        if (st.u.i == 0) return rt_error(ev, line, "'for' step is zero");
        const count = for_count(init.u.i, limit, st.u.i) orelse return false;
        r[0] = init;
        r[1] = value.int_value(@bitCast(count));
        r[2] = st;
        return true;
    }
    const fi = value.to_float(init);
    const fl = value.to_float(limit);
    const fs = value.to_float(st);
    if (fs == 0) return rt_error(ev, line, "'for' step is zero");
    if (!((fs > 0 and fi <= fl) or (fs < 0 and fi >= fl))) return false;
    r[0] = value.float_value(fi);
    r[1] = value.float_value(fl);
    r[2] = value.float_value(fs);
    return true;
}

/// The next iteration of a numeric for: false at its end.
fn for_next(r: []Value) bool {
    if (r[2].kind == .int) {
        const count: u64 = @bitCast(r[1].u.i);
        if (count == 0) return false;
        r[1] = value.int_value(@bitCast(count - 1));
        r[0] = value.int_value(r[0].u.i +% r[2].u.i);
        return true;
    }
    const x = r[0].u.f + r[2].u.f;
    const fl = r[1].u.f;
    const fs = r[2].u.f;
    r[0] = value.float_value(x);
    return (fs > 0 and x <= fl) or (fs < 0 and x >= fl);
}

/// One call of a generic for's function at R[a]: false when its first result is nil, else the
/// control value and the nvars results from R[a+4] are set.
fn gfor_call(ev: *Eval, a: u32, nvars: u32, line: i32) Error!bool {
    const cs = &ev.cs;
    cs.line = line;
    const mark = cs.vtop;
    defer cs.vtop = mark;
    const args = try vals_push(ev, 2);
    const r = regs_of(ev);
    args[0] = r[a + 1];
    args[1] = r[a + 2];
    const f = r[a];
    var fid: FuncId = undefined;
    var call_args: []const Value = args;
    if (f.kind == .function) {
        fid = f.u.func;
    } else {
        const t = try meta.call_target(ev, f, args) orelse
            return rt_errorf(ev, line, "attempt to call a {s} value (for iterator 'for iterator')", .{value.type_name(f)});
        fid = t.f;
        call_args = t.args;
    }
    ev.lua_call = true;
    const out = try call_function_named(ev, fid, call_args, "for iterator");
    const first = if (out.len > 0) out[0] else NIL;
    if (first.kind == .nil) return false;
    const after = regs_of(ev);
    after[a + 2] = first;
    for (after[a + 4 ..][0..nvars], 0..) |*x, i| x.* = if (i < out.len) out[i] else NIL;
    return true;
}

// ---- arith helpers

/// x << y: a shift of 64 bits or more gives 0; a negative y shifts right.
pub fn shift_left(x: i64, y: i64) i64 {
    if (y <= -64 or y >= 64) return 0; // Bits in a Lua integer.
    const u: u64 = @bitCast(x);
    if (y >= 0) return @bitCast(u << @intCast(y));
    return @bitCast(u >> @intCast(-y));
}

/// x >> y: a shift left by -y (min i64 as max i64).
pub fn shift_right(x: i64, y: i64) i64 {
    return shift_left(x, if (y == std.math.minInt(i64)) std.math.maxInt(i64) else -y);
}

/// A number (or a numeric string) with an exact integer value.
pub fn to_integer_strict(o: *const value.Objects, v: Value) ?i64 {
    const x = value.to_number(o, v) orelse return null;
    if (x.kind == .int) return x.u.i;
    return value.float_int(x.u.f);
}

/// Floor division of integers, as arith's IDiv case; b != 0.
pub inline fn int_idiv(a: i64, b: i64) i64 {
    assert(b != 0);
    if (b == -1) return 0 -% a;
    var q = @divTrunc(a, b);
    if (@rem(a, b) != 0 and ((a < 0) != (b < 0))) q -= 1;
    return q;
}

/// Floor modulo of integers, as arith's Mod case; b != 0.
pub inline fn int_mod(a: i64, b: i64) i64 {
    assert(b != 0);
    if (b == -1) return 0;
    var r = @rem(a, b);
    if (r != 0 and ((r < 0) != (b < 0))) r += b;
    return r;
}

/// Float modulo as arith: fmod, then the sign rule, then the infinite
/// divisor rule.
pub fn float_mod(a: f64, b: f64) f64 {
    var m = @rem(a, b);
    const b_inf = std.math.isInf(b);
    if (m != 0 and ((m > 0) != (b > 0)) and !b_inf) m += b;
    if (b_inf and !std.math.isNan(a) and !std.math.isInf(a)) {
        if ((a >= 0) != (b > 0) and a != 0) m = b;
    }
    return m;
}

/// a ^ b as arith: a * a for b == 2, else the C library's pow (as lvm.c luai_numpow).
pub inline fn float_pow(a: f64, b: f64) f64 {
    if (b == 2) return a * a;
    return pow(a, b);
}

// ---- tests

const testing = std.testing;

test "integer and float arithmetic rules" {
    try testing.expectEqual(@as(i64, -4), int_idiv(7, -2));
    try testing.expectEqual(@as(i64, -1), int_mod(7, -2));
    try testing.expectEqual(@as(i64, 1), int_mod(-7, 2));
    try testing.expectEqual(@as(i64, std.math.minInt(i64)), int_idiv(std.math.minInt(i64), -1));
    try testing.expectEqual(@as(f64, -0.5), float_mod(7.5, -2));
    try testing.expectEqual(@as(f64, 0.5), float_mod(-7.5, 2));
    try testing.expectEqual(@as(f64, 9.0), float_pow(3, 2));
    try testing.expectEqual(@as(i64, 0), shift_left(1, 64));
    try testing.expectEqual(@as(i64, std.math.maxInt(i64)), shift_right(-1, 1));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var o = try value.Objects.init(arena_state.allocator());
    try testing.expectEqual(@as(?i64, 3), to_integer_strict(&o, value.float_value(3.0)));
    const hex = try value.str_copy(&o, arena_state.allocator(), "0x10");
    try testing.expectEqual(@as(?i64, 16), to_integer_strict(&o, hex));
    try testing.expectEqual(@as(?i64, null), to_integer_strict(&o, value.float_value(3.5)));
}
