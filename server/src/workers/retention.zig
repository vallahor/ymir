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

const WORKFLOW_TIP_BYTES_MAX: usize = 512;

fn table_exists(db: Db, name: []const u8) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1 LIMIT 1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return stmt.step();
}

/// Expires terminal, unheld workflow runs and their `workflow_step` journal rows under
/// `options.max_age_ms` and records a `branch_event` row naming the removed workflow rows.
fn prune_workflows(
    db: Db,
    arena: Allocator,
    now_ms: i64,
    options: PruneOptions,
    outcome: *PruneOutcome,
) Error!void {
    if (!try table_exists(db, "run")) return;
    if (!try table_exists(db, "workflow_step")) return;

    const remaining_budget: u32 = options.max_deletes -| outcome.pruned;
    if (remaining_budget == 0) {
        outcome.truncated = true;
        return;
    }

    const has_branch = try table_exists(db, "branch");
    const sql_base =
        \\SELECT r.id, length(CAST(r.data AS BLOB))
        \\ FROM run r
        \\ WHERE json_extract(r.data, '$.role') = 'workflow'
        \\  AND r.state IN ('done', 'failed', 'cancelled', 'died')
        \\  AND r.ended > 0 AND (?1 - r.ended) > ?2
        \\  AND coalesce(json_extract(r.data, '$.retry_at'), 0) = 0
        \\  AND coalesce(json_extract(r.data, '$.cleanup'), '') <> 'waiting'
        \\  AND coalesce(json_extract(r.data, '$.cleanup_why'), '') <> 'kept by you'
        \\  AND NOT (coalesce(json_extract(r.data, '$.cleanup'), '') = 'done'
        \\   AND coalesce(json_extract(r.data, '$.wt_path'), '') <> '')
        \\  AND NOT EXISTS (
        \\   SELECT 1 FROM run c
        \\    WHERE c.parent = r.id AND c.state IN ('queued', 'running', 'sleeping')
        \\  )
    ;
    const sql_branch_guard =
        \\  AND NOT EXISTS (
        \\   SELECT 1 FROM branch b
        \\    WHERE (b.run = r.id OR b.run IN (SELECT c.id FROM run c WHERE c.parent = r.id))
        \\     AND b.disposition = 'held_for_user'
        \\  )
    ;
    const sql_tail = " ORDER BY r.ended ASC, r.id ASC LIMIT ?3";

    const Candidate = struct { id: []const u8, data_bytes: u64 };
    var candidates: std.ArrayList(Candidate) = .empty;
    {
        var stmt = try db.prepare(
            if (has_branch)
                sql_base ++ sql_branch_guard ++ sql_tail
            else
                sql_base ++ sql_tail,
        );
        defer stmt.finalize();
        try stmt.bind_int(1, now_ms);
        try stmt.bind_int(2, options.max_age_ms);
        try stmt.bind_int(3, remaining_budget + 1);
        while (try stmt.step()) {
            if (candidates.items.len >= remaining_budget) {
                outcome.truncated = true;
                break;
            }
            const raw_bytes = stmt.column_int(1);
            const data_bytes: u64 = std.math.cast(u64, raw_bytes) orelse 0;
            try candidates.append(arena, .{
                .id = try arena.dupe(u8, stmt.column_text(0)),
                .data_bytes = data_bytes,
            });
        }
    }
    if (candidates.items.len == 0) return;

    try branch_ledger.ensure(db);

    for (candidates.items) |cand| {
        var tip_buf: std.ArrayList(u8) = .empty;
        var step_count: u32 = 0;
        var step_bytes: u64 = 0;
        var tip_truncated = false;
        {
            var s_stmt = try db.prepare(
                \\SELECT n, verb,
                \\ length(CAST(input AS BLOB)) + length(CAST(coalesce(result, '') AS BLOB))
                \\ FROM workflow_step WHERE run = ?1 ORDER BY n ASC
            );
            defer s_stmt.finalize();
            try s_stmt.bind_text(1, cand.id);
            while (try s_stmt.step()) {
                step_count += 1;
                const b = std.math.cast(u64, s_stmt.column_int(2)) orelse 0;
                step_bytes +|= b;
                if (!tip_truncated) {
                    const n_val = s_stmt.column_int(0);
                    const verb_txt = s_stmt.column_text(1);
                    const entry = try std.fmt.allocPrint(
                        arena,
                        "{s}{d}:{s}",
                        .{ if (tip_buf.items.len > 0) "," else "", n_val, verb_txt },
                    );
                    if (tip_buf.items.len + entry.len > WORKFLOW_TIP_BYTES_MAX - 4) {
                        try tip_buf.appendSlice(arena, ",...");
                        tip_truncated = true;
                    } else {
                        try tip_buf.appendSlice(arena, entry);
                    }
                }
            }
        }
        const tip = if (tip_buf.items.len > 0) tip_buf.items else "run";

        try db.exec("BEGIN IMMEDIATE");
        errdefer db.exec("ROLLBACK") catch |err| {
            std.log.warn("workers: workflow retention prune rollback failed: {t}", .{err});
        };
        {
            var del_steps = try db.prepare("DELETE FROM workflow_step WHERE run = ?1");
            defer del_steps.finalize();
            try del_steps.bind_text(1, cand.id);
            _ = try del_steps.step();
        }
        var deleted_run = false;
        {
            var del_run = try db.prepare(
                \\DELETE FROM run WHERE id = ?1
                \\ AND NOT EXISTS (SELECT 1 FROM run c WHERE c.parent = ?1)
            );
            defer del_run.finalize();
            try del_run.bind_text(1, cand.id);
            _ = try del_run.step();
            deleted_run = db.changes() > 0;
        }
        const total_bytes = step_bytes +| (if (deleted_run) cand.data_bytes else 0);
        {
            var ins = try db.prepare(
                \\INSERT INTO branch_event (run, branch, tip, size, reason, at)
                \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6)
            );
            defer ins.finalize();
            const size_i64: i64 = std.math.cast(i64, total_bytes) orelse std.math.maxInt(i64);
            try ins.bind_text(1, cand.id);
            try ins.bind_text(2, "workflow_step");
            try ins.bind_text(3, tip);
            try ins.bind_int(4, size_i64);
            try ins.bind_text(5, @tagName(branch_ledger.PruneReason.age));
            try ins.bind_int(6, now_ms);
            _ = try ins.step();
        }
        try db.exec("COMMIT");

        outcome.workflow_runs_pruned += 1;
        outcome.workflow_steps_pruned += step_count;
        outcome.bytes_freed +|= total_bytes;
    }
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
    var outcome = try branch_ledger.prune_bundles(db, io, project_root, arena, now_ms, options);
    try prune_workflows(db, arena, now_ms, options, &outcome);
    return outcome;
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

test "workers retention: KEEP-A13 over-limit warning throttled to once per hour" {
    const start: i64 = 10 * std.time.ms_per_hour;
    try testing.expect(should_warn_over_limit(0, start));
    try testing.expect(!should_warn_over_limit(start, start + 60 * std.time.ms_per_s));
    try testing.expect(!should_warn_over_limit(start, start + OVER_LIMIT_WARN_INTERVAL_MS - 1));
    try testing.expect(should_warn_over_limit(start, start + OVER_LIMIT_WARN_INTERVAL_MS));
}
