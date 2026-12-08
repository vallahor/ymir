//! Persistent per-instance strategy stats in `run_summary` and durable run-folder archiving.
//!
//! Ephemeral worker runs are deleted from `run` after merge cleanup, so `record` writes one typed
//! `run_summary` row before archiving and removing the worktree and `run` row.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const run_module = @import("run.zig");
const search = @import("../search/search.zig");
const strategy = @import("strategy.zig");

const Db = sqlite.Db;
const Run = run_module.Run;
const TaskKind = strategy.TaskKind;
const BakedStrategy = strategy.BakedStrategy;
const ResolutionSource = strategy.ResolutionSource;

const REPORTS_SOURCE = std.fmt.comptimePrint("{d}", .{@backingInt(search.Source.reports)});

pub const Error = sqlite.Error;
pub const ReadError = sqlite.Error || Allocator.Error || error{InvalidEnumValue};
pub const DeleteError = sqlite.Error || error{ RunNotEnded, InvalidEnumValue };

/// Maximum length of the single-line task title stored in `run_summary.task_title`.
pub const TASK_TITLE_BYTES_MAX: usize = 200;
/// Maximum directory depth when copying a run folder into the durable archive.
pub const ARCHIVE_DEPTH_MAX: u32 = 16;
/// Maximum total entries copied in one archive pass.
pub const ARCHIVE_ENTRIES_MAX: u32 = 4096;
/// Maximum bytes copied per file into the archive (64 MiB).
pub const ARCHIVE_FILE_BYTES_MAX: u64 = 64 * 1024 * 1024;
/// Maximum path length for archive source/destination directories.
pub const ARCHIVE_PATH_MAX: usize = 4096;

pub const ArchiveError = error{
    BadRunId,
    NameTooLong,
    NotDir,
    TooDeep,
    TooManyEntries,
    FileTooBig,
    NotSupported,
} || Allocator.Error || Io.Dir.StatFileError || Io.Dir.OpenError || Io.Dir.CreateDirError ||
    Io.Dir.CreateDirPathError || Io.Dir.Iterator.Error || Io.File.OpenError ||
    Io.File.Reader.Error || Io.File.Writer.Error || Io.Reader.Error || Io.Writer.Error;

/// Strategy-level metrics supplied when recording a `run_summary` row.
pub const StrategyStats = struct {
    kind: ?TaskKind = null,
    strategy_name: []const u8 = "",
    source: ResolutionSource = .baked_default,
    /// Overrides `Run.turns` when non-null (for multi-actor strategy totals).
    turns: ?u32 = null,
    /// Overrides derived stall time when non-null.
    stall_ms: ?i64 = null,
    /// `null` until later gate/review/integration outcome is known; `false` clean, `true` false.
    false_pass: ?bool = null,
    landed_commit: []const u8 = "",
    verdicts_json: []const u8 = "[]",
    commits_json: []const u8 = "[]",
    lessons_json: []const u8 = "[]",
    files_changed: i64 = 0,
    insertions: i64 = 0,
    deletions: i64 = 0,
    cleanup_outcome: []const u8 = "",
    cleanup_why: []const u8 = "",
};

/// One typed row of the `run_summary` table in `project.db`.
pub const RunSummaryRecord = struct {
    run: []const u8,
    project_id: []const u8 = "",
    parent_session: []const u8 = "",
    of: []const u8 = "",
    agent: []const u8 = "",
    model: []const u8 = "",
    task_title: []const u8 = "",
    plan: []const u8 = "",
    step: u32 = 0,
    state: run_module.State = .done,
    result: []const u8 = "",
    @"error": []const u8 = "",
    created_ms: i64 = 0,
    started_ms: i64 = 0,
    ended_ms: i64 = 0,
    attempts: u32 = 0,
    restarts: u32 = 0,
    input: i64 = 0,
    output: i64 = 0,
    cache_read: i64 = 0,
    cache_write: i64 = 0,
    cost: f64 = 0,
    branch: []const u8 = "",
    base: []const u8 = "",
    base_commit: []const u8 = "",
    tip: []const u8 = "",
    landed_commit: []const u8 = "",
    commits_json: []const u8 = "[]",
    retained_ref: []const u8 = "",
    verdicts_json: []const u8 = "[]",
    files_changed: i64 = 0,
    insertions: i64 = 0,
    deletions: i64 = 0,
    lessons_json: []const u8 = "[]",
    cleanup_outcome: []const u8 = "",
    cleanup_why: []const u8 = "",
    kind: TaskKind = .code,
    strategy_name: []const u8 = "",
    source: ResolutionSource = .baked_default,
    turns: u32 = 0,
    stall_ms: i64 = 0,
    false_pass: ?bool = null,

    /// Builds a typed `RunSummaryRecord` from a `Run` and its `StrategyStats`.
    pub fn from_run(
        arena: Allocator,
        r: *const Run,
        project_id: []const u8,
        stats: StrategyStats,
    ) Allocator.Error!RunSummaryRecord {
        const kind = stats.kind orelse r.kind;
        const strat = if (stats.strategy_name.len > 0)
            stats.strategy_name
        else
            @tagName(BakedStrategy.default_for(kind));
        const plan_str = if (r.plan > 0)
            try std.fmt.allocPrint(arena, "{d}", .{r.plan})
        else
            "";
        const result_text = if (r.report != .none) @tagName(r.report) else r.result;
        const base = if (r.wt_base.len > 0) r.wt_base else r.worktree_base;
        const cost = if (r.cost_reported > 0) r.cost_reported else r.cost;
        const stall_ms = stats.stall_ms orelse derive_stall_ms(r);
        const title_src = if (r.anchor.len > 0) r.anchor else r.task;

        return .{
            .run = r.id,
            .project_id = project_id,
            .parent_session = r.parent,
            .of = r.of,
            .agent = @tagName(r.role),
            .model = r.model,
            .task_title = first_line_capped(title_src, TASK_TITLE_BYTES_MAX),
            .plan = plan_str,
            .step = r.step,
            .state = r.state,
            .result = result_text,
            .@"error" = r.@"error",
            .created_ms = r.created_ms,
            .started_ms = r.started_ms,
            .ended_ms = r.ended_ms,
            .attempts = r.attempts,
            .restarts = r.restarts,
            .input = r.input,
            .output = r.output,
            .cache_read = r.cache_read,
            .cache_write = r.cache_write,
            .cost = cost,
            .branch = r.wt_branch,
            .base = base,
            .base_commit = "",
            .tip = r.wt_tip,
            .landed_commit = stats.landed_commit,
            .commits_json = stats.commits_json,
            .retained_ref = r.wt_ref,
            .verdicts_json = stats.verdicts_json,
            .files_changed = stats.files_changed,
            .insertions = stats.insertions,
            .deletions = stats.deletions,
            .lessons_json = stats.lessons_json,
            .cleanup_outcome = stats.cleanup_outcome,
            .cleanup_why = if (stats.cleanup_why.len > 0) stats.cleanup_why else r.cleanup_why,
            .kind = kind,
            .strategy_name = strat,
            .source = stats.source,
            .turns = stats.turns orelse r.turns,
            .stall_ms = stall_ms,
            .false_pass = stats.false_pass,
        };
    }
};

fn derive_stall_ms(r: *const Run) i64 {
    const start = if (r.started_ms > 0) r.started_ms else r.created_ms;
    if (start <= 0 or r.ended_ms <= start) return 0;
    const wall = r.ended_ms - start;
    if (r.active_ms <= 0 or wall <= r.active_ms) return 0;
    return wall - r.active_ms;
}

fn first_line_capped(text: []const u8, max_bytes: usize) []const u8 {
    const end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
    const line = std.mem.trim(u8, text[0..end], " \t\r");
    return strategy.cap_utf8(line, max_bytes);
}

/// Inserts or updates one typed `run_summary` row in `project.db`, preserving any existing
/// non-null `false_pass` verdict when `row.false_pass` is `null`.
pub fn record(db: Db, row: RunSummaryRecord) Error!void {
    assert(row.run.len > 0);
    var stmt = try db.prepare(
        "INSERT INTO run_summary (" ++
            "run, project_id, parent_session, of, agent, model, task_title, plan, step, " ++
            "state, result, error, created_ms, started_ms, ended_ms, attempts, restarts, " ++
            "input, output, cache_read, cache_write, cost, branch, base, base_commit, tip, " ++
            "landed_commit, commits_json, retained_ref, verdicts_json, files_changed, " ++
            "insertions, deletions, lessons_json, cleanup_outcome, cleanup_why, " ++
            "kind, strategy, source, turns, stall_ms, false_pass" ++
            ") VALUES (" ++
            "?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, " ++
            "?18, ?19, ?20, ?21, ?22, ?23, ?24, ?25, ?26, ?27, ?28, ?29, ?30, ?31, ?32, " ++
            "?33, ?34, ?35, ?36, ?37, ?38, ?39, ?40, ?41, ?42" ++
            ") ON CONFLICT(run) DO UPDATE SET " ++
            "project_id = excluded.project_id, parent_session = excluded.parent_session, " ++
            "of = excluded.of, agent = excluded.agent, model = excluded.model, " ++
            "task_title = excluded.task_title, plan = excluded.plan, step = excluded.step, " ++
            "state = excluded.state, result = excluded.result, error = excluded.error, " ++
            "created_ms = excluded.created_ms, started_ms = excluded.started_ms, " ++
            "ended_ms = excluded.ended_ms, attempts = excluded.attempts, " ++
            "restarts = excluded.restarts, input = excluded.input, output = excluded.output, " ++
            "cache_read = excluded.cache_read, cache_write = excluded.cache_write, " ++
            "cost = excluded.cost, branch = excluded.branch, base = excluded.base, " ++
            "base_commit = excluded.base_commit, tip = excluded.tip, " ++
            "landed_commit = excluded.landed_commit, commits_json = excluded.commits_json, " ++
            "retained_ref = excluded.retained_ref, verdicts_json = excluded.verdicts_json, " ++
            "files_changed = excluded.files_changed, insertions = excluded.insertions, " ++
            "deletions = excluded.deletions, lessons_json = excluded.lessons_json, " ++
            "cleanup_outcome = excluded.cleanup_outcome, cleanup_why = excluded.cleanup_why, " ++
            "kind = excluded.kind, strategy = excluded.strategy, source = excluded.source, " ++
            "turns = excluded.turns, stall_ms = excluded.stall_ms, " ++
            "false_pass = COALESCE(excluded.false_pass, run_summary.false_pass)",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, row.run);
    try stmt.bind_text(2, row.project_id);
    try stmt.bind_text(3, row.parent_session);
    try stmt.bind_text(4, row.of);
    try stmt.bind_text(5, row.agent);
    try stmt.bind_text(6, row.model);
    try stmt.bind_text(7, row.task_title);
    try stmt.bind_text(8, row.plan);
    try stmt.bind_int(9, row.step);
    try stmt.bind_text(10, @tagName(row.state));
    try stmt.bind_text(11, row.result);
    try stmt.bind_text(12, row.@"error");
    try stmt.bind_int(13, row.created_ms);
    try stmt.bind_int(14, row.started_ms);
    try stmt.bind_int(15, row.ended_ms);
    try stmt.bind_int(16, row.attempts);
    try stmt.bind_int(17, row.restarts);
    try stmt.bind_int(18, row.input);
    try stmt.bind_int(19, row.output);
    try stmt.bind_int(20, row.cache_read);
    try stmt.bind_int(21, row.cache_write);
    try stmt.bind_float(22, row.cost);
    try stmt.bind_text(23, row.branch);
    try stmt.bind_text(24, row.base);
    try stmt.bind_text(25, row.base_commit);
    try stmt.bind_text(26, row.tip);
    try stmt.bind_text(27, row.landed_commit);
    try stmt.bind_text(28, row.commits_json);
    try stmt.bind_text(29, row.retained_ref);
    try stmt.bind_text(30, row.verdicts_json);
    try stmt.bind_int(31, row.files_changed);
    try stmt.bind_int(32, row.insertions);
    try stmt.bind_int(33, row.deletions);
    try stmt.bind_text(34, row.lessons_json);
    try stmt.bind_text(35, row.cleanup_outcome);
    try stmt.bind_text(36, row.cleanup_why);
    try stmt.bind_text(37, @tagName(row.kind));
    try stmt.bind_text(38, row.strategy_name);
    try stmt.bind_text(39, @tagName(row.source));
    try stmt.bind_int(40, row.turns);
    try stmt.bind_int(41, row.stall_ms);
    if (row.false_pass) |fp| {
        try stmt.bind_int(42, @intFromBool(fp));
    } else {
        try stmt.bind_null(42);
    }
    _ = try stmt.step();
}

/// Records the later false-pass verdict (`0` clean, `1` false pass) for an existing summary row.
/// Returns true when a row was updated.
pub fn set_false_pass(db: Db, run_id: []const u8, false_pass: bool) Error!bool {
    var stmt = try db.prepare("UPDATE run_summary SET false_pass = ?2 WHERE run = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    try stmt.bind_int(2, @intFromBool(false_pass));
    _ = try stmt.step();
    return db.changes() > 0;
}

/// Loads one typed `run_summary` row by run id; returns null when absent.
pub fn get(db: Db, arena: Allocator, run_id: []const u8) ReadError!?RunSummaryRecord {
    var stmt = try db.prepare(
        "SELECT run, project_id, parent_session, of, agent, model, task_title, plan, step, " ++
            "state, result, error, created_ms, started_ms, ended_ms, attempts, restarts, " ++
            "input, output, cache_read, cache_write, cost, branch, base, base_commit, tip, " ++
            "landed_commit, commits_json, retained_ref, verdicts_json, files_changed, " ++
            "insertions, deletions, lessons_json, cleanup_outcome, cleanup_why, " ++
            "kind, strategy, source, turns, stall_ms, false_pass " ++
            "FROM run_summary WHERE run = ?1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    if (!try stmt.step()) return null;

    const state = std.meta.stringToEnum(run_module.State, stmt.column_text(9)) orelse
        return error.InvalidEnumValue;
    const kind_text = stmt.column_text(36);
    const kind = if (kind_text.len == 0)
        TaskKind.code
    else
        std.meta.stringToEnum(TaskKind, kind_text) orelse return error.InvalidEnumValue;
    const source_text = stmt.column_text(38);
    const source = if (source_text.len == 0)
        ResolutionSource.baked_default
    else
        std.meta.stringToEnum(ResolutionSource, source_text) orelse
            return error.InvalidEnumValue;
    const fp: ?bool = if (stmt.column_type(41) == .null)
        null
    else
        stmt.column_int(41) != 0;

    return .{
        .run = try arena.dupe(u8, stmt.column_text(0)),
        .project_id = try arena.dupe(u8, stmt.column_text(1)),
        .parent_session = try arena.dupe(u8, stmt.column_text(2)),
        .of = try arena.dupe(u8, stmt.column_text(3)),
        .agent = try arena.dupe(u8, stmt.column_text(4)),
        .model = try arena.dupe(u8, stmt.column_text(5)),
        .task_title = try arena.dupe(u8, stmt.column_text(6)),
        .plan = try arena.dupe(u8, stmt.column_text(7)),
        .step = clamp_u32(stmt.column_int(8)),
        .state = state,
        .result = try arena.dupe(u8, stmt.column_text(10)),
        .@"error" = try arena.dupe(u8, stmt.column_text(11)),
        .created_ms = stmt.column_int(12),
        .started_ms = stmt.column_int(13),
        .ended_ms = stmt.column_int(14),
        .attempts = clamp_u32(stmt.column_int(15)),
        .restarts = clamp_u32(stmt.column_int(16)),
        .input = stmt.column_int(17),
        .output = stmt.column_int(18),
        .cache_read = stmt.column_int(19),
        .cache_write = stmt.column_int(20),
        .cost = stmt.column_float(21),
        .branch = try arena.dupe(u8, stmt.column_text(22)),
        .base = try arena.dupe(u8, stmt.column_text(23)),
        .base_commit = try arena.dupe(u8, stmt.column_text(24)),
        .tip = try arena.dupe(u8, stmt.column_text(25)),
        .landed_commit = try arena.dupe(u8, stmt.column_text(26)),
        .commits_json = try arena.dupe(u8, stmt.column_text(27)),
        .retained_ref = try arena.dupe(u8, stmt.column_text(28)),
        .verdicts_json = try arena.dupe(u8, stmt.column_text(29)),
        .files_changed = stmt.column_int(30),
        .insertions = stmt.column_int(31),
        .deletions = stmt.column_int(32),
        .lessons_json = try arena.dupe(u8, stmt.column_text(33)),
        .cleanup_outcome = try arena.dupe(u8, stmt.column_text(34)),
        .cleanup_why = try arena.dupe(u8, stmt.column_text(35)),
        .kind = kind,
        .strategy_name = try arena.dupe(u8, stmt.column_text(37)),
        .source = source,
        .turns = clamp_u32(stmt.column_int(39)),
        .stall_ms = stmt.column_int(40),
        .false_pass = fp,
    };
}

fn clamp_u32(v: i64) u32 {
    if (v <= 0) return 0;
    return std.math.cast(u32, v) orelse std.math.maxInt(u32);
}

fn table_exists(db: Db, name: []const u8) Error!bool {
    var stmt = try db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, name);
    return try stmt.step();
}

fn exec_delete_id(db: Db, sql: [:0]const u8, run_id: []const u8) Error!void {
    var stmt = try db.prepare(sql);
    defer stmt.finalize();
    try stmt.bind_text(1, run_id);
    _ = try stmt.step();
}

/// Removes one ended run's ephemeral rows (matching `lifetime.zig`'s delete sequence, keeping
/// `run_summary` untouched, and deleting `run` last) inside a single transaction.
/// Refuses with `error.RunNotEnded` when the run is still live or has a pending retry.
/// Call ONLY after `record` persisted `run_summary` and worktree cleanup succeeded.
pub fn delete_ephemeral_run(db: Db, run_id: []const u8) DeleteError!bool {
    assert(run_id.len > 0);
    const has_fts = try table_exists(db, "search_fts");
    const has_wf_steps = try table_exists(db, "workflow_step");

    try db.begin_immediate();
    errdefer db.rollback();

    {
        var check_stmt = try db.prepare(
            "SELECT state, coalesce(json_extract(data, '$.retry_at'), 0) " ++
                "FROM run WHERE id = ?1",
        );
        defer check_stmt.finalize();
        try check_stmt.bind_text(1, run_id);
        if (!try check_stmt.step()) {
            try db.commit();
            return false;
        }
        const state = std.meta.stringToEnum(run_module.State, check_stmt.column_text(0)) orelse
            return error.InvalidEnumValue;
        const retry_at = check_stmt.column_int(1);
        if (!state.terminal() or retry_at != 0) return error.RunNotEnded;
    }

    if (has_fts) {
        try exec_delete_id(
            db,
            "DELETE FROM search_fts WHERE rowid IN (" ++
                "SELECT id FROM search_doc WHERE source = " ++ REPORTS_SOURCE ++ " AND unit = ?1)",
            run_id,
        );
    }
    if (has_wf_steps) {
        try exec_delete_id(db, "DELETE FROM workflow_step WHERE run = ?1", run_id);
    }
    // Same per-run order as `lifetime.zig` (`TARGETS`), keeping `run_summary` and deleting `run`
    // last.
    try exec_delete_id(db, "DELETE FROM event WHERE run = ?1", run_id);
    try exec_delete_id(db, "DELETE FROM request WHERE sender = ?1", run_id);
    try exec_delete_id(
        db,
        "DELETE FROM search_doc WHERE source = " ++ REPORTS_SOURCE ++ " AND unit = ?1",
        run_id,
    );
    try exec_delete_id(
        db,
        "DELETE FROM search_unit WHERE source = " ++ REPORTS_SOURCE ++ " AND unit = ?1",
        run_id,
    );
    try exec_delete_id(
        db,
        "DELETE FROM mail WHERE recipient = ?1 OR (read = 1 AND (sender = ?1 OR run = ?1))",
        run_id,
    );
    try exec_delete_id(db, "DELETE FROM summary WHERE session = ?1", run_id);
    try exec_delete_id(db, "DELETE FROM session WHERE kind = 'run' AND id = ?1", run_id);
    try exec_delete_id(db, "DELETE FROM link WHERE a = ?1 OR b = ?1", run_id);

    const deleted = blk: {
        var del_run = try db.prepare("DELETE FROM run WHERE id = ?1");
        defer del_run.finalize();
        try del_run.bind_text(1, run_id);
        _ = try del_run.step();
        break :blk db.changes() > 0;
    };

    try db.commit();
    return deleted;
}

pub const ArchiveResult = struct {
    archive_path: []const u8,
    files_copied: u32 = 0,
};

fn valid_run_id(run_id: []const u8) bool {
    if (run_id.len == 0 or run_id.len > 128) return false;
    if (run_id[0] == '.' and (run_id.len == 1 or (run_id.len == 2 and run_id[1] == '.'))) {
        return false;
    }
    for (run_id) |c| {
        if (std.fs.path.isSep(c) or c == '\\' or c == 0) return false;
    }
    return true;
}

/// Copies a lane's run folder (`<project_root>/.ymir/local/runs/<run_id>` and any worktree-local
/// `<worktree_path>/.ymir/local/runs/<run_id>`) into the durable archive path before cleanup.
/// Default archive path when `archive_root` is empty:
/// `<project_root>/.ymir/local/archive/runs/<run_id>`.
pub fn archive_run_folder(
    io: Io,
    arena: Allocator,
    project_root: []const u8,
    worktree_path: []const u8,
    run_id: []const u8,
    archive_root: []const u8,
) ArchiveError!ArchiveResult {
    if (!valid_run_id(run_id)) return error.BadRunId;
    const dst = if (archive_root.len > 0)
        try std.fmt.allocPrint(arena, "{s}/{s}", .{ archive_root, run_id })
    else
        try std.fmt.allocPrint(arena, "{s}/.ymir/local/archive/runs/{s}", .{
            project_root, run_id,
        });
    if (dst.len > ARCHIVE_PATH_MAX) return error.NameTooLong;

    var copied: u32 = 0;
    var entries: u32 = 0;

    const proj_src = try std.fmt.allocPrint(arena, "{s}/.ymir/local/runs/{s}", .{
        project_root, run_id,
    });
    if (proj_src.len > ARCHIVE_PATH_MAX) return error.NameTooLong;
    try copy_tree_if_present(io, proj_src, dst, &entries, &copied);

    if (worktree_path.len > 0 and !std.mem.eql(u8, worktree_path, project_root)) {
        const wt_src = try std.fmt.allocPrint(arena, "{s}/.ymir/local/runs/{s}", .{
            worktree_path, run_id,
        });
        if (wt_src.len > ARCHIVE_PATH_MAX) return error.NameTooLong;
        const wt_dst = try std.fmt.allocPrint(arena, "{s}/out", .{dst});
        if (wt_dst.len > ARCHIVE_PATH_MAX) return error.NameTooLong;
        try copy_tree_if_present(io, wt_src, wt_dst, &entries, &copied);
    }

    return .{ .archive_path = dst, .files_copied = copied };
}

fn copy_tree_if_present(
    io: Io,
    src_path: []const u8,
    dst_path: []const u8,
    entries: *u32,
    copied: *u32,
) ArchiveError!void {
    const no_follow: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    const stat = Io.Dir.cwd().statFile(io, src_path, no_follow) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    if (stat.kind != .directory) return error.NotDir;

    var src_dir = try Io.Dir.cwd().openDir(io, src_path, .{
        .iterate = true,
        .follow_symlinks = false,
    });
    defer src_dir.close(io);

    try Io.Dir.cwd().createDirPath(io, dst_path);
    const dst_stat = try Io.Dir.cwd().statFile(io, dst_path, no_follow);
    if (dst_stat.kind != .directory) return error.NotDir;

    var dst_dir = try Io.Dir.cwd().openDir(io, dst_path, .{
        .iterate = false,
        .follow_symlinks = false,
    });
    defer dst_dir.close(io);

    try copy_dir_entries(io, src_dir, dst_dir, 0, entries, copied);
}

fn copy_dir_entries(
    io: Io,
    src_dir: Io.Dir,
    dst_dir: Io.Dir,
    depth: u32,
    entries: *u32,
    copied: *u32,
) ArchiveError!void {
    if (depth >= ARCHIVE_DEPTH_MAX) return error.TooDeep;
    var it = src_dir.iterate();
    while (try it.next(io)) |entry| {
        if (entries.* >= ARCHIVE_ENTRIES_MAX) return error.TooManyEntries;
        entries.* += 1;
        var name_buf: [std.fs.max_name_bytes]u8 = undefined;
        if (entry.name.len > name_buf.len) return error.NameTooLong;
        @memcpy(name_buf[0..entry.name.len], entry.name);
        const name = name_buf[0..entry.name.len];
        const st = try src_dir.statFile(io, name, .{ .follow_symlinks = false });
        switch (st.kind) {
            .directory => {
                dst_dir.createDir(io, name, .default_dir) catch |err| switch (err) {
                    error.PathAlreadyExists => {},
                    else => return err,
                };
                const dst_st = try dst_dir.statFile(io, name, .{ .follow_symlinks = false });
                if (dst_st.kind != .directory) return error.NotDir;
                var child_src = try src_dir.openDir(io, name, .{
                    .iterate = true,
                    .follow_symlinks = false,
                });
                defer child_src.close(io);
                var child_dst = try dst_dir.openDir(io, name, .{
                    .iterate = false,
                    .follow_symlinks = false,
                });
                defer child_dst.close(io);
                try copy_dir_entries(io, child_src, child_dst, depth + 1, entries, copied);
            },
            .file => {
                if (st.size > ARCHIVE_FILE_BYTES_MAX) return error.FileTooBig;
                try copy_file(io, src_dir, dst_dir, name);
                copied.* += 1;
            },
            else => return error.NotSupported,
        }
    }
}

fn copy_file(io: Io, src_dir: Io.Dir, dst_dir: Io.Dir, name: []const u8) ArchiveError!void {
    var src_file = try src_dir.openFile(io, name, .{
        .mode = .read_only,
        .follow_symlinks = false,
    });
    defer src_file.close(io);
    var dst_file = try dst_dir.createFile(io, name, .{ .truncate = true });
    defer dst_file.close(io);

    var read_buf: [8192]u8 = undefined;
    var reader = src_file.reader(io, &read_buf);
    var write_buf: [8192]u8 = undefined;
    var writer = dst_file.writer(io, &write_buf);
    var total: u64 = 0;
    while (true) {
        const chunk = reader.interface.take(read_buf.len) catch |err| switch (err) {
            error.EndOfStream => {
                const rem = reader.interface.buffered();
                total += rem.len;
                if (total > ARCHIVE_FILE_BYTES_MAX) return error.FileTooBig;
                if (rem.len > 0) try writer.interface.writeAll(rem);
                break;
            },
            else => return err,
        };
        total += chunk.len;
        if (total > ARCHIVE_FILE_BYTES_MAX) return error.FileTooBig;
        try writer.interface.writeAll(chunk);
    }
    try writer.interface.flush();
}

const testing = std.testing;

test "run_summary: record and read typed strategy stats including nullable false_pass" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const r: Run = .{
        .id = "yw_stats_1",
        .parent = "sup:s1",
        .role = .worker,
        .kind = .fix,
        .model = "test/model-a",
        .task = "Fix parser timeout\nsecond line ignored",
        .plan = 7,
        .step = 2,
        .state = .done,
        .report = .pass,
        .created_ms = 1_000,
        .started_ms = 2_000,
        .ended_ms = 12_000,
        .active_ms = 7_500,
        .attempts = 2,
        .restarts = 1,
        .turns = 14,
        .input = 5_000,
        .output = 1_200,
        .cache_read = 3_000,
        .cache_write = 400,
        .cost_reported = 0.42,
        .wt_branch = "ymir/yw_stats_1",
        .wt_base = "main",
        .wt_tip = "abc1234",
    };
    const rec = try RunSummaryRecord.from_run(arena, &r, "proj-1", .{
        .strategy_name = "lane",
        .source = .trial,
        .landed_commit = "def5678",
        .verdicts_json = "[{\"verdict\":\"approve\"}]",
        .cleanup_outcome = "merged_cleaned",
    });
    try record(db, rec);

    const loaded = (try get(db, arena, "yw_stats_1")).?;
    try testing.expectEqual(TaskKind.fix, loaded.kind);
    try testing.expectEqualStrings("lane", loaded.strategy_name);
    try testing.expectEqual(ResolutionSource.trial, loaded.source);
    try testing.expectEqual(@as(u32, 14), loaded.turns);
    try testing.expectEqual(@as(i64, 2_500), loaded.stall_ms);
    try testing.expectEqual(@as(?bool, null), loaded.false_pass);
    try testing.expectEqualStrings("Fix parser timeout", loaded.task_title);
    try testing.expectEqualStrings("7", loaded.plan);
    try testing.expectEqual(@as(u32, 2), loaded.step);
    try testing.expectEqualStrings("def5678", loaded.landed_commit);
    try testing.expectApproxEqAbs(@as(f64, 0.42), loaded.cost, 1e-9);

    // Update false_pass to clean (0), then to false pass (1).
    try testing.expect(try set_false_pass(db, "yw_stats_1", false));
    const clean = (try get(db, arena, "yw_stats_1")).?;
    try testing.expectEqual(@as(?bool, false), clean.false_pass);

    try testing.expect(try set_false_pass(db, "yw_stats_1", true));
    const fp = (try get(db, arena, "yw_stats_1")).?;
    try testing.expectEqual(@as(?bool, true), fp.false_pass);
    try testing.expect(!try set_false_pass(db, "yw_missing", true));

    // Re-recording with `false_pass = null` preserves the existing verdict (COALESCE upsert).
    try record(db, rec);
    const preserved = (try get(db, arena, "yw_stats_1")).?;
    try testing.expectEqual(@as(?bool, true), preserved.false_pass);

    // Re-recording with an explicit non-null `false_pass` updates the stored value.
    var rec_clean = rec;
    rec_clean.false_pass = false;
    try record(db, rec_clean);
    const updated = (try get(db, arena, "yw_stats_1")).?;
    try testing.expectEqual(@as(?bool, false), updated.false_pass);

    // Out-of-range / negative SQLite integer columns clamp safely instead of panicking.
    try db.exec(
        "UPDATE run_summary SET step = -5, attempts = 5000000000, restarts = -1, " ++
            "turns = 9000000000 WHERE run = 'yw_stats_1'",
    );
    const clamped = (try get(db, arena, "yw_stats_1")).?;
    try testing.expectEqual(@as(u32, 0), clamped.step);
    try testing.expectEqual(std.math.maxInt(u32), clamped.attempts);
    try testing.expectEqual(@as(u32, 0), clamped.restarts);
    try testing.expectEqual(std.math.maxInt(u32), clamped.turns);
}

test "run_summary: delete_ephemeral_run refuses active run and purges terminal run children" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buf: [256]u8 = undefined;
    const db_path = try std.mem.printSentinel(
        &path_buf,
        ".zig-cache/tmp/{s}/project.db",
        .{&tmp.sub_path},
        0,
    );
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, db_path, .read_write, &refusal);
    defer db.close();

    const count_of = struct {
        fn run(conn: Db, sql: [:0]const u8) !i64 {
            var stmt = try conn.prepare(sql);
            defer stmt.finalize();
            _ = try stmt.step();
            return stmt.column_int(0);
        }
    }.run;

    // 1. Active (running) run MUST be refused and leave all rows intact.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, supervisor)
        \\ VALUES ('yw_live', 'sup:s1', 'live', 'running', 1, 0, '{}', 's1', 's1');
        \\INSERT INTO event (at, run, kind, text) VALUES (1, 'yw_live', 'note', 'active');
    );
    try testing.expectError(error.RunNotEnded, delete_ephemeral_run(db, "yw_live"));
    try testing.expectEqual(
        @as(i64, 1),
        try count_of(db, "SELECT count(*) FROM run WHERE id='yw_live'"),
    );
    try testing.expectEqual(
        @as(i64, 1),
        try count_of(db, "SELECT count(*) FROM event WHERE run='yw_live'"),
    );

    // Pending retry on a failed run MUST also be refused.
    try db.exec(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, supervisor)
        \\ VALUES ('yw_retry', 'sup:s1', 'retry', 'failed', 1, 2, '{"retry_at":9999}', 's1', 's1');
    );
    try testing.expectError(error.RunNotEnded, delete_ephemeral_run(db, "yw_retry"));

    // 2. Terminal run purges ephemeral child tables + run row while keeping run_summary intact.
    try db.exec(
        \\CREATE TABLE workflow_step (run TEXT NOT NULL, step TEXT NOT NULL);
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, supervisor)
        \\ VALUES ('yw_term', 'sup:s1', 'done', 'done', 1, 10, '{}', 's1', 's1');
        \\INSERT INTO run (id, parent, name, state, created, ended, data, session, supervisor)
        \\ VALUES ('yw_other', 'sup:s1', 'other', 'done', 1, 10, '{}', 's1', 's1');
        \\INSERT INTO event (at, run, kind, text) VALUES (2, 'yw_term', 'note', 'e1');
        \\INSERT INTO event (at, run, kind, text) VALUES (2, 'yw_other', 'note', 'keep');
        \\INSERT INTO request (at, op, sender, run, body, reply)
        \\ VALUES (2, 'start', 'yw_term', 'yw_term', '{}', '{}');
        \\INSERT INTO search_doc (source, unit, path, line, title, body)
        \\ VALUES (
    ++ REPORTS_SOURCE ++
        \\, 'yw_term', 'p', 1, 't', 'b');
        \\INSERT INTO search_unit (source, unit, stamp) VALUES (
    ++ REPORTS_SOURCE ++
        \\, 'yw_term', '1');
        \\INSERT INTO mail (at, sender, recipient, text, read, run)
        \\ VALUES (2, 'sup:s1', 'yw_term', 'to worker', 0, 'yw_term');
        \\INSERT INTO mail (at, sender, recipient, text, read, run)
        \\ VALUES (3, 'yw_term', 'sup:s1', 'read reply', 1, 'yw_term');
        \\INSERT INTO mail (at, sender, recipient, text, read, run)
        \\ VALUES (4, 'yw_term', 'sup:s1', 'unread notice', 0, 'yw_term');
        \\INSERT INTO summary (session, at, through_seq, text) VALUES ('yw_term', 2, 1, 'sum');
        \\INSERT INTO session (id, kind, title, parent, backend, created, last_seq, last_active)
        \\ VALUES ('yw_term', 'run', 'worker', 's1', 'b', 1, 1, 2);
        \\INSERT INTO link (a, b, kind) VALUES ('yw_term', 's1', 'child');
        \\INSERT INTO workflow_step (run, step) VALUES ('yw_term', 's1');
    );
    try record(db, .{
        .run = "yw_term",
        .project_id = "p1",
        .parent_session = "sup:s1",
        .state = .done,
        .kind = .code,
        .strategy_name = "lane",
        .turns = 5,
    });

    try testing.expect(try delete_ephemeral_run(db, "yw_term"));
    const zero: i64 = 0;
    const one: i64 = 1;
    try testing.expectEqual(zero, try count_of(db, "SELECT count(*) FROM run WHERE id='yw_term'"));
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM event WHERE run='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM request WHERE sender='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM search_doc WHERE unit='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM search_unit WHERE unit='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM mail WHERE recipient='yw_term'"),
    );
    try testing.expectEqual(
        one,
        try count_of(db, "SELECT count(*) FROM mail WHERE sender='yw_term' AND read=0"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM mail WHERE sender='yw_term' AND read=1"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM summary WHERE session='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM session WHERE id='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM link WHERE a='yw_term' OR b='yw_term'"),
    );
    try testing.expectEqual(
        zero,
        try count_of(db, "SELECT count(*) FROM workflow_step WHERE run='yw_term'"),
    );

    // Durable run_summary and unrelated runs stay intact.
    try testing.expectEqual(
        one,
        try count_of(db, "SELECT count(*) FROM run_summary WHERE run='yw_term'"),
    );
    try testing.expectEqual(one, try count_of(db, "SELECT count(*) FROM run WHERE id='yw_other'"));
    try testing.expectEqual(
        one,
        try count_of(db, "SELECT count(*) FROM event WHERE run='yw_other'"),
    );
    // Deleting a missing run returns false cleanly.
    try testing.expect(!try delete_ephemeral_run(db, "yw_term"));
}

test "store: run_summary forward migration adds strategy columns and keeps rows" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const OLD_RUN_SUMMARY_DDL =
        \\CREATE TABLE run_summary (run TEXT PRIMARY KEY, project_id TEXT NOT NULL,
        \\ parent_session TEXT NOT NULL DEFAULT '', of TEXT NOT NULL DEFAULT '',
        \\ agent TEXT NOT NULL DEFAULT '', model TEXT NOT NULL DEFAULT '',
        \\ task_title TEXT NOT NULL DEFAULT '', plan TEXT NOT NULL DEFAULT '',
        \\ step INTEGER NOT NULL DEFAULT 0, state TEXT NOT NULL,
        \\ result TEXT NOT NULL DEFAULT '', error TEXT NOT NULL DEFAULT '',
        \\ created_ms INTEGER NOT NULL DEFAULT 0, started_ms INTEGER NOT NULL DEFAULT 0,
        \\ ended_ms INTEGER NOT NULL DEFAULT 0, attempts INTEGER NOT NULL DEFAULT 0,
        \\ restarts INTEGER NOT NULL DEFAULT 0, input INTEGER NOT NULL DEFAULT 0,
        \\ output INTEGER NOT NULL DEFAULT 0, cache_read INTEGER NOT NULL DEFAULT 0,
        \\ cache_write INTEGER NOT NULL DEFAULT 0, cost REAL NOT NULL DEFAULT 0,
        \\ branch TEXT NOT NULL DEFAULT '', base TEXT NOT NULL DEFAULT '',
        \\ base_commit TEXT NOT NULL DEFAULT '', tip TEXT NOT NULL DEFAULT '',
        \\ landed_commit TEXT NOT NULL DEFAULT '', commits_json TEXT NOT NULL DEFAULT '[]',
        \\ retained_ref TEXT NOT NULL DEFAULT '', verdicts_json TEXT NOT NULL DEFAULT '[]',
        \\ files_changed INTEGER NOT NULL DEFAULT 0, insertions INTEGER NOT NULL DEFAULT 0,
        \\ deletions INTEGER NOT NULL DEFAULT 0, lessons_json TEXT NOT NULL DEFAULT '[]',
        \\ cleanup_outcome TEXT NOT NULL DEFAULT '', cleanup_why TEXT NOT NULL DEFAULT '');
        \\CREATE TABLE mail (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
        \\ sender TEXT NOT NULL, recipient TEXT NOT NULL, text TEXT NOT NULL,
        \\ kind TEXT, priority TEXT, run TEXT, status TEXT, exit INTEGER,
        \\ tip TEXT, verdict TEXT);
        \\INSERT INTO run_summary (run, project_id, state, input, output, cost, tip)
        \\ VALUES ('yw_legacy', 'proj-old', 'done', 100, 50, 0.15, 'aaa111');
    ;

    // Test both v6 and v7 project DBs without the new run_summary columns.
    for ([_]u32{ 6, 7 }) |ver| {
        var path_buf: [256]u8 = undefined;
        const db_path = try std.mem.printSentinel(
            &path_buf,
            ".zig-cache/tmp/{s}/project-v{d}.db",
            .{ &tmp.sub_path, ver },
            0,
        );
        {
            var raw = try Db.open(db_path, .read_write_create);
            defer raw.close();
            try raw.exec(OLD_RUN_SUMMARY_DDL);
            try raw.set_user_version(ver);
        }

        // Open through store.open twice to verify idempotency and version preservation.
        for (0..2) |_| {
            var refusal: store.Refusal = .{};
            var db = try store.open(.project, db_path, .read_write, &refusal);
            defer db.close();
            try testing.expectEqual(ver, try db.user_version());

            var stmt = try db.prepare(
                "SELECT project_id, state, input, output, cost, tip, " ++
                    "kind, strategy, source, turns, stall_ms, false_pass " ++
                    "FROM run_summary WHERE run = 'yw_legacy'",
            );
            defer stmt.finalize();
            try testing.expect(try stmt.step());
            try testing.expectEqualStrings("proj-old", stmt.column_text(0));
            try testing.expectEqualStrings("done", stmt.column_text(1));
            try testing.expectEqual(@as(i64, 100), stmt.column_int(2));
            try testing.expectEqual(@as(i64, 50), stmt.column_int(3));
            try testing.expectApproxEqAbs(@as(f64, 0.15), stmt.column_float(4), 1e-9);
            try testing.expectEqualStrings("aaa111", stmt.column_text(5));
            try testing.expectEqualStrings("", stmt.column_text(6));
            try testing.expectEqualStrings("", stmt.column_text(7));
            try testing.expectEqualStrings("", stmt.column_text(8));
            try testing.expectEqual(@as(i64, 0), stmt.column_int(9));
            try testing.expectEqual(@as(i64, 0), stmt.column_int(10));
            try testing.expectEqual(sqlite.ColumnType.null, stmt.column_type(11));
        }
    }
}
