//! The end of a subagent run (docs/design/subagent-lifetime.md): once its end notice reached its
//! parent, its rows leave project.db and the host removes its session files from its run
//! folder; a subagent's own files there stay.
//! A run whose cleanup still waits loses only its events, requests and search unit.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const sqlite = @import("../store/sqlite.zig");
const db_module = @import("db.zig");
const branch_ledger = @import("branch_ledger.zig");
const retention = @import("retention.zig");
const settings_table = @import("../settings/table.zig");
const created_paths = @import("created_paths.zig");
const Actor = @import("actor.zig");
const paths = @import("../platform/paths.zig");
const run_module = @import("run.zig");
const search = @import("../search/search.zig");
const store = @import("../store/store.zig");

const Db = db_module.Db;

/// A notice counts as settled this long after its delivery: the parent's transcript holds it.
pub const GRACE_MS: i64 = 60 * std.time.ms_per_s;
/// How often the host looks for runs that may go.
pub const CHECK_MS: i64 = 60 * std.time.ms_per_s;
/// The runs one transaction deletes at most.
pub const BATCH_MAX: u32 = 64;
/// The batches one purge call runs at most per tier; past it `Outcome.truncated` says so.
pub const BATCHES_MAX: u32 = 1024;

pub const Error = db_module.Error;

/// `live`: the automatic check, which needs the delivered notice row. `legacy`: the
/// maintenance, which also takes rows written before the told mark and the notice's `run`.
pub const Scope = enum { live, legacy };
/// `whole`: every row of the run goes. `partial`: its cleanup waits, so its row, mail and
/// folder stay; its events, requests and search unit go.
pub const Tier = enum { whole, partial };

pub const Table = enum {
    event,
    request,
    search_doc,
    search_unit,
    mail,
    summary,
    run_summary,
    session,
    link,
    run,
};

pub const Count = struct { rows: u64 = 0, bytes: u64 = 0 };

/// A run that went whole, with the text its folder keeps (empty: none).
pub const Gone = struct { id: []const u8, report: []const u8 };

pub const Options = struct {
    scope: Scope,
    /// Count only; change nothing.
    dry: bool,
    now_ms: i64,
    /// The project whose run folders go with the rows of a whole run; null: the folders stay.
    folders: ?Folders = null,
    /// Retention age in days from project settings (default 30).
    retention_days: u32 = settings_table.RETENTION_DEFAULT_DAYS,
};

/// The project root of the run folders `<root>/.ymir/local/runs/<id>`.
pub const Folders = struct { io: Io, root: []const u8 };

/// `folders`: run folders that went (or would go) because only server files were in them.
/// `files` and `bytes`: the server files that went (or would go).
pub const FolderCount = struct { folders: u32 = 0, files: u32 = 0, bytes: u64 = 0 };

pub const Outcome = struct {
    whole: u32 = 0,
    partial: u32 = 0,
    counts: std.EnumArray(Table, Count) = .initFill(.{}),
    /// The runs that went whole (a real purge only), in `arena`.
    gone: []const Gone = &.{},
    /// Rejected or superseded branch bundles pruned during this pass.
    bundles_pruned: u32 = 0,
    /// True when stored non-prunable bundles remain above the total size limit after this pass.
    bundles_over_limit: bool = false,
    /// Remaining stored bundle bytes after this pass.
    bundles_remaining_bytes: u64 = 0,
    /// The server files and the emptied run folders of the whole runs (`SERVER_FILES`).
    folders: FolderCount = .{},
    /// A tier stopped at `BATCHES_MAX`: more runs may wait.
    truncated: bool = false,
};

const IDS = "(SELECT value FROM json_each(?1))";
const REPORTS = std.fmt.comptimePrint("{d}", .{@backingInt(search.Source.reports)});

fn text_bytes(comptime column: []const u8) []const u8 {
    return "length(CAST(" ++ column ++ " AS BLOB))";
}

const Target = struct { table: Table, where: []const u8, bytes: []const u8, partial: bool };

/// What goes, in this order (search_fts goes before search_doc, the run row last).
const TARGETS = [_]Target{
    .{ .table = .event, .where = "run IN " ++ IDS, .bytes = text_bytes("text"), .partial = true },
    .{
        .table = .request,
        .where = "sender IN " ++ IDS,
        .bytes = text_bytes("body"),
        .partial = true,
    },
    .{
        .table = .search_doc,
        .where = "source = " ++ REPORTS ++ " AND unit IN " ++ IDS,
        .bytes = text_bytes("title") ++ " + " ++ text_bytes("body"),
        .partial = true,
    },
    .{
        .table = .search_unit,
        .where = "source = " ++ REPORTS ++ " AND unit IN " ++ IDS,
        .bytes = text_bytes("stamp"),
        .partial = true,
    },
    .{
        .table = .mail,
        .where = "recipient IN " ++ IDS ++ " OR (read = 1 AND (sender IN " ++ IDS ++
            " OR run IN " ++ IDS ++ "))",
        .bytes = text_bytes("text"),
        .partial = false,
    },
    .{
        .table = .summary,
        .where = "session IN " ++ IDS,
        .bytes = text_bytes("text"),
        .partial = false,
    },
    .{
        .table = .run_summary,
        .where = "run IN " ++ IDS,
        .bytes = text_bytes("result") ++ " + " ++ text_bytes("error"),
        .partial = false,
    },
    .{
        .table = .session,
        .where = "kind = 'run' AND id IN " ++ IDS,
        .bytes = text_bytes("title"),
        .partial = false,
    },
    .{
        .table = .link,
        .where = "a IN " ++ IDS ++ " OR b IN " ++ IDS,
        .bytes = text_bytes("a") ++ " + " ++ text_bytes("b"),
        .partial = false,
    },
    .{
        .table = .run,
        .where = "id IN " ++ IDS,
        .bytes = text_bytes("data") ++ " + " ++ text_bytes("answer"),
        .partial = false,
    },
};

comptime {
    assert(TARGETS.len == std.enums.values(Table).len);
    assert(TARGETS[TARGETS.len - 1].table == .run);
}

/// The FTS rows of the search docs that go; the table exists only after a search index opened.
const FTS_DELETE = "DELETE FROM search_fts WHERE rowid IN (SELECT id FROM search_doc WHERE " ++
    "source = " ++ REPORTS ++ " AND unit IN " ++ IDS ++ ")";
/// Workflow journal rows go with their owner run; the table exists only after a workflow ran.
const WORKFLOW_STEP_DELETE = "DELETE FROM workflow_step WHERE run IN " ++ IDS;

// The rules of docs/design/subagent-lifetime.md, on run `r`. `?1`: the settled cutoff
// (now - GRACE_MS).

/// Rule 1: ended, no automatic retry pending.
const ENDED = "r.state IN ('done', 'failed', 'cancelled', 'died') AND " ++
    "coalesce(json_extract(r.data, '$.retry_at'), 0) = 0";
/// Rule 2: the end notice went out.
const TOLD_LIVE = "json_extract(r.data, '$.told') = 1";
/// A row written before the told mark existed has no `told` member: the old host told at once.
const TOLD_LEGACY = "coalesce(json_extract(r.data, '$.told'), 1) = 1";
/// The notice of the run's last end reached its reader `GRACE_MS` ago.
const NOTICE_SETTLED = "m.kind = 'child_end' AND m.at >= r.ended AND m.read = 1 AND " ++
    "m.failed = '' AND max(m.delivered, m.at) <= ?1";
/// A notice of the run's last end that waits, failed, or is too fresh.
const NOTICE_OPEN = "m.kind = 'child_end' AND m.at >= r.ended AND (m.read = 0 OR " ++
    "m.failed <> '' OR max(m.delivered, m.at) > ?1)";
/// Mail from the host with no kind: a notice from before the typed mail. Only its text names
/// its run.
const UNTYPED_NOTICE = "u.kind IS NULL AND u.sender = '" ++ db_module.SENDER_YMIR ++ "'";
/// The maintenance: no unread notice from before the typed mail names the run.
const NO_UNREAD_OLD_NOTICE = "NOT EXISTS (SELECT 1 FROM mail u WHERE u.read = 0 AND " ++
    UNTYPED_NOTICE ++ " AND instr(u.text, r.id) > 0)";
/// The maintenance: a row with the told mark needs its delivered notice row, as the automatic
/// check does. Only a row from before the mark goes with no notice row.
const TOLD_LEGACY_SETTLED = "(json_extract(r.data, '$.told') IS NULL OR EXISTS (SELECT 1 FROM " ++
    "mail m WHERE m.run = r.id AND " ++ NOTICE_SETTLED ++ "))";
/// Rule 5: no end notice of another run waits unread at it. A parent that ended `done` or
/// `cancelled` still hears its children (`Actor.report_to`): the result in that notice
/// reached nobody yet, and it goes with the mail of its recipient.
const NO_UNREAD_NOTICE = "NOT EXISTS (SELECT 1 FROM mail u WHERE u.recipient = r.id AND " ++
    "u.read = 0 AND (u.kind = 'child_end' OR (" ++ UNTYPED_NOTICE ++ ")))";
/// Rule 3: its cleanup does not wait and none of its worktrees stays. `done` with a worktree
/// path is a worktree that a person keeps (`cleanup_decide`, `keep`): the row stays for a
/// resume and a later cleanup. A cleanup that removes the worktree clears the path.
const RESOLVED = "(coalesce(json_extract(r.data, '$.cleanup'), '') = 'deleted' OR " ++
    "(coalesce(json_extract(r.data, '$.cleanup'), '') IN ('', 'done') AND " ++
    "coalesce(json_extract(r.data, '$.wt_path'), '') = ''))";
/// Rule 4: no run under it stays. A child goes only by these rules, so each level holds the
/// level above it: a run goes after every run of its subtree went, and no run that stays
/// loses an ancestor (`Actor.session_of`, `Actor.report_to`). The check needs no walk of the
/// tree, at any depth.
const NO_CHILD = "NOT EXISTS (SELECT 1 FROM run c WHERE c.parent = r.id)";
/// Rule 6: parent has ended (when parent is a subagent run in `run`; sessions have no row there).
/// Keeps ended children queryable while their parent orchestrator is still live.
const PARENT_ENDED = "NOT EXISTS (SELECT 1 FROM run p WHERE p.id = r.parent AND NOT " ++
    "(p.state IN ('done', 'failed', 'cancelled', 'died') AND " ++
    "coalesce(json_extract(p.data, '$.retry_at'), 0) = 0))";
/// Rule 7: evidence retention expiry (`retention_days`, default 30). `?4`: `now_ms - max_age_ms`.
const RETENTION_EXPIRED = "r.ended <= ?4";

/// The ids of one batch after `?3`, at most `?2`, in id order.
fn select_sql(comptime scope: Scope, comptime tier: Tier) [:0]const u8 {
    const rules = switch (tier) {
        .whole => " AND " ++ RESOLVED ++ " AND " ++ NO_CHILD ++ " AND " ++ NO_UNREAD_NOTICE ++
            " AND " ++ PARENT_ENDED ++ " AND " ++ RETENTION_EXPIRED,
        // Only a run that still has such rows: one scan of each table, not one per run.
        .partial => " AND NOT " ++ RESOLVED ++ " AND r.id IN (SELECT run FROM event UNION " ++
            "SELECT sender FROM request UNION SELECT unit FROM search_unit WHERE source = " ++
            REPORTS ++ ")",
    };
    const page = " AND r.id > ?3 ORDER BY r.id LIMIT ?2";
    return switch (scope) {
        // From the notice rows: the mail table is read once, not once per run.
        .live => "SELECT DISTINCT r.id FROM mail m JOIN run r ON r.id = m.run WHERE " ++
            NOTICE_SETTLED ++ " AND " ++ ENDED ++ " AND " ++ TOLD_LIVE ++ rules ++ page,
        .legacy => "SELECT r.id FROM run r WHERE " ++ ENDED ++ " AND " ++ TOLD_LEGACY ++
            " AND r.ended <= ?1 AND NOT EXISTS (SELECT 1 FROM mail m WHERE m.run = r.id AND " ++
            NOTICE_OPEN ++ ") AND " ++ NO_UNREAD_OLD_NOTICE ++ " AND " ++ TOLD_LEGACY_SETTLED ++
            rules ++ page,
    };
}

/// The report of a run that goes: the last end notice, else the final answer.
const REPORT_SQL = "SELECT r.id, coalesce((SELECT m.text FROM mail m WHERE m.run = r.id AND " ++
    "m.kind = 'child_end' ORDER BY m.id DESC LIMIT 1), r.answer) FROM run r WHERE r.id IN " ++ IDS;

/// Counts (dry) or deletes the rows of the runs that may go, in batches of `BATCH_MAX`, one
/// transaction each. A run that `actor` holds goes only when its entry agrees (ended, told,
/// saved) and the actor holds no run under it; the actor then forgets the entry. One call
/// takes the runs that may go at its start: a parent goes in a later call than its last
/// child. Texts go in `arena`.
pub fn purge(db: Db, arena: Allocator, actor: *Actor, options: Options) Error!Outcome {
    var outcome: Outcome = .{};
    var gone: std.ArrayList(Gone) = .empty;
    const cutoff = options.now_ms - GRACE_MS;
    const retention_cutoff = options.now_ms - retention.max_age_ms_for(options.retention_days);
    const fts = try table_exists(db, "search_fts");
    const wf_steps = try table_exists(db, "workflow_step");
    inline for (.{ Tier.whole, Tier.partial }) |tier| {
        const sql = switch (options.scope) {
            inline else => |scope| comptime select_sql(scope, tier),
        };
        // Every id of the tier before the first delete: a delete frees the parent of a run,
        // and a real purge must take the runs that its dry run counted, not more.
        const ids = try eligible(
            db,
            arena,
            actor,
            sql,
            tier,
            cutoff,
            retention_cutoff,
            &outcome.truncated,
        );
        var start: usize = 0;
        while (start < ids.len) : (start += BATCH_MAX) {
            const listed = ids[start..@min(start + BATCH_MAX, ids.len)];
            // The server files go before the rows: a crash between them leaves rows that the
            // next purge takes again, never a session that no row names.
            const batch = if (tier == .whole and options.folders != null)
                try folders_cleared(
                    db,
                    options.folders.?,
                    arena,
                    listed,
                    options.dry,
                    options.now_ms,
                    &outcome.folders,
                )
            else
                listed;
            if (batch.len == 0) continue;
            const json = try ids_json(arena, batch);
            switch (tier) {
                .whole => outcome.whole += @intCast(batch.len),
                .partial => outcome.partial += @intCast(batch.len),
            }
            try count_batch(db, json, tier, &outcome.counts);
            if (options.dry) continue;
            if (tier == .whole) {
                try reports_of(db, arena, json, &gone);
                try ensure_spend_daily(db);
            }
            try delete_batch(db, json, tier, fts, wf_steps, options.now_ms);
            if (tier == .whole) {
                for (batch) |id| actor.forget(id);
            }
        }
    }
    if (!options.dry) {
        if (options.folders) |folders| {
            const pruned = retention.prune_pass(
                db,
                folders.io,
                folders.root,
                arena,
                options.now_ms,
                .{ .max_age_ms = retention.max_age_ms_for(options.retention_days) },
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => blk: {
                    std.log.warn("subagents: retention prune failed: {t}", .{err});
                    break :blk retention.PruneOutcome{};
                },
            };
            outcome.bundles_pruned = pruned.pruned;
            outcome.bundles_over_limit = pruned.over_limit_non_prunable;
            outcome.bundles_remaining_bytes = pruned.remaining_bytes;
        }
    }
    outcome.gone = try gone.toOwnedSlice(arena);
    if (options.dry) assert(outcome.gone.len == 0);
    return outcome;
}

/// The ids of every page of `sql` that nothing holds, in id order: at most `BATCHES_MAX` pages;
/// past them `truncated` says that more runs may wait.
fn eligible(
    db: Db,
    arena: Allocator,
    actor: *Actor,
    sql: [:0]const u8,
    comptime tier: Tier,
    cutoff: i64,
    retention_cutoff: i64,
    truncated: *bool,
) Error![]const []const u8 {
    var ids: std.ArrayList([]const u8) = .empty;
    var after: []const u8 = "";
    var pages: u32 = 0;
    while (true) : (pages += 1) {
        if (pages >= BATCHES_MAX) {
            truncated.* = true;
            break;
        }
        const page = try ids_page(db, arena, sql, tier, cutoff, retention_cutoff, after);
        if (page.len == 0) break;
        after = page[page.len - 1];
        try ids.appendSlice(arena, try held_by_none(db, arena, actor, tier, page));
    }
    return ids.items;
}

fn table_exists(db: Db, name: []const u8) Error!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1",
    );
    defer statement.finalize();
    try statement.bind_text(1, name);
    return try statement.step();
}

/// The ids of the next page after `after`, in `arena`.
fn ids_page(
    db: Db,
    arena: Allocator,
    sql: [:0]const u8,
    comptime tier: Tier,
    cutoff: i64,
    retention_cutoff: i64,
    after: []const u8,
) Error![]const []const u8 {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_int(1, cutoff);
    try statement.bind_int(2, BATCH_MAX);
    try statement.bind_text(3, after);
    if (tier == .whole) try statement.bind_int(4, retention_cutoff);
    var ids: std.ArrayList([]const u8) = try .initCapacity(arena, BATCH_MAX);
    while (try statement.step()) {
        if (ids.items.len >= BATCH_MAX) return error.BadRow;
        ids.appendAssumeCapacity(try arena.dupe(u8, statement.column_text(0)));
    }
    return ids.items;
}

/// The ids whose actor entry, if any, agrees that the run ended, was told and was saved, and
/// that no run of the actor has as its parent (a child with no row yet holds its parent too),
/// and that are not review runs of an open lane.
fn held_by_none(
    db: Db,
    arena: Allocator,
    actor: *Actor,
    comptime tier: Tier,
    page: []const []const u8,
) Allocator.Error![]const []const u8 {
    var ids: std.ArrayList([]const u8) = try .initCapacity(arena, page.len);
    for (page) |id| {
        if (actor.find(id)) |index| {
            const entry = &actor.entries.items[index];
            if (!entry.run.state.terminal()) continue;
            if (!entry.run.told) continue;
            if (entry.run.retry_at != 0) continue;
            if (entry.preparing or entry.unsaved or entry.dirty) continue;
            if (entry.answer_unsaved != null) continue;
        }
        if (has_actor_child(actor, id)) continue;
        if (tier == .whole and parent_live(db, actor, id)) continue;
        if (tier == .whole and workflow_held(db, id)) continue;
        if (review_lane_open(db, actor, id)) continue;
        ids.appendAssumeCapacity(id);
    }
    return ids.items;
}

/// True when `id` is a workflow run that is held (`held_for_user` in the branch
/// ledger or kept by user).
fn workflow_held(db: Db, id: []const u8) bool {
    return workflow_held_raw(db, id) catch |err| {
        std.log.warn("subagents: workflow held check for {s} failed: {t}", .{ id, err });
        return true;
    };
}

fn workflow_held_raw(db: Db, id: []const u8) Error!bool {
    var stmt = try db.prepare(
        \\SELECT coalesce(json_extract(data, '$.cleanup_why'), '')
        \\ FROM run WHERE id = ?1 AND json_extract(data, '$.role') = 'workflow' LIMIT 1
    );
    defer stmt.finalize();
    try stmt.bind_text(1, id);
    if (!try stmt.step()) return false;
    if (std.mem.startsWith(u8, stmt.column_text(0), run_module.CleanupWhy.KEPT)) return true;
    return branch_ledger.is_held(db, id) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
}

/// True when `id`'s parent run is live in `actor` (non-terminal or pending retry).
/// SQL `PARENT_ENDED` checks persisted rows; this covers in-memory actor state.
fn parent_live(db: Db, actor: *const Actor, id: []const u8) bool {
    return parent_live_raw(db, actor, id) catch |err| {
        std.log.warn("subagents: parent check for {s} failed: {t}", .{ id, err });
        return true;
    };
}

fn parent_live_raw(db: Db, actor: *const Actor, id: []const u8) Error!bool {
    var parent_buf: [RUN_ID_BYTES_MAX]u8 = undefined;
    const parent: []const u8 = if (actor.find(id)) |index|
        actor.entries.items[index].run.parent
    else blk: {
        var stmt = try db.prepare("SELECT parent FROM run WHERE id = ?1 LIMIT 1");
        defer stmt.finalize();
        try stmt.bind_text(1, id);
        if (!try stmt.step()) return false;
        const raw = stmt.column_text(0);
        if (raw.len == 0 or raw.len > parent_buf.len) return false;
        @memcpy(parent_buf[0..raw.len], raw);
        break :blk parent_buf[0..raw.len];
    };
    if (parent.len == 0) return false;
    if (actor.find(parent)) |parent_index| {
        const p = &actor.entries.items[parent_index].run;
        if (!p.state.terminal() or p.retry_at != 0) return true;
    }
    return false;
}

/// True when `id` is a review run (`kind == .review`, non-empty `of`) whose lane run is not
/// ended or whose lane branch row has no final disposition (`merged`, `rejected`, `superseded`).
/// Holds only `id` on a database error; treats an unknown lane state as terminal.
fn review_lane_open(db: Db, actor: *const Actor, id: []const u8) bool {
    return review_lane_open_raw(db, actor, id) catch |err| {
        std.log.warn("subagents: review lane check for {s} failed: {t}", .{ id, err });
        return true;
    };
}

fn review_lane_open_raw(
    db: Db,
    actor: *const Actor,
    id: []const u8,
) (Error || branch_ledger.Error)!bool {
    var of_buf: [128]u8 = undefined;
    const ReviewTarget = struct { kind: run_module.TaskKind, of: []const u8 };
    const target: ReviewTarget = if (actor.find(id)) |index| blk: {
        const run = &actor.entries.items[index].run;
        break :blk .{ .kind = run.kind, .of = run.of };
    } else blk: {
        var stmt = try db.prepare(
            "SELECT coalesce(json_extract(data, '$.kind'), ''), " ++
                "coalesce(json_extract(data, '$.of'), '') FROM run WHERE id = ?1 LIMIT 1",
        );
        defer stmt.finalize();
        try stmt.bind_text(1, id);
        if (!try stmt.step()) return false;
        const kind = std.meta.stringToEnum(run_module.TaskKind, stmt.column_text(0)) orelse
            return false;
        const raw_of = stmt.column_text(1);
        if (raw_of.len == 0 or raw_of.len > of_buf.len) return false;
        @memcpy(of_buf[0..raw_of.len], raw_of);
        break :blk .{ .kind = kind, .of = of_buf[0..raw_of.len] };
    };
    if (target.kind != .review or target.of.len == 0) return false;
    if (actor.find(target.of)) |lane_index| {
        if (!actor.entries.items[lane_index].run.state.terminal()) return true;
    }
    {
        var lane_stmt = try db.prepare("SELECT state FROM run WHERE id = ?1 LIMIT 1");
        defer lane_stmt.finalize();
        try lane_stmt.bind_text(1, target.of);
        if (try lane_stmt.step()) {
            const raw_state = lane_stmt.column_text(0);
            if (std.meta.stringToEnum(run_module.State, raw_state)) |state| {
                if (!state.terminal()) return true;
            } else {
                std.log.warn(
                    "subagents: review {s} lane {s} has unknown state {s}; treating as terminal",
                    .{ id, target.of, raw_state },
                );
            }
        }
    }
    return try branch_ledger.has_open_branch(db, target.of);
}

fn has_actor_child(actor: *const Actor, id: []const u8) bool {
    for (actor.entries.items) |entry| {
        if (!entry.gone and std.mem.eql(u8, entry.run.parent, id)) return true;
    }
    return false;
}

fn ids_json(arena: Allocator, ids: []const []const u8) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(arena, ids, .{});
}

fn count_batch(
    db: Db,
    json: []const u8,
    tier: Tier,
    counts: *std.EnumArray(Table, Count),
) Error!void {
    inline for (TARGETS) |target| {
        if (tier == .whole or target.partial) {
            var statement = try db.prepare("SELECT count(*), coalesce(sum(" ++ target.bytes ++
                "), 0) FROM " ++ @tagName(target.table) ++ " WHERE " ++ target.where);
            defer statement.finalize();
            try statement.bind_text(1, json);
            if (!try statement.step()) return error.BadRow;
            const count = counts.getPtr(target.table);
            count.rows += @intCast(statement.column_int(0));
            count.bytes += @intCast(statement.column_int(1));
        }
    }
}

fn reports_of(db: Db, arena: Allocator, json: []const u8, gone: *std.ArrayList(Gone)) Error!void {
    var statement = try db.prepare(REPORT_SQL);
    defer statement.finalize();
    try statement.bind_text(1, json);
    var rows: u32 = 0;
    while (try statement.step()) : (rows += 1) {
        if (rows >= BATCH_MAX) return error.BadRow;
        try gone.append(arena, .{
            .id = try arena.dupe(u8, statement.column_text(0)),
            .report = try arena.dupe(u8, statement.column_text(1)),
        });
    }
}

fn ensure_spend_daily(db: Db) Error!void {
    var refusal: store.Refusal = .{};
    store.ensure(db, store.schema.in_place.spend_daily, &refusal) catch |err| switch (err) {
        error.VersionNewer, error.VersionOlder, error.ObjectMismatch => return error.BadRow,
        else => |sql_err| return sql_err,
    };
}

/// Formats epoch milliseconds as UTC `YYYY-MM-DD`.
fn utc_day(buf: *[10]u8, ms: i64) []const u8 {
    const secs: u64 = if (ms > 0) @intCast(@divFloor(ms, std.time.ms_per_s)) else 0;
    const epoch_day = std.time.epoch.EpochSeconds.getEpochDay(.{ .secs = secs });
    const year_day = epoch_day.calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    return std.mem.print(buf, "{d:0>4}-{d:0>2}-{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        month_day.day_index + 1,
    }) catch unreachable;
}

const ROLLUP_SELECT_SQL = "SELECT ended, created, coalesce(json_extract(data, '$.model'), ''), " ++
    "coalesce(json_extract(data, '$.input'), 0), coalesce(json_extract(data, '$.output'), 0), " ++
    "coalesce(json_extract(data, '$.cache_read'), 0), " ++
    "coalesce(json_extract(data, '$.cache_write'), 0), " ++
    "coalesce(cost_reported, coalesce(json_extract(data, '$.cost'), 0)), cost_estimate " ++
    "FROM run WHERE id IN " ++ IDS;

const ROLLUP_UPSERT_SQL = "INSERT INTO spend_daily (day, provider, model, runs, input, output, " ++
    "cache_read, cache_write, cost_reported, cost_estimate) " ++
    "VALUES (?1, ?2, ?3, 1, ?4, ?5, ?6, ?7, ?8, ?9) " ++
    "ON CONFLICT(day, provider, model) DO UPDATE SET " ++
    "runs = spend_daily.runs + 1, " ++
    "input = spend_daily.input + excluded.input, " ++
    "output = spend_daily.output + excluded.output, " ++
    "cache_read = spend_daily.cache_read + excluded.cache_read, " ++
    "cache_write = spend_daily.cache_write + excluded.cache_write, " ++
    "cost_reported = spend_daily.cost_reported + excluded.cost_reported, " ++
    "cost_estimate = CASE WHEN excluded.cost_estimate IS NULL THEN spend_daily.cost_estimate " ++
    "ELSE coalesce(spend_daily.cost_estimate, 0) + excluded.cost_estimate END";

/// Folds each run in `json` into `spend_daily` before its row is deleted.
fn rollup_batch(db: Db, json: []const u8, now_ms: i64) Error!void {
    var sel = try db.prepare(ROLLUP_SELECT_SQL);
    defer sel.finalize();
    try sel.bind_text(1, json);
    var ins = try db.prepare(ROLLUP_UPSERT_SQL);
    defer ins.finalize();
    var rows: u32 = 0;
    while (try sel.step()) : (rows += 1) {
        if (rows >= BATCH_MAX) return error.BadRow;
        const ended = sel.column_int(0);
        const created = sel.column_int(1);
        const ts = if (ended > 0) ended else if (created > 0) created else now_ms;
        var day_buf: [10]u8 = undefined;
        const day = utc_day(&day_buf, ts);
        const parts = run_module.split_model(sel.column_text(2));
        ins.reset();
        try ins.bind_text(1, day);
        try ins.bind_text(2, parts.provider);
        try ins.bind_text(3, parts.model);
        try ins.bind_int(4, sel.column_int(3));
        try ins.bind_int(5, sel.column_int(4));
        try ins.bind_int(6, sel.column_int(5));
        try ins.bind_int(7, sel.column_int(6));
        try ins.bind_float(8, sel.column_float(7));
        if (sel.column_type(8) == .null) {
            try ins.bind_null(9);
        } else {
            try ins.bind_float(9, sel.column_float(8));
        }
        _ = try ins.step();
    }
}

const WORKFLOW_TIP_BYTES_MAX: usize = 512;

fn has_workflow_steps_in_batch(db: Db, json: []const u8) Error!bool {
    var stmt = try db.prepare("SELECT 1 FROM workflow_step WHERE run IN " ++ IDS ++ " LIMIT 1");
    defer stmt.finalize();
    try stmt.bind_text(1, json);
    return try stmt.step();
}

fn insert_workflow_prune_event(
    ins: *sqlite.Statement,
    run_id: []const u8,
    tip: []const u8,
    size_bytes: u64,
    now_ms: i64,
) Error!void {
    ins.reset();
    const size_i64: i64 = std.math.cast(i64, size_bytes) orelse std.math.maxInt(i64);
    try ins.bind_text(1, run_id);
    try ins.bind_text(2, branch_ledger.WORKFLOW_EVENT_BRANCH);
    try ins.bind_text(3, if (tip.len > 0) tip else "run");
    try ins.bind_int(4, size_i64);
    try ins.bind_text(5, @tagName(branch_ledger.PruneReason.age));
    try ins.bind_int(6, now_ms);
    _ = try ins.step();
}

/// Records one `branch_event` row per workflow run in `json` whose `workflow_step` rows are
/// about to be deleted in this transaction.
fn record_workflow_prune_events(db: Db, json: []const u8, now_ms: i64) Error!void {
    var sel = try db.prepare(
        "SELECT run, n, verb, " ++
            "length(CAST(input AS BLOB)) + length(CAST(coalesce(result, '') AS BLOB)) " ++
            "FROM workflow_step WHERE run IN " ++ IDS ++ " ORDER BY run ASC, n ASC",
    );
    defer sel.finalize();
    try sel.bind_text(1, json);

    var ins = try db.prepare(
        \\INSERT INTO branch_event (run, branch, tip, size, reason, at)
        \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6)
    );
    defer ins.finalize();

    var cur_run_buf: [128]u8 = undefined;
    var cur_run_len: usize = 0;
    var tip_buf: [WORKFLOW_TIP_BYTES_MAX]u8 = undefined;
    var tip_len: usize = 0;
    var tip_truncated = false;
    var total_bytes: u64 = 0;

    while (try sel.step()) {
        const run_txt = sel.column_text(0);
        if (run_txt.len > cur_run_buf.len) {
            std.log.warn(
                "subagents lifetime: skip workflow prune event for oversized run id ({d} B)",
                .{run_txt.len},
            );
            continue;
        }
        if (cur_run_len > 0 and !std.mem.eql(u8, cur_run_buf[0..cur_run_len], run_txt)) {
            try insert_workflow_prune_event(
                &ins,
                cur_run_buf[0..cur_run_len],
                tip_buf[0..tip_len],
                total_bytes,
                now_ms,
            );
            cur_run_len = 0;
            tip_len = 0;
            tip_truncated = false;
            total_bytes = 0;
        }
        if (cur_run_len == 0) {
            @memcpy(cur_run_buf[0..run_txt.len], run_txt);
            cur_run_len = run_txt.len;
        }
        const row_bytes = std.math.cast(u64, sel.column_int(3)) orelse 0;
        total_bytes +|= row_bytes;
        if (!tip_truncated) {
            var part_buf: [96]u8 = undefined;
            const part = std.fmt.bufPrint(
                &part_buf,
                "{s}{d}:{s}",
                .{ if (tip_len > 0) "," else "", sel.column_int(1), sel.column_text(2) },
            ) catch part_buf[0..0];
            if (part.len > 0) {
                if (tip_len + part.len > WORKFLOW_TIP_BYTES_MAX - 4) {
                    const ellipsis = ",...";
                    if (tip_len + ellipsis.len <= WORKFLOW_TIP_BYTES_MAX) {
                        @memcpy(tip_buf[tip_len..][0..ellipsis.len], ellipsis);
                        tip_len += ellipsis.len;
                    }
                    tip_truncated = true;
                } else {
                    @memcpy(tip_buf[tip_len..][0..part.len], part);
                    tip_len += part.len;
                }
            }
        }
    }
    if (cur_run_len > 0) {
        try insert_workflow_prune_event(
            &ins,
            cur_run_buf[0..cur_run_len],
            tip_buf[0..tip_len],
            total_bytes,
            now_ms,
        );
    }
}

/// The DELETE statements of one batch, in one transaction.
fn delete_batch(
    db: Db,
    json: []const u8,
    tier: Tier,
    fts: bool,
    wf_steps: bool,
    now_ms: i64,
) Error!void {
    const log_wf = tier == .whole and wf_steps and try has_workflow_steps_in_batch(db, json);
    if (log_wf) {
        branch_ledger.ensure(db) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Sqlite,
        };
    }
    try db.begin_immediate();
    errdefer db.rollback();
    if (tier == .whole) try rollup_batch(db, json, now_ms);
    if (fts) try delete_one(db, FTS_DELETE, json);
    if (log_wf) try record_workflow_prune_events(db, json, now_ms);
    if (tier == .whole and wf_steps) try delete_one(db, WORKFLOW_STEP_DELETE, json);
    inline for (TARGETS) |target| {
        if (tier == .whole or target.partial) {
            try delete_one(db, "DELETE FROM " ++ @tagName(target.table) ++ " WHERE " ++
                target.where, json);
        }
    }
    try db.commit();
}

fn delete_one(db: Db, sql: [:0]const u8, json: []const u8) Error!void {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, json);
    _ = try statement.step();
}

/// The files the server itself writes in a run folder. A purge removes only these; every
/// other file (a subagent's logs, reports, captures) stays, and so does its folder.
const SERVER_FILES = [_][]const u8{
    "session.db",
    "session.db-wal",
    "session.db-shm",
    "session.db.writer-lock",
    "settings.json",
    "settings.zon",
};

/// `SERVER_FILES` as one lookup, for the names a folder scan reads.
const SERVER_NAMES = std.StaticStringMap(void).initComptime(.{
    .{"session.db"},
    .{"session.db-wal"},
    .{"session.db-shm"},
    .{"session.db.writer-lock"},
    .{"settings.json"},
    .{"settings.zon"},
});

comptime {
    assert(SERVER_NAMES.keys().len == SERVER_FILES.len);
    for (SERVER_FILES) |name| assert(SERVER_NAMES.has(name));
}

/// The ids of `listed` whose run folder holds no server file now (`dry`: would hold none).
/// A run whose server files stay keeps its rows: the next purge tries again.
fn folders_cleared(
    db: Db,
    folders: Folders,
    arena: Allocator,
    listed: []const []const u8,
    dry: bool,
    now_ms: i64,
    count: *FolderCount,
) Allocator.Error![]const []const u8 {
    var ids: std.ArrayList([]const u8) = try .initCapacity(arena, listed.len);
    for (listed) |id| {
        const open_branch = branch_ledger.has_open_branch(db, id) catch |err| blk: {
            std.log.warn("subagents: branch ledger check for {s} failed: {t}", .{ id, err });
            break :blk true;
        };
        if (open_branch) {
            // Keep the run folder while the branch row has a non-final disposition;
            // the run row itself still goes.
            ids.appendAssumeCapacity(id);
            continue;
        }
        const cleared = clear_folder(folders.io, arena, folders.root, id, dry) catch |err|
            switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => |rest| {
                    std.log.warn("subagents: the run folder of {s} was not cleared: {t}", .{
                        id,
                        rest,
                    });
                    continue;
                },
            };
        count.files += cleared.files;
        count.bytes += cleared.bytes;
        if (cleared.folder) {
            count.folders += 1;
            if (!dry) {
                if (paths.run_file(arena, .native, folders.root, .run, id)) |folder| {
                    _ = created_paths.mark_removed(
                        db,
                        id,
                        .run_folder,
                        folder,
                        now_ms,
                    ) catch |err| {
                        std.log.warn("subagents: created_paths run_folder removal for {s}: {t}", .{
                            id,
                            err,
                        });
                    };
                } else |_| {}
            }
        }
        ids.appendAssumeCapacity(id);
    }
    return ids.items;
}

/// What a purge removed (or would remove) in one run folder.
const Cleared = struct { files: u32 = 0, bytes: u64 = 0, folder: bool = false };

/// Deletes the `SERVER_FILES` that are plain files in the run folder of `id` under project
/// `root` (`<root>/.ymir/local/runs/<id>`), then the folder when nothing else is in it.
/// `dry`: counts and deletes nothing. A missing folder, or a run folder that is a link, is no
/// error and loses nothing: the open does not follow a link. An `id` that is not a run id is
/// `error.BadName`.
fn clear_folder(
    io: Io,
    arena: Allocator,
    root: []const u8,
    id: []const u8,
    dry: bool,
) ClearError!Cleared {
    if (!run_id_valid(id)) return error.BadName;
    const folder = try paths.run_file(arena, .native, root, .run, id);
    const options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
    var dir = Io.Dir.cwd().openDir(io, folder, options) catch |err| switch (err) {
        error.FileNotFound, error.SymLinkLoop, error.NotDir => return .{},
        else => |rest| return rest,
    };
    defer dir.close(io);
    var cleared: Cleared = .{ .folder = try only_server_files(io, dir) };
    const no_follow: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    for (SERVER_FILES) |name| {
        const stat = dir.statFile(io, name, no_follow) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |rest| return rest,
        };
        if (stat.kind != .file) continue;
        // A delete removes a name, never what a link names: a swap after the stat is safe.
        if (!dry) dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => |rest| return rest,
        };
        cleared.files += 1;
        cleared.bytes += stat.size;
    }
    if (dry or !cleared.folder) return cleared;
    // A file written since the scan keeps the folder.
    Io.Dir.cwd().deleteDir(io, folder) catch |err| switch (err) {
        error.DirNotEmpty => cleared.folder = false,
        error.FileNotFound => {},
        else => |rest| return rest,
    };
    return cleared;
}

/// True when every entry of `dir` is a plain file named in `SERVER_FILES`. The scan stops
/// at the first other entry, so it reads at most `SERVER_FILES.len + 1` entries.
fn only_server_files(io: Io, dir: Io.Dir) Io.Dir.Iterator.Error!bool {
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .file or !SERVER_NAMES.has(entry.name)) return false;
    }
    return true;
}

const ClearError = error{BadName} || paths.Error || Io.Dir.OpenError ||
    Io.Dir.Iterator.Error || Io.Dir.StatFileError || Io.Dir.DeleteFileError ||
    Io.Dir.DeleteDirError;

/// The answer of the maintenance.
pub const Answer = struct { text: []const u8, details_json: []const u8 };

/// The maintenance that a person runs (`subagent{action="purge"}`): `Scope.legacy`, so the rows
/// from before the told mark go too. `dry`: count only, change nothing. Texts go in `arena`.
pub fn run_maintenance(
    db: Db,
    arena: Allocator,
    actor: *Actor,
    folders: ?Folders,
    dry: bool,
    now_ms: i64,
) Error!Answer {
    const outcome = try purge(db, arena, actor, .{
        .scope = .legacy,
        .dry = dry,
        .now_ms = now_ms,
        .folders = folders,
    });
    const Detail = struct { table: Table, rows: u64, bytes: u64 };
    var details: std.ArrayList(Detail) = .empty;
    var rows: std.ArrayList(u8) = .empty;
    for (std.enums.values(Table)) |table| {
        const count = outcome.counts.get(table);
        if (count.rows == 0) continue;
        try details.append(arena, .{ .table = table, .rows = count.rows, .bytes = count.bytes });
        if (rows.items.len != 0) try rows.appendSlice(arena, ", ");
        try rows.appendSlice(arena, try arena.print("{t} {d}", .{ table, count.rows }));
    }
    const listed = if (rows.items.len == 0) "none" else rows.items;
    const runs = if (outcome.whole == 1) "run" else "runs";
    const kept = "only their cleanup data (run row, mail, run folder)";
    const files = outcome.folders;
    const head = if (dry)
        try arena.print("dry run, nothing removed: {d} {s} would go, {d} would keep {s}.\n" ++
            "rows: {s}.\nrun folders: {d} would go, {d} server files ({d} bytes) would go; " ++
            "other files stay.\nsubagent.cleanup{{ids={{...}}, dry=false}} removes them.", .{
            outcome.whole, runs,        outcome.partial, kept, listed,
            files.folders, files.files, files.bytes,
        })
    else
        try arena.print("{d} {s} removed, {d} kept {s}.\nrows: {s}.\nrun folders: {d} removed, " ++
            "{d} server files ({d} bytes) removed; other files stay.", .{
            outcome.whole, runs,        outcome.partial, kept, listed,
            files.folders, files.files, files.bytes,
        });
    const text = if (outcome.truncated)
        try arena.print("{s}\nmore runs wait: run it again.", .{head})
    else
        head;
    const details_json = try std.json.Stringify.valueAlloc(arena, .{
        .dry = dry,
        .whole = outcome.whole,
        .partial = outcome.partial,
        .truncated = outcome.truncated,
        .tables = details.items,
        .folders = outcome.folders.folders,
        .files = outcome.folders.files,
        .file_bytes = outcome.folders.bytes,
    }, .{});
    return .{ .text = text, .details_json = details_json };
}

/// A subagent run id: `yw_` and letters, digits, `_` or `-`. No separator and no `..` can pass.
fn run_id_valid(id: []const u8) bool {
    if (id.len <= "yw_".len or id.len > RUN_ID_BYTES_MAX) return false;
    if (!std.mem.startsWith(u8, id, "yw_")) return false;
    for (id) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return false;
    }
    return true;
}

const RUN_ID_BYTES_MAX = 128;

// ---- tests -----------------------------------------------------------------------------

const testing = std.testing;
const Run = run_module.Run;

const RETENTION_MS: i64 = retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS);
const NOW: i64 = RETENTION_MS + 10 * std.time.ms_per_hour;
const ENDED_AT: i64 = NOW - RETENTION_MS - 2 * GRACE_MS;

fn put_run(db: Db, run: Run) !void {
    try db_module.run_put(db, testing.allocator, &run, "s1", "the final answer");
}

/// The end notice of `id` to `recipient`; `delivered` 0: still waiting.
fn put_notice(db: Db, id: []const u8, recipient: []const u8, delivered: i64) !void {
    const mail_id = try db_module.mail_send(db, .{
        .event_kind = .child_end,
        .child_end = .{ .run = id, .status = .pass, .exit = 0 },
        .sender = db_module.SENDER_YMIR,
        .recipient = recipient,
        .text = "notice of the end",
    }, ENDED_AT);
    if (delivered == 0) return;
    var statement = try db.prepare("UPDATE mail SET read = 1, delivered = ?2 WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, mail_id);
    try statement.bind_int(2, delivered);
    _ = try statement.step();
}

/// The rows of every table that a whole run has, for run `id`.
fn put_rows(db: Db, id: []const u8) !void {
    try db_module.event_add(db, ENDED_AT, id, .adopted, "an event");
    _ = try db_module.mail_send(db, .{
        .event_kind = .message,
        .sender = "sup:s1",
        .recipient = id,
        .text = "hi",
    }, 1);
    const inserts = [_][]const u8{
        "INSERT INTO request (at, op, sender, run, body) VALUES (1, 'control', ?1, '', 'b')",
        "INSERT INTO search_doc (source, unit, path, line, title, body) VALUES (" ++ REPORTS ++
            ", ?1, 'p', 1, 't', 'b')",
        "INSERT INTO search_unit (source, unit, stamp) VALUES (" ++ REPORTS ++ ", ?1, '1')",
        "INSERT INTO summary (session, at, through_seq, text) VALUES (?1, 1, 1, 'sum')",
        "INSERT INTO run_summary (run, project_id, state) VALUES (?1, 'p', 'done')",
        "INSERT INTO session (id, kind, created) VALUES (?1, 'run', 1)",
        "INSERT INTO link (a, b, kind) VALUES (?1, 'sup:s1', 'monitor')",
    };
    for (inserts) |sql| {
        var statement = try db.prepare(sql);
        defer statement.finalize();
        try statement.bind_text(1, id);
        _ = try statement.step();
    }
}

fn rows_of(db: Db, comptime table: Table, id: []const u8) !i64 {
    const target = comptime for (TARGETS) |t| {
        if (t.table == table) break t;
    } else unreachable;
    var statement = try db.prepare("SELECT count(*) FROM " ++ @tagName(table) ++ " WHERE " ++
        target.where);
    defer statement.finalize();
    var buffer: [128]u8 = undefined;
    try statement.bind_text(1, try std.mem.print(&buffer, "[\"{s}\"]", .{id}));
    _ = try statement.step();
    return statement.column_int(0);
}

fn ended_run(id: []const u8) Run {
    return .{ .id = id, .parent = "sup:s1", .state = .done, .ended_ms = ENDED_AT, .told = true };
}

fn live(db: Db, arena: Allocator, actor: *Actor, dry: bool) !Outcome {
    return purge(db, arena, actor, .{ .scope = .live, .dry = dry, .now_ms = NOW });
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a run goes once its end notice was delivered" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try put_run(t.db, ended_run("yw_a"));
    try put_rows(t.db, "yw_a");
    try put_notice(t.db, "yw_a", "sup:s1", ENDED_AT + 1);
    const held = ended_run("yw_a");
    try actor.entries.append(testing.allocator, .{ .run = try held.clone(testing.allocator) });
    const outcome = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(1, outcome.whole);
    try testing.expectEqual(0, outcome.partial);
    try testing.expectEqual(1, outcome.gone.len);
    try testing.expectEqualStrings("yw_a", outcome.gone[0].id);
    try testing.expectEqualStrings("notice of the end", outcome.gone[0].report);
    try testing.expectEqual(1, outcome.counts.get(.run).rows);
    try testing.expectEqual(2, outcome.counts.get(.mail).rows);
    inline for (comptime std.enums.values(Table)) |table| {
        try testing.expectEqual(0, try rows_of(t.db, table, "yw_a"));
    }
    try testing.expectEqual(null, actor.find("yw_a"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a run whose end notice was not delivered stays" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try put_run(t.db, ended_run("yw_w"));
    try put_rows(t.db, "yw_w");
    try put_notice(t.db, "yw_w", "sup:s1", 0);
    // Delivered, but inside the grace time.
    try put_run(t.db, ended_run("yw_f"));
    try put_notice(t.db, "yw_f", "sup:s1", NOW - GRACE_MS + 1);
    const outcome = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, outcome.whole);
    try testing.expectEqual(0, outcome.partial);
    inline for (comptime std.enums.values(Table)) |table| {
        try testing.expectEqual(1, try rows_of(t.db, table, "yw_w"));
    }
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_f"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: an unmerged branch keeps the run until its cleanup ends" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    var run = ended_run("yw_b");
    run.wt_path = "/w/yw_b";
    run.cleanup = .waiting;
    try put_run(t.db, run);
    try put_rows(t.db, "yw_b");
    try put_notice(t.db, "yw_b", "sup:s1", ENDED_AT + 1);
    const first = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, first.whole);
    try testing.expectEqual(1, first.partial);
    try testing.expectEqual(0, first.gone.len);
    try testing.expectEqual(0, try rows_of(t.db, .event, "yw_b"));
    try testing.expectEqual(0, try rows_of(t.db, .request, "yw_b"));
    try testing.expectEqual(0, try rows_of(t.db, .search_unit, "yw_b"));
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_b"));
    try testing.expectEqual(2, try rows_of(t.db, .mail, "yw_b"));
    try testing.expectEqual(1, try rows_of(t.db, .session, "yw_b"));
    // The cleanup removes the worktree and ends: the rest goes.
    run.cleanup = .done;
    run.wt_path = "";
    try put_run(t.db, run);
    const second = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(1, second.whole);
    try testing.expectEqual(0, try rows_of(t.db, .run, "yw_b"));
    try testing.expectEqual(0, try rows_of(t.db, .mail, "yw_b"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a dry run counts the rows and changes nothing" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try put_run(t.db, ended_run("yw_a"));
    try put_rows(t.db, "yw_a");
    try put_notice(t.db, "yw_a", "sup:s1", ENDED_AT + 1);
    var waits = ended_run("yw_b");
    waits.wt_path = "/w/yw_b";
    waits.cleanup = .waiting;
    try put_run(t.db, waits);
    try put_rows(t.db, "yw_b");
    try put_notice(t.db, "yw_b", "sup:s1", ENDED_AT + 1);
    const outcome = try live(t.db, arena_state.allocator(), &actor, true);
    try testing.expectEqual(1, outcome.whole);
    try testing.expectEqual(1, outcome.partial);
    try testing.expectEqual(0, outcome.gone.len);
    try testing.expectEqual(1, outcome.counts.get(.run).rows);
    try testing.expectEqual(2, outcome.counts.get(.event).rows);
    try testing.expectEqual(2, outcome.counts.get(.search_doc).rows);
    try testing.expectEqual(2, outcome.counts.get(.mail).rows);
    try testing.expect(outcome.counts.get(.run).bytes > 0);
    try testing.expectEqual(2 * "an event".len, outcome.counts.get(.event).bytes);
    for ([_][]const u8{ "yw_a", "yw_b" }) |id| {
        inline for (comptime std.enums.values(Table)) |table| {
            const expected: i64 = if (table == .mail) 2 else 1;
            try testing.expectEqual(expected, try rows_of(t.db, table, id));
        }
    }
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: rows from before the told mark go only through the maintenance" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try t.db.exec("INSERT INTO run (id, parent, state, created, ended, data) VALUES " ++
        "('yw_old', 'sup:s1', 'done', 1, 2, '{\"id\":\"yw_old\"}')");
    const automatic = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, automatic.whole);
    const maintenance = try purge(t.db, arena_state.allocator(), &actor, .{
        .scope = .legacy,
        .dry = false,
        .now_ms = NOW,
    });
    try testing.expectEqual(1, maintenance.whole);
    try testing.expectEqual(0, try rows_of(t.db, .run, "yw_old"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a parent stays while a child can still report to it" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try put_run(t.db, ended_run("yw_p"));
    try put_notice(t.db, "yw_p", "sup:s1", ENDED_AT + 1);
    try put_run(t.db, .{ .id = "yw_c", .parent = "yw_p", .state = .running });
    const outcome = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, outcome.whole);
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_p"));
}

/// The run folders under a test project root.
const RUNS = ".ymir/local/runs/";

fn int_of(db: Db, sql: [:0]const u8) !i64 {
    var statement = try db.prepare(sql);
    defer statement.finalize();
    if (!try statement.step()) return error.BadRow;
    return statement.column_int(0);
}

fn legacy(db: Db, arena: Allocator, actor: *Actor) !Outcome {
    return purge(db, arena, actor, .{ .scope = .legacy, .dry = false, .now_ms = NOW });
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a run stays while an end notice waits unread at it" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    // A done parent still hears its child (`Actor.report_to`): the notice waits at it.
    try put_run(t.db, ended_run("yw_p"));
    try put_notice(t.db, "yw_p", "sup:s1", ENDED_AT + 1);
    var child = ended_run("yw_c");
    child.parent = "yw_p";
    try put_run(t.db, child);
    try put_notice(t.db, "yw_c", "yw_p", 0);
    // The notice of a run whose own parent row is gone waits at yw_q.
    try put_run(t.db, ended_run("yw_q"));
    try put_notice(t.db, "yw_q", "sup:s1", ENDED_AT + 1);
    var far = ended_run("yw_d");
    far.parent = "yw_gone";
    try put_run(t.db, far);
    try put_notice(t.db, "yw_d", "yw_q", 0);
    // A told run with no notice row: nothing shows that its notice reached a reader.
    try put_run(t.db, ended_run("yw_t"));
    const unread = "SELECT count(*) FROM mail WHERE kind = 'child_end' AND read = 0";
    const first = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, first.whole);
    try testing.expectEqual(2, try int_of(t.db, unread));
    const second = try legacy(t.db, arena_state.allocator(), &actor);
    try testing.expectEqual(0, second.whole);
    try testing.expectEqual(2, try int_of(t.db, unread));
    inline for (.{ "yw_p", "yw_c", "yw_q", "yw_d", "yw_t" }) |id| {
        try testing.expectEqual(1, try rows_of(t.db, .run, id));
    }
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: the maintenance keeps an old run whose untyped notice is unread" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try t.db.exec("INSERT INTO run (id, parent, state, created, ended, data, answer) VALUES " ++
        "('yw_old', 'sup:s1', 'done', 1, 2, '{\"id\":\"yw_old\"}', 'the answer')");
    try t.db.exec("INSERT INTO mail (at, sender, recipient, text) VALUES (2, 'ymir', " ++
        "'sup:s1', '[ymir_subagent completed] **subagent** (runId `yw_old`, exit 0)')");
    const first = try legacy(t.db, arena_state.allocator(), &actor);
    try testing.expectEqual(0, first.whole);
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_old"));
    // Its reader took the notice: the run goes.
    try t.db.exec("UPDATE mail SET read = 1");
    const second = try legacy(t.db, arena_state.allocator(), &actor);
    try testing.expectEqual(1, second.whole);
    try testing.expectEqual(0, try rows_of(t.db, .run, "yw_old"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a worktree that a person keeps holds its run row" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    // `keep` sets the cleanup to done and leaves the worktree and its path (actor.zig).
    var run = ended_run("yw_k");
    run.wt_path = "/w/yw_k";
    run.cleanup = .done;
    try put_run(t.db, run);
    try put_rows(t.db, "yw_k");
    try put_notice(t.db, "yw_k", "sup:s1", ENDED_AT + 1);
    const first = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, first.whole);
    try testing.expectEqual(1, first.partial);
    try testing.expectEqual(0, first.gone.len);
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_k"));
    try testing.expectEqual(1, try rows_of(t.db, .session, "yw_k"));
    try testing.expectEqual(2, try rows_of(t.db, .mail, "yw_k"));
    // A later cleanup removes the worktree and clears the path (cleanup.zig): the run goes.
    run.wt_path = "";
    try put_run(t.db, run);
    const second = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(1, second.whole);
    try testing.expectEqual(0, try rows_of(t.db, .run, "yw_k"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a parent stays while a run under it stays" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    const parent = ended_run("yw_p");
    try put_run(t.db, parent);
    try put_notice(t.db, "yw_p", "sup:s1", ENDED_AT + 1);
    // Its child ended and waits for its cleanup; a run under the child still runs.
    var child = ended_run("yw_c");
    child.parent = "yw_p";
    child.wt_path = "/w/yw_c";
    child.cleanup = .waiting;
    try put_run(t.db, child);
    try put_notice(t.db, "yw_c", "yw_p", ENDED_AT + 1);
    const grand: Run = .{ .id = "yw_g", .parent = "yw_c", .state = .running };
    try put_run(t.db, grand);
    for ([_]Run{ parent, child, grand }) |run| {
        try actor.entries.append(testing.allocator, .{ .run = try run.clone(testing.allocator) });
    }
    // The actor holds a run under yw_h that has no row yet.
    const holder = ended_run("yw_h");
    try put_run(t.db, holder);
    try put_notice(t.db, "yw_h", "sup:s1", ENDED_AT + 1);
    const unsaved: Run = .{ .id = "yw_n", .parent = "yw_h", .state = .queued };
    for ([_]Run{ holder, unsaved }) |run| {
        try actor.entries.append(testing.allocator, .{ .run = try run.clone(testing.allocator) });
    }
    const outcome = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(0, outcome.whole);
    inline for (.{ "yw_p", "yw_c", "yw_g", "yw_h" }) |id| {
        try testing.expectEqual(1, try rows_of(t.db, .run, id));
    }
    try testing.expectEqualStrings("s1", actor.session_of(actor.find("yw_g").?));
    try testing.expectEqualStrings("s1", actor.session_of(actor.find("yw_c").?));
    try testing.expectEqualStrings("s1", actor.session_of(actor.find("yw_n").?));
    try testing.expect(actor.find(actor.report_to(actor.find("yw_c").?)) != null);
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a purge takes the runs its dry run counted; a parent follows later" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    // The child and 63 other runs fill the first batch; the parent sorts into the second.
    var child = ended_run("yw_a00");
    child.parent = "yw_z";
    try put_run(t.db, child);
    try put_notice(t.db, "yw_a00", "yw_z", ENDED_AT + 1);
    var buffer: [8]u8 = undefined;
    for (0..BATCH_MAX) |n| {
        const id = try std.mem.print(&buffer, "yw_b{d:0>2}", .{n});
        try put_run(t.db, ended_run(id));
        try put_notice(t.db, id, "sup:s1", ENDED_AT + 1);
    }
    try put_run(t.db, ended_run("yw_z"));
    try put_notice(t.db, "yw_z", "sup:s1", ENDED_AT + 1);
    const dry = try live(t.db, arena_state.allocator(), &actor, true);
    try testing.expectEqual(BATCH_MAX + 1, dry.whole);
    const first = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(dry.whole, first.whole);
    try testing.expectEqual(dry.counts.get(.mail).rows, first.counts.get(.mail).rows);
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_z"));
    try testing.expectEqual(0, try rows_of(t.db, .run, "yw_a00"));
    const second = try live(t.db, arena_state.allocator(), &actor, false);
    try testing.expectEqual(1, second.whole);
    try testing.expectEqualStrings("yw_z", second.gone[0].id);
}

/// A run folder with the files the server writes there, and no other file.
fn put_folder(io: Io, dir: Io.Dir, id: []const u8) !void {
    var buffer: [128]u8 = undefined;
    try dir.createDirPath(io, try std.mem.print(&buffer, RUNS ++ "{s}", .{id}));
    for ([_][]const u8{ "session.db", "session.db-wal", "settings.json" }) |name| {
        const file = try std.mem.print(&buffer, RUNS ++ "{s}/{s}", .{ id, name });
        try dir.writeFile(io, .{ .sub_path = file, .data = "db" });
    }
}

fn has_folder(io: Io, dir: Io.Dir, id: []const u8) !bool {
    var buffer: [128]u8 = undefined;
    const folder = try std.mem.print(&buffer, RUNS ++ "{s}", .{id});
    dir.access(io, folder, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => |rest| return rest,
    };
    return true;
}

fn live_folders(db: Db, arena: Allocator, actor: *Actor, folders: Folders) !Outcome {
    return purge(db, arena, actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = NOW,
        .folders = folders,
    });
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a delivered run with a merged branch leaves no rows and no run folder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    // The cleanup removed the merged worktree and branch.
    var run = ended_run("yw_a");
    run.cleanup = .deleted;
    try put_run(t.db, run);
    try put_rows(t.db, "yw_a");
    try put_notice(t.db, "yw_a", "sup:s1", ENDED_AT + 1);
    try put_folder(io, tmp.dir, "yw_a");
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const outcome = try live_folders(t.db, arena, &actor, .{ .io = io, .root = root });
    try testing.expectEqual(1, outcome.whole);
    inline for (comptime std.enums.values(Table)) |table| {
        try testing.expectEqual(0, try rows_of(t.db, table, "yw_a"));
    }
    try testing.expect(!try has_folder(io, tmp.dir, "yw_a"));
    try testing.expectEqual(1, outcome.folders.folders);
    try testing.expectEqual(3, outcome.folders.files);
    try testing.expectEqual(3 * "db".len, outcome.folders.bytes);
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a purge removes only the server files of a run folder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    for ([_][]const u8{ "yw_a", "yw_b", "yw_l", "yw_n" }) |id| {
        var run = ended_run(id);
        run.cleanup = .deleted;
        try put_run(t.db, run);
        try put_notice(t.db, id, "sup:s1", ENDED_AT + 1);
    }
    // yw_a: a subagent's results beside the session data.
    try tmp.dir.createDirPath(io, RUNS ++ "yw_a/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = RUNS ++ "yw_a/session.db", .data = "db" });
    try tmp.dir.writeFile(io, .{ .sub_path = RUNS ++ "yw_a/red.log", .data = "red" });
    try tmp.dir.writeFile(io, .{ .sub_path = RUNS ++ "yw_a/sub/check.log", .data = "ok" });
    // yw_b: only server files.
    try put_folder(io, tmp.dir, "yw_b");
    // yw_l: the run folder is a link; the folder it names is not opened.
    try tmp.dir.createDirPath(io, "victim");
    try tmp.dir.writeFile(io, .{ .sub_path = "victim/session.db", .data = "user data" });
    try tmp.dir.symLink(io, "../../../victim", RUNS ++ "yw_l", .{ .is_directory = true });
    // yw_n: a link named like a server file is no server file.
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.txt", .data = "outside" });
    try tmp.dir.createDirPath(io, RUNS ++ "yw_n");
    try tmp.dir.symLink(io, "../../../../outside.txt", RUNS ++ "yw_n/session.db", .{});
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };

    const dry = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = true,
        .now_ms = NOW,
        .folders = folders,
    });
    try testing.expectEqual(4, dry.whole);
    try testing.expectEqual(1, dry.folders.folders);
    try testing.expectEqual(4, dry.folders.files);
    try testing.expectEqual(4 * "db".len, dry.folders.bytes);
    _ = try tmp.dir.statFile(io, RUNS ++ "yw_a/session.db", .{});
    try testing.expect(try has_folder(io, tmp.dir, "yw_b"));

    const real = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(4, real.whole);
    try testing.expectEqual(1, real.folders.folders);
    try testing.expectEqual(4, real.folders.files);
    for ([_][]const u8{ "yw_a", "yw_b", "yw_l", "yw_n" }) |id| {
        try testing.expectEqual(0, try rows_of(t.db, .run, id));
    }
    const session = tmp.dir.statFile(io, RUNS ++ "yw_a/session.db", .{});
    try testing.expectError(error.FileNotFound, session);
    const red = try tmp.dir.readFileAlloc(io, RUNS ++ "yw_a/red.log", arena, .limited(16));
    try testing.expectEqualStrings("red", red);
    _ = try tmp.dir.statFile(io, RUNS ++ "yw_a/sub/check.log", .{});
    try testing.expect(!try has_folder(io, tmp.dir, "yw_b"));
    const no_follow: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    const link = try tmp.dir.statFile(io, RUNS ++ "yw_l", no_follow);
    try testing.expectEqual(.sym_link, link.kind);
    _ = try tmp.dir.statFile(io, "victim/session.db", .{});
    const named = try tmp.dir.statFile(io, RUNS ++ "yw_n/session.db", no_follow);
    try testing.expectEqual(.sym_link, named.kind);
    _ = try tmp.dir.statFile(io, "outside.txt", .{});
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: an unmerged or dirty run keeps its cleanup data and needs you" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    // Unmerged: the check waits for the merge.
    var unmerged = ended_run("yw_u");
    unmerged.wt_path = "/w/yw_u";
    unmerged.wt_branch = "ymir/yw_u";
    unmerged.cleanup = .waiting;
    // Dirty: the tree holds files, a person decides.
    var dirty = ended_run("yw_d");
    dirty.wt_path = "/w/yw_d";
    dirty.cleanup = .waiting;
    dirty.cleanup_why = run_module.CleanupWhy.NEEDS_YOU ++ "uncommitted files";
    for ([_]Run{ unmerged, dirty }) |run| {
        try put_run(t.db, run);
        try put_rows(t.db, run.id);
        try put_notice(t.db, run.id, "sup:s1", ENDED_AT + 1);
        try put_folder(io, tmp.dir, run.id);
    }
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };
    const outcome = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(0, outcome.whole);
    try testing.expectEqual(2, outcome.partial);
    for ([_][]const u8{ "yw_u", "yw_d" }) |id| {
        try testing.expectEqual(1, try rows_of(t.db, .run, id));
        try testing.expectEqual(2, try rows_of(t.db, .mail, id));
        try testing.expectEqual(0, try rows_of(t.db, .event, id));
        try testing.expect(try has_folder(io, tmp.dir, id));
    }
    // The maintenance keeps them too.
    _ = try run_maintenance(t.db, arena, &actor, folders, false, NOW);
    try testing.expect(try has_folder(io, tmp.dir, "yw_d"));
    const runs = try db_module.run_load_all(t.db, arena);
    try testing.expectEqual(2, runs.len);
    for (runs) |run| {
        try testing.expectEqual(.waiting, run.cleanup);
        try testing.expectEqual(std.mem.eql(u8, run.id, "yw_d"), run.needs_you());
    }
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: an end notice not delivered keeps every row and the run folder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    var run = ended_run("yw_w");
    run.cleanup = .deleted;
    try put_run(t.db, run);
    try put_rows(t.db, "yw_w");
    try put_notice(t.db, "yw_w", "sup:s1", 0);
    try put_folder(io, tmp.dir, "yw_w");
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };
    const outcome = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(0, outcome.whole + outcome.partial);
    _ = try run_maintenance(t.db, arena, &actor, folders, false, NOW);
    inline for (comptime std.enums.values(Table)) |table| {
        try testing.expectEqual(1, try rows_of(t.db, table, "yw_w"));
    }
    try testing.expect(try has_folder(io, tmp.dir, "yw_w"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: the maintenance dry run counts; the real run removes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    try put_run(t.db, ended_run("yw_a"));
    try put_rows(t.db, "yw_a");
    try put_notice(t.db, "yw_a", "sup:s1", ENDED_AT + 1);
    try put_folder(io, tmp.dir, "yw_a");
    var waits = ended_run("yw_b");
    waits.wt_path = "/w/yw_b";
    waits.cleanup = .waiting;
    try put_run(t.db, waits);
    try put_rows(t.db, "yw_b");
    try put_notice(t.db, "yw_b", "sup:s1", ENDED_AT + 1);
    try put_folder(io, tmp.dir, "yw_b");
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };
    const rows = "rows: event 2, request 2, search_doc 2, search_unit 2, mail 2, summary 1, " ++
        "run_summary 1, session 1, link 1, run 1.";
    const dry = try run_maintenance(t.db, arena, &actor, folders, true, NOW);
    try testing.expectEqualStrings("dry run, nothing removed: 1 run would go, 1 would keep " ++
        "only their cleanup data (run row, mail, run folder).\n" ++ rows ++
        "\nrun folders: 1 would go, 3 server files (6 bytes) would go; other files stay." ++
        "\nsubagent.cleanup{ids={...}, dry=false} removes them.", dry.text);
    try testing.expect(std.mem.startsWith(u8, dry.details_json, "{\"dry\":true,\"whole\":1," ++
        "\"partial\":1,\"truncated\":false,\"tables\":[{\"table\":\"event\",\"rows\":2,"));
    for ([_][]const u8{ "yw_a", "yw_b" }) |id| {
        inline for (comptime std.enums.values(Table)) |table| {
            const expected: i64 = if (table == .mail) 2 else 1;
            try testing.expectEqual(expected, try rows_of(t.db, table, id));
        }
        try testing.expect(try has_folder(io, tmp.dir, id));
    }
    const real = try run_maintenance(t.db, arena, &actor, folders, false, NOW);
    try testing.expectEqualStrings("1 run removed, 1 kept only their cleanup data (run row, " ++
        "mail, run folder).\n" ++ rows ++ "\nrun folders: 1 removed, 3 server files (6 bytes) " ++
        "removed; other files stay.", real.text);
    inline for (comptime std.enums.values(Table)) |table| {
        try testing.expectEqual(0, try rows_of(t.db, table, "yw_a"));
    }
    try testing.expect(!try has_folder(io, tmp.dir, "yw_a"));
    try testing.expectEqual(1, try rows_of(t.db, .run, "yw_b"));
    try testing.expectEqual(0, try rows_of(t.db, .event, "yw_b"));
    try testing.expect(try has_folder(io, tmp.dir, "yw_b"));
}

// no reference test: subagent lifetime is new (user decision 2026-12-04, lesson 194)
test "subagents lifetime: a running subagent is never removed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();
    // Resumed after a delivered end: its row runs again.
    var running = ended_run("yw_r");
    running.state = .running;
    try put_run(t.db, running);
    try put_rows(t.db, "yw_r");
    try put_notice(t.db, "yw_r", "sup:s1", ENDED_AT + 1);
    try put_folder(io, tmp.dir, "yw_r");
    // Its row still says done; the actor already runs it again.
    try put_run(t.db, ended_run("yw_s"));
    try put_rows(t.db, "yw_s");
    try put_notice(t.db, "yw_s", "sup:s1", ENDED_AT + 1);
    try put_folder(io, tmp.dir, "yw_s");
    var held = ended_run("yw_s");
    held.state = .running;
    try actor.entries.append(testing.allocator, .{ .run = try held.clone(testing.allocator) });
    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };
    const outcome = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(0, outcome.whole + outcome.partial);
    const real = try run_maintenance(t.db, arena, &actor, folders, false, NOW);
    try testing.expect(std.mem.startsWith(u8, real.text, "0 runs removed, 0 kept"));
    for ([_][]const u8{ "yw_r", "yw_s" }) |id| {
        inline for (comptime std.enums.values(Table)) |table| {
            const expected: i64 = if (table == .mail) 2 else 1;
            try testing.expectEqual(expected, try rows_of(t.db, table, id));
        }
        try testing.expect(try has_folder(io, tmp.dir, id));
    }
    try testing.expect(actor.find("yw_s") != null);
}

test "subagents lifetime: purge folds run costs into spend_daily and keeps rollup" {
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var actor = Actor.init(testing.allocator, .{});
    defer actor.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var r1 = ended_run("yw_c1");
    r1.model = "claude-subscription/claude-sonnet-4-6";
    r1.input = 100_000;
    r1.output = 10_000;
    r1.cost_reported = 0;
    r1.cost_estimate = 0.45;
    try put_run(t.db, r1);
    try put_notice(t.db, "yw_c1", "sup:s1", ENDED_AT + 1);

    var r2 = ended_run("yw_c2");
    r2.model = "claude-subscription/claude-sonnet-4-6";
    r2.input = 50_000;
    r2.output = 5_000;
    r2.cost = 0.10;
    r2.cost_reported = 0.10;
    r2.cost_estimate = 0.30;
    try put_run(t.db, r2);
    try put_notice(t.db, "yw_c2", "sup:s1", ENDED_AT + 1);

    var r3 = ended_run("yw_c3");
    r3.model = "unknown-provider/mystery";
    r3.input = 20_000;
    r3.output = 2_000;
    r3.cost_reported = 0;
    r3.cost_estimate = null;
    try put_run(t.db, r3);
    try put_notice(t.db, "yw_c3", "sup:s1", ENDED_AT + 1);

    const first = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = NOW,
    });
    try testing.expectEqual(@as(u32, 3), first.whole);

    // Run rows are gone.
    {
        var cnt = try t.db.prepare("SELECT count(*) FROM run");
        defer cnt.finalize();
        try testing.expect(try cnt.step());
        try testing.expectEqual(@as(i64, 0), cnt.column_int(0));
    }

    // Daily rollup holds the summed subscription runs and the null-estimate unpriced run.
    var day_buf: [10]u8 = undefined;
    const expected_day = utc_day(&day_buf, ENDED_AT);
    {
        var stmt = try t.db.prepare(
            "SELECT day, runs, input, output, cost_reported, cost_estimate FROM spend_daily " ++
                "WHERE provider = 'claude-subscription' AND model = 'claude-sonnet-4-6'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqualStrings(expected_day, stmt.column_text(0));
        try testing.expectEqual(@as(i64, 2), stmt.column_int(1));
        try testing.expectEqual(@as(i64, 150_000), stmt.column_int(2));
        try testing.expectEqual(@as(i64, 15_000), stmt.column_int(3));
        try testing.expectApproxEqAbs(@as(f64, 0.10), stmt.column_float(4), 1e-9);
        try testing.expect(stmt.column_type(5) != .null);
        try testing.expectApproxEqAbs(@as(f64, 0.75), stmt.column_float(5), 1e-9);
    }
    {
        var stmt = try t.db.prepare(
            "SELECT runs, input, output, cost_reported, cost_estimate FROM spend_daily " ++
                "WHERE provider = 'unknown-provider' AND model = 'mystery'",
        );
        defer stmt.finalize();
        try testing.expect(try stmt.step());
        try testing.expectEqual(@as(i64, 1), stmt.column_int(0));
        try testing.expectEqual(@as(i64, 20_000), stmt.column_int(1));
        try testing.expectEqual(@as(i64, 2_000), stmt.column_int(2));
        try testing.expectEqual(@as(f64, 0), stmt.column_float(3));
        try testing.expect(stmt.column_type(4) == .null);
    }

    // A second purge does not delete or alter spend_daily.
    const second = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = NOW + GRACE_MS,
    });
    try testing.expectEqual(@as(u32, 0), second.whole);
    var total_rows = try t.db.prepare("SELECT count(*) FROM spend_daily");
    defer total_rows.finalize();
    try testing.expect(try total_rows.step());
    try testing.expectEqual(@as(i64, 2), total_rows.column_int(0));
}

test "subagents lifetime: B2 purge keeps branch.bundle when run has no branch row" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();

    var run = ended_run("yw_nb");
    run.cleanup = .deleted;
    try put_run(t.db, run);
    try put_notice(t.db, "yw_nb", "sup:s1", ENDED_AT + 1);

    try tmp.dir.createDirPath(io, RUNS ++ "yw_nb");
    try tmp.dir.writeFile(io, .{ .sub_path = RUNS ++ "yw_nb/session.db", .data = "db" });
    try tmp.dir.writeFile(io, .{ .sub_path = RUNS ++ "yw_nb/branch.bundle", .data = "bundle" });

    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };
    const result = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(@as(u32, 1), result.whole);
    // session.db is cleared, but branch.bundle and its run folder must stay.
    try testing.expectError(
        error.FileNotFound,
        tmp.dir.statFile(io, RUNS ++ "yw_nb/session.db", .{}),
    );
    const kept = try tmp.dir.readFileAlloc(
        io,
        RUNS ++ "yw_nb/branch.bundle",
        arena,
        .limited(32),
    );
    try testing.expectEqualStrings("bundle", kept);
}

test "subagents lifetime: KEEP-A3 review run exempt until lane is ended and branch final" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();

    // Seed live lane run (not ended yet).
    var lane: run_module.Run = .{
        .id = "yw_lane_a3",
        .parent = "sup:s1",
        .state = .running,
    };
    try put_run(t.db, lane);

    // Seed ended review run of that lane with a settled notice past GRACE_MS.
    var rev = ended_run("yw_rev_a3");
    rev.kind = .review;
    rev.of = "yw_lane_a3";
    rev.cleanup = .deleted;
    try put_run(t.db, rev);
    try put_notice(t.db, "yw_rev_a3", "sup:s1", ENDED_AT + 1);

    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };

    // Side 1: lane run is still running -> review run is exempt from purge (dry and live).
    const dry_live_lane = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = true,
        .now_ms = NOW,
        .folders = folders,
    });
    try testing.expectEqual(@as(u32, 0), dry_live_lane.whole);
    const live_lane = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(@as(u32, 0), live_lane.whole);

    // Side 2: lane run ends, but branch row is merge_pending -> review run still exempt.
    lane.state = .done;
    lane.ended_ms = ENDED_AT;
    lane.told = true;
    try put_run(t.db, lane);
    try branch_ledger.record_run_end(
        t.db,
        "yw_lane_a3",
        "ymir/yw_lane_a3",
        "cccccccccccccccccccccccccccccccccccccccc",
        1,
        ENDED_AT,
    );
    const open_branch = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(@as(u32, 0), open_branch.whole);

    // Still exempt under held_for_user.
    try testing.expect(try branch_ledger.set_disposition(
        t.db,
        io,
        "yw_lane_a3",
        .held_for_user,
        "sup:s1",
        "waiting",
        ENDED_AT + 10,
    ));
    const held_branch = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(@as(u32, 0), held_branch.whole);

    // Side 3: branch becomes final (merged) -> normal grace applies.
    try testing.expect(try branch_ledger.mark_merged(t.db, io, "yw_lane_a3", ENDED_AT + 20));
    const before_grace = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = ENDED_AT + 1 + GRACE_MS - 1,
        .folders = folders,
    });
    try testing.expectEqual(@as(u32, 0), before_grace.whole);

    const after_grace = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(@as(u32, 1), after_grace.whole);
}

test "subagents lifetime: KEEP-A3 unknown lane state treated as terminal" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();

    const lane: run_module.Run = .{
        .id = "yw_lane_unk",
        .parent = "sup:s1",
        .state = .done,
    };
    try put_run(t.db, lane);
    var upd = try t.db.prepare("UPDATE run SET state = 'bogus' WHERE id = 'yw_lane_unk'");
    defer upd.finalize();
    _ = try upd.step();

    var rev = ended_run("yw_rev_unk");
    rev.kind = .review;
    rev.of = "yw_lane_unk";
    rev.cleanup = .deleted;
    try put_run(t.db, rev);
    try put_notice(t.db, "yw_rev_unk", "sup:s1", ENDED_AT + 1);

    const root = try arena.print(".zig-cache/tmp/{s}", .{&tmp.sub_path});
    const folders: Folders = .{ .io = io, .root = root };
    const purged = try live_folders(t.db, arena, &actor, folders);
    try testing.expectEqual(@as(u32, 1), purged.whole);
}

test "subagents lifetime: KEEP-B7 ended child stays queryable until parent ends and retention" {
    const query = @import("query.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var t = try db_module.TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var actor: Actor = .init(testing.allocator, .{});
    defer actor.deinit();

    const root = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const planner_path = try std.fs.path.joinZ(arena, &.{ root, "planner.db" });
    var refusal: store.Refusal = .{};
    var planner_db = try store.open(.planner, planner_path, .read_write, &refusal);
    defer planner_db.close();

    const base_ms: i64 = 1_700_000_000_000;
    const ret_30d = retention.max_age_ms_for(settings_table.RETENTION_DEFAULT_DAYS);

    // Live parent run.
    var parent: run_module.Run = .{
        .id = "yw_parent_b7",
        .parent = "sup:s1",
        .state = .running,
    };
    try put_run(t.db, parent);

    // Ended child without a worktree; end notice read by the live parent.
    const child: run_module.Run = .{
        .id = "yw_child_b7",
        .parent = "yw_parent_b7",
        .state = .done,
        .ended_ms = base_ms,
        .told = true,
    };
    try put_run(t.db, child);
    try put_rows(t.db, "yw_child_b7");
    const mail_id = try db_module.mail_send(t.db, .{
        .event_kind = .child_end,
        .child_end = .{ .run = "yw_child_b7", .status = .pass, .exit = 0 },
        .sender = db_module.SENDER_YMIR,
        .recipient = "yw_parent_b7",
        .text = "child finished",
    }, base_ms);
    {
        var upd = try t.db.prepare("UPDATE mail SET read = 1, delivered = ?2 WHERE id = ?1");
        defer upd.finalize();
        try upd.bind_int(1, mail_id);
        try upd.bind_int(2, base_ms + 1);
        _ = try upd.step();
    }

    const q_args = try std.json.parseFromSliceLeaky(
        query.Args,
        arena,
        "{\"from\":\"runs\",\"where\":{\"parent\":\"yw_parent_b7\"}}",
        .{},
    );
    const q_ctx: query.Place = .{
        .project = t.db,
        .planner = planner_db,
        .session = "",
        .caller = .{ .id = "sup:s1", .session = "s1", .cwd = root },
        .io = io,
        .root = root,
    };

    // 1. Past old GRACE_MS while parent is live: purge keeps child and query{from="runs"} finds it.
    const after_grace = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = base_ms + GRACE_MS + 1_000,
    });
    try testing.expectEqual(@as(u32, 0), after_grace.whole);
    const q1 = try query.run(q_ctx, arena, q_args);
    try testing.expect(!q1.failed);
    try testing.expect(std.mem.find(u8, q1.text, "yw_child_b7") != null);

    // 2. Past retention_days while parent is still live: child still stays queryable.
    const past_ret_live = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = base_ms + ret_30d + GRACE_MS + 1_000,
    });
    try testing.expectEqual(@as(u32, 0), past_ret_live.whole);
    const q2 = try query.run(q_ctx, arena, q_args);
    try testing.expect(!q2.failed);
    try testing.expect(std.mem.find(u8, q2.text, "yw_child_b7") != null);

    // 3. Parent ends, but before retention_days (10 days): child still stays queryable.
    parent.state = .done;
    parent.ended_ms = base_ms + 100;
    parent.told = true;
    try put_run(t.db, parent);
    const before_ret = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = base_ms + 10 * std.time.ms_per_day,
    });
    try testing.expectEqual(@as(u32, 0), before_ret.whole);
    const q3 = try query.run(q_ctx, arena, q_args);
    try testing.expect(!q3.failed);
    try testing.expect(std.mem.find(u8, q3.text, "yw_child_b7") != null);

    // 3b. Custom retention_days=7 expires a 10-day-old child once parent ended.
    const dry_custom = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = true,
        .now_ms = base_ms + 10 * std.time.ms_per_day,
        .retention_days = 7,
    });
    try testing.expectEqual(@as(u32, 1), dry_custom.whole);

    // 4. Parent has ended and read notice, and past retention_days: purge removes child cleanly.
    const past_ret_ended = try purge(t.db, arena, &actor, .{
        .scope = .live,
        .dry = false,
        .now_ms = base_ms + ret_30d + GRACE_MS + 1_000,
    });
    try testing.expectEqual(@as(u32, 1), past_ret_ended.whole);
    const q4 = try query.run(q_ctx, arena, q_args);
    try testing.expect(!q4.failed);
    try testing.expect(std.mem.find(u8, q4.text, "yw_child_b7") == null);
    inline for (comptime std.enums.values(Table)) |table| {
        try testing.expectEqual(@as(i64, 0), try rows_of(t.db, table, "yw_child_b7"));
    }
}
