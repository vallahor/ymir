//! The name check before a run: a call or a use the run would fail on for sure, found in the
//! parse tree against the globals the run's setup made. It refuses before any call runs, so no
//! half-done effects remain. It finds:
//!   - a call of a global that the globals and the script do not define;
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

/// The end of the check's error: nothing ran.
pub const PRE_CHECK_NOTE = "no code ran: the check before the run found it";

/// The calls that return an iterator (a function), not a table.
const Maker = enum { lines, @"string.lines", @"string.gmatch", @"re.gmatch" };

/// The helpers whose first value is a boolean or a number, with the names of their values.
const Helper = enum {
    check,
    plan_create,

    fn values(helper: Helper) []const []const u8 {
        return switch (helper) {
            .check => &.{ "ok", "report", "items" },
            .plan_create => &.{ "plan", "text" },
        };
    }
};

/// The names that make globals at run time.
const RuntimeName = enum { _G, _ENV, load };

/// What a script's own code makes: the globals it assigns, and whether it makes globals at
/// run time.
const Defined = struct {
    assigned: std.StringHashMapUnmanaged(void) = .empty,
    runtime_names: bool = false,

    fn has(defined: *const Defined, name: []const u8) bool {
        return defined.assigned.contains(name);
    }
};

/// The first problem of `tree` with its position (and a hint line where the fix is known), or
/// null. `globals` is the run's global table after its setup.
pub fn check(arena: Allocator, tree: *const Ast, objects: *const value.Objects, globals: value.TableId) Allocator.Error!?[]const u8 {
    const defined = try defined_of(arena, tree);
    const protected = try protected_of(arena, tree);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (protected[index]) continue;
        const id: NodeId = @intCast(index);
        const problem = switch (kind) {
            .call => try global_call(arena, tree, id, &defined, objects, globals),
            .local_decl => try local_use(arena, tree, id, &defined),
            else => null,
        };
        if (problem) |text| return text;
    }
    return null;
}

fn defined_of(arena: Allocator, tree: *const Ast) Allocator.Error!Defined {
    var defined: Defined = .{};
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.nodes.get(index);
        switch (kind) {
            .assign => for (tree.span_ids(node.list2)) |target| {
                const t = tree.nodes.get(target);
                if (t.kind == .global) try defined.assigned.put(arena, tree.name_text(t.name), {});
            },
            .global => {
                if (std.meta.stringToEnum(RuntimeName, tree.name_text(node.name)) != null) defined.runtime_names = true;
                // a script local or upvalue named _ENV is in scope
                if (node.a != 0) defined.runtime_names = true;
            },
            else => {},
        }
    }
    return defined;
}

/// The nodes under the arguments of a pcall or xpcall call, function bodies included.
fn protected_of(arena: Allocator, tree: *const Ast) Allocator.Error![]bool {
    const count = tree.nodes.len;
    const protected = try arena.alloc(bool, count);
    @memset(protected, false);
    var stack: std.ArrayList(NodeId) = .empty;
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        if (kind != .call) continue;
        const node = tree.nodes.get(index);
        const callee = tree.nodes.get(node.a);
        if (callee.kind != .global) continue;
        const name = tree.name_text(callee.name);
        if (!std.mem.eql(u8, name, "pcall") and !std.mem.eql(u8, name, "xpcall")) continue;
        for (tree.span_ids(node.list)) |arg| try stack.append(arena, arg);
        // Each node is marked once, so the walk ends within the node count.
        while (stack.pop()) |id| {
            if (id == 0 or protected[id]) continue;
            protected[id] = true;
            const child = tree.nodes.get(id);
            switch (child.kind) {
                .function, .local_function => try stack.append(arena, tree.protos.items[@intCast(child.v)].body),
                else => {},
            }
            for ([_]NodeId{ child.a, child.b, child.c, child.d }) |next| try stack.append(arena, next);
            for (tree.span_ids(child.list)) |next| try stack.append(arena, next);
            for (tree.span_ids(child.list2)) |next| try stack.append(arena, next);
        }
    }
    return protected;
}

/// `NAME(...)` of a global that no setup and no assignment of the script makes.
fn global_call(arena: Allocator, tree: *const Ast, id: NodeId, defined: *const Defined, objects: *const value.Objects, globals: value.TableId) Allocator.Error!?[]const u8 {
    const node = tree.nodes.get(id);
    assert(node.kind == .call);
    const callee = tree.nodes.get(node.a);
    if (callee.kind != .global or defined.runtime_names) return null;
    const name = tree.name_text(callee.name);
    if (defined.has(name)) return null;
    if (value.raw_get_str(objects, globals, name).kind != .nil) return null;
    return try std.fmt.allocPrint(arena, "[string \"codemode\"]:{d}: attempt to call a nil value (global '{s}')", .{ node.line, name });
}

/// `local x = <an iterator maker or a helper with values>`: the first use of x that the value
/// cannot take.
fn local_use(arena: Allocator, tree: *const Ast, id: NodeId, defined: *const Defined) Allocator.Error!?[]const u8 {
    const node = tree.nodes.get(id);
    assert(node.kind == .local_decl);
    const vars = tree.span_ids(node.vars);
    const values = tree.span_ids(node.list);
    if (vars.len != 1 or values.len != 1) return null;
    const variable = vars[0];
    const declared = tree.vars.items[variable];
    if (declared.flags.assigned) return null;
    const call = tree.nodes.get(values[0]);
    if (call.kind != .call) return null;
    const callee = tree.nodes.get(call.a);
    if (callee.kind == .global) {
        const name = tree.name_text(callee.name);
        if (defined.has(name)) return null;
        if (std.meta.stringToEnum(Helper, name)) |helper| return helper_use(arena, tree, variable, helper);
        // string.lines and the gmatch forms are fields of a library, not globals
        return switch (std.meta.stringToEnum(Maker, name) orelse return null) {
            .lines => |maker| iterator_use(arena, tree, variable, maker),
            else => null,
        };
    }
    if (callee.kind != .index or callee.v == 0) return null;
    const table = tree.nodes.get(callee.a);
    if (table.kind != .global) return null;
    const library = tree.name_text(table.name);
    if (defined.has(library)) return null;
    var buffer: [32]u8 = undefined;
    const full = std.mem.print(&buffer, "{s}.{s}", .{ library, tree.str_text(@intCast(callee.v)) }) catch return null;
    return switch (std.meta.stringToEnum(Maker, full) orelse return null) {
        .lines => null,
        else => |maker| iterator_use(arena, tree, variable, maker),
    };
}

/// True when `id` reads the local `variable`.
fn reads(tree: *const Ast, id: NodeId, variable: u32) bool {
    if (id == 0) return false;
    const node = tree.nodes.get(id);
    return node.kind == .local and node.v == variable;
}

/// The first `#x` or `x[i]` of an iterator.
fn iterator_use(arena: Allocator, tree: *const Ast, variable: u32, maker: Maker) Allocator.Error!?[]const u8 {
    const x = tree.name_text(tree.vars.items[variable].name);
    const m = @tagName(maker);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.nodes.get(index);
        const length = kind == .unary and node.op == .len and reads(tree, node.a, variable);
        const indexed = kind == .index and reads(tree, node.a, variable) and node.v == 0;
        if (!length and !indexed) continue;
        const use = if (length) try std.fmt.allocPrint(arena, "#{s}", .{x}) else try std.fmt.allocPrint(arena, "{s}[...]", .{x});
        return try std.fmt.allocPrint(arena, "[string \"codemode\"]:{d}: {s}: {s}(...) returns an iterator (a function), not a table" ++
            "\nhint: collect it first: local {s} = {{}}; for v in {s}(...) do {s}[#{s} + 1] = v end; then #{s} and {s}[i] work. Or loop once: for v in {s}(...) do ... end.", .{ node.line, use, m, x, m, x, x, x, x, m });
    }
    return null;
}

/// The first `x.field` of a helper's first value.
fn helper_use(arena: Allocator, tree: *const Ast, variable: u32, helper: Helper) Allocator.Error!?[]const u8 {
    const x = tree.name_text(tree.vars.items[variable].name);
    const kinds = tree.nodes.items(.kind);
    for (kinds, 0..) |kind, index| {
        const node = tree.nodes.get(index);
        if (kind != .index or !reads(tree, node.a, variable) or node.v == 0) continue;
        const values = helper.values();
        // check's run-time hint: report is text, not a table
        var hint: []const u8 = switch (helper) {
            .check => try hint_module.hint_for(arena, tree.source, "attempt to index a boolean value", &.{}),
            .plan_create => "",
        };
        if (hint.len == 0) {
            // a value named text would hide the text() function: the fix names it out
            var names: std.ArrayList(u8) = .empty;
            for (values, 0..) |name, i| {
                if (i > 0) try names.appendSlice(arena, ", ");
                try names.appendSlice(arena, if (std.mem.eql(u8, name, "text")) "out" else name);
            }
            const last = values[values.len - 1];
            hint = try std.fmt.allocPrint(arena, "take the values apart: local {s} = {t}{{...}}; then use them by name (text({s})).", .{ names.items, helper, if (std.mem.eql(u8, last, "text")) "out" else last });
        }
        return try std.fmt.allocPrint(arena, "[string \"codemode\"]:{d}: {s}.{s}: {t}{{...}} returns {s}; {s} is its first value ({s}), not a table\nhint: {s}", .{ node.line, x, tree.str_text(@intCast(node.v)), helper, try std.mem.join(arena, ", ", values), x, values[0], hint });
    }
    return null;
}
