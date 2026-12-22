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
const Stop = @import("../search/stop.zig");
const file_query = @import("file_query.zig");
const query_next = @import("query_next.zig");
const repo_query = @import("repo_query.zig");
const TestScope = @import("test_scope.zig");
const grammars = @import("../syntax/grammars.zig");
const Finder = @import("finder.zig");
const ModuleRoots = @import("ModuleRoots.zig");
const tree_module = @import("tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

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
        .imports => &.{
            "path",   "line",       "target", "alias",        "kind",        "resolved_path",
            "module", "test_block", "dir",    "resolved_dir", "is_external",
        },
        .callers => &.{
            "path",       "line",    "enclosing", "callee",
            "test_block", "snippet", "text",      "dir",
        },
    };
}

pub fn is_graph_table(name: []const u8) bool {
    return std.meta.stringToEnum(GraphTable, name) != null;
}

pub const QueryRequest = struct {
    table: GraphTable,
    path: []const u8 = ".",
    /// The folders, files or globs of a `path` list. When non-empty, `path` is not read.
    roots: []const []const u8 = &.{},
    /// Explicit repo-relative file list (e.g. from `qid` pipelining). When non-empty, skips walk.
    files: []const []const u8 = &.{},
    glob: []const u8 = "",
    lang: []const u8 = "",
    full: bool = false,
    /// Optional callee symbol filter for `callers` (matches exact or `.callee`/`::callee` suffix).
    callee: []const u8 = "",
    /// What the query does with `test_block`.
    test_use: TestScope.Use = .none,
    /// Optional multi-callee filter for `callers` (OR across exact or `.callee`/`::callee`).
    callees: []const []const u8 = &.{},
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    text_limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: ?bool = null,
    stop: ?Stop = null,
    /// Holds the caller's read scope for `build.zig`; null: the project is `root_dir`, no scope.
    tree: ?tree_module.Tree = null,
};

/// Executes a module dependency or call graph query from a JSON request object.
pub fn execute_json(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: ?tree_module.Tree,
    request: JsonValue,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (request != .object) {
        return file_query.fail_result(
            "Error: dep_graph: request must be a JSON object.\n" ++
                "Next step: symbols{kind=\"imports\", path=\".\"}",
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
    const roots = if (obj.get("path")) |v|
        (if (v == .array) try file_query.parse_string_array(arena, v) else &.{})
    else
        &.{};
    var files = try file_query.parse_string_array(arena, obj.get("files"));
    if (files.len == 0) {
        files = try file_query.parse_string_array(arena, obj.get("paths"));
    }
    const glob_pat = if (obj.get("glob")) |v| (if (v == .string) v.string else "") else "";
    const lang_filter = if (obj.get("lang")) |v| (if (v == .string) v.string else "") else "";
    const full = if (obj.get("full")) |v| (v == .bool and v.bool) else false;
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
    const group = try file_query.parse_column_array(arena, obj.get("group"));
    const order = try file_query.parse_column_array(arena, obj.get("order"));
    const explicit_limit: ?u32 = if (obj.get("limit")) |v| switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => null,
    } else null;
    const lua_rows_limit: ?u32 = if (explicit_limit == null) blk: {
        const rv = obj.get("_rows_limit") orelse break :blk null;
        if (rv == .integer and rv.integer > 0) {
            break :blk @intCast(@min(rv.integer, file_query.LUA_ROWS_MAX));
        }
        break :blk null;
    } else null;
    const text_limit: ?u32 = if (lua_rows_limit != null)
        @min(bounds.effective_default_limit(), bounds.max_limit)
    else
        null;
    const limit: ?u32 = if (lua_rows_limit) |lr|
        @max(lr, text_limit.?)
    else
        explicit_limit;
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
        .roots = roots,
        .files = files,
        .glob = glob_pat,
        .lang = lang_filter,
        .full = full,
        .callee = callee,
        .callees = callees,
        .test_use = .of_query(obj),
        .where = obj.get("where"),
        .select = select,
        .group = group,
        .agg = obj.get("agg"),
        .order = order,
        .limit = limit,
        .text_limit = text_limit,
        .offset = offset,
        .grouped_output = grouped_output,
        .tree = tree,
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
    if (req.glob.len > 0) {
        if (repo_query.glob_brace_error(req.glob)) |why| {
            return file_query.fail_result(why);
        }
    }
    const prefilter: CalleePrefilter = switch (req.table) {
        .callers => try extract_callee_prefilters(arena, req.callee, req.callees, req.where),
        .imports => try extract_where_column_prefilter(arena, req.where, "target"),
    };
    const GRAPH_FULL_FILES_MAX: usize = 4096;
    const GRAPH_FULL_BYTES_MAX: usize = 64 * 1024 * 1024;
    const GRAPH_FULL_ROWS_MAX: usize = 50_000;
    const GRAPH_FULL_LIMIT_MAX: u32 = 2000;
    const default_bounds: Bounds = .{};
    var disc_bounds = bounds;
    if (bounds.files_max >= default_bounds.files_max) {
        disc_bounds.files_max = @max(disc_bounds.files_max, GRAPH_FULL_FILES_MAX);
    }
    if (bounds.total_bytes_max >= default_bounds.total_bytes_max) {
        disc_bounds.total_bytes_max = @max(disc_bounds.total_bytes_max, GRAPH_FULL_BYTES_MAX);
    }
    if (bounds.rows_max >= default_bounds.rows_max) {
        disc_bounds.rows_max = @max(disc_bounds.rows_max, GRAPH_FULL_ROWS_MAX);
    }
    if ((req.full or req.limit != null) and bounds.max_limit >= default_bounds.max_limit) {
        disc_bounds.max_limit = @max(disc_bounds.max_limit, GRAPH_FULL_LIMIT_MAX);
    }
    if (prefilter.needles.len == 1) {
        disc_bounds.contains_filter = prefilter.needles[0];
    } else if (prefilter.needles.len > 1) {
        disc_bounds.contains_any = prefilter.needles;
    }
    const discovered = if (req.files.len == 0 and req.roots.len > 0)
        try discover_roots(io, arena, root_dir, req, disc_bounds)
    else
        try discover_path(io, arena, root_dir, req, req.path, disc_bounds);
    if (discovered.error_text.len > 0) {
        return file_query.fail_result(discovered.error_text);
    }
    const filtered_files = discovered.files;
    var test_note: []const u8 = "";
    if (req.test_use != .none) {
        var scope: TestScope = .{};
        for (filtered_files) |file| scope.add(file.path);
        if (req.test_use == .filters and scope.is_path_only()) {
            return file_query.fail_result(try arena.print(
                "Error: {s}",
                .{try scope.refusal(arena)},
            ));
        }
        test_note = try scope.note(arena) orelse "";
    }
    var raw_rows: std.ArrayList(Row) = .empty;
    var scan_truncated = discovered.truncated;
    var fallback_files: usize = 0;
    var fallback_kind: FallbackKind = .none;

    switch (req.table) {
        .imports => {
            var worker_arenas: [GRAPH_WORKERS_MAX]std.heap.ArenaAllocator = @splat(.init(std.heap.smp_allocator));
            defer for (&worker_arenas) |*a| a.deinit();
            const extracted = try extract_imports_parallel(
                io,
                arena,
                &worker_arenas,
                filtered_files,
                req.stop,
            );
            var resolve_cache: std.hash_map.String([]const u8) = .empty;
            var disk: tree_module.DiskTree = .{ .io = io, .root = root_dir };
            const tree = req.tree orelse disk.tree();
            var modules: ?ModuleRoots = null;
            for (filtered_files, extracted) |file, imp_res| {
                if (raw_rows.items.len >= disc_bounds.rows_max) {
                    scan_truncated = true;
                    break;
                }
                if (imp_res.used_fallback and imp_res.rows.len > 0) {
                    fallback_files += 1;
                    fallback_kind = fallback_kind.merge(
                        if (imp_res.parse_failed) .parse_failed else .no_grammar,
                    );
                }
                for (imp_res.rows) |imp| {
                    if (raw_rows.items.len >= disc_bounds.rows_max) {
                        scan_truncated = true;
                        break;
                    }
                    const target_copy = try arena.dupe(u8, imp.target);
                    const alias_copy = try arena.dupe(u8, imp.alias);
                    const resolved = try resolve_import_target(
                        io,
                        arena,
                        root_dir,
                        tree,
                        file.path,
                        target_copy,
                        imp.kind,
                        &resolve_cache,
                        &modules,
                    );
                    const module_name = if (resolved.len > 0) resolved else target_copy;
                    var row: Row = .empty;
                    try row.put(arena, "path", .{ .string = file.path });
                    try row.put(arena, "line", .{ .int = @intCast(imp.line) });
                    try row.put(arena, "target", .{ .string = target_copy });
                    try row.put(arena, "alias", .{ .string = alias_copy });
                    try row.put(arena, "kind", .{ .string = @tagName(imp.kind) });
                    try row.put(arena, "resolved_path", .{ .string = resolved });
                    try row.put(arena, "module", .{ .string = module_name });
                    try row.put(arena, "test_block", repo_query.block_cell(imp.test_block));
                    try row.put(arena, "dir", .{ .string = @import("repo_query.zig").file_dir(file.path) });
                    try row.put(arena, "resolved_dir", .{ .string = if (resolved.len > 0) @import("repo_query.zig").file_dir(resolved) else "" });
                    try row.put(arena, "is_external", .{ .boolean = resolved.len == 0 });
                    if (file_query.matches_where_precheck(row, req.where)) {
                        try raw_rows.append(arena, row);
                    }
                }
            }

            const grouped_imports = req.grouped_output orelse (req.group.len == 0);
            const result = try file_query.run_pipeline(
                arena,
                raw_rows.items,
                table_columns(.imports),
                "imports",
                filtered_files.len,
                scan_truncated,
                .{
                    .where = req.where,
                    .select = req.select,
                    .group = req.group,
                    .agg = req.agg,
                    .order = req.order,
                    .limit = req.limit,
                    .text_limit = req.text_limit,
                    .offset = req.offset,
                    .grouped_output = grouped_imports,
                    .raw_tail_col = null,
                },
                disc_bounds,
            );
            return append_notes(arena, result, fallback_files, fallback_kind, test_note);
        },
        .callers => {
            const body_cap = disc_bounds.effective_body_bytes();
            var matched_files: usize = 0;
            const call_filter: universal.NameFilter = if (prefilter.exact_for_ast) .{
                .names = prefilter.needles,
                .suffix_match = true,
            } else .{};
            var worker_arenas: [GRAPH_WORKERS_MAX]std.heap.ArenaAllocator = @splat(.init(std.heap.smp_allocator));
            defer for (&worker_arenas) |*a| a.deinit();
            const extracted = try extract_calls_parallel(
                io,
                arena,
                &worker_arenas,
                filtered_files,
                prefilter.needles,
                call_filter,
                req.stop,
            );
            for (filtered_files, extracted) |file, calls_res| {
                if (raw_rows.items.len >= disc_bounds.rows_max) {
                    scan_truncated = true;
                    break;
                }
                var added_from_file: usize = 0;
                for (calls_res.rows) |call| {
                    if (raw_rows.items.len >= disc_bounds.rows_max) {
                        scan_truncated = true;
                        break;
                    }
                    if (!callee_matches_request(call.callee, req.callee, req.callees)) {
                        continue;
                    }
                    const enclosing_copy = try arena.dupe(u8, call.enclosing);
                    const callee_copy = try arena.dupe(u8, call.callee);
                    const snippet_copy = try arena.dupe(u8, cap_snippet(call.text, body_cap));
                    var row: Row = .empty;
                    try row.put(arena, "path", .{ .string = file.path });
                    try row.put(arena, "line", .{ .int = @intCast(call.line) });
                    try row.put(arena, "enclosing", .{ .string = enclosing_copy });
                    try row.put(arena, "callee", .{ .string = callee_copy });
                    try row.put(arena, "test_block", repo_query.block_cell(call.test_block));
                    try row.put(arena, "snippet", .{ .string = snippet_copy });
                    try row.put(arena, "text", .{ .string = snippet_copy });
                    try row.put(arena, "dir", .{ .string = @import("repo_query.zig").file_dir(file.path) });
                    if (file_query.matches_where_precheck(row, req.where)) {
                        try raw_rows.append(arena, row);
                        added_from_file += 1;
                    }
                }
                if (added_from_file > 0) {
                    matched_files += 1;
                    if (calls_res.used_fallback) {
                        fallback_files += 1;
                        fallback_kind = fallback_kind.merge(
                            if (calls_res.parse_failed) .parse_failed else .no_grammar,
                        );
                    }
                }
            }

            const grouped_out = req.grouped_output orelse (req.group.len == 0);
            const result = try file_query.run_pipeline(
                arena,
                raw_rows.items,
                table_columns(.callers),
                "callers",
                if (matched_files > 0) matched_files else filtered_files.len,
                scan_truncated,
                .{
                    .where = req.where,
                    .select = req.select,
                    .group = req.group,
                    .agg = req.agg,
                    .order = req.order,
                    .limit = req.limit,
                    .text_limit = req.text_limit,
                    .offset = req.offset,
                    .grouped_output = grouped_out,
                    .raw_tail_col = "snippet",
                },
                disc_bounds,
            );
            if (result.failed or !grouped_out or req.select.len > 0 or req.group.len > 0) {
                return append_notes(arena, result, fallback_files, fallback_kind, test_note);
            }
            // Re-render grouped callers with the exact fx2 header:
            // `"path"[n]{line,enclosing,snippet:raw}:` while preserving all 5 columns in `.rows`.
            const fx2_limit = req.text_limit orelse
                @min(req.limit orelse disc_bounds.effective_default_limit(), disc_bounds.max_limit);
            const fx2_rows = if (result.rows.len > fx2_limit)
                result.rows[0..fx2_limit]
            else
                result.rows;
            const fx2_res = try file_query.render_toon_bounded(
                arena,
                "callers",
                fx2_rows,
                &.{ "path", "line", "enclosing", "snippet" },
                result.total,
                fx2_limit,
                result.files_scanned,
                result.scan_truncated,
                true,
                "snippet",
                .{
                    .inline_bytes_max = bounds.effective_inline_bytes(),
                    .body_bytes_max = body_cap,
                },
            );
            var out = result;
            out.text = fx2_res.text;
            out.text_shown = fx2_rows.len;
            out.truncated = if (req.text_limit != null)
                result.truncated
            else
                result.truncated or fx2_res.trimmed;
            return append_notes(arena, out, fallback_files, fallback_kind, test_note);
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

fn append_notes(
    arena: Allocator,
    result: QueryResult,
    fallback_files: usize,
    fallback_kind: FallbackKind,
    test_note: []const u8,
) Allocator.Error!QueryResult {
    if (result.failed) return result;
    var out = result;
    out.test_note = test_note;
    if (test_note.len > 0) {
        const base = std.mem.trimEnd(u8, out.text, "\n");
        out.text = try arena.print("{s}\n{s}\n", .{ base, test_note });
    }
    if (fallback_files == 0) return out;
    const base = std.mem.trimEnd(u8, out.text, "\n");
    out.text = try arena.print(
        "{s}\nfallback: {d} {s} used line/text fallback ({s}); " ++ TestScope.NOT_KNOWN ++ "\n",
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

fn is_non_code_data_ext(path: []const u8) bool {
    const dot = std.mem.findScalarLast(u8, path, '.') orelse return false;
    const ext = path[dot + 1 ..];
    const non_code = [_][]const u8{
        "txt",  "md",  "markdown", "rst", "json", "jsonl", "yaml", "yml",
        "toml", "csv", "tsv",      "svg", "xml",  "lock",  "log",  "patch",
        "diff",
    };
    for (non_code) |item| {
        if (std.ascii.eqlIgnoreCase(ext, item)) return true;
    }
    return false;
}
const GRAPH_WORKERS_MAX: usize = 8;

fn graph_worker_count(file_count: usize) usize {
    if (file_count < 4) return 1;
    const cpus: usize = std.Thread.getCpuCount() catch 4;
    return @max(1, @min(@min(cpus, GRAPH_WORKERS_MAX), file_count / 2));
}

fn extract_imports_parallel(
    io: Io,
    arena: Allocator,
    worker_arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
    files: []const file_query.DiscoveredFile,
    stop: ?Stop,
) Allocator.Error![]universal.ImportsFallbackResult {
    const results = try arena.alloc(universal.ImportsFallbackResult, files.len);
    for (results) |*r| r.* = .{ .rows = &.{}, .used_fallback = false, .parse_failed = false };
    const workers = graph_worker_count(files.len);
    if (workers <= 1) {
        var parser: universal.ReusedParser = .{};
        defer parser.deinit();
        for (files, 0..) |file, idx| {
            results[idx] = try universal.extract_imports_with_parser(
                arena,
                &parser,
                file.path,
                file.content,
                stop,
            );
        }
        return results;
    }
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        files: []const file_query.DiscoveredFile,
        results: []universal.ImportsFallbackResult,
        arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
        next: *std.atomic.Value(usize),
        stop: ?Stop,

        fn work(ctx: *@This(), worker: usize) void {
            var parser: universal.ReusedParser = .{};
            defer parser.deinit();
            const w_arena = ctx.arenas[worker].allocator();
            while (true) {
                const idx = ctx.next.fetchAdd(1, .monotonic);
                if (idx >= ctx.files.len) return;
                const f = ctx.files[idx];
                ctx.results[idx] = universal.extract_imports_with_parser(
                    w_arena,
                    &parser,
                    f.path,
                    f.content,
                    ctx.stop,
                ) catch continue;
            }
        }
    };
    var ctx: Ctx = .{
        .files = files,
        .results = results,
        .arenas = worker_arenas,
        .next = &next,
        .stop = stop,
    };
    var group: std.Io.Group = .init;
    for (0..workers) |w| {
        group.async(io, Ctx.work, .{ &ctx, w });
    }
    group.await(io) catch {};
    return results;
}

fn extract_calls_parallel(
    io: Io,
    arena: Allocator,
    worker_arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
    files: []const file_query.DiscoveredFile,
    needles: []const []const u8,
    call_filter: universal.NameFilter,
    stop: ?Stop,
) Allocator.Error![]CallsFallbackResult {
    const results = try arena.alloc(CallsFallbackResult, files.len);
    for (results) |*r| r.* = .{ .rows = &.{}, .used_fallback = false, .parse_failed = false };
    var tree_finder: TreeFinder = .{ .io = io };
    defer tree_finder.deinit();
    const finder = tree_finder.finder();
    const workers = graph_worker_count(files.len);
    if (workers <= 1) {
        var parser: universal.ReusedParser = .{};
        defer parser.deinit();
        for (files, 0..) |file, idx| {
            if (needles.len > 0 and !content_has_any(file.content, needles)) continue;
            results[idx] = try extract_calls_with_parser(
                arena,
                finder,
                &parser,
                file.path,
                file.content,
                call_filter,
                stop,
            );
        }
        return results;
    }
    var next: std.atomic.Value(usize) = .init(0);
    const Ctx = struct {
        finder: Finder,
        files: []const file_query.DiscoveredFile,
        results: []CallsFallbackResult,
        arenas: *[GRAPH_WORKERS_MAX]std.heap.ArenaAllocator,
        next: *std.atomic.Value(usize),
        needles: []const []const u8,
        call_filter: universal.NameFilter,
        stop: ?Stop,

        fn work(ctx: *@This(), worker: usize) void {
            var parser: universal.ReusedParser = .{};
            defer parser.deinit();
            const w_arena = ctx.arenas[worker].allocator();
            while (true) {
                const idx = ctx.next.fetchAdd(1, .monotonic);
                if (idx >= ctx.files.len) return;
                const f = ctx.files[idx];
                if (ctx.needles.len > 0 and !content_has_any(f.content, ctx.needles)) continue;
                ctx.results[idx] = extract_calls_with_parser(
                    w_arena,
                    ctx.finder,
                    &parser,
                    f.path,
                    f.content,
                    ctx.call_filter,
                    ctx.stop,
                ) catch continue;
            }
        }
    };
    var ctx: Ctx = .{
        .finder = finder,
        .files = files,
        .results = results,
        .arenas = worker_arenas,
        .next = &next,
        .needles = needles,
        .call_filter = call_filter,
        .stop = stop,
    };
    var group: std.Io.Group = .init;
    for (0..workers) |w| {
        group.async(io, Ctx.work, .{ &ctx, w });
    }
    group.await(io) catch {};
    return results;
}

fn extract_calls_with_parser(
    arena: Allocator,
    finder: Finder,
    parser: *universal.ReusedParser,
    path: []const u8,
    source: []const u8,
    filter: universal.NameFilter,
    stop: ?Stop,
) Allocator.Error!CallsFallbackResult {
    if (is_non_code_data_ext(path)) {
        return .{ .rows = &.{}, .used_fallback = false, .parse_failed = false };
    }
    const bounded = if (source.len > universal.SOURCE_BYTES_MAX)
        source[0..universal.SOURCE_BYTES_MAX]
    else
        source;
    const info = universal.language_for_path(path);
    var parse_failed = false;
    if (info.builtin) |builtin| {
        if (parser.parse(builtin, bounded, stop)) |tree| {
            defer ts.ts_tree_delete(tree);
            // The definitions that calls{} uses, so both give a call the same `enclosing`.
            const defs = (try TreeFinder.defs_from_tree(
                finder,
                arena,
                path,
                bounded,
                tree,
                grammars.builtin_grammar(builtin).language,
            )) orelse &.{};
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

/// The files of one path spec that pass the glob and the language of the request.
fn discover_path(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    path_spec: []const u8,
    bounds: Bounds,
) Allocator.Error!file_query.DiscoveryResult {
    // A glob on a file filters it; it does not name files below it.
    const has_files = req.files.len > 0 or
        (req.glob.len > 0 and is_regular_file(io, root_dir, path_spec));
    const walk_path = try combine_path_and_glob(arena, path_spec, req.glob, has_files);
    var found = try file_query.discover_files(
        io,
        arena,
        root_dir,
        walk_path,
        req.files,
        null,
        bounds,
    );
    if (found.error_text.len > 0) return found;
    const has_own_glob = std.mem.findAny(u8, path_spec, "*?[") != null;
    const glob_pat = if (has_files or has_own_glob) req.glob else "";
    found.files = try filter_discovered_files(arena, found.files, glob_pat, req.lang);
    return found;
}

/// The files of every root of the request, each file once. The roots share the bounds.
fn discover_roots(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!file_query.DiscoveryResult {
    var files: std.ArrayList(file_query.DiscoveredFile) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    var left = bounds;
    var truncated = false;
    for (req.roots) |root| {
        if (left.files_max == 0 or left.total_bytes_max == 0) {
            truncated = true;
            break;
        }
        const found = try discover_path(io, arena, root_dir, req, root, left);
        if (found.error_text.len > 0) return found;
        truncated = truncated or found.truncated;
        for (found.files) |file| {
            if ((try seen.getOrPut(arena, file.path)).found_existing) continue;
            try files.append(arena, file);
            left.files_max -|= 1;
            left.total_bytes_max -|= file.content.len;
        }
    }
    return .{ .files = files.items, .truncated = truncated };
}
/// The files of `glob_pat` below `path_spec`, as one glob over whole paths.
fn combine_path_and_glob(
    arena: Allocator,
    path_spec: []const u8,
    glob_pat: []const u8,
    has_explicit_files: bool,
) Allocator.Error![]const u8 {
    if (has_explicit_files or std.mem.findAny(u8, path_spec, "*?[") != null) return path_spec;
    var scoped: std.ArrayList([]const u8) = .empty;
    var has_positive = false;
    var patterns: repo_query.GlobPatterns = .{ .rest = std.mem.trimStart(u8, glob_pat, "/") };
    while (patterns.next()) |pattern| {
        const excludes = pattern[0] == '!';
        if (!excludes) has_positive = true;
        const deep = if (excludes or std.mem.findScalar(u8, pattern, '/') != null)
            pattern
        else
            try std.fmt.allocPrint(arena, "**/{s}", .{pattern});
        try scoped.append(arena, try repo_query.glob_pattern_in(arena, path_spec, deep));
    }
    if (scoped.items.len == 0) return path_spec;
    if (!has_positive) {
        try scoped.append(arena, try repo_query.glob_pattern_in(arena, path_spec, "**/*"));
    }
    return std.mem.join(arena, ",", scoped.items);
}

fn matches_lang_filter(path: []const u8, lang_filter: []const u8) bool {
    if (lang_filter.len == 0) return true;
    const info = universal.language_for_path(path);
    if (info.id.len == 0) return false;
    if (std.ascii.eqlIgnoreCase(info.id, lang_filter)) return true;
    if (universal.builtin_for_lang_name(lang_filter)) |b| {
        if (info.builtin == b) return true;
    }
    if (universal.fallback_lang_for_name(lang_filter)) |fb| {
        if (std.ascii.eqlIgnoreCase(info.id, fb)) return true;
    }
    return false;
}

fn filter_discovered_files(
    arena: Allocator,
    files: []const file_query.DiscoveredFile,
    glob_pat: []const u8,
    lang_filter: []const u8,
) Allocator.Error![]const file_query.DiscoveredFile {
    if (glob_pat.len == 0 and lang_filter.len == 0) return files;
    var out: std.ArrayList(file_query.DiscoveredFile) = .empty;
    for (files) |file| {
        if (glob_pat.len > 0 and !repo_query.glob_match(glob_pat, file.path)) continue;
        if (!matches_lang_filter(file.path, lang_filter)) continue;
        try out.append(arena, file);
    }
    return out.items;
}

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
    return extract_where_column_prefilter(arena, where_val, "callee");
}

fn extract_where_column_prefilter(
    arena: Allocator,
    where_val: ?JsonValue,
    col: []const u8,
) Allocator.Error!CalleePrefilter {
    const w = where_val orelse return .{};
    if (w != .object) return .{};
    const cv = w.object.get(col) orelse return .{};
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
        const substr_ops = [_][]const u8{
            "contains", "prefix", "starts_with", "suffix", "ends_with",
        };
        for (substr_ops) |op| {
            if (cv.object.get(op)) |sv| {
                if (sv == .string and sv.string.len > 0) {
                    const out = try arena.alloc([]const u8, 1);
                    out[0] = sv.string;
                    return .{ .needles = out, .exact_for_ast = false };
                }
                if (sv == .array and sv.array.items.len > 0) {
                    var list: std.ArrayList([]const u8) = .empty;
                    for (sv.array.items) |item| {
                        if (item != .string or item.string.len == 0) return .{};
                        try list.append(arena, item.string);
                    }
                    return .{ .needles = list.items, .exact_for_ast = false };
                }
            }
        }
        if (cv.object.get("one_of") orelse
            cv.object.get("in") orelse
            cv.object.get("any_of")) |lv|
        {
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
            const before = actual[0 .. actual.len - wanted.len];
            const sep = before[before.len - 1];
            if (sep == '.' or sep == ':' or std.mem.endsWith(u8, before, "->")) return true;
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
    tree: tree_module.Tree,
    importer_path: []const u8,
    target: []const u8,
    kind: universal.ImportKind,
    cache: *std.hash_map.String([]const u8),
    modules: *?ModuleRoots,
) Allocator.Error![]const u8 {
    if (target.len == 0) return "";
    const base_dir = dir_name(importer_path);
    const cache_key = try std.fmt.allocPrint(arena, "{s}\x1f{s}\x1f{s}", .{
        base_dir,
        target,
        @tagName(kind),
    });
    if (cache.get(cache_key)) |cached| return cached;

    const resolved = try resolve_import_uncached(
        io,
        arena,
        root_dir,
        tree,
        base_dir,
        target,
        kind,
        modules,
    );
    try cache.put(arena, cache_key, resolved);
    return resolved;
}

fn resolve_import_uncached(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    tree: tree_module.Tree,
    base_dir: []const u8,
    target: []const u8,
    kind: universal.ImportKind,
    modules: *?ModuleRoots,
) Allocator.Error![]const u8 {
    switch (kind) {
        .zig_import => {
            if (!std.mem.endsWith(u8, target, ".zig") and
                std.mem.findScalar(u8, target, '/') == null)
            {
                for ([_][]const u8{ "std", "builtin", "root" }) |name| {
                    if (std.mem.eql(u8, target, name)) return "";
                }
                if (modules.* == null) modules.* = try .load(arena, tree);
                const root = modules.*.?.root_of(target);
                return if (root.len > 0 and is_regular_file(io, root_dir, root)) root else "";
            }
            const cand = try join_confined_rel(arena, base_dir, target) orelse return "";
            if (is_regular_file(io, root_dir, cand)) return cand;
            return "";
        },
        .import, .export_from, .require, .dynamic => {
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
pub fn join_confined_rel(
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
