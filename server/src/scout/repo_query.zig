//! Unified declarative Repository / Filesystem / AST query backend (`query{}`).
//! Reuses `scout`'s file discovery, ignore rules, admission, parallel file loading, bounds,
//! and session `Store` (handles, `recall`, subagent cloning) while providing Level 1 universal
//! entities (`syntax/universal.zig`) and Level 2 on-demand AST queries (`syntax/ast_query.zig`).
const std = @import("std");
const Allocator = std.mem.Allocator;
const JsonValue = std.json.Value;
const universal = @import("../syntax/universal.zig");
const ast_query = @import("../syntax/ast_query.zig");
const ts = @import("../syntax/ts.zig");
const grammars = @import("../syntax/grammars.zig");
const scout_query = @import("query.zig");
const Scout = @import("tool.zig").Scout;
const Store = @import("store.zig");
const Finder = @import("finder.zig");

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
    le,
    like,
    in,
    not_in,
    null,
    contains,
    icontains,
    prefix,
    suffix,
    between,
    any,
    not,

    pub const ALL_NAMES: []const []const u8 = enum_names(WhereOp);
};

pub const AggOp = enum {
    count,
    sum,
    avg,
    min,
    max,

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
    inside,
    not_inside,
    contains,
    literal,
    captures,

    const ALL_NAMES: []const []const u8 = enum_names(RequestField);
};

fn enum_names(comptime E: type) []const []const u8 {
    const raw = @typeInfo(E).@"enum".field_names;
    comptime var names: [raw.len][]const u8 = undefined;
    inline for (raw, 0..) |n, i| names[i] = n;
    const final = names;
    return &final;
}

pub const Issue = struct {
    kind: []const u8,
    message: []const u8,
    did_you_mean: []const []const u8 = &.{},
};

pub const CellValue = union(enum) {
    null,
    string: []const u8,
    int: i64,
    float: f64,
    boolean: bool,

    pub fn as_number(self: CellValue) ?f64 {
        return switch (self) {
            .int => |i| @floatFromInt(i),
            .float => |f| f,
            .string => |s| std.fmt.parseFloat(f64, s) catch null,
            else => null,
        };
    }

    pub fn format_text(self: CellValue, arena: Allocator) Allocator.Error![]const u8 {
        return switch (self) {
            .null => "",
            .string => |s| s,
            .int => |i| std.fmt.allocPrint(arena, "{d}", .{i}),
            .float => |f| std.fmt.allocPrint(arena, "{d:.2}", .{f}),
            .boolean => |b| if (b) "true" else "false",
        };
    }
};

pub const Row = std.StringArrayHashMapUnmanaged(CellValue);

const SLICE_BYTES_MAX: usize = 160;
const DEFAULT_LIMIT: u32 = 64;
const MAX_LIMIT: u32 = 1024;

// ---------------------------------------------------------------------------
// Public entrypoints for Lane C wiring
// ---------------------------------------------------------------------------

/// Runs a unified repository/AST query from raw JSON arguments.
pub fn run_repo_query(
    scout: *Scout,
    arena: Allocator,
    args_json: []const u8,
    structured: bool,
) Allocator.Error!Result {
    const parsed = std.json.parseFromSliceLeaky(JsonValue, arena, args_json, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .text = "query arguments must be a valid JSON object",
            .failed = true,
        },
    };
    return run_repo_query_value(scout, arena, parsed, structured);
}

/// Runs a unified repository/AST query from a parsed `std.json.Value`.
pub fn run_repo_query_value(
    scout: *Scout,
    arena: Allocator,
    request: JsonValue,
    structured: bool,
) Allocator.Error!Result {
    if (request != .object) {
        return .{ .text = "query arguments must be a JSON object", .failed = true };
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
            return run_continue(scout, arena, cont.string, obj, structured);
        }
    }

    // 3. Batched queries
    if (obj.get("queries")) |qval| {
        if (qval == .array) {
            return run_batch(scout, arena, request, qval.array.items, structured);
        }
        return .{ .text = "queries must be a JSON array", .failed = true };
    }

    // 4. Single query
    var cache: ScanCache = .{};
    var batch_rows: std.StringHashMapUnmanaged([]Row) = .empty;
    const outcome = try execute_single(scout, arena, request, &cache, &batch_rows, 0);
    return render_outcome(scout, arena, outcome, structured);
}

/// Clones a stored query handle from `from_store` into `to_store` for subagent handoff.
/// Returns the new handle ID in `to_store`, or null if unknown/foreign/expired.
pub fn clone_handle(
    from_store: *Store,
    from_session: []const u8,
    to_store: *Store,
    to_session: []const u8,
    arena: Allocator,
    handle_id: []const u8,
    now_ms: i64,
) Allocator.Error!?[]const u8 {
    const got = try from_store.get(arena, from_session, handle_id, now_ms);
    if (got.why != .found) return null;
    var rec = got.record;
    rec.session = to_session;
    rec.clone_parent = got.record.short;
    rec.root = to_store.root;
    return to_store.put(arena, rec, now_ms);
}

// ---------------------------------------------------------------------------
// Scan cache (shared across batched `queries`)
// ---------------------------------------------------------------------------

const ScanCache = struct {
    loaded: bool = false,
    loaded_content: bool = false,
    collected: scout_query.Collected = .{ .sources = &.{} },
    roots: []const []const u8 = &.{},

    fn ensure(
        self: *ScanCache,
        scout: *Scout,
        arena: Allocator,
        roots: []const []const u8,
        need_content: bool,
    ) Allocator.Error!scout_query.Collected {
        if (self.loaded and (!need_content or self.loaded_content) and same_roots(self.roots, roots)) {
            return self.collected;
        }
        const tree = scout.access_tree();
        const bounds = scout.effective_bounds();
        self.collected = try scout_query.collect_sources(
            scout.io,
            arena,
            tree,
            scout.finder,
            bounds,
            roots,
            need_content,
        );
        self.roots = roots;
        self.loaded = true;
        self.loaded_content = need_content;
        return self.collected;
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

fn run_recall(
    scout: *Scout,
    arena: Allocator,
    handle_id: []const u8,
    structured: bool,
) Allocator.Error!Result {
    const store = scout.store orelse return .{
        .text = "query recall unavailable: no session store",
        .failed = true,
    };
    const got = try store.get(arena, scout.session, handle_id, scout.now_ms());
    if (got.why != .found) {
        return .{ .text = got.why.text(), .failed = true };
    }
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.print("Query {s} recalled (scope: {s}", .{ got.record.short, got.record.scope }) catch return error.OutOfMemory;
    if (got.record.clone_parent.len > 0) {
        w.print("; clone of {s}", .{got.record.clone_parent}) catch return error.OutOfMemory;
    }
    w.writeAll(").\n") catch return error.OutOfMemory;
    w.writeAll(got.record.text) catch return error.OutOfMemory;
    return .{
        .text = out.written(),
        .details_json = if (structured) got.record.request_json else "",
    };
}

fn run_continue(
    scout: *Scout,
    arena: Allocator,
    handle_id: []const u8,
    overrides: std.json.ObjectMap,
    structured: bool,
) Allocator.Error!Result {
    const store = scout.store orelse return .{
        .text = "query continue unavailable: no session store",
        .failed = true,
    };
    const got = try store.get(arena, scout.session, handle_id, scout.now_ms());
    if (got.why != .found) {
        return .{ .text = got.why.text(), .failed = true };
    }
    const saved = std.json.parseFromSliceLeaky(JsonValue, arena, got.record.request_json, .{}) catch {
        return .{ .text = "stored query handle cannot be resumed", .failed = true };
    };
    if (saved != .object) return .{ .text = "stored query handle is invalid", .failed = true };
    const orig_req = saved.object.get("request") orelse return .{
        .text = "stored query handle has no resumable request",
        .failed = true,
    };
    if (orig_req != .object) return .{ .text = "stored query request is invalid", .failed = true };

    var next_file_index: usize = 0;
    if (saved.object.get("next_file_index")) |nf| {
        if (nf == .integer and nf.integer >= 0) next_file_index = @intCast(nf.integer);
    }

    var merged = try orig_req.object.clone(arena);
    // Apply any caller overrides (like limit, offset, format) except `continue`.
    var it = overrides.iterator();
    while (it.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "continue")) continue;
        try merged.put(arena, entry.key_ptr.*, entry.value_ptr.*);
    }
    // If not file-bounded, advance row offset by stored `next_offset`.
    if (next_file_index == 0) {
        if (saved.object.get("next_offset")) |no| {
            if (no == .integer and no.integer >= 0 and overrides.get("offset") == null) {
                try merged.put(arena, "offset", no);
            }
        }
    }

    var cache: ScanCache = .{};
    var batch_rows: std.StringHashMapUnmanaged([]Row) = .empty;
    const outcome = try execute_single(
        scout,
        arena,
        .{ .object = merged },
        &cache,
        &batch_rows,
        next_file_index,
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
) Allocator.Error!Result {
    if (items.len == 0) {
        return .{ .text = "queries array must not be empty", .failed = true };
    }
    if (items.len > scout_query.QUERIES_MAX) {
        return .{ .text = "too many queries in one batch (max 8)", .failed = true };
    }

    var cache: ScanCache = .{};
    var batch_rows: std.StringHashMapUnmanaged([]Row) = .empty;
    var outcomes: std.ArrayList(QueryOutcome) = .empty;

    const root_obj = root_request.object;
    for (items, 0..) |item, idx| {
        if (item != .object) {
            return .{ .text = "each entry in queries must be an object", .failed = true };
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

        var outcome = try execute_single(scout, arena, .{ .object = merged }, &cache, &batch_rows, 0);
        outcome.id = sub_id;
        try batch_rows.put(arena, sub_id, outcome.all_rows);
        try outcomes.append(arena, outcome);
    }

    var text_out: std.Io.Writer.Allocating = .init(arena);
    const tw = &text_out.writer;
    var json_out: std.Io.Writer.Allocating = .init(arena);
    const jw = &json_out.writer;

    jw.writeAll("{\"queries\":[") catch return error.OutOfMemory;
    var any_failed = false;
    for (outcomes.items, 0..) |o, idx| {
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
    format: Format = .table,
    map_by: []const u8 = "",
    map_value: []const u8 = "",
    group_by: []const []const u8 = &.{},
    total: usize = 0,
    offset: u32 = 0,
    limit: u32 = DEFAULT_LIMIT,
    partial: bool = false,
    more: bool = false,
    next_offset: ?usize = null,
    next_file_index: ?usize = null,
    files_scanned: usize = 0,
    files_parsed: usize = 0,
    files_skipped_prefilter: usize = 0,
    fallback_files: usize = 0,
    coverage: Coverage = .syntax,
    fallback_notes: []const []const u8 = &.{},
    issues: []const Issue = &.{},
    failed: bool = false,
    error_text: []const u8 = "",
};

fn execute_single(
    scout: *Scout,
    arena: Allocator,
    request: JsonValue,
    cache: *ScanCache,
    batch_rows: *const std.StringHashMapUnmanaged([]Row),
    start_file_index: usize,
) Allocator.Error!QueryOutcome {
    const obj = request.object;
    var issues: std.ArrayList(Issue) = .empty;

    // Validate top-level keys (record non-fatal issues with did_you_mean for mistyped keys).
    {
        var it = obj.iterator();
        while (it.next()) |entry| {
            const k = entry.key_ptr.*;
            if (std.meta.stringToEnum(RequestField, k) == null) {
                const sugg = try ast_query.did_you_mean(arena, k, RequestField.ALL_NAMES, 3);
                try issues.append(arena, .{
                    .kind = "unknown_field",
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
            .error_text = "query requires \"from\" (entity name or query handle)",
            .issues = issues.items,
        };
    };
    if (from_val != .string or from_val.string.len == 0) {
        return .{
            .request = request,
            .failed = true,
            .error_text = "\"from\" must be a nonempty string",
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
                try issues.append(arena, .{
                    .kind = "unknown_format",
                    .message = try std.fmt.allocPrint(arena, "unknown format \"{s}\"", .{fv.string}),
                    .did_you_mean = sugg,
                });
            }
        }
    }

    const map_by = if (obj.get("by")) |v| (if (v == .string) v.string else "") else "";
    const map_value = if (obj.get("value")) |v| (if (v == .string) v.string else "") else "";
    const full_text = if (obj.get("full")) |v| (v == .bool and v.bool) else if (obj.get("slice")) |v| (v == .bool and !v.bool) else false;
    const limit = scout_query.option(obj.get("limit"), DEFAULT_LIMIT, 1) orelse DEFAULT_LIMIT;
    const capped_limit = @min(limit, MAX_LIMIT);
    const offset = scout_query.option(obj.get("offset"), 0, 0) orelse 0;

    // Determine source of rows: batch reference, stored handle refinement, or entity scan!
    var raw_rows: []Row = &.{};
    var roots: []const []const u8 = &.{};
    var partial = false;
    var next_file_index: ?usize = null;
    var files_scanned: usize = 0;
    var files_parsed: usize = 0;
    var files_skipped_prefilter: usize = 0;
    var fallback_files: usize = 0;
    var coverage: Coverage = .syntax;
    var fallback_notes: []const []const u8 = &.{};
    var known_columns: []const []const u8 = &.{};

    if (batch_rows.get(from_name)) |prev_rows| {
        raw_rows = prev_rows;
    } else if (std.meta.stringToEnum(RepoEntity, from_name)) |entity| {
        known_columns = entity_columns(entity);
        // Validate `where` / `select` column names for non-AST entities.
        if (entity != .ast) {
            try validate_entity_fields(arena, obj, known_columns, &issues);
        }

        // Resolve roots via scout's clean_roots
        var scope_obj = try obj.clone(arena);
        if (scope_obj.get("path") == null and scope_obj.get("paths") == null) {
            try scope_obj.put(arena, "path", .{ .string = "." });
        }
        const parsed_roots = try scout_query.parse_roots(
            arena,
            .{ .object = scope_obj },
            scout.access_tree().checkout,
        );
        roots = switch (parsed_roots) {
            .request => |r| r.roots,
            .failure => |reason| return .{
                .request = request,
                .failed = true,
                .error_text = reason,
                .issues = issues.items,
            },
        };

        // Check admission on roots
        const tree = scout.access_tree();
        for (roots) |r| {
            const denied = try tree.denied(arena, r);
            if (denied.len > 0) {
                return .{
                    .request = request,
                    .failed = true,
                    .error_text = try std.fmt.allocPrint(arena, "query blocked: {s}", .{denied}),
                    .issues = issues.items,
                };
            }
        }

        const glob_pat = if (obj.get("glob")) |v| (if (v == .string) v.string else "") else "";
        const lang_filter = if (obj.get("lang")) |v| (if (v == .string) v.string else "") else "";

        // Collect literal pre-filters from `where` + `contains` + `literal` + `match`
        var literals: std.ArrayList([]const u8) = .empty;
        if (obj.get("contains")) |v| if (v == .string and v.string.len > 0) try literals.append(arena, v.string);
        if (obj.get("literal")) |v| if (v == .string and v.string.len > 0) try literals.append(arena, v.string);
        if (obj.get("where")) |wv| try extract_where_literals(arena, wv, &literals);

        const need_content = entity != .files or literals.items.len > 0;
        const collected = try cache.ensure(scout, arena, roots, need_content);
        if (collected.partial) partial = true;

        const scan_res = try scan_entity(
            scout,
            arena,
            entity,
            collected.sources,
            obj,
            glob_pat,
            lang_filter,
            literals.items,
            start_file_index,
            &issues,
        );
        raw_rows = scan_res.rows;
        if (scan_res.partial) partial = true;
        next_file_index = scan_res.next_file_index;
        files_scanned = scan_res.files_scanned;
        files_parsed = scan_res.files_parsed;
        files_skipped_prefilter = scan_res.files_skipped_prefilter;
        fallback_files = scan_res.fallback_files;
        coverage = scan_res.coverage;
        fallback_notes = scan_res.fallback_notes;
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
    } else if (try load_handle_rows(scout, arena, from_name)) |stored_rows| {
        raw_rows = stored_rows;
    } else {
        const sugg = try ast_query.did_you_mean(arena, from_name, RepoEntity.ALL_NAMES, 5);
        try issues.append(arena, .{
            .kind = "unknown_entity",
            .message = try std.fmt.allocPrint(arena, "unknown entity or handle \"{s}\"", .{from_name}),
            .did_you_mean = sugg,
        });
        return .{
            .entity_name = from_name,
            .request = request,
            .issues = issues.items,
            .failed = true,
            .error_text = try format_issue_error(arena, issues.items[issues.items.len - 1]),
        };
    }

    // 1. Filter rows with `where`
    var filtered: std.ArrayList(Row) = .empty;
    if (obj.get("where")) |where_val| {
        for (raw_rows) |row| {
            if (try eval_where(arena, row, where_val, &issues)) {
                try filtered.append(arena, row);
            }
        }
    } else {
        try filtered.appendSlice(arena, raw_rows);
    }

    // 2. Group & Aggregate (`group` / `agg`)
    var group_cols: std.ArrayList([]const u8) = .empty;
    if (obj.get("group")) |gv| {
        switch (gv) {
            .string => |s| if (s.len > 0) try group_cols.append(arena, s),
            .array => |arr| for (arr.items) |it| {
                if (it == .string and it.string.len > 0) try group_cols.append(arena, it.string);
            },
            else => {},
        }
    }

    var working_rows: []Row = filtered.items;
    if (group_cols.items.len > 0 or obj.get("agg") != null) {
        working_rows = try apply_group_agg(arena, working_rows, group_cols.items, obj.get("agg"), &issues);
    }

    // 3. Post-aggregation `having`
    if (obj.get("having")) |having_val| {
        var after_having: std.ArrayList(Row) = .empty;
        for (working_rows) |row| {
            if (try eval_where(arena, row, having_val, &issues)) {
                try after_having.append(arena, row);
            }
        }
        working_rows = after_having.items;
    }

    // 4. Order (`order`)
    if (obj.get("order")) |order_val| {
        try apply_order(arena, working_rows, order_val);
    }

    // 5. Slice / full text normalization & `select` projection
    const select_cols = try parse_string_list(arena, obj.get("select"));
    var projected: std.ArrayList(Row) = .empty;
    for (working_rows) |row| {
        try projected.append(arena, try project_row(arena, row, select_cols, full_text));
    }

    // 6. Pagination (`offset` + `limit`)
    const total = projected.items.len;
    const start = @min(@as(usize, offset), total);
    const end = @min(start + capped_limit, total);
    const page = projected.items[start..end];
    const more = end < total or next_file_index != null;
    const next_offset: ?usize = if (end < total) end else null;

    // Determine output columns
    const columns = if (select_cols.len > 0)
        select_cols
    else if (page.len > 0)
        try row_keys(arena, page[0])
    else if (known_columns.len > 0)
        known_columns
    else
        &.{};

    return .{
        .entity_name = from_name,
        .request = request,
        .roots = roots,
        .all_rows = projected.items,
        .page_rows = page,
        .columns = columns,
        .format = format,
        .map_by = map_by,
        .map_value = map_value,
        .group_by = group_cols.items,
        .total = total,
        .offset = offset,
        .limit = capped_limit,
        .partial = partial,
        .more = more,
        .next_offset = next_offset,
        .next_file_index = next_file_index,
        .files_scanned = files_scanned,
        .files_parsed = files_parsed,
        .files_skipped_prefilter = files_skipped_prefilter,
        .fallback_files = fallback_files,
        .coverage = coverage,
        .fallback_notes = fallback_notes,
        .issues = issues.items,
    };
}

// ---------------------------------------------------------------------------
// Entity scanner (Level 1 + Level 2 AST)
// ---------------------------------------------------------------------------

const ScanResult = struct {
    rows: []Row = &.{},
    partial: bool = false,
    next_file_index: ?usize = null,
    files_scanned: usize = 0,
    files_parsed: usize = 0,
    files_skipped_prefilter: usize = 0,
    fallback_files: usize = 0,
    coverage: Coverage = .syntax,
    fallback_notes: []const []const u8 = &.{},
    fatal_error: []const u8 = "",
};

fn scan_entity(
    scout: *Scout,
    arena: Allocator,
    entity: RepoEntity,
    sources: []const scout_query.Source,
    obj: std.json.ObjectMap,
    glob_pat: []const u8,
    lang_filter: []const u8,
    literals: []const []const u8,
    start_file_index: usize,
    issues: *std.ArrayList(Issue),
) Allocator.Error!ScanResult {
    var rows: std.ArrayList(Row) = .empty;
    var files_scanned: usize = 0;
    var files_parsed: usize = 0;
    var files_skipped_prefilter: usize = 0;
    var fallback_files: usize = 0;
    var syntax_files: usize = 0;
    var fallback_notes: std.ArrayList([]const u8) = .empty;
    const parses_max = scout.effective_bounds().parses_max;

    // For `from="ast"`, extract match, inside, not_inside, and match literals upfront.
    var ast_match_src: []const u8 = "";
    var ast_inside: []const []const u8 = &.{};
    var ast_not_inside: []const []const u8 = &.{};
    var all_literals: std.ArrayList([]const u8) = .empty;
    try all_literals.appendSlice(arena, literals);

    if (entity == .ast) {
        const mv = obj.get("match") orelse return .{
            .fatal_error = "from=\"ast\" requires \"match\" S-expression query",
        };
        if (mv != .string or mv.string.len == 0) {
            return .{ .fatal_error = "\"match\" must be a nonempty string" };
        }
        ast_match_src = mv.string;
        ast_inside = try parse_string_list(arena, obj.get("inside"));
        ast_not_inside = try parse_string_list(arena, obj.get("not_inside"));
        const match_lits = try ast_query.extract_literals(arena, ast_match_src);
        try all_literals.appendSlice(arena, match_lits);
    }

    // Cache compiled AST queries per built-in grammar during this scan.
    var compiled_ast: std.AutoHashMapUnmanaged(grammars.Builtin, ast_query.CompiledQuery) = .empty;
    defer {
        var it = compiled_ast.valueIterator();
        while (it.next()) |cq| cq.deinit();
    }
    var compile_failed_langs: std.AutoHashMapUnmanaged(grammars.Builtin, void) = .empty;

    for (sources, 0..) |src, idx| {
        if (idx < start_file_index) continue;
        if (src.kind != .file) continue;
        if (glob_pat.len > 0 and !glob_match(glob_pat, src.path)) continue;

        const lang_info = universal.language_for_path(src.path);
        if (lang_filter.len > 0 and !lang_matches(lang_info, lang_filter)) continue;

        files_scanned += 1;

        if (entity == .files) {
            if (all_literals.items.len > 0 and !ast_query.file_passes_prefilter(src.data, all_literals.items)) {
                files_skipped_prefilter += 1;
                continue;
            }
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = src.path });
            try r.put(arena, "lang", .{ .string = lang_info.id });
            try r.put(arena, "bytes", .{ .int = @intCast(src.data.len) });
            try r.put(arena, "lines", .{ .int = @intCast(count_lines(src.data)) });
            try r.put(arena, "ext", .{ .string = grammars.extension_of(src.path) });
            try rows.append(arena, r);
            continue;
        }

        if (src.data.len == 0) continue;

        // Fast literal pre-filter before tree-sitter parsing!
        if (all_literals.items.len > 0 and !ast_query.file_passes_prefilter(src.data, all_literals.items)) {
            files_skipped_prefilter += 1;
            continue;
        }

        // Bounded parse budget check
        if (files_parsed >= parses_max) {
            return .{
                .rows = rows.items,
                .partial = true,
                .next_file_index = idx,
                .files_scanned = files_scanned,
                .files_parsed = files_parsed,
                .files_skipped_prefilter = files_skipped_prefilter,
            };
        }

        // Markdown entities don't require a tree-sitter parse
        if (entity == .headings or entity == .code_blocks or entity == .links) {
            if (lang_info.builtin != .markdown) continue;
            files_parsed += 1;
            const md = try universal.extract_markdown(arena, src.path, src.data);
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

        // Symbols entity reuses Scout's Finder (which uses TreeFinder + outline.scm)
        // and falls back cleanly to line_finder / heuristic extraction for grammar-less files.
        if (entity == .symbols) {
            files_parsed += 1;
            const syms = if (lang_info.builtin != null) blk: {
                syntax_files += 1;
                const defs = (try scout.finder.defs_with_metadata(arena, src.path, src.data)) orelse &.{};
                break :blk try universal.extract_symbols(arena, src.path, src.data, defs);
            } else blk: {
                fallback_files += 1;
                try record_fallback_note(arena, &fallback_notes, src.path, "line/text fallback (no tree-sitter grammar)");
                break :blk try universal.fallback_extract_symbols(arena, src.path, src.data);
            };
            for (syms) |s| {
                var r: Row = .empty;
                try r.put(arena, "path", .{ .string = s.path });
                try r.put(arena, "line", .{ .int = s.line });
                try r.put(arena, "end_line", .{ .int = s.end_line });
                try r.put(arena, "name", .{ .string = s.name });
                try r.put(arena, "kind", .{ .string = s.kind });
                try r.put(arena, "enclosing", .{ .string = s.enclosing });
                try r.put(arena, "signature", .{ .string = s.signature });
                try r.put(arena, "text", .{ .string = s.text });
                try rows.append(arena, r);
            }
            continue;
        }

        const builtin = lang_info.builtin orelse {
            // Grammar-less or uninstalled-grammar fallback for code entities (never fail).
            if (entity == .calls or entity == .strings or entity == .comments or
                entity == .imports or entity == .refs)
            {
                fallback_files += 1;
                try record_fallback_note(arena, &fallback_notes, src.path, "line/text fallback (no tree-sitter grammar)");
                try append_fallback_rows(arena, entity, src.path, src.data, &rows);
            }
            continue;
        };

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
                    .ok => |cq| try compiled_ast.put(arena, builtin, cq),
                    .failed => |fail| {
                        try compile_failed_langs.put(arena, builtin, {});
                        try issues.append(arena, .{
                            .kind = "ast_query_error",
                            .message = try std.fmt.allocPrint(arena, "[{s}] {s}", .{ lang_info.id, fail.message }),
                            .did_you_mean = fail.suggestions,
                        });
                        continue;
                    },
                }
            }
        }

        files_parsed += 1;
        const tree = universal.parse_tree(builtin, src.data) orelse {
            if (entity == .calls or entity == .strings or entity == .comments or
                entity == .imports or entity == .refs)
            {
                fallback_files += 1;
                try record_fallback_note(arena, &fallback_notes, src.path, "line/text fallback (tree-sitter parse failed)");
                try append_fallback_rows(arena, entity, src.path, src.data, &rows);
            }
            continue;
        };
        defer ts.ts_tree_delete(tree);
        syntax_files += 1;

        const defs: []const Finder.Def = switch (entity) {
            .calls, .strings, .comments, .refs, .ast => (try scout.finder.defs(arena, src.path, src.data)) orelse &.{},
            else => &.{},
        };

        switch (entity) {
            .calls => {
                const calls = try universal.extract_calls(arena, src.path, src.data, tree, defs);
                for (calls) |c| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = c.path });
                    try r.put(arena, "line", .{ .int = c.line });
                    try r.put(arena, "callee", .{ .string = c.callee });
                    try r.put(arena, "enclosing", .{ .string = c.enclosing });
                    try r.put(arena, "text", .{ .string = c.text });
                    try rows.append(arena, r);
                }
            },
            .strings => {
                const strs = try universal.extract_strings(arena, src.path, src.data, tree, defs);
                for (strs) |s| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = s.path });
                    try r.put(arena, "line", .{ .int = s.line });
                    try r.put(arena, "value", .{ .string = s.value });
                    try r.put(arena, "enclosing", .{ .string = s.enclosing });
                    try r.put(arena, "text", .{ .string = s.text });
                    try rows.append(arena, r);
                }
            },
            .comments => {
                const cmts = try universal.extract_comments(arena, src.path, src.data, tree, defs);
                for (cmts) |c| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = c.path });
                    try r.put(arena, "line", .{ .int = c.line });
                    try r.put(arena, "text", .{ .string = c.text });
                    try r.put(arena, "enclosing", .{ .string = c.enclosing });
                    try r.put(arena, "kind", .{ .string = @tagName(c.kind) });
                    try rows.append(arena, r);
                }
            },
            .imports => {
                const imps = try universal.extract_imports(arena, src.path, src.data, tree, builtin);
                for (imps) |imp| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = imp.path });
                    try r.put(arena, "line", .{ .int = imp.line });
                    try r.put(arena, "target", .{ .string = imp.target });
                    try r.put(arena, "alias", .{ .string = imp.alias });
                    try r.put(arena, "text", .{ .string = imp.text });
                    try rows.append(arena, r);
                }
            },
            .refs => {
                const refs = try universal.extract_refs(arena, src.path, src.data, tree, defs);
                for (refs) |rf| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = rf.path });
                    try r.put(arena, "line", .{ .int = rf.line });
                    try r.put(arena, "name", .{ .string = rf.name });
                    try r.put(arena, "enclosing", .{ .string = rf.enclosing });
                    try r.put(arena, "kind", .{ .string = @tagName(rf.kind) });
                    try r.put(arena, "text", .{ .string = rf.text });
                    try rows.append(arena, r);
                }
            },
            .pairs => {
                const pairs = try universal.extract_pairs(arena, src.path, src.data, tree, lang_info);
                for (pairs) |p| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = p.path });
                    try r.put(arena, "line", .{ .int = p.line });
                    try r.put(arena, "key", .{ .string = p.key });
                    try r.put(arena, "key_path", .{ .string = p.key_path });
                    try r.put(arena, "value", .{ .string = p.value });
                    try r.put(arena, "kind", .{ .string = @tagName(p.kind) });
                    try rows.append(arena, r);
                }
            },
            .ast => {
                const cq = compiled_ast.get(builtin) orelse continue;
                const matches = try ast_query.execute(arena, cq, tree, src.data, src.path, defs, .{
                    .inside = ast_inside,
                    .not_inside = ast_not_inside,
                });
                for (matches) |m| {
                    var r: Row = .empty;
                    try r.put(arena, "path", .{ .string = m.path });
                    try r.put(arena, "line", .{ .int = m.line });
                    try r.put(arena, "end_line", .{ .int = m.end_line });
                    try r.put(arena, "node_kind", .{ .string = m.node_kind });
                    try r.put(arena, "enclosing", .{ .string = m.enclosing });
                    try r.put(arena, "text", .{ .string = m.text });
                    // Expose each capture as both `<name>` and `captures.<name>` for `where`/`select`!
                    for (m.captures) |cap| {
                        if (cap.name.len == 0) continue;
                        if (!r.contains(cap.name)) {
                            try r.put(arena, cap.name, .{ .string = cap.text });
                        }
                        const prefixed = try std.fmt.allocPrint(arena, "captures.{s}", .{cap.name});
                        if (!r.contains(prefixed)) {
                            try r.put(arena, prefixed, .{ .string = cap.text });
                        }
                    }
                    try rows.append(arena, r);
                }
            },
            else => unreachable,
        }
    }

    // If `ast` failed to compile for all languages and produced 0 rows, mark fatal with the issue message.
    if (entity == .ast and rows.items.len == 0 and compile_failed_langs.count() > 0 and compiled_ast.count() == 0) {
        const msg = if (issues.items.len > 0) issues.items[issues.items.len - 1].message else "AST query compile failed";
        return .{
            .rows = &.{},
            .files_scanned = files_scanned,
            .files_parsed = files_parsed,
            .files_skipped_prefilter = files_skipped_prefilter,
            .fatal_error = msg,
        };
    }

    const cov: Coverage = if (fallback_files == 0)
        .syntax
    else if (syntax_files > 0)
        .mixed
    else
        .fallback;

    return .{
        .rows = rows.items,
        .files_scanned = files_scanned,
        .files_parsed = files_parsed,
        .files_skipped_prefilter = files_skipped_prefilter,
        .fallback_files = fallback_files,
        .coverage = cov,
        .fallback_notes = fallback_notes.items,
    };
}

fn record_fallback_note(
    arena: Allocator,
    notes: *std.ArrayList([]const u8),
    path: []const u8,
    reason: []const u8,
) Allocator.Error!void {
    const note = if (universal.missing_grammar_hint(path)) |hint|
        try std.fmt.allocPrint(arena, "{s}: {s}; {s}", .{ path, reason, hint })
    else
        try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, reason });
    for (notes.items) |existing| {
        if (std.mem.eql(u8, existing, note)) return;
    }
    try notes.append(arena, note);
}

fn append_fallback_rows(
    arena: Allocator,
    entity: RepoEntity,
    path: []const u8,
    data: []const u8,
    rows: *std.ArrayList(Row),
) Allocator.Error!void {
    switch (entity) {
        .calls => for (try universal.fallback_extract_calls(arena, path, data)) |c| {
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = c.path });
            try r.put(arena, "line", .{ .int = c.line });
            try r.put(arena, "callee", .{ .string = c.callee });
            try r.put(arena, "enclosing", .{ .string = c.enclosing });
            try r.put(arena, "text", .{ .string = c.text });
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
        .refs => for (try universal.fallback_extract_refs(arena, path, data)) |rf| {
            var r: Row = .empty;
            try r.put(arena, "path", .{ .string = rf.path });
            try r.put(arena, "line", .{ .int = rf.line });
            try r.put(arena, "name", .{ .string = rf.name });
            try r.put(arena, "enclosing", .{ .string = rf.enclosing });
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

fn eval_where(
    arena: Allocator,
    row: Row,
    clause: JsonValue,
    issues: *std.ArrayList(Issue),
) Allocator.Error!bool {
    if (clause != .object) return true;
    var it = clause.object.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const val = entry.value_ptr.*;

        // Top-level boolean combinators `any` and `not`
        if (std.mem.eql(u8, key, "any")) {
            if (val == .array) {
                var matched = false;
                for (val.array.items) |sub| {
                    if (try eval_where(arena, row, sub, issues)) {
                        matched = true;
                        break;
                    }
                }
                if (!matched) return false;
            }
            continue;
        }
        if (std.mem.eql(u8, key, "not")) {
            if (try eval_where(arena, row, val, issues)) return false;
            continue;
        }

        const cell = row.get(key) orelse CellValue.null;
        if (!try eval_field_pred(arena, cell, val, issues)) return false;
    }
    return true;
}

fn eval_field_pred(
    arena: Allocator,
    cell: CellValue,
    pred: JsonValue,
    issues: *std.ArrayList(Issue),
) Allocator.Error!bool {
    switch (pred) {
        .object => |ops| {
            var it = ops.iterator();
            while (it.next()) |entry| {
                const op_name = entry.key_ptr.*;
                const arg = entry.value_ptr.*;
                const op = std.meta.stringToEnum(WhereOp, op_name) orelse {
                    const sugg = try ast_query.did_you_mean(arena, op_name, WhereOp.ALL_NAMES, 3);
                    try append_unique_issue(arena, issues, "unknown_operator", op_name, sugg);
                    continue;
                };
                if (!try eval_op(arena, cell, op, arg, issues)) return false;
            }
            return true;
        },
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
) Allocator.Error!bool {
    return switch (op) {
        .eq => cell_equals_json(cell, arg),
        .ne => !cell_equals_json(cell, arg),
        .gt => compare_cell_json(cell, arg) == .gt,
        .lt => compare_cell_json(cell, arg) == .lt,
        .ge => blk: {
            const ord = compare_cell_json(cell, arg);
            break :blk ord == .gt or ord == .eq;
        },
        .le => blk: {
            const ord = compare_cell_json(cell, arg);
            break :blk ord == .lt or ord == .eq;
        },
        .like => blk: {
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk sql_like(arg.string, text);
        },
        .in => blk: {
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
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk std.mem.find(u8, text, arg.string) != null;
        },
        .icontains => blk: {
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk contains_ci(text, arg.string);
        },
        .prefix => blk: {
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk std.mem.startsWith(u8, text, arg.string);
        },
        .suffix => blk: {
            if (arg != .string) break :blk false;
            const text = try cell.format_text(arena);
            break :blk std.mem.endsWith(u8, text, arg.string);
        },
        .between => blk: {
            if (arg != .array or arg.array.items.len != 2) break :blk false;
            const lo = compare_cell_json(cell, arg.array.items[0]);
            const hi = compare_cell_json(cell, arg.array.items[1]);
            break :blk (lo == .gt or lo == .eq) and (hi == .lt or hi == .eq);
        },
        .any => blk: {
            if (arg != .array) break :blk false;
            for (arg.array.items) |sub| {
                if (try eval_field_pred(arena, cell, sub, issues)) break :blk true;
            }
            break :blk false;
        },
        .not => !try eval_field_pred(arena, cell, arg, issues),
    };
}

fn cell_equals_json(cell: CellValue, val: JsonValue) bool {
    return switch (val) {
        .null => cell == .null,
        .bool => |b| switch (cell) {
            .boolean => |cb| cb == b,
            .string => |s| std.mem.eql(u8, s, if (b) "true" else "false"),
            else => false,
        },
        .integer => |i| switch (cell) {
            .int => |ci| ci == i,
            .float => |cf| cf == @as(f64, @floatFromInt(i)),
            .string => |s| (std.fmt.parseInt(i64, s, 10) catch return false) == i,
            else => false,
        },
        .float => |f| if (cell.as_number()) |n| n == f else false,
        .string => |s| switch (cell) {
            .string => |cs| std.mem.eql(u8, cs, s),
            .int => |ci| (std.fmt.parseInt(i64, s, 10) catch return false) == ci,
            .boolean => |cb| std.mem.eql(u8, s, if (cb) "true" else "false"),
            else => false,
        },
        else => false,
    };
}

fn compare_cell_json(cell: CellValue, val: JsonValue) std.math.Order {
    const rhs_num: ?f64 = switch (val) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
    if (rhs_num) |rn| {
        if (cell.as_number()) |ln| {
            return std.math.order(ln, rn);
        }
    }
    const lhs = switch (cell) {
        .string => |s| s,
        else => "",
    };
    const rhs = switch (val) {
        .string => |s| s,
        else => "",
    };
    return std.mem.order(u8, lhs, rhs);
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
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Fast literal pre-filter extraction from `where`
// ---------------------------------------------------------------------------

fn extract_where_literals(
    arena: Allocator,
    where_val: JsonValue,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    if (where_val != .object) return;
    var it = where_val.object.iterator();
    while (it.next()) |entry| {
        const col = entry.key_ptr.*;
        const val = entry.value_ptr.*;
        // Only columns whose value is guaranteed to appear verbatim in file source bytes
        if (!is_source_text_column(col)) continue;
        switch (val) {
            .string => |s| if (s.len >= 2) try out.append(arena, s),
            .object => |ops| {
                if (ops.get("eq")) |v| if (v == .string and v.string.len >= 2) try out.append(arena, v.string);
                if (ops.get("contains")) |v| if (v == .string and v.string.len >= 2) try out.append(arena, v.string);
                if (ops.get("prefix")) |v| if (v == .string and v.string.len >= 2) try out.append(arena, v.string);
                if (ops.get("suffix")) |v| if (v == .string and v.string.len >= 2) try out.append(arena, v.string);
            },
            else => {},
        }
    }
}

fn is_source_text_column(col: []const u8) bool {
    return std.mem.eql(u8, col, "name") or
        std.mem.eql(u8, col, "callee") or
        std.mem.eql(u8, col, "value") or
        std.mem.eql(u8, col, "key") or
        std.mem.eql(u8, col, "target") or
        std.mem.eql(u8, col, "text") or
        std.mem.eql(u8, col, "signature");
}

// ---------------------------------------------------------------------------
// Grouping & Aggregation (`group` + `agg`)
// ---------------------------------------------------------------------------

const AggSpec = struct {
    alias: []const u8,
    op: AggOp,
    field: []const u8,
};

fn apply_group_agg(
    arena: Allocator,
    rows: []const Row,
    group_cols: []const []const u8,
    agg_val: ?JsonValue,
    issues: *std.ArrayList(Issue),
) Allocator.Error![]Row {
    var specs: std.ArrayList(AggSpec) = .empty;
    if (agg_val) |av| {
        if (av == .object) {
            var it = av.object.iterator();
            while (it.next()) |entry| {
                const alias = entry.key_ptr.*;
                const def = entry.value_ptr.*;
                switch (def) {
                    .string => |s| {
                        if (std.meta.stringToEnum(AggOp, s)) |op| {
                            try specs.append(arena, .{ .alias = alias, .op = op, .field = "*" });
                        } else {
                            const sugg = try ast_query.did_you_mean(arena, s, AggOp.ALL_NAMES, 3);
                            try append_unique_issue(arena, issues, "unknown_agg", s, sugg);
                        }
                    },
                    .object => |ao| {
                        var ait = ao.iterator();
                        if (ait.next()) |ae| {
                            const op_str = ae.key_ptr.*;
                            const fld = if (ae.value_ptr.* == .string) ae.value_ptr.*.string else "*";
                            if (std.meta.stringToEnum(AggOp, op_str)) |op| {
                                try specs.append(arena, .{ .alias = alias, .op = op, .field = fld });
                            } else {
                                const sugg = try ast_query.did_you_mean(arena, op_str, AggOp.ALL_NAMES, 3);
                                try append_unique_issue(arena, issues, "unknown_agg", op_str, sugg);
                            }
                        }
                    },
                    else => {},
                }
            }
        }
    }
    if (specs.items.len == 0) {
        try specs.append(arena, .{ .alias = "count", .op = .count, .field = "*" });
    }

    const Bucket = struct {
        key_cells: []CellValue,
        members: std.ArrayList(Row) = .empty,
    };
    var buckets: std.StringArrayHashMapUnmanaged(Bucket) = .empty;

    for (rows) |row| {
        var key_buf: std.ArrayList(u8) = .empty;
        const kcells = try arena.alloc(CellValue, group_cols.len);
        for (group_cols, 0..) |gc, i| {
            const cv = row.get(gc) orelse CellValue.null;
            kcells[i] = cv;
            if (i > 0) try key_buf.append(arena, 0x1f);
            try key_buf.appendSlice(arena, try cv.format_text(arena));
        }
        const gop = try buckets.getOrPut(arena, key_buf.items);
        if (!gop.found_existing) {
            gop.value_ptr.* = .{ .key_cells = kcells };
        }
        try gop.value_ptr.members.append(arena, row);
    }

    var out: std.ArrayList(Row) = .empty;
    var bit = buckets.iterator();
    while (bit.next()) |entry| {
        const b = entry.value_ptr.*;
        var r: Row = .empty;
        for (group_cols, 0..) |gc, i| {
            try r.put(arena, gc, b.key_cells[i]);
        }
        for (specs.items) |sp| {
            const val = compute_agg(sp, b.members.items);
            try r.put(arena, sp.alias, val);
        }
        try out.append(arena, r);
    }
    return out.items;
}

fn compute_agg(spec: AggSpec, members: []const Row) CellValue {
    switch (spec.op) {
        .count => {
            if (std.mem.eql(u8, spec.field, "*") or spec.field.len == 0) {
                return .{ .int = @intCast(members.len) };
            }
            var n: i64 = 0;
            for (members) |m| {
                if (m.get(spec.field)) |c| {
                    if (c != .null) n += 1;
                }
            }
            return .{ .int = n };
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
    }
}

fn compare_cells(a: CellValue, b: CellValue) std.math.Order {
    if (a.as_number()) |an| {
        if (b.as_number()) |bn| return std.math.order(an, bn);
    }
    const as = switch (a) {
        .string => |s| s,
        else => "",
    };
    const bs = switch (b) {
        .string => |s| s,
        else => "",
    };
    return std.mem.order(u8, as, bs);
}

// ---------------------------------------------------------------------------
// Ordering & Projection
// ---------------------------------------------------------------------------

const OrderSpec = struct { field: []const u8, desc: bool };

fn apply_order(arena: Allocator, rows: []Row, order_val: JsonValue) Allocator.Error!void {
    const raw_specs = try parse_string_list(arena, order_val);
    if (raw_specs.len == 0) return;
    var specs: std.ArrayList(OrderSpec) = .empty;
    for (raw_specs) |s| {
        const trimmed = std.mem.trim(u8, s, " \t");
        if (trimmed.len == 0) continue;
        if (trimmed[0] == '-') {
            try specs.append(arena, .{ .field = trimmed[1..], .desc = true });
        } else if (std.mem.endsWith(u8, trimmed, " desc") or std.mem.endsWith(u8, trimmed, " DESC")) {
            try specs.append(arena, .{ .field = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 5], " \t"), .desc = true });
        } else if (std.mem.endsWith(u8, trimmed, " asc") or std.mem.endsWith(u8, trimmed, " ASC")) {
            try specs.append(arena, .{ .field = std.mem.trimEnd(u8, trimmed[0 .. trimmed.len - 4], " \t"), .desc = false });
        } else {
            try specs.append(arena, .{ .field = trimmed, .desc = false });
        }
    }
    const Ctx = struct {
        specs: []const OrderSpec,
        fn less(ctx: @This(), a: Row, b: Row) bool {
            for (ctx.specs) |sp| {
                const ca = a.get(sp.field) orelse CellValue.null;
                const cb = b.get(sp.field) orelse CellValue.null;
                const ord = compare_cells(ca, cb);
                if (ord != .eq) return if (sp.desc) ord == .gt else ord == .lt;
            }
            return false;
        }
    };
    std.mem.sort(Row, rows, Ctx{ .specs = specs.items }, Ctx.less);
}

fn project_row(
    arena: Allocator,
    row: Row,
    select_cols: []const []const u8,
    full_text: bool,
) Allocator.Error!Row {
    var out: Row = .empty;
    if (select_cols.len > 0) {
        for (select_cols) |col| {
            const val = row.get(col) orelse CellValue.null;
            try out.put(arena, col, maybe_slice(val, full_text));
        }
    } else {
        var it = row.iterator();
        while (it.next()) |entry| {
            // Skip duplicate `captures.<name>` aliases from default display unless selected
            if (std.mem.startsWith(u8, entry.key_ptr.*, "captures.")) continue;
            try out.put(arena, entry.key_ptr.*, maybe_slice(entry.value_ptr.*, full_text));
        }
    }
    return out;
}

fn maybe_slice(val: CellValue, full_text: bool) CellValue {
    if (full_text) return val;
    return switch (val) {
        .string => |s| if (s.len > SLICE_BYTES_MAX) .{ .string = s[0..SLICE_BYTES_MAX] } else val,
        else => val,
    };
}

// ---------------------------------------------------------------------------
// Rendering & Store persistence (qid / recall / continue / clone)
// ---------------------------------------------------------------------------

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

    var body_buf: std.Io.Writer.Allocating = .init(arena);
    const bw = &body_buf.writer;
    try render_format(bw, arena, outcome);

    if (outcome.issues.len > 0) {
        bw.writeAll("\nissues:\n") catch return error.OutOfMemory;
        for (outcome.issues) |iss| {
            bw.print("  - {s}", .{iss.message}) catch return error.OutOfMemory;
            if (iss.did_you_mean.len > 0) {
                bw.writeAll(" (did you mean: ") catch return error.OutOfMemory;
                for (iss.did_you_mean, 0..) |s, idx| {
                    if (idx > 0) bw.writeAll(", ") catch return error.OutOfMemory;
                    bw.writeAll(s) catch return error.OutOfMemory;
                }
                bw.writeAll(")") catch return error.OutOfMemory;
            }
            bw.writeAll("\n") catch return error.OutOfMemory;
        }
    }

    const body_text = body_buf.written();

    // Persist in Scout.store so caller gets a `qid` handle for `recall`, `from="<qid>"`, `continue`, and cloning!
    var qid: []const u8 = "";
    const payload_json = try encode_store_payload(arena, outcome);
    if (scout.store) |store| {
        const scope = if (outcome.roots.len > 0)
            try std.mem.join(arena, ", ", outcome.roots)
        else
            outcome.entity_name;
        if (try store.put(arena, .{
            .session = scout.session,
            .scope = scope,
            .text = body_text,
            .request_json = payload_json,
            .roots = outcome.roots,
        }, scout.now_ms())) |short| {
            qid = short;
        }
    }

    var final_text: std.Io.Writer.Allocating = .init(arena);
    const fw = &final_text.writer;
    if (qid.len > 0) {
        fw.print("qid={s} from={s} rows={d}/{d}", .{
            qid,
            outcome.entity_name,
            outcome.page_rows.len,
            outcome.total,
        }) catch return error.OutOfMemory;
    } else {
        fw.print("from={s} rows={d}/{d}", .{
            outcome.entity_name,
            outcome.page_rows.len,
            outcome.total,
        }) catch return error.OutOfMemory;
    }
    if (outcome.partial) fw.writeAll(" partial=true") catch return error.OutOfMemory;
    if (outcome.fallback_files > 0) {
        fw.print(" coverage={s} fallback_files={d}", .{
            @tagName(outcome.coverage),
            outcome.fallback_files,
        }) catch return error.OutOfMemory;
    }
    if (outcome.more) {
        if (outcome.next_offset) |no| {
            fw.print(" next={d}", .{no}) catch return error.OutOfMemory;
        } else if (outcome.next_file_index) |nf| {
            fw.print(" next_file={d}", .{nf}) catch return error.OutOfMemory;
        }
    }
    fw.writeAll("\n") catch return error.OutOfMemory;
    fw.writeAll(body_text) catch return error.OutOfMemory;

    const details_json = if (structured)
        try encode_outcome_json(arena, outcome, qid)
    else
        "";

    return .{
        .text = final_text.written(),
        .details_json = details_json,
    };
}

fn render_format(w: *std.Io.Writer, arena: Allocator, o: QueryOutcome) Allocator.Error!void {
    switch (o.format) {
        .table => {
            if (o.columns.len == 0 or o.page_rows.len == 0) {
                w.writeAll("(0 rows)\n") catch return error.OutOfMemory;
                return;
            }
            for (o.columns, 0..) |col, i| {
                if (i > 0) w.writeAll("\t") catch return error.OutOfMemory;
                w.writeAll(col) catch return error.OutOfMemory;
            }
            w.writeAll("\n") catch return error.OutOfMemory;
            for (o.page_rows) |row| {
                for (o.columns, 0..) |col, i| {
                    if (i > 0) w.writeAll("\t") catch return error.OutOfMemory;
                    const cell = row.get(col) orelse CellValue.null;
                    const txt = try cell.format_text(arena);
                    try write_single_line(w, txt);
                }
                w.writeAll("\n") catch return error.OutOfMemory;
            }
        },
        .rows => {
            try write_rows_json(w, o.page_rows);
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
                    try write_row_json(w, row);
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
            var groups: std.StringArrayHashMapUnmanaged(std.ArrayList(Row)) = .empty;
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
                w.print("{f}:", .{std.json.fmt(entry.key_ptr.*, .{})}) catch return error.OutOfMemory;
                try write_rows_json(w, entry.value_ptr.items);
            }
            w.writeAll("}\n") catch return error.OutOfMemory;
        },
        .summary => {
            w.print("entity={s} total={d} shown={d} scanned={d} parsed={d} skipped_prefilter={d}\n", .{
                o.entity_name,
                o.total,
                o.page_rows.len,
                o.files_scanned,
                o.files_parsed,
                o.files_skipped_prefilter,
            }) catch return error.OutOfMemory;
        },
    }
}

fn encode_outcome_json(arena: Allocator, o: QueryOutcome, qid: []const u8) Allocator.Error![]const u8 {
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
        o.partial,
        o.more,
    }) catch return error.OutOfMemory;
    if (o.next_offset) |no| {
        w.print(",\"next\":{d}", .{no}) catch return error.OutOfMemory;
    } else if (o.next_file_index) |nf| {
        w.print(",\"next_file\":{d}", .{nf}) catch return error.OutOfMemory;
    }
    w.print(",\"files_scanned\":{d},\"files_parsed\":{d},\"files_skipped_prefilter\":{d},\"coverage\":{f},\"fallback_files\":{d}", .{
        o.files_scanned,
        o.files_parsed,
        o.files_skipped_prefilter,
        std.json.fmt(@tagName(o.coverage), .{}),
        o.fallback_files,
    }) catch return error.OutOfMemory;
    if (o.fallback_notes.len > 0) {
        w.writeAll(",\"fallback_notes\":[") catch return error.OutOfMemory;
        for (o.fallback_notes, 0..) |note, i| {
            if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
            w.print("{f}", .{std.json.fmt(note, .{})}) catch return error.OutOfMemory;
        }
        w.writeAll("]") catch return error.OutOfMemory;
    }
    if (o.failed) {
        w.print(",\"failed\":true,\"error\":{f}", .{std.json.fmt(o.error_text, .{})}) catch return error.OutOfMemory;
    }
    w.writeAll(",\"rows\":") catch return error.OutOfMemory;
    try write_rows_json(w, o.page_rows);
    w.writeAll(",\"issues\":[") catch return error.OutOfMemory;
    for (o.issues, 0..) |iss, i| {
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        w.print("{{\"kind\":{f},\"message\":{f},\"did_you_mean\":[", .{
            std.json.fmt(iss.kind, .{}),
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

fn encode_store_payload(arena: Allocator, o: QueryOutcome) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll("{\"entity\":") catch return error.OutOfMemory;
    w.print("{f},\"request\":{f}", .{
        std.json.fmt(o.entity_name, .{}),
        std.json.fmt(o.request, .{}),
    }) catch return error.OutOfMemory;
    if (o.next_file_index) |nf| {
        w.print(",\"next_file_index\":{d}", .{nf}) catch return error.OutOfMemory;
    }
    if (o.next_offset) |no| {
        w.print(",\"next_offset\":{d}", .{no}) catch return error.OutOfMemory;
    }
    w.writeAll(",\"rows\":") catch return error.OutOfMemory;
    try write_rows_json(w, o.all_rows);
    w.writeAll("}") catch return error.OutOfMemory;
    return out.written();
}

fn load_handle_rows(scout: *Scout, arena: Allocator, handle_id: []const u8) Allocator.Error!?[]Row {
    const store = scout.store orelse return null;
    const got = try store.get(arena, scout.session, handle_id, scout.now_ms());
    if (got.why != .found or got.record.request_json.len == 0) return null;
    const saved = std.json.parseFromSliceLeaky(JsonValue, arena, got.record.request_json, .{}) catch return null;
    if (saved != .object) return null;
    const rows_val = saved.object.get("rows") orelse return null;
    if (rows_val != .array) return null;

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
                .float => |f| .{ .float = f },
                .string => |s| .{ .string = s },
                else => .null,
            };
            try r.put(arena, entry.key_ptr.*, cell);
        }
        try out.append(arena, r);
    }
    return out.items;
}

fn write_rows_json(w: *std.Io.Writer, rows: []const Row) Allocator.Error!void {
    w.writeAll("[") catch return error.OutOfMemory;
    for (rows, 0..) |row, i| {
        if (i > 0) w.writeAll(",") catch return error.OutOfMemory;
        try write_row_json(w, row);
    }
    w.writeAll("]") catch return error.OutOfMemory;
}

fn write_row_json(w: *std.Io.Writer, row: Row) Allocator.Error!void {
    w.writeAll("{") catch return error.OutOfMemory;
    var it = row.iterator();
    var idx: usize = 0;
    while (it.next()) |entry| : (idx += 1) {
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
        .float => |f| w.print("{d:.4}", .{f}) catch return error.OutOfMemory,
        .string => |s| w.print("{f}", .{std.json.fmt(s, .{})}) catch return error.OutOfMemory,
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

fn entity_columns(entity: RepoEntity) []const []const u8 {
    return switch (entity) {
        .files => &.{ "path", "lang", "bytes", "lines", "ext" },
        .symbols => &.{ "path", "line", "end_line", "name", "kind", "enclosing", "signature", "text" },
        .calls => &.{ "path", "line", "callee", "enclosing", "text" },
        .strings => &.{ "path", "line", "value", "enclosing", "text" },
        .comments => &.{ "path", "line", "text", "enclosing", "kind" },
        .imports => &.{ "path", "line", "target", "alias", "text" },
        .refs => &.{ "path", "line", "name", "enclosing", "kind", "text" },
        .headings => &.{ "path", "line", "level", "text", "parent" },
        .code_blocks => &.{ "path", "line", "end_line", "lang", "text", "heading" },
        .links => &.{ "path", "line", "text", "target", "heading" },
        .pairs => &.{ "path", "line", "key", "key_path", "value", "kind" },
        .ast => &.{ "path", "line", "end_line", "node_kind", "enclosing", "text" },
    };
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
                if (std.mem.eql(u8, k, "any") or std.mem.eql(u8, k, "not")) continue;
                if (!contains_str(known, k)) {
                    const sugg = try ast_query.did_you_mean(arena, k, known, 3);
                    try append_unique_issue(arena, issues, "unknown_column", k, sugg);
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
                    try append_unique_issue(arena, issues, "unknown_column", item.string, sugg);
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
    kind: []const u8,
    bad_name: []const u8,
    sugg: []const []const u8,
) Allocator.Error!void {
    const msg = try std.fmt.allocPrint(arena, "{s} \"{s}\"", .{ kind, bad_name });
    for (issues.items) |existing| {
        if (std.mem.eql(u8, existing.message, msg)) return;
    }
    try issues.append(arena, .{ .kind = kind, .message = msg, .did_you_mean = sugg });
}

fn format_issue_error(arena: Allocator, iss: Issue) Allocator.Error![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    const w = &out.writer;
    w.writeAll(iss.message) catch return error.OutOfMemory;
    if (iss.did_you_mean.len > 0) {
        w.writeAll("; did you mean: ") catch return error.OutOfMemory;
        for (iss.did_you_mean, 0..) |s, i| {
            if (i > 0) w.writeAll(", ") catch return error.OutOfMemory;
            w.writeAll(s) catch return error.OutOfMemory;
        }
        w.writeAll("?") catch return error.OutOfMemory;
    }
    return out.written();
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
    const out = try arena.alloc([]const u8, row.count());
    var it = row.iterator();
    var i: usize = 0;
    while (it.next()) |entry| : (i += 1) out[i] = entry.key_ptr.*;
    return out;
}

fn count_lines(data: []const u8) usize {
    if (data.len == 0) return 0;
    var n: usize = 1;
    for (data) |c| {
        if (c == '\n') n += 1;
    }
    return n;
}

fn lang_matches(info: universal.LangInfo, filter: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(info.id, filter)) return true;
    if (info.is_zon and std.ascii.eqlIgnoreCase(filter, "zon")) return true;
    if (universal.builtin_for_lang_name(filter)) |wanted| {
        if (info.builtin) |actual| {
            if (actual == wanted and !std.ascii.eqlIgnoreCase(filter, "zon")) return true;
        }
    }
    return false;
}

/// Glob matcher supporting `*`, `**`, and `?` over slash-separated paths.
/// A pattern without `/` matches either the full path or the basename (like `*.zig`).
pub fn glob_match(pattern: []const u8, path: []const u8) bool {
    if (std.mem.findScalar(u8, pattern, '/') == null) {
        const base = if (std.mem.findScalarLast(u8, path, '/')) |i| path[i + 1 ..] else path;
        if (glob_match_raw(pattern, base)) return true;
    }
    return glob_match_raw(pattern, path);
}

fn glob_match_raw(pat: []const u8, str: []const u8) bool {
    var pi: usize = 0;
    var si: usize = 0;
    var star_pi: ?usize = null;
    var star_si: usize = 0;
    var star_crosses_slash = false;

    while (si < str.len) {
        if (pi + 1 < pat.len and pat[pi] == '*' and pat[pi + 1] == '*') {
            pi += 2;
            if (pi < pat.len and pat[pi] == '/') pi += 1;
            star_pi = pi;
            star_si = si;
            star_crosses_slash = true;
            continue;
        }
        if (pi < pat.len and pat[pi] == '*') {
            pi += 1;
            star_pi = pi;
            star_si = si;
            star_crosses_slash = false;
            continue;
        }
        if (pi < pat.len and (pat[pi] == '?' and str[si] != '/' or pat[pi] == str[si])) {
            pi += 1;
            si += 1;
            continue;
        }
        if (star_pi) |sp| {
            if (!star_crosses_slash and str[star_si] == '/') return false;
            star_si += 1;
            si = star_si;
            pi = sp;
            continue;
        }
        return false;
    }
    while (pi < pat.len and pat[pi] == '*') pi += 1;
    return pi == pat.len;
}

// ---------------------------------------------------------------------------
// Comprehensive Unit & Contract Tests
// ---------------------------------------------------------------------------

const tree_module = @import("tree.zig");
const TreeFinder = @import("../syntax/tree_finder.zig");

const TestFixture = struct {
    tmp: std.testing.TmpDir,
    root_path: []const u8,
    disk: tree_module.DiskTree,
    tf: TreeFinder,
    store: Store,
    scout: Scout,

    fn init(arena: Allocator) !*TestFixture {
        const self = try arena.create(TestFixture);
        self.tmp = std.testing.tmpDir(.{});
        self.root_path = try self.tmp.dir.realPathFileAlloc(std.testing.io, ".", arena);

        // Populate a realistic mini-repo covering Zig, Markdown, YAML, JSON, TOML, ZON
        try write_file(self.tmp.dir, "src/main.zig",
            \\/// Entry module doc comment
            \\const std = @import("std");
            \\const cfg = @import("config.zig");
            \\
            \\pub fn start_server(port: u16) void {
            \\    // start listener
            \\    const banner = "ymir-ready";
            \\    cfg.listen(port, banner);
            \\}
            \\
            \\fn helper() u32 {
            \\    return 42;
            \\}
        );
        try write_file(self.tmp.dir, "src/config.zig",
            \\pub fn listen(port: u16, msg: []const u8) void {
            \\    _ = port;
            \\    _ = msg;
            \\}
        );
        try write_file(self.tmp.dir, "docs/README.md",
            \\# Ymir
            \\See [Architecture](docs/arch.md) for details.
            \\## Quick Start
            \\```zig
            \\const x = 1;
            \\```
            \\Visit <https://example.org/docs>.
        );
        try write_file(self.tmp.dir, "config/app.yaml",
            \\server:
            \\  port: 8080
            \\  host: localhost
        );
        try write_file(self.tmp.dir, "config/app.json",
            \\{"server": {"port": 9090, "tls": true}}
        );
        try write_file(self.tmp.dir, "config/app.toml",
            \\[server]
            \\port = 7070
            \\mode = "fast"
        );
        try write_file(self.tmp.dir, "build.zig.zon",
            \\.{
            \\    .name = "ymir",
            \\    .server = .{
            \\        .port = 6060,
            \\    },
            \\}
        );

        self.disk = .{ .io = std.testing.io, .root = self.tmp.dir };
        self.tf = .{ .io = std.testing.io };
        self.store = Store.init(std.testing.allocator, "rq".*);
        self.store.root = self.root_path;
        var t = self.disk.tree();
        t.checkout = self.root_path;
        self.scout = .{
            .io = std.testing.io,
            .tree = t,
            .finder = self.tf.finder(),
            .store = &self.store,
            .session = "sess-1",
        };
        return self;
    }

    fn deinit(self: *TestFixture) void {
        self.store.deinit();
        self.tf.deinit();
        self.tmp.cleanup();
    }

    fn write_file(dir: std.Io.Dir, sub_path: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(sub_path)) |parent| {
            try dir.createDirPath(std.testing.io, parent);
        }
        try dir.writeFile(std.testing.io, .{ .sub_path = sub_path, .data = data });
    }
};

test "repo_query: all 11 universal entities across Zig, Markdown, YAML, JSON, TOML, ZON" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // 1. files
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","glob":"*.zig","order":"path"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/config.zig") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "src/main.zig") != null);
    }

    // 2. symbols
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","where":{"name":"start_server"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"name\":\"start_server\"") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"kind\":\"function\"") != null);
    }

    // 3. calls
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"calls","where":{"callee":{"contains":"listen"}}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "cfg.listen") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"enclosing\":\"start_server\"") != null);
    }

    // 4. strings
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"strings","where":{"value":"ymir-ready"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"value\":\"ymir-ready\"") != null);
    }

    // 5. comments
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"comments","where":{"kind":"doc"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "Entry module doc comment") != null);
    }

    // 6. imports
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"imports","where":{"target":"config.zig"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"alias\":\"cfg\"") != null);
    }

    // 7. refs
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"refs","where":{"name":"banner","enclosing":"start_server"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"name\":\"banner\"") != null);
    }

    // 8. headings
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"headings","where":{"level":2}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"text\":\"Quick Start\"") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"parent\":\"Ymir\"") != null);
    }

    // 9. code_blocks
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"code_blocks","where":{"lang":"zig"}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"heading\":\"Quick Start\"") != null);
    }

    // 10. links
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"links","where":{"target":{"prefix":"docs/"}}}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"text\":\"Architecture\"") != null);
    }

    // 11. pairs across YAML, JSON, TOML, ZON
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"pairs","where":{"key_path":"server.port"},"order":"value"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "6060") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "7070") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "8080") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "9090") != null);
    }
}

test "repo_query: Level 2 from=ast with capture filters, inside/not_inside, literal pre-filter, and did_you_mean" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Capture filter + inside filter + literal pre-filter
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig","match":"(call_expression function: (_) @fn)","where":{"fn":{"contains":"listen"}},"inside":"start_server"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "cfg.listen") != null);
        // `src/config.zig` does not contain "listen" as a call? Wait: it defines `listen`, so let's test prefilter explicitly with a unique literal!
    }

    // Explicit literal pre-filter skips non-matching files without parsing them
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig","match":"(string) @s","contains":"ymir-ready","where":{"s":{"contains":"ymir-ready"}}}
        , true);
        try std.testing.expect(!r.failed);
        const parsed = try std.json.parseFromSliceLeaky(JsonValue, arena, r.details_json, .{});
        try std.testing.expect(parsed.object.get("files_skipped_prefilter").?.integer >= 1);
        try std.testing.expectEqual(@as(i64, 1), parsed.object.get("files_parsed").?.integer);
        try std.testing.expectEqual(@as(i64, 1), parsed.object.get("count").?.integer);
    }

    // not_inside excludes matches inside `start_server`
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig","match":"(function_declaration name: (identifier) @fn)","not_inside":"start_server"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "helper") != null);
    }

    // Unknown node kind -> runtime did_you_mean recovery
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"ast","lang":"zig","match":"(function_decl name: (identifier) @fn)"}
        , true);
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "did you mean") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "function_declaration") != null);
    }
}

test "repo_query: bounded scans, partial/next, continue, from=<qid> refinement, recall, and cloneable handle" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Tighten parses_max to 1 to force a bounded partial scan
    fx.scout.bounds.parses_max = 1;
    const first = try run_repo_query(&fx.scout, arena,
        \\{"from":"symbols","lang":"zig"}
    , true);
    try std.testing.expect(!first.failed);
    const p1 = try std.json.parseFromSliceLeaky(JsonValue, arena, first.details_json, .{});
    try std.testing.expect(p1.object.get("partial").?.bool);
    try std.testing.expect(p1.object.get("next_file") != null);
    const qid = p1.object.get("qid").?.string;
    try std.testing.expect(qid.len > 0);

    // Continue from the bounded scan handle
    const cont_req = try std.fmt.allocPrint(arena, "{{\"continue\":\"{s}\"}}", .{qid});
    const second = try run_repo_query(&fx.scout, arena, cont_req, true);
    try std.testing.expect(!second.failed);

    // Restore parses_max and test `from="<qid>"` refinement + `recall` + `clone_handle`
    fx.scout.bounds.parses_max = 64;
    const all_pairs = try run_repo_query(&fx.scout, arena,
        \\{"from":"pairs"}
    , true);
    const pp = try std.json.parseFromSliceLeaky(JsonValue, arena, all_pairs.details_json, .{});
    const pairs_qid = pp.object.get("qid").?.string;

    // Refine stored rows via `from="<qid>"` without rescanning
    const refine_req = try std.fmt.allocPrint(
        arena,
        "{{\"from\":\"{s}\",\"where\":{{\"key\":\"port\",\"value\":{{\"gt\":7000}}}}}}",
        .{pairs_qid},
    );
    const refined = try run_repo_query(&fx.scout, arena, refine_req, true);
    try std.testing.expect(!refined.failed);
    try std.testing.expect(std.mem.find(u8, refined.details_json, "8080") != null);
    try std.testing.expect(std.mem.find(u8, refined.details_json, "9090") != null);
    try std.testing.expect(std.mem.find(u8, refined.details_json, "6060") == null);

    // Recall stored handle
    const recall_req = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{pairs_qid});
    const recalled = try run_repo_query(&fx.scout, arena, recall_req, false);
    try std.testing.expect(!recalled.failed);
    try std.testing.expect(std.mem.find(u8, recalled.text, "recalled") != null);

    // Clone handle to a child subagent store
    var child_store = Store.init(std.testing.allocator, "ch".*);
    defer child_store.deinit();
    child_store.root = fx.root_path;
    const cloned_id = (try clone_handle(
        &fx.store,
        "sess-1",
        &child_store,
        "child-sess",
        arena,
        pairs_qid,
        fx.scout.now_ms(),
    )) orelse return error.TestUnexpectedResult;
    try std.testing.expect(std.mem.endsWith(u8, cloned_id, "-ch"));

    var child_scout = fx.scout;
    child_scout.store = &child_store;
    child_scout.session = "child-sess";
    const child_recall_req = try std.fmt.allocPrint(arena, "{{\"recall\":\"{s}\"}}", .{cloned_id});
    const child_recalled = try run_repo_query(&child_scout, arena, child_recall_req, false);
    try std.testing.expect(!child_recalled.failed);
    try std.testing.expect(std.mem.find(u8, child_recalled.text, "clone of") != null);
}

test "repo_query: agg, having, formats (map/values/grouped/summary/rows), where operators, and queries batching" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // group + agg + having + order
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","group":"lang","agg":{"n":"count","total_bytes":{"sum":"bytes"}},"having":{"n":{"ge":1}},"order":"-n"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"lang\":\"zig\"") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"n\":2") != null);
    }

    // format=map with by=
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"pairs","where":{"key_path":"server.port"},"format":"map","by":"path","value":"value"}
        , false);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "\"config/app.yaml\":\"8080\"") != null);
    }

    // format=values + select
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","lang":"zig","select":["name"],"order":"name","format":"values"}
        , false);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "\"start_server\"") != null);
    }

    // format=grouped + format=summary
    {
        const g = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","format":"grouped","by":"lang"}
        , false);
        try std.testing.expect(!g.failed);
        try std.testing.expect(std.mem.find(u8, g.text, "\"zig\":[") != null);

        const s = try run_repo_query(&fx.scout, arena,
            \\{"from":"files","format":"summary"}
        , false);
        try std.testing.expect(!s.failed);
        try std.testing.expect(std.mem.find(u8, s.text, "entity=files") != null);
    }

    // queries batching with `from="<earlier_id>"`
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"queries":[{"id":"all_p","from":"pairs"},{"id":"ports","from":"all_p","where":{"key":"port","value":{"between":[7000,9000]}}}]}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "=== ports ===") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "8080") != null);
    }

    // Mistyped entity -> did_you_mean
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbolz"}
        , true);
        try std.testing.expect(r.failed);
        try std.testing.expect(std.mem.find(u8, r.text, "symbols") != null);
    }
}

test "repo_query: grammar-less and uninstalled-grammar files fall back cleanly with coverage and install hint" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fx = try TestFixture.init(arena);
    defer fx.deinit();

    // Add a Swift file (downloadable grammar, not built-in) and a custom DSL file (no grammar at all)
    try TestFixture.write_file(fx.tmp.dir, "ios/App.swift",
        \\/// App entry point
        \\import Foundation
        \\public func bootApp() {
        \\    let msg = "swift-ready"
        \\    launchEngine(msg)
        \\}
    );
    try TestFixture.write_file(fx.tmp.dir, "scripts/custom.dsl",
        \\// Custom DSL comment
        \\def runTask()
        \\  notify("dsl-ok")
    );

    // Symbols on grammar-less + Swift files return results with fallback coverage + install hint
    {
        const r = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","path":"ios"}
        , true);
        try std.testing.expect(!r.failed);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"name\":\"bootApp\"") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"coverage\":\"fallback\"") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "\"fallback_files\":1") != null);
        try std.testing.expect(std.mem.find(u8, r.details_json, "fallback_notes") != null);
        try std.testing.expect(std.mem.find(u8, r.text, "coverage=fallback") != null);
    }

    // Calls + strings + imports on fallback files
    {
        const calls = try run_repo_query(&fx.scout, arena,
            \\{"from":"calls","path":"ios"}
        , true);
        try std.testing.expect(!calls.failed);
        try std.testing.expect(std.mem.find(u8, calls.details_json, "\"callee\":\"launchEngine\"") != null);
        try std.testing.expect(std.mem.find(u8, calls.details_json, "\"coverage\":\"fallback\"") != null);

        const strs = try run_repo_query(&fx.scout, arena,
            \\{"from":"strings","path":"scripts"}
        , true);
        try std.testing.expect(!strs.failed);
        try std.testing.expect(std.mem.find(u8, strs.details_json, "\"value\":\"dsl-ok\"") != null);
        try std.testing.expect(std.mem.find(u8, strs.details_json, "\"coverage\":\"fallback\"") != null);

        const imps = try run_repo_query(&fx.scout, arena,
            \\{"from":"imports","path":"ios"}
        , true);
        try std.testing.expect(!imps.failed);
        try std.testing.expect(std.mem.find(u8, imps.details_json, "\"target\":\"Foundation\"") != null);
    }

    // Mixed repo (Zig + Swift) reports coverage="mixed"
    {
        const mixed = try run_repo_query(&fx.scout, arena,
            \\{"from":"symbols","paths":["src","ios"]}
        , true);
        try std.testing.expect(!mixed.failed);
        try std.testing.expect(std.mem.find(u8, mixed.details_json, "\"coverage\":\"mixed\"") != null);
        try std.testing.expect(std.mem.find(u8, mixed.details_json, "start_server") != null);
        try std.testing.expect(std.mem.find(u8, mixed.details_json, "bootApp") != null);
    }
}
