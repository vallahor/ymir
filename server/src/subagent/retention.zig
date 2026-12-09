//! Retention pass for stored subagent artifacts using the `retention_days` setting.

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
pub const PruneOptions = branch_ledger.PruneOptions;
pub const PruneOutcome = branch_ledger.PruneOutcome;

/// Minimum interval between repeated over-limit non-prunable bundle warnings (1 hour).
pub const OVER_LIMIT_WARN_INTERVAL_MS: i64 = std.time.ms_per_hour;

/// Converts a positive day count into milliseconds.
pub fn max_age_ms_for(days: u32) i64 {
    const safe_days: u32 = if (days > 0) days else settings_table.RETENTION_DEFAULT_DAYS;
    return @as(i64, safe_days) * std.time.ms_per_day;
}

/// Returns true when the over-limit non-prunable warning should be logged at `now_ms`.
pub fn should_warn_over_limit(last_warn_ms: i64, now_ms: i64) bool {
    return last_warn_ms == 0 or now_ms - last_warn_ms >= OVER_LIMIT_WARN_INTERVAL_MS;
}

/// Runs one bounded retention prune pass using `options`.
pub fn prune_pass(
    db: Db,
    io: Io,
    project_root: []const u8,
    arena: Allocator,
    now_ms: i64,
    options: PruneOptions,
) Error!PruneOutcome {
    return branch_ledger.prune_bundles(db, io, project_root, arena, now_ms, options);
}

const testing = std.testing;

test "subagents retention: KEEP-A13 changed retention_days setting changes age limit" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 1. Settings layer parses retention_days (default 30, overridden to 7).
    var stack: settings_layers.Stack = .initFill(.{});
    const default_days = try settings_layers.retention_days(arena, &stack);
    try testing.expectEqual(@as(u32, 30), default_days);
    const local_members = [_]settings_layers.Member{
        .{ .key = @tagName(settings_table.Key.retention_days), .value = "7" },
    };
    stack.set(.project, .{ .members = &local_members });
    const custom_days = try settings_layers.retention_days(arena, &stack);
    try testing.expectEqual(@as(u32, 7), custom_days);

    // 2. prune_pass applies the age limit supplied via PruneOptions.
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
    const kept = try prune_pass(db, io, root, arena, now_ms, .{
        .max_age_ms = max_age_ms_for(default_days),
    });
    try testing.expectEqual(@as(u32, 0), kept.pruned);

    // Lower setting to 7 days: 10-day-old bundle is now pruned with reason .age.
    const pruned = try prune_pass(db, io, root, arena, now_ms, .{
        .max_age_ms = max_age_ms_for(custom_days),
    });
    try testing.expectEqual(@as(u32, 1), pruned.pruned);
    try testing.expectEqual(@as(u64, 12), pruned.bytes_freed);

    const events = try branch_ledger.list_events(db, arena, "yw_ret_1");
    try testing.expectEqual(@as(usize, 1), events.len);
    try testing.expectEqual(branch_ledger.PruneReason.age, events[0].reason);
}

test "subagents retention: KEEP-A13 over-limit warning throttled to once per hour" {
    const start: i64 = 10 * std.time.ms_per_hour;
    try testing.expect(should_warn_over_limit(0, start));
    try testing.expect(!should_warn_over_limit(start, start + 60 * std.time.ms_per_s));
    try testing.expect(!should_warn_over_limit(start, start + OVER_LIMIT_WARN_INTERVAL_MS - 1));
    try testing.expect(should_warn_over_limit(start, start + OVER_LIMIT_WARN_INTERVAL_MS));
}
