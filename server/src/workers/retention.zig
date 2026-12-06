//! Retention pass for stored worker artifacts using the `retention_days` setting.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const settings_table = @import("../settings/table.zig");
const settings_layers = @import("../settings/layers.zig");
const branch_ledger = @import("branch_ledger.zig");

pub const Db = sqlite.Db;
pub const Error = branch_ledger.Error;
pub const PruneOutcome = branch_ledger.PruneOutcome;

/// Options for one bounded retention prune pass.
pub const PruneOptions = struct {
    /// Explicit age limit in milliseconds; null reads `retention_days` from `db` (default 30d).
    max_age_ms: ?i64 = null,
    /// Maximum total bytes across all stored bundles before oldest-first pruning.
    max_total_bytes: u64 = branch_ledger.BUNDLE_TOTAL_BYTES_MAX,
    /// Maximum items deleted in one pass.
    max_deletes: u32 = branch_ledger.PRUNE_PASS_MAX,
};

/// Converts a positive day count into milliseconds.
pub fn max_age_ms_for(days: u32) i64 {
    const safe_days: u32 = if (days > 0) days else settings_table.RETENTION_DEFAULT_DAYS;
    return @as(i64, safe_days) * std.time.ms_per_day;
}

/// Reads `retention_days` from `db`'s `setting` table; missing or invalid returns default (30).
pub fn read_retention_days(db: Db) Error!u32 {
    if (!try setting_table_exists(db)) return settings_table.RETENTION_DEFAULT_DAYS;
    var stmt = try db.prepare("SELECT value FROM setting WHERE key = ?1 LIMIT 1");
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(settings_table.Key.retention_days));
    if (!try stmt.step()) return settings_table.RETENTION_DEFAULT_DAYS;
    const raw = std.mem.trim(u8, stmt.column_text(0), &std.ascii.whitespace);
    const days = std.fmt.parseInt(u32, raw, 10) catch return settings_table.RETENTION_DEFAULT_DAYS;
    return if (days > 0) days else settings_table.RETENTION_DEFAULT_DAYS;
}

/// Runs one bounded retention prune pass using `retention_days` from `db` (default 30 days)
/// and the 2 GiB bundle total cap.
pub fn prune_pass(db: Db, io: Io, arena: Allocator, now_ms: i64) Error!PruneOutcome {
    return prune_pass_with(db, io, arena, now_ms, .{});
}

/// Runs one bounded retention prune pass with optional overrides.
pub fn prune_pass_with(
    db: Db,
    io: Io,
    arena: Allocator,
    now_ms: i64,
    options: PruneOptions,
) Error!PruneOutcome {
    const max_age_ms = options.max_age_ms orelse max_age_ms_for(try read_retention_days(db));
    return branch_ledger.prune_bundles(db, io, arena, now_ms, .{
        .max_age_ms = max_age_ms,
        .max_total_bytes = options.max_total_bytes,
        .max_deletes = options.max_deletes,
    });
}

fn setting_table_exists(db: Db) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'setting' LIMIT 1",
    );
    defer stmt.finalize();
    return stmt.step();
}

const testing = std.testing;

test "workers retention: KEEP-A13 changed retention_days setting changes age limit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Settings layer parses retention_days (default 30, overridden to 7).
    var stack: settings_layers.Stack = .initFill(.{});
    try testing.expectEqual(@as(u32, 30), try settings_layers.retention_days(arena, &stack));
    const local_members = [_]settings_layers.Member{
        .{ .key = @tagName(settings_table.Key.retention_days), .value = "7" },
    };
    stack.set(.project, .{ .members = &local_members });
    try testing.expectEqual(@as(u32, 7), try settings_layers.retention_days(arena, &stack));

    // 2. prune_pass reads retention_days from project.db setting table.
    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const db_path = try std.fs.path.joinZ(arena, &.{ root, "project.db" });
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    const now_ms: i64 = 100 * std.time.ms_per_day;
    const at_10d = now_ms - 10 * std.time.ms_per_day;

    const run_dir = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "runs", "yw_ret_1" });
    try Io.Dir.cwd().createDirPath(io, run_dir);
    var bbuf: [branch_ledger.BUNDLE_PATH_MAX]u8 = undefined;
    const bpath = branch_ledger.bundle_path_for(&bbuf, root, "yw_ret_1") orelse
        return error.PathTooLong;
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = bpath, .data = "bundle-bytes" });

    try branch_ledger.record_run_end(db, "yw_ret_1", "ymir/ret-1", "sha_ret", 1, at_10d);
    try testing.expect(try branch_ledger.set_bundle(db, "yw_ret_1", bpath));
    try testing.expect(try branch_ledger.set_disposition(
        db,
        io,
        "yw_ret_1",
        .rejected,
        "sup:s1",
        "10 days old",
        at_10d,
    ));

    // Default 30 days: 10-day-old bundle is kept.
    const kept = try prune_pass(db, io, arena, now_ms);
    try testing.expectEqual(@as(u32, 0), kept.pruned);

    // Lower setting to 7 days: 10-day-old bundle is now pruned with reason .age.
    try db.exec(
        "INSERT OR REPLACE INTO setting (key, value, at) VALUES ('retention_days', '7', 1)",
    );
    const pruned = try prune_pass(db, io, arena, now_ms);
    try testing.expectEqual(@as(u32, 1), pruned.pruned);
    try testing.expectEqual(@as(u64, 12), pruned.bytes_freed);

    const events = try branch_ledger.list_events(db, arena, "yw_ret_1");
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(branch_ledger.PruneReason.age, events[0].reason);
}
