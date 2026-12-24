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

fn reseal(bytes: []align(8) u8) void {
    const header: *CodeIr.Header = @ptrCast(bytes.ptr);
    header.body_checksum = std.hash.Wyhash.hash(0, bytes[CodeIr.HEADER_BYTES..]);
}

test "code_ir: validate admits no random corruption that reads out of bounds" {
    const gpa = testing.allocator;
    const content = "aaaa\nbbbb\ncccc\n";
    const buffer = try build_sample(gpa, content);
    defer gpa.free(buffer);
    const copy = try gpa.alignedAlloc(u8, .@"8", buffer.len);
    defer gpa.free(copy);
    var prng: std.Random.DefaultPrng = .init(0xf022);
    const random = prng.random();
    var admitted: u32 = 0;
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
    }
    try testing.expect(admitted > 0);
}

const Case = struct { builtin: grammars.Builtin, path: []const u8, source: []const u8 };

fn check_lowering(case: Case) !void {
    const gpa = testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tree = universal.parse_tree(case.builtin, case.source) orelse return error.NoTree;
    defer ts.ts_tree_delete(tree);
    var tree_finder: TreeFinder = .{ .io = testing.io };
    defer tree_finder.deinit();
    const grammar = grammars.builtin_grammar(case.builtin);
    const defs = (try TreeFinder.defs_from_tree_with_metadata(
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
        .builtin = case.builtin,
        .defs = defs,
        .tests = try .find(arena, case.builtin, tree, case.source),
        .import_config = null,
        .grammar_hash = lower_v0.grammar_hash(grammar),
        .schema_hash = lower_v0.schema_hash(grammar.outline, grammar.name, null),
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
    const base = lower_v0.schema_hash("(a) @x", "zig", null);
    try testing.expectEqual(base, lower_v0.schema_hash("(a) @x", "zig", null));
    try testing.expect(base != lower_v0.schema_hash("(b) @x", "zig", null));
    try testing.expect(base != lower_v0.schema_hash("(a) @x", "python", null));
    // A grammar that a user installs has no built-in id: it hashes like any other.
    try testing.expect(base != lower_v0.schema_hash("(a) @x", "haskell", null));
}
