//! Lua plugins on the one evaluator. The entry chunk runs with the pure libraries and the
//! `ymir` table only: no `io`, `os`, `require` or `package`. A chunk that names one of these
//! is refused at load, with the call and its line, before any of its code runs. Its only
//! effects are `ymir.call` calls, which take the same gate and catalog as the model's tool
//! calls: the policy check with ask, deny and audit, then the tool with its sandbox and
//! masking.
//!
//! The entry returns its dispatch function `function(operation, input, config)`, which returns
//! JSON text. `ymir.provider(descriptor, request, stream)` makes the dispatch function of a
//! direct provider. The plugin keeps one evaluator for its life (lua/kept.zig): the libraries
//! are set up once, and each invoke runs the chunk from a copy of that state, so no state lives
//! between calls.

const LuaPlugin = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Parser = @import("../lua/parser.zig");
const Kept = @import("../lua/kept.zig");
const lua_host = @import("../lua/host.zig");
const value = @import("../lua/value.zig");
const eval = @import("../lua/eval.zig");
const lib = @import("../lua/lib.zig");
const json = @import("../lua/json.zig");
const catalog_module = @import("../codemode/catalog.zig");
const codemode = @import("../codemode/codemode.zig");
const Plugin = @import("invoke.zig");

const Eval = eval.Eval;
const Value = value.Value;
const FuncId = value.FuncId;
const LuaFailure = value.Error;
const NIL = value.NIL;
const Outcome = Plugin.Outcome;

gpa: Allocator,
source: []u8,
/// "@<entry>": messages show "<entry>:LINE:".
chunk: []u8,
config: []u8,
parser: Parser,
/// The evaluator of every invoke; calls are serialized per plugin.
kept: Kept,
harness: ?Harness,
mem_limit: usize = MEM_LIMIT,
calls_max: u32 = CALLS_MAX,

/// The live memory of one invoke.
pub const MEM_LIMIT: usize = 64 << 20;
/// The live memory that a provider request invoke adds to `mem_limit`: the input, the output
/// and the request body's copies in between.
pub const MEM_PROVIDER_CALL_BYTES: usize = 2 * Plugin.PROVIDER_CALL_BYTES_MAX;
/// The harness calls of one invoke.
pub const CALLS_MAX: u32 = 256;
/// The most bytes of an entry chunk.
pub const SOURCE_BYTES_MAX: usize = ast_module.SOURCE_MAX;

/// The globals a plugin may not name: they are the effects of a script, not of a plugin.
pub const Removed = enum { io, os, require, package };

const HINTS = std.EnumArray(Removed, []const u8).init(.{
    .io = "files go through ymir.call with the read, write and edit tools",
    .os = "processes go through ymir.call with the bash tool; settings come from the configuration",
    .require = "a plugin is one chunk; its helpers live in it",
    .package = "a plugin loads no C module",
});

/// The harness API of a plugin: the gate and the catalog of the session, and its stop.
pub const Harness = struct {
    catalog: catalog_module.Catalog,
    gate: codemode.Gate,
    stop: *const std.atomic.Value(bool),
    io: ?std.Io = null,
};

/// Parses the entry and refuses a removed global. On a refusal nothing stays to free, and
/// `diagnostics` gets the detail (texts in `scratch` and `entry`). The plugin must not move
/// after a load.
pub fn load(
    plugin: *LuaPlugin,
    gpa: Allocator,
    scratch: Allocator,
    entry: []const u8,
    source: []const u8,
    config: []const u8,
    harness: ?Harness,
    diagnostics: ?*Diagnostics,
) (LoadError || Allocator.Error)!void {
    if (source.len > SOURCE_BYTES_MAX) return refuse(
        diagnostics,
        .{ .entry = entry },
        error.EntryTooLarge,
    );
    const owned_source = try gpa.dupe(u8, source);
    errdefer gpa.free(owned_source);
    const chunk = try gpa.print("@{s}", .{entry});
    errdefer gpa.free(chunk);
    const owned_config = try gpa.dupe(u8, config);
    errdefer gpa.free(owned_config);
    plugin.* = .{
        .gpa = gpa,
        .source = owned_source,
        .chunk = chunk,
        .config = owned_config,
        .parser = undefined,
        .kept = undefined,
        .harness = harness,
    };
    plugin.parser.init(gpa);
    errdefer plugin.parser.deinit();
    if (!try plugin.parser.parse(owned_source, .{ .chunk = chunk })) {
        const message = try scratch.dupe(u8, plugin.parser.err().message);
        return refuse(diagnostics, .{ .entry = entry, .message = message }, error.EntryParse);
    }
    if (try removed_call(scratch, &plugin.parser.ast)) |removed| {
        return refuse(diagnostics, .{ .entry = entry, .removed = removed }, error.RemovedGlobal);
    }
    if (plugin.parser.ast.nodes.len > ast_module.NODES_MAX) return refuse(
        diagnostics,
        .{ .entry = entry },
        error.NodesMax,
    );
    const idle: lua_host.Host = .{ .ctx = plugin, .vtable = &IDLE_VTABLE };
    plugin.kept.init(gpa, idle, plugin.parser.ast, plugin.chunk, setup) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.TooLarge => return refuse(diagnostics, .{ .entry = entry }, error.InstsMax),
        // The libraries and the `ymir` table neither throw nor write.
        error.LuaError, error.WriteFailed => unreachable,
    };
}

pub fn deinit(plugin: *LuaPlugin) void {
    plugin.kept.deinit();
    plugin.parser.deinit();
    plugin.free_texts();
}

fn free_texts(plugin: *LuaPlugin) void {
    plugin.gpa.free(plugin.source);
    plugin.gpa.free(plugin.chunk);
    plugin.gpa.free(plugin.config);
    plugin.* = undefined;
}

pub fn as_plugin(lua: *LuaPlugin) Plugin {
    return .{ .context = lua, .invoke_fn = invoke_erased };
}

fn invoke_erased(
    context: *anyopaque,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Plugin.Payload,
) Allocator.Error!Outcome {
    const lua: *LuaPlugin = @ptrCast(@alignCast(context));
    return lua.invoke_payload(arena, operation, input, payload);
}

/// One call with the standard limit.
pub fn invoke(
    lua: *LuaPlugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
) Allocator.Error!Outcome {
    return lua.invoke_payload(arena, operation, input, .standard);
}

/// One call: the entry runs, then its dispatch function with the operation, the input and
/// the configuration. The output is at most the limit of `payload`. Texts live in `arena`.
pub fn invoke_payload(
    lua: *LuaPlugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Plugin.Payload,
) Allocator.Error!Outcome {
    var call: Invocation = .{
        .plugin = lua,
        .arena = arena,
        .operation = operation,
        .input = input,
        .payload = payload,
    };
    const host: lua_host.Host = .{ .ctx = &call, .vtable = &HOST_VTABLE };
    // A provider request holds the request body several times: as the input, decoded, mapped
    // and encoded. The limit is a bound on the run arena, not a reserve.
    const mem_limit = switch (payload) {
        .standard => lua.mem_limit,
        .provider_call => lua.mem_limit + MEM_PROVIDER_CALL_BYTES,
    };
    const end = lua.kept.run(host, &call, mem_limit, dispatch) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
        // The engine reports a Lua error as an error output.
        error.LuaError => unreachable,
    };
    if (call.write_failed) return error.OutOfMemory;
    const log = call.log.items;
    return switch (end) {
        .done => if (call.result) |text| .{
            .is_error = false,
            .text = text,
            .log = log,
        } else .{ .is_error = true, .text = "the plugin returned no JSON text", .log = log },
        .failed, .exited => .{
            .is_error = true,
            .text = if (call.err.len > 0) call.err else "the plugin failed",
            .log = log,
        },
        .stopped => .{ .is_error = true, .text = "the plugin call was stopped", .log = log },
    };
}

/// Why an entry is refused at load.
pub const LoadError = error{ EntryTooLarge, EntryParse, RemovedGlobal, NodesMax, InstsMax };

/// The first use of a removed global: its line, its call and the global.
pub const RemovedCall = struct {
    line: i32 = 0,
    call: []const u8 = "",
    global: Removed = .io,
};

/// The detail of a refused entry.
pub const Diagnostics = struct {
    entry: []const u8 = "",
    /// The parser's message; empty when it gave none.
    message: []const u8 = "",
    removed: RemovedCall = .{},
};

/// The refusal line of `err`, in `arena`: a removed global is
/// "<entry>:LINE: io.open is not available to a plugin: HINT".
pub fn describe(
    arena: Allocator,
    err: LoadError,
    diagnostics: Diagnostics,
) Allocator.Error![]const u8 {
    const d = diagnostics;
    return switch (err) {
        error.EntryTooLarge => arena.print("{s}: the entry is over 1 MiB", .{d.entry}),
        error.EntryParse => if (d.message.len > 0) d.message else "the entry does not parse",
        error.RemovedGlobal => arena.print(
            "{s}:{d}: {s} is not available to a plugin: {s}",
            .{ d.entry, d.removed.line, d.removed.call, HINTS.get(d.removed.global) },
        ),
        error.NodesMax => arena.print(
            "{s}: the entry is over {d} syntax nodes",
            .{ d.entry, ast_module.NODES_MAX },
        ),
        error.InstsMax => arena.print(
            "{s}: a function of the entry is over {d} instructions",
            .{ d.entry, @import("../lua/ir.zig").INSTS_MAX },
        ),
    };
}

fn refuse(diagnostics: ?*Diagnostics, detail: Diagnostics, err: LoadError) LoadError {
    if (diagnostics) |out| out.* = detail;
    return err;
}

/// The first use of a removed global, or null. A field of the global names the call
/// (`io.open`, `package.loadlib`).
pub fn removed_call(arena: Allocator, tree: *const ast_module.Ast) Allocator.Error!?RemovedCall {
    const kinds = tree.nodes.items(.kind);
    const lines = tree.nodes.items(.line);
    var named = try std.DynamicBitSetUnmanaged.initEmpty(arena, kinds.len);
    var best_line: i32 = std.math.maxInt(i32);
    var best_call: []const u8 = "";
    var best: Removed = .io;
    for (kinds, 0..) |kind, index| {
        if (kind != .index) continue;
        const node = tree.full(@intCast(index));
        if (node.v == 0) continue;
        const table = node.a;
        if (kinds[table] != .global) continue;
        const global = std.meta.stringToEnum(
            Removed,
            tree.name_text(tree.get(@intCast(table), .name)),
        ) orelse continue;
        named.set(table);
        if (lines[index] >= best_line) continue;
        best_line = lines[index];
        best = global;
        best_call = try arena.print(
            "{s}.{s}",
            .{ @tagName(global), tree.str_text(@intCast(node.v)) },
        );
    }
    for (kinds, 0..) |kind, index| {
        if (kind != .global or named.isSet(index)) continue;
        const global = std.meta.stringToEnum(
            Removed,
            tree.name_text(tree.get(@intCast(index), .name)),
        ) orelse continue;
        if (lines[index] >= best_line) continue;
        best_line = lines[index];
        best = global;
        best_call = @tagName(global);
    }
    if (best_call.len == 0) return null;
    return .{ .line = best_line, .call = best_call, .global = best };
}

/// One invoke's state, the `lib_ctx` of its run.
const Invocation = struct {
    plugin: *const LuaPlugin,
    arena: Allocator,
    operation: []const u8,
    input: []const u8,
    payload: Plugin.Payload,
    result: ?[]const u8 = null,
    err: []const u8 = "",
    log: std.ArrayList(u8) = .empty,
    calls: u32 = 0,
    write_failed: bool = false,
};

fn invocation_of(ev: *Eval) *Invocation {
    return @ptrCast(@alignCast(ev.lib_ctx.?));
}

const HOST_VTABLE: lua_host.Host.VTable = .{ .out = host_out, .stop = host_stop };
/// The host of the kept evaluator's setup, which writes nothing.
const IDLE_VTABLE: lua_host.Host.VTable = .{ .out = idle_out, .stop = idle_stop };

fn idle_out(context: *anyopaque, kind: lua_host.Kind, text: []const u8) std.Io.Writer.Error!void {
    _ = context;
    _ = kind;
    _ = text;
    unreachable;
}

fn idle_stop(context: *anyopaque) bool {
    _ = context;
    return false;
}

fn host_out(context: *anyopaque, kind: lua_host.Kind, text: []const u8) std.Io.Writer.Error!void {
    const call: *Invocation = @ptrCast(@alignCast(context));
    keep_out(call, kind, text) catch {
        call.write_failed = true;
        return error.WriteFailed;
    };
}

/// The error is the outcome; printed lines go to the call's log up to its limit.
fn keep_out(call: *Invocation, kind: lua_host.Kind, text: []const u8) Allocator.Error!void {
    switch (kind) {
        .err => call.err = try call.arena.dupe(u8, text),
        .text, .console => {
            const room = Plugin.LOG_BYTES_MAX - call.log.items.len;
            if (room == 0) return;
            const kept = text[0..@min(text.len, room - 1)];
            try call.log.appendSlice(call.arena, kept);
            try call.log.append(call.arena, '\n');
        },
        .result => {},
    }
}

fn host_stop(context: *anyopaque) bool {
    const call: *Invocation = @ptrCast(@alignCast(context));
    const harness = call.plugin.harness orelse return false;
    return harness.stop.load(.acquire);
}

/// The `ymir` table: `json`, `provider` and `call`.
fn setup(ev: *Eval) LuaFailure!void {
    const ymir = try value.new_table(&ev.o, ev.arena, 0, .none);
    try value.raw_set_str(&ev.o, ev.arena, ev.globals, "ymir", value.table_value(ymir));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        ymir,
        "json",
        value.raw_get_str(&ev.o, ev.globals, "json"),
    );
    try lib.set_fn(ev, ymir, "provider", lua_provider);
    try lib.set_fn(ev, ymir, "call", lua_call);
}

/// The chunk's returned dispatch function gets the operation, the input and the
/// configuration; its JSON text is the outcome.
fn dispatch(ev: *Eval, results: []const Value) LuaFailure!void {
    const call = invocation_of(ev);
    const entry = if (results.len > 0) results[0] else NIL;
    ev.json_text_max_mib = call.payload.bytes_max() >> 20;
    if (entry.kind != .function)
        return eval.throw(ev, "the plugin's entry returns no function(operation, input, config)");
    const args = [_]Value{
        try value.str_copy(&ev.o, ev.arena, call.operation),
        try value.str_copy(&ev.o, ev.arena, call.input),
        try value.str_copy(&ev.o, ev.arena, call.plugin.config),
    };
    const returned = lib.arg(try eval.call_value(ev, entry, &args), 0);
    if (returned.kind != .string)
        return eval.throw(ev, "the plugin's dispatch function returns no JSON text");
    const text = value.as_str(&ev.o, returned);
    if (text.len > call.payload.bytes_max()) return eval.throw(ev, switch (call.payload) {
        inline else => |tag| "the plugin's output is over " ++ comptime tag.limit_text(),
    });
    call.result = try call.arena.dupe(u8, text);
}

/// The operations of a direct provider.
const ProviderOperation = enum { register, request, stream };
const BARE_PROVIDER_OPERATIONS = std.StaticStringMap(ProviderOperation).initComptime(.{
    .{ "register", .register },
});

/// `register`, `provider.<id>.request` or `provider.<id>.stream`; null for any other.
fn provider_operation(operation: []const u8, id: []const u8) ?ProviderOperation {
    if (BARE_PROVIDER_OPERATIONS.get(operation)) |known| return known;
    const prefix = "provider.";
    if (!std.mem.startsWith(u8, operation, prefix)) return null;
    const rest = operation[prefix.len..];
    if (!std.mem.startsWith(u8, rest, id) or rest.len <= id.len or rest[id.len] != '.') return null;
    return switch (std.meta.stringToEnum(
        ProviderOperation,
        rest[id.len + 1 ..],
    ) orelse return null) {
        .register => null,
        else => |callback| callback,
    };
}

/// ymir.provider(descriptor, request, stream): the dispatch function of a direct provider.
/// `descriptor` is a table or function(config); `request` and `stream` take (input, config)
/// as tables and return a table.
fn lua_provider(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const descriptor = lib.arg(args, 0);
    if (descriptor.kind != .table and descriptor.kind != .function) {
        return eval.throw_at_caller(
            ev,
            "ymir.provider: descriptor must be a table or function(config)",
        );
    }
    if (lib.arg(args, 1).kind != .function)
        return eval.throw_at_caller(ev, "ymir.provider: request must be a function(input, config)");
    if (lib.arg(args, 2).kind != .function)
        return eval.throw_at_caller(ev, "ymir.provider: stream must be a function(input, config)");
    const function = try lib.builtin(ev, "provider", provider_dispatch);
    const vals = try ev.arena.alloc(Value, 3);
    @memcpy(vals, args[0..3]);
    ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(function.u.func))] = vals;
    return lib.ret1(ev, function);
}

fn provider_dispatch(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    const vals = ev.o.natives.items(.vals)[ev.o.native_index(@backingInt(f))];
    assert(vals.len == 3);
    const operation_value = lib.arg(args, 0);
    const input_value = lib.arg(args, 1);
    const config_value = lib.arg(args, 2);
    if (operation_value.kind != .string or input_value.kind != .string or
        config_value.kind != .string)
    {
        return eval.throw(
            ev,
            "ymir.provider: the dispatch function takes (operation, input, config) as text",
        );
    }
    const config = try json.decode(ev, config_value);
    var current = vals[0];
    if (current.kind == .function)
        current = lib.arg(try eval.call_value(ev, current, &.{config}), 0);
    if (current.kind != .table or current.u.t == ev.json_null) {
        return eval.throw(
            ev,
            "ymir.provider: the descriptor callback must return a descriptor table",
        );
    }
    const id_value = value.raw_get_str(&ev.o, current.u.t, "id");
    if (id_value.kind != .string or id_value.n == 0)
        return eval.throw(ev, "ymir.provider: descriptor.id must be a nonempty string");
    const id = value.as_str(&ev.o, id_value);
    const operation = value.as_str(&ev.o, operation_value);
    const callback = provider_operation(
        operation,
        id,
    ) orelse return eval.throw(ev, try ev.arena.print(
        "ymir.provider: unsupported operation {s}; expected register, provider.{s}.request or " ++
            "provider.{s}.stream",
        .{ operation, id, id },
    ));
    const out = switch (callback) {
        .register => blk: {
            const list = try value.new_table(&ev.o, ev.arena, 1, .array);
            try value.raw_set(&ev.o, ev.arena, list, value.int_value(1), current);
            break :blk value.table_value(list);
        },
        .request, .stream => blk: {
            const input = try json.decode(ev, input_value);
            const function = if (callback == .request) vals[1] else vals[2];
            const returned = lib.arg(try eval.call_value(ev, function, &.{ input, config }), 0);
            if (returned.kind != .table or returned.u.t == ev.json_null) {
                return eval.throw(ev, try ev.arena.print(
                    "ymir.provider: {s} callback must return a table, not JSON text",
                    .{operation},
                ));
            }
            break :blk returned;
        },
    };
    const text = try json.encode(ev, &.{out});
    return lib.ret1(ev, try value.str_copy(&ev.o, ev.arena, text));
}

/// ymir.call(tool, args): one harness tool call through the gate and the catalog. Returns
/// {ok, text, details?, refused?}; a refused call ran nothing.
fn lua_call(ev: *Eval, args: []const Value, f: FuncId) LuaFailure![]const Value {
    _ = f;
    const call = invocation_of(ev);
    const harness = call.plugin.harness orelse return eval.throw_at_caller(
        ev,
        "ymir.call: this host gives the plugin no harness API",
    );
    const name_value = lib.arg(args, 0);
    if (name_value.kind != .string or name_value.n == 0)
        return eval.throw_at_caller(ev, "ymir.call(tool, args): the tool name is a string");
    const fields = lib.arg(args, 1);
    if (fields.kind != .nil and fields.kind != .table)
        return eval.throw_at_caller(ev, "ymir.call(tool, args): args is a table of named fields");
    if (call.calls >= call.plugin.calls_max) {
        return eval.throw_at_caller(
            ev,
            try ev.arena.print("ymir.call: {d} calls, the limit of one plugin call", .{call.calls}),
        );
    }
    if (std.mem.eql(u8, call.operation, "register")) {
        return eval.throw_at_caller(
            ev,
            "ymir.call: registration only describes; a harness call belongs to an operation",
        );
    }
    call.calls += 1;
    try eval.check_stop(ev, 0);
    const name = try ev.arena.dupe(u8, value.as_str(&ev.o, name_value));
    var args_json: []const u8 = "{}";
    if (fields.kind == .table) {
        const encoded = try json.encode(ev, &.{fields});
        if (!std.mem.eql(u8, encoded, "[]")) args_json = try ev.arena.dupe(u8, encoded);
    }
    const result = try value.new_table(&ev.o, ev.arena, 0, .object);
    const checked = try harness.gate.check(harness.gate.context, ev.arena, name, args_json, 0);
    defer if (checked.write_target) |t| if (harness.io) |io| {
        var copy = t;
        copy.deinit(io);
    };
    if (checked.refused.len > 0) {
        try value.raw_set_str(&ev.o, ev.arena, result, "ok", value.bool_value(false));
        try value.raw_set_str(&ev.o, ev.arena, result, "refused", value.bool_value(true));
        try value.raw_set_str(
            &ev.o,
            ev.arena,
            result,
            "text",
            try value.str_copy(&ev.o, ev.arena, checked.refused),
        );
        return lib.ret1(ev, value.table_value(result));
    }
    const id = harness.catalog.start_with(
        name,
        args_json,
        .{
            .structured = false,
            .write_target = checked.write_target,
            .bound_mode = harness.gate.bound_mode,
        },
        harness.stop,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownTool => {
            try value.raw_set_str(&ev.o, ev.arena, result, "ok", value.bool_value(false));
            try value.raw_set_str(
                &ev.o,
                ev.arena,
                result,
                "text",
                try eval.str_fmt(ev, "no tool named {s}", .{name}),
            );
            return lib.ret1(ev, value.table_value(result));
        },
    };
    const done = try harness.catalog.wait(id, ev.arena);
    try value.raw_set_str(&ev.o, ev.arena, result, "ok", value.bool_value(!done.failed));
    try value.raw_set_str(
        &ev.o,
        ev.arena,
        result,
        "text",
        try value.str_copy(&ev.o, ev.arena, done.text),
    );
    if (done.details_json.len > 0) {
        const details = try json.decode(ev, try value.str_copy(&ev.o, ev.arena, done.details_json));
        try value.raw_set_str(&ev.o, ev.arena, result, "details", details);
    }
    return lib.ret1(ev, value.table_value(result));
}

const testing = std.testing;

fn load_refusal(scratch: Allocator, source: []const u8) !?[]const u8 {
    var plugin: LuaPlugin = undefined;
    var refused: Diagnostics = .{};
    plugin.load(
        testing.allocator,
        scratch,
        "plugin.lua",
        source,
        "{}",
        null,
        &refused,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |refusal| return try describe(scratch, refusal, refused),
    };
    plugin.deinit();
    return null;
}

fn expect_refusal(expected: []const u8, source: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const why = (try load_refusal(
        arena.allocator(),
        source,
    )) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(expected, why);
}

test "lua plugin: io is refused at load with the call and the line" {
    try expect_refusal(
        "plugin.lua:2: io.open is not available to a plugin: " ++ comptime HINTS.get(.io),
        "local x = 1\nreturn io.open('f')",
    );
}

test "lua plugin: os is refused at load with the call and the line" {
    try expect_refusal(
        "plugin.lua:1: os.getenv is not available to a plugin: " ++ comptime HINTS.get(.os),
        "return os.getenv('HOME')",
    );
}

test "lua plugin: require is refused at load with the call and the line" {
    try expect_refusal(
        "plugin.lua:3: require is not available to a plugin: " ++ comptime HINTS.get(.require),
        "\n\nlocal m = require('socket')",
    );
}

test "lua plugin: package.loadlib is refused at load with the call and the line" {
    try expect_refusal(
        "plugin.lua:1: package.loadlib is not available to a plugin: " ++ comptime HINTS.get(
            .package,
        ),
        "return package.loadlib('x.so', 'f')",
    );
}

test "lua plugin: a removed global passed as a value is refused" {
    try expect_refusal(
        "plugin.lua:1: io is not available to a plugin: " ++ comptime HINTS.get(.io),
        "local f = io",
    );
}

test "lua plugin: the first refused use names its line" {
    try expect_refusal(
        "plugin.lua:1: os.exit is not available to a plugin: " ++ comptime HINTS.get(.os),
        "os.exit(1)\nio.write('x')",
    );
}

test "lua plugin: a local named io is no refusal" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqual(
        @as(?[]const u8, null),
        try load_refusal(arena.allocator(), "local io = {}\nreturn function() return io end"),
    );
}

fn invoke_test(
    arena: Allocator,
    source: []const u8,
    config: []const u8,
    harness: ?Harness,
    operation: []const u8,
    input: []const u8,
) !Outcome {
    var plugin: LuaPlugin = undefined;
    try plugin.load(testing.allocator, arena, "plugin.lua", source, config, harness, null);
    defer plugin.deinit();
    return plugin.invoke(arena, operation, input);
}

test "lua plugin: the dispatch function gets the operation, the input and the configuration" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "return function(op, input, config) return op .. '|' .. input .. '|' .. config end";
    const outcome = try invoke_test(arena.allocator(), source, "{\"a\":1}", null, "register", "{}");
    try testing.expectEqualStrings("register|{}|{\"a\":1}", outcome.text);
}

test "lua plugin: a provider request hook maps a request body of 16 MiB" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        \\return function(op, input, config)
        \\  local built = ymir.json.decode(input).built
        \\  local body = ymir.json.decode(built.body)
        \\  body.mapped = true
        \\  return ymir.json.encode({url = built.url, headers = ymir.json.array({}),
        \\    body = ymir.json.encode(body)})
        \\end
    ;
    // 8 MiB of quotes: a body of 16 MiB, and an input of 32 MiB, as JSON escapes them.
    const text = try arena.allocator().alloc(u8, 8 << 20);
    @memset(text, '"');
    const Body = struct { text: []const u8, mapped: bool = false };
    const body = try std.json.Stringify.valueAlloc(arena.allocator(), .{ .text = text }, .{});
    try testing.expect(body.len > 16 << 20);
    const Built = struct { url: []const u8, body: []const u8 };
    const input = try std.json.Stringify.valueAlloc(arena.allocator(), .{
        .built = Built{ .url = "https://x/v1/messages", .body = body },
    }, .{});
    var plugin: LuaPlugin = undefined;
    try plugin.load(testing.allocator, arena.allocator(), "plugin.lua", source, "{}", null, null);
    defer plugin.deinit();
    const operation = "provider.x.request";
    const refused = try plugin.as_plugin().invoke(arena.allocator(), operation, input);
    try testing.expectEqualStrings("the input is over 1 MiB", refused.text);
    const outcome = try plugin.as_plugin().invoke_payload(
        arena.allocator(),
        operation,
        input,
        .provider_call,
    );
    try testing.expectEqualStrings("", if (outcome.is_error) outcome.text else "");
    const Mapped = struct { body: []const u8 };
    const mapped = try std.json.parseFromSliceLeaky(Mapped, arena.allocator(), outcome.text, .{
        .ignore_unknown_fields = true,
    });
    const mapped_body = try std.json.parseFromSliceLeaky(Body, arena.allocator(), mapped.body, .{});
    try testing.expect(mapped_body.mapped);
    try testing.expect(std.mem.eql(u8, text, mapped_body.text));
}

test "lua plugin: an entry that returns no function fails the call" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const outcome = try invoke_test(arena.allocator(), "return 1", "{}", null, "register", "{}");
    try testing.expect(outcome.is_error);
}

test "lua plugin: a plugin keeps no state between calls" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: LuaPlugin = undefined;
    const source = "count = (count or 0) + 1\nreturn function() return tostring(count) end";
    try plugin.load(testing.allocator, arena.allocator(), "plugin.lua", source, "{}", null, null);
    defer plugin.deinit();
    _ = try plugin.invoke(arena.allocator(), "register", "{}");
    try testing.expectEqualStrings(
        "1",
        (try plugin.invoke(arena.allocator(), "register", "{}")).text,
    );
}

/// Two calls of one loaded plugin: the second call's text.
fn second_call(arena: Allocator, source: []const u8) ![]const u8 {
    var plugin: LuaPlugin = undefined;
    try plugin.load(testing.allocator, arena, "plugin.lua", source, "{}", null, null);
    defer plugin.deinit();
    const first = try plugin.invoke(arena, "register", "{}");
    try testing.expect(!first.is_error);
    return (try plugin.invoke(arena, "register", "{}")).text;
}

test "lua plugin: a library table changed in one call is whole in the next" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "return function() local was = tostring(math.pi == 3 or string.upper == nil);" ++
        " math.pi = 3; string.upper = nil; return was end";
    try testing.expectEqualStrings("false", try second_call(arena.allocator(), source));
}

test "lua plugin: the script library's fs.zip is not there" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "return function() local t = _G.fs; return tostring(t == nil or t.zip == nil) end";
    try testing.expectEqualStrings("true", try second_call(arena.allocator(), source));
}

test "lua plugin: an upvalue changed in one call starts again in the next" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source = "local n = 0\nlocal function step() n = n + 1; return n end\nreturn " ++
        "function() return tostring(step()) end";
    try testing.expectEqualStrings("1", try second_call(arena.allocator(), source));
}

test "lua plugin: the random state starts the same at each call" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var plugin: LuaPlugin = undefined;
    const source = "return function() return tostring(math.random(1, 1000000)) end";
    try plugin.load(testing.allocator, arena.allocator(), "plugin.lua", source, "{}", null, null);
    defer plugin.deinit();
    const first = try plugin.invoke(arena.allocator(), "register", "{}");
    try testing.expectEqualStrings(
        first.text,
        (try plugin.invoke(arena.allocator(), "register", "{}")).text,
    );
}

test "lua plugin: a string metatable changed in one call is whole in the next" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const source =
        "return function() local was = ('a'):upper(); getmetatable('').__index = {}; return was " ++
        "end";
    try testing.expectEqualStrings("A", try second_call(arena.allocator(), source));
}

/// A gate and a catalog that count the calls that reach them.
const FakeHarness = struct {
    refuse: bool,
    checked: u32 = 0,
    started: u32 = 0,
    stop: std.atomic.Value(bool) = .init(false),

    fn harness(fake: *FakeHarness) Harness {
        return .{
            .catalog = .{
                .context = fake,
                .vtable = &.{ .list = list, .start = start, .wait = wait },
            },
            .gate = .{ .context = fake, .check = check },
            .stop = &fake.stop,
        };
    }

    fn check(
        context: *anyopaque,
        arena: Allocator,
        name: []const u8,
        args_json: []const u8,
        _: u32,
    ) Allocator.Error!codemode.GateCheck {
        _ = arena;
        _ = name;
        _ = args_json;
        const fake: *FakeHarness = @ptrCast(@alignCast(context));
        fake.checked += 1;
        return .{ .refused = if (fake.refuse) "read a: denied by the policy" else "" };
    }

    fn list(context: *anyopaque) []const catalog_module.Tool {
        _ = context;
        return &.{};
    }

    fn start(
        context: *anyopaque,
        name: []const u8,
        args_json: []const u8,
        _: catalog_module.StartOptions,
        stop: *const std.atomic.Value(bool),
    ) catalog_module.StartError!catalog_module.CallId {
        _ = name;
        _ = args_json;
        _ = stop;
        const fake: *FakeHarness = @ptrCast(@alignCast(context));
        fake.started += 1;
        return @fromBackingInt(@as(u32, 0));
    }

    fn wait(
        context: *anyopaque,
        id: catalog_module.CallId,
        arena: Allocator,
    ) error{OutOfMemory}!catalog_module.Result {
        _ = context;
        _ = id;
        _ = arena;
        return .{ .text = "file text" };
    }
};

const CALLER =
    \\return function()
    \\  local r = ymir.call("read", {path = "a"})
    \\  return (r.refused and "refused " or "ran ") .. r.text
    \\end
;

test "lua plugin: a harness call goes through the gate" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeHarness = .{ .refuse = false };
    _ = try invoke_test(arena.allocator(), CALLER, "{}", fake.harness(), "tool.read", "{}");
    try testing.expectEqual(@as(u32, 1), fake.checked);
}

test "lua plugin: an allowed harness call runs through the catalog" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeHarness = .{ .refuse = false };
    const outcome = try invoke_test(
        arena.allocator(),
        CALLER,
        "{}",
        fake.harness(),
        "tool.read",
        "{}",
    );
    try testing.expectEqualStrings("ran file text", outcome.text);
}

test "lua plugin: a refused harness call runs nothing" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeHarness = .{ .refuse = true };
    _ = try invoke_test(arena.allocator(), CALLER, "{}", fake.harness(), "tool.read", "{}");
    try testing.expectEqual(@as(u32, 0), fake.started);
}

test "lua plugin: a refused harness call returns the refusal" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var fake: FakeHarness = .{ .refuse = true };
    const outcome = try invoke_test(
        arena.allocator(),
        CALLER,
        "{}",
        fake.harness(),
        "tool.read",
        "{}",
    );
    try testing.expectEqualStrings("refused read a: denied by the policy", outcome.text);
}

test "lua plugin: a host with no harness refuses ymir.call" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const outcome = try invoke_test(arena.allocator(), CALLER, "{}", null, "tool.read", "{}");
    try testing.expect(outcome.is_error);
}

const CUSTOM_WIRE = @embedFile("custom_wire_lua");

test "lua plugin: the custom-wire example registers its provider" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const outcome = try invoke_test(arena.allocator(), CUSTOM_WIRE, "{}", null, "register", "{}");
    const parsed = try @import("descriptor.zig").parse_batch(arena.allocator(), outcome.text);
    try testing.expectEqualStrings("custom-wire", parsed.descriptors[0].provider.id);
}

test "lua plugin: the custom-wire example refuses an unknown operation" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const outcome = try invoke_test(
        arena.allocator(),
        CUSTOM_WIRE,
        "{}",
        null,
        "provider.custom-wire.response",
        "{}",
    );
    try testing.expect(
        std.mem.find(
            u8,
            outcome.text,
            "unsupported operation provider.custom-wire.response",
        ) != null,
    );
}
