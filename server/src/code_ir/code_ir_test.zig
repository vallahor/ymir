//! Tests of the CodeIr buffer: layout, name filter, builder, validator, and the v0 bridge
//! against the legacy extractors on several languages and on this repository's own sources.
const std = @import("std");
const testing = std.testing;
const CodeIr = @import("CodeIr.zig");
const binary_fuse = @import("binary_fuse.zig");
const builder_mod = @import("builder.zig");
const validate = @import("validate.zig");
const materialize = @import("materialize.zig");
const lower_v0 = @import("lower_v0.zig");
const universal = @import("../syntax/universal.zig");
const grammars = @import("../syntax/grammars.zig");
const ts = @import("../syntax/ts.zig");
const TestBlocks = @import("../syntax/test_blocks.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Finder = @import("../scout/finder.zig");
const DiskCache = @import("disk_cache.zig");
const Prewarm = @import("prewarm.zig");
const repo_query = @import("../scout/repo_query.zig");
const Scout = @import("../scout/tool.zig").Scout;
const Store = @import("../scout/store.zig");
const tree_module = @import("../scout/tree.zig");
const GrammarStore = @import("../syntax/installer.zig");
const import_config = @import("../syntax/import_config.zig");

const Builder = builder_mod.Builder;

fn expect_rows_equal(comptime Row: type, want: []const Row, got: []const Row) !void {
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

test "code_ir: header and zone layout sizes" {
    try testing.expectEqual(288, @sizeOf(CodeIr.Header));
    try testing.expectEqual(64, @sizeOf(CodeIr.Zone));
    try testing.expectEqual(200, @offsetOf(CodeIr.Header, "zone"));
    try testing.expectEqual(32, binary_fuse.HEADER_BYTES);
}

test "code_ir: binary fuse filter has no false negative and few false positives" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x5eed_c0de);
    const random = prng.random();
    const count = 100_000;
    const keys = try gpa.alloc(u64, count);
    defer gpa.free(keys);
    for (keys) |*key| key.* = random.int(u64);
    const copy = try gpa.dupe(u64, keys);
    defer gpa.free(copy);
    var filter: std.ArrayList(u8) = .empty;
    defer filter.deinit(gpa);
    try binary_fuse.build(gpa, copy, &filter);
    try binary_fuse.validate(filter.items);
    const header_kind = std.mem.readInt(u32, filter.items[0..4], .little);
    try testing.expectEqual(@backingInt(binary_fuse.Kind.fuse), header_kind);
    for (keys) |key| try testing.expect(binary_fuse.maybe_contains(filter.items, key));
    var false_positives: u32 = 0;
    for (0..count) |_| {
        if (binary_fuse.maybe_contains(filter.items, random.int(u64))) false_positives += 1;
    }
    // 8-bit fingerprints: about 1/256 = 0.39%.
    try testing.expect(false_positives * 1000 < count * 6);
}

test "code_ir: binary fuse filter keeps small sets exact and says no for an empty set" {
    const gpa = testing.allocator;
    var keys = [_]u64{ 7, 3, 3, 11 };
    var filter: std.ArrayList(u8) = .empty;
    defer filter.deinit(gpa);
    try binary_fuse.build(gpa, &keys, &filter);
    try binary_fuse.validate(filter.items);
    try testing.expect(binary_fuse.maybe_contains(filter.items, 3));
    try testing.expect(binary_fuse.maybe_contains(filter.items, 11));
    try testing.expect(!binary_fuse.maybe_contains(filter.items, 4));
    var empty: std.ArrayList(u8) = .empty;
    defer empty.deinit(gpa);
    try binary_fuse.build(gpa, &.{}, &empty);
    try testing.expect(!binary_fuse.maybe_contains(empty.items, 3));
    for (17..300) |size| {
        const many = try gpa.alloc(u64, size);
        defer gpa.free(many);
        for (many, 0..) |*key, i| key.* = std.hash.Wyhash.hash(size, std.mem.asBytes(&i));
        const original = try gpa.dupe(u64, many);
        defer gpa.free(original);
        var fuse: std.ArrayList(u8) = .empty;
        defer fuse.deinit(gpa);
        try binary_fuse.build(gpa, many, &fuse);
        try binary_fuse.validate(fuse.items);
        for (original) |key| try testing.expect(binary_fuse.maybe_contains(fuse.items, key));
    }
}

fn build_sample(gpa: std.mem.Allocator, content: []const u8) ![]align(8) u8 {
    var b: Builder = .empty;
    defer b.deinit(gpa);
    const outer_name = try b.intern(gpa, "outer");
    try testing.expectEqual(outer_name, try b.intern(gpa, "outer"));
    try testing.expectEqual(CodeIr.StringId.empty, try b.intern(gpa, ""));
    // Added out of order; `finish` sorts them.
    _ = try b.leaf(gpa, .{
        .tag = .ref,
        .name = try b.intern(gpa, "x"),
        .start_byte = 12,
        .end_byte = 12,
    });
    const inner_extra = try b.add_extra(gpa, &.{ 10, 5, 4, 0 });
    _ = try b.leaf(gpa, .{
        .tag = .def,
        .name = try b.intern(gpa, "inner"),
        .start_byte = 5,
        .end_byte = 10,
        .data = .{ .a = 2, .b = @backingInt(inner_extra) },
    });
    _ = try b.leaf(gpa, .{
        .tag = .call,
        .name = try b.intern(gpa, "run"),
        .start_byte = 6,
        .end_byte = 6,
        .data = .{ .b = @backingInt(CodeIr.NodeIndex.none) },
    });
    const outer_extra = try b.add_extra(gpa, &.{ 15, 0, 4, 0 });
    _ = try b.leaf(gpa, .{
        .tag = .def,
        .name = outer_name,
        .start_byte = 0,
        .end_byte = 15,
        .data = .{ .a = 3, .b = @backingInt(outer_extra) },
    });
    try b.mark_test_ranges(gpa, &.{.{ 3, 3 }});
    return b.finish(gpa, .{
        .frontend = .lower_v0,
        .flags = .{ .proved = true, .test_known = true },
        .schema_hash = 1,
        .grammar_hash = 2,
        .content = content,
    });
}

test "code_ir: builder sorts nodes into pre-order and derives parents and subtrees" {
    const gpa = testing.allocator;
    const content = "aaaa\nbbbb\ncccc\n";
    const buffer = try build_sample(gpa, content);
    defer gpa.free(buffer);
    try validate.validate(gpa, buffer);
    const view: CodeIr.View = .init(buffer);
    try testing.expectEqual(5, view.node_count());
    const tags = [_]CodeIr.Tag{ .file, .def, .def, .call, .ref };
    try testing.expectEqualSlices(CodeIr.Tag, &tags, view.tags);
    try testing.expectEqualStrings("outer", view.string(view.names[1]));
    try testing.expectEqualStrings("inner", view.string(view.names[2]));
    try testing.expectEqual(CodeIr.NodeIndex.none, view.parents[1]);
    try testing.expectEqual(CodeIr.NodeIndex.of(1), view.parents[2]);
    try testing.expectEqual(CodeIr.NodeIndex.of(2), view.parents[3]);
    try testing.expectEqual(CodeIr.NodeIndex.of(1), view.parents[4]);
    try testing.expectEqualSlices(u32, &.{ 5, 5, 4, 4, 5 }, view.subtree_ends);
    try testing.expect(view.inside(1, 3));
    try testing.expect(!view.inside(2, 4));
    try testing.expectEqual(2, view.line_of(6));
    try testing.expectEqual(1, view.line_of(0));
    try testing.expectEqual(4, view.line_of(15));
    try testing.expectEqualStrings("", view.string(.empty));
    try testing.expect(view.flags[4].in_test);
    try testing.expect(!view.flags[3].in_test);
    try testing.expectEqual(2, view.header.zone.counts[@backingInt(CodeIr.Tag.def)]);
    try testing.expect(binary_fuse.maybe_contains(view.filter, binary_fuse.hash_key("run")));
    try testing.expect(binary_fuse.maybe_contains(view.filter, binary_fuse.hash_key("outer")));
    try testing.expect(!binary_fuse.maybe_contains(view.filter, binary_fuse.hash_key("absent")));
    const source: materialize.SourceView = .{ .path = "a.txt", .content = content };
    const calls = try materialize.calls(gpa, view, source);
    defer gpa.free(calls);
    try testing.expectEqual(1, calls.len);
    try testing.expectEqualStrings("inner", calls[0].enclosing);
    try testing.expectEqualStrings("bbbb", calls[0].text);
    try testing.expectEqual(false, calls[0].test_block);
    const refs = try materialize.refs(gpa, view, source);
    defer gpa.free(refs);
    try testing.expectEqual(true, refs[0].test_block);
    const other: materialize.SourceView = .{ .path = "a", .content = "x" };
    try testing.expectError(error.SourceMismatch, materialize.calls(gpa, view, other));
}

test "code_ir: binary fuse filter finds a key whose mixed hash is 0" {
    const gpa = testing.allocator;
    var keys: [40]u64 = undefined;
    for (&keys, 0..) |*key, i| key.* = std.hash.Wyhash.hash(7, std.mem.asBytes(&i));
    keys[0] = 0;
    var probe: std.ArrayList(u8) = .empty;
    defer probe.deinit(gpa);
    var copy = keys;
    try binary_fuse.build(gpa, &copy, &probe);
    // The seed is in the header; key `0 -% seed` mixes to murmur64(0) == 0, the free mark.
    const seed = std.mem.readInt(u64, probe.items[8..16], .little);
    keys[1] = 0 -% seed;
    copy = keys;
    var filter: std.ArrayList(u8) = .empty;
    defer filter.deinit(gpa);
    try binary_fuse.build(gpa, &copy, &filter);
    try binary_fuse.validate(filter.items);
    for (keys) |key| try testing.expect(binary_fuse.maybe_contains(filter.items, key));
}

fn build_strings(gpa: std.mem.Allocator, content: []const u8) ![]align(8) u8 {
    var b: Builder = .empty;
    defer b.deinit(gpa);
    const a_value = @backingInt(try b.intern(gpa, "a"));
    const b_value = @backingInt(try b.intern(gpa, "b"));
    _ = try b.leaf(gpa, .{ .tag = .string, .start_byte = 4, .end_byte = 4, .data = .{
        .a = a_value,
        .b = 7,
    } });
    _ = try b.leaf(gpa, .{ .tag = .string, .start_byte = 0, .end_byte = 0, .data = .{
        .a = b_value,
        .b = 3,
    } });
    return b.finish(gpa, .{
        .frontend = .lower_v0,
        .schema_hash = 0,
        .grammar_hash = 0,
        .content = content,
    });
}

test "code_ir: rows come back in emission order when it differs from pre-order" {
    const gpa = testing.allocator;
    const content = "\"b\" \"a\"\n";
    var b: Builder = .empty;
    defer b.deinit(gpa);
    const a_value = @backingInt(try b.intern(gpa, "a"));
    const b_value = @backingInt(try b.intern(gpa, "b"));
    _ = try b.leaf(gpa, .{ .tag = .string, .start_byte = 4, .end_byte = 4, .data = .{
        .a = a_value,
        .b = 7,
    } });
    _ = try b.leaf(gpa, .{ .tag = .string, .start_byte = 0, .end_byte = 0, .data = .{
        .a = b_value,
        .b = 3,
    } });
    const buffer = try b.finish(gpa, .{
        .frontend = .lower_v0,
        .schema_hash = 0,
        .grammar_hash = 0,
        .content = content,
    });
    defer gpa.free(buffer);
    try validate.validate(gpa, buffer);
    const view: CodeIr.View = .init(buffer);
    const rows = try materialize.strings(gpa, view, .{ .path = "s", .content = content });
    defer gpa.free(rows);
    try testing.expectEqualStrings("a", rows[0].value);
    try testing.expectEqualStrings("\"a\"", rows[0].text);
    try testing.expectEqualStrings("b", rows[1].value);
    try testing.expectEqual(1, rows[1].line);
}

test "code_ir: validate rejects corrupt buffers" {
    const gpa = testing.allocator;
    const content = "aaaa\nbbbb\ncccc\n";
    const buffer = try build_sample(gpa, content);
    defer gpa.free(buffer);
    const copy = try gpa.alignedAlloc(u8, .@"8", buffer.len);
    defer gpa.free(copy);

    @memcpy(copy, buffer);
    copy[copy.len - 9] ^= 0x40;
    try testing.expectError(error.BadChecksum, validate.validate(gpa, copy));

    @memcpy(copy, buffer);
    copy[0] = 'X';
    try testing.expectError(error.BadMagic, validate.validate(gpa, copy));

    @memcpy(copy, buffer);
    copy[10] = 2;
    try testing.expectError(error.BadEndian, validate.validate(gpa, copy));

    @memcpy(copy, buffer);
    try testing.expectError(error.TooShort, validate.validate(gpa, copy[0..100]));
    try testing.expectError(error.BadLength, validate.validate(gpa, copy[0 .. copy.len - 8]));

    @memcpy(copy, buffer);
    const header: *CodeIr.Header = @ptrCast(copy.ptr);
    header.sections[3].offset += 8;
    try testing.expectError(error.BadSection, validate.validate(gpa, copy));
}

/// A buffer with every `into=` node kind: an import, a binding of it, an alias and a typed name.
fn build_into_sample(gpa: std.mem.Allocator, content: []const u8) ![]align(8) u8 {
    var b: Builder = .empty;
    defer b.deinit(gpa);
    const import_node = try b.leaf(gpa, .{
        .tag = .import,
        .name = try b.intern(gpa, "kit"),
        .start_byte = 0,
        .end_byte = 4,
        .data = .{ .a = @backingInt(try b.intern(gpa, "k")) },
    });
    const original = try b.intern(gpa, "go");
    _ = try b.leaf(gpa, .{
        .tag = .binding,
        .name = try b.intern(gpa, "k"),
        .start_byte = 5,
        .end_byte = 5,
        .data = .{ .a = @backingInt(original), .b = import_node },
    });
    const raw = try b.intern(gpa, "raw");
    const resolved = try b.intern(gpa, "res");
    _ = try b.leaf(gpa, .{
        .tag = .alias,
        .name = try b.intern(gpa, "m"),
        .start_byte = 6,
        .end_byte = 6,
        .data = .{ .a = @backingInt(raw), .b = @backingInt(resolved) },
    });
    const resolved_type = try b.intern(gpa, "T2");
    const resolved_path = try b.intern(gpa, "p.zig");
    const typed_extra = try b.add_extra(gpa, &.{
        @backingInt(resolved_type),
        @backingInt(resolved_path),
        3,
        14,
    });
    const type_name = try b.intern(gpa, "T");
    _ = try b.leaf(gpa, .{
        .tag = .typed,
        .name = try b.intern(gpa, "v"),
        .start_byte = 10,
        .end_byte = 10,
        .data = .{ .a = @backingInt(type_name), .b = @backingInt(typed_extra) },
    });
    return b.finish(gpa, .{
        .frontend = .lower_v0,
        .flags = .{ .proved = true, .test_known = true, .into_known = true },
        .schema_hash = 3,
        .grammar_hash = 4,
        .content = content,
    });
}

fn reseal(bytes: []align(8) u8) void {
    const header: *CodeIr.Header = @ptrCast(bytes.ptr);
    header.body_checksum = std.hash.Wyhash.hash(0, bytes[CodeIr.HEADER_BYTES..]);
}

test "code_ir: validate admits no random corruption that reads out of bounds" {
    const gpa = testing.allocator;
    const content = "aaaa\nbbbb\ncccc\n";
    const buffer = try build_into_sample(gpa, content);
    defer gpa.free(buffer);
    try validate.validate(gpa, buffer);
    {
        // The unmutated sample has `into=` facts, so the fuzz loop reaches their guards.
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const source: materialize.SourceView = .{ .path = "a", .content = content };
        const view: CodeIr.View = .init(buffer);
        const into = (try materialize.into_facts(arena_state.allocator(), view, source)) orelse
            return error.TestExpectedInto;
        try testing.expectEqual(1, into.imports.len);
        try testing.expectEqual(1, into.bindings.len);
        try testing.expectEqual(0, into.bindings[0].import);
        try testing.expectEqual(1, into.aliases.len);
        try testing.expectEqualStrings("res", into.aliases[0].resolved);
        try testing.expectEqual(1, into.typed.len);
        try testing.expectEqualStrings("T2", into.typed[0].resolved_type);
    }
    const copy = try gpa.alignedAlloc(u8, .@"8", buffer.len);
    defer gpa.free(copy);
    var prng: std.Random.DefaultPrng = .init(0xf022);
    const random = prng.random();
    var admitted: u32 = 0;
    var into_found: u32 = 0;
    for (0..3000) |_| {
        @memcpy(copy, buffer);
        const flips = random.intRangeAtMost(u32, 1, 4);
        for (0..flips) |_| {
            const at = random.uintLessThan(usize, copy.len);
            copy[at] = random.int(u8);
        }
        // Reseal most mutations, so the structure checks run past the checksum.
        if (random.uintLessThan(u32, 4) != 0) reseal(copy);
        validate.validate(gpa, copy) catch continue;
        admitted += 1;
        const view: CodeIr.View = .init(copy);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const source: materialize.SourceView = .{ .path = "a", .content = content };
        _ = materialize.symbols(arena, view, source) catch continue;
        _ = try materialize.calls(arena, view, source);
        _ = try materialize.refs(arena, view, source);
        _ = try materialize.strings(arena, view, source);
        _ = try materialize.comments(arena, view, source);
        _ = try materialize.imports(arena, view, source);
        if (try materialize.into_facts(arena, view, source)) |_| into_found += 1;
    }
    try testing.expect(admitted > 0);
    // Some admitted mutations keep the `into=` facts, so the loop reached their guards.
    try testing.expect(into_found > 0);
}

test "code_ir: validate rejects a binding whose import node is not an import" {
    const gpa = testing.allocator;
    var b: Builder = .empty;
    defer b.deinit(gpa);
    const def_extra = try b.add_extra(gpa, &.{ 4, 0, 0, 0 });
    const def_node = try b.leaf(gpa, .{
        .tag = .def,
        .name = try b.intern(gpa, "f"),
        .start_byte = 0,
        .end_byte = 4,
        .data = .{ .a = 3, .b = @backingInt(def_extra) },
    });
    const original = try b.intern(gpa, "y");
    _ = try b.leaf(gpa, .{
        .tag = .binding,
        .name = try b.intern(gpa, "x"),
        .start_byte = 1,
        .end_byte = 1,
        .data = .{ .a = @backingInt(original), .b = def_node },
    });
    const buffer = try b.finish(gpa, .{
        .frontend = .lower_v0,
        .schema_hash = 0,
        .grammar_hash = 0,
        .content = "abcd\n",
    });
    defer gpa.free(buffer);
    try testing.expectError(error.BadNode, validate.validate(gpa, buffer));
}

test "code_ir: validate rejects a node listed twice in an emission order" {
    const gpa = testing.allocator;
    const content = "\"b\" \"a\"\n";
    const buffer = try build_strings(gpa, content);
    defer gpa.free(buffer);
    try validate.validate(gpa, buffer);
    const copy = try gpa.alignedAlloc(u8, .@"8", buffer.len);
    defer gpa.free(copy);
    @memcpy(copy, buffer);
    const order = CodeIr.View.init(copy).order(.string);
    try testing.expectEqual(2, order.len);
    const at = @divExact(@intFromPtr(order.ptr) - @intFromPtr(copy.ptr), @sizeOf(u32));
    const words: [*]u32 = @ptrCast(copy.ptr);
    words[at + 1] = words[at];
    reseal(copy);
    try testing.expectError(error.BadExtra, validate.validate(gpa, copy));
}

const Case = struct {
    builtin: grammars.Builtin,
    path: []const u8,
    source: []const u8,
    /// Set: the file is lowered as this grammar, with no built-in id (a user grammar).
    grammar: ?grammars.Grammar = null,
};

fn check_lowering(case: Case) !void {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = universal.parse_tree(case.builtin, case.source) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    const grammar = case.grammar orelse grammars.builtin_grammar(case.builtin);
    const defs = if (case.grammar) |user_grammar|
        // A user grammar: the defs come from its own outline query.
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
        .import_config = null,
        .grammar_hash = lower_v0.grammar_hash(grammar),
        .schema_hash = lower_v0.schema_hash(grammar, null, .{}),
        .type_nodes = &.{},
    };
    const legacy = try lower_v0.extract_legacy(arena, input);
    const lowered = try lower_v0.lower_rows(gpa, arena, input, legacy);
    const buffer = lowered orelse return error.NotLowered;
    defer gpa.free(buffer);
    try validate.validate(gpa, buffer);
    const view: CodeIr.View = .init(buffer);
    try testing.expectEqual(input.grammar_hash, view.header.grammar_hash);
    try testing.expectEqual(input.schema_hash, view.header.schema_hash);
    const source: materialize.SourceView = .{ .path = case.path, .content = case.source };
    const M = materialize;
    const U = universal;
    try expect_rows_equal(U.SymbolRow, legacy.symbols, try M.symbols(arena, view, source));
    try expect_rows_equal(U.CallRow, legacy.calls, try M.calls(arena, view, source));
    try expect_rows_equal(U.RefRow, legacy.refs, try M.refs(arena, view, source));
    try expect_rows_equal(U.ImportRow, legacy.imports, try M.imports(arena, view, source));
    try expect_rows_equal(U.StringRow, legacy.strings, try M.strings(arena, view, source));
    try expect_rows_equal(U.CommentRow, legacy.comments, try M.comments(arena, view, source));
    // The lowering is deterministic: the same input gives the same bytes.
    const again = (try lower_v0.lower_rows(gpa, arena, input, legacy)) orelse
        return error.NotLowered;
    defer gpa.free(again);
    try testing.expectEqualSlices(u8, buffer, again);
    try testing.expectEqual(legacy.calls_truncated, view.header_flags().calls_truncated);
    if (try materialize.into_facts(arena, view, source)) |into| {
        const want = legacy.into.?;
        try expect_rows_equal(universal.Binding, want.bindings, into.bindings);
        try expect_rows_equal(universal.TypedName, want.typed, into.typed);
        try expect_rows_equal(universal.FileAlias, want.aliases, into.aliases);
        try testing.expectEqual(want.imports.len, into.imports.len);
    }
    if (case.grammar != null) {
        try testing.expectEqual(0, legacy.imports.len);
        try testing.expectEqual(null, legacy.into);
    }
    // Every allocation failure of a small file: no leak, no double free.
    if (case.source.len <= 1024) {
        try testing.checkAllAllocationFailures(gpa, lower_all, .{ input, legacy });
    }
}

fn lower_all(gpa: std.mem.Allocator, input: lower_v0.Input, legacy: lower_v0.Legacy) !void {
    var scratch_state: std.heap.ArenaAllocator = .init(gpa);
    defer scratch_state.deinit();
    const lowered = try lower_v0.lower_rows(gpa, scratch_state.allocator(), input, legacy);
    gpa.free(lowered orelse return error.NotLowered);
}

const USER_SOURCE =
    \\const kit = @import("kit");
    \\fn run() void {
    \\    kit.go("now"); // soon
    \\}
    \\
;

test "code_ir: lower_v0 lowers a user grammar with its own id and outline query" {
    // A grammar that a user installs: an id with no built-in grammar and its own outline.scm.
    var user_grammar = grammars.builtin_grammar(.zig);
    user_grammar.name = "user_lang";
    // Only functions: the built-in outline also gives the `kit` constant.
    user_grammar.outline = "(function_declaration \"fn\" @context name: (_) @name) @item";
    {
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        var tree_finder: TreeFinder = .{ .io = testing.io };
        defer tree_finder.deinit();
        const user_defs = (try tree_finder.grammar_defs(arena, user_grammar, USER_SOURCE)) orelse
            return error.TestExpectedDefs;
        try testing.expectEqual(1, user_defs.len);
        try testing.expectEqualStrings("run", user_defs[0].name);
        const zig_defs = (try tree_finder.grammar_defs(
            arena,
            grammars.builtin_grammar(.zig),
            USER_SOURCE,
        )) orelse return error.TestExpectedDefs;
        try testing.expect(zig_defs.len > user_defs.len);
    }
    try check_lowering(.{
        .builtin = .zig,
        .path = "src/user.zig",
        .source = USER_SOURCE,
        .grammar = user_grammar,
    });
    const zig_grammar = grammars.builtin_grammar(.zig);
    try testing.expect(lower_v0.grammar_hash(user_grammar) != lower_v0.grammar_hash(zig_grammar));
    const user_schema = lower_v0.schema_hash(user_grammar, null, .{});
    try testing.expect(user_schema != lower_v0.schema_hash(zig_grammar, null, .{}));
}

test "code_ir: lower_v0 rows match the legacy extractors across languages" {
    const cases = [_]Case{
        .{ .builtin = .zig, .path = "src/frame.zig", .source =
        \\const std = @import("std");
        \\/// A frame.
        \\const Frame = struct {
        \\    pub fn draw(self: *Frame) void {
        \\        render(self, "text");
        \\        std.debug.print("{d}\n", .{1});
        \\    }
        \\};
        \\pub fn helper() void {
        \\    render(null); // inline note
        \\}
        \\test "frame draws" {
        \\    helper();
        \\}
        \\
        },
        .{ .builtin = .python, .path = "app.py", .source =
        \\import pkg.util as u
        \\from pkg.mod import fn_a as fa
        \\
        \\class Box:
        \\    def size(self):
        \\        # measure
        \\        return u.calc("x")
        \\
        \\def test_box():
        \\    assert Box().size() == fa(1)
        \\
        },
        .{ .builtin = .go, .path = "box.go", .source =
        \\package main
        \\import k "example.com/app/kit"
        \\type Box struct{}
        \\func (b *Box) Size() int {
        \\    return k.Calc("v")
        \\}
        \\
        },
        .{ .builtin = .typescript, .path = "app.ts", .source =
        \\import * as kit from "./kit";
        \\export class Shop {
        \\  run(): void { kit.go("now"); /* later */ }
        \\}
        \\function main() { new Shop().run(); }
        \\
        },
        .{ .builtin = .rust, .path = "src/main.rs", .source =
        \\use crate::kit::pack as p;
        \\struct Board;
        \\impl Board {
        \\    fn play(&self) { p::start("go"); }
        \\}
        \\#[cfg(test)]
        \\mod tests { fn t() { super::Board.play(); } }
        \\
        },
    };
    for (cases) |case| try check_lowering(case);
}

test "code_ir: lower_v0 rows match the legacy extractors on repository sources" {
    const cases = [_]Case{
        .{
            .builtin = .zig,
            .path = "server/src/syntax/universal.zig",
            .source = @embedFile("../syntax/universal.zig"),
        },
        .{
            .builtin = .zig,
            .path = "server/src/code_ir/builder.zig",
            .source = @embedFile("builder.zig"),
        },
        .{
            .builtin = .zig,
            .path = "server/src/code_ir/code_ir_test.zig",
            .source = @embedFile("code_ir_test.zig"),
        },
    };
    for (cases) |case| try check_lowering(case);
}

test "code_ir: grammar and schema hashes follow the grammar, outline and config" {
    const zig_grammar = grammars.builtin_grammar(.zig);
    const python_grammar = grammars.builtin_grammar(.python);
    try testing.expectEqual(lower_v0.grammar_hash(zig_grammar), lower_v0.grammar_hash(zig_grammar));
    try testing.expect(lower_v0.grammar_hash(zig_grammar) != lower_v0.grammar_hash(python_grammar));
    var grammar = zig_grammar;
    grammar.outline = "(a) @x";
    const base = lower_v0.schema_hash(grammar, null, .{});
    try testing.expectEqual(base, lower_v0.schema_hash(grammar, null, .{}));
    try testing.expect(base != lower_v0.schema_hash(grammar, null, .{ .tree_finder = false }));
    var other = grammar;
    other.outline = "(b) @x";
    try testing.expect(base != lower_v0.schema_hash(other, null, .{}));
    other = grammar;
    other.highlights = "(identifier) @type";
    try testing.expect(base != lower_v0.schema_hash(other, null, .{}));
    other = grammar;
    other.name = "python";
    try testing.expect(base != lower_v0.schema_hash(other, null, .{}));
    // A grammar that a user installs has no built-in id: it hashes like any other.
    other.name = "haskell";
    try testing.expect(base != lower_v0.schema_hash(other, null, .{}));
    try testing.expect(lower_v0.grammar_hash(other) != lower_v0.grammar_hash(zig_grammar));
}

const CACHE_DIR = "cache";
const CACHE_PATH = CACHE_DIR ++ "/" ++ DiskCache.FILE_NAME;
const SAMPLE_CONTENTS = [_][]const u8{
    "const alpha = 1; // first sample",
    "const bravo = 2; // second sample",
    "const delta = 3; // third sample",
};

fn sample_key(path_hash: u64) DiskCache.Key {
    return .{ .path_hash = path_hash, .schema_hash = 1, .grammar_hash = 2 };
}

/// Queues one sample per content (path hashes from `path_base`, stamps from 100) and waits.
fn put_samples(cache: *DiskCache, contents: []const []const u8, path_base: u64) !void {
    const gpa = testing.allocator;
    for (contents, 0..) |content, index| {
        const buffer = try build_sample(gpa, content);
        defer gpa.free(buffer);
        const queued = cache.enqueue(.{
            .path_hash = path_base + index,
            .stamp_hash = 100 + index,
            .buffer = buffer,
        });
        try testing.expectEqual(DiskCache.Enqueued.queued, queued);
    }
    cache.flush();
}

fn expect_sample_hit(cache: *DiskCache, path_hash: u64, stamp: u64, content: []const u8) !void {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const want = try build_sample(gpa, content);
    defer gpa.free(want);
    const arena = arena_state.allocator();
    const got = (try cache.get_by_stamp(arena, sample_key(path_hash), stamp)) orelse
        return error.TestExpectedHit;
    try testing.expectEqualSlices(u8, want, got);
}

fn open_test_cache(dir: std.Io.Dir) !*DiskCache {
    return DiskCache.open(testing.allocator, testing.io, dir, CACHE_DIR, .{});
}

test "code_ir: disk cache restart reads every record by stamp and by content" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        try testing.expectEqual(DiskCache.Mode.writer, cache.stats().mode);
        try put_samples(cache, &SAMPLE_CONTENTS, 10);
        try testing.expectEqual(3, cache.stats().written);
    }
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    try testing.expectEqual(3, cache.stats().records);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for (SAMPLE_CONTENTS, 0..) |content, index| {
        try expect_sample_hit(cache, 10 + index, 100 + index, content);
        const want = try build_sample(arena, content);
        const content_hash = DiskCache.content_hash_of(content);
        const by_content = (try cache.get_by_content(
            arena,
            sample_key(10 + index),
            content_hash,
            @intCast(content.len),
        )) orelse return error.TestExpectedHit;
        try testing.expectEqualSlices(u8, want, by_content);
    }
    // A changed stamp misses; the content key still finds the record.
    try testing.expectEqual(null, try cache.get_by_stamp(arena, sample_key(10), 999));
    cache.invalidate_path(11);
    try testing.expectEqual(null, try cache.get_by_stamp(arena, sample_key(11), 101));
    const stats = cache.stats();
    try testing.expectEqual(3, stats.stamp_hits);
    try testing.expectEqual(3, stats.content_hits);
    try testing.expectEqual(2, stats.misses);
    try testing.expectEqual(0, stats.corrupt);
}

test "code_ir: disk cache cuts a torn tail and keeps the good records" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        try put_samples(cache, SAMPLE_CONTENTS[0..2], 1);
    }
    {
        const file = try tmp.dir.openFile(testing.io, CACHE_PATH, .{ .mode = .read_write });
        defer file.close(testing.io);
        const length = try file.length(testing.io);
        // Into the second record: its buffer is longer than this cut plus the padding.
        try file.setLength(testing.io, length - 200);
    }
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        const stats = cache.stats();
        try testing.expect(stats.torn_bytes > 0);
        try testing.expectEqual(1, stats.records);
        try expect_sample_hit(cache, 1, 100, SAMPLE_CONTENTS[0]);
        var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        try testing.expectEqual(null, try cache.get_by_stamp(arena, sample_key(2), 101));
        try put_samples(cache, SAMPLE_CONTENTS[1..2], 2);
    }
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    try testing.expectEqual(0, cache.stats().torn_bytes);
    try testing.expectEqual(2, cache.stats().records);
    try expect_sample_hit(cache, 1, 100, SAMPLE_CONTENTS[0]);
    try expect_sample_hit(cache, 2, 100, SAMPLE_CONTENTS[1]);
}

test "code_ir: disk cache drops a record with a flipped byte and takes it again" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        try put_samples(cache, SAMPLE_CONTENTS[0..2], 1);
    }
    {
        const file = try tmp.dir.openFile(testing.io, CACHE_PATH, .{ .mode = .read_write });
        defer file.close(testing.io);
        // A byte in the body of the first record (the open checks only the last record).
        const offset = DiskCache.SUPERBLOCK_BYTES + DiskCache.RECORD_HEADER_BYTES +
            CodeIr.HEADER_BYTES + 8;
        var byte: [1]u8 = undefined;
        try testing.expectEqual(1, try file.readPositionalAll(testing.io, &byte, offset));
        byte[0] ^= 0xff;
        try file.writePositionalAll(testing.io, &byte, offset);
    }
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqual(null, try cache.get_by_stamp(arena, sample_key(1), 100));
    try testing.expectEqual(1, cache.stats().corrupt);
    try testing.expect(cache.stats().dead_bytes > 0);
    try expect_sample_hit(cache, 2, 101, SAMPLE_CONTENTS[1]);
    // The caller lowers the file again; the new record answers.
    try put_samples(cache, SAMPLE_CONTENTS[0..1], 1);
    try expect_sample_hit(cache, 1, 100, SAMPLE_CONTENTS[0]);
}

test "code_ir: disk cache misses on another schema, grammar or format version" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        try put_samples(cache, SAMPLE_CONTENTS[0..2], 1);
        const other_schema: DiskCache.Key = .{
            .path_hash = 1,
            .schema_hash = 9,
            .grammar_hash = 2,
        };
        try testing.expectEqual(null, try cache.get_by_stamp(arena, other_schema, 100));
        const dead_after_schema = cache.stats().dead_bytes;
        try testing.expect(dead_after_schema > 0);
        const other_grammar: DiskCache.Key = .{
            .path_hash = 2,
            .schema_hash = 1,
            .grammar_hash = 9,
        };
        try testing.expectEqual(null, try cache.get_by_stamp(arena, other_grammar, 101));
        try testing.expect(cache.stats().dead_bytes > dead_after_schema);
        try testing.expectEqual(0, cache.stats().stamp_hits);
        try put_samples(cache, SAMPLE_CONTENTS[2..3], 3);
    }
    {
        const file = try tmp.dir.openFile(testing.io, CACHE_PATH, .{ .mode = .read_write });
        defer file.close(testing.io);
        const version: u16 = DiskCache.FORMAT_VERSION + 1;
        try file.writePositionalAll(testing.io, std.mem.asBytes(&version), 8);
    }
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    const stats = cache.stats();
    try testing.expectEqual(0, stats.records);
    try testing.expect(stats.stale_bytes > 0);
    try testing.expectEqual(0, stats.dead_bytes);
    try testing.expectEqual(DiskCache.SUPERBLOCK_BYTES, stats.file_bytes);
}

test "code_ir: disk cache second opener reads only" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const first = try open_test_cache(tmp.dir);
    defer first.close();
    try put_samples(first, SAMPLE_CONTENTS[0..1], 1);
    const second = try open_test_cache(tmp.dir);
    defer second.close();
    try testing.expectEqual(DiskCache.Mode.writer, first.stats().mode);
    try testing.expectEqual(DiskCache.Mode.read_only, second.stats().mode);
    try expect_sample_hit(second, 1, 100, SAMPLE_CONTENTS[0]);
    const buffer = try build_sample(testing.allocator, SAMPLE_CONTENTS[1]);
    defer testing.allocator.free(buffer);
    const put: DiskCache.Put = .{ .path_hash = 2, .stamp_hash = 101, .buffer = buffer };
    try testing.expectEqual(DiskCache.Enqueued.read_only, second.enqueue(put));
}

test "code_ir: disk cache file holds no absolute path bytes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        try put_samples(cache, &SAMPLE_CONTENTS, 1);
    }
    const bytes = try tmp.dir.readFileAlloc(testing.io, CACHE_PATH, arena, .limited(1 << 24));
    try testing.expect(bytes.len > DiskCache.SUPERBLOCK_BYTES);
    const root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    try testing.expectEqual(null, std.mem.find(u8, bytes, root_path));
    try testing.expectEqual(null, std.mem.find(u8, bytes, "/Users"));
    try testing.expectEqual(null, std.mem.find(u8, bytes, "/home"));
}

test "code_ir: disk cache compaction keeps the live records" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const cache = try open_test_cache(tmp.dir);
        defer cache.close();
        // Three versions of one file: the two old records are dead, more than the live one.
        for (SAMPLE_CONTENTS) |content| try put_samples(cache, &.{content}, 1);
        const stats = cache.stats();
        try testing.expect(stats.compactions >= 1);
        try testing.expectEqual(0, stats.dead_bytes);
        try put_samples(cache, SAMPLE_CONTENTS[0..1], 2);
        try expect_sample_hit(cache, 1, 100, SAMPLE_CONTENTS[2]);
    }
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    const stats = cache.stats();
    try testing.expectEqual(2, stats.records);
    try testing.expectEqual(0, stats.dead_bytes);
    try testing.expectEqual(stats.file_bytes, DiskCache.SUPERBLOCK_BYTES + stats.live_bytes);
    try expect_sample_hit(cache, 1, 100, SAMPLE_CONTENTS[2]);
    try expect_sample_hit(cache, 2, 100, SAMPLE_CONTENTS[0]);
}

/// A warmer that lowers each path to a sample buffer in the disk cache; with `gated`, the first
/// call waits for `gate`.
const SampleWarmer = struct {
    cache: *DiskCache,
    gated: bool = false,
    gate: std.Io.Event = .unset,
    calls: std.atomic.Value(u32) = .init(0),

    const VTABLE: Prewarm.Warmer.VTable = .{ .warm = warm };

    fn warmer(self: *SampleWarmer) Prewarm.Warmer {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn warm(
        context: *anyopaque,
        worker: u32,
        path: []const u8,
        canceled: *const std.atomic.Value(bool),
    ) Prewarm.Outcome {
        const self: *SampleWarmer = @ptrCast(@alignCast(context));
        assert_worker(worker);
        const first = self.calls.fetchAdd(1, .monotonic) == 0;
        if (first and self.gated) self.gate.waitUncancelable(testing.io);
        if (canceled.load(.acquire)) return .skipped;
        const buffer = build_sample(testing.allocator, SAMPLE_CONTENTS[0]) catch return .failed;
        defer testing.allocator.free(buffer);
        const path_hash = std.hash.Wyhash.hash(0, path);
        const put: DiskCache.Put = .{ .path_hash = path_hash, .buffer = buffer };
        return switch (self.cache.enqueue(put)) {
            .queued => .lowered,
            .dropped, .read_only => .failed,
        };
    }
};

test "code_ir: prewarm lowers files in the background and cancels cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    const paths = try arena.alloc([]const u8, 100);
    for (paths, 0..) |*path, index| path.* = try arena.print("src/f{d}.zig", .{index});
    {
        var sample_warmer: SampleWarmer = .{ .cache = cache };
        const warmer = sample_warmer.warmer();
        const prewarm = try Prewarm.start(testing.allocator, warmer, paths[0..20], .{
            .workers = 3,
        });
        prewarm.wait();
        const stats = prewarm.stats();
        prewarm.stop();
        try testing.expectEqual(20, stats.done);
        try testing.expectEqual(20, stats.lowered);
        try testing.expect(!stats.canceled);
        cache.flush();
        try testing.expectEqual(20, cache.stats().records);
    }
    {
        var sample_warmer: SampleWarmer = .{ .cache = cache, .gated = true };
        const prewarm = try Prewarm.start(testing.allocator, sample_warmer.warmer(), paths, .{
            .workers = 1,
        });
        prewarm.cancel();
        sample_warmer.gate.set(testing.io);
        prewarm.wait();
        const stats = prewarm.stats();
        prewarm.stop();
        try testing.expect(stats.canceled);
        try testing.expect(stats.done <= 1);
        try testing.expectEqual(0, stats.lowered);
    }
}

const REPO_MAIN =
    \\pub fn start_server(port: u16) void {
    \\    _ = port;
    \\}
    \\
;
const REPO_KIT =
    \\pub fn kit_helper() u32 {
    \\    return 42;
    \\}
    \\
;

/// One process of the restart test: a new store and scout over the same checkout and cache.
fn repo_cache_round(
    tmp: *std.testing.TmpDir,
    root_path: []const u8,
    mode: Store.CodeIrMode,
    grammar_store: ?*GrammarStore,
) !struct { prewarm: Prewarm.Stats, cache: Store.AstCache.Stats } {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = tmp.dir };
    var tree_finder: TreeFinder = .{ .io = testing.io, .store = grammar_store };
    defer tree_finder.deinit();
    var store = Store.init(gpa, "ci".*);
    defer store.deinit();
    store.root = root_path;
    store.ast_cache.code_ir_mode = mode;
    const cache = try DiskCache.open_checkout(gpa, testing.io, tmp.dir, .{});
    defer cache.close();
    store.disk_cache = cache;
    defer store.disk_cache = null;
    var tree = disk.tree();
    tree.checkout = root_path;
    var scout: Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = tree_finder.finder(),
        .store = &store,
        .session = "sess-ci",
    };
    var warmer = (try repo_query.CodeIrWarmer.init(&scout, arena)) orelse
        return error.TestExpectedWarmer;
    defer warmer.deinit();
    const paths = [_][]const u8{ "src/main.zig", "src/kit.zig", "notes.txt" };
    const prewarm = try Prewarm.start(gpa, warmer.warmer(), &paths, .{});
    prewarm.wait();
    const prewarm_stats = prewarm.stats();
    prewarm.stop();
    const result = try repo_query.run_repo_query(&scout, arena,
        \\{"from":"symbols","where":{"name":"start_server"}}
    , true);
    try testing.expect(!result.failed);
    try testing.expect(std.mem.find(u8, result.details_json, "\"name\":\"start_server\"") != null);
    cache.flush();
    return .{ .prewarm = prewarm_stats, .cache = store.ast_cache.stats(testing.io) };
}

test "code_ir: repo_query CodeIrBackgroundWarm warms a checkout and stops with no leak" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data = REPO_MAIN });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/kit.zig", .data = REPO_KIT });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "plain text\n" });
    const root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena_state.allocator());
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = tmp.dir };
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    var store = Store.init(gpa, "ci".*);
    defer store.deinit();
    store.root = root_path;
    store.ast_cache.code_ir_mode = .on;
    const cache = try DiskCache.open_checkout(gpa, testing.io, tmp.dir, .{});
    defer cache.close();
    store.disk_cache = cache;
    defer store.disk_cache = null;
    var tree = disk.tree();
    tree.checkout = root_path;
    var scout: Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = tree_finder.finder(),
        .store = &store,
        .session = "sess-ci",
    };
    // A stop right after the start cancels the listing or the workers cleanly.
    const quick = (try repo_query.CodeIrBackgroundWarm.start(gpa, &scout)) orelse
        return error.TestExpectedWarm;
    quick.stop();
    const warm = (try repo_query.CodeIrBackgroundWarm.start(gpa, &scout)) orelse
        return error.TestExpectedWarm;
    var polls: u32 = 0;
    while (polls < 1000 and cache.stats().records < 2) : (polls += 1) {
        try testing.io.sleep(.fromMilliseconds(5), .awake);
        cache.flush();
    }
    warm.stop();
    cache.flush();
    try testing.expectEqual(2, cache.stats().records);
}

test "code_ir: repo_query CodeIrBackgroundWarm warms memory with a read-only disk cache" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data = REPO_MAIN });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/kit.zig", .data = REPO_KIT });
    const root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena_state.allocator());
    var disk: tree_module.DiskTree = .{ .io = testing.io, .root = tmp.dir };
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    var store = Store.init(gpa, "ci".*);
    defer store.deinit();
    store.root = root_path;
    store.ast_cache.code_ir_mode = .on;
    // Another process holds the lock: this session opens the cache read-only.
    const writer = try DiskCache.open_checkout(gpa, testing.io, tmp.dir, .{});
    defer writer.close();
    const cache = try DiskCache.open_checkout(gpa, testing.io, tmp.dir, .{});
    defer cache.close();
    try testing.expectEqual(DiskCache.Mode.read_only, cache.stats().mode);
    store.disk_cache = cache;
    defer store.disk_cache = null;
    var tree = disk.tree();
    tree.checkout = root_path;
    var scout: Scout = .{
        .io = testing.io,
        .tree = tree,
        .finder = tree_finder.finder(),
        .store = &store,
        .session = "sess-ci",
    };
    const warm = (try repo_query.CodeIrBackgroundWarm.start(gpa, &scout)) orelse
        return error.TestExpectedWarm;
    var polls: u32 = 0;
    while (polls < 1000 and store.ast_cache.stats(testing.io).code_ir_lowerings < 2) {
        polls += 1;
        try testing.io.sleep(.fromMilliseconds(5), .awake);
    }
    warm.stop();
    try testing.expectEqual(2, store.ast_cache.stats(testing.io).code_ir_lowerings);
    writer.flush();
    try testing.expectEqual(0, writer.stats().records);
    try testing.expectEqual(0, cache.stats().records);
}

test "code_ir: repo_query restart reads CodeIr from the disk cache with no parse" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data = REPO_MAIN });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/kit.zig", .data = REPO_KIT });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "plain text\n" });
    const root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena_state.allocator());

    const cold = try repo_cache_round(&tmp, root_path, .on, null);
    try testing.expectEqual(2, cold.prewarm.lowered);
    try testing.expectEqual(1, cold.prewarm.skipped);
    try testing.expectEqual(2, cold.cache.code_ir_lowerings);
    try testing.expectEqual(0, cold.cache.code_ir_disk_hits);

    const warm = try repo_cache_round(&tmp, root_path, .on, null);
    try testing.expectEqual(0, warm.prewarm.lowered);
    try testing.expectEqual(2, warm.prewarm.cached);
    try testing.expectEqual(0, warm.cache.code_ir_lowerings);
    try testing.expect(warm.cache.code_ir_disk_hits >= 2);

    // `.shadow` compares the CodeIr rows from the disk records with the extractors.
    const shadow = try repo_cache_round(&tmp, root_path, .shadow, null);
    try testing.expectEqual(0, shadow.cache.code_ir_lowerings);
    try testing.expectEqual(0, shadow.cache.shadow_diffs);
}

/// A network and a compiler that refuse: the user grammar below needs neither.
const RefusedTools = struct {
    const COMPILER_VTABLE: GrammarStore.Compiler.VTable = .{ .found = found, .run = run };

    fn fetch(
        context: *anyopaque,
        arena: std.mem.Allocator,
        url: []const u8,
        path: []const u8,
        bytes_max: u32,
        diagnostics: ?*GrammarStore.ToolDiagnostics,
    ) GrammarStore.ToolCallError!void {
        _ = .{ context, arena, url, path, bytes_max, diagnostics };
        return error.Refused;
    }

    fn found(
        context: *anyopaque,
        arena: std.mem.Allocator,
        program: []const u8,
    ) std.mem.Allocator.Error!bool {
        _ = .{ context, arena, program };
        return false;
    }

    fn run(
        context: *anyopaque,
        arena: std.mem.Allocator,
        argv: []const []const u8,
        writable: []const u8,
        diagnostics: ?*GrammarStore.ToolDiagnostics,
    ) GrammarStore.ToolCallError!void {
        _ = .{ context, arena, argv, writable, diagnostics };
        return error.Failed;
    }
};

test "code_ir: repo_query scan with a user grammar reads CodeIr in .on and .shadow" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var grammar_tmp = testing.tmpDir(.{});
    defer grammar_tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try tmp.dir.createDirPath(testing.io, "src");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/main.zig", .data = REPO_MAIN });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "src/kit.zig", .data = REPO_KIT });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "notes.txt", .data = "plain text\n" });
    const root_path = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    // A user grammar `zig`: a local outline over the built-in parser, so the active grammar is
    // not the built-in one (the custom identity path of the plan).
    const builtin_outline = grammars.BUILTINS.get(.zig).outline;
    try grammar_tmp.dir.createDirPath(testing.io, "grammars/zig/local/queries");
    try grammar_tmp.dir.writeFile(testing.io, .{
        .sub_path = "grammars/zig/local/queries/outline.scm",
        .data = builtin_outline,
    });
    const grammar_base = try grammar_tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    var context: u8 = 0;
    var grammar_store: GrammarStore = undefined;
    try grammar_store.init(.{
        .gpa = gpa,
        .io = testing.io,
        .root = try std.fs.path.join(arena, &.{ grammar_base, "grammars" }),
        .network = .{ .context = &context, .fetch = RefusedTools.fetch },
        .compiler = .{ .context = &context, .vtable = &RefusedTools.COMPILER_VTABLE },
    });
    defer grammar_store.deinit();
    {
        var tree_finder: TreeFinder = .{ .io = testing.io, .store = &grammar_store };
        defer tree_finder.deinit();
        const active = tree_finder.grammar_of("src/main.zig") orelse
            return error.TestExpectedUserGrammar;
        try testing.expect(active.outline.ptr != builtin_outline.ptr);
        try testing.expectEqualStrings(builtin_outline, active.outline);
    }

    const cold = try repo_cache_round(&tmp, root_path, .on, &grammar_store);
    try testing.expectEqual(2, cold.prewarm.lowered);
    try testing.expectEqual(2, cold.cache.code_ir_lowerings);

    const warm = try repo_cache_round(&tmp, root_path, .on, &grammar_store);
    try testing.expectEqual(2, warm.prewarm.cached);
    try testing.expectEqual(0, warm.cache.code_ir_lowerings);
    try testing.expect(warm.cache.code_ir_disk_hits >= 2);

    const shadow = try repo_cache_round(&tmp, root_path, .shadow, &grammar_store);
    try testing.expectEqual(0, shadow.cache.code_ir_lowerings);
    try testing.expectEqual(0, shadow.cache.shadow_diffs);

    // The records of the user grammar do not answer for the built-in grammar.
    const builtin_round = try repo_cache_round(&tmp, root_path, .on, null);
    try testing.expectEqual(2, builtin_round.prewarm.lowered);
}

test "code_ir: disk cache invalidation reaches a queued record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    const content = SAMPLE_CONTENTS[0];
    const buffer = try build_sample(arena, content);
    // Earlier records keep the writer busy (a write and a sync per batch), so the record of
    // path 7 is most likely still queued or in flight at the invalidation.
    for (0..64) |index| {
        const filler: DiskCache.Put = .{ .path_hash = 1000 + index, .buffer = buffer };
        try testing.expectEqual(DiskCache.Enqueued.queued, cache.enqueue(filler));
    }
    const put: DiskCache.Put = .{ .path_hash = 7, .stamp_hash = 100, .buffer = buffer };
    try testing.expectEqual(DiskCache.Enqueued.queued, cache.enqueue(put));
    // The file changes before the writer indexes the record.
    cache.invalidate_path(7);
    cache.flush();
    try testing.expectEqual(65, cache.stats().records);
    try testing.expectEqual(null, try cache.get_by_stamp(arena, sample_key(7), 100));
    const content_hash = DiskCache.content_hash_of(content);
    const len: u32 = @intCast(content.len);
    const hit = (try cache.get_by_content(arena, sample_key(7), content_hash, len)) orelse
        return error.TestExpectedHit;
    try testing.expectEqualSlices(u8, buffer, hit);
}
test "code_ir: disk cache waits for room so a bulk enqueue drops no record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    const buffer = try build_sample(arena, SAMPLE_CONTENTS[0]);
    const count = 3 * DiskCache.QUEUE_MAX;
    for (0..count) |index| {
        const put: DiskCache.Put = .{
            .path_hash = 5000 + index,
            .buffer = buffer,
            .mode = .wait_for_room,
        };
        try testing.expectEqual(DiskCache.Enqueued.queued, cache.enqueue(put));
    }
    cache.flush();
    try testing.expectEqual(count, cache.stats().records);
}

test "code_ir: disk cache drop_if_full and a canceled wait never block and count each record" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cache = try open_test_cache(tmp.dir);
    defer cache.close();
    const buffer = try build_sample(arena, SAMPLE_CONTENTS[0]);
    var canceled: std.atomic.Value(bool) = .init(true);
    const count = 3 * DiskCache.QUEUE_MAX;
    var dropped: u32 = 0;
    for (0..2 * count) |index| {
        const put: DiskCache.Put = .{
            .path_hash = 9000 + index,
            .buffer = buffer,
            .mode = if (index < count) .drop_if_full else .wait_for_room,
            .canceled = if (index < count) null else &canceled,
        };
        switch (cache.enqueue(put)) {
            .queued => {},
            .dropped => dropped += 1,
            .read_only => return error.TestUnexpectedReadOnly,
        }
    }
    cache.flush();
    const stats = cache.stats();
    try testing.expectEqual(dropped, stats.dropped);
    try testing.expectEqual(2 * count, stats.records + dropped);
}
test "code_ir: disk cache names lock file after options.name and starts with zero compactions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const cache = try DiskCache.open(testing.allocator, testing.io, tmp.dir, ".", .{
        .name = "alpha.cache",
    });
    defer cache.close();
    try testing.expectEqual(@as(u32, 0), cache.stats().compactions);
    try tmp.dir.access(testing.io, "alpha.cache.lock", .{});
    const wrong = tmp.dir.access(testing.io, ".lockalpha.cache", .{});
    try testing.expectError(error.FileNotFound, wrong);
}

test "code_ir: schema_hash tracks runtime defaults.call_nodes for ruleless languages" {
    const base_cfg: import_config.ImportConfig = .{};
    var over_cfg: import_config.ImportConfig = .{};
    over_cfg.defaults.call_nodes = &.{"custom_call_expression"};
    var grammar = grammars.builtin_grammar(.zig);
    grammar.name = "ruleless_lang";
    const h_base = lower_v0.schema_hash(grammar, &base_cfg, .{});
    const h_over = lower_v0.schema_hash(grammar, &over_cfg, .{});
    try testing.expect(h_base != h_over);
}

const Roaring = @import("roaring.zig");
const RepoIrIndex = @import("repo_index.zig");

test "code_ir: Roaring keeps 4096 ids in an array and 4097 in a bitmap" {
    const gpa = testing.allocator;
    var set: Roaring = .empty;
    defer set.deinit(gpa);
    for (0..Roaring.ARRAY_MAX) |i| _ = try set.add(gpa, @fromBackingInt(@as(u32, @intCast(i))));
    const first: CodeIr.FileId = @fromBackingInt(0);
    try testing.expectEqual(.array, set.container_kind(first).?);
    _ = try set.add(gpa, @fromBackingInt(Roaring.ARRAY_MAX));
    try testing.expectEqual(.bitmap, set.container_kind(first).?);
    _ = try set.remove(gpa, first);
    try testing.expectEqual(.array, set.container_kind(@fromBackingInt(1)).?);
    try testing.expectEqual(Roaring.ARRAY_MAX, set.count());
}

const IndexSample = struct {
    content: []const u8,
    defs: []const []const u8 = &.{},
    calls: []const []const u8 = &.{},
    reexports: []const []const u8 = &.{},
    /// False: the imports of `reexports` are plain imports, not re-exports.
    exported: bool = true,
};

/// One top-level def per name, then the calls and the exported imports, one byte each.
fn build_index_sample(gpa: std.mem.Allocator, sample: IndexSample) ![]align(8) u8 {
    var b: Builder = .empty;
    defer b.deinit(gpa);
    var at: u32 = 0;
    for (sample.defs) |name| {
        const extra = try b.add_extra(gpa, &.{ at + 1, at, 1, 0 });
        _ = try b.leaf(gpa, .{
            .tag = .def,
            .name = try b.intern(gpa, name),
            .start_byte = at,
            .end_byte = at + 1,
            .data = .{ .a = 1, .b = @backingInt(extra) },
        });
        at += 2;
    }
    for (sample.calls) |name| {
        _ = try b.leaf(gpa, .{
            .tag = .call,
            .name = try b.intern(gpa, name),
            .start_byte = at,
            .end_byte = at,
            .data = .{ .b = @backingInt(CodeIr.NodeIndex.none) },
        });
        at += 1;
    }
    for (sample.reexports) |target| {
        _ = try b.leaf(gpa, .{
            .tag = .import,
            .flags = .{ .exported = sample.exported },
            .name = try b.intern(gpa, target),
            .start_byte = at,
            .end_byte = at,
        });
        at += 1;
    }
    assert_fits(at, sample.content);
    return b.finish(gpa, .{
        .frontend = .lower_v0,
        .flags = .{ .proved = true, .test_known = true },
        .schema_hash = 1,
        .grammar_hash = 2,
        .content = sample.content,
    });
}

fn assert_fits(end: u32, content: []const u8) void {
    std.debug.assert(end <= content.len);
}

fn index_sample(
    gpa: std.mem.Allocator,
    index: *RepoIrIndex,
    path: []const u8,
    sample: IndexSample,
) !RepoIrIndex.UpdateOutcome {
    const buffer = try build_index_sample(gpa, sample);
    defer gpa.free(buffer);
    return index.update_file(gpa, path, .init(buffer), .{});
}

fn holds(
    index: *const RepoIrIndex,
    name: []const u8,
    role: RepoIrIndex.Role,
    path: []const u8,
) bool {
    const postings = index.name_postings(name) orelse return false;
    const id = index.file_id(path) orelse return false;
    return postings.get(role).contains(id);
}

test "code_ir: RepoIrIndex updates postings by delta and cuts off on an equal item hash" {
    const gpa = testing.allocator;
    var index: RepoIrIndex = .empty;
    defer index.deinit(gpa);
    const first = try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0123456789abcdef",
        .defs = &.{"foo"},
        .calls = &.{"bar.run"},
    });
    try testing.expectEqual(.added, first);
    try testing.expect(holds(&index, "foo", .defs, "src/a.zig"));
    try testing.expect(holds(&index, "bar.run", .calls, "src/a.zig"));
    try testing.expect(holds(&index, "run", .calls, "src/a.zig"));
    try testing.expect(!holds(&index, "foo", .calls, "src/a.zig"));

    const same = try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0123456789abcdef",
        .defs = &.{"foo"},
        .calls = &.{"bar.run"},
    });
    try testing.expectEqual(.unchanged, same);

    // Same top-level def, other call: only the call postings move.
    const generation = index.generation;
    const cut = try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0123456789abcdeX",
        .defs = &.{"foo"},
        .calls = &.{"baz"},
    });
    try testing.expectEqual(.cut_off, cut);
    try testing.expect(index.generation > generation);
    try testing.expect(holds(&index, "foo", .defs, "src/a.zig"));
    try testing.expect(holds(&index, "baz", .calls, "src/a.zig"));
    try testing.expectEqual(null, index.name_postings("run"));
    try testing.expectEqual(null, index.name_postings("bar.run"));

    const changed = try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0123456789abcdeY",
        .defs = &.{"qux"},
        .calls = &.{"baz"},
    });
    try testing.expectEqual(.changed, changed);
    try testing.expectEqual(null, index.name_postings("foo"));
    try testing.expect(holds(&index, "qux", .defs, "src/a.zig"));

    _ = try index_sample(gpa, &index, "src/b.zig", .{
        .content = "0123456789",
        .calls = &.{"baz"},
    });
    try testing.expectEqual(2, index.name_postings("baz").?.calls.count());
    try testing.expect(try index.remove_file(gpa, "src/a.zig"));
    try testing.expectEqual(null, index.name_postings("qux"));
    try testing.expectEqual(1, index.name_postings("baz").?.calls.count());
    try testing.expect(holds(&index, "baz", .calls, "src/b.zig"));
}

test "code_ir: RepoIrIndex re-export chain keeps a barrel with no needle" {
    const gpa = testing.allocator;
    var index: RepoIrIndex = .empty;
    defer index.deinit(gpa);
    _ = try index_sample(gpa, &index, "lib/a.ts", .{ .content = "0123456789", .defs = &.{"foo"} });
    _ = try index_sample(gpa, &index, "lib/index.ts", .{
        .content = "0123456789",
        .reexports = &.{"./a"},
    });
    _ = try index_sample(gpa, &index, "app/barrel.ts", .{
        .content = "0123456789",
        .reexports = &.{"../lib"},
    });
    _ = try index_sample(gpa, &index, "app/other.ts", .{ .content = "0123", .calls = &.{"foo"} });
    try testing.expectEqual(2, index.reexports.items.len);

    const a = index.file_id("lib/a.ts").?;
    var seeds: Roaring = .empty;
    defer seeds.deinit(gpa);
    _ = try seeds.add(gpa, a);
    var chain: Roaring = .empty;
    defer chain.deinit(gpa);
    const unknown = try index.reexport_chain(gpa, &seeds, &chain);
    try testing.expectEqual(2, unknown.unresolved);
    try testing.expectEqual(1, chain.count());

    const lib_index = index.file_id("lib/index.ts").?;
    const barrel = index.file_id("app/barrel.ts").?;
    try index.put_resolved(gpa, .{
        .dir_id = index.dir_of(lib_index),
        .target_hash = binary_fuse.hash_key("./a"),
    }, .{ .file = a, .status = .file });
    try index.put_resolved(gpa, .{
        .dir_id = index.dir_of(barrel),
        .target_hash = binary_fuse.hash_key("../lib"),
    }, .{ .file = lib_index, .status = .file });
    chain.clear(gpa);
    const result = try index.reexport_chain(gpa, &seeds, &chain);
    try testing.expectEqual(0, result.unresolved);
    try testing.expect(!result.truncated);
    try testing.expectEqual(3, chain.count());
    try testing.expect(chain.contains(lib_index));
    try testing.expect(chain.contains(barrel));
    try testing.expect(!chain.contains(index.file_id("app/other.ts").?));
}

test "code_ir: RepoIrIndex re-export chain stops at the depth limit" {
    const gpa = testing.allocator;
    var index: RepoIrIndex = .empty;
    defer index.deinit(gpa);
    var path_buffer: [32]u8 = undefined;
    var target_buffer: [32]u8 = undefined;
    const links = RepoIrIndex.REEXPORT_DEPTH_MAX + 2;
    _ = try index_sample(gpa, &index, "f0", .{ .content = "0123", .defs = &.{"x"} });
    for (1..links + 1) |i| {
        const path = try std.mem.print(&path_buffer, "f{d}", .{i});
        const target = try std.mem.print(&target_buffer, "f{d}", .{i - 1});
        _ = try index_sample(gpa, &index, path, .{ .content = "0123", .reexports = &.{target} });
    }
    // A new path clears the memo: resolve once every file is indexed.
    for (1..links + 1) |i| {
        const path = try std.mem.print(&path_buffer, "f{d}", .{i});
        const target = try std.mem.print(&target_buffer, "f{d}", .{i - 1});
        const from = index.file_id(path).?;
        try index.put_resolved(gpa, .{
            .dir_id = index.dir_of(from),
            .target_hash = binary_fuse.hash_key(target),
        }, .{ .file = index.file_id(target).?, .status = .file });
    }
    var seeds: Roaring = .empty;
    defer seeds.deinit(gpa);
    _ = try seeds.add(gpa, index.file_id("f0").?);
    var chain: Roaring = .empty;
    defer chain.deinit(gpa);
    const result = try index.reexport_chain(gpa, &seeds, &chain);
    try testing.expect(result.truncated);
    try testing.expectEqual(RepoIrIndex.REEXPORT_DEPTH_MAX, result.rounds);
    try testing.expectEqual(RepoIrIndex.REEXPORT_DEPTH_MAX + 1, chain.count());
}

test "code_ir: RepoIrIndex clears the resolve memo on a manifest change, not a source edit" {
    const gpa = testing.allocator;
    var index: RepoIrIndex = .empty;
    defer index.deinit(gpa);
    _ = try index_sample(gpa, &index, "src/a.zig", .{ .content = "0123", .defs = &.{"x"} });
    _ = try index_sample(gpa, &index, "src/b.zig", .{ .content = "0123", .defs = &.{"y"} });
    const a = index.file_id("src/a.zig").?;
    const b = index.file_id("src/b.zig").?;
    const key: RepoIrIndex.ResolveKey = .{ .dir_id = 0, .target_hash = 7 };
    try index.put_resolved(gpa, key, .{ .file = a, .status = .file });

    try index.invalidate(gpa, "src/b.zig");
    try testing.expect(index.get_resolved(key) != null);
    // The edit may be a delete or a move: a memo that resolves to the file goes.
    try index.invalidate(gpa, "src/a.zig");
    try testing.expectEqual(null, index.get_resolved(key));
    try index.put_resolved(gpa, key, .{ .file = b, .status = .file });
    try testing.expect(index.stale.contains(a));
    try testing.expect(!index.ir_present(a));
    // The stale file keeps its postings until it is indexed again.
    try testing.expect(holds(&index, "x", .defs, "src/a.zig"));
    _ = try index_sample(gpa, &index, "src/a.zig", .{ .content = "0124", .defs = &.{"x"} });
    try testing.expect(!index.stale.contains(a));

    try index.invalidate(gpa, "build.zig");
    try testing.expectEqual(null, index.get_resolved(key));

    try index.put_resolved(gpa, key, .{ .file = a, .status = .file });
    _ = try index_sample(gpa, &index, "src/new.zig", .{ .content = "0123" });
    try testing.expectEqual(null, index.get_resolved(key));
}

test "code_ir: RepoIrIndex takes an exported toggle on an import as an item change" {
    const gpa = testing.allocator;
    var index: RepoIrIndex = .empty;
    defer index.deinit(gpa);
    _ = try index_sample(gpa, &index, "src/b.zig", .{ .content = "0123", .defs = &.{"x"} });
    const exported = try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0123",
        .reexports = &.{"./b"},
    });
    try testing.expectEqual(.added, exported);
    try testing.expectEqual(1, index.reexports.items.len);
    const plain = try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0124",
        .reexports = &.{"./b"},
        .exported = false,
    });
    try testing.expectEqual(.changed, plain);
    try testing.expectEqual(0, index.reexports.items.len);
}

test "code_ir: RepoIrIndex clear empties the tables under a held lock" {
    const gpa = testing.allocator;
    var index: RepoIrIndex = .empty;
    defer index.deinit(gpa);
    _ = try index_sample(gpa, &index, "src/a.zig", .{ .content = "0123", .defs = &.{"x"} });
    try index.put_resolved(gpa, .{ .dir_id = 0, .target_hash = 7 }, .{ .status = .external });
    const generation = index.generation;
    index.rwlock.lockUncancelable(testing.io);
    index.clear(gpa);
    index.rwlock.unlock(testing.io);
    try testing.expect(index.generation > generation);
    try testing.expectEqual(null, index.file_id("src/a.zig"));
    try testing.expectEqual(null, index.name_postings("x"));
    try testing.expectEqual(null, index.get_resolved(.{ .dir_id = 0, .target_hash = 7 }));
    // The cleared index takes files again.
    try testing.expectEqual(.added, try index_sample(gpa, &index, "src/a.zig", .{
        .content = "0123",
        .defs = &.{"x"},
    }));
}
test "code_ir: fill_zone folds patched line and test_block bounds" {
    const gpa = testing.allocator;
    const content = "fn a() void {}\nfn b() void {}\n";
    var b: Builder = .empty;
    defer b.deinit(gpa);
    const def_name = try b.intern(gpa, "a");
    const def_extra = try b.add_extra(
        gpa,
        &.{ 0, CodeIr.SIGNATURE_IN_STRING, 0, @backingInt(def_name) },
    );
    const def_node = try b.leaf(gpa, .{
        .tag = .def,
        .sub = @backingInt(Finder.DefKind.function),
        .name = def_name,
        .start_byte = 0,
        .end_byte = 14,
        .data = .{ .a = 1, .b = @backingInt(def_extra) },
    });
    const patches = [_]builder_mod.Patch{
        .{ .node = def_node, .field = .line, .value = .number, .a = 99 },
        .{ .node = def_node, .field = .test_block, .value = .number, .a = 1 },
    };
    const buf = try b.finish(gpa, .{
        .frontend = .lower_v0,
        .flags = .{ .proved = true, .test_known = true },
        .schema_hash = 1,
        .grammar_hash = 1,
        .content = content,
        .patches = &patches,
    });
    defer gpa.free(buf);
    const view: CodeIr.View = .init(buf);
    try testing.expectEqual(@as(u32, 1), view.header.zone.min_line);
    try testing.expectEqual(@as(u32, 99), view.header.zone.max_line);
    try testing.expect((view.header.zone.zone_flags & 1) != 0);
}

fn assert_worker(worker: u32) void {
    std.debug.assert(worker < Prewarm.WORKERS_MAX);
}

const query_eval = @import("query_eval.zig");

test "code_ir: select_tag_simd equals the scalar scan on seeded tags" {
    var prng: std.Random.DefaultPrng = .init(0x5eed_c0de);
    const random = prng.random();
    const sizes = [_]u32{ 0, 1, 7, 31, 32, 33, 63, 64, 65, 1000 };
    var tags: [1000]CodeIr.Tag = undefined;
    var simd_out: [1000]u32 = undefined;
    var scalar_out: [1000]u32 = undefined;
    for (sizes) |size| {
        for (0..4) |round| {
            for (tags[0..size]) |*tag| {
                // Round 0 is sparse: few nodes have the wanted tag.
                const raw = if (round == 0 and random.boolean())
                    0
                else
                    random.uintLessThan(u8, CodeIr.TAG_COUNT);
                tag.* = @fromBackingInt(raw);
            }
            inline for (comptime std.enums.values(CodeIr.Tag)) |wanted| {
                const simd = materialize.select_tag_simd(tags[0..size], wanted, &simd_out);
                const scalar = materialize.select_tag_scalar(tags[0..size], wanted, &scalar_out);
                try testing.expectEqual(scalar, simd);
                try testing.expectEqualSlices(u32, scalar_out[0..scalar], simd_out[0..simd]);
            }
        }
    }
}

const EVAL_NAMES = [_][]const u8{ "alpha", "beta", "gamma", "delta", "alphabet" };
const EVAL_LINE = "abcdefghi\n";

/// Patches of `build_eval_buffer`: none, or one `.line` on a def, one `.test_block` on a ref
/// and one `.callee` on a call.
const EvalPatches = enum { none, line_test_callee };

/// A buffer with `count` leaves, one per line, whose tags cycle over the six row tags.
fn build_eval_buffer(
    gpa: std.mem.Allocator,
    content: []const u8,
    count: u32,
    patches_kind: EvalPatches,
    test_known: bool,
) ![]align(8) u8 {
    var b: Builder = .empty;
    defer b.deinit(gpa);
    var ids: [EVAL_NAMES.len]CodeIr.StringId = undefined;
    for (EVAL_NAMES, &ids) |name, *id| id.* = try b.intern(gpa, name);
    const patched_callee = try b.intern(gpa, "zeta.alpha");
    var patches: [3]builder_mod.Patch = undefined;
    var patch_count: usize = 0;
    var patched = [_]bool{ false, false, false };
    for (0..count) |index| {
        const i: u32 = @intCast(index);
        const start: u32 = i * @as(u32, EVAL_LINE.len);
        const name = ids[i % ids.len];
        const other: CodeIr.StringId = if (i % 3 == 0) .empty else ids[(i + 1) % ids.len];
        const node: u32 = switch (i % 6) {
            0 => blk: {
                const extra = try b.add_extra(gpa, &.{ start + 9, start, 4, 0 });
                break :blk try b.leaf(gpa, .{
                    .tag = .def,
                    .sub = @intCast((i / 6) % 2),
                    .name = name,
                    .start_byte = start,
                    .end_byte = start + 9,
                    .data = .{ .a = i + 1 + i % 4, .b = @backingInt(extra) },
                });
            },
            1 => try b.leaf(gpa, .{
                .tag = .ref,
                .sub = @intCast((i / 6) % 3),
                .name = name,
                .start_byte = start + 1,
                .end_byte = start + 3,
                .data = .{ .a = @backingInt(other) },
            }),
            2 => try b.leaf(gpa, .{
                .tag = .call,
                .name = name,
                .start_byte = start,
                .end_byte = start + 4,
                .data = .{
                    .a = @backingInt(other),
                    .b = @backingInt(CodeIr.NodeIndex.none),
                },
            }),
            3 => try b.leaf(gpa, .{
                .tag = .import,
                .name = name,
                .start_byte = start,
                .end_byte = start + 5,
                .data = .{ .a = @backingInt(other) },
            }),
            4 => try b.leaf(gpa, .{
                .tag = .string,
                .start_byte = start,
                .end_byte = start + 3,
                .data = .{ .a = @backingInt(name), .b = start + 3 },
            }),
            else => try b.leaf(gpa, .{
                .tag = .comment,
                .sub = @intCast((i / 6) % 3),
                .start_byte = start + 2,
                .end_byte = start + 7,
                .data = .{ .a = start + 7 },
            }),
        };
        if (patches_kind == .none or i < 6) continue;
        const slot: usize = switch (i % 6) {
            0 => 0,
            1 => 1,
            2 => 2,
            else => continue,
        };
        if (patched[slot]) continue;
        patched[slot] = true;
        patches[patch_count] = switch (slot) {
            0 => .{ .node = node, .field = .line, .value = .number, .a = 99 },
            1 => .{ .node = node, .field = .test_block, .value = .number, .a = 1 },
            else => .{
                .node = node,
                .field = .callee,
                .value = .string,
                .a = @backingInt(patched_callee),
            },
        };
        patch_count += 1;
    }
    try b.mark_test_ranges(gpa, &.{.{ 5, 9 }});
    return b.finish(gpa, .{
        .frontend = .lower_v0,
        .flags = .{ .proved = true, .test_known = test_known },
        .schema_hash = 1,
        .grammar_hash = 2,
        .content = content,
        .patches = patches[0..patch_count],
    });
}

fn eval_content(gpa: std.mem.Allocator, count: u32) ![]u8 {
    const content = try gpa.alloc(u8, count * EVAL_LINE.len);
    for (0..count) |index| @memcpy(content[index * EVAL_LINE.len ..][0..EVAL_LINE.len], EVAL_LINE);
    return content;
}

/// The reference check of one predicate on one materialized row.
fn row_passes(comptime Row: type, row: Row, predicate: query_eval.Predicate) bool {
    switch (predicate.column) {
        .name => {
            if (@hasField(Row, "target")) return query_eval.string_passes(predicate, row.target);
            if (@hasField(Row, "name")) return query_eval.string_passes(predicate, row.name);
            unreachable;
        },
        .callee, .resolved_callee => {
            if (!@hasField(Row, "callee")) unreachable;
            if (predicate.column == .resolved_callee and row.resolved_callee.len > 0) {
                return query_eval.string_passes(predicate, row.resolved_callee);
            }
            return query_eval.string_passes(predicate, row.callee);
        },
        .alias => {
            if (!@hasField(Row, "alias")) unreachable;
            return query_eval.string_passes(predicate, row.alias);
        },
        .kind => {
            if (!@hasField(Row, "kind")) unreachable;
            return query_eval.string_passes(predicate, @tagName(row.kind));
        },
        .line, .end_line => {
            const value: i64 = if (predicate.column == .line) row.line else blk: {
                if (!@hasField(Row, "end_line")) unreachable;
                break :blk row.end_line;
            };
            return switch (predicate.op) {
                .eq_int => value == predicate.int,
                .ne_int => value != predicate.int,
                .gt_int => value > predicate.int,
                .lt_int => value < predicate.int,
                .ge_int => value >= predicate.int,
                .le_int => value <= predicate.int,
                else => unreachable,
            };
        },
        .test_block => {
            if (!@hasField(Row, "test_block")) unreachable;
            const value: ?bool = row.test_block;
            return switch (predicate.op) {
                .eq_bool => value != null and value.? == predicate.boolean,
                .ne_bool => value == null or value.? != predicate.boolean,
                .is_null => value == null,
                .not_null => value != null,
                else => unreachable,
            };
        },
    }
}

fn full_rows(
    comptime tag: CodeIr.Tag,
    arena: std.mem.Allocator,
    view: CodeIr.View,
    source: materialize.SourceView,
) ![]materialize.RowOf(tag) {
    return switch (tag) {
        .def => materialize.symbols(arena, view, source),
        .call => materialize.calls(arena, view, source),
        .import => materialize.imports(arena, view, source),
        .ref => materialize.refs(arena, view, source),
        .string => materialize.strings(arena, view, source),
        .comment => materialize.comments(arena, view, source),
        else => unreachable,
    };
}

/// `select` then `rows_at` gives the rows of the full materialization that pass, byte for
/// byte, for each supported predicate set of each row tag.
fn expect_late_parity(
    arena: std.mem.Allocator,
    view: CodeIr.View,
    source: materialize.SourceView,
    sets: []const []const query_eval.Predicate,
) !void {
    inline for (.{ .def, .call, .import, .ref, .string, .comment }) |tag| {
        const Row = materialize.RowOf(tag);
        const all = try full_rows(tag, arena, view, source);
        sets: for (sets) |set| {
            for (set) |predicate| {
                if (!query_eval.supports(tag, predicate)) continue :sets;
            }
            var want: std.ArrayList(Row) = .empty;
            rows: for (all) |row| {
                for (set) |predicate| {
                    if (!row_passes(Row, row, predicate)) continue :rows;
                }
                try want.append(arena, row);
            }
            const nodes = try query_eval.select(arena, view, source, tag, set, null);
            const got = try materialize.rows_at(tag, arena, view, source, nodes);
            try testing.expectEqualDeep(want.items, got);
        }
    }
}

test "code_ir: late materialization equals the filtered full rows" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count: u32 = 120;
    const content = try eval_content(arena, count);
    const source: materialize.SourceView = .{ .path = "eval.zig", .content = content };
    var names: std.hash_map.String(void) = .empty;
    try names.put(arena, "beta", {});
    try names.put(arena, "zeta.alpha", {});
    const P = query_eval.Predicate;
    const sets = [_][]const P{
        &.{},
        &.{.{ .column = .name, .op = .eq_str, .str = "alpha" }},
        &.{.{ .column = .name, .op = .in_str_set, .str_set = &names }},
        &.{.{ .column = .name, .op = .not_in_str_set, .str_set = &names }},
        &.{.{ .column = .name, .op = .prefix, .str = "alpha" }},
        &.{.{ .column = .name, .op = .not_suffix, .str = "ta" }},
        &.{.{ .column = .name, .op = .icontains, .str = "PHA" }},
        &.{.{ .column = .name, .op = .not_contains, .str = "mm" }},
        &.{.{ .column = .kind, .op = .eq_str, .str = "use" }},
        &.{.{ .column = .kind, .op = .ne_str, .str = @tagName(materialize.def_kind(0)) }},
        &.{.{ .column = .line, .op = .gt_int, .int = 40 }},
        &.{.{ .column = .line, .op = .le_int, .int = 7 }},
        &.{.{ .column = .line, .op = .ne_int, .int = 7 }},
        &.{.{ .column = .line, .op = .eq_int, .int = 99 }},
        &.{.{ .column = .line, .op = .ge_int, .int = 1000 }},
        &.{.{ .column = .line, .op = .lt_int, .int = 0 }},
        &.{.{ .column = .end_line, .op = .ge_int, .int = 50 }},
        &.{.{ .column = .test_block, .op = .eq_bool, .boolean = false }},
        &.{.{ .column = .test_block, .op = .ne_bool, .boolean = false }},
        &.{.{ .column = .test_block, .op = .is_null }},
        &.{.{ .column = .callee, .op = .eq_str, .str = "zeta.alpha" }},
        &.{.{ .column = .callee, .op = .eq_str, .str = "alpha" }},
        &.{.{ .column = .resolved_callee, .op = .eq_str, .str = "zeta.alpha" }},
        &.{.{ .column = .resolved_callee, .op = .prefix, .str = "be" }},
        &.{.{ .column = .alias, .op = .is_null }},
        &.{.{ .column = .alias, .op = .eq_str, .str = "gamma" }},
        &.{
            .{ .column = .test_block, .op = .eq_bool, .boolean = false },
            .{ .column = .kind, .op = .eq_str, .str = "use" },
            .{ .column = .name, .op = .in_str_set, .str_set = &names },
        },
        &.{
            .{ .column = .kind, .op = .eq_str, .str = @tagName(materialize.def_kind(0)) },
            .{ .column = .line, .op = .gt_int, .int = 30 },
        },
    };
    for ([_]EvalPatches{ .none, .line_test_callee }) |patches_kind| {
        for ([_]bool{ true, false }) |test_known| {
            const buffer = try build_eval_buffer(gpa, content, count, patches_kind, test_known);
            defer gpa.free(buffer);
            try validate.validate(gpa, buffer);
            const view: CodeIr.View = .init(buffer);
            try testing.expectEqual(patches_kind != .none, query_eval.has_patch(view, .line));
            try testing.expectEqual(patches_kind != .none, query_eval.has_patch(view, .callee));
            try expect_late_parity(arena, view, source, &sets);
        }
    }
    // The patches reached the rows that the parity compared.
    const buffer = try build_eval_buffer(gpa, content, count, .line_test_callee, true);
    defer gpa.free(buffer);
    const view: CodeIr.View = .init(buffer);
    const lines = try query_eval.select(arena, view, source, .def, &.{
        .{ .column = .line, .op = .eq_int, .int = 99 },
    }, null);
    try testing.expectEqual(1, lines.len);
    var stats: query_eval.Stats = .{};
    const callees = try query_eval.select(arena, view, source, .call, &.{
        .{ .column = .callee, .op = .eq_str, .str = "zeta.alpha" },
    }, &stats);
    try testing.expectEqual(1, callees.len);
    try testing.expectEqual(1, stats.patch_evals);
}

test "code_ir: a dictionary predicate runs once per distinct string" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count: u32 = 1200;
    const content = try eval_content(arena, count);
    const source: materialize.SourceView = .{ .path = "eval.zig", .content = content };
    const buffer = try build_eval_buffer(gpa, content, count, .none, true);
    defer gpa.free(buffer);
    const view: CodeIr.View = .init(buffer);
    const strings = query_eval.string_count(view);
    try testing.expect(strings < view.node_count() / 100);
    var stats: query_eval.Stats = .{};
    const nodes = try query_eval.select(arena, view, source, .ref, &.{
        .{ .column = .name, .op = .eq_str, .str = "alpha" },
        .{ .column = .test_block, .op = .eq_bool, .boolean = false },
    }, &stats);
    try testing.expectEqual(strings, stats.dict_evals);
    try testing.expectEqual(0, stats.patch_evals);
    try testing.expect(nodes.len > 0);
    for (nodes) |node| try testing.expectEqualStrings("alpha", view.string(view.names[node]));
}

test "code_ir: fuse_excludes proves an absent def name and keeps a present one" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const content = try eval_content(arena_state.allocator(), 60);
    const buffer = try build_eval_buffer(gpa, content, 60, .none, true);
    defer gpa.free(buffer);
    const view: CodeIr.View = .init(buffer);
    for (EVAL_NAMES) |name| try testing.expect(!query_eval.fuse_excludes(view, &.{name}));
    try testing.expect(!query_eval.fuse_excludes(view, &.{ "nowhere_name", "gamma" }));
    try testing.expect(!query_eval.fuse_excludes(view, &.{""}));
    try testing.expect(!query_eval.fuse_excludes(view, &.{}));
    const absent = [_][]const u8{ "nowhere_name_1", "nowhere_name_2", "nowhere_name_3" };
    var excluded: u32 = 0;
    for (absent) |name| {
        if (query_eval.fuse_excludes(view, &.{name})) excluded += 1;
    }
    // A binary fuse filter has rare false positives: most absent names are excluded.
    try testing.expect(excluded >= 2);
}

test "code_ir: select_filtered applies NameFilter before predicates and tracks pre_count" {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const count: u32 = 120;
    const content = try eval_content(arena, count);
    const source: materialize.SourceView = .{ .path = "eval.zig", .content = content };
    const buffer = try build_eval_buffer(gpa, content, count, .line_test_callee, true);
    defer gpa.free(buffer);
    const view: CodeIr.View = .init(buffer);

    const wanted = [_][]const u8{ "alpha", "gamma" };
    const nf: universal.NameFilter = .{ .names = &wanted };
    const preds = [_]query_eval.Predicate{
        .{ .column = .kind, .op = .eq_str, .str = "use" },
        .{ .column = .test_block, .op = .eq_bool, .boolean = false },
    };
    const sel = try query_eval.select_filtered(arena, view, source, .ref, nf, &preds, null);
    const full = try materialize.refs(arena, view, source);
    var expected_pre: u32 = 0;
    var expected_pass: u32 = 0;
    for (full) |row| {
        if (!nf.matches(row.name)) continue;
        expected_pre += 1;
        if (row.kind == .use and row.test_block == false) expected_pass += 1;
    }
    try testing.expectEqual(expected_pre, sel.pre_count);
    try testing.expectEqual(expected_pass, @as(u32, @intCast(sel.nodes.len)));
    try testing.expect(sel.pre_count > sel.nodes.len);

    // Patched .callee must still match NameFilter on call nodes.
    const patched_wanted = [_][]const u8{"zeta.alpha"};
    const call_nf: universal.NameFilter = .{ .names = &patched_wanted };
    var stats: query_eval.Stats = .{};
    const call_sel = try query_eval.select_filtered(arena, view, source, .call, call_nf, &.{}, &stats);
    try testing.expectEqual(@as(u32, 1), call_sel.pre_count);
    try testing.expectEqual(@as(usize, 1), call_sel.nodes.len);
    try testing.expectEqual(@as(u32, 1), stats.patch_evals);
}
