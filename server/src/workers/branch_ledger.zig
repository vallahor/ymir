//! Durable branch ledger in project.db: tracks every worker branch that ends ahead of base,
//! its disposition, optional review verdict, and the git bundle written before any branch
//! deletion.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const schema = @import("../store/schema.zig");
const db_module = @import("db.zig");
const prep_module = @import("prep.zig");
const created_paths = @import("created_paths.zig");

pub const Db = sqlite.Db;

/// Maximum bytes of a bundle path.
pub const BUNDLE_PATH_MAX: usize = prep_module.PATH_MAX + 64;
/// Maximum allowed git bundle size (64 MiB).
pub const BUNDLE_BYTES_MAX: u64 = 64 * 1024 * 1024;
/// Maximum bytes of a git ref name.
const REF_BYTES_MAX: usize = 320;
/// Maximum bytes of a commit SHA returned by git.
const SHA_BYTES_MAX: usize = 64;
/// Maximum bytes of a reason text.
pub const REASON_BYTES_MAX: usize = 1024;
/// Maximum bytes of a durable review verdict text (stored in `review` and `branch`).
pub const VERDICT_TEXT_BYTES_MAX: usize = 64 * 1024;
/// Output cap for git subprocesses.
const GIT_OUTPUT_MAX: usize = 16 * 1024;

pub const Error = sqlite.Error || store.OpenError || error{
    OutOfMemory,
    InvalidDisposition,
    InvalidVerdict,
    DispositionNotAllowed,
    ReasonRequired,
    ReasonTooLong,
    VerdictTextTooLong,
    SelfVerdict,
    InvalidRow,
};

pub const BundleError = error{
    NoBundlePath,
    EmptyBranch,
    PathTooLong,
    DirCreateFailed,
    BundleFailed,
    BundleEmpty,
    BundleVerifyFailed,
    BundleTooLarge,
    BranchDeleteFailed,
    Canceled,
    OutOfMemory,
};

/// Result of preparing a bounded bundle before branch deletion.
pub const BundleOutcome = enum {
    /// A non-empty, verified, size-bounded bundle was written to `bundle_path`.
    written,
    /// `base..tip` is empty (0 commits ahead; tip is already in target); no bundle written.
    not_needed,
};

/// Verified bundle state produced by `prepare_bundle` before worktree/branch deletion.
pub const PreparedBundle = struct {
    outcome: BundleOutcome,
    path: []const u8 = "",
};

/// Policy options for `create_bundle` and `prepare_bundle`.
pub const BundleOptions = struct {
    /// Target ref or commit SHA used to compute `merge-base`; empty defaults to `HEAD`.
    base: []const u8 = "",
    /// Maximum allowed bundle size in bytes.
    max_bytes: u64 = BUNDLE_BYTES_MAX,
};

/// Model-visible refusal text for a bundle failure.
pub fn bundle_refusal_text(err: BundleError) []const u8 {
    return switch (err) {
        error.BundleVerifyFailed => "branch delete refused: git bundle verification failed",
        error.BundleTooLarge => "branch delete refused: git bundle exceeds the 64 MiB limit",
        else => "branch delete refused: no git bundle was written",
    };
}

/// Closed set of branch dispositions.
pub const Disposition = enum {
    merge_pending,
    merged,
    held_for_user,
    rejected,
    superseded,

    pub fn parse(text: []const u8) Error!Disposition {
        return std.meta.stringToEnum(Disposition, text) orelse error.InvalidDisposition;
    }

    /// Final dispositions allow the run folder to be cleared by purge.
    pub fn is_final(d: Disposition) bool {
        return switch (d) {
            .merged, .rejected, .superseded => true,
            .merge_pending, .held_for_user => false,
        };
    }

    /// Dispositions that a model may set through the coordination helper.
    pub fn model_allowed(d: Disposition) bool {
        return switch (d) {
            .held_for_user, .rejected, .superseded => true,
            .merge_pending, .merged => false,
        };
    }
};

/// Closed set of branch review verdicts (written by S6).
pub const Verdict = enum {
    approve,
    changes,

    pub fn parse(text: []const u8) Error!Verdict {
        return std.meta.stringToEnum(Verdict, text) orelse error.InvalidVerdict;
    }
};

/// One row of the `branch` table.
pub const Row = struct {
    run: []const u8 = "",
    branch: []const u8 = "",
    tip: []const u8 = "",
    ahead: u32 = 0,
    disposition: Disposition = .merge_pending,
    by: []const u8 = "",
    at: i64 = 0,
    bundle: []const u8 = "",
    verdict: ?Verdict = null,
    verdict_run: []const u8 = "",
    verdict_text: []const u8 = "",
    reason: []const u8 = "",
};

/// One durable row of the `review` table.
pub const ReviewRow = struct {
    id: i64 = 0,
    lane: []const u8 = "",
    reviewer: []const u8 = "",
    verdict: Verdict = .approve,
    text: []const u8 = "",
    at: i64 = 0,
};

/// Ensures the `branch` and `review` tables and their indexes exist in `project.db`.
pub fn ensure(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.branch, &refusal);
    try store.ensure(db, schema.in_place.branch_disposition, &refusal);
    try store.ensure(db, schema.in_place.review, &refusal);
    try store.ensure(db, schema.in_place.review_lane, &refusal);
}

/// Records `merge_pending` when a run ends with commits ahead of base.
pub fn record_run_end(
    db: Db,
    run_id: []const u8,
    branch_name: []const u8,
    tip: []const u8,
    ahead: u32,
    now_ms: i64,
) Error!void {
    if (run_id.len == 0 or branch_name.len == 0 or ahead == 0) return;
    try ensure(db);
    var stmt = try db.prepare(
        \\INSERT INTO branch (run, branch, tip, ahead, disposition, by, at)
        \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
        \\ ON CONFLICT(run) DO UPDATE SET
        \\  branch = excluded.branch,
        \\  tip = excluded.tip,
        \\  ahead = excluded.ahead,
        \\  disposition = CASE
        \\   WHEN branch.disposition IN ('merged', 'rejected', 'superseded')
        \\   THEN branch.disposition
        \\   ELSE excluded.disposition
        \\  END,
        \\  by = CASE
        \\   WHEN branch.disposition IN ('merged', 'rejected', 'superseded')
        \\   THEN branch.by
        \\   ELSE excluded.by
        \\  END,
        \\  at = excluded.at
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_text(2, branch_name);
    try stmt.bind_text(3, tip);
    try stmt.bind_int(4, ahead);
    try stmt.bind_text(5, @tagName(Disposition.merge_pending));
    try stmt.bind_text(6, db_module.SENDER_YMIR);
    try stmt.bind_int(7, now_ms);
    _ = try stmt.step();
}

/// Marks an existing branch row as `merged` when git reports the branch is in base.
/// Deletes any stored bundle file and clears `branch.bundle`.
pub fn mark_merged(db: Db, io: Io, run_id: []const u8, now_ms: i64) Error!bool {
    if (run_id.len == 0) return false;
    if (!try table_exists(db)) return false;
    var bundle_buf: [BUNDLE_PATH_MAX]u8 = undefined;
    const old_bundle = try read_bundle_path(db, run_id, &bundle_buf);
    var stmt = try db.prepare(
        \\UPDATE branch SET disposition = ?1, by = ?2, at = ?3, bundle = ''
        \\ WHERE run = ?4 AND (disposition <> ?1 OR bundle <> '')
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(Disposition.merged));
    try stmt.bind_text(2, db_module.SENDER_YMIR);
    try stmt.bind_int(3, now_ms);
    try stmt.bind_text(4, run_id);
    _ = try stmt.step();
    const updated = db.changes() > 0;
    if (updated) {
        if (old_bundle) |path| {
            delete_file_quiet(io, path);
            _ = created_paths.mark_removed(db, run_id, .bundle, path, now_ms) catch |err| {
                std.log.warn("workers: created_paths bundle removal for {s} failed: {t}", .{
                    run_id,
                    err,
                });
            };
        }
    }
    return updated;
}

/// Sets a model-allowed disposition (`held_for_user`, `rejected`, `superseded`) with a reason.
/// Keeps any stored bundle file: only `merged` deletes the bundle (the work is in the target).
pub fn set_disposition(
    db: Db,
    io: Io,
    run_id: []const u8,
    disposition: Disposition,
    by: []const u8,
    reason: []const u8,
    now_ms: i64,
) Error!bool {
    _ = io;
    if (!disposition.model_allowed()) return error.DispositionNotAllowed;
    const trimmed = std.mem.trim(u8, reason, " \t\r\n");
    if (trimmed.len == 0) return error.ReasonRequired;
    if (trimmed.len > REASON_BYTES_MAX) return error.ReasonTooLong;
    try ensure(db);
    var stmt = try db.prepare(
        "UPDATE branch SET disposition = ?1, by = ?2, at = ?3, reason = ?4 WHERE run = ?5",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(disposition));
    try stmt.bind_text(2, by);
    try stmt.bind_int(3, now_ms);
    try stmt.bind_text(4, trimmed);
    try stmt.bind_text(5, run_id);
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Inserts one durable review row for `lane` by `reviewer`.
/// Refuses self-verdicts and text above `VERDICT_TEXT_BYTES_MAX` (never cuts silently).
pub fn record_review(
    db: Db,
    lane: []const u8,
    reviewer: []const u8,
    verdict: Verdict,
    verdict_text: []const u8,
    now_ms: i64,
) Error!i64 {
    if (lane.len == 0) return error.InvalidRow;
    if (std.mem.eql(u8, lane, reviewer)) return error.SelfVerdict;
    const trimmed = std.mem.trim(u8, verdict_text, " \t\r\n");
    if (trimmed.len > VERDICT_TEXT_BYTES_MAX) return error.VerdictTextTooLong;
    try ensure(db);
    var stmt = try db.prepare(
        \\INSERT INTO review (lane, reviewer, verdict, text, at)
        \\ VALUES (?1, ?2, ?3, ?4, ?5)
    );
    defer stmt.finalize();
    try stmt.bind_text(1, lane);
    try stmt.bind_text(2, reviewer);
    try stmt.bind_text(3, @tagName(verdict));
    try stmt.bind_text(4, trimmed);
    try stmt.bind_int(5, now_ms);
    _ = try stmt.step();
    return db.last_insert_rowid();
}

/// Records a review verdict on the branch row for `run_id` and appends a durable `review` row.
/// Refuses self-verdicts and text above `VERDICT_TEXT_BYTES_MAX`; returns false if no row.
pub fn set_verdict(
    db: Db,
    run_id: []const u8,
    verdict: Verdict,
    verdict_run: []const u8,
    verdict_text: []const u8,
) Error!bool {
    return set_verdict_at(db, run_id, verdict, verdict_run, verdict_text, 0);
}

/// Records a review verdict with timestamp `now_ms` on the branch row and in `review`.
pub fn set_verdict_at(
    db: Db,
    run_id: []const u8,
    verdict: Verdict,
    verdict_run: []const u8,
    verdict_text: []const u8,
    now_ms: i64,
) Error!bool {
    if (run_id.len == 0) return false;
    if (std.mem.eql(u8, run_id, verdict_run)) return error.SelfVerdict;
    const trimmed = std.mem.trim(u8, verdict_text, " \t\r\n");
    if (trimmed.len > VERDICT_TEXT_BYTES_MAX) return error.VerdictTextTooLong;
    try ensure(db);
    var stmt = try db.prepare(
        \\UPDATE branch SET verdict = ?1, verdict_run = ?2, verdict_text = ?3
        \\ WHERE run = ?4
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(verdict));
    try stmt.bind_text(2, verdict_run);
    try stmt.bind_text(3, trimmed);
    try stmt.bind_text(4, run_id);
    _ = try stmt.step();
    if (db.changes() == 0) return false;
    _ = try record_review(db, run_id, verdict_run, verdict, trimmed, now_ms);
    return true;
}

/// Lists every durable review row for `lane` in chronological order, owned by `arena`.
pub fn list_reviews(db: Db, arena: Allocator, lane: []const u8) Error![]const ReviewRow {
    if (lane.len == 0) return &.{};
    if (!try review_table_exists(db)) return &.{};
    var stmt = try db.prepare(
        \\SELECT id, lane, reviewer, verdict, text, at
        \\ FROM review WHERE lane = ?1 ORDER BY at ASC, id ASC
    );
    defer stmt.finalize();
    try stmt.bind_text(1, lane);
    var rows: std.ArrayList(ReviewRow) = .empty;
    while (try stmt.step()) {
        try rows.append(arena, .{
            .id = stmt.column_int(0),
            .lane = try arena.dupe(u8, stmt.column_text(1)),
            .reviewer = try arena.dupe(u8, stmt.column_text(2)),
            .verdict = try Verdict.parse(stmt.column_text(3)),
            .text = try arena.dupe(u8, stmt.column_text(4)),
            .at = stmt.column_int(5),
        });
    }
    return rows.items;
}

/// Returns the latest durable verdict recorded by `reviewer` on `lane`, if any.
pub fn latest_verdict_by(db: Db, lane: []const u8, reviewer: []const u8) Error!?Verdict {
    if (lane.len == 0 or reviewer.len == 0) return null;
    if (!try review_table_exists(db)) return null;
    var stmt = try db.prepare(
        \\SELECT verdict FROM review WHERE lane = ?1 AND reviewer = ?2
        \\ ORDER BY id DESC LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bind_text(1, lane);
    try stmt.bind_text(2, reviewer);
    if (!try stmt.step()) return null;
    return try Verdict.parse(stmt.column_text(0));
}

/// Returns the latest lane reviewed by `reviewer` in `review`, owned by `arena`.
pub fn latest_lane_by(db: Db, arena: Allocator, reviewer: []const u8) Error!?[]const u8 {
    if (reviewer.len == 0) return null;
    if (!try review_table_exists(db)) return null;
    var stmt = try db.prepare(
        \\SELECT lane FROM review WHERE reviewer = ?1 ORDER BY id DESC LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bind_text(1, reviewer);
    if (!try stmt.step()) return null;
    const lane = stmt.column_text(0);
    if (lane.len == 0) return null;
    return try arena.dupe(u8, lane);
}

/// Stores the verified bundle path on an open branch row for `run_id`.
/// Final rows (`merged`, `rejected`, `superseded`) do not retain a bundle path.
pub fn set_bundle(db: Db, run_id: []const u8, bundle_path: []const u8) Error!bool {
    if (run_id.len == 0 or bundle_path.len == 0) return false;
    if (!try table_exists(db)) return false;
    var stmt = try db.prepare(
        \\UPDATE branch SET bundle = ?1 WHERE run = ?2
        \\ AND disposition NOT IN ('merged', 'rejected', 'superseded')
    );
    defer stmt.finalize();
    try stmt.bind_text(1, bundle_path);
    try stmt.bind_text(2, run_id);
    _ = try stmt.step();
    return db.changes() > 0;
}

fn read_bundle_path(db: Db, run_id: []const u8, buffer: []u8) Error!?[]const u8 {
    var stmt = try db.prepare("SELECT bundle FROM branch WHERE run = ?1 LIMIT 1");
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return null;
    const path = stmt.column_text(0);
    if (path.len == 0 or path.len > buffer.len) return null;
    @memcpy(buffer[0..path.len], path);
    return buffer[0..path.len];
}

/// Removes a bundle file if it exists; ignores `FileNotFound` and other cleanup errors.
pub fn delete_file_quiet(io: Io, path: []const u8) void {
    if (path.len == 0) return;
    Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("workers: could not delete bundle {s}: {t}", .{ path, err }),
    };
}

/// Reads the branch row for `run_id`, owned by `arena`.
pub fn get(db: Db, arena: Allocator, run_id: []const u8) Error!?Row {
    if (!try table_exists(db)) return null;
    var stmt = try db.prepare(
        \\SELECT run, branch, tip, ahead, disposition, by, at, bundle,
        \\ verdict, verdict_run, verdict_text, reason
        \\ FROM branch WHERE run = ?1 LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return null;
    const disp = try Disposition.parse(stmt.column_text(4));
    const ahead_raw = stmt.column_int(3);
    const ahead: u32 = std.math.cast(u32, ahead_raw) orelse return error.InvalidRow;
    const verdict: ?Verdict = if (stmt.column_type(8) == .null)
        null
    else
        try Verdict.parse(stmt.column_text(8));
    return .{
        .run = try arena.dupe(u8, stmt.column_text(0)),
        .branch = try arena.dupe(u8, stmt.column_text(1)),
        .tip = try arena.dupe(u8, stmt.column_text(2)),
        .ahead = ahead,
        .disposition = disp,
        .by = try arena.dupe(u8, stmt.column_text(5)),
        .at = stmt.column_int(6),
        .bundle = try arena.dupe(u8, stmt.column_text(7)),
        .verdict = verdict,
        .verdict_run = try arena.dupe(u8, stmt.column_text(9)),
        .verdict_text = try arena.dupe(u8, stmt.column_text(10)),
        .reason = try arena.dupe(u8, stmt.column_text(11)),
    };
}

/// True when `run_id` has a branch row whose disposition is not final
/// (`merge_pending` or `held_for_user`). Purge keeps the run folder while true.
pub fn has_open_branch(db: Db, run_id: []const u8) Error!bool {
    if (run_id.len == 0) return false;
    if (!try table_exists(db)) return false;
    var stmt = try db.prepare(
        \\SELECT disposition FROM branch WHERE run = ?1 LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return false;
    const disp = try Disposition.parse(stmt.column_text(0));
    return !disp.is_final();
}

fn table_exists(db: Db) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'branch' LIMIT 1",
    );
    defer stmt.finalize();
    return stmt.step();
}

fn review_table_exists(db: Db) sqlite.Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'review' LIMIT 1",
    );
    defer stmt.finalize();
    return stmt.step();
}

/// Formats `<project_root>/.ymir/local/runs/<run_id>/branch.bundle` into `buffer`.
pub fn bundle_path_for(
    buffer: []u8,
    project_root: []const u8,
    run_id: []const u8,
) ?[]const u8 {
    if (project_root.len == 0 or run_id.len == 0) return null;
    return std.mem.print(
        buffer,
        "{s}/.ymir/local/runs/{s}/branch.bundle",
        .{ project_root, run_id },
    ) catch null;
}

/// Verifies `bundle_path` against `repo_root` via `git bundle verify`.
pub fn verify_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    bundle_path: []const u8,
) BundleError!void {
    if (bundle_path.len == 0) return error.NoBundlePath;
    const ok = try run_git(io, memory, repo_root, &.{ "bundle", "verify", bundle_path });
    if (!ok) return error.BundleVerifyFailed;
}

/// Writes a size-bounded, verified git bundle of `<merge-base>..refs/heads/<branch>` to
/// `bundle_path`. When `base..tip` is empty (branch is already in target), writes no file and
/// returns `.not_needed`. Refuses if bundling fails, exceeds `options.max_bytes`, or fails
/// `git bundle verify`.
pub fn create_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    bundle_path: []const u8,
    options: BundleOptions,
) BundleError!BundleOutcome {
    if (bundle_path.len == 0) return error.NoBundlePath;
    if (branch_name.len == 0) return error.EmptyBranch;
    var ref_buf: [REF_BYTES_MAX]u8 = undefined;
    const ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{branch_name}) catch
        return error.PathTooLong;

    var tip_buf: [SHA_BYTES_MAX]u8 = undefined;
    const tip = (try run_git_line(io, memory, repo_root, &.{
        "rev-parse", "--verify", "--quiet", ref,
    }, &tip_buf)) orelse return error.BundleFailed;

    var mb_buf: [SHA_BYTES_MAX]u8 = undefined;
    const target = if (options.base.len == 0) "HEAD" else options.base;
    const mb = (try run_git_line(io, memory, repo_root, &.{
        "merge-base", target, ref,
    }, &mb_buf)) orelse blk: {
        if (options.base.len == 0 or std.mem.eql(u8, options.base, "HEAD"))
            return error.BundleFailed;
        break :blk (try run_git_line(io, memory, repo_root, &.{
            "merge-base", "HEAD", ref,
        }, &mb_buf)) orelse return error.BundleFailed;
    };

    // Branch is fully merged into target (0 commits ahead): tip is already in target.
    if (std.mem.eql(u8, mb, tip)) return .not_needed;

    if (std.fs.path.dirname(bundle_path)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch return error.DirCreateFailed;
    }
    var range_buf: [SHA_BYTES_MAX + 2 + REF_BYTES_MAX]u8 = undefined;
    const range = std.mem.print(&range_buf, "{s}..{s}", .{ mb, ref }) catch
        return error.PathTooLong;
    const ok = try run_git(io, memory, repo_root, &.{
        "bundle", "create", bundle_path, range,
    });
    if (!ok) {
        delete_file_quiet(io, bundle_path);
        return error.BundleFailed;
    }
    const stat = Io.Dir.cwd().statFile(io, bundle_path, .{}) catch {
        delete_file_quiet(io, bundle_path);
        return error.BundleEmpty;
    };
    if (stat.size == 0) {
        delete_file_quiet(io, bundle_path);
        return error.BundleEmpty;
    }
    if (stat.size > options.max_bytes) {
        delete_file_quiet(io, bundle_path);
        return error.BundleTooLarge;
    }
    verify_bundle(io, memory, repo_root, bundle_path) catch |err| {
        delete_file_quiet(io, bundle_path);
        return err;
    };
    return .written;
}

/// Prepares and verifies a bounded bundle before removing a worktree or deleting a branch.
pub fn prepare_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    bundle_path: []const u8,
    options: BundleOptions,
) BundleError!PreparedBundle {
    const outcome = try create_bundle(io, memory, repo_root, branch_name, bundle_path, options);
    return .{
        .outcome = outcome,
        .path = if (outcome == .written) bundle_path else "",
    };
}

/// Deletes `branch_name` via `git branch -d/-D` using a bundle already verified by
/// `prepare_bundle`.
pub fn delete_branch_prepared(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    prepared: PreparedBundle,
    force: bool,
) BundleError!void {
    if (prepared.outcome == .written and prepared.path.len == 0) return error.NoBundlePath;
    const flag: []const u8 = if (force) "-D" else "-d";
    const ok = try run_git(io, memory, repo_root, &.{ "branch", flag, branch_name });
    if (!ok) return error.BranchDeleteFailed;
}

/// Deletes `refs/heads/<branch>` via compare-and-delete (`git update-ref --no-deref -d`)
/// using a bundle already verified by `prepare_bundle`.
pub fn delete_ref_prepared(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    expected_tip: []const u8,
    prepared: PreparedBundle,
) BundleError!void {
    if (prepared.outcome == .written and prepared.path.len == 0) return error.NoBundlePath;
    var ref_buf: [REF_BYTES_MAX]u8 = undefined;
    const ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{branch_name}) catch
        return error.PathTooLong;
    const ok = try run_git(io, memory, repo_root, &.{
        "update-ref", "--no-deref", "-d", ref, expected_tip,
    });
    if (!ok) return error.BranchDeleteFailed;
}

/// Writes and verifies a bounded git bundle first, then deletes `branch_name` via
/// `git branch -d/-D`. Never deletes the branch if bundling or verification fails.
pub fn delete_branch_with_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    bundle_path: []const u8,
    options: BundleOptions,
    force: bool,
) BundleError!BundleOutcome {
    const prepared = try prepare_bundle(io, memory, repo_root, branch_name, bundle_path, options);
    try delete_branch_prepared(io, memory, repo_root, branch_name, prepared, force);
    return prepared.outcome;
}

/// Writes and verifies a bounded git bundle first, then deletes `refs/heads/<branch>` via
/// compare-and-delete (`git update-ref --no-deref -d`). Never deletes the ref if bundling fails.
pub fn delete_ref_with_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    expected_tip: []const u8,
    bundle_path: []const u8,
    options: BundleOptions,
) BundleError!BundleOutcome {
    const prepared = try prepare_bundle(io, memory, repo_root, branch_name, bundle_path, options);
    try delete_ref_prepared(io, memory, repo_root, branch_name, expected_tip, prepared);
    return prepared.outcome;
}

fn run_git(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    args: []const []const u8,
) BundleError!bool {
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    const alloc = fixed.allocator();
    var argv: [12][]const u8 = undefined;
    if (args.len + 3 > argv.len) return error.PathTooLong;
    argv[0] = "git";
    argv[1] = "-C";
    argv[2] = repo_root;
    for (args, 0..) |arg, i| argv[i + 3] = arg;
    const result = std.process.run(alloc, io, .{
        .argv = argv[0 .. args.len + 3],
        .stdout_limit = .limited(GIT_OUTPUT_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_MAX),
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return result.term == .exited and result.term.exited == 0;
}

fn run_git_line(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    args: []const []const u8,
    out_buf: []u8,
) BundleError!?[]const u8 {
    var fixed: std.heap.FixedBufferAllocator = .init(memory);
    const alloc = fixed.allocator();
    var argv: [12][]const u8 = undefined;
    if (args.len + 3 > argv.len) return error.PathTooLong;
    argv[0] = "git";
    argv[1] = "-C";
    argv[2] = repo_root;
    for (args, 0..) |arg, i| argv[i + 3] = arg;
    const result = std.process.run(alloc, io, .{
        .argv = argv[0 .. args.len + 3],
        .stdout_limit = .limited(GIT_OUTPUT_MAX),
        .stderr_limit = .limited(GIT_OUTPUT_MAX),
    }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (result.term != .exited or result.term.exited != 0) return null;
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0 or trimmed.len > out_buf.len) return null;
    @memcpy(out_buf[0..trimmed.len], trimmed);
    return out_buf[0..trimmed.len];
}
