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

pub const Db = sqlite.Db;

/// Maximum bytes of a bundle path.
pub const BUNDLE_PATH_MAX: usize = prep_module.PATH_MAX + 64;
/// Maximum bytes of a git ref name.
const REF_BYTES_MAX: usize = 320;
/// Maximum bytes of a reason text.
pub const REASON_BYTES_MAX: usize = 1024;
/// Maximum bytes of a review verdict text stored on a branch row.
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
    BranchDeleteFailed,
    Canceled,
    OutOfMemory,
};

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

/// Ensures the `branch` table and its index exist in `project.db`.
pub fn ensure(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, schema.in_place.branch, &refusal);
    try store.ensure(db, schema.in_place.branch_disposition, &refusal);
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
pub fn mark_merged(db: Db, run_id: []const u8, now_ms: i64) Error!bool {
    if (run_id.len == 0) return false;
    if (!try table_exists(db)) return false;
    var stmt = try db.prepare(
        \\UPDATE branch SET disposition = ?1, by = ?2, at = ?3
        \\ WHERE run = ?4 AND disposition <> ?1
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(Disposition.merged));
    try stmt.bind_text(2, db_module.SENDER_YMIR);
    try stmt.bind_int(3, now_ms);
    try stmt.bind_text(4, run_id);
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Sets a model-allowed disposition (`held_for_user`, `rejected`, `superseded`) with a reason.
pub fn set_disposition(
    db: Db,
    run_id: []const u8,
    disposition: Disposition,
    by: []const u8,
    reason: []const u8,
    now_ms: i64,
) Error!bool {
    if (!disposition.model_allowed()) return error.DispositionNotAllowed;
    const trimmed = std.mem.trim(u8, reason, " \t\r\n");
    if (trimmed.len == 0) return error.ReasonRequired;
    if (trimmed.len > REASON_BYTES_MAX) return error.ReasonTooLong;
    try ensure(db);
    var stmt = try db.prepare(
        \\UPDATE branch SET disposition = ?1, by = ?2, at = ?3, reason = ?4
        \\ WHERE run = ?5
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

/// Records a review verdict on the branch row for `run_id`.
/// Refuses when a run tries to file a verdict on itself; returns false when no row exists.
pub fn set_verdict(
    db: Db,
    run_id: []const u8,
    verdict: Verdict,
    verdict_run: []const u8,
    verdict_text: []const u8,
) Error!bool {
    if (run_id.len == 0) return false;
    if (std.mem.eql(u8, run_id, verdict_run)) return error.SelfVerdict;
    try ensure(db);
    const trimmed = std.mem.trim(u8, verdict_text, " \t\r\n");
    const clipped = if (trimmed.len > VERDICT_TEXT_BYTES_MAX)
        trimmed[0..VERDICT_TEXT_BYTES_MAX]
    else
        trimmed;
    var stmt = try db.prepare(
        \\UPDATE branch SET verdict = ?1, verdict_run = ?2, verdict_text = ?3
        \\ WHERE run = ?4
    );
    defer stmt.finalize();
    try stmt.bind_text(1, @tagName(verdict));
    try stmt.bind_text(2, verdict_run);
    try stmt.bind_text(3, clipped);
    try stmt.bind_text(4, run_id);
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Stores the verified bundle path on the branch row for `run_id` (if a row exists).
pub fn set_bundle(db: Db, run_id: []const u8, bundle_path: []const u8) Error!bool {
    if (run_id.len == 0 or bundle_path.len == 0) return false;
    if (!try table_exists(db)) return false;
    var stmt = try db.prepare("UPDATE branch SET bundle = ?1 WHERE run = ?2");
    defer stmt.finalize();
    try stmt.bind_text(1, bundle_path);
    try stmt.bind_text(2, run_id);
    _ = try stmt.step();
    return db.changes() > 0;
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

/// Writes a verified git bundle of `refs/heads/<branch>` to `bundle_path`.
/// Refuses when `bundle_path` or `branch` is empty, or when the bundle file is missing/empty.
pub fn create_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    bundle_path: []const u8,
) BundleError!void {
    if (bundle_path.len == 0) return error.NoBundlePath;
    if (branch_name.len == 0) return error.EmptyBranch;
    if (std.fs.path.dirname(bundle_path)) |parent| {
        Io.Dir.cwd().createDirPath(io, parent) catch return error.DirCreateFailed;
    }
    var ref_buf: [REF_BYTES_MAX]u8 = undefined;
    const ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{branch_name}) catch
        return error.PathTooLong;
    const ok = try run_git(io, memory, repo_root, &.{
        "bundle", "create", bundle_path, ref,
    });
    if (!ok) return error.BundleFailed;
    const stat = Io.Dir.cwd().statFile(io, bundle_path, .{}) catch return error.BundleEmpty;
    if (stat.size == 0) return error.BundleEmpty;
}

/// Writes a git bundle first, then deletes `branch_name` via `git branch -d/-D`.
/// Never deletes the branch if bundling is skipped or fails.
pub fn delete_branch_with_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    bundle_path: []const u8,
    force: bool,
) BundleError!void {
    try create_bundle(io, memory, repo_root, branch_name, bundle_path);
    const flag: []const u8 = if (force) "-D" else "-d";
    const ok = try run_git(io, memory, repo_root, &.{ "branch", flag, branch_name });
    if (!ok) return error.BranchDeleteFailed;
}

/// Writes a git bundle first, then deletes `refs/heads/<branch>` via compare-and-delete
/// (`git update-ref --no-deref -d`). Never deletes the ref if bundling fails.
pub fn delete_ref_with_bundle(
    io: Io,
    memory: []u8,
    repo_root: []const u8,
    branch_name: []const u8,
    expected_tip: []const u8,
    bundle_path: []const u8,
) BundleError!void {
    try create_bundle(io, memory, repo_root, branch_name, bundle_path);
    var ref_buf: [REF_BYTES_MAX]u8 = undefined;
    const ref = std.mem.print(&ref_buf, "refs/heads/{s}", .{branch_name}) catch
        return error.PathTooLong;
    const ok = try run_git(io, memory, repo_root, &.{
        "update-ref", "--no-deref", "-d", ref, expected_tip,
    });
    if (!ok) return error.BranchDeleteFailed;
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
