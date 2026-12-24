//! Highlight spans from a grammar's `highlights.scm`: the server parses a text with tree-sitter,
//! runs the grammar's highlight query and sends each coloured byte range with a role
//! (protocol.HighlightRole). A text with no grammar, or a grammar with no highlight query, gets
//! no span: no colour comes from anything but tree-sitter.
//!
//! The roles come from the capture names by one table (`role_of_capture`): a name not in the
//! table is looked up again without its last `.part`, and a name with no entry is `plain`.
//! Where two captures cover the same byte, the smaller node wins; for the same node, the pattern
//! the grammar's precedence names (grammars.Precedence). A `plain` capture paints nothing.
//! Lua scripts and files normalize Ymir tagged long brackets and unclosed streaming tails through
//! `lua_prepare.zig` before tree-sitter parses them, and paint those long tokens last.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Fence = @import("markdown_fence").Fence;
const ts = @import("ts.zig");
const grammars = @import("grammars.zig");
const lua_prepare = @import("lua_prepare.zig");
const lua_file_texts = @import("lua_file_texts.zig");
const cut_text = @import("cut_text.zig");
const lua_display_wire = @import("lua_display_wire.zig");
const Store = @import("installer.zig");
const protocol = @import("../wire/protocol.zig");
const NestedStatus = @import("../codemode/tool_names.zig").NestedStatus;
const pike = @import("../regex/pike.zig");
pub const Role = protocol.HighlightRole;
const Grammar = grammars.Grammar;

/// The input bytes one item gets highlighted at most; the bytes after it get no span.
pub const INPUT_BYTES_MAX: u32 = 256 << 10;
/// The spans one item carries at most; the text after the last one is plain.
pub const SPANS_MAX: u32 = 16 << 10;
/// The least time between two highlights of a script that streams.
pub const STREAM_INTERVAL_NS: u64 = 100 * std.time.ns_per_ms;
/// Captures read per text at most.
const CAPTURES_MAX: u32 = 1 << 20;
/// Highlight queries compiled at most; a grammar past them gets no span.
const QUERIES_MAX: u32 = 32;
/// The memory one regex run of a predicate may take.
const REGEX_BYTES_MAX: usize = 64 << 10;
/// The bytes of a Lua pattern read at most.
const PATTERN_BYTES_MAX: u32 = 512;
/// Name parts dropped at most to find a capture's role.
const NAME_PARTS_MAX: u32 = 4;
/// Lines of one message read at most in the search for its fences.
const FENCE_LINES_MAX: u32 = 1 << 16;

pub const Span = struct { start: u32, len: u32, role: Role };

/// What one item may still use: input bytes, spans and the parses of its hunks.
pub const Budget = struct {
    bytes: u32 = INPUT_BYTES_MAX,
    spans: u32 = SPANS_MAX,
    /// The bytes left to find the code around the hunks.
    completion_bytes: u32 = cut_text.PARSE_BYTES_MAX,
    cut: bool = false,
};

/// A byte range of an item's text. A highlight of pieces reads them joined by line ends.
pub const Piece = struct { start: u32, len: u32 };

const ROLES = std.StaticStringMap(Role).initComptime(.{
    .{ "keyword", .keyword },
    .{ "keyword.function", .keyword },
    .{ "keyword.storage", .keyword },
    .{ "keyword.modifier", .keyword },
    .{ "keyword.type", .keyword },
    .{ "storageclass", .keyword },
    .{ "type.qualifier", .keyword },
    .{ "keyword.control", .keyword_control },
    .{ "keyword.conditional", .keyword_control },
    .{ "keyword.repeat", .keyword_control },
    .{ "keyword.return", .keyword_control },
    .{ "keyword.exception", .keyword_control },
    .{ "keyword.coroutine", .keyword_control },
    .{ "keyword.js", .keyword_control },
    .{ "conditional", .keyword_control },
    .{ "repeat", .keyword_control },
    .{ "exception", .keyword_control },
    .{ "keyword.operator", .keyword_operator },
    .{ "keyword.directive", .keyword_directive },
    .{ "keyword.import", .keyword_import },
    .{ "include", .keyword_import },
    .{ "import", .keyword_import },
    .{ "preproc", .keyword_import },
    .{ "define", .keyword_import },
    .{ "type", .type },
    .{ "type.definition", .type },
    .{ "type.builtin", .type },
    .{ "structure", .type },
    .{ "constructor", .type },
    .{ "function", .function },
    .{ "function.call", .function },
    .{ "function.builtin", .function },
    .{ "function.method", .function },
    .{ "method", .function },
    .{ "method.call", .function },
    .{ "function.macro", .function_macro },
    .{ "constant", .constant },
    .{ "constant.macro", .constant },
    .{ "constant.builtin", .constant_builtin },
    .{ "string", .string },
    .{ "character", .string },
    .{ "string.regex", .string },
    .{ "string.regexp", .string },
    .{ "string.special", .string_special },
    .{ "string.special.key", .property },
    .{ "string.escape", .string_escape },
    .{ "escape", .string_escape },
    .{ "constant.character.escape", .string_escape },
    .{ "number", .number },
    .{ "number.float", .number },
    .{ "float", .number },
    .{ "boolean", .boolean },
    .{ "comment", .comment },
    .{ "operator", .operator },
    .{ "punctuation", .punctuation },
    .{ "punctuation.delimiter", .punct_delimiter },
    .{ "delimiter", .punct_delimiter },
    .{ "punctuation.bracket", .punct_bracket },
    .{ "punctuation.special", .punct_special },
    .{ "variable.builtin", .variable_builtin },
    .{ "variable.special", .variable_builtin },
    .{ "variable.parameter", .parameter },
    .{ "parameter", .parameter },
    .{ "variable.parameter.reference", .parameter_reference },
    .{ "property", .property },
    .{ "field", .property },
    .{ "variable.member", .property },
    .{ "symbol", .property },
    .{ "attribute", .attribute },
    .{ "namespace", .namespace },
    .{ "module", .module },
    .{ "label", .label },
    .{ "macro", .macro },
    .{ "todo", .todo },
    .{ "text.todo", .todo },
    .{ "debug", .debug },
    .{ "storageclass.lifetime", .lifetime },
    .{ "text.literal", .text_literal },
    .{ "text.uri", .text_uri },
    .{ "tag", .tag },
    .{ "tag.builtin", .tag },
    .{ "tag.delimiter", .tag_delimiter },
    .{ "tag.attribute", .tag_attribute },
    .{ "tag.tsx", .tag_tsx },
});

/// The role of a capture name: its entry, else the entry of the name without its last
/// `.part`; `plain` when no form has one.
pub fn role_of_capture(name: []const u8) Role {
    var rest = if (name.len > 0 and name[0] == '@') name[1..] else name;
    var parts: u32 = 0;
    while (parts <= NAME_PARTS_MAX) : (parts += 1) {
        if (ROLES.get(rest)) |role| return role;
        const dot = std.mem.findScalarLast(u8, rest, '.') orelse return .plain;
        rest = rest[0..dot];
    }
    return .plain;
}

const Predicate = enum {
    @"eq?",
    @"not-eq?",
    @"any-of?",
    @"not-any-of?",
    @"match?",
    @"not-match?",
    @"lua-match?",
    @"not-lua-match?",
    @"not-has-parent?",
};

/// One grammar's highlight query, compiled once and then read by every thread. `query` null:
/// the compile failed, and it is not tried again.
const Compiled = struct {
    language: *const ts.Language,
    highlights: []const u8,
    precedence: grammars.Precedence,
    query: ?*ts.Query,
    type_query: ?*ts.Query = null,
    type_query_ready: bool = false,
    pattern_count: u32,
    /// The role of each capture id.
    roles: []const Role,
    /// The predicate of each string id that names one.
    predicates: []const ?Predicate,
    /// The program of each string id that a match predicate reads; null: none, or the
    /// pattern does not compile (the predicate fails).
    programs: []const ?pike.Program,
};

/// The source and spans are owned by the cache. Entries use offsets, not borrowed slices.
const SpanCache = struct {
    const QueryId = enum(u32) { _ };
    const ENTRIES_MAX = 32;
    const SOURCE_BYTES_MAX = 256 << 10;
    const SPAN_BYTES_MAX = 512 << 10;
    const Entry = struct {
        hash: u64,
        query: QueryId,
        source_start: u32,
        source_len: u32,
        span_start: u32,
        span_len: u32,
        mode: Mode = .standard,
    };

    entries: [ENTRIES_MAX]Entry = undefined,
    count: u32 = 0,
    source: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(Span) = .empty,

    fn deinit(cache: *SpanCache, gpa: Allocator) void {
        cache.source.deinit(gpa);
        cache.spans.deinit(gpa);
        cache.* = undefined;
    }

    fn insert(
        cache: *SpanCache,
        gpa: Allocator,
        key: Entry,
        source: []const u8,
        found: []const Span,
    ) Allocator.Error!void {
        if (found.len == 0 or found.len > SPAN_BYTES_MAX / @sizeOf(Span)) return;
        if (source.len > SOURCE_BYTES_MAX) return;
        if (cache.count == ENTRIES_MAX or cache.source.items.len + source.len > SOURCE_BYTES_MAX or
            (cache.spans.items.len + found.len) * @sizeOf(Span) > SPAN_BYTES_MAX)
        {
            cache.count = 0;
            cache.source.clearRetainingCapacity();
            cache.spans.clearRetainingCapacity();
        }
        const bytes = cache.source.items.len + source.len;
        const spans = cache.spans.items.len + found.len;
        const byte_cap = @max(bytes, cache.source.capacity * 2);
        const span_cap = @max(spans, cache.spans.capacity * 2);
        if (bytes > cache.source.capacity)
            try cache.source.ensureTotalCapacityPrecise(gpa, @min(byte_cap, SOURCE_BYTES_MAX));
        if (spans > cache.spans.capacity)
            try cache.spans.ensureTotalCapacityPrecise(gpa, @min(span_cap, SPAN_BYTES_MAX /
                @sizeOf(Span)));
        var entry = key;
        entry.source_start = @intCast(cache.source.items.len);
        entry.span_start = @intCast(cache.spans.items.len);
        entry.span_len = @intCast(found.len);
        cache.entries[cache.count] = entry;
        cache.count += 1;
        cache.source.appendSliceAssumeCapacity(source);
        cache.spans.appendSliceAssumeCapacity(found);
    }
};

/// How a text is read: a file, a codemode script, or a side of a hunk, which is cut out of a file.
pub const Mode = enum { standard, codemode, cut };

/// The highlighter: one compiled highlight query per grammar. Its queries and programs live in
/// its arena; `deinit` frees them.
pub const Highlighter = struct {
    io: Io,
    arena: std.heap.ArenaAllocator,
    /// Downloaded and user grammars already in the store; null: the built-ins only.
    store: ?*Store = null,
    mutex: Io.Mutex = .init,
    compiled: [QUERIES_MAX]Compiled = undefined,
    compiled_count: u32 = 0,
    cache: SpanCache = .{},

    pub fn init(gpa: Allocator, io: Io, store: ?*Store) Highlighter {
        return .{ .io = io, .arena = .init(gpa), .store = store };
    }

    pub fn deinit(highlighter: *Highlighter) void {
        for (highlighter.compiled[0..highlighter.compiled_count]) |compiled| {
            if (compiled.query) |query| ts.ts_query_delete(query);
            if (compiled.type_query) |type_query| ts.ts_query_delete(type_query);
        }
        highlighter.cache.deinit(highlighter.arena.child_allocator);
        highlighter.arena.deinit();
        highlighter.* = undefined;
    }

    /// The grammar of a path's extension that the server has: a user grammar, a built-in one,
    /// or a pinned one already installed. Nothing downloads, and no Install notice comes.
    pub fn grammar_of_path(highlighter: *Highlighter, path: []const u8) ?Grammar {
        if (highlighter.present_grammar(grammars.extension_of(path))) |grammar| return grammar;
        return builtin_of(grammars.known_of_path(path) orelse return null);
    }

    pub fn grammar_of_extension(highlighter: *Highlighter, extension: []const u8) ?Grammar {
        if (highlighter.present_grammar(extension)) |grammar| return grammar;
        return builtin_of(grammars.known_of_extension(extension) orelse return null);
    }

    /// A user grammar or an installed pinned grammar of the store, with a highlight query.
    fn present_grammar(highlighter: *Highlighter, extension: []const u8) ?Grammar {
        if (extension.len == 0) return null;
        const store = highlighter.store orelse return null;
        const grammar = store.present_grammar(extension) orelse return null;
        return if (grammar.highlights.len > 0) grammar else null;
    }

    /// A built-in grammar; a pinned one is read only once installed (`present_grammar`).
    fn builtin_of(known: grammars.Known) ?Grammar {
        return switch (known) {
            .builtin => |builtin| grammars.builtin_grammar(builtin),
            .download => null,
        };
    }

    /// The grammar of a fenced block's language: a grammar id (`rust`, `csharp`), an
    /// extension (`rs`, `py`) or a common name (`c++`, `golang`).
    pub fn grammar_of_language(highlighter: *Highlighter, language: []const u8) ?Grammar {
        var buffer: [32]u8 = undefined;
        if (language.len == 0 or language.len > buffer.len) return null;
        const lower = buffer[0..language.len];
        std.ascii.lowerString(lower, language);
        const ALIASES = std.StaticStringMap([]const u8).initComptime(.{
            .{ "c++", "cpp" },       .{ "c#", "cs" },     .{ "golang", "go" },
            .{ "python3", "py" },    .{ "node", "js" },   .{ "luau", "lua" },
            .{ "javascript", "js" }, .{ "python", "py" }, .{ "csharp", "cs" },
            .{ "ruby", "rb" },       .{ "rust", "rs" },   .{ "yaml", "yml" },
        });
        const name = ALIASES.get(lower) orelse lower;
        if (grammars.known_of_id(name)) |known| {
            const extensions = grammars.extensions_of(known);
            // A grammar of file names only (gitignore) has no extension to look up.
            if (extensions.len == 0) return builtin_of(known);
            return highlighter.grammar_of_extension(extensions[0]);
        }
        return highlighter.grammar_of_extension(name);
    }

    /// The compiled highlight query of a grammar; null: it has none, it does not compile, or
    /// the cache is full.
    fn query_of(highlighter: *Highlighter, grammar: Grammar) Allocator.Error!?SpanCache.QueryId {
        const highlights = grammar.highlights;
        if (highlights.len == 0 or highlights.len > std.math.maxInt(u32)) return null;
        highlighter.mutex.lockUncancelable(highlighter.io);
        defer highlighter.mutex.unlock(highlighter.io);
        for (highlighter.compiled[0..highlighter.compiled_count], 0..) |*compiled, index| {
            if (compiled.language != grammar.language) continue;
            const same = compiled.highlights.ptr == highlights.ptr and
                compiled.highlights.len == highlights.len;
            if (!same) continue;
            if (compiled.query == null) return null;
            return @as(SpanCache.QueryId, @fromBackingInt(@intCast(index)));
        }
        if (highlighter.compiled_count == QUERIES_MAX) return null;
        const query_index = highlighter.compiled_count;
        const compiled = &highlighter.compiled[query_index];
        compiled.* = .{
            .language = grammar.language,
            .highlights = grammar.highlights,
            .precedence = grammar.precedence,
            .query = null,
            .pattern_count = 0,
            .roles = &.{},
            .predicates = &.{},
            .programs = &.{},
        };
        highlighter.compiled_count += 1;
        var error_offset: u32 = 0;
        var error_type: ts.QueryError = .none;
        const query = ts.ts_query_new(
            grammar.language,
            highlights.ptr,
            @intCast(highlights.len),
            &error_offset,
            &error_type,
        ) orelse {
            const note = "highlight query of {s}: {t} at byte {d}";
            std.log.debug(note, .{ grammar.name, error_type, error_offset });
            return null;
        };
        errdefer ts.ts_query_delete(query);
        const arena = highlighter.arena.allocator();
        const roles = try arena.alloc(Role, ts.ts_query_capture_count(query));
        for (roles, 0..) |*role, index| {
            var length: u32 = 0;
            const name = ts.ts_query_capture_name_for_id(query, @intCast(index), &length);
            role.* = role_of_capture(name[0..length]);
        }
        const string_count = ts.ts_query_string_count(query);
        const predicates = try arena.alloc(?Predicate, string_count);
        const programs = try arena.alloc(?pike.Program, string_count);
        @memset(programs, null);
        for (predicates, 0..) |*predicate, index| {
            predicate.* = std.meta.stringToEnum(Predicate, string_value(query, @intCast(index)));
        }
        const pattern_count = ts.ts_query_pattern_count(query);
        for (0..pattern_count) |pattern| {
            try compile_patterns(arena, query, @intCast(pattern), predicates, programs);
        }
        compiled.* = .{
            .language = grammar.language,
            .highlights = grammar.highlights,
            .precedence = grammar.precedence,
            .query = query,
            .pattern_count = pattern_count,
            .roles = roles,
            .predicates = predicates,
            .programs = programs,
        };
        return @as(SpanCache.QueryId, @fromBackingInt(query_index));
    }
    /// Compiles a type-only copy of `grammar`'s highlight query with non-type patterns disabled.
    fn type_query_of(
        highlighter: *Highlighter,
        grammar: Grammar,
    ) Allocator.Error!?struct { compiled: *const Compiled, query: *const ts.Query } {
        const id = (try highlighter.query_of(grammar)) orelse return null;
        highlighter.mutex.lockUncancelable(highlighter.io);
        defer highlighter.mutex.unlock(highlighter.io);
        const compiled = &highlighter.compiled[@backingInt(id)];
        if (!compiled.type_query_ready) {
            compiled.type_query_ready = true;
            if (std.mem.findScalar(Role, compiled.roles, .type) != null) {
                var error_offset: u32 = 0;
                var error_type: ts.QueryError = .none;
                if (ts.ts_query_new(
                    grammar.language,
                    compiled.highlights.ptr,
                    @intCast(compiled.highlights.len),
                    &error_offset,
                    &error_type,
                )) |tq| {
                    disable_non_type_patterns(tq, compiled.highlights, compiled.pattern_count);
                    compiled.type_query = tq;
                }
            }
        }
        const tq = compiled.type_query orelse return null;
        return .{ .compiled = compiled, .query = tq };
    }

    fn disable_non_type_patterns(query: *ts.Query, source: []const u8, pattern_count: u32) void {
        const capture_count = ts.ts_query_capture_count(query);
        var type_names_buf: [64][]const u8 = undefined;
        var type_names_len: usize = 0;
        for (0..capture_count) |index| {
            var length: u32 = 0;
            const raw = ts.ts_query_capture_name_for_id(query, @intCast(index), &length);
            const name = raw[0..length];
            if (role_of_capture(name) != .type) continue;
            if (type_names_len >= type_names_buf.len) return;
            type_names_buf[type_names_len] = name;
            type_names_len += 1;
        }
        const type_names = type_names_buf[0..type_names_len];
        for (0..pattern_count) |pattern| {
            const p: u32 = @intCast(pattern);
            const start = ts.ts_query_start_byte_for_pattern(query, p);
            const end = if (p + 1 < pattern_count)
                ts.ts_query_start_byte_for_pattern(query, p + 1)
            else
                @as(u32, @intCast(source.len));
            if (start >= end or end > source.len) continue;
            if (!slice_mentions_any_capture(source[start..end], type_names)) {
                ts.ts_query_disable_pattern(query, p);
            }
        }
    }

    fn slice_mentions_any_capture(slice: []const u8, names: []const []const u8) bool {
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, slice, pos, '@')) |at| {
            const rest = slice[at + 1 ..];
            for (names) |name| {
                if (!std.mem.startsWith(u8, rest, name)) continue;
                if (rest.len == name.len) return true;
                const next = rest[name.len];
                const is_cap_char = std.ascii.isAlphanumeric(next) or
                    next == '_' or next == '.' or next == '-';
                if (!is_cap_char) return true;
            }
            pos = at + 1;
        }
        return false;
    }

    /// The nodes of `tree` that the highlight query of `grammar` names a type. Empty: no query.
    pub fn type_nodes(
        highlighter: *Highlighter,
        arena: Allocator,
        grammar: Grammar,
        source: []const u8,
        tree: *const ts.Tree,
    ) Allocator.Error![]const ts.Node {
        const entry = (try highlighter.type_query_of(grammar)) orelse return &.{};
        const compiled = entry.compiled;
        const cursor = ts.ts_query_cursor_new() orelse return &.{};
        defer ts.ts_query_cursor_delete(cursor);
        ts.ts_query_cursor_exec(cursor, entry.query, ts.ts_tree_root_node(tree));
        var machines = try arena.alloc(?pike.Machine, compiled.programs.len);
        @memset(machines, null);
        var nodes: std.ArrayList(ts.Node) = .empty;
        var match: ts.QueryMatch = undefined;
        while (nodes.items.len < CAPTURES_MAX) {
            if (!ts.ts_query_cursor_next_match(cursor, &match)) break;
            const captures = match.captures[0..match.capture_count];
            const has_type = for (captures) |capture| {
                if (compiled.roles[capture.index] == .type) break true;
            } else false;
            if (!has_type) continue;
            if (!try predicates_pass(arena, compiled, &machines, match, source)) continue;
            for (captures) |capture| {
                if (compiled.roles[capture.index] == .type) try nodes.append(arena, capture.node);
            }
        }
        return nodes.items;
    }

    /// The spans of `source` with `grammar`, sorted by start, none overlapping. Only a prefix
    /// of whole lines within the budget is read; the spans past the budget are left out.
    /// Empty: no highlight query, or the parse failed.
    pub fn spans(
        highlighter: *Highlighter,
        arena: Allocator,
        grammar: Grammar,
        source: []const u8,
        budget: *Budget,
    ) Allocator.Error![]const Span {
        return highlighter.spans_with_mode(arena, grammar, source, budget, .standard);
    }

    fn spans_with_mode(
        highlighter: *Highlighter,
        arena: Allocator,
        grammar: Grammar,
        source: []const u8,
        budget: *Budget,
        mode: Mode,
    ) Allocator.Error![]const Span {
        const id = (try highlighter.query_of(grammar)) orelse return &.{};
        const compiled = &highlighter.compiled[@backingInt(id)];
        const read = prefix_of(source, budget.bytes);
        if (read.len == 0) return &.{};
        budget.bytes -= @intCast(read.len);
        const length: u32 = @intCast(read.len);
        const lua = grammar.language == grammars.builtin_grammar(.lua).language;
        const prepared: ?lua_prepare.Prepared = if (lua)
            try lua_prepare.prepare(arena, read, switch (mode) {
                .codemode => .codemode,
                .standard, .cut => .standard,
            })
        else
            null;
        const long: []const lua_prepare.LongToken = if (prepared) |p| p.long_tokens else &.{};
        var code = if (prepared) |p| p.parse_slice() else read;
        var captures: std.ArrayList(Capture) = .empty;
        if (code.len > 0) {
            const parser = ts.ts_parser_new() orelse return &.{};
            defer ts.ts_parser_delete(parser);
            if (!ts.ts_parser_set_language(parser, grammar.language)) return &.{};
            const code_len: u32 = @intCast(code.len);
            var tree = ts.ts_parser_parse_string(parser, null, code.ptr, code_len) orelse
                return &.{};
            defer ts.ts_tree_delete(tree);
            // The bytes of `code` before the text.
            var before: u32 = 0;
            if (mode == .cut) if (grammar.cut) |rule| {
                const left = &budget.completion_bytes;
                if (try cut_text.complete(arena, parser, rule, code, tree, left)) |completed| {
                    ts.ts_tree_delete(tree);
                    tree = completed.tree;
                    code = completed.source;
                    before = completed.before;
                }
            };
            const cursor = ts.ts_query_cursor_new() orelse return &.{};
            defer ts.ts_query_cursor_delete(cursor);
            ts.ts_query_cursor_exec(cursor, compiled.query.?, ts.ts_tree_root_node(tree));

            var machines = try arena.alloc(?pike.Machine, compiled.programs.len);
            @memset(machines, null);
            var match: ts.QueryMatch = undefined;
            while (captures.items.len < CAPTURES_MAX) {
                if (!ts.ts_query_cursor_next_match(cursor, &match)) break;
                if (!try predicates_pass(arena, compiled, &machines, match, code)) continue;
                for (match.captures[0..match.capture_count]) |capture| {
                    if (capture.index >= compiled.roles.len) continue;
                    const role = compiled.roles[capture.index];
                    if (role == .plain) continue;
                    const raw_start = ts.ts_node_start_byte(capture.node) -| before;
                    const raw_end = @min(ts.ts_node_end_byte(capture.node) -| before, code_len);
                    if (raw_start >= raw_end) continue;
                    const start = if (prepared) |p| p.source_offset(raw_start) else raw_start;
                    const end = @min(
                        if (prepared) |p| p.source_offset(raw_end) else raw_end,
                        length,
                    );
                    if (start >= end) continue;
                    const pattern: u32 = match.pattern_index;
                    const order = switch (compiled.precedence) {
                        .first => compiled.pattern_count - pattern,
                        .last => pattern,
                    };
                    try captures.append(arena, .{
                        .start = start,
                        .end = end,
                        .order = order,
                        .sequence = @intCast(captures.items.len),
                        .role = role,
                    });
                }
            }
        }
        return paint(arena, captures.items, long, length, budget);
    }

    /// Copies a hit before releasing the lock: a later insertion can evict it.
    pub fn cached_spans(
        highlighter: *Highlighter,
        arena: Allocator,
        grammar: Grammar,
        source: []const u8,
        budget: *Budget,
    ) Allocator.Error![]const Span {
        return highlighter.cached_spans_with_mode(arena, grammar, source, budget, .standard);
    }

    fn cached_spans_with_mode(
        highlighter: *Highlighter,
        arena: Allocator,
        grammar: Grammar,
        source: []const u8,
        budget: *Budget,
        mode: Mode,
    ) Allocator.Error![]const Span {
        const id = (try highlighter.query_of(grammar)) orelse return &.{};
        const read = prefix_of(source, budget.bytes);
        if (read.len < source.len) budget.cut = true;
        if (read.len == 0) return &.{};
        const key: SpanCache.Entry = .{
            .hash = std.hash.Wyhash.hash(0, read),
            .query = id,
            .source_len = @intCast(read.len),
            .source_start = 0,
            .span_start = 0,
            .span_len = 0,
            .mode = mode,
        };
        const cache = &highlighter.cache;
        {
            highlighter.mutex.lockUncancelable(highlighter.io);
            defer highlighter.mutex.unlock(highlighter.io);
            for (cache.entries[0..cache.count]) |entry| {
                if (entry.query != key.query or entry.hash != key.hash or
                    entry.span_len > budget.spans or entry.source_len != read.len or
                    entry.mode != key.mode) continue;
                const stored = cache.source.items[entry.source_start..][0..entry.source_len];
                if (!std.mem.eql(u8, read, stored)) continue;
                const cached = cache.spans.items[entry.span_start..][0..entry.span_len];
                const found = try arena.dupe(Span, cached);
                budget.bytes -= entry.source_len;
                budget.spans -= entry.span_len;
                return found;
            }
        }
        const found = try highlighter.spans_with_mode(arena, grammar, source, budget, mode);
        // Only cache complete results: a hit must not hide a cut at a limit.
        if (budget.cut or budget.completion_bytes == 0) return found;
        highlighter.mutex.lockUncancelable(highlighter.io);
        defer highlighter.mutex.unlock(highlighter.io);
        try cache.insert(highlighter.arena.child_allocator, key, read, found);
        return found;
    }

    /// The spans of `pieces` of `text`, read as one text with a line end between two pieces;
    /// each span is in `text`'s bytes and none crosses a piece's end.
    pub fn piece_spans(
        highlighter: *Highlighter,
        arena: Allocator,
        grammar: Grammar,
        text: []const u8,
        pieces: []const Piece,
        budget: *Budget,
        mode: Mode,
    ) Allocator.Error![]const Span {
        var joined: std.ArrayList(u8) = .empty;
        var starts: std.ArrayList(u32) = .empty;
        for (pieces) |piece| {
            assert(@as(usize, piece.start) + piece.len <= text.len);
            if (joined.items.len + piece.len + 1 > budget.bytes) {
                budget.cut = true;
                break;
            }
            try starts.append(arena, @intCast(joined.items.len));
            try joined.appendSlice(arena, text[piece.start..][0..piece.len]);
            try joined.append(arena, '\n');
        }
        const source = joined.items;
        const found = try highlighter.cached_spans_with_mode(arena, grammar, source, budget, mode);
        var out: std.ArrayList(Span) = .empty;
        var at: usize = 0;
        for (found) |span| {
            // The pieces before the span's start: the starts are sorted and so are the spans.
            while (at + 1 < starts.items.len and starts.items[at + 1] <= span.start) at += 1;
            var start = span.start;
            const end = span.start + span.len;
            var index = at;
            while (index < starts.items.len and start < end) : (index += 1) {
                const piece_start = starts.items[index];
                const piece = pieces[index];
                const piece_end = piece_start + piece.len;
                if (start < piece_start) start = piece_start;
                if (start >= piece_end) continue;
                const cut = @min(end, piece_end);
                try out.append(arena, .{
                    .start = piece.start + (start - piece_start),
                    .len = cut - start,
                    .role = span.role,
                });
                start = cut;
            }
        }
        return out.items;
    }

    /// The spans of the fenced code blocks of a markdown text that name a language the server
    /// has a grammar for, in the text's bytes. A block with no closing fence runs to the end
    /// of the text: a message that streams shows its open block in colour.
    pub fn markdown_spans(
        highlighter: *Highlighter,
        arena: Allocator,
        text: []const u8,
        budget: *Budget,
    ) Allocator.Error![]const Span {
        return highlighter.markdown_fence_spans(arena, text, budget, null);
    }

    /// The spans of a file at `path`: for markdown, each recognized fenced code block uses its
    /// own language grammar while bytes outside those bodies keep the markdown grammar.
    pub fn file_spans(
        highlighter: *Highlighter,
        arena: Allocator,
        path: []const u8,
        source: []const u8,
        budget: *Budget,
    ) Allocator.Error![]const Span {
        const grammar = highlighter.grammar_of_path(path) orelse return &.{};
        if (grammar.language != grammars.builtin_grammar(.markdown).language) {
            return highlighter.spans(arena, grammar, source, budget);
        }
        var ranges: std.ArrayList(ByteRange) = .empty;
        const fences = try highlighter.markdown_fence_spans(arena, source, budget, &ranges);
        var md_budget: Budget = .{};
        const base = try highlighter.spans(arena, grammar, source, &md_budget);
        if (ranges.items.len == 0) return base;
        return merge_ranges(arena, base, fences, ranges.items);
    }

    const ByteRange = struct { start: u32, end: u32 };

    fn markdown_fence_spans(
        highlighter: *Highlighter,
        arena: Allocator,
        text: []const u8,
        budget: *Budget,
        ranges: ?*std.ArrayList(ByteRange),
    ) Allocator.Error![]const Span {
        var out: std.ArrayList(Span) = .empty;
        var fence: ?Fence = null;
        var language: []const u8 = "";
        var block_start: u32 = 0;
        var position: usize = 0;
        var lines: u32 = 0;
        while (position < text.len and lines < FENCE_LINES_MAX) : (lines += 1) {
            const end = std.mem.findScalarPos(u8, text, position, '\n') orelse text.len;
            const line = text[position..end];
            const next = if (end < text.len) end + 1 else end;
            defer position = next;
            if (fence) |open| {
                if (!open.closed_by(line)) continue;
                fence = null;
                const grammar = highlighter.grammar_of_language(language) orelse continue;
                const block_end: u32 = @intCast(position);
                if (ranges) |list| try list.append(arena, .{
                    .start = block_start,
                    .end = block_end,
                });
                const block = text[block_start..position];
                const block_spans = try highlighter.spans(arena, grammar, block, budget);
                try out.ensureUnusedCapacity(arena, block_spans.len);
                for (block_spans) |span| {
                    out.appendAssumeCapacity(.{
                        .start = block_start + span.start,
                        .len = span.len,
                        .role = span.role,
                    });
                }
            } else if (Fence.of(line)) |open| {
                fence = open;
                const info = open.info(line);
                language = info[0 .. std.mem.findAny(u8, info, " \t{") orelse info.len];
                block_start = @intCast(next);
            }
        }
        if (fence == null or position < text.len) return out.items;
        const grammar = highlighter.grammar_of_language(language) orelse return out.items;
        if (ranges) |list| try list.append(arena, .{
            .start = block_start,
            .end = @intCast(text.len),
        });
        const block_spans = try highlighter.spans(arena, grammar, text[block_start..], budget);
        try out.ensureUnusedCapacity(arena, block_spans.len);
        for (block_spans) |span| {
            out.appendAssumeCapacity(.{
                .start = block_start + span.start,
                .len = span.len,
                .role = span.role,
            });
        }
        return out.items;
    }

    /// The spans `base` of script `code`, with the text of each edit and write call in the
    /// colors of its file. A text that `budget` has no room for keeps the color of a string.
    fn script_text_spans(
        highlighter: *Highlighter,
        arena: Allocator,
        code: []const u8,
        base: []const Span,
        budget: *Budget,
    ) Allocator.Error![]const Span {
        var ranges: std.ArrayList(ByteRange) = .empty;
        var inner: std.ArrayList(Span) = .empty;
        for (try lua_file_texts.find(arena, code)) |text| {
            if (budget.spans <= 1 or budget.bytes == 0) break;
            const grammar = highlighter.grammar_of_path(text.path) orelse continue;
            // The merge can cut the span of the string in two.
            budget.spans -= 1;
            budget.cut = false;
            const source = code[text.start..text.end];
            const found = try highlighter.cached_spans(arena, grammar, source, budget);
            if (found.len == 0) continue;
            const last = found[found.len - 1];
            try ranges.append(arena, .{
                .start = text.start,
                .end = if (budget.cut) text.start + last.start + last.len else text.end,
            });
            try inner.ensureUnusedCapacity(arena, found.len);
            for (found) |span| inner.appendAssumeCapacity(.{
                .start = text.start + span.start,
                .len = span.len,
                .role = span.role,
            });
        }
        if (ranges.items.len == 0) return base;
        return merge_ranges(arena, base, inner.items, ranges.items);
    }

    /// The spans `base` outside `ranges` and the spans `fences` inside them, in byte order.
    fn merge_ranges(
        arena: Allocator,
        base: []const Span,
        fences: []const Span,
        ranges: []const ByteRange,
    ) Allocator.Error![]const Span {
        var out: std.ArrayList(Span) = .empty;
        try out.ensureTotalCapacity(arena, base.len + fences.len + ranges.len);
        var bi: usize = 0;
        var fi: usize = 0;
        var ri: usize = 0;
        var base_pos: u32 = 0;
        while (bi < base.len or fi < fences.len) {
            if (bi < base.len) {
                const b = base[bi];
                const b_start = @max(b.start, base_pos);
                const b_end = b.start + b.len;
                if (b_start >= b_end) {
                    bi += 1;
                    continue;
                }
                while (ri < ranges.len and ranges[ri].end <= b_start) : (ri += 1) {}
                if (ri < ranges.len and b_start >= ranges[ri].start) {
                    base_pos = ranges[ri].end;
                    if (base_pos >= b_end) bi += 1;
                    continue;
                }
                const piece_end = if (ri < ranges.len and b_end > ranges[ri].start)
                    ranges[ri].start
                else
                    b_end;
                if (fi < fences.len and fences[fi].start < b_start) {
                    try out.append(arena, fences[fi]);
                    fi += 1;
                    continue;
                }
                try out.append(arena, .{
                    .start = b_start,
                    .len = piece_end - b_start,
                    .role = b.role,
                });
                base_pos = piece_end;
                if (piece_end >= b_end) bi += 1;
            } else {
                try out.append(arena, fences[fi]);
                fi += 1;
            }
        }
        return out.items;
    }
};

const Capture = struct {
    start: u32,
    end: u32,
    /// Captures of one range paint in this order: the last one wins.
    order: u32,
    sequence: u32,
    role: Role,

    fn before(_: void, a: Capture, b: Capture) bool {
        const a_len = a.end - a.start;
        const b_len = b.end - b.start;
        if (a_len != b_len) return a_len > b_len;
        if (a.order != b.order) return a.order < b.order;
        return a.sequence < b.sequence;
    }
};

/// The spans of the captures: larger nodes paint first and smaller ones over them, so the
/// most specific capture of each byte wins; equal ranges paint in their pattern order. The
/// `long` tokens paint last: each is one string or comment, whatever the captures in it say.
fn paint(
    arena: Allocator,
    captures: []Capture,
    long: []const lua_prepare.LongToken,
    length: u32,
    budget: *Budget,
) Allocator.Error![]const Span {
    std.mem.sort(Capture, captures, {}, Capture.before);
    const roles = try arena.alloc(Role, length);
    @memset(roles, .plain);
    for (captures) |capture| @memset(roles[capture.start..capture.end], capture.role);
    for (long) |token| {
        assert(token.start < token.end);
        assert(token.end <= length);
        @memset(roles[token.start..token.end], token.kind.highlight_role());
    }
    var out: std.ArrayList(Span) = .empty;
    var at: u32 = 0;
    while (at < length and out.items.len < budget.spans) {
        const role = roles[at];
        var end = at + 1;
        while (end < length and roles[end] == role) end += 1;
        if (role != .plain) try out.append(arena, .{ .start = at, .len = end - at, .role = role });
        at = end;
    }
    if (at < length and std.mem.findNone(Role, roles[at..], &.{.plain}) != null) budget.cut = true;
    budget.spans -= @intCast(out.items.len);
    return out.items;
}

/// The longest prefix of whole lines within `bytes_max`; all of `source` when it fits.
fn prefix_of(source: []const u8, bytes_max: u32) []const u8 {
    if (source.len <= bytes_max) return source;
    const cut = std.mem.findScalarLast(u8, source[0..bytes_max], '\n') orelse return "";
    return source[0 .. cut + 1];
}

/// Compiles the regex of each match predicate of `pattern` once per string id.
fn compile_patterns(
    arena: Allocator,
    query: *const ts.Query,
    pattern: u32,
    predicates: []const ?Predicate,
    programs: []?pike.Program,
) Allocator.Error!void {
    var step_count: u32 = 0;
    const steps = ts.ts_query_predicates_for_pattern(query, pattern, &step_count);
    var at: u32 = 0;
    while (at < step_count) {
        var end = at;
        while (end < step_count and steps[end].type != .done) end += 1;
        const predicate = steps[at..end];
        at = end + 1;
        if (predicate.len != 3) continue;
        if (predicate[0].type != .string or predicate[2].type != .string) continue;
        const kind = predicates[predicate[0].value_id] orelse continue;
        const lua = switch (kind) {
            .@"match?", .@"not-match?" => false,
            .@"lua-match?", .@"not-lua-match?" => true,
            else => continue,
        };
        const id = predicate[2].value_id;
        if (programs[id] != null) continue;
        var buffer: [PATTERN_BYTES_MAX * 2]u8 = undefined;
        const text = string_value(query, id);
        const regex = if (lua) regex_of_lua_pattern(text, &buffer) orelse continue else text;
        programs[id] = pike.create(arena, regex, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.BadRegex, error.ProgramTooBig => null,
        };
    }
}

/// A Lua pattern as a regex: `%x` classes become their regex classes and `%` before another
/// byte escapes it. Null: the pattern is too long.
fn regex_of_lua_pattern(pattern: []const u8, buffer: []u8) ?[]const u8 {
    if (pattern.len > PATTERN_BYTES_MAX) return null;
    var out: std.ArrayList(u8) = .initBuffer(buffer);
    var at: usize = 0;
    while (at < pattern.len) : (at += 1) {
        const byte = pattern[at];
        if (byte != '%' or at + 1 == pattern.len) {
            out.appendBounded(byte) catch return null;
            continue;
        }
        at += 1;
        const class: []const u8 = switch (pattern[at]) {
            'a' => "[A-Za-z]",
            'd' => "\\d",
            'l' => "[a-z]",
            's' => "\\s",
            'u' => "[A-Z]",
            'w' => "[A-Za-z0-9]",
            'x' => "[0-9A-Fa-f]",
            else => &.{ '\\', pattern[at] },
        };
        out.appendSliceBounded(class) catch return null;
    }
    return out.items;
}

/// Whether a match passes its pattern's text predicates. A directive (`#set!`) and a
/// predicate the highlighter does not know (`#is-not?`) pass.
fn predicates_pass(
    arena: Allocator,
    compiled: *const Compiled,
    machines: *[]?pike.Machine,
    match: ts.QueryMatch,
    data: []const u8,
) Allocator.Error!bool {
    const query = compiled.query.?;
    var step_count: u32 = 0;
    const steps = ts.ts_query_predicates_for_pattern(query, match.pattern_index, &step_count);
    var at: u32 = 0;
    while (at < step_count) {
        var end = at;
        while (end < step_count and steps[end].type != .done) end += 1;
        const predicate = steps[at..end];
        at = end + 1;
        if (predicate.len < 3) continue;
        if (predicate[0].type != .string or predicate[1].type != .capture) continue;
        const kind = compiled.predicates[predicate[0].value_id] orelse continue;
        // A capture a quantifier left empty passes.
        const node = capture_node(match, predicate[1].value_id) orelse continue;
        const subject = ts.text(node, data);
        const pass = switch (kind) {
            .@"not-has-parent?" => pass: {
                const parent = ts.ts_node_parent(node);
                break :pass ts.ts_node_is_null(parent) or
                    !any_equal(query, match, predicate[2..], ts.kind(parent), data);
            },
            .@"eq?", .@"any-of?" => any_equal(query, match, predicate[2..], subject, data),
            .@"not-eq?", .@"not-any-of?" => !any_equal(query, match, predicate[2..], subject, data),
            .@"match?", .@"lua-match?" => try regex_matches(
                arena,
                compiled,
                machines,
                predicate[2],
                subject,
            ),
            .@"not-match?", .@"not-lua-match?" => !try regex_matches(
                arena,
                compiled,
                machines,
                predicate[2],
                subject,
            ),
        };
        if (!pass) return false;
    }
    return true;
}

fn any_equal(
    query: *const ts.Query,
    match: ts.QueryMatch,
    args: []const ts.PredicateStep,
    subject: []const u8,
    data: []const u8,
) bool {
    for (args) |arg| {
        const value = switch (arg.type) {
            .string => string_value(query, arg.value_id),
            .capture => if (capture_node(match, arg.value_id)) |node| ts.text(node, data) else "",
            .done => "",
        };
        if (std.mem.eql(u8, subject, value)) return true;
    }
    return false;
}

/// Whether the program of a match predicate finds a match in `subject`; a pattern that did
/// not compile, or a run past its memory, matches nothing.
fn regex_matches(
    arena: Allocator,
    compiled: *const Compiled,
    machines: *[]?pike.Machine,
    arg: ts.PredicateStep,
    subject: []const u8,
) Allocator.Error!bool {
    if (arg.type != .string) return false;
    const program = if (compiled.programs[arg.value_id]) |*program| program else return false;
    const machine = if (machines.*[arg.value_id]) |*machine| machine else blk: {
        machines.*[arg.value_id] = try pike.Machine.init(arena, program, REGEX_BYTES_MAX);
        break :blk &machines.*[arg.value_id].?;
    };
    const unicode = program.facts.unicode;
    const result = pike.run(arena, machine, program, subject, 0, unicode) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Over => return false,
    };
    return result.matched;
}

fn string_value(query: *const ts.Query, id: u32) []const u8 {
    var length: u32 = 0;
    const value = ts.ts_query_string_value_for_id(query, id, &length);
    return value[0..length];
}

fn capture_node(match: ts.QueryMatch, id: u32) ?ts.Node {
    for (match.captures[0..match.capture_count]) |capture| {
        if (capture.index == id) return capture.node;
    }
    return null;
}

/// When a script that streams is highlighted again: at most once per STREAM_INTERVAL_NS.
/// Between two highlights the text past the last one stays plain.
pub const Throttle = struct {
    last_ns: ?u64 = null,

    /// Whether a highlight is due at `now_ns`; a due highlight starts the next interval.
    pub fn due(throttle: *Throttle, now_ns: u64) bool {
        if (throttle.last_ns) |last| {
            if (now_ns -| last < STREAM_INTERVAL_NS) return false;
        }
        throttle.last_ns = now_ns;
        return true;
    }
};

/// The wire form of spans: `[start, len, role]` each.
pub fn wire_spans(
    arena: Allocator,
    found: []const Span,
) Allocator.Error![]const protocol.HighlightSpan {
    const out = try arena.alloc(protocol.HighlightSpan, found.len);
    for (out, found) |*item, span| item.* = .{ span.start, span.len, @backingInt(span.role) };
    return out;
}

// Items

/// Only these tools have a special input script or numbered-line encoding.
const HighlightTool = enum { codemode, read };

/// The records of a script's `x-ymir/nested` that get highlights (the client reads as many).
pub const NESTED_RECORDS_MAX = 256;

/// The language of a codemode script.
const SCRIPT_LANGUAGE = "lua";

/// What a tool item carries; the JSON fields are as the wire sends them.
pub const ToolItem = struct {
    tool: []const u8,
    args: []const u8 = "",
    output: []const u8 = "",
    /// The result JSON.
    details: []const u8 = "",
    failed: bool = false,
};

pub const Presented = struct {
    presentation: protocol.Presentation,
    highlights: []const protocol.Highlight = &.{},
};

/// The highlights of a tool item, all within one Budget. A field whose file has no grammar
/// the server has gets none.
pub fn tool_highlights(
    highlighter: *Highlighter,
    arena: Allocator,
    item: ToolItem,
) Allocator.Error![]const protocol.Highlight {
    return (try present_tool(highlighter, arena, item)).highlights;
}

/// Live and stored items make the same decision on the same result fields.
pub fn present_tool(
    highlighter: ?*Highlighter,
    arena: Allocator,
    item: ToolItem,
) Allocator.Error!Presented {
    return present_fields(
        highlighter,
        arena,
        item.tool,
        object_of(arena, item.args),
        item.output,
        object_of(arena, item.details),
        item.failed,
    );
}

fn present_fields(
    highlighter: ?*Highlighter,
    arena: Allocator,
    name: []const u8,
    args: ?std.json.ObjectMap,
    output: []const u8,
    details: ?std.json.ObjectMap,
    failed: bool,
) Allocator.Error!Presented {
    var budget: Budget = .{};
    var out: std.ArrayList(protocol.Highlight) = .empty;
    const tool = std.meta.stringToEnum(HighlightTool, name);
    const is_script = tool == .codemode;
    const code = if (is_script) string_of(args, "code") orelse "" else "";
    // After a repair the clients show the code that ran.
    const repaired = if (is_script) string_of(details, "source") orelse "" else "";
    const shown = if (repaired.len > 0) repaired else code;
    var script: []const Span = &.{};
    if (shown.len > 0) {
        if (highlighter) |h| if (h.grammar_of_language(SCRIPT_LANGUAGE)) |grammar| {
            script = try h.cached_spans_with_mode(arena, grammar, shown, &budget, .codemode);
        };
    }
    // Only a cut in the output field affects its presentation.
    budget.cut = false;
    const kind = try output_kind(
        highlighter,
        arena,
        tool,
        args,
        output,
        details,
        failed,
        &budget,
        &out,
    );
    if (highlighter) |h| {
        if (details) |d| try nested_highlights(h, arena, d, &budget, &out);
        // The texts of the script take what the output and the patches leave of the budget.
        if (script.len > 0) {
            script = try h.script_text_spans(arena, shown, script, &budget);
            try out.insert(arena, 0, .{
                .field = if (repaired.len > 0) .@"result.source" else .@"args.code",
                .index = 0,
                .spans = try wire_spans(arena, script),
            });
        }
    }
    return .{ .presentation = kind, .highlights = out.items };
}

fn output_kind(
    highlighter: ?*Highlighter,
    arena: Allocator,
    tool: ?HighlightTool,
    args: ?std.json.ObjectMap,
    output: []const u8,
    details: ?std.json.ObjectMap,
    failed: bool,
    budget: *Budget,
    out: *std.ArrayList(protocol.Highlight),
) Allocator.Error!protocol.Presentation {
    if (failed) return .failed;
    if (string_of(details, "patch")) |patch| {
        const path = string_of(args, "path") orelse return .patch;
        const h = highlighter orelse return .patch;
        const grammar = h.grammar_of_path(path) orelse return .patch;
        const found = try edit_patch_spans(h, arena, grammar, patch, budget);
        try add_highlight(arena, out, .@"result.patch", 0, found);
        return if (budget.cut) .patch_cut else .patch;
    }
    const source = if (details) |d| inner_object(d, "source") else null;
    const from_args = source == null and tool == .read;
    if (source != null or from_args) {
        const h = highlighter orelse return .source_unknown;
        const path = string_of(source orelse args, "path") orelse return .source_unknown;
        const grammar = h.grammar_of_path(path) orelse return .source_unknown;
        const found = if (from_args and !raw_read(args))
            try h.piece_spans(
                arena,
                grammar,
                output,
                try read_pieces(arena, output),
                budget,
                .standard,
            )
        else
            try h.cached_spans(arena, grammar, output, budget);
        try add_highlight(arena, out, .output, 0, found);
        return if (budget.cut) .source_cut else .source;
    }
    return if (has_sgr(output)) .stdout_ansi else .stdout;
}

/// Only a CSI with SGR parameters and final `m` declares terminal styling.
fn has_sgr(output: []const u8) bool {
    var at: usize = 0;
    while (std.mem.findPos(u8, output, at, "\x1b[")) |start| {
        at = start + 2;
        const end = std.mem.findNone(u8, output[at..], "0123456789;:") orelse return false;
        at += end;
        if (output[at] == 'm') return true;
    }
    return false;
}

fn nested_highlights(
    highlighter: *Highlighter,
    arena: Allocator,
    details: std.json.ObjectMap,
    budget: *Budget,
    out: *std.ArrayList(protocol.Highlight),
) Allocator.Error!void {
    const nested = inner_object(details, "nestedCalls") orelse return;
    const calls = switch (nested.get("calls") orelse return) {
        .array => |array| array.items,
        else => return,
    };
    for (calls[0..@min(calls.len, NESTED_RECORDS_MAX)], 0..) |call, index| {
        if (call != .object) continue;
        const status = string_of(call.object, "status") orelse continue;
        switch (std.meta.stringToEnum(NestedStatus, status) orelse continue) {
            .ok => {},
            .@"error" => continue,
        }
        const patch = string_of(inner_object(call.object, "details"), "patch") orelse continue;
        const path = string_of(inner_object(call.object, "arguments"), "path") orelse continue;
        const grammar = highlighter.grammar_of_path(path) orelse continue;
        const found = try edit_patch_spans(highlighter, arena, grammar, patch, budget);
        try add_highlight(arena, out, .@"x-ymir/nested", @intCast(index), found);
    }
    return;
}

/// The wire spans of script text `text` (a script's display); none when the server has no
/// script grammar. The texts of its edits do not take the display over its limit of colors.
pub fn script_spans(
    highlighter: *Highlighter,
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const protocol.HighlightSpan {
    var budget: Budget = .{};
    const grammar = highlighter.grammar_of_language(SCRIPT_LANGUAGE) orelse return &.{};
    const base =
        try highlighter.cached_spans_with_mode(arena, grammar, text, &budget, .codemode);
    const colors_left = lua_display_wire.COLORS_MAX -| @as(u32, @intCast(base.len));
    budget.spans = @min(budget.spans, colors_left);
    return wire_spans(
        arena,
        try highlighter.script_text_spans(arena, text, base, &budget),
    );
}

/// The highlights of an agent message: its fenced code blocks.
pub fn message_highlights(
    highlighter: *Highlighter,
    arena: Allocator,
    text: []const u8,
) Allocator.Error![]const protocol.Highlight {
    var budget: Budget = .{};
    var out: std.ArrayList(protocol.Highlight) = .empty;
    try add_highlight(arena, &out, .text, 0, try highlighter.markdown_spans(arena, text, &budget));
    return out.items;
}

fn add_highlight(
    arena: Allocator,
    out: *std.ArrayList(protocol.Highlight),
    field: protocol.HighlightField,
    index: u32,
    found: []const Span,
) Allocator.Error!void {
    if (found.len == 0) return;
    const spans = try wire_spans(arena, found);
    try out.append(arena, .{ .field = field, .index = index, .spans = spans });
}

/// Whether a read asked for the bytes of the file, as the reads of a script do: its text has
/// no line numbers.
fn raw_read(args: ?std.json.ObjectMap) bool {
    const object = args orelse return false;
    return switch (object.get("raw") orelse return false) {
        .bool => |raw| raw,
        else => false,
    };
}

/// The source of each row of a read's text: the bytes after the tab of each `  N\t` or
/// `  N#xx\t` line.
fn read_pieces(arena: Allocator, output: []const u8) Allocator.Error![]const Piece {
    var out: std.ArrayList(Piece) = .empty;
    var position: usize = 0;
    while (position < output.len) {
        const end = std.mem.findScalarPos(u8, output, position, '\n') orelse output.len;
        defer position = end + 1;
        const line = output[position..end];
        const blank = std.mem.findNone(u8, line, " ") orelse continue;
        const digits = std.mem.findNone(u8, line[blank..], "0123456789") orelse continue;
        if (blank == 0 or digits == 0) continue;
        var after = blank + digits;
        if (after + 3 < line.len and line[after] == '#' and
            std.ascii.isHex(line[after + 1]) and std.ascii.isHex(line[after + 2]))
        {
            after += 3;
        }
        if (after >= line.len or line[after] != '\t') continue;
        const start = position + after + 1;
        try out.append(arena, .{ .start = @intCast(start), .len = @intCast(end - start) });
    }
    return out.items;
}

/// The source lines of one side of one hunk: context and removed lines are the old file,
/// context and added lines the new file.
const HunkSides = struct {
    old: std.ArrayList(Piece) = .empty,
    new: std.ArrayList(Piece) = .empty,
    /// The old side has a line of its own: without one the new side has all the lines.
    removes: bool = false,
};

/// The spans of one hunk of `patch`, appended to `out` in byte order. Each side is read
/// apart, as its own file reads: a removed line never opens a comment or a string for the
/// context after it. The old side gives the spans of the removed lines only.
fn hunk_spans(
    highlighter: *Highlighter,
    arena: Allocator,
    grammar: Grammar,
    patch: []const u8,
    sides: *const HunkSides,
    budget: *Budget,
    out: *std.ArrayList(Span),
) Allocator.Error!void {
    if (sides.new.items.len == 0 and sides.old.items.len == 0) return;
    const new = try highlighter.piece_spans(arena, grammar, patch, sides.new.items, budget, .cut);
    const old: []const Span = if (sides.removes)
        try highlighter.piece_spans(arena, grammar, patch, sides.old.items, budget, .cut)
    else
        &.{};
    var new_at: usize = 0;
    var piece_at: usize = 0;
    for (old) |span| {
        const pieces = sides.old.items;
        while (piece_at + 1 < pieces.len and pieces[piece_at + 1].start <= span.start) {
            piece_at += 1;
        }
        assert(pieces[piece_at].start >= 1);
        if (patch[pieces[piece_at].start - 1] != '-') continue;
        while (new_at < new.len and new[new_at].start < span.start) : (new_at += 1) {
            try out.append(arena, new[new_at]);
        }
        try out.append(arena, span);
    }
    try out.appendSlice(arena, new[new_at..]);
}

/// Attaches per-file tree-sitter highlight spans to parsed `vcs/diff` file entries.
pub fn attach_diff_highlights(
    highlighter: *Highlighter,
    arena: Allocator,
    diff_text: []const u8,
    parsed: []const protocol.VcsDiffFile,
) Allocator.Error![]const protocol.VcsDiffFile {
    if (parsed.len == 0 or diff_text.len == 0) return parsed;
    const out = try arena.dupe(protocol.VcsDiffFile, parsed);
    var file_index: usize = 0;
    var offset: usize = 0;
    var start: usize = 0;
    var have_chunk = false;
    while (offset < diff_text.len) {
        const end = std.mem.findScalarPos(u8, diff_text, offset, '\n') orelse diff_text.len;
        const line = diff_text[offset..end];
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (have_chunk and file_index < out.len) {
                out[file_index].spans = try diff_file_spans(
                    highlighter,
                    arena,
                    out[file_index].path,
                    diff_text[start..offset],
                );
                file_index += 1;
            }
            start = offset;
            have_chunk = true;
        }
        offset = end + 1;
    }
    if (have_chunk and file_index < out.len) {
        out[file_index].spans = try diff_file_spans(
            highlighter,
            arena,
            out[file_index].path,
            diff_text[start..],
        );
    }
    return out;
}

fn diff_file_spans(
    highlighter: *Highlighter,
    arena: Allocator,
    path: []const u8,
    file_patch: []const u8,
) Allocator.Error![]const protocol.HighlightSpan {
    const grammar = highlighter.grammar_of_path(path) orelse return &.{};
    var budget: Budget = .{};
    // The lines before the first hunk are the headers of git.
    const found = try patch_spans(highlighter, arena, grammar, file_patch, false, &budget);
    return wire_spans(arena, found);
}

/// The spans of the patch of an edit or a write: it has no file header, and a patch with no
/// hunk line is one hunk.
fn edit_patch_spans(
    highlighter: *Highlighter,
    arena: Allocator,
    grammar: Grammar,
    patch: []const u8,
    budget: *Budget,
) Allocator.Error![]const Span {
    const has_hunks = std.mem.startsWith(u8, patch, "@@ ") or
        std.mem.find(u8, patch, "\n@@ ") != null;
    return patch_spans(highlighter, arena, grammar, patch, !has_hunks, budget);
}

/// The spans of a patch of one file, each hunk and each side of it read apart, all within
/// `budget`. `starts_in_hunk`: the lines before the first hunk line are code too.
fn patch_spans(
    highlighter: *Highlighter,
    arena: Allocator,
    grammar: Grammar,
    file_patch: []const u8,
    starts_in_hunk: bool,
    budget: *Budget,
) Allocator.Error![]const Span {
    var found: std.ArrayList(Span) = .empty;
    var sides: HunkSides = .{};
    var position: usize = 0;
    var in_hunk = starts_in_hunk;
    while (position < file_patch.len) {
        const end = std.mem.findScalarPos(u8, file_patch, position, '\n') orelse file_patch.len;
        defer position = end + 1;
        const line = std.mem.trimEnd(u8, file_patch[position..end], "\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "@@ ")) {
            // A new hunk follows a gap of unknown lines: both sides start again.
            try hunk_spans(highlighter, arena, grammar, file_patch, &sides, budget, &found);
            sides.old.clearRetainingCapacity();
            sides.new.clearRetainingCapacity();
            sides.removes = false;
            in_hunk = true;
            continue;
        }
        if (!in_hunk) continue;
        const piece: Piece = .{ .start = @intCast(position + 1), .len = @intCast(line.len - 1) };
        switch (line[0]) {
            ' ' => {
                try sides.old.append(arena, piece);
                try sides.new.append(arena, piece);
            },
            '-' => {
                try sides.old.append(arena, piece);
                sides.removes = true;
            },
            '+' => try sides.new.append(arena, piece),
            else => {},
        }
    }
    try hunk_spans(highlighter, arena, grammar, file_patch, &sides, budget, &found);
    return found.items;
}

/// Fills missing display metadata on historical items without replacing stored spans.
pub fn enrich_item_json(
    highlighter: *Highlighter,
    arena: Allocator,
    item_json: []const u8,
) Allocator.Error![]const u8 {
    switch (fast_item_kind(item_json)) {
        .skip => return item_json,
        .agent_message => {
            if (data_has_key(item_json, "x-ymir/highlight")) return item_json;
            if (std.mem.find(u8, item_json, "```") == null and
                std.mem.find(u8, item_json, "~~~") == null)
            {
                return item_json;
            }
        },
        .tool_call => {
            if (data_has_key(item_json, "x-ymir/presentation")) return item_json;
        },
        .fallback => {},
    }
    const root = object_of(arena, item_json) orelse return item_json;
    const kind = std.meta.stringToEnum(protocol.ItemKind, string_of(root, "kind") orelse
        return item_json) orelse return item_json;
    const data = inner_object(root, "data") orelse return item_json;
    const has_spans = data.get("x-ymir/highlight") != null;
    var presentation: ?protocol.Presentation = null;
    const highlights: []const protocol.Highlight = switch (kind) {
        .agent_message => blk: {
            if (has_spans) return item_json;
            const text = string_of(data, "text") orelse return item_json;
            break :blk try message_highlights(highlighter, arena, text);
        },
        .tool_call => blk: {
            if (data.get("x-ymir/presentation") != null) return item_json;
            const status_text = string_of(root, "status") orelse return item_json;
            const status = std.meta.stringToEnum(protocol.ItemStatus, status_text) orelse
                return item_json;
            if (status == .running) return item_json;
            const tool = string_of(data, "tool") orelse return item_json;
            const found = try present_fields(
                highlighter,
                arena,
                tool,
                inner_object(data, "args"),
                string_of(data, "output") orelse "",
                inner_object(data, "result"),
                status == .failed,
            );
            presentation = found.presentation;
            break :blk if (has_spans) &.{} else found.highlights;
        },
        else => return item_json,
    };
    if (presentation == null and highlights.len == 0) return item_json;
    const data_close = find_data_close(item_json) orelse return item_json;
    var encoded: std.Io.Writer.Allocating = .init(arena);
    const w = &encoded.writer;
    w.writeAll(item_json[0..data_close]) catch return error.OutOfMemory;
    const needs_comma = !is_empty_object_before(item_json, data_close);
    if (needs_comma) w.writeByte(',') catch return error.OutOfMemory;
    if (presentation) |kind_of_output| {
        w.print("\"x-ymir/presentation\":\"{t}\"", .{kind_of_output}) catch
            return error.OutOfMemory;
        if (highlights.len == 0) {
            w.writeAll(item_json[data_close..]) catch return error.OutOfMemory;
            return encoded.written();
        }
        w.writeByte(',') catch return error.OutOfMemory;
    }
    w.writeAll("\"x-ymir/highlight\":[") catch return error.OutOfMemory;
    for (highlights, 0..) |entry, hi| {
        if (hi > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.print("{{\"field\":\"{s}\"", .{@tagName(entry.field)}) catch return error.OutOfMemory;
        if (entry.index != 0) {
            w.print(",\"index\":{d}", .{entry.index}) catch return error.OutOfMemory;
        }
        w.writeAll(",\"spans\":[") catch return error.OutOfMemory;
        for (entry.spans, 0..) |sp, si| {
            if (si > 0) w.writeByte(',') catch return error.OutOfMemory;
            w.print("[{d},{d},{d}]", .{ sp[0], sp[1], sp[2] }) catch return error.OutOfMemory;
        }
        w.writeAll("]}") catch return error.OutOfMemory;
    }
    w.writeByte(']') catch return error.OutOfMemory;
    w.writeAll(item_json[data_close..]) catch return error.OutOfMemory;
    return encoded.written();
}

/// Finds the byte index of the closing `}` of the top-level `"data"` object in a JSON object.
const FastKind = enum { skip, agent_message, tool_call, fallback };

fn fast_item_kind(json: []const u8) FastKind {
    var i: usize = 0;
    while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
    if (i >= json.len or json[i] != '{') return .fallback;
    i += 1;
    while (i < json.len) {
        while (i < json.len and (std.ascii.isWhitespace(json[i]) or json[i] == ',')) : (i += 1) {}
        if (i >= json.len or json[i] == '}') return .fallback;
        if (json[i] != '"') return .fallback;
        const key_start = i + 1;
        const key_end = skip_json_string(json, i) orelse return .fallback;
        const key = json[key_start .. key_end - 1];
        if (std.mem.findScalar(u8, key, '\\') != null) return .fallback;
        i = key_end;
        while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
        if (i >= json.len or json[i] != ':') return .fallback;
        i += 1;
        while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
        if (std.mem.eql(u8, key, "kind")) {
            if (i >= json.len or json[i] != '"') return .fallback;
            const val_end = skip_json_string(json, i) orelse return .fallback;
            const val = json[i + 1 .. val_end - 1];
            if (std.mem.findScalar(u8, val, '\\') != null) return .fallback;
            const kind = std.meta.stringToEnum(protocol.ItemKind, val) orelse return .skip;
            return switch (kind) {
                .agent_message => .agent_message,
                .tool_call => .tool_call,
                else => .skip,
            };
        }
        i = skip_json_value(json, i) orelse return .fallback;
    }
    return .fallback;
}

/// Checks whether the top-level `"data"` JSON object contains `wanted` without allocating a DOM.
fn data_has_key(json: []const u8, wanted: []const u8) bool {
    var i: usize = 0;
    while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
    if (i >= json.len or json[i] != '{') return false;
    i += 1;
    while (i < json.len) {
        while (i < json.len and (std.ascii.isWhitespace(json[i]) or json[i] == ',')) : (i += 1) {}
        if (i >= json.len or json[i] == '}') return false;
        if (json[i] != '"') return false;
        const key_start = i + 1;
        const key_end = skip_json_string(json, i) orelse return false;
        const key = json[key_start .. key_end - 1];
        i = key_end;
        while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
        if (i >= json.len or json[i] != ':') return false;
        i += 1;
        while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
        if (std.mem.eql(u8, key, "data")) {
            if (i >= json.len or json[i] != '{') return false;
            i += 1;
            while (i < json.len) {
                while (i < json.len and
                    (std.ascii.isWhitespace(json[i]) or json[i] == ',')) : (i += 1)
                {}
                if (i >= json.len or json[i] == '}') return false;
                if (json[i] != '"') return false;
                const d_start = i + 1;
                const d_end = skip_json_string(json, i) orelse return false;
                const d_key = json[d_start .. d_end - 1];
                i = d_end;
                while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
                if (i >= json.len or json[i] != ':') return false;
                i += 1;
                while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
                if (std.mem.eql(u8, d_key, wanted)) return true;
                i = skip_json_value(json, i) orelse return false;
            }
            return false;
        }
        i = skip_json_value(json, i) orelse return false;
    }
    return false;
}

fn find_data_close(json: []const u8) ?usize {
    var i: usize = 0;
    while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
    if (i >= json.len or json[i] != '{') return null;
    i += 1;
    while (i < json.len) {
        while (i < json.len and (std.ascii.isWhitespace(json[i]) or json[i] == ',')) : (i += 1) {}
        if (i >= json.len or json[i] == '}') return null;
        if (json[i] != '"') return null;
        const key_start = i + 1;
        const key_end = skip_json_string(json, i) orelse return null;
        const key = json[key_start .. key_end - 1];
        i = key_end;
        while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
        if (i >= json.len or json[i] != ':') return null;
        i += 1;
        while (i < json.len and std.ascii.isWhitespace(json[i])) : (i += 1) {}
        if (std.mem.eql(u8, key, "data")) {
            if (i >= json.len or json[i] != '{') return null;
            const val_end = skip_json_value(json, i) orelse return null;
            return if (val_end > 0 and json[val_end - 1] == '}') val_end - 1 else null;
        }
        i = skip_json_value(json, i) orelse return null;
    }
    return null;
}

fn is_empty_object_before(json: []const u8, close_pos: usize) bool {
    var i = close_pos;
    while (i > 0) {
        i -= 1;
        if (!std.ascii.isWhitespace(json[i])) return json[i] == '{';
    }
    return true;
}

fn skip_json_string(json: []const u8, start: usize) ?usize {
    if (start >= json.len or json[start] != '"') return null;
    var i = start + 1;
    while (i < json.len) {
        if (json[i] == '\\') {
            i += 2;
            continue;
        }
        if (json[i] == '"') return i + 1;
        i += 1;
    }
    return null;
}

fn skip_json_value(json: []const u8, start: usize) ?usize {
    if (start >= json.len) return null;
    switch (json[start]) {
        '"' => return skip_json_string(json, start),
        '{', '[' => {
            var depth: usize = 0;
            var i = start;
            while (i < json.len) {
                switch (json[i]) {
                    '"' => i = skip_json_string(json, i) orelse return null,
                    '{', '[' => {
                        depth += 1;
                        i += 1;
                    },
                    '}', ']' => {
                        if (depth == 0) return null;
                        depth -= 1;
                        i += 1;
                        if (depth == 0) return i;
                    },
                    else => i += 1,
                }
            }
            return null;
        },
        else => {
            var i = start;
            while (i < json.len) : (i += 1) {
                switch (json[i]) {
                    ',', '}', ']', ' ', '\t', '\r', '\n' => return i,
                    else => {},
                }
            }
            return i;
        },
    }
}

/// The object a JSON text holds; null: not JSON or not an object.
fn object_of(arena: Allocator, json: []const u8) ?std.json.ObjectMap {
    if (json.len == 0) return null;
    const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{}) catch return null;
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn inner_object(object: std.json.ObjectMap, name: []const u8) ?std.json.ObjectMap {
    return switch (object.get(name) orelse return null) {
        .object => |inner| inner,
        else => null,
    };
}

fn string_of(object: ?std.json.ObjectMap, name: []const u8) ?[]const u8 {
    return switch ((object orelse return null).get(name) orelse return null) {
        .string => |string| string,
        else => null,
    };
}
