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

/// A constant key of the table constructor of `table` whose value was nil.
pub const NilField = struct { table: TableId, key: Value };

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
    /// The native prelude callback site; 0 for an ordinary call.
    prelude_caller_line: u16,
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
    /// A builtin's result list of up to three values is this buffer, valid until the next builtin
    /// call of this coroutine (every caller copies or reads it before it calls again).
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

/// The node a value came from, for index errors.
pub const Site = struct {
    line: i32,
    a: NodeId,
};

/// Maximum soft-concat diagnostics retained per run.
pub const SOFT_CONCAT_NOTES_MAX: usize = 16;

/// One soft-concat (`.. nil` outside pcall) diagnostic recorded on `Eval`.
pub const SoftConcatNote = struct {
    num: u32,
    line: i32,
    message: []const u8,
};
/// Maximum distinct `(line, method)` soft-nil method notes retained per run.
pub const SOFT_NIL_NOTES_MAX: usize = 8;

/// High-bit tag in `Value.taint_err` distinguishing soft-nil string results from soft-concat.
pub const TAINT_NIL_MASK: u16 = 0x8000;
/// Bit tag in `Value.taint_err` distinguishing soft-failed read results.
pub const TAINT_READ_ERR_MASK: u16 = 0x4000;

/// One soft-nil method (`nil:helper()` outside pcall) diagnostic recorded on `Eval`.
pub const SoftNilNote = struct {
    line: i32,
    method: []const u8,
    message: []const u8,
    count: u32 = 1,
};
/// A column that a row computes, as store() writes it.
pub const StoredColumn = struct { row: TableId, key: Value, value: Value };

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
    /// The base library's `try` (lib.zig `lib_try`): a `try(expr)` call site is a protected
    /// expression only while the global `try` holds this value (`try_region`).
    try_fn: Value = NIL,
    /// An embedder's result shape of `try(expr)`: the value for an error, and for a value
    /// (codemode's failure table, and its `ok` of a tool result). Null: `try_failure`, and the
    /// value as it is.
    on_try_error: ?*const fn (ev: *Eval, err: Value) Error!Value = null,
    on_try_value: ?*const fn (ev: *Eval, v: Value) Error!Value = null,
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
    stmt_close_base: usize = 0,
    /// Called before each top-level statement of the main chunk runs (codemode's record of
    /// the statements as they ran).
    on_stmt: ?*const fn (ev: *Eval) Error!void = null,
    /// An embedder can restrict the rest of the chunk to cleanup after a runtime error.
    on_stmt_error: ?*const fn (ev: *Eval) Error!bool = null,
    chunk_error: ?ChunkError = null,
    /// Set by `on_stmt`: the statement does not run; the chunk goes on at the next one.
    skip_stmt: bool = false,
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
    /// Number of soft-concat (`.. nil` outside pcall) substitutions in this run (1-based).
    soft_concat_count: u32 = 0,
    /// Bounded diagnostic notes for soft-concat substitutions.
    soft_concat_notes: std.ArrayList(SoftConcatNote) = .empty,
    /// Optional embedder hook called for each soft-concat substitution.
    on_soft_concat: ?*const fn (ev: *Eval, note: SoftConcatNote) Error!void = null,
    /// Number of soft-nil method (`nil:helper()`) coercions in this run (1-based).
    soft_nil_count: u32 = 0,
    /// Most recent soft-nil taint id (`TAINT_NIL_MASK | n`) for zero-alloc nil-string stubs.
    last_soft_nil_taint: u16 = 0,
    /// Bounded deduped diagnostic notes for soft-nil method coercions.
    soft_nil_notes: std.ArrayList(SoftNilNote) = .empty,
    /// Optional embedder hook called for each soft-nil method coercion.
    on_soft_nil: ?*const fn (ev: *Eval, note: SoftNilNote) Error!void = null,
    /// Optional embedder hook for each use of a regex that has a Lua class (`%w`).
    on_lua_class: ?*const fn (ev: *Eval, pattern: []const u8, matched: bool) Error!void = null,
    /// Number of unguarded soft-failed read results created in this run.
    soft_read_count: u32 = 0,
    /// True when an eager top-level read failed softly and `return` may still emit partial data.
    soft_read_recovered: bool = false,
    watch: TableId = .none,
    on_watch: ?*const fn (ev: *Eval, key: Value) void = null,
    /// s[k] for a string while the string library is its __index: called when the library has
    /// no k, or k is `lines`, with the library's value (codemode: the fields of a recent text
    /// result). null: the library's value.
    on_string_field: ?*const fn (ev: *Eval, s: Value, k: Value, lib_value: Value) Error!Value =
        null,
    /// t[k] for a text-like table whose metatable is the string metatable: called when neither
    /// the table nor the string metatable's __index gives k (codemode: an error that names the
    /// fields a text result has). null: nil.
    on_text_table_miss: ?*const fn (ev: *Eval, t: TableId, k: Value) Error!Value = null,
    /// t:k(...) when t[k] is nil or non-callable (no function or `__call`): the embedder's method
    /// of a table (codemode: the list helpers, so {"a"}:map(f) and q:count() work). t.k stays raw.
    on_table_method: ?*const fn (ev: *Eval, t: TableId, k: Value) Error!Value = null,
    /// Lazy collection forcing hooks (0-overhead when `lazy_plan == 0` / `lazy_pending == 0`).
    on_force_lazy: ?*const fn (ev: *Eval, target: TableId) Error!void = null,
    on_force_values: ?*const fn (ev: *Eval, values: []const Value) Error!void = null,
    on_force_all_lazy: ?*const fn (ev: *Eval) Error!void = null,
    /// A lazy result is made only to be printed, so its first rows are enough.
    lazy_shows: bool = false,
    on_lazy_distinct_keys: ?*const fn (ev: *Eval, target: TableId, key: []const u8) Error!?TableId = null,
    /// The columns that the rows of a value compute, for store() to keep them with the rows.
    on_store: ?*const fn (
        ev: *Eval,
        v: Value,
        out: *std.ArrayList(StoredColumn),
    ) Error!void = null,
    lazy_created: u32 = 0,
    lazy_store: ?*anyopaque = null,
    lazy_pending: u32 = 0,
    /// `nil:k(...)` on a non-global receiver: embedder nil-safe helper method, or nil to throw.
    on_nil_method: ?*const fn (ev: *Eval, k: Value, site: Site) Error!Value = null,
    /// `v:k(...)` on a non-table, non-nil value (e.g. `:or_else()` on strings/numbers/booleans).
    on_value_method: ?*const fn (ev: *Eval, obj: Value, k: Value) Error!Value = null,
    /// Cached built-in stubs for zero-alloc `nil:string_method()` coercions.
    nil_str_false: Value = NIL,
    nil_str_nil: Value = NIL,
    nil_str_empty: Value = NIL,
    nil_str_gsub: Value = NIL,
    /// Cached table of data-helper methods registered by `data_helpers.register`.
    list_methods: TableId = .none,
    /// Embedder hook for compiled data-helper chains (`ir.Tag.pipe`). Returning null falls back
    /// to standard unfused method/global calls.
    on_pipe: ?*const fn (
        ev: *Eval,
        base: Value,
        first_is_global: bool,
        first_callee: Value,
        stages: []const PipeStageDesc,
        args: []const Value,
    ) Error!?Value = null,
    /// True while t:k(...) looks up k: an embedder gives methods there that t.k does not give.
    in_method_lookup: bool = false,
    cs: CallStack = .{},
    ret: []const Value = &.{},
    /// The constant keys that a table constructor gave a nil value ({path=p} with no p): the
    /// table does not hold them. One entry costs less than the table that it is of.
    nil_fields: std.ArrayList(NilField) = .empty,
    /// The values of the last call or `...` of an IR list, for the next instruction (ir.zig).
    open: []const Value = &.{},
    depth: u32 = 0,
    ticks: u64 = 0,
    main: FuncId = .none,
    lua_call: bool = false,
    tail_call: bool = false,
    builtin_lua: bool = false,
    /// The current Lua call instruction requests no results.
    call_discard: bool = false,
    call_site: NodeId = 0,
    /// The program that runs this evaluator: output, the stop poll (host.zig).
    host: host.Host,
    /// The embedder's library state (the script library's), or null.
    lib_ctx: ?*anyopaque = null,
    /// Errors of the codemode prelude wrappers name their prelude site; off (a script file):
    /// they name the caller's site, as plain Lua does.
    prelude_sites: bool = true,
    /// The memory of one pattern call (`take_scratch`): the run's arena frees nothing, and a
    /// script calls a pattern for each line of a source tree.
    scratch: std.heap.ArenaAllocator.State = .init,
    /// print's line, reused.
    line_buf: std.ArrayList(u8) = .empty,
    /// Bytes and outputs out() sent.
    /// At most host.OUTPUT_LIMIT (4 MiB); each output adds at least one byte.
    output: u32 = 0,
    outputs: u32 = 0,
    /// json.null (json.zig): json.encode writes it as null.
    json_null: TableId = .none,
    /// The longest string, key and JSON text of json.encode and json.decode. An embedder
    /// raises it for one run (a plugin's provider request, which holds a request body).
    json_text_max_mib: u32 = json.TEXT_MAX_MIB,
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

    /// Work memory for one call that runs no Lua code; `give_scratch` ends its use.
    pub fn take_scratch(ev: *Eval) std.heap.ArenaAllocator {
        return ev.scratch.promote(ev.arena);
    }

    /// Keeps the memory for the next call; nothing in it stays valid.
    pub fn give_scratch(ev: *Eval, scratch: *std.heap.ArenaAllocator) void {
        _ = scratch.reset(.retain_capacity);
        ev.scratch = scratch.state;
        scratch.* = undefined;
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

/// A string value with the site of a call in the native prelude.
pub fn str_at_prelude(ev: *Eval, line: u16, msg: []const u8) Error!Value {
    assert(line > 0);
    return str_fmt(ev, "[string \"ymir-prelude\"]:{d}: {s}", .{ line, msg });
}

pub fn prelude_error(ev: *Eval, line: u16, msg: []const u8) Error {
    if (!ev.prelude_sites) return throw_at_caller(ev, msg);
    ev.err = try str_at_prelude(ev, line, msg);
    return error.LuaError;
}

/// A string value of formatted text (the bytes go to the byte store).
pub fn str_fmt(ev: *Eval, comptime format: []const u8, args: anytype) Error!Value {
    // Formatted in the arena first: an argument may be a slice of the byte store.
    const s = try ev.arena.print(format, args);
    return value.str_copy(&ev.o, ev.arena, s);
}

/// The chunk label in a runtime error, including the default for the main script.
pub fn runtime_chunk(ev: *const Eval) []const u8 {
    const chunk = chunk_name(ev);
    return if (chunk.len > 0) chunk else "[string \"codemode\"]";
}

/// A runtime error at line (the VM's luaG_runerror form). Returns the error to raise.
pub fn rt_error(ev: *Eval, line: i32, msg: []const u8) Error {
    @branchHint(.cold);
    ev.err = try str_fmt(ev, "{s}:{d}: {s}", .{ runtime_chunk(ev), line, msg });
    return error.LuaError;
}

pub fn rt_errorf(ev: *Eval, line: i32, comptime format: []const u8, args: anytype) Error {
    @branchHint(.cold);
    return rt_error(ev, line, try ev.arena.print(format, args));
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
        .local => try ev.arena.print(" (local '{s}')", .{eval_ast.name_text(c, n.name)}),
        .upvalue => try ev.arena.print(" (upvalue '{s}')", .{eval_ast.name_text(c, n.name)}),
        .global => try ev.arena.print(" (global '{s}')", .{eval_ast.name_text(c, n.name)}),
        .index => {
            if (c.nodes.items(.kind)[n.b] == .string) {
                const key = eval_ast.str_text(c, @intCast(c.nodes.items(.data)[n.b].lhs));
                return ev.arena.print(" (field '{s}')", .{key});
            }
            return " (field '?')";
        },
        .string => try ev.arena.print(" (constant '{s}')", .{eval_ast.str_text(c, @intCast(n.v))}),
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
    prelude_caller_line: u16 = 0,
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
        .prelude_caller_line = f.prelude_caller_line,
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

/// A global name reads the globals table while no _ENV can hold another
/// value.
fn eval_global(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    assert(c.nodes.items(.data)[id].lhs == 0);
    if (c.env_moved) return env_get(ev, id);
    const v = value.raw_get_key(
        &ev.o,
        ev.globals,
        eval_ast.name_key(c, c.nodes.items(.data)[id].rhs),
    );
    if (v.kind == .nil and ev.o.tables.items(.mt)[@backingInt(ev.globals)] != .none) {
        return env_get(ev, id); // _G's __index (setmetatable(_G, ...))
    }
    return v;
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

/// t[k] with metatables. site null: no node.
pub fn index_value(ev: *Eval, t: Value, k: Value, site: ?Site) Error!Value {
    switch (t.kind) {
        .table => {
            try force_if_lazy(ev, t.u.t);
            if (t.u.t == ev.watch) watched(ev, k);
            const v = value.raw_get(&ev.o, t.u.t, k);
            if (v.kind != .nil) return v;
            if (k.kind == .int and ev.o.tables.items(.meta)[@backingInt(t.u.t)] == .text) {
                // The list of a tool result: `xs[N]` of a collection is `xs.rows[N]`.
                inline for (.{ "items", "rows" }) |key| {
                    const list = value.raw_get_str(&ev.o, t.u.t, key);
                    if (list.kind == .table) return value.raw_get(&ev.o, list.u.t, k);
                }
            }
            if (ev.o.tables.items(.mt)[@backingInt(t.u.t)] != .none) return meta.index_meta(
                ev,
                t,
                k,
                site,
            );
            return own_rows(ev, t, k);
        },
        .string => {
            assert(ev.string_mt != .none);
            const h = meta.string_mt_index(ev);
            if (h.kind != .table or h.u.t != ev.string_lib) return meta.string_index_meta(
                ev,
                t,
                k,
                site,
            );
            return string_field(ev, t, k, value.raw_get(&ev.o, ev.string_lib, k));
        },
        else => {},
    }
    return index_error(ev, t, site);
}

/// s[k] after the string library gave `v`: the embedder's value when it asks for strings.
fn string_field(ev: *Eval, s: Value, k: Value, v: Value) Error!Value {
    const on_string_field = ev.on_string_field orelse return v;
    if (v.kind != .nil) {
        if (k.kind != .string) return v;
        if (!std.mem.eql(u8, value.as_str(&ev.o, k), "lines")) return v;
    }
    return on_string_field(ev, s, k, v);
}

/// A read of the watched table: the embedder sees the key.
fn watched(ev: *Eval, k: Value) void {
    @branchHint(.cold);
    if (ev.on_watch) |on_watch| on_watch(ev, k);
}

/// The value of a key that table `t` does not have: `rows`, `more`, `count`, `total`, and `text`
/// of a list that a tool or a helper made (`.meta == .array`, never plain user tables `.meta == .none`).
/// Keeps `xs:agg(...).rows` and `.more` consistent across lazy collections and transformed row lists
/// without polluting hash keys (`json.encode`/TOON/iteration stay pure arrays).
fn own_rows(ev: *Eval, t: Value, k: Value) Error!Value {
    const ti = @backingInt(t.u.t);
    if (k.kind != .string or ev.o.tables.items(.meta)[ti] != .array) return NIL;
    const key = value.as_str(&ev.o, k);
    if (std.mem.eql(u8, key, "rows")) return t;
    if (std.mem.eql(u8, key, "more")) return value.bool_value(ev.o.tables.items(.more)[ti]);
    if (std.mem.eql(u8, key, "count")) return value.int_value(value.raw_len(&ev.o, t.u.t));
    if (std.mem.eql(u8, key, "total")) {
        const total: i64 = if (value.array_total(&ev.o, t.u.t)) |tr|
            @intCast(tr)
        else
            value.raw_len(&ev.o, t.u.t);
        return value.int_value(total);
    }
    if (!std.mem.eql(u8, key, "text")) return NIL;
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const empty = value.raw_len(&ev.o, t.u.t) == 0;
    return value.str_copy(&ev.o, ev.arena, if (empty) "No rows." else try host.show(ev, t, &buf));
}
/// index_value for a constant string key, hashed once (eval_ast.Code).
fn index_key(ev: *Eval, t: Value, key: value.StrKey, site: Site) Error!Value {
    switch (t.kind) {
        .table => {
            try force_if_lazy(ev, t.u.t);
            if (t.u.t == ev.watch) watched(ev, value.str_value(key.s));
            const v = value.raw_get_key(&ev.o, t.u.t, key);
            if (v.kind != .nil) return v;
            if (ev.o.tables.items(.mt)[@backingInt(t.u.t)] != .none) return meta.index_meta(
                ev,
                t,
                value.str_value(key.s),
                site,
            );
            return own_rows(ev, t, value.str_value(key.s));
        },
        .string => {
            assert(ev.string_mt != .none);
            const h = meta.string_mt_index(ev);
            if (h.kind != .table or h.u.t != ev.string_lib) return meta.string_index_meta(
                ev,
                t,
                value.str_value(key.s),
                site,
            );
            const v = value.raw_get_key(&ev.o, ev.string_lib, key);
            return string_field(ev, t, value.str_value(key.s), v);
        },
        else => {},
    }
    return index_error(ev, t, site);
}
pub inline fn is_lazy_table(ev: *const Eval, t: TableId) bool {
    return ev.o.tables.items(.lazy_plan)[@backingInt(t)] != 0;
}

pub inline fn force_if_lazy(ev: *Eval, t: TableId) Error!void {
    if (ev.o.tables.items(.lazy_plan)[@backingInt(t)] != 0) {
        @branchHint(.cold);
        if (ev.on_force_lazy) |force| try force(ev, t);
    }
}

pub inline fn force_value_lazy(ev: *Eval, v: Value) Error!void {
    if (ev.lazy_pending != 0) {
        @branchHint(.cold);
        if (ev.on_force_values) |force_vals| try force_vals(ev, &.{v});
    }
}

pub inline fn force_values_lazy(ev: *Eval, vals: []const Value) Error!void {
    if (ev.lazy_pending != 0) {
        @branchHint(.cold);
        if (ev.on_force_values) |force_vals| try force_vals(ev, vals);
    }
}

pub inline fn force_all_lazy(ev: *Eval) Error!void {
    if (ev.lazy_pending != 0) {
        @branchHint(.cold);
        if (ev.on_force_all_lazy) |force_all| try force_all(ev);
    }
}

/// set_index for a constant string key, hashed once (eval_ast.Code).
fn set_key(ev: *Eval, t: Value, key: value.StrKey, v: Value, site: Site) Error!void {
    if (t.kind == .table) try force_if_lazy(ev, t.u.t);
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
    return origin.type_errorf(
        ev,
        line,
        a,
        t,
        "attempt to index a {s} value{s}",
        .{ value.type_name(t), try var_info(ev, a) },
    );
}

/// t[k] = v with metatables. site null: no node.
pub fn set_index(ev: *Eval, t: Value, k: Value, v: Value, site: ?Site) Error!void {
    if (t.kind == .table) try force_if_lazy(ev, t.u.t);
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
    const proto = ev.o.funcs.items(.proto)[f];
    const p = eval_ast.proto_of(c, proto);
    const descs = c.tree.upvals.items[p.upvals.start..][0..p.upvals.len];
    for (descs, 0..) |u, i| {
        if (u.name == c.name_env) return ev.o.funcs.items(.upvals)[f][i];
    }
    // A streamed main chunk flushes proto upvals at chunk_close; its slot 0 is always _ENV.
    if (proto == c.tree.main and descs.len == 0) {
        const uvs = ev.o.funcs.items(.upvals)[f];
        if (uvs.len > 0) return uvs[0];
    }
    return .none;
}

fn env_of(ev: *Eval, id: NodeId) Error!Value {
    const c = ev.cur();
    // a name under a local or upvalue _ENV is a get_env or set_env instruction (ir.zig)
    assert(c.nodes.items(.data)[id].lhs == 0);
    const cell = env_cell(ev);
    const env = if (cell != .none) ev.o.cells.items[@backingInt(cell)] else NIL;
    if (env.kind != .table) {
        return rt_errorf(
            ev,
            c.nodes.items(.line)[id],
            "attempt to index a {s} value (upvalue '_ENV')",
            .{value.type_name(env)},
        );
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

fn call_error(ev: *Eval, id: NodeId, fv: Value) Error {
    @branchHint(.cold);
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    if (c.nodes.items(.kind)[id] == .method_call) {
        const name = eval_ast.name_text(c, eval_ast.field(c, id, .name));
        return origin.method_errorf(
            ev,
            line,
            id,
            fv,
            "attempt to call a {s} value (method '{s}')",
            .{ value.type_name(fv), name },
        );
    }
    const a = c.nodes.items(.data)[id].lhs;
    return origin.type_errorf(
        ev,
        line,
        a,
        fv,
        "attempt to call a {s} value{s}",
        .{ value.type_name(fv), try var_info(ev, a) },
    );
}

pub fn call_value(ev: *Eval, fv: Value, args: []const Value) Error![]const Value {
    if (fv.kind == .function) return call_function(ev, fv.u.func, args);
    const t = try meta.call_target(ev, fv, args) orelse
        return rt_errorf(
            ev,
            current_line(ev),
            "attempt to call a {s} value",
            .{value.type_name(fv)},
        );
    return call_function(ev, t.f, t.args);
}

/// Every call, Lua function or builtin, adds one level.
pub fn call_function(ev: *Eval, f: FuncId, args: []const Value) Error![]const Value {
    return call_function_at_prelude(ev, f, args, 0);
}

/// The prelude caller site belongs to this call, not to calls the callback makes.
pub fn call_function_at_prelude(
    ev: *Eval,
    f: FuncId,
    args: []const Value,
    prelude_line: u16,
) Error![]const Value {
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
    // A streamed main chunk's own proto has no instructions (ir.zig `Stream`): its body is not
    // made yet, so a call of it runs nothing.
    const code_ir: ir.Fn = if (pid < c.fns.len) c.fns[pid] else .{};
    const params = eval_ast.kids(c, p.params);
    const vars = c.tree.vars.items;
    const va = if (p.vararg and args.len > params.len) args[params.len..] else &.{};
    try push_frame(ev, .{
        .func = f,
        .nslots = @max(code_ir.nregs, @as(u32, @intCast(p.nslots))),
        .line = p.line,
        .site = site,
        .from_lua = from_lua,
        .tail = tail,
        .prelude_caller_line = prelude_line,
    }, va);
    defer pop_frame(ev);
    for (params, 0..) |v, i| {
        try set_local(ev, &vars[v], if (i < args.len) args[i] else NIL, true);
    }
    ev.ret = &.{};
    const ran = run_ir(ev, code_ir, 0, false, NO_STOP) catch |e| {
        @branchHint(.cold);
        // xpcall.zig: the handler runs while this function's frame is there
        if (e == error.LuaError and ev.msgh.items.len > 0) try xpcall.msgh_raise(ev);
        return e;
    };
    ev.ret = &.{};
    // a lowered function's instructions end with a return
    if (code_ir.lowered()) assert(ran != null);
    return ran orelse &.{};
}

/// A built-in called where Lua names it so in argument errors (the generic for's iterator).
fn call_function_named(
    ev: *Eval,
    f: FuncId,
    args: []const Value,
    name: []const u8,
) Error![]const Value {
    const fi = @backingInt(f);
    if (ev.o.funcs.items(.native)[fi] == .none) return call_function(ev, f, args);
    const saved = ev.o.natives.items(.name)[ev.o.native_index(fi)];
    ev.o.natives.items(.name)[ev.o.native_index(fi)] = name;
    defer ev.o.natives.items(.name)[ev.o.native_index(fi)] = saved;
    return call_function(ev, f, args);
}

// ---- operators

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
            if ((a.kind == .int and b.kind == .int) or (a.kind == .float and b.kind == .float)) {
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
    return origin.type_errorf(
        ev,
        line,
        cn,
        culprit,
        "attempt to perform bitwise operation on a {s} value{s}",
        .{ value.type_name(culprit), try var_info(ev, cn) },
    );
}

/// An arithmetic operand that is no number: the metamethod, else the error.
fn arith_meta(ev: *Eval, op: Op, a: Value, b: Value, xok: bool, id: NodeId) Error!Value {
    @branchHint(.cold);
    const h = meta.bin_mm(ev, meta.op_event(op), a, b);
    if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ a, b });
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    // A string operand: the string metatable's __add (lstrlib.c trymt) raises.
    if (op == .add and a.kind == .string and b.kind == .string) {
        return rt_error(
            ev,
            line,
            "attempt to add a 'string' with a 'string'; use .. to join text",
        );
    }
    if (a.kind == .string or b.kind == .string) {
        return rt_errorf(
            ev,
            line,
            "attempt to {s} a '{s}' with a '{s}'",
            .{ string_mm_name(op), value.type_name(a), value.type_name(b) },
        );
    }
    const culprit = if (xok) b else a;
    const cn = if (xok) c.nodes.items(.data)[id].rhs else c.nodes.items(.data)[id].lhs;
    if (culprit.kind == .string) {
        return origin.type_errorf(
            ev,
            line,
            cn,
            culprit,
            "attempt to perform arithmetic on a string value{s}",
            .{try var_info(ev, cn)},
        );
    }
    return origin.type_errorf(
        ev,
        line,
        cn,
        culprit,
        "attempt to perform arithmetic on a {s} value{s}",
        .{ value.type_name(culprit), try var_info(ev, cn) },
    );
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
                    if (b == 0) return rt_error(
                        ev,
                        ev.cur().nodes.items(.line)[id],
                        "attempt to perform 'n//0'",
                    );
                    return value.int_value(int_idiv(a, b));
                },
                .mod => {
                    if (b == 0) return rt_error(
                        ev,
                        ev.cur().nodes.items(.line)[id],
                        "attempt to perform 'n%%0'",
                    );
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
    if (std.mem.eql(u8, ta, tb)) return rt_errorf(
        ev,
        line,
        "attempt to compare two {s} values",
        .{ta},
    );
    return rt_errorf(ev, line, "attempt to compare {s} with {s}", .{ ta, tb });
}

/// A `..` operand's text: a string in the byte store, or text in `buf` or the arena.
const Part = struct {
    str: ?value.Str = null,
    text: []const u8 = "",
    taint_err: u16 = 0,

    fn len(p: Part) usize {
        return if (p.str) |s| s.n else p.text.len;
    }
    fn bytes(p: Part, o: *const value.Objects) []const u8 {
        if (p.str) |s| return o.bytes.items[@backingInt(s.id)..][0..s.n];
        return p.text;
    }
};

/// A string, boolean, number, text result, or __tostring table's text; null: no text.
fn concat_text(ev: *Eval, v: Value, buf: *[value.NUMBER_TEXT_MAX]u8) Error!?Part {
    switch (v.kind) {
        .string => return .{ .str = value.str_of(v), .taint_err = v.taint_err },
        .bool => return .{ .text = if (v.u.b) "true" else "false" },
        .int => return .{ .text = value.int_text(buf, v.u.i) },
        .float => return .{ .text = value.fmt_float(buf, v.u.f) },
        .table => {
            try force_if_lazy(ev, v.u.t);
            if (ev.o.tables.items(.meta)[@backingInt(v.u.t)] == .text or
                meta.has_tostring(ev, v))
            {
                const s = try meta.tostring_meta(ev, v);
                return .{ .str = value.str_of(s), .taint_err = s.taint_err };
            }
        },
        else => {},
    }
    return null;
}
/// Join two resolved concat parts into the byte store, propagating any taint marker.
fn concat_parts(ev: *Eval, x: Part, y: Part) Value {
    const taint_err: u16 = if (x.taint_err != 0) x.taint_err else y.taint_err;
    const n = x.len() + y.len();
    const o = &ev.o;
    // a text past the byte store's size gives "" (the codemode surface defines it so)
    if (o.bytes.items.len + n > std.math.maxInt(u32)) {
        return value.tainted_str_value(.empty, taint_err);
    }
    o.ensure_bytes(ev.arena, n) catch return value.tainted_str_value(.empty, taint_err);
    // Resolved after the growth: the store may have moved.
    const at: u32 = @intCast(o.bytes.items.len);
    const xs = x.bytes(o);
    const ys = y.bytes(o);
    o.bytes.appendSliceAssumeCapacity(xs);
    o.bytes.appendSliceAssumeCapacity(ys);
    return value.tainted_str_value(.{ .id = @fromBackingInt(at), .n = @intCast(n) }, taint_err);
}

/// Record one soft-concat diagnostic for a nil operand outside pcall and return its `[err#N]` part.
fn soft_concat_part(ev: *Eval, id: NodeId, is_rhs: bool, buf: *[24]u8) Error!Part {
    ev.soft_concat_count += 1;
    const num = ev.soft_concat_count;
    const c = ev.cur();
    const line = c.nodes.items(.line)[id];
    const cn = if (is_rhs) c.nodes.items(.data)[id].rhs else c.nodes.items(.data)[id].lhs;
    const info = try var_info(ev, cn);
    const msg = try ev.arena.print(
        "soft-concat [err#{d}] at line {d}: attempted to concatenate nil{s}",
        .{ num, line, info },
    );
    const note: SoftConcatNote = .{
        .num = num,
        .line = line,
        .message = msg,
    };
    if (ev.soft_concat_notes.items.len < SOFT_CONCAT_NOTES_MAX) {
        try ev.soft_concat_notes.append(ev.arena, note);
    }
    if (ev.on_soft_concat) |cb| try cb(ev, note);
    const marker = std.fmt.bufPrint(buf, "[err#{d}]", .{num}) catch "[err#?]";
    const taint: u16 = @intCast(@min(num, ~TAINT_NIL_MASK));
    return .{ .text = marker, .taint_err = taint };
}

/// a .. b. The two texts go to the byte store at once.
fn concat(ev: *Eval, a: Value, b: Value, id: NodeId) Error!Value {
    var buf_a: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var buf_b: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const x = try concat_text(ev, a, &buf_a);
    const y = try concat_text(ev, b, &buf_b);
    if (x == null or y == null) return concat_meta(ev, a, b, x, y, id);
    return concat_parts(ev, x.?, y.?);
}

/// A `..` operand with no text: __concat, else soft-concat for nil outside pcall, else error.
fn concat_meta(ev: *Eval, a: Value, b: Value, x: ?Part, y: ?Part, id: NodeId) Error!Value {
    @branchHint(.cold);
    const h = meta.bin_mm(ev, .concat, a, b);
    if (h.kind != .nil) return meta.mm_call1(ev, h, &.{ a, b });
    if (ev.protected == 0 and
        (x != null or a.kind == .nil) and
        (y != null or b.kind == .nil) and
        (a.kind == .nil or b.kind == .nil))
    {
        var soft_a: [24]u8 = undefined;
        var soft_b: [24]u8 = undefined;
        const left = x orelse try soft_concat_part(ev, id, false, &soft_a);
        const right = y orelse try soft_concat_part(ev, id, true, &soft_b);
        return concat_parts(ev, left, right);
    }
    const c = ev.cur();
    const xok = x != null;
    const culprit = if (xok) b else a;
    const cn = if (xok) c.nodes.items(.data)[id].rhs else c.nodes.items(.data)[id].lhs;
    return origin.type_errorf(
        ev,
        c.nodes.items(.line)[id],
        cn,
        culprit,
        "attempt to concatenate a {s} value{s}",
        .{ value.type_name(culprit), try var_info(ev, cn) },
    );
}

/// Recursively inspects a Lua value (strings and nested tables, bounded depth) for any
/// string tainted by a soft-concat (`[err#N]`). Returns the first non-zero error number found.
pub fn find_taint(o: *const value.Objects, v: Value, depth: u8) u16 {
    if (depth > 16) return 0;
    switch (v.kind) {
        .string => return v.taint_err,
        .table => {
            const ti = @backingInt(v.u.t);
            const s = o.tables.slice();
            if (s.items(.soft_error)[ti]) return TAINT_READ_ERR_MASK | 1;
            for (s.items(.arr)[ti].items) |item| {
                const err_n = find_taint(o, item, depth + 1);
                if (err_n != 0) return err_n;
            }
            const keys = s.items(.keys)[ti].items;
            const vals = s.items(.vals)[ti].items;
            for (keys, vals) |k, val| {
                const ke = find_taint(o, k, depth + 1);
                if (ke != 0) return ke;
                const ve = find_taint(o, val, depth + 1);
                if (ve != 0) return ve;
            }
            return 0;
        },
        else => return 0,
    }
}

/// Refuses an effectful call if any Lua argument (including nested table keys/values)
/// contains a string tainted by a soft-concat (`[err#N]`).
pub fn check_tainted_args(ev: *Eval, args: []const Value) Error!void {
    if (ev.soft_concat_count == 0 and ev.soft_nil_count == 0 and ev.soft_read_count == 0) return;
    for (args) |a| {
        const err_n = find_taint(&ev.o, a, 0);
        if (err_n != 0) {
            if ((err_n & TAINT_READ_ERR_MASK) != 0) {
                return throw(ev, "refused: argument contains soft-failed read result; " ++
                    "fix the read error or guard with try() before mutating");
            }
            if ((err_n & TAINT_NIL_MASK) != 0) {
                const n = err_n & ~TAINT_NIL_MASK;
                return throw(ev, try ev.arena.print(
                    "refused: argument contains tainted nil-method result ([nil#{d}]); " ++
                        "fix the nil receiver before running side effects",
                    .{n},
                ));
            }
            return throw(ev, try ev.arena.print(
                "refused: argument contains tainted soft-concat value ([err#{d}]); " ++
                    "fix the nil concatenation before running side effects",
                .{err_n},
            ));
        }
    }
}

/// Returns true when the receiver expression at `site` may use nil-safe helper dispatch.
/// Undefined globals (e.g. `refs:map(...)`) and `text(...)`/`print(...)` calls are excluded so
/// cross-call local assumptions, typos, and `text(x):sub(...)` still fail loudly.
pub fn is_soft_nil_receiver(ev: *Eval, site: Site) bool {
    if (site.a == 0) return true;
    const c = ev.cur();
    var id = site.a;
    var depth: u8 = 0;
    while (depth < 8) : (depth += 1) {
        const n = eval_ast.full(c, id);
        switch (n.kind) {
            .paren => {
                if (n.a == 0) return true;
                id = n.a;
            },
            .global => return false,
            .call => {
                if (n.a != 0) {
                    const callee = eval_ast.full(c, n.a);
                    if (callee.kind == .global or callee.kind == .local) {
                        const cname = eval_ast.name_text(c, callee.name);
                        if (std.mem.eql(u8, cname, "text") or std.mem.eql(u8, cname, "print")) {
                            return false;
                        }
                    }
                }
                return true;
            },
            else => return true,
        }
    }
    return true;
}

/// Records one deduped soft-nil method coercion diagnostic and returns its taint id.
pub fn record_soft_nil(
    ev: *Eval,
    site: Site,
    method: []const u8,
    fallback_desc: []const u8,
) Error!u16 {
    ev.soft_nil_count += 1;
    const num = ev.soft_nil_count;
    const taint: u16 = TAINT_NIL_MASK | @as(u16, @intCast(@min(num, 0x7fff)));
    ev.last_soft_nil_taint = taint;
    const line = if (site.line > 0) site.line else current_line(ev);
    for (ev.soft_nil_notes.items) |*existing| {
        if (existing.line == line and std.mem.eql(u8, existing.method, method)) {
            existing.count += 1;
            if (ev.on_soft_nil) |cb| try cb(ev, existing.*);
            return taint;
        }
    }
    const info = try var_info(ev, site.a);
    const near = if (site.a != 0) try origin.nil_field_hint(ev, site.a) else "";
    const msg = try ev.arena.print(
        "soft-nil-method at line {d}: nil{s}{s} -- :{s}() returned {s}",
        .{ line, info, near, method, fallback_desc },
    );
    const note: SoftNilNote = .{
        .line = line,
        .method = try ev.arena.dupe(u8, method),
        .message = msg,
        .count = 1,
    };
    if (ev.soft_nil_notes.items.len < SOFT_NIL_NOTES_MAX) {
        try ev.soft_nil_notes.append(ev.arena, note);
    }
    if (ev.on_soft_nil) |cb| try cb(ev, note);
    return taint;
}

/// A unary operator's value; id is the unary node.
fn unary_op(ev: *Eval, op: Op, x: Value, id: NodeId) Error!Value {
    switch (op) {
        .not => return value.bool_value(!value.truthy(x)),
        .len => switch (x.kind) {
            .string => return value.int_value(x.n),
            .table => {
                try force_if_lazy(ev, x.u.t);
                // A text result with a list (pick, query, grep, transcript, read) counts its rows,
                // items or lines: #read{...} == #r.lines. Plain text without a list gives its
                // byte length, as r:len() and #r.text do.
                if (ev.o.tables.items(.meta)[@backingInt(x.u.t)] == .text) {
                    inline for (.{ "rows", "items", "lines" }) |key| {
                        const list = value.raw_get_str(&ev.o, x.u.t, key);
                        if (list.kind == .table) {
                            return value.int_value(value.raw_len(&ev.o, list.u.t));
                        }
                    }
                    return value.int_value((try meta.tostring_value(ev, x)).n);
                }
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
            return rt_error(
                ev,
                ev.cur().nodes.items(.line)[id],
                "native engine: unsupported operator",
            );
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
        .len => return origin.type_errorf(
            ev,
            line,
            a,
            x,
            "attempt to get length of a {s} value{s}",
            .{ value.type_name(x), try var_info(ev, a) },
        ),
        .neg => {
            if (x.kind == .string) return rt_error(
                ev,
                line,
                "attempt to unm a 'string' with a 'string'",
            );
            return origin.type_errorf(
                ev,
                line,
                a,
                x,
                "attempt to perform arithmetic on a {s} value{s}",
                .{ value.type_name(x), try var_info(ev, a) },
            );
        },
        .bnot => {
            if (value.to_number(&ev.o, x) != null) return rt_error(
                ev,
                line,
                "number has no integer representation",
            );
            return rt_errorf(
                ev,
                line,
                "attempt to perform bitwise operation on a {s} value{s}",
                .{ value.type_name(x), try var_info(ev, a) },
            );
        },
        else => unreachable,
    }
}

// ---- statements

fn assign_target(ev: *Eval, t: NodeId, v: Value) Error!void {
    const ci = @backingInt(ev.code);
    const c = ev.cur();
    switch (c.nodes.items(.kind)[t]) {
        .local => return set_local(
            ev,
            eval_ast.var_of(c, @intCast(c.nodes.items(.data)[t].lhs)),
            v,
            false,
        ),
        .upvalue => {
            const cell = upvals(ev)[@intCast(c.nodes.items(.data)[t].lhs)];
            ev.o.cells.items[@backingInt(cell)] = v;
            if (c.nodes.items(.data)[t].rhs == c.name_env) ev.codes.items[ci].env_moved = true;
        },
        .global => {
            assert(c.nodes.items(.data)[t].lhs == 0);
            if (c.env_moved or ev.o.tables.items(.mt)[@backingInt(ev.globals)] != .none) {
                return env_set(ev, t, v);
            }
            try value.raw_set_key(
                &ev.o,
                ev.arena,
                ev.globals,
                eval_ast.name_key(c, c.nodes.items(.data)[t].rhs),
                v,
            );
        },
        else => {
            @branchHint(.cold);
            return rt_error(
                ev,
                c.nodes.items(.line)[t],
                "native engine: unsupported assignment target",
            );
        },
    }
}

/// lvm.c forprep: luaV_tonumber_ also takes a numeric string (manual §3.3.5).
fn for_number(ev: *Eval, v: Value, what: []const u8, line: i32) Error!Value {
    if (value.to_number(&ev.o, v)) |x| return x;
    return rt_errorf(ev, line, "'for' {s} must be a number", .{what});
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
    if (si > 0) return (@as(u64, @bitCast(lim)) -% @as(u64, @bitCast(init))) / @as(
        u64,
        @intCast(si),
    );
    return (@as(u64, @bitCast(init)) -% @as(u64, @bitCast(lim))) / (@as(
        u64,
        @intCast(-(si + 1)),
    ) + 1);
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
    const nslots: u32 = @intCast(p.nslots);
    const code_ir = c.fns[ev.o.funcs.items(.proto)[fi]];
    assert(code_ir.lowered());
    try push_frame(ev, .{ .func = f, .nslots = code_ir.nregs, .line = 0 }, &.{});
    defer pop_frame(ev);
    const start = ev.resume_from;
    const given = ev.resume_slots;
    ev.resume_from = 0;
    ev.resume_slots = &.{};
    assert(given.len <= nslots);
    assert(start <= list.len);
    @memcpy(ev.cs.slots.items[ev.cs.base..][0..given.len], given);
    // The run's end closes the <close> values left, with the error when it failed.
    const r = chunk_ir(ev, code_ir, start) catch |e| {
        // Only the main frame is left after an error: its slots are the chunk's locals.
        if (ev.keep and e == error.LuaError and ev.cs.frames.len == 1) {
            ev.kept_slots = try ev.arena.dupe(Value, ev.cs.slots.items[ev.cs.base..][0..nslots]);
        }
        if (e != error.LuaError or ev.unsupported) return e;
        return close.tbc_end(ev, &.{}, true);
    };
    return finish_chunk(ev, r orelse &.{});
}

/// The first instruction of the top-level statement after statement `index`, whose
/// instructions go on at `from`: the chunk's end after the last one.
fn next_top(f: ir.Fn, from: u32, index: u32) u32 {
    if (index + 1 < f.top_pcs.len) return f.top_pcs[index + 1];
    // A streamed batch: the next statement is the next `top`, else the batch's end.
    var at = from;
    while (at < f.tags.len and f.tags[at] != .top) at += 1;
    return at;
}

/// The names of a skipped top-level `local` statement are nil: a streamed batch can give a
/// new local the slot of an earlier temporary, whose value a later statement must not read.
fn unbind_skipped(ev: *Eval, s: NodeId) Error!void {
    const c = ev.cur();
    switch (c.nodes.items(.kind)[s]) {
        .local_decl, .local_function => {},
        else => return,
    }
    for (eval_ast.kids(c, eval_ast.field(c, s, .vars))) |v| {
        try set_local(ev, eval_ast.var_of(c, v), NIL, true);
    }
}
/// Binds the locals declared or assigned by the current top-level statement to `val`
/// (used when an eager read fails softly so a later `return` sees the soft-error stub).
pub fn bind_stmt_locals(ev: *Eval, val: Value) Error!void {
    if (ev.code == .none or ev.cs.frames.len == 0) return;
    const c = ev.cur();
    const stmts = eval_ast.kids(c, eval_ast.field(c, c.tree.body, .list));
    if (ev.stmt_index >= stmts.len) return;
    const s = stmts[ev.stmt_index];
    switch (c.nodes.items(.kind)[s]) {
        .local_decl => {
            for (eval_ast.kids(c, eval_ast.field(c, s, .vars))) |v| {
                try set_local(ev, eval_ast.var_of(c, v), val, true);
            }
        },
        .assign => {
            for (eval_ast.kids(c, eval_ast.field(c, s, .list2))) |lhs| {
                if (c.nodes.items(.kind)[lhs] == .local) {
                    try set_local(ev, eval_ast.var_of(c, lhs), val, false);
                }
            }
        },
        else => {},
    }
}

const ChunkError = struct { value: Value, note: origin.Note };

/// The lowered main chunk from its statement `start`: its returned values.
fn chunk_ir(ev: *Eval, f: ir.Fn, start: usize) Error!?[]const Value {
    if (start >= f.top_pcs.len) return null;
    var next = start;
    for (start..f.top_pcs.len) |_| {
        if (next >= f.top_pcs.len) break;
        const out = (run_ir(ev, f, f.top_pcs[next], true, NO_STOP) catch |err| {
            if (err != error.LuaError) return err;
            if (ev.unsupported or ev.exit_code != null) return err;
            if (ev.stmt_index < next) return err;
            const admit = ev.on_stmt_error orelse return err;
            if (!try admit(ev)) return err;
            if (ev.chunk_error == null) ev.chunk_error = .{ .value = ev.err, .note = ev.note };
            // Close values from the failed block, but keep main-chunk locals for cleanup.
            const base = @min(ev.stmt_close_base, ev.cs.tbc.items.len);
            _ = try close.tbc_close(ev, base, ev.err, true);
            ev.err = NIL;
            ev.note = .{};
            next = @as(usize, ev.stmt_index) + 1;
            continue;
        }) orelse return null;
        // The values may be above the stack top: the run's end calls Lua again.
        return try ev.arena.dupe(Value, out);
    }
    return null;
}

fn finish_chunk(ev: *Eval, ret: []const Value) Error![]const Value {
    if (ev.chunk_error) |original| {
        ev.chunk_error = null;
        if (ret.len > 0 and ev.soft_read_recovered) {
            return close.tbc_end(ev, ret, false);
        }
        ev.err = original.value;
        ev.note = original.note;
        return close.tbc_end(ev, &.{}, true);
    }
    return close.tbc_end(ev, ret, false);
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

/// Runs the statements from `start` with the frame grown to `nslots` locals: the chunk's returned
/// values, or null at the end of the batch. `code_ir`: the chunk's IR with the batch (ir.zig
/// `Stream`).
pub fn stream_run(ev: *Eval, start: usize, nslots: u32, code_ir: ir.Fn) Error!?[]const Value {
    const cs = &ev.cs;
    assert(cs.frames.len == 1);
    const have = cs.frames.items(.nslots)[0];
    assert(cs.slots.items.len == cs.base + have);
    const want = @max(have, nslots, code_ir.nregs);
    try grow.list_unused(Value, &cs.slots, ev.arena, want - have);
    @memset(cs.slots.addManyAsSliceAssumeCapacity(want - have), NIL);
    cs.frames.items(.nslots)[0] = want;
    return chunk_ir(ev, code_ir, start);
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
    // A statement's error held to the end fails the chunk here.
    if (ev.chunk_error != null) try stream_keep_slots(ev);
    return finish_chunk(ev, ret);
}

/// The end of a streamed chunk that failed with `ev.err`: the `<close>` values left get it.
pub fn stream_fail(ev: *Eval) Error!void {
    defer pop_frame(ev);
    try stream_keep_slots(ev);
    _ = try close.tbc_end(ev, &.{}, true);
    return error.LuaError;
}

/// A kept run (codemode's resume) keeps the main chunk's locals, as `exec_chunk` does.
fn stream_keep_slots(ev: *Eval) Error!void {
    if (!ev.keep or ev.cs.frames.len != 1) return;
    const nslots = ev.cs.frames.items(.nslots)[0];
    ev.kept_slots = try ev.arena.dupe(Value, ev.cs.slots.items[ev.cs.base..][0..nslots]);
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
/// end) and at the `try_leave` at pc `stop` (`try_region`; NO_STOP: none). `chunk`: the main
/// chunk's run (`exec_chunk`, `stream_run`).
fn run_ir(ev: *Eval, f: ir.Fn, start: u32, chunk: bool, stop: u32) Error!?[]const Value {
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
                const v = try index_key(
                    ev,
                    r[b],
                    eval_ast.str_key(ev.cur(), c),
                    site_at(lines, datas, src),
                );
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
            .init_field => {
                const key = eval_ast.str_key(ev.cur(), b);
                if (r[c].kind == .nil) {
                    @branchHint(.unlikely);
                    try ev.nil_fields.append(ev.arena, .{
                        .table = r[a].u.t,
                        .key = value.str_value(key.s),
                    });
                }
                try value.raw_set_key(&ev.o, ev.arena, r[a].u.t, key, r[c]);
            },
            .init_index => {
                const k = r[b];
                if (k.kind == .nil) return rt_error(ev, lines[src], "table index is nil");
                if (k.kind == .float and std.math.isNan(k.u.f)) return rt_error(
                    ev,
                    lines[src],
                    "table index is NaN",
                );
                try value.raw_set(&ev.o, ev.arena, r[a].u.t, k, r[c]);
            },
            .init_pos => try value.raw_set(&ev.o, ev.arena, r[a].u.t, value.int_value(c), r[b]),
            .init_list => for (ev.open, 0..) |x, i| {
                const pos = @as(i64, b) + @as(i64, @intCast(i)) + 1;
                try value.raw_set(&ev.o, ev.arena, r[a].u.t, value.int_value(pos), x);
            },
            .self => {
                regs_of(ev)[a] = try lookup_method(
                    ev,
                    r[a + 1],
                    b,
                    site_at(lines, datas, src),
                );
            },
            .call => try ir_call(ev, a, b, c, src, lines[src]),
            .ret => {
                ev.ret = try ir_values(ev, a, b);
                if (c != 0) {
                    // the `<close>` values of the blocks it leaves, innermost first
                    for (f.extra[c + 1 ..][0..f.extra[c]]) |m| {
                        if (chunk and m == f.chunk_mark) continue;
                        const base: usize = @intCast(regs_of(ev)[m].u.i);
                        if (cs.tbc.items.len > base) try close.tbc_leave(ev, base, true);
                    }
                }
                return ev.ret;
            },
            inline .add,
            .sub,
            .mul,
            .div,
            .idiv,
            .mod,
            .pow,
            .concat,
            .eq,
            .ne,
            .lt,
            .le,
            .gt,
            .ge,
            .band,
            .bor,
            .bxor,
            .shl,
            .shr,
            => |t| {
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
            .set_field => try set_key(
                ev,
                r[a],
                eval_ast.str_key(ev.cur(), b),
                r[c],
                site_at(lines, datas, src),
            ),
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
                const name = if (b == 0) "(for state)" else eval_ast.name_text(
                    ev.cur(),
                    eval_ast.var_of(ev.cur(), b).name,
                );
                try close.tbc_push(ev, r[a], name, lines[src]);
            },
            .get_env => {
                const key = eval_ast.name_value(ev.cur(), datas[src].rhs);
                const v = try index_value(ev, r[b], key, site_at(lines, datas, src));
                regs_of(ev)[a] = v;
            },
            .set_env => try set_index(
                ev,
                r[a],
                eval_ast.name_value(ev.cur(), datas[src].rhs),
                r[b],
                site_at(lines, datas, src),
            ),
            .tick => try tick(ev, lines[src]),
            .mark => r[a] = value.int_value(@intCast(cs.tbc.items.len)),
            .close => if (!chunk or a != f.chunk_mark) {
                // A resumed chunk starts past the marks of its earlier labels; its `<close>`
                // list starts empty, so such a mark is 0.
                const base: usize = if (r[a].kind == .int) @intCast(r[a].u.i) else 0;
                if (cs.tbc.items.len > base) try close.tbc_leave(ev, base, false);
            },
            .line => cs.line = lines[src],
            .top => if (chunk) {
                ev.stmt_index = a;
                ev.stmt_line = @intCast(@max(lines[src], 0));
                ev.stmt_close_base = cs.tbc.items.len;
                if (ev.on_stmt) |on_stmt| try on_stmt(ev);
                if (ev.skip_stmt) {
                    ev.skip_stmt = false;
                    try unbind_skipped(ev, src);
                    pc = next_top(f, pc, a);
                }
            },
            .close_vars => {
                var n: usize = 0;
                for (f.extra[b + 1 ..][0..f.extra[b]]) |v| {
                    if (value.truthy(get_local(ev, eval_ast.var_of(ev.cur(), v)))) n += 1;
                }
                try close.tbc_close_last(ev, n);
            },
            .try_enter => {
                const callee = try eval_global(ev, src);
                const own = callee.kind == .function and ev.try_fn.kind == .function and
                    callee.u.func == ev.try_fn.u.func;
                if (own) {
                    try tick(ev, lines[src]);
                    const v = try try_region(ev, f, a, pc, b, chunk);
                    if (c == ir.OPEN) {
                        // above the value stack's top, as a call's results
                        const out = try vals_result(ev, 1);
                        out[0] = v;
                        ev.open = out;
                    } else {
                        for (regs_of(ev)[a..][0..c], 0..) |*x, i| x.* = if (i == 0) v else NIL;
                    }
                    pc = b + 2; // past the `try_leave` and the ordinary call
                } else {
                    // the script's own `try`: the ordinary call of this value
                    regs_of(ev)[a] = callee;
                }
            },
            .item_enter => {
                try tick(ev, lines[src]);
                const v = try try_region(ev, f, a, pc, b, chunk);
                regs_of(ev)[a] = v;
                pc = b + 1; // past the `try_leave`
            },
            .try_leave => if (pc - 1 == stop) return null,
            .pipe => try run_pipe(ev, &f, a, b, c, lines, datas),
        }
    }
    return null;
}

/// Resolves `obj:name(...)`: uses `obj[name]` when callable (function or `__call`), otherwise
/// falls back to `Eval.on_table_method` for tables so non-callable data fields like `q.count` or
/// `r.first` do not block data-helper method calls. Non-helper fields keep their original value.
fn lookup_method(ev: *Eval, obj: Value, name_idx: u32, site: Site) Error!Value {
    const k = eval_ast.name_key(ev.cur(), name_idx);
    const prev_method = ev.in_method_lookup;
    ev.in_method_lookup = true;
    defer ev.in_method_lookup = prev_method;
    const is_nil_recv = obj.kind == .nil or
        (obj.kind == .table and ev.json_null != .none and obj.u.t == ev.json_null);
    if (is_nil_recv) {
        if (is_soft_nil_receiver(ev, site)) {
            if (ev.on_nil_method) |on_nil| {
                const m = try on_nil(ev, value.str_value(k.s), site);
                if (m.kind != .nil) return m;
            }
        }
    } else if (obj.kind != .table) {
        if (ev.on_value_method) |on_val| {
            const m = try on_val(ev, obj, value.str_value(k.s));
            if (m.kind != .nil) return m;
        }
    }
    if (obj.kind == .table) {
        const is_lazy = is_lazy_table(ev, obj.u.t);
        if (is_lazy or (ev.o.tables.items(.meta)[@backingInt(obj.u.t)] == .text and
            value.truthy(value.raw_get_str(&ev.o, obj.u.t, "more"))))
        {
            if (ev.on_table_method) |on_method| {
                const m = try on_method(ev, obj.u.t, value.str_value(k.s));
                if (m.kind != .nil) return m;
            }
            if (is_lazy) try force_if_lazy(ev, obj.u.t);
        }
    }
    var v = try index_key(ev, obj, k, site);
    if (obj.kind == .table) {
        const callable = v.kind == .function or meta.metamethod(ev, v, .call).kind != .nil;
        if (!callable) {
            if (ev.on_table_method) |on_method| {
                const m = try on_method(ev, obj.u.t, value.str_value(k.s));
                if (m.kind != .nil) v = m;
            }
        }
    }
    return v;
}

pub const PipeStageDesc = struct {
    stage: ir.PipeStage,
    arg_count: u8,
    name: u32,
    src: NodeId,
    line: i32,
};

fn run_pipe(
    ev: *Eval,
    f: *const ir.Fn,
    a: u32,
    b: u32,
    want: u32,
    lines: []const i32,
    datas: []const ast.Data,
) Error!void {
    const stage_count = f.extra[b];
    assert(stage_count >= 2 and stage_count <= ir.PIPE_STAGES_MAX);
    const flags = f.extra[b + 1];
    const first_is_global = (flags & 1) != 0;
    const is_tail = (flags & 2) != 0;

    var stages: [ir.PIPE_STAGES_MAX]PipeStageDesc = undefined;
    var total_args: usize = 0;
    var pos: usize = b + 2;
    for (0..stage_count) |i| {
        const packed_meta = f.extra[pos];
        const arg_count: u8 = @intCast(packed_meta & 0xff);
        const src = f.extra[pos + 2];
        stages[i] = .{
            .stage = @fromBackingInt(@intCast(@as(u8, @intCast(packed_meta >> 8)))),
            .arg_count = arg_count,
            .name = f.extra[pos + 1],
            .src = src,
            .line = lines[src],
        };
        total_args += arg_count;
        pos += 3;
    }

    const r = regs_of(ev);
    const first_callee = if (first_is_global) r[a] else NIL;
    const base_val = r[a + 1];
    var arg_vals: [ir.PIPE_STAGES_MAX * ir.PIPE_ARGS_MAX]Value = undefined;
    for (0..total_args) |i| arg_vals[i] = r[a + 2 + i];

    if (ev.cs.top != .none) ev.cs.line = stages[0].line;
    ev.call_discard = want == 0;
    if (ev.on_pipe) |hook| {
        if (try hook(
            ev,
            base_val,
            first_is_global,
            first_callee,
            stages[0..stage_count],
            arg_vals[0..total_args],
        )) |res| {
            if (want == ir.OPEN) {
                const out = try vals_result(ev, 1);
                out[0] = res;
                ev.open = out;
                return;
            }
            for (regs_of(ev)[a..][0..want], 0..) |*x, i| x.* = if (i == 0) res else NIL;
            return;
        }
    }

    // Fallback: execute each stage as an ordinary Lua global/method call.
    var cur = base_val;
    var arg_off: usize = 0;
    var call_buf: [ir.PIPE_ARGS_MAX + 1]Value = undefined;
    for (stages[0..stage_count], 0..) |st, si| {
        const site = site_at(lines, datas, st.src);
        const callee = if (si == 0 and first_is_global)
            first_callee
        else
            try lookup_method(ev, cur, st.name, site);
        call_buf[0] = cur;
        for (0..st.arg_count) |j| call_buf[1 + j] = arg_vals[arg_off + j];
        arg_off += st.arg_count;
        const call_args = call_buf[0 .. 1 + st.arg_count];
        if (ev.cs.top != .none) ev.cs.line = st.line;
        try tick(ev, st.line);
        const is_last = si == stage_count - 1;
        ev.lua_call = true;
        ev.call_site = st.src;
        ev.call_discard = is_last and want == 0;
        ev.tail_call = is_last and is_tail;
        const results = blk: {
            if (callee.kind == .function) {
                break :blk try call_function(ev, callee.u.func, call_args);
            }
            const t = try meta.call_target(ev, callee, call_args) orelse
                return call_error(ev, st.src, callee);
            break :blk try call_function(ev, t.f, t.args);
        };
        if (is_last) {
            if (want == ir.OPEN) {
                ev.open = results;
                return;
            }
            for (regs_of(ev)[a..][0..want], 0..) |*x, i| {
                x.* = if (i < results.len) results[i] else NIL;
            }
            return;
        }
        cur = if (results.len > 0) results[0] else NIL;
    }
}

/// No `try_leave` stops the run (`run_ir`).
const NO_STOP: u32 = std.math.maxInt(u32);

fn run_try_body(
    ev: *Eval,
    f: ir.Fn,
    a: u32,
    start: u32,
    chunk: bool,
    leave: u32,
    lazy_mark: u32,
) Error!Value {
    const end = try run_ir(ev, f, start, chunk, leave);
    // an expression has no return and no end of the instructions before its `try_leave`
    assert(end == null);
    const open = f.b[leave] & ir.ARGS_OPEN != 0;
    const v = if (!open) regs_of(ev)[a + 1] else if (ev.open.len > 0) ev.open[0] else NIL;
    if (ev.lazy_created > lazy_mark) {
        if (ev.on_force_values) |force_vals| {
            try force_vals(ev, &.{v});
        } else {
            try force_all_lazy(ev);
        }
    }
    return v;
}

/// `try(expr)` (ir.zig `try_enter` at R[a]): the expression's instructions from `start` to the
/// `try_leave` at pc `leave` run in the running frame as pcall runs a function. An error closes
/// the `<close>` values of the calls it left and gives the failure value; the engine's own
/// limits and a stopped run pass, as through pcall. The expression is one host recursion
/// level, counted as a call's.
fn try_region(ev: *Eval, f: ir.Fn, a: u32, start: u32, leave: u32, chunk: bool) Error!Value {
    const cs = &ev.cs;
    assert(start <= leave);
    assert(f.tags[leave] == .try_leave);
    try check_stop(ev, 0);
    if (ev.depth >= CALL_DEPTH_MAX) {
        @branchHint(.cold);
        return rt_error(ev, current_line(ev), "stack overflow");
    }
    const nframes = cs.frames.len;
    const depth = ev.depth;
    const tbase = cs.tbc.items.len;
    const line = cs.line;
    ev.depth += 1;
    ev.protected += 1;
    const lazy_mark = ev.lazy_created;
    const v = run_try_body(ev, f, a, start, chunk, leave, lazy_mark) catch |e| {
        ev.protected -= 1;
        ev.depth -= 1;
        // the engine's own limits are not Lua errors
        if (e != error.LuaError or ev.unsupported) return e;
        try check_stop(ev, 0);
        assert(cs.frames.len == nframes);
        assert(ev.depth == depth);
        var err = ev.err;
        ev.err = NIL;
        if (cs.tbc.items.len > tbase) {
            err = (try close.tbc_close(ev, tbase, err, true)).err;
            if (ev.unsupported) return error.LuaError;
            ev.err = NIL;
        }
        cs.line = line;
        if (ev.on_try_error) |shape| return shape(ev, err);
        return try_failure(ev, err);
    };
    ev.protected -= 1;
    ev.depth -= 1;
    try check_stop(ev, 0);
    return try_value(ev, v);
}

/// The value `try(expr)` gives for the value `v` of its expression.
pub fn try_value(ev: *Eval, v: Value) Error!Value {
    if (ev.on_try_value) |shape| return shape(ev, v);
    return v;
}

/// The failure value of `try(expr)` with no embedder shape: `ok = false`, the error value in
/// `error`, its message in `text` ("" for an error value that is not a string), and empty
/// `rows`, `items` and `lines`, so a script reads `.ok` and walks a list with no type check.
fn try_failure(ev: *Eval, err: Value) Error!Value {
    const t = try value.new_table(&ev.o, ev.arena, 0, .none);
    const text = if (err.kind == .string) err else try value.str_copy(&ev.o, ev.arena, "");
    try value.raw_set_str(&ev.o, ev.arena, t, "ok", value.FALSE);
    try value.raw_set_str(&ev.o, ev.arena, t, "text", text);
    try value.raw_set_str(&ev.o, ev.arena, t, "error", err);
    for ([_][]const u8{ "rows", "items", "lines" }) |key| {
        const list = try value.new_table(&ev.o, ev.arena, 0, .none);
        try value.raw_set_str(&ev.o, ev.arena, t, key, value.table_value(list));
    }
    return value.table_value(t);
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
    ev.call_discard = want == 0;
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
            return rt_errorf(
                ev,
                line,
                "attempt to call a {s} value (for iterator 'for iterator')",
                .{value.type_name(f)},
            );
        fid = t.f;
        call_args = t.args;
    }
    ev.lua_call = true;
    const out = call_function_named(ev, fid, call_args, "for iterator") catch |e| {
        // pairs(nil) fails at the loop's first step: the note names the argument of pairs.
        const over_nil = call_args.len > 0 and call_args[0].kind == .nil;
        const by_next = ev.next_fn.kind == .function and ev.next_fn.u.func == fid;
        if (e == error.LuaError and over_nil and by_next) try origin.call_arg(ev, "pairs", 0, NIL);
        return e;
    };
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
