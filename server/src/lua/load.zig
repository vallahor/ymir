//! load and string.dump (Lua 5.4 manual
//! §6.1). A chunk load compiles is a new Code in the run arena; the same source and name parse
//! once a run. string.dump gives "\x1bLuaT" and an index into the run's dumps, so load takes it
//! back only in the run that made it. loadfile, dofile, require, package and the store helper
//! reading of load(key) are not part of this runtime (design.md 1.4). store(key, v) keeps v as
//! JSON through the host's store; a one-argument load of a kept key gives the value back.
const std = @import("std");
const assert = std.debug.assert;
const ast = @import("ast.zig");
const value = @import("value.zig");
const eval = @import("eval.zig");
const eval_ast = @import("eval_ast.zig");
const lib = @import("lib.zig");
const json = @import("json.zig");
const origin = @import("origin.zig");
const close = @import("close.zig");
const Parser = @import("parser.zig");
const chunk_id = @import("parser.zig").chunk_id;

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const CodeId = value.CodeId;
const Error = value.Error;
const NIL = value.NIL;

/// The store key limit: a one-argument load of a string this long or
/// shorter that does not compile gives both readings.
const STORE_KEY_MAX = 1024;
/// The longest JSON text store keeps.
const STORE_VALUE_MAX = 1 << 20;
const MISSING_KEY = "no stored key of that name; as a Lua chunk: ";
/// The prelude lines of the store and load helpers: their argument errors name them.
const PRELUDE_LINE_STORE = 878;
const PRELUDE_LINE_LOAD = 879;
/// lua.h LUA_SIGNATURE: a binary chunk starts with it; this engine's dumps add the version byte.
const DUMP_SIG = "\x1bLua";
const DUMP_HEAD = DUMP_SIG ++ "T";
/// The chunk id lua_parse writes in its messages.
const SCRIPT_ID = "[string \"codemode\"]";

/// A chunk load compiled: its Code, or (code none) its syntax error.
const Entry = struct { code: CodeId, msg: []const u8 };

/// A function string.dump gave: its chunk and proto.
const Dump = struct { code: CodeId, proto: ast.ProtoId };

/// The run's load state. The parser is re-initialised for
/// each chunk, so every parse gets its own allocations in the run arena: a Code's tree lives as
/// long as the run.
pub const State = struct {
    parser: Parser = undefined,
    cache: std.StringHashMapUnmanaged(Entry) = .empty,
    dumps: std.ArrayList(Dump) = .empty,
};

/// The globals of load and the host's store.
pub const GLOBALS = [_]struct { []const u8, value.Builtin }{
    .{ "store", lib_store },
    .{ "load", lib_load },
};

pub fn setup(ev: *Eval) Error!void {
    for (GLOBALS) |b| try lib.set_fn(ev, ev.globals, b[0], b[1]);
    try lib.set_fn(ev, ev.string_lib, "dump", lib_dump);
}

/// load_func: a new function of proto p of chunk cid; its upvalues new, the first env.
fn load_func(ev: *Eval, cid: CodeId, pid: ast.ProtoId, env: Value) Error!FuncId {
    const ci = @backingInt(cid);
    const upvals = eval_ast.proto_of(&ev.codes.items[ci], pid).upvals;
    const cells = try ev.arena.alloc(value.CellId, upvals.len);
    for (cells) |*cell| cell.* = try eval.new_cell(ev, NIL);
    const id: FuncId = @fromBackingInt(@as(u32, @intCast(ev.o.funcs.len)));
    try ev.o.funcs.append(ev.arena, .{ .proto = pid, .code = cid, .upvals = cells });
    if (cells.len == 0) return id;
    ev.o.cells.items[@backingInt(cells[0])] = env;
    // a global of this code reads ev.globals only while each of its functions has that _ENV
    const c = &ev.codes.items[ci];
    const first = c.tree.upvals.items[upvals.start];
    if (env.kind != .table or env.u.t != ev.globals or first.name != c.name_env) c.env_moved = true;
    return id;
}

const Compiled = union(enum) { func: FuncId, msg: []const u8 };

/// compile_chunk: src as a chunk named name (as load got it): its function, or the syntax error.
fn compile_chunk(ev: *Eval, src: []const u8, name: []const u8, env: Value) Error!Compiled {
    // The key and the source are copied first: src and name may be bytes of the string store.
    const key = try ev.arena.print("{s}\x00{s}", .{ name, src });
    const source = key[name.len + 1 ..];
    const name_copy = key[0..name.len];
    if (ev.load.cache.get(key)) |hit| {
        if (hit.code == .none) return .{ .msg = hit.msg };
        const main = ev.codes.items[@backingInt(hit.code)].tree.main;
        return .{ .func = try load_func(ev, hit.code, main, env) };
    }
    try eval.mem_check(ev, src.len);
    const chunk = try chunk_id(ev.arena, name_copy);
    const p = &ev.load.parser;
    p.init(ev.arena);
    if (!try p.parse(source, .{})) {
        var m = p.err().message;
        if (std.mem.startsWith(u8, m, SCRIPT_ID)) {
            m = try ev.arena.print("{s}{s}", .{ chunk, m[SCRIPT_ID.len..] });
        }
        try ev.load.cache.put(ev.arena, key, .{ .code = .none, .msg = m });
        return .{ .msg = m };
    }
    var code = eval_ast.code_init(&ev.o, ev.arena, p.ast) catch |e| switch (e) {
        error.TooLarge => {
            const insts_max = @import("ir.zig").INSTS_MAX;
            const m = try ev.arena.print(
                "{s}: a function is over {d} instructions",
                .{ chunk, insts_max },
            );
            try ev.load.cache.put(ev.arena, key, .{ .code = .none, .msg = m });
            return .{ .msg = m };
        },
        error.OutOfMemory => return error.OutOfMemory,
    };
    code.chunk = chunk;
    code.source = name_copy;
    const cid = try ev.add_code(code);
    try ev.load.cache.put(ev.arena, key, .{ .code = cid, .msg = "" });
    return .{ .func = try load_func(ev, cid, p.ast.main, env) };
}

/// undump: the function string.dump gave in this run, or the message.
fn undump(ev: *Eval, s: []const u8, env: Value) Error!Compiled {
    var id: ?usize = null;
    if (std.mem.startsWith(u8, s, DUMP_HEAD)) id = std.fmt.parseInt(
        usize,
        s[DUMP_HEAD.len..],
        10,
    ) catch null;
    const i = id orelse return .{
        .msg = "native engine: a string.dump chunk loads only in the run that made it",
    };
    if (i >= ev.load.dumps.items.len) return .{
        .msg = "native engine: a string.dump chunk loads only in the run that made it",
    };
    const d = ev.load.dumps.items[i];
    return .{ .func = try load_func(ev, d.code, d.proto, env) };
}

/// load_source: luaD_protectedparser with its mode check; the chunk's function, or nil and the
/// message.
fn load_source(
    ev: *Eval,
    src: []const u8,
    name: []const u8,
    mode: []const u8,
    env: Value,
) Error![]const Value {
    const binary = src.len > 0 and src[0] == DUMP_SIG[0];
    const allowed = std.mem.findScalar(u8, mode, if (binary) 'b' else 't') != null;
    if (!allowed) {
        const what = if (binary) "binary" else "text";
        const msg = try eval.str_fmt(
            ev,
            "attempt to load a {s} chunk (mode is '{s}')",
            .{ what, mode },
        );
        return lib.ret2(ev, NIL, msg);
    }
    const r = if (binary) try undump(ev, src, env) else try compile_chunk(ev, src, name, env);
    return switch (r) {
        .func => |f| lib.ret1(ev, value.func_value(f)),
        .msg => |m| lib.ret2(ev, NIL, try value.str_copy(&ev.o, ev.arena, m)),
    };
}

const Pieces = union(enum) { src: []const u8, fail: Value };

/// read_pieces: the pieces a reader function gives, joined; or its error (a value).
fn read_pieces(ev: *Eval, reader: Value) Error!Pieces {
    var out: std.ArrayList(u8) = .empty;
    // Unbounded as in Lua: the reader decides when the chunk ends; each call ticks the run.
    while (true) {
        const tbase = ev.cs.tbc.items.len;
        const r = eval.call_value(ev, reader, &.{}) catch |e| {
            if (e != error.LuaError or ev.unsupported) return e;
            var err = ev.err;
            ev.err = NIL;
            // the reader's <close> variables close here, with its error (as pcall)
            if (ev.cs.tbc.items.len > tbase) {
                err = (try close.tbc_close(ev, tbase, err, true)).err;
                if (ev.unsupported) return error.LuaError;
                ev.err = NIL;
            }
            return .{ .fail = err };
        };
        const p = if (r.len > 0) r[0] else NIL;
        switch (p.kind) {
            .nil => return .{ .src = out.items },
            .string => {
                if (p.n == 0) return .{ .src = out.items };
                try out.appendSlice(ev.arena, value.as_str(&ev.o, p));
            },
            .int, .float => {
                var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
                try out.appendSlice(ev.arena, value.basic_tostring(&ev.o, &buf, p));
            },
            else => {
                const e = eval.rt_error(
                    ev,
                    eval.current_line(ev),
                    "reader function must return a string",
                );
                if (e != error.LuaError) return e;
                const err = ev.err;
                ev.err = NIL;
                return .{ .fail = err };
            },
        }
    }
}

/// load (lbaselib.c luaB_load).
fn lib_load(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = lib.arg(args, 0);
    if (args.len <= 1 and v.kind == .string) {
        if (ev.host.vtable.load) |load_kept| {
            if (try load_kept(ev.host.ctx, value.as_str(&ev.o, v), ev.arena)) |kept| {
                return lib.ret1(ev, try json.decode(ev, try value.str_copy(&ev.o, ev.arena, kept)));
            }
        }
    }
    var buf: [value.NUMBER_TEXT_MAX]u8 = undefined;
    var src: []const u8 = undefined;
    var name: []const u8 = undefined;
    switch (v.kind) {
        .function => switch (try read_pieces(ev, v)) {
            .src => |s| {
                src = s;
                name = "=(load)";
            },
            .fail => |e| return lib.ret2(ev, NIL, e),
        },
        .string, .int, .float => {
            src = if (v.kind == .string) value.as_str(&ev.o, v) else value.basic_tostring(
                &ev.o,
                &buf,
                v,
            );
            name = src;
        },
        // One argument that no chunk reading takes is the load helper's key.
        else => if (args.len <= 1) return eval.prelude_error(
            ev,
            PRELUDE_LINE_LOAD,
            try key_type_text(ev, "ld", v),
        ) else return lib.type_error(ev, args, 0, "load", "string"),
    }
    const cn = lib.arg(args, 1);
    if (cn.kind == .string) name = value.as_str(&ev.o, cn);
    const m = lib.arg(args, 2);
    const mode = if (m.kind == .string) value.as_str(&ev.o, m) else "bt";
    // the env argument, even nil (lbaselib.c: not none)
    const env = if (args.len > 3) args[3] else value.table_value(ev.globals);
    // read before the load adds strings to the store
    const key_like =
        args.len <= 1 and v.kind == .string and v.n <= STORE_KEY_MAX and !std.mem.startsWith(
            u8,
            src,
            DUMP_SIG,
        );
    const r = try load_source(ev, src, name, mode, env);
    // a one-argument load of a possible store key that does not compile: both readings
    if (key_like and r[0].kind == .nil and r.len > 1) {
        const msg = try eval.str_fmt(ev, "{s}{s}", .{ MISSING_KEY, value.as_str(&ev.o, r[1]) });
        return lib.ret2(ev, NIL, msg);
    }
    return r;
}

/// store(key, v): v as JSON in the host's store, for load(key) later.
fn lib_store(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = lib.arg(args, 1);
    // The JSON encoder reports its caller, which is the prelude's store wrapper.
    if (v.kind == .function) {
        const e = eval.prelude_error(
            ev,
            PRELUDE_LINE_STORE,
            "json.encode: function is not a JSON value",
        );
        // After the error: the note belongs to its message.
        try origin.call_arg(ev, "store", 1, v);
        return e;
    }
    const encoded = json.encode(ev, &.{v}) catch |e| {
        if (e == error.LuaError) try origin.call_arg(ev, "store", 1, v);
        return e;
    };
    const text = try ev.arena.dupe(u8, encoded);
    const key = lib.arg(args, 0);
    if (key.kind != .string) return eval.prelude_error(
        ev,
        PRELUDE_LINE_STORE,
        try key_type_text(ev, "st", key),
    );
    if (text.len > STORE_VALUE_MAX) return eval.throw_at_caller(ev, "value exceeds 1 MiB");
    const keep = ev.host.vtable.store orelse return eval.throw_at_caller(
        ev,
        "store: this run keeps no values",
    );
    const refused = try keep(ev.host.ctx, value.as_str(&ev.o, lib.arg(args, 0)), text);
    // The store's refusal is the message alone, as error(msg, 0) gives it.
    if (refused.len > 0) return eval.throw(ev, refused);
    return &.{};
}

/// The prelude's argument error for a key that is not a string: `name` is the prelude's
/// local name of the helper.
fn key_type_text(ev: *Eval, name: []const u8, key: Value) Error![]const u8 {
    return ev.arena.print(
        "bad argument #1 to '{s}' (string expected, got {s})",
        .{ name, value.type_name(key) },
    );
}

/// string.dump.
fn lib_dump(ev: *Eval, args: []const Value, f: FuncId) Error![]const Value {
    _ = f;
    const v = lib.arg(args, 0);
    if (v.kind != .function) return lib.type_error(ev, args, 0, "dump", "function");
    const fi = @backingInt(v.u.func);
    if (ev.o.funcs.items(.native)[fi] != .none) return eval.throw(
        ev,
        "unable to dump given function",
    );
    try ev.load.dumps.append(
        ev.arena,
        .{ .code = ev.o.funcs.items(.code)[fi], .proto = ev.o.funcs.items(.proto)[fi] },
    );
    return lib.ret1(
        ev,
        try eval.str_fmt(ev, "{s}{d}", .{ DUMP_HEAD, ev.load.dumps.items.len - 1 }),
    );
}

test "load compiles text chunks with names, modes and env" {
    const engine = @import("engine.zig");
    const gpa = std.testing.allocator;
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    var console: std.Io.Writer.Allocating = .init(gpa);
    defer console.deinit();
    const script =
        \\local env = {x = 5}
        \\local f = load("x = x + 1 return x", "chunk", "t", env) print(f(), env.x, x)
        \\print(load("syntax error", "=custom"))
        \\print(load("x = "))
        \\print(pcall(load("error('in chunk')", "=named")))
        \\local d = string.dump(function(a) return a * 2 end)
        \\print(load(d)(21), load(d, "d", "t"))
        \\print(load("return 1", "x", "b"), load("\27LuaT9"))
    ;
    const rc = try engine.run_to(gpa, script, &out.writer, &console.writer);
    try std.testing.expectEqual(@as(u8, 0), rc);
    try std.testing.expectEqualStrings(
        \\6 6 nil
        \\nil custom:1: syntax error near 'error'
        \\nil no stored key of that name; as a Lua chunk: [string "x = "]:1: unexpected symbol near <eof>
        \\false named:1: in chunk
        \\42 nil attempt to load a binary chunk (mode is 't')
        \\nil nil native engine: a string.dump chunk loads only in the run that made it
        \\
    , out.written());
}
