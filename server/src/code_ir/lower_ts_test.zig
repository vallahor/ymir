//! Differential tests of `lower_ts` against the oracle `lower_v0`: the rows of each entity, the
//! `into=` facts, the truncation flags and the encoded buffer must be equal, on small sources of
//! several languages and on this repository's own sources.
const std = @import("std");
const testing = std.testing;
const lower_ts = @import("lower_ts.zig");
const lower_v0 = @import("lower_v0.zig");
const materialize = @import("materialize.zig");
const CodeIr = @import("CodeIr.zig");
const universal = @import("../syntax/universal.zig");
const grammars = @import("../syntax/grammars.zig");
const ts = @import("../syntax/ts.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const import_config = @import("../syntax/import_config.zig");

const CompareError = error{ TestExpectedEqual, TestUnexpectedResult };

fn expect_rows_equal(comptime Row: type, want: []const Row, got: []const Row) CompareError!void {
    try testing.expectEqual(want.len, got.len);
    for (want, got, 0..) |want_row, got_row, i| {
        inline for (@typeInfo(Row).@"struct".field_names) |field_name| {
            const FieldType = @FieldType(Row, field_name);
            const want_value = @field(want_row, field_name);
            const got_value = @field(got_row, field_name);
            if (!lower_v0.field_eql(FieldType, want_value, got_value)) {
                const row_name = @typeName(Row);
                std.debug.print("{s} row {d}: field {s} differs\n", .{ row_name, i, field_name });
                return error.TestExpectedEqual;
            }
        }
    }
}

/// Each field of `Legacy` and of its `into=` facts: rows by `expect_rows_equal`.
fn expect_value_equal(comptime T: type, want: T, got: T) CompareError!void {
    switch (@typeInfo(T)) {
        .pointer => |pointer| {
            const is_rows = pointer.size == .slice and @typeInfo(pointer.child) == .@"struct";
            if (is_rows) return expect_rows_equal(pointer.child, want, got);
        },
        .optional => |optional| {
            try testing.expectEqual(want == null, got == null);
            if (want) |want_value| return expect_value_equal(optional.child, want_value, got.?);
            return;
        },
        .@"struct" => {
            inline for (@typeInfo(T).@"struct".field_names) |field_name| {
                const FieldType = @FieldType(T, field_name);
                const want_value = @field(want, field_name);
                try expect_value_equal(FieldType, want_value, @field(got, field_name));
            }
            return;
        },
        else => {},
    }
    try testing.expect(lower_v0.field_eql(T, want, got));
}

const Case = struct {
    builtin: grammars.Builtin,
    path: []const u8,
    source: []const u8,
    /// Set: the file is lowered as this grammar, with no built-in id (a user grammar).
    grammar: ?grammars.Grammar = null,
    config: ?*const import_config.ImportConfig = null,
};

/// Lowers `case` with both frontends and requires the same rows, flags and bytes. Gives the rows
/// of `lower_ts` (in `arena`).
fn check_equal(arena: std.mem.Allocator, case: Case) !lower_v0.Legacy {
    const gpa = testing.allocator;
    const tree = universal.parse_tree(case.builtin, case.source) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    const input = try input_of(arena, &tree_finder, case, tree);
    const want = try lower_v0.extract_legacy(arena, input);
    const got = (try lower_ts.extract(arena, input)) orelse return error.TestFellBack;
    try expect_value_equal(lower_v0.Legacy, want, got);

    const want_buffer = (try lower_v0.lower(gpa, arena, input)) orelse return error.NotLowered;
    defer gpa.free(want_buffer);
    const got_buffer = (try lower_ts.lower(gpa, arena, input)) orelse return error.NotLowered;
    defer gpa.free(got_buffer);
    try testing.expectEqualSlices(u8, want_buffer, got_buffer);

    const view: CodeIr.View = .init(got_buffer);
    const source: materialize.SourceView = .{ .path = case.path, .content = case.source };
    const M = materialize;
    const U = universal;
    try expect_rows_equal(U.SymbolRow, want.symbols, try M.symbols(arena, view, source));
    try expect_rows_equal(U.CallRow, want.calls, try M.calls(arena, view, source));
    try expect_rows_equal(U.RefRow, want.refs, try M.refs(arena, view, source));
    try expect_rows_equal(U.ImportRow, want.imports, try M.imports(arena, view, source));
    try expect_rows_equal(U.StringRow, want.strings, try M.strings(arena, view, source));
    try expect_rows_equal(U.CommentRow, want.comments, try M.comments(arena, view, source));
    try testing.expectEqual(want.calls_truncated, view.header_flags().calls_truncated);
    if (try materialize.into_facts(arena, view, source)) |into| {
        const want_into = want.into orelse return error.TestExpectedInto;
        try expect_rows_equal(U.Binding, want_into.bindings, into.bindings);
        try expect_rows_equal(U.TypedName, want_into.typed, into.typed);
        try expect_rows_equal(U.FileAlias, want_into.aliases, into.aliases);
        try testing.expectEqual(want_into.imports.len, into.imports.len);
    }
    return got;
}

/// The lowering input of `case` for `tree` (the caller owns the tree and the finder).
fn input_of(
    arena: std.mem.Allocator,
    tree_finder: *TreeFinder,
    case: Case,
    tree: *ts.Tree,
) !lower_v0.Input {
    const grammar = case.grammar orelse grammars.builtin_grammar(case.builtin);
    const defs = if (case.grammar) |user_grammar|
        (try tree_finder.grammar_defs(arena, user_grammar, case.source)) orelse &.{}
    else
        (try TreeFinder.defs_from_tree_with_metadata(
            tree_finder.finder(),
            arena,
            case.path,
            case.source,
            tree,
            grammar.language,
        )) orelse &.{};
    const input: lower_v0.Input = .{
        .path = case.path,
        .content = case.source,
        .tree = tree,
        .grammar = grammar,
        .builtin = if (case.grammar == null) case.builtin else null,
        .defs = defs,
        .tests = try .find(arena, case.builtin, tree, case.source),
        .import_config = case.config,
        .grammar_hash = lower_v0.grammar_hash(grammar),
        .schema_hash = lower_v0.schema_hash(grammar, case.config, .{}),
        .type_nodes = try type_nodes_of(arena, tree),
    };
    return input;
}

const NODES_COUNT_MAX: u32 = 2_000_000;

/// The named nodes whose kind holds "type": they stand for the `@type` captures of a highlight
/// query, so the typed `into=` facts are compared too.
fn type_nodes_of(arena: std.mem.Allocator, tree: *const ts.Tree) ![]const ts.Node {
    var nodes: std.ArrayList(ts.Node) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var visited: u32 = 0;
    tree: while (visited < NODES_COUNT_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const typed = std.mem.find(u8, ts.kind(node), "type") != null;
        if (typed and ts.ts_node_is_named(node)) try nodes.append(arena, node);
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :tree;
        }
    } else return error.TreeTooLarge;
    return nodes.items;
}

/// The nodes of `tree` in one preorder walk.
fn count_nodes(tree: *const ts.Tree) !u32 {
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var visited: u32 = 0;
    while (visited < NODES_COUNT_MAX) {
        visited += 1;
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) return visited;
        }
    }
    return error.TreeTooLarge;
}

fn check_cases(cases: []const Case) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    for (cases) |case| {
        errdefer std.debug.print("lower_ts case {s} differs\n", .{case.path});
        _ = try check_equal(arena_state.allocator(), case);
        _ = arena_state.reset(.retain_capacity);
    }
}

const ZIG_SOURCE =
    \\//! Module doc.
    \\const std = @import("std");
    \\const kit = @import("kit.zig");
    \\const go = kit.go;
    \\const List = std.ArrayList(u8);
    \\
    \\/// Adds one.
    \\pub fn add(x: u32) u32 {
    \\    // a line comment
    \\    const text = "value {d}";
    \\    go(text);
    \\    return helper(x) + kit.run(x);
    \\}
    \\
    \\fn helper(x: u32) u32 {
    \\    return x + 1;
    \\}
    \\
    \\const Point = struct {
    \\    x: u32,
    \\    fn len(p: Point) u32 {
    \\        return p.x;
    \\    }
    \\};
    \\
    \\test "add" {
    \\    try std.testing.expectEqual(2, add(1));
    \\}
    \\fn broken( {
    \\
;

const RUST_SOURCE =
    \\use std::collections::HashMap;
    \\use crate::kit::{run as go, stop};
    \\mod util;
    \\
    \\/// Adds one.
    \\fn add(x: i32) -> i32 {
    \\    let text = format!("value {x}");
    \\    // a comment
    \\    helper(x) + util::run(&text) + go(x)
    \\}
    \\
    \\struct Point { x: i32 }
    \\
    \\impl Point {
    \\    fn len(&self) -> i32 { self.x.max(1) }
    \\}
    \\
    \\#[cfg(test)]
    \\mod tests {
    \\    use super::*;
    \\    #[test]
    \\    fn works() { assert_eq!(add(1), 2); let _m: HashMap<u8, u8> = HashMap::new(); }
    \\}
    \\
;

const TS_SOURCE =
    \\import { readFile } from "fs";
    \\import * as path from "path";
    \\const lib = require("./lib");
    \\// a comment
    \\/** Doc. */
    \\export class Box {
    \\  value: number = 0;
    \\  open(name: string): string {
    \\    return `box ${name} ${this.value}` + path.join("a", name);
    \\  }
    \\}
    \\export function make(): Box {
    \\  const box = new Box();
    \\  lib.run(box.open("x"));
    \\  readFile("f");
    \\  return box;
    \\}
    \\
;

const PYTHON_SOURCE =
    \\import os
    \\from pkg.mod import thing as other, more
    \\# a comment
    \\class Box:
    \\    """Doc string."""
    \\    def open(self, name):
    \\        return f"box {name}" + os.path.join("a", name)
    \\
    \\@decorator
    \\def make():
    \\    box = Box()
    \\    other(box.open("x"))
    \\    return more
    \\
;

const GO_SOURCE =
    \\package main
    \\
    \\import (
    \\    "fmt"
    \\    str "strings"
    \\)
    \\
    \\// Box holds a value.
    \\type Box struct{ value int }
    \\
    \\func (b *Box) Open(name string) string {
    \\    return fmt.Sprintf("box %s", str.ToUpper(name))
    \\}
    \\
    \\func main() {
    \\    b := &Box{1}
    \\    fmt.Println(b.Open("x")) /* block */
    \\}
    \\
;

const C_SOURCE =
    \\#include <stdio.h>
    \\#include "kit.h"
    \\
    \\/* A point. */
    \\struct point { int x; };
    \\
    \\static int helper(int x) { return x + 1; }
    \\
    \\int main(void) {
    \\    // a comment
    \\    struct point p = { 1 };
    \\    printf("value %d\n", helper(p.x));
    \\    return kit_run(&p);
    \\}
    \\
;

const JAVA_SOURCE =
    \\package demo;
    \\
    \\import java.util.List;
    \\import static java.lang.Math.max;
    \\
    \\/** A box. */
    \\public class Box {
    \\    private int value = 0;
    \\    // a comment
    \\    public String open(String name) {
    \\        List<String> items = new java.util.ArrayList<>();
    \\        items.add("box " + name);
    \\        return String.valueOf(max(value, 1));
    \\    }
    \\}
    \\
;

const LUA_SOURCE =
    \\local kit = require("kit")
    \\local util = require "util"
    \\-- a comment
    \\--[[ a block ]]
    \\local function helper(x)
    \\  return x + 1
    \\end
    \\
    \\function M.open(self, name)
    \\  local text = "box " .. name
    \\  kit.run(text)
    \\  return util:go(helper(1))
    \\end
    \\
;

const ODIN_SOURCE =
    \\package demo
    \\
    \\import "core:fmt"
    \\import str "core:strings"
    \\
    \\// A point.
    \\Point :: struct { x: int }
    \\
    \\helper :: proc(x: int) -> int {
    \\    return x + 1
    \\}
    \\
    \\main :: proc() {
    \\    p := Point{1}
    \\    fmt.println("value", helper(p.x), str.to_upper("a"))
    \\}
    \\
;

const MARKDOWN_SOURCE =
    \\# Title
    \\
    \\Some `code` and a [link](other.md).
    \\
    \\```zig
    \\const a = 1;
    \\```
    \\
    \\## Part
    \\
    \\- item
    \\
;

const JSON_SOURCE =
    \\{
    \\  "name": "demo",
    \\  "list": [1, "two", { "three": 3 }],
    \\  "nested": { "key": "value" }
    \\}
    \\
;

test "lower_ts: rows equal lower_v0 on small sources of each language" {
    try check_cases(&.{
        .{ .builtin = .zig, .path = "src/demo.zig", .source = ZIG_SOURCE },
        .{ .builtin = .rust, .path = "src/demo.rs", .source = RUST_SOURCE },
        .{ .builtin = .typescript, .path = "src/demo.ts", .source = TS_SOURCE },
        .{ .builtin = .python, .path = "pkg/demo.py", .source = PYTHON_SOURCE },
        .{ .builtin = .go, .path = "cmd/main.go", .source = GO_SOURCE },
        .{ .builtin = .c, .path = "src/main.c", .source = C_SOURCE },
        .{ .builtin = .java, .path = "src/demo/Box.java", .source = JAVA_SOURCE },
        .{ .builtin = .lua, .path = "lua/demo.lua", .source = LUA_SOURCE },
        .{ .builtin = .odin, .path = "src/demo.odin", .source = ODIN_SOURCE },
        .{ .builtin = .markdown, .path = "docs/demo.md", .source = MARKDOWN_SOURCE },
        .{ .builtin = .json, .path = "data/demo.json", .source = JSON_SOURCE },
    });
}

test "lower_ts: rows equal lower_v0 when the path language is not the built-in grammar" {
    // The `.rs` path reads the rust rule for calls and refs, the zig tree reads the zig rule for
    // imports: two alias maps and two test forms.
    try check_cases(&.{.{ .builtin = .zig, .path = "src/mixed.rs", .source = ZIG_SOURCE }});
}

test "lower_ts: the truncation flags follow the caps of lower_v0" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const case: Case = .{ .builtin = .zig, .path = "src/demo.zig", .source = ZIG_SOURCE };
    const tree = universal.parse_tree(case.builtin, case.source) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    const input = try input_of(arena, &tree_finder, case, tree);
    const nodes = try count_nodes(tree);

    // The `lower_v0` walk counts a node when its cursor moves on: a tree of exactly
    // `nodes_max` nodes ends before the cap.
    const at_cap = (try lower_ts.extract_limited(arena, input, .{ .nodes_max = nodes })) orelse
        return error.TestFellBack;
    try testing.expect(!at_cap.calls_truncated);
    try testing.expect(!at_cap.refs_truncated);
    const below = (try lower_ts.extract_limited(arena, input, .{ .nodes_max = nodes - 1 })) orelse
        return error.TestFellBack;
    try testing.expect(below.calls_truncated);
    try testing.expect(below.calls.len <= at_cap.calls.len);

    // A row cap: the refs of the oracle walk with the same cap.
    const rows_max: u32 = 3;
    const want = try universal.extract_refs_filtered_status_limit(
        arena,
        case.path,
        case.source,
        tree,
        input.defs,
        .{},
        null,
        rows_max,
    );
    const capped = (try lower_ts.extract_limited(arena, input, .{ .rows_max = rows_max })) orelse
        return error.TestFellBack;
    try expect_rows_equal(universal.RefRow, want.rows, capped.refs);
    try testing.expectEqual(want.truncated, capped.refs_truncated);
    try testing.expect(capped.refs_truncated);
    try testing.expectEqual(rows_max, capped.calls.len);
    try testing.expect(capped.calls_truncated);
}

test "lower_ts: a tree past the walk cap takes the buffer of lower_v0" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const case: Case = .{ .builtin = .zig, .path = "src/demo.zig", .source = ZIG_SOURCE };
    const tree = universal.parse_tree(case.builtin, case.source) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    const input = try input_of(arena, &tree_finder, case, tree);
    const limits: lower_ts.Limits = .{ .walk_nodes_max = 3 };
    try testing.expectEqual(null, try lower_ts.extract_limited(arena, input, limits));
    const want = (try lower_v0.lower(gpa, arena, input)) orelse return error.NotLowered;
    defer gpa.free(want);
    const got = (try lower_ts.lower_limited(gpa, arena, input, limits)) orelse
        return error.NotLowered;
    defer gpa.free(got);
    try testing.expectEqualSlices(u8, want, got);
}

test "lower_ts: a runtime imports.zon test form sets the test flags with no rebuild" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = try import_config.ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    const override: [:0]const u8 =
        \\.{ .languages = .{.{ .lang = "zig", .lower = .{
        \\    .tests = .{ .word = "fn", .blocks = .{"function_declaration"} },
        \\} }} }
    ;
    try config.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try testing.expectEqual(0, faults.items.len);
    const embedded = try check_equal(arena, .{
        .builtin = .zig,
        .path = "src/demo.zig",
        .source = ZIG_SOURCE,
    });
    const loaded = try check_equal(arena, .{
        .builtin = .zig,
        .path = "src/demo.zig",
        .source = ZIG_SOURCE,
        .config = &config,
    });
    try testing.expectEqual(embedded.calls.len, loaded.calls.len);
    var changed: u32 = 0;
    for (embedded.calls, loaded.calls) |embedded_row, loaded_row| {
        if (embedded_row.test_block != loaded_row.test_block) changed += 1;
    }
    try testing.expect(changed > 0);
}

test "lower_ts: rows equal lower_v0 on repository sources" {
    try check_cases(&.{
        .{ .builtin = .zig, .path = "code_ir/builder.zig", .source = @embedFile("builder.zig") },
        .{ .builtin = .zig, .path = "code_ir/lower_v0.zig", .source = @embedFile("lower_v0.zig") },
        .{ .builtin = .zig, .path = "code_ir/lower_ts.zig", .source = @embedFile("lower_ts.zig") },
        .{
            .builtin = .zig,
            .path = "server/src/scout/dep_graph.zig",
            .source = @embedFile("../scout/dep_graph.zig"),
        },
        .{
            .builtin = .zig,
            .path = "server/src/syntax/universal.zig",
            .source = @embedFile("../syntax/universal.zig"),
        },
        .{
            .builtin = .zig,
            .path = "server/src/syntax/imports.zon",
            .source = @embedFile("../syntax/imports.zon"),
        },
    });
}

test "lower_ts: rows equal lower_v0 for a user grammar with no built-in id" {
    var user_grammar = grammars.builtin_grammar(.zig);
    user_grammar.name = "user_lang";
    user_grammar.outline = "(function_declaration \"fn\" @context name: (_) @name) @item";
    try check_cases(&.{.{
        .builtin = .zig,
        .path = "src/user.zig",
        .source = ZIG_SOURCE,
        .grammar = user_grammar,
    }});
}

test "lower_ts: a runtime imports.zon import rule drives the rows with no rebuild" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var config = try import_config.ImportConfig.load_default(arena);
    var faults: std.ArrayList(import_config.Fault) = .empty;
    const override: [:0]const u8 =
        \\.{ .languages = .{
        \\    .{ .lang = "go", .lower = .{ .import_rules = .{.{
        \\        .node = "package_clause",
        \\        .target = .node_text,
        \\    }} } },
        \\} }
    ;
    try config.merge_zon(arena, import_config.OVERRIDE_REL_PATH, override, &faults);
    try testing.expectEqual(0, faults.items.len);
    const embedded = try check_equal(arena, .{
        .builtin = .go,
        .path = "cmd/main.go",
        .source = GO_SOURCE,
    });
    const loaded = try check_equal(arena, .{
        .builtin = .go,
        .path = "cmd/main.go",
        .source = GO_SOURCE,
        .config = &config,
    });
    try testing.expect(embedded.imports.len > 0);
    try testing.expectEqual(1, loaded.imports.len);
    try testing.expectEqualStrings("package main", loaded.imports[0].target);
    // The calls keep the default `call_nodes` of `go`.
    try testing.expectEqual(embedded.calls.len, loaded.calls.len);
}

test "lower_ts: KindTable gives the role of each node kind in one array read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const grammar = grammars.builtin_grammar(.zig);
    const rule = import_config.ImportConfig.default_rule("zig") orelse return error.NoRule;
    const lower = universal.lower_rule_of(&rule, null);
    const table: lower_ts.KindTable = try .init(arena, grammar.language, .{
        .path_rule = &rule,
        .path_lower = &lower,
        .import_rule = &rule,
    });
    try testing.expectEqual(ts.ts_language_symbol_count(grammar.language), table.roles.len);
    // A symbol out of the table has no role.
    const outside: u16 = @intCast(table.roles.len);
    try testing.expectEqual(lower_ts.Role{}, table.role(outside));

    // Each node of a parsed tree: the role of its symbol is the answer of the predicates.
    const tree = universal.parse_tree(.zig, ZIG_SOURCE) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var seen: lower_ts.Role = .{};
    var visited: u32 = 0;
    const visited_max: u32 = 100_000;
    tree: while (visited < visited_max) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const kind = ts.kind(node);
        const role = table.role(ts.ts_node_symbol(node));
        try testing.expectEqual(universal.is_call_node(kind, &lower), role.call);
        try testing.expectEqual(universal.is_string_node(kind), role.string);
        try testing.expectEqual(std.mem.find(u8, kind, "comment") != null, role.comment);
        try testing.expectEqual(rule.has_import_node(kind) or role.import, role.import);
        if (role.call) seen.call = true;
        if (role.string) seen.string = true;
        if (role.comment) seen.comment = true;
        if (role.ref_ident) seen.ref_ident = true;
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :tree;
        }
    }
    try testing.expect(visited < visited_max);
    try testing.expect(seen.call and seen.string and seen.comment and seen.ref_ident);
}
