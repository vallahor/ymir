//! Native Zig Structured-File Virtual Tables (`json`, `jsonl`, `sections`, `zon`, `toml`,
//! `csv`, `env`). Zero external processes, safe regular-file open via `search/confine.zig`,
//! bounded file/byte/row limits, standard query pipeline (`where`, `select`, `group`, `agg`,
//! `order`, `limit`), anti-secret masking for `env` via `runner/db_read.zig`, and TOON 4.4 /
//! `fx2` text formatting via `harness/model_text.zig`.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const confine = @import("../search/confine.zig");
const Ignore = @import("../search/ignore.zig");
const tree_module = @import("tree.zig");
const model_text = @import("../harness/model_text.zig");
const context_budget = @import("../codemode/context_budget.zig");
const dep_graph = @import("dep_graph.zig");
const db_read = @import("../runner/db_read.zig");
const repo_query = @import("repo_query.zig");
const query_next = @import("query_next.zig");
const regex = @import("../regex/regex.zig");

pub const CellValue = repo_query.CellValue;
pub const Row = repo_query.Row;

/// Closed set of structured-file virtual tables.
pub const FileTable = enum {
    json,
    jsonl,
    sections,
    zon,
    toml,
    csv,
    env,

    pub const ALL_NAMES: []const []const u8 = enum_names(FileTable);
};

pub fn is_file_table(name: []const u8) bool {
    return std.meta.stringToEnum(FileTable, name) != null;
}

/// Closed set of `where` comparison operators.
pub const WhereOp = enum {
    eq,
    ne,
    in,
    one_of,
    any_of,
    not_in,
    contains,
    not_contains,
    /// `contains` with ASCII case folded, as SQL `icontains`.
    icontains,
    not_icontains,
    starts_with,
    /// `starts_with`, by the name the SQL entities use.
    prefix,
    not_starts_with,
    not_prefix,
    ends_with,
    /// `ends_with`, by the name the SQL entities use.
    suffix,
    not_ends_with,
    not_suffix,
    /// A pattern where `%` is any text and `_` is one byte (`like_match`).
    like,
    not_like,
    gt,
    ge,
    gte,
    lt,
    le,
    lte,
    null,
    between,
    match,
    not_match,
    pub const ALL_NAMES: []const []const u8 = enum_names(WhereOp);
};

/// Closed set of aggregation operators.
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

fn enum_names(comptime E: type) []const []const u8 {
    const raw = @typeInfo(E).@"enum".field_names;
    comptime var names: [raw.len][]const u8 = undefined;
    inline for (raw, 0..) |n, i| names[i] = n;
    const final = names;
    return &final;
}

pub const Bounds = struct {
    files_max: usize = 256,
    file_bytes_max: usize = 2 * 1024 * 1024,
    total_bytes_max: usize = 16 * 1024 * 1024,
    rows_max: usize = 10_000,
    walk_dirs_max: usize = 4_096,
    /// `0` resolves dynamically from `ContextBudget.active() orelse for_tier(.standard)`.
    default_limit: u32 = 0,
    max_limit: u32 = 500,
    /// `0` resolves dynamically from `ContextBudget.active() orelse for_tier(.standard)`.
    inline_bytes_max: u32 = 0,
    /// `0` resolves dynamically from `ContextBudget.active() orelse for_tier(.standard)`.
    body_bytes_max: u32 = 0,
    /// Optional literal substring prefilter: files lacking it do not consume `files_max`.
    contains_filter: []const u8 = "",
    /// Optional multi-literal prefilter (OR): file passes if any needle is present.
    contains_any: []const []const u8 = &.{},
    /// A folder walk leaves out the files that are not code, before it reads them.
    code_only: bool = false,

    pub fn active_budget() context_budget.ContextBudget {
        return context_budget.active() orelse context_budget.ContextBudget.for_tier(.standard);
    }

    pub fn effective_default_limit(self: Bounds) u32 {
        if (self.default_limit > 0) return self.default_limit;
        return active_budget().query_default_rows;
    }

    pub fn effective_inline_bytes(self: Bounds) usize {
        if (self.inline_bytes_max > 0) return self.inline_bytes_max;
        return active_budget().query_inline_bytes;
    }

    pub fn effective_body_bytes(self: Bounds) usize {
        if (self.body_bytes_max > 0) return self.body_bytes_max;
        return active_budget().query_body_bytes_max;
    }

    pub fn for_budget(budget: context_budget.ContextBudget) Bounds {
        return .{
            .default_limit = budget.query_default_rows,
            .inline_bytes_max = budget.query_inline_bytes,
            .body_bytes_max = budget.query_body_bytes_max,
        };
    }
};

const JSON_DEPTH_MAX: u32 = 32;
const CSV_COLS_MAX: usize = 256;
pub const REDACTED_VALUE: []const u8 = "[REDACTED]";
/// Maximum rows returned to Lua scripts when `_rows_limit` decouples Lua from `.text`.
pub const LUA_ROWS_MAX: u32 = 65_536;

pub const QueryRequest = struct {
    table: FileTable,
    path: []const u8 = ".",
    files: []const []const u8 = &.{},
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    text_limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: ?bool = null,
};

/// Where the rows of a table come from; the summary line names it. Only rows read from files
/// name a file count; the jobs of the session name that scope.
pub const RowSource = union(enum) {
    files,
    not_files,
    harness_jobs,
    /// The newest commits of a history that has older commits, which the query did not read.
    commit_window: CommitWindow,
};

pub const CommitWindow = struct {
    /// The commits that the query read.
    read: u32,
    /// The widest window that a query can ask for.
    max: u32,
};

pub const PipelineSpec = struct {
    row_source: RowSource = .files,
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    text_limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: bool = false,
    raw_tail_col: ?[]const u8 = null,
    /// Columns that only some rows have; `where`, `group` and `order` may name them.
    optional_columns: []const []const u8 = &.{},
    /// The rows carry columns that only the data names (jsonl keys, csv headers): with no
    /// rows, no column list is known, so no column is checked.
    open_columns: bool = false,
    /// A pipe that joins the rows to the rows of its source handle before `where`.
    join: ?PathJoin = null,
};

/// How a pipe (`to=`) matches the paths of its source rows to the rows of its target.
pub const PathMatch = enum {
    /// The target reads only the source paths.
    same,
    /// A target path and a source path where one is the other or lies inside it.
    under,
    /// A target row with a text cell that names a source path.
    mentions,

    pub const ALL_NAMES: []const []const u8 = enum_names(PathMatch);
};

/// The target columns that hold a path for `same` and `under` (runs: `worktree`).
const JoinPathColumn = enum { path, old_path, resolved_path, file_a, file_b, worktree };

pub const PathJoin = struct {
    match: PathMatch,
    /// The rows of the source handle.
    source: []const Row,
    /// Source columns copied onto each joined row; a name that the target also has reads
    /// `source_<name>`.
    keep: []const []const u8,
    /// The absolute workspace root: a path under it compares as relative.
    root: []const u8,
};

pub const QueryResult = struct {
    text: []const u8 = "",
    rows: []const Row = &.{},
    /// All post-filter rows before offset/limit slicing (for qid handle path capture).
    all_rows: []const Row = &.{},
    columns: []const []const u8 = &.{},
    total: usize = 0,
    shown: usize = 0,
    text_shown: usize = 0,
    files_scanned: usize = 0,
    truncated: bool = false,
    totals_rows: usize = 0,
    totals_files: usize = 0,
    scan_truncated: bool = false,
    failed: bool = false,
    error_text: []const u8 = "",
    /// What `test_block` does not say about the files in scope; "" when it says all.
    test_note: []const u8 = "",
    /// A fault that the caller fixes in the model's own query for the Next step.
    fault: ?query_next.Fault = null,
};

pub const DiscoveredFile = struct {
    path: []const u8,
    content: []const u8,
    /// The size and time of the file when it was read; null: unknown. A cache matches by it.
    stamp: ?tree_module.FileStamp = null,
};

pub const DiscoveryResult = struct {
    files: []const DiscoveredFile = &.{},
    truncated: bool = false,
    error_text: []const u8 = "",
};

/// Executes a structured-file virtual table query from a JSON request object.
pub fn execute_json(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    request: JsonValue,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (request != .object) {
        return fail_result(
            "Error: file_query: request must be a JSON object.\n" ++
                "Next step: call query{from=\"json\", path=\".\"}.",
        );
    }
    const obj = request.object;
    const table = blk: {
        if (obj.get("from")) |from_val| if (from_val == .string) {
            if (std.meta.stringToEnum(FileTable, from_val.string)) |known| break :blk known;
        };
        return fail_result(try query_next.unknown_source_error(
            arena,
            "file_query",
            obj,
            FileTable.ALL_NAMES,
            "json",
        ));
    };

    const path_given = obj.get("path") != null or obj.get("files") != null;
    const path_spec = if (obj.get("path")) |v|
        (if (v == .string and v.string.len > 0) v.string else ".")
    else
        ".";
    const files = try parse_string_array(arena, obj.get("files"));
    const select = try parse_string_array(arena, obj.get("select"));
    const group = try parse_column_array(arena, obj.get("group"));
    const order = try parse_column_array(arena, obj.get("order"));
    const explicit_limit: ?u32 = if (obj.get("limit")) |v| switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => null,
    } else null;
    const lua_rows_limit: ?u32 = if (explicit_limit == null) blk: {
        const rv = obj.get("_rows_limit") orelse break :blk null;
        if (rv == .integer and rv.integer > 0) {
            break :blk @intCast(@min(rv.integer, LUA_ROWS_MAX));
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

    var result = try execute(io, arena, root_dir, .{
        .table = table,
        .path = path_spec,
        .files = files,
        .where = obj.get("where"),
        .select = select,
        .group = group,
        .agg = obj.get("agg"),
        .order = order,
        .limit = limit,
        .text_limit = text_limit,
        .offset = offset,
        .grouped_output = grouped_output,
    }, bounds);
    if (!path_given and !result.failed) {
        // The model gave no scope: name the one the walk used.
        result.text = try std.fmt.allocPrint(
            arena,
            "{s}\nnote: no path; read the {s} files under \".\"",
            .{ std.mem.trimEnd(u8, result.text, "\n"), table_files(table).scope },
        );
    }
    return result;
}

/// The files a table reads when it walks a directory, and how a note names them.
const TableFiles = struct {
    extensions: []const []const u8,
    scope: []const u8,
};

fn table_files(table: FileTable) TableFiles {
    return switch (table) {
        .json => .{ .extensions = &.{".json"}, .scope = "*.json" },
        .jsonl => .{ .extensions = &.{ ".jsonl", ".ndjson" }, .scope = "*.jsonl, *.ndjson" },
        .sections => .{
            .extensions = &.{ ".md", ".markdown", ".mdx" },
            .scope = "*.md, *.markdown, *.mdx",
        },
        .zon => .{ .extensions = &.{".zon"}, .scope = "*.zon" },
        .toml => .{ .extensions = &.{".toml"}, .scope = "*.toml" },
        .csv => .{ .extensions = &.{".csv"}, .scope = "*.csv" },
        .env => .{ .extensions = &.{}, .scope = ".env*" },
    };
}

/// True when a directory walk for `table` reads the file `name`.
fn table_reads(table: FileTable, name: []const u8) bool {
    if (table == .env) return is_env_basename(name);
    for (table_files(table).extensions) |extension| {
        if (name.len > extension.len and std.ascii.endsWithIgnoreCase(name, extension)) {
            return true;
        }
    }
    return false;
}

/// Executes a typed structured-file virtual table query.
pub fn execute(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const discovered = try discover_files(
        io,
        arena,
        root_dir,
        req.path,
        req.files,
        req.table,
        "",
        bounds,
    );
    if (discovered.error_text.len > 0) {
        return fail_result(discovered.error_text);
    }

    var raw_rows: std.ArrayList(Row) = .empty;
    var scan_truncated = discovered.truncated;
    var dynamic_cols: std.ArrayList([]const u8) = .empty;
    const body_cap = bounds.effective_body_bytes();

    for (discovered.files) |file| {
        if (raw_rows.items.len >= bounds.rows_max) {
            scan_truncated = true;
            break;
        }
        const before = raw_rows.items.len;
        switch (req.table) {
            .json => try parse_json_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                bounds.rows_max,
            ),
            .jsonl => try parse_jsonl_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                bounds.rows_max,
                body_cap,
            ),
            .sections => try parse_sections_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                bounds.rows_max,
                body_cap,
            ),
            .zon => try parse_zon_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                bounds.rows_max,
            ),
            .toml => try parse_toml_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                bounds.rows_max,
            ),
            .csv => try parse_csv_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                &dynamic_cols,
                bounds.rows_max,
                body_cap,
            ),
            .env => try parse_env_file(
                arena,
                file.path,
                file.content,
                &raw_rows,
                bounds.rows_max,
            ),
        }
        if (raw_rows.items.len >= bounds.rows_max and raw_rows.items.len > before) {
            scan_truncated = true;
        }
    }

    const default_cols = if (req.table == .csv and dynamic_cols.items.len > 0)
        dynamic_cols.items
    else
        default_columns_for(req.table);

    const raw_tail: ?[]const u8 = switch (req.table) {
        .sections => "snippet",
        .jsonl, .csv => "raw",
        else => null,
    };

    const grouped_out = req.grouped_output orelse (req.group.len == 0 and
        discovered.files.len > 1 and
        (req.table == .sections or req.table == .env));

    return run_pipeline(
        arena,
        raw_rows.items,
        default_cols,
        @tagName(req.table),
        discovered.files.len,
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
            .raw_tail_col = raw_tail,
            .open_columns = req.table == .jsonl or
                (req.table == .csv and dynamic_cols.items.len == 0),
        },
        bounds,
    );
}

pub fn default_columns_for(table: FileTable) []const []const u8 {
    return switch (table) {
        .json => &.{ "path", "key", "type", "value", "depth" },
        .jsonl => &.{ "path", "line", "key", "fields", "raw" },
        .sections => &.{
            "path",    "line",            "end_line", "level",
            "heading", "frontmatter_key", "snippet",
        },
        .zon => &.{ "path", "line", "key", "value", "type" },
        .toml => &.{ "path", "line", "section", "key", "value", "type" },
        .csv => &.{ "path", "line", "raw" },
        .env => &.{ "path", "line", "key", "masked_value", "is_set" },
    };
}

pub fn fail_result(msg: []const u8) QueryResult {
    return .{
        .text = msg,
        .failed = true,
        .error_text = msg,
    };
}

// ============================================================================
// Bounded File Discovery with Strict Path Containment
// ============================================================================

pub fn discover_files(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    path_spec: []const u8,
    explicit_files: []const []const u8,
    /// A table reads only its own file type in a directory walk; null reads every file.
    table: ?FileTable,
    /// The glob of a folder walk, over whole paths; "" keeps every file.
    glob: []const u8,
    bounds: Bounds,
) Allocator.Error!DiscoveryResult {
    const allow_hidden_env = table == .env;
    var out: std.ArrayList(DiscoveredFile) = .empty;
    var total_bytes: usize = 0;
    var truncated = false;

    // Mode 1: Explicit file list (e.g. from qid pipelining)
    if (explicit_files.len > 0) {
        for (explicit_files) |raw_path| {
            if (out.items.len >= bounds.files_max or total_bytes >= bounds.total_bytes_max) {
                truncated = true;
                break;
            }
            const clean = std.mem.trim(u8, raw_path, " \t\r\n");
            if (clean.len == 0) continue;
            if (std.mem.findScalar(u8, clean, 0) != null) {
                return .{ .error_text = "path contains NUL byte" };
            }
            if (!allow_hidden_env and is_env_basename(clean)) {
                return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "env files require the \"env\" table: \"{s}\"",
                    .{clean},
                ) };
            }
            const regular = read_regular_file(
                io,
                arena,
                root_dir,
                clean,
                bounds.file_bytes_max,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooBig => {
                    truncated = true;
                    continue;
                },
                error.Skipped => continue,
                error.Missing => continue,
            };
            const data = regular.data;
            if (total_bytes + data.len > bounds.total_bytes_max) {
                truncated = true;
                break;
            }
            total_bytes += data.len;
            try out.append(arena, .{
                .path = try normalize_rel_path(arena, clean),
                .content = data,
                .stamp = regular.stamp,
            });
        }
        return .{ .files = out.items, .truncated = truncated };
    }

    // Mode 2: path_spec (single file, directory, or glob)
    const spec = if (path_spec.len == 0) "." else path_spec;
    const is_glob = has_glob_meta(spec);
    if (repo_query.glob_brace_error(if (is_glob) spec else glob)) |why| {
        return .{ .error_text = why };
    }

    // Validate path text before any filesystem access. For globs, check the static prefix AND
    // check every path component for `..`, leading `/`, NUL bytes, or Windows drive letters.
    if (validate_spec_text(spec)) |err_msg| {
        return .{ .error_text = err_msg };
    }

    if (!is_glob) {
        const clean = trim_leading_dot_slash(spec);
        if (clean.len > 0 and !std.mem.eql(u8, clean, ".")) {
            if (!allow_hidden_env and is_env_basename(clean)) {
                return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "env files require the \"env\" table: \"{s}\"",
                    .{clean},
                ) };
            }
            const opened = confine.open_entry_path(io, root_dir, clean) catch |err| switch (err) {
                error.Missing => return .{ .files = &.{} },
                error.Skipped => return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "path is a non-regular entry: \"{s}\"",
                    .{clean},
                ) },
                else => return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "path refused: \"{s}\"",
                    .{clean},
                ) },
            };
            switch (opened) {
                .file => |f| f.close(io),
                .folder => |d| d.close(io),
            }
            if (opened == .file) {
                if (bounds.files_max == 0) return .{ .files = &.{}, .truncated = true };
                const read_cap = @min(bounds.file_bytes_max, bounds.total_bytes_max);
                const regular = read_regular_file(
                    io,
                    arena,
                    root_dir,
                    clean,
                    read_cap,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.TooBig => return .{ .files = &.{}, .truncated = true },
                    error.Skipped, error.Missing => return .{ .files = &.{} },
                };
                try out.append(arena, .{
                    .path = try normalize_rel_path(arena, clean),
                    .content = regular.data,
                    .stamp = regular.stamp,
                });
                return .{ .files = out.items };
            }
        }
    }

    // Directory / glob walk under root_dir using confine.open_dir + Ignore
    const walk_root_rel = if (is_glob) glob_static_prefix(spec) else trim_leading_dot_slash(spec);
    const walk_rel = if (std.mem.eql(u8, walk_root_rel, "."))
        ""
    else
        std.mem.trimEnd(u8, walk_root_rel, "/");
    const glob_pattern: []const u8 = if (is_glob) trim_leading_dot_slash(spec) else glob;

    var ignore: Ignore = .{};
    var dirs_visited: usize = 0;
    var files_scanned: usize = 0;
    var scanned_bytes: usize = 0;
    const target_dir = if (walk_rel.len == 0) "." else walk_rel;
    const start_dir = root_dir.openDir(io, target_dir, .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return .{ .files = &.{} },
            error.NotDir => return .{ .error_text = try std.fmt.allocPrint(
                arena,
                "path is not a directory: \"{s}\"",
                .{spec},
            ) },
            else => return .{ .error_text = try std.fmt.allocPrint(
                arena,
                "path refused: \"{s}\"",
                .{spec},
            ) },
        };
    defer start_dir.close(io);

    const above: Ignore.Folder = if (allow_hidden_env)
        .{}
    else
        try above_ignores(io, arena, &ignore, root_dir, walk_rel);

    try walk_directory(
        io,
        arena,
        root_dir,
        start_dir,
        walk_rel,
        glob_pattern,
        // A glob names the files itself.
        if (is_glob) null else table,
        allow_hidden_env,
        &ignore,
        above,
        bounds,
        0,
        &dirs_visited,
        &files_scanned,
        &scanned_bytes,
        &total_bytes,
        &truncated,
        &out,
    );

    // Deterministic path ordering
    std.mem.sort(DiscoveredFile, out.items, {}, struct {
        fn less_than(_: void, a: DiscoveredFile, b: DiscoveredFile) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.less_than);

    return .{ .files = out.items, .truncated = truncated };
}

fn validate_spec_text(spec: []const u8) ?[]const u8 {
    if (spec.len > confine.PATH_BYTES_MAX) return "path too long";
    if (std.mem.findScalar(u8, spec, 0) != null) return "path contains NUL byte";
    return null;
}

fn has_glob_meta(s: []const u8) bool {
    return std.mem.findAny(u8, s, "*?[{") != null;
}

fn trim_leading_dot_slash(s: []const u8) []const u8 {
    var out = s;
    while (std.mem.startsWith(u8, out, "./")) out = out[2..];
    return out;
}

/// The deepest folder that holds every file the patterns of `spec` can name.
fn glob_static_prefix(spec: []const u8) []const u8 {
    var common: ?[]const u8 = null;
    var patterns: repo_query.GlobPatterns = .{ .rest = spec };
    while (patterns.next()) |pattern| {
        if (pattern[0] == '!') continue;
        const clean = trim_leading_dot_slash(pattern);
        const meta = std.mem.findAny(u8, clean, "*?[{") orelse clean.len;
        const slash = std.mem.findScalarLast(u8, clean[0..meta], '/') orelse return "";
        const folder = clean[0..slash];
        common = if (common) |other| common_folder(other, folder) else folder;
    }
    return common orelse "";
}

fn common_folder(a: []const u8, b: []const u8) []const u8 {
    var end: usize = 0;
    for (0..@min(a.len, b.len) + 1) |at| {
        const a_ends = at == a.len or a[at] == '/';
        const b_ends = at == b.len or b[at] == '/';
        if (a_ends and b_ends) end = at;
        if (at == a.len or at == b.len or a[at] != b[at]) break;
    }
    return a[0..end];
}

fn is_env_basename(path: []const u8) bool {
    const sep = std.mem.lastIndexOfAny(u8, path, "/\\");
    const base = if (sep) |i| path[i + 1 ..] else path;
    return base.len >= 4 and std.ascii.eqlIgnoreCase(base[0..4], ".env");
}

fn normalize_rel_path(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const clean = trim_leading_dot_slash(path);
    return arena.dupe(u8, clean);
}

/// The rules of the root and of each folder between it and the named folder `scope`, without
/// `scope` itself. An absolute `scope` outside the root takes none of them.
fn above_ignores(
    io: Io,
    arena: Allocator,
    ignore: *Ignore,
    root_dir: Io.Dir,
    scope: []const u8,
) Allocator.Error!Ignore.Folder {
    const root = try real_path(io, arena, root_dir) orelse "";
    const absolute = std.fs.path.isAbsolute(scope);
    const outside = absolute and (root.len == 0 or tree_module.relative(root, scope) == null);
    var here: Ignore.Folder = .{};
    const top = if (outside) scope else root;
    if (top.len > 0) here.git = try Ignore.in_repository(arena, io, top);
    if (outside) {
        if (!here.git) {
            // An extracted project folder outside the workspace may ship a `.gitignore` without `.git`.
            var ext_dir = Io.Dir.cwd().openDir(io, scope, .{}) catch return here;
            defer ext_dir.close(io);
            if (ext_dir.statFile(io, Ignore.FILE_NAME, .{})) |_| {
                here.git = true;
            } else |_| {}
        } else {
            // Load ancestor `.gitignore` files between the external git root and `scope`.
            here = try above_external_git_ignores(io, arena, ignore, scope, here);
        }
        return here;
    }
    // The rules match the paths of the walk, which start as `scope` does.
    const base = if (absolute) std.mem.trimEnd(u8, root, "/") else "";
    here = try enter_ignores(io, arena, ignore, root_dir, base, here);
    var from: usize = if (base.len == 0) 0 else base.len + 1;
    while (std.mem.findScalarPos(u8, scope, from, '/')) |slash| : (from = slash + 1) {
        const folder = scope[0..slash];
        here.levels = ignore.levels_for(here.levels, folder, .folder);
        var dir = root_dir.openDir(io, folder, .{}) catch return here;
        defer dir.close(io);
        here = try enter_ignores(io, arena, ignore, dir, folder, here);
    }
    if (scope.len > base.len) here.levels = ignore.levels_for(here.levels, scope, .folder);
    return here;
}

fn above_external_git_ignores(
    io: Io,
    arena: Allocator,
    ignore: *Ignore,
    scope: []const u8,
    initial: Ignore.Folder,
) Allocator.Error!Ignore.Folder {
    var ancestors: std.ArrayList([]const u8) = .empty;
    var cur = std.fs.path.dirname(scope) orelse return initial;
    var steps: u32 = 0;
    while (steps < confine.PARTS_MAX) : (steps += 1) {
        try ancestors.append(arena, cur);
        var d = Io.Dir.cwd().openDir(io, cur, .{}) catch break;
        const has_git = if (d.statFile(io, ".git", .{})) |_| true else |_| false;
        d.close(io);
        if (has_git) break;
        const next = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, next, cur)) break;
        cur = next;
    }
    var here = initial;
    var i = ancestors.items.len;
    while (i > 0) {
        i -= 1;
        const folder = ancestors.items[i];
        var d = Io.Dir.cwd().openDir(io, folder, .{}) catch continue;
        defer d.close(io);
        here = try enter_ignores(io, arena, ignore, d, folder, here);
    }
    return here;
}

fn real_path(io: Io, arena: Allocator, dir: Io.Dir) Allocator.Error!?[]const u8 {
    return dir.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
}

/// The rules inside `dir` (`rel_base` from the root): its own ignore files over `outer`. Git
/// rules apply only inside a repository.
pub fn enter_ignores(
    io: Io,
    arena: Allocator,
    ignore: *Ignore,
    dir: Io.Dir,
    rel_base: []const u8,
    outer: Ignore.Folder,
) Allocator.Error!Ignore.Folder {
    var here = outer;
    if (dir.statFile(io, ".git", .{})) |_| {
        here.git = true;
        here.levels.set(.git, .none);
        if (try real_path(io, arena, dir)) |folder| {
            here.levels.set(.git, try ignore.exclude(arena, io, folder, rel_base));
        }
    } else |_| {}
    for ([_]Ignore.Kind{ .rg, .dot, .git }) |kind| {
        if (kind == .git and !here.git) continue;
        const name = Ignore.FILE_NAMES.get(kind);
        if (ignore.reserve()) {
            const file = confine.open_regular(io, dir, name) catch {
                ignore.release();
                continue;
            };
            defer file.close(io);
            var reader = file.reader(io, &.{});
            const text = reader.interface.allocRemaining(arena, .limited(64 * 1024)) catch |err| {
                ignore.release();
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                }
            };
            const lvl = ignore.enter_text(
                arena,
                text,
                rel_base,
                here.levels.get(kind),
                null,
            ) catch |err| {
                ignore.release();
                switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => continue,
                }
            };
            if (lvl) |l| here.levels.set(kind, l);
        }
    }
    return here;
}

fn walk_directory(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    dir: Io.Dir,
    rel_dir: []const u8,
    glob_pattern: []const u8,
    file_table: ?FileTable,
    allow_hidden_env: bool,
    ignore: *Ignore,
    outer: Ignore.Folder,
    bounds: Bounds,
    depth: usize,
    dirs_visited: *usize,
    files_scanned: *usize,
    scanned_bytes: *usize,
    total_bytes: *usize,
    truncated: *bool,
    out: *std.ArrayList(DiscoveredFile),
) Allocator.Error!void {
    if (depth >= confine.PARTS_MAX or dirs_visited.* >= bounds.walk_dirs_max) {
        truncated.* = true;
        return;
    }
    if (out.items.len >= bounds.files_max or total_bytes.* >= bounds.total_bytes_max) {
        truncated.* = true;
        return;
    }
    dirs_visited.* += 1;

    const here = if (!allow_hidden_env and rel_dir.len > 0)
        try enter_ignores(io, arena, ignore, dir, rel_dir, outer)
    else
        outer;

    var it = dir.iterate();
    while (true) {
        if (out.items.len >= bounds.files_max or total_bytes.* >= bounds.total_bytes_max) {
            truncated.* = true;
            return;
        }
        const scan_max = @max(bounds.files_max, 8_192);
        const scanned_bytes_max = @min(bounds.total_bytes_max *| 8, 128 * 1024 * 1024);
        const has_filter = bounds.contains_filter.len > 0 or bounds.contains_any.len > 0;
        if (has_filter and
            (files_scanned.* >= scan_max or scanned_bytes.* >= scanned_bytes_max))
        {
            truncated.* = true;
            return;
        }
        const entry = (it.next(io) catch break) orelse break;
        const name = entry.name;
        if (name.len == 0) continue;

        // Always skip .git and symlinks
        if (std.mem.eql(u8, name, ".git")) continue;
        if (entry.kind == .sym_link) continue;

        // The env table reads `.env*`, which the common rule hides.
        const is_env_file = allow_hidden_env and entry.kind == .file and
            std.mem.startsWith(u8, name, ".env");

        const rel_path = if (rel_dir.len == 0)
            try arena.dupe(u8, name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel_dir, name });

        const is_dir = entry.kind == .directory;
        if (!is_env_file and ignore.leaves_out(here.levels, rel_path, is_dir) != null) continue;

        if (is_dir) {
            // A folder beside the way to every file of the glob holds none of them.
            const way = std.mem.trimStart(u8, glob_static_prefix(glob_pattern), "/");
            const shared = common_folder(way, rel_path).len;
            if (shared < @min(way.len, rel_path.len)) continue;
            const sub = dir.openDir(
                io,
                name,
                .{ .follow_symlinks = false, .iterate = true },
            ) catch continue;
            defer sub.close(io);
            try walk_directory(
                io,
                arena,
                root_dir,
                sub,
                rel_path,
                glob_pattern,
                file_table,
                allow_hidden_env,
                ignore,
                here,
                bounds,
                depth + 1,
                dirs_visited,
                files_scanned,
                scanned_bytes,
                total_bytes,
                truncated,
                out,
            );
        } else if (entry.kind == .file) {
            if (glob_pattern.len > 0 and !repo_query.glob_match(glob_pattern, rel_path)) {
                continue;
            }
            if (file_table) |t| {
                if (!table_reads(t, name)) continue;
            }
            if (bounds.code_only and !dep_graph.is_code_path(name)) continue;
            const regular = read_regular_file(
                io,
                arena,
                root_dir,
                rel_path,
                bounds.file_bytes_max,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.TooBig => {
                    truncated.* = true;
                    continue;
                },
                error.Skipped, error.Missing => continue,
            };
            const data = regular.data;
            files_scanned.* += 1;
            scanned_bytes.* += data.len;
            if (!content_matches_bounds(data, bounds)) {
                arena.free(data);
                arena.free(rel_path);
                continue;
            }
            if (total_bytes.* + data.len > bounds.total_bytes_max) {
                truncated.* = true;
                return;
            }
            total_bytes.* += data.len;
            try out.append(arena, .{
                .path = rel_path,
                .content = data,
                .stamp = regular.stamp,
            });
        }
    }
}

fn content_matches_bounds(data: []const u8, bounds: Bounds) bool {
    if (bounds.contains_filter.len > 0) {
        if (std.mem.find(u8, data, bounds.contains_filter) == null) return false;
    }
    if (bounds.contains_any.len > 0) {
        for (bounds.contains_any) |needle| {
            if (needle.len > 0 and std.mem.find(u8, data, needle) != null) return true;
        }
        return false;
    }
    return true;
}

const ReadError = error{ OutOfMemory, TooBig, Skipped, Missing };

/// The bytes of a regular file and its stamp, taken before the read.
const Regular = struct { data: []const u8, stamp: ?tree_module.FileStamp };

fn read_regular_file(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rel_path: []const u8,
    bytes_max: usize,
) ReadError!Regular {
    const file = confine.open_regular_path(io, root_dir, rel_path) catch |err| return switch (err) {
        error.Missing => error.Missing,
        else => error.Skipped,
    };
    defer file.close(io);
    const stamp = if (file.stat(io)) |st| tree_module.FileStamp.from_stat(st) else |_| null;
    var reader = file.reader(io, &.{});
    const data = reader.interface.allocRemaining(
        arena,
        .limited(bytes_max + 1),
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooBig,
        else => error.Skipped,
    };
    if (data.len > bytes_max) {
        arena.free(data);
        return error.TooBig;
    }
    // Skip binary files (NUL byte in probe window)
    const probe = data[0..@min(data.len, 4096)];
    if (std.mem.findScalar(u8, probe, 0) != null) {
        arena.free(data);
        return error.Skipped;
    }
    return .{ .data = data, .stamp = stamp };
}

// ============================================================================
// Table 1: JSON (flattened key-path rows: path, key, type, value, depth)
// ============================================================================

fn parse_json_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    rows_max: usize,
) Allocator.Error!void {
    const trimmed = std.mem.trim(u8, content, " \t\r\n");
    if (trimmed.len == 0) return;
    const parsed = std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        trimmed,
        .{},
    ) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    try flatten_json_value(arena, path, "", parsed, 0, rows, rows_max);
}

fn flatten_json_value(
    arena: Allocator,
    path: []const u8,
    key_prefix: []const u8,
    val: JsonValue,
    depth: u32,
    rows: *std.ArrayList(Row),
    rows_max: usize,
) Allocator.Error!void {
    if (rows.items.len >= rows_max or depth > JSON_DEPTH_MAX) return;
    switch (val) {
        .object => |obj| {
            if (obj.count() == 0 and key_prefix.len > 0) {
                try append_json_row(arena, path, key_prefix, "object", "{}", depth, rows);
                return;
            }
            var it = obj.iterator();
            while (it.next()) |entry| {
                if (rows.items.len >= rows_max) return;
                const child_key = if (key_prefix.len == 0)
                    entry.key_ptr.*
                else
                    try std.fmt.allocPrint(arena, "{s}.{s}", .{ key_prefix, entry.key_ptr.* });
                try flatten_json_value(
                    arena,
                    path,
                    child_key,
                    entry.value_ptr.*,
                    depth + 1,
                    rows,
                    rows_max,
                );
            }
        },
        .array => |arr| {
            if (arr.items.len == 0 and key_prefix.len > 0) {
                try append_json_row(arena, path, key_prefix, "array", "[]", depth, rows);
                return;
            }
            for (arr.items, 0..) |item, i| {
                if (rows.items.len >= rows_max) return;
                const child_key = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ key_prefix, i });
                try flatten_json_value(arena, path, child_key, item, depth + 1, rows, rows_max);
            }
        },
        .string => |s| try append_json_row(arena, path, key_prefix, "string", s, depth, rows),
        .integer => |n| {
            var row: Row = .empty;
            try row.put(arena, "path", .{ .string = path });
            try row.put(arena, "key", .{ .string = key_prefix });
            try row.put(arena, "type", .{ .string = "number" });
            try row.put(arena, "value", .{ .int = n });
            try row.put(arena, "depth", .{ .int = @intCast(depth) });
            try rows.append(arena, row);
        },
        .float => |f| {
            var row: Row = .empty;
            try row.put(arena, "path", .{ .string = path });
            try row.put(arena, "key", .{ .string = key_prefix });
            try row.put(arena, "type", .{ .string = "number" });
            try row.put(arena, "value", .{ .float = f });
            try row.put(arena, "depth", .{ .int = @intCast(depth) });
            try rows.append(arena, row);
        },
        .number_string => |s| try append_json_row(
            arena,
            path,
            key_prefix,
            "number",
            s,
            depth,
            rows,
        ),
        .bool => |b| {
            var row: Row = .empty;
            try row.put(arena, "path", .{ .string = path });
            try row.put(arena, "key", .{ .string = key_prefix });
            try row.put(arena, "type", .{ .string = "boolean" });
            try row.put(arena, "value", .{ .boolean = b });
            try row.put(arena, "depth", .{ .int = @intCast(depth) });
            try rows.append(arena, row);
        },
        .null => {
            var row: Row = .empty;
            try row.put(arena, "path", .{ .string = path });
            try row.put(arena, "key", .{ .string = key_prefix });
            try row.put(arena, "type", .{ .string = "null" });
            try row.put(arena, "value", .null);
            try row.put(arena, "depth", .{ .int = @intCast(depth) });
            try rows.append(arena, row);
        },
    }
}

fn append_json_row(
    arena: Allocator,
    path: []const u8,
    key: []const u8,
    kind: []const u8,
    value: []const u8,
    depth: u32,
    rows: *std.ArrayList(Row),
) Allocator.Error!void {
    var row: Row = .empty;
    try row.put(arena, "path", .{ .string = path });
    try row.put(arena, "key", .{ .string = key });
    try row.put(arena, "type", .{ .string = kind });
    try row.put(arena, "value", .{ .string = value });
    try row.put(arena, "depth", .{ .int = @intCast(depth) });
    try rows.append(arena, row);
}

// ============================================================================
// Table 2: JSONL (per-line record rows: path, line, key/fields, raw)
// ============================================================================

fn parse_jsonl_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    rows_max: usize,
    body_bytes_max: usize,
) Allocator.Error!void {
    var line_num: i64 = 0;
    var pos: usize = 0;
    while (pos < content.len and rows.items.len < rows_max) {
        const nl = std.mem.findScalarPos(u8, content, pos, '\n') orelse content.len;
        const raw_line = std.mem.trim(u8, content[pos..nl], " \t\r");
        line_num += 1;
        pos = if (nl < content.len) nl + 1 else content.len;
        if (raw_line.len == 0) continue;

        const parsed = std.json.parseFromSliceLeaky(
            JsonValue,
            arena,
            raw_line,
            .{},
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = path });
        try row.put(arena, "line", .{ .int = line_num });

        var fields_buf: std.Io.Writer.Allocating = .init(arena);
        defer fields_buf.deinit();
        var primary_key: []const u8 = "";

        if (parsed == .object) {
            var it = parsed.object.iterator();
            var idx: usize = 0;
            while (it.next()) |entry| {
                const k = entry.key_ptr.*;
                if (idx > 0) fields_buf.writer.writeByte(',') catch return error.OutOfMemory;
                fields_buf.writer.writeAll(k) catch return error.OutOfMemory;
                idx += 1;
                const cell = try json_to_cell(arena, entry.value_ptr.*);
                // Avoid overwriting reserved structural keys unless we capture primary_key
                if (!std.mem.eql(u8, k, "path") and
                    !std.mem.eql(u8, k, "line") and
                    !std.mem.eql(u8, k, "raw"))
                {
                    try row.put(arena, k, cell);
                }
                if (primary_key.len == 0 and
                    (std.mem.eql(u8, k, "key") or
                        std.mem.eql(u8, k, "id") or
                        std.mem.eql(u8, k, "name")))
                {
                    primary_key = try cell.format_text(arena);
                }
            }
        }
        const fields_str = try fields_buf.toOwnedSlice();
        if (row.get("key") == null) {
            try row.put(arena, "key", .{ .string = primary_key });
        }
        if (row.get("fields") == null) {
            try row.put(arena, "fields", .{ .string = fields_str });
        }
        try row.put(arena, "raw", .{ .string = cap_text(raw_line, body_bytes_max) });
        try rows.append(arena, row);
    }
}

fn json_to_cell(arena: Allocator, val: JsonValue) Allocator.Error!CellValue {
    return switch (val) {
        .null => .null,
        .bool => |b| .{ .boolean = b },
        .integer => |n| .{ .int = n },
        .float => |f| .{ .float = f },
        .number_string => |s| .{ .string = s },
        .string => |s| .{ .string = s },
        .array, .object => blk: {
            var aw: std.Io.Writer.Allocating = .init(arena);
            defer aw.deinit();
            std.json.Stringify.value(val, .{}, &aw.writer) catch return error.OutOfMemory;
            break :blk .{ .string = try aw.toOwnedSlice() };
        },
    };
}

// ============================================================================
// Table 3: Sections (Markdown headings + frontmatter)
// ============================================================================

fn parse_sections_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    rows_max: usize,
    body_bytes_max: usize,
) Allocator.Error!void {
    // Split into lines once so we can compute end_line and snippets cleanly.
    var lines: std.ArrayList([]const u8) = .empty;
    var pos: usize = 0;
    while (pos < content.len) {
        const nl = std.mem.findScalarPos(u8, content, pos, '\n') orelse content.len;
        const line = std.mem.trimEnd(u8, content[pos..nl], "\r");
        try lines.append(arena, line);
        if (nl >= content.len) break;
        pos = nl + 1;
    }
    if (lines.items.len == 0) return;

    var start_idx: usize = 0;

    // Detect YAML (---) or TOML (+++) frontmatter starting at line 1
    const first = std.mem.trim(u8, lines.items[0], " \t");
    if (std.mem.eql(u8, first, "---") or std.mem.eql(u8, first, "+++")) {
        const delim = first;
        const sep: u8 = if (delim[0] == '-') ':' else '=';
        var close_idx: ?usize = null;
        for (lines.items[1..], 1..) |l, i| {
            if (std.mem.eql(u8, std.mem.trim(u8, l, " \t"), delim)) {
                close_idx = i;
                break;
            }
        }
        if (close_idx) |end_i| {
            for (lines.items[1..end_i], 1..) |l, i| {
                if (rows.items.len >= rows_max) return;
                const trimmed = std.mem.trim(u8, l, " \t");
                if (trimmed.len == 0 or trimmed[0] == '#') continue;
                const sep_pos = std.mem.findScalar(u8, trimmed, sep) orelse continue;
                const fm_key = std.mem.trim(u8, trimmed[0..sep_pos], " \t\"'");
                const fm_val = std.mem.trim(u8, trimmed[sep_pos + 1 ..], " \t\"'");
                if (fm_key.len == 0) continue;
                var row: Row = .empty;
                try row.put(arena, "path", .{ .string = path });
                try row.put(arena, "line", .{ .int = @intCast(i + 1) });
                try row.put(arena, "end_line", .{ .int = @intCast(end_i + 1) });
                try row.put(arena, "level", .{ .int = 0 });
                try row.put(arena, "heading", .{ .string = "" });
                try row.put(arena, "frontmatter_key", .{ .string = fm_key });
                try row.put(arena, "snippet", .{ .string = cap_text(fm_val, body_bytes_max) });
                try rows.append(arena, row);
            }
            start_idx = end_i + 1;
        }
    }

    // Collect ATX headings while skipping fenced code blocks
    const HeadingPos = struct {
        idx: usize,
        level: u8,
        title: []const u8,
    };
    var headings: std.ArrayList(HeadingPos) = .empty;
    var in_fence = false;
    var fence_char: u8 = 0;

    for (lines.items[start_idx..], start_idx..) |line, i| {
        const trimmed = std.mem.trimStart(u8, line, " \t");
        if (in_fence) {
            if (trimmed.len >= 3 and trimmed[0] == fence_char and
                trimmed[1] == fence_char and trimmed[2] == fence_char)
            {
                in_fence = false;
            }
            continue;
        }
        if (trimmed.len >= 3 and (trimmed[0] == '`' or trimmed[0] == '~') and
            trimmed[1] == trimmed[0] and trimmed[2] == trimmed[0])
        {
            in_fence = true;
            fence_char = trimmed[0];
            continue;
        }
        if (parse_atx_heading(trimmed)) |h| {
            try headings.append(arena, .{ .idx = i, .level = h.level, .title = h.title });
        }
    }

    for (headings.items, 0..) |h, hi| {
        if (rows.items.len >= rows_max) break;
        const end_idx: usize = if (hi + 1 < headings.items.len)
            headings.items[hi + 1].idx
        else
            lines.items.len;

        // Build bounded snippet from non-empty body lines in this section
        var snip: std.Io.Writer.Allocating = .init(arena);
        defer snip.deinit();
        var body_i = h.idx + 1;
        while (body_i < end_idx and snip.written().len < body_bytes_max) : (body_i += 1) {
            const b = std.mem.trim(u8, lines.items[body_i], " \t");
            if (b.len == 0) continue;
            if (snip.written().len > 0) snip.writer.writeAll(" ") catch return error.OutOfMemory;
            if (snip.written().len >= body_bytes_max) break;
            const rem = body_bytes_max - snip.written().len;
            snip.writer.writeAll(cap_text(b, rem)) catch return error.OutOfMemory;
        }

        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = path });
        try row.put(arena, "line", .{ .int = @intCast(h.idx + 1) });
        try row.put(arena, "end_line", .{ .int = @intCast(end_idx) });
        try row.put(arena, "level", .{ .int = h.level });
        try row.put(arena, "heading", .{ .string = h.title });
        try row.put(arena, "frontmatter_key", .{ .string = "" });
        try row.put(arena, "snippet", .{ .string = try snip.toOwnedSlice() });
        try rows.append(arena, row);
    }
}

fn parse_atx_heading(trimmed: []const u8) ?struct { level: u8, title: []const u8 } {
    var level: u8 = 0;
    while (level < trimmed.len and level < 6 and trimmed[level] == '#') level += 1;
    if (level == 0) return null;
    if (level < trimmed.len and trimmed[level] != ' ' and trimmed[level] != '\t') return null;
    var title = std.mem.trim(u8, trimmed[level..], " \t");
    title = std.mem.trimEnd(u8, title, "# \t");
    if (title.len == 0) return null;
    return .{ .level = level, .title = title };
}

// ============================================================================
// Table 4: ZON (Zig .zon key-path rows: path, line, key, value, type)
// ============================================================================

fn parse_zon_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    rows_max: usize,
) Allocator.Error!void {
    var parser: ZonParser = .{
        .arena = arena,
        .path = path,
        .src = content,
        .rows = rows,
        .rows_max = rows_max,
    };
    try parser.parse_value("", 0);
}

const ZonParser = struct {
    arena: Allocator,
    path: []const u8,
    src: []const u8,
    pos: usize = 0,
    line: u32 = 1,
    rows: *std.ArrayList(Row),
    rows_max: usize,

    fn skip_ws_and_comments(self: *ZonParser) void {
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ' ' or c == '\t' or c == '\r') {
                self.pos += 1;
            } else if (c == '\n') {
                self.pos += 1;
                self.line += 1;
            } else if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') {
                self.pos += 2;
                while (self.pos < self.src.len and self.src[self.pos] != '\n') self.pos += 1;
            } else {
                break;
            }
        }
    }

    fn parse_value(self: *ZonParser, key_prefix: []const u8, depth: u32) Allocator.Error!void {
        if (depth > JSON_DEPTH_MAX or self.rows.items.len >= self.rows_max) return;
        self.skip_ws_and_comments();
        if (self.pos >= self.src.len) return;
        const start_line = self.line;

        // Struct or tuple literal: .{ ... }
        if (self.pos + 1 < self.src.len and
            self.src[self.pos] == '.' and
            self.src[self.pos + 1] == '{')
        {
            self.pos += 2;
            var elem_idx: usize = 0;
            var had_entries = false;
            while (self.pos < self.src.len and self.rows.items.len < self.rows_max) {
                self.skip_ws_and_comments();
                if (self.pos >= self.src.len) break;
                if (self.src[self.pos] == '}') {
                    self.pos += 1;
                    break;
                }
                if (self.src[self.pos] == ',') {
                    self.pos += 1;
                    continue;
                }
                had_entries = true;
                // Check for named field: .ident = value or .@"quoted" = value
                const saved_pos = self.pos;
                const saved_line = self.line;
                if (self.try_parse_field_name()) |field_name| {
                    self.skip_ws_and_comments();
                    if (self.pos < self.src.len and self.src[self.pos] == '=') {
                        self.pos += 1;
                        const child_key = if (key_prefix.len == 0)
                            field_name
                        else
                            try std.fmt.allocPrint(
                                self.arena,
                                "{s}.{s}",
                                .{ key_prefix, field_name },
                            );
                        try self.parse_value(child_key, depth + 1);
                        continue;
                    }
                    // Not a named field (e.g. an enum literal element `.foo`); rewind!
                    self.pos = saved_pos;
                    self.line = saved_line;
                }
                // Positional tuple/array element
                const child_key = try std.fmt.allocPrint(
                    self.arena,
                    "{s}[{d}]",
                    .{ key_prefix, elem_idx },
                );
                elem_idx += 1;
                const before_pos = self.pos;
                try self.parse_value(child_key, depth + 1);
                if (self.pos == before_pos) break; // prevent infinite loop on malformed input
            }
            if (!had_entries and key_prefix.len > 0) {
                try self.emit(start_line, key_prefix, ".{}", "struct");
            }
            return;
        }

        // String literal "..."
        if (self.src[self.pos] == '"') {
            const str_val = self.scan_quoted_string();
            try self.emit(start_line, key_prefix, str_val, "string");
            return;
        }

        // Multiline string literal \\...
        if (self.pos + 1 < self.src.len and
            self.src[self.pos] == '\\' and
            self.src[self.pos + 1] == '\\')
        {
            var buf: std.Io.Writer.Allocating = .init(self.arena);
            defer buf.deinit();
            while (self.pos + 1 < self.src.len and
                self.src[self.pos] == '\\' and
                self.src[self.pos + 1] == '\\')
            {
                self.pos += 2;
                const nl = std.mem.findScalarPos(u8, self.src, self.pos, '\n') orelse self.src.len;
                if (buf.written().len > 0) {
                    buf.writer.writeByte('\n') catch return error.OutOfMemory;
                }
                const piece = std.mem.trimEnd(u8, self.src[self.pos..nl], "\r");
                buf.writer.writeAll(piece) catch return error.OutOfMemory;
                self.pos = if (nl < self.src.len) nl + 1 else self.src.len;
                if (nl < self.src.len) self.line += 1;
                self.skip_ws_and_comments();
            }
            try self.emit(start_line, key_prefix, try buf.toOwnedSlice(), "string");
            return;
        }

        // Scalar token: enum (.foo), boolean, null, number
        const tok_start = self.pos;
        while (self.pos < self.src.len) {
            const c = self.src[self.pos];
            if (c == ',' or c == '}' or c == '\n' or c == '\r' or c == ' ' or c == '\t') break;
            if (c == '/' and self.pos + 1 < self.src.len and self.src[self.pos + 1] == '/') break;
            self.pos += 1;
        }
        const tok = std.mem.trim(u8, self.src[tok_start..self.pos], " \t");
        if (tok.len == 0) return;

        if (std.mem.eql(u8, tok, "true") or std.mem.eql(u8, tok, "false")) {
            var row: Row = .empty;
            try row.put(self.arena, "path", .{ .string = self.path });
            try row.put(self.arena, "line", .{ .int = @intCast(start_line) });
            try row.put(self.arena, "key", .{ .string = key_prefix });
            try row.put(self.arena, "value", .{ .boolean = tok[0] == 't' });
            try row.put(self.arena, "type", .{ .string = "boolean" });
            try self.rows.append(self.arena, row);
        } else if (std.mem.eql(u8, tok, "null")) {
            var row: Row = .empty;
            try row.put(self.arena, "path", .{ .string = self.path });
            try row.put(self.arena, "line", .{ .int = @intCast(start_line) });
            try row.put(self.arena, "key", .{ .string = key_prefix });
            try row.put(self.arena, "value", .null);
            try row.put(self.arena, "type", .{ .string = "null" });
            try self.rows.append(self.arena, row);
        } else if (tok[0] == '.') {
            try self.emit(start_line, key_prefix, tok[1..], "enum");
        } else if (std.fmt.parseInt(i64, tok, 0)) |int_v| {
            var row: Row = .empty;
            try row.put(self.arena, "path", .{ .string = self.path });
            try row.put(self.arena, "line", .{ .int = @intCast(start_line) });
            try row.put(self.arena, "key", .{ .string = key_prefix });
            try row.put(self.arena, "value", .{ .int = int_v });
            try row.put(self.arena, "type", .{ .string = "number" });
            try self.rows.append(self.arena, row);
        } else |_| if (std.fmt.parseFloat(f64, tok)) |flt_v| {
            if (std.math.isFinite(flt_v)) {
                var row: Row = .empty;
                try row.put(self.arena, "path", .{ .string = self.path });
                try row.put(self.arena, "line", .{ .int = @intCast(start_line) });
                try row.put(self.arena, "key", .{ .string = key_prefix });
                try row.put(self.arena, "value", .{ .float = flt_v });
                try row.put(self.arena, "type", .{ .string = "number" });
                try self.rows.append(self.arena, row);
            } else {
                try self.emit(start_line, key_prefix, tok, "string");
            }
        } else |_| {
            try self.emit(start_line, key_prefix, tok, "string");
        }
    }

    fn try_parse_field_name(self: *ZonParser) ?[]const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '.') return null;
        const saved_pos = self.pos;
        const saved_line = self.line;
        self.pos += 1;
        if (self.pos < self.src.len and self.src[self.pos] == '@') {
            self.pos += 1;
            if (self.pos < self.src.len and self.src[self.pos] == '"') {
                return self.scan_quoted_string();
            }
            self.pos = saved_pos;
            self.line = saved_line;
            return null;
        }
        const start = self.pos;
        while (self.pos < self.src.len and
            (std.ascii.isAlphanumeric(self.src[self.pos]) or self.src[self.pos] == '_'))
        {
            self.pos += 1;
        }
        if (self.pos == start) {
            self.pos = saved_pos;
            self.line = saved_line;
            return null;
        }
        return self.src[start..self.pos];
    }

    fn scan_quoted_string(self: *ZonParser) []const u8 {
        if (self.pos >= self.src.len or self.src[self.pos] != '"') return "";
        self.pos += 1;
        const start = self.pos;
        while (self.pos < self.src.len) : (self.pos += 1) {
            const c = self.src[self.pos];
            if (c == '\\' and self.pos + 1 < self.src.len) {
                self.pos += 1;
                continue;
            }
            if (c == '\n') self.line += 1;
            if (c == '"') {
                const val = self.src[start..self.pos];
                self.pos += 1;
                return val;
            }
        }
        return self.src[start..self.pos];
    }

    fn emit(
        self: *ZonParser,
        line_num: u32,
        key: []const u8,
        val: []const u8,
        kind: []const u8,
    ) Allocator.Error!void {
        var row: Row = .empty;
        try row.put(self.arena, "path", .{ .string = self.path });
        try row.put(self.arena, "line", .{ .int = @intCast(line_num) });
        try row.put(self.arena, "key", .{ .string = key });
        try row.put(self.arena, "value", .{ .string = val });
        try row.put(self.arena, "type", .{ .string = kind });
        try self.rows.append(self.arena, row);
    }
};

// ============================================================================
// Table 5: TOML (section, key, value, type)
// ============================================================================

fn parse_toml_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    rows_max: usize,
) Allocator.Error!void {
    var section: []const u8 = "";
    var array_counts: std.hash_map.String(usize) = .empty;
    var line_num: i64 = 0;
    var pos: usize = 0;

    while (pos < content.len and rows.items.len < rows_max) {
        const nl = std.mem.findScalarPos(u8, content, pos, '\n') orelse content.len;
        const raw_line = content[pos..nl];
        line_num += 1;
        pos = if (nl < content.len) nl + 1 else content.len;

        const trimmed = std.mem.trim(u8, raw_line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;

        // Array of tables: [[name]]
        if (std.mem.startsWith(u8, trimmed, "[[")) {
            const close = std.mem.find(u8, trimmed[2..], "]]") orelse continue;
            const name = std.mem.trim(u8, trimmed[2 .. 2 + close], " \t");
            const entry = try array_counts.getOrPut(arena, name);
            const idx: usize = if (entry.found_existing) blk: {
                entry.value_ptr.* += 1;
                break :blk entry.value_ptr.*;
            } else blk: {
                entry.value_ptr.* = 0;
                break :blk 0;
            };
            section = try std.fmt.allocPrint(arena, "{s}[{d}]", .{ name, idx });
            continue;
        }

        // Standard table: [name]
        if (trimmed[0] == '[') {
            const close = std.mem.findScalarPos(u8, trimmed, 1, ']') orelse continue;
            section = std.mem.trim(u8, trimmed[1..close], " \t");
            continue;
        }

        // Key = Value
        const eq_idx = find_unquoted_char(trimmed, '=') orelse continue;
        const key_raw = std.mem.trim(u8, trimmed[0..eq_idx], " \t");
        if (key_raw.len == 0) continue;
        const key = strip_toml_key_quotes(key_raw);

        const val_raw = strip_toml_inline_comment(std.mem.trim(u8, trimmed[eq_idx + 1 ..], " \t"));
        const classified = classify_toml_value(val_raw);

        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = path });
        try row.put(arena, "line", .{ .int = line_num });
        try row.put(arena, "section", .{ .string = section });
        try row.put(arena, "key", .{ .string = key });
        try row.put(arena, "value", classified.cell);
        try row.put(arena, "type", .{ .string = classified.kind });
        try rows.append(arena, row);
    }
}

fn find_unquoted_char(s: []const u8, needle: u8) ?usize {
    var in_double = false;
    var in_single = false;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\' and in_double and i + 1 < s.len) {
            i += 1;
            continue;
        }
        if (c == '"' and !in_single) {
            in_double = !in_double;
        } else if (c == '\'' and !in_double) {
            in_single = !in_single;
        } else if (c == needle and !in_double and !in_single) {
            return i;
        }
    }
    return null;
}

fn strip_toml_key_quotes(k: []const u8) []const u8 {
    if (k.len >= 2 and ((k[0] == '"' and k[k.len - 1] == '"') or
        (k[0] == '\'' and k[k.len - 1] == '\'')))
    {
        return k[1 .. k.len - 1];
    }
    return k;
}

fn strip_toml_inline_comment(s: []const u8) []const u8 {
    const hash = find_unquoted_char(s, '#') orelse return s;
    return std.mem.trimEnd(u8, s[0..hash], " \t");
}

fn classify_toml_value(raw: []const u8) struct { cell: CellValue, kind: []const u8 } {
    if (raw.len == 0) return .{ .cell = .{ .string = "" }, .kind = "string" };
    if (raw.len >= 2 and ((raw[0] == '"' and raw[raw.len - 1] == '"') or
        (raw[0] == '\'' and raw[raw.len - 1] == '\'')))
    {
        return .{ .cell = .{ .string = raw[1 .. raw.len - 1] }, .kind = "string" };
    }
    if (raw[0] == '[') return .{ .cell = .{ .string = raw }, .kind = "array" };
    if (raw[0] == '{') return .{ .cell = .{ .string = raw }, .kind = "table" };
    if (std.mem.eql(u8, raw, "true")) return .{ .cell = .{ .boolean = true }, .kind = "boolean" };
    if (std.mem.eql(u8, raw, "false")) return .{ .cell = .{ .boolean = false }, .kind = "boolean" };
    if (std.fmt.parseInt(i64, raw, 0)) |n| {
        return .{ .cell = .{ .int = n }, .kind = "number" };
    } else |_| {}
    if (std.fmt.parseFloat(f64, raw)) |f| {
        if (std.math.isFinite(f)) return .{ .cell = .{ .float = f }, .kind = "number" };
    } else |_| {}
    return .{ .cell = .{ .string = raw }, .kind = "string" };
}

// ============================================================================
// Table 6: CSV (RFC-4180-aware header-mapped rows: path, line, <cols>..., raw)
// ============================================================================

fn parse_csv_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    dynamic_cols: *std.ArrayList([]const u8),
    rows_max: usize,
    body_bytes_max: usize,
) Allocator.Error!void {
    if (content.len == 0) return;

    var pos: usize = 0;
    var line_num: i64 = 1;
    // Strip UTF-8 BOM if present
    if (std.mem.startsWith(u8, content, "\xEF\xBB\xBF")) pos = 3;

    const header_rec = try next_csv_record(arena, content, &pos, &line_num) orelse return;
    if (header_rec.fields.len == 0) return;

    var headers: std.ArrayList([]const u8) = .empty;
    for (header_rec.fields, 0..) |h, i| {
        const clean = std.mem.trim(u8, h, " \t\r\n");
        const col_name = if (clean.len > 0)
            clean
        else
            try std.fmt.allocPrint(arena, "col_{d}", .{i});
        try headers.append(arena, col_name);
    }

    if (dynamic_cols.items.len == 0) {
        var seen: std.hash_map.String(void) = .empty;
        try seen.put(arena, "path", {});
        try seen.put(arena, "line", {});
        try seen.put(arena, "raw", {});
        try dynamic_cols.append(arena, "path");
        try dynamic_cols.append(arena, "line");
        for (headers.items) |h| {
            const gop = try seen.getOrPut(arena, h);
            if (!gop.found_existing) try dynamic_cols.append(arena, h);
        }
        try dynamic_cols.append(arena, "raw");
    }

    while (rows.items.len < rows_max) {
        const rec = try next_csv_record(arena, content, &pos, &line_num) orelse break;
        if (rec.fields.len == 1 and rec.fields[0].len == 0 and rec.raw.len == 0) continue;

        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = path });
        try row.put(arena, "line", .{ .int = rec.start_line });
        for (headers.items, 0..) |h, i| {
            const val = if (i < rec.fields.len) rec.fields[i] else "";
            if (!std.mem.eql(u8, h, "path") and
                !std.mem.eql(u8, h, "line") and
                !std.mem.eql(u8, h, "raw"))
            {
                try row.put(arena, h, parse_csv_cell(val));
            }
        }
        try row.put(arena, "raw", .{ .string = cap_text(rec.raw, body_bytes_max) });
        try rows.append(arena, row);
    }
}

const CsvRecord = struct {
    start_line: i64,
    fields: []const []const u8,
    raw: []const u8,
};

fn next_csv_record(
    arena: Allocator,
    src: []const u8,
    pos: *usize,
    line_num: *i64,
) Allocator.Error!?CsvRecord {
    while (pos.* < src.len and (src[pos.*] == '\r' or src[pos.*] == '\n')) {
        if (src[pos.*] == '\n') line_num.* += 1;
        pos.* += 1;
    }
    if (pos.* >= src.len) return null;

    const rec_start = pos.*;
    const start_line = line_num.*;
    var fields: std.ArrayList([]const u8) = .empty;

    while (true) {
        const keep = fields.items.len < CSV_COLS_MAX;
        if (pos.* < src.len and src[pos.*] == '"') {
            // RFC-4180 quoted field
            pos.* += 1;
            var buf: std.Io.Writer.Allocating = .init(arena);
            defer buf.deinit();
            while (pos.* < src.len) {
                const c = src[pos.*];
                if (c == '"') {
                    if (pos.* + 1 < src.len and src[pos.* + 1] == '"') {
                        if (keep) buf.writer.writeByte('"') catch return error.OutOfMemory;
                        pos.* += 2;
                        continue;
                    }
                    pos.* += 1;
                    break;
                }
                if (c == '\n') line_num.* += 1;
                if (keep) buf.writer.writeByte(c) catch return error.OutOfMemory;
                pos.* += 1;
            }
            if (keep) try fields.append(arena, try buf.toOwnedSlice());
            // Skip trailing spaces before delimiter
            while (pos.* < src.len and src[pos.*] == ' ') pos.* += 1;
        } else {
            const f_start = pos.*;
            while (pos.* < src.len and
                src[pos.*] != ',' and
                src[pos.*] != '\r' and
                src[pos.*] != '\n')
            {
                pos.* += 1;
            }
            if (keep) try fields.append(arena, src[f_start..pos.*]);
        }

        if (pos.* < src.len and src[pos.*] == ',') {
            pos.* += 1;
            continue;
        }
        const rec_end = pos.*;
        if (pos.* < src.len and src[pos.*] == '\r') pos.* += 1;
        if (pos.* < src.len and src[pos.*] == '\n') {
            pos.* += 1;
            line_num.* += 1;
        }
        return .{
            .start_line = start_line,
            .fields = fields.items,
            .raw = src[rec_start..rec_end],
        };
    }
}

fn parse_csv_cell(s: []const u8) CellValue {
    const t = std.mem.trim(u8, s, " \t");
    if (t.len == 0) return .{ .string = "" };
    if (std.fmt.parseInt(i64, t, 10)) |n| return .{ .int = n } else |_| {}
    if (std.fmt.parseFloat(f64, t)) |f| {
        if (std.math.isFinite(f)) return .{ .float = f };
    } else |_| {}
    return .{ .string = s };
}

// ============================================================================
// Table 7: ENV (.env* keys-only rows with strict db_read anti-secret masking)
// ============================================================================

const EXTRA_SENSITIVE_KEY_PARTS: []const []const u8 = &.{
    "auth",      "cert",    "pem",        "dsn",     "jwt",  "bearer",
    "salt",      "signing", "webhook",    "private", "_key", "key_",
    "_pass",     "pass_",   "passphrase", "_pwd",    "pwd_", "access_id",
    "client_id",
};

const SENSITIVE_VALUE_PREFIXES: []const []const u8 = &.{
    "sk-",  "sk_",  "pk_live_", "ghp_",  "gho_", "ghs_",       "github_pat_",
    "AKIA", "ASIA", "xoxb-",    "xoxp-", "eyJ",  "-----BEGIN",
};

/// Returns true when an `.env` key or value must be redacted under `db_read.zig` anti-secret
/// policy plus `.env`-specific credential patterns.
pub fn is_sensitive_env(key: []const u8, value: []const u8) bool {
    if (!db_read.readable_column(key)) return true;
    if (std.ascii.eqlIgnoreCase(key, "key") or std.ascii.eqlIgnoreCase(key, "pass")) return true;
    for (EXTRA_SENSITIVE_KEY_PARTS) |part| {
        if (std.ascii.findIgnoreCase(key, part) != null) return true;
    }
    for (SENSITIVE_VALUE_PREFIXES) |prefix| {
        if (std.ascii.findIgnoreCase(value, prefix) != null) return true;
    }
    // Connection URLs with embedded userinfo (scheme://user:pass@host or scheme://token@host)
    var search_pos: usize = 0;
    while (std.mem.findPos(u8, value, search_pos, "://")) |scheme_end| {
        const after_scheme = value[scheme_end + 3 ..];
        const authority_end = std.mem.findAny(u8, after_scheme, "/?# \t\r\n") orelse
            after_scheme.len;
        const authority = after_scheme[0..authority_end];
        if (std.mem.findScalar(u8, authority, '@')) |at_idx| {
            if (at_idx > 0) return true;
        }
        search_pos = scheme_end + 3;
    }
    return false;
}

fn parse_env_file(
    arena: Allocator,
    path: []const u8,
    content: []const u8,
    rows: *std.ArrayList(Row),
    rows_max: usize,
) Allocator.Error!void {
    var line_num: i64 = 1;
    var pos: usize = 0;
    while (pos < content.len and rows.items.len < rows_max) {
        while (pos < content.len and (content[pos] == ' ' or content[pos] == '\t')) pos += 1;
        if (pos >= content.len) break;
        if (content[pos] == '\n') {
            pos += 1;
            line_num += 1;
            continue;
        }
        if (content[pos] == '\r') {
            pos += 1;
            if (pos < content.len and content[pos] == '\n') pos += 1;
            line_num += 1;
            continue;
        }
        const entry_line = line_num;
        const nl = std.mem.findScalarPos(u8, content, pos, '\n') orelse content.len;
        if (content[pos] == '#') {
            pos = if (nl < content.len) nl + 1 else content.len;
            if (nl < content.len) line_num += 1;
            continue;
        }

        var key_start = pos;
        const line_slice = std.mem.trimEnd(u8, content[pos..nl], "\r");
        if (std.mem.startsWith(u8, line_slice, "export ") or
            std.mem.startsWith(u8, line_slice, "export\t"))
        {
            key_start += 6;
            while (key_start < nl and (content[key_start] == ' ' or content[key_start] == '\t')) {
                key_start += 1;
            }
        }

        const eq_rel = std.mem.findScalar(u8, content[key_start..nl], '=') orelse {
            pos = if (nl < content.len) nl + 1 else content.len;
            if (nl < content.len) line_num += 1;
            continue;
        };
        const eq_abs = key_start + eq_rel;
        const key = std.mem.trim(u8, content[key_start..eq_abs], " \t\r");

        var val_pos = eq_abs + 1;
        while (val_pos < nl and (content[val_pos] == ' ' or content[val_pos] == '\t')) val_pos += 1;

        var raw_val: []const u8 = "";
        if (val_pos < nl and (content[val_pos] == '"' or content[val_pos] == '\'')) {
            const quote = content[val_pos];
            val_pos += 1;
            const val_start = val_pos;
            var val_end = content.len;
            while (val_pos < content.len) {
                const c = content[val_pos];
                if (quote == '"' and c == '\\' and val_pos + 1 < content.len) {
                    if (content[val_pos + 1] == '\n') line_num += 1;
                    val_pos += 2;
                    continue;
                }
                if (c == '\n') {
                    line_num += 1;
                    val_pos += 1;
                    continue;
                }
                if (c == quote) {
                    val_end = val_pos;
                    val_pos += 1;
                    break;
                }
                val_pos += 1;
            }
            raw_val = content[val_start..val_end];
            // Advance past any trailing inline comment or whitespace on the closing line
            const close_nl = std.mem.findScalarPos(u8, content, val_pos, '\n') orelse content.len;
            pos = if (close_nl < content.len) close_nl + 1 else content.len;
            if (close_nl < content.len) line_num += 1;
        } else {
            raw_val = std.mem.trimEnd(u8, content[val_pos..nl], " \t\r");
            if (raw_val.len > 0 and raw_val[0] == '#') {
                raw_val = "";
            } else if (std.mem.find(u8, raw_val, " #")) |c_idx| {
                raw_val = std.mem.trimEnd(u8, raw_val[0..c_idx], " \t");
            } else if (std.mem.find(u8, raw_val, "\t#")) |c_idx| {
                raw_val = std.mem.trimEnd(u8, raw_val[0..c_idx], " \t");
            }
            pos = if (nl < content.len) nl + 1 else content.len;
            if (nl < content.len) line_num += 1;
        }

        if (key.len == 0) continue;

        const is_set = raw_val.len > 0;
        const masked: []const u8 = if (!is_set)
            ""
        else if (is_sensitive_env(key, raw_val))
            REDACTED_VALUE
        else
            raw_val;

        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = path });
        try row.put(arena, "line", .{ .int = entry_line });
        try row.put(arena, "key", .{ .string = key });
        try row.put(arena, "masked_value", .{ .string = masked });
        try row.put(arena, "is_set", .{ .boolean = is_set });
        try rows.append(arena, row);
    }
}

// ============================================================================
// Standard Query Pipeline: where, group, agg, order, select, limit, TOON/fx2
// ============================================================================

pub fn run_pipeline(
    arena: Allocator,
    input_rows: []Row,
    input_columns: []const []const u8,
    table_label: []const u8,
    files_scanned: usize,
    input_truncated: bool,
    pipe: PipelineSpec,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    var raw_rows = input_rows;
    var default_columns = input_columns;
    var scan_truncated = input_truncated;
    if (pipe.join) |join| {
        const joined = try join_rows(arena, input_rows, join, bounds.rows_max);
        raw_rows = joined.rows;
        scan_truncated = scan_truncated or joined.cut;
        default_columns = try row_columns(arena, input_columns, joined.rows);
    }
    // 0. Columns: a `where`, `group` or `order` column that the source does not have fails
    // instead of matching nothing, also with 0 rows.
    if (raw_rows.len > 0 or !pipe.open_columns) {
        const known = try std.mem.concat(arena, []const u8, &.{
            default_columns,
            pipe.optional_columns,
        });
        const valid = try row_columns(arena, known, raw_rows);
        var clauses: std.json.ObjectMap = .empty;
        if (pipe.where) |w| try clauses.put(arena, "where", w);
        try clauses.put(arena, "group", try string_array(arena, pipe.group));
        try clauses.put(arena, "order", try string_array(arena, pipe.order));
        var order_extra: std.ArrayList([]const u8) = .empty;
        try order_extra.append(arena, "count");
        try order_extra.appendSlice(arena, try query_next.agg_names(arena, pipe.agg));
        if (query_next.find_unknown_column(
            clauses,
            valid,
            comptime std.meta.fieldNames(WhereLogic),
            order_extra.items,
            false,
        )) |fault| {
            var result = fail_result(try std.fmt.allocPrint(
                arena,
                "query: unknown column \"{s}\" in {t} on {s}",
                .{ fault.name, fault.clause, table_label },
            ));
            result.fault = .{ .unknown_column = .{ .column = fault, .valid = valid } };
            return result;
        }
    }

    // 1. Filter (`where`)
    var filtered: std.ArrayList(Row) = .empty;
    if (pipe.where) |w| {
        if (w != .object) {
            var result = fail_result(try std.fmt.allocPrint(
                arena,
                "query: \"where\" on {s} is a table such as where={{path={{contains=\"src\"}}}}",
                .{table_label},
            ));
            result.fault = .{ .bad_arg = "where" };
            return result;
        }
        if (find_unknown_operator(w.object)) |bad| {
            var out: std.Io.Writer.Allocating = .init(arena);
            out.writer.print(
                "query: unknown operator \"{s}\" on \"{s}\" in where on {s}; valid operators: ",
                .{ bad.op, bad.column, table_label },
            ) catch return error.OutOfMemory;
            for (WhereOp.ALL_NAMES, 0..) |name, index| {
                if (index > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
                out.writer.writeAll(name) catch return error.OutOfMemory;
            }
            var result = fail_result(out.written());
            result.fault = .{ .unknown_operator = .{ .column = bad.column, .op = bad.op } };
            return result;
        }
        var where_cache: WhereCache = .{};
        for (raw_rows) |row| {
            // `find_unknown_operator` checked every operator above.
            const matched = eval_where(arena, row, w.object, &where_cache, 0) catch unreachable;
            if (matched) try filtered.append(arena, row);
        }
        // If an exact single-segment `where={key="<seg>"}` matched 0 rows on a
        // flattened structured file (e.g., `dependencies.fff_darwin_arm64.url` or
        // `server.port`), fall back to segment-boundary matching on `key`.
        if (filtered.items.len == 0 and raw_rows.len > 0 and has_single_segment_key_eq(w.object)) {
            for (raw_rows) |row| {
                const matched =
                    eval_where_key_segment(arena, row, w.object, &where_cache, 0) catch false;
                if (matched) try filtered.append(arena, row);
            }
        }
    } else {
        try filtered.appendSlice(arena, raw_rows);
    }

    // 2. Group & Aggregate (`group`, `agg`)
    var working: []Row = filtered.items;
    var active_cols: []const []const u8 = default_columns;

    const pre_group_rows = working.len;
    var pre_group_files_seen: std.hash_map.String(void) = .empty;
    for (working) |row| {
        if (row.get("path")) |pv| if (pv == .string and pv.string.len > 0) {
            try pre_group_files_seen.put(arena, pv.string, {});
        };
    }
    const pre_group_files = pre_group_files_seen.count();
    if (pipe.group.len > 0 or pipe.agg != null) {
        const grouped = apply_group_agg(
            arena,
            filtered.items,
            pipe.group,
            pipe.agg,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidAgg => {
                var result = fail_result(try std.fmt.allocPrint(
                    arena,
                    "query: invalid \"agg\" on {s}; valid ops: count, sum, min, max, as in " ++
                        "agg={{n={{count=\"*\"}}}}",
                    .{table_label},
                ));
                result.fault = .{ .bad_arg = "agg" };
                return result;
            },
        };
        working = grouped.rows;
        active_cols = grouped.columns;
    }

    // 3. Order (`order`: "-field", "field desc", "field asc", "field")
    if (pipe.order.len > 0 and working.len > 1) {
        try apply_order(arena, working, pipe.order);
    }

    const total = working.len;
    const req_limit = pipe.limit orelse bounds.effective_default_limit();
    const effective_max = if (pipe.text_limit != null)
        @max(bounds.max_limit, LUA_ROWS_MAX)
    else
        bounds.max_limit;
    const capped_limit = @min(req_limit, effective_max);
    const start = @min(@as(usize, pipe.offset), total);
    const end = @min(start + capped_limit, total);
    const page = working[start..end];

    // 4. Projection (`select`)
    var projected: std.ArrayList(Row) = .empty;
    if (pipe.select.len > 0) {
        active_cols = pipe.select;
        for (page) |row| {
            var p: Row = .empty;
            for (pipe.select) |col| {
                try p.put(arena, col, row.get(col) orelse .null);
            }
            try projected.append(arena, p);
        }
    } else {
        try projected.appendSlice(arena, page);
    }

    const grouped_out = pipe.grouped_output and
        pipe.group.len == 0 and
        contains_col(active_cols, "path");
    const text_cap = pipe.text_limit orelse capped_limit;
    const text_rows = if (projected.items.len > text_cap)
        projected.items[0..text_cap]
    else
        projected.items;
    const rendered = try render_toon_bounded(
        arena,
        table_label,
        text_rows,
        active_cols,
        total,
        text_cap,
        files_scanned,
        scan_truncated,
        grouped_out,
        pipe.raw_tail_col,
        .{
            .inline_bytes_max = bounds.effective_inline_bytes(),
            .body_bytes_max = bounds.effective_body_bytes(),
            .row_source = pipe.row_source,
        },
    );

    const lua_truncated = if (pipe.text_limit != null)
        scan_truncated or end < total
    else
        scan_truncated or end < total or rendered.trimmed;
    return .{
        .text = rendered.text,
        .rows = projected.items,
        .all_rows = working,
        .columns = active_cols,
        .total = total,
        .shown = projected.items.len,
        .text_shown = text_rows.len,
        .files_scanned = files_scanned,
        .truncated = lua_truncated,
        .totals_rows = pre_group_rows,
        .totals_files = pre_group_files,
        .scan_truncated = scan_truncated,
    };
}

const JoinedRows = struct { rows: []Row, cut: bool };

/// Each target row that matches a source row, with the kept source columns. With no kept
/// column a target row comes once; else once for each source row that it matches.
fn join_rows(
    arena: Allocator,
    rows: []const Row,
    join: PathJoin,
    rows_max: usize,
) Allocator.Error!JoinedRows {
    var out: std.ArrayList(Row) = .empty;
    for (rows) |row| {
        for (join.source) |source| {
            const source_path = join_path_of(source, join.root) orelse continue;
            if (!join_matches(row, source_path, join)) continue;
            if (out.items.len >= rows_max) return .{ .rows = out.items, .cut = true };
            var joined = try row.clone(arena);
            for (join.keep) |name| {
                const key = if (row.contains(name))
                    try std.mem.concat(arena, u8, &.{ "source_", name })
                else
                    name;
                try joined.put(arena, key, source.get(name) orelse .null);
            }
            try out.append(arena, joined);
            if (join.keep.len == 0) break;
        }
    }
    return .{ .rows = out.items, .cut = false };
}

fn join_matches(row: Row, source_path: []const u8, join: PathJoin) bool {
    var it = row.iterator();
    while (it.next()) |entry| {
        const text = switch (entry.value_ptr.*) {
            .string => |s| s,
            .null, .int, .float, .boolean, .list => continue,
        };
        switch (join.match) {
            .mentions => if (std.mem.find(u8, text, source_path) != null) return true,
            .same, .under => {
                if (std.meta.stringToEnum(JoinPathColumn, entry.key_ptr.*) == null) continue;
                const target_path = relative_join_path(text, join.root);
                if (join.match == .same) {
                    if (std.mem.eql(u8, target_path, source_path)) return true;
                } else if (paths_nest(target_path, source_path)) return true;
            },
        }
    }
    return false;
}

/// The first path cell of a source row, relative to `root`; null when it has none.
fn join_path_of(row: Row, root: []const u8) ?[]const u8 {
    var it = row.iterator();
    while (it.next()) |entry| {
        if (std.meta.stringToEnum(JoinPathColumn, entry.key_ptr.*) == null) continue;
        const text = switch (entry.value_ptr.*) {
            .string => |s| s,
            .null, .int, .float, .boolean, .list => continue,
        };
        const path = relative_join_path(text, root);
        if (path.len > 0) return path;
    }
    return null;
}

fn relative_join_path(path: []const u8, root: []const u8) []const u8 {
    var rest = std.mem.trimEnd(u8, path, "/");
    if (root.len > 0 and std.mem.startsWith(u8, rest, root)) {
        if (rest.len == root.len) return ".";
        if (rest[root.len] == '/') rest = rest[root.len + 1 ..];
    }
    while (std.mem.startsWith(u8, rest, "./")) rest = rest[2..];
    return rest;
}

/// `a` is `b`, or one of them lies inside the other; "." holds every relative path.
fn paths_nest(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, b)) return true;
    if (std.mem.eql(u8, a, ".") or std.mem.eql(u8, b, ".")) {
        return !std.fs.path.isAbsolute(a) and !std.fs.path.isAbsolute(b);
    }
    const short, const long = if (a.len < b.len) .{ a, b } else .{ b, a };
    return std.mem.startsWith(u8, long, short) and long[short.len] == '/';
}

pub const DetailsRows = struct {
    rows: []Row,
    columns: []const []const u8,
    more: bool,
    /// The `test_block` note of the details; "" when they have none.
    test_note: []const u8 = "",
};

/// The rows of a query result's details JSON (`{"rows":[{...}], "more":bool}`).
pub fn rows_from_details(arena: Allocator, details_json: []const u8) Allocator.Error!DetailsRows {
    const empty: DetailsRows = .{ .rows = &.{}, .columns = &.{}, .more = false };
    if (details_json.len == 0) return empty;
    const parsed = std.json.parseFromSliceLeaky(JsonValue, arena, details_json, .{
        .allocate = .alloc_always,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return empty,
    };
    if (parsed != .object) return empty;
    const more = if (parsed.object.get("more")) |m| m == .bool and m.bool else false;
    const rows_val = parsed.object.get("rows") orelse return empty;
    if (rows_val != .array) return empty;
    var rows: std.ArrayList(Row) = try .initCapacity(arena, rows_val.array.items.len);
    for (rows_val.array.items) |item| {
        if (item != .object) continue;
        var row: Row = .empty;
        var it = item.object.iterator();
        while (it.next()) |entry| {
            try row.put(arena, entry.key_ptr.*, try json_to_cell(arena, entry.value_ptr.*));
        }
        rows.appendAssumeCapacity(row);
    }
    return .{
        .rows = rows.items,
        .columns = try row_columns(arena, &.{}, rows.items),
        .more = more,
        .test_note = if (parsed.object.get("test_note")) |note|
            (if (note == .string) note.string else "")
        else
            "",
    };
}

/// The default columns, then each other key that a row has, in first-seen order.
fn row_columns(
    arena: Allocator,
    default_columns: []const []const u8,
    rows: []const Row,
) Allocator.Error![]const []const u8 {
    var names: std.array_hash_map.String(void) = .empty;
    for (default_columns) |name| try names.put(arena, name, {});
    for (rows) |row| {
        var it = row.iterator();
        while (it.next()) |entry| try names.put(arena, entry.key_ptr.*, {});
    }
    return names.keys();
}

fn string_array(arena: Allocator, items: []const []const u8) Allocator.Error!JsonValue {
    var array: std.json.Array = try .initCapacity(arena, items.len);
    for (items) |item| array.appendAssumeCapacity(.{ .string = item });
    return .{ .array = array };
}

const WhereError = error{UnknownOperator};
const WhereLogic = enum { any, not };
const RegexCache = std.StringHashMapUnmanaged(?*regex.Matcher);
const StringSet = std.StringHashMapUnmanaged(void);
const InSetKey = struct { ptr: usize, len: usize };
const InSetCache = std.AutoHashMapUnmanaged(InSetKey, ?*const StringSet);
const WhereCache = struct {
    regexes: RegexCache = .empty,
    in_sets: InSetCache = .empty,
};

const OperatorFault = struct { column: []const u8, op: []const u8 };

/// The first `where` operator that `WhereOp` does not name.
fn find_unknown_operator(where_obj: std.json.ObjectMap) ?OperatorFault {
    return find_unknown_operator_depth(where_obj, 0);
}

fn find_unknown_operator_depth(where_obj: std.json.ObjectMap, depth: u8) ?OperatorFault {
    const depth_max: u8 = 8;
    if (depth >= depth_max) return null;
    var it = where_obj.iterator();
    while (it.next()) |entry| {
        const key = entry.key_ptr.*;
        const pred = entry.value_ptr.*;
        if (std.meta.stringToEnum(WhereLogic, key)) |logic| {
            switch (logic) {
                .any => if (pred == .array) {
                    for (pred.array.items) |sub| {
                        if (sub == .object) {
                            if (find_unknown_operator_depth(sub.object, depth + 1)) |bad| return bad;
                        }
                    }
                },
                .not => if (pred == .object) {
                    if (find_unknown_operator_depth(pred.object, depth + 1)) |bad| return bad;
                },
            }
            continue;
        }
        if (pred != .object) continue;
        var ops = pred.object.iterator();
        while (ops.next()) |op_entry| {
            if (std.meta.stringToEnum(WhereOp, op_entry.key_ptr.*) == null) {
                return .{ .column = key, .op = op_entry.key_ptr.* };
            }
        }
    }
    return null;
}

/// Fast pre-filter for callers that populate `raw_rows` before `run_pipeline`.
/// Returns `true` when `where_val` is absent, malformed, or uses an unknown operator so
/// `run_pipeline` still reports the exact validation error.
pub fn matches_where_precheck(row: Row, where_val: ?JsonValue) bool {
    const w = where_val orelse return true;
    if (w != .object) return true;
    return eval_where(null, row, w.object, null, 0) catch true;
}

fn eval_where(
    arena: ?Allocator,
    row: Row,
    where_obj: std.json.ObjectMap,
    where_cache: ?*WhereCache,
    depth: u8,
) WhereError!bool {
    const depth_max: u8 = 8;
    if (depth >= depth_max) return true;
    var it = where_obj.iterator();
    while (it.next()) |entry| {
        const field = entry.key_ptr.*;
        const pred = entry.value_ptr.*;
        if (std.meta.stringToEnum(WhereLogic, field)) |logic| {
            switch (logic) {
                .any => {
                    if (pred == .array) {
                        var matched = false;
                        for (pred.array.items) |sub| {
                            if (sub == .object and
                                try eval_where(arena, row, sub.object, where_cache, depth + 1))
                            {
                                matched = true;
                                break;
                            }
                        }
                        if (!matched) return false;
                    }
                    continue;
                },
                .not => {
                    if (pred == .object and
                        try eval_where(arena, row, pred.object, where_cache, depth + 1))
                    {
                        return false;
                    }
                    continue;
                },
            }
        }
        const cell = row.get(field) orelse .null;
        if (!try eval_pred(arena, cell, pred, where_cache)) return false;
    }
    return true;
}
fn has_single_segment_key_eq(where_obj: std.json.ObjectMap) bool {
    const kv = where_obj.get("key") orelse return false;
    if (kv != .string or kv.string.len == 0) return false;
    return std.mem.findAny(u8, kv.string, ".[]") == null;
}

fn key_has_segment(dotted_key: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return false;
    var it = std.mem.tokenizeAny(u8, dotted_key, ".[]");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, needle)) return true;
    }
    return false;
}

fn eval_where_key_segment(
    arena: ?Allocator,
    row: Row,
    where_obj: std.json.ObjectMap,
    where_cache: ?*WhereCache,
    depth: u8,
) WhereError!bool {
    const depth_max: u8 = 8;
    if (depth >= depth_max) return true;
    var it = where_obj.iterator();
    while (it.next()) |entry| {
        const field = entry.key_ptr.*;
        const pred = entry.value_ptr.*;
        if (std.meta.stringToEnum(WhereLogic, field)) |logic| {
            switch (logic) {
                .any => {
                    if (pred == .array) {
                        var matched = false;
                        for (pred.array.items) |sub| {
                            if (sub == .object and try eval_where_key_segment(
                                arena,
                                row,
                                sub.object,
                                where_cache,
                                depth + 1,
                            )) {
                                matched = true;
                                break;
                            }
                        }
                        if (!matched) return false;
                    }
                    continue;
                },
                .not => {
                    if (pred == .object and try eval_where_key_segment(
                        arena,
                        row,
                        pred.object,
                        where_cache,
                        depth + 1,
                    )) {
                        return false;
                    }
                    continue;
                },
            }
        }
        const cell = row.get(field) orelse .null;
        if (std.mem.eql(u8, field, "key") and pred == .string) {
            const ks = cell_as_str(cell) orelse return false;
            if (!key_has_segment(ks, pred.string)) return false;
            continue;
        }
        if (!try eval_pred(arena, cell, pred, where_cache)) return false;
    }
    return true;
}

fn eval_pred(
    arena: ?Allocator,
    cell: CellValue,
    pred: JsonValue,
    where_cache: ?*WhereCache,
) WhereError!bool {
    switch (pred) {
        .array => |arr| return eval_in_cached(arena, cell, arr.items, where_cache),
        .object => |ops| {
            var it = ops.iterator();
            while (it.next()) |op_entry| {
                const op = std.meta.stringToEnum(WhereOp, op_entry.key_ptr.*) orelse
                    return error.UnknownOperator;
                const val = op_entry.value_ptr.*;
                if (!eval_op(arena, cell, op, val, where_cache)) return false;
            }
            return true;
        },
        else => return cell_equals_json(cell, pred),
    }
}

const StrMatchKind = enum { contains, icontains, prefix, suffix, like };

fn match_str_one(s: []const u8, needle: []const u8, kind: StrMatchKind) bool {
    return switch (kind) {
        .contains => std.mem.find(u8, s, needle) != null,
        .icontains => std.ascii.findIgnoreCase(s, needle) != null,
        .prefix => std.mem.startsWith(u8, s, needle),
        .suffix => std.mem.endsWith(u8, s, needle),
        .like => like_match(needle, s),
    };
}

fn match_str_or_array(cell: CellValue, val: JsonValue, kind: StrMatchKind) bool {
    const s = cell_as_str(cell) orelse return false;
    if (val == .string) return match_str_one(s, val.string, kind);
    if (val == .array) {
        for (val.array.items) |item| {
            if (item == .string and item.string.len > 0 and match_str_one(s, item.string, kind)) {
                return true;
            }
        }
        return false;
    }
    return false;
}

fn eval_file_regex(
    arena_opt: ?Allocator,
    cell: CellValue,
    val: JsonValue,
    where_cache: ?*WhereCache,
) ?bool {
    if (val != .string) return false;
    const arena = arena_opt orelse return null;
    const cache = if (where_cache) |wc| &wc.regexes else return null;
    const s = cell_as_str(cell) orelse return false;
    const gop = cache.getOrPut(arena, val.string) catch return false;
    if (!gop.found_existing) {
        const m = arena.create(regex.Matcher) catch return false;
        if (regex.Matcher.compile(arena, val.string, .{ .hash_comments = false })) |compiled| {
            m.* = compiled;
            gop.value_ptr.* = m;
        } else |_| {
            gop.value_ptr.* = null;
        }
    }
    const m = gop.value_ptr.* orelse return false;
    return m.is_match(s) catch false;
}

fn eval_op(
    arena: ?Allocator,
    cell: CellValue,
    op: WhereOp,
    val: JsonValue,
    where_cache: ?*WhereCache,
) bool {
    return switch (op) {
        .eq => cell_equals_json(cell, val),
        .ne => !cell_equals_json(cell, val),
        .in, .one_of, .any_of => if (val == .array)
            eval_in_cached(arena, cell, val.array.items, where_cache)
        else
            cell_equals_json(cell, val),
        .not_in => if (val == .array)
            !eval_in_cached(arena, cell, val.array.items, where_cache)
        else
            !cell_equals_json(cell, val),
        .contains => match_str_or_array(cell, val, .contains),
        .not_contains => !match_str_or_array(cell, val, .contains),
        .icontains => match_str_or_array(cell, val, .icontains),
        .not_icontains => !match_str_or_array(cell, val, .icontains),
        .starts_with, .prefix => match_str_or_array(cell, val, .prefix),
        .not_starts_with, .not_prefix => !match_str_or_array(cell, val, .prefix),
        .ends_with, .suffix => match_str_or_array(cell, val, .suffix),
        .not_ends_with, .not_suffix => !match_str_or_array(cell, val, .suffix),
        .like => match_str_or_array(cell, val, .like),
        .not_like => !match_str_or_array(cell, val, .like),
        .gt => (compare_cell_json(cell, val) orelse return false) == .gt,
        .ge, .gte => blk: {
            const ord = compare_cell_json(cell, val) orelse break :blk false;
            break :blk ord == .gt or ord == .eq;
        },
        .lt => (compare_cell_json(cell, val) orelse return false) == .lt,
        .le, .lte => blk: {
            const ord = compare_cell_json(cell, val) orelse break :blk false;
            break :blk ord == .lt or ord == .eq;
        },
        .null => blk: {
            const is_null = cell == .null or (cell == .string and cell.string.len == 0);
            const want_null = if (val == .bool) val.bool else true;
            break :blk is_null == want_null;
        },
        .between => blk: {
            if (val != .array or val.array.items.len != 2) break :blk false;
            const lo = compare_cell_json(cell, val.array.items[0]) orelse break :blk false;
            const hi = compare_cell_json(cell, val.array.items[1]) orelse break :blk false;
            break :blk (lo == .gt or lo == .eq) and (hi == .lt or hi == .eq);
        },
        .match => eval_file_regex(arena, cell, val, where_cache) orelse true,
        .not_match => if (eval_file_regex(arena, cell, val, where_cache)) |m| !m else true,
    };
}

/// `text` matches the `like` pattern: `%` is any text (also none), `_` is one byte, any other
/// byte is itself. The case counts, as in `like` on files and symbols (repo_query.zig); use
/// `icontains` to fold it. Each step moves forward in the text or in the pattern, so the work
/// is at most pattern.len * text.len.
fn like_match(pattern: []const u8, text: []const u8) bool {
    var pattern_at: usize = 0;
    var text_at: usize = 0;
    // The last `%`: where it is in the pattern, and the text it takes up to now.
    var any_at: ?usize = null;
    var any_end: usize = 0;
    while (text_at < text.len) {
        const here: ?u8 = if (pattern_at < pattern.len) pattern[pattern_at] else null;
        if (here == '%') {
            any_at = pattern_at;
            any_end = text_at;
            pattern_at += 1;
        } else if (here == '_' or here == text[text_at]) {
            pattern_at += 1;
            text_at += 1;
        } else if (any_at) |at| {
            pattern_at = at + 1;
            any_end += 1;
            text_at = any_end;
        } else {
            return false;
        }
    }
    while (pattern_at < pattern.len and pattern[pattern_at] == '%') pattern_at += 1;
    return pattern_at == pattern.len;
}

test "file_query: where takes prefix, suffix and like next to starts_with and ends_with" {
    const cell: CellValue = .{ .string = "server.port" };
    const Case = struct { op: WhereOp, val: []const u8, want: bool };
    const cases = [_]Case{
        .{ .op = .prefix, .val = "server.", .want = true },
        .{ .op = .prefix, .val = "port", .want = false },
        .{ .op = .starts_with, .val = "server.", .want = true },
        .{ .op = .suffix, .val = ".port", .want = true },
        .{ .op = .suffix, .val = "server", .want = false },
        .{ .op = .ends_with, .val = ".port", .want = true },
        .{ .op = .like, .val = "server.%", .want = true },
        .{ .op = .like, .val = "%.port", .want = true },
        .{ .op = .like, .val = "%r.p%", .want = true },
        .{ .op = .like, .val = "server_port", .want = true },
        .{ .op = .like, .val = "s%r%t", .want = true },
        .{ .op = .like, .val = "server.port", .want = true },
        .{ .op = .like, .val = "%", .want = true },
        .{ .op = .like, .val = "server", .want = false },
        .{ .op = .like, .val = "SERVER.%", .want = false },
        .{ .op = .like, .val = "server.port_", .want = false },
        .{ .op = .like, .val = "%.host", .want = false },
        .{ .op = .like, .val = "", .want = false },
        .{ .op = .eq, .val = "server.port", .want = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("{t} {s}\n", .{ case.op, case.val });
        try std.testing.expectEqual(case.want, eval_op(null, cell, case.op, .{ .string = case.val }, null));
    }
    // Text operators do not match a number cell or take a number.
    for ([_]WhereOp{ .prefix, .suffix, .like }) |op| {
        try std.testing.expect(!eval_op(null, .{ .int = 8080 }, op, .{ .string = "8%" }, null));
        try std.testing.expect(!eval_op(null, cell, op, .{ .integer = 8 }, null));
        try std.testing.expectEqual(op, std.meta.stringToEnum(WhereOp, @tagName(op)).?);
    }
    try std.testing.expect(like_match("", ""));
    try std.testing.expect(like_match("%%", ""));
    try std.testing.expect(!like_match("_", ""));
    try std.testing.expect(like_match("a%a%a", "aaa"));
    try std.testing.expect(!like_match("a%a%a", "aa"));
}

fn eval_in_cached(
    arena_opt: ?Allocator,
    cell: CellValue,
    items: []const JsonValue,
    where_cache: ?*WhereCache,
) bool {
    const hash_min: usize = 8;
    if (items.len < hash_min or cell != .string) return eval_in(cell, items);
    const arena = arena_opt orelse return eval_in(cell, items);
    const wc = where_cache orelse return eval_in(cell, items);
    const key: InSetKey = .{ .ptr = @intFromPtr(items.ptr), .len = items.len };
    const gop = wc.in_sets.getOrPut(arena, key) catch return eval_in(cell, items);
    if (!gop.found_existing) {
        var all_strings = true;
        for (items) |item| {
            if (item != .string) {
                all_strings = false;
                break;
            }
        }
        if (!all_strings) {
            gop.value_ptr.* = null;
        } else {
            const set = arena.create(StringSet) catch {
                gop.value_ptr.* = null;
                return eval_in(cell, items);
            };
            set.* = .empty;
            const cap: u32 = @intCast(@min(items.len, std.math.maxInt(u32)));
            set.ensureTotalCapacity(arena, cap) catch {
                gop.value_ptr.* = null;
                return eval_in(cell, items);
            };
            for (items) |item| set.putAssumeCapacity(item.string, {});
            gop.value_ptr.* = set;
        }
    }
    if (gop.value_ptr.*) |set| return set.contains(cell.string);
    return eval_in(cell, items);
}

fn eval_in(cell: CellValue, items: []const JsonValue) bool {
    for (items) |item| {
        if (cell_equals_json(cell, item)) return true;
    }
    return false;
}

fn cell_as_str(cell: CellValue) ?[]const u8 {
    return switch (cell) {
        .string => |s| s,
        else => null,
    };
}

fn cell_equals_json(cell: CellValue, val: JsonValue) bool {
    return switch (val) {
        .null => cell == .null,
        .bool => |b| switch (cell) {
            .boolean => |cb| cb == b,
            .string => |s| (b and std.mem.eql(u8, s, "true")) or
                (!b and std.mem.eql(u8, s, "false")),
            else => false,
        },
        .integer => |n| switch (cell) {
            .int => |cn| cn == n,
            .float => |cf| cf == @as(f64, @floatFromInt(n)),
            .string => |s| (std.fmt.parseInt(i64, s, 10) catch return false) == n,
            else => false,
        },
        .float => |f| switch (cell) {
            .float => |cf| cf == f,
            .int => |cn| @as(f64, @floatFromInt(cn)) == f,
            .string => |s| (std.fmt.parseFloat(f64, s) catch return false) == f,
            else => false,
        },
        .string => |s| switch (cell) {
            .string => |cs| std.mem.eql(u8, cs, s),
            .boolean => |b| (b and std.mem.eql(u8, s, "true")) or
                (!b and std.mem.eql(u8, s, "false")),
            .int => |n| (std.fmt.parseInt(i64, s, 10) catch return false) == n,
            else => false,
        },
        else => false,
    };
}

fn compare_cell_json(cell: CellValue, val: JsonValue) ?std.math.Order {
    switch (val) {
        .integer => |n| {
            const cn = cell.as_number() orelse return null;
            return std.math.order(cn, @as(f64, @floatFromInt(n)));
        },
        .float => |f| {
            if (!std.math.isFinite(f)) return null;
            const cn = cell.as_number() orelse return null;
            if (!std.math.isFinite(cn)) return null;
            return std.math.order(cn, f);
        },
        .string => |s| {
            if (cell == .string) return std.mem.order(u8, cell.string, s);
            const f = std.fmt.parseFloat(f64, s) catch return null;
            if (!std.math.isFinite(f)) return null;
            const cn = cell.as_number() orelse return null;
            if (!std.math.isFinite(cn)) return null;
            return std.math.order(cn, f);
        },
        else => return null,
    }
}

const AggSpec = struct {
    out_name: []const u8,
    op: AggOp,
    field: []const u8,
    cond_field: []const u8 = "",
    count_if_pred: repo_query.CountIfPred = .truthy,
    collect_limit: u32 = 0, // 0 = unlimited
};

const GroupResult = struct {
    rows: []Row,
    columns: []const []const u8,
};

fn parse_file_agg_str(raw: []const u8) ?struct {
    op: AggOp,
    field: []const u8,
    cond_field: []const u8 = "",
    count_if_pred: repo_query.CountIfPred = .truthy,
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
        const ci = repo_query.parse_count_if_expr(field) orelse return null;
        return .{ .op = .count_if, .field = ci.field, .count_if_pred = ci.pred };
    }
    if (op == .count_distinct_if) {
        const comma = std.mem.findScalar(u8, field, ',') orelse return null;
        const col = std.mem.trim(u8, field[0..comma], " \t");
        const cond_raw = std.mem.trim(u8, field[comma + 1 ..], " \t");
        if (col.len == 0 or std.mem.eql(u8, col, "*")) return null;
        const ci = repo_query.parse_count_if_expr(cond_raw) orelse return null;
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

fn append_file_shorthand_agg(
    arena: Allocator,
    raw: []const u8,
    specs: *std.ArrayList(AggSpec),
) (Allocator.Error || error{InvalidAgg})!void {
    const parsed = parse_file_agg_str(raw) orelse return error.InvalidAgg;
    const out_name = if (parsed.op == .count and std.mem.eql(u8, parsed.field, "*"))
        "count"
    else
        try std.fmt.allocPrint(arena, "{s}_{s}", .{ @tagName(parsed.op), parsed.field });
    try specs.append(arena, .{
        .out_name = out_name,
        .op = parsed.op,
        .field = parsed.field,
        .cond_field = parsed.cond_field,
        .count_if_pred = parsed.count_if_pred,
        .collect_limit = parsed.collect_limit,
    });
}

fn apply_group_agg(
    arena: Allocator,
    rows: []const Row,
    group_cols: []const []const u8,
    agg_val: ?JsonValue,
) (Allocator.Error || error{InvalidAgg})!GroupResult {
    var specs: std.ArrayList(AggSpec) = .empty;
    if (agg_val) |av| {
        switch (av) {
            .string => |s| try append_file_shorthand_agg(arena, s, &specs),
            .array => |arr| {
                if (arr.items.len == 0) return error.InvalidAgg;
                for (arr.items) |item| {
                    if (item != .string) return error.InvalidAgg;
                    try append_file_shorthand_agg(arena, item.string, &specs);
                }
            },
            .object => {
                if (av.object.count() == 0) return error.InvalidAgg;
                var it = av.object.iterator();
                while (it.next()) |entry| {
                    const k = entry.key_ptr.*;
                    const v = entry.value_ptr.*;
                    if (v == .object) {
                        // Form 2: { "total_depth": { "sum": "depth" } }
                        if (v.object.count() != 1) return error.InvalidAgg;
                        var vit = v.object.iterator();
                        const first = vit.next().?;
                        const op = std.meta.stringToEnum(AggOp, first.key_ptr.*) orelse
                            return error.InvalidAgg;
                        const field = switch (first.value_ptr.*) {
                            .string => |s| blk: {
                                const trimmed = std.mem.trim(u8, s, " \t");
                                const is_star = trimmed.len == 0 or
                                    std.mem.eql(u8, trimmed, "*");
                                if (op != .count and is_star) return error.InvalidAgg;
                                break :blk if (trimmed.len == 0) "*" else trimmed;
                            },
                            .bool => |flag| blk: {
                                if (op != .count or !flag) return error.InvalidAgg;
                                break :blk "*";
                            },
                            else => return error.InvalidAgg,
                        };
                        try specs.append(arena, .{ .out_name = k, .op = op, .field = field });
                    } else if (v == .string) {
                        if (parse_file_agg_str(v.string)) |parsed| {
                            try specs.append(arena, .{
                                .out_name = k,
                                .op = parsed.op,
                                .field = parsed.field,
                                .cond_field = parsed.cond_field,
                                .count_if_pred = parsed.count_if_pred,
                                .collect_limit = parsed.collect_limit,
                            });
                        } else if (std.meta.stringToEnum(AggOp, k)) |op| {
                            // Form 1: { "count": "*" } or { "sum": "depth" }
                            const trimmed = std.mem.trim(u8, v.string, " \t");
                            const is_star = trimmed.len == 0 or std.mem.eql(u8, trimmed, "*");
                            if (op != .count and is_star) return error.InvalidAgg;
                            try specs.append(arena, .{
                                .out_name = k,
                                .op = op,
                                .field = if (trimmed.len == 0) "*" else trimmed,
                            });
                        } else {
                            return error.InvalidAgg;
                        }
                    } else if (v == .bool and v.bool and
                        std.meta.stringToEnum(AggOp, k) == .count)
                    {
                        try specs.append(arena, .{ .out_name = k, .op = .count, .field = "*" });
                    } else {
                        return error.InvalidAgg;
                    }
                }
            },
            else => return error.InvalidAgg,
        }
    } else {
        // Default aggregate when group is given without agg: count
        try specs.append(arena, .{ .out_name = "count", .op = .count, .field = "*" });
    }

    var cols: std.ArrayList([]const u8) = .empty;
    for (group_cols) |gc| try cols.append(arena, gc);
    for (specs.items) |sp| try cols.append(arena, sp.out_name);

    // Bucket rows by composite group key
    var buckets: std.array_hash_map.String(std.ArrayList(Row)) = .empty;
    for (rows) |row| {
        var key_w: std.Io.Writer.Allocating = .init(arena);
        defer key_w.deinit();
        for (group_cols, 0..) |gc, i| {
            if (i > 0) key_w.writer.writeByte(0x1f) catch return error.OutOfMemory;
            const cell = row.get(gc) orelse .null;
            const txt = try cell.format_text(arena);
            key_w.writer.writeAll(txt) catch return error.OutOfMemory;
        }
        const gkey = try key_w.toOwnedSlice();
        const entry = try buckets.getOrPut(arena, gkey);
        if (!entry.found_existing) entry.value_ptr.* = .empty;
        try entry.value_ptr.append(arena, row);
    }

    // Handle empty input with global agg (group_cols.len == 0)
    var out_rows: std.ArrayList(Row) = .empty;
    if (buckets.count() == 0 and group_cols.len == 0) {
        var r: Row = .empty;
        for (specs.items) |sp| {
            try r.put(arena, sp.out_name, try compute_agg(arena, sp, &.{}));
        }
        try out_rows.append(arena, r);
        return .{ .rows = out_rows.items, .columns = cols.items };
    }

    var bit = buckets.iterator();
    while (bit.next()) |entry| {
        const members = entry.value_ptr.items;
        var out_row: Row = .empty;
        for (group_cols) |gc| {
            try out_row.put(arena, gc, members[0].get(gc) orelse .null);
        }
        for (specs.items) |sp| {
            try out_row.put(arena, sp.out_name, try compute_agg(arena, sp, members));
        }
        try out_rows.append(arena, out_row);
    }

    return .{ .rows = out_rows.items, .columns = cols.items };
}

fn compute_agg(
    arena: Allocator,
    spec: AggSpec,
    members: []const Row,
) Allocator.Error!CellValue {
    return switch (spec.op) {
        .count => blk: {
            if (spec.field.len == 0 or std.mem.eql(u8, spec.field, "*")) {
                break :blk .{ .int = @intCast(members.len) };
            }
            var n: i64 = 0;
            for (members) |m| {
                const c = m.get(spec.field) orelse .null;
                if (c != .null) n += 1;
            }
            break :blk .{ .int = n };
        },
        .count_if => blk: {
            var n: i64 = 0;
            for (members) |m| {
                const c = m.get(spec.field) orelse .null;
                if (repo_query.eval_count_if_cell(c, spec.count_if_pred)) n += 1;
            }
            break :blk .{ .int = n };
        },
        .count_distinct => blk: {
            var seen: std.hash_map.String(void) = .empty;
            for (members) |m| {
                const c = m.get(spec.field) orelse .null;
                if (c == .null) continue;
                const txt = try c.format_text(arena);
                try seen.put(arena, txt, {});
            }
            break :blk .{ .int = @intCast(seen.count()) };
        },
        .count_distinct_if => blk: {
            var seen: std.hash_map.String(void) = .empty;
            for (members) |m| {
                const cond_c = m.get(spec.cond_field) orelse .null;
                if (!repo_query.eval_count_if_cell(cond_c, spec.count_if_pred)) continue;
                const c = m.get(spec.field) orelse .null;
                if (c == .null) continue;
                const txt = try c.format_text(arena);
                try seen.put(arena, txt, {});
            }
            break :blk .{ .int = @intCast(seen.count()) };
        },
        .sum => blk: {
            var total: f64 = 0;
            var all_int = true;
            var int_total: i64 = 0;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                switch (c) {
                    .int => |v| {
                        if (all_int) {
                            const sum, const overflow = @addWithOverflow(int_total, v);
                            if (overflow != 0) {
                                all_int = false;
                            } else {
                                int_total = sum;
                            }
                        }
                        total += @floatFromInt(v);
                    },
                    else => {
                        if (c.as_number()) |num| {
                            all_int = false;
                            total += num;
                        }
                    },
                }
            }
            break :blk if (all_int) .{ .int = int_total } else .{ .float = total };
        },
        .avg => blk: {
            var total: f64 = 0;
            var n: usize = 0;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c.as_number()) |num| {
                    total += num;
                    n += 1;
                }
            }
            if (n == 0) break :blk .null;
            break :blk .{ .float = total / @as(f64, @floatFromInt(n)) };
        },
        .min => blk: {
            var best: ?CellValue = null;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c == .null) continue;
                if (best == null or repo_query.compare_cells(c, best.?) == .lt) best = c;
            }
            break :blk best orelse .null;
        },
        .max => blk: {
            var best: ?CellValue = null;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c == .null) continue;
                if (best == null or repo_query.compare_cells(c, best.?) == .gt) best = c;
            }
            break :blk best orelse .null;
        },
        .first => blk: {
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c != .null) break :blk c;
            }
            break :blk .null;
        },
        .collect => blk: {
            var items: std.ArrayList(CellValue) = .empty;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c == .null or (c == .string and c.string.len == 0)) continue;
                if (spec.collect_limit > 0 and items.items.len >= spec.collect_limit) break;
                try items.append(arena, c);
            }
            break :blk .{ .list = items.items };
        },
        .collect_distinct => blk: {
            var items: std.ArrayList(CellValue) = .empty;
            var seen: std.hash_map.String(void) = .empty;
            for (members) |m| {
                const c = m.get(spec.field) orelse continue;
                if (c == .null or (c == .string and c.string.len == 0)) continue;
                const txt = try std.fmt.allocPrint(arena, "{s}:{s}", .{ @tagName(c), try c.format_text(arena) });
                const gop = try seen.getOrPut(arena, txt);
                if (!gop.found_existing and (spec.collect_limit == 0 or items.items.len < spec.collect_limit)) {
                    try items.append(arena, c);
                }
            }
            break :blk .{ .list = items.items };
        },
    };
}

const OrderSpec = struct {
    field: []const u8,
    desc: bool,
};

fn apply_order(
    arena: Allocator,
    rows: []Row,
    order_specs: []const []const u8,
) Allocator.Error!void {
    var parsed: std.ArrayList(OrderSpec) = .empty;
    for (order_specs) |raw| {
        const s = std.mem.trim(u8, raw, " \t");
        if (s.len == 0) continue;
        if (s[0] == '-') {
            try parsed.append(arena, .{ .field = s[1..], .desc = true });
        } else if (std.mem.endsWith(u8, s, " desc") or std.mem.endsWith(u8, s, " DESC")) {
            try parsed.append(arena, .{
                .field = std.mem.trimEnd(u8, s[0 .. s.len - 5], " \t"),
                .desc = true,
            });
        } else if (std.mem.endsWith(u8, s, " asc") or std.mem.endsWith(u8, s, " ASC")) {
            try parsed.append(arena, .{
                .field = std.mem.trimEnd(u8, s[0 .. s.len - 4], " \t"),
                .desc = false,
            });
        } else {
            try parsed.append(arena, .{ .field = s, .desc = false });
        }
    }
    if (parsed.items.len == 0) return;

    const Ctx = struct {
        specs: []const OrderSpec,
        fn less_than(ctx: @This(), a: Row, b: Row) bool {
            for (ctx.specs) |sp| {
                const ca = a.get(sp.field) orelse .null;
                const cb = b.get(sp.field) orelse .null;
                const ord = repo_query.compare_cells(ca, cb);
                if (ord != .eq) return if (sp.desc) ord == .gt else ord == .lt;
            }
            return false;
        }
    };
    std.mem.sort(Row, rows, Ctx{ .specs = parsed.items }, Ctx.less_than);
}

// ============================================================================
// TOON 4.4 / fx2 Formatting (using harness/model_text.zig)
// ============================================================================

const NoisyTextCol = enum { col };

fn is_noisy_text_col(name: []const u8) bool {
    return std.meta.stringToEnum(NoisyTextCol, name) != null;
}

pub const RenderOptions = struct {
    inline_bytes_max: usize = 0,
    body_bytes_max: usize = 0,
    qid: []const u8 = "",
    row_source: RowSource = .files,
};

pub const RenderResult = struct {
    text: []const u8,
    trimmed: bool = false,
};

pub fn render_toon(
    arena: Allocator,
    table_label: []const u8,
    rows: []const Row,
    columns: []const []const u8,
    total: usize,
    limit: u32,
    files_scanned: usize,
    truncated: bool,
    grouped_by_path: bool,
    raw_tail_col: ?[]const u8,
) Allocator.Error![]const u8 {
    const budget = Bounds.active_budget();
    const res = try render_toon_bounded(
        arena,
        table_label,
        rows,
        columns,
        total,
        limit,
        files_scanned,
        truncated,
        grouped_by_path,
        raw_tail_col,
        .{
            .inline_bytes_max = budget.query_inline_bytes,
            .body_bytes_max = budget.query_body_bytes_max,
        },
    );
    return res.text;
}

pub fn render_toon_bounded(
    arena: Allocator,
    table_label: []const u8,
    rows: []const Row,
    columns: []const []const u8,
    total: usize,
    limit: u32,
    files_scanned: usize,
    truncated: bool,
    grouped_by_path: bool,
    raw_tail_col: ?[]const u8,
    opts: RenderOptions,
) Allocator.Error!RenderResult {
    const budget = Bounds.active_budget();
    const inline_cap = if (opts.inline_bytes_max > 0)
        opts.inline_bytes_max
    else
        budget.query_inline_bytes;
    const body_cap = if (opts.body_bytes_max > 0)
        opts.body_bytes_max
    else
        budget.query_body_bytes_max;

    var aw: std.Io.Writer.Allocating = .init(arena);
    defer aw.deinit();
    const w = &aw.writer;

    // sum: summary line
    w.print("summary: {d} {s} rows", .{ total, table_label }) catch return error.OutOfMemory;
    switch (opts.row_source) {
        .files => w.print(" in {d} files", .{files_scanned}) catch return error.OutOfMemory,
        .not_files => {},
        .harness_jobs => w.writeAll(" of the jobs of this session") catch
            return error.OutOfMemory,
        .commit_window => |window| w.print(
            " of the newest {d} commits (older commits not read; window={d} is the maximum)",
            .{ window.read, window.max },
        ) catch return error.OutOfMemory,
    }
    if (truncated) w.writeAll(" (truncated)") catch return error.OutOfMemory;
    w.writeByte('\n') catch return error.OutOfMemory;

    // shown: shown line
    if (rows.len == total) {
        w.writeAll("shown: all\n") catch return error.OutOfMemory;
    } else if (opts.qid.len > 0) {
        w.print("shown: {d} of {d} rows (continue=\"{s}\")\n", .{
            rows.len,
            total,
            opts.qid,
        }) catch return error.OutOfMemory;
    } else {
        w.print("shown: {d} of {d} rows (limit={d} shows all)\n", .{
            rows.len,
            total,
            @max(total, limit),
        }) catch return error.OutOfMemory;
    }

    if (rows.len == 0) {
        return trim_toon_to_budget(arena, try aw.toOwnedSlice(), inline_cap, opts.qid);
    }

    // Omit noisy `col` from inline TOON text while preserving full structured fields in `.rows`.
    var visible_cols: std.ArrayList([]const u8) = .empty;
    for (columns) |c| {
        if (!is_noisy_text_col(c)) try visible_cols.append(arena, c);
    }
    if (visible_cols.items.len == 0) try visible_cols.appendSlice(arena, columns);

    if (grouped_by_path and contains_col(visible_cols.items, "path")) {
        // Grouped by "path"[n]{cols}: using samehdr + rawtail
        var sub_cols: std.ArrayList([]const u8) = .empty;
        for (visible_cols.items) |c| {
            if (!std.mem.eql(u8, c, "path")) try sub_cols.append(arena, c);
        }
        if (sub_cols.items.len > 0) {
            const effective_raw = reorder_raw_tail(sub_cols.items, raw_tail_col);

            var groups: std.array_hash_map.String(std.ArrayList(Row)) = .empty;
            for (rows) |r| {
                const p_cell = r.get("path") orelse .null;
                const p_str = try p_cell.format_text(arena);
                const g = try groups.getOrPut(arena, p_str);
                if (!g.found_existing) g.value_ptr.* = .empty;
                try g.value_ptr.append(arena, r);
            }

            var git = groups.iterator();
            var first_group = true;
            while (git.next()) |g| {
                model_text.key(w, g.key_ptr.*) catch return error.OutOfMemory;
                w.print("[{d}]", .{g.value_ptr.items.len}) catch return error.OutOfMemory;
                if (first_group) {
                    try write_col_header(w, sub_cols.items, effective_raw);
                    first_group = false;
                }
                w.writeAll(":\n") catch return error.OutOfMemory;
                for (g.value_ptr.items) |r| {
                    try write_toon_row(w, arena, r, sub_cols.items, effective_raw, body_cap);
                }
            }
            return trim_toon_to_budget(arena, try aw.toOwnedSlice(), inline_cap, opts.qid);
        }
    }

    // Tabular rows[N]{cols}:
    var cols_copy: std.ArrayList([]const u8) = .empty;
    try cols_copy.appendSlice(arena, visible_cols.items);
    const effective_raw = reorder_raw_tail(cols_copy.items, raw_tail_col);

    w.print("rows[{d}]", .{rows.len}) catch return error.OutOfMemory;
    try write_col_header(w, cols_copy.items, effective_raw);
    w.writeAll(":\n") catch return error.OutOfMemory;
    for (rows) |r| {
        try write_toon_row(w, arena, r, cols_copy.items, effective_raw, body_cap);
    }

    return trim_toon_to_budget(arena, try aw.toOwnedSlice(), inline_cap, opts.qid);
}

/// Trims rendered TOON/fx2 text cleanly on a line and UTF-8 boundary to fit `max_bytes`,
/// appending an explicit `shown:` / `continue=r.qid` note when trimmed.
pub fn trim_toon_to_budget(
    arena: Allocator,
    text: []const u8,
    max_bytes: usize,
    qid: []const u8,
) Allocator.Error!RenderResult {
    if (max_bytes == 0 or text.len <= max_bytes) {
        return .{ .text = text, .trimmed = false };
    }
    const note = if (qid.len > 0)
        try std.fmt.allocPrint(
            arena,
            "shown: trimmed to {d}B inline budget (continue=\"{s}\")\n",
            .{ max_bytes, qid },
        )
    else
        try std.fmt.allocPrint(
            arena,
            "shown: trimmed to {d}B inline budget (pass limit= or continue=r.qid)\n",
            .{max_bytes},
        );

    if (note.len >= max_bytes) {
        return .{ .text = cap_text(note, max_bytes), .trimmed = true };
    }
    const keep_max = max_bytes - note.len;
    var end = cap_text(text, keep_max).len;
    if (std.mem.findScalarLast(u8, text[0..end], '\n')) |nl| {
        end = nl + 1;
    } else {
        // Reserve 1 byte for '\n' so the note always starts on its own line.
        end = cap_text(text, keep_max -| 1).len;
        if (end > 0) {
            const out = try std.mem.concat(arena, u8, &.{ text[0..end], "\n", note });
            return .{ .text = out, .trimmed = true };
        }
    }
    const out = try std.mem.concat(arena, u8, &.{ text[0..end], note });
    return .{ .text = out, .trimmed = true };
}

/// Formats `s` as a safely escaped double-quoted Lua string literal for `Next step:` examples.
pub fn quote_lua_string(arena: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(arena, "\\\""),
            '\\' => try out.appendSlice(arena, "\\\\"),
            '\n' => try out.appendSlice(arena, "\\n"),
            '\r' => try out.appendSlice(arena, "\\r"),
            '\t' => try out.appendSlice(arena, "\\t"),
            0x00...0x08, 0x0b, 0x0c, 0x0e...0x1f, 0x7f => try out.print(arena, "\\x{x:0>2}", .{c}),
            else => try out.append(arena, c),
        }
    }
    try out.append(arena, '"');
    return out.items;
}

fn reorder_raw_tail(cols: [][]const u8, raw_tail_col: ?[]const u8) ?[]const u8 {
    const raw_name = raw_tail_col orelse return null;
    var found_idx: ?usize = null;
    for (cols, 0..) |c, i| {
        if (std.mem.eql(u8, c, raw_name)) {
            found_idx = i;
            break;
        }
    }
    const idx = found_idx orelse return null;
    // Shift raw_tail_col to the last column so `:raw` is always the final field
    if (idx + 1 < cols.len) {
        const tmp = cols[idx];
        var i = idx;
        while (i + 1 < cols.len) : (i += 1) cols[i] = cols[i + 1];
        cols[cols.len - 1] = tmp;
    }
    return raw_name;
}

fn write_col_header(
    w: *Io.Writer,
    cols: []const []const u8,
    raw_tail_col: ?[]const u8,
) Allocator.Error!void {
    w.writeByte('{') catch return error.OutOfMemory;
    for (cols, 0..) |col, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        w.writeAll(col) catch return error.OutOfMemory;
        if (raw_tail_col) |rc| {
            if (i + 1 == cols.len and std.mem.eql(u8, col, rc)) {
                w.writeAll(":raw") catch return error.OutOfMemory;
            }
        }
    }
    w.writeByte('}') catch return error.OutOfMemory;
}

fn write_toon_row(
    w: *Io.Writer,
    arena: Allocator,
    row: Row,
    cols: []const []const u8,
    raw_tail_col: ?[]const u8,
    body_bytes_max: usize,
) Allocator.Error!void {
    w.writeAll("  ") catch return error.OutOfMemory;
    for (cols, 0..) |col, i| {
        if (i > 0) w.writeByte(',') catch return error.OutOfMemory;
        const cell = row.get(col) orelse .null;
        const is_raw_tail = if (raw_tail_col) |rc|
            (i + 1 == cols.len and std.mem.eql(u8, col, rc))
        else
            false;
        if (is_raw_tail) {
            const txt = try cell.format_text(arena);
            const clipped = try clip_body_text(arena, txt, body_bytes_max);
            model_text.raw(w, clipped) catch return error.OutOfMemory;
        } else {
            switch (cell) {
                .null => w.writeAll("null") catch return error.OutOfMemory,
                .int => |n| w.print("{d}", .{n}) catch return error.OutOfMemory,
                .float => |f| {
                    if (std.math.isFinite(f)) {
                        w.print("{d:.2}", .{f}) catch return error.OutOfMemory;
                    } else {
                        w.writeAll("null") catch return error.OutOfMemory;
                    }
                },
                .boolean => |b| {
                    const txt = if (b) "true" else "false";
                    w.writeAll(txt) catch return error.OutOfMemory;
                },
                .string => |s| {
                    const clipped = try clip_body_text(arena, s, body_bytes_max);
                    model_text.cell(w, clipped) catch return error.OutOfMemory;
                },
                .list => {
                    const txt = try cell.format_text(arena);
                    const clipped = try clip_body_text(arena, txt, body_bytes_max);
                    model_text.cell(w, clipped) catch return error.OutOfMemory;
                },
            }
        }
    }
    w.writeByte('\n') catch return error.OutOfMemory;
}

fn contains_col(cols: []const []const u8, needle: []const u8) bool {
    for (cols) |c| {
        if (std.mem.eql(u8, c, needle)) return true;
    }
    return false;
}

pub fn cap_text(s: []const u8, max_bytes: usize) []const u8 {
    if (s.len <= max_bytes) return s;
    var end = max_bytes;
    while (end > 0 and (s[end] & 0xC0) == 0x80) end -= 1;
    return s[0..end];
}

pub fn clip_body_text(
    arena: Allocator,
    s: []const u8,
    max_bytes: usize,
) Allocator.Error![]const u8 {
    if (max_bytes == 0 or s.len <= max_bytes) return s;
    const ellipsis = "…";
    if (max_bytes <= ellipsis.len) return cap_text(s, max_bytes);
    const prefix = cap_text(s, max_bytes - ellipsis.len);
    return std.mem.concat(arena, u8, &.{ prefix, ellipsis });
}

/// Returns the closest candidate name within edit distance 2 (or prefix/substring match), or `""`.
pub fn suggest_closest_name(input: []const u8, candidates: []const []const u8) []const u8 {
    if (input.len == 0 or input.len > 64) return "";
    var best: []const u8 = "";
    var best_dist: usize = 3;
    for (candidates) |cand| {
        if (cand.len > 64) continue;
        const d = edit_distance_ci(input, cand);
        if (d < best_dist) {
            best_dist = d;
            best = cand;
        }
    }
    return best;
}

pub fn edit_distance_ci(a: []const u8, b: []const u8) usize {
    var prev: [65]usize = undefined;
    var curr: [65]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        curr[0] = i + 1;
        const la = std.ascii.toLower(ca);
        for (b, 0..) |cb, j| {
            const cost: usize = if (la == std.ascii.toLower(cb)) 0 else 1;
            const del = prev[j + 1] + 1;
            const ins = curr[j] + 1;
            const sub = prev[j] + cost;
            curr[j + 1] = @min(@min(del, ins), sub);
        }
        @memcpy(prev[0 .. b.len + 1], curr[0 .. b.len + 1]);
    }
    return prev[b.len];
}

pub fn parse_string_array(arena: Allocator, val: ?JsonValue) Allocator.Error![]const []const u8 {
    const v = val orelse return &.{};
    if (v == .string) {
        const out = try arena.alloc([]const u8, 1);
        out[0] = v.string;
        return out;
    }
    if (v != .array) return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |item| {
        if (item == .string) try list.append(arena, item.string);
    }
    return list.items;
}
fn append_column_parts(
    arena: Allocator,
    list: *std.ArrayList([]const u8),
    raw: []const u8,
) Allocator.Error!void {
    var parts = std.mem.splitScalar(u8, raw, ',');
    while (parts.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0) try list.append(arena, trimmed);
    }
}

pub fn parse_column_array(arena: Allocator, val: ?JsonValue) Allocator.Error![]const []const u8 {
    const v = val orelse return &.{};
    var list: std.ArrayList([]const u8) = .empty;
    switch (v) {
        .string => |s| try append_column_parts(arena, &list, s),
        .array => |arr| for (arr.items) |item| {
            if (item == .string) try append_column_parts(arena, &list, item.string);
        },
        else => {},
    }
    return list.items;
}

test "file_query: trim_toon_to_budget separates note onto fresh line for single-line text" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const long_line: [160]u8 = @splat('x');
    const res = try trim_toon_to_budget(arena, &long_line, 100, "q1-aa");
    try std.testing.expect(res.trimmed);
    try std.testing.expect(res.text.len <= 100);
    try std.testing.expect(
        std.mem.find(u8, res.text, "\nshown: trimmed to 100B inline budget") != null,
    );
}

test "file_query: ge, gte, le, lte, one_of, any_of operator parity" {
    const cell: CellValue = .{ .int = 10 };
    try std.testing.expect(eval_op(null, cell, .ge, .{ .integer = 10 }, null));
    try std.testing.expect(eval_op(null, cell, .gte, .{ .integer = 10 }, null));
    try std.testing.expect(!eval_op(null, cell, .ge, .{ .integer = 11 }, null));
    try std.testing.expect(eval_op(null, cell, .le, .{ .integer = 10 }, null));
    try std.testing.expect(eval_op(null, cell, .lte, .{ .integer = 10 }, null));
    try std.testing.expect(!eval_op(null, cell, .le, .{ .integer = 9 }, null));

    var arr: std.json.Array = .empty;
    defer arr.deinit(std.testing.allocator);
    try arr.append(std.testing.allocator, .{ .integer = 5 });
    try arr.append(std.testing.allocator, .{ .integer = 10 });
    try std.testing.expect(eval_op(null, cell, .one_of, .{ .array = arr }, null));
    try std.testing.expect(eval_op(null, cell, .any_of, .{ .array = arr }, null));
}
test "file_query: WhereCache hashes large string one_of and falls back on mixed arrays" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var names: std.json.Array = .empty;
    for (0..32) |i| {
        const s = try std.fmt.allocPrint(arena, "Type{d}", .{i});
        try names.append(arena, .{ .string = s });
    }
    var wc: WhereCache = .{};
    try testing.expect(eval_op(arena, .{ .string = "Type0" }, .one_of, .{ .array = names }, &wc));
    try testing.expect(eval_op(arena, .{ .string = "Type31" }, .one_of, .{ .array = names }, &wc));
    try testing.expect(!eval_op(arena, .{ .string = "Type32" }, .one_of, .{ .array = names }, &wc));
    try testing.expect(eval_op(arena, .{ .string = "Type32" }, .not_in, .{ .array = names }, &wc));
    try testing.expectEqual(@as(usize, 1), wc.in_sets.count());

    var mixed: std.json.Array = .empty;
    for (0..10) |i| {
        const s = try std.fmt.allocPrint(arena, "Item{d}", .{i});
        try mixed.append(arena, .{ .string = s });
    }
    try mixed.append(arena, .{ .integer = 42 });
    try testing.expect(eval_op(arena, .{ .string = "42" }, .one_of, .{ .array = mixed }, &wc));
    try testing.expect(eval_op(arena, .{ .string = "Item5" }, .one_of, .{ .array = mixed }, &wc));
    try testing.expect(!eval_op(arena, .{ .string = "99" }, .one_of, .{ .array = mixed }, &wc));
}

test "file_query: _rows_limit decouples Lua rows from compact text cap" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var rows: std.ArrayList(Row) = .empty;
    for (0..80) |i| {
        var r: Row = .empty;
        try r.put(arena, "id", .{ .int = @intCast(i + 1) });
        try rows.append(arena, r);
    }
    const res = try run_pipeline(
        arena,
        rows.items,
        &.{"id"},
        "items",
        1,
        false,
        .{
            .limit = 4096,
            .text_limit = 10,
        },
        .{ .default_limit = 10, .max_limit = 64, .inline_bytes_max = 8192 },
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 80), res.rows.len);
    try testing.expectEqual(@as(usize, 80), res.shown);
    try testing.expectEqual(@as(usize, 10), res.text_shown);
    try testing.expect(!res.truncated);
    try testing.expect(std.mem.find(u8, res.text, "shown: 10 of 80") != null);
}

test "file_query: where.any, match regex, and agg collect_distinct/count_if/first parity" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var rows: std.ArrayList(Row) = .empty;
    const raw = [_]struct { target: []const u8, alias: []const u8, rp: []const u8 }{
        .{ .target = "ymui", .alias = "ymui", .rp = "ui/ymui/root.zig" },
        .{ .target = "titan", .alias = "t", .rp = "ui/ymui/titan/root.zig" },
        .{ .target = "std", .alias = "std", .rp = "" },
    };
    for (raw) |it| {
        var r: Row = .empty;
        try r.put(arena, "target", .{ .string = it.target });
        try r.put(arena, "alias", .{ .string = it.alias });
        try r.put(arena, "resolved_path", .{ .string = it.rp });
        try rows.append(arena, r);
    }

    const where_v = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        \\{"any":[{"resolved_path":{"prefix":"ui/ymui/"}},{"target":{"match":"^ym"}}]}
    ,
        .{},
    );
    const agg_v = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        \\{"n":"count","aliases":"collect_distinct(alias)","ym":"count_if(target == 'ymui')","first_rp":"first(resolved_path)"}
    ,
        .{},
    );
    const res = try run_pipeline(
        arena,
        rows.items,
        &.{ "target", "alias", "resolved_path" },
        "imports",
        3,
        false,
        .{ .where = where_v, .agg = agg_v },
        .{ .default_limit = 64, .max_limit = 256, .inline_bytes_max = 8192 },
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 1), res.rows.len);
    try testing.expectEqual(@as(i64, 2), res.rows[0].get("n").?.int);
    try testing.expectEqual(@as(i64, 1), res.rows[0].get("ym").?.int);
    try testing.expectEqual(@as(usize, 2), res.rows[0].get("aliases").?.list.len);
    try testing.expectEqualStrings("ui/ymui/root.zig", res.rows[0].get("first_rp").?.string);
}
