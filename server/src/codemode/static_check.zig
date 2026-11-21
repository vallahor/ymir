//! The static check: problems found in the parse tree before any call runs. The tree is the
//! one the syntax gate made and the evaluator runs. A problem refuses the whole script, so no
//! half-done effects remain.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ast_module = @import("../lua/ast.zig");
const Ast = ast_module.Ast;

/// The most problems one check names; the rest are counted.
pub const PROBLEMS_SHOWN: u32 = 8;

/// The first problems of the tree as one text, or null when there are none. `tool_names` are
/// the names `tools.NAME` may use.
pub fn check(arena: Allocator, tree: *const Ast, tool_names: []const []const u8) Allocator.Error!?[]const u8 {
    return check_from(arena, tree, 0, tool_names);
}

/// `check` of the nodes from `first` (the statements of a streamed run not run yet).
pub fn check_from(arena: Allocator, tree: *const Ast, first: u32, tool_names: []const []const u8) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    var count: u32 = 0;
    const kinds = tree.nodes.items(.kind);
    const lines = tree.nodes.items(.line);
    for (kinds[first..], first..) |kind, index| {
        if (kind != .index) continue;
        const problem = try unknown_tool(arena, tree, @intCast(index), tool_names);
        const message = problem orelse continue;
        count += 1;
        if (count > PROBLEMS_SHOWN) continue;
        if (text.items.len > 0) try text.append(arena, '\n');
        try text.print(arena, "[string \"codemode\"]:{d}: {s}", .{ lines[index], message });
    }
    if (count == 0) return null;
    if (count > PROBLEMS_SHOWN) try text.print(arena, "\n{d} more problems", .{count - PROBLEMS_SHOWN});
    return text.items;
}

/// `tools.NAME` where NAME is no tool of the catalog.
fn unknown_tool(arena: Allocator, tree: *const Ast, id: u32, tool_names: []const []const u8) Allocator.Error!?[]const u8 {
    const node = tree.nodes.get(id);
    assert(node.kind == .index);
    if (node.v == 0) return null;
    const table = tree.nodes.get(node.a);
    if (table.kind != .global or !std.mem.eql(u8, tree.name_text(table.name), "tools")) return null;
    const name = tree.str_text(@intCast(node.v));
    for (tool_names) |known| {
        if (std.mem.eql(u8, known, name)) return null;
    }
    var list: std.ArrayList(u8) = .empty;
    for (tool_names, 0..) |known, i| {
        if (i > 0) try list.appendSlice(arena, ", ");
        try list.appendSlice(arena, known);
    }
    return try std.fmt.allocPrint(arena, "tools.{s} is no tool (field '{s}'); the tools: {s}", .{ name, name, list.items });
}

const testing = std.testing;
const Parser = @import("../lua/parser.zig").Parser;

fn check_source(arena: Allocator, parser: *Parser, source: []const u8) !?[]const u8 {
    try testing.expect(try parser.parse(source, .{}));
    return check(arena, &parser.ast, &.{ "read", "write" });
}

test "codemode static check: an unknown tool refuses the script" {
    var parser: Parser = undefined;
    parser.init(testing.allocator);
    defer parser.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(@as(?[]const u8, null), try check_source(arena, &parser, "local r = tools.read{path='a'} print(r)"));
    const u = (try check_source(arena, &parser, "tools.reed{path='a'}")).?;
    try testing.expectEqualStrings("[string \"codemode\"]:1: tools.reed is no tool (field 'reed'); the tools: read, write", u);
    // async and await are plain names.
    try testing.expectEqual(@as(?[]const u8, null), try check_source(arena, &parser, "local async = 1 print(async) await(async)"));
}
