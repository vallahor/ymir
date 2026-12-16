//! Native Zig Structured Git & Architecture Git Virtual Tables.
//! Provides read-only structured virtual tables (`commits`, `diff`, `hunks`, `blame`, `status`,
//! `branches`, `git_coupled`, `git_churn`, `symbol_history`) for unified `query{}`, reusing
//! `git/run.zig` for bounded direct git execution and `file_query.zig` for `where`/`select`/
//! `group`/`agg`/`order`/`limit`/TOON rendering.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const git_run = @import("../git/run.zig");
const confine = @import("../search/confine.zig");
const file_query = @import("file_query.zig");
const query_next = @import("query_next.zig");
const line_finder = @import("line_finder.zig");

pub const CellValue = file_query.CellValue;
pub const Row = file_query.Row;
pub const Bounds = file_query.Bounds;
pub const QueryResult = file_query.QueryResult;

/// Closed set of structured Git virtual tables.
pub const GitTable = enum {
    commits,
    diff,
    hunks,
    blame,
    status,
    branches,
    git_coupled,
    git_churn,
    symbol_history,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const raw = @typeInfo(GitTable).@"enum".field_names;
        var names: [raw.len][]const u8 = undefined;
        for (raw, 0..) |n, i| names[i] = n;
        const final = names;
        break :blk &final;
    };
};

pub fn is_git_table(name: []const u8) bool {
    return std.meta.stringToEnum(GitTable, name) != null;
}

/// Hard output byte cap for any single git invocation (4 MiB).
pub const OUTPUT_BYTES_MAX: usize = 4 * 1024 * 1024;
const ERROR_BYTES_MAX: usize = 512;
const REF_BYTES_MAX: usize = 256;
const SYMBOL_BYTES_MAX: usize = 256;

const COMMITS_WINDOW_DEFAULT: u32 = 50;
const COMMITS_WINDOW_MAX: u32 = 200;
const ARCH_WINDOW_DEFAULT: u32 = 100;
const ARCH_WINDOW_MAX: u32 = 300;
const COUPLED_COMMIT_FILES_MAX: usize = 50;
const COUPLED_PAIRS_MAX: usize = 10_000;
const HUNK_SNIPPET_LINES_MAX: usize = 16;
const SOURCE_BYTES_MAX: usize = 1024 * 1024;

pub const QueryRequest = struct {
    table: GitTable,
    /// Optional single revision (e.g. "HEAD", "abc1234").
    rev: []const u8 = "",
    /// Optional commit range (e.g. "main..HEAD", "a...b").
    range: []const u8 = "",
    /// Optional base ref (e.g. "main").
    base: []const u8 = "",
    /// Index-only diff (`git diff --cached`) for `diff` and `hunks`.
    staged: bool = false,
    /// Optional repo-relative path (required for `blame` and `symbol_history`).
    path: []const u8 = "",
    /// Optional list of repo-relative paths.
    paths: []const []const u8 = &.{},
    /// Optional symbol name (required for `symbol_history`).
    symbol: []const u8 = "",
    /// Optional 1-based start line for `blame`.
    from_line: ?u32 = null,
    /// Optional 1-based end line for `blame`.
    to_line: ?u32 = null,
    /// Optional commit window override (`commits`, `git_coupled`, `git_churn`, `symbol_history`).
    window: ?u32 = null,
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: ?bool = null,
};

const COMMITS_COLS = [_][]const u8{
    "hash",
    "short_hash",
    "author",
    "email",
    "date",
    "subject",
    "files_count",
    "insertions",
    "deletions",
};
const DIFF_COLS = [_][]const u8{ "path", "status", "add", "del", "old_path" };
const HUNKS_COLS = [_][]const u8{
    "path",
    "old_start",
    "old_lines",
    "new_start",
    "new_lines",
    "header",
    "snippet",
};
const BLAME_COLS = [_][]const u8{
    "path",
    "line",
    "hash",
    "short_hash",
    "author",
    "date",
    "text",
};
const STATUS_COLS = [_][]const u8{
    "path",
    "index_status",
    "worktree_status",
    "code",
    "staged",
    "untracked",
};
const BRANCHES_COLS = [_][]const u8{
    "name",
    "current",
    "hash",
    "short_hash",
    "upstream",
    "subject",
};
const COUPLED_COLS = [_][]const u8{
    "file_a",
    "file_b",
    "co_changes",
    "commits_a",
    "commits_b",
    "coupling",
};
const CHURN_COLS = [_][]const u8{
    "path",
    "commits",
    "add",
    "del",
    "churn",
    "last_commit_at",
};
const SYMBOL_HISTORY_COLS = [_][]const u8{
    "hash",
    "short_hash",
    "author",
    "date",
    "subject",
    "path",
    "snippet",
};

/// The columns of each Git table, for `schema=true`.
pub fn table_columns(table: GitTable) []const []const u8 {
    return switch (table) {
        .commits => &COMMITS_COLS,
        .diff => &DIFF_COLS,
        .hunks => &HUNKS_COLS,
        .blame => &BLAME_COLS,
        .status => &STATUS_COLS,
        .branches => &BRANCHES_COLS,
        .git_coupled => &COUPLED_COLS,
        .git_churn => &CHURN_COLS,
        .symbol_history => &SYMBOL_HISTORY_COLS,
    };
}
/// Executes a structured Git virtual table query from a JSON request object.
pub fn execute_json(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    request: JsonValue,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (request != .object) {
        return file_query.fail_result(
            "Error: git_query: request must be a JSON object.\n" ++
                "Next step: pass an object with \"from\" set to a git table name.",
        );
    }
    const obj = request.object;
    const table = blk: {
        if (obj.get("from")) |from_val| if (from_val == .string) {
            if (std.meta.stringToEnum(GitTable, from_val.string)) |known| break :blk known;
        };
        return file_query.fail_result(try query_next.unknown_source_error(
            arena,
            "git_query",
            obj,
            GitTable.ALL_NAMES,
            "commits",
        ));
    };

    const req: QueryRequest = .{
        .table = table,
        .rev = json_string(obj.get("rev")),
        .range = json_string(obj.get("range")),
        .base = json_string(obj.get("base")),
        .staged = if (obj.get("staged")) |v| (v == .bool and v.bool) else false,
        .path = json_string(obj.get("path")),
        .paths = try file_query.parse_string_array(arena, obj.get("paths")),
        .symbol = json_string(obj.get("symbol")),
        .from_line = json_u32(obj.get("from_line")),
        .to_line = json_u32(obj.get("to_line")),
        .window = json_u32(obj.get("window")),
        .where = obj.get("where"),
        .select = try file_query.parse_string_array(arena, obj.get("select")),
        .group = try file_query.parse_string_array(arena, obj.get("group")),
        .agg = obj.get("agg"),
        .order = try file_query.parse_string_array(arena, obj.get("order")),
        .limit = json_u32(obj.get("limit")),
        .offset = json_u32(obj.get("offset")) orelse 0,
        .grouped_output = if (obj.get("grouped")) |v|
            (if (v == .bool) v.bool else null)
        else
            null,
    };
    return execute(io, arena, env, repo_dir, req, bounds);
}

/// Executes a typed structured Git virtual table query.
pub fn execute(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (repo_dir.len == 0) {
        return file_query.fail_result(
            "Error: git_query: empty repository directory.\n" ++
                "Next step: pass a valid git repository path.",
        );
    }

    if (try validate_ref(arena, "rev", req.rev)) |err_msg| {
        return file_query.fail_result(err_msg);
    }
    if (try validate_ref(arena, "range", req.range)) |err_msg| {
        return file_query.fail_result(err_msg);
    }
    if (try validate_ref(arena, "base", req.base)) |err_msg| {
        return file_query.fail_result(err_msg);
    }
    if (req.staged) {
        if (req.table != .diff and req.table != .hunks) {
            return file_query.fail_result(
                "Error: git_query: \"staged\" is supported only for \"diff\" and \"hunks\".\n" ++
                    "Next step: query{from=\"diff\", staged=true} or " ++
                    "query{from=\"hunks\", staged=true}",
            );
        }
        if (req.rev.len > 0 or req.range.len > 0 or req.base.len > 0) {
            return file_query.fail_result(
                "Error: git_query: \"staged\" cannot be combined with " ++
                    "\"rev\", \"range\", or \"base\".\n" ++
                    "Next step: query{from=\"diff\", staged=true}",
            );
        }
    }

    const validated_paths = try validate_path_filters(arena, req.path, req.paths);
    if (validated_paths.error_text.len > 0) {
        return file_query.fail_result(validated_paths.error_text);
    }

    return switch (req.table) {
        .commits => exec_commits(io, arena, env, repo_dir, req, validated_paths.paths, bounds),
        .diff => exec_diff(io, arena, env, repo_dir, req, validated_paths.paths, bounds),
        .hunks => exec_hunks(io, arena, env, repo_dir, req, validated_paths.paths, bounds),
        .blame => exec_blame(io, arena, env, repo_dir, req, bounds),
        .status => exec_status(io, arena, env, repo_dir, req, validated_paths.paths, bounds),
        .branches => exec_branches(io, arena, env, repo_dir, req, bounds),
        .git_coupled => exec_git_coupled(
            io,
            arena,
            env,
            repo_dir,
            req,
            validated_paths.paths,
            bounds,
        ),
        .git_churn => exec_git_churn(
            io,
            arena,
            env,
            repo_dir,
            req,
            validated_paths.paths,
            bounds,
        ),
        .symbol_history => exec_symbol_history(io, arena, env, repo_dir, req, bounds),
    };
}

// ============================================================================
// Table Executors
// ============================================================================

fn exec_commits(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    paths: []const []const u8,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    // A filter with no window reads the widest window: over the 50 newest commits it misses
    // an older match with no sign.
    const window_default = if (req.where == null) COMMITS_WINDOW_DEFAULT else COMMITS_WINDOW_MAX;
    const window = clamp_window(req.window, window_default, COMMITS_WINDOW_MAX);
    const rev_spec = try build_log_rev_spec(arena, req);

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{
        "log",
        "--no-decorate",
        "--no-show-signature",
        "--numstat",
        "--format=%x1e%H%x1f%h%x1f%an%x1f%ae%x1f%at%x1f%s",
        "-n",
        // One commit past the window shows that the history has older commits.
        try std.fmt.allocPrint(arena, "{d}", .{window + 1}),
    });
    if (rev_spec.len > 0) try args.append(arena, rev_spec);
    try append_pathspecs(arena, &args, paths);

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "log", args.items, res.code);
    }

    var rows: std.ArrayList(Row) = .empty;
    var truncated = res.truncated;
    var row_source: file_query.RowSource = .not_files;
    var records = std.mem.splitScalar(u8, res.output, 0x1e);
    while (records.next()) |rec| {
        if (rec.len == 0) continue;
        if (rows.items.len >= bounds.rows_max) {
            truncated = true;
            break;
        }
        var lines = std.mem.splitScalar(u8, rec, '\n');
        const header = std.mem.trimEnd(u8, lines.next() orelse continue, "\r");
        if (header.len == 0) continue;
        if (rows.items.len == window) {
            row_source = .{ .commit_window = .{ .read = window, .max = COMMITS_WINDOW_MAX } };
            break;
        }

        var fields = std.mem.splitScalar(u8, header, 0x1f);
        const hash = fields.next() orelse continue;
        const short_hash = fields.next() orelse "";
        const author = fields.next() orelse "";
        const email = fields.next() orelse "";
        const date_str = fields.next() orelse "0";
        const subject = fields.rest();
        const date = std.fmt.parseInt(i64, date_str, 10) catch 0;

        var files_count: i64 = 0;
        var insertions: i64 = 0;
        var deletions: i64 = 0;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            const parsed = parse_numstat_line(line) orelse continue;
            files_count += 1;
            insertions += parsed.add;
            deletions += parsed.del;
        }

        var row: Row = .empty;
        try row.put(arena, "hash", .{ .string = hash });
        try row.put(arena, "short_hash", .{ .string = short_hash });
        try row.put(arena, "author", .{ .string = author });
        try row.put(arena, "email", .{ .string = email });
        try row.put(arena, "date", .{ .int = date });
        try row.put(arena, "subject", .{ .string = subject });
        try row.put(arena, "files_count", .{ .int = files_count });
        try row.put(arena, "insertions", .{ .int = insertions });
        try row.put(arena, "deletions", .{ .int = deletions });
        try rows.append(arena, row);
    }

    return finish_rows(
        arena,
        rows.items,
        &COMMITS_COLS,
        "commits",
        truncated,
        row_source,
        req,
        bounds,
    );
}

const DiffEntry = struct {
    path: []const u8,
    status: []const u8 = "M",
    add: i64 = 0,
    del: i64 = 0,
    old_path: []const u8 = "",
};

fn exec_diff(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    paths: []const []const u8,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    var ns_args: std.ArrayList([]const u8) = .empty;
    var num_args: std.ArrayList([]const u8) = .empty;
    try build_diff_args(arena, &ns_args, req, "--name-status", paths);
    try build_diff_args(arena, &num_args, req, "--numstat", paths);

    var ns_handle = try git_run.start(arena, io, env, repo_dir, ns_args.items);
    errdefer if (ns_handle.child) |*c| c.kill(io);
    var num_handle = try git_run.start(arena, io, env, repo_dir, num_args.items);
    errdefer if (num_handle.child) |*c| c.kill(io);
    const ns_res = try git_run.wait(arena, io, &ns_handle, OUTPUT_BYTES_MAX);
    const num_res = try git_run.wait(arena, io, &num_handle, OUTPUT_BYTES_MAX);

    if (!ns_res.success and !ns_res.truncated) {
        return git_failure(arena, io, env, repo_dir, "diff", ns_args.items, ns_res.code);
    }
    if (!num_res.success and !num_res.truncated) {
        return git_failure(arena, io, env, repo_dir, "diff", num_args.items, num_res.code);
    }

    var entries: std.ArrayList(DiffEntry) = .empty;
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    var truncated = ns_res.truncated or num_res.truncated;

    // Parse `--name-status -z`: <status>\0<path>\0 or R<n>\0<old>\0<new>\0
    var ns_it = std.mem.splitScalar(u8, ns_res.output, 0);
    while (ns_it.next()) |code| {
        if (code.len == 0) continue;
        if (entries.items.len >= bounds.rows_max) {
            truncated = true;
            break;
        }
        const status_char = code[0..1];
        if (code[0] == 'R' or code[0] == 'C') {
            const old_path = ns_it.next() orelse break;
            const new_path = ns_it.next() orelse break;
            const idx = entries.items.len;
            try entries.append(arena, .{
                .path = new_path,
                .status = status_char,
                .old_path = old_path,
            });
            try by_path.put(arena, new_path, idx);
        } else {
            const path = ns_it.next() orelse break;
            const idx = entries.items.len;
            try entries.append(arena, .{
                .path = path,
                .status = status_char,
            });
            try by_path.put(arena, path, idx);
        }
    }

    // Parse `--numstat -z`:
    //   normal: <add>\t<del>\t<path>\0
    //   rename: <add>\t<del>\t\0<old_path>\0<new_path>\0
    var num_it = std.mem.splitScalar(u8, num_res.output, 0);
    while (num_it.next()) |rec| {
        if (rec.len == 0) continue;
        const tab1 = std.mem.findScalar(u8, rec, '\t') orelse continue;
        const rest1 = rec[tab1 + 1 ..];
        const tab2 = std.mem.findScalar(u8, rest1, '\t') orelse continue;
        const add = parse_stat_num(rec[0..tab1]);
        const del = parse_stat_num(rest1[0..tab2]);
        const tail = rest1[tab2 + 1 ..];

        const path: []const u8 = if (tail.len == 0) blk: {
            _ = num_it.next() orelse break;
            break :blk num_it.next() orelse break;
        } else tail;

        if (by_path.get(path)) |idx| {
            entries.items[idx].add = add;
            entries.items[idx].del = del;
        } else if (entries.items.len < bounds.rows_max) {
            const idx = entries.items.len;
            try entries.append(arena, .{
                .path = path,
                .status = "M",
                .add = add,
                .del = del,
            });
            try by_path.put(arena, path, idx);
        }
    }

    var rows: std.ArrayList(Row) = .empty;
    for (entries.items) |entry| {
        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = entry.path });
        try row.put(arena, "status", .{ .string = entry.status });
        try row.put(arena, "add", .{ .int = entry.add });
        try row.put(arena, "del", .{ .int = entry.del });
        try row.put(arena, "old_path", .{ .string = entry.old_path });
        try rows.append(arena, row);
    }

    return finish_pipeline(arena, rows.items, &DIFF_COLS, "diff", truncated, req, bounds);
}

fn exec_hunks(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    paths: []const []const u8,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    var args: std.ArrayList([]const u8) = .empty;
    if (req.rev.len > 0) {
        try args.appendSlice(arena, &.{
            "show",
            "--format=",
            "--no-color",
            "--no-ext-diff",
            "--no-textconv",
            "--src-prefix=a/",
            "--dst-prefix=b/",
            "-U3",
            req.rev,
        });
    } else {
        try args.appendSlice(arena, &.{
            "diff",
            "--no-color",
            "--no-ext-diff",
            "--no-textconv",
            "--src-prefix=a/",
            "--dst-prefix=b/",
            "-U3",
        });
        if (req.staged) {
            try args.append(arena, "--cached");
        } else if (req.range.len > 0) {
            try args.append(arena, req.range);
        } else if (req.base.len > 0) {
            try args.append(arena, req.base);
        } else {
            try args.append(arena, "HEAD");
        }
    }
    try append_pathspecs(arena, &args, paths);

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "diff", args.items, res.code);
    }

    var rows: std.ArrayList(Row) = .empty;
    var truncated = res.truncated;
    var current_path: []const u8 = "";
    var fallback_old_path: []const u8 = "";

    var in_hunk = false;
    var h_old_start: i64 = 0;
    var h_old_lines: i64 = 0;
    var h_new_start: i64 = 0;
    var h_new_lines: i64 = 0;
    var h_header: []const u8 = "";
    var snippet: std.ArrayList(u8) = .empty;
    var snippet_lines: usize = 0;
    var snippet_capped = false;

    var lines = std.mem.splitScalar(u8, res.output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (in_hunk) {
                try flush_hunk(
                    arena,
                    &rows,
                    current_path,
                    h_old_start,
                    h_old_lines,
                    h_new_start,
                    h_new_lines,
                    h_header,
                    snippet.items,
                    snippet_capped,
                );
                in_hunk = false;
                if (rows.items.len >= bounds.rows_max) {
                    truncated = true;
                    break;
                }
            }
            current_path = parse_diff_git_path(line);
            fallback_old_path = "";
            continue;
        }
        if (!in_hunk) {
            if (std.mem.startsWith(u8, line, "--- a/")) {
                fallback_old_path = line["--- a/".len..];
                continue;
            }
            if (std.mem.startsWith(u8, line, "+++ ")) {
                if (std.mem.startsWith(u8, line, "+++ b/")) {
                    current_path = line["+++ b/".len..];
                } else if (std.mem.eql(u8, line, "+++ /dev/null") and fallback_old_path.len > 0) {
                    current_path = fallback_old_path;
                }
                continue;
            }
        }
        if (std.mem.startsWith(u8, line, "@@ ")) {
            if (in_hunk) {
                try flush_hunk(
                    arena,
                    &rows,
                    current_path,
                    h_old_start,
                    h_old_lines,
                    h_new_start,
                    h_new_lines,
                    h_header,
                    snippet.items,
                    snippet_capped,
                );
                if (rows.items.len >= bounds.rows_max) {
                    truncated = true;
                    in_hunk = false;
                    break;
                }
            }
            if (parse_hunk_header(line)) |hdr| {
                in_hunk = true;
                h_old_start = hdr.old_start;
                h_old_lines = hdr.old_lines;
                h_new_start = hdr.new_start;
                h_new_lines = hdr.new_lines;
                h_header = hdr.header;
                snippet.clearRetainingCapacity();
                snippet_lines = 0;
                snippet_capped = false;
            } else {
                in_hunk = false;
            }
            continue;
        }
        if (in_hunk and line.len > 0 and (line[0] == ' ' or line[0] == '+' or line[0] == '-')) {
            try append_snippet_line(
                arena,
                &snippet,
                &snippet_lines,
                &snippet_capped,
                line,
                bounds.effective_body_bytes(),
            );
        }
    }

    if (in_hunk and rows.items.len < bounds.rows_max) {
        try flush_hunk(
            arena,
            &rows,
            current_path,
            h_old_start,
            h_old_lines,
            h_new_start,
            h_new_lines,
            h_header,
            snippet.items,
            snippet_capped,
        );
    }

    return finish_pipeline(arena, rows.items, &HUNKS_COLS, "hunks", truncated, req, bounds);
}

fn exec_blame(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const clean_path = try require_single_path(
        arena,
        req.path,
        "Error: git_query: \"blame\" requires a repo-relative \"path\".\n" ++
            "Next step: retry with path=\"src/file.zig\" (and optional from_line / to_line).",
    );
    if (clean_path.error_text.len > 0) return file_query.fail_result(clean_path.error_text);

    if (req.to_line) |to_l| {
        if (to_l == 0) {
            return file_query.fail_result(
                "Error: git_query: \"to_line\" must be >= 1.\n" ++
                    "Next step: pass a 1-based line number.",
            );
        }
    }
    if (req.from_line) |from_l| {
        if (from_l == 0) {
            return file_query.fail_result(
                "Error: git_query: \"from_line\" must be >= 1.\n" ++
                    "Next step: pass a 1-based line number.",
            );
        }
        if (req.to_line) |to_l| {
            if (to_l < from_l) {
                return file_query.fail_result(
                    "Error: git_query: \"to_line\" must be >= \"from_line\".\n" ++
                        "Next step: pass a valid line range such as from_line=1, to_line=50.",
                );
            }
        }
    }

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "blame", "--porcelain" });
    if (req.from_line != null or req.to_line != null) {
        const start_l: u32 = req.from_line orelse 1;
        const range_str = if (req.to_line) |end_l|
            try std.fmt.allocPrint(arena, "{d},{d}", .{ start_l, end_l })
        else
            try std.fmt.allocPrint(arena, "{d},+{d}", .{ start_l, bounds.max_limit });
        try args.appendSlice(arena, &.{ "-L", range_str });
    }
    if (req.rev.len > 0) try args.append(arena, req.rev);
    try args.appendSlice(arena, &.{ "--", clean_path.path });

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "blame", args.items, res.code);
    }

    const CommitMeta = struct {
        author: []const u8 = "",
        date: i64 = 0,
    };
    var meta_by_hash: std.StringHashMapUnmanaged(CommitMeta) = .empty;
    var rows: std.ArrayList(Row) = .empty;
    var truncated = res.truncated;

    var cur_hash: []const u8 = "";
    var cur_line: i64 = 0;
    var cur_author: []const u8 = "";
    var cur_date: i64 = 0;
    var have_header = false;

    var lines = std.mem.splitScalar(u8, res.output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;

        if (!have_header) {
            // <40-hex-hash> <orig_line> <final_line> [<group_lines>]
            var parts = std.mem.splitScalar(u8, line, ' ');
            const hash = parts.next() orelse continue;
            _ = parts.next() orelse continue;
            const final_str = parts.next() orelse continue;
            if (hash.len < 7) continue;
            cur_hash = hash;
            cur_line = std.fmt.parseInt(i64, final_str, 10) catch 0;
            if (meta_by_hash.get(hash)) |m| {
                cur_author = m.author;
                cur_date = m.date;
            } else {
                cur_author = "";
                cur_date = 0;
            }
            have_header = true;
            continue;
        }

        if (line[0] == '\t') {
            if (rows.items.len >= bounds.rows_max) {
                truncated = true;
                break;
            }
            try meta_by_hash.put(arena, cur_hash, .{
                .author = cur_author,
                .date = cur_date,
            });
            const short_len = @min(cur_hash.len, 9);
            var row: Row = .empty;
            try row.put(arena, "path", .{ .string = clean_path.path });
            try row.put(arena, "line", .{ .int = cur_line });
            try row.put(arena, "hash", .{ .string = cur_hash });
            try row.put(arena, "short_hash", .{ .string = cur_hash[0..short_len] });
            try row.put(arena, "author", .{ .string = cur_author });
            try row.put(arena, "date", .{ .int = cur_date });
            try row.put(arena, "text", .{ .string = line[1..] });
            try rows.append(arena, row);
            have_header = false;
            continue;
        }

        if (std.mem.startsWith(u8, line, "author ")) {
            cur_author = line["author ".len..];
        } else if (std.mem.startsWith(u8, line, "author-time ")) {
            cur_date = std.fmt.parseInt(i64, line["author-time ".len..], 10) catch 0;
        }
    }

    return finish_pipeline(arena, rows.items, &BLAME_COLS, "blame", truncated, req, bounds);
}

fn exec_status(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    paths: []const []const u8,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{ "status", "--porcelain=v1", "-z", "-uall" });
    try append_pathspecs(arena, &args, paths);

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "status", args.items, res.code);
    }

    var rows: std.ArrayList(Row) = .empty;
    var truncated = res.truncated;
    var it = std.mem.splitScalar(u8, res.output, 0);
    while (it.next()) |entry| {
        if (entry.len < 4) continue;
        if (rows.items.len >= bounds.rows_max) {
            truncated = true;
            break;
        }
        const x = entry[0];
        const y = entry[1];
        const path = entry[3..];
        // Rename/copy in porcelain -z is followed by the original path NUL-terminated.
        if (x == 'R' or x == 'C') {
            _ = it.next();
        }
        const untracked = x == '?' and y == '?';
        const staged = x != ' ' and x != '?' and x != '!';

        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = path });
        try row.put(arena, "index_status", .{ .string = entry[0..1] });
        try row.put(arena, "worktree_status", .{ .string = entry[1..2] });
        try row.put(arena, "code", .{ .string = entry[0..2] });
        try row.put(arena, "staged", .{ .boolean = staged });
        try row.put(arena, "untracked", .{ .boolean = untracked });
        try rows.append(arena, row);
    }

    return finish_pipeline(arena, rows.items, &STATUS_COLS, "status", truncated, req, bounds);
}

fn exec_branches(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const args = [_][]const u8{
        "for-each-ref",
        "--format=%(HEAD)%1f%(refname:short)%1f%(objectname)%1f%(objectname:short)" ++
            "%1f%(upstream:short)%1f%(subject)",
        "refs/heads",
        "refs/remotes",
    };

    const res = try git_run.run(arena, io, env, repo_dir, &args, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "for-each-ref", &args, res.code);
    }

    var rows: std.ArrayList(Row) = .empty;
    var truncated = res.truncated;
    var lines = std.mem.splitScalar(u8, res.output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (line.len == 0) continue;
        if (rows.items.len >= bounds.rows_max) {
            truncated = true;
            break;
        }
        var fields = std.mem.splitScalar(u8, line, 0x1f);
        const head_mark = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        const hash = fields.next() orelse "";
        const short_hash = fields.next() orelse "";
        const upstream = fields.next() orelse "";
        const subject = fields.rest();

        var row: Row = .empty;
        try row.put(arena, "name", .{ .string = name });
        try row.put(arena, "current", .{ .boolean = std.mem.eql(u8, head_mark, "*") });
        try row.put(arena, "hash", .{ .string = hash });
        try row.put(arena, "short_hash", .{ .string = short_hash });
        try row.put(arena, "upstream", .{ .string = upstream });
        try row.put(arena, "subject", .{ .string = subject });
        try rows.append(arena, row);
    }

    return finish_pipeline(arena, rows.items, &BRANCHES_COLS, "branches", truncated, req, bounds);
}

const CoupledEntry = struct {
    file_a: []const u8,
    file_b: []const u8,
    co_changes: i64,
    commits_a: i64,
    commits_b: i64,
    coupling: f64,
};

fn exec_git_coupled(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    focus_paths: []const []const u8,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const window = clamp_window(req.window, ARCH_WINDOW_DEFAULT, ARCH_WINDOW_MAX);
    const rev_spec = try build_log_rev_spec(arena, req);

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{
        "log",
        "--no-merges",
        "--no-decorate",
        "--no-show-signature",
        "--name-only",
        "--format=%x1e%H",
        "-n",
        try std.fmt.allocPrint(arena, "{d}", .{window}),
    });
    if (rev_spec.len > 0) try args.append(arena, rev_spec);
    try args.append(arena, "--");

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "log", args.items, res.code);
    }

    var file_commits: std.StringHashMapUnmanaged(i64) = .empty;
    var pair_counts: std.StringHashMapUnmanaged(i64) = .empty;
    var pair_keys: std.ArrayList(struct { a: []const u8, b: []const u8, key: []const u8 }) = .empty;
    var truncated = res.truncated;

    var commit_files: std.ArrayList([]const u8) = .empty;
    var commit_seen: std.StringHashMapUnmanaged(void) = .empty;

    var records = std.mem.splitScalar(u8, res.output, 0x1e);
    while (records.next()) |rec| {
        if (rec.len == 0) continue;
        commit_files.clearRetainingCapacity();
        commit_seen.clearRetainingCapacity();

        var lines = std.mem.splitScalar(u8, rec, '\n');
        _ = lines.next() orelse continue; // commit hash line
        while (lines.next()) |raw_line| {
            const path = std.mem.trimEnd(u8, raw_line, "\r");
            if (path.len == 0) continue;
            const gop = try commit_seen.getOrPut(arena, path);
            if (!gop.found_existing) {
                try commit_files.append(arena, path);
            }
        }

        // Skip single-file commits (no pair) and giant commits (> 50 files) to avoid noise.
        if (commit_files.items.len == 0 or commit_files.items.len > COUPLED_COMMIT_FILES_MAX) {
            continue;
        }
        for (commit_files.items) |f| {
            const gop = try file_commits.getOrPut(arena, f);
            if (!gop.found_existing) gop.value_ptr.* = 0;
            gop.value_ptr.* += 1;
        }
        if (commit_files.items.len < 2) continue;

        std.mem.sort([]const u8, commit_files.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.less);

        for (commit_files.items, 0..) |a, i| {
            for (commit_files.items[i + 1 ..]) |b| {
                if (focus_paths.len > 0 and
                    !matches_any_focus(a, focus_paths) and
                    !matches_any_focus(b, focus_paths))
                {
                    continue;
                }
                const key = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ a, b });
                if (pair_counts.getPtr(key)) |count| {
                    count.* += 1;
                    continue;
                }
                if (pair_keys.items.len >= COUPLED_PAIRS_MAX) {
                    truncated = true;
                    continue;
                }
                try pair_counts.put(arena, key, 1);
                try pair_keys.append(arena, .{ .a = a, .b = b, .key = key });
            }
        }
    }

    var entries: std.ArrayList(CoupledEntry) = .empty;
    for (pair_keys.items) |pk| {
        const co = pair_counts.get(pk.key) orelse continue;
        const ca = file_commits.get(pk.a) orelse co;
        const cb = file_commits.get(pk.b) orelse co;
        const denom: f64 = @floatFromInt(@max(@min(ca, cb), 1));
        const coupling = @as(f64, @floatFromInt(co)) / denom;
        try entries.append(arena, .{
            .file_a = pk.a,
            .file_b = pk.b,
            .co_changes = co,
            .commits_a = ca,
            .commits_b = cb,
            .coupling = coupling,
        });
    }

    std.mem.sort(CoupledEntry, entries.items, {}, struct {
        fn less(_: void, lhs: CoupledEntry, rhs: CoupledEntry) bool {
            if (lhs.co_changes != rhs.co_changes) return lhs.co_changes > rhs.co_changes;
            if (lhs.coupling != rhs.coupling) return lhs.coupling > rhs.coupling;
            const oa = std.mem.order(u8, lhs.file_a, rhs.file_a);
            if (oa != .eq) return oa == .lt;
            return std.mem.order(u8, lhs.file_b, rhs.file_b) == .lt;
        }
    }.less);

    var rows: std.ArrayList(Row) = .empty;
    for (entries.items) |e| {
        if (rows.items.len >= bounds.rows_max) {
            truncated = true;
            break;
        }
        var row: Row = .empty;
        try row.put(arena, "file_a", .{ .string = e.file_a });
        try row.put(arena, "file_b", .{ .string = e.file_b });
        try row.put(arena, "co_changes", .{ .int = e.co_changes });
        try row.put(arena, "commits_a", .{ .int = e.commits_a });
        try row.put(arena, "commits_b", .{ .int = e.commits_b });
        try row.put(arena, "coupling", .{ .float = e.coupling });
        try rows.append(arena, row);
    }

    return finish_pipeline(arena, rows.items, &COUPLED_COLS, "git_coupled", truncated, req, bounds);
}

const ChurnStats = struct {
    path: []const u8,
    commits: i64 = 0,
    add: i64 = 0,
    del: i64 = 0,
    last_commit_at: i64 = 0,
};

fn exec_git_churn(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    paths: []const []const u8,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const window = clamp_window(req.window, ARCH_WINDOW_DEFAULT, ARCH_WINDOW_MAX);
    const rev_spec = try build_log_rev_spec(arena, req);

    var args: std.ArrayList([]const u8) = .empty;
    try args.appendSlice(arena, &.{
        "log",
        "--no-decorate",
        "--no-show-signature",
        "--no-renames",
        "--numstat",
        "--format=%x1e%at",
        "-n",
        try std.fmt.allocPrint(arena, "{d}", .{window}),
    });
    if (rev_spec.len > 0) try args.append(arena, rev_spec);
    try append_pathspecs(arena, &args, paths);

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "log", args.items, res.code);
    }

    var stats: std.ArrayList(ChurnStats) = .empty;
    var by_path: std.StringHashMapUnmanaged(usize) = .empty;
    var seen_in_commit: std.StringHashMapUnmanaged(void) = .empty;
    var truncated = res.truncated;

    var records = std.mem.splitScalar(u8, res.output, 0x1e);
    while (records.next()) |rec| {
        if (rec.len == 0) continue;
        seen_in_commit.clearRetainingCapacity();

        var lines = std.mem.splitScalar(u8, rec, '\n');
        const ts_line = std.mem.trimEnd(u8, lines.next() orelse continue, "\r");
        const commit_ts = std.fmt.parseInt(i64, ts_line, 10) catch 0;

        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            const parsed = parse_numstat_line(line) orelse continue;
            const idx = if (by_path.get(parsed.path)) |existing| existing else blk: {
                if (stats.items.len >= bounds.rows_max) {
                    truncated = true;
                    continue;
                }
                const new_idx = stats.items.len;
                try stats.append(arena, .{ .path = parsed.path });
                try by_path.put(arena, parsed.path, new_idx);
                break :blk new_idx;
            };
            const seen_gop = try seen_in_commit.getOrPut(arena, parsed.path);
            if (!seen_gop.found_existing) {
                stats.items[idx].commits += 1;
            }
            stats.items[idx].add += parsed.add;
            stats.items[idx].del += parsed.del;
            if (commit_ts > stats.items[idx].last_commit_at) {
                stats.items[idx].last_commit_at = commit_ts;
            }
        }
    }

    std.mem.sort(ChurnStats, stats.items, {}, struct {
        fn less(_: void, a: ChurnStats, b: ChurnStats) bool {
            const ca = a.add + a.del;
            const cb = b.add + b.del;
            if (ca != cb) return ca > cb;
            if (a.commits != b.commits) return a.commits > b.commits;
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.less);

    var rows: std.ArrayList(Row) = .empty;
    for (stats.items) |s| {
        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = s.path });
        try row.put(arena, "commits", .{ .int = s.commits });
        try row.put(arena, "add", .{ .int = s.add });
        try row.put(arena, "del", .{ .int = s.del });
        try row.put(arena, "churn", .{ .int = s.add + s.del });
        try row.put(arena, "last_commit_at", .{ .int = s.last_commit_at });
        try rows.append(arena, row);
    }

    return finish_pipeline(arena, rows.items, &CHURN_COLS, "git_churn", truncated, req, bounds);
}

fn exec_symbol_history(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const clean_path = try require_single_path(
        arena,
        req.path,
        "Error: git_query: \"symbol_history\" requires both \"path\" and \"symbol\".\n" ++
            "Next step: retry with path=\"src/file.zig\" and symbol=\"my_fn\".",
    );
    if (clean_path.error_text.len > 0) return file_query.fail_result(clean_path.error_text);

    if (req.symbol.len == 0 or req.symbol.len > SYMBOL_BYTES_MAX or
        std.mem.findAny(u8, req.symbol, "\x00\r\n") != null)
    {
        return file_query.fail_result(
            "Error: git_query: \"symbol_history\" requires a valid \"symbol\" name.\n" ++
                "Next step: retry with path=\"src/file.zig\" and symbol=\"my_fn\".",
        );
    }

    const window = clamp_window(req.window, COMMITS_WINDOW_DEFAULT, COMMITS_WINDOW_MAX);
    const rev = if (req.rev.len > 0) req.rev else "HEAD";
    const count_arg = try std.fmt.allocPrint(arena, "{d}", .{window});

    // Try locating the symbol's definition line span at `rev` for `git log -L`.
    const line_span = try locate_symbol_span(
        io,
        arena,
        env,
        repo_dir,
        rev,
        clean_path.path,
        req.symbol,
    );

    var args: std.ArrayList([]const u8) = .empty;
    if (line_span) |span| {
        const range_arg = try std.fmt.allocPrint(
            arena,
            "{d},{d}:{s}",
            .{ span.first, span.last, clean_path.path },
        );
        try args.appendSlice(arena, &.{
            "log",
            "--no-decorate",
            "--no-show-signature",
            "--no-ext-diff",
            "--no-textconv",
            "--format=%x1e%H%x1f%h%x1f%an%x1f%at%x1f%s",
            "-n",
            count_arg,
            "-L",
            range_arg,
            rev,
        });
    } else {
        // Fallback to pickaxe `-S` so deleted/renamed or non-decl symbols still return history.
        try args.appendSlice(arena, &.{
            "log",
            "--no-decorate",
            "--no-show-signature",
            "--no-ext-diff",
            "--no-textconv",
            "-p",
            "-S",
            req.symbol,
            "--format=%x1e%H%x1f%h%x1f%an%x1f%at%x1f%s",
            "-n",
            count_arg,
            rev,
            "--",
            clean_path.path,
        });
    }

    const res = try git_run.run(arena, io, env, repo_dir, args.items, OUTPUT_BYTES_MAX);
    if (!res.success and !res.truncated) {
        return git_failure(arena, io, env, repo_dir, "log", args.items, res.code);
    }

    var rows: std.ArrayList(Row) = .empty;
    var truncated = res.truncated;
    var records = std.mem.splitScalar(u8, res.output, 0x1e);
    while (records.next()) |rec| {
        if (rec.len == 0) continue;
        if (rows.items.len >= bounds.rows_max) {
            truncated = true;
            break;
        }
        var lines = std.mem.splitScalar(u8, rec, '\n');
        const header = std.mem.trimEnd(u8, lines.next() orelse continue, "\r");
        if (header.len == 0) continue;

        var fields = std.mem.splitScalar(u8, header, 0x1f);
        const hash = fields.next() orelse continue;
        const short_hash = fields.next() orelse "";
        const author = fields.next() orelse "";
        const date_str = fields.next() orelse "0";
        const subject = fields.rest();
        const date = std.fmt.parseInt(i64, date_str, 10) catch 0;

        var snippet: std.ArrayList(u8) = .empty;
        var snippet_lines: usize = 0;
        var snippet_capped = false;
        while (lines.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            if (std.mem.startsWith(u8, line, "+++ ") or std.mem.startsWith(u8, line, "--- ")) {
                continue;
            }
            if (std.mem.startsWith(u8, line, "@@ ") or line[0] == '+' or line[0] == '-') {
                try append_snippet_line(
                    arena,
                    &snippet,
                    &snippet_lines,
                    &snippet_capped,
                    line,
                    bounds.effective_body_bytes(),
                );
            }
        }
        if (snippet_capped) try snippet.appendSlice(arena, "...");

        var row: Row = .empty;
        try row.put(arena, "hash", .{ .string = hash });
        try row.put(arena, "short_hash", .{ .string = short_hash });
        try row.put(arena, "author", .{ .string = author });
        try row.put(arena, "date", .{ .int = date });
        try row.put(arena, "subject", .{ .string = subject });
        try row.put(arena, "path", .{ .string = clean_path.path });
        try row.put(arena, "snippet", .{ .string = try arena.dupe(u8, snippet.items) });
        try rows.append(arena, row);
    }

    return finish_pipeline(
        arena,
        rows.items,
        &SYMBOL_HISTORY_COLS,
        "symbol_history",
        truncated,
        req,
        bounds,
    );
}

// ============================================================================
// Validation & Parsing Helpers
// ============================================================================

fn json_string(val: ?JsonValue) []const u8 {
    const v = val orelse return "";
    return if (v == .string) v.string else "";
}

fn json_u32(val: ?JsonValue) ?u32 {
    const v = val orelse return null;
    return switch (v) {
        .integer => |i| if (i >= 0) @intCast(@min(i, std.math.maxInt(u32))) else 0,
        else => null,
    };
}

fn clamp_window(requested: ?u32, default_val: u32, max_val: u32) u32 {
    const raw = requested orelse default_val;
    return std.math.clamp(raw, 1, max_val);
}

fn validate_ref(
    arena: Allocator,
    field: []const u8,
    ref: []const u8,
) Allocator.Error!?[]const u8 {
    if (ref.len == 0) return null;
    if (ref.len > REF_BYTES_MAX or ref[0] == '-') {
        return try std.fmt.allocPrint(
            arena,
            "Error: git_query: invalid \"{s}\" value \"{s}\" " ++
                "(must not start with '-' or exceed {d} bytes).\n" ++
                "Next step: pass a valid branch, tag, commit hash, or range like \"main..HEAD\".",
            .{ field, ref, REF_BYTES_MAX },
        );
    }
    for (ref) |c| {
        if (c <= 0x20 or c == 0x7f) {
            return try std.fmt.allocPrint(
                arena,
                "Error: git_query: invalid \"{s}\" value \"{s}\" " ++
                    "(contains whitespace or control characters).\n" ++
                    "Next step: pass a clean git ref without spaces or control bytes.",
                .{ field, ref },
            );
        }
    }
    return null;
}

const ValidatedPaths = struct {
    paths: []const []const u8 = &.{},
    error_text: []const u8 = "",
};

fn validate_path_filters(
    arena: Allocator,
    single: []const u8,
    many: []const []const u8,
) Allocator.Error!ValidatedPaths {
    var out: std.ArrayList([]const u8) = .empty;
    if (single.len > 0 and !std.mem.eql(u8, single, ".")) {
        const clean = try clean_repo_path(arena, single);
        if (clean.error_text.len > 0) return .{ .error_text = clean.error_text };
        if (clean.path.len > 0) try out.append(arena, clean.path);
    }
    for (many) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".")) continue;
        const clean = try clean_repo_path(arena, p);
        if (clean.error_text.len > 0) return .{ .error_text = clean.error_text };
        if (clean.path.len > 0) try out.append(arena, clean.path);
    }
    return .{ .paths = out.items };
}

const CleanPath = struct {
    path: []const u8 = "",
    error_text: []const u8 = "",
};

fn clean_repo_path(arena: Allocator, raw: []const u8) Allocator.Error!CleanPath {
    var parts_buf: [confine.PARTS_MAX][]const u8 = undefined;
    const parts = confine.parts_of(raw, confine.NATIVE, &parts_buf) catch |err| {
        return .{
            .error_text = try std.fmt.allocPrint(
                arena,
                "Error: git_query: invalid path \"{s}\" ({s}).\n" ++
                    "Next step: pass a repo-relative path without \"..\" or leading \"/\".",
                .{ raw, @errorName(err) },
            ),
        };
    };
    if (parts.len == 0) return .{ .path = "" };
    const joined = try std.mem.join(arena, "/", parts);
    return .{ .path = joined };
}

fn require_single_path(
    arena: Allocator,
    raw: []const u8,
    missing_msg: []const u8,
) Allocator.Error!CleanPath {
    if (raw.len == 0 or std.mem.eql(u8, raw, ".")) {
        return .{ .error_text = missing_msg };
    }
    const clean = try clean_repo_path(arena, raw);
    if (clean.error_text.len > 0) return clean;
    if (clean.path.len == 0) return .{ .error_text = missing_msg };
    return clean;
}

fn build_log_rev_spec(arena: Allocator, req: QueryRequest) Allocator.Error![]const u8 {
    if (req.range.len > 0) return req.range;
    if (req.rev.len > 0) return req.rev;
    if (req.base.len > 0) return std.fmt.allocPrint(arena, "{s}..HEAD", .{req.base});
    return "";
}

fn build_diff_args(
    arena: Allocator,
    args: *std.ArrayList([]const u8),
    req: QueryRequest,
    mode_flag: []const u8,
    paths: []const []const u8,
) Allocator.Error!void {
    if (req.rev.len > 0) {
        try args.appendSlice(arena, &.{
            "show",
            "--format=",
            "--no-ext-diff",
            "--no-textconv",
            "--find-renames",
            mode_flag,
            "-z",
            req.rev,
        });
    } else {
        try args.appendSlice(arena, &.{
            "diff",
            "--no-ext-diff",
            "--no-textconv",
            "--find-renames",
            mode_flag,
            "-z",
        });
        if (req.staged) {
            try args.append(arena, "--cached");
        } else if (req.range.len > 0) {
            try args.append(arena, req.range);
        } else if (req.base.len > 0) {
            try args.append(arena, req.base);
        } else {
            try args.append(arena, "HEAD");
        }
    }
    try append_pathspecs(arena, args, paths);
}

fn append_pathspecs(
    arena: Allocator,
    args: *std.ArrayList([]const u8),
    paths: []const []const u8,
) Allocator.Error!void {
    try args.append(arena, "--");
    if (paths.len > 0) {
        try args.appendSlice(arena, paths);
    }
}

fn git_failure(
    arena: Allocator,
    io: Io,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    subcmd: []const u8,
    args: []const []const u8,
    code: i32,
) Allocator.Error!QueryResult {
    const raw_err = try git_run.run_with_errors(
        arena,
        io,
        env,
        repo_dir,
        args,
        ERROR_BYTES_MAX,
    );
    const trimmed = std.mem.trim(u8, raw_err, " \t\r\n");
    const detail = if (trimmed.len > 0) trimmed else "command failed";
    return file_query.fail_result(try std.fmt.allocPrint(
        arena,
        "Error: git {s} failed (exit {d}): {s}\n" ++
            "Next step: verify the repository path, ref, and path arguments.",
        .{ subcmd, code, detail },
    ));
}

fn finish_pipeline(
    arena: Allocator,
    raw_rows: []Row,
    default_cols: []const []const u8,
    table_label: []const u8,
    truncated: bool,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    return finish_rows(
        arena,
        raw_rows,
        default_cols,
        table_label,
        truncated,
        .not_files,
        req,
        bounds,
    );
}

fn finish_rows(
    arena: Allocator,
    raw_rows: []Row,
    default_cols: []const []const u8,
    table_label: []const u8,
    truncated: bool,
    row_source: file_query.RowSource,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const default_grouped = switch (req.table) {
        .hunks, .blame => req.group.len == 0,
        .commits, .diff, .status, .branches, .git_coupled, .git_churn, .symbol_history => false,
    };
    const raw_tail_col: ?[]const u8 = switch (req.table) {
        .commits, .branches => "subject",
        .hunks, .symbol_history => "snippet",
        .blame => "text",
        .diff, .status, .git_coupled, .git_churn => null,
    };
    return file_query.run_pipeline(
        arena,
        raw_rows,
        default_cols,
        table_label,
        0,
        truncated,
        .{
            .row_source = row_source,
            .where = req.where,
            .select = req.select,
            .group = req.group,
            .agg = req.agg,
            .order = req.order,
            .limit = req.limit,
            .offset = req.offset,
            .grouped_output = req.grouped_output orelse default_grouped,
            .raw_tail_col = raw_tail_col,
        },
        bounds,
    );
}

const NumstatLine = struct {
    add: i64,
    del: i64,
    path: []const u8,
};

fn parse_numstat_line(line: []const u8) ?NumstatLine {
    const tab1 = std.mem.findScalar(u8, line, '\t') orelse return null;
    const rest = line[tab1 + 1 ..];
    const tab2 = std.mem.findScalar(u8, rest, '\t') orelse return null;
    const path = rest[tab2 + 1 ..];
    if (path.len == 0) return null;
    return .{
        .add = parse_stat_num(line[0..tab1]),
        .del = parse_stat_num(rest[0..tab2]),
        .path = path,
    };
}

fn parse_stat_num(text: []const u8) i64 {
    if (text.len == 0 or std.mem.eql(u8, text, "-")) return 0;
    return std.fmt.parseInt(i64, text, 10) catch 0;
}

fn parse_diff_git_path(line: []const u8) []const u8 {
    // Format: `diff --git a/<old> b/<new>`
    const marker = " b/";
    if (std.mem.findLast(u8, line, marker)) |idx| {
        return line[idx + marker.len ..];
    }
    return "";
}

const HunkHeader = struct {
    old_start: i64,
    old_lines: i64,
    new_start: i64,
    new_lines: i64,
    header: []const u8,
};

fn parse_hunk_header(line: []const u8) ?HunkHeader {
    // Format: `@@ -old_start[,old_lines] +new_start[,new_lines] @@[ header]`
    if (!std.mem.startsWith(u8, line, "@@ -")) return null;
    const body = line["@@ -".len..];
    const close_idx = std.mem.find(u8, body, " @@") orelse return null;
    const coords = body[0..close_idx];
    const after = body[close_idx + " @@".len ..];
    const header = std.mem.trim(u8, after, " \t");

    const plus_idx = std.mem.find(u8, coords, " +") orelse return null;
    const old_part = coords[0..plus_idx];
    const new_part = coords[plus_idx + " +".len ..];

    const old_range = parse_line_range(old_part) orelse return null;
    const new_range = parse_line_range(new_part) orelse return null;
    return .{
        .old_start = old_range.start,
        .old_lines = old_range.count,
        .new_start = new_range.start,
        .new_lines = new_range.count,
        .header = header,
    };
}

fn parse_line_range(part: []const u8) ?struct { start: i64, count: i64 } {
    if (std.mem.findScalar(u8, part, ',')) |comma| {
        const start = std.fmt.parseInt(i64, part[0..comma], 10) catch return null;
        const count = std.fmt.parseInt(i64, part[comma + 1 ..], 10) catch return null;
        return .{ .start = start, .count = count };
    }
    const start = std.fmt.parseInt(i64, part, 10) catch return null;
    return .{ .start = start, .count = 1 };
}

const SNIPPET_ELLIPSIS = "...";

fn append_snippet_line(
    arena: Allocator,
    snippet: *std.ArrayList(u8),
    lines_added: *usize,
    capped: *bool,
    line: []const u8,
    max_bytes: usize,
) Allocator.Error!void {
    if (capped.*) return;
    const content_cap = max_bytes -| SNIPPET_ELLIPSIS.len;
    if (lines_added.* >= HUNK_SNIPPET_LINES_MAX) {
        capped.* = true;
        if (snippet.items.len > content_cap) {
            snippet.items.len = file_query.cap_text(snippet.items, content_cap).len;
        }
        return;
    }
    const sep_len: usize = if (snippet.items.len > 0) 1 else 0;
    if (snippet.items.len + sep_len + line.len > max_bytes) {
        capped.* = true;
        if (snippet.items.len > content_cap) {
            snippet.items.len = file_query.cap_text(snippet.items, content_cap).len;
            return;
        }
        if (snippet.items.len + sep_len >= content_cap) {
            return;
        }
        if (sep_len > 0) try snippet.append(arena, '\n');
        const avail = content_cap - snippet.items.len;
        try snippet.appendSlice(arena, file_query.cap_text(line, avail));
        lines_added.* += 1;
        return;
    }
    if (sep_len > 0) try snippet.append(arena, '\n');
    try snippet.appendSlice(arena, line);
    lines_added.* += 1;
}

fn flush_hunk(
    arena: Allocator,
    rows: *std.ArrayList(Row),
    path: []const u8,
    old_start: i64,
    old_lines: i64,
    new_start: i64,
    new_lines: i64,
    header: []const u8,
    snippet_bytes: []const u8,
    snippet_capped: bool,
) Allocator.Error!void {
    const snippet_text = if (snippet_capped)
        try std.fmt.allocPrint(arena, "{s}...", .{snippet_bytes})
    else
        try arena.dupe(u8, snippet_bytes);

    var row: Row = .empty;
    try row.put(arena, "path", .{ .string = path });
    try row.put(arena, "old_start", .{ .int = old_start });
    try row.put(arena, "old_lines", .{ .int = old_lines });
    try row.put(arena, "new_start", .{ .int = new_start });
    try row.put(arena, "new_lines", .{ .int = new_lines });
    try row.put(arena, "header", .{ .string = header });
    try row.put(arena, "snippet", .{ .string = snippet_text });
    try rows.append(arena, row);
}

fn matches_any_focus(path: []const u8, focus_paths: []const []const u8) bool {
    for (focus_paths) |f| {
        if (std.mem.eql(u8, path, f)) return true;
        if (path.len > f.len and std.mem.startsWith(u8, path, f) and path[f.len] == '/') {
            return true;
        }
    }
    return false;
}

const LineSpan = struct {
    first: u32,
    last: u32,
};

fn locate_symbol_span(
    io: Io,
    arena: Allocator,
    env: ?*const std.process.Environ.Map,
    repo_dir: []const u8,
    rev: []const u8,
    path: []const u8,
    symbol: []const u8,
) Allocator.Error!?LineSpan {
    const spec = try std.fmt.allocPrint(arena, "{s}:./{s}", .{ rev, path });
    const src = try git_run.run(arena, io, env, repo_dir, &.{
        "show",
        "--no-ext-diff",
        "--no-textconv",
        spec,
        "--",
    }, SOURCE_BYTES_MAX);
    if (!src.success or src.truncated or std.mem.findScalar(u8, src.output, 0) != null) {
        return null;
    }

    const defs = if (line_finder.syntax_of(path)) |syntax|
        try line_finder.defs(arena, syntax, src.output)
    else
        try line_finder.guess_defs(arena, src.output);

    for (defs) |def| {
        if (std.mem.eql(u8, def.name, symbol) and def.first >= 1 and def.last >= def.first) {
            return .{ .first = def.first, .last = def.last };
        }
    }
    return null;
}

test "git_query: TOON/fx2 rawtail, fuzzy unknown table Error/Next step, and ContextBudget scaling" {
    const testing = std.testing;
    const context_budget = @import("../codemode/context_budget.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Unknown table fuzzy recovery emits Error: + did you mean + Next step:.
    const bad_req = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        "{\"from\":\"commtis\"}",
        .{},
    );
    const bad_res = try execute_json(testing.io, arena, null, ".", bad_req, .{});
    try testing.expect(bad_res.failed);
    try testing.expect(std.mem.startsWith(u8, bad_res.error_text, "Error: "));
    try testing.expect(std.mem.find(u8, bad_res.error_text, "did you mean \"commits\"") != null);
    try testing.expect(
        std.mem.find(u8, bad_res.error_text, "Next step: query{from=\"commits\"") != null,
    );

    // 2. finish_pipeline emits rawtail subject:raw for commits and scales rows with ContextBudget.
    var rows: std.ArrayList(Row) = .empty;
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        var r: Row = .empty;
        const hash = try std.fmt.allocPrint(arena, "h{d:0>6}", .{i});
        const short_hash = try std.fmt.allocPrint(arena, "h{d:0>3}", .{i});
        const subj = try std.fmt.allocPrint(arena, "Commit {d}", .{i});
        try r.put(arena, "hash", .{ .string = hash });
        try r.put(arena, "short_hash", .{ .string = short_hash });
        try r.put(arena, "author", .{ .string = "Alice" });
        try r.put(arena, "email", .{ .string = "a@example.com" });
        try r.put(arena, "date", .{ .string = "2026-12-09" });
        try r.put(arena, "subject", .{ .string = subj });
        try r.put(arena, "files_count", .{ .int = 1 });
        try r.put(arena, "insertions", .{ .int = 2 });
        try r.put(arena, "deletions", .{ .int = 1 });
        try rows.append(arena, r);
    }

    {
        const guard = context_budget.WindowGuard.enter(32_768);
        defer guard.exit();
        const compact = try finish_pipeline(
            arena,
            rows.items,
            &COMMITS_COLS,
            "commits",
            false,
            .{ .table = .commits },
            .{},
        );
        try testing.expectEqual(@as(usize, 20), compact.rows.len);
        try testing.expect(std.mem.find(u8, compact.text, "summary: 50 commits rows") != null);
        try testing.expect(std.mem.find(u8, compact.text, "subject:raw}:") != null);
    }
    {
        const guard = context_budget.WindowGuard.enter(1_048_576);
        defer guard.exit();
        const huge = try finish_pipeline(
            arena,
            rows.items,
            &COMMITS_COLS,
            "commits",
            false,
            .{ .table = .commits },
            .{},
        );
        try testing.expectEqual(@as(usize, 50), huge.rows.len);
        try testing.expect(std.mem.find(u8, huge.text, "shown: all") != null);
    }

    // append_snippet_line reserves 3 bytes for "..." so capped snippet stays within max_bytes.
    {
        var snip: std.ArrayList(u8) = .empty;
        var lines_added: usize = 0;
        var capped = false;
        const max_bytes: usize = 20;
        try append_snippet_line(
            arena,
            &snip,
            &lines_added,
            &capped,
            "+1234567890123456789",
            max_bytes,
        );
        try testing.expect(!capped);
        try testing.expectEqual(@as(usize, 20), snip.items.len);
        try append_snippet_line(arena, &snip, &lines_added, &capped, "+overflow", max_bytes);
        try testing.expect(capped);
        try testing.expect(snip.items.len + SNIPPET_ELLIPSIS.len <= max_bytes);
    }
}
