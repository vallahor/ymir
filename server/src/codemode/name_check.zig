//! The name check before a run: a call or a use the run would fail on for sure, found in the
//! parse tree against the globals the run's setup made. It refuses before any call runs, so no
//! half-done effects remain. It finds:
//!   - a call of a global that the globals and the script do not define;
//!   - a call of `tools.NAME` that is no entry of the tools table, no alias of a tool and no
//!     old tool name;
//!   - re.find, re.match, re.gmatch or re.gsub with a literal pattern (and flags) the regex
//!     engine refuses;
//!   - `local x = lines(...)` (or string.lines, string.gmatch, re.gmatch), then `#x` or `x[i]`:
//!     x is an iterator, not a table (jsonl gives a table that reads on, so it passes);
//!   - `local x = check{...}` (or plan_create), then `x.field`: x is the first value.
//! A script that makes globals at run time (_G, _ENV, load) gets no global-name check. Calls
//! under pcall and xpcall are skipped, as is a local assigned again.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const NodeId = ast_module.NodeId;
const value = @import("../lua/value.zig");
const hint_module = @import("hint.zig");
const regex_call = @import("../regex/call.zig");
const harness_catalog = @import("../harness/catalog.zig");
const route = @import("../workers/route.zig");

/// The end of the check's error: nothing ran.
pub const PRE_CHECK_NOTE = "no code ran: the check before the run found it";

/// The calls that return an iterator (a function), not a table.
const Maker = enum { lines, @"string.lines", @"string.gmatch", @"re.gmatch" };

/// The helpers whose first value is a boolean or a number, with the names of their values.
const Helper = enum {
    check,
    plan_create,

    const ResultField = enum {
        ok,
        report,
        items,
        plan,
        text,

        fn binding(field: ResultField) []const u8 {
            return switch (field) {
                .text => "out",
                .ok, .report, .items, .plan => @tagName(field),
            };
        }
    };

    fn values(helper: Helper) []const ResultField {
        return switch (helper) {
            .check => &.{ .ok, .report, .items },
            .plan_create => &.{ .plan, .text },
        };
    }
};

/// The names that make globals at run time.
const RuntimeName = enum { _G, _ENV, load };

/// The re functions whose literal pattern the check compiles, with the index of their flags.
const ReFunction = enum {
    find,
    match,
    gmatch,
    gsub,

    /// re.find(s, p, init, flags), re.gmatch(s, p, flags), re.gsub(s, p, repl, n, flags).
    fn flags_at(function: ReFunction) usize {
        return switch (function) {
            .find, .match => 3,
            .gmatch => 2,
            .gsub => 4,
        };
    }
};

/// The prefixes a client puts before a tool name: `tools.mcp__ymir__read` is `tools.read`.
const TOOL_PREFIXES = [_][]const u8{ "mcp__ymir__", "ymir__" };

/// NAME without the client prefix of `tools.mcp__ymir__NAME` or `tools.ymir__NAME`, or null.
/// The prefix form names a catalog tool only, never a helper: the caller checks the name.
pub fn unprefixed(name: []const u8) ?[]const u8 {
    for (TOOL_PREFIXES) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) return name[prefix.len..];
    }
    return null;
}

fn is_tool(name: []const u8, tool_names: []const []const u8) bool {
    for (tool_names) |known| {
        if (std.mem.eql(u8, known, name)) return true;
    }
    return false;
}

/// What a script's own code makes: the globals it assigns, its `tools.NAME` entries (as
/// "tools.NAME"), and whether it makes globals at run time.
pub const Defined = struct {
    assigned: std.StringHashMapUnmanaged(void) = .empty,
    runtime_names: bool = false,

    pub fn has(defined: *const Defined, name: []const u8) bool {
        return defined.assigned.contains(name);
    }
};

/// The first problem of `tree` with its position (and a hint line where the fix is known), or
/// null. `globals` is the run's global table after its setup; `tool_names` the catalog tools.
pub fn check(
    arena: Allocator,
    tree: *const Ast,
    objects: *const value.Objects,
    globals: value.TableId,
    tool_names: []const []const u8,
) Allocator.Error!?[]const u8 {
    if (async_use(tree, 0)) |use| {
        return try arena.print(
            "[string \"codemode\"]:{d}: " ++ hint_module.NATIVE_ASYNC_ERROR ++
                " ({s}); no code ran",
            .{ use.line, use.what },
        );
    }
    return check_names(arena, tree, objects, globals, tool_names);
}

/// `check` without the async and await refusal: a streamed run refuses those per statement.
pub fn check_names(
    arena: Allocator,
    tree: *const Ast,
    objects: *const value.Objects,
    globals: value.TableId,
    tool_names: []const []const u8,
) Allocator.Error!?[]const u8 {
    const defined = try defined_of(arena, tree);
    const protected = try protected_of(arena, tree);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (protected[index]) continue;
        const id: NodeId = @intCast(index);
        const problem = switch (kind) {
            .call => try call_problem(
                arena,
                tree,
                id,
                &defined,
                .{ .objects = objects, .globals = globals, .tool_names = tool_names },
            ),
            .local_decl => try local_use(arena, tree, id, &defined),
            else => null,
        };
        if (problem) |text| return text;
    }
    return null;
}

/// A use of the global async or await, `_G.async` or a constant field `await`.
pub const AsyncUse = struct {
    what: []const u8,
    line: i32,
};

/// The first use of async or await in the nodes from `first_node`: a script runs plain calls
/// only, so it is refused before that code runs.
pub fn async_use(tree: *const Ast, first_node: u32) ?AsyncUse {
    const kinds = tree.nodes.items(.kind);
    for (kinds[@min(first_node, kinds.len)..], first_node..) |kind, index| {
        const node = tree.full(@intCast(index));
        const name = switch (kind) {
            .global => name: {
                const global = tree.name_text(node.name);
                if (std.mem.eql(u8, global, "async")) break :name "async";
                if (std.mem.eql(u8, global, "await")) break :name "await";
                continue;
            },
            .index => name: {
                if (node.v == 0) continue;
                const key = tree.str_text(@intCast(node.v));
                if (std.mem.eql(u8, key, "await")) break :name ".await";
                if (!std.mem.eql(u8, key, "async")) continue;
                const target = tree.full(node.a);
                if (target.kind != .global) continue;
                if (!std.mem.eql(u8, tree.name_text(target.name), "_G")) continue;
                break :name "_G.async";
            },
            else => continue,
        };
        return .{ .what = name, .line = node.line };
    }
    return null;
}

pub fn defined_of(arena: Allocator, tree: *const Ast) Allocator.Error!Defined {
    var defined: Defined = .{};
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.full(@intCast(index));
        switch (kind) {
            .assign => for (tree.span_ids(node.list2)) |target| {
                const t = tree.full(target);
                if (t.kind == .global) try defined.assigned.put(arena, tree.name_text(t.name), {});
                if (tools_field(tree, target)) |name| {
                    try defined.assigned.put(
                        arena,
                        try std.mem.concat(arena, u8, &.{ "tools.", name }),
                        {},
                    );
                }
            },
            .global => {
                if (std.meta.stringToEnum(
                    RuntimeName,
                    tree.name_text(node.name),
                ) != null) defined.runtime_names = true;
                // a script local or upvalue named _ENV is in scope
                if (node.a != 0) defined.runtime_names = true;
            },
            else => {},
        }
    }
    return defined;
}

pub const ProtectedCall = enum { pcall, xpcall };

/// The nodes under the arguments of a pcall or xpcall call, function bodies included.
pub fn protected_of(arena: Allocator, tree: *const Ast) Allocator.Error![]bool {
    const count = tree.nodes.len;
    const protected = try arena.alloc(bool, count);
    @memset(protected, false);
    var stack: std.ArrayList(NodeId) = .empty;
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (kind != .call) continue;
        const node = tree.full(@intCast(index));
        const callee = tree.full(node.a);
        if (callee.kind != .global) continue;
        const name = tree.name_text(callee.name);
        _ = std.meta.stringToEnum(ProtectedCall, name) orelse continue;
        for (tree.span_ids(node.list)) |arg| try stack.append(arena, arg);
        // Each node is marked once, so the walk ends within the node count.
        while (stack.pop()) |id| {
            if (id == 0 or protected[id]) continue;
            protected[id] = true;
            const child = tree.full(id);
            switch (child.kind) {
                .function, .local_function => try stack.append(
                    arena,
                    tree.protos.items[@intCast(child.v)].body,
                ),
                else => {},
            }
            for ([_]NodeId{ child.a, child.b, child.c, child.d }) |next| try stack.append(
                arena,
                next,
            );
            for (tree.span_ids(child.list)) |next| try stack.append(arena, next);
            for (tree.span_ids(child.list2)) |next| try stack.append(arena, next);
        }
    }
    return protected;
}

/// The names a call may reach after the run's setup.
const Reach = struct {
    objects: *const value.Objects,
    globals: value.TableId,
    tool_names: []const []const u8,
};

/// NAME in `tools.NAME` (a constant key on the global tools), else null.
pub fn tools_field(tree: *const Ast, id: NodeId) ?[]const u8 {
    return global_field(tree, id, "tools");
}

/// FIELD in `<global_name>.FIELD` (a constant key on a global table), else null.
fn global_field(tree: *const Ast, id: NodeId, global_name: []const u8) ?[]const u8 {
    const node = tree.full(id);
    if (node.kind != .index or node.v == 0) return null;
    const table = tree.full(node.a);
    if (table.kind != .global or
        !std.mem.eql(u8, tree.name_text(table.name), global_name)) return null;
    return tree.str_text(@intCast(node.v));
}

/// A call the run would fail on: `NAME(...)` of a global that no setup and no assignment of
/// the script makes, `tools.NAME(...)` of no tool, helper or alias, or a literal re pattern
/// the regex engine refuses.
fn call_problem(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    defined: *const Defined,
    reach: Reach,
) Allocator.Error!?[]const u8 {
    const node = tree.full(id);
    assert(node.kind == .call);
    const callee = tree.full(node.a);
    if (callee.kind == .global) {
        if (defined.runtime_names) return null;
        const name = tree.name_text(callee.name);
        if (defined.has(name)) return null;
        if (value.raw_get_str(reach.objects, reach.globals, name).kind != .nil) return null;
        if (route.RemovedCall.parse_global(name)) |removed| {
            return try arena.print(
                "[string \"codemode\"]:{d}: {s}",
                .{ node.line, try route.text(arena, .removed, .{ .removed = removed }) },
            );
        }
        return try arena.print(
            "[string \"codemode\"]:{d}: attempt to call a nil value (global '{s}')",
            .{ node.line, name },
        );
    }
    if (tools_field(tree, node.a)) |name| {
        if (defined.has("tools")) return null;
        if (defined.has(try std.mem.concat(arena, u8, &.{ "tools.", name }))) return null;
        const tools = value.raw_get_str(reach.objects, reach.globals, "tools");
        if (tools.kind != .table) return null;
        if (value.raw_get_str(reach.objects, tools.u.t, name).kind != .nil) return null;
        if (unprefixed(name)) |base| {
            if (is_tool(base, reach.tool_names)) return null;
        }
        const bare = unprefixed(name) orelse name;
        if (route.RemovedCall.parse_global(bare)) |removed| {
            return try arena.print(
                "[string \"codemode\"]:{d}: {s}",
                .{ node.line, try route.text(arena, .removed, .{ .removed = removed }) },
            );
        }
        // tools.ymir_plan: the run raises the refusal that names the new tool.
        if (harness_catalog.new_name(bare) != null) return null;
        return try arena.print(
            "[string \"codemode\"]:{d}: attempt to call a nil value (field '{s}')",
            .{ node.line, name },
        );
    }
    if (global_field(tree, node.a, "subagent")) |field| {
        if (!defined.has("subagent")) {
            if (route.RemovedCall.parse_subagent_field(field)) |removed| {
                return try arena.print(
                    "[string \"codemode\"]:{d}: {s}",
                    .{ node.line, try route.text(arena, .removed, .{ .removed = removed }) },
                );
            }
        }
    }
    return re_problem(arena, tree, node, defined);
}

/// `re.FN(s, "pattern", ...)` with a literal pattern and literal or absent flags that the regex
/// engine refuses: the error the call would raise, with the pattern.
fn re_problem(
    arena: Allocator,
    tree: *const Ast,
    node: ast_module.Full,
    defined: *const Defined,
) Allocator.Error!?[]const u8 {
    const callee = tree.full(node.a);
    if (callee.kind != .index or callee.v == 0) return null;
    const table = tree.full(callee.a);
    if (table.kind != .global or !std.mem.eql(u8, tree.name_text(table.name), "re") or defined.has(
        "re",
    )) return null;
    const function = std.meta.stringToEnum(
        ReFunction,
        tree.str_text(@intCast(callee.v)),
    ) orelse return null;
    const args = tree.span_ids(node.list);
    if (args.len < 2) return null;
    const pattern_node = tree.full(args[1]);
    if (pattern_node.kind != .string) return null;
    var flags: []const u8 = "";
    const flags_at = function.flags_at();
    if (args.len > flags_at) {
        const flags_node = tree.full(args[flags_at]);
        switch (flags_node.kind) {
            .string => flags = tree.str_text(@intCast(flags_node.v)),
            .nil => {},
            else => return null,
        }
    }
    const pattern = tree.str_text(@intCast(pattern_node.v));
    var result: regex_call.Result = .{};
    defer result.deinit(arena);
    var diagnostics: regex_call.Diagnostics = .{};
    regex_call.run(
        arena,
        .{ .op = 'f', .flags = flags, .pattern = pattern, .s = "" },
        &result,
        &diagnostics,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |e| return try arena.print(
            "[string \"codemode\"]:{d}: re.{t}: \"{f}\": {s}",
            .{
                node.line,
                function,
                std.zig.fmtString(pattern),
                regex_call.describe(e, diagnostics),
            },
        ),
    };
    return null;
}

/// `local x = <an iterator maker or a helper with values>`: the first use of x that the value
/// cannot take.
fn local_use(
    arena: Allocator,
    tree: *const Ast,
    id: NodeId,
    defined: *const Defined,
) Allocator.Error!?[]const u8 {
    const node = tree.full(id);
    assert(node.kind == .local_decl);
    const vars = tree.span_ids(node.vars);
    const values = tree.span_ids(node.list);
    if (vars.len != 1 or values.len != 1) return null;
    const variable = vars[0];
    const declared = tree.vars.items[variable];
    if (declared.flags.assigned) return null;
    const call = tree.full(values[0]);
    if (call.kind != .call) return null;
    const callee = tree.full(call.a);
    if (callee.kind == .global) {
        const name = tree.name_text(callee.name);
        if (defined.has(name)) return null;
        if (std.meta.stringToEnum(Helper, name)) |helper| return helper_use(
            arena,
            tree,
            variable,
            helper,
        );
        // string.lines and the gmatch forms are fields of a library, not globals
        return switch (std.meta.stringToEnum(Maker, name) orelse return null) {
            .lines => |maker| iterator_use(arena, tree, variable, maker),
            else => null,
        };
    }
    if (callee.kind != .index or callee.v == 0) return null;
    const table = tree.full(callee.a);
    if (table.kind != .global) return null;
    const library = tree.name_text(table.name);
    if (defined.has(library)) return null;
    var buffer: [32]u8 = undefined;
    const full = std.mem.print(
        &buffer,
        "{s}.{s}",
        .{ library, tree.str_text(@intCast(callee.v)) },
    ) catch return null;
    return switch (std.meta.stringToEnum(Maker, full) orelse return null) {
        .lines => null,
        else => |maker| iterator_use(arena, tree, variable, maker),
    };
}

/// True when `id` reads the local `variable`.
fn reads(tree: *const Ast, id: NodeId, variable: u32) bool {
    if (id == 0) return false;
    const node = tree.full(id);
    return node.kind == .local and node.v == variable;
}

/// The first `#x` or `x[i]` of an iterator.
fn iterator_use(
    arena: Allocator,
    tree: *const Ast,
    variable: u32,
    maker: Maker,
) Allocator.Error!?[]const u8 {
    const x = tree.name_text(tree.vars.items[variable].name);
    const m = @tagName(maker);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.full(@intCast(index));
        const length = kind == .unary and node.op == .len and reads(tree, node.a, variable);
        const indexed = kind == .index and reads(tree, node.a, variable) and node.v == 0;
        if (!length and !indexed) continue;
        const use = if (length) try arena.print("#{s}", .{x}) else try arena.print(
            "{s}[...]",
            .{x},
        );
        return try arena.print("[string \"codemode\"]:{d}: {s}: {s}(...) returns an iterator (a " ++
            "function), not a table" ++
            "\nhint: collect it first: local {s} = {{}}; for v in {s}(...) do {s}[#{s} + 1] = v " ++
            "end; then #{s} and {s}[i] work. Or loop once: for v in {s}(...) do ... end.", .{
            node.line,
            use,
            m,
            x,
            m,
            x,
            x,
            x,
            x,
            m,
        });
    }
    return null;
}

/// The first `x.field` of a helper's first value.
fn helper_use(
    arena: Allocator,
    tree: *const Ast,
    variable: u32,
    helper: Helper,
) Allocator.Error!?[]const u8 {
    const x = tree.name_text(tree.vars.items[variable].name);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.full(@intCast(index));
        if (kind != .index or !reads(tree, node.a, variable) or node.v == 0) continue;
        const result_fields = helper.values();
        // check's run-time hint: report is text, not a table
        var hint: []const u8 = switch (helper) {
            .check => try hint_module.hint_for(
                arena,
                tree.source,
                "attempt to index a boolean value",
                &.{},
            ),
            .plan_create => "",
        };
        if (hint.len == 0) {
            // a value named text would hide the text() function: the fix names it out
            var names: std.ArrayList(u8) = .empty;
            for (result_fields, 0..) |name, i| {
                if (i > 0) try names.appendSlice(arena, ", ");
                try names.appendSlice(arena, name.binding());
            }
            const last = result_fields[result_fields.len - 1];
            const format =
                "take the values apart: local {s} = {t}{{...}}; then use them by name (text({s})).";
            hint = try arena.print(format, .{ names.items, helper, last.binding() });
        }
        var field_names: [std.enums.values(Helper.ResultField).len][]const u8 = undefined;
        for (result_fields, field_names[0..result_fields.len]) |field, *name| {
            name.* = @tagName(field);
        }
        const values = field_names[0..result_fields.len];
        return try arena.print(
            "[string \"codemode\"]:{d}: {s}.{s}: {t}{{...}} returns {s}; {s} is its first value " ++
                "({s}), not a table\nhint: {s}",
            .{
                node.line,
                x,
                tree.str_text(@intCast(node.v)),
                helper,
                try std.mem.join(arena, ", ", values),
                x,
                values[0],
                hint,
            },
        );
    }
    return null;
}
