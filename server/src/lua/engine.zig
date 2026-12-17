//! One run of a chunk: the run arena behind the memory guard, the parse, the libraries, the
//! main chunk, and the end of the run (a returned value shown, an error sent as an error
//! output). Every effect goes through the host (host.zig).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");
const eval = @import("eval.zig");
const eval_ast = @import("eval_ast.zig");
const ir = @import("ir.zig");
const host = @import("host.zig");
const lib = @import("lib.zig");
const Parser = @import("parser.zig");
const Lexer = @import("lexer.zig");
const origin = @import("origin.zig");

const Eval = eval.Eval;
const Value = value.Value;
const Error = value.Error;

/// The run's bound is this many times the live limit: the arena never frees, so the bound
/// counts every byte allocated, live or not.
pub const MEM_BOUND_FACTOR: usize = 4;
/// The default live limit of a run: a run without its own limit (a project script, a test
/// output parser) stops with "not enough memory" past it, as a codemode run does.
pub const MEM_LIMIT_RUN: usize = 256 << 20;

/// Counts every byte the run allocates. An allocation past the bound is still made; the next
/// step stops the run (mem_check).
pub const MemGuard = struct {
    inner: Allocator,
    used: usize = 0,
    limit: usize,
    over: bool = false,

    pub fn allocator(g: *MemGuard) Allocator {
        return .{ .ptr = g, .vtable = &GUARD_VTABLE };
    }
};

const GUARD_VTABLE: Allocator.VTable = .{
    .alloc = guard_alloc,
    .resize = guard_resize,
    .remap = guard_remap,
    .free = guard_free,
};

fn guard_alloc(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
    const g: *MemGuard = @ptrCast(@alignCast(ctx));
    const p = g.inner.rawAlloc(len, alignment, ret_addr) orelse return null;
    g.used += len;
    if (g.used > g.limit) g.over = true;
    return p;
}

fn guard_resize(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) bool {
    const g: *MemGuard = @ptrCast(@alignCast(ctx));
    if (!g.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
    // a resize that grows in place adds only the growth
    if (new_len > memory.len) g.used += new_len - memory.len;
    if (g.used > g.limit) g.over = true;
    return true;
}

fn guard_remap(
    ctx: *anyopaque,
    memory: []u8,
    alignment: std.mem.Alignment,
    new_len: usize,
    ret_addr: usize,
) ?[*]u8 {
    const g: *MemGuard = @ptrCast(@alignCast(ctx));
    const p = g.inner.rawRemap(memory, alignment, new_len, ret_addr) orelse return null;
    if (new_len > memory.len) g.used += new_len - memory.len;
    if (g.used > g.limit) g.over = true;
    return p;
}

fn guard_free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
    const g: *MemGuard = @ptrCast(@alignCast(ctx));
    g.inner.rawFree(memory, alignment, ret_addr);
}

/// The run's guard; null for another allocator (a test's).
pub fn mem_guard(a: Allocator) ?*MemGuard {
    if (a.vtable != &GUARD_VTABLE) return null;
    return @ptrCast(@alignCast(a.ptr));
}

/// How a run ended.
pub const End = union(enum) {
    /// The chunk ran to its end.
    done,
    /// A syntax error, an uncaught error or a limit: the error output says which.
    failed,
    /// The host's stop ended it.
    stopped,
    /// The script library's exit ended it with this code.
    exited: i64,
};

pub const Options = struct {
    /// The chunk's name as `load` takes it: "@path" names a file (messages show "path:LINE:"),
    /// "=text" is shown as it is, any other text as `[string "text"]`.
    chunk: []const u8 = "codemode",
    /// The live memory limit of the run.
    mem_limit: usize = MEM_LIMIT_RUN,
    /// Installs the embedder's libraries after the base libraries (the script library).
    setup: ?*const fn (ev: *Eval) Error!void = null,
    /// Given to `setup` as `Eval.lib_ctx`.
    lib_ctx: ?*anyopaque = null,
    /// Takes the chunk's returned values instead of the `result` output (a plugin's entry
    /// returns its dispatch function, which the embedder calls in the same run).
    on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void = null,
    /// The check after the setup, before the chunk runs: a text ends the run as its error
    /// (codemode's name check against the globals the setup made).
    check: ?*const fn (ev: *Eval, tree: *const ast.Ast) Error!?[]const u8 = null,
    /// A type error that ends the run gets its note (origin.zig): codemode's runs.
    notes: bool = false,
    /// A failed main chunk leaves its locals in `Eval.kept_slots` (codemode's resume).
    keep: bool = false,
    /// Given as `Eval.prelude_sites`: off for a script file, which has no codemode prelude.
    prelude_sites: bool = true,
};

/// Runs `source` as one chunk. Text, console lines and the returned value go to the host as
/// outputs; an error goes as one output of kind `err`.
pub fn run(gpa: Allocator, h: host.Host, source: []const u8, options: Options) Error!End {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var guard: MemGuard = .{
        .inner = arena_state.allocator(),
        .limit = MEM_BOUND_FACTOR * options.mem_limit,
    };
    const arena = guard.allocator();
    if (source.len > ast.SOURCE_MAX) return fail(h, "source exceeds 1 MiB");
    var p: Parser = undefined;
    p.init(gpa);
    defer p.deinit();
    if (!try p.parse(source, .{ .chunk = options.chunk })) {
        const m = p.err().message;
        return fail(h, if (m.len > 0) m else "the script does not parse");
    }
    var ev: Eval = undefined;
    return run_tree_at(arena, &ev, h, p.ast, options);
}

/// Runs a chunk the caller parsed already: the parse that checked the script is the one that
/// runs (codemode's syntax gate and static check use the same tree). `tree` lives for the call.
pub fn run_tree(gpa: Allocator, h: host.Host, tree: ast.Ast, options: Options) Error!End {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var guard: MemGuard = .{
        .inner = arena_state.allocator(),
        .limit = MEM_BOUND_FACTOR * options.mem_limit,
    };
    var ev: Eval = undefined;
    return run_tree_at(guard.allocator(), &ev, h, tree, options);
}

/// `run_tree` in the caller's run arena and evaluator: both outlive the call, so a failed run
/// can go on (`resume_tree`). `tree` lives as long as the evaluator.
pub fn run_tree_at(
    arena: Allocator,
    ev: *Eval,
    h: host.Host,
    tree: ast.Ast,
    options: Options,
) Error!End {
    if (tree.nodes.len > ast.NODES_MAX) {
        const m = try arena.print(
            "the script is over {d} syntax nodes; split it into more runs",
            .{ast.NODES_MAX},
        );
        return fail(h, m);
    }
    try ev.init(arena, h);
    // the file buffers count against the run's memory bound, as its values do
    ev.io.core.gpa = arena;
    defer if (!options.keep) ev.io.core.deinit_files();
    ev.lib_ctx = options.lib_ctx;
    ev.prelude_sites = options.prelude_sites;
    ev.notes = options.notes;
    ev.keep = options.keep;
    // the suspended coroutines' threads end before the run arena goes
    defer @import("coroutine.zig").shutdown(ev);
    try lib.setup(ev);
    if (options.setup) |setup| try setup(ev);
    if (options.check) |check| {
        if (try check(ev, &tree)) |message| return fail(h, message);
    }
    ev.main = chunk_func(ev, tree, options.chunk) catch |e| switch (e) {
        error.TooLarge => return fail(h, try too_large(arena)),
        else => |x| return x,
    };
    return run_main(ev, options.on_return);
}

/// The refusal of a script with a function over `ir.INSTS_MAX` instructions.
fn too_large(arena: Allocator) Allocator.Error![]const u8 {
    return arena.print(
        "the script is over {d} instructions in one function; split it",
        .{ir.INSTS_MAX},
    );
}

/// Runs `tree`'s main chunk again in the evaluator of a failed run (`run_tree_at`): the globals
/// and every value stay, the top-level statements before `from` do not run, and the chunk's
/// first slots hold `slots` (the locals those statements declared). The setup does not run
/// again; `options.lib_ctx` and `h` replace the old run's. `tree` lives as long as `ev`.
pub fn resume_tree(
    ev: *Eval,
    h: host.Host,
    tree: ast.Ast,
    from: u32,
    slots: []const Value,
    options: Options,
) Error!End {
    assert(ev.cs.frames.len == 0);
    assert(ev.cs.vtop == 0);
    assert(ev.co.list.len <= 1);
    defer @import("coroutine.zig").shutdown(ev);
    ev.host = h;
    ev.lib_ctx = options.lib_ctx;
    ev.prelude_sites = options.prelude_sites;
    ev.keep = options.keep;
    ev.kept_slots = null;
    // The state of one run starts again.
    ev.err = value.NIL;
    ev.chunk_error = null;
    ev.skip_stmt = false;
    ev.unsupported = false;
    ev.stopped = false;
    ev.exit_code = null;
    ev.note = .{};
    ev.ret = &.{};
    ev.depth = 0;
    ev.ticks = 0;
    ev.output = 0;
    ev.outputs = 0;
    ev.protected = 0;
    ev.msgh.clearRetainingCapacity();
    ev.cs.tbc.clearRetainingCapacity();
    ev.cs.slots.clearRetainingCapacity();
    ev.lua_call = false;
    ev.tail_call = false;
    ev.builtin_lua = false;
    ev.call_site = 0;
    if (tree.nodes.len > ast.NODES_MAX) {
        const m = try ev.arena.print(
            "the script is over {d} syntax nodes; split it into more runs",
            .{ast.NODES_MAX},
        );
        return fail(h, m);
    }
    ev.main = chunk_func(ev, tree, options.chunk) catch |e| switch (e) {
        error.TooLarge => return fail(h, try too_large(ev.arena)),
        else => |x| return x,
    };
    ev.resume_from = from;
    ev.resume_slots = slots;
    return run_main(ev, options.on_return);
}

/// Runs the main chunk of an evaluator its embedder set up (`ev.main` is set) to the end of
/// the run: the end hooks, the returned values, and an error as one error output.
pub fn run_main(
    ev: *Eval,
    on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void,
) Error!End {
    assert(ev.main != .none);
    finish_run(ev, on_return) catch |e| switch (e) {
        error.LuaError => {
            if (ev.exit_code) |code| return .{ .exited = code };
            const msg = if (ev.err.kind == .string) try origin.with_note(
                ev,
                value.as_str(&ev.o, ev.err),
            ) else "Lua failed";
            _ = try fail(ev.host, msg);
            return if (ev.stopped) .stopped else .failed;
        },
        else => |x| return x,
    };
    return .done;
}

fn fail(h: host.Host, msg: []const u8) Error!End {
    try h.out(.err, msg);
    return .failed;
}

/// The main proto's function, named `chunk`; its _ENV upvalue holds the globals.
pub fn chunk_func(
    ev: *Eval,
    tree: ast.Ast,
    chunk: []const u8,
) (Error || error{TooLarge})!value.FuncId {
    const code = try eval_ast.code_init(&ev.o, ev.arena, tree);
    return main_func(ev, code, chunk, eval_ast.proto_of(&code, tree.main).upvals.len);
}

/// The function of `code`'s main proto with `upvals` upvalues, the first one _ENV.
fn main_func(
    ev: *Eval,
    code_parsed: eval_ast.Code,
    chunk: []const u8,
    upvals: usize,
) Error!value.FuncId {
    var code = code_parsed;
    code.chunk = try @import("parser.zig").chunk_id(ev.arena, chunk);
    code.source = try ev.arena.dupe(u8, chunk);
    const cid = try ev.add_code(code);
    const cells = try ev.arena.alloc(value.CellId, upvals);
    for (cells) |*cell| cell.* = try eval.new_cell(ev, value.NIL);
    if (cells.len > 0) ev.o.cells.items[@backingInt(cells[0])] = value.table_value(ev.globals);
    const id: value.FuncId = @fromBackingInt(@as(u32, @intCast(ev.o.funcs.len)));
    try ev.o.funcs.append(ev.arena, .{ .proto = code.tree.main, .code = cid, .upvals = cells });
    return id;
}

/// The chunk, the end hooks of the libraries, then its first returned value shown as an output
/// of kind `result`.
fn finish_run(
    ev: *Eval,
    on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void,
) Error!void {
    const r = try eval.exec_chunk(ev, ev.main);
    return finish_values(ev, r, on_return);
}

fn finish_values(
    ev: *Eval,
    r: []const Value,
    on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void,
) Error!void {
    if (ev.at_end) |at_end| try at_end(ev);
    if (on_return) |take| return take(ev, r);
    const v = if (r.len > 0) r[0] else value.NIL;
    if (v.kind == .nil) return;
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const s = try host.show(ev, v, &buf);
    try host.out(ev, .result, s);
}

/// How a streamed run ended.
pub const StreamEnd = struct {
    end: End,
    /// The top-level statements that started.
    statements: u32 = 0,
    /// The source did not parse; the `statements` before the error ran.
    syntax_error: bool = false,
    /// Bytes charged to the engine memory guard before the run arena is destroyed.
    memory_bytes: usize = 0,
    /// Reserved bytes of the JSON buffer before the run arena is destroyed.
    native_scratch_capacity: usize = 0,
};

/// The check before a batch of streamed statements runs (codemode's static and pre-run checks).
pub const StreamGate = struct {
    context: *anyopaque,
    check: *const fn (context: *anyopaque, batch: Batch) Error!Verdict,

    pub const Batch = struct {
        /// The parse so far.
        tree: *const ast.Ast,
        /// The run's evaluator, for the call: the globals the setup made.
        ev: *const Eval,
        /// The statements not run yet were parsed into the nodes from this one.
        first_node: u32,
        /// The main chunk's statements so far, the batch's last: valid during the check.
        statements: []const ast.NodeId,
        /// No statement comes after these.
        last: bool,
        /// The source has ended: `tree.source` is all of it.
        ended: bool,
    };

    pub const Verdict = union(enum) {
        run,
        /// The statements wait; the next check covers them too. Not for the last batch.
        hold,
        /// The run ends with this error; the statements that ran keep their effects.
        stop: []const u8,
    };
};

/// Runs a source that grows while it runs (`Lexer.Source`). Each complete top-level statement
/// runs as soon as the parser has it and `gate` lets it, in one Eval: the main chunk's locals
/// and the globals stay from one statement to the next. A statement is complete when the token
/// after it is read. A main-block goto without its label holds its statement and the next ones;
/// a `return` runs once the token after it is read. A syntax error ends the run; the statements
/// that ran keep their effects. After a `return` ran, the run ends with its values: the rest
/// is parsed, not run, and its syntax error does not count.
pub fn run_streamed(
    gpa: Allocator,
    h: host.Host,
    source: Lexer.Source,
    options: Options,
    gate: ?StreamGate,
) Error!StreamEnd {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var guard: MemGuard =
        .{ .inner = arena_state.allocator(), .limit = MEM_BOUND_FACTOR * options.mem_limit };
    var ev: Eval = undefined;
    var s = try run_streamed_at(gpa, guard.allocator(), &ev, h, source, options, gate);
    s.memory_bytes = guard.used;
    return s;
}

/// `run_streamed` in the caller's run arena and evaluator: both outlive the call, so a failed
/// run can go on (`resume_tree`, with `options.keep`). `gpa` holds the parse of the stream; with
/// `options.keep` it is the kept run's memory and the parse stays: a function the run made reads
/// its code after the call.
pub fn run_streamed_at(
    gpa: Allocator,
    arena: Allocator,
    ev: *Eval,
    h: host.Host,
    source: Lexer.Source,
    options: Options,
    gate: ?StreamGate,
) Error!StreamEnd {
    var p: Parser = undefined;
    p.init(gpa);
    defer if (!options.keep) p.deinit();
    try ev.init(arena, h);
    ev.io.core.gpa = arena;
    defer if (!options.keep) ev.io.core.deinit_files();
    ev.lib_ctx = options.lib_ctx;
    ev.prelude_sites = options.prelude_sites;
    ev.notes = options.notes;
    ev.keep = options.keep;
    // the suspended coroutines' threads end before the run arena goes
    defer @import("coroutine.zig").shutdown(ev);
    try lib.setup(ev);
    if (options.setup) |setup| try setup(ev);
    var s: StreamEnd = .{ .end = .done };
    stream_main(ev, &p, source, options, gate, &s) catch |e| switch (e) {
        error.LuaError => {
            if (ev.exit_code) |code| {
                s.end = .{ .exited = code };
            } else {
                const msg = if (ev.err.kind == .string) try origin.with_note(
                    ev,
                    value.as_str(&ev.o, ev.err),
                ) else "Lua failed";
                _ = try fail(h, msg);
                s.end = if (ev.stopped) .stopped else .failed;
            }
        },
        else => |x| return x,
    };
    s.native_scratch_capacity = ev.json_buf.capacity;
    return s;
}

/// The parse and the run of the statements, batch by batch.
fn stream_main(
    ev: *Eval,
    p: *Parser,
    source: Lexer.Source,
    options: Options,
    gate: ?StreamGate,
    s: *StreamEnd,
) Error!void {
    const chunk = options.chunk;
    if (!try p.stream_begin(source, .{ .chunk = chunk })) return stream_syntax(ev, p, s, false);
    if (p.ast.source.len > ast.SOURCE_MAX) return stream_error(ev, "source exceeds 1 MiB", false);
    const code = try eval_ast.code_open(&ev.o, ev.arena, p.ast);
    // The main function's one upvalue is _ENV (parser.zig chunk_open).
    ev.main = try main_func(ev, code, chunk, 1);
    const cid = @backingInt(ev.o.funcs.items(.code)[@backingInt(ev.main)]);
    try eval.stream_open(ev, ev.main);
    var returned: ?[]const Value = null;
    var first_node: u32 = @intCast(p.ast.nodes.len);
    var captures: StreamCaptures = .{};
    var lowering: ir.Stream = .init(ev.arena);
    // Each step parses at least one statement or ends: bounded by the source.
    while (true) {
        const step = try p.stream_next();
        if (step == .failed) {
            if (returned != null) break;
            return stream_syntax(ev, p, s, true);
        }
        if (p.ast.source.len > ast.SOURCE_MAX) return stream_error(
            ev,
            "source exceeds 1 MiB",
            true,
        );
        if (p.ast.nodes.len > ast.NODES_MAX) {
            const m = try ev.arena.print("the script is over {d} syntax nodes; split it into " ++
                "more runs", .{ast.NODES_MAX});
            return stream_error(ev, m, true);
        }
        try eval_ast.code_grow(&ev.o, ev.arena, &ev.codes.items[cid], p.ast);
        const last = step == .done;
        // After a `return` ran, the rest is parsed for its syntax only.
        if (returned == null) {
            const batch: StreamGate.Batch = .{
                .tree = &p.ast,
                .ev = ev,
                .first_node = first_node,
                .statements = p.stream_statements(),
                .last = last,
                .ended = p.lx.source == null,
            };
            const verdict: StreamGate.Verdict = if (gate) |g| try g.check(
                g.context,
                batch,
            ) else .run;
            switch (verdict) {
                .hold => assert(!last),
                .stop => |message| return stream_error(ev, message, true),
                .run => {
                    first_node = @intCast(p.ast.nodes.len);
                    const list = p.stream_statements();
                    const start = s.statements;
                    s.statements = @intCast(list.len);
                    try captures.update(ev, p);
                    const nslots = p.stream_slots();
                    const code_ir = lowering.batch(
                        &ev.codes.items[cid],
                        list,
                        start,
                        nslots,
                    ) catch |e| switch (e) {
                        error.TooLarge => return stream_error(ev, try too_large(ev.arena), true),
                        error.OutOfMemory => return error.OutOfMemory,
                    };
                    returned = eval.stream_run(ev, start, nslots, code_ir) catch |e| {
                        if (e != error.LuaError or ev.unsupported) return e;
                        return eval.stream_fail(ev);
                    };
                },
            }
        }
        if (last) break;
    }
    const r = try eval.stream_close(ev, returned orelse &.{});
    return finish_values(ev, r, options.on_return);
}

/// The main chunk's locals that ran as plain values. A function of a later batch can capture
/// such a local: its value then moves to a cell before that batch runs.
const StreamCaptures = struct {
    /// Not captured when their statements ran.
    plain: std.ArrayList(ast.VarId) = .empty,
    /// The variables of the parse that `plain` has seen.
    seen: usize = 0,

    fn update(captures: *StreamCaptures, ev: *Eval, p: *const Parser) Error!void {
        const vars = p.ast.vars.items;
        var kept: usize = 0;
        for (captures.plain.items) |v| {
            if (vars[v].flags.captured) {
                try eval.stream_capture(ev, @intCast(vars[v].slot));
            } else {
                captures.plain.items[kept] = v;
                kept += 1;
            }
        }
        captures.plain.shrinkRetainingCapacity(kept);
        // A variable of a nested block is out of scope after its batch: no later function
        // captures it, so its entry stays plain.
        for (captures.seen..vars.len) |v| {
            if (v == 0 or vars[v].proto != p.ast.main or vars[v].flags.captured) continue;
            try captures.plain.append(ev.arena, @intCast(v));
        }
        captures.seen = vars.len;
    }
};

/// The parse failed: a syntax error, or the end of a source cut by the host's stop.
fn stream_syntax(ev: *Eval, p: *const Parser, s: *StreamEnd, open: bool) Error!void {
    if (ev.host.stop()) {
        ev.stopped = true;
        ev.err = try value.str_copy(&ev.o, ev.arena, "the run was stopped");
        return error.LuaError;
    }
    s.syntax_error = true;
    const m = p.err().message;
    return stream_error(ev, if (m.len > 0) m else "the script does not parse", open);
}

/// Ends the run with `msg` as its error; an open chunk closes its `<close>` values first.
fn stream_error(ev: *Eval, msg: []const u8, open: bool) Error!void {
    ev.err = try value.str_copy(&ev.o, ev.arena, msg);
    if (open) return eval.stream_fail(ev);
    return error.LuaError;
}

/// Runs `source` with text, results and the error on `out`, console lines on `console`: 0 when
/// the chunk ran to its end, else 1.
pub fn run_to(
    gpa: Allocator,
    source: []const u8,
    out: *std.Io.Writer,
    console: *std.Io.Writer,
) Error!u8 {
    var w: host.WriterHost = .{ .text = out, .console = console, .err = out };
    const end = try run(gpa, w.host(), source, .{});
    return if (end == .done) 0 else 1;
}

const testing = std.testing;

fn expect_run(source: []const u8, expected: []const u8, code: u8) !void {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(testing.allocator);
    defer console.deinit();
    const rc = try run_to(testing.allocator, source, &out.writer, &console.writer);
    try testing.expectEqualStrings(expected, out.written());
    try testing.expectEqual(code, rc);
}

test "a run prints, returns and fails" {
    try expect_run("print('a', 1, 2.5, true, nil)", "a 1 2.5 true nil\n", 0);
    try expect_run("return 1 + 2", "3\n", 0);
    try expect_run(
        "local function f(n) if n < 2 then return n end return f(n-1) + f(n-2) end print(f(20))",
        "6765\n",
        0,
    );
    try expect_run(
        "local t = {} print(t.x.y)",
        "error: [string \"codemode\"]:1: attempt to index a nil value (field 'x')\n",
        1,
    );
    try expect_run(
        "undefined_fn()",
        "error: [string \"codemode\"]:1: attempt to call a nil value (global 'undefined_fn')\n",
        1,
    );
    try expect_run(
        "print(type())",
        "error: [string \"codemode\"]:1: bad argument #1 to 'type' (value expected)\n",
        1,
    );
}

test "constant keys hashed once find the same entries as computed keys" {
    // Globals, fields, methods and constructor keys use the hash in the Code; a computed key
    // ("k" .. "x") hashes at each lookup. Both reach one entry, also through the metamethods.
    try expect_run(
        \\local t = {kx = 1, ["ky"] = 2}
        \\t.kz = 3
        \\local k = "k"
        \\print(t[k .. "x"], t.ky, t[k .. "z"])
        \\t[k .. "x"] = 10
        \\print(t.kx, ("ab"):upper())
        \\local log = {}
        \\local p = setmetatable({}, {__index = function(_, key) return key end, __newindex = function(_, key, v) log[#log + 1] = key .. v end})
        \\p.w = 1
        \\print(p.v, log[1], rawget(p, "w"))
        \\function g() return "g" end
        \\print(_G["g"](), g())
        \\local o = {n = 0} function o:inc() self.n = self.n + 1 return self end
        \\print(o:inc():inc().n)
    ,
        "1 2 3\n10 AB\nv w1 nil\ng g\n2\n",
        0,
    );
}

test "assignments and local lists keep their order on the value stack" {
    // Ten targets (past any small buffer); a __newindex that runs Lua (and assigns) while the
    // places and values are on the stack; a call last gives all its values.
    try expect_run(
        \\local log = {}
        \\local p = setmetatable({}, {__newindex = function(t, k, v)
        \\  local a, b = k, v
        \\  log[#log + 1] = a .. "=" .. b
        \\  rawset(t, k, v)
        \\end})
        \\local function three() return 7, 8, 9 end
        \\local a, b, c, d, e, f, g, h, i, j = 1, 2, 3, 4, 5, 6, 7, 8, three()
        \\print(a, b, c, d, e, f, g, h, i, j)
        \\p.x, p.y, a, p.z, b, c, d, e, f, g = 1, 2, 3, three()
        \\print(table.concat(log, " "), a, b, c, d, e, f, g)
        \\local x = three()
        \\x, p.w = three()
        \\print(x, p.w, log[#log])
    ,
        "1 2 3 4 5 6 7 8 7 8\n" ++
            "z=7 y=2 x=1 3 8 9 nil nil nil nil\n" ++
            "7 8 w=8\n",
        0,
    );
}

test "closures get a fresh cell per iteration" {
    try expect_run(
        \\local fs = {}
        \\for i = 1, 3 do fs[i] = function() return i end end
        \\print(fs[1](), fs[2](), fs[3]())
        \\local function counter() local n = 0 return function() n = n + 1 return n end end
        \\local c = counter() c() print(c(), #fs, "x" .. 1 .. 2.0)
    , "1 2 3\n2 3 x12.0\n", 0);
}

test "pcall, error levels, assert and select" {
    try expect_run(
        \\local function b() error("B", 2) end
        \\print(pcall(function() b() end))
        \\print(pcall(error, {}), pcall(error, "m", 0), select("#", pcall(assert, false, {})))
        \\print(select(-1, 1, 2), pcall(select, 0))
        \\assert(false, "end")
    ,
        \\false [string "codemode"]:2: B
        \\false false 2
        \\2 false [string "codemode"]:4: bad argument #1 to 'select' (index out of range)
        \\error: [string "codemode"]:5: end
        \\
    , 1);
    try expect_run("error({})", "error: Lua failed\n", 1);
}

test "metamethods, <close>, goto and xpcall" {
    try expect_run(
        \\local V = {}
        \\V.__index = function(t, k) return k .. "!" end
        \\V.__add = function(a, b) return "add" end
        \\V.__close = function(o, e) print("close", e) end
        \\local x = setmetatable({}, V)
        \\print(x.a, x + 1, rawget(x, "a"), getmetatable(x) == V)
        \\print(pcall(function() local c <close> = x; error("e", 0) end))
        \\local i = 0
        \\::top:: i = i + 1 if i < 3 then goto top end
        \\print(i, xpcall(function() error("x", 0) end, function(m) return "H:" .. m end))
    ,
        \\a! add nil true
        \\close e
        \\false e
        \\3 false H:x
        \\
    , 0);
}

test "a break, a goto or a return out of nested <close> blocks closes innermost first" {
    try expect_run(
        \\local function C(n) return setmetatable({}, {__close = function(_, e) print("close", n, e) end}) end
        \\local function E(n) return setmetatable({}, {__close = function(_, e) print("close", n, e) error(n, 0) end}) end
        \\print(pcall(function()
        \\  while true do
        \\    local a <close> = C("a")
        \\    do
        \\      local b <close> = E("b")
        \\      do local c <close> = C("c") break end
        \\    end
        \\  end
        \\end))
        \\local function g()
        \\  do
        \\    local a <close> = C("a")
        \\    do local b <close> = C("b") goto out end
        \\  end
        \\  ::out::
        \\  return "g"
        \\end
        \\print(g())
        \\local function h()
        \\  local a <close> = C("a")
        \\  do local b <close> = C("b") do local c <close> = C("c") return "h" end end
        \\end
        \\print(h())
    ,
        \\close c nil
        \\close b nil
        \\close a b
        \\false b
        \\close b nil
        \\close a nil
        \\g
        \\close c nil
        \\close b nil
        \\close a nil
        \\h
        \\
    , 0);
}

/// A source that grows by pieces: each `more` gives one more piece and notes the output so far.
const Pieces = struct {
    text: []const u8,
    ends: []const usize,
    given: usize = 0,
    out: *std.Io.Writer.Allocating,
    /// The output when piece `i` was asked for.
    seen: [4][]const u8 = @splat(""),

    fn more(context: *anyopaque, known: usize) []const u8 {
        const pieces: *Pieces = @ptrCast(@alignCast(context));
        if (pieces.given == pieces.ends.len) return pieces.text;
        assert(known <= pieces.ends[pieces.given]);
        pieces.seen[pieces.given] = testing.allocator.dupe(u8, pieces.out.written()) catch "";
        pieces.given += 1;
        return pieces.text[0..pieces.ends[pieces.given - 1]];
    }

    fn deinit(pieces: *Pieces) void {
        for (pieces.seen) |s| if (s.len > 0) testing.allocator.free(s);
    }
};

fn expect_streamed(
    text: []const u8,
    ends: []const usize,
    expected: []const u8,
) !struct { StreamEnd, Pieces } {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: host.WriterHost = .{ .text = &out.writer, .console = &out.writer, .err = &out.writer };
    var pieces: Pieces = .{ .text = text, .ends = ends, .out = &out };
    const end = try run_streamed(
        testing.allocator,
        w.host(),
        .{ .context = &pieces, .more = Pieces.more },
        .{},
        null,
    );
    try testing.expectEqualStrings(expected, out.written());
    pieces.out = undefined;
    return .{ end, pieces };
}

test "a streamed run runs each statement when it is complete and keeps the main chunk's locals" {
    const text = "print('one')\nlocal a = 1\nprint(a + 1)\nreturn a\n";
    var r = try expect_streamed(text, &.{ 25, text.len }, "one\n2\n1\n");
    defer r[1].deinit();
    try testing.expect(r[0].end == .done);
    try testing.expectEqual(@as(u32, 4), r[0].statements);
    // The first statement ran before the second piece came; `local a` waited for `print`.
    try testing.expectEqualStrings("", r[1].seen[0]);
    try testing.expectEqualStrings("one\n", r[1].seen[1]);
}

test "a streamed run: a function of a later batch captures a local of an earlier one" {
    const text =
        "local n = 1\nprint(n)\nlocal function f() n = n + 1 return n end\nprint(f(), n)\n";
    var r = try expect_streamed(text, &.{ 21, text.len }, "1\n2 2\n");
    defer r[1].deinit();
    try testing.expect(r[0].end == .done);
    // `local n` ran as a plain value before the function that captures it came.
    try testing.expectEqualStrings("", r[1].seen[1]);
}

test "a streamed run: a goto back to an earlier batch after a later batch captured a local" {
    // `n = n + 1` was lowered while n was a plain value; the second batch moves n to a cell,
    // and the goto closes `c` before the first batch's code runs again.
    const text =
        \\local n = 0
        \\::top::
        \\n = n + 1
        \\print('n', n)
        \\local get = function() return n end
        \\local c <close> = setmetatable({}, {__close = function() print('close', n) end})
        \\if n < 2 then goto top end
        \\print(get())
        \\
    ;
    var r = try expect_streamed(text, &.{ 44, text.len }, "n 1\nclose 1\nn 2\n2\nclose 2\n");
    defer r[1].deinit();
    try testing.expect(r[0].end == .done);
    try testing.expectEqualStrings("", r[1].seen[1]);
}

test "a streamed run holds a statement while its goto has no label" {
    const text = "local i = 0\n::top:: i = i + 1\nif i < 3 then goto top end\nprint('before', " ++
        "i)\ngoto done\nprint('skipped')\n::done:: print(i)\n";
    var r = try expect_streamed(text, &.{ 57, 103, text.len }, "before 3\n3\n");
    defer r[1].deinit();
    try testing.expect(r[0].end == .done);
    // The print before `goto done` ran; the goto and the print after it waited for the label.
    try testing.expectEqualStrings("before 3\n", r[1].seen[2]);
}

test "a streamed run that does not parse at its end keeps what ran" {
    const text = "print('one')\nlocal a = 1\nx = = 2\n";
    var r = try expect_streamed(
        text,
        &.{ 25, text.len },
        "one\nerror: [string \"codemode\"]:3: unexpected symbol near '='\n",
    );
    defer r[1].deinit();
    try testing.expect(r[0].end == .failed);
    try testing.expect(r[0].syntax_error);
    try testing.expectEqual(@as(u32, 2), r[0].statements);
}

test "a streamed main-block return runs once the next token is read and ends the run" {
    const text = "print('one')\nreturn 7\nprint('x')\nx = = 2\n";
    var r = try expect_streamed(text, &.{ 22, text.len }, "one\n7\n");
    defer r[1].deinit();
    try testing.expect(r[0].end == .done);
    try testing.expect(!r[0].syntax_error);
    try testing.expectEqual(@as(u32, 2), r[0].statements);
}

test "a long loop of calls allocates nothing per call" {
    // The arguments of builtins, the results of Lua functions, pcall's results and metamethod
    // arguments are on the value stack. Before, this loop without the pcall and the __add failed
    // with a live limit of 8 MiB (the bound counts every byte allocated); now 1 MiB is enough.
    const source =
        \\local t = {n = 0}
        \\function t:add(x, y) self.n = self.n + 1 return x, y end
        \\local function id(...) return ... end
        \\local V = setmetatable({}, {__add = function(a, b) return b end})
        \\local s = 0
        \\for i = 1, 100000 do
        \\  local a, b = t:add(i, math.abs(-i))
        \\  local ok, c = pcall(id, a)
        \\  s = s + select(2, id(a, b)) + math.max(a, b, 1, 2, 3) + (V + c) - i
        \\end
        \\print(s, t.n)
    ;
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: host.WriterHost = .{ .text = &out.writer, .console = &out.writer, .err = &out.writer };
    const end = try run(testing.allocator, w.host(), source, .{ .mem_limit = 1 << 20 });
    try testing.expectEqualStrings("10000100003 100000\n", out.written());
    try testing.expect(end == .done);
}

test "a run past its memory limit ends with not enough memory, and the next run runs" {
    try testing.expectEqual(@as(usize, 256 << 20), MEM_LIMIT_RUN);
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: host.WriterHost = .{ .text = &out.writer, .console = &out.writer, .err = &out.writer };
    const grow = "local t = {} while true do t[#t + 1] = string.rep('x', 1 << 16) .. #t end";
    const end = try run(testing.allocator, w.host(), grow, .{ .mem_limit = 1 << 20 });
    try testing.expect(end == .failed);
    try testing.expectEqualStrings("error: not enough memory\n", out.written());
    out.clearRetainingCapacity();
    const next = try run(testing.allocator, w.host(), "print('alive')", .{});
    try testing.expect(next == .done);
    try testing.expectEqualStrings("alive\n", out.written());
}

test "deep recursion stops at the call depth" {
    try expect_run(
        "local function f() return 1 + f() end f()",
        "error: [string \"codemode\"]:1: stack overflow\n",
        1,
    );
}

test "try(expr) runs its expression protected and gives the value or the failure table" {
    try expect_run(
        \\local n = 0
        \\local function boom(x) n = n + 1 error("bad " .. x, 0) end
        \\local function two() return 7, 8 end
        \\local r = try(boom("a"))
        \\print(r.ok, r.error, r.text, #r.rows, #r.items, #r.lines, n)
        \\print(try(1 + 2), try("s"), try(nil), try(false), try(two()))
        \\local a, b = try(two())
        \\print(a, b, #{try(two())}, try(("x"):rep(3)))
        \\local up = 10
        \\local function va(...) return try(select("#", ...)), try(...), try(up + n) end
        \\print(va(4, 5))
        \\local e = try(error({code = 1}))
        \\print(e.ok, e.error.code, e.text == "", try(error()).error, try(error(false)).error)
        \\local C = setmetatable({}, {__close = function(_, err) print("close", err) end})
        \\local function h() local c <close> = C; error("e", 0) end
        \\print(try(h()).error)
        \\local function tail() return try(error("t", 0)) end
        \\print(tail().error, try(try(error("in", 0)).error .. "!"))
        \\try(error("dropped", 0))
        \\print(try({}).ok, try(boom) == boom, n)
    ,
        \\false bad a bad a 0 0 0 1
        \\3 s nil false 7
        \\7 nil 1 xxx
        \\2 4 11
        \\false 1 true nil false
        \\close e
        \\e
        \\t in!
        \\nil true 1
        \\
    , 0);
    // after a `try`, an error outside it ends the run
    try expect_run("local r = try(error('a', 0)) error('b' .. r.error, 0)", "error: ba\n", 1);
}

test "try is a name: a local, a changed global and a call with its values are ordinary calls" {
    const one_expression = "try(expr) takes one expression: try(f(x)), not try(f, x); " ++
        "pcall(f, x) calls a function";
    try expect_run(
        \\do local try = function(a, b) return "mine", a, b end print(try(1)) end
        \\local function p(try) return try(2) end
        \\print(p(function(v) return v * 2 end))
        \\local keep = try
        \\try = function(v) return "global", v end
        \\print(try(3))
        \\print(pcall(function() return try(error("eager", 0)) end))
        \\try = keep
        \\print(try(error("y", 0)).ok, keep(5))
        \\print(pcall(keep))
        \\print(pcall(function() return try(print, 1) end))
    ,
        \\mine 1 nil
        \\4
        \\global 3
        \\false eager
        \\false 5
        \\
    ++ "false " ++ one_expression ++ "\nfalse " ++ one_expression ++ "\n", 0);
}

const StopHost = struct {
    polls: u32 = 0,

    fn out(_: *anyopaque, _: host.Kind, _: []const u8) std.Io.Writer.Error!void {}

    fn stop(ctx: *anyopaque) bool {
        const s: *StopHost = @ptrCast(@alignCast(ctx));
        s.polls += 1;
        return s.polls > 2;
    }
};

test "try(expr) does not catch the memory limit or a stopped run" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var w: host.WriterHost = .{ .text = &out.writer, .console = &out.writer, .err = &out.writer };
    const grow =
        \\local t = {}
        \\local function fill() while true do t[#t + 1] = string.rep('x', 1 << 16) .. #t end end
        \\local r = try(fill())
        \\print('caught', r.ok)
    ;
    const end = try run(testing.allocator, w.host(), grow, .{ .mem_limit = 1 << 20 });
    try testing.expect(end == .failed);
    try testing.expectEqualStrings("error: not enough memory\n", out.written());

    var stop_host: StopHost = .{};
    const spin =
        \\local function spin() while true do end end
        \\local r = try(spin())
        \\print('caught', r.ok)
    ;
    const stopped = try run(
        testing.allocator,
        .{ .ctx = &stop_host, .vtable = &.{ .out = StopHost.out, .stop = StopHost.stop } },
        spin,
        .{},
    );
    try testing.expect(stopped == .stopped);
}
