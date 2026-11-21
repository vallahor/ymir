//! An evaluator kept for many runs of one chunk. The libraries, the embedder's setup and the
//! chunk's code are made once, in a template. Each run starts from a copy of the template in
//! the run arena, so a run sees nothing an earlier run changed: globals, library tables,
//! upvalue cells and the random state all come back as the template has them. The copy costs
//! a few memory copies; the library setup and the code of the chunk are not made again.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast = @import("ast.zig");
const value = @import("value.zig");
const eval = @import("eval.zig");
const engine = @import("engine.zig");
const host = @import("host.zig");
const lib = @import("lib.zig");
const lib_math = @import("lib_math.zig");
const coroutine = @import("coroutine.zig");

const Eval = eval.Eval;
const Value = value.Value;
const Error = value.Error;

/// The built-ins with their own state in the template: math.random and math.randomseed.
const STATE_FUNCS_MAX: u32 = 2;
/// The run arena keeps at most this much memory between runs.
const RUN_RETAIN_BYTES: usize = 4 << 20;

pub const Kept = struct {
    template_arena: std.heap.ArenaAllocator,
    run_arena: std.heap.ArenaAllocator,
    template: Eval,

    /// Sets up the libraries, then `setup`, then the code of `tree` under `chunk`. `tree`
    /// must outlive the kept evaluator. The evaluator must not move after this call.
    pub fn init(
        kept: *Kept,
        gpa: Allocator,
        h: host.Host,
        tree: ast.Ast,
        chunk: []const u8,
        setup: ?*const fn (ev: *Eval) Error!void,
    ) (Error || error{TooLarge})!void {
        assert(tree.nodes.len <= ast.NODES_MAX);
        kept.* = .{ .template_arena = .init(gpa), .run_arena = .init(gpa), .template = undefined };
        errdefer kept.deinit();
        const arena = kept.template_arena.allocator();
        const ev = &kept.template;
        try ev.init(arena, h);
        try lib.setup(ev);
        if (setup) |embedder_setup| try embedder_setup(ev);
        ev.main = try engine.chunk_func(ev, tree, chunk);
        // A run starts from the template: the per-run state must be empty in it.
        assert(ev.cs.frames.len == 0);
        assert(ev.co.list.len == 0);
        assert(ev.load.cache.count() == 0);
        assert(ev.load.dumps.items.len == 0);
        assert(ev.io.tables.items.len == 0);
        var with_state: u32 = 0;
        for (ev.o.natives.items(.state)) |state| {
            if (state != null) with_state += 1;
        }
        assert(with_state <= STATE_FUNCS_MAX);
    }

    pub fn deinit(kept: *Kept) void {
        kept.run_arena.deinit();
        kept.template_arena.deinit();
        kept.* = undefined;
    }

    /// One run of the chunk from a fresh copy of the template, under the live memory limit
    /// `mem_limit`. The run's memory is freed at the next run.
    pub fn run(
        kept: *Kept,
        h: host.Host,
        lib_ctx: ?*anyopaque,
        mem_limit: usize,
        on_return: ?*const fn (ev: *Eval, results: []const Value) Error!void,
    ) Error!engine.End {
        _ = kept.run_arena.reset(.{ .retain_with_limit = RUN_RETAIN_BYTES });
        var guard: engine.MemGuard = .{ .inner = kept.run_arena.allocator(), .limit = engine.MEM_BOUND_FACTOR * mem_limit };
        var ev = try copy(&kept.template, guard.allocator());
        ev.host = h;
        ev.lib_ctx = lib_ctx;
        // The suspended coroutines' threads end before the run arena goes.
        defer coroutine.shutdown(&ev);
        return engine.run_main(&ev, on_return);
    }
};

/// The template's objects copied into `arena`: nothing of the copy points into the template's
/// mutable memory. The parse (the codes' trees) is read-only and shared.
fn copy(template: *const Eval, arena: Allocator) Allocator.Error!Eval {
    var ev = template.*;
    ev.arena = arena;
    ev.o.bytes = .empty;
    try ev.o.ensure_bytes(arena, template.o.bytes.items.len);
    ev.o.bytes.appendSliceAssumeCapacity(template.o.bytes.items);
    ev.o.tables = try template.o.tables.clone(arena);
    const tables = ev.o.tables.slice();
    for (tables.items(.arr), tables.items(.keys), tables.items(.vals), tables.items(.index)) |*arr, *keys, *vals, *index| {
        arr.* = try list_copy(Value, arena, arr.items);
        keys.* = try list_copy(Value, arena, keys.items);
        vals.* = try list_copy(Value, arena, vals.items);
        const context: value.IndexContext = .{ .bytes = ev.o.bytes.items, .keys = keys.items };
        index.* = try index.cloneContext(arena, context);
    }
    ev.o.funcs = try template.o.funcs.clone(arena);
    for (ev.o.funcs.items(.upvals)) |*upvals| {
        if (upvals.len > 0) upvals.* = try arena.dupe(value.CellId, upvals.*);
    }
    ev.o.natives = try template.o.natives.clone(arena);
    const natives = ev.o.natives.slice();
    var rng: ?*lib_math.Rng = null;
    for (natives.items(.vals), natives.items(.state)) |*vals, *state| {
        if (vals.len > 0) vals.* = try arena.dupe(Value, vals.*);
        const shared = state.* orelse continue;
        // The template's only built-in state is the random state of the math library.
        if (rng == null) {
            const from: *const lib_math.Rng = @ptrCast(@alignCast(shared));
            rng = try arena.create(lib_math.Rng);
            rng.?.* = from.*;
        }
        state.* = rng.?;
    }
    ev.o.cells = try list_copy(Value, arena, template.o.cells.items);
    ev.codes = try list_copy(@import("eval_ast.zig").Code, arena, template.codes.items);
    ev.msgh = .empty;
    ev.line_buf = .empty;
    ev.json_buf = .empty;
    ev.json_pairs = .empty;
    return ev;
}

fn list_copy(comptime T: type, arena: Allocator, items: []const T) Allocator.Error!std.ArrayList(T) {
    var list: std.ArrayList(T) = try .initCapacity(arena, items.len);
    list.appendSliceAssumeCapacity(items);
    return list;
}
