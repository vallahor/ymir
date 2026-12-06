//! Prints the durable `branch` ledger rows of any project's `project.db` and fails when any
//! `merge_pending` row is older than the threshold (default 24 hours).
//!
//!   zig build branch_ledger -- [--repo PATH | --db PATH] [--now-ms MS] [--max-age-hours H]
//!
//! Exit 0 when no `merge_pending` row is overdue (or when no `branch` table/file exists),
//! exit 1 when one or more `merge_pending` rows are overdue, exit 2 on usage/db error.

const std = @import("std");
const sqlite = @import("sqlite");

const USAGE = "usage: zig build branch_ledger -- " ++
    "[--repo PATH | --db PATH] [--now-ms MS] [--max-age-hours H]";
const DEFAULT_MAX_AGE_HOURS: u32 = 24;
const MS_PER_HOUR: i64 = 3_600_000;
const ROWS_MAX: u32 = 4096;

const Flag = enum {
    @"--repo",
    @"--db",
    @"--now-ms",
    @"--max-age-hours",
};

pub const Disposition = enum {
    merge_pending,
    merged,
    held_for_user,
    rejected,
    superseded,
};

pub const Verdict = enum {
    approve,
    changes,
};

pub const CheckError = sqlite.Error || std.Io.Writer.Error || error{
    OutOfMemory,
    InvalidDisposition,
    InvalidVerdict,
    TooManyRows,
};

pub const Summary = struct {
    total: u32 = 0,
    overdue: u32 = 0,
};

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("branch_ledger: {t}", .{err});
        return 2;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    var repo_path: ?[]const u8 = null;
    var db_arg: ?[]const u8 = null;
    var now_ms_opt: ?i64 = null;
    var max_age_hours: u32 = DEFAULT_MAX_AGE_HOURS;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const flag = std.meta.stringToEnum(Flag, args[i]) orelse {
            std.log.err("{s}", .{USAGE});
            return 2;
        };
        if (i + 1 >= args.len) {
            std.log.err("{s}", .{USAGE});
            return 2;
        }
        i += 1;
        switch (flag) {
            .@"--repo" => repo_path = args[i],
            .@"--db" => db_arg = args[i],
            .@"--now-ms" => now_ms_opt = std.fmt.parseInt(i64, args[i], 10) catch return 2,
            .@"--max-age-hours" => {
                max_age_hours = std.fmt.parseInt(u32, args[i], 10) catch return 2;
            },
        }
    }

    const db_path: [:0]const u8 = if (db_arg) |p|
        try std.mem.concatWithSentinel(arena, u8, &.{p}, 0)
    else if (repo_path) |r|
        try std.fs.path.joinZ(arena, &.{ r, ".ymir", "local", "project.db" })
    else
        ".ymir/local/project.db";

    const now_ms: i64 = now_ms_opt orelse blk: {
        const ts = std.Io.Clock.real.now(init.io);
        break :blk @intCast(@divFloor(ts.nanoseconds, std.time.ns_per_ms));
    };

    var out_buf: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &out_buf);
    const out = &stdout.interface;

    // Missing project.db on a fresh repo: no branch rows, exit 0.
    _ = std.Io.Dir.cwd().statFile(init.io, db_path, .{}) catch |err| switch (err) {
        error.FileNotFound => {
            try out.writeAll("branch_ledger: no branch rows\n");
            try out.flush();
            return 0;
        },
        else => return err,
    };

    var db = try sqlite.Db.open(db_path, .read_only);
    defer db.close();

    const summary = try check_db(db, out, now_ms, max_age_hours);
    try out.flush();
    return if (summary.overdue > 0) 1 else 0;
}

/// Reads all rows of `branch` from `db`, prints them to `out`, and counts `merge_pending`
/// rows whose age is at least `max_age_hours`.
pub fn check_db(
    db: sqlite.Db,
    out: *std.Io.Writer,
    now_ms: i64,
    max_age_hours: u32,
) CheckError!Summary {
    if (!try table_exists(db)) {
        try out.writeAll("branch_ledger: no branch rows\n");
        return .{};
    }
    const max_age_ms: i64 = @as(i64, max_age_hours) * MS_PER_HOUR;
    var stmt = try db.prepare(
        \\SELECT run, branch, tip, ahead, disposition, by, at, bundle,
        \\ verdict, verdict_run, verdict_text, reason
        \\ FROM branch ORDER BY at ASC, run ASC LIMIT ?1
    );
    defer stmt.finalize();
    try stmt.bind_int(1, ROWS_MAX + 1);

    var summary: Summary = .{};
    for (0..ROWS_MAX + 1) |_| {
        if (!try stmt.step()) break;
        if (summary.total >= ROWS_MAX) return error.TooManyRows;
        summary.total += 1;

        const run_id = stmt.column_text(0);
        const branch_name = stmt.column_text(1);
        const tip = stmt.column_text(2);
        const ahead = stmt.column_int(3);
        const disp = std.meta.stringToEnum(Disposition, stmt.column_text(4)) orelse
            return error.InvalidDisposition;
        const by = stmt.column_text(5);
        const at = stmt.column_int(6);
        const bundle = stmt.column_text(7);
        const verdict: ?Verdict = if (stmt.column_type(8) == .null)
            null
        else
            std.meta.stringToEnum(Verdict, stmt.column_text(8)) orelse return error.InvalidVerdict;
        const reason = stmt.column_text(11);

        const age_ms = @max(now_ms - at, 0);
        const age_h = @divFloor(age_ms, MS_PER_HOUR);
        const is_overdue = disp == .merge_pending and age_ms >= max_age_ms;
        if (is_overdue) summary.overdue += 1;

        const short_tip = tip[0..@min(tip.len, 9)];
        try out.print(
            "{s}  {s}  tip={s}  ahead={d}  {t}  age={d}h  by={s}",
            .{ run_id, branch_name, short_tip, ahead, disp, age_h, by },
        );
        if (verdict) |v| try out.print("  verdict={t}", .{v});
        if (bundle.len != 0) try out.print("  bundle={s}", .{bundle});
        if (reason.len != 0) try out.print("  reason={s}", .{reason});
        if (is_overdue) try out.writeAll("  [OVERDUE]");
        try out.writeByte('\n');
    }

    if (summary.total == 0) {
        try out.writeAll("branch_ledger: no branch rows\n");
    } else if (summary.overdue > 0) {
        try out.print(
            "branch_ledger: FAIL ({d} merge_pending row(s) >= {d}h old)\n",
            .{ summary.overdue, max_age_hours },
        );
    } else {
        try out.print("branch_ledger: OK ({d} row(s), 0 overdue)\n", .{summary.total});
    }
    return summary;
}

fn table_exists(db: sqlite.Db) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'branch' LIMIT 1",
    );
    defer stmt.finalize();
    return stmt.step();
}

test "branch_ledger tool: fails on 24h old merge_pending row and passes when fresh or merged" {
    const gpa = std.testing.allocator;
    var db = try sqlite.Db.open(":memory:", .read_write_create);
    defer db.close();
    try db.exec(
        \\CREATE TABLE branch (run TEXT PRIMARY KEY, branch TEXT NOT NULL,
        \\ tip TEXT NOT NULL DEFAULT '', ahead INTEGER NOT NULL DEFAULT 0,
        \\ disposition TEXT NOT NULL CHECK(disposition IN
        \\ ('merge_pending','merged','held_for_user','rejected','superseded')),
        \\ by TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL,
        \\ bundle TEXT NOT NULL DEFAULT '',
        \\ verdict TEXT CHECK(verdict IS NULL OR verdict IN ('approve','changes')),
        \\ verdict_run TEXT NOT NULL DEFAULT '', verdict_text TEXT NOT NULL DEFAULT '',
        \\ reason TEXT NOT NULL DEFAULT '')
    );

    const t0: i64 = 1_700_000_000_000;
    try db.exec(
        \\INSERT INTO branch (run, branch, tip, ahead, disposition, by, at)
        \\ VALUES ('yw_old', 'ymir/yw_old', 'abcdef123456', 2,
        \\ 'merge_pending', 'ymir', 1700000000000)
    );

    // 23 hours later: still fresh (0 overdue).
    var out1: std.Io.Writer.Allocating = .init(gpa);
    defer out1.deinit();
    const s1 = try check_db(db, &out1.writer, t0 + 23 * MS_PER_HOUR, 24);
    try std.testing.expectEqual(@as(u32, 1), s1.total);
    try std.testing.expectEqual(@as(u32, 0), s1.overdue);

    // 24 hours later: overdue!
    var out2: std.Io.Writer.Allocating = .init(gpa);
    defer out2.deinit();
    const s2 = try check_db(db, &out2.writer, t0 + 24 * MS_PER_HOUR, 24);
    try std.testing.expectEqual(@as(u32, 1), s2.total);
    try std.testing.expectEqual(@as(u32, 1), s2.overdue);
    try std.testing.expect(std.mem.find(u8, out2.written(), "[OVERDUE]") != null);

    // Once merged: 0 overdue even at +48h.
    try db.exec("UPDATE branch SET disposition = 'merged' WHERE run = 'yw_old'");
    var out3: std.Io.Writer.Allocating = .init(gpa);
    defer out3.deinit();
    const s3 = try check_db(db, &out3.writer, t0 + 48 * MS_PER_HOUR, 24);
    try std.testing.expectEqual(@as(u32, 1), s3.total);
    try std.testing.expectEqual(@as(u32, 0), s3.overdue);
}
