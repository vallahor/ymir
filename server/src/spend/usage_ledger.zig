//! Global usage ledger in `ymir.db`'s `usage_ledger` table.
//!
//! Each row captures one model turn, summary, keepwarm, or tool usage event with token counts,
//! optional provider-reported cost, and an optional idempotency key (`dedupe_key`) so retries
//! and replays never double-count spend.

const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const prices = @import("prices.zig");

const Db = sqlite.Db;

/// Category of a recorded usage event.
pub const RecordKind = enum { conversation, summary, keepwarm, tool };

/// Inference speed tier of a recorded usage event.
pub const Speed = prices.Speed;

pub const Error = sqlite.Error || error{BadValue};

/// One usage event to record in `usage_ledger`.
pub const Entry = struct {
    ts_ms: i64,
    project_id: []const u8 = "",
    project_path: []const u8 = "",
    session_id: []const u8 = "",
    root_session_id: []const u8 = "",
    run_id: []const u8 = "",
    provider: []const u8,
    model: []const u8,
    rate_model: []const u8 = "",
    kind: RecordKind = .conversation,
    speed: Speed = .standard,
    model_calls: u32 = 1,
    tokens: prices.Tokens = .{},
    reasoning_tokens: u64 = 0,
    reported_cost_usd: ?f64 = null,
    dedupe_key: ?[]const u8 = null,
};

const INSERT_SQL =
    "INSERT OR IGNORE INTO usage_ledger (" ++
    "ts_ms, project_id, project_path, session_id, root_session_id, run_id, " ++
    "provider, model, rate_model, kind, speed, model_calls, " ++
    "input_tokens, cache_read_tokens, cache_write_tokens, cache_write_1h_tokens, " ++
    "output_tokens, reasoning_tokens, reported_cost_usd, dedupe_key" ++
    ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)";

/// Appends one usage event to `usage_ledger`. Uses `INSERT OR IGNORE` on `dedupe_key` so
/// retries and replays never double-count. Returns true when a new row was inserted.
pub fn record(db: Db, entry: Entry) Error!bool {
    if (!identity_valid(entry.provider) or !identity_valid(entry.model)) return error.BadValue;
    if (entry.tokens.cache_write_1h > entry.tokens.cache_write) return error.BadValue;
    if (entry.reported_cost_usd) |cost| {
        if (!std.math.isFinite(cost) or cost < 0.0) return error.BadValue;
    }
    const input_i = std.math.cast(i64, entry.tokens.input) orelse return error.BadValue;
    const cache_read_i = std.math.cast(i64, entry.tokens.cache_read) orelse return error.BadValue;
    const cache_write_i = std.math.cast(i64, entry.tokens.cache_write) orelse
        return error.BadValue;
    const cache_write_1h_i = std.math.cast(i64, entry.tokens.cache_write_1h) orelse
        return error.BadValue;
    const output_i = std.math.cast(i64, entry.tokens.output) orelse return error.BadValue;
    const reasoning_i = std.math.cast(i64, entry.reasoning_tokens) orelse return error.BadValue;

    db.lock();
    defer db.unlock();
    var statement = try db.prepare(INSERT_SQL);
    defer statement.finalize();
    try statement.bind_int(1, entry.ts_ms);
    try statement.bind_text(2, entry.project_id);
    try statement.bind_text(3, entry.project_path);
    try statement.bind_text(4, entry.session_id);
    try statement.bind_text(5, entry.root_session_id);
    try statement.bind_text(6, entry.run_id);
    try statement.bind_text(7, entry.provider);
    try statement.bind_text(8, entry.model);
    try statement.bind_text(9, entry.rate_model);
    try statement.bind_text(10, @tagName(entry.kind));
    try statement.bind_text(11, @tagName(entry.speed));
    try statement.bind_int(12, @intCast(entry.model_calls));
    try statement.bind_int(13, input_i);
    try statement.bind_int(14, cache_read_i);
    try statement.bind_int(15, cache_write_i);
    try statement.bind_int(16, cache_write_1h_i);
    try statement.bind_int(17, output_i);
    try statement.bind_int(18, reasoning_i);
    if (entry.reported_cost_usd) |cost| {
        try statement.bind_float(19, cost);
    } else {
        try statement.bind_null(19);
    }
    if (entry.dedupe_key) |key| {
        if (key.len > 0) {
            try statement.bind_text(20, key);
        } else {
            try statement.bind_null(20);
        }
    } else {
        try statement.bind_null(20);
    }
    _ = try statement.step();
    return db.changes() > 0;
}

/// Removes ledger rows with `ts_ms < cutoff_ms`. Returns the number of deleted rows.
pub fn prune_before(db: Db, cutoff_ms: i64) sqlite.Error!u64 {
    db.lock();
    defer db.unlock();
    var statement = try db.prepare("DELETE FROM usage_ledger WHERE ts_ms < ?");
    defer statement.finalize();
    try statement.bind_int(1, cutoff_ms);
    _ = try statement.step();
    return @intCast(@max(@as(i64, 0), db.changes()));
}

fn identity_valid(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len > 0 and std.mem.findScalar(u8, text, 0) == null;
}
