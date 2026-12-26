//! Unified declarative Repository / Filesystem / AST query backend (`query{}`).
//! Reuses `scout`'s file discovery, ignore rules, admission, parallel file loading, bounds,
//! and session `Store` (handles, `recall`, subagent cloning) while providing Level 1 universal
//! entities (`syntax/universal.zig`) and Level 2 on-demand AST queries (`syntax/ast_query.zig`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const assert = std.debug.assert;
const def_kind = @import("def_kind.zig");
const universal = @import("../syntax/universal.zig");
const import_config = @import("../syntax/import_config.zig");
const TestBlocks = @import("../syntax/test_blocks.zig");
const ast_query = @import("../syntax/ast_query.zig");
const ts = @import("../syntax/ts.zig");
const grammars = @import("../syntax/grammars.zig");
const scout_query = @import("query.zig");
const tree_module = @import("tree.zig");
const Scout = @import("tool.zig").Scout;
const Store = @import("store.zig");
const Finder = @import("finder.zig");
const ModuleRoots = @import("ModuleRoots.zig");
const dep_graph = @import("dep_graph.zig");
const Highlighter = @import("../syntax/highlight.zig").Highlighter;
const TestScope = @import("test_scope.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");
const Stop = @import("../search/stop.zig");
const Searcher = @import("../search/backends.zig");
const fff = @import("../search/fff.zig");
const context_budget = @import("../codemode/context_budget.zig");
const model_text = @import("../harness/model_text.zig");
const query_next = @import("query_next.zig");
const confine = @import("../search/confine.zig");
const regex = @import("../regex/regex.zig");
const code_ir = @import("../code_ir/root.zig");

pub const RepoEntity = universal.RepoEntity;

/// Returns true if `name` is one of the built-in repository/AST entity names.
pub fn is_repo_entity(name: []const u8) bool {
    return universal.is_repo_entity(name);
}

pub const Result = struct {
    text: []const u8,
    details_json: []const u8 = "",
    failed: bool = false,
};

pub const WhereOp = enum {
    eq,
    ne,
    gt,
    lt,
    ge,
    gte,
    le,
    lte,
    like,
    not_like,
    in,
    one_of,
    any_of,
    not_in,
    null,
    contains,
    not_contains,
    icontains,
    not_icontains,
    prefix,
    starts_with,
    not_prefix,
    not_starts_with,
    suffix,
    ends_with,
    not_suffix,
    not_ends_with,
    between,
    match,
    not_match,
    any,
    not,

    pub const ALL_NAMES: []const []const u8 = enum_names(WhereOp);
};

pub const AggOp = enum {
    count,
    count_if,
    count_distinct,
    count_distinct_if,
    sum,
    avg,
    min,
    max,
    first,
    collect,
    collect_distinct,

    pub const ALL_NAMES: []const []const u8 = enum_names(AggOp);
};

pub const Format = enum {
    table,
    rows,
    map,
    values,
    grouped,
    summary,

    pub const ALL_NAMES: []const []const u8 = enum_names(Format);
};

const RequestField = enum {
    from,
    path,
    paths,
    glob,
    lang,
    where,
    select,
    group,
    agg,
    having,
    order,
    limit,
    offset,
    format,
    by,
    value,
    slice,
    full,
    @"continue",
    cursor,
    recall,
    queries,
    id,
    match,
    pattern,
    inside,
    not_inside,
    contains,
    literal,
    captures,
    _rows_limit,
    _start_file,

    const ALL_NAMES: []const []const u8 = enum_names(RequestField);
};

/// Top-level filter keys accepted directly on `from="files"` and promoted into `where`
/// by `normalize_files_top_filters`.
const FilesTopField = enum { depth, kind };

fn enum_names(comptime E: type) []const []const u8 {
    const raw = @typeInfo(E).@"enum".field_names;
    comptime var names: [raw.len][]const u8 = undefined;
    inline for (raw, 0..) |n, i| names[i] = n;
    const final = names;
    return &final;
}

pub const IssueKind = enum {
    unknown_field,
    unknown_column,
    unknown_entity,
    unknown_format,
    unknown_operator,
    unknown_agg,
    ast_query_error,
    /// A column name that the query read as its clear alias (`size` as `bytes`).
    column_alias,
    /// Files over the byte bound that a text filter could not read.
    files_unread,
};

pub const Issue = struct {
    kind: IssueKind,
    message: []const u8,
    did_you_mean: []const []const u8 = &.{},
};

pub const CellValue = union(enum) {
    null,
    string: []const u8,
    int: i64,
    float: f64,
    boolean: bool,
    list: []const CellValue,

    pub fn as_number(self: CellValue) ?f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .float => |f| if (std.math.isFinite(f)) f else null,
            .string => |s| blk: {
                const f = std.fmt.parseFloat(f64, s) catch break :blk null;
                break :blk if (std.math.isFinite(f)) f else null;
            },
            else => null,
        };
    }

    pub fn format_text(self: CellValue, arena: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            .null => "",
            .string => |s| s,
            .int => |i| std.fmt.allocPrint(arena, "{d}", .{i}),
            .float => |f| if (std.math.isFinite(f))
                std.fmt.allocPrint(arena, "{d:.2}", .{f})
            else
                "null",
            .boolean => |b| if (b) "true" else "false",
            .list => |items| blk: {
                var buf: std.ArrayList(u8) = .empty;
                for (items, 0..) |item, i| {
                    if (i > 0) try buf.appendSlice(arena, ", ");
                    try buf.appendSlice(arena, try item.format_text(arena));
                }
                break :blk buf.items;
            },
        };
    }
};

pub const Row = std.array_hash_map.String(CellValue);

const SLICE_BYTES_MAX: usize = 160;
const DEFAULT_LIMIT: u32 = 64;
const MAX_LIMIT: u32 = 1024;
/// Default Lua `.rows` working-set cap when `limit` is omitted (`.text` stays bounded to
/// `context_budget.query_default_rows` and `query_inline_bytes`).
pub const LUA_ROWS_MAX: u32 = 4096;
/// Higher cap for grouped/aggregated Lua queries (e.g. `:agg`, `:anti_join` distinct keys)
/// where rows are compact key/count tuples and truncating at 4096 silently drops groups.
pub const LUA_AGG_ROWS_MAX: u32 = 65_536;
const SCAN_ROWS_MAX: usize = 32_768;
const SCAN_ROWS_AGG_MAX: usize = 1_048_576;
const SCAN_ROWS_STREAM_MAX: usize = 4_194_304;
const STREAM_GROUPS_MAX: usize = 262_144;
const STORE_PAYLOAD_BYTES_MAX: usize = 256 * 1024;
const PARSE_DEADLINE_MS: u64 = 5_000;
const PARSE_DEADLINE_AGG_MS: u64 = 25_000;
const FFF_FILES_FETCH_MAX: u32 = 4096;
const FFF_PREFILTER_HITS_MAX: u32 = 2048;

const QueryLimits = struct {
    default_rows: u32,
    inline_bytes: ?usize,
    slice_bytes: usize,
    body_bytes_max: ?usize,
};

fn active_limits() QueryLimits {
    const budget = context_budget.active() orelse return .{
        .default_rows = DEFAULT_LIMIT,
        .inline_bytes = null,
        .slice_bytes = SLICE_BYTES_MAX,
        .body_bytes_max = null,
    };
    const slice_cap: usize = switch (budget.tier) {
        .compact => 120,
        .standard => SLICE_BYTES_MAX,
        .large => 320,
        .huge => 512,
    };
    return .{
        .default_rows = budget.query_default_rows,
        .inline_bytes = budget.query_inline_bytes,
        .slice_bytes = @min(slice_cap, budget.query_body_bytes_max),
        .body_bytes_max = budget.query_body_bytes_max,
    };
}

// ---------------------------------------------------------------------------
// Public entrypoints for Lane C wiring
// ---------------------------------------------------------------------------

pub const RunOptions = struct {
    stop: ?*const std.atomic.Value(bool) = null,
    deadline_ms: ?i64 = null,
    searcher: ?*Searcher = null,
    /// Scan workers; null: one per core up to `SCAN_THREADS_MAX`. Tests set 1 for the serial
    /// reference.
    scan_workers: ?u32 = null,
    /// The time for the parses of one scan; null: PARSE_DEADLINE_MS or PARSE_DEADLINE_AGG_MS.
    /// Tests that compare whole results set it: one worker in Debug needs near 25 s.
    parse_ms_max: ?u64 = null,
    /// The rows go to a step of the script, so the scan takes the bounds of a grouped query.
    reads_all: bool = false,
};

fn resolve_searcher(scout: *Scout, opts: RunOptions) ?*Searcher {
    return opts.searcher orelse scout.searcher;
}

fn check_run_options(io: std.Io, opts: RunOptions) ?Result {
    if (opts.stop) |flag| {
        if (flag.load(.acquire)) return .{ .text = "query: interrupted", .failed = true };
    }
    if (opts.deadline_ms) |limit_ms| {
        if (std.Io.Timestamp.now(io, .awake).toMilliseconds() > limit_ms) {
            return .{ .text = "query: deadline exceeded", .failed = true };
        }
    }
    return null;
}

fn format_error_prompt(
    arena: Allocator,
    message: []const u8,
    next_step: []const u8,
) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "Error: {s}\nNext step: {s}", .{ message, next_step });
}
fn next_step_for_entity(arena: Allocator, from_name: []const u8) Allocator.Error![]const u8 {
    if (std.meta.stringToEnum(RepoEntity, from_name)) |ent| {
        return switch (ent) {
            .symbols => "symbols{kind=\"defs\", path=\".\", limit=20}",
            .refs => "symbols{kind=\"refs\", path=\".\", limit=20}",
            .calls => "symbols{kind=\"calls\", path=\".\", limit=20}",
            else => arena.print("db{{from=\"{s}\", path=\".\", limit=20}}", .{from_name}),
        };
    }
    return arena.print("db{{from=\"{s}\", path=\".\", limit=20}}", .{from_name});
}

const DEFAULT_SCOUT_PARSES_MAX: u32 = (scout_query.Bounds{}).parses_max;
const REPO_PARSES_MAX: u32 = 512;
const FULL_PARSES_MAX: u32 = 4096;

fn effective_repo_parses_max(
    scout: *const Scout,
    obj: std.json.ObjectMap,
    opts: RunOptions,
) u32 {
    const configured = scout.effective_bounds().parses_max;
    // Honor explicit low test overrides (e.g. `fx.scout.bounds.parses_max = 1`).
    if (configured < DEFAULT_SCOUT_PARSES_MAX) return configured;
    const is_full = if (obj.get("full")) |v| (v == .bool and v.bool) else false;
    const is_count = if (obj.get("count")) |v| (v == .bool and v.bool) else false;
    const has_group = obj.get("group") != null or obj.get("agg") != null;
    const has_where = obj.get("where") != null;
    const has_explicit_paths = obj.get("paths") != null;
    if (is_full or is_count or has_group or has_where or has_explicit_paths or opts.reads_all) {
        return @max(configured, FULL_PARSES_MAX);
    }
    return @max(configured, REPO_PARSES_MAX);
}
fn effective_scan_rows_max(obj: std.json.ObjectMap, opts: RunOptions) usize {
    const is_full = if (obj.get("full")) |v| (v == .bool and v.bool) else false;
    const is_agg = obj.get("group") != null or obj.get("agg") != null;
    return if (is_full or is_agg or opts.reads_all) SCAN_ROWS_AGG_MAX else SCAN_ROWS_MAX;
}
fn effective_parse_deadline_ms(obj: std.json.ObjectMap, opts: RunOptions) u64 {
    if (opts.parse_ms_max) |parse_ms_max| return parse_ms_max;
    const is_full = if (obj.get("full")) |v| (v == .bool and v.bool) else false;
    const is_agg = obj.get("group") != null or obj.get("agg") != null;
    return if (is_full or is_agg or opts.reads_all) PARSE_DEADLINE_AGG_MS else PARSE_DEADLINE_MS;
}

/// Runs a unified repository/AST query from raw JSON arguments.
pub fn run_repo_query(
    scout: *Scout,
    arena: Allocator,
    args_json: []const u8,
    structured: bool,
) Allocator.Error!Result {
    return run_repo_query_with_options(scout, arena, args_json, structured, .{});
}

/// Runs a unified repository/AST query from raw JSON arguments with explicit `RunOptions`.
pub fn run_repo_query_with_options(
    scout: *Scout,
    arena: Allocator,
    args_json: []const u8,
    structured: bool,
    opts: RunOptions,
) Allocator.Error!Result {
    const parsed = std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        args_json,
        .{},
    ) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .text = try format_error_prompt(
                arena,
                "query arguments must be a valid JSON object",
                "symbols{path=\".\", limit=20}",
            ),
            .failed = true,
        },
    };
    return run_repo_query_value(scout, arena, parsed, structured, opts);
}

/// Runs a unified repository/AST query from a parsed `std.json.Value`.
pub fn run_repo_query_value(
    scout: *Scout,
    arena: Allocator,
    request: JsonValue,
    structured: bool,
    opts: RunOptions,
) Allocator.Error!Result {
    if (check_run_options(scout.io, opts)) |aborted| return aborted;
    if (request != .object) {
        return .{
            .text = try format_error_prompt(
                arena,
                "query arguments must be a JSON object",
                "symbols{path=\".\", limit=20}",
            ),
            .failed = true,
        };
    }
    const obj = request.object;

    // 1. Recall by handle ID
    if (obj.get("recall")) |rec| {
        if (rec == .string and rec.string.len > 0) {
            return run_recall(scout, arena, rec.string, structured);
        }
    }

    // 2. Continue / resume a bounded scan by handle ID
    if (obj.get("continue")) |cont| {
        if (cont == .string and cont.string.len > 0) {
            return run_continue(scout, arena, cont.string, obj, structured, opts);
        }
    }

    // 3. Batched queries
    if (obj.get("queries")) |qval| {
        if (qval == .array) {
            return run_batch(scout, arena, request, qval.array.items, structured, opts);
        }
        return .{
            .text = try format_error_prompt(
                arena,
                "queries must be a JSON array",
                "db{queries={{id=\"q1\", from=\"symbols\", path=\".\"}}}",
            ),
            .failed = true,
        };
    }

    // 4. Single query
    var cache: ScanCache = .{};
    var batch_rows: std.hash_map.String([]Row) = .empty;
    const outcome = try execute_single(scout, arena, request, &cache, &batch_rows, 0, opts);
    return render_outcome(scout, arena, outcome, structured);
}

/// Rechecks current read_scope/admission policy for a stored query record and optional rows.
/// Returns a denial reason if any root, file, or row path is blocked; null if allowed.
fn check_record_access(
    scout: *Scout,
    arena: Allocator,
    rec: Store.Record,
    rows: ?[]const Row,
) Allocator.Error!?[]const u8 {
    if (rec.library_rooted and scout.library_roots == null) {
        return "library recall requires read_scope";
    }
    const tree = scout.access_tree();
    for (rec.roots) |path| {
        const reason = try tree.denied(arena, path);
        if (reason.len > 0) return reason;
        if (tree.read_scope == null and std.fs.path.isAbsolute(path)) {
            return "external source requires read_scope";
        }
    }
    for (rec.files) |file| {
        const reason = try tree.denied(arena, file.path);
        if (reason.len > 0) return reason;
        if (tree.read_scope == null and std.fs.path.isAbsolute(file.path)) {
            return "external source requires read_scope";
        }
    }
    if (rows) |rs| {
        for (rs) |row| {
            const cell = row.get("path") orelse continue;
            if (cell != .string or cell.string.len == 0) continue;
            const reason = try tree.denied(arena, cell.string);
            if (reason.len > 0) return reason;
            if (tree.read_scope == null and std.fs.path.isAbsolute(cell.string)) {
                return "external source requires read_scope";
            }
        }
    }
    return null;
}

/// Checks stored JSON row paths against `scout`'s current admission policy.
fn check_payload_row_paths(
    scout: *Scout,
    arena: Allocator,
    payload_json: []const u8,
) Allocator.Error!?[]const u8 {
    if (payload_json.len == 0) return null;
    const saved = std.json.parseFromSliceLeaky(JsonValue, arena, payload_json, .{}) catch {
        return null;
    };
    if (saved != .object) return null;
    const rows_val = saved.object.get("rows") orelse return null;
    if (rows_val != .array) return null;
    const tree = scout.access_tree();
    for (rows_val.array.items) |item| {
        if (item != .object) continue;
        const pv = item.object.get("path") orelse continue;
        if (pv != .string or pv.string.len == 0) continue;
        const reason = try tree.denied(arena, pv.string);
        if (reason.len > 0) return reason;
        if (tree.read_scope == null and std.fs.path.isAbsolute(pv.string)) {
            return "external source requires read_scope";
        }
    }
    return null;
}

/// Clones a stored query handle from `from_scout` into `to_scout` for subagent handoff.
/// Rechecks `to_scout`'s read_scope on all stored roots, files, and row paths.
/// Returns the new handle ID in `to_scout.store`, or null if unknown/foreign/expired/denied.
pub fn clone_handle(
    from_scout: *Scout,
    to_scout: *Scout,
    arena: Allocator,
    handle_id: []const u8,
) Allocator.Error!?[]const u8 {
    const from_store = from_scout.store orelse return null;
    const to_store = to_scout.store orelse return null;
    const now_ms = to_scout.now_ms();
    const got = try from_store.get(arena, from_scout.session, handle_id, now_ms);
    if (got.why != .found) return null;
    if (try check_record_access(to_scout, arena, got.record, null) != null) return null;
    if (try check_payload_row_paths(to_scout, arena, got.record.request_json) != null) return null;
    var rec = got.record;
    rec.session = to_scout.session;
    rec.clone_parent = got.record.short;
    rec.root = to_store.root;
    return to_store.put(arena, rec, now_ms);
}

// ---------------------------------------------------------------------------
// Scan cache (shared across batched `queries`)
// ---------------------------------------------------------------------------

const ScanCache = struct {
    const ENTRIES_MAX: usize = 8;

    const Entry = struct {
        loaded_content: bool,
        collected: scout_query.Collected,
        roots: []const []const u8,
        path_prefix: []const u8,
        glob_pat: []const u8,
        lang_filter: []const u8,
    };

    const BatchKey = struct {
        entity: u8,
        path_hash: u64,

        fn make(entity: RepoEntity, path: []const u8) BatchKey {
            return .{
                .entity = @backingInt(entity),
                .path_hash = Store.AstCache.make_path_hash(path),
            };
        }
    };

    const BatchScan = struct {
        scan: FileScan,
        complete: bool,
    };

    in_batch: bool = false,
    /// When true, `entries` and `batch_scans` are immutable so batch workers can read lock-free.
    frozen: bool = false,
    /// When true, Phase 1 walked paths without loading file bytes and Phase 2 served ASTs via stamps.
    zero_read_warm: bool = false,
    entries: [ENTRIES_MAX]Entry = undefined,
    entry_len: usize = 0,
    /// Unfiltered `FileScan` entries materialized in this batch's arena (zero mutex, zero clone).
    batch_scans: std.hash_map.Auto(BatchKey, BatchScan) = .empty,
    fn has_covering(
        self: *const ScanCache,
        roots: []const []const u8,
        need_content: bool,
        allow_broader_roots: bool,
        path_prefix: []const u8,
        glob_pat: []const u8,
        lang_filter: []const u8,
    ) bool {
        for (self.entries[0..self.entry_len]) |e| {
            if (need_content and !e.loaded_content) continue;
            const same_glob = std.mem.eql(u8, e.glob_pat, glob_pat);
            const same_lang = std.mem.eql(u8, e.lang_filter, lang_filter);
            if (e.glob_pat.len > 0 and !same_glob) continue;
            if (e.lang_filter.len > 0 and !same_lang) continue;
            const exact_roots = same_roots(e.roots, roots);
            const prefix_covered = std.mem.eql(u8, e.path_prefix, path_prefix) or
                (e.path_prefix.len == 0 and path_prefix.len > 0);
            const broader_roots = allow_broader_roots and !exact_roots and !e.collected.partial and
                !e.collected.non_source_partial and e.path_prefix.len == 0 and
                roots_covered_by(e.roots, roots);
            if ((exact_roots and prefix_covered) or broader_roots) return true;
        }
        return false;
    }
    fn ensure(
        self: *ScanCache,
        scout: *Scout,
        arena: Allocator,
        roots: []const []const u8,
        need_content: bool,
        allow_broader_roots: bool,
        path_prefix: []const u8,
        glob_pat: []const u8,
        lang_filter: []const u8,
        path_filter: ?scout_query.PathFilter,
    ) Allocator.Error!scout_query.Collected {
        for (self.entries[0..self.entry_len]) |e| {
            if (need_content and !e.loaded_content) continue;
            const same_glob = std.mem.eql(u8, e.glob_pat, glob_pat);
            const same_lang = std.mem.eql(u8, e.lang_filter, lang_filter);
            if (e.glob_pat.len > 0 and !same_glob) continue;
            if (e.lang_filter.len > 0 and !same_lang) continue;

            const exact_roots = same_roots(e.roots, roots);
            const prefix_covered = std.mem.eql(u8, e.path_prefix, path_prefix) or
                (e.path_prefix.len == 0 and path_prefix.len > 0);
            const broader_roots = allow_broader_roots and !exact_roots and !e.collected.partial and
                !e.collected.non_source_partial and e.path_prefix.len == 0 and
                roots_covered_by(e.roots, roots);
            if (!(exact_roots and prefix_covered) and !broader_roots) continue;

            if (exact_roots and std.mem.eql(u8, e.path_prefix, path_prefix) and
                same_glob and same_lang and path_filter == null)
            {
                return e.collected;
            }
            return try filter_collected(
                arena,
                e.collected,
                if (exact_roots) &.{} else roots,
                path_prefix,
                if (same_glob) "" else glob_pat,
                if (same_lang) "" else lang_filter,
                path_filter,
            );
        }

        const tree = scout.access_tree();
        const bounds = scout.effective_bounds();

        // In a batch, cache walks filtered only by `(glob_pat, lang_filter)` so queries over
        // the same scope with different `where.path` predicates reuse one disk walk.
        if (self.in_batch and path_filter != null) {
            const batch_filter_ctx: WalkPathFilterCtx = .{
                .entity = .calls,
                .glob_pat = glob_pat,
                .lang_filter = lang_filter,
                .where_val = null,
            };
            const walk_pf: ?scout_query.PathFilter = if (batch_filter_ctx.active())
                batch_filter_ctx.as_filter()
            else
                null;
            const collected = try scout_query.collect_sources_filtered(
                scout.io,
                arena,
                tree,
                scout.finder,
                bounds,
                roots,
                need_content,
                path_prefix,
                walk_pf,
            );
            if (!self.frozen and self.entry_len < ENTRIES_MAX) {
                self.entries[self.entry_len] = .{
                    .loaded_content = need_content,
                    .collected = collected,
                    .roots = roots,
                    .path_prefix = path_prefix,
                    .glob_pat = if (walk_pf != null) glob_pat else "",
                    .lang_filter = if (walk_pf != null) lang_filter else "",
                };
                self.entry_len += 1;
            }
            return try filter_collected(arena, collected, &.{}, "", "", "", path_filter);
        }

        const collected = try scout_query.collect_sources_filtered(
            scout.io,
            arena,
            tree,
            scout.finder,
            bounds,
            roots,
            need_content,
            path_prefix,
            path_filter,
        );
        if (!self.frozen and path_filter == null and self.entry_len < ENTRIES_MAX) {
            self.entries[self.entry_len] = .{
                .loaded_content = need_content,
                .collected = collected,
                .roots = roots,
                .path_prefix = path_prefix,
                .glob_pat = "",
                .lang_filter = "",
            };
            self.entry_len += 1;
        }
        return collected;
    }

    fn filter_collected(
        arena: Allocator,
        base: scout_query.Collected,
        roots: []const []const u8,
        path_prefix: []const u8,
        glob_pat: []const u8,
        lang_filter: []const u8,
        path_filter: ?scout_query.PathFilter,
    ) Allocator.Error!scout_query.Collected {
        var filtered: std.ArrayList(scout_query.Source) = .empty;
        for (base.sources) |src| {
            if (roots.len > 0 and !source_in_roots(roots, src.path)) continue;
            if (path_prefix.len > 0 and !std.mem.startsWith(u8, src.path, path_prefix)) continue;
            if (glob_pat.len > 0 and !glob_match_rooted(glob_pat, src.root, src.path)) continue;
            if (lang_filter.len > 0) {
                const lang_info = universal.language_for_path(src.path);
                if (!lang_matches(lang_info, lang_filter)) continue;
            }
            if (path_filter) |pf| {
                if (!pf.allow_file(pf.ctx, src.path)) continue;
            }
            try filtered.append(arena, src);
        }
        var out = base;
        out.sources = filtered.items;
        return out;
    }
};

pub fn root_covers_path(root: []const u8, path: []const u8) bool {
    const clean = std.mem.trimEnd(u8, root, "/");
    if (clean.len == 0 or std.mem.eql(u8, clean, ".")) return true;
    if (std.mem.eql(u8, path, clean)) return true;
    return path.len > clean.len and path[clean.len] == '/' and std.mem.startsWith(u8, path, clean);
}

fn source_in_roots(roots: []const []const u8, path: []const u8) bool {
    for (roots) |r| {
        if (root_covers_path(r, path)) return true;
    }
    return false;
}

fn roots_covered_by(cached_roots: []const []const u8, req_roots: []const []const u8) bool {
    if (req_roots.len == 0) return false;
    for (req_roots) |req| {
        const clean_req = std.mem.trimEnd(u8, req, "/");
        var covered = false;
        for (cached_roots) |cr| {
            if (root_covers_path(cr, clean_req)) {
                covered = true;
                break;
            }
        }
        if (!covered) return false;
    }
    return true;
}

const WalkPathFilterCtx = struct {
    entity: RepoEntity,
    glob_pat: []const u8,
    lang_filter: []const u8,
    where_val: ?JsonValue,

    fn active(self: WalkPathFilterCtx) bool {
        if (self.entity == .files) return false;
        if (self.glob_pat.len > 0 or self.lang_filter.len > 0) return true;
        if (self.where_val) |wv| {
            if (wv == .object and wv.object.get("path") != null) return true;
        }
        return false;
    }

    fn as_filter(self: *const WalkPathFilterCtx) scout_query.PathFilter {
        return .{
            .ctx = self,
            .allow_dir = allow_dir_cb,
            .allow_file = allow_file_cb,
        };
    }

    fn allow_dir_cb(raw: *const anyopaque, path: []const u8) bool {
        const self: *const WalkPathFilterCtx = @ptrCast(@alignCast(raw));
        const wv = self.where_val orelse return true;
        if (wv != .object) return true;
        const pv = wv.object.get("path") orelse return true;
        if (pv != .object) return true;
        const np_keys = [_][]const u8{ "not_prefix", "not_starts_with" };
        for (np_keys) |k| {
            if (pv.object.get(k)) |v| {
                if (dir_blocked_by_not_prefix(path, v)) return false;
            }
        }
        return true;
    }

    fn dir_matches_not_prefix(path: []const u8, np: []const u8) bool {
        if (np.len == 0) return false;
        if (std.mem.startsWith(u8, path, np)) return true;
        return np.len == path.len + 1 and np[path.len] == '/' and
            std.mem.eql(u8, path, np[0..path.len]);
    }

    fn dir_blocked_by_not_prefix(path: []const u8, v: JsonValue) bool {
        return switch (v) {
            .string => |np| dir_matches_not_prefix(path, np),
            .array => |arr| blk: {
                for (arr.items) |item| {
                    if (item == .string and dir_matches_not_prefix(path, item.string)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        };
    }

    fn allow_file_cb(raw: *const anyopaque, path: []const u8) bool {
        const self: *const WalkPathFilterCtx = @ptrCast(@alignCast(raw));
        if (self.glob_pat.len > 0 and !glob_match(self.glob_pat, path)) return false;
        if (!path_passes_where(self.where_val, path)) return false;
        if (self.lang_filter.len > 0) {
            const lang_info = universal.language_for_path(path);
            if (!lang_matches(lang_info, self.lang_filter)) return false;
        }
        return true;
    }
};

fn same_roots(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y)) return false;
    }
    return true;
}

// ---------------------------------------------------------------------------
// Recall & Continue
// ---------------------------------------------------------------------------

const DEFAULT_NEXT_STEP = "symbols{path=\".\", limit=20}";

fn run_recall(
    scout: *Scout,
    arena: Allocator,
    handle_id: []const u8,
    structured: bool,
) Allocator.Error!Result {
    const store = scout.store orelse return .{
        .text = try format_error_prompt(
            arena,
            "query recall unavailable: no session store",
            DEFAULT_NEXT_STEP,
        ),
        .failed = true,
    };
    const got = try store.get(arena, scout.session, handle_id, scout.now_ms());
    if (got.why != .found) {
        return .{
            .text = try format_error_prompt(arena, got.why.text(), DEFAULT_NEXT_STEP),
            .failed = true,
        };
    }
    if (try check_record_access(scout, arena, got.record, null)) |why| {
        return .{
            .text = try format_error_prompt(
                arena,
                try std.fmt.allocPrint(arena, "recall blocked: {s}", .{why}),
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    }
    if (try check_payload_row_paths(scout, arena, got.record.request_json)) |why| {
        return .{
            .text = try format_error_prompt(
                arena,
                try std.fmt.allocPrint(arena, "recall blocked: {s}", .{why}),
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("Query {s} recalled (scope: {s}", .{
        got.record.short,
        got.record.scope,
    }) catch return error.OutOfMemory;
    if (got.record.clone_parent.len > 0) {
        w.print("; clone of {s}", .{got.record.clone_parent}) catch return error.OutOfMemory;
    }
    w.writeAll(").\n") catch return error.OutOfMemory;
    w.writeAll(got.record.text) catch return error.OutOfMemory;
    const text = out.written();
    if (text.len > scout.effective_bounds().packet_bytes_max) {
        return .{
            .text = try format_error_prompt(
                arena,
                "recalled query exceeds output bound",
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    }
    return .{
        .text = text,
        .details_json = if (structured) got.record.request_json else "",
    };
}

fn run_continue(
    scout: *Scout,
    arena: Allocator,
    handle_id: []const u8,
    overrides: std.json.ObjectMap,
    structured: bool,
    opts: RunOptions,
) Allocator.Error!Result {
    const store = scout.store orelse return .{
        .text = try format_error_prompt(
            arena,
            "query continue unavailable: no session store",
            DEFAULT_NEXT_STEP,
        ),
        .failed = true,
    };
    const got = try store.get(arena, scout.session, handle_id, scout.now_ms());
    if (got.why != .found) {
        return .{
            .text = try format_error_prompt(arena, got.why.text(), DEFAULT_NEXT_STEP),
            .failed = true,
        };
    }
    if (try check_record_access(scout, arena, got.record, null)) |why| {
        return .{
            .text = try format_error_prompt(
                arena,
                try std.fmt.allocPrint(arena, "continue blocked: {s}", .{why}),
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    }
    const saved = std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        got.record.request_json,
        .{},
    ) catch {
        return .{
            .text = try format_error_prompt(
                arena,
                "stored query handle cannot be resumed",
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    };
    if (saved != .object) {
        return .{
            .text = try format_error_prompt(
                arena,
                "stored query handle is invalid",
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    }
    const orig_req = saved.object.get("request") orelse {
        return .{
            .text = try format_error_prompt(
                arena,
                "stored query handle has no request",
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    };
    if (orig_req != .object) {
        return .{
            .text = try format_error_prompt(
                arena,
                "stored query handle request is invalid",
                DEFAULT_NEXT_STEP,
            ),
            .failed = true,
        };
    }

    var saved_start_file: usize = 0;
    if (saved.object.get("start_file_index")) |sf| {
        if (sf == .integer and sf.integer >= 0) saved_start_file = @intCast(sf.integer);
    }
    var saved_next_file: ?usize = null;
    if (saved.object.get("next_file_index")) |nf| {
        if (nf == .integer and nf.integer >= 0) saved_next_file = @intCast(nf.integer);
    }
    const saved_next_offset: ?JsonValue = blk: {
        const no = saved.object.get("next_offset") orelse break :blk null;
        if (no == .integer and no.integer >= 0) break :blk no;
        break :blk null;
    };

    var merged = try orig_req.object.clone(arena);
    var it = overrides.iterator();
    while (it.next()) |entry| {
        if (std.meta.stringToEnum(RequestField, entry.key_ptr.*) == .@"continue") continue;
        try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }

    // Drain remaining rows in the current file batch before advancing `next_file_index`.
    var resume_file_index: usize = saved_start_file;
    if (overrides.get("_start_file")) |sf_v| {
        if (sf_v == .integer and sf_v.integer >= 0) {
            resume_file_index = @intCast(sf_v.integer);
            try merged.put(arena, "offset", .{ .integer = 0 });
        }
    } else if (saved_next_offset) |no| {
        if (overrides.get("offset") == null) {
            try merged.put(arena, "offset", no);
        }
    } else if (saved_next_file) |nf| {
        resume_file_index = nf;
        if (overrides.get("offset") == null) {
            try merged.put(arena, "offset", .{ .integer = 0 });
        }
    }
    var cache: ScanCache = .{};
    var batch_rows: std.hash_map.String([]Row) = .empty;
    const outcome = try execute_single(
        scout,
        arena,
        .{ .object = merged },
        &cache,
        &batch_rows,
        resume_file_index,
        opts,
    );
    return render_outcome(scout, arena, outcome, structured);
}

// ---------------------------------------------------------------------------
// Batched queries
// ---------------------------------------------------------------------------

fn run_batch(
    scout: *Scout,
    arena: Allocator,
    root_request: JsonValue,
    items: []const JsonValue,
    structured: bool,
    opts: RunOptions,
) Allocator.Error!Result {
    if (items.len == 0) {
        return .{
            .text = try format_error_prompt(
                arena,
                "queries array must not be empty",
                "db{queries={{id=\"q1\", from=\"symbols\", path=\".\"}}}",
            ),
            .failed = true,
        };
    }
    if (items.len > BATCH_QUERIES_MAX) {
        return .{
            .text = try format_error_prompt(
                arena,
                "too many queries in one batch (max 16)",
                "db{queries={{id=\"q1\", from=\"symbols\", path=\".\", limit=20}}}",
            ),
            .failed = true,
        };
    }

    var cache: ScanCache = .{ .in_batch = items.len >= 2 };
    var batch_rows: std.hash_map.String([]Row) = .empty;
    const outcomes = try arena.alloc(QueryOutcome, items.len);
    const merged_objs = try arena.alloc(std.json.ObjectMap, items.len);
    const sub_ids = try arena.alloc([]const u8, items.len);
    const order = try arena.alloc(usize, items.len);
    const prio = try arena.alloc(u8, items.len);
    const path_len = try arena.alloc(usize, items.len);
    const root_obj = root_request.object;
    for (items, 0..) |item, idx| {
        if (item != .object) {
            return .{
                .text = try format_error_prompt(
                    arena,
                    "each entry in queries must be an object",
                    "db{queries={{id=\"q1\", from=\"symbols\", path=\".\"}}}",
                ),
                .failed = true,
            };
        }
        // Inherit top-level path/paths/glob/lang if not overridden on sub-query.
        var merged = try item.object.clone(arena);
        const inherit = [_][]const u8{ "path", "paths", "glob", "lang" };
        for (inherit) |k| {
            if (merged.get(k) == null) {
                if (root_obj.get(k)) |v| try merged.put(arena, k, v);
            }
        }
        const sub_id = if (merged.get("id")) |idv|
            (if (idv == .string) idv.string else try std.fmt.allocPrint(arena, "q{d}", .{idx + 1}))
        else
            try std.fmt.allocPrint(arena, "q{d}", .{idx + 1});
        merged_objs[idx] = merged;
        sub_ids[idx] = sub_id;
        order[idx] = idx;
        // Schedule unfiltered / content-needing scans first to maximize ScanCache reuse across
        // queries (skipping reordering if any query references an earlier batch id via `paths`).
        const has_glob = merged.get("glob") != null;
        const from_s = if (merged.get("from")) |fv| (if (fv == .string) fv.string else "") else "";
        const is_files = std.mem.eql(u8, from_s, "files");
        const has_ref = if (merged.get("paths")) |pv| (pv == .string) else false;
        prio[idx] = if (has_ref) 3 else if (!has_glob and !is_files) 0 else if (!has_glob) 1 else 2;
        path_len[idx] = if (merged.get("path")) |pv|
            (if (pv == .string) pv.string.len else std.math.maxInt(usize))
        else if (merged.get("paths") != null)
            std.math.maxInt(usize)
        else
            0;
    }

    // Only reorder independent queries (when no query references an earlier batch id).
    var any_dep = false;
    for (prio) |p| if (p == 3) {
        any_dep = true;
        break;
    };
    if (!any_dep and items.len >= 2) {
        // Stable insertion sort by priority, then broader (shorter) path first (n <= 16).
        for (1..order.len) |i| {
            const key_idx = order[i];
            const key_p = prio[key_idx];
            const key_len = path_len[key_idx];
            var j = i;
            while (j > 0) : (j -= 1) {
                const prev_idx = order[j - 1];
                const prev_p = prio[prev_idx];
                if (prev_p < key_p) break;
                if (prev_p == key_p and path_len[prev_idx] <= key_len) break;
                order[j] = prev_idx;
            }
            order[j] = key_idx;
        }
    }

    var all_repo_entities = !any_dep and items.len >= 2;
    if (all_repo_entities) {
        for (merged_objs) |mobj| {
            const from_s = if (mobj.get("from")) |fv|
                (if (fv == .string) fv.string else "")
            else
                "";
            if (std.meta.stringToEnum(RepoEntity, from_s) == null) {
                all_repo_entities = false;
                break;
            }
        }
    }

    const batch_workers = scan_worker_count(scout.finder, opts.scan_workers);
    var prescan_arenas: [SCAN_THREADS_MAX]std.heap.ArenaAllocator =
        @splat(.init(std.heap.smp_allocator));
    defer for (&prescan_arenas) |*pa| pa.deinit();
    var query_arenas: [BATCH_QUERIES_MAX]std.heap.ArenaAllocator =
        @splat(.init(std.heap.smp_allocator));
    defer for (&query_arenas) |*qa| qa.deinit();

    if (all_repo_entities and batch_workers > 1) {
        if (try run_batch_parallel(
            scout,
            arena,
            &cache,
            merged_objs,
            sub_ids,
            order,
            outcomes,
            &prescan_arenas,
            &query_arenas,
            batch_workers,
            opts,
        )) |aborted| return aborted;
    } else {
        for (order) |idx| {
            if (check_run_options(scout.io, opts)) |aborted| return aborted;
            var outcome = try execute_single(
                scout,
                arena,
                .{ .object = merged_objs[idx] },
                &cache,
                &batch_rows,
                0,
                opts,
            );
            outcome.id = sub_ids[idx];
            try batch_rows.put(arena, sub_ids[idx], outcome.all_rows);
            outcomes[idx] = outcome;
        }
    }
    var text_out: std.Io.Writer.Allocating = .init(arena);
    const tw = &text_out.writer;
    var json_out: std.Io.Writer.Allocating = .init(arena);
    const jw = &json_out.writer;

    jw.writeAll("{\"queries\":[") catch return error.OutOfMemory;
    var any_failed = false;
    for (outcomes, 0..) |o, idx| {
        if (o.failed) any_failed = true;
        if (idx > 0) {
            tw.writeAll("\n") catch return error.OutOfMemory;
            jw.writeAll(",") catch return error.OutOfMemory;
        }
        tw.print("=== {s} ===\n", .{o.id}) catch return error.OutOfMemory;
        const single = try render_outcome(scout, arena, o, true);
        tw.writeAll(single.text) catch return error.OutOfMemory;
        jw.writeAll(single.details_json) catch return error.OutOfMemory;
    }
    jw.writeAll("]}") catch return error.OutOfMemory;

    return .{
        .text = text_out.written(),
        .details_json = if (structured) json_out.written() else "",
        .failed = any_failed,
    };
}

const BATCH_QUERIES_MAX: usize = 16;

const PRESCAN_ENTITIES = [_]RepoEntity{ .symbols, .calls, .imports, .refs, .strings, .comments };

fn prescan_entity_bit(entity: RepoEntity) ?u3 {
    return switch (entity) {
        .symbols => 0,
        .calls => 1,
        .imports => 2,
        .refs => 3,
        .strings => 4,
        .comments => 5,
        else => null,
    };
}

fn prescan_mask_of(entity: RepoEntity) u8 {
    const bit = prescan_entity_bit(entity) orelse return 0;
    return @as(u8, 1) << bit;
}

/// Runs independent RepoEntity batch sub-queries in three phases:
/// 1) shared file collection into `cache`,
/// 2) unified single-parse multi-entity AST pre-scan across `Io.Group` workers (LPT order),
/// 3) concurrent `execute_single` over all sub-queries against the frozen read-only `cache`.
fn run_batch_parallel(
    scout: *Scout,
    arena: Allocator,
    cache: *ScanCache,
    merged_objs: []const std.json.ObjectMap,
    sub_ids: []const []const u8,
    order: []const usize,
    outcomes: []QueryOutcome,
    prescan_arenas: *[SCAN_THREADS_MAX]std.heap.ArenaAllocator,
    query_arenas: *[BATCH_QUERIES_MAX]std.heap.ArenaAllocator,
    batch_workers: u32,
    opts: RunOptions,
) Allocator.Error!?Result {
    const searcher = resolve_searcher(scout, opts);

    // Phase 1: collect shared file scopes (broadest first via `order`) for queries that will walk.
    const SubSpec = struct {
        entity: RepoEntity,
        roots: []const []const u8,
        glob_pat: []const u8,
        lang_filter: []const u8,
        path_prefix: []const u8,
        where_val: ?JsonValue,
        prefilter: LiteralPrefilter,
        parses_max: usize,
        has_literals: bool,
        eligible_prescan: bool,
    };
    const specs = try arena.alloc(SubSpec, merged_objs.len);
    var max_parses_budget: usize = 0;

    for (order) |idx| {
        if (check_run_options(scout.io, opts)) |aborted| return aborted;
        const obj = merged_objs[idx];
        const from_s = obj.get("from").?.string;
        const entity = std.meta.stringToEnum(RepoEntity, from_s).?;
        var scope_obj = try obj.clone(arena);
        if (scope_obj.get("path") == null and scope_obj.get("paths") == null) {
            try scope_obj.put(arena, "path", .{ .string = "." });
        }
        const parsed_roots = try scout_query.parse_roots_with_max(
            arena,
            .{ .object = scope_obj },
            scout.access_tree().checkout,
            scout_query.FILE_PATHS_MAX,
        );
        const roots: []const []const u8 = switch (parsed_roots) {
            .request => |r| r.roots,
            .failure => &.{},
        };
        const glob_pat = try request_glob(scout, arena, obj, roots);
        const lang_filter = if (obj.get("lang")) |v| (if (v == .string) v.string else "") else "";
        const where_val = obj.get("where");
        const path_prefix: []const u8 = if (where_val) |wv| extract_where_path_prefix(wv) else "";

        var literals: std.ArrayList([]const u8) = .empty;
        var icase_literals: std.ArrayList([]const u8) = .empty;
        var any_groups: std.ArrayList([]const []const u8) = .empty;
        var icase_any_groups: std.ArrayList([]const []const u8) = .empty;
        if (where_val) |wv| {
            try extract_where_literals(
                arena,
                wv,
                &literals,
                &icase_literals,
                &any_groups,
                &icase_any_groups,
            );
        }
        for ([_][]const u8{ "contains", "literal" }) |k| {
            if (obj.get(k)) |v| {
                if (v == .string and v.string.len >= 2) try literals.append(arena, v.string);
            }
        }
        const prefilter: LiteralPrefilter = .{
            .all = literals.items,
            .icase_all = icase_literals.items,
            .any_groups = any_groups.items,
            .icase_any_groups = icase_any_groups.items,
        };
        const has_literals = literals.items.len > 0 or any_groups.items.len > 0;
        const parses_max = effective_repo_parses_max(scout, obj, opts);
        const valid_glob = glob_brace_error(glob_pat) == null;
        var admitted = roots.len > 0 and valid_glob;
        if (admitted) {
            const tree = scout.access_tree();
            for (roots) |r| {
                if ((try tree.denied(arena, r)).len > 0) {
                    admitted = false;
                    break;
                }
            }
        }
        const will_walk = admitted and entity != .files and (searcher == null or !has_literals);
        const has_name_filter = switch (entity) {
            .symbols, .refs => (try extract_exact_column_filter(arena, where_val, "name")).len > 0,
            .calls => (try extract_exact_column_filter(arena, where_val, "callee")).len > 0 or
                (try extract_prefix_column_filter(arena, where_val, "callee")).len > 0 or
                (try extract_exact_column_filter(arena, where_val, "receiver")).len > 0 or
                (try extract_prefix_column_filter(arena, where_val, "receiver")).len > 0 or
                (try extract_exact_column_filter(arena, where_val, "leaf")).len > 0,
            else => false,
        };
        const eligible = admitted and prescan_mask_of(entity) != 0 and !has_name_filter and
            (searcher == null or !has_literals);
        if (eligible and parses_max > max_parses_budget) max_parses_budget = parses_max;
        specs[idx] = .{
            .entity = entity,
            .roots = roots,
            .glob_pat = glob_pat,
            .lang_filter = lang_filter,
            .path_prefix = path_prefix,
            .where_val = where_val,
            .prefilter = prefilter,
            .parses_max = parses_max,
            .has_literals = has_literals,
            .eligible_prescan = eligible and will_walk,
        };
    }

    const disk_tree = scout.tree.as_disk();
    const can_zero_read_warm = blk: {
        if (disk_tree == null) break :blk false;
        const st = scout.store orelse break :blk false;
        if (!st.ast_cache.has_stamps(scout.io)) break :blk false;
        var any_walk = false;
        for (specs) |sp| {
            const sp_walk = sp.entity != .files and (searcher == null or !sp.has_literals);
            if (!sp_walk) continue;
            any_walk = true;
            if (!sp.eligible_prescan) break :blk false;
        }
        break :blk any_walk;
    };

    for (order) |idx| {
        const sp = specs[idx];
        const sp_walk = sp.entity != .files and (searcher == null or !sp.has_literals);
        if (!sp_walk) continue;
        if (!sp.eligible_prescan and can_zero_read_warm) continue;
        const walk_filter_ctx: WalkPathFilterCtx = .{
            .entity = sp.entity,
            .glob_pat = sp.glob_pat,
            .lang_filter = sp.lang_filter,
            .where_val = sp.where_val,
        };
        const walk_filter: ?scout_query.PathFilter = if (walk_filter_ctx.active())
            walk_filter_ctx.as_filter()
        else
            null;
        _ = try cache.ensure(
            scout,
            arena,
            sp.roots,
            !can_zero_read_warm,
            true,
            sp.path_prefix,
            sp.glob_pat,
            sp.lang_filter,
            walk_filter,
        );
    }

    // Phase 2: unified single-parse multi-entity AST pre-scan across cached files.
    const PrescanTask = struct {
        src: scout_query.Source,
        builtin: grammars.Builtin,
        need_mask: u8,
        results: [PRESCAN_ENTITIES.len]?ScanCache.BatchScan = @splat(null),
    };
    var task_map: std.hash_map.String(usize) = .empty;
    var tasks: std.ArrayList(PrescanTask) = .empty;
    var need_import_cfg = false;
    var need_code_ir = false;
    for (specs) |sp| {
        if (!sp.eligible_prescan) continue;
        if (is_code_ir_entity(sp.entity)) need_code_ir = true;
        if (sp.entity == .imports or sp.entity == .refs or sp.entity == .calls) {
            need_import_cfg = true;
        }
    }
    var batch_import_cfg: ?import_config.ImportConfig = if (need_import_cfg)
        try import_config.ImportConfig.load(scout.io, arena, scout.access_tree(), null)
    else
        null;
    const batch_import_cfg_ptr: ?*const import_config.ImportConfig = if (batch_import_cfg) |*c|
        c
    else
        null;
    const batch_code_ir = if (need_code_ir)
        try code_ir_plan(scout, arena, batch_import_cfg_ptr)
    else
        null;
    for (cache.entries[0..cache.entry_len]) |entry| {
        if (!entry.loaded_content and !can_zero_read_warm) continue;
        for (entry.collected.sources) |src| {
            if (src.kind != .file) continue;
            if (src.data.len == 0 and !can_zero_read_warm) continue;
            const lang_info = universal.language_for_path(src.path);
            const builtin = lang_info.builtin orelse continue;
            var mask: u8 = 0;
            for (specs) |sp| {
                if (!sp.eligible_prescan) continue;
                const bit_mask = prescan_mask_of(sp.entity);
                if ((mask & bit_mask) != 0) continue;
                if (!source_in_roots(sp.roots, src.path)) continue;
                if (sp.path_prefix.len > 0 and !std.mem.startsWith(u8, src.path, sp.path_prefix)) continue;
                if (sp.glob_pat.len > 0 and
                    !glob_match_rooted(sp.glob_pat, src.root, src.path)) continue;
                if (sp.lang_filter.len > 0 and !lang_matches(lang_info, sp.lang_filter)) continue;
                if (!path_passes_where(sp.where_val, src.path)) continue;
                if (src.data.len > 0) {
                    if (sp.prefilter.active() and !sp.prefilter.matches(src.data)) continue;
                    if (sp.entity == .imports and !universal.has_possible_imports(
                        builtin,
                        src.data,
                        batch_import_cfg_ptr,
                    )) continue;
                }
                mask |= bit_mask;
            }
            if (mask == 0) continue;
            if (task_map.get(src.path)) |ti| {
                tasks.items[ti].need_mask |= mask;
            } else if (tasks.items.len < max_parses_budget) {
                try task_map.put(arena, src.path, tasks.items.len);
                try tasks.append(arena, .{
                    .src = src,
                    .builtin = builtin,
                    .need_mask = mask,
                });
            }
        }
    }
    if (tasks.items.len > 0) {
        // LPT (largest file first) keeps all cores saturated with zero tail barrier stalls.
        const order_idx = try arena.alloc(u32, tasks.items.len);
        for (order_idx, 0..) |*slot, i| slot.* = @intCast(i);
        const LptCtx = struct {
            items: []const PrescanTask,
            fn less(ctx: @This(), a: u32, b: u32) bool {
                return ctx.items[a].src.data.len > ctx.items[b].src.data.len;
            }
        };
        std.mem.sort(u32, order_idx, LptCtx{ .items = tasks.items }, LptCtx.less);

        const parse_ms_max = opts.parse_ms_max orelse PARSE_DEADLINE_AGG_MS;
        const parse_stop: Stop = blk: {
            const limit_ms = opts.deadline_ms orelse break :blk Stop.after_ms(
                scout.io,
                opts.stop,
                parse_ms_max,
            );
            const now_ms = std.Io.Timestamp.now(scout.io, .awake).toMilliseconds();
            const rem = limit_ms -| now_ms;
            if (rem <= 0) break :blk Stop.after_ms(scout.io, opts.stop, 1);
            break :blk Stop.after_ms(
                scout.io,
                opts.stop,
                @min(parse_ms_max, @as(u64, @intCast(rem))),
            );
        };

        const PrescanShared = struct {
            scout: *Scout,
            import_cfg: ?*const import_config.ImportConfig,
            code_ir: ?*CodeIrPlan,
            disk: ?*const tree_module.DiskTree,
            file_bytes_max: u32,
            stop: Stop,
            tasks: []PrescanTask,
            work_order: []const u32,
            arenas: *[SCAN_THREADS_MAX]std.heap.ArenaAllocator,
            next: std.atomic.Value(u32) = .init(0),
            oom: std.atomic.Value(bool) = .init(false),

            fn work(shared: *@This(), worker: u32) void {
                const w_arena = shared.arenas[worker].allocator();
                var parser: universal.ReusedParser = .{};
                defer parser.deinit();
                while (!shared.oom.load(.acquire)) {
                    const at = shared.next.fetchAdd(1, .monotonic);
                    if (at >= shared.work_order.len) return;
                    shared.stop.check() catch return;
                    const t = &shared.tasks[shared.work_order[at]];
                    var missing_mask: u8 = t.need_mask;
                    const path_hash = Store.AstCache.make_path_hash(t.src.path);
                    // Zero-read warm fast path: stat without opening/reading file bytes.
                    var stamp_opt = t.src.stamp;
                    if (stamp_opt == null and t.src.data.len == 0) {
                        if (shared.disk) |disk| {
                            if (disk.stat_stamp(t.src.path)) |st| {
                                if (st.size <= shared.file_bytes_max) stamp_opt = st;
                            }
                        }
                    }
                    if (stamp_opt) |st| {
                        for (PRESCAN_ENTITIES, 0..) |ent, bit| {
                            const bm = @as(u8, 1) << @intCast(bit);
                            if ((missing_mask & bm) == 0) continue;
                            const hit = ast_cache_lookup_by_stamp(
                                shared.scout,
                                w_arena,
                                ent,
                                Store.AstCache.make_stamp_key(ent, path_hash, st),
                                .{},
                            ) catch {
                                shared.oom.store(true, .release);
                                return;
                            };
                            if (hit) |cached| {
                                t.results[bit] = cached;
                                missing_mask &= ~bm;
                            }
                        }
                        if (missing_mask == 0) continue;
                    }
                    // Lazy disk read on stamp miss during zero-read warm pass.
                    if (t.src.data.len == 0) {
                        const disk_const = shared.disk orelse continue;
                        var disk_copy = disk_const.*;
                        const read = disk_copy.tree().read(
                            w_arena,
                            t.src.path,
                            shared.file_bytes_max,
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        };
                        if (read.missing or read.too_big or read.data.len == 0) continue;
                        const probe = read.data[0..@min(read.data.len, 4096)];
                        if (std.mem.findScalar(u8, probe, 0) != null) continue;
                        t.src.data = read.data;
                        t.src.stamp = read.stamp;
                    }
                    // Compute the content hash once per file, shared across remaining entities.
                    const file_hash = Store.AstCache.make_file_hash(t.src.path, t.src.data);
                    for (PRESCAN_ENTITIES, 0..) |ent, bit| {
                        const bm = @as(u8, 1) << @intCast(bit);
                        if ((missing_mask & bm) == 0) continue;
                        const hit = ast_cache_lookup_by_key(
                            shared.scout,
                            w_arena,
                            ent,
                            file_hash.for_entity(ent),
                            .{},
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        };
                        if (hit) |cached| {
                            t.results[bit] = cached;
                            missing_mask &= ~bm;
                        }
                    }
                    if (missing_mask == 0) continue;
                    const code_ir_plan_of = shared.code_ir;
                    if (code_ir_plan_of != null and code_ir_plan_of.?.mode == .on) {
                        const buffer = code_ir_buffer(
                            shared.scout,
                            w_arena,
                            code_ir_plan_of.?,
                            &parser,
                            t.src,
                            t.builtin,
                            shared.stop,
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        };
                        if (buffer) |fetched| {
                            defer release_fetched(fetched, shared.scout.io);
                            const held = fetched.buffer;
                            for (PRESCAN_ENTITIES, 0..) |ent, bit| {
                                const bm = @as(u8, 1) << @intCast(bit);
                                if ((missing_mask & bm) == 0) continue;
                                const hit = code_ir_scan(
                                    w_arena,
                                    held,
                                    ent,
                                    t.src,
                                    .{},
                                    .{},
                                    false,
                                    false,
                                    .{ .pinned = fetched.pin != null },
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                };
                                if (hit) |cached| {
                                    t.results[bit] = cached;
                                    missing_mask &= ~bm;
                                }
                            }
                            if (missing_mask == 0) continue;
                        }
                    }
                    // Parse the Tree-sitter AST once and extract every missing entity from it.
                    const tree = parser.parse(t.builtin, t.src.data, shared.stop) orelse continue;
                    defer ts.ts_tree_delete(tree);
                    var shadow_buffer: ?[]align(8) u8 = null;
                    if (code_ir_plan_of != null and code_ir_plan_of.?.mode == .shadow) {
                        shadow_buffer = code_ir_shadow_buffer(
                            shared.scout,
                            code_ir_plan_of.?,
                            t.src,
                            t.builtin,
                            tree,
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        };
                    }
                    defer if (shadow_buffer) |held| code_ir_plan_of.?.gpa.free(held);
                    const ts_lang = grammars.builtin_grammar(t.builtin).language;
                    const need_meta = (missing_mask & prescan_mask_of(.symbols)) != 0;
                    const need_defs = (missing_mask & (prescan_mask_of(.calls) |
                        prescan_mask_of(.refs) |
                        prescan_mask_of(.strings) |
                        prescan_mask_of(.comments))) != 0;
                    const defs: []const Finder.Def = if (need_meta)
                        (TreeFinder.defs_from_tree_with_metadata(
                            shared.scout.finder,
                            w_arena,
                            t.src.path,
                            t.src.data,
                            tree,
                            ts_lang,
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        }) orelse &.{}
                    else if (need_defs)
                        (TreeFinder.defs_from_tree(
                            shared.scout.finder,
                            w_arena,
                            t.src.path,
                            t.src.data,
                            tree,
                            ts_lang,
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        }) orelse &.{}
                    else
                        &.{};

                    for (PRESCAN_ENTITIES, 0..) |ent, bit| {
                        const bm = @as(u8, 1) << @intCast(bit);
                        if ((missing_mask & bm) == 0) continue;
                        var complete = true;
                        const scanned: FileScan = switch (ent) {
                            .symbols => .{
                                .symbols = universal.extract_symbols(
                                    w_arena,
                                    t.src.path,
                                    t.src.data,
                                    defs,
                                    TestBlocks.find_with_config(
                                        w_arena,
                                        if (shared.code_ir) |p| p.import_cfg else null,
                                        grammars.builtin_grammar(t.builtin).name,
                                        tree,
                                        t.src.data,
                                    ) catch {
                                        shared.oom.store(true, .release);
                                        return;
                                    },
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                },
                            },
                            .calls => blk: {
                                const res = universal.extract_calls_with_config(
                                    w_arena,
                                    t.src.path,
                                    t.src.data,
                                    tree,
                                    defs,
                                    .{},
                                    shared.import_cfg,
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                };
                                complete = !res.truncated;
                                break :blk .{ .calls = res.rows };
                            },
                            .imports => .{
                                .imports = universal.extract_imports_with_config(
                                    w_arena,
                                    t.src.path,
                                    t.src.data,
                                    tree,
                                    t.builtin,
                                    shared.import_cfg,
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                },
                            },
                            .refs => blk: {
                                const res = universal.extract_refs_filtered_status_with_config(
                                    w_arena,
                                    t.src.path,
                                    t.src.data,
                                    tree,
                                    defs,
                                    .{},
                                    shared.import_cfg,
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                };
                                complete = !res.truncated;
                                break :blk .{ .refs = res.rows };
                            },
                            .strings => .{
                                .strings = universal.extract_strings(
                                    w_arena,
                                    t.src.path,
                                    t.src.data,
                                    tree,
                                    defs,
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                },
                            },
                            .comments => .{
                                .comments = universal.extract_comments(
                                    w_arena,
                                    t.src.path,
                                    t.src.data,
                                    tree,
                                    defs,
                                ) catch {
                                    shared.oom.store(true, .release);
                                    return;
                                },
                            },
                            else => unreachable,
                        };
                        t.results[bit] = .{ .scan = scanned, .complete = complete };
                        if (shadow_buffer) |held| {
                            code_ir_compare(
                                shared.scout,
                                held,
                                t.src,
                                scanned,
                                complete,
                            ) catch {
                                shared.oom.store(true, .release);
                                return;
                            };
                        }
                        const stamp_key = if (t.src.stamp) |st|
                            Store.AstCache.make_stamp_key(ent, file_hash.path_hash, st)
                        else
                            null;
                        ast_cache_store_by_key(
                            shared.scout,
                            file_hash.for_entity(ent),
                            stamp_key,
                            .{},
                            scanned,
                            complete,
                        ) catch {
                            shared.oom.store(true, .release);
                            return;
                        };
                    }
                }
            }
        };

        var shared: PrescanShared = .{
            .scout = scout,
            .import_cfg = batch_import_cfg_ptr,
            .code_ir = batch_code_ir,
            .disk = disk_tree,
            .file_bytes_max = scout.effective_bounds().file_limit(false),
            .stop = parse_stop,
            .tasks = tasks.items,
            .work_order = order_idx,
            .arenas = prescan_arenas,
        };
        const wcount = @min(batch_workers, @as(u32, @intCast(tasks.items.len)));
        var group: std.Io.Group = .init;
        defer group.cancel(scout.io);
        for (0..wcount) |w| {
            group.async(scout.io, PrescanShared.work, .{ &shared, @as(u32, @intCast(w)) });
        }
        group.await(scout.io) catch {
            scout.io.recancel();
            if (check_run_options(scout.io, opts)) |aborted| return aborted;
        };
        if (shared.oom.load(.acquire)) return error.OutOfMemory;

        // Register all pre-scanned slices directly into `cache.batch_scans` (O(1) key, zero copy!).
        for (tasks.items) |t| {
            for (PRESCAN_ENTITIES, 0..) |ent, bit| {
                if (t.results[bit]) |bs| {
                    try cache.batch_scans.put(arena, ScanCache.BatchKey.make(ent, t.src.path), bs);
                }
            }
        }
    }

    // Freeze `cache` so Phase 3 workers read `entries` and `batch_scans` completely lock-free.
    cache.zero_read_warm = can_zero_read_warm;
    cache.frozen = true;
    // Phase 3: execute all independent sub-queries concurrently in per-query arenas.
    const QueryWork = struct {
        scout: *Scout,
        cache: *ScanCache,
        merged_objs: []const std.json.ObjectMap,
        sub_ids: []const []const u8,
        outcomes: []QueryOutcome,
        arenas: *[BATCH_QUERIES_MAX]std.heap.ArenaAllocator,
        opts: RunOptions,
        /// The caller's budget, which holds the scan limits: it is local to a thread.
        budget_inputs: context_budget.BudgetInputs,
        oom: std.atomic.Value(bool) = .init(false),

        fn run(ctx: *@This(), idx: usize) void {
            if (ctx.oom.load(.acquire)) return;
            const guard = context_budget.WindowGuard.enter_with_budget(ctx.budget_inputs);
            defer guard.exit();
            var empty_refs: std.hash_map.String([]Row) = .empty;
            var outcome = execute_single(
                ctx.scout,
                ctx.arenas[idx].allocator(),
                .{ .object = ctx.merged_objs[idx] },
                ctx.cache,
                &empty_refs,
                0,
                ctx.opts,
            ) catch {
                ctx.oom.store(true, .release);
                return;
            };
            outcome.id = ctx.sub_ids[idx];
            ctx.outcomes[idx] = outcome;
        }
    };

    var qwork: QueryWork = .{
        .scout = scout,
        .cache = cache,
        .merged_objs = merged_objs,
        .sub_ids = sub_ids,
        .outcomes = outcomes,
        .arenas = query_arenas,
        .opts = opts,
        .budget_inputs = context_budget.active_inputs(),
    };
    var qgroup: std.Io.Group = .init;
    defer qgroup.cancel(scout.io);
    for (0..merged_objs.len) |idx| {
        qgroup.async(scout.io, QueryWork.run, .{ &qwork, idx });
    }
    qgroup.await(scout.io) catch {
        scout.io.recancel();
        if (check_run_options(scout.io, opts)) |aborted| return aborted;
    };
    if (qwork.oom.load(.acquire)) return error.OutOfMemory;
    return null;
}
// ---------------------------------------------------------------------------
// Single query execution
// ---------------------------------------------------------------------------

pub const Coverage = enum { syntax, mixed, fallback };

const QueryOutcome = struct {
    id: []const u8 = "",
    entity_name: []const u8 = "",
    request: JsonValue = .null,
    roots: []const []const u8 = &.{},
    all_rows: []Row = &.{},
    page_rows: []Row = &.{},
    columns: []const []const u8 = &.{},
    explicit_select: bool = false,
    format: Format = .table,
    map_by: []const u8 = "",
    map_value: []const u8 = "",
    group_by: []const []const u8 = &.{},
    total: usize = 0,
    totals_rows: ?usize = null,
    totals_files: ?usize = null,
    offset: u32 = 0,
    limit: u32 = DEFAULT_LIMIT,
    /// When set, `.text` and `Scout.store` cap to this display row count while `page_rows` holds
    /// the larger Lua working set.
    text_limit: ?u32 = null,
    /// Null: the scan saw every row it was asked for.
    partial: ?Partial = null,
    more: bool = false,
    start_file_index: usize = 0,
    next_offset: ?usize = null,
    next_file_index: ?usize = null,
    files_scanned: usize = 0,
    files_parsed: usize = 0,
    files_skipped_prefilter: usize = 0,
    /// Files over the byte bound that a text filter could not read.
    files_unread: usize = 0,
    fallback_files: usize = 0,
    coverage: Coverage = .syntax,
    fallback_notes: []const []const u8 = &.{},
    /// What `test_block` does not say about the files in scope; "" when it says all.
    test_note: []const u8 = "",
    fallback_rows: []Row = &.{},
    issues: []const Issue = &.{},
    failed: bool = false,
    error_text: []const u8 = "",
};

fn execute_single(
    scout: *Scout,
    arena: Allocator,
    request_in: JsonValue,
    cache: *ScanCache,
    batch_rows: *const std.hash_map.String([]Row),
    start_file_index: usize,
    run_opts: RunOptions,
) Allocator.Error!QueryOutcome {
    var opts = run_opts;
    var request = request_in;
    var obj = request.object;
    var issues: std.ArrayList(Issue) = .empty;

    // Validate top-level keys (record non-fatal issues with did_you_mean for mistyped keys).
    const is_files_from = if (obj.get("from")) |fv|
        fv == .string and std.mem.eql(u8, fv.string, "files")
    else
        false;
    {
        var it = obj.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (std.meta.stringToEnum(RequestField, k) == null) {
                if (is_files_from and std.meta.stringToEnum(FilesTopField, k) != null) continue;
                const sugg = try ast_query.did_you_mean(arena, k, RequestField.ALL_NAMES, 3);
                try issues.append(arena, .{
                    .kind = .unknown_field,
                    .message = try std.fmt.allocPrint(arena, "unknown query field \"{s}\"", .{k}),
                    .did_you_mean = sugg,
                });
            }
        }
    }
    const from_val = obj.get("from") orelse {
        return .{
            .request = request,
            .failed = true,
            .error_text = try format_error_prompt(
                arena,
                "query requires \"from\" (entity name or query handle)",
                "symbols{path=\".\", limit=20}",
            ),
            .issues = issues.items,
        };
    };
    if (from_val != .string or from_val.string.len == 0) {
        return .{
            .request = request,
            .failed = true,
            .error_text = try format_error_prompt(
                arena,
                "\"from\" must be a nonempty string",
                "symbols{path=\".\", limit=20}",
            ),
            .issues = issues.items,
        };
    }
    const from_name = from_val.string;

    // Parse format
    var format: Format = .table;
    if (obj.get("format")) |fv| {
        if (fv == .string) {
            if (std.meta.stringToEnum(Format, fv.string)) |f| {
                format = f;
            } else {
                const sugg = try ast_query.did_you_mean(arena, fv.string, Format.ALL_NAMES, 3);
                const msg = try std.fmt.allocPrint(arena, "unknown format \"{s}\"", .{fv.string});
                try issues.append(arena, .{
                    .kind = .unknown_format,
                    .message = msg,
                    .did_you_mean = sugg,
                });
                return .{
                    .entity_name = from_name,
                    .request = request,
                    .issues = issues.items,
                    .failed = true,
                    .error_text = try format_issue_error(
                        arena,
                        issues.items[issues.items.len - 1],
                        from_name,
                    ),
                };
            }
        }
    }

    const map_by = if (obj.get("by")) |v| (if (v == .string) v.string else "") else "";
    const map_value = if (obj.get("value")) |v| (if (v == .string) v.string else "") else "";
    const full_text = if (obj.get("full")) |v|
        (v == .bool and v.bool)
    else if (obj.get("slice")) |v|
        (v == .bool and !v.bool)
    else
        false;
    const limits = active_limits();
    const has_explicit_limit = obj.get("limit") != null;
    const text_limit_raw = scout_query.option(obj.get("limit"), limits.default_rows, 1) orelse
        limits.default_rows;
    const text_limit_capped = @min(text_limit_raw, MAX_LIMIT);
    const lua_rows_limit: ?u32 = if (!has_explicit_limit and obj.get("_rows_limit") != null)
        scout_query.option(obj.get("_rows_limit"), 0, 1)
    else
        null;
    // More rows than a shown page: a step of the script reads them all.
    opts.reads_all = if (lua_rows_limit) |lr| lr > LUA_ROWS_MAX else false;
    const wide = opts.reads_all or obj.get("group") != null;
    const lua_cap: u32 = if (wide) LUA_AGG_ROWS_MAX else LUA_ROWS_MAX;
    const capped_limit: u32 = if (lua_rows_limit) |lr|
        @min(@max(lr, text_limit_capped), lua_cap)
    else
        text_limit_capped;
    const decoupled_text_limit: ?u32 = if (lua_rows_limit != null) text_limit_capped else null;
    if (obj.get("_rows_limit") != null or obj.get("_start_file") != null) {
        var clean = try obj.clone(arena);
        _ = clean.swapRemove("_rows_limit");
        _ = clean.swapRemove("_start_file");
        obj = clean;
        request = .{ .object = obj };
    }
    const offset = scout_query.option(obj.get("offset"), 0, 0) orelse 0;
    const searcher = resolve_searcher(scout, opts);
    // Determine source of rows: batch reference, stored handle refinement, or entity scan!
    var raw_rows: []Row = &.{};
    var roots: []const []const u8 = &.{};
    var partial: ?Partial = null;
    var pre_aggregated: bool = false;
    var where_filtered: bool = false;
    var pre_agg_rows: usize = 0;
    var pre_agg_files: usize = 0;
    var next_file_index: ?usize = null;
    var files_scanned: usize = 0;
    var files_parsed: usize = 0;
    var files_skipped_prefilter: usize = 0;
    var files_unread: usize = 0;
    var fallback_files: usize = 0;
    var coverage: Coverage = .syntax;
    var fallback_notes: []const []const u8 = &.{};
    var test_note: []const u8 = "";
    var known_columns: []const []const u8 = &.{};
    var shown_columns: []const []const u8 = &.{};

    if (batch_rows.get(from_name)) |prev_rows| {
        raw_rows = prev_rows;
    } else if (std.meta.stringToEnum(RepoEntity, from_name)) |entity| {
        if (entity == .files) {
            obj = try normalize_files_top_filters(arena, obj);
            request = .{ .object = obj };
        }
        known_columns = entity_columns(entity);
        shown_columns = default_columns(entity);
        if (entity != .ast) {
            switch (try resolve_column_aliases(arena, obj, known_columns, &issues)) {
                .ok => |fixed| {
                    obj = fixed;
                    request = .{ .object = obj };
                },
                .fault => |fault| return .{
                    .entity_name = from_name,
                    .request = request,
                    .issues = issues.items,
                    .failed = true,
                    .error_text = try query_next.unknown_column_error(
                        arena,
                        from_name,
                        obj,
                        fault,
                        known_columns,
                    ),
                },
            }
            try validate_entity_fields(arena, obj, known_columns, &issues);
            if (obj.get("pattern") != null) {
                try issues.append(arena, .{
                    .kind = .unknown_field,
                    .message = "unknown query field \"pattern\" (only valid for from=\"ast\")",
                    .did_you_mean = &.{},
                });
            }
        }

        // Resolve roots via scout's clean_roots
        var scope_obj = try obj.clone(arena);
        if (scope_obj.get("path") == null and scope_obj.get("paths") == null) {
            try scope_obj.put(arena, "path", .{ .string = "." });
        }
        const parsed_roots = try scout_query.parse_roots_with_max(
            arena,
            .{ .object = scope_obj },
            scout.access_tree().checkout,
            scout_query.FILE_PATHS_MAX,
        );
        roots = switch (parsed_roots) {
            .request => |r| r.roots,
            .failure => |reason| return .{
                .entity_name = from_name,
                .request = request,
                .failed = true,
                .error_text = try format_error_prompt(
                    arena,
                    reason,
                    try next_step_for_entity(arena, from_name),
                ),
                .issues = issues.items,
            },
        };

        // Check admission on roots
        const tree = scout.access_tree();
        for (roots) |r| {
            const denied = try tree.denied(arena, r);
            if (denied.len > 0) {
                return .{
                    .entity_name = from_name,
                    .request = request,
                    .failed = true,
                    .error_text = try format_error_prompt(
                        arena,
                        try std.fmt.allocPrint(arena, "query blocked: {s}", .{denied}),
                        try next_step_for_entity(arena, from_name),
                    ),
                    .issues = issues.items,
                };
            }
        }

        const raw_glob = if (obj.get("glob")) |v| (if (v == .string) v.string else "") else "";
        if (glob_brace_error(raw_glob)) |why| {
            return .{
                .entity_name = from_name,
                .request = request,
                .failed = true,
                .error_text = try format_error_prompt(
                    arena,
                    why,
                    try std.fmt.allocPrint(
                        arena,
                        "db{{from=\"{s}\", glob=\"src/{{a,b}}/*.zig\", limit=20}}",
                        .{from_name},
                    ),
                ),
                .issues = issues.items,
            };
        }
        const glob_pat = try request_glob(scout, arena, obj, roots);
        const lang_filter = if (obj.get("lang")) |v| (if (v == .string) v.string else "") else "";

        // Collect literal pre-filters from `where` + `contains` + `literal` + `match`
        var literals: std.ArrayList([]const u8) = .empty;
        var icase_literals: std.ArrayList([]const u8) = .empty;
        var any_groups: std.ArrayList([]const []const u8) = .empty;
        var icase_any_groups: std.ArrayList([]const []const u8) = .empty;
        if (obj.get("contains")) |v| {
            if (v == .string and v.string.len > 0) try literals.append(arena, v.string);
        }
        if (obj.get("literal")) |v| {
            if (v == .string and v.string.len > 0) try literals.append(arena, v.string);
        }
        if (entity != .files) {
            if (obj.get("where")) |wv| {
                try extract_where_literals(
                    arena,
                    wv,
                    &literals,
                    &icase_literals,
                    &any_groups,
                    &icase_any_groups,
                );
            }
        }
        const literal_prefilter: LiteralPrefilter = .{
            .all = literals.items,
            .icase_all = icase_literals.items,
            .any_groups = any_groups.items,
            .icase_any_groups = icase_any_groups.items,
        };
        const path_prefix: []const u8 = if (obj.get("where")) |wv|
            extract_where_path_prefix(wv)
        else
            "";
        const scan_res = blk: {
            // Fast fff in-memory frecency path for `from="files"` when line counts are not needed.
            if (entity == .files and start_file_index == 0 and !literal_prefilter.active() and
                !query_needs_lines(obj) and !FilesView.of(obj).wide)
            {
                if (searcher) |s| {
                    if (try try_fff_files_scan(
                        scout,
                        arena,
                        s,
                        roots,
                        obj,
                        glob_pat,
                        lang_filter,
                        opts,
                    )) |fff_res| {
                        break :blk fff_res;
                    }
                }
            }

            // Fast fff `multi_grep` / `live_grep_ex` prefilter when literals are present.
            if (entity != .files and start_file_index == 0 and
                (literals.items.len > 0 or any_groups.items.len > 0))
            {
                if (searcher) |s| {
                    const fff_lits: []const []const u8 = if (literals.items.len > 0)
                        literals.items
                    else
                        any_groups.items[0];
                    const allow_single_fallback = literals.items.len > 0 or fff_lits.len == 1;
                    switch (try try_fff_prefilter_sources(
                        scout,
                        arena,
                        s,
                        entity,
                        roots,
                        glob_pat,
                        lang_filter,
                        fff_lits,
                        allow_single_fallback,
                        opts,
                    )) {
                        .aborted => |fatal| break :blk ScanResult{ .fatal_error = fatal },
                        .fallback => {},
                        .sources => |prefiltered| {
                            var prefilter_issues: std.ArrayList(Issue) = .empty;
                            const pf_res = try scan_entity(
                                scout,
                                arena,
                                cache,
                                entity,
                                prefiltered,
                                obj,
                                glob_pat,
                                lang_filter,
                                literal_prefilter,
                                0,
                                true,
                                &prefilter_issues,
                                opts,
                            );
                            if (pf_res.fatal_error.len > 0) {
                                try issues.appendSlice(arena, prefilter_issues.items);
                                break :blk pf_res;
                            }
                            // Only accept prefiltered results when the scan finished completely;
                            // otherwise fall back to paginated native walk so `continue=qid`
                            // never skips or duplicates files.
                            if (pf_res.partial == null and pf_res.next_file_index == null) {
                                try issues.appendSlice(arena, prefilter_issues.items);
                                break :blk pf_res;
                            }
                        },
                    }
                }
            }

            // Native walk fallback: avoid reading file content eagerly for `from="files"`
            // unless content literals (`contains`/`literal`) are present, or when Phase 2 already
            // populated `cache.batch_scans` via zero-read warm stamps.
            // A query alone reads no content in the walk: its scan finds the stored rows by the
            // stamps, and reads the other files in batches that do not stay in `arena`.
            if (!cache.in_batch and scout.access_tree().disk_copy() != null) {
                cache.zero_read_warm = true;
            }
            const need_content = (entity != .files or literal_prefilter.active()) and
                !(cache.zero_read_warm and prescan_mask_of(entity) != 0);
            const max_depth: ?u32 = if (entity == .files)
                if (obj.get("where")) |wv| extract_where_max_depth(wv) else null
            else
                null;
            const prune_glob = entity == .files and has_prunable_glob(glob_pat);
            const cache_covers_files = entity == .files and
                cache.has_covering(roots, need_content, true, path_prefix, glob_pat, lang_filter);
            const use_pruned = entity == .files and !need_content and !cache_covers_files and
                (max_depth != null or prune_glob);
            const walk_filter_ctx: WalkPathFilterCtx = .{
                .entity = entity,
                .glob_pat = glob_pat,
                .lang_filter = lang_filter,
                .where_val = obj.get("where"),
            };
            const walk_filter: ?scout_query.PathFilter = if (walk_filter_ctx.active())
                walk_filter_ctx.as_filter()
            else
                null;
            const pruned: PrunedWalk = .{
                .roots = roots,
                .max_depth = max_depth,
                .glob_pat = if (prune_glob) glob_pat else "",
            };
            const collected = if (use_pruned)
                try scout_query.collect_sources_filtered(
                    scout.io,
                    arena,
                    scout.access_tree(),
                    scout.finder,
                    scout.effective_bounds(),
                    roots,
                    false,
                    path_prefix,
                    pruned.as_filter(),
                )
            else
                try cache.ensure(
                    scout,
                    arena,
                    roots,
                    need_content,
                    true,
                    path_prefix,
                    glob_pat,
                    lang_filter,
                    walk_filter,
                );
            // A `files` row measures a file the load bound left out, so only a walk
            // fault leaves its rows incomplete.
            if (collected.non_source_partial) {
                partial = .walk;
            }
            break :blk try scan_entity(
                scout,
                arena,
                cache,
                entity,
                collected.sources,
                obj,
                glob_pat,
                lang_filter,
                literal_prefilter,
                start_file_index,
                true,
                &issues,
                opts,
            );
        };
        raw_rows = scan_res.rows;
        // Links are read only when the query names `target`, and only on the first page.
        if (entity == .files and start_file_index == 0 and scan_res.fatal_error.len == 0 and
            query_names_column(obj, "target"))
        {
            const collected = try cache.ensure(scout, arena, roots, false, false, path_prefix, "", "", null);
            raw_rows = try with_link_rows(
                scout,
                arena,
                collected.sources,
                roots,
                glob_pat,
                lang_filter,
                path_prefix,
                FilesView.of(obj),
                raw_rows,
            );
        }
        if (scan_res.partial) |reason| partial = reason;
        next_file_index = scan_res.next_file_index;
        files_scanned = scan_res.files_scanned;
        files_parsed = scan_res.files_parsed;
        files_skipped_prefilter = scan_res.files_skipped_prefilter;
        files_unread = scan_res.files_unread;
        fallback_files = scan_res.fallback_files;
        coverage = scan_res.coverage;
        fallback_notes = scan_res.fallback_notes;
        pre_aggregated = scan_res.pre_aggregated;
        where_filtered = scan_res.where_filtered;
        pre_agg_rows = scan_res.pre_agg_rows;
        pre_agg_files = scan_res.pre_agg_files;
        if (scan_res.fatal_error.len > 0) {
            return .{
                .entity_name = from_name,
                .request = request,
                .roots = roots,
                .issues = issues.items,
                .failed = true,
                .error_text = scan_res.fatal_error,
            };
        }
        const test_use: TestScope.Use = switch (entity) {
            .symbols, .calls, .imports, .refs => .of_query(obj),
            else => .none,
        };
        if (test_use != .none) {
            const filter_ctx: WalkPathFilterCtx = .{
                .entity = entity,
                .glob_pat = glob_pat,
                .lang_filter = lang_filter,
                .where_val = obj.get("where"),
            };
            const walked = try cache.ensure(
                scout,
                arena,
                roots,
                false,
                true,
                path_prefix,
                glob_pat,
                lang_filter,
                if (filter_ctx.active()) filter_ctx.as_filter() else null,
            );
            var scope: TestScope = .{};
            for (walked.sources) |source| scope.add(source.path);
            test_note = try scope.note(arena) orelse "";
            if (scope.has_form and fallback_files > 0) test_note = try arena.print(
                "{s}{s}{s} for up to {d} files that no syntax tree describes",
                .{
                    test_note,
                    if (test_note.len > 0) "; " else "",
                    TestScope.NOT_KNOWN,
                    fallback_files,
                },
            );
        }
    } else switch (try load_handle_rows(scout, arena, from_name)) {
        .rows => |stored_rows| raw_rows = stored_rows,
        .blocked => |reason| return .{
            .entity_name = from_name,
            .request = request,
            .issues = issues.items,
            .failed = true,
            .error_text = try format_error_prompt(
                arena,
                try std.fmt.allocPrint(arena, "query blocked: {s}", .{reason}),
                DEFAULT_NEXT_STEP,
            ),
        },
        .not_found => {
            const sugg = try ast_query.did_you_mean(arena, from_name, RepoEntity.ALL_NAMES, 5);
            const msg = try std.fmt.allocPrint(
                arena,
                "unknown entity or handle \"{s}\"",
                .{from_name},
            );
            try issues.append(arena, .{
                .kind = .unknown_entity,
                .message = msg,
                .did_you_mean = sugg,
            });
            return .{
                .entity_name = from_name,
                .request = request,
                .issues = issues.items,
                .failed = true,
                .error_text = try format_issue_error(
                    arena,
                    issues.items[issues.items.len - 1],
                    from_name,
                ),
            };
        },
    }

    // 1. Filter rows with `where`
    var filtered: std.ArrayList(Row) = .empty;
    if (!pre_aggregated and !where_filtered) {
        if (obj.get("where")) |where_val| {
            var re_cache: RegexCache = .empty;
            for (raw_rows) |row| {
                if (try eval_where(arena, row, where_val, &issues, &re_cache)) {
                    try filtered.append(arena, row);
                }
            }
        } else {
            try filtered.appendSlice(arena, raw_rows);
        }
    } else {
        try filtered.appendSlice(arena, raw_rows);
    }

    // Parse `group` / `agg` up front so zero-hit fallback skips aggregate queries.
    var group_cols: std.ArrayList([]const u8) = .empty;
    for (try parse_column_list(arena, obj.get("group"))) |col| {
        try group_cols.append(arena, col);
    }
    const is_aggregate = group_cols.items.len > 0 or obj.get("agg") != null;

    // 1b. Bounded fallback on zero exact hits for non-aggregate repo/symbol/path queries so the
    // model gets actionable orientation in 1 turn while exact rows/count/total stay 0.
    var raw_fallback_rows: []Row = &.{};
    if (filtered.items.len == 0 and !is_aggregate and !has_fatal_where_issue(issues.items)) {
        if (std.meta.stringToEnum(RepoEntity, from_name)) |entity| {
            const has_filter = obj.get("where") != null or obj.get("contains") != null or
                obj.get("literal") != null or obj.get("match") != null;
            if (entity != .ast and has_filter) {
                const glob_pat = try request_glob(scout, arena, obj, roots);
                const lang_filter = if (obj.get("lang")) |v|
                    (if (v == .string) v.string else "")
                else
                    "";
                var used_fff_fallback = false;
                if (searcher) |s| {
                    var terms: std.ArrayList([]const u8) = .empty;
                    try collect_fff_fallback_terms(arena, obj, entity, &terms);
                    if (terms.items.len > 0 and roots.len == 1) {
                        switch (try try_fff_zero_hit_fallback(
                            scout,
                            arena,
                            s,
                            entity,
                            roots[0],
                            glob_pat,
                            lang_filter,
                            terms.items,
                            opts,
                        )) {
                            .aborted => |fatal| return .{
                                .entity_name = from_name,
                                .request = request,
                                .roots = roots,
                                .issues = issues.items,
                                .failed = true,
                                .error_text = fatal,
                            },
                            .none => {},
                            .found => |fff_fb| {
                                if (fff_fb.rows.len > 0) {
                                    raw_fallback_rows = fff_fb.rows;
                                    var notes: std.ArrayList([]const u8) = .empty;
                                    try notes.appendSlice(arena, fallback_notes);
                                    try notes.append(arena, fff_fb.note);
                                    fallback_notes = notes.items;
                                    used_fff_fallback = true;
                                }
                            },
                        }
                    }
                }
                if (!used_fff_fallback) {
                    var pool = raw_rows;
                    if (pool.len == 0 and roots.len > 0) {
                        const collected = try cache.ensure(
                            scout,
                            arena,
                            roots,
                            entity != .files,
                            entity != .files,
                            "",
                            "",
                            "",
                            null,
                        );
                        var dummy_issues: std.ArrayList(Issue) = .empty;
                        const rescan = try scan_entity(
                            scout,
                            arena,
                            cache,
                            entity,
                            collected.sources,
                            obj,
                            glob_pat,
                            lang_filter,
                            .{},
                            start_file_index,
                            false,
                            &dummy_issues,
                            opts,
                        );
                        if (rescan.fatal_error.len > 0) {
                            return .{
                                .entity_name = from_name,
                                .request = request,
                                .roots = roots,
                                .issues = issues.items,
                                .failed = true,
                                .error_text = rescan.fatal_error,
                            };
                        }
                        pool = rescan.rows;
                    }
                    if (pool.len > 0) {
                        const fb = try build_zero_hit_fallback(arena, pool, obj);
                        if (fb.rows.len > 0) {
                            raw_fallback_rows = fb.rows;
                            var notes: std.ArrayList([]const u8) = .empty;
                            try notes.appendSlice(arena, fallback_notes);
                            try notes.append(arena, fb.note);
                            fallback_notes = notes.items;
                        }
                    }
                }
                if (find_plain_where_wildcard(obj)) |guess| {
                    var notes: std.ArrayList([]const u8) = .empty;
                    try notes.appendSlice(arena, fallback_notes);
                    try notes.append(arena, try format_wildcard_hint(arena, guess));
                    fallback_notes = notes.items;
                }
            }
        }
    }

    // 2. Group & Aggregate (`group` / `agg`)
    var working_rows: []Row = filtered.items;
    const totals_rows: ?usize = if (pre_aggregated) pre_agg_rows else filtered.items.len;
    const totals_files: ?usize = if (pre_aggregated)
        pre_agg_files
    else
        (try collect_record_files(arena, filtered.items)).len;
    if (is_aggregate and !pre_aggregated) {
        working_rows = try apply_group_agg(
            arena,
            working_rows,
            group_cols.items,
            obj.get("agg"),
            &issues,
        );
    }
    // 3. Post-aggregation `having`
    if (obj.get("having")) |having_val| {
        var after_having: std.ArrayList(Row) = .empty;
        var re_cache: RegexCache = .empty;
        for (working_rows) |row| {
            if (try eval_where(arena, row, having_val, &issues, &re_cache)) {
                try after_having.append(arena, row);
            }
        }
        working_rows = after_having.items;
    }

    // Fail closed on unknown WhereOp or AggOp.
    for (issues.items) |iss| {
        if (iss.kind == .unknown_operator or iss.kind == .unknown_agg) {
            return .{
                .entity_name = from_name,
                .request = request,
                .roots = roots,
                .issues = issues.items,
                .failed = true,
                .error_text = try format_issue_error(arena, iss, from_name),
            };
        }
    }

    // 4. Order (`order`)
    if (obj.get("order")) |order_val| {
        try apply_order(arena, working_rows, order_val);
    }

    // 5. Slice / full text normalization & `select` projection
    const raw_select_cols = try parse_string_list(arena, obj.get("select"));
    var select_cols: []const []const u8 = raw_select_cols;
    if (raw_select_cols.len > 0 and known_columns.len > 0 and
        group_cols.items.len == 0 and obj.get("agg") == null)
    {
        var valid_sel: std.ArrayList([]const u8) = .empty;
        for (raw_select_cols) |col| {
            if (contains_str(known_columns, col)) {
                try valid_sel.append(arena, col);
            }
        }
        if (valid_sel.items.len == 0) {
            var sample: std.Io.Writer.Allocating = .init(arena);
            for (known_columns[0..@min(known_columns.len, 4)], 0..) |c, i| {
                if (i != 0) sample.writer.writeAll(", ") catch return error.OutOfMemory;
                sample.writer.print("\"{s}\"", .{c}) catch return error.OutOfMemory;
            }
            const first_bad = raw_select_cols[0];
            const sugg = try ast_query.did_you_mean(arena, first_bad, known_columns, 2);
            const what = if (sugg.len > 0)
                try std.fmt.allocPrint(
                    arena,
                    "all selected fields are unknown on \"{s}\" (did you mean: {s}?)",
                    .{ from_name, sugg[0] },
                )
            else
                try std.fmt.allocPrint(
                    arena,
                    "all selected fields are unknown on \"{s}\"",
                    .{from_name},
                );
            const next = try std.fmt.allocPrint(
                arena,
                "db{{from=\"{s}\", select={{{s}}}}}",
                .{ from_name, sample.written() },
            );
            return .{
                .entity_name = from_name,
                .request = request,
                .roots = roots,
                .issues = issues.items,
                .failed = true,
                .error_text = try std.fmt.allocPrint(
                    arena,
                    "Error: {s}\nNext step: {s}",
                    .{ what, next },
                ),
            };
        }
        select_cols = valid_sel.items;
    }
    var projected: std.ArrayList(Row) = .empty;
    for (working_rows) |row| {
        try projected.append(arena, try project_row(arena, row, select_cols, full_text, limits));
    }
    var projected_fallback: std.ArrayList(Row) = .empty;
    for (raw_fallback_rows) |row| {
        try projected_fallback.append(
            arena,
            try project_row(arena, row, select_cols, full_text, limits),
        );
    }

    // 6. Pagination (`offset` + `limit`)
    const total = projected.items.len;
    const start = @min(@as(usize, offset), total);
    const end = @min(start + capped_limit, total);
    const page = projected.items[start..end];
    const more = end < total or next_file_index != null;
    const next_offset: ?usize = if (end < total) end else null;

    // Determine output columns (for aggregates, keep group_cols then requested agg order)
    const columns = if (select_cols.len > 0)
        select_cols
    else if (page.len > 0 and is_aggregate) blk: {
        var ordered: std.ArrayList([]const u8) = .empty;
        for (group_cols.items) |gc| {
            if (page[0].contains(gc) and !contains_str(ordered.items, gc)) {
                try ordered.append(arena, gc);
            }
        }
        if (obj.get("agg")) |av| if (av == .object) {
            for (av.object.keys()) |ak| {
                if (page[0].contains(ak) and !contains_str(ordered.items, ak)) {
                    try ordered.append(arena, ak);
                }
            }
        };
        if (page[0].contains("count") and !contains_str(ordered.items, "count")) {
            try ordered.append(arena, "count");
        }
        for (try row_keys(arena, page[0])) |rk| {
            if (!contains_str(ordered.items, rk)) try ordered.append(arena, rk);
        }
        break :blk ordered.items;
    } else if (page.len > 0)
        try row_keys(arena, page[0])
    else
        shown_columns;

    return .{
        .entity_name = from_name,
        .request = request,
        .roots = roots,
        .all_rows = projected.items,
        .page_rows = page,
        .columns = columns,
        .explicit_select = select_cols.len > 0,
        .format = format,
        .map_by = map_by,
        .map_value = map_value,
        .group_by = group_cols.items,
        .total = total,
        .totals_rows = totals_rows,
        .totals_files = totals_files,
        .offset = offset,
        .limit = capped_limit,
        .text_limit = decoupled_text_limit,
        .partial = partial,
        .more = more,
        .start_file_index = start_file_index,
        .next_offset = next_offset,
        .next_file_index = next_file_index,
        .files_scanned = files_scanned,
        .files_parsed = files_parsed,
        .files_skipped_prefilter = files_skipped_prefilter,
        .files_unread = files_unread,
        .fallback_files = fallback_files,
        .coverage = coverage,
        .fallback_notes = fallback_notes,
        .test_note = test_note,
        .fallback_rows = projected_fallback.items,
        .issues = issues.items,
    };
}

// ---------------------------------------------------------------------------
// Entity scanner (Level 1 + Level 2 AST)
// ---------------------------------------------------------------------------

/// Why a result may miss rows; the summary line names it.
pub const Partial = enum {
    /// A file over the per-file or per-call byte bound was not read.
    file_bytes_max,
    /// The walk missed entries: the entry bound, a denied, missing or refused path, or a stop.
    walk,
    /// The scan stopped at `SCAN_ROWS_MAX` rows.
    scan_rows_max,
    /// The scan stopped at the parse bound (`parses_max`).
    parses_max,
    /// The time limit stopped the scan, or the call was canceled.
    deadline,
    /// A file exceeded the per-file AST row or node limit (`ROWS_PER_FILE_MAX` / `NODES_MAX`).
    file_rows_max,
};

const ScanResult = struct {
    rows: []Row = &.{},
    partial: ?Partial = null,
    next_file_index: ?usize = null,
    files_scanned: usize = 0,
    files_parsed: usize = 0,
    files_skipped_prefilter: usize = 0,
    /// Files with no known rows: over the byte bound, or after the place where the scan stopped.
    files_unread: usize = 0,
    fallback_files: usize = 0,
    coverage: Coverage = .syntax,
    fallback_notes: []const []const u8 = &.{},
    fatal_error: []const u8 = "",
    pre_aggregated: bool = false,
    where_filtered: bool = false,
    pre_agg_rows: usize = 0,
    pre_agg_files: usize = 0,

    /// The result of a scan that stops early, with the groups that a streamed aggregate has so far.
    fn stopped(
        result: ScanResult,
        arena: Allocator,
        gate: *const RowGate,
        rows: *std.ArrayList(Row),
    ) Allocator.Error!ScanResult {
        assert(result.partial != null and result.next_file_index != null);
        var out = result;
        if (gate.stream_distinct) |stream| if (!stream.aborted) {
            try stream.emit_rows(arena, rows);
            out.pre_aggregated = true;
            out.pre_agg_rows = stream.matched_rows;
            out.pre_agg_files = stream.matched_files;
        };
        out.rows = rows.items;
        return out;
    }
};

/// Workers that parse files ahead of the scan loop at most.
const SCAN_THREADS_MAX: u32 = 16;
/// Files one prefetch window holds at most.
const SCAN_WINDOW_FILES_MAX: u32 = 512;
/// Sources one window plan examines at most.
const SCAN_PLAN_SOURCES_MAX: u32 = 4096;

/// What every file scan of one `scan_entity` call shares; workers read it only.
const FileScanContext = struct {
    scout: *Scout,
    entity: RepoEntity,
    ast_inside: []const []const u8,
    ast_not_inside: []const []const u8,
    name_filter: universal.NameFilter = .{},
    stop: Stop,
    import_cfg: ?*const import_config.ImportConfig = null,
    /// Null: `code_ir` is `.off`. It lives for the one `scan_entity` call.
    code_ir: ?*CodeIrPlan = null,
    /// The `where` terms that a buffer's `Zone` answers: a file it excludes makes no rows.
    zone_want: ZoneWant = .{},
    /// True: ungrouped pure `:count()` with no row filters; `Zone.counts` answers directly.
    pure_zone_count: bool = false,
    /// The `where` terms that the CodeIr scan checks before it makes rows.
    pushdown: CodeIrPushdown = .{},
};

/// The `where` terms that the `Zone` of a CodeIr buffer answers with no read of its nodes
/// (design §5.4): a file whose zone excludes them has no row that passes the `where`.
const ZoneWant = struct {
    /// Symbols: the bits of the def kinds that `where{kind=...}` keeps; 0: any kind.
    def_kinds: u64 = 0,
    /// `where{test_block=true}`: a file with no tests has no row.
    tests: bool = false,
    /// `where{line=...}`: each row that passes has its line in [line_min, line_max].
    line_min: u32 = 0,
    line_max: u32 = std.math.maxInt(u32),

    const LineOp = enum { eq, ge, gt, le, lt, between };

    fn of(entity: RepoEntity, where_val: ?JsonValue) ZoneWant {
        var want: ZoneWant = .{};
        const where = where_val orelse return want;
        if (where != .object) return want;
        if (entity == .symbols) {
            if (where.object.getPtr("kind")) |kind| want.def_kinds = def_kind_bits(kind);
        }
        if (where.object.get("test_block")) |value| {
            want.tests = value == .bool and value.bool;
        }
        if (where.object.get("line")) |value| want.line_range(value);
        return want;
    }

    /// The bits of `where{kind=...}` (a name, `eq` or `one_of`); 0 for any other form or an
    /// unknown name, so the zone keeps every file.
    fn def_kind_bits(value: *const JsonValue) u64 {
        const names: []const JsonValue = switch (value.*) {
            .string => value[0..1],
            .object => |ops| blk: {
                if (ops.count() != 1) return 0;
                if (ops.getPtr("eq")) |eq| break :blk eq[0..1];
                const list = ops.get("one_of") orelse return 0;
                if (list != .array or list.array.items.len == 0) return 0;
                break :blk list.array.items;
            },
            else => return 0,
        };
        var bits: u64 = 0;
        for (names) |item| {
            if (item != .string) return 0;
            const kind = std.meta.stringToEnum(Finder.DefKind, item.string) orelse return 0;
            const bit = @backingInt(kind);
            if (bit >= 64) return 0;
            bits |= @as(u64, 1) << @intCast(bit);
        }
        return bits;
    }

    fn line_range(want: *ZoneWant, value: JsonValue) void {
        const max: i64 = std.math.maxInt(u32);
        switch (value) {
            .integer => |at| want.clamp(at, at),
            .object => |ops| {
                var it = ops.iterator();
                while (it.next()) |entry| {
                    const op = std.meta.stringToEnum(LineOp, entry.key_ptr.*) orelse continue;
                    const bound = entry.value_ptr.*;
                    switch (op) {
                        .between => {
                            const pair = line_pair(bound) orelse continue;
                            want.clamp(pair[0], pair[1]);
                        },
                        inline else => |tag| {
                            if (bound != .integer) continue;
                            const at = bound.integer;
                            switch (tag) {
                                .eq => want.clamp(at, at),
                                .ge => want.clamp(at, max),
                                .gt => want.clamp(at +| 1, max),
                                .le => want.clamp(0, at),
                                .lt => want.clamp(0, at -| 1),
                                .between => unreachable,
                            }
                        },
                    }
                }
            },
            else => {},
        }
    }

    fn line_pair(bound: JsonValue) ?[2]i64 {
        if (bound != .array or bound.array.items.len != 2) return null;
        const low = bound.array.items[0];
        const high = bound.array.items[1];
        if (low != .integer or high != .integer) return null;
        return .{ low.integer, high.integer };
    }

    fn clamp(want: *ZoneWant, low: i64, high: i64) void {
        const max: i64 = std.math.maxInt(u32);
        const low_line: u32 = @intCast(std.math.clamp(low, 0, max));
        const high_line: u32 = @intCast(std.math.clamp(high, 0, max));
        want.line_min = @max(want.line_min, low_line);
        want.line_max = @min(want.line_max, high_line);
    }

    fn excludes(want: ZoneWant, zone: code_ir.CodeIr.Zone) bool {
        if (want.def_kinds != 0 and (zone.def_kind_mask & want.def_kinds) == 0) return true;
        if (want.tests and (zone.zone_flags & 1) == 0) return true;
        if (want.line_min > want.line_max) return true;
        const bounded = want.line_min > 0 or want.line_max < std.math.maxInt(u32);
        if (bounded and zone.max_line == 0) return true;
        if (bounded and (zone.max_line < want.line_min or zone.min_line > want.line_max)) {
            return true;
        }
        return false;
    }
};

fn empty_scan(entity: RepoEntity) FileScan {
    return switch (entity) {
        .symbols => .{ .symbols = &.{} },
        .calls => .{ .calls = &.{} },
        .imports => .{ .imports = &.{} },
        .refs => .{ .refs = &.{} },
        .strings => .{ .strings = &.{} },
        .comments => .{ .comments = &.{} },
        else => unreachable,
    };
}

fn entity_tag(entity: RepoEntity) code_ir.CodeIr.Tag {
    return switch (entity) {
        .symbols => .def,
        .calls => .call,
        .imports => .import,
        .refs => .ref,
        .strings => .string,
        .comments => .comment,
        else => unreachable,
    };
}

fn json_mentions_content_col(val: JsonValue, depth: u8) bool {
    const depth_max: u8 = 8;
    if (depth >= depth_max) return true;
    return switch (val) {
        .string => |s| std.mem.find(u8, s, "text") != null or
            std.mem.find(u8, s, "signature") != null,
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (json_mentions_content_col(item, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .object => |obj| blk: {
            var it = obj.iterator();
            while (it.next()) |kv| {
                if (std.mem.eql(u8, kv.key_ptr.*, "text") or
                    std.mem.eql(u8, kv.key_ptr.*, "signature"))
                {
                    break :blk true;
                }
                if (json_mentions_content_col(kv.value_ptr.*, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn query_needs_source_content(entity: RepoEntity, obj: std.json.ObjectMap) bool {
    return switch (entity) {
        .imports => false,
        .symbols, .calls, .refs => blk: {
            const has_projection = obj.get("group") != null or obj.get("agg") != null or
                obj.get("select") != null;
            if (!has_projection) break :blk true;
            const keys = [_][]const u8{ "where", "select", "group", "agg", "order", "having" };
            for (keys) |k| {
                if (obj.get(k)) |v| {
                    if (json_mentions_content_col(v, 0)) break :blk true;
                }
            }
            break :blk false;
        },
        else => true,
    };
}

/// One file the scan parses, with the facts the scan loop decided for it.
const ScanTask = struct {
    index: usize,
    builtin: grammars.Builtin,
    lang_info: universal.LangInfo,
    /// `from="ast"` only: the query compiled for `builtin`.
    compiled: ?ast_query.CompiledQuery,
};

/// The items one parsed file gives; `failed`: the parse failed or a stop ended it.
const FileScan = union(enum) {
    failed,
    symbols: []const universal.SymbolRow,
    calls: []const universal.CallRow,
    strings: []const universal.StringRow,
    comments: []const universal.CommentRow,
    imports: []const universal.ImportRow,
    refs: []const universal.RefRow,
    pairs: []const universal.PairRow,
    ast: []const ast_query.AstMatch,
    zone_count: u32,
};
const FileScanOut = struct {
    scan: FileScan,
    complete: bool = true,
    /// The rows that the CodeIr pushdown dropped before they were made; each one fails the
    /// `where`, so the gate counts it in `dropped`.
    pre_dropped: u32 = 0,
};

/// Parses `src` once and reads the entity's items and the enclosing definitions from that
/// one tree. Pure for a given file: a worker and the scan loop give the same items.
fn filter_cached_scan(
    arena: Allocator,
    scan: FileScan,
    name_filter: universal.NameFilter,
) Allocator.Error!FileScan {
    if (!name_filter.active()) return scan;
    return switch (scan) {
        .calls => |items| blk: {
            var out: std.ArrayList(universal.CallRow) = .empty;
            for (items) |c| {
                if (name_filter.matches(c.callee)) try out.append(arena, c);
            }
            break :blk .{ .calls = out.items };
        },
        .refs => |items| blk: {
            var out: std.ArrayList(universal.RefRow) = .empty;
            for (items) |r| {
                if (name_filter.matches(r.name)) try out.append(arena, r);
            }
            break :blk .{ .refs = out.items };
        },
        else => scan,
    };
}

fn ast_cache_lookup(
    scout: *Scout,
    arena: Allocator,
    entity: RepoEntity,
    src: scout_query.Source,
    name_filter: universal.NameFilter,
) Allocator.Error!?ScanCache.BatchScan {
    switch (entity) {
        .symbols, .calls, .imports, .refs, .strings, .comments => {},
        else => return null,
    }
    if (src.stamp) |st| {
        const sk = Store.AstCache.make_stamp_key(entity, Store.AstCache.make_path_hash(src.path), st);
        if (try ast_cache_lookup_by_stamp(scout, arena, entity, sk, name_filter)) |hit| {
            return hit;
        }
    }
    const key = Store.AstCache.make_key(entity, src.path, src.data);
    return ast_cache_lookup_by_key(scout, arena, entity, key, name_filter);
}

fn ast_cache_lookup_by_stamp(
    scout: *Scout,
    arena: Allocator,
    entity: RepoEntity,
    stamp_key: Store.AstCache.StampKey,
    name_filter: universal.NameFilter,
) Allocator.Error!?ScanCache.BatchScan {
    const store = scout.store orelse return null;
    const hit = (try store.ast_cache.get_copy_by_stamp(scout.io, arena, stamp_key)) orelse return null;
    return ast_cache_finish_hit(entity, hit, name_filter);
}

fn ast_cache_lookup_by_key(
    scout: *Scout,
    arena: Allocator,
    entity: RepoEntity,
    key: Store.AstCache.Key,
    name_filter: universal.NameFilter,
) Allocator.Error!?ScanCache.BatchScan {
    const store = scout.store orelse return null;
    const hit = (try store.ast_cache.get_copy(scout.io, arena, key)) orelse return null;
    return ast_cache_finish_hit(entity, hit, name_filter);
}

/// Filtered calls/refs scans use a larger node budget and cap only matching rows,
/// so an unfiltered cache entry answers a filtered query only when it was complete.
fn entry_answers(entity: RepoEntity, complete: bool, name_filter: universal.NameFilter) bool {
    return complete or !name_filter.active() or (entity != .calls and entity != .refs);
}

fn ast_cache_finish_hit(
    entity: RepoEntity,
    hit: Store.AstCache.CachedEntry,
    name_filter: universal.NameFilter,
) ?ScanCache.BatchScan {
    if (!entry_answers(entity, hit.complete, name_filter)) return null;
    const scan: FileScan = switch (hit.entry) {
        .symbols => |items| .{ .symbols = items },
        .imports => |items| .{ .imports = items },
        .strings => |items| .{ .strings = items },
        .comments => |items| .{ .comments = items },
        .calls => |items| .{ .calls = items },
        .refs => |items| .{ .refs = items },
        // A CodeIr entry has its own key entity: an entity key never finds one.
        .code_ir => return null,
    };
    return .{ .scan = scan, .complete = hit.complete };
}

const BUILTIN_COUNT = @typeInfo(grammars.Builtin).@"enum".field_names.len;

/// The CodeIr state of one scan (docs/architecture/code-ir-design.md §8); workers share it.
const CodeIrPlan = struct {
    mode: Store.CodeIrMode,
    /// The store allocator: it owns each lowered buffer until the cache copies it.
    gpa: Allocator,
    /// Every lowering reads the merged import rules, so one buffer answers every entity.
    import_cfg: ?*const import_config.ImportConfig,
    /// False: the line finder gives the defs; the schema hash tells the two finders apart.
    tree_finder: bool,
    /// The store's highlighter: its `@type` nodes give each lowering its `into=` facts.
    highlighter: *Highlighter,
    /// The hashes of a built-in grammar that the finder reads as built; 0: not computed yet.
    grammar_hashes: [BUILTIN_COUNT]std.atomic.Value(u64) = @splat(.init(0)),
    schema_hashes: [BUILTIN_COUNT]std.atomic.Value(u64) = @splat(.init(0)),
    /// The hashes of a user grammar or query, by `custom_key`: computed once per scan, not once
    /// per file. A scan with more distinct grammars than the table holds hashes the rest again.
    custom_mutex: std.Io.Mutex = .init,
    custom_keys: [CUSTOM_IDENTITIES_MAX]u64 = @splat(0),
    custom_identities: [CUSTOM_IDENTITIES_MAX]Identity = undefined,
    custom_count: u32 = 0,
    /// How a lowering queues its disk record: a foreground query drops on a full queue, a
    /// background pre-warm waits for room.
    enqueue_mode: code_ir.disk_cache.DiskCache.Put.EnqueueMode = .drop_if_full,

    const CUSTOM_IDENTITIES_MAX = 32;
    const Identity = struct { grammar_hash: u64, schema_hash: u64 };

    /// The grammar and schema hashes of a file. They hash the grammar that the finder reads
    /// for the path, so a grammar or outline query that a user installs gives new hashes.
    fn identity(
        plan: *CodeIrPlan,
        scout: *Scout,
        path: []const u8,
        builtin: grammars.Builtin,
    ) Identity {
        const lower_v0 = code_ir.lower_v0;
        const options: lower_v0.SchemaOptions = .{ .tree_finder = plan.tree_finder };
        const tree_grammar = grammars.builtin_grammar(builtin);
        const active = active_grammar(scout, path, tree_grammar);
        if (!same_grammar(active, tree_grammar)) {
            const key = custom_key(active, builtin);
            if (plan.custom_get(scout.io, key)) |known| return known;
            const computed = custom_identity(plan, active, tree_grammar, options);
            plan.custom_put(scout.io, key, computed);
            return computed;
        }
        const slot = @backingInt(builtin);
        var grammar_hash = plan.grammar_hashes[slot].load(.monotonic);
        if (grammar_hash == 0) {
            grammar_hash = lower_v0.grammar_hash(tree_grammar);
            plan.grammar_hashes[slot].store(grammar_hash, .monotonic);
        }
        var schema_hash = plan.schema_hashes[slot].load(.monotonic);
        if (schema_hash == 0) {
            schema_hash = lower_v0.schema_hash(tree_grammar, plan.import_cfg, options);
            plan.schema_hashes[slot].store(schema_hash, .monotonic);
        }
        return .{ .grammar_hash = grammar_hash, .schema_hash = schema_hash };
    }

    /// The tree comes from the built-in parser; the defs come from the active grammar. The
    /// import rules and the test blocks still come from the built-in grammar.
    fn custom_identity(
        plan: *const CodeIrPlan,
        active: grammars.Grammar,
        tree_grammar: grammars.Grammar,
        options: code_ir.lower_v0.SchemaOptions,
    ) Identity {
        const lower_v0 = code_ir.lower_v0;
        {
            var grammar_hasher: std.hash.Wyhash = .init(lower_v0.grammar_hash(active));
            const tree_hash = lower_v0.grammar_hash(tree_grammar);
            grammar_hasher.update(std.mem.asBytes(&tree_hash));
            const active_schema = lower_v0.schema_hash(active, plan.import_cfg, options);
            var schema_hasher: std.hash.Wyhash = .init(active_schema);
            const tree_schema = lower_v0.schema_hash(tree_grammar, plan.import_cfg, options);
            schema_hasher.update(std.mem.asBytes(&tree_schema));
            return .{
                .grammar_hash = grammar_hasher.final(),
                .schema_hash = schema_hasher.final(),
            };
        }
    }

    /// The key of an active grammar: the same fields that `same_grammar` compares. Its
    /// pointers stay fixed while the scan runs.
    fn custom_key(active: grammars.Grammar, builtin: grammars.Builtin) u64 {
        var hasher: std.hash.Wyhash = .init(0x63_75_73_74);
        hasher.update(std.mem.asBytes(&active.language));
        hasher.update(active.name);
        const spans = [4]usize{
            @intFromPtr(active.outline.ptr),    active.outline.len,
            @intFromPtr(active.highlights.ptr), active.highlights.len,
        };
        hasher.update(std.mem.asBytes(&spans));
        hasher.update(&.{ @intFromBool(active.invalid_custom_outline), @backingInt(builtin) });
        const key = hasher.final();
        return if (key == 0) 1 else key;
    }

    fn custom_get(plan: *CodeIrPlan, io: std.Io, key: u64) ?Identity {
        assert(key != 0);
        plan.custom_mutex.lockUncancelable(io);
        defer plan.custom_mutex.unlock(io);
        for (plan.custom_keys[0..plan.custom_count], 0..) |known, index| {
            if (known == key) return plan.custom_identities[index];
        }
        return null;
    }

    fn custom_put(plan: *CodeIrPlan, io: std.Io, key: u64, identity_value: Identity) void {
        assert(key != 0);
        plan.custom_mutex.lockUncancelable(io);
        defer plan.custom_mutex.unlock(io);
        for (plan.custom_keys[0..plan.custom_count]) |known| {
            if (known == key) return;
        }
        if (plan.custom_count >= CUSTOM_IDENTITIES_MAX) return;
        plan.custom_keys[plan.custom_count] = key;
        plan.custom_identities[plan.custom_count] = identity_value;
        plan.custom_count += 1;
    }

    /// The grammar that the syntax finder reads for `path`: a user grammar or query, or the
    /// built-in one. With no outline query for the path, the line finder gives the defs.
    fn active_grammar(
        scout: *Scout,
        path: []const u8,
        tree_grammar: grammars.Grammar,
    ) grammars.Grammar {
        if (!TreeFinder.is_tree_finder(scout.finder)) return tree_grammar;
        const tree_finder: *TreeFinder = @ptrCast(@alignCast(scout.finder.context));
        if (tree_finder.grammar_of(path)) |grammar| return grammar;
        var no_outline = tree_grammar;
        no_outline.outline = "";
        return no_outline;
    }

    fn same_grammar(a: grammars.Grammar, b: grammars.Grammar) bool {
        if (a.language != b.language) return false;
        // The grammar id is an open set (a user grammar may reuse a language).
        if (!std.mem.eql(u8, a.name, b.name)) return false;
        if (a.outline.ptr != b.outline.ptr or a.outline.len != b.outline.len) return false;
        if (a.highlights.ptr != b.highlights.ptr) return false;
        if (a.highlights.len != b.highlights.len) return false;
        return a.invalid_custom_outline == b.invalid_custom_outline;
    }
};

/// The CodeIr state of a scan; null: `.off` or no store. `loaded`: the scan's import rules.
fn code_ir_plan(
    scout: *Scout,
    arena: Allocator,
    loaded: ?*const import_config.ImportConfig,
) Allocator.Error!?*CodeIrPlan {
    const store = scout.store orelse return null;
    const mode = store.ast_cache.code_ir_mode;
    if (mode == .off) return null;
    const cfg = loaded orelse cfg: {
        const owned = try arena.create(import_config.ImportConfig);
        owned.* = try import_config.ImportConfig.load(scout.io, arena, scout.access_tree(), null);
        break :cfg owned;
    };
    const plan = try arena.create(CodeIrPlan);
    plan.* = .{
        .mode = mode,
        .gpa = store.ast_cache.gpa,
        .import_cfg = cfg,
        .tree_finder = TreeFinder.is_tree_finder(scout.finder),
        .highlighter = store.code_ir_highlighter(scout.io),
    };
    return plan;
}

fn is_code_ir_entity(entity: RepoEntity) bool {
    return switch (entity) {
        .symbols, .calls, .imports, .refs, .strings, .comments => true,
        else => false,
    };
}

/// Lowers one parsed file with the single-pass `lower_ts` frontend; null: its rows could not be
/// encoded exactly. The buffer is owned by `plan.gpa`; the scratch arena lives for this one file.
fn code_ir_lower(
    scout: *Scout,
    plan: *CodeIrPlan,
    src: scout_query.Source,
    builtin: grammars.Builtin,
    tree: *ts.Tree,
    identity: CodeIrPlan.Identity,
) Allocator.Error!?[]align(8) u8 {
    var file_scratch: std.heap.ArenaAllocator = .init(plan.gpa);
    defer file_scratch.deinit();
    const scratch = file_scratch.allocator();
    const grammar = grammars.builtin_grammar(builtin);
    const defs = (try TreeFinder.defs_from_tree_with_metadata(
        scout.finder,
        scratch,
        src.path,
        src.data,
        tree,
        grammar.language,
    )) orelse &.{};
    const input: code_ir.lower_ts.Input = .{
        .path = src.path,
        .content = src.data,
        .tree = tree,
        .grammar = grammar,
        .builtin = builtin,
        .defs = defs,
        .tests = try TestBlocks.find_with_config(
            scratch,
            plan.import_cfg,
            grammar.name,
            tree,
            src.data,
        ),
        .import_config = plan.import_cfg,
        .grammar_hash = identity.grammar_hash,
        .schema_hash = identity.schema_hash,
        .type_nodes = try plan.highlighter.type_nodes(scratch, grammar, src.data, tree),
    };
    return code_ir.lower_ts.lower(plan.gpa, scratch, input) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        else => return null,
    };
}

/// The cached CodeIr buffer of a file, or a new lowering that is cached (`.on`).
/// Null: the parse stopped or the lowering refused; the extractors answer.
fn code_ir_buffer(
    scout: *Scout,
    arena: Allocator,
    plan: *CodeIrPlan,
    parser: *universal.ReusedParser,
    src: scout_query.Source,
    builtin: grammars.Builtin,
    stop: Stop,
) Allocator.Error!?CodeIrFetched {
    return code_ir_fetch(scout, arena, plan, parser, src, builtin, stop);
}

const CodeIrOrigin = enum { memory, disk, lowered };
const CodeIrFetched = struct {
    buffer: []align(8) const u8,
    origin: CodeIrOrigin,
    /// A memory hit: `buffer` is the cache's own bytes, read in place until `release`. The
    /// holder makes no other `AstCache` call before `release`.
    pin: ?Store.AstCache.PinnedCodeIr = null,
};

fn note_pre_dropped(scout: *Scout, rows: u32) void {
    if (rows == 0) return;
    const store = scout.store orelse return;
    store.ast_cache.note_pre_dropped(rows);
}

fn release_fetched(fetched: CodeIrFetched, io: std.Io) void {
    if (fetched.pin) |pinned| pinned.unpin(io);
}

/// The disk record of a file: by its stamp (no hash of the content), then by its content.
/// The disk cache checks a record before it gives it.
fn code_ir_disk_get(
    cache: *code_ir.disk_cache.DiskCache,
    arena: Allocator,
    path_hash: u64,
    src: scout_query.Source,
    identity: CodeIrPlan.Identity,
) Allocator.Error!?[]align(8) const u8 {
    const DiskCache = code_ir.disk_cache.DiskCache;
    const key: DiskCache.Key = .{
        .path_hash = path_hash,
        .schema_hash = identity.schema_hash,
        .grammar_hash = identity.grammar_hash,
    };
    if (src.data.len > std.math.maxInt(u32)) return null;
    const content_hash = DiskCache.content_hash_of(src.data);
    if (src.stamp) |stamp| {
        if (try cache.get_by_stamp(arena, key, DiskCache.pack_stamp(stamp))) |hit| {
            // The content is read already: a stamp that names other bytes (a collision, or an
            // edit with no invalidation) is a miss, so no stale buffer enters the memory cache.
            const header = std.mem.bytesToValue(
                code_ir.CodeIr.Header,
                hit[0..code_ir.CodeIr.HEADER_BYTES],
            );
            const same = header.content_hash == content_hash and
                header.content_len == src.data.len;
            if (same) return hit;
        }
    }
    return cache.get_by_content(arena, key, content_hash, @intCast(src.data.len));
}

/// As `code_ir_buffer`, and tells where the buffer came from: the memory cache, the disk
/// cache, or a new lowering (queued for the disk cache).
fn code_ir_fetch(
    scout: *Scout,
    arena: Allocator,
    plan: *CodeIrPlan,
    parser: *universal.ReusedParser,
    src: scout_query.Source,
    builtin: grammars.Builtin,
    stop: Stop,
) Allocator.Error!?CodeIrFetched {
    const fetch = code_ir_fetch_buffer(scout, arena, plan, parser, src, builtin, stop);
    const fetched = (try fetch) orelse return null;
    if (scout.store) |store| code_ir_index(store, scout.io, src.path, fetched.buffer);
    return fetched;
}

/// Indexes a fetched buffer in `store.repo_index`: an unchanged file is a hash compare, and an
/// equal `item_hash` moves only the call and ref postings. No memory or too many files clear
/// the index, so that no partial posting set can prune a file away. An unchanged file is checked
/// under the shared lock, so parallel workers do not serialize on every memory hit.
fn code_ir_index(store: *Store, io: std.Io, path: []const u8, buffer: []align(8) const u8) void {
    const index = &store.repo_index;
    const view: code_ir.CodeIr.View = .init(buffer);
    {
        index.rwlock.lockSharedUncancelable(io);
        defer index.rwlock.unlockShared(io);
        if (index.is_current(path, view)) return;
    }
    index.rwlock.lockUncancelable(io);
    defer index.rwlock.unlock(io);
    _ = index.update_file(store.gpa, path, view, .{}) catch |err| switch (err) {
        error.OutOfMemory, error.TooManyFiles => index.clear(store.gpa),
    };
}

fn code_ir_fetch_buffer(
    scout: *Scout,
    arena: Allocator,
    plan: *CodeIrPlan,
    parser: *universal.ReusedParser,
    src: scout_query.Source,
    builtin: grammars.Builtin,
    stop: Stop,
) Allocator.Error!?CodeIrFetched {
    const store = scout.store orelse return null;
    const identity = plan.identity(scout, src.path, builtin);
    const file_hash = Store.AstCache.make_file_hash(src.path, src.data);
    const key = file_hash.for_code_ir(identity.grammar_hash, identity.schema_hash);
    // A key collision with other hashes or another entry kind is a miss, not a panic.
    const grammar_hash = identity.grammar_hash;
    const schema_hash = identity.schema_hash;
    if (store.ast_cache.get_code_ir_pinned(scout.io, key, grammar_hash, schema_hash)) |pinned| {
        return .{ .buffer = pinned.buffer, .origin = .memory, .pin = pinned };
    }
    if (store.disk_cache) |cache| {
        const path_hash = file_hash.path_hash;
        if (try code_ir_disk_get(cache, arena, path_hash, src, identity)) |buffer| {
            const stamp_key: ?Store.AstCache.StampKey = if (src.stamp) |st| .{
                .entity = Store.AstCache.CODE_IR_ENTITY,
                .path_hash = file_hash.path_hash,
                .stamp = st,
            } else null;
            try store.ast_cache.put_with_stamp(scout.io, key, stamp_key, .{ .code_ir = .{
                .buffer = buffer,
                .grammar_hash = identity.grammar_hash,
                .schema_hash = identity.schema_hash,
            } }, true);
            store.ast_cache.note_disk_hit();
            return .{ .buffer = buffer, .origin = .disk };
        }
    }
    const tree = parser.parse(builtin, src.data, stop) orelse return null;
    defer ts.ts_tree_delete(tree);
    const owned = (try code_ir_lower(scout, plan, src, builtin, tree, identity)) orelse {
        store.ast_cache.note_fallback();
        return null;
    };
    defer plan.gpa.free(owned);
    store.ast_cache.note_lowering();
    const stamp_key: ?Store.AstCache.StampKey = if (src.stamp) |st| .{
        .entity = Store.AstCache.CODE_IR_ENTITY,
        .path_hash = file_hash.path_hash,
        .stamp = st,
    } else null;
    try store.ast_cache.put_with_stamp(scout.io, key, stamp_key, .{ .code_ir = .{
        .buffer = owned,
        .grammar_hash = identity.grammar_hash,
        .schema_hash = identity.schema_hash,
    } }, true);
    if (store.disk_cache) |cache| {
        const DiskCache = code_ir.disk_cache.DiskCache;
        // `plan.enqueue_mode` picks drop or a bounded wait; a dropped record is lowered later.
        const stamp_hash = if (src.stamp) |stamp|
            DiskCache.pack_stamp(stamp)
        else
            DiskCache.NO_STAMP;
        _ = cache.enqueue(.{
            .path_hash = file_hash.path_hash,
            .stamp_hash = stamp_hash,
            .buffer = owned,
            .mode = plan.enqueue_mode,
            .canceled = stop.flag,
        });
    }
    const buffer = try arena.alignedAlloc(u8, .@"8", owned.len);
    @memcpy(buffer, owned);
    return .{ .buffer = buffer, .origin = .lowered };
}

/// Lowers workspace files into the CodeIr caches, for `code_ir.prewarm` (its `Warmer`). The
/// plan lives in the arena that `init` takes; the warmer must not outlive it or the scout.
pub const CodeIrWarmer = struct {
    scout: *Scout,
    plan: *CodeIrPlan,
    /// One parser per pre-warm worker slot (design §9.3): a worker reuses its parser for
    /// every file, and no two workers share one.
    parsers: [code_ir.prewarm.WORKERS_MAX]universal.ReusedParser = @splat(.{}),

    /// A file over this size is not warmed (the scans bound their reads too).
    pub const FILE_BYTES_MAX: u32 = 4 * 1024 * 1024;

    const VTABLE: code_ir.prewarm.Warmer.VTable = .{ .warm = warm };

    /// Null: CodeIr is `.off` or the scout has no store; nothing to warm.
    pub fn init(scout: *Scout, arena: Allocator) Allocator.Error!?CodeIrWarmer {
        const plan = (try code_ir_plan(scout, arena, null)) orelse return null;
        // A background lowering waits for room in the disk queue, so it loses no record.
        plan.enqueue_mode = .wait_for_room;
        return .{ .scout = scout, .plan = plan };
    }

    /// After the pre-warm that used the warmer stopped.
    pub fn deinit(self: *CodeIrWarmer) void {
        for (&self.parsers) |*parser| parser.deinit();
        self.* = undefined;
    }

    pub fn warmer(self: *CodeIrWarmer) code_ir.prewarm.Warmer {
        return .{ .context = self, .vtable = &VTABLE };
    }

    fn warm(
        context: *anyopaque,
        worker: u32,
        path: []const u8,
        canceled: *const std.atomic.Value(bool),
    ) code_ir.prewarm.Outcome {
        const self: *CodeIrWarmer = @ptrCast(@alignCast(context));
        assert(worker < code_ir.prewarm.WORKERS_MAX);
        const language = universal.language_for_path(path);
        const builtin = language.builtin orelse return .skipped;
        var file_arena: std.heap.ArenaAllocator = .init(self.plan.gpa);
        defer file_arena.deinit();
        const arena = file_arena.allocator();
        const got = self.scout.access_tree().read_text(arena, path, FILE_BYTES_MAX) catch
            return .failed;
        if (got.missing or got.refused or got.too_big or got.binary) return .skipped;
        const src: scout_query.Source = .{
            .path = path,
            .kind = .file,
            .language = null,
            .root = path,
            .alone = true,
            .data = got.data,
            .stamp = got.stamp,
            .measured = true,
        };
        const parser = &self.parsers[worker];
        const stop: Stop = .{ .io = self.scout.io, .flag = canceled };
        const scout = self.scout;
        const fetched = code_ir_fetch(scout, arena, self.plan, parser, src, builtin, stop) catch
            return .failed;
        const result = fetched orelse return .skipped;
        release_fetched(result, scout.io);
        return switch (result.origin) {
            .memory, .disk => .cached,
            .lowered => .lowered,
        };
    }
};

/// Warms the CodeIr cache of the whole checkout in the background from when a session opens
/// its store, so the first CodeIr or `into=` query hits memory or the disk cache. `stop`
/// cancels and joins every thread; call it before the scout, the store or the cache goes.
pub const CodeIrBackgroundWarm = struct {
    gpa: Allocator,
    /// Owns the plan of `warmer`.
    arena: std.heap.ArenaAllocator,
    warmer: CodeIrWarmer,
    canceled: std.atomic.Value(bool) = .init(false),
    /// Written by the listing thread only; read after `stop` joined it.
    prewarm: ?*code_ir.prewarm = null,
    lister: std.Thread = undefined,

    /// Pre-warm workers: lowering is CPU bound, and a query still finds free cores.
    pub const WORKERS: u32 = 2;
    /// Folder entries the listing walks at most.
    pub const ENTRIES_MAX: u32 = 400_000;

    /// Null: CodeIr is off, the scout has no store or no disk cache, or no thread started. A
    /// read-only disk cache (another process holds the lock) still warms memory from its
    /// records and lowers the other files; its `enqueue` drops each write at once.
    pub fn start(gpa: Allocator, scout: *Scout) Allocator.Error!?*CodeIrBackgroundWarm {
        const store = scout.store orelse return null;
        if (store.disk_cache == null) return null;
        const self = try gpa.create(CodeIrBackgroundWarm);
        errdefer gpa.destroy(self);
        self.* = .{ .gpa = gpa, .arena = .init(gpa), .warmer = undefined };
        errdefer self.arena.deinit();
        const warmer = try CodeIrWarmer.init(scout, self.arena.allocator());
        if (warmer == null) {
            self.arena.deinit();
            gpa.destroy(self);
            return null;
        }
        self.warmer = warmer.?;
        self.lister = std.Thread.spawn(.{}, list_main, .{self}) catch {
            self.warmer.deinit();
            self.arena.deinit();
            gpa.destroy(self);
            return null;
        };
        return self;
    }

    pub fn stop(self: *CodeIrBackgroundWarm) void {
        self.canceled.store(true, .release);
        self.lister.join();
        if (self.prewarm) |prewarm| prewarm.stop();
        self.warmer.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    fn list_main(self: *CodeIrBackgroundWarm) void {
        var list_arena: std.heap.ArenaAllocator = .init(self.gpa);
        defer list_arena.deinit();
        const paths = self.list(list_arena.allocator()) catch return;
        if (self.canceled.load(.acquire) or paths.len == 0) return;
        const options: code_ir.prewarm.Options = .{ .workers = WORKERS };
        const warmer = self.warmer.warmer();
        self.prewarm = code_ir.prewarm.start(self.gpa, warmer, paths, options) catch null;
    }

    /// The code files of the checkout, under its ignore rules and read scope.
    fn list(self: *CodeIrBackgroundWarm, arena: Allocator) Allocator.Error![]const []const u8 {
        const scout = self.warmer.scout;
        const filter: scout_query.PathFilter = .{
            .ctx = self,
            .enter_dir = still_listing,
            .allow_dir = still_listing,
            .allow_file = is_code_file,
        };
        const bounds: scout_query.Bounds = .{ .entries_max = ENTRIES_MAX };
        const roots = [_][]const u8{"."};
        const collected = try scout_query.collect_sources_filtered(
            scout.io,
            arena,
            scout.access_tree(),
            scout.finder,
            bounds,
            &roots,
            false,
            "",
            filter,
        );
        var paths: std.ArrayList([]const u8) = .empty;
        for (collected.sources) |source| {
            if (source.kind == .file) try paths.append(arena, source.path);
        }
        return paths.items;
    }

    /// False after `stop`: the walk lists no more folders.
    fn still_listing(context: *const anyopaque, _: []const u8) bool {
        const self: *const CodeIrBackgroundWarm = @ptrCast(@alignCast(context));
        return !self.canceled.load(.acquire);
    }

    fn is_code_file(_: *const anyopaque, path: []const u8) bool {
        return universal.language_for_path(path).builtin != null;
    }
};

/// The CodeIr buffers of the scout's store for one `dep_graph` call (`dep_graph.IrSource`). A
/// miss lowers the file and caches the buffer, as a scan does. The plan lives in the arena
/// that `init` takes; the source must not outlive it or the scout.
pub const CodeIrSource = struct {
    scout: *Scout,
    plan: *CodeIrPlan,
    /// One parser per graph worker slot: no two workers share one.
    parsers: [dep_graph.IrSource.WORKERS_MAX]universal.ReusedParser = @splat(.{}),

    shadow: bool,

    const VTABLE: dep_graph.IrSource.VTable = .{ .buffer = buffer, .note_shadow = note_shadow };

    /// Null: CodeIr is `.off` or the scout has no store. `.shadow` compares both paths.
    pub fn init(scout: *Scout, arena: Allocator) Allocator.Error!?CodeIrSource {
        const store = scout.store orelse return null;
        const mode = store.ast_cache.code_ir_mode;
        if (mode == .off) return null;
        const plan = (try code_ir_plan(scout, arena, null)) orelse return null;
        return .{ .scout = scout, .plan = plan, .shadow = mode == .shadow };
    }

    /// After the call that used the source returned.
    pub fn deinit(self: *CodeIrSource) void {
        for (&self.parsers) |*parser| parser.deinit();
        self.* = undefined;
    }

    pub fn source(self: *CodeIrSource) dep_graph.IrSource {
        return .{ .context = self, .vtable = &VTABLE, .shadow = self.shadow };
    }

    fn note_shadow(context: *anyopaque, diffs: u32) void {
        const self: *CodeIrSource = @ptrCast(@alignCast(context));
        const store = self.scout.store orelse return;
        store.ast_cache.note_shadow(diffs);
    }

    fn buffer(
        context: *anyopaque,
        worker: u32,
        arena: Allocator,
        path: []const u8,
        content: []const u8,
        stamp: ?tree_module.FileStamp,
        stop: ?Stop,
    ) ?[]align(8) const u8 {
        const self: *CodeIrSource = @ptrCast(@alignCast(context));
        assert(worker < dep_graph.IrSource.WORKERS_MAX);
        const builtin = universal.language_for_path(path).builtin orelse return null;
        const src: scout_query.Source = .{
            .path = path,
            .kind = .file,
            .language = null,
            .root = path,
            .alone = true,
            .data = content,
            .stamp = stamp,
            .measured = true,
        };
        const file_stop: Stop = stop orelse .{ .io = self.scout.io };
        const parser = &self.parsers[worker];
        const plan = self.plan;
        const fetch = code_ir_fetch(self.scout, arena, plan, parser, src, builtin, file_stop);
        // A fetch error (no memory, a stop) falls back to the parse of the caller.
        const fetched = fetch catch return null;
        const result = fetched orelse return null;
        defer release_fetched(result, self.scout.io);
        if (result.pin == null) return result.buffer;
        // The graph keeps the buffer after this call: copy the pinned bytes to its arena.
        const copy = arena.alignedAlloc(u8, .@"8", result.buffer.len) catch return null;
        @memcpy(copy, result.buffer);
        return copy;
    }
};

/// The rows of one entity, read from a CodeIr buffer of `src`. Null: the buffer is of other
/// content, or its rows are truncated and cannot answer `name_filter` (checked before the
/// rows are made).
fn code_ir_scan(
    arena: Allocator,
    buffer: []align(8) const u8,
    entity: RepoEntity,
    src: scout_query.Source,
    name_filter: universal.NameFilter,
    zone_want: ZoneWant,
    pure_zone_count: bool,
    without_content: bool,
    options: CodeIrScanOptions,
) Allocator.Error!?ScanCache.BatchScan {
    const view: code_ir.CodeIr.View = .init(buffer);
    const flags = view.header_flags();
    const complete = switch (entity) {
        .calls => !flags.calls_truncated,
        .refs => !flags.refs_truncated,
        else => true,
    };
    if (!entry_answers(entity, complete, name_filter)) return null;
    if (zone_want.excludes(view.header.zone)) {
        return .{ .scan = empty_scan(entity), .complete = complete };
    }
    if (pure_zone_count) {
        const count = view.header.zone.counts[@backingInt(entity_tag(entity))];
        return .{ .scan = .{ .zone_count = count }, .complete = complete };
    }
    if (code_ir_fuse_excludes(view, entity, name_filter)) {
        return .{ .scan = empty_scan(entity), .complete = complete };
    }
    const source: code_ir.materialize.SourceView = .{
        .path = src.path,
        .content = src.data,
        .without_content = without_content,
    };
    const pinned: ?[]const u8 = if (options.pinned) buffer else null;
    const use_nf = (entity == .calls or entity == .refs) and name_filter.active();
    const use_pd = options.pre_dropped != null and options.pushdown.predicates.len > 0;
    const nodes: ?[]const u32 = if (use_pd or use_nf) nodes: {
        const tag = entity_tag(entity);
        const pd: CodeIrPushdown = if (use_pd) options.pushdown else .{};
        const sel = (try code_ir_pushdown_nodes(
            arena,
            view,
            source,
            tag,
            if (use_nf) name_filter else .{},
            pd,
        )) orelse break :nodes null;
        if (use_pd) {
            options.pre_dropped.?.* = sel.pre_count - @as(u32, @intCast(sel.nodes.len));
        }
        break :nodes sel.nodes;
    } else null;
    const scan = code_ir_rows(arena, view, source, entity, nodes, pinned) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.SourceMismatch => return null,
    };
    return .{ .scan = scan, .complete = complete };
}

const CodeIrScanOptions = struct {
    /// True: the buffer is pinned in the cache; the rows copy their strings out of it.
    pinned: bool = false,
    pushdown: CodeIrPushdown = .{},
    /// Out: the rows that `pushdown` dropped. Null: no pushdown.
    pre_dropped: ?*u32 = null,
};

/// The `where` terms that `code_ir_scan` checks on the view, so that it makes only the rows
/// that can pass (design §7). Each dropped row fails the full `where` too.
const CodeIrPushdown = struct {
    predicates: []const code_ir.query_eval.Predicate = &.{},
    /// A row that passes holds one of these names (`eq` or `one_of` on a filter column).
    needles: []const []const u8 = &.{},
};

/// The nodes whose rows can pass `name_filter` and `pushdown`; null: check the rows.
fn code_ir_pushdown_nodes(
    arena: Allocator,
    view: code_ir.CodeIr.View,
    source: code_ir.materialize.SourceView,
    tag: code_ir.CodeIr.Tag,
    name_filter: universal.NameFilter,
    pushdown: CodeIrPushdown,
) Allocator.Error!?code_ir.query_eval.Selection {
    const query_eval = code_ir.query_eval;
    if (!name_filter.active() and query_eval.fuse_excludes(view, pushdown.needles)) {
        return .{ .nodes = &.{}, .pre_count = view.header.zone.counts[@backingInt(tag)] };
    }
    return query_eval.select_filtered(
        arena,
        view,
        source,
        tag,
        name_filter,
        pushdown.predicates,
        null,
    ) catch |err| switch (err) {
        error.OutOfMemory => |oom| return oom,
        error.SourceMismatch, error.TooManyPredicates, error.Unsupported => return null,
    };
}

/// The view column of a `where` slot of `entity`; null: no column has the row meaning.
fn pushdown_column(entity: RepoEntity, slot: u8) ?code_ir.query_eval.Column {
    const names = entity_slot_names(entity) orelse return null;
    const Column = code_ir.query_eval.Column;
    const by_name: std.StaticStringMap(Column) = .initComptime(.{
        .{ "line", .line },
        .{ "end_line", .end_line },
        .{ "name", .name },
        .{ "target", .name },
        .{ "alias", .alias },
        .{ "kind", .kind },
        .{ "callee", .callee },
        .{ "resolved_callee", .resolved_callee },
        .{ "test_block", .test_block },
    });
    if (slot >= names.len) return null;
    return by_name.get(names[slot]);
}

/// The pushdown of `compiled`: only for a gate that drops and counts each row that fails
/// (`drop_immediately`), so a row dropped on the view counts the same in `gate.dropped`.
fn code_ir_pushdown_of(
    arena: Allocator,
    entity: RepoEntity,
    compiled: ?CompiledWhere,
    drop_immediately: bool,
    ast_filtered: bool,
) Allocator.Error!CodeIrPushdown {
    const query_eval = code_ir.query_eval;
    const cw = compiled orelse return .{};
    if (!drop_immediately or ast_filtered or !is_code_ir_entity(entity)) return .{};
    const tag = entity_tag(entity);
    const predicates = try arena.alloc(query_eval.Predicate, query_eval.PREDICATES_MAX);
    var count: u32 = 0;
    var needles: []const []const u8 = &.{};
    for (cw.clauses[0..cw.len]) |clause| {
        if (count == predicates.len) break;
        if (clause.strs != null) continue;
        const column = pushdown_column(entity, clause.slot) orelse continue;
        const op: query_eval.Op = switch (clause.op) {
            inline else => |tag_op| @field(query_eval.Op, @tagName(tag_op)),
        };
        switch (op) {
            // A `Matcher` is not shared with the scan workers.
            .match_re, .not_match_re => continue,
            // The gate searches with `fast_find`: an empty needle stays with the gate.
            .contains, .not_contains, .icontains, .not_icontains => {
                if (clause.str.len == 0) continue;
            },
            else => {},
        }
        const predicate: query_eval.Predicate = .{
            .column = column,
            .op = op,
            .str = clause.str,
            .int = clause.int,
            .boolean = clause.boolean,
            .str_set = clause.str_set,
        };
        if (!query_eval.supports(tag, predicate)) continue;
        predicates[count] = predicate;
        count += 1;
        if (needles.len > 0) continue;
        if (column != .name and column != .alias) continue;
        needles = try pushdown_needles(arena, predicate);
    }
    return .{ .predicates = predicates[0..count], .needles = needles };
}

/// The names of which a row that passes `predicate` holds one; empty: any name.
fn pushdown_needles(
    arena: Allocator,
    predicate: code_ir.query_eval.Predicate,
) Allocator.Error![]const []const u8 {
    switch (predicate.op) {
        .eq_str => {
            const one = try arena.alloc([]const u8, 1);
            one[0] = predicate.str;
            return one;
        },
        .in_str_set => {
            const set = predicate.str_set.?;
            if (set.count() > code_ir.query_eval.FUSE_PROBES_MAX) return &.{};
            const names = try arena.alloc([]const u8, set.count());
            var it = set.keyIterator();
            var index: usize = 0;
            while (it.next()) |name| : (index += 1) names[index] = name.*;
            return names;
        },
        else => return &.{},
    }
}
fn approx_rule_active(rule: import_config.ApproxRule) bool {
    return rule.line_comments.len > 0 or
        rule.block_comment_open.len > 0 or
        rule.string_quotes.len > 0;
}

/// Lowers and scans a grammar-less file through the generic approximate CodeIr frontend
/// (`#1584`) when `imports.zon` (or a runtime override) provides `lower.approx` markers for
/// the file's language. Returns null when no approx rule applies.
fn code_ir_approx_scan(
    scout: *Scout,
    arena: Allocator,
    plan: *CodeIrPlan,
    entity: RepoEntity,
    src: scout_query.Source,
    name_filter: universal.NameFilter,
    zone_want: ZoneWant,
    pure_zone_count: bool,
) Allocator.Error!?ScanCache.BatchScan {
    if (plan.mode != .on or !is_code_ir_entity(entity)) return null;
    const store = scout.store orelse return null;
    const lower_approx = code_ir.lower_approx;
    const lang = lower_approx.lang_of(plan.import_cfg, src.path);
    if (lang.len == 0) return null;
    const rule = lower_approx.approx_rule(plan.import_cfg, lang);
    if (!approx_rule_active(rule)) return null;

    const identity: CodeIrPlan.Identity = .{
        .grammar_hash = lower_approx.grammar_hash(lang),
        .schema_hash = lower_approx.schema_hash(plan.import_cfg, lang, src.path),
    };
    const file_hash = Store.AstCache.make_file_hash(src.path, src.data);
    const key = file_hash.for_code_ir(identity.grammar_hash, identity.schema_hash);
    const stamp_key: ?Store.AstCache.StampKey = if (src.stamp) |st| .{
        .entity = Store.AstCache.CODE_IR_ENTITY,
        .path_hash = file_hash.path_hash,
        .stamp = st,
    } else null;

    const grammar_hash = identity.grammar_hash;
    const schema_hash = identity.schema_hash;
    // A pinned buffer makes no put below: the puts run only when `held_buf` is null.
    const pinned = store.ast_cache.get_code_ir_pinned(scout.io, key, grammar_hash, schema_hash);
    defer if (pinned) |held| held.unpin(scout.io);
    var held_buf: ?[]align(8) const u8 = if (pinned) |held| held.buffer else null;
    if (held_buf == null) {
        if (store.disk_cache) |cache| {
            if (try code_ir_disk_get(cache, arena, file_hash.path_hash, src, identity)) |buf| {
                try store.ast_cache.put_with_stamp(scout.io, key, stamp_key, .{ .code_ir = .{
                    .buffer = buf,
                    .grammar_hash = identity.grammar_hash,
                    .schema_hash = identity.schema_hash,
                } }, true);
                store.ast_cache.note_disk_hit();
                held_buf = buf;
            }
        }
    }
    if (held_buf == null) {
        var scratch_state: std.heap.ArenaAllocator = .init(plan.gpa);
        defer scratch_state.deinit();
        const owned = lower_approx.lower(plan.gpa, scratch_state.allocator(), .{
            .path = src.path,
            .content = src.data,
            .lang = lang,
            .config = plan.import_cfg,
        }) catch |err| switch (err) {
            error.OutOfMemory => |oom| return oom,
            else => return null,
        };
        defer plan.gpa.free(owned);
        store.ast_cache.note_lowering();
        try store.ast_cache.put_with_stamp(scout.io, key, stamp_key, .{ .code_ir = .{
            .buffer = owned,
            .grammar_hash = identity.grammar_hash,
            .schema_hash = identity.schema_hash,
        } }, true);
        if (store.disk_cache) |cache| {
            const DiskCache = code_ir.disk_cache.DiskCache;
            const stamp_hash = if (src.stamp) |stamp|
                DiskCache.pack_stamp(stamp)
            else
                DiskCache.NO_STAMP;
            _ = cache.enqueue(.{
                .path_hash = file_hash.path_hash,
                .stamp_hash = stamp_hash,
                .buffer = owned,
            });
        }
        const copy = try arena.alignedAlloc(u8, .@"8", owned.len);
        @memcpy(copy, owned);
        held_buf = copy;
    }
    const buffer = held_buf orelse return null;
    return try code_ir_scan(
        arena,
        buffer,
        entity,
        src,
        name_filter,
        zone_want,
        pure_zone_count,
        false,
        .{ .pinned = pinned != null },
    );
}

/// Wanted names a file's name filter is probed with at most; more are not probed. A probe is
/// one hash and a few loads, so a large `one_of` set (thousands of type names) still prunes.
const CODE_IR_FUSE_PROBES_MAX: usize = 16 * 1024;

/// True when the name filter of the buffer (design §5.4) proves that no row of `entity`
/// matches `name_filter`, so no row is made. False: maybe. A call matches by its leaf, which
/// the filter holds (`split_callee_parts`, as `builder.build_filter`); a ref by its name.
fn code_ir_fuse_excludes(
    view: code_ir.CodeIr.View,
    entity: RepoEntity,
    name_filter: universal.NameFilter,
) bool {
    const binary_fuse = code_ir.binary_fuse;
    if (view.filter.len == 0) return false;
    // Extra names match rows that the probes below do not ask for.
    if (name_filter.extra_name_set != null) return false;
    const wanted_names = name_filter.names;
    switch (entity) {
        .calls => {
            const wanted = if (wanted_names.len > 0) wanted_names else name_filter.leaves;
            if (wanted.len == 0 or wanted.len > CODE_IR_FUSE_PROBES_MAX) return false;
            for (wanted) |name| {
                const leaf = universal.split_callee_parts(name).leaf;
                if (leaf.len == 0) return false;
                const key = binary_fuse.hash_key(leaf);
                if (binary_fuse.maybe_contains(view.filter, key)) return false;
            }
            return true;
        },
        .refs => {
            // A suffix match finds `a.name` by `name`, which the filter may not hold.
            if (name_filter.suffix_match) return false;
            if (wanted_names.len == 0 or wanted_names.len > CODE_IR_FUSE_PROBES_MAX) return false;
            for (wanted_names) |name| {
                if (name.len == 0) return false;
                const key = binary_fuse.hash_key(name);
                if (binary_fuse.maybe_contains(view.filter, key)) return false;
            }
            return true;
        },
        else => return false,
    }
}

/// The rows of `entity` from `view`: of all its nodes, or of `nodes` only (late
/// materialization). With `pinned` (the cache's own buffer), each row string that points into
/// it is copied to `arena`, so the rows stay valid after the unpin.
fn code_ir_rows(
    arena: Allocator,
    view: code_ir.CodeIr.View,
    source: code_ir.materialize.SourceView,
    entity: RepoEntity,
    nodes: ?[]const u32,
    pinned: ?[]const u8,
) code_ir.materialize.Error!FileScan {
    return switch (entity) {
        .symbols => .{ .symbols = try code_ir_rows_of(.def, arena, view, source, nodes, pinned) },
        .calls => .{ .calls = try code_ir_rows_of(.call, arena, view, source, nodes, pinned) },
        .imports => .{
            .imports = try code_ir_rows_of(.import, arena, view, source, nodes, pinned),
        },
        .refs => .{ .refs = try code_ir_rows_of(.ref, arena, view, source, nodes, pinned) },
        .strings => .{
            .strings = try code_ir_rows_of(.string, arena, view, source, nodes, pinned),
        },
        .comments => .{
            .comments = try code_ir_rows_of(.comment, arena, view, source, nodes, pinned),
        },
        else => unreachable,
    };
}

fn code_ir_rows_of(
    comptime tag: code_ir.CodeIr.Tag,
    arena: Allocator,
    view: code_ir.CodeIr.View,
    source: code_ir.materialize.SourceView,
    nodes: ?[]const u32,
    pinned: ?[]const u8,
) code_ir.materialize.Error![]code_ir.materialize.RowOf(tag) {
    const materialize = code_ir.materialize;
    const rows = if (nodes) |listed|
        try materialize.rows_at(tag, arena, view, source, listed)
    else switch (tag) {
        .def => try materialize.symbols(arena, view, source),
        .call => try materialize.calls(arena, view, source),
        .import => try materialize.imports(arena, view, source),
        .ref => try materialize.refs(arena, view, source),
        .string => try materialize.strings(arena, view, source),
        .comment => try materialize.comments(arena, view, source),
        else => comptime unreachable,
    };
    if (pinned) |bytes| try detach_rows(materialize.RowOf(tag), arena, rows, bytes);
    return rows;
}

fn holds_pointer(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => true,
        .optional => |optional| holds_pointer(optional.child),
        .array => |array| holds_pointer(array.child),
        .@"struct" => |info| for (info.field_types) |field| {
            if (holds_pointer(field)) break true;
        } else false,
        .@"union" => true,
        else => false,
    };
}

/// Copies each string of `rows` that points into `buffer` to `arena`.
fn detach_rows(
    comptime Item: type,
    arena: Allocator,
    rows: []Item,
    buffer: []const u8,
) Allocator.Error!void {
    const fields = @typeInfo(Item).@"struct";
    const lo = @intFromPtr(buffer.ptr);
    for (rows) |*row| {
        inline for (fields.field_names, fields.field_types) |name, T| {
            if (T == []const u8) {
                const value = @field(row, name);
                const at = @intFromPtr(value.ptr);
                if (value.len > 0 and at >= lo and at < lo + buffer.len) {
                    @field(row, name) = try arena.dupe(u8, value);
                }
            } else if (comptime holds_pointer(T)) {
                @compileError("detach_rows: a row field of this type can point into the buffer");
            }
        }
    }
}

/// `.shadow`: a lowering of the parsed file, not cached, owned by `plan.gpa`; null: refused
/// (counted).
fn code_ir_shadow_buffer(
    scout: *Scout,
    plan: *CodeIrPlan,
    src: scout_query.Source,
    builtin: grammars.Builtin,
    tree: *ts.Tree,
) Allocator.Error!?[]align(8) u8 {
    const store = scout.store orelse return null;
    const identity = plan.identity(scout, src.path, builtin);
    const buffer = try code_ir_lower(scout, plan, src, builtin, tree, identity);
    if (buffer == null) store.ast_cache.note_fallback();
    return buffer;
}

/// `.shadow`: counts the rows of `legacy` that the CodeIr rows of the same file do not repeat.
fn code_ir_compare(
    scout: *Scout,
    buffer: []align(8) const u8,
    src: scout_query.Source,
    legacy: FileScan,
    legacy_complete: bool,
) Allocator.Error!void {
    const store = scout.store orelse return;
    // The compared rows die with the comparison.
    var compare_scratch: std.heap.ArenaAllocator = .init(store.ast_cache.gpa);
    defer compare_scratch.deinit();
    const arena = compare_scratch.allocator();
    const entity: RepoEntity = switch (legacy) {
        inline .symbols, .calls, .imports, .refs, .strings, .comments => |_, tag| @field(
            RepoEntity,
            @tagName(tag),
        ),
        else => return,
    };
    const scanned = code_ir_scan(arena, buffer, entity, src, .{}, .{}, false, false, .{});
    const hit = (try scanned) orelse {
        store.ast_cache.note_fallback();
        return;
    };
    var diffs = scan_diffs(legacy, hit.scan);
    if (hit.complete != legacy_complete) diffs +|= 1;
    store.ast_cache.note_shadow(diffs);
}

fn scan_diffs(legacy: FileScan, ir: FileScan) u32 {
    assert(std.meta.activeTag(legacy) == std.meta.activeTag(ir));
    return switch (legacy) {
        inline .symbols, .calls, .imports, .refs, .strings, .comments => |want, tag| rows_diffs(
            @TypeOf(want),
            want,
            @field(ir, @tagName(tag)),
        ),
        else => unreachable,
    };
}

/// The rows that differ in place, and the rows that only one side has.
/// The rows of `got` that differ from `want`, by position (a missing row differs).
pub fn rows_diffs(comptime Items: type, want: Items, got: Items) u32 {
    const R = std.meta.Child(Items);
    const shared_len = @min(want.len, got.len);
    var diffs: u32 = std.math.cast(u32, @max(want.len, got.len) - shared_len) orelse
        std.math.maxInt(u32);
    for (want[0..shared_len], got[0..shared_len]) |want_row, got_row| {
        inline for (@typeInfo(R).@"struct".field_names) |field_name| {
            const F = @FieldType(R, field_name);
            const want_value = @field(want_row, field_name);
            const got_value = @field(got_row, field_name);
            if (!code_ir.lower_v0.field_eql(F, want_value, got_value)) {
                diffs +|= 1;
                break;
            }
        }
    }
    return diffs;
}

fn ast_cache_store(
    scout: *Scout,
    entity: RepoEntity,
    src: scout_query.Source,
    name_filter: universal.NameFilter,
    result: FileScan,
    complete: bool,
) Allocator.Error!void {
    if (name_filter.active()) return;
    const fh = Store.AstCache.make_file_hash(src.path, src.data);
    const sk = if (src.stamp) |st| Store.AstCache.make_stamp_key(entity, fh.path_hash, st) else null;
    try ast_cache_store_by_key(scout, fh.for_entity(entity), sk, name_filter, result, complete);
}

fn ast_cache_store_by_key(
    scout: *Scout,
    key: Store.AstCache.Key,
    stamp_key: ?Store.AstCache.StampKey,
    name_filter: universal.NameFilter,
    result: FileScan,
    complete: bool,
) Allocator.Error!void {
    if (name_filter.active()) return;
    const entry: Store.AstCache.Entry = switch (result) {
        .symbols => |items| .{ .symbols = items },
        .calls => |items| .{ .calls = items },
        .imports => |items| .{ .imports = items },
        .refs => |items| .{ .refs = items },
        .strings => |items| .{ .strings = items },
        .comments => |items| .{ .comments = items },
        else => return,
    };
    const store = scout.store orelse return;
    try store.ast_cache.put_with_stamp(scout.io, key, stamp_key, entry, complete);
}

fn scan_file(
    context: *const FileScanContext,
    arena: Allocator,
    parser: *universal.ReusedParser,
    src: scout_query.Source,
    task: ScanTask,
) Allocator.Error!FileScanOut {
    if (try ast_cache_lookup(context.scout, arena, context.entity, src, context.name_filter)) |cached| {
        return .{
            .scan = try filter_cached_scan(arena, cached.scan, context.name_filter),
            .complete = cached.complete,
        };
    }
    if (context.code_ir) |plan| {
        if (plan.mode == .on and is_code_ir_entity(context.entity)) {
            const fetched = try code_ir_buffer(
                context.scout,
                arena,
                plan,
                parser,
                src,
                task.builtin,
                context.stop,
            );
            if (fetched) |held| {
                // Released before the parse below, which may put into the cache.
                defer release_fetched(held, context.scout.io);
                const filter = context.name_filter;
                var pre_dropped: u32 = 0;
                if (try code_ir_scan(
                    arena,
                    held.buffer,
                    context.entity,
                    src,
                    filter,
                    context.zone_want,
                    context.pure_zone_count,
                    false,
                    .{
                        .pinned = held.pin != null,
                        .pushdown = context.pushdown,
                        .pre_dropped = &pre_dropped,
                    },
                )) |hit| {
                    return .{
                        .scan = try filter_cached_scan(arena, hit.scan, filter),
                        .complete = hit.complete,
                        .pre_dropped = pre_dropped,
                    };
                }
            }
        }
    }
    const tree = parser.parse(task.builtin, src.data, context.stop) orelse return .{ .scan = .failed };
    defer ts.ts_tree_delete(tree);
    const defs: []const Finder.Def = switch (context.entity) {
        .symbols => (try TreeFinder.defs_from_tree_with_metadata(
            context.scout.finder,
            arena,
            src.path,
            src.data,
            tree,
            grammars.builtin_grammar(task.builtin).language,
        )) orelse &.{},
        .calls, .strings, .comments, .refs, .ast => (try TreeFinder.defs_from_tree(
            context.scout.finder,
            arena,
            src.path,
            src.data,
            tree,
            grammars.builtin_grammar(task.builtin).language,
        )) orelse &.{},
        else => &.{},
    };
    const path = src.path;
    const data = src.data;
    var complete = true;
    const result: FileScan = switch (context.entity) {
        .symbols => .{
            .symbols = try universal.extract_symbols(
                arena,
                path,
                data,
                defs,
                try TestBlocks.find_with_config(
                    arena,
                    context.import_cfg,
                    grammars.builtin_grammar(task.builtin).name,
                    tree,
                    data,
                ),
            ),
        },
        .calls => blk: {
            const res = try universal.extract_calls_with_config(
                arena,
                path,
                data,
                tree,
                defs,
                context.name_filter,
                context.import_cfg,
            );
            complete = !res.truncated;
            break :blk .{ .calls = res.rows };
        },
        .strings => .{ .strings = try universal.extract_strings(arena, path, data, tree, defs) },
        .comments => .{
            .comments = try universal.extract_comments(arena, path, data, tree, defs),
        },
        .imports => .{
            .imports = try universal.extract_imports_with_config(
                arena,
                path,
                data,
                tree,
                task.builtin,
                context.import_cfg,
            ),
        },
        .refs => blk: {
            const res = try universal.extract_refs_filtered_status_with_config(
                arena,
                path,
                data,
                tree,
                defs,
                context.name_filter,
                context.import_cfg,
            );
            complete = !res.truncated;
            break :blk .{ .refs = res.rows };
        },
        .pairs => .{
            .pairs = try universal.extract_pairs(arena, path, data, tree, task.lang_info),
        },
        .ast => .{
            .ast = if (task.compiled) |compiled|
                try ast_query.execute(arena, compiled, tree, data, path, defs, .{
                    .inside = context.ast_inside,
                    .not_inside = context.ast_not_inside,
                    .stop = context.stop,
                })
            else
                &.{},
        },
        else => unreachable,
    };
    if (context.code_ir) |plan| {
        const compared = plan.mode == .shadow and is_code_ir_entity(context.entity) and
            !context.name_filter.active();
        if (compared) {
            const scout = context.scout;
            const buffer = try code_ir_shadow_buffer(scout, plan, src, task.builtin, tree);
            if (buffer) |held| {
                defer plan.gpa.free(held);
                try code_ir_compare(scout, held, src, result, complete);
            }
        }
    }
    try ast_cache_store(context.scout, context.entity, src, context.name_filter, result, complete);
    return .{ .scan = result, .complete = complete };
}

/// Decides which built rows the scan keeps before the caller filters them with `where`.
/// A row is dropped only after a kept row passed `where`, and only when `eval_where`
/// fails on it with no issue: the caller would drop it the same way, its filtered rows
/// are not empty, so its zero-hit fallback never reads the full row pool.
/// Streaming single-column `count` accumulator (used for `:anti_join` / `:semi_join` /
/// `:agg("col", {n="count"})`) so large `refs`/`calls` scans hold O(unique keys) instead of
/// materializing one hash-map Row per occurrence.
const StreamDistinct = struct {
    const MAX_GROUP_COLS: usize = 4;
    const MAX_AGG_SPECS: usize = 8;

    const Bucket = struct {
        key_cells: [MAX_GROUP_COLS]CellValue = @splat(.null),
        counts: [MAX_AGG_SPECS]i64 = @splat(0),
        last_file_idx: [MAX_AGG_SPECS]u32 = @splat(std.math.maxInt(u32)),
    };

    group_cols: [MAX_GROUP_COLS][]const u8 = @splat(""),
    group_slots: [MAX_GROUP_COLS]?u8 = @splat(null),
    group_len: u8 = 0,
    specs: [MAX_AGG_SPECS]AggSpec = undefined,
    agg_slots: [MAX_AGG_SPECS]?u8 = @splat(null),
    spec_len: u8 = 0,
    path_slot: ?u8 = null,
    slots_ready: bool = false,
    needs_callee_parts: bool = true,
    buckets: std.hash_map.String(u32) = .empty,
    entries: std.ArrayList(Bucket) = .empty,
    matched_rows: usize = 0,
    matched_files: usize = 0,
    current_file_idx: u32 = 0,
    current_file_counted: bool = false,
    aborted: bool = false,

    fn maybe_init(entity: RepoEntity, obj: std.json.ObjectMap) ?StreamDistinct {
        switch (entity) {
            .symbols, .calls, .refs, .imports, .strings, .comments, .pairs => {},
            else => return null,
        }
        if (obj.get("having") != null) return null;
        var out: StreamDistinct = .{};
        if (obj.get("group")) |gval| {
            switch (gval) {
                .string => |s| {
                    if (s.len == 0 or std.mem.findScalar(u8, s, ',') != null) return null;
                    out.group_cols[0] = s;
                    out.group_len = 1;
                },
                .array => |arr| {
                    if (arr.items.len == 0 or arr.items.len > MAX_GROUP_COLS) return null;
                    for (arr.items, 0..) |item, i| {
                        if (item != .string or item.string.len == 0 or
                            std.mem.findScalar(u8, item.string, ',') != null)
                        {
                            return null;
                        }
                        out.group_cols[i] = item.string;
                    }
                    out.group_len = @intCast(arr.items.len);
                },
                else => return null,
            }
        } else if (obj.get("agg") == null) {
            return null;
        }
        const av = obj.get("agg") orelse {
            out.specs[0] = .{ .alias = "count", .op = .count, .field = "*" };
            out.spec_len = 1;
            return out;
        };
        switch (av) {
            .string => |s| {
                const parsed = parse_agg_expr_str(s) orelse return null;
                if (!stream_spec_supported(parsed.op, parsed.field)) return null;
                const alias = if (parsed.op == .count and std.mem.eql(u8, parsed.field, "*"))
                    "count"
                else
                    s;
                out.specs[0] = .{
                    .alias = alias,
                    .op = parsed.op,
                    .field = parsed.field,
                    .cond_field = parsed.cond_field,
                    .count_if_pred = parsed.count_if_pred,
                };
                out.spec_len = 1;
            },
            .object => |m| {
                if (m.count() == 0 or m.count() > MAX_AGG_SPECS) return null;
                var it = m.iterator();
                var si: u8 = 0;
                while (it.next()) |kv| {
                    if (kv.value_ptr.* != .string) return null;
                    const parsed = parse_agg_expr_str(kv.value_ptr.string) orelse return null;
                    if (!stream_spec_supported(parsed.op, parsed.field)) return null;
                    out.specs[si] = .{
                        .alias = kv.key_ptr.*,
                        .op = parsed.op,
                        .field = parsed.field,
                        .cond_field = parsed.cond_field,
                        .count_if_pred = parsed.count_if_pred,
                    };
                    si += 1;
                }
                out.spec_len = si;
            },
            else => return null,
        }
        out.bind_slots(entity);
        return out;
    }

    fn bind_slots(self: *StreamDistinct, entity: RepoEntity) void {
        self.slots_ready = false;
        self.needs_callee_parts = false;
        const pslot = entity_slot_index(entity, "path");
        self.path_slot = pslot;
        var all_ok = true;
        for (0..self.group_len) |gi| {
            const s = entity_slot_index(entity, self.group_cols[gi]);
            self.group_slots[gi] = s;
            if (s == null) {
                all_ok = false;
            } else if (entity == .calls and (s.? == 3 or s.? == 4)) {
                self.needs_callee_parts = true;
            }
        }
        for (0..self.spec_len) |si| {
            const sp = self.specs[si];
            switch (sp.op) {
                .count => {
                    if (sp.field.len == 0 or (sp.field.len == 1 and sp.field[0] == '*')) {
                        self.agg_slots[si] = null;
                    } else {
                        const s = entity_slot_index(entity, sp.field);
                        self.agg_slots[si] = s;
                        if (s == null) {
                            all_ok = false;
                        } else if (entity == .calls and (s.? == 3 or s.? == 4)) {
                            self.needs_callee_parts = true;
                        }
                    }
                },
                .count_distinct => {
                    self.agg_slots[si] = pslot;
                    if (pslot == null) all_ok = false;
                },
                .count_distinct_if => {
                    const s = entity_slot_index(entity, sp.cond_field);
                    self.agg_slots[si] = s;
                    if (pslot == null or s == null) {
                        all_ok = false;
                    } else if (entity == .calls and (s.? == 3 or s.? == 4)) {
                        self.needs_callee_parts = true;
                    }
                },
                .count_if => {
                    const s = entity_slot_index(entity, sp.field);
                    self.agg_slots[si] = s;
                    if (s == null) {
                        all_ok = false;
                    } else if (entity == .calls and (s.? == 3 or s.? == 4)) {
                        self.needs_callee_parts = true;
                    }
                },
                else => {
                    all_ok = false;
                },
            }
        }
        self.slots_ready = all_ok;
    }
    fn stream_spec_supported(op: AggOp, field: []const u8) bool {
        return switch (op) {
            .count, .count_if => true,
            .count_distinct, .count_distinct_if => std.mem.eql(u8, field, "path"),
            else => false,
        };
    }

    fn encode_cell_into(buf: *std.ArrayList(u8), arena: Allocator, val: CellValue) Allocator.Error!void {
        var num_buf: [64]u8 = undefined;
        switch (val) {
            .string => |s| {
                const hdr = std.fmt.bufPrint(&num_buf, "s{d}:", .{s.len}) catch unreachable;
                try buf.appendSlice(arena, hdr);
                try buf.appendSlice(arena, s);
                try buf.append(arena, '|');
            },
            .int => |n| {
                const s = std.fmt.bufPrint(&num_buf, "i{d}|", .{n}) catch "i0|";
                try buf.appendSlice(arena, s);
            },
            .float => |f| {
                const s = std.fmt.bufPrint(&num_buf, "f{d}|", .{f}) catch "f0|";
                try buf.appendSlice(arena, s);
            },
            .boolean => |b| try buf.appendSlice(arena, if (b) "b1|" else "b0|"),
            .null => try buf.appendSlice(arena, "n|"),
            .list => |items| {
                const hdr = std.fmt.bufPrint(&num_buf, "l{d}:", .{items.len}) catch "l0:";
                try buf.appendSlice(arena, hdr);
                for (items) |it| try encode_cell_into(buf, arena, it);
                try buf.append(arena, '|');
            },
        }
    }

    fn record(self: *StreamDistinct, arena: Allocator, row: Row, copy: bool) Allocator.Error!void {
        var stack_buf: [256]u8 = undefined;
        var tmp_key: []const u8 = undefined;
        var owned_tmp = false;
        var kcells: [MAX_GROUP_COLS]CellValue = @splat(.null);
        for (0..self.group_len) |gi| {
            kcells[gi] = row_cell(row, self.group_cols[gi]);
        }

        if (self.group_len == 1 and kcells[0] == .string) {
            const s = kcells[0].string;
            if (s.len + 1 <= stack_buf.len) {
                stack_buf[0] = 's';
                @memcpy(stack_buf[1 .. 1 + s.len], s);
                tmp_key = stack_buf[0 .. 1 + s.len];
            } else {
                const buf = try arena.alloc(u8, s.len + 1);
                buf[0] = 's';
                @memcpy(buf[1..], s);
                tmp_key = buf;
                owned_tmp = true;
            }
        } else {
            var pos: usize = 0;
            var fit = true;
            var num_buf: [64]u8 = undefined;
            for (0..self.group_len) |gi| {
                const val = kcells[gi];
                switch (val) {
                    .string => |s| {
                        const hdr = std.fmt.bufPrint(&num_buf, "s{d}:", .{s.len}) catch unreachable;
                        if (pos + hdr.len + s.len + 1 > stack_buf.len) {
                            fit = false;
                            break;
                        }
                        @memcpy(stack_buf[pos .. pos + hdr.len], hdr);
                        pos += hdr.len;
                        @memcpy(stack_buf[pos .. pos + s.len], s);
                        pos += s.len;
                        stack_buf[pos] = '|';
                        pos += 1;
                    },
                    .int => |n| {
                        const s = std.fmt.bufPrint(&num_buf, "i{d}|", .{n}) catch "i0|";
                        if (pos + s.len > stack_buf.len) {
                            fit = false;
                            break;
                        }
                        @memcpy(stack_buf[pos .. pos + s.len], s);
                        pos += s.len;
                    },
                    .float => |f| {
                        const s = std.fmt.bufPrint(&num_buf, "f{d}|", .{f}) catch "f0|";
                        if (pos + s.len > stack_buf.len) {
                            fit = false;
                            break;
                        }
                        @memcpy(stack_buf[pos .. pos + s.len], s);
                        pos += s.len;
                    },
                    .boolean => |b| {
                        const s = if (b) "b1|" else "b0|";
                        if (pos + s.len > stack_buf.len) {
                            fit = false;
                            break;
                        }
                        @memcpy(stack_buf[pos .. pos + s.len], s);
                        pos += s.len;
                    },
                    .null => {
                        if (pos + 2 > stack_buf.len) {
                            fit = false;
                            break;
                        }
                        @memcpy(stack_buf[pos .. pos + 2], "n|");
                        pos += 2;
                    },
                    .list => {
                        fit = false;
                        break;
                    },
                }
            }
            if (fit) {
                tmp_key = stack_buf[0..pos];
            } else {
                var heap_key: std.ArrayList(u8) = .empty;
                for (0..self.group_len) |gi| {
                    try encode_cell_into(&heap_key, arena, kcells[gi]);
                }
                tmp_key = heap_key.items;
                owned_tmp = true;
            }
        }

        const gop = try self.buckets.getOrPut(arena, tmp_key);
        const bucket_idx: u32 = if (!gop.found_existing) blk: {
            const key_owned = if (owned_tmp) tmp_key else try arena.dupe(u8, tmp_key);
            gop.key_ptr.* = key_owned;
            const bidx: u32 = @intCast(self.entries.items.len);
            gop.value_ptr.* = bidx;
            var b: Bucket = .{};
            if (self.group_len == 1 and kcells[0] == .string) {
                b.key_cells[0] = .{ .string = key_owned[1..] };
            } else {
                for (0..self.group_len) |gi| {
                    b.key_cells[gi] = switch (kcells[gi]) {
                        .string => |s| .{ .string = if (copy) try arena.dupe(u8, s) else s },
                        else => |other| other,
                    };
                }
            }
            try self.entries.append(arena, b);
            break :blk bidx;
        } else gop.value_ptr.*;

        const b = &self.entries.items[bucket_idx];
        for (0..self.spec_len) |si| {
            const sp = self.specs[si];
            switch (sp.op) {
                .count => {
                    if (sp.field.len == 0 or (sp.field.len == 1 and sp.field[0] == '*') or
                        row_cell(row, sp.field) != .null)
                    {
                        b.counts[si] += 1;
                    }
                },
                .count_distinct => {
                    if (b.last_file_idx[si] != self.current_file_idx and
                        row_cell(row, "path") != .null)
                    {
                        b.last_file_idx[si] = self.current_file_idx;
                        b.counts[si] += 1;
                    }
                },
                .count_distinct_if => {
                    const cell = row_cell(row, sp.cond_field);
                    if (eval_count_if_field(sp.cond_field, cell, sp.count_if_pred) and
                        b.last_file_idx[si] != self.current_file_idx and
                        row_cell(row, "path") != .null)
                    {
                        b.last_file_idx[si] = self.current_file_idx;
                        b.counts[si] += 1;
                    }
                },
                .count_if => {
                    const cell = row_cell(row, sp.field);
                    if (eval_count_if_field(sp.field, cell, sp.count_if_pred)) {
                        b.counts[si] += 1;
                    }
                },
                else => unreachable,
            }
        }

        self.matched_rows += 1;
        if (!self.current_file_counted) {
            self.current_file_counted = true;
            self.matched_files += 1;
        }
    }

    /// Slot-indexed fast path: reads group/agg cells directly from `vals` (zero HashMap lookups).
    fn record_vals(
        self: *StreamDistinct,
        arena: Allocator,
        vals: []const CellValue,
        copy: bool,
    ) Allocator.Error!void {
        var stack_buf: [256]u8 = undefined;
        var tmp_key: []const u8 = undefined;
        var owned_tmp = false;
        var kcells: [MAX_GROUP_COLS]CellValue = @splat(.null);
        for (0..self.group_len) |gi| {
            kcells[gi] = vals[self.group_slots[gi].?];
        }

        if (self.group_len == 1 and kcells[0] == .string) {
            const s = kcells[0].string;
            if (s.len + 1 <= stack_buf.len) {
                stack_buf[0] = 's';
                @memcpy(stack_buf[1 .. 1 + s.len], s);
                tmp_key = stack_buf[0 .. 1 + s.len];
            } else {
                const buf = try arena.alloc(u8, s.len + 1);
                buf[0] = 's';
                @memcpy(buf[1..], s);
                tmp_key = buf;
                owned_tmp = true;
            }
        } else {
            var bfa_mem: [512]u8 = undefined;
            var bfa: std.heap.BufferFirstAllocator = .init(&bfa_mem, arena);
            var key_buf: std.ArrayList(u8) = .empty;
            for (0..self.group_len) |gi| {
                try encode_cell_into(&key_buf, bfa.allocator(), kcells[gi]);
            }
            tmp_key = key_buf.items;
        }

        const gop = try self.buckets.getOrPut(arena, tmp_key);
        const bucket_idx: u32 = if (!gop.found_existing) blk: {
            const key_owned = if (owned_tmp) tmp_key else try arena.dupe(u8, tmp_key);
            gop.key_ptr.* = key_owned;
            const bidx: u32 = @intCast(self.entries.items.len);
            gop.value_ptr.* = bidx;
            var b: Bucket = .{};
            if (self.group_len == 1 and kcells[0] == .string) {
                b.key_cells[0] = .{ .string = key_owned[1..] };
            } else {
                for (0..self.group_len) |gi| {
                    b.key_cells[gi] = switch (kcells[gi]) {
                        .string => |s| .{ .string = if (copy) try arena.dupe(u8, s) else s },
                        else => |other| other,
                    };
                }
            }
            try self.entries.append(arena, b);
            break :blk bidx;
        } else gop.value_ptr.*;

        const b = &self.entries.items[bucket_idx];
        for (0..self.spec_len) |si| {
            const sp = self.specs[si];
            switch (sp.op) {
                .count => {
                    if (self.agg_slots[si]) |slot| {
                        if (vals[slot] != .null) b.counts[si] += 1;
                    } else {
                        b.counts[si] += 1;
                    }
                },
                .count_distinct => {
                    if (b.last_file_idx[si] != self.current_file_idx and
                        vals[self.path_slot.?] != .null)
                    {
                        b.last_file_idx[si] = self.current_file_idx;
                        b.counts[si] += 1;
                    }
                },
                .count_distinct_if => {
                    const cell = vals[self.agg_slots[si].?];
                    if (eval_count_if_field(sp.cond_field, cell, sp.count_if_pred) and
                        b.last_file_idx[si] != self.current_file_idx and
                        vals[self.path_slot.?] != .null)
                    {
                        b.last_file_idx[si] = self.current_file_idx;
                        b.counts[si] += 1;
                    }
                },
                .count_if => {
                    const cell = vals[self.agg_slots[si].?];
                    if (eval_count_if_field(sp.field, cell, sp.count_if_pred)) {
                        b.counts[si] += 1;
                    }
                },
                else => unreachable,
            }
        }

        self.matched_rows += 1;
        if (!self.current_file_counted) {
            self.current_file_counted = true;
            self.matched_files += 1;
        }
    }

    fn is_pure_zone_count(self: *const StreamDistinct) bool {
        if (self.group_len != 0 or self.spec_len == 0) return false;
        for (0..self.spec_len) |si| {
            const sp = self.specs[si];
            if (sp.op != .count or !std.mem.eql(u8, sp.field, "*")) return false;
        }
        return true;
    }

    fn add_zone_count(self: *StreamDistinct, arena: Allocator, count: u32) Allocator.Error!void {
        if (count == 0) return;
        const gop = try self.buckets.getOrPut(arena, "");
        const bucket_idx: u32 = if (!gop.found_existing) blk: {
            gop.key_ptr.* = "";
            const bidx: u32 = @intCast(self.entries.items.len);
            gop.value_ptr.* = bidx;
            try self.entries.append(arena, .{});
            break :blk bidx;
        } else gop.value_ptr.*;
        const b = &self.entries.items[bucket_idx];
        for (0..self.spec_len) |si| b.counts[si] += @as(i64, count);
        self.matched_rows += count;
        if (!self.current_file_counted) {
            self.current_file_counted = true;
            self.matched_files += 1;
        }
    }

    fn emit_rows(self: *const StreamDistinct, arena: Allocator, rows: *std.ArrayList(Row)) Allocator.Error!void {
        if (self.group_len == 0 and self.entries.items.len == 0 and self.spec_len > 0) {
            var r: Row = .empty;
            try r.ensureTotalCapacity(arena, self.spec_len);
            for (0..self.spec_len) |si| {
                r.putAssumeCapacity(self.specs[si].alias, .{ .int = 0 });
            }
            try rows.append(arena, r);
            return;
        }
        try rows.ensureUnusedCapacity(arena, self.entries.items.len);
        const cols_total: usize = @as(usize, self.group_len) + @as(usize, self.spec_len);
        for (self.entries.items) |b| {
            var r: Row = .empty;
            try r.ensureTotalCapacity(arena, cols_total);
            for (0..self.group_len) |gi| {
                r.putAssumeCapacity(self.group_cols[gi], b.key_cells[gi]);
            }
            for (0..self.spec_len) |si| {
                r.putAssumeCapacity(self.specs[si].alias, .{ .int = b.counts[si] });
            }
            rows.appendAssumeCapacity(r);
        }
    }
};

fn entity_slot_names(entity: RepoEntity) ?[]const []const u8 {
    return switch (entity) {
        .symbols => &.{
            "path", "line",      "end_line",  "lines", "name",
            "kind", "enclosing", "signature", "text",  "test_block",
        },
        .calls => &.{
            "path",            "line",       "callee",    "receiver",       "leaf",
            "resolved_callee", "test_block", "enclosing", "enclosing_type", "text",
            "resolved_path",
        },
        .imports => &.{ "path", "line", "target", "alias", "text", "test_block" },
        .refs => &.{
            "path", "line", "name", "enclosing", "enclosing_type", "kind", "text", "test_block",
        },
        .strings => &.{ "path", "line", "value", "enclosing", "text" },
        .comments => &.{ "path", "line", "text", "enclosing", "kind" },
        else => null,
    };
}

fn entity_slot_index(entity: RepoEntity, col: []const u8) ?u8 {
    const names = entity_slot_names(entity) orelse return null;
    for (names, 0..) |name, i| {
        if (std.mem.eql(u8, name, col)) return @intCast(i);
    }
    return null;
}

/// Pre-compiled slot-indexed `where` predicate for zero-HashMap row filtering on hot AST scans.
/// Returns `null` on unsupported combinators/ops/unknown fields so `eval_where` handles diagnostics.
pub const CompiledWhere = struct {
    const MAX_CLAUSES: usize = 8;

    const Op = enum(u8) {
        eq_str,
        ne_str,
        eq_bool,
        ne_bool,
        eq_int,
        ne_int,
        gt_int,
        lt_int,
        ge_int,
        le_int,
        prefix,
        not_prefix,
        suffix,
        not_suffix,
        contains,
        not_contains,
        icontains,
        not_icontains,
        is_null,
        not_null,
        in_str_set,
        not_in_str_set,
        match_re,
        not_match_re,
    };

    const Clause = struct {
        slot: u8,
        op: Op,
        str: []const u8 = "",
        strs: ?[]const []const u8 = null,
        int: i64 = 0,
        boolean: bool = false,
        str_set: ?*const std.hash_map.String(void) = null,
        matcher: ?*regex.Matcher = null,
    };

    clauses: [MAX_CLAUSES]Clause = undefined,
    len: u8 = 0,
    needs_callee_parts: bool = false,

    pub fn compile(arena: Allocator, entity: RepoEntity, where_val: ?JsonValue) Allocator.Error!?CompiledWhere {
        var out: CompiledWhere = .{};
        const wv = where_val orelse return out;
        if (wv != .object) return null;
        var it = wv.object.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            const val = entry.value_ptr.*;
            if (std.meta.stringToEnum(WhereLogic, key) != null) return null;
            const slot = entity_slot_index(entity, key) orelse return null;
            if (entity == .calls and (slot == 3 or slot == 4)) out.needs_callee_parts = true;
            switch (val) {
                .string => |s| {
                    if (out.len >= MAX_CLAUSES) return null;
                    out.clauses[out.len] = .{ .slot = slot, .op = .eq_str, .str = s };
                    out.len += 1;
                },
                .bool => |b| {
                    if (out.len >= MAX_CLAUSES) return null;
                    out.clauses[out.len] = .{ .slot = slot, .op = .eq_bool, .boolean = b };
                    out.len += 1;
                },
                .integer => |n| {
                    if (out.len >= MAX_CLAUSES) return null;
                    out.clauses[out.len] = .{ .slot = slot, .op = .eq_int, .int = n };
                    out.len += 1;
                },
                .object => |ops| {
                    var oit = ops.iterator();
                    while (oit.next()) |oe| {
                        if (out.len >= MAX_CLAUSES) return null;
                        const wop = std.meta.stringToEnum(WhereOp, oe.key_ptr.*) orelse return null;
                        const arg = oe.value_ptr.*;
                        const clause: Clause = switch (wop) {
                            .eq => switch (arg) {
                                .string => |s| .{ .slot = slot, .op = .eq_str, .str = s },
                                .bool => |b| .{ .slot = slot, .op = .eq_bool, .boolean = b },
                                .integer => |n| .{ .slot = slot, .op = .eq_int, .int = n },
                                else => return null,
                            },
                            .ne => switch (arg) {
                                .string => |s| .{ .slot = slot, .op = .ne_str, .str = s },
                                .bool => |b| .{ .slot = slot, .op = .ne_bool, .boolean = b },
                                .integer => |n| .{ .slot = slot, .op = .ne_int, .int = n },
                                else => return null,
                            },
                            .gt => if (arg == .integer) .{ .slot = slot, .op = .gt_int, .int = arg.integer } else return null,
                            .lt => if (arg == .integer) .{ .slot = slot, .op = .lt_int, .int = arg.integer } else return null,
                            .ge, .gte => if (arg == .integer) .{ .slot = slot, .op = .ge_int, .int = arg.integer } else return null,
                            .le, .lte => if (arg == .integer) .{ .slot = slot, .op = .le_int, .int = arg.integer } else return null,
                            .prefix, .starts_with => (try compile_str_match_clause(arena, slot, .prefix, arg)) orelse return null,
                            .not_prefix, .not_starts_with => (try compile_str_match_clause(arena, slot, .not_prefix, arg)) orelse return null,
                            .suffix, .ends_with => (try compile_str_match_clause(arena, slot, .suffix, arg)) orelse return null,
                            .not_suffix, .not_ends_with => (try compile_str_match_clause(arena, slot, .not_suffix, arg)) orelse return null,
                            .contains => (try compile_str_match_clause(arena, slot, .contains, arg)) orelse return null,
                            .not_contains => (try compile_str_match_clause(arena, slot, .not_contains, arg)) orelse return null,
                            .icontains => (try compile_str_match_clause(arena, slot, .icontains, arg)) orelse return null,
                            .not_icontains => (try compile_str_match_clause(arena, slot, .not_icontains, arg)) orelse return null,
                            .null => blk: {
                                const want_null = if (arg == .bool) arg.bool else true;
                                break :blk .{ .slot = slot, .op = if (want_null) .is_null else .not_null };
                            },
                            .in, .one_of, .any_of, .not_in => blk: {
                                if (arg != .array) return null;
                                for (arg.array.items) |item| {
                                    if (item != .string) return null;
                                }
                                const set_ptr = try arena.create(std.hash_map.String(void));
                                set_ptr.* = .empty;
                                if (arg.array.items.len > 0) {
                                    try set_ptr.ensureTotalCapacity(arena, @intCast(arg.array.items.len));
                                    for (arg.array.items) |item| {
                                        set_ptr.putAssumeCapacity(item.string, {});
                                    }
                                }
                                break :blk .{
                                    .slot = slot,
                                    .op = if (wop == .not_in) .not_in_str_set else .in_str_set,
                                    .str_set = set_ptr,
                                };
                            },
                            .match, .not_match => blk: {
                                if (arg != .string) return null;
                                const m = try arena.create(regex.Matcher);
                                m.* = regex.Matcher.compile(arena, arg.string, .{ .hash_comments = false }) catch |err| switch (err) {
                                    error.OutOfMemory => return error.OutOfMemory,
                                    else => return null,
                                };
                                break :blk .{
                                    .slot = slot,
                                    .op = if (wop == .not_match) .not_match_re else .match_re,
                                    .matcher = m,
                                };
                            },
                            else => return null,
                        };
                        out.clauses[out.len] = clause;
                        out.len += 1;
                    }
                },
                else => return null,
            }
        }
        return out;
    }

    fn compile_str_match_clause(
        arena: Allocator,
        slot: u8,
        op: Op,
        arg: JsonValue,
    ) Allocator.Error!?Clause {
        switch (arg) {
            .string => |s| return .{ .slot = slot, .op = op, .str = s },
            .array => |arr| {
                for (arr.items) |item| {
                    if (item != .string) return null;
                }
                const is_ci = op == .icontains or op == .not_icontains;
                if (arr.items.len == 1 and (!is_ci or arr.items[0].string.len > 0)) {
                    return .{ .slot = slot, .op = op, .str = arr.items[0].string };
                }
                const list = try arena.alloc([]const u8, arr.items.len);
                for (arr.items, 0..) |item, i| {
                    list[i] = item.string;
                }
                return .{ .slot = slot, .op = op, .strs = list };
            },
            else => return null,
        }
    }

    inline fn matches_str_list(
        text: []const u8,
        strs: []const []const u8,
        kind: StringMatchKind,
    ) bool {
        for (strs) |needle| {
            if ((kind != .icontains or needle.len > 0) and match_string_one(text, needle, kind)) {
                return true;
            }
        }
        return false;
    }
    pub inline fn matches(self: *const CompiledWhere, vals: []const CellValue) bool {
        for (self.clauses[0..self.len]) |cl| {
            const c = vals[cl.slot];
            const ok = switch (cl.op) {
                .eq_str => c == .string and std.mem.eql(u8, c.string, cl.str),
                .ne_str => c != .string or !std.mem.eql(u8, c.string, cl.str),
                .eq_bool => c == .boolean and c.boolean == cl.boolean,
                .ne_bool => c != .boolean or c.boolean != cl.boolean,
                .eq_int => c == .int and c.int == cl.int,
                .ne_int => c != .int or c.int != cl.int,
                .gt_int => c == .int and c.int > cl.int,
                .lt_int => c == .int and c.int < cl.int,
                .ge_int => c == .int and c.int >= cl.int,
                .le_int => c == .int and c.int <= cl.int,
                .prefix => c == .string and (if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .prefix)
                else
                    std.mem.startsWith(u8, c.string, cl.str)),
                .not_prefix => c != .string or !(if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .prefix)
                else
                    std.mem.startsWith(u8, c.string, cl.str)),
                .suffix => c == .string and (if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .suffix)
                else
                    std.mem.endsWith(u8, c.string, cl.str)),
                .not_suffix => c != .string or !(if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .suffix)
                else
                    std.mem.endsWith(u8, c.string, cl.str)),
                .contains => c == .string and (if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .contains)
                else
                    ast_query.fast_find(c.string, cl.str) != null),
                .not_contains => c != .string or !(if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .contains)
                else
                    ast_query.fast_find(c.string, cl.str) != null),
                .icontains => c == .string and (if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .icontains)
                else
                    contains_ci(c.string, cl.str)),
                .not_icontains => c != .string or !(if (cl.strs) |strs|
                    matches_str_list(c.string, strs, .icontains)
                else
                    contains_ci(c.string, cl.str)),
                .is_null => c == .null or (c == .string and c.string.len == 0),
                .not_null => c != .null and (c != .string or c.string.len > 0),
                .in_str_set => c == .string and cl.str_set.?.contains(c.string),
                .not_in_str_set => c != .string or !cl.str_set.?.contains(c.string),
                .match_re => c == .string and (cl.matcher.?.is_match(c.string) catch false),
                .not_match_re => c != .string or !(cl.matcher.?.is_match(c.string) catch false),
            };
            if (!ok) return false;
        }
        return true;
    }
};

const RowGate = struct {
    where: ?JsonValue,
    compiled_where: ?CompiledWhere = null,
    hit_seen: bool = false,
    /// When true (aggregate queries), non-matching rows are dropped before the first hit.
    drop_immediately: bool = false,
    where_issues_seen: bool = false,
    /// Rows dropped; they still count toward the examined-row bound.
    dropped: usize = 0,
    stream_distinct: ?*StreamDistinct = null,
    re_cache: RegexCache = .empty,

    inline fn can_stream_fast(self: *const RowGate) bool {
        const sd = self.stream_distinct orelse return false;
        if (sd.aborted or !sd.slots_ready) return false;
        return self.compiled_where != null;
    }
};
/// Slot-indexed fast wrapper around `keep_row` using `CompiledWhere` when available.
fn keep_row_vals(
    arena: Allocator,
    rows: *std.ArrayList(Row),
    scratch: *const Row,
    vals: []const CellValue,
    gate: *RowGate,
    copy: bool,
) Allocator.Error!void {
    if (gate.compiled_where) |*cw| {
        if (gate.stream_distinct) |sd| {
            if (!sd.aborted) {
                if (!cw.matches(vals)) {
                    gate.dropped += 1;
                    return;
                }
                if (sd.slots_ready) {
                    try sd.record_vals(arena, vals, copy);
                } else {
                    try sd.record(arena, scratch.*, copy);
                }
                return;
            }
        }
        const passes = cw.matches(vals);
        if (passes) {
            gate.hit_seen = true;
        } else if (gate.hit_seen or gate.drop_immediately) {
            gate.dropped += 1;
            return;
        }
        var row: Row = .empty;
        try row.ensureTotalCapacity(arena, scratch.count());
        var it = scratch.iterator();
        while (it.next()) |entry| {
            const key = if (copy) try arena.dupe(u8, entry.key_ptr.*) else entry.key_ptr.*;
            const value: CellValue = switch (entry.value_ptr.*) {
                .string => |text| .{ .string = if (copy) try arena.dupe(u8, text) else text },
                else => |other| other,
            };
            row.putAssumeCapacity(key, value);
        }
        try rows.append(arena, row);
        return;
    }
    return keep_row(arena, rows, scratch, gate, copy);
}

/// Appends `scratch` to `rows` as a new row unless `gate` drops it. `copy`: the values
/// live in a worker arena, so the row takes copies in `arena`.
fn keep_row(
    arena: Allocator,
    rows: *std.ArrayList(Row),
    scratch: *const Row,
    gate: *RowGate,
    copy: bool,
) Allocator.Error!void {
    if (gate.stream_distinct) |sd| {
        if (!sd.aborted) {
            if (gate.where) |clause| {
                var scratch_issues: std.ArrayList(Issue) = .empty;
                const passes = try eval_where(arena, scratch.*, clause, &scratch_issues, &gate.re_cache);
                if (scratch_issues.items.len > 0 and sd.matched_rows == 0) {
                    sd.aborted = true;
                } else if (!passes) {
                    gate.dropped += 1;
                    return;
                }
            }
            if (!sd.aborted) {
                try sd.record(arena, scratch.*, copy);
                return;
            }
        }
    }
    if (gate.where) |clause| {
        var scratch_issues: std.ArrayList(Issue) = .empty;
        const passes = try eval_where(arena, scratch.*, clause, &scratch_issues, &gate.re_cache);
        if (scratch_issues.items.len > 0) gate.where_issues_seen = true;
        if (passes) {
            gate.hit_seen = true;
        } else if ((gate.hit_seen or gate.drop_immediately) and scratch_issues.items.len == 0) {
            gate.dropped += 1;
            return;
        }
    }
    var row: Row = .empty;
    try row.ensureTotalCapacity(arena, scratch.count());
    var it = scratch.iterator();
    while (it.next()) |entry| {
        const key = if (copy) try arena.dupe(u8, entry.key_ptr.*) else entry.key_ptr.*;
        const value: CellValue = switch (entry.value_ptr.*) {
            .string => |text| .{ .string = if (copy) try arena.dupe(u8, text) else text },
            else => |other| other,
        };
        row.putAssumeCapacity(key, value);
    }
    try rows.append(arena, row);
}

/// The module names of `build.zig`, read when the first call through one needs them.
pub const LazyModules = struct {
    tree: tree_module.Tree,
    roots: ?ModuleRoots = null,

    /// The file of a `CallRow.resolved_path` in the file `importer`: a module name becomes its
    /// root file, or "". A path that leaves the project is "".
    pub fn file_of(
        modules: *LazyModules,
        arena: Allocator,
        importer: []const u8,
        import: []const u8,
    ) Allocator.Error![]const u8 {
        if (import.len == 0) return import;
        if (std.mem.endsWith(u8, import, ".zig") or
            std.mem.findScalar(u8, import, '/') != null)
        {
            // A library file has an absolute path, and so do the files beside it.
            if (std.fs.path.isAbsolute(importer)) return import;
            if (import[0] != '/' and std.mem.find(u8, import, "..") == null) return import;
            return try dep_graph.join_confined_rel(arena, "", import) orelse "";
        }
        if (modules.roots == null) modules.roots = try .load(arena, modules.tree);
        return modules.roots.?.root_of(import);
    }
};

/// Turns the items of one parsed file into rows, in item order.
fn append_scan_rows(
    arena: Allocator,
    rows: *std.ArrayList(Row),
    scratch: *Row,
    gate: *RowGate,
    scanned: FileScan,
    modules: *LazyModules,
    copy: bool,
) Allocator.Error!void {
    switch (scanned) {
        .failed => unreachable,
        .zone_count => |count| {
            if (gate.stream_distinct) |sd| try sd.add_zone_count(arena, count);
            return;
        },
        .symbols => |items| {
            if (items.len == 0) return;
            if (gate.can_stream_fast()) {
                const sd = gate.stream_distinct.?;
                const cw = &gate.compiled_where.?;
                for (items) |s| {
                    const vals = [_]CellValue{
                        .{ .string = s.path },
                        .{ .int = s.line },
                        .{ .int = s.end_line },
                        .{ .int = @max(@as(i64, 1), s.end_line - s.line + 1) },
                        .{ .string = s.name },
                        .{ .string = @tagName(s.kind) },
                        .{ .string = s.enclosing },
                        .{ .string = s.signature },
                        .{ .string = s.text },
                        block_cell(s.test_block),
                    };
                    if (!cw.matches(&vals)) {
                        gate.dropped += 1;
                        continue;
                    }
                    try sd.record_vals(arena, &vals, copy);
                }
                return;
            }
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(arena, 10);
            scratch.putAssumeCapacity("path", .{ .string = "" });
            scratch.putAssumeCapacity("line", .{ .int = 0 });
            scratch.putAssumeCapacity("end_line", .{ .int = 0 });
            scratch.putAssumeCapacity("lines", .{ .int = 1 });
            scratch.putAssumeCapacity("name", .{ .string = "" });
            scratch.putAssumeCapacity("kind", .{ .string = "" });
            scratch.putAssumeCapacity("enclosing", .{ .string = "" });
            scratch.putAssumeCapacity("signature", .{ .string = "" });
            scratch.putAssumeCapacity("text", .{ .string = "" });
            scratch.putAssumeCapacity(HIDDEN_BLOCK_KEY, .null);
            const vals = scratch.entries.items(.value);
            for (items) |s| {
                vals[0] = .{ .string = s.path };
                vals[1] = .{ .int = s.line };
                vals[2] = .{ .int = s.end_line };
                vals[3] = .{ .int = @max(@as(i64, 1), s.end_line - s.line + 1) };
                vals[4] = .{ .string = s.name };
                vals[5] = .{ .string = @tagName(s.kind) };
                vals[6] = .{ .string = s.enclosing };
                vals[7] = .{ .string = s.signature };
                vals[8] = .{ .string = s.text };
                vals[9] = block_cell(s.test_block);
                try keep_row_vals(arena, rows, scratch, vals, gate, copy);
            }
        },
        .calls => |items| {
            if (items.len == 0) return;
            if (gate.can_stream_fast()) {
                const sd = gate.stream_distinct.?;
                const cw = &gate.compiled_where.?;
                const need_parts = sd.needs_callee_parts or cw.needs_callee_parts;
                for (items) |c| {
                    const parts: universal.CalleeParts = if (need_parts) split_callee_parts(c.callee) else .{ .receiver = "", .leaf = "" };
                    const vals = [_]CellValue{
                        .{ .string = c.path },
                        .{ .int = c.line },
                        .{ .string = c.callee },
                        .{ .string = parts.receiver },
                        .{ .string = parts.leaf },
                        .{ .string = if (c.resolved_callee.len > 0) c.resolved_callee else c.callee },
                        block_cell(c.test_block),
                        .{ .string = c.enclosing },
                        .{ .string = c.enclosing_type },
                        .{ .string = c.text },
                        .{ .string = try modules.file_of(arena, c.path, c.resolved_path) },
                    };
                    if (!cw.matches(&vals)) {
                        gate.dropped += 1;
                        continue;
                    }
                    try sd.record_vals(arena, &vals, copy);
                }
                return;
            }
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(arena, 11);
            scratch.putAssumeCapacity("path", .{ .string = "" });
            scratch.putAssumeCapacity("line", .{ .int = 0 });
            scratch.putAssumeCapacity("callee", .{ .string = "" });
            scratch.putAssumeCapacity("receiver", .{ .string = "" });
            scratch.putAssumeCapacity("leaf", .{ .string = "" });
            scratch.putAssumeCapacity("resolved_callee", .{ .string = "" });
            scratch.putAssumeCapacity(HIDDEN_BLOCK_KEY, .null);
            scratch.putAssumeCapacity("enclosing", .{ .string = "" });
            scratch.putAssumeCapacity("enclosing_type", .{ .string = "" });
            scratch.putAssumeCapacity("text", .{ .string = "" });
            scratch.putAssumeCapacity(HIDDEN_PATH_KEY, .{ .string = "" });
            const vals = scratch.entries.items(.value);
            for (items) |c| {
                const parts = split_callee_parts(c.callee);
                vals[0] = .{ .string = c.path };
                vals[1] = .{ .int = c.line };
                vals[2] = .{ .string = c.callee };
                vals[3] = .{ .string = parts.receiver };
                vals[4] = .{ .string = parts.leaf };
                vals[5] = .{ .string = if (c.resolved_callee.len > 0) c.resolved_callee else c.callee };
                vals[6] = block_cell(c.test_block);
                vals[7] = .{ .string = c.enclosing };
                vals[8] = .{ .string = c.enclosing_type };
                vals[9] = .{ .string = c.text };
                vals[10] = .{ .string = try modules.file_of(arena, c.path, c.resolved_path) };
                try keep_row_vals(arena, rows, scratch, vals, gate, copy);
            }
        },
        .strings => |items| {
            if (items.len == 0) return;
            if (gate.can_stream_fast()) {
                const sd = gate.stream_distinct.?;
                const cw = &gate.compiled_where.?;
                for (items) |s| {
                    const vals = [_]CellValue{
                        .{ .string = s.path },
                        .{ .int = s.line },
                        .{ .string = s.value },
                        .{ .string = s.enclosing },
                        .{ .string = s.text },
                    };
                    if (!cw.matches(&vals)) {
                        gate.dropped += 1;
                        continue;
                    }
                    try sd.record_vals(arena, &vals, copy);
                }
                return;
            }
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(arena, 5);
            scratch.putAssumeCapacity("path", .{ .string = "" });
            scratch.putAssumeCapacity("line", .{ .int = 0 });
            scratch.putAssumeCapacity("value", .{ .string = "" });
            scratch.putAssumeCapacity("enclosing", .{ .string = "" });
            scratch.putAssumeCapacity("text", .{ .string = "" });
            const vals = scratch.entries.items(.value);
            for (items) |s| {
                vals[0] = .{ .string = s.path };
                vals[1] = .{ .int = s.line };
                vals[2] = .{ .string = s.value };
                vals[3] = .{ .string = s.enclosing };
                vals[4] = .{ .string = s.text };
                try keep_row_vals(arena, rows, scratch, vals, gate, copy);
            }
        },
        .comments => |items| {
            if (items.len == 0) return;
            if (gate.can_stream_fast()) {
                const sd = gate.stream_distinct.?;
                const cw = &gate.compiled_where.?;
                for (items) |c| {
                    const vals = [_]CellValue{
                        .{ .string = c.path },
                        .{ .int = c.line },
                        .{ .string = c.text },
                        .{ .string = c.enclosing },
                        .{ .string = @tagName(c.kind) },
                    };
                    if (!cw.matches(&vals)) {
                        gate.dropped += 1;
                        continue;
                    }
                    try sd.record_vals(arena, &vals, copy);
                }
                return;
            }
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(arena, 5);
            scratch.putAssumeCapacity("path", .{ .string = "" });
            scratch.putAssumeCapacity("line", .{ .int = 0 });
            scratch.putAssumeCapacity("text", .{ .string = "" });
            scratch.putAssumeCapacity("enclosing", .{ .string = "" });
            scratch.putAssumeCapacity("kind", .{ .string = "" });
            const vals = scratch.entries.items(.value);
            for (items) |c| {
                vals[0] = .{ .string = c.path };
                vals[1] = .{ .int = c.line };
                vals[2] = .{ .string = c.text };
                vals[3] = .{ .string = c.enclosing };
                vals[4] = .{ .string = @tagName(c.kind) };
                try keep_row_vals(arena, rows, scratch, vals, gate, copy);
            }
        },
        .imports => |items| {
            if (items.len == 0) return;
            if (gate.can_stream_fast()) {
                const sd = gate.stream_distinct.?;
                const cw = &gate.compiled_where.?;
                for (items) |imp| {
                    const vals = [_]CellValue{
                        .{ .string = imp.path },
                        .{ .int = imp.line },
                        .{ .string = imp.target },
                        .{ .string = imp.alias },
                        .{ .string = imp.text },
                        block_cell(imp.test_block),
                    };
                    if (!cw.matches(&vals)) {
                        gate.dropped += 1;
                        continue;
                    }
                    try sd.record_vals(arena, &vals, copy);
                }
                return;
            }
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(arena, 6);
            scratch.putAssumeCapacity("path", .{ .string = "" });
            scratch.putAssumeCapacity("line", .{ .int = 0 });
            scratch.putAssumeCapacity("target", .{ .string = "" });
            scratch.putAssumeCapacity("alias", .{ .string = "" });
            scratch.putAssumeCapacity("text", .{ .string = "" });
            scratch.putAssumeCapacity(HIDDEN_BLOCK_KEY, .null);
            const vals = scratch.entries.items(.value);
            for (items) |imp| {
                vals[0] = .{ .string = imp.path };
                vals[1] = .{ .int = imp.line };
                vals[2] = .{ .string = imp.target };
                vals[3] = .{ .string = imp.alias };
                vals[4] = .{ .string = imp.text };
                vals[5] = block_cell(imp.test_block);
                try keep_row_vals(arena, rows, scratch, vals, gate, copy);
            }
        },
        .refs => |items| {
            if (items.len == 0) return;
            if (gate.can_stream_fast()) {
                const sd = gate.stream_distinct.?;
                const cw = &gate.compiled_where.?;
                for (items) |rf| {
                    const vals = [_]CellValue{
                        .{ .string = rf.path },
                        .{ .int = rf.line },
                        .{ .string = rf.name },
                        .{ .string = rf.enclosing },
                        .{ .string = rf.enclosing_type },
                        .{ .string = @tagName(rf.kind) },
                        .{ .string = rf.text },
                        block_cell(rf.test_block),
                    };
                    if (!cw.matches(&vals)) {
                        gate.dropped += 1;
                        continue;
                    }
                    try sd.record_vals(arena, &vals, copy);
                }
                return;
            }
            scratch.clearRetainingCapacity();
            try scratch.ensureTotalCapacity(arena, 8);
            scratch.putAssumeCapacity("path", .{ .string = "" });
            scratch.putAssumeCapacity("line", .{ .int = 0 });
            scratch.putAssumeCapacity("name", .{ .string = "" });
            scratch.putAssumeCapacity("enclosing", .{ .string = "" });
            scratch.putAssumeCapacity("enclosing_type", .{ .string = "" });
            scratch.putAssumeCapacity("kind", .{ .string = "" });
            scratch.putAssumeCapacity("text", .{ .string = "" });
            scratch.putAssumeCapacity(HIDDEN_BLOCK_KEY, .null);
            const vals = scratch.values();
            for (items) |rf| {
                vals[0] = .{ .string = rf.path };
                vals[1] = .{ .int = rf.line };
                vals[2] = .{ .string = rf.name };
                vals[3] = .{ .string = rf.enclosing };
                vals[4] = .{ .string = rf.enclosing_type };
                vals[5] = .{ .string = @tagName(rf.kind) };
                vals[6] = .{ .string = rf.text };
                vals[7] = block_cell(rf.test_block);
                try keep_row_vals(arena, rows, scratch, vals, gate, copy);
            }
        },
        .pairs => |items| for (items) |p| {
            scratch.clearRetainingCapacity();
            try scratch.put(arena, "path", .{ .string = p.path });
            try scratch.put(arena, "line", .{ .int = p.line });
            try scratch.put(arena, "key", .{ .string = p.key });
            try scratch.put(arena, "key_path", .{ .string = p.key_path });
            try scratch.put(arena, "value", .{ .string = p.value });
            try scratch.put(arena, "kind", .{ .string = @tagName(p.kind) });
            try keep_row(arena, rows, scratch, gate, copy);
        },
        .ast => |items| for (items) |m| {
            scratch.clearRetainingCapacity();
            try scratch.put(arena, "path", .{ .string = m.path });
            try scratch.put(arena, "line", .{ .int = m.line });
            try scratch.put(arena, "end_line", .{ .int = m.end_line });
            try scratch.put(arena, "node_kind", .{ .string = m.node_kind });
            try scratch.put(arena, "enclosing", .{ .string = m.enclosing });
            try scratch.put(arena, "text", .{ .string = m.text });
            // Expose each capture as `<name>` and `captures.<name>`.
            for (m.captures) |cap| {
                if (cap.name.len == 0) continue;
                if (!scratch.contains(cap.name)) {
                    try scratch.put(arena, cap.name, .{ .string = cap.text });
                }
                const prefixed = try std.fmt.allocPrint(arena, "captures.{s}", .{cap.name});
                if (!scratch.contains(prefixed)) {
                    try scratch.put(arena, prefixed, .{ .string = cap.text });
                }
            }
            try keep_row(arena, rows, scratch, gate, copy);
        },
    }
}

/// Byte-level literal prefilter combining required literals (`all`, AND) with disjunctive
/// groups (`any_groups`, e.g. `where={name={one_of={"a","b"}}}` where each group is OR).
const LiteralPrefilter = struct {
    all: []const []const u8 = &.{},
    icase_all: []const []const u8 = &.{},
    any_groups: []const []const []const u8 = &.{},
    icase_any_groups: []const []const []const u8 = &.{},

    fn active(self: LiteralPrefilter) bool {
        return self.all.len > 0 or self.icase_all.len > 0 or
            self.any_groups.len > 0 or self.icase_any_groups.len > 0;
    }

    fn matches(self: LiteralPrefilter, data: []const u8) bool {
        if (self.all.len > 0 and !ast_query.file_passes_prefilter(data, self.all)) return false;
        for (self.icase_all) |lit| {
            if (lit.len > 0 and !contains_ci(data, lit)) return false;
        }
        for (self.any_groups) |group| {
            var hit = false;
            for (group) |lit| {
                if (lit.len == 0 or ast_query.fast_find(data, lit) != null) {
                    hit = true;
                    break;
                }
            }
            if (!hit) return false;
        }
        for (self.icase_any_groups) |group| {
            var hit = false;
            for (group) |lit| {
                if (lit.len == 0 or contains_ci(data, lit)) {
                    hit = true;
                    break;
                }
            }
            if (!hit) return false;
        }
        return true;
    }
};

/// The filters that decide, before any count changes, which files the scan loop parses.
pub const ScanPlanFilter = struct {
    entity: RepoEntity,
    glob_pat: []const u8,
    lang_filter: []const u8,
    where_path: ?JsonValue = null,
    name_filter: universal.NameFilter = .{},
    prefilter: LiteralPrefilter,
    compiled_ast: *const std.hash_map.Auto(grammars.Builtin, ast_query.CompiledQuery),
    compile_failed: *const std.hash_map.Auto(grammars.Builtin, void),
    import_cfg: ?*const import_config.ImportConfig = null,
    needs_content: bool = false,

    /// The scope of the query has the file `path`.
    fn has_path(filter: ScanPlanFilter, path: []const u8) bool {
        if (filter.glob_pat.len > 0 and !glob_match(filter.glob_pat, path)) return false;
        if (!path_passes_where(filter.where_path, path)) return false;
        return filter.lang_filter.len == 0 or
            lang_matches(universal.language_for_path(path), filter.lang_filter);
    }

    fn count_files(filter: ScanPlanFilter, sources: []const scout_query.Source) usize {
        var count: usize = 0;
        for (sources) |source| {
            if (source.kind == .file and filter.has_path(source.path)) count += 1;
        }
        return count;
    }
};

/// The files that the walk did not read: its byte bound was full, or it read no content. A scan
/// reads them in batches of `source_bytes_max` bytes, and only one batch is in memory.
pub const LateFiles = struct {
    arena: std.heap.ArenaAllocator,
    /// The sources with the content of the batch; empty before the first batch.
    sources: []scout_query.Source = &.{},
    first: usize = 0,
    end: usize = 0,
    /// The bytes that the next batches can read in total.
    bytes_left: u64,
    /// The bytes that the batch still has room for.
    room: u64 = 0,
    /// A file of the walk was gone at the read of its batch.
    missed: bool = false,

    /// All batches of one scan read at most this many times `source_bytes_max`.
    const BATCHES_MAX: u64 = 16;

    pub fn init(bounds: scout_query.Bounds) LateFiles {
        return .{
            .arena = .init(std.heap.smp_allocator),
            .bytes_left = BATCHES_MAX * bounds.source_bytes_max,
        };
    }

    pub fn deinit(late: *LateFiles) void {
        late.arena.deinit();
        late.* = undefined;
    }

    /// `no_content`: the walk read no content at all.
    fn is_late(source: scout_query.Source, no_content: bool) bool {
        return source.kind == .file and source.data.len == 0 and
            (source.source_limit or no_content);
    }

    fn view(late: *const LateFiles, listed: []const scout_query.Source) []const scout_query.Source {
        return if (late.sources.len > 0) late.sources else listed;
    }

    fn stamp_key(
        scout: *Scout,
        entity: RepoEntity,
        source: scout_query.Source,
        prefiltered: bool,
    ) ?Store.AstCache.StampKey {
        if (prescan_mask_of(entity) == 0) return null;
        const disk = scout.access_tree().disk_copy() orelse return null;
        const stamp = disk.stat_stamp(source.path) orelse return null;
        const limit = scout.effective_bounds().file_limit(source.alone or prefiltered);
        if (stamp.size > limit) return null;
        return Store.AstCache.make_stamp_key(
            entity,
            Store.AstCache.make_path_hash(source.path),
            stamp,
        );
    }

    /// The rows of an earlier scan of the same file, found with no read of the file.
    fn stored(
        scout: *Scout,
        arena: Allocator,
        entity: RepoEntity,
        source: scout_query.Source,
        name_filter: universal.NameFilter,
        plan: ?*CodeIrPlan,
        needs_content: bool,
        zone_want: ZoneWant,
        pure_zone_count: bool,
        pushdown: CodeIrPushdown,
    ) Allocator.Error!?FileScanOut {
        const store = scout.store orelse return null;
        const key = stamp_key(scout, entity, source, name_filter.active()) orelse return null;
        if (try ast_cache_lookup_by_stamp(scout, arena, entity, key, name_filter)) |held| {
            return .{
                .scan = try filter_cached_scan(arena, held.scan, name_filter),
                .complete = held.complete,
            };
        }
        if (plan) |cir_plan| {
            if (cir_plan.mode == .on and is_code_ir_entity(entity) and !needs_content) {
                const builtin = universal.language_for_path(source.path).builtin orelse return null;
                const identity = cir_plan.identity(scout, source.path, builtin);
                const cir_key: Store.AstCache.StampKey = .{
                    .entity = Store.AstCache.CODE_IR_ENTITY,
                    .path_hash = key.path_hash,
                    .stamp = key.stamp,
                };
                const pinned = store.ast_cache.get_code_ir_pinned_by_stamp(
                    scout.io,
                    cir_key,
                    identity.grammar_hash,
                    identity.schema_hash,
                ) orelse return null;
                defer pinned.unpin(scout.io);
                var pre_dropped: u32 = 0;
                if (try code_ir_scan(
                    arena,
                    pinned.buffer,
                    entity,
                    source,
                    name_filter,
                    zone_want,
                    pure_zone_count,
                    true,
                    .{ .pinned = true, .pushdown = pushdown, .pre_dropped = &pre_dropped },
                )) |scanned| {
                    return .{
                        .scan = try filter_cached_scan(arena, scanned.scan, name_filter),
                        .complete = scanned.complete,
                        .pre_dropped = pre_dropped,
                    };
                }
            }
        }
        return null;
    }

    /// The source at `index` with its content. `source_limit` stays set on a file over a bound.
    pub fn open(
        late: *LateFiles,
        scout: *Scout,
        arena: Allocator,
        listed: []const scout_query.Source,
        index: usize,
        filter: ScanPlanFilter,
        no_content: bool,
        prefetch: *ScanPrefetch,
    ) Allocator.Error!scout_query.Source {
        if (index >= late.end) try late.load(scout, arena, listed, index, filter, no_content);
        assert(index >= late.first and index < late.end);
        const source = &late.sources[index];
        if (source.data.len > 0 or source.source_limit or source.refused) return source.*;
        // The batch left out a file with stored rows, and those rows went away since.
        const room = late.room;
        const prefiltered = filter.name_filter.active() or filter.prefilter.active();
        const used = try late.read(scout, source, filter.entity, room, prefiltered);
        if (!source.source_limit) {
            late.room -|= used;
            late.bytes_left -|= used;
        } else if (room < scout.effective_bounds().file_limit(source.alone or prefiltered)) {
            prefetch.discard();
            try late.load(scout, arena, listed, index, filter, no_content);
        }
        return source.*;
    }

    fn load(
        late: *LateFiles,
        scout: *Scout,
        arena: Allocator,
        listed: []const scout_query.Source,
        index: usize,
        filter: ScanPlanFilter,
        no_content: bool,
    ) Allocator.Error!void {
        if (late.sources.len == 0) late.sources = try arena.dupe(scout_query.Source, listed);
        @memcpy(late.sources[late.first..late.end], listed[late.first..late.end]);
        _ = late.arena.reset(.retain_capacity);
        const bounds = scout.effective_bounds();
        const batch_max: u64 = @min(bounds.source_bytes_max, late.bytes_left);
        var room = batch_max;
        late.first = index;
        late.end = index;
        while (late.end < listed.len) : (late.end += 1) {
            const source = &late.sources[late.end];
            if (!is_late(source.*, no_content) or !filter.has_path(source.path)) continue;
            const prefiltered = filter.name_filter.active() or filter.prefilter.active();
            if (late.end > index and !filter.prefilter.active()) {
                if (scout.store) |store| if (stamp_key(
                    scout,
                    filter.entity,
                    source.*,
                    prefiltered,
                )) |key| {
                    if (store.ast_cache.stamp_complete(scout.io, key)) |complete| {
                        if (entry_answers(filter.entity, complete, filter.name_filter)) {
                            source.source_limit = false;
                            continue;
                        }
                    } else if (store.ast_cache.code_ir_mode == .on and
                        is_code_ir_entity(filter.entity) and
                        !filter.needs_content)
                    {
                        const cir_key: Store.AstCache.StampKey = .{
                            .entity = Store.AstCache.CODE_IR_ENTITY,
                            .path_hash = key.path_hash,
                            .stamp = key.stamp,
                        };
                        if (store.ast_cache.stamp_complete(scout.io, cir_key) != null) {
                            source.source_limit = false;
                            continue;
                        }
                    }
                };
            }
            const used = try late.read(scout, source, filter.entity, room, prefiltered);
            // The next batch starts at the first file that this one has no room for.
            if (source.source_limit and room < batch_max and
                room < bounds.file_limit(source.alone or prefiltered)) break;
            room -|= used;
        }
        late.bytes_left -= batch_max - room;
        late.room = room;
    }

    /// Reads `source` when it has at most `room` bytes, and returns the bytes that it used.
    fn read(
        late: *LateFiles,
        scout: *Scout,
        source: *scout_query.Source,
        entity: RepoEntity,
        room: u64,
        prefiltered: bool,
    ) Allocator.Error!u64 {
        const file_max = scout.effective_bounds().file_limit(source.alone or prefiltered);
        const found = try scout.access_tree().read_text(
            late.arena.allocator(),
            source.path,
            @intCast(@min(file_max, room)),
        );
        // A binary file has no code: only a listing of files names one over the bound.
        source.source_limit = found.too_big and (entity == .files or !found.binary);
        source.refused = found.refused;
        if (found.missing and !found.refused) late.missed = true;
        if (found.data.len > 0) {
            source.data = found.data;
            source.stamp = found.stamp;
            source.measured = true;
        }
        return if (found.binary) tree_module.BINARY_PROBE_BYTES else found.data.len;
    }
};

/// The task of `src` when the scan loop would parse it; null: a skip, or an `ast` grammar
/// with no compiled query yet (the loop compiles and parses it itself).
fn plan_task(src: scout_query.Source, index: usize, filter: ScanPlanFilter) ?ScanTask {
    if (src.kind != .file) return null;
    if (src.data.len == 0 or !filter.has_path(src.path)) return null;
    const lang_info = universal.language_for_path(src.path);
    if (filter.prefilter.active() and !filter.prefilter.matches(src.data)) {
        return null;
    }
    const builtin = lang_info.builtin orelse return null;
    if (filter.entity == .imports and !universal.has_possible_imports(
        builtin,
        src.data,
        filter.import_cfg,
    )) {
        return null;
    }
    if (filter.entity == .pairs and !lang_info.is_zon and
        builtin != .json and builtin != .yaml and builtin != .toml)
    {
        return null;
    }
    var compiled: ?ast_query.CompiledQuery = null;
    if (filter.entity == .ast) {
        if (filter.compile_failed.contains(builtin)) return null;
        compiled = filter.compiled_ast.get(builtin) orelse return null;
    }
    return .{ .index = index, .builtin = builtin, .lang_info = lang_info, .compiled = compiled };
}

/// Workers for one scan: one with no syntax finder, whose `defs` may not be thread-safe.
fn scan_worker_count(source: Finder, wanted: ?u32) u32 {
    if (!TreeFinder.is_tree_finder(source)) return 1;
    if (wanted) |count| return @max(1, @min(count, SCAN_THREADS_MAX));
    const cpu_count: usize = std.Thread.getCpuCount() catch 4;
    return @intCast(@max(1, @min(cpu_count, SCAN_THREADS_MAX)));
}

/// A window of the next files the scan loop parses, scanned ahead by bounded workers. The
/// loop stays the only owner of counts, limits, stops and row order: it takes each file's
/// items in source order and scans a file itself when no worker has its items.
pub const ScanPrefetch = struct {
    worker_count: u32,
    tasks: [SCAN_WINDOW_FILES_MAX]ScanTask = undefined,
    /// Indices into `tasks`/`slots`, sorted largest-file-first (LPT) so giant files start first.
    work_order: [SCAN_WINDOW_FILES_MAX]u16 = undefined,
    slots: [SCAN_WINDOW_FILES_MAX]Slot = undefined,
    task_count: u32 = 0,
    /// Tasks the loop has passed; the window is drained at `task_count`.
    taken: u32 = 0,
    next: std.atomic.Value(u32) = .init(0),
    /// One per worker; the items of a window live there until the next plan.
    arenas: [SCAN_THREADS_MAX]std.heap.ArenaAllocator,
    parsers: [SCAN_THREADS_MAX]universal.ReusedParser = @splat(.{}),
    /// The scan loop's own parser; used only while no worker runs.
    main_parser: universal.ReusedParser = .{},

    const Slot = struct {
        ready: bool,
        result: FileScan,
        complete: bool = true,
        pre_dropped: u32 = 0,
    };

    pub fn init(worker_count: u32) ScanPrefetch {
        assert(worker_count >= 1 and worker_count <= SCAN_THREADS_MAX);
        return .{ .worker_count = worker_count, .arenas = @splat(.init(std.heap.smp_allocator)) };
    }

    pub fn deinit(prefetch: *ScanPrefetch) void {
        for (&prefetch.arenas) |*arena| arena.deinit();
        for (&prefetch.parsers) |*parser| parser.deinit();
        prefetch.main_parser.deinit();
        prefetch.* = undefined;
    }

    fn inline_parser(prefetch: *ScanPrefetch) *universal.ReusedParser {
        return &prefetch.main_parser;
    }

    fn drained(prefetch: *const ScanPrefetch) bool {
        return prefetch.taken == prefetch.task_count;
    }

    /// Drops the results that the loop did not take: the content that they point into goes away.
    fn discard(prefetch: *ScanPrefetch) void {
        prefetch.taken = prefetch.task_count;
        assert(prefetch.drained());
    }

    /// The slot of source `index`; null: the window does not hold it.
    fn take(prefetch: *ScanPrefetch, index: usize) ?Slot {
        while (prefetch.taken < prefetch.task_count) {
            const at = prefetch.taken;
            if (prefetch.tasks[at].index > index) return null;
            prefetch.taken += 1;
            if (prefetch.tasks[at].index == index) return prefetch.slots[at];
        }
        return null;
    }

    /// A new window from `first` on, at most `parses_left` files; empty with one worker
    /// or fewer than two files. Frees the items of the last window: take them first.
    fn plan(
        prefetch: *ScanPrefetch,
        sources: []const scout_query.Source,
        filter: ScanPlanFilter,
        first: ScanTask,
        parses_left: usize,
    ) void {
        assert(prefetch.drained());
        for (&prefetch.arenas) |*arena| _ = arena.reset(.retain_capacity);
        prefetch.task_count = 0;
        prefetch.taken = 0;
        if (prefetch.worker_count <= 1) return;
        const window: usize = @min(SCAN_WINDOW_FILES_MAX, parses_left);
        if (window < 2) return;
        prefetch.tasks[0] = first;
        prefetch.task_count = 1;
        var examined: u32 = 0;
        var index = first.index + 1;
        while (index < sources.len and prefetch.task_count < window and
            examined < SCAN_PLAN_SOURCES_MAX) : ({
            index += 1;
            examined += 1;
        }) {
            const task = plan_task(sources[index], index, filter) orelse continue;
            prefetch.tasks[prefetch.task_count] = task;
            prefetch.task_count += 1;
        }
        if (prefetch.task_count < 2) prefetch.task_count = 0;
        for (0..prefetch.task_count) |i| {
            prefetch.slots[i] = .{ .ready = false, .result = .failed };
            prefetch.work_order[i] = @intCast(i);
        }
        if (prefetch.task_count >= 2) {
            const LptCtx = struct {
                tasks: []const ScanTask,
                sources: []const scout_query.Source,
                fn less(ctx: @This(), a: u16, b: u16) bool {
                    return ctx.sources[ctx.tasks[a].index].data.len >
                        ctx.sources[ctx.tasks[b].index].data.len;
                }
            };
            std.mem.sort(
                u16,
                prefetch.work_order[0..prefetch.task_count],
                LptCtx{ .tasks = prefetch.tasks[0..prefetch.task_count], .sources = sources },
                LptCtx.less,
            );
        }
    }

    /// Scans the window with the workers and waits for all of them.
    fn run(
        prefetch: *ScanPrefetch,
        io: std.Io,
        context: *const FileScanContext,
        sources: []const scout_query.Source,
    ) std.Io.Cancelable!void {
        if (prefetch.task_count == 0) return;
        prefetch.next.store(0, .monotonic);
        const count = @min(prefetch.worker_count, prefetch.task_count);
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        for (0..count) |worker| {
            group.async(io, work, .{ prefetch, context, sources, @as(u32, @intCast(worker)) });
        }
        try group.await(io);
    }

    fn work(
        prefetch: *ScanPrefetch,
        context: *const FileScanContext,
        sources: []const scout_query.Source,
        worker: u32,
    ) void {
        const arena = prefetch.arenas[worker].allocator();
        const parser = &prefetch.parsers[worker];
        // Each pass claims one task, so the loop ends within `task_count` passes.
        while (true) {
            const at = prefetch.next.fetchAdd(1, .monotonic);
            if (at >= prefetch.task_count) return;
            // A stop leaves the rest not ready; the loop sees the stop first.
            context.stop.check() catch return;
            const slot_idx = prefetch.work_order[at];
            const task = prefetch.tasks[slot_idx];
            const result = scan_file(context, arena, parser, sources[task.index], task) catch |err|
                switch (err) {
                    // The loop scans this file itself and meets the error there.
                    error.OutOfMemory => continue,
                };
            prefetch.slots[slot_idx] = .{
                .ready = true,
                .result = result.scan,
                .complete = result.complete,
                .pre_dropped = result.pre_dropped,
            };
        }
    }
};

fn scan_entity(
    scout: *Scout,
    arena: Allocator,
    cache: *ScanCache,
    entity: RepoEntity,
    sources: []const scout_query.Source,
    obj: std.json.ObjectMap,
    glob_pat: []const u8,
    lang_filter: []const u8,
    prefilter: LiteralPrefilter,
    start_file_index: usize,
    prefilter_where: bool,
    issues: *std.ArrayList(Issue),
    opts: RunOptions,
) Allocator.Error!ScanResult {
    var rows: std.ArrayList(Row) = .empty;
    var files_scanned: usize = 0;
    var files_parsed: usize = 0;
    var files_skipped_prefilter: usize = 0;
    var fallback_files: usize = 0;
    var syntax_files: usize = 0;
    var fallback_notes: std.ArrayList([]const u8) = .empty;
    const GrepCandidate = struct { path: []const u8, data: []const u8 };
    const FALLBACK_GREP_CANDIDATES_MAX: usize = 64;
    var grep_candidates: std.ArrayList(GrepCandidate) = .empty;
    const parses_max = effective_repo_parses_max(scout, obj, opts);
    const scan_rows_max = effective_scan_rows_max(obj, opts);
    const view: FilesView = if (entity == .files) .of(obj) else .{};
    const where_prefilter: ?JsonValue = if (prefilter_where) obj.get("where") else null;
    const path_prefix: []const u8 = if (where_prefilter) |wv|
        extract_where_path_prefix(wv)
    else
        "";
    const need_lines = if (entity == .files) query_needs_lines(obj) else false;
    const need_tree_size = if (entity == .files and view.wide)
        query_needs_tree_size(obj)
    else
        false;
    var unread: std.ArrayList([]const u8) = .empty;
    var refused: std.ArrayList([]const u8) = .empty;
    var truncated_files: std.ArrayList([]const u8) = .empty;
    var truncated_count: usize = 0;
    var tree_budget: TreeBudget = .{};
    // For `from="ast"`, extract match, inside, not_inside, and match literals upfront.
    var ast_match_src: []const u8 = "";
    var ast_inside: []const []const u8 = &.{};
    var ast_not_inside: []const []const u8 = &.{};
    var all_literals: std.ArrayList([]const u8) = .empty;
    try all_literals.appendSlice(arena, prefilter.all);
    if (entity == .ast) {
        const ast_next =
            "db{from=\"ast\", path=\".\", match=\"(function_declaration) @fn\"}";
        const has_match = obj.get("match") != null;
        const match_key: []const u8 = if (has_match) "match" else "pattern";
        if (obj.get("match") orelse obj.get("pattern")) |mv| {
            if (mv != .string or mv.string.len == 0) {
                const msg = try std.fmt.allocPrint(
                    arena,
                    "\"{s}\" must be a nonempty string",
                    .{match_key},
                );
                return .{
                    .fatal_error = try format_error_prompt(arena, msg, ast_next),
                };
            }
            ast_match_src = mv.string;
        } else if (try synthesize_ast_match_from_where(arena, obj.get("where"))) |synth| {
            ast_match_src = synth;
        } else {
            return .{
                .fatal_error = try format_error_prompt(
                    arena,
                    "from=\"ast\" requires \"match\" S-expression (or where={kind=\"<node>\"})",
                    ast_next,
                ),
            };
        }
        ast_inside = try parse_string_list(arena, obj.get("inside"));
        ast_not_inside = try parse_string_list(arena, obj.get("not_inside"));
        const match_lits = try ast_query.extract_literals(arena, ast_match_src);
        try all_literals.appendSlice(arena, match_lits);
    }
    const scan_prefilter: LiteralPrefilter = .{
        .all = all_literals.items,
        .icase_all = prefilter.icase_all,
        .any_groups = prefilter.any_groups,
        .icase_any_groups = prefilter.icase_any_groups,
    };

    // Cache compiled AST queries per built-in grammar during this scan.
    var compiled_ast: std.hash_map.Auto(grammars.Builtin, ast_query.CompiledQuery) = .empty;
    defer {
        var it = compiled_ast.valueIterator();
        while (it.next()) |cq| cq.deinit();
    }
    var compile_failed_langs: std.hash_map.Auto(grammars.Builtin, void) = .empty;
    const parse_deadline_ms = effective_parse_deadline_ms(obj, opts);
    const parse_stop: Stop = blk: {
        const limit_ms = opts.deadline_ms orelse break :blk Stop.after_ms(
            scout.io,
            opts.stop,
            parse_deadline_ms,
        );
        const now_ms = std.Io.Timestamp.now(scout.io, .awake).toMilliseconds();
        const remaining = limit_ms -| now_ms;
        if (remaining <= 0) {
            break :blk .{
                .io = scout.io,
                .flag = opts.stop,
                .deadline = .fromNow(scout.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
            };
        }
        break :blk Stop.after_ms(
            scout.io,
            opts.stop,
            @min(parse_deadline_ms, @as(u64, @intCast(remaining))),
        );
    };
    var scan_name_filter: universal.NameFilter = switch (entity) {
        .symbols, .refs => .{
            .names = try extract_exact_column_filter(arena, where_prefilter, "name"),
        },
        .calls => .{
            .names = try extract_exact_column_filter(arena, where_prefilter, "callee"),
            .prefixes = try extract_prefix_column_filter(arena, where_prefilter, "callee"),
            .receivers = try extract_exact_column_filter(arena, where_prefilter, "receiver"),
            .receiver_prefixes = try extract_prefix_column_filter(arena, where_prefilter, "receiver"),
            .leaves = try extract_exact_column_filter(arena, where_prefilter, "leaf"),
        },
        else => .{},
    };
    var name_filter_set: std.hash_map.String(void) = .empty;
    if (scan_name_filter.names.len >= 8) {
        try name_filter_set.ensureTotalCapacity(arena, @intCast(scan_name_filter.names.len));
        for (scan_name_filter.names) |nm| name_filter_set.putAssumeCapacity(nm, {});
        scan_name_filter.name_set = &name_filter_set;
    }
    var leaf_filter_set: std.hash_map.String(void) = .empty;
    if (scan_name_filter.leaves.len >= 8) {
        try leaf_filter_set.ensureTotalCapacity(arena, @intCast(scan_name_filter.leaves.len));
        for (scan_name_filter.leaves) |lf| leaf_filter_set.putAssumeCapacity(lf, {});
        scan_name_filter.leaf_set = &leaf_filter_set;
    }
    var scan_import_cfg: ?import_config.ImportConfig = if (entity == .symbols or
        entity == .imports or
        entity == .refs or
        entity == .calls)
        try import_config.ImportConfig.load(scout.io, arena, scout.access_tree(), null)
    else
        null;
    const scan_import_cfg_ptr: ?*const import_config.ImportConfig = if (scan_import_cfg) |*c|
        c
    else
        null;
    const scan_code_ir = if (is_code_ir_entity(entity))
        try code_ir_plan(scout, arena, scan_import_cfg_ptr)
    else
        null;
    const zone_want: ZoneWant = .of(entity, where_prefilter);
    var stream_distinct_opt = StreamDistinct.maybe_init(entity, obj);
    const pure_zone_count = is_code_ir_entity(entity) and
        where_prefilter == null and
        !scan_name_filter.active() and
        !scan_prefilter.active() and
        stream_distinct_opt != null and
        stream_distinct_opt.?.is_pure_zone_count();
    const needs_content = if (pure_zone_count) false else query_needs_source_content(entity, obj);
    const is_aggregate_query = obj.get("group") != null or obj.get("agg") != null;
    const compiled_where = try CompiledWhere.compile(arena, entity, where_prefilter);
    const pushdown: CodeIrPushdown = if (scan_code_ir != null) try code_ir_pushdown_of(
        arena,
        entity,
        compiled_where,
        is_aggregate_query,
        ast_inside.len > 0 or ast_not_inside.len > 0,
    ) else .{};
    const file_context: FileScanContext = .{
        .scout = scout,
        .entity = entity,
        .ast_inside = ast_inside,
        .ast_not_inside = ast_not_inside,
        .name_filter = scan_name_filter,
        .stop = parse_stop,
        .import_cfg = scan_import_cfg_ptr,
        .code_ir = scan_code_ir,
        .zone_want = zone_want,
        .pure_zone_count = pure_zone_count,
        .pushdown = pushdown,
    };
    var prefetch: ScanPrefetch = .init(scan_worker_count(scout.finder, opts.scan_workers));
    defer prefetch.deinit();
    var gate: RowGate = .{
        .where = where_prefilter,
        .compiled_where = compiled_where,
        .drop_immediately = is_aggregate_query,
        .stream_distinct = if (stream_distinct_opt != null) &stream_distinct_opt.? else null,
    };
    var scratch_row: Row = .empty;
    var modules: LazyModules = .{ .tree = scout.access_tree() };
    const plan_filter: ScanPlanFilter = .{
        .entity = entity,
        .glob_pat = glob_pat,
        .lang_filter = lang_filter,
        .where_path = if (entity == .files) null else where_prefilter,
        .name_filter = scan_name_filter,
        .prefilter = scan_prefilter,
        .compiled_ast = &compiled_ast,
        .compile_failed = &compile_failed_langs,
        .import_cfg = scan_import_cfg_ptr,
        .needs_content = needs_content,
    };
    const no_content = cache.zero_read_warm and prescan_mask_of(entity) != 0;
    var late: LateFiles = .init(scout.effective_bounds());
    defer late.deinit();
    // The rows of one file, before the filters: only the rows that pass are copied out.
    var file_arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer file_arena.deinit();

    for (sources, 0..) |listed, idx| {
        if (idx < start_file_index) continue;
        var src = listed;
        if (src.kind != .file and !view.wide) continue;
        if (gate.stream_distinct) |sd| {
            sd.current_file_counted = false;
            sd.current_file_idx = @intCast(idx);
        }
        parse_stop.check() catch |err| switch (err) {
            error.Canceled => return .{ .fatal_error = "query: interrupted" },
            error.Timeout => {
                if (opts.deadline_ms) |limit_ms| {
                    if (std.Io.Timestamp.now(scout.io, .awake).toMilliseconds() > limit_ms) {
                        return .{ .fatal_error = "query: deadline exceeded" };
                    }
                }
                const cut: ScanResult = .{
                    .partial = .deadline,
                    .next_file_index = idx,
                    .files_unread = unread.items.len + plan_filter.count_files(sources[idx..]),
                    .files_scanned = files_scanned,
                    .files_parsed = files_parsed,
                    .files_skipped_prefilter = files_skipped_prefilter,
                    .fallback_files = fallback_files,
                    .coverage = compute_coverage(syntax_files, fallback_files),
                    .fallback_notes = fallback_notes.items,
                };
                return cut.stopped(arena, &gate, &rows);
            },
        };

        scout.io.checkCancel() catch {
            const cut: ScanResult = .{
                .partial = .deadline,
                .next_file_index = idx,
                .files_unread = unread.items.len + plan_filter.count_files(sources[idx..]),
                .files_scanned = files_scanned,
                .files_parsed = files_parsed,
                .files_skipped_prefilter = files_skipped_prefilter,
                .fallback_files = fallback_files,
                .coverage = compute_coverage(syntax_files, fallback_files),
                .fallback_notes = fallback_notes.items,
            };
            return cut.stopped(arena, &gate, &rows);
        };

        const stream_active = gate.stream_distinct != null and !gate.stream_distinct.?.aborted;
        const limit_hit = if (stream_active)
            gate.stream_distinct.?.buckets.count() >= STREAM_GROUPS_MAX or
                gate.stream_distinct.?.matched_rows + gate.dropped >= SCAN_ROWS_STREAM_MAX
        else
            rows.items.len >= scan_rows_max or
                rows.items.len + gate.dropped >= @max(scan_rows_max * 2, SCAN_ROWS_AGG_MAX);
        if (limit_hit) {
            const cut: ScanResult = .{
                .partial = .scan_rows_max,
                .next_file_index = idx,
                .files_unread = unread.items.len + plan_filter.count_files(sources[idx..]),
                .files_scanned = files_scanned,
                .files_parsed = files_parsed,
                .files_skipped_prefilter = files_skipped_prefilter,
                .fallback_files = fallback_files,
                .coverage = compute_coverage(syntax_files, fallback_files),
                .fallback_notes = fallback_notes.items,
            };
            return cut.stopped(arena, &gate, &rows);
        }

        if (glob_pat.len > 0 and !glob_match_rooted(glob_pat, src.root, src.path)) continue;
        if (entity != .files and !path_passes_where(where_prefilter, src.path)) {
            files_skipped_prefilter += 1;
            continue;
        }

        const lang_info = universal.language_for_path(src.path);
        if (lang_filter.len > 0 and !lang_matches(lang_info, lang_filter)) continue;
        if (entity == .files) {
            if (src.kind == .directory) {
                // The root is the scope, not a row; a folder holds no text to match.
                if (std.mem.eql(u8, src.path, src.root) or all_literals.items.len > 0) continue;
                if (try maybe_folder_row(
                    scout,
                    arena,
                    src.root,
                    src.path,
                    false,
                    where_prefilter,
                    need_tree_size,
                    &tree_budget,
                )) |row| {
                    try rows.append(arena, row);
                }
                continue;
            }
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = src.path });
            try r.put(arena, "lang", .{ .string = lang_info.id });
            try r.put(arena, "bytes", .null);
            try r.put(arena, "lines", .null);
            try r.put(arena, "ext", .{ .string = grammars.extension_of(src.path) });
            try r.put(arena, "frecency", .{ .int = 0 });
            try r.put(arena, "mtime", .null);
            if (view.wide) {
                try put_wide_cells(
                    arena,
                    &r,
                    .file,
                    false,
                    .null,
                    path_depth(src.root, src.path),
                );
            }
            if (where_prefilter) |wv| {
                if (try eval_where_partial(arena, r, wv, .{
                    .bytes = true,
                    .lines = true,
                    .mtime = true,
                }) == .no) {
                    files_skipped_prefilter += 1;
                    continue;
                }
            }

            if (scan_prefilter.active() and LateFiles.is_late(src, false)) {
                src = try late.open(scout, arena, sources, idx, plan_filter, false, &prefetch);
            }
            if (scan_prefilter.active() and (src.source_limit or src.refused)) {
                files_scanned += 1;
                const names = if (src.refused) &refused else &unread;
                try names.append(arena, src.path);
                continue;
            }
            if (scan_prefilter.active() and !scan_prefilter.matches(src.data)) {
                files_scanned += 1;
                files_skipped_prefilter += 1;
                continue;
            }

            const stat = stat_path(scout, src.path);
            try r.put(arena, "mtime", if (stat) |st| .{ .int = st.mtime_s } else .null);
            if (stat) |st| {
                try r.put(arena, "bytes", .{
                    .int = @intCast(@min(st.bytes, std.math.maxInt(i64))),
                });
            } else if (src.measured) {
                try r.put(arena, "bytes", .{ .int = @intCast(src.data.len) });
            }
            if (where_prefilter) |wv| {
                if (try eval_where_partial(arena, r, wv, .{
                    .bytes = stat == null and !src.measured,
                    .lines = true,
                }) == .no) {
                    files_skipped_prefilter += 1;
                    continue;
                }
            }

            files_scanned += 1;
            // Measure file bytes/lines only when `lines` is needed or `stat` was unavailable.
            if (src.measured) {
                try r.put(arena, "bytes", .{ .int = @intCast(src.data.len) });
                try r.put(arena, "lines", .{ .int = @intCast(count_lines(src.data)) });
            } else if (need_lines or stat == null) {
                const size = try measure_file(scout, arena, src.path);
                try r.put(arena, "bytes", .{
                    .int = @intCast(@min(size.bytes, std.math.maxInt(i64))),
                });
                try r.put(arena, "lines", .{
                    .int = @intCast(@min(size.lines, std.math.maxInt(i64))),
                });
            } else {
                try r.put(arena, "lines", .null);
            }
            try rows.append(arena, r);
            continue;
        }

        const is_late = LateFiles.is_late(src, no_content);
        if (is_late) {
            _ = file_arena.reset(.retain_capacity);
            const stored: ?FileScanOut = stored: {
                if (scan_prefilter.active() and !no_content) break :stored null;
                if (cache.batch_scans.get(ScanCache.BatchKey.make(entity, src.path))) |hit| {
                    if (!scan_name_filter.active() or
                        (entity != .calls and entity != .refs) or
                        hit.complete)
                    {
                        break :stored .{
                            .scan = try filter_cached_scan(
                                file_arena.allocator(),
                                hit.scan,
                                scan_name_filter,
                            ),
                            .complete = hit.complete,
                        };
                    }
                }
                if (scan_prefilter.active()) break :stored null;
                break :stored try LateFiles.stored(
                    scout,
                    file_arena.allocator(),
                    entity,
                    src,
                    scan_name_filter,
                    scan_code_ir,
                    needs_content,
                    zone_want,
                    pure_zone_count,
                    file_context.pushdown,
                );
            };
            if (stored) |held| if (files_parsed < parses_max) {
                files_scanned += 1;
                files_parsed += 1;
                syntax_files += 1;
                if (!held.complete) {
                    truncated_count += 1;
                    if (truncated_files.items.len < 16) try truncated_files.append(arena, src.path);
                }
                gate.dropped += held.pre_dropped;
                note_pre_dropped(scout, held.pre_dropped);
                try append_scan_rows(arena, &rows, &scratch_row, &gate, held.scan, &modules, true);
                continue;
            };
            src = try late.open(scout, arena, sources, idx, plan_filter, no_content, &prefetch);
        }
        // The content of a late file and its rows end with its batch: the kept rows are copies.
        const work = if (is_late) file_arena.allocator() else arena;
        if (src.data.len == 0) {
            if (src.source_limit and entity != .files) {
                try unread.append(arena, src.path);
            }
            if (src.refused) try refused.append(arena, src.path);
            files_scanned += 1;
            continue;
        }
        // Fast literal pre-filter before tree-sitter parsing!
        if (scan_prefilter.active() and !scan_prefilter.matches(src.data)) {
            files_scanned += 1;
            files_skipped_prefilter += 1;
            continue;
        }

        // Bounded parse budget check (before counting this unprocessed file as scanned)
        if (files_parsed >= parses_max) {
            const cut: ScanResult = .{
                .partial = .parses_max,
                .next_file_index = idx,
                .files_unread = unread.items.len + plan_filter.count_files(sources[idx..]),
                .files_scanned = files_scanned,
                .files_parsed = files_parsed,
                .files_skipped_prefilter = files_skipped_prefilter,
                .fallback_files = fallback_files,
                .coverage = compute_coverage(syntax_files, fallback_files),
                .fallback_notes = fallback_notes.items,
            };
            return cut.stopped(arena, &gate, &rows);
        }

        files_scanned += 1;

        // Markdown entities don't require a tree-sitter parse
        if (entity == .headings or entity == .code_blocks or entity == .links) {
            if (lang_info.builtin != .markdown) continue;
            files_parsed += 1;
            syntax_files += 1;
            const text = if (is_late) try arena.dupe(u8, src.data) else src.data;
            const md = try universal.extract_markdown(arena, src.path, text);
            switch (entity) {
                .headings => for (md.headings) |h| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = h.path });
                    try r.put(arena, "line", .{ .int = h.line });
                    try r.put(arena, "level", .{ .int = h.level });
                    try r.put(arena, "text", .{ .string = h.text });
                    try r.put(arena, "parent", .{ .string = h.parent });
                    try rows.append(arena, r);
                },
                .code_blocks => for (md.code_blocks) |cb| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = cb.path });
                    try r.put(arena, "line", .{ .int = cb.line });
                    try r.put(arena, "end_line", .{ .int = cb.end_line });
                    try r.put(arena, "lang", .{ .string = cb.lang });
                    try r.put(arena, "text", .{ .string = cb.text });
                    try r.put(arena, "heading", .{ .string = cb.heading });
                    try rows.append(arena, r);
                },
                .links => for (md.links) |l| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = l.path });
                    try r.put(arena, "line", .{ .int = l.line });
                    try r.put(arena, "text", .{ .string = l.text });
                    try r.put(arena, "target", .{ .string = l.target });
                    try r.put(arena, "heading", .{ .string = l.heading });
                    try rows.append(arena, r);
                },
                else => unreachable,
            }
            continue;
        }

        // `symbols` uses parallel ScanPrefetch for built-in TreeFinder grammars; non-builtin or
        // custom finders stay on the finder + line/grep fallback path.
        if (entity == .symbols and (!TreeFinder.is_tree_finder(scout.finder) or lang_info.builtin == null)) {
            const approx_lang = if (scan_code_ir) |plan|
                code_ir.lower_approx.lang_of(plan.import_cfg, src.path)
            else
                "";
            if (lang_info.builtin == null and lang_info.id.len == 0 and approx_lang.len == 0 and
                glob_pat.len == 0 and sources.len > 1 and is_non_code_fallback_file(src.path))
            {
                continue;
            }
            files_parsed += 1;
            var used_syntax = false;
            var finder_defs: []const Finder.Def = &.{};
            if (try scout.finder.defs_with_metadata(work, src.path, src.data)) |defs| {
                if (scout.finder.parses(src.path, src.data)) {
                    used_syntax = true;
                    syntax_files += 1;
                }
                finder_defs = defs;
            }
            // A finder with its own grammar parsed a language that has no test block form.
            const blocks: TestBlocks = if (used_syntax and lang_info.builtin == null)
                .{ .known = true, .ranges = &.{} }
            else
                .unknown;
            if (!used_syntax) {
                if (scan_code_ir) |plan| {
                    if (try code_ir_approx_scan(
                        scout,
                        work,
                        plan,
                        .symbols,
                        src,
                        scan_name_filter,
                        zone_want,
                        pure_zone_count,
                    )) |approx| {
                        fallback_files += 1;
                        if (!approx.complete) {
                            truncated_count += 1;
                            if (truncated_files.items.len < 16) {
                                try truncated_files.append(arena, src.path);
                            }
                        }
                        try record_fallback_note(
                            arena,
                            scout.finder,
                            &fallback_notes,
                            src.path,
                            "approximate fallback (no tree-sitter grammar)",
                        );
                        if (approx.scan == .zone_count) {
                            try append_scan_rows(
                                arena,
                                &rows,
                                &scratch_row,
                                &gate,
                                approx.scan,
                                &modules,
                                is_late,
                            );
                            continue;
                        }
                        const approx_syms = approx.scan.symbols;
                        const merged = if (finder_defs.len > 0)
                            try universal.merge_symbol_rows_by_line(
                                work,
                                approx_syms,
                                try universal.extract_symbols(
                                    work,
                                    src.path,
                                    src.data,
                                    finder_defs,
                                    .unknown,
                                ),
                            )
                        else
                            approx_syms;
                        if (scan_name_filter.active() and
                            grep_candidates.items.len < FALLBACK_GREP_CANDIDATES_MAX and
                            !symbol_rows_match_filter(merged, scan_name_filter))
                        {
                            const text = if (is_late) try arena.dupe(u8, src.data) else src.data;
                            try grep_candidates.append(arena, .{ .path = src.path, .data = text });
                        }
                        var symbol_rows: std.ArrayList(Row) = .empty;
                        try append_symbol_rows(work, &symbol_rows, merged);
                        for (symbol_rows.items) |*r| {
                            try keep_row(arena, &rows, r, &gate, is_late);
                        }
                        continue;
                    }
                }
            }
            const syms: []const universal.SymbolRow = if (used_syntax)
                try universal.extract_symbols(work, src.path, src.data, finder_defs, blocks)
            else blk: {
                fallback_files += 1;
                const fb_syms = try universal.fallback_extract_symbols(work, src.path, src.data);
                const merged = if (finder_defs.len > 0)
                    try universal.merge_symbol_rows_by_line(
                        work,
                        fb_syms,
                        try universal.extract_symbols(
                            work,
                            src.path,
                            src.data,
                            finder_defs,
                            .unknown,
                        ),
                    )
                else
                    fb_syms;
                if (scan_name_filter.active() and
                    lang_info.id.len > 0 and
                    grep_candidates.items.len < FALLBACK_GREP_CANDIDATES_MAX and
                    !symbol_rows_match_filter(merged, scan_name_filter))
                {
                    const text = if (is_late) try arena.dupe(u8, src.data) else src.data;
                    try grep_candidates.append(arena, .{ .path = src.path, .data = text });
                }
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "line/text fallback (no tree-sitter grammar)",
                );
                break :blk merged;
            };
            var symbol_rows: std.ArrayList(Row) = .empty;
            try append_symbol_rows(work, &symbol_rows, syms);
            for (symbol_rows.items) |*r| try keep_row(arena, &rows, r, &gate, is_late);
            continue;
        }

        const builtin = lang_info.builtin orelse {
            // Grammar-less or uninstalled-grammar fallback (never fail).
            if (entity == .calls or entity == .strings or entity == .comments or
                entity == .imports or entity == .refs)
            {
                const approx_lang = if (scan_code_ir) |plan|
                    code_ir.lower_approx.lang_of(plan.import_cfg, src.path)
                else
                    "";
                if ((entity == .calls or entity == .imports or entity == .refs) and
                    lang_info.id.len == 0 and approx_lang.len == 0 and
                    glob_pat.len == 0 and sources.len > 1 and
                    is_non_code_fallback_file(src.path))
                {
                    continue;
                }
                if (scan_code_ir) |plan| {
                    if (try code_ir_approx_scan(
                        scout,
                        work,
                        plan,
                        entity,
                        src,
                        scan_name_filter,
                        zone_want,
                        pure_zone_count,
                    )) |approx| {
                        fallback_files += 1;
                        if (!approx.complete) {
                            truncated_count += 1;
                            if (truncated_files.items.len < 16) {
                                try truncated_files.append(arena, src.path);
                            }
                        }
                        try record_fallback_note(
                            arena,
                            scout.finder,
                            &fallback_notes,
                            src.path,
                            "approximate fallback (no tree-sitter grammar)",
                        );
                        const filtered_scan = try filter_cached_scan(
                            work,
                            approx.scan,
                            scan_name_filter,
                        );
                        try append_scan_rows(
                            arena,
                            &rows,
                            &scratch_row,
                            &gate,
                            filtered_scan,
                            &modules,
                            is_late,
                        );
                        continue;
                    }
                }
                fallback_files += 1;
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "line/text fallback (no tree-sitter grammar)",
                );
                var fb_rows: std.ArrayList(Row) = .empty;
                try append_fallback_rows(
                    work,
                    entity,
                    src.path,
                    src.data,
                    scan_name_filter,
                    &modules,
                    scan_import_cfg_ptr,
                    &fb_rows,
                );
                for (fb_rows.items) |*r| try keep_row(arena, &rows, r, &gate, is_late);
            } else if (entity == .ast or entity == .pairs) {
                fallback_files += 1;
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "no tree-sitter grammar (skipped)",
                );
            }
            continue;
        };

        // Skip Tree-sitter parse for `imports` when source has no import token for this language.
        if (entity == .imports and !universal.has_possible_imports(
            builtin,
            src.data,
            scan_import_cfg_ptr,
        )) {
            if (dep_graph.is_code_path(src.path) and
                !universal.has_import_rule(builtin, scan_import_cfg_ptr))
            {
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "no import extraction for grammar",
                );
            }
            syntax_files += 1;
            files_skipped_prefilter += 1;
            continue;
        }

        // `pairs` only applies to JSON, YAML, TOML, ZON
        if (entity == .pairs and !lang_info.is_zon and
            builtin != .json and builtin != .yaml and builtin != .toml)
        {
            continue;
        }
        // For `ast`, compile the query for this language before parsing
        if (entity == .ast) {
            if (compile_failed_langs.contains(builtin)) continue;
            if (!compiled_ast.contains(builtin)) {
                const ts_lang = grammars.builtin_grammar(builtin).language;
                switch (try ast_query.compile(arena, ts_lang, ast_match_src)) {
                    .ok => |cq_val| {
                        var cq = cq_val;
                        errdefer cq.deinit();
                        try compiled_ast.put(arena, builtin, cq);
                    },
                    .failed => |fail| {
                        try compile_failed_langs.put(arena, builtin, {});
                        const msg = try std.fmt.allocPrint(
                            arena,
                            "[{s}] {s}",
                            .{ lang_info.id, fail.message },
                        );
                        try issues.append(arena, .{
                            .kind = .ast_query_error,
                            .message = msg,
                            .did_you_mean = fail.suggestions,
                        });
                        continue;
                    },
                }
            }
        }

        files_parsed += 1;
        const task: ScanTask = .{
            .index = idx,
            .builtin = builtin,
            .lang_info = lang_info,
            .compiled = if (entity == .ast) compiled_ast.get(builtin) else null,
        };
        const scanned_out: FileScanOut, const copy: bool = scanned: {
            const batch_cacheable = cache.in_batch and switch (entity) {
                .symbols, .calls, .imports, .refs, .strings, .comments => true,
                else => false,
            };
            const bkey = if (batch_cacheable)
                ScanCache.BatchKey.make(entity, src.path)
            else
                undefined;
            if (batch_cacheable) {
                if (cache.batch_scans.get(bkey)) |hit| {
                    if (!scan_name_filter.active() or
                        (entity != .calls and entity != .refs) or
                        hit.complete)
                    {
                        break :scanned .{
                            FileScanOut{
                                .scan = try filter_cached_scan(arena, hit.scan, scan_name_filter),
                                .complete = hit.complete,
                            },
                            false,
                        };
                    }
                }
            }
            const shares = batch_cacheable and !cache.frozen;
            const cache_arena = if (shares) arena else work;
            if (try ast_cache_lookup(
                scout,
                cache_arena,
                entity,
                src,
                scan_name_filter,
            )) |cached| {
                if (shares) {
                    try cache.batch_scans.put(arena, bkey, cached);
                }
                break :scanned .{
                    FileScanOut{
                        .scan = try filter_cached_scan(work, cached.scan, scan_name_filter),
                        .complete = cached.complete,
                    },
                    is_late and !shares,
                };
            }
            var found = prefetch.take(idx);
            if (found == null and prefetch.drained()) {
                const parses_left: usize = parses_max - (files_parsed - 1);
                const loaded = late.view(sources);
                prefetch.plan(loaded, plan_filter, task, parses_left);
                prefetch.run(scout.io, &file_context, loaded) catch |err| switch (err) {
                    error.Canceled => {
                        const cut: ScanResult = .{
                            .partial = .deadline,
                            .next_file_index = idx,
                            .files_unread = unread.items.len +
                                plan_filter.count_files(sources[idx..]),
                            .files_scanned = files_scanned,
                            .files_parsed = files_parsed - 1,
                            .files_skipped_prefilter = files_skipped_prefilter,
                            .fallback_files = fallback_files,
                            .coverage = compute_coverage(syntax_files, fallback_files),
                            .fallback_notes = fallback_notes.items,
                        };
                        return cut.stopped(arena, &gate, &rows);
                    },
                };
                found = prefetch.take(idx);
            }
            if (found) |held| {
                if (held.ready) break :scanned .{
                    FileScanOut{
                        .scan = held.result,
                        .complete = held.complete,
                        .pre_dropped = held.pre_dropped,
                    },
                    true,
                };
            }
            // Not in the window, or no worker reached it before a stop: parse it here.
            break :scanned .{
                try scan_file(&file_context, work, prefetch.inline_parser(), src, task),
                is_late,
            };
        };
        const scanned = scanned_out.scan;
        gate.dropped += scanned_out.pre_dropped;
        note_pre_dropped(scout, scanned_out.pre_dropped);
        if (!scanned_out.complete) {
            truncated_count += 1;
            if (truncated_files.items.len < 16) try truncated_files.append(arena, src.path);
        }
        if (scanned == .failed) {
            if (entity == .symbols) {
                fallback_files += 1;
                const fb_syms = try universal.fallback_extract_symbols(work, src.path, src.data);
                if (scan_name_filter.active() and
                    lang_info.id.len > 0 and
                    grep_candidates.items.len < FALLBACK_GREP_CANDIDATES_MAX)
                {
                    const text = if (is_late) try arena.dupe(u8, src.data) else src.data;
                    try grep_candidates.append(arena, .{ .path = src.path, .data = text });
                }
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "line/text fallback (tree-sitter parse failed)",
                );
                var fb_rows: std.ArrayList(Row) = .empty;
                try append_symbol_rows(work, &fb_rows, fb_syms);
                for (fb_rows.items) |*r| try keep_row(arena, &rows, r, &gate, is_late);
            } else if (entity == .calls or entity == .strings or entity == .comments or
                entity == .imports or entity == .refs)
            {
                fallback_files += 1;
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "line/text fallback (tree-sitter parse failed)",
                );
                var fb_rows: std.ArrayList(Row) = .empty;
                try append_fallback_rows(
                    work,
                    entity,
                    src.path,
                    src.data,
                    scan_name_filter,
                    &modules,
                    scan_import_cfg_ptr,
                    &fb_rows,
                );
                for (fb_rows.items) |*r| try keep_row(arena, &rows, r, &gate, is_late);
            } else if (entity == .ast or entity == .pairs) {
                fallback_files += 1;
                try record_fallback_note(
                    arena,
                    scout.finder,
                    &fallback_notes,
                    src.path,
                    "tree-sitter parse failed (skipped)",
                );
            }
            continue;
        }
        syntax_files += 1;
        try append_scan_rows(arena, &rows, &scratch_row, &gate, scanned, &modules, copy);
    }

    // Query-level text/grep fallback: only when a named symbols query found zero matching defs
    // across all scanned files, scan recognized grammar-less code files so calls are never lost
    // without polluting exact results or matching plain text files.
    const streamed_rows = if (gate.stream_distinct) |sd| sd.matched_rows else 0;
    if (entity == .symbols and
        scan_name_filter.active() and
        grep_candidates.items.len > 0 and
        streamed_rows == 0 and
        !rows_match_name_filter(rows.items, scan_name_filter))
    {
        const RankedHit = struct {
            path: []const u8,
            rows: []const universal.SymbolRow,
            tier: universal.GrepMatchTier,
        };
        var hits: std.ArrayList(RankedHit) = .empty;
        var best_tier: universal.GrepMatchTier = .none;
        for (grep_candidates.items) |cand| {
            const res = try universal.fallback_grep_symbols_ranked(
                arena,
                cand.path,
                cand.data,
                scan_name_filter,
            );
            if (res.rows.len == 0) continue;
            if (@backingInt(res.tier) > @backingInt(best_tier)) best_tier = res.tier;
            try hits.append(arena, .{ .path = cand.path, .rows = res.rows, .tier = res.tier });
        }
        for (hits.items) |hit| {
            if (hit.tier != best_tier) continue;
            var hit_rows: std.ArrayList(Row) = .empty;
            try append_symbol_rows(arena, &hit_rows, hit.rows);
            for (hit_rows.items) |*r| try keep_row(arena, &rows, r, &gate, false);
            try upsert_fallback_note(
                arena,
                scout.finder,
                &fallback_notes,
                hit.path,
                "text/grep fallback (no tree-sitter grammar; approximate matches)",
            );
        }
    }
    // If `ast` failed to compile for all languages and produced 0 rows, mark fatal.
    if (entity == .ast and rows.items.len == 0 and
        compile_failed_langs.count() > 0 and compiled_ast.count() == 0)
    {
        const iss: Issue = if (issues.items.len > 0)
            issues.items[issues.items.len - 1]
        else
            .{ .kind = .ast_query_error, .message = "AST query compile failed" };
        return .{
            .rows = &.{},
            .files_scanned = files_scanned,
            .files_parsed = files_parsed,
            .files_skipped_prefilter = files_skipped_prefilter,
            .fallback_files = fallback_files,
            .coverage = compute_coverage(syntax_files, fallback_files),
            .fallback_notes = fallback_notes.items,
            .fatal_error = try format_issue_error(arena, iss, "ast"),
        };
    }

    var partial: ?Partial = null;
    if (view.ignored and all_literals.items.len == 0) {
        try append_ignored_rows(
            scout,
            arena,
            sources,
            glob_pat,
            path_prefix,
            where_prefilter,
            need_tree_size,
            &tree_budget,
            &rows,
        );
    }
    if (tree_budget.cut or late.missed) partial = .walk;
    // The caller cannot read such a file either: the note names it, and the rest is complete.
    if (refused.items.len > 0) {
        try issues.append(arena, .{
            .kind = .files_unread,
            .message = try unread_message(arena, .refused, refused.items),
        });
    }
    if (unread.items.len > 0) {
        partial = .file_bytes_max;
        try issues.append(arena, .{
            .kind = .files_unread,
            .message = try unread_message(arena, .over_bound, unread.items),
        });
    }
    if (truncated_count > 0) {
        if (partial == null) partial = .file_rows_max;
        var msg_buf: std.Io.Writer.Allocating = .init(arena);
        const w = &msg_buf.writer;
        w.print(
            "per-file AST row/node limit truncated {d} file(s)",
            .{truncated_count},
        ) catch return error.OutOfMemory;
        if (truncated_files.items.len > 0) {
            w.writeAll(" (") catch return error.OutOfMemory;
            const show = @min(truncated_files.items.len, 4);
            for (truncated_files.items[0..show], 0..) |p, i| {
                if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
                w.writeAll(p) catch return error.OutOfMemory;
            }
            if (truncated_count > show) {
                w.print(", +{d} more", .{truncated_count - show}) catch return error.OutOfMemory;
            }
            w.writeAll(")") catch return error.OutOfMemory;
        }
        w.writeAll("; narrow with name= or path= for complete results") catch return error.OutOfMemory;
        try issues.append(arena, .{
            .kind = .files_unread,
            .message = msg_buf.written(),
        });
    }
    const pre_agg = gate.stream_distinct != null and !gate.stream_distinct.?.aborted;
    if (pre_agg) try gate.stream_distinct.?.emit_rows(arena, &rows);
    return .{
        .rows = rows.items,
        .partial = partial,
        .files_scanned = files_scanned,
        .files_parsed = files_parsed,
        .files_skipped_prefilter = files_skipped_prefilter,
        .files_unread = unread.items.len,
        .fallback_files = fallback_files,
        .coverage = compute_coverage(syntax_files, fallback_files),
        .fallback_notes = fallback_notes.items,
        .pre_aggregated = pre_agg,
        .where_filtered = !pre_agg and gate.where != null and gate.drop_immediately and
            !gate.where_issues_seen,
        .pre_agg_rows = if (pre_agg) gate.stream_distinct.?.matched_rows else 0,
        .pre_agg_files = if (pre_agg) gate.stream_distinct.?.matched_files else 0,
    };
}

fn compute_coverage(syntax_files: usize, fallback_files: usize) Coverage {
    if (fallback_files == 0) return .syntax;
    if (syntax_files > 0) return .mixed;
    return .fallback;
}

const FALLBACK_NOTES_MAX: usize = 8;

fn record_fallback_note(
    arena: Allocator,
    finder: Finder,
    notes: *std.ArrayList([]const u8),
    path: []const u8,
    reason: []const u8,
) Allocator.Error!void {
    if (notes.items.len >= FALLBACK_NOTES_MAX) return;
    const note = if (finder.missing_install(path)) |hint|
        try std.fmt.allocPrint(arena, "{s}: {s}; {s}", .{ path, reason, hint })
    else
        try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, reason });
    for (notes.items) |existing| {
        if (std.mem.eql(u8, existing, note)) return;
    }
    try notes.append(arena, note);
}
fn upsert_fallback_note(
    arena: Allocator,
    finder: Finder,
    notes: *std.ArrayList([]const u8),
    path: []const u8,
    reason: []const u8,
) Allocator.Error!void {
    const note = if (finder.missing_install(path)) |hint|
        try std.fmt.allocPrint(arena, "{s}: {s}; {s}", .{ path, reason, hint })
    else
        try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, reason });
    for (notes.items) |*existing| {
        if (std.mem.startsWith(u8, existing.*, path) and
            existing.*.len > path.len + 1 and
            existing.*[path.len] == ':' and
            existing.*[path.len + 1] == ' ')
        {
            existing.* = note;
            return;
        }
    }
    try notes.append(arena, note);
}

fn append_symbol_rows(
    arena: Allocator,
    rows: *std.ArrayList(Row),
    syms: []const universal.SymbolRow,
) Allocator.Error!void {
    for (syms) |s| {
        var r: Row = .empty;
        try r.put(arena, "path", .{ .string = s.path });
        try r.put(arena, "line", .{ .int = s.line });
        try r.put(arena, "end_line", .{ .int = s.end_line });
        try r.put(arena, "lines", .{ .int = @max(@as(i64, 1), s.end_line - s.line + 1) });
        try r.put(arena, "name", .{ .string = s.name });
        try r.put(arena, "kind", .{ .string = @tagName(s.kind) });
        try r.put(arena, "enclosing", .{ .string = s.enclosing });
        try r.put(arena, "signature", .{ .string = s.signature });
        try r.put(arena, "text", .{ .string = s.text });
        try r.put(arena, HIDDEN_BLOCK_KEY, block_cell(s.test_block));
        try rows.append(arena, r);
    }
}

fn append_fallback_rows(
    arena: Allocator,
    entity: RepoEntity,
    path: []const u8,
    data: []const u8,
    name_filter: universal.NameFilter,
    modules: *LazyModules,
    import_cfg: ?*const import_config.ImportConfig,
    rows: *std.ArrayList(Row),
) Allocator.Error!void {
    switch (entity) {
        .calls => for (try universal.fallback_extract_calls_with_config(
            arena,
            path,
            data,
            name_filter,
            import_cfg,
        )) |c| {
            const parts = split_callee_parts(c.callee);
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = c.path });
            try r.put(arena, "line", .{ .int = c.line });
            try r.put(arena, "callee", .{ .string = c.callee });
            try r.put(arena, "receiver", .{ .string = parts.receiver });
            try r.put(arena, "leaf", .{ .string = parts.leaf });
            try r.put(arena, "resolved_callee", .{ .string = if (c.resolved_callee.len > 0) c.resolved_callee else c.callee });
            try r.put(arena, "enclosing", .{ .string = c.enclosing });
            try r.put(arena, "enclosing_type", .{ .string = c.enclosing_type });
            try r.put(arena, "text", .{ .string = c.text });
            const import = try modules.file_of(arena, c.path, c.resolved_path);
            try r.put(arena, HIDDEN_PATH_KEY, .{ .string = import });
            try rows.append(arena, r);
        },
        .strings => for (try universal.fallback_extract_strings(arena, path, data)) |s| {
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = s.path });
            try r.put(arena, "line", .{ .int = s.line });
            try r.put(arena, "value", .{ .string = s.value });
            try r.put(arena, "enclosing", .{ .string = s.enclosing });
            try r.put(arena, "text", .{ .string = s.text });
            try rows.append(arena, r);
        },
        .comments => for (try universal.fallback_extract_comments(arena, path, data)) |c| {
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = c.path });
            try r.put(arena, "line", .{ .int = c.line });
            try r.put(arena, "text", .{ .string = c.text });
            try r.put(arena, "enclosing", .{ .string = c.enclosing });
            try r.put(arena, "kind", .{ .string = @tagName(c.kind) });
            try rows.append(arena, r);
        },
        .imports => for (try universal.fallback_extract_imports(arena, path, data)) |imp| {
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = imp.path });
            try r.put(arena, "line", .{ .int = imp.line });
            try r.put(arena, "target", .{ .string = imp.target });
            try r.put(arena, "alias", .{ .string = imp.alias });
            try r.put(arena, "text", .{ .string = imp.text });
            try rows.append(arena, r);
        },
        .refs => for (try universal.fallback_extract_refs_filtered(
            arena,
            path,
            data,
            name_filter,
        )) |rf| {
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = rf.path });
            try r.put(arena, "line", .{ .int = rf.line });
            try r.put(arena, "name", .{ .string = rf.name });
            try r.put(arena, "enclosing", .{ .string = rf.enclosing });
            try r.put(arena, "enclosing_type", .{ .string = rf.enclosing_type });
            try r.put(arena, "kind", .{ .string = @tagName(rf.kind) });
            try r.put(arena, "text", .{ .string = rf.text });
            try rows.append(arena, r);
        },
        else => {},
    }
}

// ---------------------------------------------------------------------------
// Declarative `where` / `having` evaluator
// ---------------------------------------------------------------------------

const RegexCache = std.StringHashMapUnmanaged(?*regex.Matcher);

fn eval_regex_match(
    arena: Allocator,
    text: []const u8,
    pat: []const u8,
    re_cache: ?*RegexCache,
) Allocator.Error!bool {
    if (re_cache) |cache| {
        const gop = try cache.getOrPut(arena, pat);
        if (!gop.found_existing) {
            const m = try arena.create(regex.Matcher);
            if (regex.Matcher.compile(arena, pat, .{ .hash_comments = false })) |compiled| {
                m.* = compiled;
                gop.value_ptr.* = m;
            } else |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => gop.value_ptr.* = null,
            }
        }
        const m = gop.value_ptr.* orelse return false;
        return m.is_match(text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => false,
        };
    }
    var m = regex.Matcher.compile(arena, pat, .{ .hash_comments = false }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return m.is_match(text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => false,
    };
}

fn eval_where(
    arena: Allocator,
    row: Row,
    clause: JsonValue,
    issues: *std.ArrayList(Issue),
    re_cache: ?*RegexCache,
) Allocator.Error!bool {
    if (clause != .object) return true;
    var it = clause.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;

        // Top-level boolean combinators `any` and `not`
        if (std.meta.stringToEnum(WhereLogic, key)) |logic| switch (logic) {
            .any => {
                if (val == .array) {
                    var matched = false;
                    for (val.array.items) |sub| {
                        if (try eval_where(arena, row, sub, issues, re_cache)) {
                            matched = true;
                            break;
                        }
                    }
                    if (!matched) return false;
                }
                continue;
            },
            .not => {
                if (try eval_where(arena, row, val, issues, re_cache)) return false;
                continue;
            },
        };
        const cell = row_cell(row, key);
        const pred_val = if (std.mem.eql(u8, key, "ext"))
            try normalize_ext_pred(arena, val)
        else
            val;
        if (!try eval_field_pred(arena, cell, pred_val, issues, re_cache)) return false;
    }
    return true;
}
const TriBool = enum { yes, no, unknown };

const DeferredCols = struct {
    bytes: bool = false,
    lines: bool = false,
    mtime: bool = false,
    tree_size: bool = false,

    const Col = enum { bytes, lines, mtime, tree_size };

    fn has(self: DeferredCols, col: []const u8) bool {
        const c = std.meta.stringToEnum(Col, col) orelse return false;
        return switch (c) {
            .bytes => self.bytes,
            .lines => self.lines,
            .mtime => self.mtime,
            .tree_size => self.tree_size,
        };
    }
};

/// Sound 3-valued partial evaluation of `where` when `deferred` columns are not yet computed.
/// Returns `.no` only when the full row is guaranteed to fail `eval_where`; never swallows
/// operator validation issues.
fn eval_where_partial(
    arena: Allocator,
    row: Row,
    clause: JsonValue,
    deferred: DeferredCols,
) Allocator.Error!TriBool {
    if (clause != .object) return .yes;
    var has_unknown = false;
    var it = clause.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.meta.stringToEnum(WhereLogic, key)) |logic| switch (logic) {
            .any => {
                if (val == .array) {
                    var any_unknown = false;
                    var matched = false;
                    for (val.array.items) |sub| {
                        switch (try eval_where_partial(arena, row, sub, deferred)) {
                            .yes => {
                                matched = true;
                                break;
                            },
                            .no => {},
                            .unknown => any_unknown = true,
                        }
                    }
                    if (!matched) {
                        if (any_unknown) {
                            has_unknown = true;
                        } else {
                            return .no;
                        }
                    }
                }
                continue;
            },
            .not => {
                switch (try eval_where_partial(arena, row, val, deferred)) {
                    .yes => return .no,
                    .no => {},
                    .unknown => has_unknown = true,
                }
                continue;
            },
        };

        if (deferred.has(key)) {
            has_unknown = true;
            continue;
        }
        const cell = row_cell(row, key);
        const pred_val = if (std.mem.eql(u8, key, "ext"))
            try normalize_ext_pred(arena, val)
        else
            val;
        var scratch_issues: std.ArrayList(Issue) = .empty;
        const ok = try eval_field_pred(arena, cell, pred_val, &scratch_issues, null);
        if (scratch_issues.items.len > 0) {
            has_unknown = true;
            continue;
        }
        if (!ok) return .no;
    }
    return if (has_unknown) .unknown else .yes;
}

fn is_ast_node_ident(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s[1..]) |ch| {
        if (!(std.ascii.isAlphanumeric(ch) or ch == '_')) return false;
    }
    return true;
}

fn synthesize_ast_match_from_where(
    arena: Allocator,
    where_val: ?JsonValue,
) Allocator.Error!?[]const u8 {
    const wv = where_val orelse return null;
    if (wv != .object) return null;
    const kv = wv.object.get("kind") orelse wv.object.get("node_kind") orelse return null;
    if (kv != .string or !is_ast_node_ident(kv.string)) return null;
    return try std.fmt.allocPrint(arena, "({s}) @node", .{kv.string});
}

fn strip_leading_dot(s: []const u8) []const u8 {
    return if (s.len > 1 and s[0] == '.') s[1..] else s;
}

fn normalize_ext_pred(arena: Allocator, pred: JsonValue) Allocator.Error!JsonValue {
    return switch (pred) {
        .string => |s| .{ .string = strip_leading_dot(s) },
        .array => |arr| blk: {
            var out: std.json.Array = .empty;
            try out.ensureTotalCapacity(arena, arr.items.len);
            for (arr.items) |item| {
                out.appendAssumeCapacity(switch (item) {
                    .string => |s| .{ .string = strip_leading_dot(s) },
                    else => item,
                });
            }
            break :blk .{ .array = out };
        },
        .object => |obj| blk: {
            var out: std.json.ObjectMap = .empty;
            var it = obj.iterator();
            while (it.next()) |entry| {
                const v = entry.value_ptr.*;
                const norm: JsonValue = switch (v) {
                    .string => |s| .{ .string = strip_leading_dot(s) },
                    .array => try normalize_ext_pred(arena, v),
                    else => v,
                };
                try out.put(arena, entry.key_ptr.*, norm);
            }
            break :blk .{ .object = out };
        },
        else => pred,
    };
}

fn eval_field_pred(
    arena: Allocator,
    cell: CellValue,
    pred: JsonValue,
    issues: *std.ArrayList(Issue),
    re_cache: ?*RegexCache,
) Allocator.Error!bool {
    switch (pred) {
        .object => |ops| {
            var it = ops.iterator();
            while (it.next()) |entry| {
                const op_name = entry.key_ptr.*;
                const arg = entry.value_ptr.*;
                const op = std.meta.stringToEnum(WhereOp, op_name) orelse {
                    const sugg = try ast_query.did_you_mean(arena, op_name, WhereOp.ALL_NAMES, 3);
                    try append_unique_issue(arena, issues, .unknown_operator, op_name, sugg);
                    return false;
                };
                if (!try eval_op(arena, cell, op, arg, issues, re_cache)) return false;
            }
            return true;
        },
        // Plain Lua array acts as implicit `in`
        .array => return eval_op(arena, cell, .in, pred, issues, re_cache),
        // Implicit equality
        else => return cell_equals_json(cell, pred),
    }
}

fn eval_op(
    arena: Allocator,
    cell: CellValue,
    op: WhereOp,
    arg: JsonValue,
    issues: *std.ArrayList(Issue),
    re_cache: ?*RegexCache,
) Allocator.Error!bool {
    return switch (op) {
        .eq => cell_equals_json(cell, arg),
        .ne => !cell_equals_json(cell, arg),
        .gt => (compare_cell_json(cell, arg) orelse return false) == .gt,
        .lt => (compare_cell_json(cell, arg) orelse return false) == .lt,
        .ge, .gte => blk: {
            const ord = compare_cell_json(cell, arg) orelse break :blk false;
            break :blk ord == .gt or ord == .eq;
        },
        .le, .lte => blk: {
            const ord = compare_cell_json(cell, arg) orelse break :blk false;
            break :blk ord == .lt or ord == .eq;
        },
        .like => blk: {
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk sql_like(arg.string, text);
        },
        .not_like => blk: {
            if (arg != .string) break :blk true;
            const text = try cell.format_text(arena);
            break :blk !sql_like(arg.string, text);
        },
        .in, .one_of, .any_of => blk: {
            if (arg != .array) break :blk false;
            for (arg.array.items) |item| {
                if (cell_equals_json(cell, item)) break :blk true;
            }
            break :blk false;
        },
        .not_in => blk: {
            if (arg != .array) break :blk true;
            for (arg.array.items) |item| {
                if (cell_equals_json(cell, item)) break :blk false;
            }
            break :blk true;
        },
        .null => blk: {
            const is_null = cell == .null or (cell == .string and cell.string.len == 0);
            const want_null = if (arg == .bool) arg.bool else true;
            break :blk is_null == want_null;
        },
        .contains => blk: {
            const text = try cell.format_text(arena);
            break :blk match_string_or_array(text, arg, .contains);
        },
        .not_contains => blk: {
            const text = try cell.format_text(arena);
            break :blk !match_string_or_array(text, arg, .contains);
        },
        .icontains => blk: {
            const text = try cell.format_text(arena);
            break :blk match_string_or_array(text, arg, .icontains);
        },
        .not_icontains => blk: {
            const text = try cell.format_text(arena);
            break :blk !match_string_or_array(text, arg, .icontains);
        },
        .prefix, .starts_with => blk: {
            const text = try cell.format_text(arena);
            break :blk match_string_or_array(text, arg, .prefix);
        },
        .not_prefix, .not_starts_with => blk: {
            const text = try cell.format_text(arena);
            break :blk !match_string_or_array(text, arg, .prefix);
        },
        .suffix, .ends_with => blk: {
            const text = try cell.format_text(arena);
            break :blk match_string_or_array(text, arg, .suffix);
        },
        .not_suffix, .not_ends_with => blk: {
            const text = try cell.format_text(arena);
            break :blk !match_string_or_array(text, arg, .suffix);
        },
        .between => blk: {
            if (arg != .array or arg.array.items.len != 2) break :blk false;
            const lo = compare_cell_json(cell, arg.array.items[0]) orelse break :blk false;
            const hi = compare_cell_json(cell, arg.array.items[1]) orelse break :blk false;
            break :blk (lo == .gt or lo == .eq) and (hi == .lt or hi == .eq);
        },
        .match => blk: {
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk try eval_regex_match(arena, text, arg.string, re_cache);
        },
        .not_match => blk: {
            if (arg != .string) break :blk true;
            const text = try cell.format_text(arena);
            break :blk !try eval_regex_match(arena, text, arg.string, re_cache);
        },
        .any => blk: {
            if (arg != .array) break :blk false;
            for (arg.array.items) |sub| {
                if (try eval_field_pred(arena, cell, sub, issues, re_cache)) break :blk true;
            }
            break :blk false;
        },
        .not => !try eval_field_pred(arena, cell, arg, issues, re_cache),
    };
}

const WhereLogic = enum { any, not };
const BoolText = enum { true, false };

fn parse_bool_text(s: []const u8) ?bool {
    const bt = std.meta.stringToEnum(BoolText, s) orelse return null;
    return bt == .true;
}

fn cell_equals_json(cell: CellValue, val: JsonValue) bool {
    return switch (val) {
        .null => cell == .null,
        .bool => |b| switch (cell) {
            .boolean => |cb| cb == b,
            .string => |s| (parse_bool_text(s) orelse return false) == b,
            else => false,
        },
        .integer => |i| switch (cell) {
            .int => |ci| ci == i,
            .float => |cf| std.math.isFinite(cf) and cf == @as(f64, @floatFromInt(i)),
            .string => |s| (std.fmt.parseInt(i64, s, 10) catch return false) == i,
            else => false,
        },
        .float => |f| blk: {
            if (!std.math.isFinite(f)) break :blk false;
            const n = cell.as_number() orelse break :blk false;
            break :blk n == f;
        },
        .string => |s| switch (cell) {
            .string => |cs| std.mem.eql(u8, cs, s),
            .int => |ci| (std.fmt.parseInt(i64, s, 10) catch return false) == ci,
            .boolean => |cb| (parse_bool_text(s) orelse return false) == cb,
            else => false,
        },
        else => false,
    };
}

fn compare_cell_json(cell: CellValue, val: JsonValue) ?std.math.Order {
    if (cell == .null or val == .null) return null;
    switch (val) {
        .integer => |i| {
            const ln = cell.as_number() orelse return null;
            return std.math.order(ln, @as(f64, @floatFromInt(i)));
        },
        .float => |f| {
            if (!std.math.isFinite(f)) return null;
            const ln = cell.as_number() orelse return null;
            return std.math.order(ln, f);
        },
        .string => |s| {
            if (cell != .string) return null;
            return std.mem.order(u8, cell.string, s);
        },
        else => return null,
    }
}

fn sql_like(pattern: []const u8, text: []const u8) bool {
    var pi: usize = 0;
    var ti: usize = 0;
    var star_pi: ?usize = null;
    var star_ti: usize = 0;

    while (ti < text.len) {
        if (pi < pattern.len and (pattern[pi] == '_' or pattern[pi] == text[ti])) {
            pi += 1;
            ti += 1;
        } else if (pi < pattern.len and pattern[pi] == '%') {
            star_pi = pi;
            star_ti = ti;
            pi += 1;
        } else if (star_pi) |sp| {
            pi = sp + 1;
            star_ti += 1;
            ti = star_ti;
        } else {
            return false;
        }
    }
    while (pi < pattern.len and pattern[pi] == '%') pi += 1;
    return pi == pattern.len;
}

fn contains_ci(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    const first_lo = std.ascii.toLower(needle[0]);
    const first_hi = std.ascii.toUpper(needle[0]);
    const limit = haystack.len - needle.len + 1;
    var pos: usize = 0;
    if (first_lo == first_hi) {
        while (pos < limit) {
            const hit = std.mem.findScalarPos(u8, haystack[0..limit], pos, first_lo) orelse return false;
            if (std.ascii.eqlIgnoreCase(haystack[hit .. hit + needle.len], needle)) return true;
            pos = hit + 1;
        }
        return false;
    }
    const pair = [_]u8{ first_lo, first_hi };
    while (pos < limit) {
        const hit = std.mem.findAnyPos(u8, haystack[0..limit], pos, &pair) orelse return false;
        if (std.ascii.eqlIgnoreCase(haystack[hit .. hit + needle.len], needle)) return true;
        pos = hit + 1;
    }
    return false;
}

/// Zero-allocation pre-scan path filter from `where.path`.
/// Returns false only when `path` is guaranteed to fail `where.path`; unknown ops return true so
/// full `eval_where` reports the proper diagnostic.
fn path_passes_where(where_val: ?JsonValue, path: []const u8) bool {
    const wv = where_val orelse return true;
    if (wv != .object) return true;
    const pv = wv.object.get("path") orelse return true;
    switch (pv) {
        .string => |s| return std.mem.eql(u8, path, s),
        .object => |ops| {
            var it = ops.iterator();
            while (it.next()) |entry| {
                const op = std.meta.stringToEnum(WhereOp, entry.key_ptr.*) orelse continue;
                const arg = entry.value_ptr.*;
                const ok: bool = switch (op) {
                    .eq => if (arg == .string) std.mem.eql(u8, path, arg.string) else true,
                    .ne => if (arg == .string) !std.mem.eql(u8, path, arg.string) else true,
                    .prefix, .starts_with => if (arg == .string or arg == .array)
                        match_string_or_array(path, arg, .prefix)
                    else
                        true,
                    .not_prefix, .not_starts_with => if (arg == .string or arg == .array)
                        !match_string_or_array(path, arg, .prefix)
                    else
                        true,
                    .suffix, .ends_with => if (arg == .string or arg == .array)
                        match_string_or_array(path, arg, .suffix)
                    else
                        true,
                    .not_suffix, .not_ends_with => if (arg == .string or arg == .array)
                        !match_string_or_array(path, arg, .suffix)
                    else
                        true,
                    .contains => if (arg == .string or arg == .array)
                        match_string_or_array(path, arg, .contains)
                    else
                        true,
                    .not_contains => if (arg == .string or arg == .array)
                        !match_string_or_array(path, arg, .contains)
                    else
                        true,
                    .icontains => if (arg == .string or arg == .array)
                        match_string_or_array(path, arg, .icontains)
                    else
                        true,
                    .not_icontains => if (arg == .string or arg == .array)
                        !match_string_or_array(path, arg, .icontains)
                    else
                        true,
                    .like => if (arg == .string) sql_like(arg.string, path) else true,
                    .not_like => if (arg == .string) !sql_like(arg.string, path) else true,
                    .in, .one_of, .any_of => if (arg == .array) blk: {
                        for (arg.array.items) |item| {
                            if (item == .string and std.mem.eql(u8, path, item.string)) break :blk true;
                        }
                        break :blk false;
                    } else true,
                    .not_in => if (arg == .array) blk: {
                        for (arg.array.items) |item| {
                            if (item == .string and std.mem.eql(u8, path, item.string)) break :blk false;
                        }
                        break :blk true;
                    } else true,
                    else => true,
                };
                if (!ok) return false;
            }
            return true;
        },
        else => return true,
    }
}

// ---------------------------------------------------------------------------
// Fast literal pre-filter extraction from `where`
// ---------------------------------------------------------------------------

fn extract_where_literals(
    arena: Allocator,
    where_val: JsonValue,
    all_out: *std.ArrayList([]const u8),
    icase_all_out: *std.ArrayList([]const u8),
    any_groups_out: *std.ArrayList([]const []const u8),
    icase_any_groups_out: *std.ArrayList([]const []const u8),
) Allocator.Error!void {
    if (where_val != .object) return;
    var it = where_val.object.iterator();
    while (it.next()) |entry| {
        const col = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        // Only columns whose value is guaranteed to appear verbatim in file source bytes
        if (!is_source_text_column(col)) continue;
        switch (val) {
            .string => |s| if (s.len >= 2) try all_out.append(arena, s),
            .object => |ops| {
                const keys = [_][]const u8{
                    "eq", "contains", "prefix", "starts_with", "suffix", "ends_with",
                };
                for (keys) |k| {
                    if (ops.get(k)) |v| {
                        switch (v) {
                            .string => |s| if (s.len >= 2) try all_out.append(arena, s),
                            .array => |arr| if (arr.items.len > 0) {
                                var group: std.ArrayList([]const u8) = .empty;
                                var valid = true;
                                for (arr.items) |item| {
                                    if (item != .string or item.string.len < 2) {
                                        valid = false;
                                        break;
                                    }
                                    try group.append(arena, item.string);
                                }
                                if (valid and group.items.len == 1) {
                                    try all_out.append(arena, group.items[0]);
                                } else if (valid and group.items.len > 1) {
                                    try any_groups_out.append(arena, group.items);
                                }
                            },
                            else => {},
                        }
                    }
                }
                if (ops.get("icontains")) |iv| {
                    switch (iv) {
                        .string => |s| if (s.len >= 2) try icase_all_out.append(arena, s),
                        .array => |arr| if (arr.items.len > 0) {
                            var group: std.ArrayList([]const u8) = .empty;
                            var valid = true;
                            for (arr.items) |item| {
                                if (item != .string or item.string.len < 2) {
                                    valid = false;
                                    break;
                                }
                                try group.append(arena, item.string);
                            }
                            if (valid and group.items.len == 1) {
                                try icase_all_out.append(arena, group.items[0]);
                            } else if (valid and group.items.len > 1) {
                                try icase_any_groups_out.append(arena, group.items);
                            }
                        },
                        else => {},
                    }
                }
                if (ops.get("like")) |lv| {
                    if (lv == .string) {
                        const pref = like_static_prefix(lv.string);
                        if (pref.len >= 2) try all_out.append(arena, pref);
                    }
                }
                if (ops.get("one_of") orelse ops.get("in") orelse ops.get("any_of")) |lv| {
                    if (lv == .array and lv.array.items.len > 0 and lv.array.items.len <= 32) {
                        var group: std.ArrayList([]const u8) = .empty;
                        var valid = true;
                        for (lv.array.items) |item| {
                            if (item != .string or item.string.len < 2) {
                                valid = false;
                                break;
                            }
                            try group.append(arena, item.string);
                        }
                        if (valid and group.items.len == 1) {
                            try all_out.append(arena, group.items[0]);
                        } else if (valid and group.items.len > 1) {
                            try any_groups_out.append(arena, group.items);
                        }
                    }
                }
            },
            else => {},
        }
    }
}

/// Extracts exact equality / `one_of` / `in` string values for `col` from `where`,
/// for pushdown filtering during AST extraction (`refs.name`, `calls.callee`).
fn extract_exact_column_filter(
    arena: Allocator,
    where_val: ?JsonValue,
    col: []const u8,
) Allocator.Error![]const []const u8 {
    const w = where_val orelse return &.{};
    if (w != .object) return &.{};
    const val = w.object.get(col) orelse return &.{};
    switch (val) {
        .string => |s| {
            if (s.len == 0) return &.{};
            const out = try arena.alloc([]const u8, 1);
            out[0] = s;
            return out;
        },
        .object => |ops| {
            if (ops.get("eq")) |eqv| {
                if (eqv == .string and eqv.string.len > 0) {
                    const out = try arena.alloc([]const u8, 1);
                    out[0] = eqv.string;
                    return out;
                }
            }
            const list_v = ops.get("one_of") orelse ops.get("in") orelse return &.{};
            if (list_v != .array or list_v.array.items.len == 0 or list_v.array.items.len > 64) return &.{};
            var list: std.ArrayList([]const u8) = .empty;
            for (list_v.array.items) |item| {
                if (item != .string or item.string.len == 0) return &.{};
                try list.append(arena, item.string);
            }
            return list.items;
        },
        else => return &.{},
    }
}

/// Extracts `prefix` / `starts_with` string values (single or list) for `col` from `where`,
/// for pushdown filtering during AST call extraction (`calls.callee`, `calls.receiver`).
fn extract_prefix_column_filter(
    arena: Allocator,
    where_val: ?JsonValue,
    col: []const u8,
) Allocator.Error![]const []const u8 {
    const w = where_val orelse return &.{};
    if (w != .object) return &.{};
    const val = w.object.get(col) orelse return &.{};
    if (val != .object) return &.{};
    const pv = val.object.get("prefix") orelse val.object.get("starts_with") orelse return &.{};
    return switch (pv) {
        .string => |s| blk: {
            if (s.len == 0) break :blk &.{};
            const out = try arena.alloc([]const u8, 1);
            out[0] = s;
            break :blk out;
        },
        .array => |arr| blk: {
            if (arr.items.len == 0) break :blk &.{};
            var list: std.ArrayList([]const u8) = .empty;
            for (arr.items) |item| {
                if (item != .string or item.string.len == 0) break :blk &.{};
                try list.append(arena, item.string);
            }
            break :blk list.items;
        },
        else => &.{},
    };
}

const StringMatchKind = enum { contains, icontains, prefix, suffix };

fn match_string_one(text: []const u8, needle: []const u8, kind: StringMatchKind) bool {
    return switch (kind) {
        .contains => ast_query.fast_find(text, needle) != null,
        .icontains => contains_ci(text, needle),
        .prefix => std.mem.startsWith(u8, text, needle),
        .suffix => std.mem.endsWith(u8, text, needle),
    };
}

/// Evaluates a string-or-array argument against `text`.
/// Evaluates a string-or-array argument against `text`, returning true if any string matches
/// (false for non-string/non-array so `not_*` callers inverting the result stay permissive).
fn match_string_or_array(
    text: []const u8,
    arg: JsonValue,
    kind: StringMatchKind,
) bool {
    return switch (arg) {
        .string => |s| match_string_one(text, s, kind),
        .array => |arr| blk: {
            for (arr.items) |item| {
                if (item == .string and (kind != .icontains or item.string.len > 0) and
                    match_string_one(text, item.string, kind))
                {
                    break :blk true;
                }
            }
            break :blk false;
        },
        else => false,
    };
}

const NON_CODE_FALLBACK_EXTS = std.StaticStringMap(void).initComptime(.{
    .{ "txt", {} },
    .{ "log", {} },
    .{ "out", {} },
    .{ "tsv", {} },
    .{ "csv", {} },
    .{ "diff", {} },
    .{ "patch", {} },
    .{ "snap", {} },
    .{ "expected", {} },
    .{ "golden", {} },
    .{ "lock", {} },
    .{ "sum", {} },
    .{ "svg", {} },
});

fn is_non_code_fallback_file(path: []const u8) bool {
    const ext = grammars.extension_of(path);
    if (ext.len == 0 or ext.len > 12) return false;
    var buf: [12]u8 = undefined;
    for (ext, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return NON_CODE_FALLBACK_EXTS.has(buf[0..ext.len]);
}

const SOURCE_TEXT_COLUMNS = std.StaticStringMap(void).initComptime(.{
    .{ "name", {} },
    .{ "callee", {} },
    .{ "receiver", {} },
    .{ "leaf", {} },
    .{ "key", {} },
    .{ "target", {} },
    .{ "text", {} },
    .{ "signature", {} },
});

fn is_source_text_column(col: []const u8) bool {
    // Exclude transformed columns like `value` (unquoted multiline/escaped strings).
    return SOURCE_TEXT_COLUMNS.has(col);
}
fn like_static_prefix(pat: []const u8) []const u8 {
    for (pat, 0..) |c, i| {
        if (c == '%' or c == '_') return pat[0..i];
    }
    return pat;
}

fn common_prefix(a: []const u8, b: []const u8) []const u8 {
    const n = @min(a.len, b.len);
    var i: usize = 0;
    while (i < n and a[i] == b[i]) : (i += 1) {}
    return a[0..i];
}

fn common_string_prefix(items: []const JsonValue) []const u8 {
    if (items.len == 0 or items[0] != .string) return "";
    var prefix = items[0].string;
    for (items[1..]) |item| {
        if (item != .string) return "";
        prefix = common_prefix(prefix, item.string);
        if (prefix.len == 0) return "";
    }
    return prefix;
}

fn extract_path_pred_prefix(pred: JsonValue) []const u8 {
    return switch (pred) {
        .string => |s| s,
        .array => |arr| common_string_prefix(arr.items),
        .object => |ops| blk: {
            var best: []const u8 = "";
            var it = ops.iterator();
            while (it.next()) |entry| {
                const op = std.meta.stringToEnum(WhereOp, entry.key_ptr.*) orelse return "";
                const arg = entry.value_ptr.*;
                const candidate: []const u8 = switch (op) {
                    .eq, .prefix, .starts_with => if (arg == .string) arg.string else "",
                    .like => if (arg == .string) like_static_prefix(arg.string) else "",
                    .in, .one_of, .any_of => if (arg == .array)
                        common_string_prefix(arg.array.items)
                    else
                        "",
                    .any => if (arg == .array and arg.array.items.len > 0) any_blk: {
                        var cp = extract_path_pred_prefix(arg.array.items[0]);
                        if (cp.len == 0) break :any_blk "";
                        for (arg.array.items[1..]) |sub| {
                            cp = common_prefix(cp, extract_path_pred_prefix(sub));
                            if (cp.len == 0) break :any_blk "";
                        }
                        break :any_blk cp;
                    } else "",
                    else => "",
                };
                if (candidate.len > best.len) best = candidate;
            }
            break :blk best;
        },
        else => "",
    };
}

/// Extracts the longest required prefix of `path` from a `where` clause so the directory walk
/// can prune subtrees that can never match.
fn extract_where_path_prefix(where_val: JsonValue) []const u8 {
    if (where_val != .object) return "";
    var best: []const u8 = "";
    if (where_val.object.get("path")) |pv| {
        best = extract_path_pred_prefix(pv);
    }
    if (where_val.object.get("any")) |av| {
        if (av == .array and av.array.items.len > 0) {
            var cp = extract_where_path_prefix(av.array.items[0]);
            if (cp.len > 0) {
                for (av.array.items[1..]) |sub| {
                    cp = common_prefix(cp, extract_where_path_prefix(sub));
                    if (cp.len == 0) break;
                }
                if (cp.len > best.len) best = cp;
            }
        }
    }
    return best;
}

fn json_nonneg_u32(val: JsonValue) ?u32 {
    return switch (val) {
        .integer => |n| if (n >= 0) @intCast(@min(n, std.math.maxInt(u32))) else 0,
        .float => |f| if (f >= 0 and @floor(f) == f)
            @intCast(@min(@as(u64, @intFromFloat(f)), std.math.maxInt(u32)))
        else
            null,
        else => null,
    };
}

/// Extracts the tightest upper bound on `depth` from a `where` clause so `from="files"`
/// directory walks never descend past the requested depth.
fn extract_where_max_depth(where_val: JsonValue) ?u32 {
    if (where_val != .object) return null;
    const dv = where_val.object.get("depth") orelse return null;
    if (json_nonneg_u32(dv)) |n| return n;
    if (dv != .object) return null;
    var best: ?u32 = null;
    var it = dv.object.iterator();
    while (it.next()) |entry| {
        const op = std.meta.stringToEnum(WhereOp, entry.key_ptr.*) orelse continue;
        const bound: ?u32 = switch (op) {
            .eq, .le, .lte => json_nonneg_u32(entry.value_ptr.*),
            .lt => if (json_nonneg_u32(entry.value_ptr.*)) |n| (if (n > 0) n - 1 else 0) else null,
            .in, .one_of, .any_of => blk: {
                if (entry.value_ptr.* != .array) break :blk null;
                if (entry.value_ptr.array.items.len == 0) break :blk null;
                var m: u32 = 0;
                for (entry.value_ptr.array.items) |item| {
                    const n = json_nonneg_u32(item) orelse break :blk null;
                    if (n > m) m = n;
                }
                break :blk m;
            },
            .between => blk: {
                if (entry.value_ptr.* != .array) break :blk null;
                if (entry.value_ptr.array.items.len != 2) break :blk null;
                break :blk json_nonneg_u32(entry.value_ptr.array.items[1]);
            },
            else => null,
        };
        if (bound) |b| {
            best = if (best) |cur| @min(cur, b) else b;
        }
    }
    return best;
}

/// True when `glob_pat` has slash-separated path segments and no `**` wildcard, so
/// directory recursion can be pruned by slash depth and segment matching.
fn has_prunable_glob(glob_pat: []const u8) bool {
    if (glob_pat.len == 0) return false;
    if (std.mem.find(u8, glob_pat, "**") != null) return false;
    // Alternatives and comma-separated excludes are matched on the whole path.
    if (std.mem.findAny(u8, glob_pat, "{,!") != null) return false;
    // `x/` names files at every depth below `x`.
    if (std.mem.endsWith(u8, glob_pat, "/")) return false;
    return std.mem.findScalar(u8, glob_pat, '/') != null;
}

fn trim_glob_path(raw: []const u8) []const u8 {
    var s = raw;
    while (std.mem.startsWith(u8, s, "./")) s = s[2..];
    s = std.mem.trim(u8, s, "/");
    return s;
}

/// True when entries *inside* `dir_path` can possibly match `glob_pat` (which has `/` and no `**`).
/// Prunes once `dir_path`'s depth reaches or exceeds `glob_pat`'s slash depth, or when any
/// directory segment at depth `i` fails to match segment `i` of `glob_pat`.
fn glob_dir_can_match(glob_pat: []const u8, dir_path: []const u8) bool {
    const clean_dir = trim_glob_path(dir_path);
    if (clean_dir.len == 0 or std.mem.eql(u8, clean_dir, ".")) return true;
    const clean_pat = trim_glob_path(glob_pat);
    if (clean_pat.len == 0) return true;
    var pat_it = std.mem.splitScalar(u8, clean_pat, '/');
    var dir_it = std.mem.splitScalar(u8, clean_dir, '/');
    while (dir_it.next()) |d_seg| {
        const p_seg = pat_it.next() orelse return false;
        if (!glob_match_raw(p_seg, d_seg)) return false;
    }
    // Need at least one more pattern segment for children inside `dir_path`.
    return pat_it.next() != null;
}

/// The bound of a `files` walk by depth and glob: a folder that can hold no row is not listed,
/// so the entry bound stays for the branches that can.
const PrunedWalk = struct {
    roots: []const []const u8,
    max_depth: ?u32,
    /// "": no bound by glob.
    glob_pat: []const u8,

    fn as_filter(pruned: *const PrunedWalk) scout_query.PathFilter {
        return .{
            .ctx = pruned,
            .enter_dir = enter_dir,
            .allow_dir = scout_query.PathFilter.enter_all,
            .allow_file = scout_query.PathFilter.enter_all,
        };
    }

    fn enter_dir(raw: *const anyopaque, path: []const u8) bool {
        const pruned: *const PrunedWalk = @ptrCast(@alignCast(raw));
        if (pruned.glob_pat.len > 0 and !glob_dir_can_match(pruned.glob_pat, path)) return false;
        const max_depth = pruned.max_depth orelse return true;
        for (pruned.roots) |root| {
            if (std.mem.eql(u8, root, path)) return max_depth > 0;
            const inside = std.mem.eql(u8, root, ".") or
                (std.mem.startsWith(u8, path, root) and path[root.len] == '/');
            if (inside and path_depth(root, path) < max_depth) return true;
        }
        return false;
    }
};

// Grouping & Aggregation (`group` + `agg`)
// ---------------------------------------------------------------------------

pub const CountIfPred = union(enum) {
    truthy,
    falsy,
    eq_str: []const u8,
    ne_str: []const u8,
    eq_int: i64,
    ne_int: i64,
    lt_int: i64,
    le_int: i64,
    gt_int: i64,
    ge_int: i64,
    eq_bool: bool,
    ne_bool: bool,
    starts_with: []const u8,
    not_starts_with: []const u8,
    ends_with: []const u8,
    not_ends_with: []const u8,
    contains: []const u8,
    not_contains: []const u8,
};

const AggSpec = struct {
    alias: []const u8,
    op: AggOp,
    field: []const u8,
    cond_field: []const u8 = "",
    count_if_pred: CountIfPred = .truthy,
    collect_limit: u32 = 0, // 0 = unlimited
};

fn unquote_agg_lit(raw: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, raw, " \t");
    if (t.len >= 2 and ((t[0] == '\'' and t[t.len - 1] == '\'') or (t[0] == '"' and t[t.len - 1] == '"'))) {
        const inner = t[1 .. t.len - 1];
        if (std.mem.findScalar(u8, inner, t[0]) != null) return null;
        return inner;
    }
    return null;
}

fn is_valid_agg_field(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn is_bare_ident(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!(std.ascii.isAlphabetic(s[0]) or s[0] == '_')) return false;
    for (s[1..]) |c| {
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

/// The rest of a `count_if` term after its negation, `!x` or `not x` as in Lua. Null without one.
pub fn count_if_negated(term: []const u8) ?[]const u8 {
    if (term.len > 0 and term[0] == '!') return std.mem.trim(u8, term[1..], " \t");
    if (term.len > 4 and std.mem.startsWith(u8, term, "not") and (term[3] == ' ' or term[3] == '\t')) {
        return std.mem.trim(u8, term[4..], " \t");
    }
    return null;
}
/// A text test of `count_if`, named as the `:where{}` op of the same test.
pub const CountIfText = enum {
    prefix,
    not_prefix,
    starts_with,
    not_starts_with,
    suffix,
    not_suffix,
    ends_with,
    not_ends_with,
    contains,
    not_contains,
};

/// The predicate of the text test `op` on `lit`; `negated` turns it over (`!prefix(c,'x')`).
pub fn count_if_text_pred(
    comptime Pred: type,
    op: CountIfText,
    negated: bool,
    lit: []const u8,
) Pred {
    const is_not = switch (op) {
        .not_prefix, .not_starts_with, .not_suffix, .not_ends_with, .not_contains => !negated,
        .prefix, .starts_with, .suffix, .ends_with, .contains => negated,
    };
    return switch (op) {
        .prefix, .not_prefix, .starts_with, .not_starts_with => if (is_not)
            .{ .not_starts_with = lit }
        else
            .{ .starts_with = lit },
        .suffix, .not_suffix, .ends_with, .not_ends_with => if (is_not)
            .{ .not_ends_with = lit }
        else
            .{ .ends_with = lit },
        .contains, .not_contains => if (is_not) .{ .not_contains = lit } else .{ .contains = lit },
    };
}

pub const CountIfTextTerm = struct { field: []const u8, op: CountIfText, lit: []const u8 };

/// The infix form of a text test, `col not_prefix 'lit'`. Null: the term has another form.
pub fn count_if_infix(body: []const u8) ?CountIfTextTerm {
    const space = std.mem.findAny(u8, body, " \t") orelse return null;
    const rest = std.mem.trimStart(u8, body[space..], " \t");
    const op_end = std.mem.findAny(u8, rest, " \t'\"") orelse return null;
    const op = std.meta.stringToEnum(CountIfText, rest[0..op_end]) orelse return null;
    const lit = unquote_agg_lit(rest[op_end..]) orelse return null;
    return .{ .field = body[0..space], .op = op, .lit = lit };
}

/// Whether `rhs` of `col == rhs` is Lua's nil: the test has no single meaning, as `!col` also
/// counts `""` and 0.
pub fn count_if_is_nil(rhs: []const u8) bool {
    return std.mem.eql(u8, rhs, "nil") or std.mem.eql(u8, rhs, "null");
}
pub fn parse_count_if_expr(raw_inner: []const u8) ?struct { field: []const u8, pred: CountIfPred } {
    const inner = std.mem.trim(u8, raw_inner, " \t");
    if (inner.len == 0) return null;
    if (is_valid_agg_field(inner)) return .{ .field = inner, .pred = .truthy };

    var negated = false;
    var body = inner;
    if (count_if_negated(body)) |rest| {
        negated = true;
        body = rest;
        if (body.len == 0) return null;
        if (is_valid_agg_field(body)) return .{ .field = body, .pred = .falsy };
    }
    if (count_if_infix(body)) |term| {
        if (!is_valid_agg_field(term.field)) return null;
        return .{
            .field = term.field,
            .pred = count_if_text_pred(CountIfPred, term.op, negated, term.lit),
        };
    }
    if (std.mem.findScalar(u8, body, ':')) |colon| {
        const col = std.mem.trim(u8, body[0..colon], " \t");
        if (!is_valid_agg_field(col)) return null;
        const rest = std.mem.trim(u8, body[colon + 1 ..], " \t");
        const lp = std.mem.findScalar(u8, rest, '(') orelse return null;
        if (rest[rest.len - 1] != ')') return null;
        const mname = std.mem.trim(u8, rest[0..lp], " \t");
        const lit = unquote_agg_lit(rest[lp + 1 .. rest.len - 1]) orelse return null;
        if (std.mem.eql(u8, mname, "starts_with")) {
            return .{ .field = col, .pred = if (negated) .{ .not_starts_with = lit } else .{ .starts_with = lit } };
        }
        if (std.mem.eql(u8, mname, "ends_with")) {
            return .{ .field = col, .pred = if (negated) .{ .not_ends_with = lit } else .{ .ends_with = lit } };
        }
        if (std.mem.eql(u8, mname, "contains")) {
            return .{ .field = col, .pred = if (negated) .{ .not_contains = lit } else .{ .contains = lit } };
        }
        return null;
    }
    // Function-call predicates matching :where{} op names:
    // [!]prefix/not_prefix/starts_with/suffix/not_suffix/ends_with/contains/not_contains(col,'s')
    if (std.mem.findScalar(u8, body, '(')) |lp| {
        if (body[body.len - 1] == ')') {
            const fname = std.mem.trim(u8, body[0..lp], " \t");
            if (std.meta.stringToEnum(CountIfText, fname)) |op| {
                const args_body = body[lp + 1 .. body.len - 1];
                if (std.mem.findScalar(u8, args_body, ',')) |comma| {
                    const col = std.mem.trim(u8, args_body[0..comma], " \t");
                    if (is_valid_agg_field(col)) {
                        if (unquote_agg_lit(args_body[comma + 1 ..])) |lit| {
                            return .{
                                .field = col,
                                .pred = count_if_text_pred(CountIfPred, op, negated, lit),
                            };
                        }
                    }
                }
            }
        }
    }

    if (negated) return null;

    const CmpOp = enum { eq, ne, ge, le, gt, lt };
    const op_info: ?struct { pos: usize, len: usize, op: CmpOp } = if (std.mem.find(u8, body, "==")) |p|
        .{ .pos = p, .len = 2, .op = .eq }
    else if (std.mem.find(u8, body, "!=")) |p|
        .{ .pos = p, .len = 2, .op = .ne }
    else if (std.mem.find(u8, body, "~=")) |p|
        .{ .pos = p, .len = 2, .op = .ne }
    else if (std.mem.find(u8, body, ">=")) |p|
        .{ .pos = p, .len = 2, .op = .ge }
    else if (std.mem.find(u8, body, "<=")) |p|
        .{ .pos = p, .len = 2, .op = .le }
    else if (std.mem.findScalar(u8, body, '>')) |p|
        .{ .pos = p, .len = 1, .op = .gt }
    else if (std.mem.findScalar(u8, body, '<')) |p|
        .{ .pos = p, .len = 1, .op = .lt }
    else
        null;
    const oi = op_info orelse return null;
    const col = std.mem.trim(u8, body[0..oi.pos], " \t");
    if (!is_valid_agg_field(col)) return null;
    const rhs = std.mem.trim(u8, body[oi.pos + oi.len ..], " \t");
    switch (oi.op) {
        .ge, .le, .gt, .lt => {
            const n = std.fmt.parseInt(i64, rhs, 10) catch return null;
            return .{ .field = col, .pred = switch (oi.op) {
                .ge => .{ .ge_int = n },
                .le => .{ .le_int = n },
                .gt => .{ .gt_int = n },
                .lt => .{ .lt_int = n },
                else => unreachable,
            } };
        },
        .eq, .ne => {
            const neg = oi.op == .ne;
            if (unquote_agg_lit(rhs)) |s| {
                return .{ .field = col, .pred = if (neg) .{ .ne_str = s } else .{ .eq_str = s } };
            }
            if (std.mem.eql(u8, rhs, "true")) {
                return .{ .field = col, .pred = if (neg) .{ .ne_bool = true } else .{ .eq_bool = true } };
            }
            if (std.mem.eql(u8, rhs, "false")) {
                return .{ .field = col, .pred = if (neg) .{ .ne_bool = false } else .{ .eq_bool = false } };
            }
            if (std.fmt.parseInt(i64, rhs, 10)) |n| {
                return .{ .field = col, .pred = if (neg) .{ .ne_int = n } else .{ .eq_int = n } };
            } else |_| {}
            if (count_if_is_nil(rhs)) return null;
            if (is_bare_ident(rhs)) {
                return .{ .field = col, .pred = if (neg) .{ .ne_str = rhs } else .{ .eq_str = rhs } };
            }
            return null;
        },
    }
}

/// `eval_count_if_cell` of the column `field`; `kind` accepts the short kind names.
fn eval_count_if_field(field: []const u8, c: CellValue, pred: CountIfPred) bool {
    if (c == .string and std.mem.eql(u8, field, "kind")) switch (pred) {
        .eq_str => |want| return def_kind.is_kind_of(c.string, want),
        .ne_str => |want| return !def_kind.is_kind_of(c.string, want),
        else => {},
    };
    return eval_count_if_cell(c, pred);
}
pub fn eval_count_if_cell(c: CellValue, pred: CountIfPred) bool {
    const truthy = switch (c) {
        .null => false,
        .boolean => |b| b,
        .int => |v| v != 0,
        .float => |v| v != 0,
        .string => |v| v.len > 0,
        .list => |items| items.len > 0,
    };
    return switch (pred) {
        .truthy => truthy,
        .falsy => !truthy,
        .eq_str => |s| c == .string and std.mem.eql(u8, c.string, s),
        .ne_str => |s| c != .string or !std.mem.eql(u8, c.string, s),
        .eq_int => |n| c == .int and c.int == n,
        .ne_int => |n| c != .int or c.int != n,
        .lt_int => |n| switch (c) {
            .int => |v| v < n,
            .float => |v| v < @as(f64, @floatFromInt(n)),
            else => false,
        },
        .le_int => |n| switch (c) {
            .int => |v| v <= n,
            .float => |v| v <= @as(f64, @floatFromInt(n)),
            else => false,
        },
        .gt_int => |n| switch (c) {
            .int => |v| v > n,
            .float => |v| v > @as(f64, @floatFromInt(n)),
            else => false,
        },
        .ge_int => |n| switch (c) {
            .int => |v| v >= n,
            .float => |v| v >= @as(f64, @floatFromInt(n)),
            else => false,
        },
        .eq_bool => |b| c == .boolean and c.boolean == b,
        .ne_bool => |b| c != .boolean or c.boolean != b,
        .starts_with => |p| c == .string and std.mem.startsWith(u8, c.string, p),
        .not_starts_with => |p| c != .string or !std.mem.startsWith(u8, c.string, p),
        .ends_with => |s| c == .string and std.mem.endsWith(u8, c.string, s),
        .not_ends_with => |s| c != .string or !std.mem.endsWith(u8, c.string, s),
        .contains => |sub| c == .string and ast_query.fast_find(c.string, sub) != null,
        .not_contains => |sub| c != .string or ast_query.fast_find(c.string, sub) == null,
    };
}

fn parse_agg_expr_str(raw: []const u8) ?struct {
    op: AggOp,
    field: []const u8,
    cond_field: []const u8 = "",
    count_if_pred: CountIfPred = .truthy,
    collect_limit: u32 = 0,
} {
    const s = std.mem.trim(u8, raw, " \t");
    if (std.meta.stringToEnum(AggOp, s)) |op| {
        if (op != .count) return null;
        return .{ .op = .count, .field = "*" };
    }
    const open = std.mem.findScalar(u8, s, '(') orelse return null;
    if (s[s.len - 1] != ')') return null;
    const fname = std.mem.trim(u8, s[0..open], " \t");
    const op = std.meta.stringToEnum(AggOp, fname) orelse return null;
    const field = std.mem.trim(u8, s[open + 1 .. s.len - 1], " \t");
    if (op == .count_if) {
        const ci = parse_count_if_expr(field) orelse return null;
        return .{ .op = .count_if, .field = ci.field, .count_if_pred = ci.pred };
    }
    if (op == .count_distinct_if) {
        const comma = std.mem.findScalar(u8, field, ',') orelse return null;
        const col = std.mem.trim(u8, field[0..comma], " \t");
        const cond_raw = std.mem.trim(u8, field[comma + 1 ..], " \t");
        if (col.len == 0 or std.mem.eql(u8, col, "*")) return null;
        const ci = parse_count_if_expr(cond_raw) orelse return null;
        return .{
            .op = .count_distinct_if,
            .field = col,
            .cond_field = ci.field,
            .count_if_pred = ci.pred,
        };
    }
    if (op == .collect or op == .collect_distinct) {
        if (std.mem.findScalar(u8, field, ',')) |comma| {
            const col = std.mem.trim(u8, field[0..comma], " \t");
            const lim_s = std.mem.trim(u8, field[comma + 1 ..], " \t");
            if (col.len == 0 or std.mem.eql(u8, col, "*")) return null;
            const lim = std.fmt.parseInt(u32, lim_s, 10) catch return null;
            return .{ .op = op, .field = col, .collect_limit = lim };
        }
    }
    const is_star = field.len == 0 or std.mem.eql(u8, field, "*");
    if (op != .count and is_star) return null;
    return .{ .op = op, .field = if (field.len == 0) "*" else field };
}

fn append_shorthand_agg_spec(
    arena: Allocator,
    raw: []const u8,
    specs: *std.ArrayList(AggSpec),
    issues: *std.ArrayList(Issue),
) Allocator.Error!void {
    if (parse_agg_expr_str(raw)) |parsed| {
        const alias = if (parsed.op == .count and std.mem.eql(u8, parsed.field, "*"))
            "count"
        else
            try std.fmt.allocPrint(arena, "{s}_{s}", .{ @tagName(parsed.op), parsed.field });
        try specs.append(arena, .{
            .alias = alias,
            .op = parsed.op,
            .field = parsed.field,
            .cond_field = parsed.cond_field,
            .count_if_pred = parsed.count_if_pred,
            .collect_limit = parsed.collect_limit,
        });
    } else {
        const sugg = try ast_query.did_you_mean(arena, raw, AggOp.ALL_NAMES, 3);
        try append_unique_issue(arena, issues, .unknown_agg, raw, sugg);
    }
}

fn apply_group_agg(
    arena: Allocator,
    rows: []const Row,
    group_cols: []const []const u8,
    agg_val: ?JsonValue,
    issues: *std.ArrayList(Issue),
) Allocator.Error![]Row {
    var specs: std.ArrayList(AggSpec) = .empty;
    if (agg_val) |av| {
        switch (av) {
            .string => |s| try append_shorthand_agg_spec(arena, s, &specs, issues),
            .array => |arr| {
                if (arr.items.len == 0) {
                    try append_unique_issue(arena, issues, .unknown_agg, "[]", &.{});
                }
                for (arr.items) |item| {
                    if (item == .string) {
                        try append_shorthand_agg_spec(arena, item.string, &specs, issues);
                    } else {
                        try append_unique_issue(arena, issues, .unknown_agg, "non-string", &.{});
                    }
                }
            },
            .object => {
                if (av.object.count() == 0) {
                    try append_unique_issue(arena, issues, .unknown_agg, "{}", &.{});
                }
                var it = av.object.iterator();
                while (it.next()) |entry| {
                    const alias = entry.key_ptr.*;
                    const def = entry.value_ptr.*;
                    switch (def) {
                        .string => |s| {
                            if (parse_agg_expr_str(s)) |parsed| {
                                try specs.append(arena, .{
                                    .alias = alias,
                                    .op = parsed.op,
                                    .field = parsed.field,
                                    .cond_field = parsed.cond_field,
                                    .count_if_pred = parsed.count_if_pred,
                                    .collect_limit = parsed.collect_limit,
                                });
                            } else if (std.meta.stringToEnum(AggOp, alias)) |op| {
                                const trimmed = std.mem.trim(u8, s, " \t");
                                if (op == .count_if) {
                                    if (parse_count_if_expr(trimmed)) |ci| {
                                        try specs.append(arena, .{
                                            .alias = alias,
                                            .op = .count_if,
                                            .field = ci.field,
                                            .count_if_pred = ci.pred,
                                        });
                                    } else {
                                        try append_unique_issue(arena, issues, .unknown_agg, s, &.{});
                                    }
                                } else {
                                    const is_star = trimmed.len == 0 or
                                        std.mem.eql(u8, trimmed, "*");
                                    if (op != .count and is_star) {
                                        try append_unique_issue(arena, issues, .unknown_agg, s, &.{});
                                    } else {
                                        try specs.append(arena, .{
                                            .alias = alias,
                                            .op = op,
                                            .field = if (trimmed.len == 0) "*" else trimmed,
                                        });
                                    }
                                }
                            } else {
                                const sugg = try ast_query.did_you_mean(
                                    arena,
                                    s,
                                    AggOp.ALL_NAMES,
                                    3,
                                );
                                try append_unique_issue(arena, issues, .unknown_agg, s, sugg);
                            }
                        },
                        .bool => |flag| {
                            if (std.meta.stringToEnum(AggOp, alias) == .count and flag) {
                                try specs.append(arena, .{
                                    .alias = alias,
                                    .op = .count,
                                    .field = "*",
                                });
                            } else {
                                try append_unique_issue(
                                    arena,
                                    issues,
                                    .unknown_agg,
                                    alias,
                                    &.{},
                                );
                            }
                        },
                        .object => |ao| {
                            if (ao.count() != 1) {
                                try append_unique_issue(
                                    arena,
                                    issues,
                                    .unknown_agg,
                                    alias,
                                    &.{},
                                );
                            } else {
                                var ait = ao.iterator();
                                const ae = ait.next().?;
                                const op_str = ae.key_ptr.*;
                                if (std.meta.stringToEnum(AggOp, op_str)) |op| {
                                    switch (ae.value_ptr.*) {
                                        .string => |s| {
                                            const trimmed = std.mem.trim(u8, s, " \t");
                                            if (op == .count_if) {
                                                if (parse_count_if_expr(trimmed)) |ci| {
                                                    try specs.append(arena, .{
                                                        .alias = alias,
                                                        .op = .count_if,
                                                        .field = ci.field,
                                                        .count_if_pred = ci.pred,
                                                    });
                                                } else {
                                                    try append_unique_issue(
                                                        arena,
                                                        issues,
                                                        .unknown_agg,
                                                        s,
                                                        &.{},
                                                    );
                                                }
                                            } else {
                                                const is_star = trimmed.len == 0 or
                                                    std.mem.eql(u8, trimmed, "*");
                                                if (op != .count and is_star) {
                                                    try append_unique_issue(
                                                        arena,
                                                        issues,
                                                        .unknown_agg,
                                                        s,
                                                        &.{},
                                                    );
                                                } else {
                                                    const fld = if (trimmed.len == 0) "*" else trimmed;
                                                    try specs.append(arena, .{
                                                        .alias = alias,
                                                        .op = op,
                                                        .field = fld,
                                                    });
                                                }
                                            }
                                        },
                                        .bool => |flag| {
                                            if (op == .count and flag) {
                                                try specs.append(arena, .{
                                                    .alias = alias,
                                                    .op = .count,
                                                    .field = "*",
                                                });
                                            } else {
                                                try append_unique_issue(
                                                    arena,
                                                    issues,
                                                    .unknown_agg,
                                                    op_str,
                                                    &.{},
                                                );
                                            }
                                        },
                                        else => try append_unique_issue(
                                            arena,
                                            issues,
                                            .unknown_agg,
                                            op_str,
                                            &.{},
                                        ),
                                    }
                                } else {
                                    const sugg = try ast_query.did_you_mean(
                                        arena,
                                        op_str,
                                        AggOp.ALL_NAMES,
                                        3,
                                    );
                                    try append_unique_issue(
                                        arena,
                                        issues,
                                        .unknown_agg,
                                        op_str,
                                        sugg,
                                    );
                                }
                            }
                        },
                        else => try append_unique_issue(arena, issues, .unknown_agg, alias, &.{}),
                    }
                }
            },
            else => try append_unique_issue(arena, issues, .unknown_agg, "invalid", &.{}),
        }
    }
    if (agg_val == null and specs.items.len == 0) {
        try specs.append(arena, .{ .alias = "count", .op = .count, .field = "*" });
    }

    const Bucket = struct {
        key_cells: []CellValue,
        members: std.ArrayList(Row) = .empty,
    };
    var buckets: std.array_hash_map.String(Bucket) = .empty;

    for (rows) |row| {
        var key_buf: std.ArrayList(u8) = .empty;
        const kcells = try arena.alloc(CellValue, group_cols.len);
        for (group_cols, 0..) |gc, i| {
            const cv = row_cell(row, gc);
            kcells[i] = cv;
            if (cv == .null) {
                try key_buf.appendSlice(arena, "N|");
            } else {
                const txt = try cv.format_text(arena);
                try key_buf.print(arena, "V{d}:{s}|", .{ txt.len, txt });
            }
        }
        const gop = try buckets.getOrPut(arena, key_buf.items);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .key_cells = kcells };
        }
        try gop.value_ptr.members.append(arena, row);
    }

    var out: std.ArrayList(Row) = .empty;
    if (buckets.count() == 0 and group_cols.len == 0) {
        var r: Row = .empty;
        for (specs.items) |sp| {
            const val = try compute_agg(arena, sp, &.{});
            try r.put(arena, sp.alias, val);
        }
        try out.append(arena, r);
        return out.items;
    }
    var bit = buckets.iterator();
    while (bit.next()) |entry| {
        const b = entry.value_ptr.*;
        var r: Row = .empty;
        for (group_cols, 0..) |gc, i| {
            try r.put(arena, gc, b.key_cells[i]);
        }
        for (specs.items) |sp| {
            const val = try compute_agg(arena, sp, b.members.items);
            try r.put(arena, sp.alias, val);
        }
        try out.append(arena, r);
    }
    return out.items;
}

fn compute_agg(
    arena: Allocator,
    spec: AggSpec,
    members: []const Row,
) Allocator.Error!CellValue {
    switch (spec.op) {
        .count => {
            if (spec.field.len == 0 or (spec.field.len == 1 and spec.field[0] == '*')) {
                return .{ .int = @intCast(members.len) };
            }
            var n: i64 = 0;
            for (members) |m| {
                const c = row_cell(m, spec.field);
                if (c != .null) n += 1;
            }
            return .{ .int = n };
        },
        .count_if => {
            var n: i64 = 0;
            for (members) |m| {
                const c = row_cell(m, spec.field);
                if (eval_count_if_cell(c, spec.count_if_pred)) n += 1;
            }
            return .{ .int = n };
        },
        .count_distinct => {
            var seen: std.hash_map.String(void) = .empty;
            for (members) |m| {
                const c = row_cell(m, spec.field);
                if (c == .null) continue;
                const txt = try c.format_text(arena);
                try seen.put(arena, txt, {});
            }
            return .{ .int = @intCast(seen.count()) };
        },
        .count_distinct_if => {
            var seen: std.hash_map.String(void) = .empty;
            for (members) |m| {
                const cond_c = row_cell(m, spec.cond_field);
                if (!eval_count_if_field(spec.cond_field, cond_c, spec.count_if_pred)) continue;
                const c = row_cell(m, spec.field);
                if (c == .null) continue;
                const txt = try c.format_text(arena);
                try seen.put(arena, txt, {});
            }
            return .{ .int = @intCast(seen.count()) };
        },
        .sum => {
            var total: f64 = 0;
            var all_int = true;
            var total_int: i64 = 0;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                switch (c) {
                    .int => |i| {
                        total_int += i;
                        total += @floatFromInt(i);
                    },
                    else => {
                        all_int = false;
                        if (c.as_number()) |f| total += f;
                    },
                }
            }
            return if (all_int) .{ .int = total_int } else .{ .float = total };
        },
        .avg => {
            var total: f64 = 0;
            var n: usize = 0;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c.as_number()) |f| {
                    total += f;
                    n += 1;
                }
            }
            if (n == 0) return .null;
            return .{ .float = total / @as(f64, @floatFromInt(n)) };
        },
        .min => {
            var best: ?CellValue = null;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c == .null) continue;
                if (best == null or compare_cells(c, best.?) == .lt) best = c;
            }
            return best orelse .null;
        },
        .max => {
            var best: ?CellValue = null;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c == .null) continue;
                if (best == null or compare_cells(c, best.?) == .gt) best = c;
            }
            return best orelse .null;
        },
        .first => {
            for (members) |m| {
                const c = row_cell(m, spec.field);
                if (c != .null) return c;
            }
            return .null;
        },
        .collect => {
            var items: std.ArrayList(CellValue) = .empty;
            for (members) |m| {
                const c = row_cell(m, spec.field);
                if (c == .null or (c == .string and c.string.len == 0)) continue;
                if (spec.collect_limit > 0 and items.items.len >= spec.collect_limit) break;
                try items.append(arena, c);
            }
            return .{ .list = items.items };
        },
        .collect_distinct => {
            var items: std.ArrayList(CellValue) = .empty;
            var seen: std.hash_map.String(void) = .empty;
            var key_buf: std.ArrayList(u8) = .empty;
            for (members) |m| {
                const c = row_cell(m, spec.field);
                if (c == .null or (c == .string and c.string.len == 0)) continue;
                key_buf.clearRetainingCapacity();
                try StreamDistinct.encode_cell_into(&key_buf, arena, c);
                const gop = try seen.getOrPut(arena, key_buf.items);
                if (!gop.found_existing) {
                    gop.key_ptr.* = try arena.dupe(u8, key_buf.items);
                    if (spec.collect_limit == 0 or items.items.len < spec.collect_limit) {
                        try items.append(arena, c);
                    }
                }
            }
            return .{ .list = items.items };
        },
    }
}

fn cell_rank(c: CellValue) u8 {
    return switch (c) {
        .null => 0,
        .boolean => 1,
        .int => 2,
        .float => |f| if (std.math.isFinite(f)) 2 else 0,
        .string => 3,
        .list => 4,
    };
}

/// Total, transitive, type-tagged ordering over `CellValue` (safe for NaN/Inf and mixed types).
pub fn compare_cells(a: CellValue, b: CellValue) std.math.Order {
    const ra = cell_rank(a);
    const rb = cell_rank(b);
    if (ra != rb) return std.math.order(ra, rb);
    return switch (ra) {
        0 => .eq,
        1 => std.math.order(@intFromBool(a.boolean), @intFromBool(b.boolean)),
        2 => blk: {
            if (a == .int and b == .int) break :blk std.math.order(a.int, b.int);
            const an: f64 = switch (a) {
                .int => |i| @floatFromInt(i),
                .float => |f| f,
                else => unreachable,
            };
            const bn: f64 = switch (b) {
                .int => |i| @floatFromInt(i),
                .float => |f| f,
                else => unreachable,
            };
            break :blk std.math.order(an, bn);
        },
        3 => std.mem.order(u8, a.string, b.string),
        4 => blk: {
            const n = @min(a.list.len, b.list.len);
            for (0..n) |i| {
                const ord = compare_cells(a.list[i], b.list[i]);
                if (ord != .eq) break :blk ord;
            }
            break :blk std.math.order(a.list.len, b.list.len);
        },
        else => unreachable,
    };
}

// ---------------------------------------------------------------------------
// Ordering & Projection
// ---------------------------------------------------------------------------

const OrderDir = enum { asc, desc };
const OrderSpec = struct { field: []const u8, desc: bool };

fn parse_order_spec(raw: []const u8) OrderSpec {
    const trimmed = std.mem.trim(u8, raw, " \t");
    if (trimmed.len == 0) return .{ .field = "", .desc = false };
    if (trimmed[0] == '-') {
        return .{ .field = std.mem.trim(u8, trimmed[1..], " \t"), .desc = true };
    }
    if (trimmed[0] == '+') {
        return .{ .field = std.mem.trim(u8, trimmed[1..], " \t"), .desc = false };
    }
    if (std.mem.findLastAny(u8, trimmed, " \t")) |sp| {
        const tail = trimmed[sp + 1 ..];
        var low_buf: [8]u8 = undefined;
        if (tail.len <= low_buf.len) {
            for (tail, 0..) |c, i| low_buf[i] = std.ascii.toLower(c);
            if (std.meta.stringToEnum(OrderDir, low_buf[0..tail.len])) |dir| {
                const f = std.mem.trimEnd(u8, trimmed[0..sp], " \t");
                return .{ .field = f, .desc = dir == .desc };
            }
        }
    }
    return .{ .field = trimmed, .desc = false };
}

fn apply_order(arena: Allocator, rows: []Row, order_val: JsonValue) Allocator.Error!void {
    if (rows.len <= 1) return;
    const raw_specs = try parse_column_list(arena, order_val);
    if (raw_specs.len == 0) return;
    var specs_buf: [8]OrderSpec = undefined;
    var specs_len: usize = 0;
    var specs_extra: std.ArrayList(OrderSpec) = .empty;
    for (raw_specs) |s| {
        const sp = parse_order_spec(s);
        if (sp.field.len == 0) continue;
        if (specs_len < specs_buf.len and specs_extra.items.len == 0) {
            specs_buf[specs_len] = sp;
            specs_len += 1;
        } else {
            if (specs_extra.items.len == 0) try specs_extra.appendSlice(arena, specs_buf[0..specs_len]);
            try specs_extra.append(arena, sp);
        }
    }
    const specs = if (specs_extra.items.len > 0) specs_extra.items else specs_buf[0..specs_len];
    if (specs.len == 0) return;

    // Fast path: single-column order pre-extracts sort keys once (O(N) row_cell lookups
    // instead of O(N log N) hash lookups inside the comparator).
    if (specs.len == 1) {
        const sp = specs[0];
        const Keyed = struct {
            key: CellValue,
            row: Row,
            fn less(desc: bool, a: @This(), b: @This()) bool {
                const ord = compare_cells(a.key, b.key);
                if (ord == .eq) return false;
                return if (desc) ord == .gt else ord == .lt;
            }
        };
        var stack_mem: [4096]u8 = undefined;
        var bfa: std.heap.BufferFirstAllocator = .init(&stack_mem, arena);
        const keyed = try bfa.allocator().alloc(Keyed, rows.len);
        for (rows, keyed) |r, *k| k.* = .{ .key = row_cell(r, sp.field), .row = r };
        std.mem.sort(Keyed, keyed, sp.desc, Keyed.less);
        for (keyed, rows) |k, *r| r.* = k.row;
        return;
    }

    const Ctx = struct {
        specs: []const OrderSpec,
        fn less(ctx: @This(), a: Row, b: Row) bool {
            for (ctx.specs) |sp| {
                const ca = row_cell(a, sp.field);
                const cb = row_cell(b, sp.field);
                const ord = compare_cells(ca, cb);
                if (ord != .eq) return if (sp.desc) ord == .gt else ord == .lt;
            }
            return false;
        }
    };
    std.mem.sort(Row, rows, Ctx{ .specs = specs }, Ctx.less);
}

fn project_row(
    arena: Allocator,
    row: Row,
    select_cols: []const []const u8,
    full_text: bool,
    limits: QueryLimits,
) Allocator.Error!Row {
    if (select_cols.len == 0) {
        // Zero-copy fast path when no key needs stripping or string truncation.
        const cap: ?usize = if (full_text) limits.body_bytes_max else limits.slice_bytes;
        var needs_copy = false;
        var scan_it = row.iterator();
        while (scan_it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, "captures.")) {
                needs_copy = true;
                break;
            }
            if (cap) |c| {
                if (entry.value_ptr.* == .string and entry.value_ptr.string.len > c) {
                    needs_copy = true;
                    break;
                }
            }
        }
        if (!needs_copy) return row;

        var out: Row = .empty;
        try out.ensureTotalCapacity(arena, row.count());
        var it = row.iterator();
        while (it.next()) |entry| {
            if (std.mem.startsWith(u8, entry.key_ptr.*, "captures.")) continue;
            out.putAssumeCapacity(entry.key_ptr.*, maybe_slice(entry.value_ptr.*, full_text, limits));
        }
        return out;
    }

    var out: Row = .empty;
    try out.ensureTotalCapacity(arena, select_cols.len);
    for (select_cols) |col| {
        const val = row_cell(row, col);
        out.putAssumeCapacity(col, maybe_slice(val, full_text, limits));
    }
    return out;
}

/// Largest byte index `<= @min(limit, s.len)` that sits on a UTF-8 codepoint boundary.
fn utf8_floor(s: []const u8, limit: usize) usize {
    if (limit >= s.len) return s.len;
    var end = limit;
    while (end > 0 and (s[end] & 0xC0) == 0x80) {
        end -= 1;
    }
    return end;
}

fn maybe_slice(val: CellValue, full_text: bool, limits: QueryLimits) CellValue {
    const cap: usize = if (full_text)
        limits.body_bytes_max orelse return val
    else
        limits.slice_bytes;
    return switch (val) {
        .string => |s| if (s.len > cap) .{ .string = s[0..utf8_floor(s, cap)] } else val,
        else => val,
    };
}

// ---------------------------------------------------------------------------
// Rendering & Store persistence (qid / recall / continue / clone)
// ---------------------------------------------------------------------------

fn render_outcome_issues(bw: *std.Io.Writer, issues: []const Issue) Allocator.Error!void {
    for (issues) |iss| {
        const verb = switch (iss.kind) {
            .column_alias, .files_unread => "",
            else => "ignored ",
        };
        bw.print("note: {s}{s}", .{ verb, iss.message }) catch return error.OutOfMemory;
        if (iss.did_you_mean.len > 0) {
            bw.writeAll(" (did you mean: ") catch return error.OutOfMemory;
            for (iss.did_you_mean, 0..) |s, idx| {
                if (idx > 0) bw.writeAll(", ") catch return error.OutOfMemory;
                bw.writeAll(s) catch return error.OutOfMemory;
            }
            bw.writeAll("?)") catch return error.OutOfMemory;
        }
        bw.writeAll("\n") catch return error.OutOfMemory;
    }
}

fn render_outcome_body(arena: Allocator, outcome: QueryOutcome) Allocator.Error![]const u8 {
    var body_buf: std.Io.Writer.Allocating = .init(arena);
    const bw = &body_buf.writer;
    try render_format(bw, arena, outcome);
    try render_outcome_issues(bw, outcome.issues);
    try render_outcome_footer(bw, arena, outcome);
    return body_buf.written();
}

fn render_outcome(
    scout: *Scout,
    arena: Allocator,
    outcome: QueryOutcome,
    structured: bool,
) Allocator.Error!Result {
    if (outcome.failed) {
        const err_json = try encode_outcome_json(arena, outcome, "");
        return .{
            .text = outcome.error_text,
            .details_json = if (structured) err_json else "",
            .failed = true,
        };
    }

    const limits = active_limits();

    // Compute any inline-cap row shrink BEFORE persisting in Scout.store so stored `next_offset`
    // matches the `next=` cursor printed in `.text` and `continue=qid` never skips or restarts.
    // On `structured=true` calls (Lua `files{}` / `symbols{}` / `db{}`), keep all requested
    // `outcome.page_rows` in `effective` (`details_json` `.rows`) and apply `text_limit` /
    // `inline_cap` only to `text_outcome` so Lua pipelines work on full data without bloating `.text`.
    var effective = outcome;
    var text_outcome = outcome;
    if (outcome.text_limit) |tl| {
        text_outcome.limit = tl;
        if (outcome.page_rows.len > tl) {
            text_outcome.page_rows = outcome.page_rows[0..tl];
            text_outcome.more = outcome.offset + tl < outcome.total or outcome.next_file_index != null;
            text_outcome.next_offset = if (outcome.offset + tl < outcome.total)
                outcome.offset + tl
            else
                null;
        }
    }
    const full_body_text = try render_outcome_body(arena, text_outcome);
    var body_text = full_body_text;
    var shrunk_cap: ?usize = null;
    if (limits.inline_bytes) |inline_cap| {
        const probe_qid = if (scout.store != null) "s0000-00" else "";
        const probe_text = try format_rendered_text(
            arena,
            text_outcome,
            probe_qid,
            body_text,
            null,
        );
        if (probe_text.len > inline_cap and text_outcome.page_rows.len > 1) {
            const text_base = text_outcome;
            var lo: usize = 1;
            var hi: usize = text_base.page_rows.len - 1;
            var best_outcome = text_base;
            best_outcome.page_rows = text_base.page_rows[0..1];
            best_outcome.more = true;
            best_outcome.next_offset = text_base.offset + 1;
            var best_body = try render_outcome_body(arena, best_outcome);
            while (lo <= hi) {
                const mid = lo + (hi - lo) / 2;
                var candidate = text_base;
                candidate.page_rows = text_base.page_rows[0..mid];
                candidate.more = true;
                candidate.next_offset = text_base.offset + mid;
                const cand_body = try render_outcome_body(arena, candidate);
                const cand_text = try format_rendered_text(
                    arena,
                    candidate,
                    probe_qid,
                    cand_body,
                    inline_cap,
                );
                if (cand_text.len <= inline_cap) {
                    best_outcome = candidate;
                    best_body = cand_body;
                    lo = mid + 1;
                } else {
                    if (mid == 1) {
                        best_outcome = candidate;
                        best_body = cand_body;
                        break;
                    }
                    hi = mid - 1;
                }
            }
            text_outcome = best_outcome;
            body_text = best_body;
            shrunk_cap = inline_cap;
            const has_explicit_limit = outcome.request == .object and
                outcome.request.object.get("limit") != null;
            if (!structured or (!has_explicit_limit and outcome.text_limit == null)) {
                effective = best_outcome;
            }
        }
    }

    // Persist in Scout.store so caller gets a `qid` handle for recall/refinement/continue/clone.
    // When `text_limit` decouples Lua `.rows` from `.text`, store `text_outcome` so model-driven
    // `continue=qid` resumes right after the rows printed in `.text`.
    var qid: []const u8 = "";
    const store_outcome = if (outcome.text_limit != null) text_outcome else effective;
    const payload_json = try encode_store_payload(arena, store_outcome);
    if (scout.store) |store| {
        const scope = if (store_outcome.roots.len > 0)
            try std.mem.join(arena, ", ", store_outcome.roots)
        else
            store_outcome.entity_name;
        const files = try collect_record_files(arena, store_outcome.all_rows);
        if (try store.put(arena, .{
            .session = scout.session,
            .scope = scope,
            .text = full_body_text,
            .request_json = payload_json,
            .roots = store_outcome.roots,
            .files = files,
        }, scout.now_ms())) |short| {
            qid = short;
        }
    }
    var rendered_text = try format_rendered_text(arena, text_outcome, qid, body_text, shrunk_cap);
    if (limits.inline_bytes) |inline_cap| {
        if (rendered_text.len > inline_cap) {
            rendered_text = try trim_to_inline_cap(arena, rendered_text, inline_cap);
        }
    }

    const details_json = if (structured)
        try encode_outcome_json(arena, effective, qid)
    else
        "";

    return .{
        .text = rendered_text,
        .details_json = details_json,
    };
}

fn render_outcome_footer(
    bw: *std.Io.Writer,
    arena: Allocator,
    outcome: QueryOutcome,
) Allocator.Error!void {
    if (outcome.test_note.len > 0) {
        bw.print("{s}\n", .{outcome.test_note}) catch return error.OutOfMemory;
    }
    if (outcome.fallback_notes.len == 1) {
        bw.print("fallback: {s}\n", .{outcome.fallback_notes[0]}) catch return error.OutOfMemory;
    } else if (outcome.fallback_notes.len > 1) {
        bw.writeAll("fallback:\n") catch return error.OutOfMemory;
        for (outcome.fallback_notes) |note| {
            bw.print("  - {s}\n", .{note}) catch return error.OutOfMemory;
        }
        if (outcome.fallback_files > outcome.fallback_notes.len) {
            bw.print("  - ... and {d} more fallback files\n", .{
                outcome.fallback_files - outcome.fallback_notes.len,
            }) catch return error.OutOfMemory;
        }
    }
    if (outcome.fallback_rows.len > 0) {
        var fb_outcome = outcome;
        fb_outcome.page_rows = outcome.fallback_rows;
        if (fb_outcome.columns.len == 0) {
            fb_outcome.columns = try row_keys(arena, outcome.fallback_rows[0]);
        }
        try render_toon_table(bw, arena, fb_outcome);
    }
}

fn format_rendered_text(
    arena: Allocator,
    outcome: QueryOutcome,
    qid: []const u8,
    body_text: []const u8,
    inline_cap: ?usize,
) Allocator.Error![]const u8 {
    var final_text: std.Io.Writer.Allocating = .init(arena);
    const fw = &final_text.writer;
    // fx2 `sum` + `shown` header lines.
    fw.print("summary: {s} ({d} {s}", .{
        outcome.entity_name,
        outcome.total,
        if (outcome.total == 1) "row" else "rows",
    }) catch return error.OutOfMemory;
    if (qid.len > 0) fw.print(", qid={s}", .{qid}) catch return error.OutOfMemory;
    if (outcome.partial) |reason| {
        fw.print(", partial=true, partial_reason={t}", .{reason}) catch return error.OutOfMemory;
    }
    if (outcome.files_unread > 0) {
        fw.print(", files_unread={d}", .{outcome.files_unread}) catch return error.OutOfMemory;
    }
    if (outcome.fallback_files > 0) {
        fw.print(", coverage={s} fallback_files={d}", .{
            @tagName(outcome.coverage),
            outcome.fallback_files,
        }) catch return error.OutOfMemory;
    }
    fw.writeAll(")\n") catch return error.OutOfMemory;
    if (outcome.total == 0) {
        // No row: the line says so in words, and says when the result has no qid to pass on.
        fw.writeAll(if (qid.len > 0)
            "shown: none (0 rows matched)\n"
        else
            "shown: none (0 rows matched; no qid, so .qid is nil)\n") catch
            return error.OutOfMemory;
    } else if (!outcome.more and outcome.offset == 0 and outcome.page_rows.len == outcome.total) {
        fw.writeAll("shown: all\n") catch return error.OutOfMemory;
    } else if (outcome.next_offset) |no| {
        if (qid.len > 0) {
            if (inline_cap) |cap| {
                fw.print("shown: {d} of {d} (limit={d}, continue=\"{s}\", inline_cap={d}B)\n", .{
                    outcome.page_rows.len,
                    outcome.total,
                    outcome.limit,
                    qid,
                    cap,
                }) catch return error.OutOfMemory;
            } else {
                fw.print("shown: {d} of {d} (limit={d}, continue=\"{s}\")\n", .{
                    outcome.page_rows.len,
                    outcome.total,
                    outcome.limit,
                    qid,
                }) catch return error.OutOfMemory;
            }
        } else if (inline_cap) |cap| {
            fw.print("shown: {d} of {d} (limit={d}, offset={d}, inline_cap={d}B)\n", .{
                outcome.page_rows.len,
                outcome.total,
                outcome.limit,
                no,
                cap,
            }) catch return error.OutOfMemory;
        } else {
            fw.print("shown: {d} of {d} (limit={d}, offset={d})\n", .{
                outcome.page_rows.len,
                outcome.total,
                outcome.limit,
                no,
            }) catch return error.OutOfMemory;
        }
    } else if (outcome.next_file_index) |nf| {
        fw.print("shown: {d} of {d}+ (next_file={d})\n", .{
            outcome.page_rows.len,
            outcome.total,
            nf,
        }) catch return error.OutOfMemory;
    } else {
        fw.print("shown: {d} of {d} (limit={d})\n", .{
            outcome.page_rows.len,
            outcome.total,
            outcome.limit,
        }) catch return error.OutOfMemory;
    }
    fw.writeAll(body_text) catch return error.OutOfMemory;
    return final_text.written();
}

fn trim_to_inline_cap(
    arena: Allocator,
    text: []const u8,
    inline_cap: usize,
) Allocator.Error![]const u8 {
    if (text.len <= inline_cap) return text;
    const suffix = "\n... (inline budget cap reached; narrow select or paginate)\n";
    if (inline_cap <= suffix.len) return text[0..utf8_floor(text, inline_cap)];
    const keep = utf8_floor(text, inline_cap - suffix.len);
    const cut = std.mem.findScalarLast(u8, text[0..keep], '\n') orelse keep;
    return std.mem.concat(arena, u8, &.{ text[0..cut], suffix });
}

fn render_format(w: *std.Io.Writer, arena: Allocator, o: QueryOutcome) Allocator.Error!void {
    switch (o.format) {
        .table => {
            try render_toon_table(w, arena, o);
        },
        .rows => {
            try write_rows_json(w, o.page_rows, .printed);
            w.writeAll("\n") catch return error.OutOfMemory;
        },
        .values => {
            const col = if (o.columns.len > 0) o.columns[0] else "";
            w.writeAll("[") catch return error.OutOfMemory;
            for (o.page_rows, 0..) |row, i| {
                if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
                const cell = row.get(col) orelse CellValue.null;
                try write_cell_json(w, cell);
            }
            w.writeAll("]\n") catch return error.OutOfMemory;
        },
        .map => {
            const key_col = if (o.map_by.len > 0)
                o.map_by
            else if (o.columns.len > 0)
                o.columns[0]
            else
                "";
            w.writeAll("{") catch return error.OutOfMemory;
            for (o.page_rows, 0..) |row, i| {
                if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
                const kcell = row.get(key_col) orelse CellValue.null;
                const kstr = try kcell.format_text(arena);
                w.print("{f}:", .{std.json.fmt(kstr, .{})}) catch return error.OutOfMemory;
                if (o.map_value.len > 0) {
                    const vcell = row.get(o.map_value) orelse CellValue.null;
                    try write_cell_json(w, vcell);
                } else {
                    try write_row_json(w, row, .printed);
                }
            }
            w.writeAll("}\n") catch return error.OutOfMemory;
        },
        .grouped => {
            const key_col = if (o.map_by.len > 0)
                o.map_by
            else if (o.group_by.len > 0)
                o.group_by[0]
            else if (o.columns.len > 0)
                o.columns[0]
            else
                "";
            var groups: std.array_hash_map.String(std.ArrayList(Row)) = .empty;
            for (o.page_rows) |row| {
                const kcell = row.get(key_col) orelse CellValue.null;
                const kstr = try kcell.format_text(arena);
                const gop = try groups.getOrPut(arena, kstr);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(arena, row);
            }
            w.writeAll("{") catch return error.OutOfMemory;
            var git = groups.iterator();
            var idx: usize = 0;
            while (git.next()) |entry| : (idx += 1) {
                if (idx > 0) w.writeAll(",") catch return error.OutOfMemory;
                w.print("{f}:", .{
                    std.json.fmt(entry.key_ptr.*, .{}),
                }) catch return error.OutOfMemory;
                try write_rows_json(w, entry.value_ptr.items, .printed);
            }
            w.writeAll("}\n") catch return error.OutOfMemory;
        },
        .summary => {
            w.print(
                "entity={s} total={d} shown={d} scanned={d} parsed={d} skipped_prefilter={d}\n",
                .{
                    o.entity_name,
                    o.total,
                    o.page_rows.len,
                    o.files_scanned,
                    o.files_parsed,
                    o.files_skipped_prefilter,
                },
            ) catch return error.OutOfMemory;
        },
    }
}

fn collect_record_files(arena: Allocator, rows: []const Row) Allocator.Error![]const Store.File {
    var out: std.ArrayList(Store.File) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    for (rows) |row| {
        if (out.items.len >= Store.ACCESS_PATHS_MAX) break;
        const cell = row.get("path") orelse continue;
        if (cell != .string or cell.string.len == 0) continue;
        if (seen.contains(cell.string)) continue;
        try seen.put(arena, cell.string, {});
        try out.append(arena, .{ .path = cell.string, .version = null });
    }
    return out.items;
}

fn encode_outcome_json(
    arena: Allocator,
    o: QueryOutcome,
    qid: []const u8,
) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("{") catch return error.OutOfMemory;
    if (o.id.len > 0) {
        w.print("\"id\":{f},", .{std.json.fmt(o.id, .{})}) catch return error.OutOfMemory;
    }
    if (qid.len > 0) {
        w.print("\"qid\":{f},", .{std.json.fmt(qid, .{})}) catch return error.OutOfMemory;
    }
    w.print("\"from\":{f},\"count\":{d},\"total\":{d},\"partial\":{},\"more\":{}", .{
        std.json.fmt(o.entity_name, .{}),
        o.page_rows.len,
        o.total,
        o.partial != null,
        o.more,
    }) catch return error.OutOfMemory;
    if (o.totals_rows) |tr| {
        if (o.group_by.len > 0) {
            w.print(",\"totals\":{{\"rows\":{d},\"files\":{d},\"groups\":{d}}}", .{
                tr,
                o.totals_files orelse 0,
                o.total,
            }) catch return error.OutOfMemory;
        } else {
            w.print(",\"totals\":{{\"rows\":{d},\"files\":{d}}}", .{
                tr,
                o.totals_files orelse 0,
            }) catch return error.OutOfMemory;
        }
    }
    if (o.partial) |reason| {
        w.print(",\"partial_reason\":\"{t}\"", .{reason}) catch return error.OutOfMemory;
    }
    if (o.files_unread > 0) {
        w.print(",\"files_unread\":{d}", .{o.files_unread}) catch return error.OutOfMemory;
    }
    if (o.offset > 0) {
        w.print(",\"offset\":{d}", .{o.offset}) catch return error.OutOfMemory;
    }
    if (o.start_file_index > 0) {
        w.print(",\"start_file\":{d}", .{o.start_file_index}) catch return error.OutOfMemory;
    }
    if (o.next_offset) |no| {
        w.print(",\"next\":{d}", .{no}) catch return error.OutOfMemory;
    } else if (o.next_file_index) |nf| {
        w.print(",\"next_file\":{d}", .{nf}) catch return error.OutOfMemory;
    }
    w.print(
        ",\"files_scanned\":{d},\"files_parsed\":{d},\"files_skipped_prefilter\":{d}" ++
            ",\"coverage\":{f},\"fallback_files\":{d}",
        .{
            o.files_scanned,
            o.files_parsed,
            o.files_skipped_prefilter,
            std.json.fmt(@tagName(o.coverage), .{}),
            o.fallback_files,
        },
    ) catch return error.OutOfMemory;
    if (o.test_note.len > 0) {
        w.print(",\"test_note\":{f}", .{std.json.fmt(o.test_note, .{})}) catch
            return error.OutOfMemory;
    }
    if (o.fallback_notes.len > 0) {
        w.writeAll(",\"fallback_notes\":[") catch return error.OutOfMemory;
        for (o.fallback_notes, 0..) |note, i| {
            if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
            w.print("{f}", .{std.json.fmt(note, .{})}) catch return error.OutOfMemory;
        }
        w.writeAll("]") catch return error.OutOfMemory;
    }
    if (o.failed) {
        w.print(",\"failed\":true,\"error\":{f}", .{
            std.json.fmt(o.error_text, .{}),
        }) catch return error.OutOfMemory;
    }
    w.writeAll(",\"rows\":") catch return error.OutOfMemory;
    try write_rows_json(w, o.page_rows, .details);
    if (o.all_rows.len > o.page_rows.len) {
        try write_all_paths_json(arena, w, o.all_rows);
    }
    if (o.fallback_rows.len > 0) {
        w.writeAll(",\"fallback_rows\":") catch return error.OutOfMemory;
        try write_rows_json(w, o.fallback_rows, .details);
    }
    w.writeAll(",\"issues\":[") catch return error.OutOfMemory;
    for (o.issues, 0..) |iss, i| {
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print("{{\"kind\":{f},\"message\":{f},\"did_you_mean\":[", .{
            std.json.fmt(@tagName(iss.kind), .{}),
            std.json.fmt(iss.message, .{}),
        }) catch return error.OutOfMemory;
        for (iss.did_you_mean, 0..) |s, j| {
            if (j > 0) w.writeAll(",") catch return error.OutOfMemory;
            w.print("{f}", .{std.json.fmt(s, .{})}) catch return error.OutOfMemory;
        }
        w.writeAll("]}") catch return error.OutOfMemory;
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    return out.written();
}
const ALL_PATHS_JSON_MAX: usize = 512;

fn write_all_paths_json(
    arena: Allocator,
    w: *std.Io.Writer,
    rows: []const Row,
) Allocator.Error!void {
    var seen: std.hash_map.String(void) = .empty;
    var count: usize = 0;
    w.writeAll(",\"all_paths\":[") catch return error.OutOfMemory;
    for (rows) |row| {
        if (count >= ALL_PATHS_JSON_MAX) break;
        const cell = row.get("path") orelse continue;
        if (cell != .string or cell.string.len == 0) continue;
        if (seen.contains(cell.string)) continue;
        try seen.put(arena, cell.string, {});
        if (count > 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print("{f}", .{std.json.fmt(cell.string, .{})}) catch return error.OutOfMemory;
        count += 1;
    }
    w.writeAll("]") catch return error.OutOfMemory;
}

fn encode_store_payload(arena: Allocator, o: QueryOutcome) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("{\"entity\":") catch return error.OutOfMemory;
    w.print("{f},\"request\":{f},\"start_file_index\":{d}", .{
        std.json.fmt(o.entity_name, .{}),
        std.json.fmt(o.request, .{}),
        o.start_file_index,
    }) catch return error.OutOfMemory;
    if (o.next_file_index) |nf| {
        w.print(",\"next_file_index\":{d}", .{nf}) catch return error.OutOfMemory;
    }
    if (o.next_offset) |no| {
        w.print(",\"next_offset\":{d}", .{no}) catch return error.OutOfMemory;
    }
    w.writeAll(",\"rows\":[") catch return error.OutOfMemory;
    for (o.all_rows, 0..) |row, i| {
        if (out.written().len >= STORE_PAYLOAD_BYTES_MAX) break;
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        try write_row_json(w, row, .details);
    }
    w.writeAll("]}") catch return error.OutOfMemory;
    return out.written();
}

const HandleRows = union(enum) {
    not_found,
    blocked: []const u8,
    rows: []Row,
};

fn load_handle_rows(
    scout: *Scout,
    arena: Allocator,
    handle_id: []const u8,
) Allocator.Error!HandleRows {
    const store = scout.store orelse return .not_found;
    const got = try store.get(arena, scout.session, handle_id, scout.now_ms());
    if (got.why != .found or got.record.request_json.len == 0) return .not_found;
    if (try check_record_access(scout, arena, got.record, null)) |why| {
        return .{ .blocked = why };
    }
    const saved = std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        got.record.request_json,
        .{},
    ) catch return .not_found;
    if (saved != .object) return .not_found;
    const rows_val = saved.object.get("rows") orelse return .not_found;
    if (rows_val != .array) return .not_found;

    var out: std.ArrayList(Row) = .empty;
    for (rows_val.array.items) |item| {
        if (item != .object) continue;
        var r: Row = .empty;
        var it = item.object.iterator();
        while (it.next()) |entry| {
            const cell: CellValue = switch (entry.value_ptr.*) {
                .null => .null,
                .bool => |b| .{ .boolean = b },
                .integer => |i| .{ .int = i },
                .float => |f| if (std.math.isFinite(f)) .{ .float = f } else .null,
                .string => |s| .{ .string = s },
                .array => |arr| blk: {
                    const list = try arena.alloc(CellValue, arr.items.len);
                    for (arr.items, 0..) |elem, i| {
                        list[i] = switch (elem) {
                            .null => .null,
                            .bool => |b| .{ .boolean = b },
                            .integer => |n| .{ .int = n },
                            .float => |f| if (std.math.isFinite(f)) .{ .float = f } else .null,
                            .string => |s| .{ .string = s },
                            else => .null,
                        };
                    }
                    break :blk .{ .list = list };
                },
                else => .null,
            };
            try r.put(arena, entry.key_ptr.*, cell);
        }
        try out.append(arena, r);
    }
    if (try check_record_access(scout, arena, got.record, out.items)) |why| {
        return .{ .blocked = why };
    }
    return .{ .rows = out.items };
}

/// Whether the JSON of a row is text for the model or details for the next step of a chain.
const RowUse = enum { printed, details };

fn write_rows_json(w: *std.Io.Writer, rows: []const Row, use: RowUse) Allocator.Error!void {
    w.writeAll("[") catch return error.OutOfMemory;
    for (rows, 0..) |row, i| {
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        try write_row_json(w, row, use);
    }
    w.writeAll("]") catch return error.OutOfMemory;
}

fn write_row_json(w: *std.Io.Writer, row: Row, use: RowUse) Allocator.Error!void {
    w.writeAll("{") catch return error.OutOfMemory;
    var it = row.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| {
        if (use == .printed and is_hidden_key(entry.key_ptr.*)) continue;
        defer idx += 1;
        if (idx > 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print("{f}:", .{std.json.fmt(entry.key_ptr.*, .{})}) catch return error.OutOfMemory;
        try write_cell_json(w, entry.value_ptr.*);
    }
    w.writeAll("}") catch return error.OutOfMemory;
}

fn write_cell_json(w: *std.Io.Writer, cell: CellValue) Allocator.Error!void {
    switch (cell) {
        .null => w.writeAll("null") catch return error.OutOfMemory,
        .boolean => |b| w.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
        .int => |i| w.print("{d}", .{i}) catch return error.OutOfMemory,
        .float => |f| if (std.math.isFinite(f))
            w.print("{d:.4}", .{f}) catch return error.OutOfMemory
        else
            w.writeAll("null") catch return error.OutOfMemory,
        .string => |s| w.print("{f}", .{std.json.fmt(s, .{})}) catch return error.OutOfMemory,
        .list => |items| {
            w.writeByte('[') catch return error.OutOfMemory;
            for (items, 0..) |item, i| {
                if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
                try write_cell_json(w, item);
            }
            w.writeByte(']') catch return error.OutOfMemory;
        },
    }
}

fn write_single_line(w: *std.Io.Writer, text: []const u8) Allocator.Error!void {
    for (text) |c| {
        const out_c: u8 = if (c == '\n' or c == '\r' or c == '\t') ' ' else c;
        w.writeByte(out_c) catch return error.OutOfMemory;
    }
}

// ---------------------------------------------------------------------------
// Schema & utility helpers
// ---------------------------------------------------------------------------

pub fn entity_columns(entity: RepoEntity) []const []const u8 {
    return switch (entity) {
        .files => &FILES_COLUMNS,
        .symbols => &SYMBOLS_COLUMNS,
        .calls => &CALLS_COLUMNS,
        .strings => &.{ "path", "line", "value", "enclosing", "text" },
        .comments => &.{ "path", "line", "text", "enclosing", "kind" },
        .imports => &.{ "path", "line", "target", "alias", "text", "test_block" },
        .refs => &.{
            "path", "line", "name",       "enclosing", "enclosing_type",
            "kind", "text", "test_block", "dir",
        },
        .headings => &.{ "path", "line", "level", "text", "parent" },
        .code_blocks => &.{ "path", "line", "end_line", "lang", "text", "heading" },
        .links => &.{ "path", "line", "text", "target", "heading" },
        .pairs => &.{ "path", "line", "key", "key_path", "value", "kind" },
        .ast => &.{ "path", "line", "end_line", "node_kind", "enclosing", "text" },
    };
}

const SYMBOLS_COLUMNS = [_][]const u8{
    "path",       "line", "end_line", "name", "kind", "enclosing", "signature", "text", "lines",
    "test_block", "dir",
};

/// `leaf`, `receiver`, `dir`, `is_external`, `resolved_path`, `test_block` are derived on demand
/// so default `from="calls"` columns stay compact while `where`/`group`/`select` can query them.
const CALLS_COLUMNS = [_][]const u8{
    "path",        "line",          "callee",          "enclosing",  "text",
    "leaf",        "receiver",      "resolved_callee", "test_block", "dir",
    "is_external", "resolved_path", "enclosing_type",
};

/// `target`, `name`, and `dir` are trailing derived columns so default `from="files"` columns
/// stay compact.
const FILES_COLUMNS = [_][]const u8{
    "path",  "lang", "bytes",   "lines",     "ext",   "frecency",
    "mtime", "kind", "ignored", "tree_size", "depth", "target",
    "name",  "dir",
};
/// The columns a query with no rows and no `select` shows; derived trailing cols are omitted.
fn default_columns(entity: RepoEntity) []const []const u8 {
    return switch (entity) {
        .files => FILES_COLUMNS[0 .. FILES_COLUMNS.len - 3],
        .calls => CALLS_COLUMNS[0 .. CALLS_COLUMNS.len - 8],
        .symbols => SYMBOLS_COLUMNS[0 .. SYMBOLS_COLUMNS.len - 3],
        .imports => &.{ "path", "line", "target", "alias", "text" },
        .refs => &.{ "path", "line", "name", "enclosing", "kind", "text" },
        else => entity_columns(entity),
    };
}

pub const split_callee_parts = universal.split_callee_parts;

pub fn is_external_callee(resolved: []const u8) bool {
    const prefixes = [_][]const u8{
        "std.",      "builtin.", "c.",     "sdl.", "vk.",   "gl.",  "posix.", "os.",   "zig.",
        "root.std.", "core.",    "alloc.", "fmt.", "math.", "mem.", "heap.",  "meta.", "debug.",
        "testing.",
    };
    for (prefixes) |p| {
        if (std.mem.startsWith(u8, resolved, p)) return true;
    }
    return false;
}

/// The key that holds the `resolved_path` of a calls row. The details keep it for the next
/// step of a chain; a default row does not print it.
pub const HIDDEN_PATH_KEY = "_resolved_path";

/// The key that holds the `test_block` of a row, for the same reason. Absent or null: no syntax
/// tree gave the row, so nobody knows.
pub const HIDDEN_BLOCK_KEY = "_test_block";

fn is_hidden_key(key: []const u8) bool {
    return std.mem.eql(u8, key, HIDDEN_PATH_KEY) or std.mem.eql(u8, key, HIDDEN_BLOCK_KEY);
}

pub fn block_cell(test_block: ?bool) CellValue {
    return if (test_block) |inside| .{ .boolean = inside } else .null;
}

fn file_basename(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return path;
    return std.fs.path.basename(trimmed);
}

pub fn file_dir(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return "";
    return std.fs.path.dirname(trimmed) orelse "";
}

fn string_cell(row: Row, key: []const u8) ?[]const u8 {
    const cell = row.get(key) orelse return null;
    return if (cell == .string) cell.string else null;
}

fn row_cell(row: Row, key: []const u8) CellValue {
    if (row.get(key)) |v| return v;
    if (std.mem.eql(u8, key, "kind")) {
        if (row.get("node_kind")) |v| return v;
    }
    if (std.mem.eql(u8, key, "leaf") or std.mem.eql(u8, key, "receiver")) {
        if (row.get("callee")) |cv| if (cv == .string) {
            const parts = split_callee_parts(cv.string);
            return .{ .string = if (key[0] == 'l') parts.leaf else parts.receiver };
        };
    }
    if (std.mem.eql(u8, key, "is_external")) {
        const rc = row.get("resolved_callee") orelse row.get("callee") orelse return .{ .boolean = false };
        if (rc == .string) return .{ .boolean = is_external_callee(rc.string) };
        return .{ .boolean = false };
    }
    if (std.mem.eql(u8, key, "resolved_path")) {
        return row.get(HIDDEN_PATH_KEY) orelse .{ .string = "" };
    }
    if (std.mem.eql(u8, key, "test_block")) return row.get(HIDDEN_BLOCK_KEY) orelse .null;
    if (std.mem.eql(u8, key, "name")) {
        if (row.get("path")) |pv| if (pv == .string) {
            return .{ .string = file_basename(pv.string) };
        };
    }
    if (std.mem.eql(u8, key, "dir")) {
        if (row.get("path")) |pv| if (pv == .string) {
            return .{ .string = file_dir(pv.string) };
        };
    }
    return .null;
}

/// Merges top-level `kind` and `depth` on `from="files"` into `where` without overwriting
/// explicit `where={kind=..., depth=...}` filters.
fn normalize_files_top_filters(
    arena: Allocator,
    obj: std.json.ObjectMap,
) Allocator.Error!std.json.ObjectMap {
    const top_kind = obj.get("kind");
    const top_depth = obj.get("depth");
    if (top_kind == null and top_depth == null) return obj;
    var fixed = try obj.clone(arena);
    _ = fixed.orderedRemove("kind");
    _ = fixed.orderedRemove("depth");
    var where_obj = if (fixed.get("where")) |wv| switch (wv) {
        .object => |m| try m.clone(arena),
        else => return fixed,
    } else std.json.ObjectMap.empty;
    if (top_kind) |kv| {
        if (where_obj.get("kind") == null) try where_obj.put(arena, "kind", kv);
    }
    if (top_depth) |dv| {
        if (where_obj.get("depth") == null) {
            if (json_nonneg_u32(dv) != null) {
                var bound_obj: std.json.ObjectMap = .empty;
                try bound_obj.put(arena, "le", dv);
                try where_obj.put(arena, "depth", .{ .object = bound_obj });
            } else {
                try where_obj.put(arena, "depth", dv);
            }
        }
    }
    try fixed.put(arena, "where", .{ .object = where_obj });
    return fixed;
}
/// A link's target as the files table shows it: a path under the project root, or only the
/// fact that it leaves the root, so the name of an outside file stays hidden.
const LinkTarget = union(enum) {
    inside: []const u8,
    outside,

    fn text(target: LinkTarget) []const u8 {
        return switch (target) {
            .inside => |path| path,
            .outside => "(outside the project)",
        };
    }
};

/// The folders a `target` query lists links in, and the entries it examines in all of them.
const LINK_FOLDERS_MAX: u32 = 4096;
const LINK_ENTRIES_MAX: u32 = 65_536;

/// Adds a row for each link in the scanned folders. The link is read, never followed.
fn with_link_rows(
    scout: *Scout,
    arena: Allocator,
    sources: []const scout_query.Source,
    roots: []const []const u8,
    glob_pat: []const u8,
    lang_filter: []const u8,
    path_prefix: []const u8,
    view: FilesView,
    rows: []Row,
) Allocator.Error![]Row {
    const disk = scout.access_tree().disk_copy() orelse return rows;
    const root_real = disk.root.realPathFileAlloc(scout.io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return rows,
    };
    var folders: std.array_hash_map.String(void) = .empty;
    for (roots) |root| try folders.put(arena, root, {});
    for (sources) |source| {
        if (folders.count() >= LINK_FOLDERS_MAX) break;
        if (source.kind == .directory) {
            try folders.put(arena, source.path, {});
        } else {
            try folders.put(arena, std.fs.path.dirname(source.path) orelse ".", {});
        }
    }
    var out: std.ArrayList(Row) = .fromOwnedSlice(rows);
    var examined: u32 = 0;
    for (folders.keys()) |folder| {
        const location = disk.locate(folder) orelse continue;
        const dir_path = if (location.path.len == 0) "." else location.path;
        const dir = location.dir.openDir(scout.io, dir_path, .{ .iterate = true }) catch continue;
        defer dir.close(scout.io);
        const dir_real = dir.realPathFileAlloc(scout.io, ".", arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        var it = dir.iterate();
        while (it.next(scout.io) catch null) |entry| {
            if (examined >= LINK_ENTRIES_MAX or out.items.len >= SCAN_ROWS_MAX) return out.items;
            examined += 1;
            if (entry.kind != .sym_link) continue;
            if (entry.name.len == 0 or entry.name[0] == '.') continue;
            const path = if (std.mem.eql(u8, folder, "."))
                try arena.dupe(u8, entry.name)
            else
                try arena.print("{s}/{s}", .{ folder, entry.name });
            if (path_prefix.len > 0 and !std.mem.startsWith(u8, path, path_prefix)) continue;
            if (glob_pat.len > 0 and !glob_match(glob_pat, path)) continue;
            const lang_info = universal.language_for_path(path);
            if (lang_filter.len > 0 and !lang_matches(lang_info, lang_filter)) continue;
            var buffer: [std.fs.max_path_bytes]u8 = undefined;
            const size = dir.readLink(scout.io, entry.name, &buffer) catch continue;
            const target = try link_target(arena, root_real, dir_real, buffer[0..size]);
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = path });
            try r.put(arena, "lang", .{ .string = lang_info.id });
            try r.put(arena, "ext", .{ .string = grammars.extension_of(path) });
            try r.put(arena, "target", .{ .string = target.text() });
            if (view.wide) {
                try put_wide_cells(
                    arena,
                    &r,
                    .link,
                    false,
                    .null,
                    path_depth(link_root(roots, path), path),
                );
            } else {
                try r.put(arena, "kind", .{ .string = @tagName(EntryKind.link) });
            }
            try out.append(arena, r);
        }
    }
    return out.items;
}

/// Resolves the link text against the link's folder by name only: no part of it is opened.
fn link_target(
    arena: Allocator,
    root_real: []const u8,
    dir_real: []const u8,
    link: []const u8,
) Allocator.Error!LinkTarget {
    const resolved = try std.fs.path.resolveAlloc(arena, &.{ dir_real, link });
    if (!std.mem.startsWith(u8, resolved, root_real)) return .outside;
    const rest = resolved[root_real.len..];
    if (rest.len == 0) return .{ .inside = "." };
    if (rest.len < 2 or !std.fs.path.isSep(rest[0])) return .outside;
    return .{ .inside = rest[1..] };
}

/// Clear alias names of columns: the query reads the key as the value when the entity has
/// the value and not the key.
const COLUMN_ALIASES = std.StaticStringMap([]const u8).initComptime(.{
    .{ "size", "bytes" },
    .{ "modified", "mtime" },
    .{ "type", "kind" },
});

/// Each `where`, `group` and `order` column passes, or gets one rewrite per clear alias.
const ALIAS_ROUNDS_MAX: u32 = 8;

const ColumnCheck = union(enum) {
    ok: std.json.ObjectMap,
    fault: query_next.ColumnFault,
};

/// Rewrites clear column aliases in `where`, `group` and `order` with a note, and returns
/// the first column that is neither known nor an alias.
fn resolve_column_aliases(
    arena: Allocator,
    obj_in: std.json.ObjectMap,
    known: []const []const u8,
    issues: *std.ArrayList(Issue),
) Allocator.Error!ColumnCheck {
    const where_logic = comptime std.meta.fieldNames(WhereLogic);
    var order_extra: std.ArrayList([]const u8) = .empty;
    try order_extra.append(arena, "count");
    try order_extra.appendSlice(arena, try query_next.agg_names(arena, obj_in.get("agg")));
    var obj = obj_in;
    var rounds: u32 = 0;
    while (query_next.find_unknown_column(
        obj,
        known,
        where_logic,
        order_extra.items,
        false,
    )) |fault| {
        rounds += 1;
        const target = COLUMN_ALIASES.get(fault.name) orelse return .{ .fault = fault };
        if (!contains_str(known, target) or rounds > ALIAS_ROUNDS_MAX) {
            return .{ .fault = fault };
        }
        obj = try query_next.fix_column(arena, obj, fault.clause, fault.name, target);
        try issues.append(arena, .{
            .kind = .column_alias,
            .message = try std.fmt.allocPrint(arena, "{t} column \"{s}\" read as \"{s}\"", .{
                fault.clause,
                fault.name,
                target,
            }),
        });
    }
    // Another unknown column of `select` is an issue on the rows; this one has a new form.
    if (obj.get("select")) |select| if (select == .array and contains_str(known, "path")) {
        for (select.array.items) |item| {
            if (item != .string or contains_str(known, item.string)) continue;
            if (TestScope.RemovedColumn.of(item.string) == null) continue;
            return .{ .fault = .{ .clause = .select, .name = item.string } };
        }
    };
    return .{ .ok = obj };
}

fn validate_entity_fields(
    arena: Allocator,
    obj: std.json.ObjectMap,
    known: []const []const u8,
    issues: *std.ArrayList(Issue),
) Allocator.Error!void {
    if (obj.get("where")) |wv| {
        if (wv == .object) {
            var it = wv.object.iterator();
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (std.meta.stringToEnum(WhereLogic, k) != null) continue;
                const is_ast_kind_alias = std.mem.eql(u8, k, "kind") and
                    contains_str(known, "node_kind");
                if (!contains_str(known, k) and !is_ast_kind_alias) {
                    const sugg = try ast_query.did_you_mean(arena, k, known, 3);
                    try append_unique_issue(arena, issues, .unknown_column, k, sugg);
                }
            }
        }
    }
    if (obj.get("select")) |sv| {
        if (sv == .array and obj.get("agg") == null) {
            for (sv.array.items) |item| {
                if (item != .string) continue;
                if (!contains_str(known, item.string)) {
                    const sugg = try ast_query.did_you_mean(arena, item.string, known, 3);
                    try append_unique_issue(arena, issues, .unknown_column, item.string, sugg);
                }
            }
        }
    }
}

fn contains_str(list: []const []const u8, needle: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, needle)) return true;
    return false;
}

fn append_unique_issue(
    arena: Allocator,
    issues: *std.ArrayList(Issue),
    kind: IssueKind,
    bad_name: []const u8,
    sugg: []const []const u8,
) Allocator.Error!void {
    const msg = try std.fmt.allocPrint(arena, "{s} \"{s}\"", .{ @tagName(kind), bad_name });
    for (issues.items) |existing| {
        if (std.mem.eql(u8, existing.message, msg)) return;
    }
    try issues.append(arena, .{ .kind = kind, .message = msg, .did_you_mean = sugg });
}

fn format_issue_error(
    arena: Allocator,
    iss: Issue,
    entity_name: []const u8,
) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("Error: ") catch return error.OutOfMemory;
    w.writeAll(iss.message) catch return error.OutOfMemory;
    if (iss.did_you_mean.len > 0) {
        w.writeAll("; did you mean: ") catch return error.OutOfMemory;
        for (iss.did_you_mean, 0..) |s, i| {
            if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(s) catch return error.OutOfMemory;
        }
        w.writeAll("?") catch return error.OutOfMemory;
    }
    w.writeAll("\nNext step: ") catch return error.OutOfMemory;
    const sug = if (iss.did_you_mean.len > 0) iss.did_you_mean[0] else "";
    const target = if (entity_name.len > 0) entity_name else "symbols";
    switch (iss.kind) {
        .unknown_entity => w.print("db{{from=\"{s}\", path=\".\", limit=20}}", .{
            if (sug.len > 0) sug else "symbols",
        }) catch return error.OutOfMemory,
        .unknown_operator => w.print(
            "db{{from=\"{s}\", where={{name={{{s}=\"...\"}}}}}}",
            .{ target, if (sug.len > 0) sug else "contains" },
        ) catch return error.OutOfMemory,
        .unknown_format => w.print("db{{from=\"{s}\", format=\"{s}\"}}", .{
            target,
            if (sug.len > 0) sug else "table",
        }) catch return error.OutOfMemory,
        .unknown_agg => w.print(
            "db{{from=\"{s}\", group=\"kind\", agg={{n={{{s}=\"*\"}}}}}}",
            .{ target, if (sug.len > 0) sug else "count" },
        ) catch return error.OutOfMemory,
        .unknown_field => w.print(
            "db{{from=\"{s}\", {s}=\"...\", limit=20}}",
            .{ target, if (sug.len > 0) sug else "path" },
        ) catch return error.OutOfMemory,
        .unknown_column => w.print(
            "db{{from=\"{s}\", select={{\"{s}\"}}, limit=20}}",
            .{ target, if (sug.len > 0) sug else "name" },
        ) catch return error.OutOfMemory,
        .column_alias, .files_unread => w.print("db{{from=\"{s}\", limit=20}}", .{target}) catch
            return error.OutOfMemory,
        .ast_query_error => w.writeAll(
            "db{from=\"ast\", path=\".\", match=\"(function_declaration) @fn\"}",
        ) catch return error.OutOfMemory,
    }
    return out.written();
}

const RawTailColumn = enum { text, snippet, signature, value };

fn is_raw_tail_column(col: []const u8) bool {
    return std.meta.stringToEnum(RawTailColumn, col) != null;
}

const NoisyTextCol = enum { col };
const PathCol = enum { path };

fn is_noisy_text_column(col: []const u8) bool {
    return std.meta.stringToEnum(NoisyTextCol, col) != null;
}

fn is_path_col(col: []const u8) bool {
    return std.meta.stringToEnum(PathCol, col) != null;
}

fn write_utc_ymd_hm(w: *std.Io.Writer, secs_i64: i64) Allocator.Error!void {
    if (secs_i64 <= 0) {
        w.print("{d}", .{secs_i64}) catch return error.OutOfMemory;
        return;
    }
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(secs_i64) };
    const day = es.getEpochDay();
    const yd = day.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    w.print("{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
    }) catch return error.OutOfMemory;
}

fn write_toon_cell(w: *std.Io.Writer, cell: CellValue, as_raw: bool) Allocator.Error!void {
    switch (cell) {
        .null => w.writeAll(if (as_raw) "-" else "null") catch return error.OutOfMemory,
        .boolean => |b| w.writeAll(if (b) "true" else "false") catch return error.OutOfMemory,
        .int => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
        .float => |f| w.print("{d}", .{f}) catch return error.OutOfMemory,
        .string => |s| {
            if (as_raw) {
                model_text.raw(w, s) catch return error.OutOfMemory;
            } else {
                model_text.cell(w, s) catch return error.OutOfMemory;
            }
        },
        .list => |items| {
            if (!as_raw) w.writeByte('"') catch return error.OutOfMemory;
            w.writeByte('[') catch return error.OutOfMemory;
            for (items, 0..) |item, i| {
                if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
                try write_toon_cell(w, item, true);
            }
            w.writeByte(']') catch return error.OutOfMemory;
            if (!as_raw) w.writeByte('"') catch return error.OutOfMemory;
        },
    }
}

fn all_rows_empty_col(rows: []const Row, col: []const u8) bool {
    for (rows) |row| {
        const cell = row.get(col) orelse continue;
        switch (cell) {
            .null => {},
            .string => |s| if (s.len > 0) return false,
            else => return false,
        }
    }
    return true;
}

fn all_rows_zero_int_col(rows: []const Row, col: []const u8) bool {
    for (rows) |row| {
        const cell = row.get(col) orelse continue;
        switch (cell) {
            .null => {},
            .int => |n| if (n != 0) return false,
            else => return false,
        }
    }
    return true;
}

fn all_rows_same_text_cols(rows: []const Row, col_a: []const u8, col_b: []const u8) bool {
    for (rows) |row| {
        const a = row.get(col_a) orelse CellValue.null;
        const b = row.get(col_b) orelse CellValue.null;
        if (a != .string or b != .string) return false;
        if (!std.mem.eql(u8, a.string, b.string)) return false;
    }
    return true;
}

fn has_column_named(cols: []const []const u8, target: []const u8) bool {
    for (cols) |c| {
        if (std.mem.eql(u8, c, target)) return true;
    }
    return false;
}

fn render_toon_table(w: *std.Io.Writer, arena: Allocator, o: QueryOutcome) Allocator.Error!void {
    if (o.page_rows.len == 0 or o.columns.len == 0) return;

    var has_path = false;
    for (o.columns) |c| {
        if (is_path_col(c)) {
            has_path = true;
            break;
        }
    }

    // `group` + `samehdr` for repo/symbol/call/ref/string/comment/ast rows grouped by "path".
    const is_files_entity = std.meta.stringToEnum(RepoEntity, o.entity_name) == .files;
    const group_by_path = has_path and !is_files_entity and o.group_by.len == 0;
    if (group_by_path) {
        const drop_dup_sig = !o.explicit_select and
            has_column_named(o.columns, "signature") and
            has_column_named(o.columns, "text") and
            all_rows_same_text_cols(o.page_rows, "signature", "text");
        const drop_empty_enclosing = !o.explicit_select and
            has_column_named(o.columns, "enclosing") and
            all_rows_empty_col(o.page_rows, "enclosing");
        var display_cols: std.ArrayList([]const u8) = .empty;
        for (o.columns) |c| {
            if (is_path_col(c) or (!o.explicit_select and is_noisy_text_column(c))) continue;
            if (drop_dup_sig and std.mem.eql(u8, c, "signature")) continue;
            if (drop_empty_enclosing and std.mem.eql(u8, c, "enclosing")) continue;
            try display_cols.append(arena, c);
        }
        if (display_cols.items.len > 0) {
            var groups: std.array_hash_map.String(std.ArrayList(Row)) = .empty;
            for (o.page_rows) |row| {
                const pcell = row.get("path") orelse CellValue.null;
                const pstr = try pcell.format_text(arena);
                const gop = try groups.getOrPut(arena, pstr);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(arena, row);
            }
            const last_is_raw = is_raw_tail_column(display_cols.items[display_cols.items.len - 1]);
            var git = groups.iterator();
            var group_idx: usize = 0;
            while (git.next()) |entry| : (group_idx += 1) {
                model_text.key(w, entry.key_ptr.*) catch return error.OutOfMemory;
                w.print("[{d}]", .{entry.value_ptr.items.len}) catch return error.OutOfMemory;
                if (group_idx == 0) {
                    w.writeByte('{') catch return error.OutOfMemory;
                    for (display_cols.items, 0..) |col, i| {
                        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                        w.writeAll(col) catch return error.OutOfMemory;
                        if (last_is_raw and i + 1 == display_cols.items.len) {
                            w.writeAll(":raw") catch return error.OutOfMemory;
                        }
                    }
                    w.writeByte('}') catch return error.OutOfMemory;
                }
                w.writeAll(":\n") catch return error.OutOfMemory;
                for (entry.value_ptr.items) |row| {
                    w.writeAll("  ") catch return error.OutOfMemory;
                    for (display_cols.items, 0..) |col, i| {
                        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
                        const cell = row.get(col) orelse CellValue.null;
                        const as_raw = last_is_raw and i + 1 == display_cols.items.len;
                        try write_toon_cell(w, cell, as_raw);
                    }
                    w.writeByte('\n') catch return error.OutOfMemory;
                }
            }
            return;
        }
    }

    // Flat tabular TOON: `[N]{col1,col2}:`
    const drop_files_ext = is_files_entity and !o.explicit_select and o.group_by.len == 0;
    const drop_zero_frecency = is_files_entity and !o.explicit_select and
        has_column_named(o.columns, "frecency") and
        all_rows_zero_int_col(o.page_rows, "frecency");
    var cols: std.ArrayList([]const u8) = .empty;
    for (o.columns) |c| {
        if (!o.explicit_select and is_noisy_text_column(c)) continue;
        if (drop_files_ext and std.mem.eql(u8, c, "ext")) continue;
        if (drop_zero_frecency and std.mem.eql(u8, c, "frecency")) continue;
        try cols.append(arena, c);
    }
    if (cols.items.len == 0) try cols.appendSlice(arena, o.columns);
    const last_is_raw = is_raw_tail_column(cols.items[cols.items.len - 1]);
    w.print("[{d}]{{", .{o.page_rows.len}) catch return error.OutOfMemory;
    for (cols.items, 0..) |col, i| {
        if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll(col) catch return error.OutOfMemory;
        if (last_is_raw and i + 1 == cols.items.len) {
            w.writeAll(":raw") catch return error.OutOfMemory;
        }
    }
    w.writeAll("}:\n") catch return error.OutOfMemory;
    for (o.page_rows) |row| {
        w.writeAll("  ") catch return error.OutOfMemory;
        for (cols.items, 0..) |col, i| {
            if (i != 0) w.writeByte(',') catch return error.OutOfMemory;
            const cell = row.get(col) orelse CellValue.null;
            if (is_files_entity and !o.explicit_select and std.mem.eql(u8, col, "mtime") and cell == .int) {
                try write_utc_ymd_hm(w, cell.int);
                continue;
            }
            const as_raw = last_is_raw and i + 1 == cols.items.len;
            try write_toon_cell(w, cell, as_raw);
        }
        w.writeByte('\n') catch return error.OutOfMemory;
    }
}

fn has_fatal_where_issue(issues: []const Issue) bool {
    for (issues) |iss| {
        if (iss.kind == .unknown_operator or iss.kind == .unknown_agg) return true;
    }
    return false;
}

const ZeroHitFallback = struct {
    rows: []Row,
    note: []const u8,
};

const FALLBACK_HITS_MAX: usize = 10;
const FALLBACK_NEARBY_MAX: usize = 5;

fn collect_search_terms(
    arena: Allocator,
    obj: std.json.ObjectMap,
    terms: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const top_keys = [_][]const u8{ "contains", "literal", "match" };
    for (top_keys) |k| {
        if (obj.get(k)) |v| {
            if (v == .string and v.string.len > 0) try terms.append(arena, v.string);
        }
    }
    if (obj.get("where")) |wv| {
        if (wv == .object) {
            var it = wv.object.iterator();
            while (it.next()) |entry| {
                if (std.meta.stringToEnum(WhereOp, entry.key_ptr.*) == .not) continue;
                const v = entry.value_ptr.*;
                switch (v) {
                    .string => |s| if (s.len > 0) try terms.append(arena, s),
                    .array => |arr| for (arr.items) |it_val| {
                        if (it_val == .string and it_val.string.len > 0) {
                            try terms.append(arena, it_val.string);
                        }
                    },
                    .object => |ops| {
                        var oit = ops.iterator();
                        while (oit.next()) |oentry| {
                            if (std.meta.stringToEnum(WhereOp, oentry.key_ptr.*)) |op_tag| {
                                if (is_negated_where_op(op_tag)) continue;
                            }
                            switch (oentry.value_ptr.*) {
                                .string => |s| if (s.len > 0) try terms.append(arena, s),
                                .array => |arr| for (arr.items) |it_val| {
                                    if (it_val == .string and it_val.string.len > 0) {
                                        try terms.append(arena, it_val.string);
                                    }
                                },
                                else => {},
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }
}
const WildcardKind = enum {
    sql_like,
    glob,
};

const WildcardGuess = struct {
    col: []const u8,
    raw: []const u8,
    core: []const u8,
    kind: WildcardKind,
};

fn classify_plain_wildcard(s: []const u8) ?WildcardKind {
    if (std.mem.findScalar(u8, s, '%') != null) return .sql_like;
    if (std.mem.findScalar(u8, s, '*') != null) return .glob;
    return null;
}

fn strip_wildcard_core(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, "%*");
}

fn find_plain_where_wildcard(obj: std.json.ObjectMap) ?WildcardGuess {
    const wv = obj.get("where") orelse return null;
    if (wv != .object) return null;
    var it = wv.object.iterator();
    while (it.next()) |entry| {
        const col = entry.key_ptr.*;
        if (std.meta.stringToEnum(WhereLogic, col) != null) continue;
        if (entry.value_ptr.* != .string) continue;
        const raw = entry.value_ptr.string;
        const kind = classify_plain_wildcard(raw) orelse continue;
        const core = strip_wildcard_core(raw);
        if (core.len == 0) continue;
        return .{ .col = col, .raw = raw, .core = core, .kind = kind };
    }
    return null;
}

fn format_wildcard_hint(arena: Allocator, guess: WildcardGuess) Allocator.Error![]const u8 {
    const plain_core = std.mem.findAny(u8, guess.core, "%*_?") == null;
    return switch (guess.kind) {
        .sql_like => if (plain_core)
            try std.fmt.allocPrint(
                arena,
                "plain string where={{{s}=\"{s}\"}} matches literally (not SQL LIKE); " ++
                    "use where={{{s}={{like=\"{s}\"}}}} or where={{{s}={{contains=\"{s}\"}}}}",
                .{ guess.col, guess.raw, guess.col, guess.raw, guess.col, guess.core },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "plain string where={{{s}=\"{s}\"}} matches literally (not SQL LIKE); " ++
                    "use where={{{s}={{like=\"{s}\"}}}}",
                .{ guess.col, guess.raw, guess.col, guess.raw },
            ),
        .glob => if (plain_core)
            try std.fmt.allocPrint(
                arena,
                "plain string where={{{s}=\"{s}\"}} matches literally (not glob); " ++
                    "use glob=\"{s}\" or where={{{s}={{contains=\"{s}\"}}}}",
                .{ guess.col, guess.raw, guess.raw, guess.col, guess.core },
            )
        else
            try std.fmt.allocPrint(
                arena,
                "plain string where={{{s}=\"{s}\"}} matches literally (not glob); " ++
                    "use glob=\"{s}\"",
                .{ guess.col, guess.raw, guess.raw },
            ),
    };
}

fn fallback_term_matches(txt: []const u8, term: []const u8) bool {
    if (contains_ci(txt, term)) return true;
    const kind = classify_plain_wildcard(term) orelse return false;
    const matched_pat = switch (kind) {
        .sql_like => sql_like(term, txt),
        .glob => glob_match(term, txt),
    };
    if (matched_pat) return true;
    const core = strip_wildcard_core(term);
    if (core.len > 0 and std.mem.findAny(u8, core, "%*_?") == null) {
        return contains_ci(txt, core);
    }
    return false;
}

fn is_negated_where_op(op: WhereOp) bool {
    return switch (op) {
        .ne,
        .not_in,
        .not,
        .not_like,
        .not_contains,
        .not_icontains,
        .not_prefix,
        .not_starts_with,
        .not_suffix,
        .not_ends_with,
        .not_match,
        => true,
        else => false,
    };
}

fn build_negated_where(
    arena: Allocator,
    obj: std.json.ObjectMap,
) Allocator.Error!std.json.ObjectMap {
    var out: std.json.ObjectMap = .empty;
    const wv = obj.get("where") orelse return out;
    if (wv != .object) return out;
    var it = wv.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        if (std.meta.stringToEnum(WhereLogic, key) == .not) {
            try out.put(arena, key, val);
            continue;
        }
        if (val != .object) continue;
        var neg_ops: std.json.ObjectMap = .empty;
        var oit = val.object.iterator();
        while (oit.next()) |oe| {
            const op_tag = std.meta.stringToEnum(WhereOp, oe.key_ptr.*) orelse continue;
            if (is_negated_where_op(op_tag)) {
                try neg_ops.put(arena, oe.key_ptr.*, oe.value_ptr.*);
            }
        }
        if (neg_ops.count() > 0) {
            try out.put(arena, key, .{ .object = neg_ops });
        }
    }
    return out;
}

fn build_zero_hit_fallback(
    arena: Allocator,
    pool: []Row,
    obj: std.json.ObjectMap,
) Allocator.Error!ZeroHitFallback {
    var terms: std.ArrayList([]const u8) = .empty;
    try collect_search_terms(arena, obj, &terms);
    if (terms.items.len == 0) return .{ .rows = &.{}, .note = "" };
    const neg_where = try build_negated_where(arena, obj);
    var dummy_issues: std.ArrayList(Issue) = .empty;

    var matched: std.ArrayList(Row) = .empty;
    {
        const search_cols = [_][]const u8{
            "name", "callee", "path", "value", "key", "target", "text", "signature",
        };
        var total_matched: usize = 0;
        for (pool) |row| {
            if (neg_where.count() > 0 and
                !try eval_where(arena, row, .{ .object = neg_where }, &dummy_issues, null))
            {
                continue;
            }
            var hit = false;
            for (search_cols) |col| {
                const cell = row_cell(row, col);
                if (cell == .null) continue;
                const txt = try cell.format_text(arena);
                for (terms.items) |term| {
                    if (fallback_term_matches(txt, term)) {
                        hit = true;
                        break;
                    }
                }
                if (hit) break;
            }
            if (hit) {
                total_matched += 1;
                if (matched.items.len < FALLBACK_HITS_MAX) {
                    try matched.append(arena, row);
                }
            }
        }
        if (matched.items.len > 0) {
            const note = if (total_matched > matched.items.len)
                try std.fmt.allocPrint(
                    arena,
                    "0 exact hits; showing {d} of {d} case-insensitive match(es) " ++
                        "in scope (partial sample)",
                    .{ matched.items.len, total_matched },
                )
            else
                try std.fmt.allocPrint(
                    arena,
                    "0 exact hits; showing {d} case-insensitive match(es) in scope",
                    .{matched.items.len},
                );
            return .{ .rows = matched.items, .note = note };
        }
    }

    return .{ .rows = &.{}, .note = "" };
}
fn append_split_columns(
    arena: Allocator,
    out: *std.ArrayList([]const u8),
    raw: []const u8,
) Allocator.Error!void {
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0) try out.append(arena, trimmed);
    }
}

fn parse_column_list(arena: Allocator, val: ?JsonValue) Allocator.Error![]const []const u8 {
    const v = val orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .string => |s| try append_split_columns(arena, &out, s),
        .array => |arr| for (arr.items) |item| {
            if (item == .string) try append_split_columns(arena, &out, item.string);
        },
        else => {},
    }
    return out.items;
}

fn parse_string_list(arena: Allocator, val: ?JsonValue) Allocator.Error![]const []const u8 {
    const v = val orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .string => |s| if (s.len > 0) try out.append(arena, s),
        .array => |arr| for (arr.items) |item| {
            if (item == .string and item.string.len > 0) try out.append(arena, item.string);
        },
        else => {},
    }
    return out.items;
}

fn row_keys(arena: Allocator, row: Row) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = try .initCapacity(arena, row.count());
    for (row.keys()) |key| {
        if (!is_hidden_key(key)) out.appendAssumeCapacity(key);
    }
    return out.items;
}

const FileSize = struct { bytes: u64, lines: u64 };

/// What a `files` query lists beyond plain file rows.
const FilesView = struct {
    /// Rows carry `kind`, `ignored`, `tree_size`, and `depth`, and folders get rows.
    wide: bool = false,
    /// Entries the walk leaves out (ignore rules, hidden names, unentered folders) get rows.
    ignored: bool = false,

    const WIDE_COLUMNS = [_][]const u8{ "kind", "ignored", "tree_size", "depth" };
    const CLAUSES = [_][]const u8{ "where", "select", "order", "group", "having", "agg" };
    fn of(obj: std.json.ObjectMap) FilesView {
        var view: FilesView = .{};
        for (CLAUSES) |clause| {
            const value = obj.get(clause) orelse continue;
            for (WIDE_COLUMNS) |column| {
                if (json_mentions(value, column, 0)) view.wide = true;
            }
        }
        if (obj.get("where")) |where| view.ignored = json_mentions(where, "ignored", 0);
        return view;
    }
};

/// Nested clause values deeper than this are not searched for a column name.
const MENTION_DEPTH_MAX: u32 = 16;

/// True when `val` names `column`: an object key, or a string such as an `order` entry.
fn json_mentions(val: JsonValue, column: []const u8, depth: u32) bool {
    if (depth >= MENTION_DEPTH_MAX) return false;
    switch (val) {
        .string => |s| return std.mem.eql(u8, parse_order_spec(s).field, column),
        .array => |arr| {
            for (arr.items) |item| {
                if (json_mentions(item, column, depth + 1)) return true;
            }
            return false;
        },
        .object => |map| {
            var it = map.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, column)) return true;
                if (json_mentions(entry.value_ptr.*, column, depth + 1)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// The `kind` of a `files` row.
const EntryKind = enum { file, dir, link };

fn put_wide_cells(
    arena: Allocator,
    row: *Row,
    kind: EntryKind,
    ignored: bool,
    tree_bytes: CellValue,
    depth: u32,
) Allocator.Error!void {
    try row.put(arena, "kind", .{ .string = @tagName(kind) });
    try row.put(arena, "ignored", .{ .boolean = ignored });
    try row.put(arena, "tree_size", tree_bytes);
    try row.put(arena, "depth", .{ .int = @intCast(depth) });
}

fn trim_depth_root(root: []const u8) []const u8 {
    // An absolute root keeps its first '/': the paths under it start with it too. Without
    // it no path is under the root, and each depth counts from the top of the disk.
    var s = std.mem.trimEnd(u8, root, "/");
    if (!std.fs.path.isAbsolute(root)) s = std.mem.trimStart(u8, s, "/");
    if (std.mem.startsWith(u8, s, "./")) s = s[2..];
    if (std.mem.eql(u8, s, ".")) return "";
    return s;
}

/// 1-based entry depth relative to `root` (matching `grep{depth=N}`): direct children have
/// depth 1, their children depth 2, and so on.
pub fn path_depth(root: []const u8, path: []const u8) u32 {
    const norm_root = trim_depth_root(root);
    const rel = if (norm_root.len > 0 and
        std.mem.startsWith(u8, path, norm_root) and
        path.len > norm_root.len and
        path[norm_root.len] == '/')
        path[norm_root.len + 1 ..]
    else
        path;
    const trimmed = std.mem.trim(u8, rel, "/");
    if (trimmed.len == 0) return 0;
    var depth: u32 = 1;
    for (trimmed) |ch| {
        if (ch == '/') depth += 1;
    }
    return depth;
}

fn link_root(roots: []const []const u8, path: []const u8) []const u8 {
    for (roots) |root| {
        const norm = trim_depth_root(root);
        if (norm.len == 0) continue;
        if (std.mem.startsWith(u8, path, norm) and
            path.len > norm.len and
            path[norm.len] == '/')
        {
            return norm;
        }
    }
    return "";
}
const PathStat = struct { bytes: u64, mtime_s: i64 };

/// The size and modification time of `path`, with no link followed at the last part. Null
/// when the tree is not on disk or the path does not stat.
fn stat_path(scout: *Scout, path: []const u8) ?PathStat {
    const disk = scout.access_tree().disk_copy() orelse return null;
    const location = disk.locate(path) orelse return null;
    const stat = location.dir.statFile(scout.io, location.path, .{
        .follow_symlinks = false,
    }) catch return null;
    return .{
        .bytes = stat.size,
        .mtime_s = @intCast(@divFloor(stat.mtime.nanoseconds, std.time.ns_per_s)),
    };
}

fn mtime_cell(scout: *Scout, path: []const u8) CellValue {
    const stat = stat_path(scout, path) orelse return .null;
    return .{ .int = stat.mtime_s };
}

/// Entries all `tree_size` walks of one query list at most.
const TREE_SIZE_ENTRIES_MAX: u32 = 100_000;
/// Entries one listing of a walked folder gives to the ignored rows at most.
const IGNORED_LIST_ENTRIES_MAX: u32 = 4096;

/// The entry budget that the `tree_size` walks of one query share.
const TreeBudget = struct {
    entries_left: u32 = TREE_SIZE_ENTRIES_MAX,
    /// A walk stopped at the budget: its folder has no size.
    cut: bool = false,
};

fn child_path(arena: Allocator, folder: []const u8, name: []const u8) Allocator.Error![]const u8 {
    if (std.mem.eql(u8, folder, ".")) return arena.dupe(u8, name);
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ folder, name });
}

/// The bytes of the files under folder `root`, each from a stat; ignored and hidden entries
/// count too. Null when the tree is not on disk or the budget ran out.
fn tree_size(scout: *Scout, root: []const u8, budget: *TreeBudget) Allocator.Error!?u64 {
    const tree = scout.access_tree();
    if (tree.disk_copy() == null) return null;
    var scratch_state: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();
    // Each folder on the stack is an entry the budget already paid for.
    var stack: std.ArrayList([]const u8) = .empty;
    try stack.append(scratch, root);
    var total: u64 = 0;
    while (stack.pop()) |folder| {
        const listing = try tree.list(scratch, folder, budget.entries_left);
        assert(listing.examined <= budget.entries_left);
        budget.entries_left -= listing.examined;
        if (listing.cut) {
            budget.cut = true;
            return null;
        }
        for (listing.entries) |entry| {
            const path = try child_path(scratch, folder, entry.name);
            if ((try tree.denied(scratch, path)).len > 0) continue;
            switch (entry.kind) {
                .directory => try stack.append(scratch, path),
                .file => if (stat_path(scout, path)) |stat| {
                    total += stat.bytes;
                },
            }
        }
    }
    return total;
}

fn maybe_folder_row(
    scout: *Scout,
    arena: Allocator,
    root: []const u8,
    path: []const u8,
    ignored: bool,
    where_prefilter: ?JsonValue,
    need_tree_size: bool,
    budget: *TreeBudget,
) Allocator.Error!?Row {
    var r: Row = .empty;
    try r.put(arena, "path", .{ .string = path });
    try r.put(arena, "lang", .{ .string = "" });
    try r.put(arena, "bytes", .null);
    try r.put(arena, "lines", .null);
    try r.put(arena, "ext", .{ .string = "" });
    try r.put(arena, "frecency", .{ .int = 0 });
    try r.put(arena, "mtime", .null);
    try put_wide_cells(arena, &r, .dir, ignored, .null, path_depth(root, path));
    if (where_prefilter) |wv| {
        if (try eval_where_partial(arena, r, wv, .{
            .mtime = true,
            .tree_size = true,
        }) == .no) {
            return null;
        }
    }
    try r.put(arena, "mtime", mtime_cell(scout, path));
    if (where_prefilter) |wv| {
        if (try eval_where_partial(arena, r, wv, .{ .tree_size = true }) == .no) {
            return null;
        }
    }
    if (need_tree_size) {
        const size: CellValue = if (try tree_size(scout, path, budget)) |bytes|
            .{ .int = @intCast(@min(bytes, std.math.maxInt(i64))) }
        else
            .null;
        try r.put(arena, "tree_size", size);
    }
    return r;
}

/// Rows for the entries the walk left out under each walked folder: ignored, hidden and
/// unentered names. They are listed, not entered.
fn append_ignored_rows(
    scout: *Scout,
    arena: Allocator,
    sources: []const scout_query.Source,
    glob_pat: []const u8,
    path_prefix: []const u8,
    where_prefilter: ?JsonValue,
    need_tree_size: bool,
    budget: *TreeBudget,
    rows: *std.ArrayList(Row),
) Allocator.Error!void {
    const tree = scout.access_tree();
    var walked: std.hash_map.String(void) = .empty;
    for (sources) |src| try walked.put(arena, src.path, {});
    for (sources) |src| {
        if (src.kind != .directory) continue;
        const listing = try tree.list(arena, src.path, IGNORED_LIST_ENTRIES_MAX);
        if (listing.cut) budget.cut = true;
        for (listing.entries) |entry| {
            const path = try child_path(arena, src.path, entry.name);
            if (walked.contains(path)) continue;
            if (path_prefix.len > 0 and !std.mem.startsWith(u8, path, path_prefix)) continue;
            if (glob_pat.len > 0 and !glob_match(glob_pat, path)) continue;
            if ((try tree.denied(arena, path)).len > 0) continue;
            switch (entry.kind) {
                .directory => {
                    if (try maybe_folder_row(
                        scout,
                        arena,
                        src.root,
                        path,
                        true,
                        where_prefilter,
                        need_tree_size,
                        budget,
                    )) |row| {
                        try rows.append(arena, row);
                    }
                },
                .file => {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = path });
                    try r.put(arena, "lang", .{ .string = universal.language_for_path(path).id });
                    try r.put(arena, "bytes", .null);
                    try r.put(arena, "lines", .null);
                    try r.put(arena, "ext", .{ .string = grammars.extension_of(path) });
                    try r.put(arena, "frecency", .{ .int = 0 });
                    try r.put(arena, "mtime", .null);
                    try put_wide_cells(arena, &r, .file, true, .null, path_depth(src.root, path));
                    if (where_prefilter) |wv| {
                        if (try eval_where_partial(arena, r, wv, .{
                            .bytes = true,
                            .mtime = true,
                        }) == .no) {
                            continue;
                        }
                    }
                    const stat = stat_path(scout, path);
                    try r.put(arena, "bytes", if (stat) |s|
                        .{ .int = @intCast(@min(s.bytes, std.math.maxInt(i64))) }
                    else
                        .null);
                    try r.put(arena, "mtime", if (stat) |s| .{ .int = s.mtime_s } else .null);
                    try rows.append(arena, r);
                },
            }
        }
    }
}

/// Files named in an unread note at most.
const UNREAD_NAMES_MAX: usize = 8;

const UnreadCause = enum { over_bound, refused };

fn unread_message(
    arena: Allocator,
    cause: UnreadCause,
    paths: [][]const u8,
) Allocator.Error![]const u8 {
    std.mem.sort([]const u8, paths, {}, string_less);
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    const files = if (paths.len == 1) "file" else "files";
    (switch (cause) {
        .over_bound => w.print(
            "contains did not read {d} {s} over the file byte bound: ",
            .{ paths.len, files },
        ),
        .refused => w.print(
            "{d} {s} not read (the read was refused), so the rows do not cover: ",
            .{ paths.len, files },
        ),
    }) catch return error.OutOfMemory;
    for (paths[0..@min(paths.len, UNREAD_NAMES_MAX)], 0..) |path, index| {
        if (index > 0) w.writeAll(", ") catch return error.OutOfMemory;
        w.writeAll(path) catch return error.OutOfMemory;
    }
    if (paths.len > UNREAD_NAMES_MAX) {
        w.print(", +{d} more", .{paths.len - UNREAD_NAMES_MAX}) catch return error.OutOfMemory;
    }
    return out.written();
}

fn string_less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Bytes `measure_file` reads in one step.
const MEASURE_CHUNK_BYTES = 64 * 1024;
/// Bytes `measure_file` counts lines in at most; past it, a file reports what was counted.
const MEASURE_BYTES_MAX: u64 = 1024 * 1024 * 1024;

/// The bytes and lines of a file the scan did not load, read in chunks, not held whole.
/// A file that does not open measures 0.
fn measure_file(scout: *Scout, arena: Allocator, path: []const u8) Allocator.Error!FileSize {
    const tree = scout.access_tree();
    const disk = tree.disk_copy() orelse {
        // Only test trees are not on disk; their files are small.
        const read = try tree.read(arena, path, std.math.maxInt(u32) - 1);
        return .{ .bytes = read.data.len, .lines = count_lines(read.data) };
    };
    const location = disk.locate(path) orelse return .{ .bytes = 0, .lines = 0 };
    const file = confine.open_regular_path(scout.io, location.dir, location.path) catch
        return .{ .bytes = 0, .lines = 0 };
    defer file.close(scout.io);
    var reader = file.reader(scout.io, &.{});
    var chunk: [MEASURE_CHUNK_BYTES]u8 = undefined;
    var bytes: u64 = 0;
    var newlines: u64 = 0;
    var last_byte: u8 = '\n';
    while (bytes < MEASURE_BYTES_MAX) {
        const n = reader.interface.readSliceShort(&chunk) catch break;
        if (n == 0) break;
        bytes += n;
        newlines += std.mem.countScalar(u8, chunk[0..n], '\n');
        last_byte = chunk[n - 1];
        if (n < chunk.len) break;
    }
    // A last line with no newline counts as a line, as in `read{}`'s total.
    return .{ .bytes = bytes, .lines = newlines + @intFromBool(last_byte != '\n') };
}

/// Lines as `read{}` counts them: a newline ends a line, and a last line with no newline
/// counts too.
fn count_lines(data: []const u8) usize {
    if (data.len == 0) return 0;
    const newlines = std.mem.countScalar(u8, data, '\n');
    return newlines + @intFromBool(data[data.len - 1] != '\n');
}

fn symbol_rows_match_filter(
    syms: []const universal.SymbolRow,
    filter: universal.NameFilter,
) bool {
    for (syms) |s| {
        if (filter.matches(s.name)) return true;
    }
    return false;
}

fn rows_match_name_filter(rows: []const Row, filter: universal.NameFilter) bool {
    for (rows) |row| {
        const val = row.get("name") orelse continue;
        if (val == .string and filter.matches(val.string)) return true;
    }
    return false;
}
fn lang_matches(info: universal.LangInfo, filter: []const u8) bool {
    if (info.id.len > 0 and std.ascii.eqlIgnoreCase(info.id, filter)) return true;
    if (info.is_zon and std.ascii.eqlIgnoreCase(filter, "zon")) return true;
    if (universal.builtin_for_lang_name(filter)) |wanted| {
        if (info.builtin) |actual| {
            if (actual == wanted and !std.ascii.eqlIgnoreCase(filter, "zon")) return true;
        }
    }
    if (universal.fallback_lang_for_name(filter)) |canonical| {
        if (info.id.len > 0 and std.ascii.eqlIgnoreCase(info.id, canonical)) return true;
    }
    return false;
}

/// The most `{a,b}` groups in one glob.
pub const GLOB_BRACE_GROUPS_MAX = 4;
/// The most patterns the `{a,b}` groups of one glob expand to.
pub const GLOB_BRACE_PATTERNS_MAX = 64;
/// The most bytes of a glob, also of each pattern its groups expand to.
const GLOB_PATTERN_BYTES_MAX = 256;

const GlobBraceError = error{ BraceNested, BraceTooMany };

/// The `{a,b}` groups of a glob. A `{` with no `}` after it is a literal byte.
const GlobBraces = struct {
    opens: [GLOB_BRACE_GROUPS_MAX]u32 = @splat(0),
    closes: [GLOB_BRACE_GROUPS_MAX]u32 = @splat(0),
    choices: [GLOB_BRACE_GROUPS_MAX]u32 = @splat(1),
    group_count: u32 = 0,
    pattern_count: u32 = 1,

    fn parse(pattern: []const u8) GlobBraceError!GlobBraces {
        var braces: GlobBraces = .{};
        var open: ?u32 = null;
        var commas: u32 = 0;
        for (pattern, 0..) |byte, at| {
            if (at >= GLOB_PATTERN_BYTES_MAX) break;
            switch (byte) {
                '{' => {
                    if (open != null) return error.BraceNested;
                    if (std.mem.findScalarPos(u8, pattern, at, '}') == null) break;
                    open = @intCast(at);
                    commas = 0;
                },
                ',' => commas += 1,
                '}' => if (open) |start| {
                    if (braces.group_count == GLOB_BRACE_GROUPS_MAX) return error.BraceTooMany;
                    braces.opens[braces.group_count] = start;
                    braces.closes[braces.group_count] = @intCast(at);
                    braces.choices[braces.group_count] = commas + 1;
                    braces.group_count += 1;
                    braces.pattern_count *= commas + 1;
                    if (braces.pattern_count > GLOB_BRACE_PATTERNS_MAX) return error.BraceTooMany;
                    open = null;
                },
                else => {},
            }
        }
        return braces;
    }

    /// Pattern `index` of `pattern_count`, written to `buffer`; null when it does not fit.
    fn expand(
        braces: *const GlobBraces,
        pattern: []const u8,
        index: u32,
        buffer: *[GLOB_PATTERN_BYTES_MAX]u8,
    ) ?[]const u8 {
        assert(index < braces.pattern_count);
        var out: std.ArrayList(u8) = .initBuffer(buffer);
        var rest = index;
        var copied: usize = 0;
        for (0..braces.group_count) |group| {
            const open = braces.opens[group];
            const close = braces.closes[group];
            const choice = rest % braces.choices[group];
            rest /= braces.choices[group];
            out.appendSliceBounded(pattern[copied..open]) catch return null;
            var alternatives = std.mem.splitScalar(u8, pattern[open + 1 .. close], ',');
            var chosen: []const u8 = "";
            var seen: u32 = 0;
            while (alternatives.next()) |alternative| : (seen += 1) {
                if (seen == choice) chosen = alternative;
            }
            out.appendSliceBounded(chosen) catch return null;
            copied = close + 1;
        }
        out.appendSliceBounded(pattern[copied..]) catch return null;
        return out.items;
    }
};

/// Why the `{a,b}` groups of `pattern` cannot be read; null when they can.
pub fn glob_brace_error(pattern: []const u8) ?[]const u8 {
    _ = GlobBraces.parse(pattern) catch |err| return switch (err) {
        error.BraceNested => "glob: a {a,b} group inside a {a,b} group is not supported; " ++
            "write each alternative in one group",
        error.BraceTooMany => std.fmt.comptimePrint(
            "glob: the {{a,b}} groups give more than {d} patterns or more than {d} groups; " ++
                "use fewer alternatives, or one query for each",
            .{ GLOB_BRACE_PATTERNS_MAX, GLOB_BRACE_GROUPS_MAX },
        ),
    };
    return null;
}

/// `pattern` with its `{a,b}` groups written out, for a matcher that has no groups.
pub fn expand_glob(arena: Allocator, pattern: []const u8) Allocator.Error![]const []const u8 {
    var expanded: std.ArrayList([]const u8) = .empty;
    const braces = GlobBraces.parse(pattern) catch return expanded.items;
    var buffer: [GLOB_PATTERN_BYTES_MAX]u8 = undefined;
    for (0..braces.pattern_count) |index| {
        const plain = braces.expand(pattern, @intCast(index), &buffer) orelse continue;
        try expanded.append(arena, try arena.dupe(u8, plain));
    }
    return expanded.items;
}

/// The patterns of a glob: its parts between commas outside `{...}`, trimmed, none empty.
pub const GlobPatterns = struct {
    rest: []const u8,

    pub fn next(patterns: *GlobPatterns) ?[]const u8 {
        while (patterns.rest.len > 0) {
            var brace_depth: u32 = 0;
            const end = for (patterns.rest, 0..) |byte, at| {
                switch (byte) {
                    '{' => brace_depth += 1,
                    '}' => brace_depth -|= 1,
                    ',' => if (brace_depth == 0) break at,
                    else => {},
                }
            } else patterns.rest.len;
            const pattern = std.mem.trim(u8, patterns.rest[0..end], " \t");
            patterns.rest = patterns.rest[@min(end + 1, patterns.rest.len)..];
            if (pattern.len > 0) return pattern;
        }
        return null;
    }
};

/// One pattern (`!` allowed) that holds a `/`, read from `folder`. A pattern that already starts
/// with `folder` stays as it is, and so does one without `/`: that matches a name at any depth.
pub fn glob_pattern_in(
    arena: Allocator,
    folder: []const u8,
    pattern: []const u8,
) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, pattern, '/') == null) return pattern;
    if (folder.len == 0 or std.mem.eql(u8, folder, ".")) return pattern;
    const base = std.mem.trimEnd(u8, folder, "/");
    const bang: []const u8 = if (pattern[0] == '!') "!" else "";
    var body = pattern[bang.len..];
    if (base.len > 0 and std.mem.startsWith(u8, body, base)) {
        if (body.len > base.len and body[base.len] == '/') return pattern;
    }
    while (std.mem.startsWith(u8, body, "./")) body = body[2..];
    body = std.mem.trimStart(u8, body, "/");
    return std.fmt.allocPrint(arena, "{s}{s}/{s}", .{ bang, base, body });
}

/// `glob` with each pattern that holds a `/` read from every folder of `folders`.
pub fn scope_glob(
    arena: Allocator,
    folders: []const []const u8,
    glob: []const u8,
) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, glob, '/') == null) return glob;
    var scoped: std.ArrayList([]const u8) = .empty;
    var patterns: GlobPatterns = .{ .rest = glob };
    while (patterns.next()) |pattern| {
        if (std.mem.findScalar(u8, pattern, '/') == null) {
            try scoped.append(arena, pattern);
        } else for (folders) |folder| {
            try scoped.append(arena, try glob_pattern_in(arena, folder, pattern));
        }
    }
    return std.mem.join(arena, ",", scoped.items);
}

/// The `glob` of a request, read from its roots. A root that is a file has nothing below it, so
/// there the glob is matched with the whole path.
fn request_glob(
    scout: *Scout,
    arena: Allocator,
    obj: std.json.ObjectMap,
    roots: []const []const u8,
) Allocator.Error![]const u8 {
    const glob = if (obj.get("glob")) |v| (if (v == .string) v.string else "") else "";
    if (roots.len == 0 or std.mem.findScalar(u8, glob, '/') == null) return glob;
    const checkout = scout.access_tree().checkout;
    var folders: std.ArrayList([]const u8) = .empty;
    var seen: std.hash_map.String(void) = .empty;
    for (roots) |root| {
        const full = if (std.fs.path.isAbsolute(root))
            root
        else
            try std.fs.path.join(arena, &.{ checkout, root });
        const is_file = if (std.Io.Dir.cwd().statFile(scout.io, full, .{})) |stat|
            stat.kind == .file
        else |_|
            false;
        const folder = if (is_file) "" else root;
        if ((try seen.getOrPut(arena, folder)).found_existing) continue;
        try folders.append(arena, folder);
    }
    return scope_glob(arena, folders.items, glob);
}

/// Glob matcher supporting `*`, `**`, `?`, `{a,b}`, and top-level comma-separated includes /
/// `!excludes` (outside `{...}`) over slash-separated paths.
/// A pattern without `/` matches either the full path or the basename (like `*.zig`).
/// A glob whose groups `glob_brace_error` refuses matches no path.
fn rel_to_root(root: []const u8, path: []const u8) []const u8 {
    const clean = std.mem.trimEnd(u8, root, "/");
    if (clean.len == 0 or (clean.len == 1 and clean[0] == '.')) return path;
    if (path.len > clean.len and path[clean.len] == '/' and std.mem.startsWith(u8, path, clean)) {
        return path[clean.len + 1 ..];
    }
    return path;
}

pub fn glob_match(pattern: []const u8, path: []const u8) bool {
    return glob_match_rooted(pattern, "", path);
}

pub fn glob_match_rooted(pattern: []const u8, root: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return false;
    var has_positive = false;
    var matched_positive = false;
    var patterns: GlobPatterns = .{ .rest = pattern };
    while (patterns.next()) |raw| {
        if (raw[0] == '!') {
            if (raw.len > 1 and glob_match_single(raw[1..], root, path, true)) return false;
        } else {
            has_positive = true;
            if (!matched_positive and glob_match_single(raw, root, path, false)) {
                matched_positive = true;
            }
        }
    }
    return !has_positive or matched_positive;
}

fn glob_match_single(
    pattern: []const u8,
    root: []const u8,
    path: []const u8,
    match_segments: bool,
) bool {
    if (std.mem.findScalar(u8, pattern, '{') == null) {
        return glob_match_plain(pattern, root, path, match_segments);
    }
    const braces = GlobBraces.parse(pattern) catch return false;
    if (braces.group_count == 0) return glob_match_plain(pattern, root, path, match_segments);
    var buffer: [GLOB_PATTERN_BYTES_MAX]u8 = undefined;
    var index: u32 = 0;
    while (index < braces.pattern_count) : (index += 1) {
        const expanded = braces.expand(pattern, index, &buffer) orelse continue;
        if (glob_match_plain(expanded, root, path, match_segments)) return true;
    }
    return false;
}

/// `./x` and `/x` name `x` at the root, and `x/` names every file below the folder `x`.
fn glob_match_plain(
    pattern: []const u8,
    root: []const u8,
    path: []const u8,
    match_segments: bool,
) bool {
    if (std.mem.findScalar(u8, pattern, '/') == null) {
        if (match_segments) {
            const rel = rel_to_root(root, path);
            if (rel.len > 0 and rel[0] != '/') {
                var segs = std.mem.splitScalar(u8, rel, '/');
                while (segs.next()) |seg| {
                    if (seg.len > 0 and glob_match_raw(pattern, seg)) return true;
                }
            }
        }
        const base = if (std.mem.findScalarLast(u8, path, '/')) |i| path[i + 1 ..] else path;
        return glob_match_raw(pattern, base) or glob_match_raw(pattern, path);
    }
    var rooted = pattern;
    while (std.mem.startsWith(u8, rooted, "./")) rooted = rooted[2..];
    rooted = std.mem.trimStart(u8, rooted, "/");
    const folder = std.mem.trimEnd(u8, rooted, "/");
    // The paths below an absolute `path=` are absolute too.
    const below = std.mem.trimStart(u8, path, "/");
    if (folder.len == rooted.len) return glob_match_raw(rooted, below);
    var from: usize = 0;
    while (std.mem.findScalarPos(u8, below, from, '/')) |slash| : (from = slash + 1) {
        if (glob_match_raw(folder, below[0..slash])) return true;
    }
    return false;
}

fn is_globstar_slash(pat: []const u8, pi: usize) bool {
    return pi + 2 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*' and pat[pi + 2] == '/';
}

fn glob_epsilon_close(pat: []const u8, states: []bool) void {
    var changed = true;
    while (changed) {
        changed = false;
        var pi: usize = 0;
        while (pi < pat.len) : (pi += 1) {
            if (!states[pi]) continue;
            if (is_globstar_slash(pat, pi)) {
                // Segment-boundary `**/`: matches zero segments via epsilon to `pi + 3`.
                if (!states[pi + 3]) {
                    states[pi + 3] = true;
                    changed = true;
                }
            } else if (pi > 0 and is_globstar_slash(pat, pi - 1)) {
                // Mid-segment consuming state of `**/`: never epsilon-closes across `/`.
            } else if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
                if (!states[pi + 2]) {
                    states[pi + 2] = true;
                    changed = true;
                }
            } else if (pat[pi] == '*') {
                if (!states[pi + 1]) {
                    states[pi + 1] = true;
                    changed = true;
                }
            }
        }
    }
}

fn glob_match_raw(pat: []const u8, str: []const u8) bool {
    const PAT_MAX: usize = 256;
    if (pat.len > PAT_MAX) return false;
    var cur: [PAT_MAX + 1]bool = @splat(false);
    var nxt: [PAT_MAX + 1]bool = @splat(false);
    const n = pat.len + 1;
    cur[0] = true;
    glob_epsilon_close(pat, cur[0..n]);

    for (str) |ch| {
        @memset(nxt[0..n], false);
        var pi: usize = 0;
        while (pi < pat.len) : (pi += 1) {
            if (!cur[pi]) continue;
            if (is_globstar_slash(pat, pi)) {
                // Segment-boundary `**/`: `/` stays at boundary `pi` (epsilon-closes to `pi + 3`);
                // any other byte enters mid-segment state `pi + 1`.
                if (ch == '/') {
                    nxt[pi] = true;
                } else {
                    nxt[pi + 1] = true;
                }
            } else if (pi > 0 and is_globstar_slash(pat, pi - 1)) {
                // Mid-segment state of `**/`: stays mid-segment until `/`, which returns to
                // segment boundary `pi - 1` (epsilon-closing to `pi + 2`, i.e. past `**/`).
                if (ch == '/') {
                    nxt[pi - 1] = true;
                } else {
                    nxt[pi] = true;
                }
            } else if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
                nxt[pi] = true;
            } else if (pat[pi] == '*') {
                if (ch != '/') nxt[pi] = true;
            } else if (pat[pi] == '?') {
                if (ch != '/') nxt[pi + 1] = true;
            } else if (pat[pi] == ch) {
                nxt[pi + 1] = true;
            }
        }
        glob_epsilon_close(pat, nxt[0..n]);
        @memcpy(cur[0..n], nxt[0..n]);
    }
    return cur[pat.len];
}

// ---------------------------------------------------------------------------
// libfff_c 0.11.0 AI acceleration helpers (files frecency, prefilter, fuzzy fallback)
// ---------------------------------------------------------------------------

const LinesCol = enum { lines };

fn is_lines_col(name: []const u8) bool {
    return std.meta.stringToEnum(LinesCol, name) != null;
}

fn json_mentions_lines(val: JsonValue) bool {
    return switch (val) {
        .string => |s| is_lines_col(parse_order_spec(s).field),
        .array => |arr| blk: {
            for (arr.items) |it| {
                if (json_mentions_lines(it)) break :blk true;
            }
            break :blk false;
        },
        .object => |map| blk: {
            var it = map.iterator();
            while (it.next()) |entry| {
                if (is_lines_col(entry.key_ptr.*)) break :blk true;
                if (json_mentions_lines(entry.value_ptr.*)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// True when a clause that reads or shows columns names `column`.
fn query_names_column(obj: std.json.ObjectMap, column: []const u8) bool {
    const keys = [_][]const u8{
        "select", "where", "order", "group", "having", "agg", "by", "value",
    };
    for (keys) |key| {
        if (obj.get(key)) |value| {
            if (json_names_column(value, column, 0)) return true;
        }
    }
    return false;
}

/// The clause depth `json_names_column` reads; a deeper clause counts as naming the column.
const NAMES_DEPTH_MAX: u32 = 16;

fn json_names_column(value: JsonValue, column: []const u8, depth: u32) bool {
    if (depth >= NAMES_DEPTH_MAX) return true;
    return switch (value) {
        .string => |s| std.mem.eql(u8, parse_order_spec(s).field, column),
        .array => |array| for (array.items) |item| {
            if (json_names_column(item, column, depth + 1)) break true;
        } else false,
        .object => |map| blk: {
            var it = map.iterator();
            while (it.next()) |entry| {
                if (std.mem.eql(u8, entry.key_ptr.*, column)) break :blk true;
                if (json_names_column(entry.value_ptr.*, column, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

fn select_has_columns(val: JsonValue) bool {
    return switch (val) {
        .string => |s| s.len > 0,
        .array => |arr| blk: {
            for (arr.items) |it| {
                if (it == .string and it.string.len > 0) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// True unless `select` is explicitly present and excludes `"lines"`, AND every clause that can
/// inspect or project `"lines"` (`where`, `order`, `group`, `having`, `agg`, `by`, `value`) also
/// excludes `"lines"`. Ensures `from="files"` never returns `"lines": null` when requested/default.
fn query_needs_lines(obj: std.json.ObjectMap) bool {
    const sel = obj.get("select") orelse return true;
    if (!select_has_columns(sel)) return true;
    if (json_mentions_lines(sel)) return true;
    const keys = [_][]const u8{ "where", "order", "group", "having", "agg", "by", "value" };
    for (keys) |k| {
        if (obj.get(k)) |v| {
            if (json_mentions_lines(v)) return true;
        }
    }
    return false;
}
fn query_needs_tree_size(obj: std.json.ObjectMap) bool {
    return query_names_column(obj, "tree_size");
}

fn is_fff_path_hint(s: []const u8) bool {
    if (s.len == 0) return false;
    for (s) |c| {
        if (c <= 0x20 or c == 0x7f) return false;
        switch (c) {
            '-', '!', ':', '*', '?', '{', '}' => return false,
            else => {},
        }
    }
    return true;
}

fn make_fff_stop(scout: *Scout, opts: RunOptions) Stop {
    const limit_ms = opts.deadline_ms orelse return Stop.after_ms(
        scout.io,
        opts.stop,
        PARSE_DEADLINE_MS,
    );
    const now_ms = std.Io.Timestamp.now(scout.io, .awake).toMilliseconds();
    const remaining = limit_ms -| now_ms;
    if (remaining <= 0) {
        return .{
            .io = scout.io,
            .flag = opts.stop,
            .deadline = .fromNow(scout.io, .{ .raw = .fromMilliseconds(-1), .clock = .awake }),
        };
    }
    return Stop.after_ms(
        scout.io,
        opts.stop,
        @min(PARSE_DEADLINE_MS, @as(u64, @intCast(remaining))),
    );
}

fn resolve_fff_start_abs(
    scout: *Scout,
    arena: Allocator,
    root: []const u8,
) Allocator.Error!?[]const u8 {
    const tree = scout.access_tree();
    const checkout = tree.checkout;
    if (checkout.len == 0) return null;
    if (root.len == 1 and root[0] == '.') return checkout;
    if (std.fs.path.isAbsolute(root)) return null;
    if (tree.kind(root) != .directory) return null;
    return try std.fs.path.join(arena, &.{ checkout, root });
}

fn join_root_rel(
    arena: Allocator,
    root: []const u8,
    sub: []const u8,
) Allocator.Error![]const u8 {
    if (root.len == 0 or (root.len == 1 and root[0] == '.')) return sub;
    if (sub.len == 0) return root;
    return try std.mem.concat(arena, u8, &.{ root, "/", sub });
}

fn extract_path_query_hint(obj: std.json.ObjectMap) []const u8 {
    const wv = obj.get("where") orelse return "";
    if (wv != .object) return "";
    const pv = wv.object.get("path") orelse return "";
    const raw = switch (pv) {
        .string => |s| s,
        .object => |ops| blk: {
            const keys = [_][]const u8{
                "eq", "contains", "icontains", "prefix", "starts_with", "suffix", "ends_with",
            };
            for (keys) |k| {
                if (ops.get(k)) |v| {
                    if (v == .string and v.string.len > 0) break :blk v.string;
                }
            }
            if (ops.get("like")) |v| {
                if (v == .string) {
                    const lit = like_static_prefix(v.string);
                    if (lit.len > 0) break :blk lit;
                }
            }
            break :blk "";
        },
        else => "",
    };
    return if (is_fff_path_hint(raw)) raw else "";
}

fn try_fff_files_scan(
    scout: *Scout,
    arena: Allocator,
    searcher: *Searcher,
    roots: []const []const u8,
    obj: std.json.ObjectMap,
    glob_pat: []const u8,
    lang_filter: []const u8,
    opts: RunOptions,
) Allocator.Error!?ScanResult {
    if (roots.len != 1) return null;
    const start_abs = try resolve_fff_start_abs(scout, arena, roots[0]) orelse return null;
    const stop = make_fff_stop(scout, opts);
    const fff_query = extract_path_query_hint(obj);
    const found = (searcher.search_files(
        arena,
        start_abs,
        fff_query,
        FFF_FILES_FETCH_MAX,
        stop,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return .{ .fatal_error = "query: interrupted" },
        error.Timeout => return .{ .fatal_error = "query: deadline exceeded" },
    }) orelse return null;

    if (found.total_matched > found.files.len) return null;
    if (found.files.len >= FFF_FILES_FETCH_MAX) return null;
    if (found.files.len == 0) return null;

    const tree = scout.access_tree();
    var rows: std.ArrayList(Row) = .empty;
    var scanned: usize = 0;
    for (found.files) |hit| {
        const rel = try join_root_rel(arena, roots[0], hit.relative_path);
        if (glob_pat.len > 0 and !glob_match(glob_pat, rel)) continue;
        const lang_info = universal.language_for_path(rel);
        if (lang_filter.len > 0 and !lang_matches(lang_info, lang_filter)) continue;
        if ((try tree.denied(arena, rel)).len > 0) continue;
        if (tree.kind(rel) != .file) continue;
        scanned += 1;
        var r: Row = .empty;
        try r.put(arena, "path", .{ .string = rel });
        try r.put(arena, "lang", .{ .string = lang_info.id });
        try r.put(arena, "bytes", .{ .int = @intCast(@min(hit.size, std.math.maxInt(i64))) });
        try r.put(arena, "lines", .null);
        try r.put(arena, "ext", .{ .string = grammars.extension_of(rel) });
        try r.put(arena, "frecency", .{ .int = hit.total_frecency });
        try r.put(arena, "mtime", .{ .int = @intCast(@min(hit.modified, std.math.maxInt(i64))) });
        try rows.append(arena, r);
    }
    return .{
        .rows = rows.items,
        .files_scanned = scanned,
        .coverage = .syntax,
    };
}

const FffCandidateMeta = struct {
    rel_path: []const u8,
    has_definition: bool,
    frecency: i64,
};

const FffPrefilterResult = union(enum) {
    fallback,
    sources: []const scout_query.Source,
    aborted: []const u8,
};

const FffFallbackResult = union(enum) {
    none,
    found: ZeroHitFallback,
    aborted: []const u8,
};

fn try_fff_prefilter_sources(
    scout: *Scout,
    arena: Allocator,
    searcher: *Searcher,
    entity: RepoEntity,
    roots: []const []const u8,
    glob_pat: []const u8,
    lang_filter: []const u8,
    literals: []const []const u8,
    allow_single_fallback: bool,
    opts: RunOptions,
) Allocator.Error!FffPrefilterResult {
    if (roots.len != 1 or literals.len == 0) return .fallback;
    const start_abs = try resolve_fff_start_abs(scout, arena, roots[0]) orelse return .fallback;
    var clean_lits: std.ArrayList([]const u8) = .empty;
    for (literals) |lit| {
        if (lit.len >= 2 and Searcher.fff_multi_literal(lit)) try clean_lits.append(arena, lit);
    }
    if (clean_lits.items.len == 0) return .fallback;
    // Dropping any pattern from an OR group would over-filter; fall back to native scan instead.
    if (!allow_single_fallback and clean_lits.items.len != literals.len) return .fallback;

    const stop = make_fff_stop(scout, opts);
    const classify: fff.ClassifyMode = switch (entity) {
        .symbols, .refs => .classify,
        else => .none,
    };
    const grep_opts: fff.GrepOptions = .{
        .mode = .plain,
        .limit = FFF_PREFILTER_HITS_MAX,
        .per_file = 4,
        .smart_case = false,
        .classify = classify,
    };

    const grep_res: fff.Grep = blk: {
        // Always try `multi_grep` first (even for a single literal) so dotted, hyphenated, and
        // braced literals bypass `AiGrepConfig` query parsing.
        if (searcher.multi_grep(
            arena,
            start_abs,
            clean_lits.items,
            null,
            grep_opts,
            stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return .{ .aborted = "query: interrupted" },
            error.Timeout => return .{ .aborted = "query: deadline exceeded" },
        }) |mres| {
            break :blk mres;
        }
        // Fallback when `fff_multi_grep_ex` is unavailable: only safe when a single literal
        // is an AND constraint (never for a multi-literal OR group, which would over-filter).
        if (!allow_single_fallback) return .fallback;
        const safe_word: []const u8 = for (clean_lits.items) |lit| {
            if (Searcher.fff_word(lit, true)) break lit;
        } else return .fallback;
        break :blk (searcher.grep_ex(
            arena,
            start_abs,
            safe_word,
            grep_opts,
            stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return .{ .aborted = "query: interrupted" },
            error.Timeout => return .{ .aborted = "query: deadline exceeded" },
        }) orelse return .fallback;
    };

    if (!grep_res.complete or grep_res.regex_error != null) return .fallback;

    var by_path: std.array_hash_map.String(FffCandidateMeta) = .empty;
    for (grep_res.hits) |hit| {
        const rel = try join_root_rel(arena, roots[0], hit.path);
        const gop = try by_path.getOrPut(arena, rel);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{
                .rel_path = rel,
                .has_definition = hit.is_definition,
                .frecency = hit.total_frecency,
            };
        } else {
            if (hit.is_definition) gop.value_ptr.has_definition = true;
            if (hit.total_frecency > gop.value_ptr.frecency) {
                gop.value_ptr.frecency = hit.total_frecency;
            }
        }
    }

    var candidates: std.ArrayList(FffCandidateMeta) = try .initCapacity(arena, by_path.count());
    for (by_path.values()) |meta| candidates.appendAssumeCapacity(meta);
    const prefer_defs = entity == .symbols;
    const SortCtx = struct {
        prefer_defs: bool,
        fn less(ctx: @This(), a: FffCandidateMeta, b: FffCandidateMeta) bool {
            if (ctx.prefer_defs and a.has_definition != b.has_definition) {
                return a.has_definition;
            }
            if (a.frecency != b.frecency) return a.frecency > b.frecency;
            return std.mem.order(u8, a.rel_path, b.rel_path) == .lt;
        }
    };
    std.mem.sort(
        FffCandidateMeta,
        candidates.items,
        SortCtx{ .prefer_defs = prefer_defs },
        SortCtx.less,
    );

    const tree = scout.access_tree();
    const bounds = scout.effective_bounds();
    var sources: std.ArrayList(scout_query.Source) = .empty;
    var total_bytes: usize = 0;
    for (candidates.items) |cand| {
        if (glob_pat.len > 0 and !glob_match(glob_pat, cand.rel_path)) continue;
        if (lang_filter.len > 0 and
            !lang_matches(universal.language_for_path(cand.rel_path), lang_filter)) continue;
        if ((try tree.denied(arena, cand.rel_path)).len > 0) continue;
        if (tree.kind(cand.rel_path) != .file) continue;
        if (sources.items.len >= bounds.entries_max) return .fallback;
        const read = try tree.read(arena, cand.rel_path, bounds.file_limit(true));
        // The native walk reports a file over the limit; a skip here would lose it silently.
        if (read.too_big) return .fallback;
        if (read.missing or read.refused) continue;
        // Never silently truncate prefiltered sources with `partial = false`; fall back to the
        // paginated native walk when `source_bytes_max` would be exceeded.
        if (total_bytes + read.data.len > bounds.source_bytes_max) return .fallback;
        total_bytes += read.data.len;
        try sources.append(arena, .{
            .path = cand.rel_path,
            .kind = .file,
            .language = null,
            .root = roots[0],
            .alone = false,
            .data = read.data,
            .stamp = read.stamp,
        });
    }
    return .{ .sources = sources.items };
}

const FallbackColRole = enum {
    path,
    name,
    callee,
    target,
    key,
    value,
    text,
    signature,
    enclosing,
    kind,
    lang,
    ext,
};

fn append_where_value_terms(
    arena: Allocator,
    v: JsonValue,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    switch (v) {
        .string => |s| {
            const clean = strip_wildcard_core(s);
            if (clean.len > 0) try out.append(arena, clean);
        },
        .array => |arr| for (arr.items) |it_val| {
            if (it_val == .string) {
                const clean = strip_wildcard_core(it_val.string);
                if (clean.len > 0) try out.append(arena, clean);
            }
        },
        .object => |ops| {
            var oit = ops.iterator();
            while (oit.next()) |oentry| {
                if (std.meta.stringToEnum(WhereOp, oentry.key_ptr.*)) |op_tag| {
                    switch (op_tag) {
                        .ne,
                        .not_in,
                        .not,
                        .not_like,
                        .not_contains,
                        .not_icontains,
                        .not_prefix,
                        .not_starts_with,
                        .not_suffix,
                        .not_ends_with,
                        => continue,
                        else => {},
                    }
                }
                switch (oentry.value_ptr.*) {
                    .string => |s| {
                        const clean = strip_wildcard_core(s);
                        if (clean.len > 0) try out.append(arena, clean);
                    },
                    .array => |arr| for (arr.items) |it_val| {
                        if (it_val == .string and it_val.string.len > 0) {
                            try out.append(arena, it_val.string);
                        }
                    },
                    else => {},
                }
            }
        },
        else => {},
    }
}

/// Collects zero-hit fallback terms prioritized by semantic importance:
/// - for `.files`: `path` first, then top-level search text, then non-metadata columns.
/// - for code entities: `name`/`callee`/`target`/`key`/`value`/`text` and top-level search text
///   before other columns, with metadata columns (`kind`/`lang`/`ext`) last.
fn collect_fff_fallback_terms(
    arena: Allocator,
    obj: std.json.ObjectMap,
    entity: RepoEntity,
    terms: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var primary: std.ArrayList([]const u8) = .empty;
    var secondary: std.ArrayList([]const u8) = .empty;
    var metadata: std.ArrayList([]const u8) = .empty;

    if (obj.get("where")) |wv| {
        if (wv == .object) {
            var it = wv.object.iterator();
            while (it.next()) |entry| {
                const col = entry.key_ptr.*;
                if (std.meta.stringToEnum(WhereOp, col) == .not) continue;
                const role = std.meta.stringToEnum(FallbackColRole, col);
                const bucket: *std.ArrayList([]const u8) = if (entity == .files) blk: {
                    if (role) |r| switch (r) {
                        .path => break :blk &primary,
                        .kind, .lang, .ext => break :blk &metadata,
                        else => break :blk &secondary,
                    };
                    break :blk &secondary;
                } else blk: {
                    if (role) |r| switch (r) {
                        .name, .callee, .target, .key, .value, .text => break :blk &primary,
                        .kind, .lang, .ext => break :blk &metadata,
                        .path, .signature, .enclosing => break :blk &secondary,
                    };
                    break :blk &secondary;
                };
                try append_where_value_terms(arena, entry.value_ptr.*, bucket);
            }
        }
    }

    const top_keys = [_][]const u8{ "contains", "literal", "match" };
    for (top_keys) |k| {
        if (obj.get(k)) |v| {
            if (v == .string and v.string.len > 0) try primary.append(arena, v.string);
        }
    }

    try terms.appendSlice(arena, primary.items);
    try terms.appendSlice(arena, secondary.items);
    if (entity != .files) {
        try terms.appendSlice(arena, metadata.items);
    }
}

fn try_fff_zero_hit_fallback(
    scout: *Scout,
    arena: Allocator,
    searcher: *Searcher,
    entity: RepoEntity,
    root: []const u8,
    glob_pat: []const u8,
    lang_filter: []const u8,
    terms: []const []const u8,
    opts: RunOptions,
) Allocator.Error!FffFallbackResult {
    if (terms.len == 0) return .none;
    const start_abs = try resolve_fff_start_abs(scout, arena, root) orelse return .none;
    const stop = make_fff_stop(scout, opts);
    const tree = scout.access_tree();

    if (entity == .files) {
        const path_term: []const u8 = for (terms) |t| {
            if (is_fff_path_hint(t)) break t;
        } else return .none;
        const found = (searcher.search_files(
            arena,
            start_abs,
            path_term,
            FALLBACK_HITS_MAX * 2,
            stop,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return .{ .aborted = "query: interrupted" },
            error.Timeout => return .{ .aborted = "query: deadline exceeded" },
        }) orelse return .none;

        var rows: std.ArrayList(Row) = .empty;
        for (found.files) |hit| {
            if (rows.items.len >= FALLBACK_HITS_MAX) break;
            const rel = try join_root_rel(arena, root, hit.relative_path);
            if ((try tree.denied(arena, rel)).len > 0) continue;
            if (tree.kind(rel) != .file) continue;
            if (glob_pat.len > 0 and !glob_match(glob_pat, rel)) continue;
            const lang_info = universal.language_for_path(rel);
            if (lang_filter.len > 0 and !lang_matches(lang_info, lang_filter)) continue;
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = rel });
            try r.put(arena, "lang", .{ .string = lang_info.id });
            try r.put(arena, "bytes", .{ .int = @intCast(@min(hit.size, std.math.maxInt(i64))) });
            try r.put(arena, "lines", .null);
            try r.put(arena, "ext", .{ .string = grammars.extension_of(rel) });
            try r.put(arena, "frecency", .{ .int = hit.total_frecency });
            const modified = @min(hit.modified, std.math.maxInt(i64));
            try r.put(arena, "mtime", .{ .int = @intCast(modified) });
            try rows.append(arena, r);
        }
        if (rows.items.len == 0) return .none;
        const note = try std.fmt.allocPrint(
            arena,
            "0 exact hits; showing {d} fuzzy/frecency {s} via fff",
            .{ rows.items.len, if (rows.items.len == 1) "match" else "matches" },
        );
        return .{ .found = .{ .rows = rows.items, .note = note } };
    }

    switch (entity) {
        .symbols, .refs, .calls, .strings, .comments, .imports => {},
        else => return .none,
    }

    const term: []const u8 = for (terms) |t| {
        if (t.len >= 2 and Searcher.fff_word(t, true)) break t;
    } else return .none;
    const classify: fff.ClassifyMode = switch (entity) {
        .symbols, .refs => .classify,
        else => .none,
    };
    const fuzzy = (searcher.fuzzy_grep(
        arena,
        start_abs,
        term,
        FALLBACK_HITS_MAX * 3,
        classify,
        stop,
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return .{ .aborted = "query: interrupted" },
        error.Timeout => return .{ .aborted = "query: deadline exceeded" },
    }) orelse return .none;

    if (fuzzy.hits.len == 0) return .none;

    const sorted = try arena.dupe(fff.Hit, fuzzy.hits);
    const HitSort = struct {
        prefer_defs: bool,
        fn less(ctx: @This(), a: fff.Hit, b: fff.Hit) bool {
            if (ctx.prefer_defs and a.is_definition != b.is_definition) {
                return a.is_definition;
            }
            if (a.fuzzy_score != b.fuzzy_score) return a.fuzzy_score > b.fuzzy_score;
            if (a.total_frecency != b.total_frecency) return a.total_frecency > b.total_frecency;
            const po = std.mem.order(u8, a.path, b.path);
            if (po != .eq) return po == .lt;
            return a.line < b.line;
        }
    };
    std.mem.sort(fff.Hit, sorted, HitSort{ .prefer_defs = entity == .symbols }, HitSort.less);

    var rows: std.ArrayList(Row) = .empty;
    for (sorted) |hit| {
        if (rows.items.len >= FALLBACK_HITS_MAX) break;
        const rel = try join_root_rel(arena, root, hit.path);
        if ((try tree.denied(arena, rel)).len > 0) continue;
        if (tree.kind(rel) != .file) continue;
        if (glob_pat.len > 0 and !glob_match(glob_pat, rel)) continue;
        const lang_info = universal.language_for_path(rel);
        if (lang_filter.len > 0 and !lang_matches(lang_info, lang_filter)) continue;
        try rows.append(arena, try fff_hit_to_row(arena, entity, rel, term, hit));
    }
    if (rows.items.len == 0) return .none;
    const note = try std.fmt.allocPrint(
        arena,
        "0 exact hits; showing {d} fuzzy/frecency {s} via fff",
        .{ rows.items.len, if (rows.items.len == 1) "match" else "matches" },
    );
    return .{ .found = .{ .rows = rows.items, .note = note } };
}

fn is_ident_start(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

fn is_ident_byte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

const FallbackKeyword = enum {
    @"pub",
    @"fn",
    @"const",
    @"var",
    @"struct",
    @"enum",
    @"union",
    @"return",
    def,
    func,
    function,
    class,
    let,
    import,
    from,
    @"export",
    async,
    static,
    type,
    interface,
};

fn is_fallback_keyword(tok: []const u8) bool {
    return std.meta.stringToEnum(FallbackKeyword, tok) != null;
}

fn ident_match_score(tok: []const u8, term: []const u8) usize {
    if (tok.len == 0 or term.len == 0) return 0;
    if (std.ascii.eqlIgnoreCase(tok, term)) return term.len * 4 + 100;
    var ti: usize = 0;
    var score: usize = 0;
    var prefix: usize = 0;
    var in_prefix = true;
    for (tok, 0..) |b, i| {
        if (ti < term.len and std.ascii.toLower(b) == std.ascii.toLower(term[ti])) {
            ti += 1;
            score += 3;
            if (in_prefix and i == prefix) prefix += 1;
        } else {
            in_prefix = false;
        }
    }
    if (ti == 0) return 0;
    const diff = if (tok.len > term.len) tok.len - term.len else term.len - tok.len;
    const bonus = prefix * 2 + if (ti == term.len) @as(usize, 20) else 0;
    return (score + bonus) -| diff;
}

/// Extracts the identifier actually present in `line` closest to `term` (or at `col`), returning
/// `""` when none is found so a misspelled query term is never echoed into row fields.
fn extract_matched_ident(line: []const u8, col: u32, term: []const u8) []const u8 {
    var best: []const u8 = "";
    var best_score: usize = 0;
    var i: usize = 0;
    while (i < line.len) {
        if (!is_ident_start(line[i])) {
            i += 1;
            continue;
        }
        const start = i;
        i += 1;
        while (i < line.len and is_ident_byte(line[i])) : (i += 1) {}
        const tok = line[start..i];
        if (is_fallback_keyword(tok)) continue;
        const score = ident_match_score(tok, term);
        if (score > best_score) {
            best = tok;
            best_score = score;
        }
    }
    if (best_score > 0) return best;
    if (col < line.len) {
        var pos: usize = col;
        if (!is_ident_byte(line[pos]) and pos > 0 and is_ident_byte(line[pos - 1])) pos -= 1;
        if (is_ident_byte(line[pos])) {
            var s = pos;
            while (s > 0 and is_ident_byte(line[s - 1])) : (s -= 1) {}
            var e = pos + 1;
            while (e < line.len and is_ident_byte(line[e])) : (e += 1) {}
            if (is_ident_start(line[s])) {
                const tok = line[s..e];
                if (!is_fallback_keyword(tok)) return tok;
            }
        }
    }
    return "";
}

fn extract_import_target(line: []const u8, col: u32, term: []const u8) []const u8 {
    for ([_]u8{ '"', '\'' }) |quote| {
        if (std.mem.findScalar(u8, line, quote)) |first| {
            if (std.mem.findScalarPos(u8, line, first + 1, quote)) |second| {
                if (second > first + 1) return line[first + 1 .. second];
            }
        }
    }
    return extract_matched_ident(line, col, term);
}

fn fff_hit_to_row(
    arena: Allocator,
    entity: RepoEntity,
    rel_path: []const u8,
    term: []const u8,
    hit: fff.Hit,
) Allocator.Error!Row {
    const trimmed = std.mem.trim(u8, hit.text, " \t\r\n");
    const matched_ident = extract_matched_ident(hit.text, hit.column, term);
    var r: Row = .empty;
    try r.put(arena, "path", .{ .string = rel_path });
    try r.put(arena, "line", .{ .int = hit.line });
    switch (entity) {
        .symbols => {
            try r.put(arena, "end_line", .{ .int = hit.line });
            try r.put(arena, "name", .{ .string = matched_ident });
            try r.put(arena, "kind", .{
                .string = if (hit.is_definition) "definition" else "fuzzy_match",
            });
            try r.put(arena, "enclosing", .{ .string = "" });
            try r.put(arena, "signature", .{ .string = "" });
            try r.put(arena, "text", .{ .string = trimmed });
        },
        .refs => {
            try r.put(arena, "name", .{ .string = matched_ident });
            try r.put(arena, "enclosing", .{ .string = "" });
            try r.put(arena, "kind", .{
                .string = if (hit.is_definition) "definition" else "ref",
            });
            try r.put(arena, "text", .{ .string = trimmed });
        },
        .calls => {
            try r.put(arena, "callee", .{ .string = matched_ident });
            try r.put(arena, "enclosing", .{ .string = "" });
            try r.put(arena, "text", .{ .string = trimmed });
        },
        .strings => {
            try r.put(arena, "value", .{ .string = trimmed });
            try r.put(arena, "enclosing", .{ .string = "" });
            try r.put(arena, "text", .{ .string = trimmed });
        },
        .comments => {
            try r.put(arena, "text", .{ .string = trimmed });
            try r.put(arena, "enclosing", .{ .string = "" });
            try r.put(arena, "kind", .{ .string = "line" });
        },
        .imports => {
            const target = extract_import_target(hit.text, hit.column, term);
            try r.put(arena, "target", .{ .string = target });
            try r.put(arena, "alias", .{ .string = "" });
            try r.put(arena, "text", .{ .string = trimmed });
        },
        else => {
            try r.put(arena, "text", .{ .string = trimmed });
        },
    }
    return r;
}
