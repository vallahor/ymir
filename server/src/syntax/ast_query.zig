//! Level 2 on-demand AST query engine (`from="ast"`).
//! Compiles and executes tree-sitter S-expression queries with capture extraction,
//! `inside` / `not_inside` ancestor and enclosing-symbol filters, literal pre-filtering,
//! and runtime `did_you_mean` node-kind recovery using `ts_language_node_kind_*`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const ts = @import("ts.zig");
const Finder = @import("../scout/finder.zig");
const Stop = @import("../search/stop.zig");

pub const MATCHES_MAX: u32 = 2048;
pub const CURSOR_ITERS_MAX: u32 = 65_536;
pub const CAPTURES_MAX: u32 = 32;
pub const SUGGESTIONS_MAX: usize = 5;
const ANCESTORS_MAX: u32 = 128;

pub const Capture = struct {
    name: []const u8,
    text: []const u8,
    kind: []const u8,
    line: u32,
    end_line: u32,
};

pub const AstMatch = struct {
    path: []const u8,
    line: u32,
    end_line: u32,
    node_kind: []const u8,
    enclosing: []const u8,
    text: []const u8,
    captures: []const Capture,
};

pub const QueryOptions = struct {
    inside: []const []const u8 = &.{},
    not_inside: []const []const u8 = &.{},
    matches_max: u32 = MATCHES_MAX,
    stop: ?Stop = null,
};

pub const CompileFailure = struct {
    error_type: ts.QueryError,
    offset: u32,
    token: []const u8,
    message: []const u8,
    suggestions: []const []const u8,
};

pub const CompiledQuery = struct {
    query: *ts.Query,
    capture_names: []const []const u8,

    pub fn deinit(self: *CompiledQuery) void {
        ts.ts_query_delete(self.query);
        self.* = undefined;
    }
};

pub const CompileOutcome = union(enum) {
    ok: CompiledQuery,
    failed: CompileFailure,
};

const Predicate = enum {
    @"eq?",
    @"not-eq?",
    @"any-of?",
    @"not-any-of?",
    @"contains?",
    @"not-contains?",
    @"prefix?",
    @"suffix?",
};

/// Compiles a tree-sitter S-expression `source` for `language`.
/// When `ts_query_new` reports `.node_type`, enumerates named node kinds of `language`
/// and populates `suggestions` with closest matches (`did_you_mean`).
pub fn compile(
    arena: Allocator,
    language: *const ts.Language,
    source: []const u8,
) Allocator.Error!CompileOutcome {
    if (source.len == 0 or source.len > std.math.maxInt(u32)) {
        return .{ .failed = .{
            .error_type = .syntax,
            .offset = 0,
            .token = "",
            .message = "AST match query must be a nonempty S-expression",
            .suggestions = &.{},
        } };
    }
    var err_offset: u32 = 0;
    var err_type: ts.QueryError = .none;
    const raw = ts.ts_query_new(
        language,
        source.ptr,
        @intCast(source.len),
        &err_offset,
        &err_type,
    );
    if (raw) |query| {
        errdefer ts.ts_query_delete(query);
        const count = ts.ts_query_capture_count(query);
        const names = try arena.alloc([]const u8, count);
        for (0..count) |i| {
            var name_len: u32 = 0;
            const ptr = ts.ts_query_capture_name_for_id(query, @intCast(i), &name_len);
            names[i] = try arena.dupe(u8, ptr[0..name_len]);
        }
        return .{ .ok = .{ .query = query, .capture_names = names } };
    }

    const token = token_at(source, err_offset);
    const suggestions: []const []const u8 = switch (err_type) {
        .node_type => try suggest_node_kinds(arena, language, token, SUGGESTIONS_MAX),
        else => &.{},
    };
    const msg = try format_compile_error(arena, err_type, err_offset, token, suggestions);
    return .{ .failed = .{
        .error_type = err_type,
        .offset = err_offset,
        .token = token,
        .message = msg,
        .suggestions = suggestions,
    } };
}

fn format_compile_error(
    arena: Allocator,
    err_type: ts.QueryError,
    offset: u32,
    token: []const u8,
    suggestions: []const []const u8,
) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const label = switch (err_type) {
        .node_type => "unknown AST node kind",
        .field => "unknown AST field name",
        .capture => "unknown AST capture name",
        .structure => "invalid AST query structure",
        .language => "incompatible tree-sitter language ABI",
        .syntax, .none, _ => "AST query syntax error",
    };
    if (token.len > 0) {
        w.print("{s} \"{s}\" at offset {d}", .{
            label,
            token,
            offset,
        }) catch return error.OutOfMemory;
    } else {
        w.print("{s} at offset {d}", .{ label, offset }) catch return error.OutOfMemory;
    }
    if (suggestions.len > 0) {
        w.writeAll("; did you mean: ") catch return error.OutOfMemory;
        for (suggestions, 0..) |s, idx| {
            if (idx > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(s) catch return error.OutOfMemory;
        }
        w.writeAll("?") catch return error.OutOfMemory;
    }
    return out.written();
}

/// Enumerates named node kinds of `language` and returns up to `max` closest matches.
pub fn suggest_node_kinds(
    arena: Allocator,
    language: *const ts.Language,
    needle: []const u8,
    max: usize,
) Allocator.Error![]const []const u8 {
    const count = ts.ts_language_node_kind_count(language);
    if (count == 0 or max == 0) return &.{};
    var candidates: std.ArrayList([]const u8) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    const capped: u32 = @min(count, std.math.maxInt(u16));
    for (0..capped) |i| {
        const id: u16 = @intCast(i);
        if (!ts.ts_language_node_kind_is_named(language, id)) continue;
        const ptr = ts.ts_language_node_kind_for_id(language, id) orelse continue;
        const name = std.mem.span(ptr);
        if (name.len == 0) continue;
        if (seen.contains(name)) continue;
        try seen.put(arena, name, {});
        try candidates.append(arena, name);
    }
    return did_you_mean(arena, needle, candidates.items, max);
}

/// General edit-distance + substring ranker for actionable `did_you_mean` suggestions.
pub fn did_you_mean(
    arena: Allocator,
    needle: []const u8,
    candidates: []const []const u8,
    max: usize,
) Allocator.Error![]const []const u8 {
    if (candidates.len == 0 or max == 0) return &.{};
    const Scored = struct {
        name: []const u8,
        score: u32,
        fn less(_: void, a: @This(), b: @This()) bool {
            if (a.score != b.score) return a.score < b.score;
            return std.mem.order(u8, a.name, b.name) == .lt;
        }
    };
    var scored: std.ArrayList(Scored) = .empty;
    const max_dist: u32 = @max(3, @as(u32, @intCast(needle.len / 2 + 2)));
    for (candidates) |cand| {
        const dist = edit_distance_ci(needle, cand);
        const sub = contains_ci(cand, needle) or contains_ci(needle, cand);
        if (!sub and dist > max_dist and needle.len > 0) continue;
        // Substring matches get a strong priority bonus over pure edit distance.
        const score: u32 = if (sub)
            @min(dist, 2)
        else
            dist + 3;
        try scored.append(arena, .{ .name = cand, .score = score });
    }
    if (scored.items.len == 0 and needle.len == 0) {
        for (candidates[0..@min(candidates.len, max)]) |cand| {
            try scored.append(arena, .{ .name = cand, .score = 0 });
        }
    }
    std.mem.sort(Scored, scored.items, {}, Scored.less);
    const keep = @min(scored.items.len, max);
    const result = try arena.alloc([]const u8, keep);
    for (0..keep) |i| result[i] = try arena.dupe(u8, scored.items[i].name);
    return result;
}

/// Extracts mandatory literal substrings from an S-expression `match` query.
/// Soundly returns empty for multi-pattern queries, alternations, optional groups,
/// negated predicates, and multi-argument predicates.
pub fn extract_literals(
    arena: Allocator,
    match_source: []const u8,
) Allocator.Error![]const []const u8 {
    const Entry = struct { text: []const u8, depth: u32 };
    var entries: std.ArrayList(Entry) = .empty;
    var i: usize = 0;
    var paren_depth: u32 = 0;
    var bracket_depth: u32 = 0;
    var top_patterns: u32 = 0;

    var in_pred = false;
    var pred_depth: u32 = 0;
    var pred_positive = false;
    var pred_capture_args: u32 = 0;
    var pred_string_args: u32 = 0;
    var pred_other_args: u32 = 0;
    var pred_literal: ?[]const u8 = null;

    while (i < match_source.len) {
        const ch = match_source[i];
        if (std.ascii.isWhitespace(ch)) {
            i += 1;
            continue;
        }
        if (ch == ';') {
            while (i < match_source.len and match_source[i] != '\n') i += 1;
            continue;
        }
        if (ch == '(') {
            if (paren_depth == 0 and bracket_depth == 0) {
                top_patterns += 1;
                if (top_patterns > 1) return &.{};
            }
            paren_depth += 1;
            i += 1;
            while (i < match_source.len and std.ascii.isWhitespace(match_source[i])) i += 1;
            if (i < match_source.len and match_source[i] == '#') {
                const start = i + 1;
                i += 1;
                while (i < match_source.len and !std.ascii.isWhitespace(match_source[i]) and
                    match_source[i] != '(' and match_source[i] != ')') i += 1;
                const pred_name = match_source[start..i];
                in_pred = true;
                pred_depth = paren_depth;
                pred_capture_args = 0;
                pred_string_args = 0;
                pred_other_args = 0;
                pred_literal = null;
                pred_positive = if (std.meta.stringToEnum(Predicate, pred_name)) |p| switch (p) {
                    .@"eq?", .@"contains?", .@"prefix?", .@"suffix?" => true,
                    else => false,
                } else false;
            }
            continue;
        }
        if (ch == ')') {
            const closing = paren_depth;
            if (in_pred and paren_depth == pred_depth) {
                if (pred_positive and bracket_depth == 0 and
                    pred_capture_args == 1 and pred_string_args == 1 and pred_other_args == 0)
                {
                    if (pred_literal) |lit| {
                        try entries.append(arena, .{ .text = lit, .depth = closing });
                    }
                }
                in_pred = false;
            }
            if (paren_depth > 0) paren_depth -= 1;
            i += 1;
            var j = i;
            while (j < match_source.len and std.ascii.isWhitespace(match_source[j])) j += 1;
            const optional = j < match_source.len and
                (match_source[j] == '?' or match_source[j] == '*');
            if (optional) {
                if (closing <= 1) return &.{};
                var keep: usize = 0;
                for (entries.items) |e| {
                    if (e.depth < closing) {
                        entries.items[keep] = e;
                        keep += 1;
                    }
                }
                entries.items.len = keep;
            }
            continue;
        }
        if (ch == '[') {
            if (paren_depth == 0 and bracket_depth == 0) {
                top_patterns += 1;
                if (top_patterns > 1) return &.{};
            }
            bracket_depth += 1;
            i += 1;
            continue;
        }
        if (ch == ']') {
            if (bracket_depth > 0) bracket_depth -= 1;
            i += 1;
            continue;
        }
        if (ch == '"') {
            if (!in_pred and paren_depth == 0 and bracket_depth == 0) {
                top_patterns += 1;
                if (top_patterns > 1) return &.{};
            }
            i += 1;
            const start = i;
            var has_escape = false;
            while (i < match_source.len and match_source[i] != '"') {
                if (match_source[i] == '\\') {
                    has_escape = true;
                    i += 1;
                    if (i < match_source.len) i += 1;
                    continue;
                }
                i += 1;
            }
            const end = i;
            if (i < match_source.len and match_source[i] == '"') i += 1;
            const lit = match_source[start..end];
            if (in_pred) {
                pred_string_args += 1;
                if (!has_escape and lit.len >= 2 and pred_string_args == 1) {
                    pred_literal = lit;
                } else {
                    pred_literal = null;
                }
            } else {
                var j = i;
                while (j < match_source.len and std.ascii.isWhitespace(match_source[j])) j += 1;
                const optional = j < match_source.len and
                    (match_source[j] == '?' or match_source[j] == '*');
                if (bracket_depth == 0 and !has_escape and !optional and lit.len >= 2) {
                    try entries.append(arena, .{ .text = lit, .depth = paren_depth });
                }
            }
            continue;
        }
        if (in_pred) {
            if (ch == '@') {
                pred_capture_args += 1;
            } else {
                pred_other_args += 1;
            }
            i += 1;
            while (i < match_source.len and !std.ascii.isWhitespace(match_source[i]) and
                match_source[i] != '(' and match_source[i] != ')' and
                match_source[i] != '"') i += 1;
            continue;
        }
        if (paren_depth == 0 and bracket_depth == 0) {
            if (ch == '@') {
                i += 1;
                while (i < match_source.len and !std.ascii.isWhitespace(match_source[i]) and
                    match_source[i] != '(' and match_source[i] != ')' and
                    match_source[i] != '[' and match_source[i] != ']') i += 1;
                continue;
            }
            if (ch == '?' or ch == '*' or ch == '+' or ch == '.') {
                i += 1;
                continue;
            }
            const tok_start = i;
            while (i < match_source.len and !std.ascii.isWhitespace(match_source[i]) and
                match_source[i] != '(' and match_source[i] != ')' and
                match_source[i] != '[' and match_source[i] != ']' and
                match_source[i] != '"') i += 1;
            const tok = match_source[tok_start..i];
            if (tok.len > 0 and tok[tok.len - 1] != ':') {
                top_patterns += 1;
                if (top_patterns > 1) return &.{};
            }
            continue;
        }
        i += 1;
    }
    const out = try arena.alloc([]const u8, entries.items.len);
    for (entries.items, 0..) |e, idx| out[idx] = e.text;
    return out;
}

/// SIMD substring search (`std.simd.suggestVectorLength(u8)` first+last byte filter) so short
/// needles (len 2..4) avoid `std.mem.findPosLinear`'s scalar scan across multi-megabyte buffers.
pub fn fast_find(haystack: []const u8, needle: []const u8) ?usize {
    if (needle.len == 0) return 0;
    if (needle.len > haystack.len) return null;
    if (needle.len == 1) return std.mem.findScalar(u8, haystack, needle[0]);
    const lane_count: usize = comptime std.simd.suggestVectorLength(u8) orelse 16;
    const Vec = @Vector(lane_count, u8);
    const MaskInt = @Int(.unsigned, lane_count);
    const first_v: Vec = @splat(needle[0]);
    const last_idx = needle.len - 1;
    const last_v: Vec = @splat(needle[last_idx]);
    const limit = haystack.len - needle.len + 1;
    var i: usize = 0;
    while (i + lane_count <= limit) : (i += lane_count) {
        const a: Vec = haystack[i..][0..lane_count].*;
        const b: Vec = haystack[i + last_idx ..][0..lane_count].*;
        const hits = (a == first_v) & (b == last_v);
        var m: MaskInt = @bitCast(hits);
        while (m != 0) {
            const off: usize = @ctz(m);
            const pos = i + off;
            if (needle.len <= 2 or
                std.mem.eql(u8, haystack[pos + 1 .. pos + last_idx], needle[1..last_idx]))
            {
                return pos;
            }
            m &= m - 1;
        }
    }
    while (i < limit) : (i += 1) {
        if (haystack[i] == needle[0] and haystack[i + last_idx] == needle[last_idx]) {
            if (needle.len <= 2 or
                std.mem.eql(u8, haystack[i + 1 .. i + last_idx], needle[1..last_idx]))
            {
                return i;
            }
        }
    }
    return null;
}

/// Fast byte-level pre-filter: returns true iff every required literal appears in `data`.
pub fn file_passes_prefilter(data: []const u8, literals: []const []const u8) bool {
    for (literals) |lit| {
        if (lit.len == 0) continue;
        if (fast_find(data, lit) == null) return false;
    }
    return true;
}

const CursorWatch = struct {
    stop: Stop,
    ended: ?Stop.Error = null,

    fn query_progress(state: *ts.QueryCursorState) callconv(.c) bool {
        const watch: *CursorWatch = @ptrCast(@alignCast(state.payload.?));
        watch.stop.check() catch |err| {
            watch.ended = err;
            return true;
        };
        return false;
    }
};

/// Executes a compiled AST query over `tree` and returns normalized `AstMatch` rows.
pub fn execute(
    arena: Allocator,
    compiled: CompiledQuery,
    tree: *const ts.Tree,
    source: []const u8,
    path: []const u8,
    defs: []const Finder.Def,
    opts: QueryOptions,
) Allocator.Error![]const AstMatch {
    const cursor = ts.ts_query_cursor_new() orelse return &.{};
    defer ts.ts_query_cursor_delete(cursor);

    var watch: CursorWatch = undefined;
    var cursor_opts: ts.QueryCursorOptions = undefined;
    if (opts.stop) |stop| {
        watch = .{ .stop = stop };
        cursor_opts = .{
            .payload = &watch,
            .progress_callback = CursorWatch.query_progress,
        };
        ts.ts_query_cursor_exec_with_options(
            cursor,
            compiled.query,
            ts.ts_tree_root_node(tree),
            &cursor_opts,
        );
    } else {
        ts.ts_query_cursor_exec(cursor, compiled.query, ts.ts_tree_root_node(tree));
    }

    var rows: std.ArrayList(AstMatch) = .empty;
    var match: ts.QueryMatch = undefined;
    var seen: u32 = 0;
    var iters: u32 = 0;

    while (seen < opts.matches_max and iters < CURSOR_ITERS_MAX and
        ts.ts_query_cursor_next_match(cursor, &match)) : (iters += 1)
    {
        if (!predicates_pass(compiled.query, match, source)) continue;
        const cap_count = @min(match.capture_count, CAPTURES_MAX);
        if (cap_count == 0) continue;

        const primary = match.captures[0].node;
        const start_line = ts.ts_node_start_point(primary).row + 1;
        const end_line = ts.ts_node_end_point(primary).row + 1;
        const enclosing = enclosing_of(defs, start_line);

        if (opts.inside.len > 0 and !matches_any_scope(primary, enclosing, opts.inside)) {
            continue;
        }
        if (opts.not_inside.len > 0 and matches_any_scope(primary, enclosing, opts.not_inside)) {
            continue;
        }

        const caps = try arena.alloc(Capture, cap_count);
        for (0..cap_count) |idx| {
            const c = match.captures[idx];
            const cname = if (c.index < compiled.capture_names.len)
                compiled.capture_names[c.index]
            else
                "";
            caps[idx] = .{
                .name = cname,
                .text = ts.text(c.node, source),
                .kind = ts.kind(c.node),
                .line = ts.ts_node_start_point(c.node).row + 1,
                .end_line = ts.ts_node_end_point(c.node).row + 1,
            };
        }

        try rows.append(arena, .{
            .path = path,
            .line = start_line,
            .end_line = end_line,
            .node_kind = ts.kind(primary),
            .enclosing = enclosing.name,
            .text = ts.text(primary, source),
            .captures = caps,
        });
        seen += 1;
    }

    return rows.items;
}

const Enclosing = struct {
    name: []const u8 = "",
    kind: []const u8 = "",
};

fn enclosing_of(defs: []const Finder.Def, line: u32) Enclosing {
    var best: Enclosing = .{};
    var best_span: u32 = std.math.maxInt(u32);
    for (defs) |def| {
        if (def.first <= line and line <= def.last) {
            const span = def.last - def.first;
            if (span <= best_span) {
                best_span = span;
                best = .{ .name = def.name, .kind = @tagName(def.kind) };
            }
        }
    }
    return best;
}

fn matches_any_scope(node: ts.Node, enclosing: Enclosing, targets: []const []const u8) bool {
    for (targets) |target| {
        if (enclosing.name.len > 0 and std.mem.eql(u8, enclosing.name, target)) return true;
        if (enclosing.kind.len > 0 and std.mem.eql(u8, enclosing.kind, target)) return true;
    }
    var cur = ts.ts_node_parent(node);
    var depth: u32 = 0;
    while (!ts.ts_node_is_null(cur) and depth < ANCESTORS_MAX) : (depth += 1) {
        const k = ts.kind(cur);
        for (targets) |target| {
            if (std.mem.eql(u8, k, target)) return true;
        }
        cur = ts.ts_node_parent(cur);
    }
    return false;
}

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
        var matched = false;
        for (args[1..]) |arg| {
            const value = switch (arg.type) {
                .string => string_value(query, arg.value_id),
                .capture => capture_text(match, arg.value_id, data) orelse "",
                .done => "",
            };
            const hit = switch (known) {
                .@"eq?", .@"not-eq?", .@"any-of?", .@"not-any-of?" => std.mem.eql(
                    u8,
                    subject,
                    value,
                ),
                .@"contains?", .@"not-contains?" => std.mem.find(u8, subject, value) != null,
                .@"prefix?" => std.mem.startsWith(u8, subject, value),
                .@"suffix?" => std.mem.endsWith(u8, subject, value),
            };
            matched = matched or hit;
        }
        const pass = switch (known) {
            .@"eq?", .@"any-of?", .@"contains?", .@"prefix?", .@"suffix?" => matched,
            .@"not-eq?", .@"not-any-of?", .@"not-contains?" => !matched,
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

fn token_at(source: []const u8, offset: u32) []const u8 {
    if (offset >= source.len) return "";
    var start: usize = offset;
    while (start < source.len and !is_ident_char(source[start])) {
        if (source[start] == ')' or source[start] == '\n') break;
        start += 1;
    }
    var end = start;
    while (end < source.len and is_ident_char(source[end])) end += 1;
    return source[start..end];
}

fn is_ident_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

/// Bounded case-insensitive Levenshtein edit distance (caps strings at 64 bytes).
pub fn edit_distance_ci(a_raw: []const u8, b_raw: []const u8) u32 {
    const MAX_LEN = 64;
    const a = a_raw[0..@min(a_raw.len, MAX_LEN)];
    const b = b_raw[0..@min(b_raw.len, MAX_LEN)];
    if (a.len == 0) return @intCast(b.len);
    if (b.len == 0) return @intCast(a.len);

    var prev: [MAX_LEN + 1]u32 = undefined;
    var curr: [MAX_LEN + 1]u32 = undefined;
    for (0..b.len + 1) |j| prev[j] = @intCast(j);
    for (a, 0..) |ca, i| {
        curr[0] = @intCast(i + 1);
        const la = std.ascii.toLower(ca);
        for (b, 0..) |cb, j| {
            const lb = std.ascii.toLower(cb);
            const cost: u32 = if (la == lb) 0 else 1;
            const del = prev[j + 1] + 1;
            const ins = curr[j] + 1;
            const sub = prev[j] + cost;
            curr[j + 1] = @min(@min(del, ins), sub);
        }
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

test "ast_query: unknown node kind returns did_you_mean suggestions via ts_language_node_kind_*" {
    const grammars = @import("grammars.zig");
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lang = grammars.builtin_grammar(.zig).language;
    const outcome = try compile(arena, lang, "(function_decl name: (identifier) @n)");
    switch (outcome) {
        .ok => return error.TestUnexpectedResult,
        .failed => |f| {
            try std.testing.expectEqual(ts.QueryError.node_type, f.error_type);
            try std.testing.expectEqualStrings("function_decl", f.token);
            try std.testing.expect(f.suggestions.len > 0);
            var found_fn = false;
            for (f.suggestions) |s| {
                if (std.mem.eql(u8, s, "function_declaration")) found_fn = true;
            }
            try std.testing.expect(found_fn);
            try std.testing.expect(std.mem.find(u8, f.message, "did you mean") != null);
        },
    }
}

test "ast_query: extract_literals and file_passes_prefilter skip non-matching files" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const q = "(call_expression function: (identifier) @fn (#eq? @fn \"run_query\"))";
    const lits = try extract_literals(arena, q);
    try std.testing.expectEqual(@as(usize, 1), lits.len);
    try std.testing.expectEqualStrings("run_query", lits[0]);
    try std.testing.expect(file_passes_prefilter("pub fn main() { run_query(); }", lits));
    try std.testing.expect(!file_passes_prefilter("pub fn main() { other(); }", lits));
}

test "ast_query: SIMD fast_find matches std.mem.find across edge and seeded random inputs" {
    const cases = [_]struct { h: []const u8, n: []const u8 }{
        .{ .h = "", .n = "" },
        .{ .h = "", .n = "a" },
        .{ .h = "abc", .n = "" },
        .{ .h = "abc", .n = "abcd" },
        .{ .h = "0123456789abcdefymui", .n = "ymui" },
        .{ .h = "ymui0123456789abcdef", .n = "ymui" },
        .{ .h = "0123456789abcdeymu", .n = "ymui" },
        .{ .h = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab", .n = "aab" },
        .{ .h = "0123456789abcdef0123456789abcdefxy", .n = "xy" },
    };
    for (cases) |c| {
        try std.testing.expectEqual(std.mem.find(u8, c.h, c.n), fast_find(c.h, c.n));
    }
    var prng: std.Random.DefaultPrng = .init(0x5eed_cafe_1234_5678);
    const rng = prng.random();
    const alphabet = "abcdeymui_";
    var hbuf: [128]u8 = undefined;
    var nbuf: [12]u8 = undefined;
    for (0..500) |_| {
        const hlen = rng.intRangeAtMost(usize, 0, hbuf.len);
        const nlen = rng.intRangeAtMost(usize, 0, nbuf.len);
        for (hbuf[0..hlen]) |*b| b.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        for (nbuf[0..nlen]) |*b| b.* = alphabet[rng.uintLessThan(usize, alphabet.len)];
        const expected = std.mem.find(u8, hbuf[0..hlen], nbuf[0..nlen]);
        const actual = fast_find(hbuf[0..hlen], nbuf[0..nlen]);
        try std.testing.expectEqual(expected, actual);
    }
}
