//! Native Zig Operational Observability Virtual Tables (`logs`, `procs`, `diagnostics`).
//! Read-only operational tables for unified `query{}`, reusing `scout/file_query.zig` for
//! `where`/`select`/`group`/`agg`/`order`/`limit`/`offset` and TOON 4.4 / `fx2` formatting.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const JsonValue = std.json.Value;
const confine = @import("../search/confine.zig");
const file_query = @import("../scout/file_query.zig");
const query_next = @import("../scout/query_next.zig");
const context_budget = @import("../codemode/context_budget.zig");
const repo_query = @import("../scout/repo_query.zig");
const secret_mask = @import("../agent/secret_mask.zig");
const HarnessProcs = @import("../harness/procs.zig");
const proc_tree = @import("../process/proc_tree.zig");
const check_items_mod = @import("../codemode/check_items.zig");

pub const CellValue = file_query.CellValue;
pub const Row = file_query.Row;
pub const Bounds = file_query.Bounds;
pub const QueryResult = file_query.QueryResult;

/// Default bounds for observability queries (stricter file cap for `logs`).
/// Row limit, inline bytes, and body bytes resolve dynamically from `ContextBudget.active()`.
pub const DEFAULT_BOUNDS: Bounds = .{
    .files_max = 64,
    .file_bytes_max = 2 * 1024 * 1024,
    .total_bytes_max = 16 * 1024 * 1024,
    .rows_max = 10_000,
    .walk_dirs_max = 1_024,
    .default_limit = 0,
    .max_limit = 500,
    .inline_bytes_max = 0,
    .body_bytes_max = 0,
};

pub fn bounds_for_budget(budget: context_budget.ContextBudget) Bounds {
    var b = DEFAULT_BOUNDS;
    b.default_limit = budget.query_default_rows;
    b.inline_bytes_max = budget.query_inline_bytes;
    b.body_bytes_max = budget.query_body_bytes_max;
    return b;
}
const DEFAULT_TAIL_LINES: u32 = 200;
const MAX_WALK_DEPTH: usize = 32;

/// Closed set of operational observability virtual tables.
pub const ObsTable = enum {
    logs,
    procs,
    diagnostics,

    pub const ALL_NAMES: []const []const u8 = blk: {
        const raw = @typeInfo(ObsTable).@"enum".field_names;
        var names: [raw.len][]const u8 = undefined;
        for (raw, 0..) |n, i| names[i] = n;
        const final = names;
        break :blk &final;
    };
};
/// The default and optional columns of each table, for `schema=true`.
pub fn table_columns(table: ObsTable) []const []const u8 {
    return switch (table) {
        .logs => &LOG_ALL_COLS,
        .procs => &PROC_ALL_COLS,
        .diagnostics => DIAG_DEFAULT_COLS,
    };
}
const LOG_ALL_COLS = LOG_DEFAULT_COLS[0..LOG_DEFAULT_COLS.len].* ++
    LOG_OPTIONAL_COLS[0..LOG_OPTIONAL_COLS.len].*;
const PROC_ALL_COLS = PROC_DEFAULT_COLS[0..PROC_DEFAULT_COLS.len].* ++
    PROC_OPTIONAL_COLS[0..PROC_OPTIONAL_COLS.len].*;

pub fn is_obs_table(name: []const u8) bool {
    return std.meta.stringToEnum(ObsTable, name) != null;
}

/// Closed set of normalized log severity levels.
pub const LogLevel = enum {
    fatal,
    @"error",
    warn,
    info,
    debug,
    trace,
    unknown,

    pub fn name(level: LogLevel) []const u8 {
        return @tagName(level);
    }
};

/// Closed set of diagnostic sources merged into `diagnostics`.
pub const DiagSource = enum {
    check,

    pub fn name(source: DiagSource) []const u8 {
        return @tagName(source);
    }
};

/// Closed set of normalized diagnostic severities (enum value defines sort priority).
pub const DiagSeverity = enum(u8) {
    @"error" = 0,
    warning = 1,
    info = 2,
    hint = 3,

    pub fn name(sev: DiagSeverity) []const u8 {
        return @tagName(sev);
    }

    pub fn rank(sev: DiagSeverity) u8 {
        return @backingInt(sev);
    }
};

/// Single process row produced by live harness inspection or an injectable test provider.
pub const ProcEntry = struct {
    /// Null when no live process owns the entry: an ended job's pid may name a new process.
    pid: ?i64,
    ppid: i64 = 0,
    pgid: ?i64 = 0,
    state: []const u8 = "",
    name: []const u8 = "",
    cmd: []const u8 = "",
    job: ?u32 = null,
    owned: bool = false,
    /// Seconds since the process started; null: unknown.
    elapsed_s: ?i64 = null,
    rss_kb: ?u64 = null,
};

/// Injectable process provider interface for deterministic tests and live session wiring.
pub const ProcProvider = struct {
    ctx: ?*anyopaque = null,
    list_fn: *const fn (
        ctx: ?*anyopaque,
        io: Io,
        arena: Allocator,
        max_rows: usize,
    ) Allocator.Error![]const ProcEntry,
};

/// Structured diagnostic row from `check{}` snapshots.
pub const DiagItem = struct {
    source: DiagSource,
    path: []const u8,
    line: i64,
    col: i64 = 0,
    severity: DiagSeverity = .@"error",
    code: []const u8 = "",
    message: []const u8 = "",
};

/// Runtime context supplied by the caller (session or test harness).
pub const ObsContext = struct {
    /// Confined root directory for `logs` (required when querying `logs`).
    root_dir: ?Io.Dir = null,
    /// Optional known secrets used in addition to shape-based secret redaction.
    known_secrets: ?*secret_mask.Known = null,
    /// Optional live harness process table for `procs`.
    harness_procs: ?*HarnessProcs = null,
    /// Optional injectable process provider (takes precedence over `harness_procs`).
    proc_provider: ?ProcProvider = null,
    /// Optional static process entries (used when `proc_provider` is null).
    proc_entries: []const ProcEntry = &.{},
    /// Optional structured diagnostics.
    diagnostics: []const DiagItem = &.{},
    /// Optional raw `check_items.Item` slice (converted with `source = .check`).
    check_items: []const check_items_mod.Item = &.{},
};

pub const QueryRequest = struct {
    table: ObsTable,
    /// Confined path, directory, or glob for `logs`. Required unless `files` is non-empty.
    path: []const u8 = "",
    /// Explicit confined file list for `logs` (`paths` or `files` in JSON).
    files: []const []const u8 = &.{},
    /// When set, read up to the last `tail` lines per log file (bounded by `file_bytes_max`).
    tail: ?u32 = null,
    where: ?JsonValue = null,
    select: []const []const u8 = &.{},
    group: []const []const u8 = &.{},
    agg: ?JsonValue = null,
    order: []const []const u8 = &.{},
    limit: ?u32 = null,
    offset: u32 = 0,
    grouped_output: ?bool = null,
    /// `procs`: the processes of this user whose command holds this text (`|` separates
    /// alternatives; "" holds all). Null: the session's jobs and the processes under them.
    match: ?[]const u8 = null,
};

/// Executes an observability query from a JSON request object.
pub fn execute_json(
    io: Io,
    arena: Allocator,
    ctx: ObsContext,
    request: JsonValue,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (request != .object) {
        return file_query.fail_result(
            "Error: obs_query: request must be a JSON object.\n" ++
                "Next step: query{from=\"logs\", path=\".\"}",
        );
    }
    const obj = request.object;
    const table = blk: {
        if (obj.get("from")) |from_val| if (from_val == .string) {
            if (std.meta.stringToEnum(ObsTable, from_val.string)) |known| break :blk known;
        };
        return file_query.fail_result(try query_next.unknown_source_error(
            arena,
            "obs_query",
            obj,
            ObsTable.ALL_NAMES,
            "logs",
        ));
    };

    const path_spec = if (obj.get("path")) |v|
        (if (v == .string) std.mem.trim(u8, v.string, " \t\r\n") else "")
    else
        "";
    const files_a = try file_query.parse_string_array(arena, obj.get("paths"));
    const files_b = try file_query.parse_string_array(arena, obj.get("files"));
    const files = if (files_a.len > 0) files_a else files_b;

    const tail: ?u32 = if (obj.get("tail")) |v| switch (v) {
        .integer => |i| if (i > 0) @intCast(@min(i, std.math.maxInt(u32))) else null,
        .bool => |b| if (b) DEFAULT_TAIL_LINES else null,
        else => null,
    } else null;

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

    return execute(io, arena, ctx, .{
        .table = table,
        .path = path_spec,
        .files = files,
        .tail = tail,
        .where = obj.get("where"),
        .select = select,
        .group = group,
        .agg = obj.get("agg"),
        .order = order,
        .limit = limit,
        .offset = offset,
        .grouped_output = grouped_output,
        .match = if (obj.get("match")) |v| (if (v == .string) v.string else null) else null,
    }, bounds);
}

/// Executes a typed operational observability query.
pub fn execute(
    io: Io,
    arena: Allocator,
    ctx: ObsContext,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    return switch (req.table) {
        .logs => execute_logs(io, arena, ctx, req, bounds),
        .procs => execute_procs(io, arena, ctx, req, bounds),
        .diagnostics => execute_diagnostics(arena, ctx, req, bounds),
    };
}

/// Converts a `check_items.Item` into a `DiagItem` with `source = .check`.
pub fn diag_from_check_item(item: check_items_mod.Item) DiagItem {
    return .{
        .source = .check,
        .path = item.path,
        .line = item.line orelse 0,
        .col = item.col orelse 0,
        .severity = parse_diag_severity(item.severity),
        .code = "",
        .message = item.message,
    };
}

// ============================================================================
// Table 1: `logs`
// ============================================================================

const LOG_DEFAULT_COLS: []const []const u8 = &.{
    "path", "line", "level", "ts", "msg", "norm_msg", "raw",
};
/// Set only on the lines whose format names them.
const LOG_OPTIONAL_COLS: []const []const u8 = &.{ "logger", "code" };

const LogFile = struct {
    path: []const u8,
    content: []const u8,
    /// True when bytes were skipped at the start of the file (tail read past `file_bytes_max`).
    skipped_prefix: bool = false,
};

const LogDiscovery = struct {
    files: []const LogFile = &.{},
    truncated: bool = false,
    error_text: []const u8 = "",
};

fn execute_logs(
    io: Io,
    arena: Allocator,
    ctx: ObsContext,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    if (req.path.len == 0 and req.files.len == 0) {
        var result = file_query.fail_result(
            "obs_query: \"logs\" requires \"path\" (or \"paths\") within the workspace",
        );
        result.fault = .missing_path;
        return result;
    }
    const root_dir = ctx.root_dir orelse {
        return file_query.fail_result("obs_query: \"logs\" requires a confined root directory");
    };

    const discovered = try discover_log_files(
        io,
        arena,
        root_dir,
        req.path,
        req.files,
        req.tail != null,
        bounds,
    );
    if (discovered.error_text.len > 0) {
        return file_query.fail_result(discovered.error_text);
    }

    var raw_rows: std.ArrayList(Row) = .empty;
    var scan_truncated = discovered.truncated;

    for (discovered.files) |file| {
        if (raw_rows.items.len >= bounds.rows_max) {
            scan_truncated = true;
            break;
        }
        try collect_log_rows(
            arena,
            file,
            req.tail,
            ctx.known_secrets,
            bounds.rows_max,
            bounds.effective_body_bytes(),
            &raw_rows,
            &scan_truncated,
        );
    }

    const grouped_logs = req.grouped_output orelse (req.group.len == 0);
    return file_query.run_pipeline(
        arena,
        raw_rows.items,
        LOG_DEFAULT_COLS,
        "logs",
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
            .grouped_output = grouped_logs,
            .raw_tail_col = "raw",
            .optional_columns = LOG_OPTIONAL_COLS,
        },
        bounds,
    );
}

fn collect_log_rows(
    arena: Allocator,
    file: LogFile,
    tail_lines: ?u32,
    known_secrets: ?*secret_mask.Known,
    rows_max: usize,
    body_bytes_max: usize,
    raw_rows: *std.ArrayList(Row),
    scan_truncated: *bool,
) Allocator.Error!void {
    const LineSlice = struct {
        line_no: i64,
        text: []const u8,
    };

    var lines: std.ArrayList(LineSlice) = .empty;
    var content = file.content;
    var line_no: i64 = 1;

    // When tail read started mid-file, drop the first partial line.
    if (file.skipped_prefix) {
        if (std.mem.findScalar(u8, content, '\n')) |nl| {
            content = content[nl + 1 ..];
        } else {
            return;
        }
    }

    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |raw_part| {
        const trimmed_cr = std.mem.trimEnd(u8, raw_part, "\r");
        if (trimmed_cr.len == 0) {
            line_no += 1;
            continue;
        }
        try lines.append(arena, .{ .line_no = line_no, .text = trimmed_cr });
        line_no += 1;
    }

    const start_idx: usize = if (tail_lines) |n| blk: {
        const keep: usize = @intCast(n);
        if (lines.items.len > keep) {
            scan_truncated.* = true;
            break :blk lines.items.len - keep;
        }
        break :blk 0;
    } else 0;

    for (lines.items[start_idx..]) |entry| {
        if (raw_rows.items.len >= rows_max) {
            scan_truncated.* = true;
            break;
        }
        const parsed = try parse_log_line(
            arena,
            entry.text,
            known_secrets,
            body_bytes_max,
        );
        const norm = try normalize_message(arena, parsed.msg);

        var row: Row = .empty;
        try row.put(arena, "path", .{ .string = file.path });
        try row.put(arena, "line", .{ .int = entry.line_no });
        try row.put(arena, "level", .{ .string = parsed.level.name() });
        try row.put(arena, "ts", .{ .string = parsed.ts });
        try row.put(arena, "msg", .{ .string = parsed.msg });
        try row.put(arena, "norm_msg", .{ .string = norm });
        try row.put(arena, "raw", .{ .string = parsed.raw });
        if (parsed.logger.len > 0) {
            try row.put(arena, "logger", .{ .string = parsed.logger });
        }
        if (parsed.code.len > 0) {
            try row.put(arena, "code", .{ .string = parsed.code });
        }
        try raw_rows.append(arena, row);
    }
}

const ParsedLogLine = struct {
    level: LogLevel = .unknown,
    ts: []const u8 = "",
    msg: []const u8 = "",
    raw: []const u8 = "",
    logger: []const u8 = "",
    code: []const u8 = "",
};

fn parse_log_line(
    arena: Allocator,
    line: []const u8,
    known_secrets: ?*secret_mask.Known,
    body_bytes_max: usize,
) Allocator.Error!ParsedLogLine {
    const trimmed = std.mem.trim(u8, line, " \t");
    if (trimmed.len >= 2 and trimmed[0] == '{' and trimmed[trimmed.len - 1] == '}') {
        if (try parse_json_log_line(arena, trimmed, known_secrets, body_bytes_max)) |parsed| {
            return parsed;
        }
    }
    return parse_plain_log_line(arena, trimmed, known_secrets, body_bytes_max);
}

fn parse_json_log_line(
    arena: Allocator,
    trimmed: []const u8,
    known_secrets: ?*secret_mask.Known,
    body_bytes_max: usize,
) Allocator.Error!?ParsedLogLine {
    const masked_json = (try secret_mask.mask_json(arena, trimmed, known_secrets)).text;
    const parsed_json = std.json.parseFromSlice(JsonValue, arena, masked_json, .{}) catch |err| {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => null,
        };
    };
    if (parsed_json.value != .object) return null;
    const obj = parsed_json.value.object;

    const level = extract_json_level(obj);
    const ts = try extract_json_string(arena, obj, &.{
        "ts", "timestamp", "time", "at", "@timestamp", "datetime",
    });
    const logger = try extract_json_string(arena, obj, &.{ "logger", "component", "module" });
    const code = try extract_json_string(arena, obj, &.{ "code", "err_code", "error_code" });
    var msg = try extract_json_string(arena, obj, &.{ "msg", "message", "text", "error" });
    if (msg.len == 0) {
        msg = if (code.len > 0) code else if (logger.len > 0) logger else masked_json;
    }

    const safe_msg = (try secret_mask.replace(arena, msg, known_secrets)).text;
    const safe_raw = (try secret_mask.replace(arena, masked_json, known_secrets)).text;

    return .{
        .level = level,
        .ts = ts,
        .msg = file_query.cap_text(safe_msg, body_bytes_max),
        .raw = file_query.cap_text(safe_raw, body_bytes_max),
        .logger = logger,
        .code = code,
    };
}

fn extract_json_level(obj: std.json.ObjectMap) LogLevel {
    const keys = [_][]const u8{ "level", "severity", "lvl" };
    for (keys) |k| {
        const val = obj.get(k) orelse continue;
        switch (val) {
            .string => |s| {
                const lv = parse_log_level(s);
                if (lv != .unknown) return lv;
            },
            .integer => |n| {
                // Common structured logger numeric levels (pino/bunyan: 10..60).
                if (n >= 60) return .fatal;
                if (n >= 50) return .@"error";
                if (n >= 40) return .warn;
                if (n >= 30) return .info;
                if (n >= 20) return .debug;
                if (n >= 10) return .trace;
            },
            else => {},
        }
    }
    return .unknown;
}

fn extract_json_string(
    arena: Allocator,
    obj: std.json.ObjectMap,
    keys: []const []const u8,
) Allocator.Error![]const u8 {
    for (keys) |k| {
        const val = obj.get(k) orelse continue;
        switch (val) {
            .string => |s| if (s.len > 0) return s,
            .integer => |n| return std.fmt.allocPrint(arena, "{d}", .{n}),
            .float => |f| if (std.math.isFinite(f)) {
                return std.fmt.allocPrint(arena, "{d}", .{f});
            },
            .bool => |b| return if (b) "true" else "false",
            else => {},
        }
    }
    return "";
}

fn parse_plain_log_line(
    arena: Allocator,
    trimmed: []const u8,
    known_secrets: ?*secret_mask.Known,
    body_bytes_max: usize,
) Allocator.Error!ParsedLogLine {
    const masked = (try secret_mask.replace(arena, trimmed, known_secrets)).text;
    var rest = masked;

    const ts_res = take_timestamp(rest);
    const ts = ts_res.ts;
    rest = std.mem.trimStart(u8, ts_res.rest, " \t-:|");

    const sev_res = take_severity(rest);
    const level = sev_res.level;
    rest = std.mem.trimStart(u8, sev_res.rest, " \t-:|");

    const msg = if (rest.len > 0) rest else masked;
    return .{
        .level = level,
        .ts = ts,
        .msg = file_query.cap_text(msg, body_bytes_max),
        .raw = file_query.cap_text(masked, body_bytes_max),
    };
}

const TsSplit = struct { ts: []const u8, rest: []const u8 };

fn take_timestamp(line: []const u8) TsSplit {
    if (line.len == 0) return .{ .ts = "", .rest = line };
    var s = line;
    var bracketed = false;
    if (s[0] == '[') {
        bracketed = true;
        s = s[1..];
    }

    // ISO-8601 prefix: YYYY-MM-DD[T ]HH:MM:SS[.fff][Z|+HH:MM|-HH:MM]
    if (s.len >= 19 and
        is_digits(s[0..4]) and s[4] == '-' and
        is_digits(s[5..7]) and s[7] == '-' and
        is_digits(s[8..10]) and (s[10] == 'T' or s[10] == ' ') and
        is_digits(s[11..13]) and s[13] == ':' and
        is_digits(s[14..16]) and s[16] == ':' and
        is_digits(s[17..19]))
    {
        var end: usize = 19;
        if (end < s.len and (s[end] == '.' or s[end] == ',')) {
            end += 1;
            while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
        }
        if (end < s.len and (s[end] == 'Z' or s[end] == 'z')) {
            end += 1;
        } else if (end + 5 < s.len and (s[end] == '+' or s[end] == '-')) {
            if (is_digits(s[end + 1 .. end + 3]) and s[end + 3] == ':' and
                is_digits(s[end + 4 .. end + 6]))
            {
                end += 6;
            }
        }
        const ts_slice = s[0..end];
        var after = s[end..];
        if (bracketed) {
            if (after.len > 0 and after[0] == ']') after = after[1..] else return .{
                .ts = "",
                .rest = line,
            };
        }
        return .{ .ts = ts_slice, .rest = after };
    }

    // Time-only prefix: HH:MM:SS[.fff]
    if (s.len >= 8 and
        is_digits(s[0..2]) and s[2] == ':' and
        is_digits(s[3..5]) and s[5] == ':' and
        is_digits(s[6..8]))
    {
        var end: usize = 8;
        if (end < s.len and (s[end] == '.' or s[end] == ',')) {
            end += 1;
            while (end < s.len and std.ascii.isDigit(s[end])) end += 1;
        }
        const ts_slice = s[0..end];
        var after = s[end..];
        if (bracketed) {
            if (after.len > 0 and after[0] == ']') after = after[1..] else return .{
                .ts = "",
                .rest = line,
            };
        }
        return .{ .ts = ts_slice, .rest = after };
    }

    return .{ .ts = "", .rest = line };
}

const SevSplit = struct { level: LogLevel, rest: []const u8 };

fn take_severity(line: []const u8) SevSplit {
    if (line.len == 0) return .{ .level = .unknown, .rest = line };
    var s = line;
    var bracketed = false;
    if (s[0] == '[') {
        bracketed = true;
        s = s[1..];
    }

    // Check first token (e.g. `ERROR:`, `[WARN]`, `level=error`).
    var end: usize = 0;
    while (end < s.len and std.ascii.isAlphabetic(s[end])) end += 1;
    if (end > 0) {
        const tok = s[0..end];
        if (parse_log_level(tok) != .unknown) {
            var after = s[end..];
            if (bracketed) {
                if (after.len > 0 and after[0] == ']') {
                    after = after[1..];
                    return .{ .level = parse_log_level(tok), .rest = after };
                }
            } else if (after.len == 0 or
                after[0] == ' ' or after[0] == '\t' or after[0] == ':' or after[0] == ']')
            {
                return .{ .level = parse_log_level(tok), .rest = after };
            }
        }
        // Check key=value prefix like `level=ERROR` or `severity=warn`.
        if (!bracketed and end < s.len and s[end] == '=' and
            (std.ascii.eqlIgnoreCase(tok, "level") or
                std.ascii.eqlIgnoreCase(tok, "lvl") or
                std.ascii.eqlIgnoreCase(tok, "severity")))
        {
            const val_start = end + 1;
            var val_end = val_start;
            while (val_end < s.len and std.ascii.isAlphabetic(s[val_end])) val_end += 1;
            const lv = parse_log_level(s[val_start..val_end]);
            if (lv != .unknown) {
                return .{ .level = lv, .rest = s[val_end..] };
            }
        }
    }

    // Fallback: scan up to first 64 bytes for an explicit bracketed severity token `[ERROR]`.
    const scan_lim = @min(line.len, 64);
    var i: usize = 0;
    while (i < scan_lim) : (i += 1) {
        if (line[i] == '[') {
            var j = i + 1;
            while (j < line.len and std.ascii.isAlphabetic(line[j])) j += 1;
            if (j > i + 1 and j < line.len and line[j] == ']') {
                const lv = parse_log_level(line[i + 1 .. j]);
                if (lv != .unknown) {
                    return .{ .level = lv, .rest = line[j + 1 ..] };
                }
            }
        }
    }

    return .{ .level = .unknown, .rest = line };
}

const LEVEL_MAP = std.StaticStringMap(LogLevel).initComptime(.{
    .{ "fatal", .fatal },
    .{ "crit", .fatal },
    .{ "critical", .fatal },
    .{ "panic", .fatal },
    .{ "emerg", .fatal },
    .{ "error", .@"error" },
    .{ "err", .@"error" },
    .{ "warn", .warn },
    .{ "warning", .warn },
    .{ "info", .info },
    .{ "notice", .info },
    .{ "debug", .debug },
    .{ "dbg", .debug },
    .{ "trace", .trace },
    .{ "trc", .trace },
});

pub fn parse_log_level(raw: []const u8) LogLevel {
    const trimmed = std.mem.trim(u8, raw, " \t[]():");
    if (trimmed.len == 0 or trimmed.len > 16) return .unknown;
    var buf: [16]u8 = undefined;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return LEVEL_MAP.get(buf[0..trimmed.len]) orelse .unknown;
}

/// Normalizes variable tokens (UUIDs, hex values, numbers/PIDs/durations, quoted paths/IDs)
/// into stable placeholders (`<UUID>`, `<HEX>`, `<N>`, `<PATH>`, `<ID>`) for grouping.
pub fn normalize_message(arena: Allocator, msg: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var prev_space = true;

    while (i < msg.len) {
        const c = msg[i];

        // Collapse whitespace to single space.
        if (c == ' ' or c == '\t' or c == '\r' or c == '\n') {
            if (!prev_space) {
                try out.append(arena, ' ');
                prev_space = true;
            }
            i += 1;
            continue;
        }
        prev_space = false;

        // Preserve existing secret-mask markers `[secret: ...]`.
        if (c == '[' and std.mem.startsWith(u8, msg[i..], "[secret:")) {
            if (std.mem.findScalarPos(u8, msg, i, ']')) |close_idx| {
                try out.appendSlice(arena, msg[i .. close_idx + 1]);
                i = close_idx + 1;
                continue;
            }
        }

        // Quoted strings containing a path or digits/IDs -> `<PATH>` or `<ID>`.
        if (c == '"' or c == '\'') {
            if (std.mem.findScalarPos(u8, msg, i + 1, c)) |end_q| {
                const inner = msg[i + 1 .. end_q];
                if (inner.len > 0 and std.mem.findScalar(u8, inner, '/') != null) {
                    try out.appendSlice(arena, "<PATH>");
                    i = end_q + 1;
                    continue;
                }
                if (inner.len >= 4 and has_digit(inner)) {
                    try out.appendSlice(arena, "<ID>");
                    i = end_q + 1;
                    continue;
                }
            }
        }

        // UUID: 8-4-4-4-12 hex digits at token boundary.
        if (is_token_boundary(msg, i) and is_uuid_at(msg, i)) {
            try out.appendSlice(arena, "<UUID>");
            i += 36;
            continue;
        }

        // 0x... hex address/literal.
        if (is_token_boundary(msg, i) and i + 2 < msg.len and
            msg[i] == '0' and (msg[i + 1] == 'x' or msg[i + 1] == 'X') and
            std.ascii.isHex(msg[i + 2]))
        {
            var j = i + 2;
            while (j < msg.len and std.ascii.isHex(msg[j])) j += 1;
            try out.appendSlice(arena, "<HEX>");
            i = j;
            continue;
        }

        // Standalone long hex token (>= 8 hex chars with at least one digit and one hex letter).
        if (is_token_boundary(msg, i) and std.ascii.isHex(c)) {
            if (match_long_hex(msg, i)) |hex_end| {
                try out.appendSlice(arena, "<HEX>");
                i = hex_end;
                continue;
            }
        }

        // Unquoted absolute path (/foo/bar/...).
        if (c == '/' and is_token_boundary(msg, i) and i + 1 < msg.len and
            is_path_char(msg[i + 1]))
        {
            var j = i + 1;
            while (j < msg.len and is_path_char(msg[j])) j += 1;
            if (j - i >= 3) {
                try out.appendSlice(arena, "<PATH>");
                i = j;
                continue;
            }
        }

        // Numbers, decimals, and durations/sizes (e.g. `42`, `3.14`, `150ms`, `2.5s`, `1024KB`).
        if (std.ascii.isDigit(c) and is_number_boundary(msg, i)) {
            var j = i;
            while (j < msg.len and std.ascii.isDigit(msg[j])) j += 1;
            if (j + 1 < msg.len and msg[j] == '.' and std.ascii.isDigit(msg[j + 1])) {
                j += 1;
                while (j < msg.len and std.ascii.isDigit(msg[j])) j += 1;
            }
            // Consume optional duration or byte unit suffix.
            j = consume_unit_suffix(msg, j);
            try out.appendSlice(arena, "<N>");
            i = j;
            continue;
        }

        try out.append(arena, c);
        i += 1;
    }

    return std.mem.trimEnd(u8, out.items, " ");
}

fn is_token_boundary(s: []const u8, idx: usize) bool {
    if (idx == 0) return true;
    const prev = s[idx - 1];
    return !std.ascii.isAlphanumeric(prev) and prev != '_';
}

fn is_number_boundary(s: []const u8, idx: usize) bool {
    if (idx == 0) return true;
    const prev = s[idx - 1];
    return !std.ascii.isAlphanumeric(prev) and prev != '_';
}

fn is_uuid_at(s: []const u8, idx: usize) bool {
    if (idx + 36 > s.len) return false;
    const sub = s[idx .. idx + 36];
    if (sub[8] != '-' or sub[13] != '-' or sub[18] != '-' or sub[23] != '-') return false;
    for (sub, 0..) |ch, k| {
        if (k == 8 or k == 13 or k == 18 or k == 23) continue;
        if (!std.ascii.isHex(ch)) return false;
    }
    if (idx + 36 < s.len and std.ascii.isAlphanumeric(s[idx + 36])) return false;
    return true;
}

fn match_long_hex(s: []const u8, idx: usize) ?usize {
    var j = idx;
    var has_d = false;
    var has_a = false;
    while (j < s.len and std.ascii.isHex(s[j])) : (j += 1) {
        if (std.ascii.isDigit(s[j])) has_d = true else has_a = true;
    }
    if (j - idx < 8 or !has_d or !has_a) return null;
    if (j < s.len and (std.ascii.isAlphanumeric(s[j]) or s[j] == '_')) return null;
    return j;
}

fn consume_unit_suffix(s: []const u8, idx: usize) usize {
    const units = [_][]const u8{
        "ns",  "us",
        "µs",
        "ms",  "s",
        "m",   "h",
        "KiB", "MiB",
        "GiB", "KB",
        "MB",  "GB",
        "B",
    };
    for (units) |u| {
        if (idx + u.len <= s.len and std.mem.eql(u8, s[idx .. idx + u.len], u)) {
            const after = idx + u.len;
            if (after == s.len or !std.ascii.isAlphanumeric(s[after])) {
                return after;
            }
        }
    }
    return idx;
}

fn is_path_char(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '_' or c == '-';
}

fn has_digit(s: []const u8) bool {
    for (s) |c| {
        if (std.ascii.isDigit(c)) return true;
    }
    return false;
}

fn is_digits(s: []const u8) bool {
    for (s) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return s.len > 0;
}

// ============================================================================
// Confined log file discovery & bounded prefix/tail reading
// ============================================================================

fn discover_log_files(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    path_spec: []const u8,
    explicit_files: []const []const u8,
    tail_mode: bool,
    bounds: Bounds,
) Allocator.Error!LogDiscovery {
    var out: std.ArrayList(LogFile) = .empty;
    var total_bytes: usize = 0;
    var truncated = false;

    if (explicit_files.len > 0) {
        for (explicit_files) |raw_path| {
            if (out.items.len >= bounds.files_max or total_bytes >= bounds.total_bytes_max) {
                truncated = true;
                break;
            }
            const clean = std.mem.trim(u8, raw_path, " \t\r\n");
            if (clean.len == 0) continue;
            if (validate_log_path_text(clean)) |msg| {
                return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "obs_query: invalid log path \"{s}\": {s}",
                    .{ clean, msg },
                ) };
            }
            const rem = bounds.total_bytes_max - total_bytes;
            const cap = @min(bounds.file_bytes_max, rem);
            const read_res = read_log_file(io, arena, root_dir, clean, cap, tail_mode) catch |e|
                switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Skipped => return .{ .error_text = try std.fmt.allocPrint(
                        arena,
                        "obs_query: log path is a symlink or not a regular file: \"{s}\"",
                        .{clean},
                    ) },
                    error.Missing => continue,
                };
            if (read_res.truncated) truncated = true;
            total_bytes += read_res.content.len;
            try out.append(arena, .{
                .path = try normalize_rel_path(arena, clean),
                .content = read_res.content,
                .skipped_prefix = read_res.skipped_prefix,
            });
        }
        return .{ .files = out.items, .truncated = truncated };
    }

    const spec = std.mem.trim(u8, path_spec, " \t\r\n");
    if (validate_log_path_text(spec)) |msg| {
        return .{ .error_text = try std.fmt.allocPrint(
            arena,
            "obs_query: invalid log path \"{s}\": {s}",
            .{ spec, msg },
        ) };
    }

    const is_glob = has_glob_meta(spec);
    if (!is_glob) {
        const clean = trim_leading_dot_slash(spec);
        if (clean.len > 0 and !std.mem.eql(u8, clean, ".")) {
            const opened = confine.open_entry_path(io, root_dir, clean) catch |err| switch (err) {
                error.Missing => return .{ .files = &.{} },
                error.Skipped => return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "obs_query: log path is an unsupported file type: \"{s}\"",
                    .{spec},
                ) },
                else => return .{ .error_text = try std.fmt.allocPrint(
                    arena,
                    "obs_query: log path refused: \"{s}\"",
                    .{spec},
                ) },
            };
            switch (opened) {
                .file => |f| f.close(io),
                .folder => |d| d.close(io),
            }
            if (opened == .file) {
                const cap = @min(bounds.file_bytes_max, bounds.total_bytes_max);
                const read_res = read_log_file(
                    io,
                    arena,
                    root_dir,
                    clean,
                    cap,
                    tail_mode,
                ) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.Skipped, error.Missing => return .{ .files = &.{} },
                };
                try out.append(arena, .{
                    .path = try normalize_rel_path(arena, clean),
                    .content = read_res.content,
                    .skipped_prefix = read_res.skipped_prefix,
                });
                return .{ .files = out.items, .truncated = read_res.truncated };
            }
        }
    }

    const walk_prefix = if (is_glob) glob_static_prefix(spec) else trim_leading_dot_slash(spec);
    const walk_rel = if (std.mem.eql(u8, walk_prefix, ".")) "" else walk_prefix;
    const glob_pattern = if (is_glob) trim_leading_dot_slash(spec) else "";

    const target_dir = if (walk_rel.len == 0) "." else walk_rel;
    const start_dir = root_dir.openDir(io, target_dir, .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound => return .{ .files = &.{} },
            error.NotDir => return .{ .error_text = try std.fmt.allocPrint(
                arena,
                "obs_query: log path is not a directory: \"{s}\"",
                .{spec},
            ) },
            else => return .{ .error_text = try std.fmt.allocPrint(
                arena,
                "obs_query: log path refused: \"{s}\"",
                .{spec},
            ) },
        };
    defer start_dir.close(io);

    var dirs_visited: usize = 0;
    try walk_log_dir(
        io,
        arena,
        root_dir,
        start_dir,
        walk_rel,
        glob_pattern,
        tail_mode,
        bounds,
        0,
        &dirs_visited,
        &total_bytes,
        &truncated,
        &out,
    );

    std.mem.sort(LogFile, out.items, {}, struct {
        fn less_than(_: void, a: LogFile, b: LogFile) bool {
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    }.less_than);

    return .{ .files = out.items, .truncated = truncated };
}

fn walk_log_dir(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    dir: Io.Dir,
    rel_dir: []const u8,
    glob_pattern: []const u8,
    tail_mode: bool,
    bounds: Bounds,
    depth: usize,
    dirs_visited: *usize,
    total_bytes: *usize,
    truncated: *bool,
    out: *std.ArrayList(LogFile),
) Allocator.Error!void {
    if (depth >= MAX_WALK_DEPTH or dirs_visited.* >= bounds.walk_dirs_max) {
        truncated.* = true;
        return;
    }
    dirs_visited.* += 1;

    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        if (out.items.len >= bounds.files_max or total_bytes.* >= bounds.total_bytes_max) {
            truncated.* = true;
            return;
        }
        if (entry.kind == .sym_link) continue;

        const child_rel = if (rel_dir.len == 0)
            try arena.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(arena, "{s}/{s}", .{ rel_dir, entry.name });

        if (entry.kind == .directory) {
            const child_dir = dir.openDir(
                io,
                entry.name,
                .{ .follow_symlinks = false, .iterate = true },
            ) catch continue;
            defer child_dir.close(io);
            try walk_log_dir(
                io,
                arena,
                root_dir,
                child_dir,
                child_rel,
                glob_pattern,
                tail_mode,
                bounds,
                depth + 1,
                dirs_visited,
                total_bytes,
                truncated,
                out,
            );
        } else if (entry.kind == .file) {
            if (glob_pattern.len > 0 and !repo_query.glob_match(glob_pattern, child_rel)) continue;
            const rem = bounds.total_bytes_max - total_bytes.*;
            const cap = @min(bounds.file_bytes_max, rem);
            const read_res = read_log_file(
                io,
                arena,
                root_dir,
                child_rel,
                cap,
                tail_mode,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Skipped, error.Missing => continue,
            };
            if (read_res.truncated) truncated.* = true;
            total_bytes.* += read_res.content.len;
            try out.append(arena, .{
                .path = child_rel,
                .content = read_res.content,
                .skipped_prefix = read_res.skipped_prefix,
            });
        }
    }
}

const BoundedRead = struct {
    content: []const u8,
    truncated: bool = false,
    skipped_prefix: bool = false,
};

fn read_log_file(
    io: Io,
    arena: Allocator,
    root_dir: Io.Dir,
    rel_path: []const u8,
    max_bytes: usize,
    tail_mode: bool,
) (Allocator.Error || error{ Skipped, Missing })!BoundedRead {
    const file = confine.open_regular_path(io, root_dir, rel_path) catch |err| switch (err) {
        error.Missing => return error.Missing,
        else => return error.Skipped,
    };
    defer file.close(io);

    const stat = file.stat(io) catch return error.Skipped;
    const file_size: usize = @intCast(@min(stat.size, std.math.maxInt(usize)));
    if (file_size == 0 or max_bytes == 0) {
        return .{ .content = "", .truncated = file_size > 0 };
    }

    const to_read = @min(file_size, max_bytes);
    const start_offset: u64 = if (tail_mode and file_size > max_bytes)
        @intCast(file_size - max_bytes)
    else
        0;

    const buf = try arena.alloc(u8, to_read);
    const n = file.readPositionalAll(io, buf, start_offset) catch return error.Skipped;

    var slice = buf[0..n];
    const was_truncated = file_size > max_bytes;
    const skipped_prefix = tail_mode and start_offset > 0;

    // When prefix-truncated mid-line, drop the trailing partial line if a newline exists.
    if (was_truncated and !tail_mode) {
        if (std.mem.lastIndexOfScalar(u8, slice, '\n')) |last_nl| {
            slice = slice[0..last_nl];
        }
    }

    return .{
        .content = slice,
        .truncated = was_truncated,
        .skipped_prefix = skipped_prefix,
    };
}

fn validate_log_path_text(spec: []const u8) ?[]const u8 {
    if (spec.len > confine.PATH_BYTES_MAX) return "path too long";
    if (std.mem.findScalar(u8, spec, 0) != null) return "path contains NUL byte";
    return null;
}

fn has_glob_meta(s: []const u8) bool {
    return std.mem.findAny(u8, s, "*?[") != null;
}

fn trim_leading_dot_slash(s: []const u8) []const u8 {
    var out = s;
    while (std.mem.startsWith(u8, out, "./")) out = out[2..];
    return out;
}

fn glob_static_prefix(spec: []const u8) []const u8 {
    const clean = trim_leading_dot_slash(spec);
    const meta = std.mem.findAny(u8, clean, "*?[") orelse return clean;
    const slash = std.mem.lastIndexOfScalar(u8, clean[0..meta], '/') orelse return "";
    return clean[0..slash];
}

fn normalize_rel_path(arena: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return arena.dupe(u8, trim_leading_dot_slash(path));
}

// ============================================================================
// Table 2: `procs`
// ============================================================================

const PROC_DEFAULT_COLS: []const []const u8 = &.{
    "pid", "ppid", "pgid", "state", "etime", "name", "cmd", "job", "owned",
};
/// Each row has it, the default output does not: a column of `where`, `order` and `select`.
const PROC_OPTIONAL_COLS: []const []const u8 = &.{"rss_kb"};

fn execute_procs(
    io: Io,
    arena: Allocator,
    ctx: ObsContext,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    const fetch_cap = bounds.rows_max +| 1;
    var row_source: file_query.RowSource = .not_files;
    const entries: []const ProcEntry = if (ctx.proc_provider) |provider|
        try provider.list_fn(provider.ctx, io, arena, fetch_cap)
    else if (ctx.proc_entries.len > 0)
        ctx.proc_entries
    else if (ctx.harness_procs) |hp| blk: {
        if (req.match == null) row_source = .harness_jobs;
        break :blk try collect_harness_tree(hp, io, arena, req.match != null, fetch_cap);
    } else &.{};

    var raw_rows: std.ArrayList(Row) = .empty;
    var scan_truncated = false;

    for (entries) |entry| {
        if (req.match) |match| if (!command_holds(entry.cmd, match)) continue;
        if (raw_rows.items.len >= bounds.rows_max) {
            scan_truncated = true;
            break;
        }
        const masked_cmd = (try secret_mask.replace(arena, entry.cmd, ctx.known_secrets)).text;
        const capped_cmd = file_query.cap_text(masked_cmd, bounds.effective_body_bytes());
        const proc_name = if (entry.name.len > 0)
            entry.name
        else
            command_basename(capped_cmd);

        var row: Row = .empty;
        try row.put(arena, "pid", if (entry.pid) |pid| .{ .int = pid } else .null);
        try row.put(arena, "ppid", .{ .int = entry.ppid });
        try row.put(arena, "pgid", if (entry.pgid) |pgid| .{ .int = pgid } else .null);
        try row.put(arena, "state", .{ .string = entry.state });
        try row.put(arena, "etime", if (entry.elapsed_s) |seconds|
            .{ .string = try etime_text(arena, seconds) }
        else
            .null);
        try row.put(arena, "rss_kb", if (entry.rss_kb) |kb| .{ .int = @intCast(kb) } else .null);
        try row.put(arena, "name", .{ .string = proc_name });
        try row.put(arena, "cmd", .{ .string = capped_cmd });
        try row.put(arena, "job", if (entry.job) |j| .{ .int = @intCast(j) } else .null);
        try row.put(arena, "owned", .{ .boolean = entry.owned });
        try raw_rows.append(arena, row);
    }

    return file_query.run_pipeline(
        arena,
        raw_rows.items,
        PROC_DEFAULT_COLS,
        "procs",
        0,
        scan_truncated,
        .{
            .row_source = row_source,
            .where = req.where,
            .select = req.select,
            .group = req.group,
            .agg = req.agg,
            .order = req.order,
            .limit = req.limit,
            .offset = req.offset,
            .grouped_output = req.grouped_output orelse false,
            .raw_tail_col = "cmd",
            .optional_columns = PROC_OPTIONAL_COLS,
        },
        bounds,
    );
}

/// Collects owned background jobs from Ymir's `harness/procs.zig` under a single mutex lock.
pub fn collect_harness_procs(
    procs: *HarnessProcs,
    arena: Allocator,
    max_rows: usize,
) Allocator.Error![]const ProcEntry {
    var out: std.ArrayList(ProcEntry) = .empty;
    {
        procs.mutex.lockUncancelable(procs.io);
        defer procs.mutex.unlock(procs.io);

        for (&procs.slots) |*slot| {
            if (!slot.job or slot.phase == .free or slot.phase == .releasing) continue;
            const cmd_slice = if (slot.command_start <= slot.command.items.len)
                slot.command.items[slot.command_start..]
            else
                slot.command.items;
            try out.append(arena, slot_entry(
                if (slot.phase == .ended) .ended else .running,
                slot.pid.load(.acquire),
                slot.job_number,
                try arena.dupe(u8, cmd_slice),
            ));
        }

        for (procs.records) |record| {
            if (record.number == 0) continue;
            try out.append(arena, record_entry(record.number));
        }
    }

    std.mem.sort(ProcEntry, out.items, {}, struct {
        fn less_than(_: void, a: ProcEntry, b: ProcEntry) bool {
            return (a.job orelse 0) < (b.job orelse 0);
        }
    }.less_than);

    if (out.items.len > max_rows) {
        return out.items[0..max_rows];
    }
    return out.items;
}

/// The session's job rows with the live processes under the running jobs, each with its job
/// number; with `all`, every process of this user instead, a job's own tagged with its number.
pub fn collect_harness_tree(
    procs: *HarnessProcs,
    io: Io,
    arena: Allocator,
    all: bool,
    max_rows: usize,
) Allocator.Error![]const ProcEntry {
    const jobs = if (all) &.{} else try collect_harness_procs(procs, arena, max_rows);
    var roots_buffer: [HarnessProcs.SLOTS_MAX]proc_tree.JobRoot = undefined;
    const roots = procs.job_roots(&roots_buffer);
    if (roots.len == 0 and !all) return jobs;
    const processes = try proc_tree.snapshot(io, arena);
    const tags = try proc_tree.tag_jobs(arena, processes, roots);
    const now_s = Io.Timestamp.now(io, .real).toSeconds();
    var out: std.ArrayList(ProcEntry) = .empty;
    try out.appendSlice(arena, jobs);
    for (out.items) |*entry| {
        const pid = entry.pid orelse continue;
        for (processes) |process| if (process.pid == pid) {
            entry.elapsed_s = elapsed_of(process, now_s);
            entry.rss_kb = process.rss_kb;
            entry.ppid = process.parent;
        };
    }
    for (processes, tags) |process, job| {
        if (out.items.len >= max_rows) break;
        if (!all and (job == null or is_root(roots, process.pid))) continue;
        try out.append(arena, .{
            .pid = process.pid,
            .ppid = process.parent,
            .pgid = process.group,
            .state = "running",
            .name = command_basename(process.command),
            .cmd = process.command,
            .job = job,
            .owned = job != null,
            .elapsed_s = elapsed_of(process, now_s),
            .rss_kb = process.rss_kb,
        });
    }
    return out.items;
}

fn is_root(roots: []const proc_tree.JobRoot, pid: i32) bool {
    for (roots) |root| if (root.pid == pid) return true;
    return false;
}

fn elapsed_of(process: proc_tree.Process, now_s: i64) ?i64 {
    if (process.started_s <= 0) return null;
    return @max(0, now_s - process.started_s);
}

/// The text holds one of the `|`-separated parts of `match`; an empty match holds all.
fn command_holds(command: []const u8, match: []const u8) bool {
    if (match.len == 0) return true;
    var parts = std.mem.splitScalar(u8, match, '|');
    while (parts.next()) |part| {
        if (part.len != 0 and std.mem.find(u8, command, part) != null) return true;
    }
    return false;
}

/// An elapsed time as ps shows it: [[DD-]HH:]MM:SS.
fn etime_text(arena: Allocator, elapsed_s: i64) Allocator.Error![]const u8 {
    const seconds: u64 = @intCast(@max(0, elapsed_s));
    const days = @divTrunc(seconds, 86_400);
    const hours = @divTrunc(@mod(seconds, 86_400), 3600);
    const minutes = @divTrunc(@mod(seconds, 3600), 60);
    const rest = @mod(seconds, 60);
    if (days > 0) {
        return arena.print("{d}-{d:0>2}:{d:0>2}:{d:0>2}", .{ days, hours, minutes, rest });
    }
    if (hours > 0) return arena.print("{d:0>2}:{d:0>2}:{d:0>2}", .{ hours, minutes, rest });
    return arena.print("{d:0>2}:{d:0>2}", .{ minutes, rest });
}

pub const JobPhase = enum { running, ended };

/// The row of a job in its slot. Only a running job with a started shell shows its pid: the
/// pid of an ended job may name a new process (rule C5).
pub fn slot_entry(phase: JobPhase, pid: i32, job: u32, cmd: []const u8) ProcEntry {
    const live_pid: ?i64 = switch (phase) {
        .running => if (pid > 0) pid else null,
        .ended => null,
    };
    return .{
        .pid = live_pid,
        .ppid = 0,
        .pgid = live_pid,
        .state = switch (phase) {
            .running => "running",
            .ended => "exited",
        },
        .name = command_basename(cmd),
        .cmd = cmd,
        .job = job,
        .owned = true,
    };
}

/// The row of an ended job that only its record keeps: no process, so no pid.
pub fn record_entry(job: u32) ProcEntry {
    return .{
        .pid = null,
        .ppid = 0,
        .pgid = null,
        .state = "exited",
        .job = job,
        .owned = true,
    };
}

fn command_basename(cmd: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, cmd, " \t");
    if (trimmed.len == 0) return "";
    const end = std.mem.findAny(u8, trimmed, " \t") orelse trimmed.len;
    const first = trimmed[0..end];
    if (std.mem.lastIndexOfAny(u8, first, "/\\")) |slash| {
        return first[slash + 1 ..];
    }
    return first;
}

// ============================================================================
// Table 3: `diagnostics`
// ============================================================================

const DIAG_DEFAULT_COLS: []const []const u8 = &.{
    "source", "path", "line", "col", "severity", "code", "message",
};

const DiagKey = struct {
    source: DiagSource,
    path: []const u8,
    line: i64,
    col: i64,
    severity: DiagSeverity,
    code: []const u8,
    message: []const u8,
};

const DiagKeyContext = struct {
    pub fn hash(_: DiagKeyContext, key: DiagKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const src: u8 = @backingInt(key.source);
        const sev: u8 = @backingInt(key.severity);
        hasher.update(&[_]u8{ src, sev });
        hasher.update(key.path);
        hasher.update(&[_]u8{0});
        hasher.update(std.mem.asBytes(&key.line));
        hasher.update(std.mem.asBytes(&key.col));
        hasher.update(key.code);
        hasher.update(&[_]u8{0});
        hasher.update(key.message);
        return hasher.final();
    }

    pub fn eql(_: DiagKeyContext, a: DiagKey, b: DiagKey) bool {
        return a.source == b.source and
            a.line == b.line and
            a.col == b.col and
            a.severity == b.severity and
            std.mem.eql(u8, a.path, b.path) and
            std.mem.eql(u8, a.code, b.code) and
            std.mem.eql(u8, a.message, b.message);
    }
};

fn execute_diagnostics(
    arena: Allocator,
    ctx: ObsContext,
    req: QueryRequest,
    bounds: Bounds,
) Allocator.Error!QueryResult {
    var merged: std.ArrayList(DiagItem) = .empty;
    var seen: std.HashMapUnmanaged(DiagKey, void, DiagKeyContext, 80) = .empty;
    var scan_truncated = false;

    for (ctx.diagnostics) |item| {
        const key: DiagKey = .{
            .source = item.source,
            .path = item.path,
            .line = item.line,
            .col = item.col,
            .severity = item.severity,
            .code = item.code,
            .message = item.message,
        };
        const entry = try seen.getOrPut(arena, key);
        if (entry.found_existing) continue;
        if (merged.items.len >= bounds.rows_max) {
            scan_truncated = true;
            break;
        }
        try merged.append(arena, item);
    }
    for (ctx.check_items) |ci| {
        const item = diag_from_check_item(ci);
        const key: DiagKey = .{
            .source = item.source,
            .path = item.path,
            .line = item.line,
            .col = item.col,
            .severity = item.severity,
            .code = item.code,
            .message = item.message,
        };
        const entry = try seen.getOrPut(arena, key);
        if (entry.found_existing) continue;
        if (merged.items.len >= bounds.rows_max) {
            scan_truncated = true;
            break;
        }
        try merged.append(arena, item);
    }
    // Default ordering: severity (`error` first), then `path`, then `line`, then `col`.
    std.mem.sort(DiagItem, merged.items, {}, struct {
        fn less_than(_: void, a: DiagItem, b: DiagItem) bool {
            if (a.severity.rank() != b.severity.rank()) {
                return a.severity.rank() < b.severity.rank();
            }
            const path_ord = std.mem.order(u8, a.path, b.path);
            if (path_ord != .eq) return path_ord == .lt;
            if (a.line != b.line) return a.line < b.line;
            return a.col < b.col;
        }
    }.less_than);

    var raw_rows: std.ArrayList(Row) = .empty;
    for (merged.items) |item| {
        var row: Row = .empty;
        try row.put(arena, "source", .{ .string = item.source.name() });
        try row.put(arena, "path", .{ .string = item.path });
        try row.put(arena, "line", .{ .int = item.line });
        try row.put(arena, "col", .{ .int = item.col });
        try row.put(arena, "severity", .{ .string = item.severity.name() });
        try row.put(arena, "code", .{ .string = item.code });
        try row.put(arena, "message", .{
            .string = file_query.cap_text(item.message, bounds.effective_body_bytes()),
        });
        try raw_rows.append(arena, row);
    }

    const grouped_diags = req.grouped_output orelse (req.group.len == 0);
    return file_query.run_pipeline(
        arena,
        raw_rows.items,
        DIAG_DEFAULT_COLS,
        "diagnostics",
        0,
        scan_truncated,
        .{
            .row_source = .not_files,
            .where = req.where,
            .select = req.select,
            .group = req.group,
            .agg = req.agg,
            .order = req.order,
            .limit = req.limit,
            .offset = req.offset,
            .grouped_output = grouped_diags,
            .raw_tail_col = "message",
        },
        bounds,
    );
}

const DIAG_SEV_MAP = std.StaticStringMap(DiagSeverity).initComptime(.{
    .{ "error", .@"error" },
    .{ "err", .@"error" },
    .{ "fatal", .@"error" },
    .{ "warning", .warning },
    .{ "warn", .warning },
    .{ "info", .info },
    .{ "information", .info },
    .{ "note", .info },
    .{ "hint", .hint },
    .{ "help", .hint },
});

pub fn parse_diag_severity(raw: []const u8) DiagSeverity {
    const trimmed = std.mem.trim(u8, raw, " \t:");
    if (trimmed.len == 0 or trimmed.len > 16) return .@"error";
    var buf: [16]u8 = undefined;
    for (trimmed, 0..) |c, i| buf[i] = std.ascii.toLower(c);
    return DIAG_SEV_MAP.get(buf[0..trimmed.len]) orelse .@"error";
}

test "obs_query: TOON/fx2 omits noisy col while preserving rows and scales with ContextBudget" {
    const testing = std.testing;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Unknown table fuzzy recovery emits Error: + did you mean + Next step:.
    const bad_req = try std.json.parseFromSliceLeaky(
        JsonValue,
        arena,
        "{\"from\":\"diagnostcs\"}",
        .{},
    );
    const bad_res = try execute_json(testing.io, arena, .{}, bad_req, DEFAULT_BOUNDS);
    try testing.expect(bad_res.failed);
    try testing.expect(std.mem.startsWith(u8, bad_res.error_text, "Error: "));
    try testing.expect(
        std.mem.find(u8, bad_res.error_text, "did you mean \"diagnostics\"") != null,
    );
    try testing.expect(std.mem.find(u8, bad_res.error_text, "Next step:") != null);

    // 2. Diagnostics omits noisy `col` in TOON text, groups by path with samehdr + message:raw,
    //    preserves `col` in structured `.rows`, and scales default rows with ContextBudget.
    var diags: std.ArrayList(DiagItem) = .empty;
    var i: usize = 0;
    while (i < 45) : (i += 1) {
        try diags.append(arena, .{
            .source = .check,
            .path = if (i < 25) "src/a.zig" else "src/b.zig",
            .line = @intCast(i + 1),
            .col = 7,
            .severity = .@"error",
            .code = "E001",
            .message = try std.fmt.allocPrint(arena, "diag message {d}", .{i}),
        });
    }
    const ctx: ObsContext = .{ .diagnostics = diags.items };

    {
        const guard = context_budget.WindowGuard.enter(32_768);
        defer guard.exit();
        const compact = try execute(
            testing.io,
            arena,
            ctx,
            .{ .table = .diagnostics },
            DEFAULT_BOUNDS,
        );
        try testing.expect(!compact.failed);
        try testing.expectEqual(@as(usize, 30), compact.rows.len);
        // Structured row preserves `col`.
        try testing.expectEqual(@as(i64, 7), compact.rows[0].get("col").?.int);
        // Compact TOON text omits `col` and groups with rawtail `message:raw`.
        try testing.expect(std.mem.find(u8, compact.text, ",col,") == null);
        const hdr = "\"src/a.zig\"[25]{source,line,severity,code,message:raw}:";
        try testing.expect(std.mem.find(u8, compact.text, hdr) != null);
        try testing.expect(std.mem.find(u8, compact.text, "\"src/b.zig\"[5]:\n") != null);
    }

    {
        const guard = context_budget.WindowGuard.enter(1_048_576);
        defer guard.exit();
        const huge = try execute(
            testing.io,
            arena,
            ctx,
            .{ .table = .diagnostics },
            DEFAULT_BOUNDS,
        );
        try testing.expect(!huge.failed);
        try testing.expectEqual(@as(usize, 45), huge.rows.len);
        // Second group uses samehdr (no repeated `{...}` header).
        const hdr = "\"src/a.zig\"[25]{source,line,severity,code,message:raw}:";
        try testing.expect(std.mem.find(u8, huge.text, hdr) != null);
        try testing.expect(std.mem.find(u8, huge.text, "\"src/b.zig\"[20]:\n") != null);
    }
}

test "obs_query: diagnostics deduplicates identical items across diagnostics and check_items" {
    const testing = std.testing;
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const dup_diag: DiagItem = .{
        .source = .check,
        .path = "src/a.zig",
        .line = 12,
        .col = 5,
        .severity = .@"error",
        .code = "",
        .message = "use of undeclared identifier 'raw'",
    };
    const dup_item: check_items_mod.Item = .{
        .path = "src/a.zig",
        .line = 12,
        .col = 5,
        .severity = "error",
        .message = "use of undeclared identifier 'raw'",
        .source = "zig",
    };
    const unique_item: check_items_mod.Item = .{
        .path = "src/a.zig",
        .line = 20,
        .col = 1,
        .severity = "warning",
        .message = "unused local",
        .source = "zig",
    };
    const res = try execute(
        testing.io,
        arena,
        .{
            .diagnostics = &.{ dup_diag, dup_diag },
            .check_items = &.{ dup_item, unique_item },
        },
        .{ .table = .diagnostics },
        DEFAULT_BOUNDS,
    );
    try testing.expect(!res.failed);
    try testing.expectEqual(@as(usize, 2), res.rows.len);
}
