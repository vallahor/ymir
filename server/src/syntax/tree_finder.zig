//! The syntax finder: definitions and references from a tree-sitter tree. A file's grammar comes
//! from its extension: a user grammar of the store wins, then a built-in grammar, then a pinned
//! grammar the store downloads and compiles. A file with no grammar, or one whose grammar failed,
//! gets the line finder's answer.
//!
//! The syntax finder. It keeps one compiled outline query per grammar and the idle parsers of
//! earlier calls; it must not move after its first call, and `deinit` frees them.

const TreeFinder = @This();

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const ImportConfig = @import("import_config.zig").ImportConfig;
const Store = @import("installer.zig");
const finder_module = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const Stop = @import("../search/stop.zig");

const Def = finder_module.Def;
const DefKind = finder_module.DefKind;
const Ref = finder_module.Ref;
const RefKind = finder_module.RefKind;
const Finder = finder_module;
const Grammar = grammars.Grammar;
const DefsCache = @import("../harness/defs_cache.zig");
var definitions_cache: DefsCache = .{};
var next_query_generation: std.atomic.Value(u64) = .init(1 << 32);

io: Io,
line: line_finder.LineFinder = .{},
/// Downloaded and user grammars; null: the built-ins only.
store: ?*Store = null,
/// The runtime `imports.zon` rules (borrowed: the owner keeps them alive and unchanged while
/// the finder runs). Null: the embedded default rules.
import_config: ?*const ImportConfig = null,
mutex: Io.Mutex = .init,
compiled: [QUERIES_MAX]Compiled = undefined,
compiled_count: u32 = 0,
idle: [SLOTS_MAX]ParseSlot = undefined,
idle_count: u32 = 0,
/// Outline query compiles so far: at most one per grammar.
compiles: u32 = 0,

/// The largest file parsed; a larger one gets the line finder (tree-sitter lengths are u32).
pub const SOURCE_BYTES_MAX: u32 = 16 << 20;
/// Query matches read per file at most.
const MATCHES_MAX: u32 = 1 << 20;
/// Tree nodes a reference walk visits at most.
const NODES_MAX: u32 = 1 << 24;
/// References kept per file at most.
pub const REFS_MAX = finder_module.REFS_MAX;
/// Items open around one item at most; a deeper item is left out.
const DEPTH_MAX: u32 = 64;
/// Parents an item climbs at most to hold its names or to reach its declaration.
const CLIMB_MAX: u32 = 16;
/// Captures of one match read at most.
const CAPTURES_MAX: u32 = 64;
/// Grammars whose compiled outline query the finder keeps; a grammar past them gets the line
/// finder.
const QUERIES_MAX: u32 = 64;
/// Idle parsers the finder keeps for reuse; a parser past them is deleted after its parse.
const SLOTS_MAX: u32 = 16;
/// Capture roles kept per outline query; a later capture has no role.
const ROLES_MAX: u32 = 64;
/// Names one reference walk looks for at most; more names take more walks.
pub const NAMES_MAX: u32 = 64;

/// One grammar's outline query, compiled once and then shared by every thread: a query is read
/// only after its compile. `query` null: the compile failed, and it is not tried again.
const Compiled = struct {
    generation: u64,
    language: *const ts.Language,
    outline: []const u8,
    query: ?*ts.Query,
    roles: [ROLES_MAX]Role,
    item_kinds: [ROLES_MAX]?DefKind,
    role_count: u32,
};

/// A parser and a query cursor; one thread uses them at a time.
const ParseSlot = struct {
    language: *const ts.Language,
    parser: *ts.Parser,
    cursor: *ts.QueryCursor,

    fn close(slot: ParseSlot) void {
        ts.ts_query_cursor_delete(slot.cursor);
        ts.ts_parser_delete(slot.parser);
    }
};

const VTABLE: Finder.VTable = .{
    .defs = defs_entry,
    .defs_with_metadata = defs_with_metadata_entry,
    .refs = refs_entry,
    .refs_many = refs_many_entry,
    .note = note_entry,
    .missing_install = missing_install_entry,
    .language = language_entry,
    .knows = knows_entry,
    .parses = parses_entry,
    .calls = calls_entry,
};

pub fn deinit(tree_finder: *TreeFinder) void {
    for (tree_finder.compiled[0..tree_finder.compiled_count]) |compiled| {
        if (compiled.query) |query| ts.ts_query_delete(query);
    }
    for (tree_finder.idle[0..tree_finder.idle_count]) |slot| slot.close();
    tree_finder.* = undefined;
}

pub fn finder(tree_finder: *TreeFinder) Finder {
    return .{ .context = tree_finder, .vtable = &VTABLE };
}

/// The outline query of a grammar, compiled on its first use; null: it does not compile,
/// or the cache is full.
fn outline_query(tree_finder: *TreeFinder, grammar: Grammar) ?*const Compiled {
    if (grammar.outline.len == 0) return null;
    tree_finder.mutex.lockUncancelable(tree_finder.io);
    defer tree_finder.mutex.unlock(tree_finder.io);
    for (tree_finder.compiled[0..tree_finder.compiled_count]) |*compiled| {
        if (compiled.language != grammar.language) continue;
        if (compiled.outline.ptr != grammar.outline.ptr or
            compiled.outline.len != grammar.outline.len) continue;
        return if (compiled.query != null) compiled else null;
    }
    if (tree_finder.compiled_count == QUERIES_MAX) return null;
    const compiled = &tree_finder.compiled[tree_finder.compiled_count];
    compiled.* = .{
        .generation = query_generation(grammar),
        .language = grammar.language,
        .outline = grammar.outline,
        .query = null,
        .roles = @splat(.none),
        .item_kinds = @splat(null),
        .role_count = 0,
    };
    tree_finder.compiled_count += 1;
    tree_finder.compiles += 1;
    if (grammar.outline.len > std.math.maxInt(u32)) return null;
    var error_offset: u32 = 0;
    var error_type: ts.QueryError = .none;
    const query = ts.ts_query_new(
        grammar.language,
        grammar.outline.ptr,
        @intCast(grammar.outline.len),
        &error_offset,
        &error_type,
    ) orelse return null;
    compiled.query = query;
    compiled.role_count = @min(ts.ts_query_capture_count(query), ROLES_MAX);
    for (compiled.roles[0..compiled.role_count], 0..) |*role, index| {
        var length: u32 = 0;
        const name = ts.ts_query_capture_name_for_id(query, @intCast(index), &length);
        const cap_name = name[0..length];
        if (std.mem.startsWith(u8, cap_name, "item.")) {
            if (std.meta.stringToEnum(DefKind, cap_name["item.".len..])) |k| {
                role.* = .item;
                compiled.item_kinds[index] = k;
                continue;
            }
        }
        role.* = ROLES.get(cap_name) orelse .none;
    }
    return compiled;
}

/// An idle parser and cursor, one of the same language first; else new ones. Null: tree-
/// sitter could not make them or the language does not load.
fn take(tree_finder: *TreeFinder, language: *const ts.Language) ?ParseSlot {
    const reused: ?ParseSlot = blk: {
        tree_finder.mutex.lockUncancelable(tree_finder.io);
        defer tree_finder.mutex.unlock(tree_finder.io);
        if (tree_finder.idle_count == 0) break :blk null;
        var at: u32 = tree_finder.idle_count - 1;
        for (tree_finder.idle[0..tree_finder.idle_count], 0..) |slot, index| {
            if (slot.language == language) {
                at = @intCast(index);
                break;
            }
        }
        const slot = tree_finder.idle[at];
        tree_finder.idle_count -= 1;
        tree_finder.idle[at] = tree_finder.idle[tree_finder.idle_count];
        break :blk slot;
    };
    if (reused) |slot| {
        if (slot.language == language) return slot;
        if (ts.ts_parser_set_language(slot.parser, language)) return .{
            .language = language,
            .parser = slot.parser,
            .cursor = slot.cursor,
        };
        slot.close();
        return null;
    }
    const parser = ts.ts_parser_new() orelse return null;
    const cursor = ts.ts_query_cursor_new() orelse {
        ts.ts_parser_delete(parser);
        return null;
    };
    const slot: ParseSlot = .{ .language = language, .parser = parser, .cursor = cursor };
    if (!ts.ts_parser_set_language(parser, language)) {
        slot.close();
        return null;
    }
    return slot;
}

fn give(tree_finder: *TreeFinder, slot: ParseSlot) void {
    tree_finder.mutex.lockUncancelable(tree_finder.io);
    defer tree_finder.mutex.unlock(tree_finder.io);
    if (tree_finder.idle_count == SLOTS_MAX) return slot.close();
    tree_finder.idle[tree_finder.idle_count] = slot;
    tree_finder.idle_count += 1;
}

/// One parse of `data`; null when a step fails or `watch` ended it.
fn open(tree_finder: *TreeFinder, grammar: Grammar, data: []const u8, watch: ?*Watch) ?Parsed {
    if (data.len > SOURCE_BYTES_MAX) return null;
    const compiled = tree_finder.outline_query(grammar) orelse return null;
    const slot = tree_finder.take(grammar.language) orelse return null;
    const tree = parse(slot.parser, data, watch) orelse {
        ts.ts_parser_reset(slot.parser);
        tree_finder.give(slot);
        return null;
    };
    return .{
        .slot = slot,
        .tree = tree,
        .query = compiled.query.?,
        .roles = compiled.roles[0..compiled.role_count],
        .item_kinds = compiled.item_kinds[0..compiled.role_count],
        .values = value_kinds(tree_finder.import_config, grammar.name),
        .type_values = type_value_nodes(tree_finder.import_config, grammar.name),
    };
}

/// Whether the constants and variables of the grammar `name` take the kind of their value: the
/// `lower.value_kinds` field of its `imports.zon` rule (`config` null: the embedded rules).
/// Every other grammar gives an item the kind of its declaration node alone, so a JSON key
/// that holds an object stays a variable.
fn value_kinds(config: ?*const ImportConfig, name: []const u8) bool {
    const rule = if (config) |loaded| loaded.get(name) else ImportConfig.default_rule(name);
    return if (rule) |found| found.lower.value_kinds else false;
}

/// The value nodes that define a type in the grammar `name` (an error set, an opaque type, a
/// type alias): the `lower.type_value_nodes` field of its `imports.zon` rule (`config` null:
/// the embedded rules).
fn type_value_nodes(config: ?*const ImportConfig, name: []const u8) []const []const u8 {
    const rule = if (config) |loaded| loaded.get(name) else ImportConfig.default_rule(name);
    return if (rule) |found| found.lower.type_value_nodes else &.{};
}

fn close(tree_finder: *TreeFinder, parsed: Parsed) void {
    ts.ts_tree_delete(parsed.tree);
    tree_finder.give(parsed.slot);
}

/// The definitions of `data` with `grammar`, in source order; null: the parse or the query
/// failed.
pub fn grammar_defs(
    tree_finder: *TreeFinder,
    arena: Allocator,
    grammar: Grammar,
    data: []const u8,
) Allocator.Error!?[]const Def {
    return tree_finder.defs_watched(arena, grammar, data, null, false);
}

/// `grammar_defs` that `stop` ends inside the parse and inside the outline query too, so a
/// slow file ends a few hundred parse steps after the stop.
pub fn grammar_defs_until(
    tree_finder: *TreeFinder,
    arena: Allocator,
    grammar: Grammar,
    data: []const u8,
    stop: Stop,
) (Allocator.Error || Stop.Error)!?[]const Def {
    try stop.check();
    var watch: Watch = .{ .stop = stop };
    const found = try tree_finder.defs_watched(arena, grammar, data, &watch, false);
    if (watch.ended) |err| return err;
    return found;
}

fn defs_watched(
    tree_finder: *TreeFinder,
    arena: Allocator,
    grammar: Grammar,
    data: []const u8,
    watch: ?*Watch,
    metadata: bool,
) Allocator.Error!?[]const Def {
    const parsed = tree_finder.open(grammar, data, watch) orelse return null;
    defer tree_finder.close(parsed);
    const items = try outline(arena, parsed, data, watch, metadata) orelse return null;
    if (watch) |held| {
        if (held.ended != null) return null;
    }
    return try nest(arena, items, data);
}

/// The uses of `name` (its last part after `.` or `:`) in `data`, one per line in line
/// order: identifier leaves outside strings, a word in a comment as `comment`, a callee as
/// `call`. The names of the definitions are left out. Null: the parse failed.
pub fn grammar_refs(
    tree_finder: *TreeFinder,
    arena: Allocator,
    grammar: Grammar,
    data: []const u8,
    name: []const u8,
) Allocator.Error!?[]const Ref {
    const found = try tree_finder.grammar_refs_many(
        arena,
        grammar,
        data,
        &.{name},
    ) orelse return null;
    return found[0];
}

/// The uses of each of `names` in `data`, one list per name in the same order, from one
/// parse and one walk per `NAMES_MAX` names. Null: the parse failed.
pub fn grammar_refs_many(
    tree_finder: *TreeFinder,
    arena: Allocator,
    grammar: Grammar,
    data: []const u8,
    names: []const []const u8,
) Allocator.Error!?[]const []const Ref {
    const out = try arena.alloc([]const Ref, names.len);
    if (names.len == 0) return out;
    const parsed = tree_finder.open(grammar, data, null) orelse return null;
    defer tree_finder.close(parsed);
    const items = try outline(arena, parsed, data, null, false) orelse return null;
    var from: usize = 0;
    while (from < names.len) : (from += NAMES_MAX) {
        const end = @min(names.len, from + NAMES_MAX);
        try walk_refs(arena, parsed, items, data, names[from..end], out[from..end]);
    }
    return out;
}

/// The grammar of a path, or null: the line finder answers. A built-in or downloaded grammar
/// with no outline query (bash, toml) only highlights.
pub fn grammar_of(tree_finder: *TreeFinder, path: []const u8) ?Grammar {
    const extension = grammars.extension_of(path);
    if (tree_finder.store) |store| {
        if (store.user_grammar(extension)) |grammar| return grammar;
    }
    const known = grammars.known_of_path(path) orelse return null;
    return switch (known) {
        .builtin => |builtin| if (grammars.BUILTINS.get(builtin).outline.len > 0)
            grammars.builtin_grammar(builtin)
        else
            null,
        .download => |download| if (tree_finder.store) |store| grammar: {
            const grammar = store.download_grammar(download) orelse break :grammar null;
            break :grammar if (grammar.outline.len > 0) grammar else null;
        } else null,
    };
}

/// Built-in parser/query pairs are immutable and share a generation across finders.
/// A loaded or overridden pair gets a new generation on each compile; its address
/// need not stay unique after the finder is destroyed.
fn query_generation(grammar: Grammar) u64 {
    if (std.meta.stringToEnum(grammars.Builtin, grammar.name)) |builtin| {
        const fixed = grammars.builtin_grammar(builtin);
        if (fixed.language == grammar.language and std.mem.eql(u8, fixed.outline, grammar.outline))
            return @backingInt(builtin);
    }
    return next_query_generation.fetchAdd(1, .monotonic);
}

/// A cache hit owns no grammar or parser, and no slice into the caller's arena.
/// A different finder or a failed parse takes its normal path without admission.
/// The definitions have their signatures: grep's expand shows them.
pub fn cached_defs(
    source: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    stamp: ?DefsCache.Stamp,
) Allocator.Error!?[]const Def {
    const identity = stamp orelse return source.defs_with_metadata(arena, path, data);
    if (source.vtable != &VTABLE or data.len > SOURCE_BYTES_MAX)
        return source.defs_with_metadata(arena, path, data);
    const owner: *TreeFinder = @ptrCast(@alignCast(source.context));
    const grammar = owner.grammar_of(path) orelse return owner.line.finder().defs(arena, path, data);
    const query = owner.outline_query(grammar) orelse return owner.line.finder().defs(arena, path, data);
    const key = DefsCache.key_of(identity, data, query.generation);
    if (key) |k| {
        if (try definitions_cache.get(owner.io, arena, path, k)) |hit| return hit;
    }
    const found = try owner.defs_watched(arena, grammar, data, null, true) orelse
        return owner.line.finder().defs(arena, path, data);
    if (key) |k| try definitions_cache.put(owner.io, std.heap.smp_allocator, path, k, found);
    return found;
}

fn defs_entry(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const Def {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    if (tree_finder.grammar_of(path)) |grammar| {
        if (try tree_finder.grammar_defs(arena, grammar, data)) |found| return found;
    }
    return tree_finder.line.finder().defs(arena, path, data);
}

/// True when `source` is a syntax finder: its `defs` is safe on many threads at once.
pub fn is_tree_finder(source: Finder) bool {
    return source.vtable == &VTABLE;
}

/// `source.defs(arena, path, data)` read from `tree`, a whole parse of `data` that the caller
/// made with `language`, so the file is not parsed a second time. A finder that is not the
/// syntax finder, or a grammar of another language (a user grammar for the extension), takes
/// the normal `defs` path. The caller keeps and deletes `tree`.
pub fn defs_from_tree(
    source: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    tree: *ts.Tree,
    language: *const ts.Language,
) Allocator.Error!?[]const Def {
    return defs_from_tree_impl(source, arena, path, data, tree, language, false);
}

pub fn defs_from_tree_with_metadata(
    source: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    tree: *ts.Tree,
    language: *const ts.Language,
) Allocator.Error!?[]const Def {
    return defs_from_tree_impl(source, arena, path, data, tree, language, true);
}

fn defs_from_tree_impl(
    source: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    tree: *ts.Tree,
    language: *const ts.Language,
    with_metadata: bool,
) Allocator.Error!?[]const Def {
    if (source.vtable != &VTABLE) {
        return if (with_metadata)
            source.defs_with_metadata(arena, path, data)
        else
            source.defs(arena, path, data);
    }
    const owner: *TreeFinder = @ptrCast(@alignCast(source.context));
    const grammar = owner.grammar_of(path) orelse
        return owner.line.finder().defs(arena, path, data);
    if (grammar.language != language or data.len > SOURCE_BYTES_MAX) {
        return if (with_metadata)
            source.defs_with_metadata(arena, path, data)
        else
            defs_entry(owner, arena, path, data);
    }
    const compiled = owner.outline_query(grammar) orelse
        return owner.line.finder().defs(arena, path, data);
    // The slot lends its query cursor; its parser stays idle.
    const slot = owner.take(grammar.language) orelse {
        return if (with_metadata)
            source.defs_with_metadata(arena, path, data)
        else
            defs_entry(owner, arena, path, data);
    };
    defer owner.give(slot);
    const parsed: Parsed = .{
        .slot = slot,
        .tree = tree,
        .query = compiled.query.?,
        .roles = compiled.roles[0..compiled.role_count],
        .item_kinds = compiled.item_kinds[0..compiled.role_count],
        .values = value_kinds(owner.import_config, grammar.name),
        .type_values = type_value_nodes(owner.import_config, grammar.name),
    };
    const items = try outline(arena, parsed, data, null, with_metadata) orelse
        return owner.line.finder().defs(arena, path, data);
    return try nest(arena, items, data);
}

test "syntax finder: a declaration has the kind of the type or function that it holds" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const source_finder = finder_state.finder();
    const Want = struct { []const u8, DefKind };
    const cases = [_]struct { path: []const u8, data: []const u8, want: []const Want }{
        .{
            .path = "a.js",
            .data = "const f = () => 1;\nconst g = function () {};\nconst C = class {};\n" ++
                "const o = { a: 1 };\nconst n = f(2);\nfunction h() {}\n",
            .want = &.{
                .{ "f", .function }, .{ "g", .function }, .{ "C", .class },
                .{ "o", .variable }, .{ "n", .variable }, .{ "h", .function },
            },
        },
        .{
            .path = "a.ts",
            .data = "const f: () => number = () => 1;\nconst n: number = 2;\nenum E { A }\n",
            .want = &.{ .{ "f", .function }, .{ "n", .variable }, .{ "E", .@"enum" } },
        },
        .{
            .path = "a.rs",
            .data = "struct P { x: i32 }\nconst Q: P = P { x: 1 };\nconst N: i32 = 3;\n",
            .want = &.{ .{ "P", .@"struct" }, .{ "Q", .constant }, .{ "N", .constant } },
        },
        .{
            .path = "a.zig",
            .data = "const S = struct {};\nconst E = enum { a };\nconst U = union { a: u8 };\n" ++
                "const s = S{};\nconst n = 1;\nconst i = @import(\"x\");\n",
            .want = &.{
                .{ "S", .@"struct" }, .{ "E", .@"enum" },  .{ "U", .@"union" },
                .{ "s", .variable },  .{ "n", .variable }, .{ "i", .variable },
            },
        },
        .{
            .path = "b.zig",
            .data = "const Err = // note\n error{Bad};\nconst Bus = opaque {};\n" ++
                "const Count = u32;\nconst Name = []const u8;\nconst k: u32 = 4;\n",
            .want = &.{
                .{ "Err", .type },  .{ "Bus", .type },   .{ "Count", .type },
                .{ "Name", .type }, .{ "k", .variable },
            },
        },
        .{
            .path = "a.go",
            .data = "package a\ntype S struct{ x int }\ntype I interface{ Run() }\ntype N int\n",
            .want = &.{ .{ "S", .@"struct" }, .{ "I", .interface }, .{ "N", .type } },
        },
        .{
            .path = "a.c",
            .data = "struct b { int n; char *p; int d[4]; };\nenum e { ONE };\n" ++
                "int f(struct u *x) { return 0; }\n",
            .want = &.{
                .{ "b", .@"struct" }, .{ "n", .variable }, .{ "p", .variable },
                .{ "d", .variable },  .{ "e", .@"enum" },  .{ "ONE", .constant },
                .{ "f", .function },
            },
        },
        .{
            .path = "a.cs",
            .data = "namespace App;\nstruct P { public int X; }\nrecord R(int A);\n" ++
                "enum E { One }\nclass C { const int Max = 3; }\n",
            .want = &.{
                .{ "App", .module },   .{ "P", .@"struct" }, .{ "X", .variable },
                .{ "R", .@"struct" },  .{ "E", .@"enum" },   .{ "One", .constant },
                .{ "Max", .constant },
            },
        },
        .{
            .path = "a.php",
            .data = "<?php\nnamespace App;\nconst MAX = 3;\nenum E { case One; }\n",
            .want = &.{
                .{ "App", .module },
                .{ "MAX", .constant },
                .{ "E", .@"enum" },
                .{ "One", .constant },
            },
        },
        .{
            .path = "a.lua",
            .data = "local M = {}\nM.run = function() end\nlocal go = function() end\n",
            .want = &.{ .{ "M.run", .function }, .{ "go", .function } },
        },
        .{
            .path = "a.odin",
            .data = "package a\nE :: enum { One }\nS :: struct { x: int }\n",
            .want = &.{ .{ "E", .@"enum" }, .{ "One", .constant }, .{ "S", .@"struct" } },
        },
        .{
            .path = "a.tsx",
            .data = "interface I { a: number }\nenum E { One }\nclass C { run() {} }\n" ++
                "const App = () => <div>{1}</div>;\n",
            .want = &.{
                .{ "I", .interface },  .{ "E", .@"enum" }, .{ "C", .class }, .{ "run", .method },
                .{ "App", .function },
            },
        },
    };
    for (cases) |case| {
        const defs = (try source_finder.defs(arena, case.path, case.data)) orelse
            return error.NoDefs;
        for (case.want) |want| {
            const got = for (defs) |def| {
                if (std.mem.eql(u8, def.name, want[0])) break def;
            } else {
                std.debug.print("{s}: no definition {s}\n", .{ case.path, want[0] });
                return error.NoDefinition;
            };
            errdefer std.debug.print("{s}: {s} is {t}\n", .{ case.path, got.name, got.kind });
            try testing.expectEqual(want[1], got.kind);
        }
    }
}
test "syntax finder: definitions from a given tree match a fresh parse" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const source_finder = finder_state.finder();
    const Case = struct { path: []const u8, data: []const u8, builtin: grammars.Builtin };
    const cases = [_]Case{
        .{
            .path = "a.zig",
            .data = "const S = struct {\n    fn inner() void {}\n};\n" ++
                "pub fn outer(x: u32) u32 {\n    return x;\n}\ntest \"t\" {}\n",
            .builtin = .zig,
        },
        .{
            .path = "a.py",
            .data = "class A:\n    def m(self):\n        return 1\n\ndef f():\n    pass\n",
            .builtin = .python,
        },
        .{
            .path = "a.ts",
            .data = "export class C {\n  run(): void {}\n}\nfunction g() { return 2; }\n",
            .builtin = .typescript,
        },
    };
    for (cases) |case| {
        const language = grammars.builtin_grammar(case.builtin).language;
        const parser = ts.ts_parser_new() orelse return error.NoParser;
        defer ts.ts_parser_delete(parser);
        try testing.expect(ts.ts_parser_set_language(parser, language));
        const tree = ts.ts_parser_parse_string(
            parser,
            null,
            case.data.ptr,
            @intCast(case.data.len),
        ) orelse return error.NoTree;
        defer ts.ts_tree_delete(tree);
        const fresh = (try source_finder.defs(arena, case.path, case.data)) orelse
            return error.NoDefs;
        const reused = (try defs_from_tree(
            source_finder,
            arena,
            case.path,
            case.data,
            tree,
            language,
        )) orelse return error.NoDefs;
        try testing.expect(fresh.len > 0);
        try testing.expectEqual(fresh.len, reused.len);
        for (fresh, reused) |want, got| {
            try testing.expectEqualStrings(want.name, got.name);
            try testing.expectEqualStrings(want.parent, got.parent);
            try testing.expectEqual(want.kind, got.kind);
            try testing.expectEqual(want.first, got.first);
            try testing.expectEqual(want.last, got.last);
            try testing.expectEqual(want.depth, got.depth);
            try testing.expectEqual(want.doc, got.doc);
        }
        // A tree of another language takes the normal path: the same answer.
        const other = grammars.builtin_grammar(.json).language;
        const fallback = (try defs_from_tree(
            source_finder,
            arena,
            case.path,
            case.data,
            tree,
            other,
        )) orelse return error.NoDefs;
        try testing.expectEqual(fresh.len, fallback.len);
    }
}

/// The definitions captured by a grammar, without the line finder's guesses.
pub fn outline_defs(
    source_finder: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const Def {
    if (source_finder.vtable != &VTABLE) return null;
    const owner: *TreeFinder = @ptrCast(@alignCast(source_finder.context));
    const grammar = owner.grammar_of(path) orelse return null;
    return owner.defs_watched(arena, grammar, data, null, true);
}

fn defs_with_metadata_entry(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const Def {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    if (tree_finder.grammar_of(path)) |grammar| {
        if (try tree_finder.defs_watched(arena, grammar, data, null, true)) |found| return found;
    }
    return tree_finder.line.finder().defs(arena, path, data);
}

fn refs_entry(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    name: []const u8,
) Allocator.Error!?[]const Ref {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    if (tree_finder.grammar_of(path)) |grammar| {
        if (try tree_finder.grammar_refs(arena, grammar, data, name)) |found| return found;
    }
    return tree_finder.line.finder().refs(arena, path, data, name);
}

fn refs_many_entry(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    names: []const []const u8,
) Allocator.Error!?[]const []const Ref {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    if (tree_finder.grammar_of(path)) |grammar| {
        if (try tree_finder.grammar_refs_many(arena, grammar, data, names)) |found| return found;
    }
    return tree_finder.line.finder().refs_many(arena, path, data, names);
}

pub const OutlineFallback = enum { guesses, product, internal, product_or_internal };

/// The custom query failed. Report whether the same product query used for definitions compiled.
pub fn invalid_outline_fallback(source: Finder, path: []const u8) ?OutlineFallback {
    if (source.vtable != &VTABLE) return null;
    const owner: *TreeFinder = @ptrCast(@alignCast(source.context));
    const grammar = owner.grammar_of(path) orelse return null;
    if (!grammar.invalid_custom_outline) return null;
    if (owner.outline_query(grammar) == null) return .guesses;
    const known = grammars.known_of_id(grammar.name) orelse return .product;
    return switch (known) {
        .download => .product,
        .builtin => |builtin| switch (builtin) {
            .odin, .c, .python, .javascript, .typescript, .markdown, .json, .bash => {
                return .product_or_internal;
            },
            else => if (grammar.language == grammars.builtin_grammar(builtin).language)
                .internal
            else
                .product,
        },
    };
}

fn language_entry(context: *anyopaque, path: []const u8) ?[]const u8 {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    const grammar = tree_finder.grammar_of(path) orelse return null;
    if (grammar.invalid_custom_outline and tree_finder.outline_query(grammar) == null) return null;
    return grammar.name;
}

/// A grammar is known for the extension (built in, pinned or installed in the store), or the
/// line finder reads the file.
fn knows_entry(context: *anyopaque, path: []const u8) bool {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    if (line_finder.syntax_of(path) != null) return true;
    if (grammars.known_of_path(path) != null) return true;
    const store = tree_finder.store orelse return false;
    return store.has_installed(grammars.extension_of(path));
}

fn parses_entry(context: *anyopaque, path: []const u8, data: []const u8) bool {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    const grammar = tree_finder.grammar_of(path) orelse return false;
    const parsed = tree_finder.open(grammar, data, null) orelse return false;
    tree_finder.close(parsed);
    return true;
}

fn calls_entry(
    context: *anyopaque,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
) Allocator.Error!?[]const finder_module.CallRef {
    const finder_state: *TreeFinder = @ptrCast(@alignCast(context));
    const grammar = finder_state.grammar_of(path) orelse return null;
    return finder_state.grammar_calls(arena, grammar, data);
}

fn grammar_calls(
    finder_state: *TreeFinder,
    arena: Allocator,
    grammar: Grammar,
    data: []const u8,
) Allocator.Error!?[]const finder_module.CallRef {
    const parsed = finder_state.open(grammar, data, null) orelse return null;
    defer finder_state.close(parsed);
    return captured_calls(arena, parsed, data, null);
}

fn captured_calls(
    arena: Allocator,
    parsed: Parsed,
    data: []const u8,
    word: ?[]const u8,
) Allocator.Error!?[]const finder_module.CallRef {
    if (std.mem.findScalar(Role, parsed.roles, .call) == null) return null;
    const cursor = parsed.slot.cursor;
    ts.ts_query_cursor_exec(cursor, parsed.query, ts.ts_tree_root_node(parsed.tree));
    var calls: std.ArrayList(finder_module.CallRef) = .empty;
    var match: ts.QueryMatch = undefined;
    var matches: u32 = 0;
    while (matches < MATCHES_MAX and calls.items.len < REFS_MAX and
        ts.ts_query_cursor_next_match(cursor, &match)) : (matches += 1)
    {
        var name: ?ts.Node = null;
        var call = false;
        for (match.captures[0..@min(match.capture_count, CAPTURES_MAX)]) |capture| {
            switch (parsed.role(capture.index)) {
                .none, .item, .context => {},
                .name => name = capture.node,
                .call => call = true,
            }
        }
        if (!call) continue;
        if (name) |node| {
            const shown = ts.text(node, data);
            if (word) |wanted| {
                if (!std.mem.eql(u8, shown, wanted)) continue;
            }
            if (!predicates_pass(parsed.query, match, data)) continue;
            try calls.append(arena, .{
                .name = shown,
                .line = ts.ts_node_start_point(node).row + 1,
                .byte = ts.ts_node_start_byte(node),
            });
        }
    }
    std.mem.sort(finder_module.CallRef, calls.items, {}, call_before);
    return calls.items;
}

test "read defs: a call query keeps each name in source order" {
    var owner: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer owner.deinit();
    const arena = owner.allocator();
    var finder_state: TreeFinder = .{ .io = std.testing.io };
    defer finder_state.deinit();
    var grammar = grammars.builtin_grammar(.odin);
    grammar.outline = "(call_expression function: (identifier) @name) @reference.call";
    const source = "main :: proc() {\n    first(); second(first());\n}\n";
    const found = (try finder_state.grammar_calls(arena, grammar, source)) orelse
        return error.TestUnexpectedResult;
    try std.testing.expectEqual(3, found.len);
    try std.testing.expectEqualStrings("first", found[0].name);
    try std.testing.expectEqualStrings("second", found[1].name);
    try std.testing.expectEqualStrings("first", found[2].name);
    try std.testing.expectEqual(2, found[0].line);
    try std.testing.expect(found[1].byte < found[2].byte);
}

fn call_before(_: void, first: finder_module.CallRef, second: finder_module.CallRef) bool {
    return first.byte < second.byte;
}

fn note_entry(context: *anyopaque, path: []const u8) ?[]const u8 {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    const store = tree_finder.store orelse return null;
    return store.note_of(grammars.extension_of(path));
}

/// A downloaded grammar with an outline query reads the file, and it is not installed.
fn missing_install_entry(context: *anyopaque, path: []const u8) ?[]const u8 {
    const tree_finder: *TreeFinder = @ptrCast(@alignCast(context));
    const known = grammars.known_of_path(path) orelse return null;
    const download = switch (known) {
        .builtin => return null,
        .download => |download| download,
    };
    if (tree_finder.grammar_of(path) != null) return null;
    return grammars.missing_install_hint(download);
}

/// The stop of a parse and an outline query, read by tree-sitter's progress callbacks; `ended`
/// keeps why the stop ended them.
const Watch = struct {
    stop: Stop,
    ended: ?Stop.Error = null,

    /// True: the work ends now.
    fn over(watch: *Watch) bool {
        watch.stop.check() catch |err| {
            watch.ended = err;
            return true;
        };
        return false;
    }

    fn parse_progress(state: *ts.ParseState) callconv(.c) bool {
        const watch: *Watch = @ptrCast(@alignCast(state.payload.?));
        return watch.over();
    }

    fn query_progress(state: *ts.QueryCursorState) callconv(.c) bool {
        const watch: *Watch = @ptrCast(@alignCast(state.payload.?));
        return watch.over();
    }
};

/// The tree of `data`; with a watch, its progress callback can end the parse (null).
fn parse(parser: *ts.Parser, data: []const u8, watch: ?*Watch) ?*ts.Tree {
    assert(data.len <= SOURCE_BYTES_MAX);
    const held = watch orelse return ts.ts_parser_parse_string(
        parser,
        null,
        data.ptr,
        @intCast(data.len),
    );
    var source = data;
    const input: ts.Input = .{
        .payload = @ptrCast(&source),
        .read = read_input,
        .encoding = .utf8,
        .decode = null,
    };
    return ts.ts_parser_parse_with_options(
        parser,
        null,
        input,
        .{ .payload = held, .progress_callback = Watch.parse_progress },
    );
}

test "syntax finder: a stop ends a slow parse and a slow outline query from inside" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const FUNCTIONS = 5000;
    var source: std.ArrayList(u8) = .empty;
    for (0..FUNCTIONS) |index| try source.print(arena, "fn f{d}() void {{}}\n", .{index});
    var finder_state: TreeFinder = .{ .io = io };
    defer finder_state.deinit();
    const grammar = grammars.builtin_grammar(.zig);
    const passed: Stop = .{
        .io = io,
        .deadline = .fromNow(io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
    };

    // The parse's own callback sees the passed deadline: no tree.
    var parse_watch: Watch = .{ .stop = passed };
    try testing.expectEqual(null, finder_state.open(grammar, source.items, &parse_watch));
    try testing.expectEqual(error.Timeout, parse_watch.ended.?);

    // A whole tree, then the query's callback cuts the outline.
    const parsed = finder_state.open(
        grammar,
        source.items,
        null,
    ) orelse return error.TestUnexpectedResult;
    defer finder_state.close(parsed);
    var query_watch: Watch = .{ .stop = passed };
    const cut = (try outline(
        arena,
        parsed,
        source.items,
        &query_watch,
        false,
    )) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(error.Timeout, query_watch.ended.?);
    const whole = (try outline(
        arena,
        parsed,
        source.items,
        null,
        false,
    )) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(FUNCTIONS, whole.len);
    try testing.expect(cut.len < whole.len);

    var flag: std.atomic.Value(bool) = .init(true);
    try testing.expectError(
        error.Canceled,
        finder_state.grammar_defs_until(arena, grammar, source.items, .{ .io = io, .flag = &flag }),
    );
    const defs = (try finder_state.grammar_defs_until(
        arena,
        grammar,
        source.items,
        .after_ms(io, null, 60_000),
    )) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(FUNCTIONS, defs.len);
}

/// tree-sitter's read of a parse input: the rest of the source from `byte_index`, in one chunk.
fn read_input(
    payload: ?*anyopaque,
    byte_index: u32,
    _: ts.Point,
    bytes_read: *u32,
) callconv(.c) [*]const u8 {
    const source: *const []const u8 = @ptrCast(@alignCast(payload.?));
    const start = @min(byte_index, source.len);
    bytes_read.* = @intCast(source.len - start);
    return source.ptr + start;
}

/// One parse: the slot that made it, its tree and the grammar's shared outline query.
const Parsed = struct {
    slot: ParseSlot,
    tree: *ts.Tree,
    query: *const ts.Query,
    /// The role of each capture id; an id past the end has none.
    roles: []const Role,
    /// Optional explicit DefKind for `@item.<kind>` captures.
    item_kinds: []const ?DefKind = &.{},
    /// A constant or a variable takes the kind of its value (`value_kinds`).
    values: bool = false,
    /// Value nodes that define a type (`type_value_nodes`): a constant that holds one is a type.
    type_values: []const []const u8 = &.{},

    fn role(parsed: Parsed, capture: u32) Role {
        return if (capture < parsed.roles.len) parsed.roles[capture] else .none;
    }
    fn item_kind(parsed: Parsed, capture: u32) ?DefKind {
        return if (capture < parsed.item_kinds.len) parsed.item_kinds[capture] else null;
    }
};

/// What a capture of an outline query is for.
const Role = enum { none, item, name, context, call };

const ROLES = std.StaticStringMap(Role).initComptime(.{
    .{ "item", .item }, .{ "name", .name }, .{ "context", .context }, .{ "reference.call", .call },
});

/// One outline item before nesting: its bytes, its name bytes, its rows (from 0) and its kind.
const Item = struct {
    start: u32,
    end: u32,
    name_start: u32,
    name_end: u32,
    first_row: u32,
    last_row: u32,
    /// The first row of the comments right above the item; `first_row` when none.
    doc_row: u32,
    kind: DefKind,
    /// The kind of the value that a constant or a variable holds; else `kind`. The nesting reads
    /// `kind`, so it does not change which items the outline keeps.
    held: DefKind,
    signature: []const u8 = "",
    label: []const u8 = "",
    /// The type that a method outside its type belongs to (Go).
    receiver: CaptureSpan = .{ .start = 0, .end = 0 },

    fn before(_: void, a: Item, b: Item) bool {
        if (a.start != b.start) return a.start < b.start;
        if (a.end != b.end) return a.end > b.end;
        return a.name_start < b.name_start;
    }
};

/// The outline items of a parse, sorted, each once; null: no query cursor. With a watch, its
/// progress callback can end the query: the items are then partial and `watch.ended` says why.
fn outline(
    arena: Allocator,
    parsed: Parsed,
    data: []const u8,
    watch: ?*Watch,
    metadata: bool,
) Allocator.Error!?[]const Item {
    const query = parsed.query;
    const cursor = parsed.slot.cursor;
    // The cursor keeps a pointer to the options until the next exec: they live to the end.
    const options: ts.QueryCursorOptions = .{
        .payload = watch,
        .progress_callback = Watch.query_progress,
    };
    if (watch != null) {
        ts.ts_query_cursor_exec_with_options(
            cursor,
            query,
            ts.ts_tree_root_node(parsed.tree),
            &options,
        );
    } else {
        ts.ts_query_cursor_exec(cursor, query, ts.ts_tree_root_node(parsed.tree));
    }

    var items: std.ArrayList(Item) = .empty;
    var kinds: KindMemo = .{};
    var match: ts.QueryMatch = undefined;
    var matches: u32 = 0;
    while (matches < MATCHES_MAX and ts.ts_query_cursor_next_match(
        cursor,
        &match,
    )) : (matches += 1) {
        if (!predicates_pass(query, match, data)) continue;
        const captures = match.captures[0..@min(match.capture_count, CAPTURES_MAX)];
        var item_count: u32 = 0;
        for (captures) |capture| item_count += @intFromBool(parsed.role(capture.index) == .item);
        for (captures, 0..) |capture, at| {
            if (parsed.role(capture.index) != .item) continue;
            if (try item_of(
                arena,
                &kinds,
                captures,
                parsed,
                at,
                item_count,
                if (metadata) data else null,
            )) |item| try items.append(arena, item);
        }
    }
    std.mem.sort(Item, items.items, {}, Item.before);
    // The same item from two patterns (or one pattern twice) is kept once.
    var kept: usize = 0;
    for (items.items, 0..) |item, index| {
        if (index > 0) {
            const last = items.items[kept - 1];
            if (last.start == item.start and last.end == item.end and
                last.name_start == item.name_start) continue;
        }
        items.items[kept] = item;
        kept += 1;
    }
    return items.items[0..kept];
}

/// The item of capture `at` with the names it owns (each name goes to its smallest holding item
/// of the match); null: it owns no name.
fn item_of(
    arena: Allocator,
    kinds: *KindMemo,
    captures: []const ts.QueryCapture,
    parsed: Parsed,
    at: usize,
    item_count: u32,
    source: ?[]const u8,
) Allocator.Error!?Item {
    var name_start: u32 = std.math.maxInt(u32);
    var name_end: u32 = 0;
    var pieces_buffer: [CAPTURES_MAX]CaptureSpan = undefined;
    var pieces: std.ArrayList(CaptureSpan) = .initBuffer(&pieces_buffer);
    for (captures) |name| {
        switch (parsed.role(name.index)) {
            .name => {},
            .context => {
                if (source != null) pieces.appendAssumeCapacity(.of(name.node));
                continue;
            },
            .none, .item, .call => continue,
        }
        const start = ts.ts_node_start_byte(name.node);
        const end = ts.ts_node_end_byte(name.node);
        var owner: ?usize = null;
        var size: u32 = std.math.maxInt(u32);
        for (captures, 0..) |item, index| {
            if (parsed.role(item.index) != .item) continue;
            const item_start = ts.ts_node_start_byte(item.node);
            const item_end = ts.ts_node_end_byte(item.node);
            if (item_start <= start and item_end >= end and item_end - item_start < size) {
                owner = index;
                size = item_end - item_start;
            }
        }
        const owned = if (owner) |index| index == at else item_count == 1;
        if (!owned) continue;
        name_start = @min(name_start, start);
        name_end = @max(name_end, end);
        if (source != null) pieces.appendAssumeCapacity(.{ .start = start, .end = end });
    }
    if (name_start == std.math.maxInt(u32)) return null;
    // The item holds its names: a narrow @item (one identifier) climbs to its declaration.
    var node = captures[at].node;
    var climbs: u32 = 0;
    while (climbs < CLIMB_MAX and (ts.ts_node_start_byte(node) > name_start or ts.ts_node_end_byte(
        node,
    ) < name_end)) : (climbs += 1) {
        const parent = ts.ts_node_parent(node);
        if (ts.ts_node_is_null(parent)) break;
        node = parent;
    }
    const own = if (ts.ts_node_named_child_count(node) == 0) declaration_of(node) else node;
    // A typeless `function_definition` inside a `compound_statement` is a block macro
    // invocation (e.g. `for_each(i, xs) { ... }`), never a function or constructor definition.
    if (std.mem.eql(u8, ts.kind(own), "function_definition") and
        ts.ts_node_is_null(ts.ts_node_child_by_field_name(own, "type", 4)))
    {
        const parent = ts.ts_node_parent(own);
        if (!ts.ts_node_is_null(parent) and
            std.mem.eql(u8, ts.kind(parent), "compound_statement"))
        {
            return null;
        }
    }
    const declared = parsed.item_kind(captures[at].index) orelse
        try kind_of(arena, kinds, own, parsed.values);
    // A bare name inside an enumeration is one of its members, not the enumeration.
    const member = declared == .@"enum" and !ts.ts_node_eq(own, node);
    const kind: DefKind = if (member) .constant else declared;
    // Decorators and `export` belong to the item: its range takes them, and so does its
    // signature when no climb gave it another declaration.
    node = wrapper(node);
    const declaration = if (ts.ts_node_eq(own, captures[at].node)) node else own;
    const start_point = ts.ts_node_start_point(node);
    const end_point = ts.ts_node_end_point(node);
    // A node that ends with its line end (a Markdown section) ends on the line before.
    const last_row =
        if (end_point.column == 0 and
        end_point.row > start_point.row) end_point.row - 1 else end_point.row;
    return .{
        .start = ts.ts_node_start_byte(node),
        .end = ts.ts_node_end_byte(node),
        .name_start = name_start,
        .name_end = name_end,
        .first_row = start_point.row,
        .last_row = last_row,
        .doc_row = doc_row(node),
        .kind = kind,
        .held = try held_kind(arena, kinds, own, kind, parsed.type_values),
        .signature = if (source) |data| try item_signature(arena, data, declaration, name_end) else "",
        .receiver = receiver_type(own),
        .label = if (source) |data| try item_label(arena, data, pieces.items) else "",
    };
}

const CaptureSpan = struct {
    start: u32,
    end: u32,

    fn of(node: ts.Node) CaptureSpan {
        return .{ .start = ts.ts_node_start_byte(node), .end = ts.ts_node_end_byte(node) };
    }

    fn before(_: void, left: CaptureSpan, right: CaptureSpan) bool {
        return left.start < right.start;
    }
};

/// Use the query's context and name captures, not text from outside the captured label.
fn item_label(arena: Allocator, data: []const u8, captures: []CaptureSpan) Allocator.Error![]const u8 {
    std.mem.sort(CaptureSpan, captures, {}, CaptureSpan.before);
    var out: MetadataText = .{};
    var end: u32 = 0;
    for (captures) |capture| {
        if (capture.end <= end) continue;
        assert(capture.end <= data.len);
        if (out.length > 0 and capture.start > end and
            std.mem.findScalar(u8, "([{", data[end - 1]) == null and
            std.mem.findScalar(u8, ")]},;", data[capture.start]) == null) out.append(" ");
        out.append(data[@max(end, capture.start)..capture.end]);
        end = capture.end;
        if (out.cut) break;
    }
    return out.finish(arena);
}

/// Text of a declaration before its body, or through the line that contains the name.
fn item_signature(
    arena: Allocator,
    data: []const u8,
    declaration: ts.Node,
    name_end: u32,
) Allocator.Error![]const u8 {
    const span: CaptureSpan = .of(declaration);
    var end = span.end;
    const body_field = "body";
    const body = ts.ts_node_child_by_field_name(declaration, body_field, body_field.len);
    const start = if (!ts.ts_node_is_null(body)) ts.ts_node_start_byte(body) else body_start(declaration, name_end);
    if (start) |offset| {
        if (offset > span.start) end = offset;
    } else if (name_end <= end) {
        if (std.mem.findScalar(u8, data[name_end..end], '\n')) |line_end|
            end = name_end + @as(u32, @intCast(line_end));
    }
    var text = data[span.start..end];
    if (std.mem.eql(u8, ts.kind(declaration), "field")) {
        text = std.mem.trim(u8, text, " \t\r\n");
        if (std.mem.endsWith(u8, text, ",")) text = text[0 .. text.len - 1];
    }
    var out: MetadataText = .{};
    out.append(try export_prefix(arena, data, declaration));
    out.append(text);
    return out.finish(arena);
}

/// `export const ` for a declarator of an exported JS or TS variable: the outline item is the
/// declarator, and its signature must show the export as the one of a function does.
fn export_prefix(
    arena: Allocator,
    data: []const u8,
    declarator: ts.Node,
) Allocator.Error![]const u8 {
    if (!std.mem.eql(u8, ts.kind(declarator), "variable_declarator")) return "";
    const list = ts.ts_node_parent(declarator);
    if (ts.ts_node_is_null(list)) return "";
    const statement = ts.ts_node_parent(list);
    if (ts.ts_node_is_null(statement)) return "";
    if (!std.mem.eql(u8, ts.kind(statement), "export_statement")) return "";
    const keyword: CaptureSpan = .of(ts.ts_node_child(list, 0));
    return arena.print("export {s} ", .{data[keyword.start..keyword.end]});
}

/// Find the first body node after the name when the grammar has no `body` field.
fn body_start(declaration: ts.Node, after: u32) ?u32 {
    const Frame = struct { node: ts.Node, next: u32 = 0 };
    var stack: [4]Frame = undefined;
    stack[0] = .{ .node = declaration };
    var depth: u32 = 1;
    var visited: u32 = 0;
    while (depth > 0 and visited < NODES_MAX) {
        const frame = &stack[depth - 1];
        if (frame.next == ts.ts_node_child_count(frame.node)) {
            depth -= 1;
            continue;
        }
        const child = ts.ts_node_child(frame.node, frame.next);
        frame.next += 1;
        visited += 1;
        if (ts.ts_node_end_byte(child) <= after) continue;
        const kind = ts.kind(child);
        if (std.mem.eql(u8, kind, "{") or std.mem.eql(u8, kind, "block") or
            std.mem.endsWith(u8, kind, "_body")) return ts.ts_node_start_byte(child);
        if (depth < stack.len) {
            stack[depth] = .{ .node = child };
            depth += 1;
        }
    }
    return null;
}

/// Bounded single-line label or signature. The ellipsis never splits a UTF-8 rune.
const MetadataText = struct {
    const BYTES_MAX = 160;
    // A pending space is written before the limit check, including at the limit.
    buffer: [BYTES_MAX + 1 + "…".len]u8 = undefined,
    length: u32 = 0,
    space: bool = false,
    cut: bool = false,

    fn append(out: *MetadataText, text: []const u8) void {
        if (out.cut) return;
        for (text) |byte| {
            if (std.mem.findScalar(u8, " \t\r\n", byte) != null) {
                out.space = out.length > 0;
                continue;
            }
            if (out.space) {
                out.buffer[out.length] = ' ';
                out.length += 1;
                out.space = false;
            }
            if (out.length >= BYTES_MAX) {
                out.cut = true;
                if (byte & 0xc0 == 0x80) {
                    while (out.length > 0) {
                        out.length -= 1;
                        if (out.buffer[out.length] & 0xc0 != 0x80) break;
                    }
                }
                break;
            }
            out.buffer[out.length] = byte;
            out.length += 1;
        }
    }

    fn finish(out: *MetadataText, arena: Allocator) Allocator.Error![]const u8 {
        if (out.cut) {
            @memcpy(out.buffer[out.length..][0.."…".len], "…");
            out.length += "…".len;
        }
        return arena.dupe(u8, out.buffer[0..out.length]);
    }
};

// no reference test: git grep -n -e squash -e SIG_MAX a0301b53d -- 'src/*_test.odin'
// expected from: the reference binary, zig-315c-r2 call 3
test "syntax finder: a signature keeps the space at the byte limit" {
    const gpa = std.testing.allocator;
    const source = "@(private)\npublish_item :: proc(r: ^Runner, type: api.Event_Type, " ++
        "id: string, kind: api.Item_Kind, status: api.Item_Status, data: any, " ++
        "author: Maybe(api.Author) = nil) -> i64 ";
    var metadata: MetadataText = .{};
    metadata.append(source);
    const signature = try metadata.finish(gpa);
    defer gpa.free(signature);
    try std.testing.expectEqualStrings(
        "@(private) publish_item :: proc(r: ^Runner, type: api.Event_Type, id: string, " ++
            "kind: api.Item_Kind, status: api.Item_Status, data: any, " ++
            "author: Maybe(api.Author) …",
        signature,
    );
}

/// The comment nodes above one item that `doc_row` follows at most.
const DOC_COMMENTS_MAX: u32 = 256;

/// The first row of `node` with the comments right above it: a blank line ends them, and a
/// comment that ends a code line is not one of them.
fn doc_row(node: ts.Node) u32 {
    var row = ts.ts_node_start_point(node).row;
    var current = node;
    var steps: u32 = 0;
    while (steps < DOC_COMMENTS_MAX) : (steps += 1) {
        const previous = ts.ts_node_prev_sibling(current);
        if (ts.ts_node_is_null(previous)) break;
        if (std.mem.find(u8, ts.kind(previous), "comment") == null) break;
        if (ts.ts_node_end_point(previous).row + 1 < row) break;
        const before = ts.ts_node_prev_sibling(previous);
        if (!ts.ts_node_is_null(before) and
            ts.ts_node_end_point(before).row == ts.ts_node_start_point(previous).row) break;
        row = ts.ts_node_start_point(previous).row;
        current = previous;
    }
    return row;
}

/// The node, or its parent while the node is the parent's `definition` or `declaration` field
/// (a Python decorated definition, a JavaScript `export`).
fn wrapper(node: ts.Node) ts.Node {
    var current = node;
    var climbs: u32 = 0;
    while (climbs < CLIMB_MAX) : (climbs += 1) {
        const parent = ts.ts_node_parent(current);
        if (ts.ts_node_is_null(parent)) return current;
        const field_owned = for ([_][]const u8{ "definition", "declaration" }) |field| {
            const child = ts.ts_node_child_by_field_name(parent, field.ptr, @intCast(field.len));
            if (!ts.ts_node_is_null(child) and ts.ts_node_eq(child, current)) break true;
        } else false;
        if (!field_owned) return current;
        current = parent;
    }
    return current;
}

/// The nearest declaration above a leaf item (a destructured or grouped name), else the leaf.
fn declaration_of(node: ts.Node) ts.Node {
    var current = node;
    var climbs: u32 = 0;
    while (climbs < CLIMB_MAX) : (climbs += 1) {
        const node_type = ts.kind(current);
        if (std.mem.eql(u8, node_type, "field") or std.mem.find(
            u8,
            node_type,
            "declaration",
        ) != null or
            std.mem.find(u8, node_type, "declarator") != null or std.mem.endsWith(
            u8,
            node_type,
            "_spec",
        )) return current;
        const parent = ts.ts_node_parent(current);
        if (ts.ts_node_is_null(parent)) return node;
        current = parent;
    }
    return node;
}

/// A field with the modifier `const` (C#): the grammar gives it the node of any other field.
fn is_const_field(declaration: ts.Node) bool {
    if (!std.mem.eql(u8, ts.kind(declaration), "field_declaration")) return false;
    for (0..@min(ts.ts_node_named_child_count(declaration), 8)) |index| {
        const child = ts.ts_node_named_child(declaration, @intCast(index));
        if (!std.mem.eql(u8, ts.kind(child), "modifier")) continue;
        if (ts.ts_node_child_count(child) == 0) continue;
        if (std.mem.eql(u8, ts.kind(ts.ts_node_child(child, 0)), "const")) return true;
    }
    return false;
}

/// The type name of a method's receiver (Go: `Box` of `func (b *Box[T]) Size()`); else empty.
fn receiver_type(declaration: ts.Node) CaptureSpan {
    const none: CaptureSpan = .{ .start = 0, .end = 0 };
    if (!std.mem.eql(u8, ts.kind(declaration), "method_declaration")) return none;
    var node = ts.ts_node_child_by_field_name(declaration, "receiver", "receiver".len);
    var steps: u32 = 0;
    while (!ts.ts_node_is_null(node) and steps < 6) : (steps += 1) {
        const kind = ts.kind(node);
        if (std.mem.eql(u8, kind, "type_identifier")) return .of(node);
        // The type is the last child, but the first of `Box[T]`.
        const count = ts.ts_node_named_child_count(node);
        if (count == 0) return none;
        const first = std.mem.eql(u8, kind, "generic_type");
        node = ts.ts_node_named_child(node, if (first) 0 else count - 1);
    }
    return none;
}
/// The kind of a declaration; with `values`, a constant or a variable that holds a type or a
/// function takes the kind of its value (`const Point = struct {...}`, `const f = () => {}`).
fn kind_of(
    arena: Allocator,
    kinds: *KindMemo,
    declaration: ts.Node,
    values: bool,
) Allocator.Error!DefKind {
    const kind = if (is_const_field(declaration)) .constant else try kinds.of(arena, declaration);
    if (!values) return kind;
    if (kind != .constant and kind != .variable) return kind;
    // A field (`struct inner {...} in;`, `x: int`) keeps its own kind: its type is not a value.
    if (std.mem.find(u8, ts.kind(declaration), "field") != null) return kind;
    const count = @min(ts.ts_node_named_child_count(declaration), 8);
    for (0..count) |index| {
        const child = ts.ts_node_named_child(declaration, @intCast(index));
        // A builtin call (`@import("std")`) is a value, not a function definition.
        if (std.mem.startsWith(u8, ts.kind(child), "builtin_")) continue;
        const child_kind = try kinds.of(arena, child);
        switch (child_kind) {
            .@"struct",
            .@"enum",
            .@"union",
            .class,
            .interface,
            .type,
            .function,
            => return child_kind,
            else => {},
        }
    }
    return kind;
}

/// The kind of what a constant or a variable holds, for every grammar: a type or a function
/// that the value node defines (`const Point = struct {...}`, `const f = () => {}`), else `kind`.
/// The value is the field that names it, else the last child. A value that only uses a type (a
/// call, a literal, an initializer) defines nothing; a value node that `type_values` names (an
/// error set, an opaque type, a type alias) after the `=` defines a type.
fn held_kind(
    arena: Allocator,
    kinds: *KindMemo,
    declaration: ts.Node,
    kind: DefKind,
    type_values: []const []const u8,
) Allocator.Error!DefKind {
    if (kind == .type) {
        const child = ts.ts_node_child_by_field_name(declaration, "type", "type".len);
        if (ts.ts_node_is_null(child)) return kind;
        const named = try kinds.of(arena, child);
        return switch (named) {
            .@"struct", .@"enum", .@"union", .interface => named,
            else => kind,
        };
    }
    if (kind != .constant and kind != .variable) return kind;
    if (std.mem.find(u8, ts.kind(declaration), "field") != null) return kind;
    const held = for ([_][]const u8{ "value", "right" }) |field| {
        const child = ts.ts_node_child_by_field_name(declaration, field.ptr, @intCast(field.len));
        if (!ts.ts_node_is_null(child)) break child;
    } else last: {
        const count = ts.ts_node_named_child_count(declaration);
        if (count < 2) return kind;
        break :last ts.ts_node_named_child(declaration, count - 1);
    };
    const node_type = ts.kind(held);
    for (type_values) |name| {
        if (std.mem.eql(u8, node_type, name) and is_assigned(held)) return .type;
    }
    for ([_][]const u8{ "call", "literal", "initializer", "type", "signature", "builtin_" }) |use| {
        if (std.mem.find(u8, node_type, use) != null) return kind;
    }
    const held_is = try kinds.of(arena, held);
    return switch (held_is) {
        .function => held_is,
        .@"struct", .@"enum", .@"union", .class, .interface => if (std.mem.eql(
            u8,
            node_type,
            "object",
        ) or std.mem.find(u8, node_type, "expression") != null) kind else held_is,
        else => kind,
    };
}

/// Whether `value` follows the `=` of its declaration: the type of `x: T` with no value is not.
fn is_assigned(value: ts.Node) bool {
    var before = ts.ts_node_prev_sibling(value);
    var steps: usize = 0;
    while (!ts.ts_node_is_null(before) and steps < 64) : (steps += 1) {
        if (std.mem.eql(u8, ts.kind(before), "=")) return true;
        if (!ts.ts_node_is_extra(before)) return false;
        before = ts.ts_node_prev_sibling(before);
    }
    return false;
}
/// The kind of each node type met in one outline, so a type's name is classified once, not
/// once per item. The key is the address of the type's name: tree-sitter returns the same
/// static string for every node of a type.
const KindMemo = struct {
    map: std.hash_map.Auto(usize, DefKind) = .empty,

    fn of(memo: *KindMemo, arena: Allocator, node: ts.Node) Allocator.Error!DefKind {
        const name = ts.ts_node_type(node);
        const entry = try memo.map.getOrPut(arena, @intFromPtr(name));
        if (!entry.found_existing) entry.value_ptr.* = grammars.kind_of_node_type(
            std.mem.span(name),
        );
        return entry.value_ptr.*;
    }
};

/// One open item while the items nest: `kept` false is a dropped local, and what it holds is
/// dropped too.
const Open = struct { end: u32, start: u32, kept: bool, kind: DefKind, name: []const u8 = "" };

/// The definitions of sorted items. A constant or a variable inside a function body is a local
/// and is left out; a function inside a type is a method.
fn nest(arena: Allocator, items: []const Item, data: []const u8) Allocator.Error![]const Def {
    var out: std.ArrayList(Def) = try .initCapacity(arena, items.len);
    var stack_buffer: [DEPTH_MAX]Open = undefined;
    var stack: std.ArrayList(Open) = .initBuffer(&stack_buffer);
    for (items) |item| {
        while (stack.items.len > 0) {
            const top = stack.items[stack.items.len - 1];
            if (top.end > item.start and !(top.start == item.start and top.end == item.end)) break;
            _ = stack.pop();
        }
        var inside_body = false;
        for (stack.items) |entry| {
            inside_body = inside_body or !entry.kept or
                entry.kind == .function or entry.kind == .method;
        }
        const parent: ?Open = if (stack.items.len > 0) stack.items[stack.items.len - 1] else null;
        var kind = item.kind;
        const local = inside_body and (kind == .constant or kind == .variable);
        const dropped = if (parent) |p| !p.kept else false;
        if (local or dropped) {
            stack.appendBounded(
                .{ .start = item.start, .end = item.end, .kept = false, .kind = kind },
            ) catch continue;
            continue;
        }
        if (parent) |p| {
            if (kind == .function and p.kind != .function and p.kind != .method and
                p.kind != .module and p.kind != .section) kind = .method;
        }
        const name = try squash(arena, data[item.name_start..item.name_end]);
        const depth: u16 = @intCast(stack.items.len);
        stack.appendBounded(
            .{ .start = item.start, .end = item.end, .kept = true, .kind = kind, .name = name },
        ) catch continue;
        out.appendAssumeCapacity(.{
            .name = name,
            .depth = depth,
            .parent = if (parent) |p| p.name else data[item.receiver.start..item.receiver.end],
            .kind = if (item.held != item.kind) item.held else kind,
            .first = item.first_row + 1,
            .last = item.last_row + 1,
            .doc = item.first_row - @min(item.doc_row, item.first_row),
            .signature = item.signature,
            .label = item.label,
        });
    }
    return out.items;
}

/// A name over several lines (a heading, an `impl A for B`) on one line, runs of white space as
/// one space.
fn squash(arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findAny(u8, name, "\r\n\t") == null) return name;
    var out: std.ArrayList(u8) = try .initCapacity(arena, name.len);
    var space = false;
    for (name) |byte| {
        if (std.ascii.isWhitespace(byte)) {
            space = out.items.len > 0;
            continue;
        }
        if (space) out.appendAssumeCapacity(' ');
        space = false;
        out.appendAssumeCapacity(byte);
    }
    return out.items;
}

const Predicate = enum { @"eq?", @"not-eq?", @"any-of?", @"not-any-of?" };

/// Whether a match passes the text predicates of its pattern (eq?, any-of? and their not-
/// forms). Another predicate fails the match: a DSL pattern (Ruby's `describe`) must not take
/// every call. Directives (`#set!`) are skipped.
fn predicates_pass(query: *const ts.Query, match: ts.QueryMatch, data: []const u8) bool {
    var step_count: u32 = 0;
    const steps = ts.ts_query_predicates_for_pattern(query, match.pattern_index, &step_count);
    var at: u32 = 0;
    while (at < step_count) {
        var end = at;
        while (end < step_count and steps[end].type != .done) end += 1;
        const predicate = steps[at..end];
        at = end + 1;
        if (predicate.len == 0 or predicate[0].type != .string) continue;
        const operator = string_value(query, predicate[0].value_id);
        if (std.mem.endsWith(u8, operator, "!")) continue;
        const known = std.meta.stringToEnum(Predicate, operator) orelse return false;
        const args = predicate[1..];
        if (args.len < 2 or args[0].type != .capture) return false;
        const subject = capture_text(match, args[0].value_id, data) orelse continue;
        var any = false;
        for (args[1..]) |arg| {
            const value = switch (arg.type) {
                .string => string_value(query, arg.value_id),
                .capture => capture_text(match, arg.value_id, data) orelse "",
                .done => "",
            };
            any = any or std.mem.eql(u8, subject, value);
        }
        const pass = switch (known) {
            .@"eq?", .@"any-of?" => any,
            .@"not-eq?", .@"not-any-of?" => !any,
        };
        if (!pass) return false;
    }
    return true;
}

fn string_value(query: *const ts.Query, id: u32) []const u8 {
    var length: u32 = 0;
    const value = ts.ts_query_string_value_for_id(query, id, &length);
    return value[0..length];
}

fn capture_text(match: ts.QueryMatch, id: u32, data: []const u8) ?[]const u8 {
    for (match.captures[0..match.capture_count]) |capture| {
        if (capture.index == id) return ts.text(capture.node, data);
    }
    return null;
}

/// One walk of the tree for at most `NAMES_MAX` names: `out[k]` gets the uses of `names[k]`.
fn walk_refs(
    arena: Allocator,
    parsed: Parsed,
    items: []const Item,
    data: []const u8,
    names: []const []const u8,
    out: [][]const Ref,
) Allocator.Error!void {
    assert(names.len == out.len and names.len <= NAMES_MAX);
    var words_buffer: [NAMES_MAX][]const u8 = undefined;
    var lists_buffer: [NAMES_MAX]std.ArrayList(Ref) = undefined;
    const words = words_buffer[0..names.len];
    const lists = lists_buffer[0..names.len];
    for (names, words, lists) |name, *word, *list| {
        word.* = name;
        if (std.mem.findLastAny(u8, name, ".:")) |cut| word.* = name[cut + 1 ..];
        list.* = .empty;
    }
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(parsed.tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var visited: u32 = 0;
    walk: while (visited < NODES_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const node_type = ts.kind(node);
        var descend = true;
        if (std.mem.find(u8, node_type, "comment") != null) {
            descend = false;
            for (words, lists) |word, *list| {
                if (word.len > 0) try comment_refs(arena, list, node, data, word);
            }
        } else if (std.mem.find(u8, node_type, "string") != null or std.mem.eql(
            u8,
            node_type,
            "heredoc_body",
        )) {
            descend = false;
        } else if (ts.ts_node_child_count(node) == 0) {
            descend = false;
            if (ts.ts_node_is_named(node)) {
                const leaf = ts.text(node, data);
                for (words, lists) |word, *list| {
                    if (word.len == 0 or !std.mem.eql(u8, leaf, word)) continue;
                    if (is_definition_name(items, ts.ts_node_start_byte(node))) break;
                    const kind: RefKind = if (is_callee(node, data)) .call else .ref;
                    try add_ref(arena, list, ts.ts_node_start_point(node).row + 1, kind);
                }
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    for (out, lists) |*found, list| found.* = list.items;
}

pub const NamedRef = struct {
    line: u32,
    col: u32,
    byte: u32,
    kind: Kind,

    pub const Kind = enum { definition, call, use };
};

pub const NamedRefs = struct { rows: []const NamedRef, partial: bool };

/// Identifier leaves in source order. Only explicit call captures are calls here.
pub fn named_refs(
    source: Finder,
    arena: Allocator,
    path: []const u8,
    data: []const u8,
    name: []const u8,
) Allocator.Error!?NamedRefs {
    if (source.vtable != &VTABLE) return null;
    const owner: *TreeFinder = @ptrCast(@alignCast(source.context));
    const grammar = owner.grammar_of(path) orelse return null;
    const parsed = owner.open(grammar, data, null) orelse return null;
    defer owner.close(parsed);
    const defs = try outline(arena, parsed, data, null, false) orelse return null;
    const calls = (try captured_calls(arena, parsed, data, name)) orelse &.{};
    return try walk_named_refs(arena, parsed, data, name, defs, calls);
}

fn walk_named_refs(
    arena: Allocator,
    parsed: Parsed,
    data: []const u8,
    name: []const u8,
    defs: []const Item,
    calls: []const finder_module.CallRef,
) Allocator.Error!NamedRefs {
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(parsed.tree));
    defer ts.ts_tree_cursor_delete(&cursor);
    var definition_rows: std.hash_map.Auto(u32, void) = .empty;
    for (defs) |item| {
        const spelling = data[item.name_start..item.name_end];
        if (std.mem.eql(u8, spelling, name)) try definition_rows.put(arena, item.first_row, {});
    }
    var rows: std.ArrayList(NamedRef) = .empty;
    var call_index: usize = 0;
    for (0..NODES_MAX) |_| {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const kind = ts.kind(node);
        const opaque_node = std.mem.find(u8, kind, "comment") != null or
            std.mem.find(u8, kind, "string") != null or std.mem.eql(u8, kind, "heredoc_body");
        if (!opaque_node) {
            if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
            if (ts.ts_node_is_named(node) and std.mem.eql(u8, ts.text(node, data), name)) {
                const byte = ts.ts_node_start_byte(node);
                const point = ts.ts_node_start_point(node);
                while (call_index < calls.len and calls[call_index].byte < byte) call_index += 1;
                const called = call_index < calls.len and calls[call_index].byte == byte;
                try rows.append(arena, .{
                    .line = point.row + 1,
                    .col = point.column + 1,
                    .byte = byte,
                    .kind = if (called) .call else if (definition_rows.contains(point.row))
                        .definition
                    else
                        .use,
                });
                if (rows.items.len == REFS_MAX) break;
            }
        }
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor))
                return .{ .rows = rows.items, .partial = false };
        }
    }
    return .{ .rows = rows.items, .partial = true };
}

fn is_definition_name(items: []const Item, start: u32) bool {
    for (items) |item| {
        if (item.name_start <= start and start < item.name_end) return true;
    }
    return false;
}

/// A leaf followed by `(` under a call node (at most 3 parents up): the callee of a call.
fn is_callee(node: ts.Node, data: []const u8) bool {
    const after = std.mem.trimStart(u8, data[ts.ts_node_end_byte(node)..], " \t");
    if (after.len == 0 or after[0] != '(') return false;
    var current = node;
    for (0..3) |_| {
        current = ts.ts_node_parent(current);
        if (ts.ts_node_is_null(current)) return false;
        const node_type = ts.kind(current);
        if (std.mem.find(u8, node_type, "call") != null or std.mem.find(
            u8,
            node_type,
            "invocation",
        ) != null) return true;
    }
    return false;
}

/// The lines of a comment that hold `word` as a whole word.
fn comment_refs(
    arena: Allocator,
    out: *std.ArrayList(Ref),
    node: ts.Node,
    data: []const u8,
    word: []const u8,
) Allocator.Error!void {
    const comment = ts.text(node, data);
    var row = ts.ts_node_start_point(node).row;
    var from: usize = 0;
    var line_start: usize = 0;
    while (std.mem.findPos(u8, comment, from, word)) |at| {
        from = at + 1;
        const end = at + word.len;
        const before_ok = at == 0 or !is_word_byte(comment[at - 1]);
        const after_ok = end >= comment.len or !is_word_byte(comment[end]);
        if (!before_ok or !after_ok) continue;
        row += @intCast(std.mem.count(u8, comment[line_start..at], "\n"));
        line_start = at;
        try add_ref(arena, out, row + 1, .comment);
    }
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

/// One reference per line: a later use on the same line keeps the strongest kind (a call, then
/// a reference, then a comment).
fn add_ref(
    arena: Allocator,
    out: *std.ArrayList(Ref),
    line: u32,
    kind: RefKind,
) Allocator.Error!void {
    if (out.items.len > 0) {
        const last = &out.items[out.items.len - 1];
        if (last.line == line) {
            if (strength(kind) > strength(last.kind)) last.kind = kind;
            return;
        }
        // Nodes come in source order; a grammar that breaks it loses the out-of-order use.
        if (last.line > line) return;
    }
    if (out.items.len >= REFS_MAX) return;
    try out.append(arena, .{ .line = line, .kind = kind });
}

fn strength(kind: RefKind) u8 {
    return switch (kind) {
        .comment => 0,
        .ref => 1,
        .call => 2,
    };
}

test "syntax finder: D24 cpp pointer declarator name and macro invocation filtering" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const source_finder = finder_state.finder();

    const cpp_src =
        \\struct Node { int v; };
        \\class Widget {
        \\public:
        \\    Widget();
        \\    ~Widget();
        \\};
        \\struct Counter { static int total; };
        \\int Counter::total = 0;
        \\Node *t = nullptr;
        \\MY_MACRO(x);
        \\int run(Node *p) {
        \\    for_each_item(i, p) {
        \\        p->v += i;
        \\    }
        \\    return p->v;
        \\}
        \\
    ;
    const defs = (try source_finder.defs(arena, "a.cpp", cpp_src)) orelse
        return error.TestUnexpectedResult;
    var saw_t = false;
    var saw_run = false;
    var saw_ctor = false;
    var saw_dtor = false;
    var saw_qualified = false;
    for (defs) |d| {
        try testing.expect(!std.mem.startsWith(u8, d.name, "*"));
        try testing.expect(!std.mem.eql(u8, d.name, "MY_MACRO"));
        try testing.expect(!std.mem.eql(u8, d.name, "for_each_item"));
        if (std.mem.eql(u8, d.name, "t")) saw_t = true;
        if (std.mem.eql(u8, d.name, "run")) saw_run = true;
        if (std.mem.eql(u8, d.name, "Widget") and d.first == 4) saw_ctor = true;
        if (std.mem.eql(u8, d.name, "~Widget") and d.first == 5) saw_dtor = true;
        if (std.mem.eql(u8, d.name, "Counter::total") and d.first == 8) saw_qualified = true;
    }
    try testing.expect(saw_t and saw_run and saw_ctor and saw_dtor and saw_qualified);
}

test "syntax finder: D29/D54 rust mod maps to module and macro_rules maps to macro" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var finder_state: TreeFinder = .{ .io = testing.io };
    defer finder_state.deinit();
    const source_finder = finder_state.finder();

    const rs_src =
        \\mod helpers {
        \\    pub fn ping() {}
        \\}
        \\macro_rules! greet {
        \\    () => {};
        \\}
        \\
    ;
    const defs = (try source_finder.defs(arena, "lib.rs", rs_src)) orelse
        return error.TestUnexpectedResult;
    var saw_mod = false;
    var saw_macro = false;
    for (defs) |d| {
        if (std.mem.eql(u8, d.name, "helpers")) {
            try testing.expectEqual(DefKind.module, d.kind);
            saw_mod = true;
        }
        if (std.mem.eql(u8, d.name, "greet")) {
            try testing.expectEqual(DefKind.macro, d.kind);
            saw_macro = true;
        }
    }
    try testing.expect(saw_mod and saw_macro);
}
