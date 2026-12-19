//! Level 1 Universal Entities for unified `query{}` (zero tree-sitter grammars in model context).
//! Normalizes code, document, and config structures across all built-in grammars into clean,
//! consistent typed rows.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const Finder = @import("../scout/finder.zig");
const line_finder = @import("../scout/line_finder.zig");
const Stop = @import("../search/stop.zig");

/// Closed set of repository/AST entities supported by unified `query{}`.
pub const RepoEntity = enum {
    // Code & filesystem entities
    files,
    symbols,
    calls,
    strings,
    comments,
    imports,
    refs,
    // Structured / doc / config entities
    headings,
    code_blocks,
    links,
    pairs,
    // Level 2 on-demand AST entity
    ast,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const raw = @typeInfo(RepoEntity).@"enum".field_names;
        var names: [raw.len][]const u8 = undefined;
        for (raw, 0..) |n, i| names[i] = n;
        const final = names;
        break :blk &final;
    };
};

pub fn is_repo_entity(name: []const u8) bool {
    return std.meta.stringToEnum(RepoEntity, name) != null;
}

pub const CommentKind = enum { doc, block, line };
pub const RefKind = enum { definition, call, use };
pub const PairKind = enum { string, number, boolean, null, object, array };
pub const ImportKind = enum {
    zig_import,
    import,
    export_from,
    require,
    use,
    include,
    using,
};

pub const SymbolRow = struct {
    path: []const u8,
    line: u32,
    end_line: u32,
    name: []const u8,
    kind: Finder.DefKind,
    enclosing: []const u8,
    signature: []const u8,
    text: []const u8,
};

pub const CallRow = struct {
    path: []const u8,
    line: u32,
    callee: []const u8,
    enclosing: []const u8,
    text: []const u8,
};

pub const StringRow = struct {
    path: []const u8,
    line: u32,
    value: []const u8,
    enclosing: []const u8,
    text: []const u8,
};

pub const CommentRow = struct {
    path: []const u8,
    line: u32,
    text: []const u8,
    enclosing: []const u8,
    kind: CommentKind,
};

pub const ImportRow = struct {
    path: []const u8,
    line: u32,
    target: []const u8,
    alias: []const u8,
    text: []const u8,
    kind: ImportKind = .import,
};

pub const RefRow = struct {
    path: []const u8,
    line: u32,
    name: []const u8,
    enclosing: []const u8,
    kind: RefKind,
    text: []const u8,
};

pub const HeadingRow = struct {
    path: []const u8,
    line: u32,
    level: u32,
    text: []const u8,
    parent: []const u8,
};

pub const CodeBlockRow = struct {
    path: []const u8,
    line: u32,
    end_line: u32,
    lang: []const u8,
    text: []const u8,
    heading: []const u8,
};

pub const LinkRow = struct {
    path: []const u8,
    line: u32,
    text: []const u8,
    target: []const u8,
    heading: []const u8,
};

pub const PairRow = struct {
    path: []const u8,
    line: u32,
    key: []const u8,
    key_path: []const u8,
    value: []const u8,
    kind: PairKind,
};

pub const LangInfo = struct {
    id: []const u8,
    builtin: ?grammars.Builtin = null,
    is_zon: bool = false,
};

pub const SOURCE_BYTES_MAX: u32 = 16 << 20;
const NODES_MAX: u32 = 200_000;
const NODES_FILTERED_MAX: u32 = 2_000_000;
const ROWS_PER_FILE_MAX: u32 = 4096;
const RECURSION_MAX: u32 = 64;

/// Optional pushdown filter for `extract_refs_filtered` / `extract_calls_filtered`.
/// Filtering before `rows.append` avoids saturating `ROWS_PER_FILE_MAX` on unrelated
/// identifiers in large files.
pub const NameFilter = struct {
    names: []const []const u8 = &.{},
    /// When true, `mod.foo` and `ns::foo` also match a plain wanted name `foo`.
    suffix_match: bool = false,

    pub fn active(self: NameFilter) bool {
        return self.names.len > 0;
    }

    pub fn matches(self: NameFilter, candidate: []const u8) bool {
        if (self.names.len == 0) return true;
        for (self.names) |wanted| {
            if (std.mem.eql(u8, candidate, wanted)) return true;
            if (self.suffix_match and std.mem.findAny(u8, wanted, ".:") == null and
                candidate.len > wanted.len and std.mem.endsWith(u8, candidate, wanted))
            {
                const sep = candidate[candidate.len - wanted.len - 1];
                if (sep == '.' or sep == ':') return true;
            }
        }
        return false;
    }
};

const SPECIAL_EXTENSIONS = std.StaticStringMap(enum { zon }).initComptime(.{
    .{ "zon", .zon },
});

fn is_zon_ext(ext: []const u8) bool {
    if (ext.len != 3) return false;
    var buf: [3]u8 = undefined;
    for (ext, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return SPECIAL_EXTENSIONS.has(&buf);
}

/// Returns a grammar install hint if `path` matches a downloadable (non-builtin) grammar.
pub fn missing_grammar_hint(path: []const u8) ?[]const u8 {
    const known = grammars.known_of_path(path) orelse return null;
    return switch (known) {
        .builtin => null,
        .download => |d| grammars.missing_install_hint(d),
    };
}

/// Resolves canonical language id and built-in grammar for a file path.
pub fn language_for_path(path: []const u8) LangInfo {
    const ext = grammars.extension_of(path);
    if (is_zon_ext(ext)) {
        return .{ .id = "zon", .builtin = .zig, .is_zon = true };
    }
    if (grammars.known_of_path(path)) |known| {
        return switch (known) {
            .builtin => |b| .{ .id = @tagName(b), .builtin = b },
            .download => |d| .{ .id = @tagName(d), .builtin = null },
        };
    }
    return .{ .id = "", .builtin = null };
}

/// Resolves a user-supplied `lang` filter (e.g. "zig", "zon", "ts", "js", "md", "yml")
/// to a built-in grammar if available.
pub fn builtin_for_lang_name(name: []const u8) ?grammars.Builtin {
    if (is_zon_ext(name)) return .zig;
    if (grammars.known_of_id(name)) |known| {
        return switch (known) {
            .builtin => |b| b,
            .download => null,
        };
    }
    if (grammars.known_of_extension(name)) |known| {
        return switch (known) {
            .builtin => |b| b,
            .download => null,
        };
    }
    return null;
}

const ParseWatch = struct {
    stop: Stop,
    ended: ?Stop.Error = null,

    fn parse_progress(state: *ts.ParseState) callconv(.c) bool {
        const watch: *ParseWatch = @ptrCast(@alignCast(state.payload.?));
        watch.stop.check() catch |err| {
            watch.ended = err;
            return true;
        };
        return false;
    }
};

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

/// Parses `source` with `builtin` grammar. Caller must `ts.ts_tree_delete(tree)`.
pub fn parse_tree(builtin: grammars.Builtin, source: []const u8) ?*ts.Tree {
    return parse_tree_with_stop(builtin, source, null);
}

/// Parses `source` with `builtin` grammar and an optional deadline/cancellation `Stop`.
/// Caller must `ts.ts_tree_delete(tree)`. A loop over many files keeps one `ReusedParser`
/// per thread instead: this call makes and deletes a parser each time.
pub fn parse_tree_with_stop(
    builtin: grammars.Builtin,
    source: []const u8,
    stop: ?Stop,
) ?*ts.Tree {
    var reused: ReusedParser = .{};
    defer reused.deinit();
    return reused.parse(builtin, source, stop);
}

/// One tree-sitter parser that one thread keeps across the files it parses: made on the
/// first parse, switched to each file's grammar, and deleted by `deinit`.
pub const ReusedParser = struct {
    parser: ?*ts.Parser = null,
    /// The grammar the parser holds; null: none yet, or the last switch failed.
    language: ?*const ts.Language = null,

    pub fn deinit(reused: *ReusedParser) void {
        if (reused.parser) |parser| ts.ts_parser_delete(parser);
        reused.* = undefined;
    }

    /// The tree of `source` with `builtin` grammar; null: too large, no parser, the grammar
    /// does not load, or `stop` ended the parse. Caller must `ts.ts_tree_delete(tree)`.
    pub fn parse(
        reused: *ReusedParser,
        builtin: grammars.Builtin,
        source: []const u8,
        stop: ?Stop,
    ) ?*ts.Tree {
        if (source.len > SOURCE_BYTES_MAX) return null;
        const parser = reused.parser orelse made: {
            const made = ts.ts_parser_new() orelse return null;
            reused.parser = made;
            break :made made;
        };
        const lang = grammars.builtin_grammar(builtin).language;
        if (reused.language != lang) {
            reused.language = null;
            if (!ts.ts_parser_set_language(parser, lang)) return null;
            reused.language = lang;
        }
        // A parse that a stop ended keeps its state to resume; each file starts clean.
        ts.ts_parser_reset(parser);
        const s = stop orelse {
            return ts.ts_parser_parse_string(parser, null, source.ptr, @intCast(source.len));
        };
        var watch: ParseWatch = .{ .stop = s };
        var src = source;
        const input: ts.Input = .{
            .payload = @ptrCast(&src),
            .read = read_input,
            .encoding = .utf8,
            .decode = null,
        };
        return ts.ts_parser_parse_with_options(
            parser,
            null,
            input,
            .{ .payload = &watch, .progress_callback = ParseWatch.parse_progress },
        );
    }
};

/// Converts `Finder.Def` list into normalized `SymbolRow` slices.
pub fn extract_symbols(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    defs: []const Finder.Def,
) Allocator.Error![]const SymbolRow {
    var rows: std.ArrayList(SymbolRow) = .empty;
    for (defs) |def| {
        const sig = if (def.signature.len > 0) def.signature else line_text_at(source, def.first);
        try rows.append(arena, .{
            .path = path,
            .line = decl_line(source, def),
            .end_line = def.last,
            .name = def.name,
            .kind = def.kind,
            .enclosing = def.parent,
            .signature = sig,
            .text = sig,
        });
    }
    return rows.items;
}

/// Extracts normalized function/method call rows across all built-in code grammars.
pub fn extract_calls(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const CallRow {
    return extract_calls_filtered(arena, path, source, tree, defs, .{});
}

/// Extracts normalized function/method call rows, pushing `filter` into the AST walk.
pub fn extract_calls_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
) Allocator.Error![]const CallRow {
    var rows: std.ArrayList(CallRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);

    const nodes_limit = if (filter.active()) NODES_FILTERED_MAX else NODES_MAX;
    var visited: u32 = 0;
    walk: while (visited < nodes_limit and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        if (is_call_node(k)) {
            if (callee_of(node, k, source)) |callee| {
                if (filter.matches(callee)) {
                    const start_line = ts.ts_node_start_point(node).row + 1;
                    try rows.append(arena, .{
                        .path = path,
                        .line = start_line,
                        .callee = callee,
                        .enclosing = enclosing_name(defs, start_line),
                        .text = line_text_at_byte(source, ts.ts_node_start_byte(node)),
                    });
                }
            }
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts normalized string literal rows (`value` unquoted, `text` raw).
pub fn extract_strings(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const StringRow {
    var rows: std.ArrayList(StringRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);

    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        var descend = true;
        if (is_string_node(k)) {
            descend = false;
            const raw = ts.text(node, source);
            if (raw.len > 0) {
                const start_line = ts.ts_node_start_point(node).row + 1;
                try rows.append(arena, .{
                    .path = path,
                    .line = start_line,
                    .value = try unquote_string(arena, raw),
                    .enclosing = enclosing_name(defs, start_line),
                    .text = raw,
                });
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts normalized comment rows (`kind`: doc, block, line).
pub fn extract_comments(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const CommentRow {
    var rows: std.ArrayList(CommentRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);

    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        var descend = true;
        if (std.mem.find(u8, k, "comment") != null) {
            descend = false;
            const raw = std.mem.trim(u8, ts.text(node, source), " \t\r\n");
            if (raw.len > 0) {
                const start_line = ts.ts_node_start_point(node).row + 1;
                try rows.append(arena, .{
                    .path = path,
                    .line = start_line,
                    .text = raw,
                    .enclosing = enclosing_name(defs, start_line),
                    .kind = classify_comment(k, raw),
                });
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts normalized import / include / use / require rows across built-in grammars.
pub fn extract_imports(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    builtin: grammars.Builtin,
) Allocator.Error![]const ImportRow {
    var rows: std.ArrayList(ImportRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);

    var visited: u32 = 0;
    walk: while (visited < NODES_MAX and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        if (try extract_import_node(arena, path, source, node, k, builtin)) |row| {
            try rows.append(arena, row);
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts bounded imports across languages using Tree-sitter when a built-in grammar
/// is available and falling back to line-based extraction otherwise.
pub fn extract_imports_with_fallback(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    stop: ?Stop,
) Allocator.Error![]const ImportRow {
    const bounded = if (source.len > SOURCE_BYTES_MAX) source[0..SOURCE_BYTES_MAX] else source;
    const info = language_for_path(path);
    if (info.builtin) |builtin| {
        if (parse_tree_with_stop(builtin, bounded, stop)) |tree| {
            defer ts.ts_tree_delete(tree);
            return extract_imports(arena, path, bounded, tree, builtin);
        }
    }
    return fallback_extract_imports(arena, path, bounded);
}

/// Extracts normalized identifier reference rows across built-in code grammars.
pub fn extract_refs(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
) Allocator.Error![]const RefRow {
    return extract_refs_filtered(arena, path, source, tree, defs, .{});
}

/// Extracts normalized identifier reference rows, pushing `filter` into the AST walk.
pub fn extract_refs_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: *const ts.Tree,
    defs: []const Finder.Def,
    filter: NameFilter,
) Allocator.Error![]const RefRow {
    var rows: std.ArrayList(RefRow) = .empty;
    var cursor = ts.ts_tree_cursor_new(ts.ts_tree_root_node(tree));
    defer ts.ts_tree_cursor_delete(&cursor);

    const nodes_limit = if (filter.active()) NODES_FILTERED_MAX else NODES_MAX;
    var visited: u32 = 0;
    walk: while (visited < nodes_limit and rows.items.len < ROWS_PER_FILE_MAX) : (visited += 1) {
        const node = ts.ts_tree_cursor_current_node(&cursor);
        const k = ts.kind(node);
        var descend = true;
        if (std.mem.find(u8, k, "comment") != null or is_string_node(k)) {
            descend = false;
        } else if (ts.ts_node_child_count(node) == 0 and ts.ts_node_is_named(node)) {
            descend = false;
            if (is_identifier_kind(k)) {
                const name = ts.text(node, source);
                if (name.len > 0 and filter.matches(name)) {
                    const start_line = ts.ts_node_start_point(node).row + 1;
                    const kind: RefKind = classify_ref(node, defs, start_line, name);
                    try rows.append(arena, .{
                        .path = path,
                        .line = start_line,
                        .name = name,
                        .enclosing = enclosing_name(defs, start_line),
                        .kind = kind,
                        .text = line_text_at_byte(source, ts.ts_node_start_byte(node)),
                    });
                }
            }
        }
        if (descend and ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
        }
    }
    return rows.items;
}

/// Extracts Markdown headings, fenced code blocks, and links in one pass.
pub const MarkdownData = struct {
    headings: []const HeadingRow = &.{},
    code_blocks: []const CodeBlockRow = &.{},
    links: []const LinkRow = &.{},
};

pub fn extract_markdown(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error!MarkdownData {
    var headings: std.ArrayList(HeadingRow) = .empty;
    var code_blocks: std.ArrayList(CodeBlockRow) = .empty;
    var links: std.ArrayList(LinkRow) = .empty;

    // Heading stack by level (1..6) to compute `parent` and enclosing `heading`.
    var stack: [7][]const u8 = @splat("");
    var current_heading: []const u8 = "";

    var in_fence = false;
    var fence_char: u8 = 0;
    var fence_len: usize = 0;
    var fence_start_line: u32 = 0;
    var fence_lang: []const u8 = "";
    var fence_heading: []const u8 = "";
    var fence_body_start: usize = 0;

    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const raw_line = source[pos..nl];
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;

        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (in_fence) {
            if (is_closing_fence(trimmed, fence_char, fence_len)) {
                const body_end = if (pos > 0 and pos >= fence_body_start)
                    std.mem.trimEnd(u8, source[fence_body_start..pos], "\r\n")
                else
                    "";
                if (code_blocks.items.len < ROWS_PER_FILE_MAX) {
                    try code_blocks.append(arena, .{
                        .path = path,
                        .line = fence_start_line,
                        .end_line = line_num,
                        .lang = fence_lang,
                        .text = body_end,
                        .heading = fence_heading,
                    });
                }
                in_fence = false;
            }
            pos = next_pos;
            continue;
        }

        // Opening fenced code block (``` or ~~~)
        if (parse_opening_fence(trimmed)) |fence| {
            in_fence = true;
            fence_char = fence.char;
            fence_len = fence.len;
            fence_start_line = line_num;
            fence_lang = fence.lang;
            fence_heading = current_heading;
            fence_body_start = if (nl < source.len) nl + 1 else source.len;
            pos = next_pos;
            continue;
        }

        // ATX heading (# .. ######)
        if (parse_atx_heading(trimmed)) |h| {
            var parent: []const u8 = "";
            var lvl = h.level - 1;
            while (lvl >= 1) : (lvl -= 1) {
                if (stack[lvl].len > 0) {
                    parent = stack[lvl];
                    break;
                }
            }
            stack[h.level] = h.text;
            for (h.level + 1..7) |clear_lvl| stack[clear_lvl] = "";
            current_heading = h.text;
            if (headings.items.len < ROWS_PER_FILE_MAX) {
                try headings.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .level = h.level,
                    .text = h.text,
                    .parent = parent,
                });
            }
            try extract_inline_links(arena, &links, path, line_num, h.text, current_heading);
            pos = next_pos;
            continue;
        }

        // Inline links [text](target) and autolinks <https://...>
        try extract_inline_links(arena, &links, path, line_num, line, current_heading);
        pos = next_pos;
    }

    // Unclosed fence at EOF
    if (in_fence and code_blocks.items.len < ROWS_PER_FILE_MAX) {
        const body = if (fence_body_start <= source.len)
            std.mem.trimEnd(u8, source[fence_body_start..], "\r\n")
        else
            "";
        try code_blocks.append(arena, .{
            .path = path,
            .line = fence_start_line,
            .end_line = line_num,
            .lang = fence_lang,
            .text = body,
            .heading = fence_heading,
        });
    }

    return .{
        .headings = headings.items,
        .code_blocks = code_blocks.items,
        .links = links.items,
    };
}

/// Extracts normalized key-value `PairRow` entries across YAML, JSON, TOML, and Zig ZON.
pub fn extract_pairs(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    tree: ?*const ts.Tree,
    lang: LangInfo,
) Allocator.Error![]const PairRow {
    var rows: std.ArrayList(PairRow) = .empty;
    if (lang.is_zon) {
        var parser: ZonParser = .{ .source = source, .path = path };
        try parser.parse_root(arena, &rows);
        return rows.items;
    }
    const builtin = lang.builtin orelse return &.{};
    const t = tree orelse return &.{};
    switch (builtin) {
        .json => try extract_json_pairs(
            arena,
            &rows,
            path,
            source,
            ts.ts_tree_root_node(t),
            "",
            0,
        ),
        .yaml => try extract_yaml_pairs(
            arena,
            &rows,
            path,
            source,
            ts.ts_tree_root_node(t),
            "",
            0,
        ),
        .toml => try extract_toml_pairs(arena, &rows, path, source, ts.ts_tree_root_node(t)),
        else => {},
    }
    return rows.items;
}

// ---------------------------------------------------------------------------
// Pair extractors: JSON, YAML, TOML, Zig ZON
// ---------------------------------------------------------------------------

fn join_key_path(arena: Allocator, prefix: []const u8, key: []const u8) Allocator.Error![]const u8 {
    if (prefix.len == 0) return key;
    return std.fmt.allocPrint(arena, "{s}.{s}", .{ prefix, key });
}

const JSON_NODES = std.StaticStringMap(enum { pair }).initComptime(.{
    .{ "pair", .pair },
});

const JSON_VALUE_KINDS = std.StaticStringMap(PairKind).initComptime(.{
    .{ "string", .string },
    .{ "number", .number },
    .{ "true", .boolean },
    .{ "false", .boolean },
    .{ "null", .null },
    .{ "object", .object },
    .{ "array", .array },
});

fn extract_json_pairs(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    prefix: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth >= RECURSION_MAX or rows.items.len >= ROWS_PER_FILE_MAX) return;
    if (JSON_NODES.has(ts.kind(node))) {
        const key_node = ts.ts_node_child_by_field_name(node, "key", 3);
        const val_node = ts.ts_node_child_by_field_name(node, "value", 5);
        if (!ts.ts_node_is_null(key_node) and !ts.ts_node_is_null(val_node)) {
            const key = try unquote_string(arena, ts.text(key_node, source));
            const key_path = try join_key_path(arena, prefix, key);
            const val_kind = JSON_VALUE_KINDS.get(ts.kind(val_node)) orelse .string;
            const val_text = if (val_kind == .string)
                try unquote_string(arena, ts.text(val_node, source))
            else
                std.mem.trim(u8, ts.text(val_node, source), " \t\r\n");
            try rows.append(arena, .{
                .path = path,
                .line = ts.ts_node_start_point(node).row + 1,
                .key = key,
                .key_path = key_path,
                .value = val_text,
                .kind = val_kind,
            });
            if (val_kind == .object or val_kind == .array) {
                try extract_json_pairs(arena, rows, path, source, val_node, key_path, depth + 1);
            }
            return;
        }
    }
    const count = ts.ts_node_named_child_count(node);
    for (0..count) |i| {
        const child = ts.ts_node_named_child(node, @intCast(i));
        try extract_json_pairs(arena, rows, path, source, child, prefix, depth + 1);
    }
}

const YamlNode = enum {
    pair,
    wrapper,
    object,
    array,
    quoted,
    plain,
};

const YAML_NODES = std.StaticStringMap(YamlNode).initComptime(.{
    .{ "block_mapping_pair", .pair },
    .{ "flow_pair", .pair },
    .{ "block_node", .wrapper },
    .{ "flow_node", .wrapper },
    .{ "block_mapping", .object },
    .{ "flow_mapping", .object },
    .{ "block_sequence", .array },
    .{ "flow_sequence", .array },
    .{ "double_quote_scalar", .quoted },
    .{ "single_quote_scalar", .quoted },
    .{ "block_scalar", .quoted },
    .{ "plain_scalar", .plain },
});

fn extract_yaml_pairs(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    prefix: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth >= RECURSION_MAX or rows.items.len >= ROWS_PER_FILE_MAX) return;
    if (YAML_NODES.get(ts.kind(node)) == .pair) {
        const key_node = ts.ts_node_child_by_field_name(node, "key", 3);
        const val_node = ts.ts_node_child_by_field_name(node, "value", 5);
        if (!ts.ts_node_is_null(key_node)) {
            const raw_key = std.mem.trim(u8, ts.text(key_node, source), " \t\r\n");
            const key = try unquote_string(arena, raw_key);
            const key_path = try join_key_path(arena, prefix, key);
            if (!ts.ts_node_is_null(val_node)) {
                const unwrapped = unwrap_yaml_value(val_node);
                const val_kind = classify_yaml_value(
                    ts.kind(unwrapped),
                    ts.text(unwrapped, source),
                );
                const raw_val = std.mem.trim(u8, ts.text(unwrapped, source), " \t\r\n");
                const val_text = if (val_kind == .string)
                    try unquote_string(arena, raw_val)
                else
                    raw_val;
                try rows.append(arena, .{
                    .path = path,
                    .line = ts.ts_node_start_point(node).row + 1,
                    .key = key,
                    .key_path = key_path,
                    .value = val_text,
                    .kind = val_kind,
                });
                if (val_kind == .object or val_kind == .array) {
                    try extract_yaml_pairs(
                        arena,
                        rows,
                        path,
                        source,
                        val_node,
                        key_path,
                        depth + 1,
                    );
                }
            } else {
                try rows.append(arena, .{
                    .path = path,
                    .line = ts.ts_node_start_point(node).row + 1,
                    .key = key,
                    .key_path = key_path,
                    .value = "",
                    .kind = .null,
                });
            }
            return;
        }
    }
    const count = ts.ts_node_named_child_count(node);
    for (0..count) |i| {
        const child = ts.ts_node_named_child(node, @intCast(i));
        try extract_yaml_pairs(arena, rows, path, source, child, prefix, depth + 1);
    }
}

fn unwrap_yaml_value(node: ts.Node) ts.Node {
    var cur = node;
    var depth: u32 = 0;
    while (depth < 6) : (depth += 1) {
        if (YAML_NODES.get(ts.kind(cur)) == .wrapper) {
            if (ts.ts_node_named_child_count(cur) > 0) {
                cur = ts.ts_node_named_child(cur, 0);
                continue;
            }
        }
        break;
    }
    return cur;
}

fn classify_yaml_value(kind: []const u8, text: []const u8) PairKind {
    if (YAML_NODES.get(kind)) |yn| switch (yn) {
        .object => return .object,
        .array => return .array,
        .quoted => return .string,
        .plain, .pair, .wrapper => {},
    };
    return classify_scalar_text(std.mem.trim(u8, text, " \t\r\n"));
}

const TomlNode = enum { table, key, pair, inline_table };

const TOML_NODES = std.StaticStringMap(TomlNode).initComptime(.{
    .{ "table", .table },
    .{ "table_array_element", .table },
    .{ "bare_key", .key },
    .{ "quoted_key", .key },
    .{ "dotted_key", .key },
    .{ "pair", .pair },
    .{ "inline_table", .inline_table },
});

const TOML_VALUE_KINDS = std.StaticStringMap(PairKind).initComptime(.{
    .{ "string", .string },
    .{ "integer", .number },
    .{ "float", .number },
    .{ "boolean", .boolean },
    .{ "inline_table", .object },
    .{ "array", .array },
});

fn extract_toml_pairs(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    root: ts.Node,
) Allocator.Error!void {
    const count = ts.ts_node_named_child_count(root);
    for (0..count) |i| {
        if (rows.items.len >= ROWS_PER_FILE_MAX) return;
        const child = ts.ts_node_named_child(root, @intCast(i));
        switch (TOML_NODES.get(ts.kind(child)) orelse continue) {
            .table => {
                var table_prefix: []const u8 = "";
                const sub_count = ts.ts_node_named_child_count(child);
                for (0..sub_count) |j| {
                    const sub = ts.ts_node_named_child(child, @intCast(j));
                    switch (TOML_NODES.get(ts.kind(sub)) orelse continue) {
                        .key => {
                            table_prefix = std.mem.trim(u8, ts.text(sub, source), " \t\r\n");
                        },
                        .pair => try emit_toml_pair(
                            arena,
                            rows,
                            path,
                            source,
                            sub,
                            table_prefix,
                            0,
                        ),
                        else => {},
                    }
                }
            },
            .pair => try emit_toml_pair(arena, rows, path, source, child, "", 0),
            else => {},
        }
    }
}

fn emit_toml_pair(
    arena: Allocator,
    rows: *std.ArrayList(PairRow),
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    prefix: []const u8,
    depth: u32,
) Allocator.Error!void {
    if (depth >= RECURSION_MAX or rows.items.len >= ROWS_PER_FILE_MAX) return;
    if (ts.ts_node_named_child_count(node) < 2) return;
    const key_node = ts.ts_node_named_child(node, 0);
    const val_node = ts.ts_node_named_child(node, 1);
    const raw_key = std.mem.trim(u8, ts.text(key_node, source), " \t\r\n");
    const key = try unquote_string(arena, raw_key);
    const key_path = try join_key_path(arena, prefix, key);
    const vk = ts.kind(val_node);
    const val_kind = TOML_VALUE_KINDS.get(vk) orelse .string;
    const raw_val = std.mem.trim(u8, ts.text(val_node, source), " \t\r\n");
    const val_text = if (val_kind == .string) try unquote_string(arena, raw_val) else raw_val;
    try rows.append(arena, .{
        .path = path,
        .line = ts.ts_node_start_point(node).row + 1,
        .key = key,
        .key_path = key_path,
        .value = val_text,
        .kind = val_kind,
    });
    if (TOML_NODES.get(vk) == .inline_table) {
        const sub_count = ts.ts_node_named_child_count(val_node);
        for (0..sub_count) |i| {
            const sub = ts.ts_node_named_child(val_node, @intCast(i));
            if (TOML_NODES.get(ts.kind(sub)) == .pair) {
                try emit_toml_pair(arena, rows, path, source, sub, key_path, depth + 1);
            }
        }
    }
}

const ZonParser = struct {
    source: []const u8,
    path: []const u8,
    pos: usize = 0,
    line: u32 = 1,

    fn skip_ws(self: *ZonParser) void {
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '\n') {
                self.line += 1;
                self.pos += 1;
            } else if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
            } else if (c == '/' and self.pos + 1 < self.source.len and
                self.source[self.pos + 1] == '/')
            {
                while (self.pos < self.source.len and self.source[self.pos] != '\n') self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn parse_root(
        self: *ZonParser,
        arena: Allocator,
        rows: *std.ArrayList(PairRow),
    ) Allocator.Error!void {
        self.skip_ws();
        if (self.pos + 1 < self.source.len and
            self.source[self.pos] == '.' and self.source[self.pos + 1] == '{')
        {
            self.pos += 2;
            try self.parse_struct_body(arena, rows, "", 0);
        }
    }

    fn parse_struct_body(
        self: *ZonParser,
        arena: Allocator,
        rows: *std.ArrayList(PairRow),
        prefix: []const u8,
        depth: u32,
    ) Allocator.Error!void {
        if (depth > 32) return;
        while (self.pos < self.source.len and rows.items.len < ROWS_PER_FILE_MAX) {
            self.skip_ws();
            if (self.pos >= self.source.len) return;
            if (self.source[self.pos] == '}') {
                self.pos += 1;
                return;
            }
            if (self.source[self.pos] == ',') {
                self.pos += 1;
                continue;
            }
            if (self.source[self.pos] == '.') {
                const saved_pos = self.pos;
                const saved_line = self.line;
                self.pos += 1;
                self.skip_ws();
                const key = try self.parse_key(arena);
                self.skip_ws();
                if (self.pos < self.source.len and self.source[self.pos] == '=') {
                    self.pos += 1;
                    self.skip_ws();
                    const key_path = try join_key_path(arena, prefix, key);
                    const val = try self.parse_value(arena, rows, key_path, depth + 1);
                    try rows.append(arena, .{
                        .path = self.path,
                        .line = saved_line,
                        .key = key,
                        .key_path = key_path,
                        .value = val.text,
                        .kind = val.kind,
                    });
                    continue;
                }
                self.pos = saved_pos;
                self.line = saved_line;
            }
            // Positional element (tuple/array item) — skip value
            _ = try self.parse_value(arena, rows, prefix, depth + 1);
        }
    }

    fn parse_key(self: *ZonParser, arena: Allocator) Allocator.Error![]const u8 {
        if (self.pos + 1 < self.source.len and
            self.source[self.pos] == '@' and self.source[self.pos + 1] == '"')
        {
            self.pos += 1;
            const raw = self.scan_quoted();
            return unquote_string(arena, raw);
        }
        const start = self.pos;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (std.ascii.isAlphanumeric(c) or c == '_') {
                self.pos += 1;
            } else {
                break;
            }
        }
        return self.source[start..self.pos];
    }

    const ParsedVal = struct { text: []const u8, kind: PairKind };

    fn parse_value(
        self: *ZonParser,
        arena: Allocator,
        rows: *std.ArrayList(PairRow),
        key_path: []const u8,
        depth: u32,
    ) Allocator.Error!ParsedVal {
        self.skip_ws();
        if (self.pos >= self.source.len) return .{ .text = "", .kind = .null };
        // Nested struct/array `.{ ... }`
        if (self.pos + 1 < self.source.len and
            self.source[self.pos] == '.' and self.source[self.pos + 1] == '{')
        {
            const start = self.pos;
            self.pos += 2;
            const before = rows.items.len;
            try self.parse_struct_body(arena, rows, key_path, depth);
            const raw = self.source[start..self.pos];
            const kind: PairKind = if (rows.items.len > before) .object else .array;
            return .{ .text = raw, .kind = kind };
        }
        // Quoted string
        if (self.source[self.pos] == '"') {
            const raw = self.scan_quoted();
            return .{ .text = try unquote_string(arena, raw), .kind = .string };
        }
        // Scalar token (number, bool, null, enum literal `.foo`)
        const start = self.pos;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == ',' or c == '}' or c == '\n' or c == '\r') break;
            if (c == '/' and self.pos + 1 < self.source.len and
                self.source[self.pos + 1] == '/') break;
            self.pos += 1;
        }
        const raw = std.mem.trim(u8, self.source[start..self.pos], " \t");
        return .{ .text = raw, .kind = classify_scalar_text(raw) };
    }

    fn scan_quoted(self: *ZonParser) []const u8 {
        const start = self.pos;
        if (self.pos >= self.source.len or self.source[self.pos] != '"') return "";
        self.pos += 1;
        while (self.pos < self.source.len) {
            const c = self.source[self.pos];
            if (c == '\\' and self.pos + 1 < self.source.len) {
                self.pos += 2;
                continue;
            }
            if (c == '\n') self.line += 1;
            self.pos += 1;
            if (c == '"') break;
        }
        return self.source[start..self.pos];
    }
};

const SCALAR_LITERALS = std.StaticStringMap(PairKind).initComptime(.{
    .{ "null", .null },
    .{ "~", .null },
    .{ "true", .boolean },
    .{ "false", .boolean },
});

fn classify_scalar_text(text: []const u8) PairKind {
    if (text.len == 0) return .null;
    if (SCALAR_LITERALS.get(text)) |k| return k;
    if (is_number_text(text)) return .number;
    return .string;
}

fn is_number_text(s: []const u8) bool {
    if (s.len == 0) return false;
    var i: usize = 0;
    if (s[0] == '-' or s[0] == '+') i = 1;
    if (i >= s.len) return false;
    var has_digit = false;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (std.ascii.isDigit(c)) {
            has_digit = true;
        } else if (c == '.' or c == '_' or c == 'e' or c == 'E' or
            c == '+' or c == '-' or c == 'x' or c == 'X')
        {
            continue;
        } else {
            return false;
        }
    }
    return has_digit;
}

// ---------------------------------------------------------------------------
// Markdown helpers
// ---------------------------------------------------------------------------

const FenceOpen = struct { char: u8, len: usize, lang: []const u8 };

fn parse_opening_fence(trimmed: []const u8) ?FenceOpen {
    if (trimmed.len < 3) return null;
    const ch = trimmed[0];
    if (ch != '`' and ch != '~') return null;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == ch) n += 1;
    if (n < 3) return null;
    const rest = std.mem.trim(u8, trimmed[n..], " \t");
    // Backtick fence info string cannot contain backticks.
    if (ch == '`' and std.mem.findScalar(u8, rest, '`') != null) return null;
    // Language is the first whitespace-delimited token of the info string.
    const lang_end = std.mem.findAny(u8, rest, " \t") orelse rest.len;
    return .{ .char = ch, .len = n, .lang = rest[0..lang_end] };
}

fn is_closing_fence(trimmed: []const u8, char: u8, min_len: usize) bool {
    if (trimmed.len < min_len or trimmed[0] != char) return false;
    var n: usize = 0;
    while (n < trimmed.len and trimmed[n] == char) n += 1;
    if (n < min_len) return false;
    return std.mem.trim(u8, trimmed[n..], " \t").len == 0;
}

const AtxHeading = struct { level: u32, text: []const u8 };

fn parse_atx_heading(trimmed: []const u8) ?AtxHeading {
    if (trimmed.len == 0 or trimmed[0] != '#') return null;
    var lvl: u32 = 0;
    while (lvl < trimmed.len and lvl < 7 and trimmed[lvl] == '#') lvl += 1;
    if (lvl == 0 or lvl > 6) return null;
    if (lvl < trimmed.len and trimmed[lvl] != ' ' and trimmed[lvl] != '\t') return null;
    var text = std.mem.trim(u8, trimmed[lvl..], " \t");
    text = std.mem.trimEnd(u8, text, "#");
    text = std.mem.trimEnd(u8, text, " \t");
    return .{ .level = lvl, .text = text };
}

fn extract_inline_links(
    arena: Allocator,
    links: *std.ArrayList(LinkRow),
    path: []const u8,
    line_num: u32,
    line: []const u8,
    heading: []const u8,
) Allocator.Error!void {
    var i: usize = 0;
    while (i < line.len and links.items.len < ROWS_PER_FILE_MAX) {
        if (line[i] == '[') {
            if (std.mem.findScalarPos(u8, line, i + 1, ']')) |close_b| {
                if (close_b + 1 < line.len and line[close_b + 1] == '(') {
                    if (std.mem.findScalarPos(u8, line, close_b + 2, ')')) |close_p| {
                        const label = line[i + 1 .. close_b];
                        const raw_target = std.mem.trim(u8, line[close_b + 2 .. close_p], " \t");
                        const target_end = std.mem.findAny(
                            u8,
                            raw_target,
                            " \t",
                        ) orelse raw_target.len;
                        const target = raw_target[0..target_end];
                        if (target.len > 0 and links.items.len < ROWS_PER_FILE_MAX) {
                            try links.append(arena, .{
                                .path = path,
                                .line = line_num,
                                .text = label,
                                .target = target,
                                .heading = heading,
                            });
                        }
                        i = close_p + 1;
                        continue;
                    }
                }
            }
        } else if (line[i] == '<') {
            if (std.mem.findScalarPos(u8, line, i + 1, '>')) |close_a| {
                const inside = line[i + 1 .. close_a];
                if (std.mem.startsWith(u8, inside, "http://") or
                    std.mem.startsWith(u8, inside, "https://"))
                {
                    if (links.items.len < ROWS_PER_FILE_MAX) {
                        try links.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .text = inside,
                            .target = inside,
                            .heading = heading,
                        });
                    }
                    i = close_a + 1;
                    continue;
                }
            }
        }
        i += 1;
    }
}

// ---------------------------------------------------------------------------
// Code AST classification helpers
// ---------------------------------------------------------------------------

const CallNodeKind = enum { call, new_expr };

const CALL_NODE_KINDS = std.StaticStringMap(CallNodeKind).initComptime(.{
    .{ "call_expression", .call },
    .{ "call", .call },
    .{ "function_call", .call },
    .{ "method_invocation", .call },
    .{ "invocation_expression", .call },
    .{ "function_call_expression", .call },
    .{ "member_call_expression", .call },
    .{ "scoped_call_expression", .call },
    .{ "macro_invocation", .call },
    .{ "new_expression", .new_expr },
});

fn is_call_node(kind: []const u8) bool {
    return CALL_NODE_KINDS.has(kind);
}

fn callee_of(node: ts.Node, kind: []const u8, source: []const u8) ?[]const u8 {
    const fields = [_][]const u8{ "function", "method", "name", "macro", "constructor" };
    for (fields) |f| {
        const child = ts.ts_node_child_by_field_name(node, f.ptr, @intCast(f.len));
        if (!ts.ts_node_is_null(child)) {
            const text = std.mem.trim(u8, ts.text(child, source), " \t\r\n");
            if (text.len > 0) return text;
        }
    }
    if (ts.ts_node_named_child_count(node) > 0) {
        const first = ts.ts_node_named_child(node, 0);
        const text = std.mem.trim(u8, ts.text(first, source), " \t\r\n");
        if (text.len > 0 and CALL_NODE_KINDS.get(kind) != .new_expr) return text;
    }
    return null;
}

const STRING_NODE_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "string", {} },
    .{ "string_literal", {} },
    .{ "multiline_string_literal", {} },
    .{ "interpreted_string_literal", {} },
    .{ "raw_string_literal", {} },
    .{ "template_string", {} },
    .{ "raw_string", {} },
    .{ "quoted_string", {} },
});

fn is_string_node(kind: []const u8) bool {
    return STRING_NODE_KINDS.has(kind);
}

pub fn unquote_string(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (raw.len == 0) return "";
    // Zig multiline string (`\\...`)
    if (std.mem.startsWith(u8, raw, "\\\\")) {
        var out: std.ArrayList(u8) = .empty;
        var it = std.mem.splitScalar(u8, raw, '\n');
        var first = true;
        while (it.next()) |line| {
            if (!first) try out.append(arena, '\n');
            first = false;
            const trimmed = std.mem.trimStart(u8, line, " \t");
            const body = if (std.mem.startsWith(u8, trimmed, "\\\\")) trimmed[2..] else trimmed;
            try out.appendSlice(arena, std.mem.trimEnd(u8, body, "\r"));
        }
        return out.items;
    }
    // Python triple-quoted strings
    if (raw.len >= 6 and
        ((std.mem.startsWith(u8, raw, "\"\"\"") and std.mem.endsWith(u8, raw, "\"\"\"")) or
            (std.mem.startsWith(u8, raw, "'''") and std.mem.endsWith(u8, raw, "'''"))))
    {
        return raw[3 .. raw.len - 3];
    }
    // Rust raw strings: r"...", r#"..."#
    if (raw.len >= 3 and raw[0] == 'r' and (raw[1] == '"' or raw[1] == '#')) {
        var hashes: usize = 0;
        while (1 + hashes < raw.len and raw[1 + hashes] == '#') hashes += 1;
        const start = 1 + hashes;
        if (start < raw.len and raw[start] == '"' and raw.len >= start + 2 + hashes) {
            return raw[start + 1 .. raw.len - 1 - hashes];
        }
    }
    // Standard single/double/backtick quotes
    if (raw.len >= 2) {
        const first = raw[0];
        const last = raw[raw.len - 1];
        if ((first == '"' and last == '"') or
            (first == '\'' and last == '\'') or
            (first == '`' and last == '`'))
        {
            return raw[1 .. raw.len - 1];
        }
    }
    return raw;
}

fn classify_comment(kind: []const u8, text: []const u8) CommentKind {
    if (std.mem.find(u8, kind, "doc") != null) return .doc;
    if (std.mem.startsWith(u8, text, "///") or
        std.mem.startsWith(u8, text, "//!") or
        std.mem.startsWith(u8, text, "/**") or
        std.mem.startsWith(u8, text, "/*!") or
        std.mem.startsWith(u8, text, "---"))
    {
        return .doc;
    }
    if (std.mem.find(u8, kind, "block") != null or
        std.mem.startsWith(u8, text, "/*") or
        std.mem.startsWith(u8, text, "--[[") or
        std.mem.startsWith(u8, text, "<!--"))
    {
        return .block;
    }
    return .line;
}

fn extract_import_node(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    node: ts.Node,
    kind: []const u8,
    builtin: grammars.Builtin,
) Allocator.Error!?ImportRow {
    const start_line = ts.ts_node_start_point(node).row + 1;
    const line_txt = line_text_at_byte(source, ts.ts_node_start_byte(node));
    const ImportNodeKind = enum {
        builtin_function,
        import_spec,
        use_declaration,
        import_statement,
        export_statement,
        call_expression,
        import_from_statement,
        preproc_include,
        function_call,
        import_declaration,
        using_directive,
        namespace_use_declaration,
        call,
    };
    const import_kind = std.meta.stringToEnum(ImportNodeKind, kind) orelse return null;
    const RequireCallee = enum { require, require_relative };
    switch (builtin) {
        .zig => {
            if (import_kind != .builtin_function) return null;
            const raw = ts.text(node, source);
            if (!std.mem.startsWith(u8, raw, "@import")) return null;
            const target = try first_string_child(arena, node, source) orelse return null;
            const alias = zig_import_alias(node, source);
            return .{
                .path = path,
                .line = start_line,
                .target = target,
                .alias = alias,
                .text = line_txt,
                .kind = .zig_import,
            };
        },
        .go => {
            if (import_kind != .import_spec) return null;
            const path_node = ts.ts_node_child_by_field_name(node, "path", 4);
            if (ts.ts_node_is_null(path_node)) return null;
            const name_node = ts.ts_node_child_by_field_name(node, "name", 4);
            return .{
                .path = path,
                .line = start_line,
                .target = try unquote_string(arena, ts.text(path_node, source)),
                .alias = if (!ts.ts_node_is_null(name_node)) ts.text(name_node, source) else "",
                .text = line_txt,
                .kind = .import,
            };
        },
        .rust => {
            if (import_kind != .use_declaration) return null;
            const arg = ts.ts_node_child_by_field_name(node, "argument", 8);
            const raw = if (!ts.ts_node_is_null(arg))
                ts.text(arg, source)
            else
                ts.text(node, source);
            return .{
                .path = path,
                .line = start_line,
                .target = std.mem.trim(u8, raw, " \t\r\n;"),
                .alias = "",
                .text = line_txt,
                .kind = .use,
            };
        },
        .python => {
            if (import_kind == .import_statement) {
                const name_n = ts.ts_node_child_by_field_name(node, "name", 4);
                const raw = if (!ts.ts_node_is_null(name_n))
                    ts.text(name_n, source)
                else
                    ts.text(node, source);
                return .{
                    .path = path,
                    .line = start_line,
                    .target = std.mem.trim(u8, raw, " \t\r\n"),
                    .alias = "",
                    .text = line_txt,
                    .kind = .import,
                };
            }
            if (import_kind == .import_from_statement) {
                const mod = ts.ts_node_child_by_field_name(node, "module_name", 11);
                const raw = if (!ts.ts_node_is_null(mod))
                    ts.text(mod, source)
                else
                    ts.text(node, source);
                return .{
                    .path = path,
                    .line = start_line,
                    .target = std.mem.trim(u8, raw, " \t\r\n"),
                    .alias = "",
                    .text = line_txt,
                    .kind = .import,
                };
            }
            return null;
        },
        .javascript, .typescript, .tsx => {
            if (import_kind == .import_statement or import_kind == .export_statement) {
                const src_n = ts.ts_node_child_by_field_name(node, "source", 6);
                if (ts.ts_node_is_null(src_n)) return null;
                return .{
                    .path = path,
                    .line = start_line,
                    .target = try unquote_string(arena, ts.text(src_n, source)),
                    .alias = "",
                    .text = line_txt,
                    .kind = if (import_kind == .export_statement) .export_from else .import,
                };
            }
            if (import_kind == .call_expression) {
                const callee = callee_of(node, kind, source) orelse return null;
                if (std.meta.stringToEnum(RequireCallee, callee) != .require) return null;
                const target = try first_string_child(arena, node, source) orelse return null;
                return .{
                    .path = path,
                    .line = start_line,
                    .target = target,
                    .alias = "",
                    .text = line_txt,
                    .kind = .require,
                };
            }
            return null;
        },
        .c, .cpp => {
            if (import_kind != .preproc_include) return null;
            const path_n = ts.ts_node_child_by_field_name(node, "path", 4);
            if (ts.ts_node_is_null(path_n)) return null;
            const raw = std.mem.trim(u8, ts.text(path_n, source), " \t\"<>");
            return .{
                .path = path,
                .line = start_line,
                .target = raw,
                .alias = "",
                .text = line_txt,
                .kind = .include,
            };
        },
        .lua => {
            if (import_kind != .function_call) return null;
            const callee = callee_of(node, kind, source) orelse return null;
            if (std.meta.stringToEnum(RequireCallee, callee) != .require) return null;
            const target = try first_string_child(arena, node, source) orelse return null;
            return .{
                .path = path,
                .line = start_line,
                .target = target,
                .alias = "",
                .text = line_txt,
                .kind = .require,
            };
        },
        .java => {
            if (import_kind != .import_declaration) return null;
            return .{
                .path = path,
                .line = start_line,
                .target = std.mem.trim(u8, ts.text(node, source), " \t\r\n;"),
                .alias = "",
                .text = line_txt,
                .kind = .import,
            };
        },
        .csharp => {
            if (import_kind != .using_directive) return null;
            return .{
                .path = path,
                .line = start_line,
                .target = std.mem.trim(u8, ts.text(node, source), " \t\r\n;"),
                .alias = "",
                .text = line_txt,
                .kind = .using,
            };
        },
        .php => {
            if (import_kind != .namespace_use_declaration) return null;
            return .{
                .path = path,
                .line = start_line,
                .target = std.mem.trim(u8, ts.text(node, source), " \t\r\n;"),
                .alias = "",
                .text = line_txt,
                .kind = .use,
            };
        },
        .ruby => {
            if (import_kind != .call) return null;
            const callee = callee_of(node, kind, source) orelse return null;
            if (std.meta.stringToEnum(RequireCallee, callee) == null) return null;
            const target = try first_string_child(arena, node, source) orelse return null;
            return .{
                .path = path,
                .line = start_line,
                .target = target,
                .alias = "",
                .text = line_txt,
                .kind = .require,
            };
        },
        else => return null,
    }
}

fn first_string_child(
    arena: Allocator,
    node: ts.Node,
    source: []const u8,
) Allocator.Error!?[]const u8 {
    var cursor = ts.ts_tree_cursor_new(node);
    defer ts.ts_tree_cursor_delete(&cursor);
    var visited: u32 = 0;
    walk: while (visited < 64) : (visited += 1) {
        const cur = ts.ts_tree_cursor_current_node(&cursor);
        if (is_string_node(ts.kind(cur))) {
            return try unquote_string(arena, ts.text(cur, source));
        }
        if (ts.ts_tree_cursor_goto_first_child(&cursor)) continue;
        while (!ts.ts_tree_cursor_goto_next_sibling(&cursor)) {
            if (!ts.ts_tree_cursor_goto_parent(&cursor)) break :walk;
            if (ts.ts_node_eq(ts.ts_tree_cursor_current_node(&cursor), node)) break :walk;
        }
    }
    return null;
}

const ZIG_ALIAS_NODES = std.StaticStringMap(enum {
    variable_declaration,
    identifier,
}).initComptime(.{
    .{ "variable_declaration", .variable_declaration },
    .{ "identifier", .identifier },
});

fn zig_import_alias(node: ts.Node, source: []const u8) []const u8 {
    var cur = ts.ts_node_parent(node);
    var depth: u32 = 0;
    while (!ts.ts_node_is_null(cur) and depth < 4) : (depth += 1) {
        if (ZIG_ALIAS_NODES.get(ts.kind(cur)) == .variable_declaration) {
            const count = ts.ts_node_named_child_count(cur);
            for (0..count) |i| {
                const ch = ts.ts_node_named_child(cur, @intCast(i));
                if (ZIG_ALIAS_NODES.get(ts.kind(ch)) == .identifier) {
                    return ts.text(ch, source);
                }
            }
            return "";
        }
        cur = ts.ts_node_parent(cur);
    }
    return "";
}

const IDENT_NODE_KINDS = std.StaticStringMap(void).initComptime(.{
    .{ "identifier", {} },
    .{ "type_identifier", {} },
    .{ "field_identifier", {} },
    .{ "property_identifier", {} },
    .{ "constant", {} },
    .{ "shorthand_field_identifier", {} },
});

fn is_identifier_kind(kind: []const u8) bool {
    return IDENT_NODE_KINDS.has(kind);
}

fn classify_ref(node: ts.Node, defs: []const Finder.Def, line: u32, name: []const u8) RefKind {
    for (defs) |def| {
        if (def.first == line and std.mem.eql(u8, def.name, name)) return .definition;
    }
    const parent = ts.ts_node_parent(node);
    if (!ts.ts_node_is_null(parent)) {
        const pk = ts.kind(parent);
        if (is_call_node(pk)) {
            const fn_n = ts.ts_node_child_by_field_name(parent, "function", 8);
            if (!ts.ts_node_is_null(fn_n) and ts.ts_node_eq(fn_n, node)) return .call;
            if (ts.ts_node_named_child_count(parent) > 0 and
                ts.ts_node_eq(ts.ts_node_named_child(parent, 0), node)) return .call;
        }
        const gp = ts.ts_node_parent(parent);
        if (!ts.ts_node_is_null(gp) and is_call_node(ts.kind(gp))) {
            const fn_n = ts.ts_node_child_by_field_name(gp, "function", 8);
            if (!ts.ts_node_is_null(fn_n) and ts.ts_node_eq(fn_n, parent)) return .call;
        }
    }
    return .use;
}

fn enclosing_name(defs: []const Finder.Def, line: u32) []const u8 {
    var best: []const u8 = "";
    var best_span: u32 = std.math.maxInt(u32);
    for (defs) |def| {
        if (def.first <= line and line <= def.last) {
            const span = def.last - def.first;
            if (span <= best_span) {
                best_span = span;
                best = def.name;
            }
        }
    }
    return best;
}

fn line_text_at_byte(source: []const u8, byte: u32) []const u8 {
    if (byte >= source.len) return "";
    var start: usize = byte;
    while (start > 0 and source[start - 1] != '\n') start -= 1;
    var end: usize = byte;
    while (end < source.len and source[end] != '\n') end += 1;
    return std.mem.trim(u8, source[start..end], " \t\r");
}

/// Lines after the first line of a definition that `decl_line` reads for the name.
const DECL_SCAN_LINES_MAX: u32 = 16;

/// The line of a definition that holds its name: the first line from `def.first` (which may
/// be an attribute or decorator line) that holds the name as a word; `def.first` if none
/// does within `DECL_SCAN_LINES_MAX` lines.
fn decl_line(source: []const u8, def: Finder.Def) u32 {
    if (def.name.len == 0) return def.first;
    const last = @min(def.last, def.first +| DECL_SCAN_LINES_MAX);
    var line = def.first;
    while (line <= last) : (line += 1) {
        if (has_word(line_text_at(source, line), def.name)) return line;
    }
    return def.first;
}

fn has_word(text: []const u8, word: []const u8) bool {
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, word)) |at| {
        const end = at + word.len;
        const start_ok = at == 0 or !is_word_byte(text[at - 1]);
        const end_ok = end == text.len or !is_word_byte(text[end]);
        if (start_ok and end_ok) return true;
        from = at + 1;
    }
    return false;
}

fn is_word_byte(byte: u8) bool {
    return std.ascii.isAlphanumeric(byte) or byte == '_';
}

fn line_text_at(source: []const u8, target_line: u32) []const u8 {
    if (target_line == 0) return "";
    var line_num: u32 = 1;
    var pos: usize = 0;
    while (pos <= source.len) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        if (line_num == target_line) {
            return std.mem.trim(u8, source[pos..nl], " \t\r");
        }
        if (nl >= source.len) break;
        pos = nl + 1;
        line_num += 1;
    }
    return "";
}

// ---------------------------------------------------------------------------
// Grammar-less / parse-fallback extractors (never fail when Tree-sitter is absent)
// ---------------------------------------------------------------------------

pub fn fallback_extract_symbols(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const SymbolRow {
    var rows: std.ArrayList(SymbolRow) = .empty;
    if (line_finder.syntax_of(path)) |syn| {
        const defs = try line_finder.defs(arena, syn, source);
        if (defs.len > 0) return extract_symbols(arena, path, source, defs);
    }
    const guessed = try line_finder.guess_defs(arena, source);
    if (guessed.len > 0) return extract_symbols(arena, path, source, guessed);
    // Generic line heuristic for grammar-less languages (e.g. Swift, Kotlin, custom DSLs)
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (generic_def_name(line)) |def| {
            try rows.append(arena, .{
                .path = path,
                .line = line_num,
                .end_line = line_num,
                .name = def.name,
                .kind = def.kind,
                .enclosing = "",
                .signature = line,
                .text = line,
            });
        }
        pos = next_pos;
    }
    return rows.items;
}

const GenericDef = struct { kind: Finder.DefKind, name: []const u8 };

fn generic_def_name(line: []const u8) ?GenericDef {
    const prefixes = [_]struct { kw: []const u8, kind: Finder.DefKind }{
        .{ .kw = "public func ", .kind = .function },
        .{ .kw = "private func ", .kind = .function },
        .{ .kw = "func ", .kind = .function },
        .{ .kw = "fun ", .kind = .function },
        .{ .kw = "fn ", .kind = .function },
        .{ .kw = "def ", .kind = .function },
        .{ .kw = "class ", .kind = .type },
        .{ .kw = "struct ", .kind = .type },
        .{ .kw = "enum ", .kind = .type },
        .{ .kw = "protocol ", .kind = .type },
        .{ .kw = "interface ", .kind = .type },
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, line, p.kw)) {
            const rest = std.mem.trimStart(u8, line[p.kw.len..], " \t");
            var end: usize = 0;
            while (end < rest.len and
                (std.ascii.isAlphanumeric(rest[end]) or rest[end] == '_')) end += 1;
            if (end > 0) return .{ .kind = p.kind, .name = rest[0..end] };
        }
    }
    return null;
}

pub fn fallback_extract_calls(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const CallRow {
    return fallback_extract_calls_filtered(arena, path, source, .{});
}

pub fn fallback_extract_calls_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
) Allocator.Error![]const CallRow {
    var rows: std.ArrayList(CallRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (!std.mem.startsWith(u8, line, "//") and !std.mem.startsWith(u8, line, "#")) {
            var i: usize = 0;
            while (i < line.len and rows.items.len < ROWS_PER_FILE_MAX) : (i += 1) {
                if (line[i] != '(' or i == 0) continue;
                var start = i;
                while (start > 0 and (std.ascii.isAlphanumeric(line[start - 1]) or
                    line[start - 1] == '_' or line[start - 1] == '.')) start -= 1;
                const cand = line[start..i];
                if (cand.len >= 2 and !is_control_keyword(cand) and
                    generic_def_name(line) == null and filter.matches(cand))
                {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .callee = cand,
                        .enclosing = "",
                        .text = line,
                    });
                }
            }
        }
        pos = next_pos;
    }
    return rows.items;
}

const CONTROL_KEYWORDS = std.StaticStringMap(void).initComptime(.{
    .{ "if", {} },
    .{ "for", {} },
    .{ "while", {} },
    .{ "switch", {} },
    .{ "return", {} },
    .{ "catch", {} },
    .{ "guard", {} },
    .{ "sizeof", {} },
    .{ "typeof", {} },
});

fn is_control_keyword(s: []const u8) bool {
    return CONTROL_KEYWORDS.has(s);
}

pub fn fallback_extract_strings(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const StringRow {
    var rows: std.ArrayList(StringRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trimEnd(u8, source[pos..nl], "\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        var i: usize = 0;
        while (i < line.len) {
            if (line[i] == '"') {
                const start = i;
                i += 1;
                while (i < line.len and line[i] != '"') {
                    if (line[i] == '\\' and i + 1 < line.len) i += 2 else i += 1;
                }
                if (i < line.len and line[i] == '"') {
                    const raw = line[start .. i + 1];
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .value = raw[1 .. raw.len - 1],
                        .enclosing = "",
                        .text = raw,
                    });
                    i += 1;
                    continue;
                }
            }
            i += 1;
        }
        pos = next_pos;
    }
    return rows.items;
}

pub fn fallback_extract_comments(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const CommentRow {
    var rows: std.ArrayList(CommentRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "#") or
            std.mem.startsWith(u8, line, "--") or std.mem.startsWith(u8, line, "/*"))
        {
            try rows.append(arena, .{
                .path = path,
                .line = line_num,
                .text = line,
                .enclosing = "",
                .kind = classify_comment("", line),
            });
        }
        pos = next_pos;
    }
    return rows.items;
}

pub fn fallback_extract_imports(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const ImportRow {
    var rows: std.ArrayList(ImportRow) = .empty;
    const syntax = line_finder.syntax_of(path);
    var in_go_import_block = false;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        defer pos = next_pos;

        if (line.len == 0) continue;
        if (syntax) |s| {
            if (is_fallback_comment(s, line)) continue;
        } else if (std.mem.startsWith(u8, line, "//") or std.mem.startsWith(u8, line, "# ")) {
            continue;
        }

        // Go grouped import ( ... ) block
        if (in_go_import_block) {
            if (std.mem.startsWith(u8, line, ")")) {
                in_go_import_block = false;
                continue;
            }
            if (extract_quoted_literal(line)) |q| {
                const alias = std.mem.trim(u8, line[0..q.open_idx], " \t");
                if (q.value.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = q.value,
                        .alias = alias,
                        .text = line,
                        .kind = .import,
                    });
                }
            }
            continue;
        }

        // Zig: @import("...")
        if (std.mem.find(u8, line, "@import(")) |idx| {
            if (extract_quoted_literal(line[idx + 8 ..])) |q| {
                if (q.value.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = q.value,
                        .alias = fallback_zig_alias(line[0..idx]),
                        .text = line,
                        .kind = .zig_import,
                    });
                }
            }
            continue;
        }

        // C/C++: #include "..." or #include <...>
        if (std.mem.startsWith(u8, line, "#include")) {
            const rest = std.mem.trim(u8, line[8..], " \t");
            if (rest.len >= 3 and (rest[0] == '"' or rest[0] == '<')) {
                const close: u8 = if (rest[0] == '"') '"' else '>';
                if (std.mem.findScalarPos(u8, rest, 1, close)) |end_idx| {
                    const target = rest[1..end_idx];
                    if (target.len > 0) {
                        try rows.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .target = target,
                            .alias = "",
                            .text = line,
                            .kind = .include,
                        });
                    }
                }
            }
            continue;
        }

        // Rust: use ...; or pub use ...;
        if (extract_rust_use(line)) |target| {
            try rows.append(arena, .{
                .path = path,
                .line = line_num,
                .target = target,
                .alias = "",
                .text = line,
                .kind = .use,
            });
            continue;
        }

        // Python: from <mod> import ...
        if (std.mem.startsWith(u8, line, "from ")) {
            if (std.mem.find(u8, line[5..], " import ")) |imp_idx| {
                const target = std.mem.trim(u8, line[5 .. 5 + imp_idx], " \t");
                if (target.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = target,
                        .alias = "",
                        .text = line,
                        .kind = .import,
                    });
                }
            }
            continue;
        }

        // TS/JS: export ... from "..."
        if (std.mem.startsWith(u8, line, "export ")) {
            if (find_from_clause_target(line)) |target| {
                try rows.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .target = target,
                    .alias = "",
                    .text = line,
                    .kind = .export_from,
                });
            }
            continue;
        }

        // TS/JS/Lua/Ruby: require("...") or require('...')
        if (std.mem.find(u8, line, "require(")) |req_idx| {
            if (req_idx == 0 or !is_fallback_ident_byte(line[req_idx - 1])) {
                if (extract_quoted_literal(line[req_idx + 8 ..])) |q| {
                    if (q.value.len > 0) {
                        try rows.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .target = q.value,
                            .alias = "",
                            .text = line,
                            .kind = .require,
                        });
                    }
                }
            }
            continue;
        }

        // Go / TS/JS / Python: import ...
        if (std.mem.startsWith(u8, line, "import(") or std.mem.startsWith(u8, line, "import (")) {
            if (std.mem.findScalar(u8, line, ')') == null) {
                in_go_import_block = true;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "import ")) {
            const rest = std.mem.trim(u8, line[7..], " \t");
            if (find_from_clause_target(line)) |target| {
                try rows.append(arena, .{
                    .path = path,
                    .line = line_num,
                    .target = target,
                    .alias = "",
                    .text = line,
                    .kind = .import,
                });
            } else if (extract_quoted_literal(rest)) |q| {
                const alias = std.mem.trim(u8, rest[0..q.open_idx], " \t");
                if (q.value.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = q.value,
                        .alias = alias,
                        .text = line,
                        .kind = .import,
                    });
                }
            } else {
                const raw = std.mem.trim(u8, rest, " \t;\"'");
                const target = if (std.mem.find(u8, raw, " as ")) |as_idx|
                    std.mem.trim(u8, raw[0..as_idx], " \t")
                else
                    raw;
                if (target.len > 0) {
                    try rows.append(arena, .{
                        .path = path,
                        .line = line_num,
                        .target = target,
                        .alias = "",
                        .text = line,
                        .kind = .import,
                    });
                }
            }
        }
    }
    return rows.items;
}

const QuotedLiteral = struct {
    open_idx: usize,
    value: []const u8,
};

fn extract_quoted_literal(text: []const u8) ?QuotedLiteral {
    for (text, 0..) |c, i| {
        if (c == '"' or c == '\'') {
            var j = i + 1;
            while (j < text.len) : (j += 1) {
                if (text[j] == '\\' and j + 1 < text.len) {
                    j += 1;
                    continue;
                }
                if (text[j] == c) {
                    return .{ .open_idx = i, .value = text[i + 1 .. j] };
                }
            }
            return null;
        }
    }
    return null;
}

fn find_from_clause_target(line: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.findPos(u8, line, pos, " from ")) |idx| {
        if (extract_quoted_literal(line[idx + 6 ..])) |q| {
            if (q.value.len > 0) return q.value;
        }
        pos = idx + 6;
    }
    return null;
}

fn fallback_zig_alias(prefix: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, prefix, " \t=");
    if (trimmed.len == 0) return "";
    var end = trimmed.len;
    while (end > 0 and !is_fallback_ident_byte(trimmed[end - 1])) end -= 1;
    var start = end;
    while (start > 0 and is_fallback_ident_byte(trimmed[start - 1])) start -= 1;
    const name = trimmed[start..end];
    if (std.mem.eql(u8, name, "const") or
        std.mem.eql(u8, name, "pub") or
        std.mem.eql(u8, name, "var"))
    {
        return "";
    }
    return name;
}

fn extract_rust_use(line: []const u8) ?[]const u8 {
    var rest = line;
    if (std.mem.startsWith(u8, rest, "pub(")) {
        const close = std.mem.findScalar(u8, rest, ')') orelse return null;
        rest = std.mem.trimStart(u8, rest[close + 1 ..], " \t");
    } else if (std.mem.startsWith(u8, rest, "pub ")) {
        rest = std.mem.trimStart(u8, rest[4..], " \t");
    }
    if (!std.mem.startsWith(u8, rest, "use ")) return null;
    const target = std.mem.trim(u8, rest[4..], " \t;");
    if (target.len == 0) return null;
    return target;
}

fn is_fallback_ident_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn is_fallback_comment(syntax: line_finder.Syntax, line: []const u8) bool {
    return switch (syntax) {
        .zig, .go, .js, .rust, .c, .odin => std.mem.startsWith(u8, line, "//") or
            std.mem.startsWith(u8, line, "/*"),
        .python, .shell, .ruby => std.mem.startsWith(u8, line, "#"),
        .lua => std.mem.startsWith(u8, line, "--"),
        .markdown => false,
    };
}

pub fn fallback_extract_refs(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
) Allocator.Error![]const RefRow {
    return fallback_extract_refs_filtered(arena, path, source, .{});
}

pub fn fallback_extract_refs_filtered(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: NameFilter,
) Allocator.Error![]const RefRow {
    var rows: std.ArrayList(RefRow) = .empty;
    var line_num: u32 = 0;
    var pos: usize = 0;
    while (pos <= source.len and rows.items.len < ROWS_PER_FILE_MAX) {
        const nl = std.mem.findScalarPos(u8, source, pos, '\n') orelse source.len;
        const line = std.mem.trim(u8, source[pos..nl], " \t\r");
        line_num += 1;
        const next_pos = if (nl < source.len) nl + 1 else source.len + 1;
        if (!std.mem.startsWith(u8, line, "//") and !std.mem.startsWith(u8, line, "#")) {
            var i: usize = 0;
            while (i < line.len and rows.items.len < ROWS_PER_FILE_MAX) {
                if (std.ascii.isAlphabetic(line[i]) or line[i] == '_') {
                    const start = i;
                    while (i < line.len and
                        (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
                    const ident = line[start..i];
                    if (ident.len >= 2 and filter.matches(ident)) {
                        try rows.append(arena, .{
                            .path = path,
                            .line = line_num,
                            .name = ident,
                            .enclosing = "",
                            .kind = .use,
                            .text = line,
                        });
                    }
                } else {
                    i += 1;
                }
            }
        }
        pos = next_pos;
    }
    return rows.items;
}

test "universal: filtered refs/calls extraction finds symbols past ROWS_PER_FILE_MAX" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var src_buf: std.Io.Writer.Allocating = .init(arena);
    const sw = &src_buf.writer;
    for (0..1200) |i| {
        try sw.print(
            "fn pad_{d}(a: u32, b: u32) u32 {{ const c = a + b; return c; }}\n",
            .{i},
        );
    }
    try sw.writeAll(
        "fn tail_target(x: u32) u32 { return x + 1; }\n" ++
            "pub fn caller() u32 { return tail_target(42); }\n",
    );
    const src_text = src_buf.written();

    const tree = parse_tree(.zig, src_text) orelse return error.TestUnexpectedResult;
    defer ts.ts_tree_delete(tree);

    // Unfiltered extract_refs hits ROWS_PER_FILE_MAX and misses tail_target.
    const unfiltered_refs = try extract_refs(arena, "big.zig", src_text, tree, &.{});
    try testing.expectEqual(@as(usize, ROWS_PER_FILE_MAX), unfiltered_refs.len);

    // Filtered extract_refs_filtered pushes the name filter into the walk and finds both hits.
    const filtered_refs = try extract_refs_filtered(
        arena,
        "big.zig",
        src_text,
        tree,
        &.{},
        .{ .names = &.{"tail_target"} },
    );
    try testing.expectEqual(@as(usize, 2), filtered_refs.len);
    for (filtered_refs) |rf| try testing.expectEqualStrings("tail_target", rf.name);

    // Filtered extract_calls_filtered finds the call past the padding functions.
    const filtered_calls = try extract_calls_filtered(
        arena,
        "big.zig",
        src_text,
        tree,
        &.{},
        .{ .names = &.{"tail_target"}, .suffix_match = true },
    );
    try testing.expectEqual(@as(usize, 1), filtered_calls.len);
    try testing.expectEqualStrings("tail_target", filtered_calls[0].callee);

    // Fallback extractors also push down the filter past ROWS_PER_FILE_MAX.
    const fb_refs = try fallback_extract_refs_filtered(
        arena,
        "big.txt",
        src_text,
        .{ .names = &.{"tail_target"} },
    );
    try testing.expectEqual(@as(usize, 2), fb_refs.len);
}
