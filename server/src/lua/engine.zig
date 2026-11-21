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
const host = @import("host.zig");
const lib = @import("lib.zig");
const Parser = @import("parser.zig").Parser;

const Eval = eval.Eval;
const Value = value.Value;
const Error = value.Error;

/// The run's bound is this many times the live limit: the arena never frees, so the bound
/// counts every byte allocated, live or not.
pub const MEM_BOUND_FACTOR: usize = 4;
/// The default live limit of a run.
pub const MEM_LIMIT_RUN: usize = 16 << 30;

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

fn guard_resize(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) bool {
    const g: *MemGuard = @ptrCast(@alignCast(ctx));
    if (!g.inner.rawResize(memory, alignment, new_len, ret_addr)) return false;
    // a resize that grows in place adds only the growth
    if (new_len > memory.len) g.used += new_len - memory.len;
    if (g.used > g.limit) g.over = true;
    return true;
}

fn guard_remap(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ret_addr: usize) ?[*]u8 {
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
};

/// Runs `source` as one chunk. Text, console lines and the returned value go to the host as
/// outputs; an error goes as one output of kind `err`.
pub fn run(gpa: Allocator, h: host.Host, source: []const u8, options: Options) Error!End {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var guard: MemGuard = .{ .inner = arena_state.allocator(), .limit = MEM_BOUND_FACTOR * options.mem_limit };
    const arena = guard.allocator();
    if (source.len > ast.SOURCE_MAX) return fail(h, "source exceeds 1 MiB");
    var p: Parser = undefined;
    p.init(gpa);
    defer p.deinit();
    if (!try p.parse(source, .{ .chunk = options.chunk })) {
        const m = p.err().message;
        return fail(h, if (m.len > 0) m else "the script does not parse");
    }
    return run_tree_in(arena, h, p.ast, options);
}

/// Runs a chunk the caller parsed already: the parse that checked the script is the one that
/// runs (codemode's syntax gate and static check use the same tree). `tree` lives for the call.
pub fn run_tree(gpa: Allocator, h: host.Host, tree: ast.Ast, options: Options) Error!End {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var guard: MemGuard = .{ .inner = arena_state.allocator(), .limit = MEM_BOUND_FACTOR * options.mem_limit };
    return run_tree_in(guard.allocator(), h, tree, options);
}

fn run_tree_in(arena: Allocator, h: host.Host, tree: ast.Ast, options: Options) Error!End {
    if (tree.nodes.len > ast.NODES_MAX) {
        const m = try std.fmt.allocPrint(arena, "the script is over {d} syntax nodes; split it into more runs", .{ast.NODES_MAX});
        return fail(h, m);
    }
    var ev: Eval = undefined;
    try ev.init(arena, h);
    ev.lib_ctx = options.lib_ctx;
    // the suspended coroutines' threads end before the run arena goes
    defer @import("coroutine.zig").shutdown(&ev);
    try lib.setup(&ev);
    if (options.setup) |setup| try setup(&ev);
    ev.main = try chunk_func(&ev, tree, options.chunk);
    return run_main(&ev, options.on_return);
}

/// Runs the main chunk of an evaluator its embedder set up (`ev.main` is set) to the end of
/// the run: the end hooks, the returned values, and an error as one error output.
pub fn run_main(ev: *Eval, on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void) Error!End {
    assert(ev.main != .none);
    finish_run(ev, on_return) catch |e| switch (e) {
        error.LuaError => {
            if (ev.exit_code) |code| return .{ .exited = code };
            const msg = if (ev.err.kind == .string) value.as_str(&ev.o, ev.err) else "Lua failed";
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
pub fn chunk_func(ev: *Eval, tree: ast.Ast, chunk: []const u8) Error!value.FuncId {
    var code = try eval_ast.code_init(&ev.o, ev.arena, tree);
    code.chunk = try @import("parser.zig").chunk_id(ev.arena, chunk);
    code.source = try ev.arena.dupe(u8, chunk);
    const cid = try ev.add_code(code);
    const c = &ev.codes.items[@backingInt(cid)];
    const proto = eval_ast.proto_of(c, tree.main);
    const cells = try ev.arena.alloc(value.CellId, proto.upvals.len);
    for (cells) |*cell| cell.* = try eval.new_cell(ev, value.NIL);
    if (cells.len > 0) ev.o.cells.items[@backingInt(cells[0])] = value.table_value(ev.globals);
    const id: value.FuncId = @fromBackingInt(@as(u32, @intCast(ev.o.funcs.len)));
    try ev.o.funcs.append(ev.arena, .{ .proto = tree.main, .code = cid, .upvals = cells });
    return id;
}

/// The chunk, the end hooks of the libraries, then its first returned value shown as an output
/// of kind `result`.
fn finish_run(ev: *Eval, on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void) Error!void {
    const r = try eval.exec_chunk(ev, ev.main);
    if (ev.at_end) |at_end| try at_end(ev);
    if (on_return) |take| return take(ev, r);
    const v = if (r.len > 0) r[0] else value.NIL;
    if (v.kind == .nil) return;
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    const s = try host.show(ev, v, &buf);
    try host.out(ev, .result, s);
}

/// Runs `source` with text, results and the error on `out`, console lines on `console`: 0 when
/// the chunk ran to its end, else 1.
pub fn run_to(gpa: Allocator, source: []const u8, out: *std.Io.Writer, console: *std.Io.Writer) Error!u8 {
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
    try expect_run("local function f(n) if n < 2 then return n end return f(n-1) + f(n-2) end print(f(20))", "6765\n", 0);
    try expect_run("local t = {} print(t.x.y)", "error: [string \"codemode\"]:1: attempt to index a nil value (field 'x')\n", 1);
    try expect_run("undefined_fn()", "error: [string \"codemode\"]:1: attempt to call a nil value (global 'undefined_fn')\n", 1);
    try expect_run("print(type())", "error: [string \"codemode\"]:1: bad argument #1 to 'type' (value expected)\n", 1);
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

test "deep recursion stops at the call depth" {
    try expect_run("local function f() return 1 + f() end f()", "error: [string \"codemode\"]:1: stack overflow\n", 1);
}
