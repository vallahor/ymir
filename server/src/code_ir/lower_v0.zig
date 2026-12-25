//! The v0 bridge frontend: it runs the existing single-tree extractors once, with no name
//! filter, and encodes their rows as nodes. Each row keeps the values that it cannot derive
//! (names, kinds, byte ranges); a value that the IR derives (line, text, enclosing names, test
//! flag) is stored as a patch only when the derived value differs. `lower` then checks every
//! materialized row against the extractor's row, so the IR gives the legacy rows by
//! construction, for any grammar the extractors read (built in or installed) and any outline.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const builder_mod = @import("builder.zig");
const materialize = @import("materialize.zig");
const universal = @import("../syntax/universal.zig");
const grammars = @import("../syntax/grammars.zig");
const import_config = @import("../syntax/import_config.zig");
const ts = @import("../syntax/ts.zig");
const TestBlocks = @import("../syntax/test_blocks.zig");
const Finder = @import("../scout/finder.zig");

const Builder = builder_mod.Builder;
const Patch = builder_mod.Patch;
const PatchField = CodeIr.PatchField;

pub const Error = builder_mod.Error || materialize.Error;

/// What the extractors read for one parsed file.
pub const Input = struct {
    path: []const u8,
    content: []const u8,
    tree: *const ts.Tree,
    /// The grammar of `tree`: built in, or installed by the user.
    grammar: grammars.Grammar,
    /// Set for a built-in grammar: the import and `into=` extractors of S1 read a built-in
    /// id. Null: the file has no import rows and no `into=` facts.
    builtin: ?grammars.Builtin = null,
    /// The outline defs with metadata (`defs_from_tree_with_metadata`).
    defs: []const Finder.Def,
    /// The test blocks for the symbol rows.
    tests: TestBlocks,
    import_config: ?*const import_config.ImportConfig,
    grammar_hash: u64,
    schema_hash: u64,
    /// The `@type` captures of the highlight query; null: no `into=` facts are lowered.
    type_nodes: ?[]const ts.Node = null,
};

/// The rows of the existing extractors for one file, with no name filter.
pub const Legacy = struct {
    symbols: []const universal.SymbolRow,
    calls: []const universal.CallRow,
    calls_truncated: bool,
    refs: []const universal.RefRow,
    refs_truncated: bool,
    imports: []const universal.ImportRow,
    strings: []const universal.StringRow,
    comments: []const universal.CommentRow,
    into: ?universal.IntoFacts = null,
};

pub fn extract_legacy(arena: Allocator, input: Input) Allocator.Error!Legacy {
    if (input.builtin) |builtin| assert(builtin_of(input.grammar) == builtin);
    const cfg = input.import_config;
    const symbols = try universal.extract_symbols(
        arena,
        input.path,
        input.content,
        input.defs,
        input.tests,
    );
    const calls = try universal.extract_calls_with_config(
        arena,
        input.path,
        input.content,
        input.tree,
        input.defs,
        .{},
        cfg,
    );
    const refs = try universal.extract_refs_filtered_status_with_config(
        arena,
        input.path,
        input.content,
        input.tree,
        input.defs,
        .{},
        cfg,
    );
    var into: ?universal.IntoFacts = null;
    var imports: []const universal.ImportRow = &.{};
    if (input.builtin) |builtin| {
        if (input.type_nodes) |type_nodes| {
            const walk = try universal.walk_into_facts(
                arena,
                input.path,
                input.content,
                input.tree,
                builtin,
                cfg,
            );
            into = try universal.finish_into_facts(arena, input.content, &walk, type_nodes);
        }
        imports = try universal.extract_imports_with_config(
            arena,
            input.path,
            input.content,
            input.tree,
            builtin,
            cfg,
        );
    }
    return .{
        .symbols = symbols,
        .calls = calls.rows,
        .calls_truncated = calls.truncated,
        .refs = refs.rows,
        .refs_truncated = refs.truncated,
        .imports = imports,
        .strings = try universal.extract_strings(
            arena,
            input.path,
            input.content,
            input.tree,
            input.defs,
        ),
        .comments = try universal.extract_comments(
            arena,
            input.path,
            input.content,
            input.tree,
            input.defs,
        ),
        .into = into,
    };
}

/// Lowers one file; null when its rows cannot be encoded exactly (the caller keeps the legacy
/// path). The caller owns the buffer (`gpa.free`); `arena` holds the scratch state.
pub fn lower(gpa: Allocator, arena: Allocator, input: Input) Error!?[]align(8) u8 {
    const legacy = try extract_legacy(arena, input);
    return lower_rows(gpa, arena, input, legacy);
}

/// The builder indices of the nodes of each entity, in row order.
const Encoded = struct {
    symbols: []u32,
    calls: []u32,
    refs: []u32,
    imports: []u32,
    strings: []u32,
    comments: []u32,
    bindings: []u32 = &.{},
    typed: []u32 = &.{},
    aliases: []u32 = &.{},
};

/// The frontend form of `lower_rows`'s encode step, for callers that drive a builder.
pub const vtable: builder_mod.FrontendVTable = .{ .frontend = .lower_v0, .lower = lower_frontend };

pub const FrontendContext = struct {
    arena: Allocator,
    input: *const Input,
    legacy: *const Legacy,
};

fn lower_frontend(
    context: *anyopaque,
    gpa: Allocator,
    builder: *Builder,
) builder_mod.FrontendVTable.LowerError!void {
    const frontend: *const FrontendContext = @ptrCast(@alignCast(context));
    _ = gpa;
    const encoded = try encode(frontend.arena, builder, frontend.input.*, frontend.legacy.*);
    if (encoded == null) return error.NotLowered;
}

pub fn lower_rows(
    gpa: Allocator,
    arena: Allocator,
    input: Input,
    legacy: Legacy,
) Error!?[]align(8) u8 {
    var builder: Builder = .empty;
    defer builder.deinit(arena);
    const encoded = (try encode(arena, &builder, input, legacy)) orelse return null;
    var meta: builder_mod.Meta = .{
        .frontend = .lower_v0,
        .flags = .{
            .proved = true,
            .test_known = input.tests.known,
            .into_known = legacy.into != null,
            .calls_truncated = legacy.calls_truncated,
            .refs_truncated = legacy.refs_truncated,
        },
        .schema_hash = input.schema_hash,
        .grammar_hash = input.grammar_hash,
        .content = input.content,
    };
    const first = try builder.finish(gpa, meta);
    var patches: std.ArrayList(Patch) = .empty;
    var into_ok = true;
    const exact = exact: {
        // Scoped: `first` is freed by hand below, before the second `finish`.
        errdefer gpa.free(first);
        break :exact try collect_patches(
            arena,
            &builder,
            first,
            input,
            legacy,
            encoded,
            &patches,
            &into_ok,
            true,
        );
    };
    if (!exact) {
        gpa.free(first);
        return null;
    }
    if (patches.items.len == 0 and into_ok) return first;
    gpa.free(first);
    meta.patches = patches.items;
    meta.flags.into_known = meta.flags.into_known and into_ok;
    const second = try builder.finish(gpa, meta);
    errdefer gpa.free(second);
    var again: std.ArrayList(Patch) = .empty;
    var into_again = true;
    const still = try collect_patches(
        arena,
        &builder,
        second,
        input,
        legacy,
        encoded,
        &again,
        &into_again,
        // A failed `into=` check of pass 1 made the facts unknown: no need to check again.
        meta.flags.into_known,
    );
    if (!still or again.items.len > 0 or (meta.flags.into_known and !into_again)) {
        gpa.free(second);
        return null;
    }
    return second;
}

fn in_source(content: []const u8, bytes: []const u8) bool {
    if (bytes.len == 0) return false;
    const start = @intFromPtr(content.ptr);
    const at = @intFromPtr(bytes.ptr);
    return at >= start and at + bytes.len <= start + content.len;
}

fn offset_in(content: []const u8, bytes: []const u8) u32 {
    assert(in_source(content, bytes));
    return @intCast(@intFromPtr(bytes.ptr) - @intFromPtr(content.ptr));
}

fn line_start(line_starts: []const u32, line: u32, content_len: u32) u32 {
    if (line == 0) return 0;
    if (line > line_starts.len) return content_len;
    return line_starts[line - 1];
}

/// The start of a row that has no start byte: its text in the source, else its line.
fn row_start(content: []const u8, line_starts: []const u32, text: []const u8, line: u32) u32 {
    if (in_source(content, text)) return offset_in(content, text);
    return line_start(line_starts, line, @intCast(content.len));
}

fn encode(arena: Allocator, b: *Builder, input: Input, legacy: Legacy) Error!?Encoded {
    const content = input.content;
    if (content.len > CodeIr.BUFFER_BYTES_MAX) return null;
    if (legacy.symbols.len != input.defs.len) return null;
    const content_len: u32 = @intCast(content.len);
    const line_starts = try builder_mod.line_starts_of(arena, content);
    if (input.tests.known) {
        const ranges = try arena.alloc([2]u32, input.tests.ranges.len);
        for (ranges, input.tests.ranges) |*range, block| {
            range.* = .{ block.first, @max(block.first, block.last) };
        }
        try b.mark_test_ranges(arena, ranges);
    }
    _ = try b.intern(arena, "");
    var encoded: Encoded = .{
        .symbols = try arena.alloc(u32, legacy.symbols.len),
        .calls = try arena.alloc(u32, legacy.calls.len),
        .refs = try arena.alloc(u32, legacy.refs.len),
        .imports = try arena.alloc(u32, legacy.imports.len),
        .strings = try arena.alloc(u32, legacy.strings.len),
        .comments = try arena.alloc(u32, legacy.comments.len),
    };
    for (legacy.symbols, input.defs, 0..) |row, def, i| {
        const start = line_start(line_starts, def.first, content_len);
        const end = line_start(line_starts, row.end_line + 1, content_len);
        var record = [CodeIr.DEF_EXTRA_WORDS]u32{ @max(start, end), 0, 0, 0 };
        if (in_source(content, row.signature)) {
            record[1] = offset_in(content, row.signature);
            record[2] = @intCast(row.signature.len);
        } else {
            record[1] = CodeIr.SIGNATURE_IN_STRING;
            record[3] = @backingInt(try b.intern(arena, row.signature));
        }
        const extra = try b.add_extra(arena, &record);
        encoded.symbols[i] = try b.leaf(arena, .{
            .tag = .def,
            .sub = @backingInt(row.kind),
            .name = try b.intern(arena, row.name),
            .start_byte = start,
            .end_byte = @max(start, end),
            .data = .{ .a = row.end_line, .b = @backingInt(extra) },
        });
    }
    for (legacy.calls, 0..) |row, i| {
        encoded.calls[i] = try b.leaf(arena, .{
            .tag = .call,
            .name = try b.intern(arena, row.callee),
            .start_byte = row.start_byte,
            .end_byte = row.start_byte,
            .data = .{
                .a = @backingInt(try b.intern(arena, row.resolved_callee)),
                .b = @backingInt(CodeIr.NodeIndex.none),
            },
        });
    }
    for (legacy.refs, 0..) |row, i| {
        encoded.refs[i] = try b.leaf(arena, .{
            .tag = .ref,
            .flags = .{ .is_member = row.is_member },
            .sub = @backingInt(row.kind),
            .name = try b.intern(arena, row.name),
            .start_byte = row.start_byte,
            .end_byte = row.start_byte,
            .data = .{ .a = @backingInt(try b.intern(arena, row.qualifier)) },
        });
    }
    for (legacy.imports, 0..) |row, i| {
        const start = row_start(content, line_starts, row.text, row.line);
        encoded.imports[i] = try b.leaf(arena, .{
            .tag = .import,
            .sub = @backingInt(row.kind),
            .name = try b.intern(arena, row.target),
            .start_byte = start,
            .end_byte = start,
            .data = .{ .a = @backingInt(try b.intern(arena, row.alias)) },
        });
    }
    for (legacy.strings, 0..) |row, i| {
        const start = row_start(content, line_starts, row.text, row.line);
        const text_len: u32 = if (in_source(content, row.text)) @intCast(row.text.len) else 0;
        const end = start + text_len;
        encoded.strings[i] = try b.leaf(arena, .{
            .tag = .string,
            .start_byte = start,
            .end_byte = start,
            .data = .{ .a = @backingInt(try b.intern(arena, row.value)), .b = end },
        });
    }
    for (legacy.comments, 0..) |row, i| {
        const start = row_start(content, line_starts, row.text, row.line);
        const text_len: u32 = if (in_source(content, row.text)) @intCast(row.text.len) else 0;
        const end = start + text_len;
        encoded.comments[i] = try b.leaf(arena, .{
            .tag = .comment,
            .sub = @backingInt(row.kind),
            .start_byte = start,
            .end_byte = start,
            .data = .{ .a = end },
        });
    }
    if (legacy.into) |into| try encode_into(arena, b, content, line_starts, into, &encoded);
    return encoded;
}

/// The into imports are the import nodes; a binding names its import by node.
fn encode_into(
    arena: Allocator,
    b: *Builder,
    content: []const u8,
    line_starts: []const u32,
    into: universal.IntoFacts,
    encoded: *Encoded,
) Error!void {
    encoded.bindings = try arena.alloc(u32, into.bindings.len);
    for (into.bindings, 0..) |binding, i| {
        const import_node = if (binding.import < encoded.imports.len)
            encoded.imports[binding.import]
        else
            @backingInt(CodeIr.NodeIndex.none);
        encoded.bindings[i] = try b.leaf(arena, .{
            .tag = .binding,
            .name = try b.intern(arena, binding.name),
            .start_byte = 0,
            .end_byte = 0,
            .data = .{ .a = @backingInt(try b.intern(arena, binding.original)), .b = import_node },
        });
    }
    encoded.typed = try arena.alloc(u32, into.typed.len);
    for (into.typed, 0..) |typed, i| {
        const record = [CodeIr.TYPED_EXTRA_WORDS]u32{
            @backingInt(try b.intern(arena, typed.resolved_type)),
            @backingInt(try b.intern(arena, typed.resolved_path)),
            typed.scope_end_line,
            typed.scope_end_byte,
        };
        const extra = try b.add_extra(arena, &record);
        const start = if (typed.start_byte > 0)
            typed.start_byte
        else
            line_start(line_starts, typed.line, @intCast(content.len));
        encoded.typed[i] = try b.leaf(arena, .{
            .tag = .typed,
            .name = try b.intern(arena, typed.name),
            .start_byte = start,
            .end_byte = start,
            .data = .{
                .a = @backingInt(try b.intern(arena, typed.type_name)),
                .b = @backingInt(extra),
            },
        });
    }
    encoded.aliases = try arena.alloc(u32, into.aliases.len);
    for (into.aliases, 0..) |alias, i| {
        encoded.aliases[i] = try b.leaf(arena, .{
            .tag = .alias,
            .flags = .{ .is_module = alias.is_module },
            .name = try b.intern(arena, alias.name),
            .start_byte = 0,
            .end_byte = 0,
            .data = .{
                .a = @backingInt(try b.intern(arena, alias.raw)),
                .b = @backingInt(try b.intern(arena, alias.resolved)),
            },
        });
    }
}

/// Compares each materialized row with the extractor's row and adds a patch for each derived
/// field that differs. False: a stored field differs, so the encoding is not exact.
fn collect_patches(
    arena: Allocator,
    b: *Builder,
    buffer: []align(8) const u8,
    input: Input,
    legacy: Legacy,
    encoded: Encoded,
    patches: *std.ArrayList(Patch),
    into_ok: *bool,
    check_into: bool,
) Error!bool {
    const view: CodeIr.View = .init(buffer);
    const source: materialize.SourceView = .{ .path = input.path, .content = input.content };
    const context: materialize.Context = try .init(view, source);
    var sink: PatchSink = .{
        .arena = arena,
        .builder = b,
        .content = input.content,
        .patches = patches,
    };
    const rank = try rank_of(arena, view, encoded);
    const S = universal;
    const M = materialize;
    const symbols = legacy.symbols;
    if (!try sink.rows(S.SymbolRow, &context, M.symbol_row, symbols, encoded.symbols, rank)) {
        return false;
    }
    if (!try sink.rows(S.CallRow, &context, M.call_row, legacy.calls, encoded.calls, rank)) {
        return false;
    }
    try sink.callee_places(&context, legacy.calls, encoded.calls, rank);
    if (!try sink.rows(S.RefRow, &context, M.ref_row, legacy.refs, encoded.refs, rank)) {
        return false;
    }
    const imports = legacy.imports;
    if (!try sink.rows(S.ImportRow, &context, M.import_row, imports, encoded.imports, rank)) {
        return false;
    }
    const strings = legacy.strings;
    if (!try sink.rows(S.StringRow, &context, M.string_row, strings, encoded.strings, rank)) {
        return false;
    }
    const comments = legacy.comments;
    if (!try sink.rows(S.CommentRow, &context, M.comment_row, comments, encoded.comments, rank)) {
        return false;
    }
    if (!check_into) return true;
    if (legacy.into) |into| {
        into_ok.* = try into_matches(arena, &sink, &context, view, source, into, encoded, rank);
    }
    return true;
}

/// Maps a builder index to its node index in `view`: the k-th row of an entity is the k-th
/// node of its tag in emission order.
fn rank_of(arena: Allocator, view: CodeIr.View, encoded: Encoded) Allocator.Error![]u32 {
    const total = view.node_count();
    const rank = try arena.alloc(u32, total);
    @memset(rank, std.math.maxInt(u32));
    const lists = [_]struct { tag: CodeIr.Tag, nodes: []const u32 }{
        .{ .tag = .def, .nodes = encoded.symbols },
        .{ .tag = .call, .nodes = encoded.calls },
        .{ .tag = .ref, .nodes = encoded.refs },
        .{ .tag = .import, .nodes = encoded.imports },
        .{ .tag = .string, .nodes = encoded.strings },
        .{ .tag = .comment, .nodes = encoded.comments },
        .{ .tag = .binding, .nodes = encoded.bindings },
        .{ .tag = .typed, .nodes = encoded.typed },
        .{ .tag = .alias, .nodes = encoded.aliases },
    };
    for (lists) |list| {
        var it: materialize.NodeIterator = .init(view, list.tag);
        var index: usize = 0;
        while (it.next()) |node| : (index += 1) {
            assert(index < list.nodes.len);
            assert(list.nodes[index] < total);
            rank[list.nodes[index]] = node;
        }
        assert(index == list.nodes.len);
    }
    return rank;
}

const PatchSink = struct {
    arena: Allocator,
    builder: *Builder,
    content: []const u8,
    patches: *std.ArrayList(Patch),

    fn rows(
        sink: *PatchSink,
        comptime Row: type,
        context: *const materialize.Context,
        comptime row_of: fn (*const materialize.Context, u32) Row,
        want: []const Row,
        builder_nodes: []const u32,
        rank: []const u32,
    ) Error!bool {
        for (want, builder_nodes) |want_row, builder_node| {
            const got = row_of(context, rank[builder_node]);
            if (!try sink.row(Row, builder_node, got, want_row)) return false;
        }
        return true;
    }

    fn row(
        sink: *PatchSink,
        comptime Row: type,
        builder_node: u32,
        got: Row,
        want: Row,
    ) Error!bool {
        @setEvalBranchQuota(4000);
        inline for (@typeInfo(Row).@"struct".field_names) |field_name| {
            const FieldType = @FieldType(Row, field_name);
            const got_value = @field(got, field_name);
            const want_value = @field(want, field_name);
            if (!field_eql(FieldType, got_value, want_value)) {
                const maybe_field = comptime std.meta.stringToEnum(PatchField, field_name);
                if (maybe_field) |field| {
                    try sink.add(FieldType, builder_node, field, want_value);
                } else return false;
            }
        }
        return true;
    }

    /// `receiver_end` reads the bytes before a callee, so its place is kept exactly: a callee
    /// at the first byte of its call needs no patch; any other gets its range (or its string
    /// when the source does not hold it).
    fn callee_places(
        sink: *PatchSink,
        context: *const materialize.Context,
        calls: []const universal.CallRow,
        builder_nodes: []const u32,
        rank: []const u32,
    ) Error!void {
        assert(calls.len == builder_nodes.len);
        for (calls, builder_nodes) |call, builder_node| {
            const got = context.callee(rank[builder_node]);
            if (same_place(sink.content, got, call.callee)) continue;
            try sink.add([]const u8, builder_node, .callee, call.callee);
        }
    }

    /// A callee of the source is at the same byte; any other has the same bytes, not in it.
    fn same_place(content: []const u8, got: []const u8, want: []const u8) bool {
        if (in_source(content, want)) return got.ptr == want.ptr and got.len == want.len;
        return !in_source(content, got) and std.mem.eql(u8, got, want);
    }

    fn add(
        sink: *PatchSink,
        comptime T: type,
        builder_node: u32,
        field: PatchField,
        value: T,
    ) Error!void {
        const patch: Patch = switch (T) {
            []const u8 => blk: {
                const keep_range = field == .text or field == .callee;
                if (keep_range and in_source(sink.content, value)) {
                    break :blk .{
                        .node = builder_node,
                        .field = field,
                        .value = .range,
                        .a = offset_in(sink.content, value),
                        .b = @intCast(value.len),
                    };
                }
                break :blk .{
                    .node = builder_node,
                    .field = field,
                    .value = .string,
                    .a = @backingInt(try sink.builder.intern(sink.arena, value)),
                };
            },
            u32 => .{ .node = builder_node, .field = field, .value = .number, .a = value },
            ?bool => .{
                .node = builder_node,
                .field = field,
                .value = .number,
                .a = materialize.encode_test_block(value),
            },
            else => @compileError("no patch form for " ++ @typeName(T)),
        };
        try sink.patches.append(sink.arena, patch);
    }
};

pub fn field_eql(comptime T: type, a: T, b: T) bool {
    if (T == []const u8) return std.mem.eql(u8, a, b);
    return switch (@typeInfo(T)) {
        .optional => |info| if (a) |a_value|
            (if (b) |b_value| field_eql(info.child, a_value, b_value) else false)
        else
            b == null,
        else => a == b,
    };
}

fn into_matches(
    arena: Allocator,
    sink: *PatchSink,
    context: *const materialize.Context,
    view: CodeIr.View,
    source: materialize.SourceView,
    into: universal.IntoFacts,
    encoded: Encoded,
    rank: []const u32,
) Error!bool {
    _ = context;
    if (into.imports.len != encoded.imports.len) return false;
    const imports = try materialize.imports(arena, view, source);
    for (imports, into.imports) |got, want| {
        var expected = want;
        expected.test_block = null;
        var actual = got;
        actual.test_block = null;
        inline for (@typeInfo(universal.ImportRow).@"struct".field_names) |field_name| {
            const FieldType = @FieldType(universal.ImportRow, field_name);
            if (!field_eql(FieldType, @field(actual, field_name), @field(expected, field_name))) {
                return false;
            }
        }
    }
    const into_context: materialize.Context = try .init(view, source);
    for (into.aliases, encoded.aliases) |want, builder_node| {
        const node = rank[builder_node];
        const got: universal.FileAlias = .{
            .name = view.string(view.names[node]),
            .raw = view.string(@fromBackingInt(view.datas[node].a)),
            .resolved = view.string(@fromBackingInt(view.datas[node].b)),
            .resolved_path = into_context.resolved_path(node),
            .is_module = view.flags[node].is_module,
        };
        if (!try sink.row(universal.FileAlias, builder_node, got, want)) return false;
    }
    for (into.typed, encoded.typed) |want, builder_node| {
        const node = rank[builder_node];
        const extra: CodeIr.ExtraIndex = @fromBackingInt(view.datas[node].b);
        const record = view.extra_words(extra, CodeIr.TYPED_EXTRA_WORDS);
        const got: universal.TypedName = .{
            .name = view.string(view.names[node]),
            .type_name = view.string(@fromBackingInt(view.datas[node].a)),
            .resolved_type = view.string(@fromBackingInt(record[0])),
            .resolved_path = view.string(@fromBackingInt(record[1])),
            .line = into_context.line(node),
            .start_byte = view.starts[node],
            .scope_end_line = record[2],
            .scope_end_byte = record[3],
        };
        if (!try sink.row(universal.TypedName, builder_node, got, want)) return false;
    }
    for (into.bindings, encoded.bindings) |want, builder_node| {
        const node = rank[builder_node];
        if (!std.mem.eql(u8, view.string(view.names[node]), want.name)) return false;
        if (!std.mem.eql(u8, view.string(@fromBackingInt(view.datas[node].a)), want.original)) {
            return false;
        }
        if (want.import >= encoded.imports.len) return false;
    }
    return true;
}

extern fn ts_language_field_count(self: *const ts.Language) u32;
extern fn ts_language_field_name_for_id(self: *const ts.Language, id: u16) ?[*:0]const u8;

/// The identity and ABI of a grammar: its id, ABI version, symbol table (id, type, name),
/// field names, and for a built-in grammar the sha256 of its sources. A grammar that a user
/// installs (or updates) under the same id gets a new hash when its tables change.
pub fn grammar_hash(grammar: grammars.Grammar) u64 {
    var hasher: std.hash.Wyhash = .init(0x67_72_61_6d);
    hash_bytes(&hasher, grammar.name);
    const language = grammar.language;
    const abi = ts.ts_language_abi_version(language);
    hasher.update(std.mem.asBytes(&abi));
    // Symbol and field ids are u16 in the Tree-sitter ABI.
    const ids_max: u32 = std.math.maxInt(u16);
    const symbol_count = @min(ts.ts_language_symbol_count(language), ids_max);
    hasher.update(std.mem.asBytes(&symbol_count));
    for (0..symbol_count) |symbol_index| {
        const symbol: u16 = @intCast(symbol_index);
        const symbol_type: u8 = @truncate(@as(u32, @bitCast(@backingInt(
            ts.ts_language_symbol_type(language, symbol),
        ))));
        hasher.update(std.mem.asBytes(&symbol));
        hasher.update(&.{symbol_type});
        const name = ts.ts_language_symbol_name(language, symbol) orelse "";
        hash_bytes(&hasher, std.mem.span(name));
    }
    const field_count = @min(ts_language_field_count(language), ids_max);
    hasher.update(std.mem.asBytes(&field_count));
    // Field id 0 is "no field": the names are ids 1 to field_count.
    for (1..field_count + 1) |field_index| {
        const name = ts_language_field_name_for_id(language, @intCast(field_index)) orelse "";
        hash_bytes(&hasher, std.mem.span(name));
    }
    if (builtin_of(grammar)) |builtin| {
        for (grammars.MANIFEST) |entry| {
            if (manifest_builtin(entry.package, entry.path) != builtin) continue;
            hash_bytes(&hasher, entry.sha256);
        }
    }
    return hasher.final();
}

/// The built-in grammar of a manifest source: the folder before `src/` when it names a
/// grammar (`tsx/src/parser.c` in the TypeScript package), else the package's last path
/// part without the `grammar_` prefix (`grammar_lua`, the vendor folder `.../c`).
fn manifest_builtin(package: []const u8, path: []const u8) ?grammars.Builtin {
    if (std.mem.find(u8, path, "/src/")) |end| {
        if (std.meta.stringToEnum(grammars.Builtin, path[0..end])) |builtin| return builtin;
    }
    const start = if (std.mem.findScalarLast(u8, package, '/')) |slash| slash + 1 else 0;
    const base = package[start..];
    const package_prefix = "grammar_";
    const name = if (std.mem.startsWith(u8, base, package_prefix))
        base[package_prefix.len..]
    else
        base;
    return std.meta.stringToEnum(grammars.Builtin, name);
}

/// The built-in grammar that `grammar` is: the same id and the same compiled language. A user
/// grammar under a built-in id is not built in.
fn builtin_of(grammar: grammars.Grammar) ?grammars.Builtin {
    const builtin = std.meta.stringToEnum(grammars.Builtin, grammar.name) orelse return null;
    if (grammars.builtin_grammar(builtin).language != grammar.language) return null;
    return builtin;
}

pub const SchemaOptions = struct {
    /// False: the line finder gives the defs (no outline query), so its buffers never share
    /// a key with the buffers of the syntax finder.
    tree_finder: bool = true,
    /// True: each lowering holds the `into=` facts (its input has `type_nodes`), so its
    /// buffers never share a key with the buffers of a lowering without them.
    into_facts: bool = true,
    /// True: `Zone` bounds fold `.line` and `.test_block` patches so zone pruning stays exact.
    zone_patches: bool = true,
};

/// The lowering schema: the format version, the finder, the active outline query (built in or
/// the user's `outline.scm`), the highlight query (its `@type` captures give the `into=`
/// facts), the test block form, and the merged import rules (embedded, `~/.ymir/` and
/// `<repo>/.ymir/`).
pub fn schema_hash(
    grammar: grammars.Grammar,
    config: ?*const import_config.ImportConfig,
    options: SchemaOptions,
) u64 {
    var hasher: std.hash.Wyhash = .init(0x73_63_68_65);
    const version: u16 = CodeIr.FORMAT_VERSION;
    hasher.update(std.mem.asBytes(&version));
    hasher.update(&.{@backingInt(CodeIr.Frontend.lower_v0)});
    hasher.update(&.{@intFromBool(options.tree_finder)});
    hasher.update(&.{@intFromBool(options.into_facts)});
    // A new patch field changes what a buffer holds for the same version.
    hasher.update(&.{@as(u8, @intCast(CodeIr.PATCH_FIELD_COUNT))});
    const lang_id = grammar.name;
    hash_bytes(&hasher, grammar.outline);
    hash_bytes(&hasher, grammar.highlights);
    hasher.update(&.{@intFromBool(grammar.invalid_custom_outline)});
    const tests_form: ?TestBlocks.Form = if (builtin_of(grammar)) |builtin|
        (if (TestBlocks.form_of(builtin)) |form| form.* else null)
    else
        null;
    hash_value(&hasher, ?TestBlocks.Form, tests_form);
    const alias_rules = if (config) |cfg|
        cfg.alias_rules
    else
        import_config.DEFAULT_CONFIG.alias_rules;
    hash_value(&hasher, import_config.AliasRules, alias_rules);
    const rule: ?import_config.LangRule = if (config) |cfg|
        cfg.get(lang_id)
    else
        import_config.ImportConfig.default_rule(lang_id);
    hash_value(&hasher, ?import_config.LangRule, rule);
    const default_lower = if (config) |cfg|
        cfg.defaults
    else
        import_config.DEFAULT_CONFIG.defaults;
    hash_value(&hasher, import_config.LowerRule, default_lower);
    return hasher.final();
}

fn hash_bytes(hasher: *std.hash.Wyhash, bytes: []const u8) void {
    const len: u64 = bytes.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(bytes);
}

/// Hashes the value of a config type field by field (no pointer identity).
fn hash_value(hasher: *std.hash.Wyhash, comptime T: type, value: T) void {
    switch (@typeInfo(T)) {
        .bool => hasher.update(&.{@intFromBool(value)}),
        .int => hasher.update(std.mem.asBytes(&value)),
        .@"enum" => {
            const raw = @backingInt(value);
            hasher.update(std.mem.asBytes(&raw));
        },
        .optional => |info| if (value) |inner| {
            hasher.update(&.{1});
            hash_value(hasher, info.child, inner);
        } else hasher.update(&.{0}),
        .pointer => |info| {
            if (info.size != .slice) @compileError("no hash form for " ++ @typeName(T));
            if (info.child == u8) return hash_bytes(hasher, value);
            const len: u64 = value.len;
            hasher.update(std.mem.asBytes(&len));
            for (value) |item| hash_value(hasher, info.child, item);
        },
        .@"struct" => inline for (@typeInfo(T).@"struct".field_names) |field_name| {
            hash_value(hasher, @FieldType(T, field_name), @field(value, field_name));
        },
        else => @compileError("no hash form for " ++ @typeName(T)),
    }
}
