//! Gives the legacy rows (`universal.SymbolRow`, `CallRow`, ...) back from a `View` and the
//! source. The buffer holds no line text: a text is a source range, a derived value (the line
//! at a byte, the nearest enclosing def) or, when the frontend's row differs from the derived
//! value, a patch in node 0's record. Strings point into the buffer and the source, so the
//! caller keeps both alive while it reads the rows.
const std = @import("std");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const CodeIr = @import("CodeIr.zig");
const universal = @import("../syntax/universal.zig");
const Finder = @import("../scout/finder.zig");

const View = CodeIr.View;
const Tag = CodeIr.Tag;
const PatchField = CodeIr.PatchField;
const PatchValue = CodeIr.PatchValue;

pub const Error = Allocator.Error || error{SourceMismatch};

/// The source text that the buffer was lowered from, and the path to put in the rows.
pub const SourceView = struct {
    path: []const u8,
    content: []const u8,
    /// True: caller did not read source bytes (no `text`/`signature`/string/comment needed).
    without_content: bool = false,
};

pub const PatchHit = struct { value: PatchValue, a: u32, b: u32 };

pub const EnclosingInfo = struct {
    name: []const u8 = "",
    enclosing_type: []const u8 = "",
};

/// The rules that give the derived value of each patchable field.
pub const Context = struct {
    view: View,
    source: SourceView,
    patches: []const u32,
    test_known: bool,

    pub fn init(view: View, source: SourceView) error{SourceMismatch}!Context {
        if (!source.without_content and source.content.len != view.header.content_len) {
            return error.SourceMismatch;
        }
        return .{
            .view = view,
            .source = source,
            .patches = view.patches(),
            .test_known = view.header_flags().test_known,
        };
    }

    pub fn patch(context: *const Context, node: u32, field: PatchField) ?PatchHit {
        const words = CodeIr.PATCH_WORDS;
        const count = context.patches.len / words;
        var low: usize = 0;
        var high: usize = count;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (context.patches[middle * words] < node) low = middle + 1 else high = middle;
        }
        var index = low;
        while (index < count and context.patches[index * words] == node) : (index += 1) {
            const at = index * words;
            const kind = context.patches[at + 1];
            if (@as(u8, @truncate(kind)) != @backingInt(field)) continue;
            return .{
                .value = @fromBackingInt(@as(u8, @truncate(kind >> 8))),
                .a = context.patches[at + 2],
                .b = context.patches[at + 3],
            };
        }
        return null;
    }

    pub fn patch_text(context: *const Context, hit: PatchHit) []const u8 {
        return switch (hit.value) {
            .string => context.view.string(@fromBackingInt(hit.a)),
            .range => if (context.source.without_content)
                ""
            else
                context.source.content[hit.a..][0..hit.b],
            .number => "",
        };
    }

    fn string_or_patch(
        context: *const Context,
        node: u32,
        field: PatchField,
        default: []const u8,
    ) []const u8 {
        const hit = context.patch(node, field) orelse return default;
        return context.patch_text(hit);
    }

    pub fn line(context: *const Context, node: u32) u32 {
        if (context.patch(node, .line)) |hit| return hit.a;
        return context.view.line_of(context.view.starts[node]);
    }

    pub fn test_block(context: *const Context, node: u32) ?bool {
        if (context.patch(node, .test_block)) |hit| return decode_test_block(hit.a);
        if (!context.test_known) return null;
        return context.view.flags[node].in_test;
    }

    /// The text of the line at the node's start byte, trimmed of blanks.
    pub fn line_text_default(context: *const Context, node: u32) []const u8 {
        if (context.source.without_content) return "";
        return line_text_at(context.source.content, context.view.starts[node]);
    }

    /// The default text of each tag, before a text patch.
    pub fn text_default(context: *const Context, node: u32) []const u8 {
        const view = context.view;
        const start = view.starts[node];
        return switch (view.tags[node]) {
            .def => context.signature(node),
            .string => if (context.source.without_content)
                ""
            else
                context.source.content[start..view.datas[node].b],
            .comment => if (context.source.without_content)
                ""
            else
                context.source.content[start..view.datas[node].a],
            .call, .ref, .import => context.line_text_default(node),
            .file, .binding, .alias, .typed => "",
        };
    }

    pub fn text(context: *const Context, node: u32) []const u8 {
        return context.string_or_patch(node, .text, context.text_default(node));
    }

    pub fn signature(context: *const Context, node: u32) []const u8 {
        const view = context.view;
        assert(view.tags[node] == .def);
        const extra: CodeIr.ExtraIndex = @fromBackingInt(view.datas[node].b);
        const record = view.extra_words(extra, CodeIr.DEF_EXTRA_WORDS);
        if (record[1] == CodeIr.SIGNATURE_IN_STRING) return view.string(@fromBackingInt(record[3]));
        if (context.source.without_content) return "";
        return context.source.content[record[1]..][0..record[2]];
    }

    /// The enclosing name of a def: the name of its parent def.
    pub fn def_enclosing_default(context: *const Context, node: u32) []const u8 {
        const parent = context.view.parents[node].unwrap() orelse return "";
        return context.view.string(context.view.names[parent]);
    }

    pub fn def_enclosing(context: *const Context, node: u32) []const u8 {
        return context.string_or_patch(node, .enclosing, context.def_enclosing_default(node));
    }

    /// The nearest enclosing def of a line, as the legacy extractors choose it: the smallest
    /// def that holds the line (a function wins a tie), skipping variables and constants inside
    /// a function; the enclosing type is the smallest type that holds the line.
    pub fn enclosing_default(context: *const Context, node: u32) EnclosingInfo {
        const view = context.view;
        const node_line = view.line_of(view.starts[node]);
        var chain: [CodeIr.DEPTH_MAX]u32 = undefined;
        var count: u32 = 0;
        var cursor = view.parents[node];
        while (cursor.unwrap()) |parent| {
            if (count == CodeIr.DEPTH_MAX) break;
            chain[count] = parent;
            count += 1;
            cursor = view.parents[parent];
        }
        var nearest: Nearest = .{};
        while (count > 0) {
            count -= 1;
            const def = chain[count];
            const first = view.line_of(view.starts[def]);
            const last = view.datas[def].a;
            if (first <= node_line and node_line <= last) nearest.add(view, def, first, last);
        }
        return nearest.info(context);
    }

    pub fn enclosing(context: *const Context, node: u32) EnclosingInfo {
        const name_hit = context.patch(node, .enclosing);
        const type_hit = context.patch(node, .enclosing_type);
        if (name_hit != null and type_hit != null) {
            return .{
                .name = context.patch_text(name_hit.?),
                .enclosing_type = context.patch_text(type_hit.?),
            };
        }
        var info = context.enclosing_default(node);
        if (name_hit) |hit| info.name = context.patch_text(hit);
        if (type_hit) |hit| info.enclosing_type = context.patch_text(hit);
        return info;
    }

    /// The callee of a call node as a slice of the source, where `receiver_end` reads it: its
    /// patch, else the bytes at the call start (the lowering patches any other place). A
    /// buffer that does not match its source gives the buffer string.
    pub fn callee(context: *const Context, node: u32) []const u8 {
        if (context.patch(node, .callee)) |hit| {
            const name = context.view.string(context.view.names[node]);
            return if (context.source.without_content and hit.value == .range)
                name
            else
                context.patch_text(hit);
        }
        const view = context.view;
        const name = view.string(view.names[node]);
        if (context.source.without_content) return name;
        const content = context.source.content;
        const start = view.starts[node];
        if (start > content.len or content.len - start < name.len) return name;
        const placed = content[start..][0..name.len];
        if (!std.mem.eql(u8, placed, name)) return name;
        return placed;
    }

    pub fn resolved_path(context: *const Context, node: u32) []const u8 {
        return context.string_or_patch(node, .resolved_path, "");
    }
};

pub fn decode_test_block(value: u32) ?bool {
    return switch (value) {
        0 => false,
        1 => true,
        else => null,
    };
}

pub fn encode_test_block(value: ?bool) u32 {
    const known = value orelse return 2;
    return @intFromBool(known);
}

const Nearest = struct {
    scope: Pick = .{},
    any: Pick = .{},
    type_pick: Pick = .{},
    in_function: bool = false,

    const Pick = struct {
        node: ?u32 = null,
        kind: Finder.DefKind = .variable,
        span: u32 = std.math.maxInt(u32),
        function: bool = false,

        fn offer(pick: *Pick, node: u32, kind: Finder.DefKind, span: u32, function: bool) void {
            if (span > pick.span) return;
            if (span == pick.span and pick.function and !function) return;
            pick.* = .{ .node = node, .kind = kind, .span = span, .function = function };
        }
    };

    fn add(nearest: *Nearest, view: View, node: u32, first: u32, last: u32) void {
        const kind = def_kind(view.subs[node]);
        const span = last -| first;
        const function = switch (kind) {
            .function, .method, .procedure, .@"test" => true,
            else => false,
        };
        nearest.in_function = nearest.in_function or function;
        nearest.any.offer(node, kind, span, function);
        if (kind != .variable and kind != .constant) {
            nearest.scope.offer(node, kind, span, function);
        }
        if (universal.is_enclosing_type_kind(kind)) {
            nearest.type_pick.offer(node, kind, span, false);
        }
    }

    fn info(nearest: *const Nearest, context: *const Context) EnclosingInfo {
        const view = context.view;
        const chosen = if (nearest.in_function) nearest.scope else nearest.any;
        const chosen_node = chosen.node orelse {
            const type_node = nearest.type_pick.node orelse return .{};
            return .{ .enclosing_type = view.string(view.names[type_node]) };
        };
        const name = view.string(view.names[chosen_node]);
        if (nearest.type_pick.node) |type_node| {
            return .{ .name = name, .enclosing_type = view.string(view.names[type_node]) };
        }
        if (chosen.kind == .method) {
            return .{ .name = name, .enclosing_type = context.def_enclosing(chosen_node) };
        }
        return .{ .name = name };
    }
};

pub fn def_kind(sub: u8) Finder.DefKind {
    return @fromBackingInt(@as(std.meta.Tag(Finder.DefKind), @intCast(sub)));
}

fn enum_of(comptime E: type, sub: u8) E {
    return @fromBackingInt(@as(std.meta.Tag(E), @intCast(sub)));
}

/// The `kind` text of a def or ref row with this sub value.
pub fn kind_name(tag: Tag, sub: u8) []const u8 {
    return switch (tag) {
        .def => @tagName(def_kind(sub)),
        .ref => @tagName(enum_of(@FieldType(universal.RefRow, "kind"), sub)),
        .file, .import, .binding, .alias, .typed, .call, .string, .comment => unreachable,
    };
}

/// The line that holds `byte`, trimmed of spaces, tabs and '\r'; "" past the end.
pub fn line_text_at(source: []const u8, byte: u32) []const u8 {
    if (byte >= source.len) return "";
    var start: usize = byte;
    while (start > 0 and source[start - 1] != '\n') start -= 1;
    var end: usize = byte;
    while (end < source.len and source[end] != '\n') end += 1;
    return std.mem.trim(u8, source[start..end], " \t\r");
}

/// The node indices of `tag`, in the order the frontend emitted them.
pub const NodeIterator = struct {
    view: View,
    tag: Tag,
    order: []const u32,
    index: u32 = 0,
    /// Pre-order scan: the bits of the block at `block_start` whose tag is `tag`.
    mask: u32 = 0,
    block_start: u32 = 0,

    pub fn init(view: View, tag: Tag) NodeIterator {
        return .{ .view = view, .tag = tag, .order = view.order(tag) };
    }

    pub fn next(it: *NodeIterator) ?u32 {
        if (it.order.len > 0) {
            if (it.index >= it.order.len) return null;
            defer it.index += 1;
            return it.order[it.index];
        }
        const node_count = it.view.node_count();
        while (it.mask == 0) {
            if (it.index >= node_count) return null;
            it.block_start = it.index;
            it.mask = tag_mask(it.view.tags, it.tag, it.index);
            it.index += @min(TAG_BLOCK, node_count - it.index);
        }
        const bit: u32 = @ctz(it.mask);
        it.mask &= it.mask - 1;
        return it.block_start + bit;
    }
};

/// The tags that one vector compare reads.
pub const TAG_BLOCK: u32 = 32;

/// Bit `i` is set when `tags[start + i]` is `tag`, for the block of up to `TAG_BLOCK` tags at
/// `start`: one vector compare for a full block, a scalar loop for the tail.
fn tag_mask(tags: []const Tag, tag: Tag, start: u32) u32 {
    assert(start < tags.len);
    const bytes: []const u8 = @ptrCast(tags);
    if (bytes.len - start >= TAG_BLOCK) {
        const block: @Vector(TAG_BLOCK, u8) = bytes[start..][0..TAG_BLOCK].*;
        const wanted: @Vector(TAG_BLOCK, u8) = @splat(@backingInt(tag));
        return @bitCast(block == wanted);
    }
    var mask: u32 = 0;
    for (bytes[start..], 0..) |byte, offset| {
        if (byte == @backingInt(tag)) mask |= @as(u32, 1) << @intCast(offset);
    }
    return mask;
}

/// Writes the indices of the tags equal to `tag` to `out`, in order, with `tag_mask`; returns
/// the count. `out` holds at least the count.
pub fn select_tag_simd(tags: []const Tag, tag: Tag, out: []u32) u32 {
    var count: u32 = 0;
    var start: u32 = 0;
    while (start < tags.len) : (start += TAG_BLOCK) {
        var mask = tag_mask(tags, tag, start);
        while (mask != 0) : (mask &= mask - 1) {
            out[count] = start + @ctz(mask);
            count += 1;
        }
    }
    return count;
}

/// The scalar reference of `select_tag_simd`.
pub fn select_tag_scalar(tags: []const Tag, tag: Tag, out: []u32) u32 {
    var count: u32 = 0;
    for (tags, 0..) |each, index| {
        if (each != tag) continue;
        out[count] = @intCast(index);
        count += 1;
    }
    return count;
}

pub fn count_of(view: View, tag: Tag) u32 {
    return view.header.zone.counts[@backingInt(tag)];
}

pub fn symbol_row(context: *const Context, node: u32) universal.SymbolRow {
    const view = context.view;
    const signature = context.signature(node);
    return .{
        .path = context.source.path,
        .line = context.line(node),
        .end_line = view.datas[node].a,
        .name = view.string(view.names[node]),
        .kind = def_kind(view.subs[node]),
        .enclosing = context.def_enclosing(node),
        .signature = signature,
        .text = context.text(node),
        .test_block = context.test_block(node),
    };
}

pub fn call_row(context: *const Context, node: u32) universal.CallRow {
    const view = context.view;
    const info = context.enclosing(node);
    return .{
        .path = context.source.path,
        .line = context.line(node),
        .callee = context.callee(node),
        .enclosing = info.name,
        .enclosing_type = info.enclosing_type,
        .text = context.text(node),
        .resolved_callee = view.string(@fromBackingInt(view.datas[node].a)),
        .resolved_path = context.resolved_path(node),
        .test_block = context.test_block(node),
        .start_byte = view.starts[node],
    };
}

pub fn ref_row(context: *const Context, node: u32) universal.RefRow {
    const view = context.view;
    const info = context.enclosing(node);
    return .{
        .path = context.source.path,
        .line = context.line(node),
        .name = view.string(view.names[node]),
        .enclosing = info.name,
        .enclosing_type = info.enclosing_type,
        .kind = enum_of(universal.RefKind, view.subs[node]),
        .text = context.text(node),
        .test_block = context.test_block(node),
        .start_byte = view.starts[node],
        .is_member = view.flags[node].is_member,
        .qualifier = view.string(@fromBackingInt(view.datas[node].a)),
    };
}

pub fn import_row(context: *const Context, node: u32) universal.ImportRow {
    const view = context.view;
    return .{
        .path = context.source.path,
        .line = context.line(node),
        .target = view.string(view.names[node]),
        .alias = view.string(@fromBackingInt(view.datas[node].a)),
        .text = context.text(node),
        .kind = enum_of(universal.ImportKind, view.subs[node]),
        .test_block = context.test_block(node),
    };
}

pub fn string_row(context: *const Context, node: u32) universal.StringRow {
    const view = context.view;
    return .{
        .path = context.source.path,
        .line = context.line(node),
        .value = view.string(@fromBackingInt(view.datas[node].a)),
        .enclosing = context.enclosing(node).name,
        .text = context.text(node),
    };
}

pub fn comment_row(context: *const Context, node: u32) universal.CommentRow {
    const view = context.view;
    return .{
        .path = context.source.path,
        .line = context.line(node),
        .text = context.text(node),
        .enclosing = context.enclosing(node).name,
        .kind = enum_of(universal.CommentKind, view.subs[node]),
    };
}

fn rows_of(
    comptime Row: type,
    comptime tag: Tag,
    comptime row_of: fn (*const Context, u32) Row,
    arena: Allocator,
    view: View,
    source: SourceView,
) Error![]Row {
    const context: Context = try .init(view, source);
    const rows = try arena.alloc(Row, count_of(view, tag));
    var it: NodeIterator = .init(view, tag);
    var index: usize = 0;
    while (it.next()) |node| : (index += 1) rows[index] = row_of(&context, node);
    assert(index == rows.len);
    return rows;
}

/// The row type of the nodes of `tag`.
pub fn RowOf(comptime tag: Tag) type {
    return switch (tag) {
        .def => universal.SymbolRow,
        .call => universal.CallRow,
        .import => universal.ImportRow,
        .ref => universal.RefRow,
        .string => universal.StringRow,
        .comment => universal.CommentRow,
        .file, .binding, .alias, .typed => @compileError("no row for this tag"),
    };
}

fn row_fn(comptime tag: Tag) fn (*const Context, u32) RowOf(tag) {
    return switch (tag) {
        .def => symbol_row,
        .call => call_row,
        .import => import_row,
        .ref => ref_row,
        .string => string_row,
        .comment => comment_row,
        .file, .binding, .alias, .typed => @compileError("no row for this tag"),
    };
}

/// The rows of the listed nodes only (late materialization): each node has `tag`, and the
/// rows are the ones that `rows_of` makes for these nodes, in the order of `nodes`.
pub fn rows_at(
    comptime tag: Tag,
    arena: Allocator,
    view: View,
    source: SourceView,
    nodes: []const u32,
) Error![]RowOf(tag) {
    const context: Context = try .init(view, source);
    const rows = try arena.alloc(RowOf(tag), nodes.len);
    for (nodes, rows) |node, *row| {
        assert(view.tags[node] == tag);
        row.* = row_fn(tag)(&context, node);
    }
    return rows;
}

pub fn symbols(arena: Allocator, view: View, source: SourceView) Error![]universal.SymbolRow {
    return rows_of(universal.SymbolRow, .def, symbol_row, arena, view, source);
}

pub fn calls(arena: Allocator, view: View, source: SourceView) Error![]universal.CallRow {
    return rows_of(universal.CallRow, .call, call_row, arena, view, source);
}

pub fn refs(arena: Allocator, view: View, source: SourceView) Error![]universal.RefRow {
    return rows_of(universal.RefRow, .ref, ref_row, arena, view, source);
}

pub fn imports(arena: Allocator, view: View, source: SourceView) Error![]universal.ImportRow {
    return rows_of(universal.ImportRow, .import, import_row, arena, view, source);
}

pub fn strings(arena: Allocator, view: View, source: SourceView) Error![]universal.StringRow {
    return rows_of(universal.StringRow, .string, string_row, arena, view, source);
}

pub fn comments(arena: Allocator, view: View, source: SourceView) Error![]universal.CommentRow {
    return rows_of(universal.CommentRow, .comment, comment_row, arena, view, source);
}

/// The outline defs as `Finder.Def`, with the fields that `into=` reads: the name, the kind,
/// the first and last lines and the parent name. A def node starts at its first line.
pub fn defs(arena: Allocator, view: View, source: SourceView) Error![]Finder.Def {
    const context: Context = try .init(view, source);
    const rows = try arena.alloc(Finder.Def, count_of(view, .def));
    var it: NodeIterator = .init(view, .def);
    var index: usize = 0;
    while (it.next()) |node| : (index += 1) {
        rows[index] = .{
            .name = view.string(view.names[node]),
            .kind = def_kind(view.subs[node]),
            .first = view.line_of(view.starts[node]),
            .last = view.datas[node].a,
            .parent = context.def_enclosing(node),
        };
    }
    assert(index == rows.len);
    return rows;
}

/// The `into=` facts, or null when the buffer has none (`HeaderFlags.into_known`). The imports
/// are the import rows with no `test_block`, as the into walk gives them.
pub fn into_facts(arena: Allocator, view: View, source: SourceView) Error!?universal.IntoFacts {
    if (!view.header_flags().into_known) return null;
    const context: Context = try .init(view, source);
    const import_rows = try imports(arena, view, source);
    for (import_rows) |*row| row.test_block = null;
    const ordinal = try arena.alloc(u32, view.node_count());
    @memset(ordinal, std.math.maxInt(u32));
    {
        var it: NodeIterator = .init(view, .import);
        var index: u32 = 0;
        while (it.next()) |node| : (index += 1) ordinal[node] = index;
    }
    const bindings_all = try arena.alloc(universal.Binding, count_of(view, .binding));
    var bindings_len: usize = 0;
    {
        var it: NodeIterator = .init(view, .binding);
        while (it.next()) |node| {
            const data = view.datas[node];
            // A binding with no import node has no row: `Binding.import` indexes the imports.
            if (data.b == @backingInt(CodeIr.NodeIndex.none)) continue;
            assert(view.tags[data.b] == .import);
            const import_index = ordinal[data.b];
            assert(import_index < import_rows.len);
            bindings_all[bindings_len] = .{
                .name = view.string(view.names[node]),
                .original = view.string(@fromBackingInt(data.a)),
                .import = import_index,
            };
            bindings_len += 1;
        }
    }
    const bindings = bindings_all[0..bindings_len];
    const typed = try arena.alloc(universal.TypedName, count_of(view, .typed));
    {
        var it: NodeIterator = .init(view, .typed);
        var index: usize = 0;
        while (it.next()) |node| : (index += 1) {
            const data = view.datas[node];
            const record = view.extra_words(@fromBackingInt(data.b), CodeIr.TYPED_EXTRA_WORDS);
            typed[index] = .{
                .name = view.string(view.names[node]),
                .type_name = view.string(@fromBackingInt(data.a)),
                .resolved_type = view.string(@fromBackingInt(record[0])),
                .resolved_path = view.string(@fromBackingInt(record[1])),
                .line = context.line(node),
                .start_byte = view.starts[node],
                .scope_end_line = record[2],
                .scope_end_byte = record[3],
            };
        }
    }
    const aliases = try arena.alloc(universal.FileAlias, count_of(view, .alias));
    {
        var it: NodeIterator = .init(view, .alias);
        var index: usize = 0;
        while (it.next()) |node| : (index += 1) {
            const data = view.datas[node];
            aliases[index] = .{
                .name = view.string(view.names[node]),
                .raw = view.string(@fromBackingInt(data.a)),
                .resolved = view.string(@fromBackingInt(data.b)),
                .resolved_path = context.resolved_path(node),
                .is_module = view.flags[node].is_module,
            };
        }
    }
    return .{ .imports = import_rows, .bindings = bindings, .typed = typed, .aliases = aliases };
}
