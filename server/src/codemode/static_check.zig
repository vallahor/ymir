//! The static check: problems found in the parse tree before any call runs. The tree is the
//! one the syntax gate made and the evaluator runs. A problem refuses the whole script, so no
//! half-done effects remain.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;
const helpers = @import("helpers.zig");
const tool_fields = @import("tool_fields.zig");

/// The most problems one check names; the rest are counted.
pub const PROBLEMS_SHOWN: u32 = 8;

/// The first problems of the tree as one text, or null when there are none. A call of
/// `tools.NAME` that names no tool is the name check's (name_check.zig): it knows the run's
/// tools table and the script's own entries.
pub fn check(arena: Allocator, tree: *const Ast) Allocator.Error!?[]const u8 {
    return check_from(arena, tree, 0);
}

/// `check` of the nodes from `first` (the statements of a streamed run not run yet).
pub fn check_from(arena: Allocator, tree: *const Ast, first: u32) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    const kinds = tree.nodes.items(.kind);
    const lines = tree.nodes.items(.line);
    for (kinds[first..], first..) |kind, index| {
        if (kind != .call) continue;
        const problem = unknown_field(tree, @intCast(index)) orelse continue;
        count += 1;
        if (count > PROBLEMS_SHOWN) continue;
        if (text.items.len > 0) try text.append(arena, '\n');
        try text.print(arena, "[string \"codemode\"]:{d}: ", .{lines[index]});
        try describe(arena, &text, problem);
    }
    if (count == 0) return null;
    if (count > PROBLEMS_SHOWN) try text.print(arena, "\n{d} more problems", .{count - PROBLEMS_SHOWN});
    return text.items;
}

/// One problem of the tree: a literal field that is no field of the helper.
const Problem = struct { helper: helpers.Helper, field: []const u8, fields: []const []const u8 };

/// The text of `problem`, after its line prefix.
fn describe(arena: Allocator, text: *std.ArrayList(u8), problem: Problem) Allocator.Error!void {
    try text.print(arena, "{s}: unknown field {s}; fields: ", .{ @tagName(problem.helper), problem.field });
    for (problem.fields, 0..) |field, i| {
        if (i > 0) try text.appendSlice(arena, ", ");
        try text.appendSlice(arena, field);
    }
}

/// `helper{...}` of a helper with named fields, where a literal key of the table is no field
/// and no typo of one (`expect` is a field of every call). The run takes or names a typo.
fn unknown_field(tree: *const Ast, id: u32) ?Problem {
    const node = tree.nodes.get(id);
    assert(node.kind == .call);
    const callee = tree.nodes.get(node.a);
    if (callee.kind != .global) return null;
    const helper = helpers.helper_of(tree.name_text(callee.name)) orelse return null;
    const fields = helpers.SPECS.get(helper).fields orelse return null;
    const args = tree.span_ids(node.list);
    if (args.len != 1) return null;
    const table = tree.nodes.get(args[0]);
    if (table.kind != .table) return null;
    for (tree.span_ids(table.list2)) |key| {
        if (key == 0) continue;
        const key_node = tree.nodes.get(key);
        if (key_node.kind != .string) continue;
        const field = tree.str_text(@intCast(key_node.v));
        if (helpers.is_field(helper, field) or helpers.is_alias(helper, field)) continue;
        if (helpers.is_coordination(helper) and tool_fields.is_option(field)) continue;
        if (tool_fields.typo_of(field, fields, &.{}, true).len > 0) continue;
        return .{ .helper = helper, .field = field, .fields = fields };
    }
    return null;
}

const testing = std.testing;
const Parser = @import("../lua/parser.zig").Parser;

fn check_source(arena: Allocator, parser: *Parser, source: []const u8) !?[]const u8 {
    try testing.expect(try parser.parse(source, .{}));
    return check(arena, &parser.ast);
}

test "codemode static check: an unknown field of a helper refuses the script" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const u = (try check_source(arena, &parser, "local x = 1\ntail{path='a', nn=3}")).?;
    try testing.expectEqualStrings("[string \"codemode\"]:2: tail: unknown field nn; fields: path, n, match, regex", u);
    // known fields, expect, a computed argument and a positional helper pass
    try testing.expectEqual(@as(?[]const u8, null), try check_source(arena, &parser, "tail{path='a', n=3, expect='any'} local t = {zz=1} tail(t) pick({zz=1}, 'a')"));
    // a local named like a helper is no helper call
    try testing.expectEqual(@as(?[]const u8, null), try check_source(arena, &parser, "local function tail(t) return t end tail{zz=1}"));
}

test "codemode static check: tools.NAME and async are left to the name check" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // A read of tools.NAME that is no tool gives nil.
    try testing.expectEqual(@as(?[]const u8, null), try check_source(arena, &parser, "print(type(tools.reed))"));
    // async and await are plain names.
    try testing.expectEqual(@as(?[]const u8, null), try check_source(arena, &parser, "local async = 1 print(async) await(async)"));
}
