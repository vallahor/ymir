//! Native Zig Module Dependency & Call Graph Virtual Tables (`imports`, `callers`).
//! Zero external processes: extracts cross-language imports and call sites via
//! `syntax/universal.zig` (Tree-sitter + `line_finder` fallback), enforces strict path
//! supports `where`/`select`/`group`/`agg`/`order`/`limit`
//! for reverse dependencies, fan-in, fan-out, and module edges, and renders TOON 4.4 / `fx2`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const universal = @import("../syntax/universal.zig");
const ts = @import("../syntax/ts.zig");
const line_finder = @import("line_finder.zig");
const Stop = @import("../search/stop.zig");
const file_query = @import("file_query.zig");
const query_next = @import("query_next.zig");

pub const CellValue = file_query.CellValue;
pub const Row = file_query.Row;
pub const Bounds = file_query.Bounds;
pub const QueryResult = file_query.QueryResult;

/// Closed set of dependency/call graph virtual tables.
pub const GraphTable = enum {
    imports,
    callers,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const raw = @typeInfo(GraphTable).@"enum".field_names;
        var names: [raw.len][]const u8 = undefined;
        for (raw, 0..) |n, i| names[i] = n;
        const final = names;
        break :blk &final;
    };
};

/// The columns of each graph table, for `where`, `select` and `schema=true`.
pub fn table_columns(table: GraphTable) []const []const u8 {
    return switch (table) {
        .imports => &.{ "path", "line", "target", "kind", "resolved_path" },
        .callers => &.{ "path", "line", "enclosing", "callee", "snippet" },
    };
}

pub fn is_graph_table(name: []const u8) bool {
    return std.meta.stringToEnum(GraphTable, name) != null;
}

pub const QueryRequest = struct {
    table: GraphTable,
    path: []const u8 = ".",
    /// Explicit repo-relative file list (e.g. from `qid` pipelining). When non-empty, skips walk.
    files: []const []const u8 = &.{},
    /// Optional callee symbol filter for `callers` (matches exact or `.callee`/`::callee` suffix).
    callee: []const u8 = "",
    /// Optional multi-callee filter for `callers` (OR across exact or `.callee`/`::callee`).
    callees: []const []const u8 = &.{},
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: ?bool = null,
    stop: ?Stop = null,
};

/// Executes a module dependency or call graph query from a JSON request object.
pub fn execute_json(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    request: JsonValue,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (request != .object) {
        return file_query.fail_result(
            "Error: dep_graph: request must be a JSON object.\n" ++
                "Next step: query{from=\"imports\", path=\".\"}",
        );
    }
    const obj = request.object;
    const table = blk: {
        if (obj.get("from")) |from_val| if (from_val == .string) {
            if (std.meta.stringToEnum(GraphTable, from_val.string)) |known| break :blk known;
        };
        return file_query.fail_result(try query_next.unknown_source_error(
            arena,
            "dep_graph",
            obj,
            GraphTable.ALL_NAMES,
            "imports",
        ));
    };

    const path_spec = if (obj.get("path")) |v|
        (if (v == .string and v.string.len > 0) v.string else ".")
    else
        ".";
    const files = try file_query.parse_string_array(arena, obj.get("files"));
    var callee: []const u8 = "";
    var callees = try file_query.parse_string_array(arena, obj.get("callees"));
    if (obj.get("callee")) |v| {
        if (v == .string) {
            callee = v.string;
        } else if (v == .array and callees.len == 0) {
            callees = try file_query.parse_string_array(arena, v);
        }
    }
    const select = try file_query.parse_string_array(arena, obj.get("select"));
    const group = try file_query.parse_string_array(arena, obj.get("group"));
    const order = try file_query.parse_string_array(arena, obj.get("order"));
    const limit: ?u32 = if (obj.get("limit")) |v| switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => null,
    } else null;
    const offset: u32 = if (obj.get("offset")) |v| switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => 0,
    } else 0;
    const grouped_output: ?bool = if (obj.get("grouped")) |v|
        (if (v == .bool) v.bool else null)
    else
        null;

    return execute(io, arena, root_dir, .{
        .table = table,
        .path = path_spec,
        .files = files,
        .callee = callee,
        .callees = callees,
        .where = obj.get("where"),
        .select = select,
        .group = group,
        .agg = obj.get("agg"),
        .order = order,
        .limit = limit,
        .offset = offset,
        .grouped_output = grouped_output,
    }, bounds);
}

/// Executes a typed module dependency or call graph query.
pub fn execute(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const prefilter: CalleePrefilter = if (req.table == .callers)
        try extract_callee_prefilters(arena, req.callee, req.callees, req.where)
    else
        .{};
    var disc_bounds = bounds;
    if (prefilter.needles.len == 1) {
        disc_bounds.contains_filter = prefilter.needles[0];
    } else if (prefilter.needles.len > 1) {
        disc_bounds.contains_any = prefilter.needles;
    }
    const discovered = try file_query.discover_files(
        io,
        arena,
        root_dir,
        req.path,
        req.files,
        null,
        disc_bounds,
    );
    if (discovered.error_text.len > 0) {
        return file_query.fail_result(discovered.error_text);
    }

    var raw_rows: std.ArrayList(Row) = .empty;
    var scan_truncated = discovered.truncated;
    var fallback_files: usize = 0;
    var fallback_kind: FallbackKind = .none;

    switch (req.table) {
        .imports => {
            var resolve_cache: std.StringHashMapUnmanaged([]const u8) = .empty;
            for (discovered.files) |file| {
                if (raw_rows.items.len >= bounds.rows_max) {
                    scan_truncated = true;
                    break;
                }
                const imp_res = try universal.extract_imports_with_fallback_info(
                    arena,
                    file.path,
                    file.content,
                    req.stop,
                );
                if (imp_res.used_fallback and imp_res.rows.len > 0) {
                    fallback_files += 1;
                    fallback_kind = fallback_kind.merge(
                        if (imp_res.parse_failed) .parse_failed else .no_grammar,
                    );
                }
                for (imp_res.rows) |imp| {
                    if (raw_rows.items.len >= bounds.rows_max) {
                        scan_truncated = true;
                        break;
                    }
                    const resolved = try resolve_import_target(
                        io,
                        arena,
                        root_dir,
                        file.path,
                        imp.target,
                        imp.kind,
                        &resolve_cache,
                    );
                    var row: Row = .empty;
                    try row.put(arena, "path", .{ .string = imp.path });
                    try row.put(arena, "line", .{ .int = @intCast(imp.line) });
                    try row.put(arena, "target", .{ .string = imp.target });
                    try row.put(arena, "kind", .{ .string = @tagName(imp.kind) });
                    try row.put(arena, "resolved_path", .{ .string = resolved });
                    try raw_rows.append(arena, row);
                }
            }

            const grouped_imports = req.grouped_output orelse (req.group.len == 0);
            const result = try file_query.run_pipeline(
                arena,
                raw_rows.items,
                table_columns(.imports),
                "imports",
                discovered.files.len,
                scan_truncated,
                .{
                    .where = req.where,
                    .select = req.select,
                    .group = req.group,
                    .agg = req.agg,
                    .order = req.order,
                    .limit = req.limit,
                    .offset = req.offset,
                    .grouped_output = grouped_imports,
                    .raw_tail_col = null,
                },
                bounds,
            );
            return append_fallback_note(arena, result, fallback_files, fallback_kind);
        },
        .callers => {
            const body_cap = bounds.effective_body_bytes();
            // Optional literal prefilter when callee is known
            for (discovered.files) |file| {
                if (raw_rows.items.len >= bounds.rows_max) {
                    scan_truncated = true;
                    break;
                }
                if (prefilter.needles.len > 0 and
                    !content_has_any(file.content, prefilter.needles))
                {
                    continue;
                }

                const call_filter: universal.NameFilter = if (prefilter.exact_for_ast) .{
                    .names = prefilter.needles,
                    .suffix_match = true,
                } else .{};
                const calls_res = try extract_calls_with_fallback(
                    arena,
                    file.path,
                    file.content,
                    call_filter,
                    req.stop,
                );
                var added_from_file: usize = 0;
                for (calls_res.rows) |call| {
                    if (raw_rows.items.len >= bounds.rows_max) {
                        scan_truncated = true;
                        break;
                    }
                    if (!callee_matches_request(call.callee, req.callee, req.callees)) {
                        continue;
                    }
                    var row: Row = .empty;
                    try row.put(arena, "path", .{ .string = call.path });
                    try row.put(arena, "line", .{ .int = @intCast(call.line) });
                    try row.put(arena, "enclosing", .{ .string = call.enclosing });
                    try row.put(arena, "callee", .{ .string = call.callee });
                    try row.put(arena, "snippet", .{ .string = cap_snippet(call.text, body_cap) });
                    try raw_rows.append(arena, row);
                    added_from_file += 1;
                }
                if (calls_res.used_fallback and added_from_file > 0) {
                    fallback_files += 1;
                    fallback_kind = fallback_kind.merge(
                        if (calls_res.parse_failed) .parse_failed else .no_grammar,
                    );
                }
            }

            const grouped_out = req.grouped_output orelse (req.group.len == 0);
            const result = try file_query.run_pipeline(
                arena,
                raw_rows.items,
                table_columns(.callers),
                "callers",
                discovered.files.len,
                scan_truncated,
                .{
                    .where = req.where,
                    .select = req.select,
                    .group = req.group,
                    .agg = req.agg,
                    .order = req.order,
                    .limit = req.limit,
                    .offset = req.offset,
                    .grouped_output = grouped_out,
                    .raw_tail_col = "snippet",
                },
                bounds,
            );
            if (result.failed or !grouped_out or req.select.len > 0 or req.group.len > 0) {
                return append_fallback_note(arena, result, fallback_files, fallback_kind);
            }
            // Re-render grouped callers with the exact fx2 header:
            // `"path"[n]{line,enclosing,snippet:raw}:` while preserving all 5 columns in `.rows`.
            const fx2_res = try file_query.render_toon_bounded(
                arena,
                "callers",
                result.rows,
                &.{ "path", "line", "enclosing", "snippet" },
                result.total,
                @min(req.limit orelse bounds.effective_default_limit(), bounds.max_limit),
                result.files_scanned,
                result.truncated,
                true,
                "snippet",
                .{
                    .inline_bytes_max = bounds.effective_inline_bytes(),
                    .body_bytes_max = body_cap,
                },
            );
            var out = result;
            out.text = fx2_res.text;
            out.truncated = result.truncated or fx2_res.trimmed;
            return append_fallback_note(arena, out, fallback_files, fallback_kind);
        },
    }
}

const FallbackKind = enum {
    none,
    no_grammar,
    parse_failed,
    mixed,

    fn merge(self: FallbackKind, other: FallbackKind) FallbackKind {
        if (self == .none) return other;
        if (other == .none or self == other) return self;
        return .mixed;
    }

    fn detail(self: FallbackKind) []const u8 {
        return switch (self) {
            .none, .no_grammar => "no tree-sitter grammar; approximate",
            .parse_failed => "tree-sitter parse failed; approximate",
            .mixed => "no tree-sitter grammar or parse failed; approximate",
        };
    }
};

fn append_fallback_note(
    arena: Allocator,
    result: QueryResult,
    fallback_files: usize,
    fallback_kind: FallbackKind,
) Allocator.Error!QueryResult {
    if (result.failed or fallback_files == 0) return result;
    var out = result;
    const base = std.mem.trimEnd(u8, result.text, "\n");
    out.text = try std.fmt.allocPrint(
        arena,
        "{s}\nfallback: {d} {s} used line/text fallback ({s})\n",
        .{
            base,
            fallback_files,
            if (fallback_files == 1) "file" else "files",
            fallback_kind.detail(),
        },
    );
    return out;
}

const CallsFallbackResult = struct {
    rows: []const universal.CallRow,
    used_fallback: bool,
    parse_failed: bool = false,
};

fn extract_calls_with_fallback(
    arena: Allocator,
    path: []const u8,
    source: []const u8,
    filter: universal.NameFilter,
    stop: ?Stop,
) Allocator.Error!CallsFallbackResult {
    const bounded = if (source.len > universal.SOURCE_BYTES_MAX)
        source[0..universal.SOURCE_BYTES_MAX]
    else
        source;
    const info = universal.language_for_path(path);
    var parse_failed = false;
    if (info.builtin) |builtin| {
        if (universal.parse_tree_with_stop(builtin, bounded, stop)) |tree| {
            defer ts.ts_tree_delete(tree);
            var lf: line_finder.LineFinder = .{};
            const defs = (try lf.finder().defs(arena, path, bounded)) orelse &.{};
            return .{
                .rows = try universal.extract_calls_filtered(
                    arena,
                    path,
                    bounded,
                    tree,
                    defs,
                    filter,
                ),
                .used_fallback = false,
                .parse_failed = false,
            };
        }
        parse_failed = true;
    }
    return .{
        .rows = try universal.fallback_extract_calls_filtered(arena, path, bounded, filter),
        .used_fallback = true,
        .parse_failed = parse_failed,
    };
}

fn content_has_any(haystack: []const u8, needles: []const []const u8) bool {
    for (needles) |needle| {
        if (needle.len > 0 and std.mem.find(u8, haystack, needle) != null) return true;
    }
    return false;
}

const CalleePrefilter = struct {
    needles: []const []const u8 = &.{},
    /// True when `needles` represent exact/suffix callee names (safe for AST pushdown).
    /// False for substring filters like `where={callee={contains=...}}`.
    exact_for_ast: bool = false,
};

fn extract_callee_prefilters(
    arena: Allocator,
    callee: []const u8,
    callees: []const []const u8,
    where_val: ?JsonValue,
) Allocator.Error!CalleePrefilter {
    if (callee.len > 0 or callees.len > 0) {
        var list: std.ArrayList([]const u8) = .empty;
        if (callee.len > 0) try list.append(arena, callee);
        for (callees) |c| {
            if (c.len > 0) try list.append(arena, c);
        }
        return .{ .needles = list.items, .exact_for_ast = true };
    }
    const w = where_val orelse return .{};
    if (w != .object) return .{};
    const cv = w.object.get("callee") orelse return .{};
    if (cv == .string and cv.string.len > 0) {
        const out = try arena.alloc([]const u8, 1);
        out[0] = cv.string;
        return .{ .needles = out, .exact_for_ast = true };
    }
    if (cv == .object) {
        if (cv.object.get("eq")) |eqv| {
            if (eqv == .string and eqv.string.len > 0) {
                const out = try arena.alloc([]const u8, 1);
                out[0] = eqv.string;
                return .{ .needles = out, .exact_for_ast = true };
            }
        }
        if (cv.object.get("contains")) |cnt| {
            if (cnt == .string and cnt.string.len > 0) {
                const out = try arena.alloc([]const u8, 1);
                out[0] = cnt.string;
                return .{ .needles = out, .exact_for_ast = false };
            }
        }
        if (cv.object.get("one_of") orelse cv.object.get("in")) |lv| {
            if (lv == .array and lv.array.items.len > 0) {
                var list: std.ArrayList([]const u8) = .empty;
                for (lv.array.items) |item| {
                    if (item != .string or item.string.len == 0) return .{};
                    try list.append(arena, item.string);
                }
                return .{ .needles = list.items, .exact_for_ast = true };
            }
        }
    }
    return .{};
}

fn callee_matches_request(
    actual: []const u8,
    callee: []const u8,
    callees: []const []const u8,
) bool {
    if (callee.len == 0 and callees.len == 0) return true;
    if (callee.len > 0 and callee_matches(actual, callee)) return true;
    for (callees) |wanted| {
        if (wanted.len > 0 and callee_matches(actual, wanted)) return true;
    }
    return false;
}

fn callee_matches(actual: []const u8, wanted: []const u8) bool {
    if (std.mem.eql(u8, actual, wanted)) return true;
    // Match qualified calls like `obj.foo` or `ns::foo` when searching for `foo`.
    if (std.mem.findAny(u8, wanted, ".:") == null and actual.len > wanted.len) {
        if (std.mem.endsWith(u8, actual, wanted)) {
            const sep = actual[actual.len - wanted.len - 1];
            if (sep == '.' or sep == ':') return true;
        }
    }
    return false;
}

fn cap_snippet(s: []const u8, max_bytes: usize) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    return file_query.cap_text(trimmed, max_bytes);
}

// ============================================================================
// Confined Repo-Relative Import Target Resolution
// ============================================================================

fn resolve_import_target(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    importer_path: []const u8,
    target: []const u8,
    kind: universal.ImportKind,
    cache: *std.StringHashMapUnmanaged([]const u8),
) Allocator.Error![]const u8 {
    if (target.len == 0) return "";
    const base_dir = dir_name(importer_path);
    const cache_key = try std.fmt.allocPrint(arena, "{s}\x1f{s}\x1f{s}", .{
        base_dir,
        target,
        @tagName(kind),
    });
    if (cache.get(cache_key)) |cached| return cached;

    const resolved = try resolve_import_uncached(io, arena, root_dir, base_dir, target, kind);
    try cache.put(arena, cache_key, resolved);
    return resolved;
}

fn resolve_import_uncached(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    base_dir: []const u8,
    target: []const u8,
    kind: universal.ImportKind,
) Allocator.Error![]const u8 {
    switch (kind) {
        .zig_import => {
            if (!std.mem.endsWith(u8, target, ".zig") and
                std.mem.findScalar(u8, target, '/') == null)
            {
                return ""; // module/stdlib import like "std", "builtin"
            }
            const cand = try join_confined_rel(arena, base_dir, target) orelse return "";
            if (is_regular_file(io, root_dir, cand)) return cand;
            return "";
        },
        .import, .export_from, .require => {
            // Relative JS/TS/Lua/Python imports
            if (std.mem.startsWith(u8, target, "./") or std.mem.startsWith(u8, target, "../")) {
                const base_cand = try join_confined_rel(arena, base_dir, target) orelse return "";
                if (is_regular_file(io, root_dir, base_cand)) return base_cand;
                const exts = [_][]const u8{
                    ".ts",       ".tsx",       ".js",
                    ".jsx",      ".mjs",       ".cjs",
                    "/index.ts", "/index.tsx", "/index.js",
                };
                for (exts) |ext| {
                    const with_ext = try std.fmt.allocPrint(arena, "{s}{s}", .{ base_cand, ext });
                    if (is_regular_file(io, root_dir, with_ext)) return with_ext;
                }
                return "";
            }
            // Python relative import like `.utils` or `..core.helpers`
            if (target[0] == '.') {
                return resolve_python_relative(io, arena, root_dir, base_dir, target);
            }
            return "";
        },
        .include => {
            const cand = try join_confined_rel(arena, base_dir, target) orelse return "";
            if (is_regular_file(io, root_dir, cand)) return cand;
            // Also check from repo root for `#include "sub/header.h"`
            if (base_dir.len > 0) {
                const root_cand = try join_confined_rel(arena, "", target) orelse return "";
                if (is_regular_file(io, root_dir, root_cand)) return root_cand;
            }
            return "";
        },
        .use, .using => return "",
    }
}

fn resolve_python_relative(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    base_dir: []const u8,
    target: []const u8,
) Allocator.Error![]const u8 {
    var dots: usize = 0;
    while (dots < target.len and target[dots] == '.') dots += 1;
    if (dots == 0) return "";

    var stack: std.ArrayList([]const u8) = .empty;
    if (base_dir.len > 0) {
        var it = std.mem.splitScalar(u8, base_dir, '/');
        while (it.next()) |part| {
            if (part.len > 0) try stack.append(arena, part);
        }
    }
    // One dot = current package; each extra dot pops one directory
    var ups = dots - 1;
    while (ups > 0) : (ups -= 1) {
        if (stack.items.len == 0) return "";
        _ = stack.pop();
    }
    const rest = target[dots..];
    if (rest.len > 0) {
        var rit = std.mem.splitScalar(u8, rest, '.');
        while (rit.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, "..")) return "";
            try stack.append(arena, part);
        }
    }
    if (stack.items.len == 0) return "";
    const joined = try std.mem.join(arena, "/", stack.items);
    const py = try std.fmt.allocPrint(arena, "{s}.py", .{joined});
    if (is_regular_file(io, root_dir, py)) return py;
    const init_py = try std.fmt.allocPrint(arena, "{s}/__init__.py", .{joined});
    if (is_regular_file(io, root_dir, init_py)) return init_py;
    return "";
}

fn dir_name(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return "";
    return path[0..slash];
}

/// Joins `base_dir` and `rel_target` cleanly, collapsing `.` and `..`, returning null if the
/// resulting path would escape above repository root or contains invalid characters.
fn join_confined_rel(
    arena: Allocator,
    base_dir: []const u8,
    rel_target: []const u8,
) Allocator.Error!?[]const u8 {
    if (rel_target.len == 0 or rel_target[0] == '/' or rel_target[0] == '\\') return null;
    if (std.mem.findScalar(u8, rel_target, 0) != null) return null;

    var stack: std.ArrayList([]const u8) = .empty;
    if (base_dir.len > 0) {
        var bit = std.mem.splitAny(u8, base_dir, "/\\");
        while (bit.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                if (stack.items.len == 0) return null;
                _ = stack.pop();
            } else {
                try stack.append(arena, part);
            }
        }
    }

    var tit = std.mem.splitAny(u8, rel_target, "/\\");
    while (tit.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (stack.items.len == 0) return null;
            _ = stack.pop();
        } else {
            try stack.append(arena, part);
        }
    }

    if (stack.items.len == 0) return null;
    return try std.mem.join(arena, "/", stack.items);
}

fn is_regular_file(io: Io, root_dir: Io.Dir, rel_path: []const u8) bool {
    const st = root_dir.statFile(io, rel_path, .{}) catch return false;
    return st.kind == .file;
}
