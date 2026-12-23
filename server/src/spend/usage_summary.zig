//! Global, project, and session usage aggregation over `ymir.db`'s `usage_ledger`.
//!
//! Reads ledger rows filtered by scope, time window, provider, and summary visibility, prices
//! every row through `prices.Pricer.breakdown`, rolls non-conversation costs into `cost.other`
//! (and `"Tools/summaries"` when grouping by model), and produces deterministic JSON output.

const std = @import("std");
const Allocator = std.mem.Allocator;
const sqlite = @import("../store/sqlite.zig");
const prices = @import("prices.zig");
const usage_ledger = @import("usage_ledger.zig");

const Db = sqlite.Db;

/// Synthetic bucket key and label for non-conversation rows when grouping by model.
pub const SUMMARY_GROUP_LABEL = "Tools/summaries";

const HOUR_MS: i64 = 3600 * 1000;
const DAY_MS: i64 = 24 * HOUR_MS;

/// Session filter with optional inclusion of child subagent runs sharing `root_session_id`.
pub const SessionScope = struct {
    session_id: []const u8,
    include_subagents: bool = true,
};

/// Aggregation scope over `usage_ledger`.
pub const Scope = union(enum) {
    global,
    project: []const u8,
    session: SessionScope,
};

/// Lookback window relative to `Query.now_ms`.
pub const Window = enum {
    h24,
    d7,
    d30,
    d90,
    all,

    pub fn cutoff_ms(window: Window, now_ms: i64) ?i64 {
        return switch (window) {
            .h24 => now_ms -| DAY_MS,
            .d7 => now_ms -| (7 * DAY_MS),
            .d30 => now_ms -| (30 * DAY_MS),
            .d90 => now_ms -| (90 * DAY_MS),
            .all => null,
        };
    }
};

/// Primary breakdown grouping axis.
pub const GroupBy = enum { model, day, hour, project, session, provider };

/// Time-series bucketing resolution for the summary chart.
pub const Resolution = enum { day, hour };

/// Parameters for `summarize`.
pub const Query = struct {
    scope: Scope = .global,
    window: Window = .d30,
    now_ms: i64,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    group_by: GroupBy = .model,
    include_summaries: bool = true,
    tz_offset_min: i32 = 0,
};

/// Aggregated token, call, record, and cardinality totals.
pub const TokenTotals = struct {
    input_tokens: u64 = 0,
    cache_read_tokens: u64 = 0,
    cache_write_tokens: u64 = 0,
    cache_write_1h_tokens: u64 = 0,
    output_tokens: u64 = 0,
    reasoning_tokens: u64 = 0,
    total_tokens: u64 = 0,
    model_calls: u64 = 0,
    records: u64 = 0,
    unpriced_records: u64 = 0,
    unpriced_tokens: u64 = 0,
    sessions_count: u64 = 0,
    projects_count: u64 = 0,
};

/// Aggregated categorized USD totals.
pub const CostTotals = struct {
    total: f64 = 0,
    input: f64 = 0,
    cache_read: f64 = 0,
    cache_write: f64 = 0,
    output: f64 = 0,
    other: f64 = 0,
    cache_savings: f64 = 0,
    speed_premium: f64 = 0,
    provider_reported_usd: f64 = 0,
    estimated_usd: f64 = 0,
    summary_cost_usd: f64 = 0,
};

/// One day-by-provider point for stacked daily spend and token charts.
pub const DailyPoint = struct {
    day_ymd: [10]u8,
    provider: []const u8,
    total_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cache_savings_usd: f64 = 0,
    records: u64 = 0,
};

/// One local hour-by-provider point (`YYYY-MM-DDTHH:00`) for 24h spend and token charts.
pub const HourlyPoint = struct {
    hour_iso: [16]u8,
    provider: []const u8,
    total_tokens: u64 = 0,
    cost_usd: f64 = 0,
    cache_savings_usd: f64 = 0,
    records: u64 = 0,
};

/// One grouped breakdown row.
pub const BreakdownRow = struct {
    key: []const u8,
    label: []const u8,
    provider: []const u8,
    totals: TokenTotals = .{},
    cost: CostTotals = .{},
    records: u64 = 0,
    sessions_count: u64 = 0,
};

/// Aggregated usage summary returned by `summarize`.
pub const Summary = struct {
    totals: TokenTotals = .{},
    cost: CostTotals = .{},
    resolution: Resolution = .day,
    daily: []DailyPoint = &.{},
    hourly: []HourlyPoint = &.{},
    rows: []BreakdownRow = &.{},
    providers: [][]const u8 = &.{},
    unlisted_models: [][]const u8 = &.{},
};

/// Maximum number of `usage_ledger` rows scanned by `session_tree_cost`.
pub const SESSION_TREE_ROWS_MAX: u32 = 50_000;

/// Effective USD cost breakdown for one root session and its subagent/subagent subtree.
pub const SessionTreeCost = struct {
    main_usd: f64 = 0,
    subagents_usd: f64 = 0,
    total_usd: f64 = 0,
    priced_calls: u64 = 0,
    unknown_calls: u64 = 0,
};

pub const Error = sqlite.Error || Allocator.Error || error{BadValue};
pub const TreeCostError = sqlite.Error || error{ BadValue, TooManyRows };

/// Up to this many new ledger ids are read in id order, whatever their session; more (the first
/// read of a tree, or a long pause) go through the session indexes.
const NEW_IDS_SCAN_MAX: i64 = 10_000;

const TREE_LIMIT_SQL = " LIMIT " ++
    std.fmt.comptimePrint("{d}", .{SESSION_TREE_ROWS_MAX + 1});
const TREE_COLUMNS_SQL =
    "SELECT session_id, run_id, provider, model, rate_model, speed, model_calls, " ++
    "input_tokens, cache_read_tokens, cache_write_tokens, cache_write_1h_tokens, " ++
    "output_tokens, reported_cost_usd, id, ts_ms FROM usage_ledger WHERE ";
// A unary `+` keeps a term from the choice of an index. Both forms give the same rows in the
// same order, so the sum does not depend on the form.
const TREE_ROWS_WHERE_SQL =
    "(root_session_id = ?1 OR (+root_session_id = '' AND session_id = ?1))";
const TREE_ROWS_BY_SESSION_SQL = TREE_COLUMNS_SQL ++ TREE_ROWS_WHERE_SQL ++
    " AND +id > ?2 ORDER BY +id" ++ TREE_LIMIT_SQL;
const TREE_ROWS_BY_ID_SQL = TREE_COLUMNS_SQL ++
    "id > ?2 AND (+root_session_id = ?1 OR (+root_session_id = '' AND +session_id = ?1))" ++
    " ORDER BY id" ++ TREE_LIMIT_SQL;
const TREE_COUNT_SQL = "SELECT COUNT(*) FROM (SELECT 1 FROM usage_ledger WHERE " ++
    TREE_ROWS_WHERE_SQL ++ TREE_LIMIT_SQL ++ ")";

/// Computes effective USD cost (provider-reported when present, else estimated via `pricer`)
/// split into main session rows (`run_id = ''` and `session_id = root_session_id`) versus
/// subagent/subagent/oracle rows (`run_id != ''` or `session_id != root_session_id`).
pub fn session_tree_cost(
    db: Db,
    pricer: prices.Pricer,
    root_session_id: []const u8,
) TreeCostError!SessionTreeCost {
    var reader: TreeCostReader = .init(pricer, root_session_id);
    defer reader.deinit();
    return reader.read(db);
}

/// The running `session_tree_cost` of one session: each read adds only the ledger rows that
/// are new since the last one. Rows are only inserted, or purged by age. The total starts
/// again from zero when a purge took one of its rows, when a price it used changed, and after
/// an error. A reader serves one session; another session has its own reader.
pub const TreeCostReader = struct {
    /// The caller owns it; it outlives the reader.
    root_session_id: []const u8,
    pricer: prices.CachedPricer,
    cost: SessionTreeCost = .{},
    rows: u32 = 0,
    /// The newest ledger row, of any session, that the total covers. SQLite can give the id of
    /// a purged newest row again, so its presence is checked before each read.
    newest: ?RowKey = null,
    /// The tree's row with the least time: a purge by age that takes a row of the tree takes
    /// this one too.
    oldest: ?RowKey = null,
    /// The last read passed `SESSION_TREE_ROWS_MAX`: count before the rows are priced again.
    over_limit: bool = false,

    const RowKey = struct { id: i64, ts_ms: i64 };

    pub fn init(pricer: prices.Pricer, root_session_id: []const u8) TreeCostReader {
        return .{ .root_session_id = root_session_id, .pricer = .init(pricer) };
    }

    pub fn deinit(reader: *TreeCostReader) void {
        reader.pricer.deinit();
        reader.* = undefined;
    }

    pub fn read(reader: *TreeCostReader, db: Db) TreeCostError!SessionTreeCost {
        if (reader.root_session_id.len == 0) return .{};
        errdefer reader.reset();
        if (reader.over_limit) {
            if (try reader.over_limit_now(db)) return error.TooManyRows;
            reader.over_limit = false;
        }
        if (!try reader.is_current(db)) reader.reset();
        // Read before the rows: a row that lands between the two reads is above this id, and
        // `add_rows` moves `newest` to the last row that it adds.
        const newest = try newest_row(db) orelse return reader.cost;
        const after = if (reader.newest) |row| row.id else 0;
        if (newest.id > after) try reader.add_rows(db, after, newest);
        return reader.cost;
    }

    fn reset(reader: *TreeCostReader) void {
        var fresh: TreeCostReader = .init(reader.pricer.inner, reader.root_session_id);
        fresh.over_limit = reader.over_limit;
        reader.pricer.deinit();
        reader.* = fresh;
    }

    fn is_current(reader: *TreeCostReader, db: Db) sqlite.Error!bool {
        if (reader.newest) |row| {
            if (!try row_exists(db, row)) return false;
        }
        if (reader.oldest) |row| {
            if (!try row_exists(db, row)) return false;
        }
        return reader.pricer.is_current();
    }

    fn row_exists(db: Db, row: RowKey) sqlite.Error!bool {
        var statement = try db.prepare("SELECT 1 FROM usage_ledger WHERE id = ? AND ts_ms = ?");
        defer statement.finalize();
        try statement.bind_int(1, row.id);
        try statement.bind_int(2, row.ts_ms);
        return statement.step();
    }

    fn newest_row(db: Db) sqlite.Error!?RowKey {
        var statement = try db.prepare(
            "SELECT id, ts_ms FROM usage_ledger ORDER BY id DESC LIMIT 1",
        );
        defer statement.finalize();
        if (!try statement.step()) return null;
        return .{ .id = statement.column_int(0), .ts_ms = statement.column_int(1) };
    }

    fn over_limit_now(reader: *const TreeCostReader, db: Db) sqlite.Error!bool {
        var statement = try db.prepare(TREE_COUNT_SQL);
        defer statement.finalize();
        try statement.bind_text(1, reader.root_session_id);
        if (!try statement.step()) return false;
        return statement.column_int(0) > SESSION_TREE_ROWS_MAX;
    }

    fn add_rows(
        reader: *TreeCostReader,
        db: Db,
        after: i64,
        newest: RowKey,
    ) TreeCostError!void {
        var statement = try db.prepare(if (newest.id - after > NEW_IDS_SCAN_MAX)
            TREE_ROWS_BY_SESSION_SQL
        else
            TREE_ROWS_BY_ID_SQL);
        defer statement.finalize();
        try statement.bind_text(1, reader.root_session_id);
        try statement.bind_int(2, after);
        reader.newest = newest;
        while (try statement.step()) {
            if (reader.rows >= SESSION_TREE_ROWS_MAX) {
                reader.over_limit = true;
                return error.TooManyRows;
            }
            reader.rows += 1;
            const row: RowKey = .{
                .id = statement.column_int(13),
                .ts_ms = statement.column_int(14),
            };
            if (row.id > newest.id) reader.newest = row;
            if (reader.oldest == null or row.ts_ms < reader.oldest.?.ts_ms) reader.oldest = row;
            try add_row(&reader.cost, &reader.pricer, reader.root_session_id, statement);
        }
        reader.cost.total_usd = reader.cost.main_usd + reader.cost.subagents_usd;
    }

    fn add_row(
        out: *SessionTreeCost,
        cached_pricer: *prices.CachedPricer,
        root_session_id: []const u8,
        statement: sqlite.Statement,
    ) error{BadValue}!void {
        const session_id = statement.column_text(0);
        const run_id = statement.column_text(1);
        const provider = statement.column_text(2);
        const model = statement.column_text(3);
        const rate_model = statement.column_text(4);
        const speed = std.meta.stringToEnum(
            prices.Speed,
            statement.column_text(5),
        ) orelse return error.BadValue;
        const model_calls = cast_u32(statement.column_int(6)) orelse return error.BadValue;
        const input_tokens = cast_u64(statement.column_int(7)) orelse return error.BadValue;
        const cache_read_tokens = cast_u64(statement.column_int(8)) orelse return error.BadValue;
        const cache_write_tokens = cast_u64(statement.column_int(9)) orelse
            return error.BadValue;
        const cache_write_1h_tokens = cast_u64(statement.column_int(10)) orelse
            return error.BadValue;
        const output_tokens = cast_u64(statement.column_int(11)) orelse return error.BadValue;
        const reported_cost_usd: ?f64 = if (statement.column_type(12) == .null)
            null
        else
            statement.column_float(12);

        const bd = cached_pricer.breakdown(provider, model, .{
            .tokens = .{
                .input = input_tokens,
                .output = output_tokens,
                .cache_read = cache_read_tokens,
                .cache_write = cache_write_tokens,
                .cache_write_1h = cache_write_1h_tokens,
            },
            .model_calls = model_calls,
            .reported_cost_usd = reported_cost_usd,
            .speed = speed,
            .rate_model = if (rate_model.len > 0) rate_model else null,
        });

        const calls: u64 = model_calls;
        const is_main = run_id.len == 0 and std.mem.eql(u8, session_id, root_session_id);
        switch (bd.source) {
            .provider_reported, .model_priced => {
                if (is_main) {
                    out.main_usd += bd.total;
                } else {
                    out.subagents_usd += bd.total;
                }
                out.priced_calls +|= calls;
            },
            .unpriced => {
                out.unknown_calls +|= calls;
            },
        }
    }
};

const BucketState = struct {
    key: []const u8,
    label: []const u8,
    provider: []const u8,
    totals: TokenTotals = .{},
    cost: CostTotals = .{},
    sessions: std.hash_map.String(void) = .empty,
    projects: std.hash_map.String(void) = .empty,
};

/// Aggregates `usage_ledger` rows matching `query`, pricing each row through `pricer`.
/// All returned slices and strings are allocated in `arena`.
pub fn summarize(
    db: Db,
    arena: Allocator,
    pricer: prices.Pricer,
    query: Query,
) Error!Summary {
    switch (query.scope) {
        .global => {},
        .project => |project_id| if (project_id.len == 0) return .{},
        .session => |s| if (s.session_id.len == 0) return .{},
    }
    const cutoff = query.window.cutoff_ms(query.now_ms);
    var sql: std.ArrayList(u8) = .empty;
    try sql.appendSlice(
        arena,
        "SELECT ts_ms, project_id, project_path, session_id, provider, model, rate_model, " ++
            "kind, speed, model_calls, input_tokens, cache_read_tokens, cache_write_tokens, " ++
            "cache_write_1h_tokens, output_tokens, reasoning_tokens, reported_cost_usd " ++
            "FROM usage_ledger WHERE 1 = 1",
    );
    if (cutoff != null) try sql.appendSlice(arena, " AND ts_ms >= ?");
    switch (query.scope) {
        .global => {},
        .project => try sql.appendSlice(arena, " AND project_id = ?"),
        .session => |s| {
            if (s.include_subagents) {
                try sql.appendSlice(arena, " AND (root_session_id = ? OR session_id = ?)");
            } else {
                try sql.appendSlice(arena, " AND session_id = ?");
            }
        },
    }
    if (query.provider != null) try sql.appendSlice(arena, " AND provider = ?");
    if (query.model != null) try sql.appendSlice(arena, " AND model = ?");
    if (!query.include_summaries) try sql.appendSlice(arena, " AND kind != 'summary'");

    var statement = try db.prepare(sql.items);
    defer statement.finalize();
    var param: u32 = 1;
    if (cutoff) |c| {
        try statement.bind_int(param, c);
        param += 1;
    }
    switch (query.scope) {
        .global => {},
        .project => |project_id| {
            try statement.bind_text(param, project_id);
            param += 1;
        },
        .session => |s| {
            try statement.bind_text(param, s.session_id);
            param += 1;
            if (s.include_subagents) {
                try statement.bind_text(param, s.session_id);
                param += 1;
            }
        },
    }
    if (query.provider) |prov| {
        try statement.bind_text(param, prov);
        param += 1;
    }
    if (query.model) |model_filter| {
        try statement.bind_text(param, model_filter);
        param += 1;
    }

    var cached_pricer: prices.CachedPricer = .init(pricer);
    defer cached_pricer.deinit();

    const resolution: Resolution = if (query.window == .h24) .hour else .day;
    var totals: TokenTotals = .{};
    var cost: CostTotals = .{};
    var all_sessions: std.hash_map.String(void) = .empty;
    var all_projects: std.hash_map.String(void) = .empty;
    var providers_set: std.hash_map.String(void) = .empty;
    var unlisted_set: std.hash_map.String(void) = .empty;
    var daily_map: std.hash_map.String(DailyPoint) = .empty;
    var hourly_map: std.hash_map.String(HourlyPoint) = .empty;
    var buckets: std.hash_map.String(BucketState) = .empty;

    while (try statement.step()) {
        const ts_ms = statement.column_int(0);
        const project_id = statement.column_text(1);
        const project_path = statement.column_text(2);
        const session_id = statement.column_text(3);
        const provider = statement.column_text(4);
        const model = statement.column_text(5);
        const rate_model = statement.column_text(6);
        const kind = std.meta.stringToEnum(
            usage_ledger.RecordKind,
            statement.column_text(7),
        ) orelse return error.BadValue;
        const speed = std.meta.stringToEnum(
            prices.Speed,
            statement.column_text(8),
        ) orelse return error.BadValue;
        const model_calls = cast_u32(statement.column_int(9)) orelse return error.BadValue;
        const input_tokens = cast_u64(statement.column_int(10)) orelse return error.BadValue;
        const cache_read_tokens = cast_u64(statement.column_int(11)) orelse return error.BadValue;
        const cache_write_tokens = cast_u64(statement.column_int(12)) orelse
            return error.BadValue;
        const cache_write_1h_tokens = cast_u64(statement.column_int(13)) orelse
            return error.BadValue;
        const output_tokens = cast_u64(statement.column_int(14)) orelse return error.BadValue;
        const reasoning_tokens = cast_u64(statement.column_int(15)) orelse return error.BadValue;
        const reported_cost_usd: ?f64 = if (statement.column_type(16) == .null)
            null
        else
            statement.column_float(16);

        const row_tokens = input_tokens +| cache_read_tokens +| cache_write_tokens +|
            output_tokens;
        const bd = cached_pricer.breakdown(provider, model, .{
            .tokens = .{
                .input = input_tokens,
                .output = output_tokens,
                .cache_read = cache_read_tokens,
                .cache_write = cache_write_tokens,
                .cache_write_1h = cache_write_1h_tokens,
            },
            .model_calls = model_calls,
            .reported_cost_usd = reported_cost_usd,
            .speed = speed,
            .rate_model = if (rate_model.len > 0) rate_model else null,
        });

        add_tokens(
            &totals,
            input_tokens,
            cache_read_tokens,
            cache_write_tokens,
            cache_write_1h_tokens,
            output_tokens,
            reasoning_tokens,
            row_tokens,
            model_calls,
            bd.source,
        );
        add_cost(&cost, bd, kind);

        if (session_id.len > 0) try put_unique(arena, &all_sessions, session_id);
        if (project_id.len > 0) try put_unique(arena, &all_projects, project_id);
        if (provider.len > 0) try put_unique(arena, &providers_set, provider);
        if (bd.source == .unpriced and model.len > 0) {
            try put_unique(arena, &unlisted_set, model);
        }

        const day_ymd = format_day_ymd(ts_ms, query.tz_offset_min);
        const hour_iso = format_hour_iso(ts_ms, query.tz_offset_min);
        const daily_key = try std.mem.concat(arena, u8, &.{ &day_ymd, "\x00", provider });
        const daily_entry = try daily_map.getOrPut(arena, daily_key);
        if (!daily_entry.found_existing) {
            daily_entry.value_ptr.* = .{
                .day_ymd = day_ymd,
                .provider = try arena.dupe(u8, provider),
            };
        }
        daily_entry.value_ptr.total_tokens +|= row_tokens;
        daily_entry.value_ptr.cost_usd += bd.total;
        daily_entry.value_ptr.cache_savings_usd += bd.cache_savings;
        daily_entry.value_ptr.records += 1;

        if (resolution == .hour) {
            const hourly_key = try std.mem.concat(arena, u8, &.{ &hour_iso, "\x00", provider });
            const hourly_entry = try hourly_map.getOrPut(arena, hourly_key);
            if (!hourly_entry.found_existing) {
                hourly_entry.value_ptr.* = .{
                    .hour_iso = hour_iso,
                    .provider = try arena.dupe(u8, provider),
                };
            }
            hourly_entry.value_ptr.total_tokens +|= row_tokens;
            hourly_entry.value_ptr.cost_usd += bd.total;
            hourly_entry.value_ptr.cache_savings_usd += bd.cache_savings;
            hourly_entry.value_ptr.records += 1;
        }

        const bucket_key = try make_bucket_key(
            arena,
            query.group_by,
            kind,
            provider,
            model,
            &day_ymd,
            &hour_iso,
            project_id,
            session_id,
        );
        const bucket_entry = try buckets.getOrPut(arena, bucket_key);
        if (!bucket_entry.found_existing) {
            const meta = try make_bucket_meta(
                arena,
                query.group_by,
                kind,
                provider,
                model,
                &day_ymd,
                &hour_iso,
                project_id,
                project_path,
                session_id,
            );
            bucket_entry.value_ptr.* = .{
                .key = bucket_key,
                .label = meta.label,
                .provider = meta.provider,
            };
        }
        const bucket = bucket_entry.value_ptr;
        add_tokens(
            &bucket.totals,
            input_tokens,
            cache_read_tokens,
            cache_write_tokens,
            cache_write_1h_tokens,
            output_tokens,
            reasoning_tokens,
            row_tokens,
            model_calls,
            bd.source,
        );
        add_cost(&bucket.cost, bd, kind);
        if (session_id.len > 0) try put_unique(arena, &bucket.sessions, session_id);
        if (project_id.len > 0) try put_unique(arena, &bucket.projects, project_id);
    }

    totals.sessions_count = all_sessions.count();
    totals.projects_count = all_projects.count();

    const daily = try arena.alloc(DailyPoint, daily_map.count());
    {
        var it = daily_map.valueIterator();
        var i: usize = 0;
        while (it.next()) |point| : (i += 1) daily[i] = point.*;
    }
    std.mem.sort(DailyPoint, daily, {}, daily_less_than);

    const hourly = try arena.alloc(HourlyPoint, hourly_map.count());
    {
        var it = hourly_map.valueIterator();
        var i: usize = 0;
        while (it.next()) |point| : (i += 1) hourly[i] = point.*;
    }
    std.mem.sort(HourlyPoint, hourly, {}, hourly_less_than);

    const rows = try arena.alloc(BreakdownRow, buckets.count());
    {
        var it = buckets.valueIterator();
        var i: usize = 0;
        while (it.next()) |b| : (i += 1) {
            var row_totals = b.totals;
            row_totals.sessions_count = b.sessions.count();
            row_totals.projects_count = b.projects.count();
            rows[i] = .{
                .key = b.key,
                .label = b.label,
                .provider = b.provider,
                .totals = row_totals,
                .cost = b.cost,
                .records = row_totals.records,
                .sessions_count = row_totals.sessions_count,
            };
        }
    }
    std.mem.sort(BreakdownRow, rows, {}, row_less_than);

    const providers = try sorted_keys(arena, &providers_set);
    const unlisted_models = try sorted_keys(arena, &unlisted_set);

    return .{
        .totals = totals,
        .cost = cost,
        .resolution = resolution,
        .daily = daily,
        .hourly = hourly,
        .rows = rows,
        .providers = providers,
        .unlisted_models = unlisted_models,
    };
}

/// Formats UTC milliseconds plus `tz_offset_min` minutes into civil `YYYY-MM-DD`.
pub fn format_day_ymd(ts_ms: i64, tz_offset_min: i32) [10]u8 {
    const offset_ms: i64 = @as(i64, tz_offset_min) * 60_000;
    const local_ms = ts_ms +| offset_ms;
    const days: i64 = @divFloor(local_ms, DAY_MS);
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y_raw: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u64 = doy - (153 * mp + 2) / 5 + 1;
    const m: u64 = if (mp < 10) mp + 3 else mp - 9;
    const y: i64 = y_raw + @as(i64, if (m <= 2) 1 else 0);
    const y_clamped: u32 = @intCast(std.math.clamp(y, 0, 9999));
    var buf: [10]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{ y_clamped, m, d }) catch unreachable;
    return buf;
}

/// Formats UTC milliseconds plus `tz_offset_min` minutes into local `YYYY-MM-DDTHH:00`.
pub fn format_hour_iso(ts_ms: i64, tz_offset_min: i32) [16]u8 {
    const offset_ms: i64 = @as(i64, tz_offset_min) * 60_000;
    const local_ms = ts_ms +| offset_ms;
    const day_ymd = format_day_ymd(ts_ms, tz_offset_min);
    const ms_in_day: u64 = @intCast(@mod(local_ms, DAY_MS));
    const hour: u64 = ms_in_day / @as(u64, HOUR_MS);
    var buf: [16]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{s}T{d:0>2}:00", .{ &day_ymd, hour }) catch unreachable;
    return buf;
}

/// Encodes `summary` as deterministic compact JSON into `writer`.
pub fn encode_json(summary: Summary, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"totals\":");
    try write_token_totals(writer, summary.totals);
    try writer.writeAll(",\"cost\":");
    try write_cost_totals(writer, summary.cost);
    try writer.writeAll(",\"resolution\":");
    try write_json_string(writer, @tagName(summary.resolution));
    try writer.writeAll(",\"daily\":[");
    for (summary.daily, 0..) |point, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"day_ymd\":");
        try write_json_string(writer, &point.day_ymd);
        try writer.writeAll(",\"provider\":");
        try write_json_string(writer, point.provider);
        try writer.print(",\"total_tokens\":{d},\"cost_usd\":", .{point.total_tokens});
        try write_json_float(writer, point.cost_usd);
        try writer.writeAll(",\"cache_savings_usd\":");
        try write_json_float(writer, point.cache_savings_usd);
        try writer.print(",\"records\":{d}}}", .{point.records});
    }
    try writer.writeAll("],\"hourly\":[");
    for (summary.hourly, 0..) |point, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"hour_iso\":");
        try write_json_string(writer, &point.hour_iso);
        try writer.writeAll(",\"provider\":");
        try write_json_string(writer, point.provider);
        try writer.print(",\"total_tokens\":{d},\"cost_usd\":", .{point.total_tokens});
        try write_json_float(writer, point.cost_usd);
        try writer.writeAll(",\"cache_savings_usd\":");
        try write_json_float(writer, point.cache_savings_usd);
        try writer.print(",\"records\":{d}}}", .{point.records});
    }
    try writer.writeAll("],\"rows\":[");
    for (summary.rows, 0..) |row, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"key\":");
        try write_json_string(writer, row.key);
        try writer.writeAll(",\"label\":");
        try write_json_string(writer, row.label);
        try writer.writeAll(",\"provider\":");
        try write_json_string(writer, row.provider);
        try writer.writeAll(",\"totals\":");
        try write_token_totals(writer, row.totals);
        try writer.writeAll(",\"cost\":");
        try write_cost_totals(writer, row.cost);
        try writer.print(
            ",\"records\":{d},\"sessions_count\":{d}}}",
            .{ row.records, row.sessions_count },
        );
    }
    try writer.writeAll("],\"providers\":[");
    for (summary.providers, 0..) |prov, i| {
        if (i > 0) try writer.writeByte(',');
        try write_json_string(writer, prov);
    }
    try writer.writeAll("],\"unlisted_models\":[");
    for (summary.unlisted_models, 0..) |m, i| {
        if (i > 0) try writer.writeByte(',');
        try write_json_string(writer, m);
    }
    try writer.writeAll("]}");
}

fn write_token_totals(w: *std.Io.Writer, t: TokenTotals) std.Io.Writer.Error!void {
    try w.print(
        "{{\"input_tokens\":{d},\"cache_read_tokens\":{d},\"cache_write_tokens\":{d}," ++
            "\"cache_write_1h_tokens\":{d},\"output_tokens\":{d},\"reasoning_tokens\":{d}," ++
            "\"total_tokens\":{d},\"model_calls\":{d},\"records\":{d}," ++
            "\"unpriced_records\":{d},\"unpriced_tokens\":{d}," ++
            "\"sessions_count\":{d},\"projects_count\":{d}}}",
        .{
            t.input_tokens,
            t.cache_read_tokens,
            t.cache_write_tokens,
            t.cache_write_1h_tokens,
            t.output_tokens,
            t.reasoning_tokens,
            t.total_tokens,
            t.model_calls,
            t.records,
            t.unpriced_records,
            t.unpriced_tokens,
            t.sessions_count,
            t.projects_count,
        },
    );
}

fn write_cost_totals(w: *std.Io.Writer, c: CostTotals) std.Io.Writer.Error!void {
    try w.writeAll("{\"total\":");
    try write_json_float(w, c.total);
    try w.writeAll(",\"input\":");
    try write_json_float(w, c.input);
    try w.writeAll(",\"cache_read\":");
    try write_json_float(w, c.cache_read);
    try w.writeAll(",\"cache_write\":");
    try write_json_float(w, c.cache_write);
    try w.writeAll(",\"output\":");
    try write_json_float(w, c.output);
    try w.writeAll(",\"other\":");
    try write_json_float(w, c.other);
    try w.writeAll(",\"cache_savings\":");
    try write_json_float(w, c.cache_savings);
    try w.writeAll(",\"speed_premium\":");
    try write_json_float(w, c.speed_premium);
    try w.writeAll(",\"provider_reported_usd\":");
    try write_json_float(w, c.provider_reported_usd);
    try w.writeAll(",\"estimated_usd\":");
    try write_json_float(w, c.estimated_usd);
    try w.writeAll(",\"summary_cost_usd\":");
    try write_json_float(w, c.summary_cost_usd);
    try w.writeByte('}');
}

fn write_json_float(w: *std.Io.Writer, value: f64) std.Io.Writer.Error!void {
    const clean = if (std.math.isFinite(value)) value else 0.0;
    try w.print("{d}", .{clean});
}

fn write_json_string(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('"');
    for (text) |byte| switch (byte) {
        '"' => try w.writeAll("\\\""),
        '\\' => try w.writeAll("\\\\"),
        '\n' => try w.writeAll("\\n"),
        '\r' => try w.writeAll("\\r"),
        '\t' => try w.writeAll("\\t"),
        0x08 => try w.writeAll("\\b"),
        0x0c => try w.writeAll("\\f"),
        0x00...0x07, 0x0b, 0x0e...0x1f => try w.print("\\u{x:0>4}", .{byte}),
        else => try w.writeByte(byte),
    };
    try w.writeByte('"');
}

fn add_tokens(
    dst: *TokenTotals,
    input_tokens: u64,
    cache_read_tokens: u64,
    cache_write_tokens: u64,
    cache_write_1h_tokens: u64,
    output_tokens: u64,
    reasoning_tokens: u64,
    total_tokens: u64,
    model_calls: u32,
    source: prices.CostSource,
) void {
    dst.input_tokens +|= input_tokens;
    dst.cache_read_tokens +|= cache_read_tokens;
    dst.cache_write_tokens +|= cache_write_tokens;
    dst.cache_write_1h_tokens +|= cache_write_1h_tokens;
    dst.output_tokens +|= output_tokens;
    dst.reasoning_tokens +|= reasoning_tokens;
    dst.total_tokens +|= total_tokens;
    dst.model_calls +|= model_calls;
    dst.records += 1;
    if (source == .unpriced) {
        dst.unpriced_records += 1;
        dst.unpriced_tokens +|= total_tokens;
    }
}

fn add_cost(dst: *CostTotals, bd: prices.CostBreakdown, kind: usage_ledger.RecordKind) void {
    dst.total += bd.total;
    dst.cache_savings += bd.cache_savings;
    dst.speed_premium += bd.speed_premium;
    switch (kind) {
        .conversation => {
            dst.input += bd.input;
            dst.cache_read += bd.cache_read;
            dst.cache_write += bd.cache_write;
            dst.output += bd.output;
            dst.other += bd.other;
        },
        .summary, .keepwarm, .tool => {
            dst.other += bd.total;
            dst.summary_cost_usd += bd.total;
        },
    }
    switch (bd.source) {
        .provider_reported => dst.provider_reported_usd += bd.total,
        .model_priced => dst.estimated_usd += bd.total,
        .unpriced => {},
    }
}

const BucketMeta = struct {
    label: []const u8,
    provider: []const u8,
};

fn make_bucket_key(
    arena: Allocator,
    group_by: GroupBy,
    kind: usage_ledger.RecordKind,
    provider: []const u8,
    model: []const u8,
    day_ymd: []const u8,
    hour_iso: []const u8,
    project_id: []const u8,
    session_id: []const u8,
) Allocator.Error![]const u8 {
    return switch (group_by) {
        .model => switch (kind) {
            .conversation => std.mem.concat(arena, u8, &.{ provider, "/", model }),
            .summary, .keepwarm, .tool => arena.dupe(u8, SUMMARY_GROUP_LABEL),
        },
        .day => arena.dupe(u8, day_ymd),
        .hour => arena.dupe(u8, hour_iso),
        .project => arena.dupe(u8, project_id),
        .session => arena.dupe(u8, session_id),
        .provider => arena.dupe(u8, provider),
    };
}

fn make_bucket_meta(
    arena: Allocator,
    group_by: GroupBy,
    kind: usage_ledger.RecordKind,
    provider: []const u8,
    model: []const u8,
    day_ymd: []const u8,
    hour_iso: []const u8,
    project_id: []const u8,
    project_path: []const u8,
    session_id: []const u8,
) Allocator.Error!BucketMeta {
    return switch (group_by) {
        .model => switch (kind) {
            .conversation => .{
                .label = try arena.dupe(u8, model),
                .provider = try arena.dupe(u8, provider),
            },
            .summary, .keepwarm, .tool => .{
                .label = try arena.dupe(u8, SUMMARY_GROUP_LABEL),
                .provider = "",
            },
        },
        .day => .{ .label = try arena.dupe(u8, day_ymd), .provider = "" },
        .hour => .{ .label = try arena.dupe(u8, hour_iso), .provider = "" },
        .project => .{
            .label = try arena.dupe(
                u8,
                if (project_path.len > 0)
                    project_path
                else if (project_id.len > 0)
                    project_id
                else
                    "(none)",
            ),
            .provider = "",
        },
        .session => .{
            .label = try arena.dupe(u8, if (session_id.len > 0) session_id else "(none)"),
            .provider = "",
        },
        .provider => .{
            .label = try arena.dupe(u8, provider),
            .provider = try arena.dupe(u8, provider),
        },
    };
}

fn put_unique(
    arena: Allocator,
    set: *std.hash_map.String(void),
    text: []const u8,
) Allocator.Error!void {
    if (set.contains(text)) return;
    try set.put(arena, try arena.dupe(u8, text), {});
}

fn sorted_keys(
    arena: Allocator,
    set: *const std.hash_map.String(void),
) Allocator.Error![][]const u8 {
    const items = try arena.alloc([]const u8, set.count());
    var it = set.keyIterator();
    var i: usize = 0;
    while (it.next()) |key| : (i += 1) items[i] = key.*;
    std.mem.sort([]const u8, items, {}, string_less_than);
    return items;
}

fn cast_u64(value: i64) ?u64 {
    return std.math.cast(u64, value);
}

fn cast_u32(value: i64) ?u32 {
    return std.math.cast(u32, value);
}

fn string_less_than(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn daily_less_than(_: void, a: DailyPoint, b: DailyPoint) bool {
    const day_order = std.mem.order(u8, &a.day_ymd, &b.day_ymd);
    if (day_order != .eq) return day_order == .lt;
    return std.mem.order(u8, a.provider, b.provider) == .lt;
}

fn hourly_less_than(_: void, a: HourlyPoint, b: HourlyPoint) bool {
    const hour_order = std.mem.order(u8, &a.hour_iso, &b.hour_iso);
    if (hour_order != .eq) return hour_order == .lt;
    return std.mem.order(u8, a.provider, b.provider) == .lt;
}

fn row_less_than(_: void, a: BreakdownRow, b: BreakdownRow) bool {
    if (a.cost.total != b.cost.total) return a.cost.total > b.cost.total;
    if (a.totals.total_tokens != b.totals.total_tokens) {
        return a.totals.total_tokens > b.totals.total_tokens;
    }
    return std.mem.order(u8, a.key, b.key) == .lt;
}
