//! The subagent rows of project.db: runs, mail, bells, and the claims in kv `bus`. SQLite
//! is the IPC between
//! the scheduler, the runners and the clients: a row is the message, a bell ring only says
//! "look again". Every row survives a restart of any process.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const run_module = @import("run.zig");
const Bus = @import("bus.zig");
const query_module = @import("query.zig");
const lifeline = @import("../platform/lifeline.zig");
const Run = run_module.Run;

pub const Db = sqlite.Db;
pub const Error = sqlite.Error || error{ OutOfMemory, BadRow };

/// The most rows one read returns: every read loop stops here.
pub const ROWS_MAX: u32 = 1024;
/// The most runs a full-table housekeeping read returns before refusing a partial set.
pub const RUNS_ALL_MAX: u32 = 1 << 20;
/// The most hops a forwarded mail makes before it is refused.
pub const HOPS_MAX: u32 = 8;

// ---- runs ------------------------------------------------------------------------------

/// The `data` column of a run row up to this size encodes on the stack; a longer one allocates.
const RUN_DATA_STACK_BYTES = 4096;

/// Writes the whole run row. `session` and `orchestrator` are the session id at the root of the
/// run's tree (empty when unknown): the app finds a session's working runs by `orchestrator`.
/// `answer` is the full last answer, or null to keep it.
pub fn run_put(
    db: Db,
    gpa: std.mem.Allocator,
    run: *const Run,
    session: []const u8,
    answer: ?[]const u8,
) Error!void {
    // Each model call writes the row: a row that fits encodes on the stack, with no allocation.
    var buffer: [RUN_DATA_STACK_BYTES]u8 = undefined;
    var fixed: std.Io.Writer = .fixed(&buffer);
    var owned: ?[]u8 = null;
    defer if (owned) |text| gpa.free(text);
    const data = if (run.encode_to(&fixed)) |_| fixed.buffered() else |_| blk: {
        owned = try run.encode(gpa);
        break :blk owned.?;
    };
    var statement = try db.prepare(
        \\INSERT INTO run (id, parent, name, state, created, ended, data, answer, session,
        \\ plan, step, cost_reported, cost_estimate)
        \\ VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, coalesce(?8, ''), ?9, ?10, ?11, ?12, ?13)
        \\ ON CONFLICT(id) DO UPDATE SET parent=?2, name=?3, state=?4, ended=?6, data=?7,
        \\ answer=coalesce(?8, answer), session=?9, plan=?10, step=?11,
        \\ cost_reported=?12, cost_estimate=?13
    );
    defer statement.finalize();
    try statement.bind_text(1, run.id);
    try statement.bind_text(2, run.parent);
    try statement.bind_text(3, run.name);
    try statement.bind_text(4, @tagName(run.state));
    try statement.bind_int(5, run.created_ms);
    try statement.bind_int(6, run.ended_ms);
    try statement.bind_text(7, data);
    if (answer) |text| try statement.bind_text(8, text) else try statement.bind_null(8);
    try statement.bind_text(9, session);
    var plan_buffer: [24]u8 = undefined;
    const plan = if (run.plan == 0)
        ""
    else
        std.mem.print(&plan_buffer, "{d}", .{run.plan}) catch unreachable;
    try statement.bind_text(10, plan);
    try statement.bind_int(11, run.step);
    const reported = if (run.cost_reported > 0) run.cost_reported else run.cost;
    try statement.bind_float(12, if (std.math.isFinite(reported)) reported else 0);
    if (run.cost_estimate) |est| {
        if (std.math.isFinite(est)) {
            try statement.bind_float(13, est);
        } else {
            try statement.bind_null(13);
        }
    } else {
        try statement.bind_null(13);
    }
    _ = try statement.step();
}

/// The runs of the project in creation order, at most `ROWS_MAX`; `live_only` skips ended
/// runs whose cleanup does not wait. Owned by `gpa`: free each with `Run.deinit`, then the slice.
pub fn run_load(db: Db, gpa: std.mem.Allocator, live_only: bool) Error![]Run {
    var statement = try db.prepare(
        \\SELECT data FROM run WHERE ?1 = 0 OR state IN ('queued', 'running', 'sleeping')
        \\ OR json_extract(data, '$.cleanup') IN ('waiting', 'asked', 'approved')
        \\ OR (state = 'failed' AND json_extract(data, '$.retry_at') > 0)
        \\ ORDER BY created, id LIMIT ?2
    );
    defer statement.finalize();
    try statement.bind_int(1, @intFromBool(live_only));
    try statement.bind_int(2, ROWS_MAX);
    return runs_read(&statement, gpa);
}

/// The child runs of `parent` in creation order, at most `ROWS_MAX`. Owned by `gpa`: free each
/// with `Run.deinit`, then the slice.
pub fn run_load_children(db: Db, gpa: std.mem.Allocator, parent: []const u8) Error![]Run {
    var statement = try db.prepare(
        "SELECT data FROM run WHERE parent = ?1 ORDER BY created, id LIMIT ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, parent);
    try statement.bind_int(2, ROWS_MAX);
    return runs_read(&statement, gpa);
}

/// Non-terminal child run IDs of `parent` in creation order, allocated from `arena`.
pub fn run_live_child_ids(
    db: Db,
    arena: std.mem.Allocator,
    parent: []const u8,
) Error![]const []const u8 {
    const children = try run_load_children(db, arena, parent);
    var live: std.ArrayList([]const u8) = .empty;
    for (children) |child| {
        if (!child.state.terminal()) try live.append(arena, child.id);
    }
    return live.items;
}

/// The live `subagent.code` runs that `parent` started itself, in creation order. A workflow,
/// an orchestrator, a reviewer and a specialist are not raw code lanes; their own children
/// name them as the parent, not `parent`.
pub fn run_live_raw_code_child_ids(
    db: Db,
    arena: std.mem.Allocator,
    parent: []const u8,
) Error![]const []const u8 {
    const children = try run_load_children(db, arena, parent);
    var live: std.ArrayList([]const u8) = .empty;
    for (children) |child| {
        if (child.state.terminal()) continue;
        if (child.kind != .code) continue;
        switch (child.role) {
            .subagent => try live.append(arena, child.id),
            .main, .orchestrator, .oracle, .reviewer, .specialist, .consultant, .workflow => {},
        }
    }
    return live.items;
}

/// All runs of the project in creation order, up to `RUNS_ALL_MAX` plus one sentinel row so
/// callers that need the complete set can detect truncation. Owned by `gpa`, as `run_load`.
pub fn run_load_all(db: Db, gpa: std.mem.Allocator) Error![]Run {
    var statement = try db.prepare(
        "SELECT data FROM run ORDER BY created, id LIMIT ?1",
    );
    defer statement.finalize();
    try statement.bind_int(1, RUNS_ALL_MAX + 1);
    return runs_read(&statement, gpa);
}

/// Rows that can own or be using a worktree. One extra row lets cleanup detect truncation.
pub fn run_cleanup_owners(db: Db, arena: std.mem.Allocator) Error![]Run {
    var statement = try db.prepare(
        \\SELECT data FROM run WHERE state IN ('queued', 'running', 'sleeping')
        \\ OR coalesce(json_extract(data, '$.wt_path'), '') != '' LIMIT ?1
    );
    defer statement.finalize();
    try statement.bind_int(1, ROWS_MAX + 1);
    return runs_read(&statement, arena);
}

/// Marks the end notice of run `id` as told on its row. The caller writes the notice in the
/// same transaction: a crash then leaves both or neither, and a restart never sends it twice.
pub fn run_told_mark(db: Db, id: []const u8) Error!void {
    const sql = "UPDATE run SET data = json_set(data, '$.told', json('true')) WHERE id = ?1";
    var statement = try db.prepare(sql);
    defer statement.finalize();
    try statement.bind_text(1, id);
    _ = try statement.step();
}

/// The runs of the `data` column of each row of `statement`.
fn runs_read(statement: *sqlite.Statement, gpa: std.mem.Allocator) Error![]Run {
    var runs: std.ArrayList(Run) = .empty;
    errdefer {
        for (runs.items) |*run| run.deinit(gpa);
        runs.deinit(gpa);
    }
    while (try statement.step()) {
        var run = try Run.decode(gpa, statement.column_text(0));
        runs.append(gpa, run) catch |err| {
            run.deinit(gpa);
            return err;
        };
    }
    return runs.toOwnedSlice(gpa);
}

/// The `kind` of the rows in project.db's `event` table.
/// `start` holds the task; an end holds the terminal state's name (`done`, `failed`, ...).
pub const EventKind = enum {
    limit,
    adopted,
    cleanup,
    status,
    start,
    done,
    failed,
    cancelled,
    died,
    route_guide_fired,
    workflow_resolved,
    coord_refusal,
    autofill_applied,
};

/// Writes one `event` row of run `run`.
pub fn event_add(
    db: Db,
    at_ms: i64,
    run: []const u8,
    kind: EventKind,
    text: []const u8,
) Error!void {
    var statement = try db.prepare(
        "INSERT INTO event (at, run, kind, text) VALUES (?1, ?2, ?3, ?4)",
    );
    defer statement.finalize();
    try statement.bind_int(1, at_ms);
    try statement.bind_text(2, run);
    try statement.bind_text(3, @tagName(kind));
    try statement.bind_text(4, text);
    _ = try statement.step();
}

/// Whether mail `id` went to `recipient`.
pub fn mail_went_to(db: Db, id: i64, recipient: []const u8) Error!bool {
    var statement = try db.prepare("SELECT 1 FROM mail WHERE id = ?1 AND recipient = ?2");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_text(2, recipient);
    return statement.step();
}

/// Saves `run`'s result: report{}'s table as JSON, filed at `at_ms`. A later report replaces it.
/// The table is made at its first use.
pub fn result_put(
    db: Db,
    run: []const u8,
    at_ms: i64,
    data: []const u8,
) (Error || store.OpenError)!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.run_result, &refusal);
    var statement = try db.prepare("INSERT OR REPLACE INTO run_result (run, at, data) " ++
        "VALUES (?1, ?2, ?3)");
    defer statement.finalize();
    try statement.bind_text(1, run);
    try statement.bind_int(2, at_ms);
    try statement.bind_text(3, data);
    _ = try statement.step();
}

/// Inserts a unique result row for an inline `deliver{}` stage without overwriting earlier rows.
/// Uses `<caller_id>/<role>/<at_ms>` with bounded suffix retries on same-ms collision.
pub fn result_insert_unique(
    db: Db,
    arena: std.mem.Allocator,
    caller_id: []const u8,
    role: run_module.Role,
    at_ms: i64,
    data: []const u8,
) (Error || store.OpenError || error{KeyCollision})![]const u8 {
    const MAX_ATTEMPTS: u32 = 64;
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.run_result, &refusal);
    var attempt: u32 = 0;
    while (attempt < MAX_ATTEMPTS) : (attempt += 1) {
        const key = if (attempt == 0)
            try std.fmt.allocPrint(arena, "{s}/{s}/{d}", .{ caller_id, @tagName(role), at_ms })
        else
            try std.fmt.allocPrint(
                arena,
                "{s}/{s}/{d}_{d}",
                .{ caller_id, @tagName(role), at_ms, attempt },
            );
        var statement = try db.prepare(
            "INSERT OR IGNORE INTO run_result (run, at, data) VALUES (?1, ?2, ?3)",
        );
        defer statement.finalize();
        try statement.bind_text(1, key);
        try statement.bind_int(2, at_ms);
        try statement.bind_text(3, data);
        _ = try statement.step();
        if (db.changes() == 1) return key;
    }
    return error.KeyCollision;
}

// ---- handoffs ---------------------------------------------------------------------------

/// The most bytes of one handoff body that the table takes. A longer body is refused whole.
pub const HANDOFF_BODY_BYTES_MAX: u32 = 4 << 20;

/// `handoffs` holds one row for each filed handoff of a run. The primary key serves the reads
/// by run; `handoffs_created` serves the reads by time.
const HANDOFF_SCHEMA =
    \\CREATE TABLE IF NOT EXISTS handoffs (run TEXT NOT NULL, status TEXT NOT NULL,
    \\ summary TEXT NOT NULL DEFAULT '', body TEXT NOT NULL DEFAULT '',
    \\ issues_json TEXT NOT NULL DEFAULT '[]', not_checked_json TEXT NOT NULL DEFAULT '[]',
    \\ artifacts_json TEXT NOT NULL DEFAULT '[]', created_at INTEGER NOT NULL,
    \\ PRIMARY KEY (run, created_at));
    \\CREATE INDEX IF NOT EXISTS handoffs_created ON handoffs (created_at);
;

/// The complete handoff of a run: the status, the summary and the body with no cut, and the
/// lists as JSON arrays.
pub const Handoff = struct {
    run: []const u8,
    status: run_module.Report,
    summary: []const u8 = "",
    body: []const u8 = "",
    issues_json: []const u8 = "[]",
    not_checked_json: []const u8 = "[]",
    artifacts_json: []const u8 = "[]",
    created_at: i64,
};

pub const HandoffError = Error || error{HandoffTooLarge};

/// Makes the `handoffs` table and its index when they are absent. Safe to call again. The
/// open of a project db that writes calls it (`Coordination.open`); `handoff_put` calls it
/// for a db that no such open made. A read calls `handoff_table_exists` and makes nothing.
pub fn handoff_schema_ensure(db: Db) Error!void {
    try db.exec(HANDOFF_SCHEMA);
}

/// True when the file has the `handoffs` table. A file that no writer opened since the table
/// came has none: it holds no handoff.
fn handoff_table_exists(db: Db) Error!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = 'handoffs' LIMIT 1",
    );
    defer statement.finalize();
    return statement.step();
}

/// Saves the complete handoff of `handoff.run`. A second handoff of the same run at the same
/// time replaces the first; a later one adds a row.
pub fn handoff_put(db: Db, handoff: Handoff) HandoffError!void {
    if (handoff.body.len > HANDOFF_BODY_BYTES_MAX) return error.HandoffTooLarge;
    if (handoff.summary.len > HANDOFF_BODY_BYTES_MAX) return error.HandoffTooLarge;
    try handoff_schema_ensure(db);
    var statement = try db.prepare("INSERT OR REPLACE INTO handoffs (run, status, summary, " ++
        "body, issues_json, not_checked_json, artifacts_json, created_at) " ++
        "VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)");
    defer statement.finalize();
    try statement.bind_text(1, handoff.run);
    try statement.bind_text(2, @tagName(handoff.status));
    try statement.bind_text(3, handoff.summary);
    try statement.bind_text(4, handoff.body);
    try statement.bind_text(5, handoff.issues_json);
    try statement.bind_text(6, handoff.not_checked_json);
    try statement.bind_text(7, handoff.artifacts_json);
    try statement.bind_int(8, handoff.created_at);
    _ = try statement.step();
}

/// The newest handoff of `run`, copied into `arena`; null when the run filed none.
pub fn handoff_latest(db: Db, arena: std.mem.Allocator, run: []const u8) Error!?Handoff {
    if (!try handoff_table_exists(db)) return null;
    var statement = try db.prepare("SELECT status, summary, body, issues_json, " ++
        "not_checked_json, artifacts_json, created_at FROM handoffs WHERE run = ?1 " ++
        "ORDER BY created_at DESC LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, run);
    if (!try statement.step()) return null;
    const status = std.meta.stringToEnum(run_module.Report, statement.column_text(0)) orelse
        return error.BadRow;
    return .{
        .run = try arena.dupe(u8, run),
        .status = status,
        .summary = try arena.dupe(u8, statement.column_text(1)),
        .body = try arena.dupe(u8, statement.column_text(2)),
        .issues_json = try arena.dupe(u8, statement.column_text(3)),
        .not_checked_json = try arena.dupe(u8, statement.column_text(4)),
        .artifacts_json = try arena.dupe(u8, statement.column_text(5)),
        .created_at = statement.column_int(6),
    };
}

/// The most handoff rows that one list read gives.
pub const HANDOFF_LIST_ROWS_MAX: u32 = 200;

/// Which handoffs a list read keeps.
pub const HandoffFilter = struct {
    /// Empty: the handoffs of every run.
    run: []const u8 = "",
    /// Null: every status.
    status: ?run_module.Report = null,
    /// Cut at `HANDOFF_LIST_ROWS_MAX`.
    limit: u32 = 20,
};

/// The reader of a handoff list: its address and its session, as the trusted caller has them.
pub const HandoffReader = struct {
    id: []const u8,
    session: []const u8,
};

const HANDOFF_LIST_SQL = query_module.TREE_WITH ++
    "SELECT h.run, h.status, h.summary, h.body, h.issues_json, h.not_checked_json, " ++
    "h.artifacts_json, h.created_at FROM handoffs AS h WHERE " ++
    query_module.run_part_scope_sql("h") ++
    " AND (?3 = '' OR h.run = ?3) AND (?4 = '' OR h.status = ?4) " ++
    "ORDER BY h.created_at DESC, h.run LIMIT ?5";

/// The handoffs of the session tree of `reader` that `filter` keeps, newest first, copied into
/// `arena`. The tree rule is the rule of `reports` (`query.zig`): a handoff of another session
/// is not a row, with or without a filter on its run.
pub fn handoff_list(
    db: Db,
    arena: std.mem.Allocator,
    reader: HandoffReader,
    filter: HandoffFilter,
) Error![]const Handoff {
    if (!try handoff_table_exists(db)) return &.{};
    var statement = try db.prepare(HANDOFF_LIST_SQL);
    defer statement.finalize();
    try statement.bind_text(1, reader.id);
    try statement.bind_text(2, reader.session);
    try statement.bind_text(3, filter.run);
    try statement.bind_text(4, if (filter.status) |status| @tagName(status) else "");
    try statement.bind_int(5, @min(filter.limit, HANDOFF_LIST_ROWS_MAX));
    var rows: std.ArrayList(Handoff) = .empty;
    // The LIMIT of the statement bounds this loop.
    while (try statement.step()) {
        const status = std.meta.stringToEnum(run_module.Report, statement.column_text(1)) orelse
            return error.BadRow;
        try rows.append(arena, .{
            .run = try arena.dupe(u8, statement.column_text(0)),
            .status = status,
            .summary = try arena.dupe(u8, statement.column_text(2)),
            .body = try arena.dupe(u8, statement.column_text(3)),
            .issues_json = try arena.dupe(u8, statement.column_text(4)),
            .not_checked_json = try arena.dupe(u8, statement.column_text(5)),
            .artifacts_json = try arena.dupe(u8, statement.column_text(6)),
            .created_at = statement.column_int(7),
        });
    }
    return rows.items;
}

// ---- session route pin ------------------------------------------------------------------

/// The longest stored route pin: a model route and an effort word.
pub const ROUTE_PIN_BYTES_MAX: u32 = 512;
const ROUTE_PIN_KEY_PREFIX = "route_pin:";
const ROUTE_PIN_KEY_BYTES_MAX: u32 = 256;

pub const RoutePinError = Error || error{RoutePinTooLarge};

/// Pins the model route of `session` in kv. `value` is `<provider/id>` or
/// `<provider/id>\t<effort>`; an empty value removes the pin.
pub fn route_pin_put(db: Db, session: []const u8, value: []const u8) RoutePinError!void {
    if (value.len > ROUTE_PIN_BYTES_MAX) return error.RoutePinTooLarge;
    var key_buffer: [ROUTE_PIN_KEY_BYTES_MAX]u8 = undefined;
    const key = std.mem.print(&key_buffer, ROUTE_PIN_KEY_PREFIX ++ "{s}", .{session}) catch
        return error.RoutePinTooLarge;
    if (value.len == 0) {
        var statement = try db.prepare("DELETE FROM kv WHERE key = ?1");
        defer statement.finalize();
        try statement.bind_text(1, key);
        _ = try statement.step();
        return;
    }
    try kv_put(db, key, value);
}

/// The pinned route of `session` copied into `buffer`; null when the session has no pin.
pub fn route_pin_get(
    db: Db,
    buffer: *[ROUTE_PIN_BYTES_MAX]u8,
    session: []const u8,
) Error!?[]const u8 {
    var key_buffer: [ROUTE_PIN_KEY_BYTES_MAX]u8 = undefined;
    const key = std.mem.print(&key_buffer, ROUTE_PIN_KEY_PREFIX ++ "{s}", .{session}) catch
        return null;
    return kv_get(db, buffer, key);
}

const WORKFLOW_MODELS_KEY = "workflow_models";

/// Keeps the models that the last workflow start of the project could select; the host resolves
/// the short model names of nested starts from them.
pub fn workflow_models_put(db: Db, value: []const u8) Error!void {
    try kv_put(db, WORKFLOW_MODELS_KEY, value);
}

/// The value of the last `workflow_models_put`; "" when there is none.
pub fn workflow_models_get(
    db: Db,
    arena: std.mem.Allocator,
) (Error || error{OutOfMemory})![]const u8 {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, WORKFLOW_MODELS_KEY);
    if (!try statement.step()) return "";
    return arena.dupe(u8, statement.column_text(0));
}

/// An open inline stage started by `subagent.<verb>{inline=true}` for a main or oracle caller.
pub const InlineStageRow = struct {
    owner: []const u8,
    stage_id: []const u8,
    verb: run_module.TaskKind,
    started_ms: i64,
    start_rowid: i64,
    base_head: []const u8,
};

pub fn inline_stage_owner(
    arena: std.mem.Allocator,
    caller_id: []const u8,
    role: run_module.Role,
) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ caller_id, @tagName(role) });
}

/// Opens (or replaces) the caller's active inline stage and records its `run_test` watermark.
pub fn inline_stage_open(
    db: Db,
    arena: std.mem.Allocator,
    caller_id: []const u8,
    role: run_module.Role,
    verb: run_module.TaskKind,
    started_ms: i64,
    base_head: []const u8,
) (Error || store.OpenError)![]const u8 {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.inline_stage, &refusal);
    try store.ensure(db, store.schema.in_place.run_test, &refusal);
    var wm = try db.prepare("SELECT COALESCE(MAX(rowid), 0) FROM run_test WHERE run = ?1");
    defer wm.finalize();
    try wm.bind_text(1, caller_id);
    const start_rowid: i64 = if (try wm.step()) wm.column_int(0) else 0;
    const owner = try inline_stage_owner(arena, caller_id, role);
    const stage_id = try std.fmt.allocPrint(arena, "{s}/{d}", .{ owner, started_ms });
    var stmt = try db.prepare(
        "INSERT OR REPLACE INTO inline_stage " ++
            "(owner, stage_id, verb, started_ms, start_rowid, base_head) " ++
            "VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, owner);
    try stmt.bind_text(2, stage_id);
    try stmt.bind_text(3, @tagName(verb));
    try stmt.bind_int(4, started_ms);
    try stmt.bind_int(5, start_rowid);
    try stmt.bind_text(6, base_head);
    _ = try stmt.step();
    return stage_id;
}

/// Reads the caller's open inline stage; null if none is open.
pub fn inline_stage_get(
    db: Db,
    arena: std.mem.Allocator,
    caller_id: []const u8,
    role: run_module.Role,
) (Error || store.OpenError)!?InlineStageRow {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.inline_stage, &refusal);
    const owner = try inline_stage_owner(arena, caller_id, role);
    var stmt = try db.prepare(
        "SELECT stage_id, verb, started_ms, start_rowid, base_head " ++
            "FROM inline_stage WHERE owner = ?1",
    );
    defer stmt.finalize();
    try stmt.bind_text(1, owner);
    if (!try stmt.step()) return null;
    const verb = run_module.TaskKind.parse(stmt.column_text(1)) catch return null;
    return .{
        .owner = owner,
        .stage_id = try arena.dupe(u8, stmt.column_text(0)),
        .verb = verb,
        .started_ms = stmt.column_int(2),
        .start_rowid = stmt.column_int(3),
        .base_head = try arena.dupe(u8, stmt.column_text(4)),
    };
}

/// Closes (deletes) the caller's open inline stage after a successful deliver{}.
pub fn inline_stage_close(
    db: Db,
    arena: std.mem.Allocator,
    caller_id: []const u8,
    role: run_module.Role,
) (Error || store.OpenError)!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.inline_stage, &refusal);
    const owner = try inline_stage_owner(arena, caller_id, role);
    var stmt = try db.prepare("DELETE FROM inline_stage WHERE owner = ?1");
    defer stmt.finalize();
    try stmt.bind_text(1, owner);
    _ = try stmt.step();
}

/// The result `run` filed in its current attempt, after its previous end, in `arena`; null:
/// none (an older attempt's result is not this one's).
pub fn result_get(
    db: Db,
    arena: std.mem.Allocator,
    run: *const Run,
) (Error || store.OpenError)!?[]const u8 {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.run_result, &refusal);
    var statement = try db.prepare("SELECT data FROM run_result WHERE run = ?1 AND at > ?2");
    defer statement.finalize();
    try statement.bind_text(1, run.id);
    try statement.bind_int(2, run.previous_ended_ms);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

/// The stored changes{} cursor for `reader`, in `arena`; null when none is stored.
pub fn changes_cursor_get(
    db: Db,
    arena: std.mem.Allocator,
    reader: []const u8,
) (Error || store.OpenError)!?[]const u8 {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.changes_cursor, &refusal);
    var statement = try db.prepare("SELECT cursor FROM changes_cursor WHERE reader = ?1");
    defer statement.finalize();
    try statement.bind_text(1, reader);
    if (!try statement.step()) return null;
    return try arena.dupe(u8, statement.column_text(0));
}

/// Stores the changes{} cursor for `reader` (created on first use).
pub fn changes_cursor_set(
    db: Db,
    reader: []const u8,
    cursor: []const u8,
    at_ms: i64,
) (Error || store.OpenError)!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.changes_cursor, &refusal);
    var statement = try db.prepare(
        "INSERT OR REPLACE INTO changes_cursor (reader, cursor, at) VALUES (?1, ?2, ?3)",
    );
    defer statement.finalize();
    try statement.bind_text(1, reader);
    try statement.bind_text(2, cursor);
    try statement.bind_int(3, at_ms);
    _ = try statement.step();
}

/// First-seen timestamp (ms) for `(reader, sha)` in changes{}, or null when unseen.
pub fn changes_seen_get(
    db: Db,
    reader: []const u8,
    sha: []const u8,
) (Error || store.OpenError)!?i64 {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.changes_seen, &refusal);
    var statement = try db.prepare(
        "SELECT first_seen_ms FROM changes_seen WHERE reader = ?1 AND sha = ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, reader);
    try statement.bind_text(2, sha);
    if (!try statement.step()) return null;
    return statement.column_int(0);
}

/// Records that `reader` has seen commit `sha` at `first_seen_ms` (keeps first sight).
pub fn changes_seen_put(
    db: Db,
    reader: []const u8,
    sha: []const u8,
    first_seen_ms: i64,
) (Error || store.OpenError)!void {
    var refusal: store.Refusal = .{};
    try store.ensure(db, store.schema.in_place.changes_seen, &refusal);
    var statement = try db.prepare(
        "INSERT OR IGNORE INTO changes_seen (reader, sha, first_seen_ms) VALUES (?1, ?2, ?3)",
    );
    defer statement.finalize();
    try statement.bind_text(1, reader);
    try statement.bind_text(2, sha);
    try statement.bind_int(3, first_seen_ms);
    _ = try statement.step();
}

/// Keeps `answer` as the run's full last answer; the row must exist.
pub fn run_answer_put(db: Db, id: []const u8, answer: []const u8) Error!void {
    var statement = try db.prepare("UPDATE run SET answer = ?2 WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_text(2, answer);
    _ = try statement.step();
}

pub fn run_answer(db: Db, gpa: std.mem.Allocator, id: []const u8) Error!?[]u8 {
    var statement = try db.prepare("SELECT answer FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_text(0));
}

// ---- mail ------------------------------------------------------------------------------

pub const MailPriority = enum { interrupt, first, normal };

pub const EndStatus = enum { pass, issues, blocked, failed, cancelled };

pub const ReviewVerdict = enum { approve, changes };

pub const ChildEnd = struct {
    run: []const u8,
    status: EndStatus,
    exit: i64,
    tip: ?[]const u8 = null,
    verdict: ?ReviewVerdict = null,
};

pub const MailKind = enum {
    message,
    urgent,
    steer,
    child_end,
    call,
    reply,
    /// The host's own mail (sender `ymir`): end notices, down notices.
    notice,
    /// A copy of mail to a orchestrator's subagent, for the orchestrator (sender `ymir`).
    copy,
    /// A concrete finding (`[ymir finding] `).
    finding,
    /// A relayed user decision (`[ymir decision] `).
    decision,
    /// The wake of a subagent approval's holder (`[ymir approval] `): no model sees it.
    approval,
};

/// The sender of the host's own mail.
pub const SENDER_YMIR = "ymir";
pub const COPY_PREFIX = "[ymir copy] ";
/// The prefix of an approval's wake mail; `msg` refuses it (policy/approval.zig).
pub const APPROVAL_PREFIX = "[ymir approval] ";
// Only app rows (NULL kind) use the old flags and text prefixes. Typed rows never
// infer their kind from the body, even when the body starts with a legacy prefix.
pub const MAIL_KIND_SQL = "coalesce(kind, CASE " ++
    "WHEN reply_to != 0 THEN 'reply' WHEN call != 0 THEN 'call' " ++
    "WHEN instr(text, '" ++ APPROVAL_PREFIX ++ "') = 1 THEN 'approval' " ++
    "WHEN urgent = 1 AND instr(text, '" ++ STEER_PREFIX ++ "') = 1 THEN 'steer' " ++
    "WHEN sender = 'ymir' AND instr(text, '" ++ COPY_PREFIX ++ "') = 1 THEN 'copy' " ++
    "WHEN sender = 'ymir' THEN 'notice' " ++
    "WHEN instr(text, '[ymir finding] ') = 1 THEN 'finding' " ++
    "WHEN instr(text, '[ymir decision] ') = 1 THEN 'decision' ELSE 'message' END)";
const MAIL_PRIORITY_SQL = "coalesce(priority, CASE WHEN urgent != 0 OR " ++ MAIL_KIND_SQL ++
    " = 'decision' THEN 'interrupt' ELSE 'normal' END)";

/// SQL for the approval wake row, which the model does not read.
pub const WAKE_SQL = "(" ++ MAIL_KIND_SQL ++ " = 'approval')";

pub fn read_mail_kind(text: []const u8) error{BadRow}!MailKind {
    return std.meta.stringToEnum(MailKind, text) orelse error.BadRow;
}

pub fn read_mail_priority(text: []const u8) error{BadRow}!MailPriority {
    return std.meta.stringToEnum(MailPriority, text) orelse error.BadRow;
}

pub const Mail = struct {
    event_kind: MailKind,
    priority: MailPriority = .normal,
    child_end: ?ChildEnd = null,
    /// The subject of a host notice, if it is about one run.
    notice_run: ?[]const u8 = null,
    id: i64 = 0,
    at: i64 = 0,
    sender: []const u8 = "",
    recipient: []const u8 = "",
    text: []const u8 = "",
    urgent: bool = false,
    call: bool = false,
    /// The id of the call this row answers; 0: not a reply.
    reply_to: i64 = 0,
    read: bool = false,
    hops: u32 = 0,
    chain: []const u8 = "",
    /// The recipient's runner took the row in. Delivery is not an answer: a call ends only
    /// on a reply row.
    delivered: bool = false,
    /// When the recipient's runner took the row in (wall ms); 0: not yet.
    delivered_ms: i64 = 0,
    failed: []const u8 = "",

    pub fn kind(mail: *const Mail) MailKind {
        return mail.event_kind;
    }

    /// The mail as a part of its recipient's prompt: `#ID from SENDER` (a call says how to
    /// answer; a reply names the call), then the text on the next line.
    pub fn write_prompt(mail: *const Mail, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        if (mail.reply_to != 0) {
            try writer.print(
                "#{d} from {s}, the answer to your #{d}",
                .{ mail.id, mail.sender, mail.reply_to },
            );
        } else if (mail.call) {
            try writer.print(
                "#{d} from {s} (a call: answer with msg reply id {d})",
                .{ mail.id, mail.sender, mail.id },
            );
        } else {
            try writer.print("#{d} from {s}", .{ mail.id, mail.sender });
        }
        try writer.print(":\n{s}", .{mail.text});
    }

    /// The mail as a part of a session's notice: the host's own mail is its text, other mail
    /// has its `write_prompt` head.
    pub fn write_notice(mail: *const Mail, writer: *std.Io.Writer) std.Io.Writer.Error!void {
        switch (mail.kind()) {
            .notice, .copy, .child_end => try writer.writeAll(mail.text),
            .urgent => if (std.mem.eql(u8, mail.sender, SENDER_YMIR)) {
                try writer.writeAll(mail.text);
            } else try mail.write_prompt(writer),
            .message, .call, .reply, .finding, .decision, .approval, .steer => {
                try mail.write_prompt(writer);
            },
        }
    }

    pub fn deinit(mail: *Mail, gpa: std.mem.Allocator) void {
        for ([_][]const u8{
            mail.sender,
            mail.recipient,
            mail.text,
            mail.chain,
            mail.failed,
        }) |text| gpa.free(text);
        if (mail.notice_run) |run| gpa.free(run);
        if (mail.child_end) |end| {
            gpa.free(end.run);
            if (end.tip) |tip| gpa.free(tip);
        }
        mail.* = undefined;
    }

    pub fn free_all(gpa: std.mem.Allocator, mails: []Mail) void {
        for (mails) |*mail| mail.deinit(gpa);
        gpa.free(mails);
    }
};

/// Writes one mail row and returns its id. The caller rings the recipient's bell after the
/// commit, never before: a ring before the row is a lost wake.
pub fn mail_send(db: Db, mail: Mail, now_ms: i64) Error!i64 {
    if (mail.hops > HOPS_MAX) return error.Constraint;
    if ((mail.kind() == .child_end) != (mail.child_end != null)) return error.BadRow;
    if (mail.notice_run != null and mail.kind() != .notice) return error.BadRow;
    db.lock();
    defer db.unlock();
    var statement = try db.prepare(
        \\INSERT INTO mail (at, sender, recipient, text, urgent, call, reply_to, hops, chain, read,
        \\ failed, kind, run, status, exit, tip, priority, verdict) VALUES
        \\ (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18)
    );
    defer statement.finalize();
    try statement.bind_int(1, now_ms);
    try statement.bind_text(2, mail.sender);
    try statement.bind_text(3, mail.recipient);
    try statement.bind_text(4, mail.text);
    try statement.bind_int(5, @intFromBool(mail.urgent));
    try statement.bind_int(6, @intFromBool(mail.call));
    try statement.bind_int(7, mail.reply_to);
    try statement.bind_int(8, mail.hops);
    try statement.bind_text(9, mail.chain);
    try statement.bind_int(10, @intFromBool(mail.read));
    try statement.bind_text(11, mail.failed);
    try statement.bind_text(12, @tagName(mail.kind()));
    if (mail.notice_run) |run| try statement.bind_text(13, run);
    if (mail.child_end) |end| {
        try statement.bind_text(13, end.run);
        try statement.bind_text(14, @tagName(end.status));
        try statement.bind_int(15, end.exit);
        if (end.tip) |tip| try statement.bind_text(16, tip);
        if (end.verdict) |verdict| try statement.bind_text(18, @tagName(verdict));
    }
    try statement.bind_text(17, @tagName(mail.priority));
    _ = try statement.step();
    return db.last_insert_rowid();
}

const MAIL_COLUMNS = "id, at, sender, recipient, text, urgent, call, reply_to, read, " ++
    "hops, chain, delivered, failed, " ++ MAIL_KIND_SQL ++ " AS kind, run, status, exit, tip, " ++
    MAIL_PRIORITY_SQL ++ " AS priority, verdict";

// The stored class is never changed by a wait. `?3` is the wait's JSON target object.
const MAIL_NAMED = "(CASE WHEN kind = 'child_end' THEN run ELSE sender END) " ++
    "IN (SELECT value FROM json_each(nullif(?3, ''), '$.targets'))";
const MAIL_CLASS = "CASE WHEN " ++ MAIL_PRIORITY_SQL ++ " = 'interrupt' THEN 0 WHEN (" ++
    MAIL_NAMED ++ ") AND " ++ MAIL_KIND_SQL ++
    " IN ('urgent','steer','call','reply','finding','child_end') THEN 0 " ++
    "WHEN " ++ MAIL_PRIORITY_SQL ++ " = 'first' OR kind = 'child_end' THEN 1 ELSE 2 END";
// Only a typed wait changes delivery order. Ordinary inbox reads keep their old order.
const MAIL_ORDER_KEYS = "CASE WHEN ?3 = '' THEN 0 ELSE (" ++ MAIL_CLASS ++
    ") END, urgent DESC, id";
const MAIL_ORDER_SQL = " ORDER BY " ++ MAIL_ORDER_KEYS;
const MAIL_HOLD_MATCH = " AND (?4 = 0 OR kind IS NOT 'child_end' OR NOT (" ++ MAIL_NAMED ++ "))";
const CALL_UNROUTED_OPEN = "failed = '' AND " ++
    "NOT EXISTS (SELECT 1 FROM mail r WHERE r.reply_to = mail.id) " ++
    "AND NOT EXISTS (SELECT 1 FROM kv WHERE kv.key = 'route:' || mail.id)";
const ORACLE_ORDER_SQL = " ORDER BY CASE " ++ MAIL_PRIORITY_SQL ++ " WHEN 'interrupt' THEN 0 " ++
    "WHEN 'first' THEN 1 ELSE 2 END, urgent DESC, id";

pub const MailOrder = struct {
    targets_json: []const u8 = "",
    /// Do not deliver a match as ordinary mail before the saved wait can report it.
    hold_matches: bool = false,
    call_id: i64 = 0,
};
pub const MailFingerprint = struct { hash: u64, count: u32 };

/// Only sorted pending IDs go through the scheduler on an unchanged inbox.
fn pending_fingerprint(db: Db, recipient: []const u8) Error!?MailFingerprint {
    var statement = try db.prepare("SELECT id FROM mail WHERE recipient = ?1 " ++
        "AND read = 0 ORDER BY id LIMIT ?2");
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    try statement.bind_int(2, ROWS_MAX + 1);
    var hash: std.hash.Wyhash = .init(0);
    var count: u32 = 0;
    while (try statement.step()) {
        if (count == ROWS_MAX) return null;
        const id = statement.column_int(0);
        hash.update(std.mem.asBytes(&id));
        count += 1;
    }
    hash.update(std.mem.asBytes(&count));
    return MailFingerprint{ .hash = hash.final(), .count = count };
}

/// Keep access to the durable end row after a handling-turn read takes it from the inbox.
/// An end already read when the wait was saved does not belong to this wait.
pub const SavedEndMarker = struct { after_id: i64, pending_ids: []const i64 };

pub fn saved_end_marker(
    db: Db,
    arena: std.mem.Allocator,
    recipient: []const u8,
    targets: []const u8,
) Error!SavedEndMarker {
    // Keep at most one prior unread end for each named run, not one for the whole wait.
    var select = try db.prepare("SELECT coalesce((SELECT max(id) FROM mail), 0), " ++
        "(SELECT json_group_array(id) FROM (SELECT max(id) AS id FROM mail " ++
        "WHERE recipient = ?1 AND read = 0 AND kind = 'child_end' AND " ++ MAIL_NAMED ++
        " GROUP BY run))");
    defer select.finalize();
    try select.bind_text(1, recipient);
    try select.bind_text(3, targets);
    if (!try select.step()) return error.BadRow;
    const json = select.column_text(1);
    const ids = std.json.parseFromSliceLeaky([]const i64, arena, json, .{}) catch |err|
        switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.BadRow,
        };
    return .{ .after_id = select.column_int(0), .pending_ids = ids };
}

pub const WaitInbox = struct {
    recipient: []const u8,
    targets_json: []const u8,
    /// An already-ended run keeps its usual result, unless its own end mail is pending.
    terminal_id: []const u8 = "",
    expired: bool = false,
    saved: bool = false,
    /// True when the caller waits on both run ids and any unread mail.
    any_mail: bool = false,
};

pub const WaitMail = struct { row: Mail, matched: bool };

/// Read the first effective interrupt without taking it. A request boundary delivers it.
pub fn wait_interrupt(
    db: Db,
    arena: std.mem.Allocator,
    inbox: WaitInbox,
    previous: *?MailFingerprint,
) Error!?WaitMail {
    try db.begin_read();
    defer db.rollback();
    // At the deadline, check the target directly. A large inbox uses the same path.
    const fingerprint = if (inbox.expired) null else try pending_fingerprint(db, inbox.recipient);
    if (fingerprint) |current| {
        if (previous.*) |seen| {
            if (std.meta.eql(seen, current)) return wait_read_end(db, arena, inbox);
        }
    }
    if (fingerprint == null or fingerprint.?.count > 0) {
        var statement = try db.prepare("SELECT " ++ MAIL_COLUMNS ++ ", " ++ MAIL_NAMED ++
            " FROM mail WHERE recipient = ?1 AND read = 0 AND " ++ MAIL_KIND_SQL ++
            " NOT IN ('approval','copy') " ++
            "AND id != coalesce(json_extract(?3, '$.handled_id'), 0) " ++
            "AND (" ++ MAIL_KIND_SQL ++ " != 'call' OR (" ++ CALL_UNROUTED_OPEN ++ ")) " ++
            "AND (?4 != 0 OR (" ++ MAIL_CLASS ++ ") = 0) AND " ++
            "(?2 = '' OR (kind = 'child_end' AND run = ?2))" ++
            " ORDER BY urgent DESC, id LIMIT 1");
        defer statement.finalize();
        try statement.bind_text(1, inbox.recipient);
        try statement.bind_text(3, inbox.targets_json);
        try statement.bind_text(2, inbox.terminal_id);
        try statement.bind_int(4, @intFromBool(inbox.any_mail));
        if (try statement.step()) {
            const row = try mail_row(&statement, arena);
            return .{
                .row = row,
                .matched = row.kind() == .child_end and statement.column_int(20) != 0,
            };
        }
    }
    const end = try wait_read_end(db, arena, inbox);
    if (end == null) previous.* = fingerprint;
    return end;
}

fn wait_read_end(db: Db, arena: std.mem.Allocator, inbox: WaitInbox) Error!?WaitMail {
    if (!inbox.saved) return null;
    var select = try db.prepare("SELECT " ++ MAIL_COLUMNS ++ " FROM mail WHERE " ++
        "recipient = ?1 AND read = 1 AND kind = 'child_end' AND " ++ MAIL_NAMED ++
        " AND (id > json_extract(?3, '$.end_marker.after_id') OR " ++
        "id IN (SELECT value FROM json_each(?3, '$.end_marker.pending_ids'))) " ++
        "ORDER BY urgent DESC, id LIMIT 1");
    defer select.finalize();
    try select.bind_text(1, inbox.recipient);
    try select.bind_text(3, inbox.targets_json);
    if (!try select.step()) return null;
    return .{ .row = try mail_row(&select, arena), .matched = true };
}

/// The ordering context belongs to the runner connection, not to a sender or a mail row.
pub fn mail_order_init(db: Db) Error!void {
    try db.exec("CREATE TEMP TABLE wait_mail_order " ++
        "(id INTEGER PRIMARY KEY, targets TEXT, hold_matches INTEGER, call_id INTEGER)");
}

pub fn mail_order_set(db: Db, order: MailOrder) Error!void {
    var statement = try db.prepare("INSERT OR REPLACE INTO temp.wait_mail_order " ++
        "VALUES(1, ?1, ?2, ?3)");
    defer statement.finalize();
    try statement.bind_text(1, order.targets_json);
    try statement.bind_int(2, @intFromBool(order.hold_matches));
    try statement.bind_int(3, order.call_id);
    _ = try statement.step();
}

pub fn mail_order_get(db: Db, arena: std.mem.Allocator) Error!MailOrder {
    var statement = try db.prepare(
        "SELECT targets, hold_matches, call_id FROM temp.wait_mail_order WHERE id = 1",
    );
    defer statement.finalize();
    if (!try statement.step()) return .{};
    return .{
        .targets_json = try arena.dupe(u8, statement.column_text(0)),
        .hold_matches = statement.column_int(1) != 0,
        .call_id = statement.column_int(2),
    };
}

/// Marks a row delivered at the wall time of the database, once: its sender sees how long
/// the delivery took. The takes have no clock of their own.
pub const DELIVERED_NOW = "delivered = CASE WHEN delivered = 0 THEN " ++
    "CAST((julianday('now') - 2440587.5) * 86400000 AS INTEGER) ELSE delivered END";

/// The last `limit` messages that `sender` wrote, oldest first.
pub fn mail_sent(db: Db, gpa: std.mem.Allocator, sender: []const u8, limit: u32) Error![]Mail {
    var statement = try db.prepare("SELECT " ++ MAIL_COLUMNS ++ " FROM mail WHERE id IN " ++
        "(SELECT id FROM mail WHERE sender = ?1 ORDER BY id DESC LIMIT ?2) ORDER BY id");
    defer statement.finalize();
    try statement.bind_text(1, sender);
    try statement.bind_int(2, @min(limit, ROWS_MAX));
    var mails: std.ArrayList(Mail) = .empty;
    errdefer {
        for (mails.items) |*mail| mail.deinit(gpa);
        mails.deinit(gpa);
    }
    while (try statement.step()) {
        var mail = try mail_row(&statement, gpa);
        mails.append(gpa, mail) catch |err| {
            mail.deinit(gpa);
            return err;
        };
    }
    return mails.toOwnedSlice(gpa);
}

/// The mail row `id`; null: none.
pub fn mail_get(db: Db, gpa: std.mem.Allocator, id: i64) Error!?Mail {
    var statement = try db.prepare("SELECT " ++ MAIL_COLUMNS ++ " FROM mail WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    if (!try statement.step()) return null;
    return try mail_row(&statement, gpa);
}

/// The id of the first answer to call `call_id`; null: none came.
pub fn answer_of(db: Db, call_id: i64) Error!?i64 {
    var statement = try db.prepare("SELECT id FROM mail WHERE reply_to = ?1 ORDER BY id LIMIT 1");
    defer statement.finalize();
    try statement.bind_int(1, call_id);
    if (!try statement.step()) return null;
    return statement.column_int(0);
}

fn mail_row(statement: *sqlite.Statement, gpa: std.mem.Allocator) Error!Mail {
    var mail: Mail = .{
        .event_kind = try read_mail_kind(statement.column_text(13)),
        .priority = try read_mail_priority(statement.column_text(18)),
        .id = statement.column_int(0),
        .at = statement.column_int(1),
        .urgent = statement.column_int(5) != 0,
        .call = statement.column_int(6) != 0,
        .reply_to = statement.column_int(7),
        .read = statement.column_int(8) != 0,
        .hops = @intCast(std.math.clamp(statement.column_int(9), 0, std.math.maxInt(u32))),
        .delivered = statement.column_int(11) != 0,
        .delivered_ms = statement.column_int(11),
    };
    const texts = [_]struct { []const u8, u31 }{ .{ "sender", 2 }, .{
        "recipient",
        3,
    }, .{ "text", 4 }, .{ "chain", 10 }, .{ "failed", 12 } };
    inline for (texts) |entry| @field(mail, entry[0]) = "";
    errdefer mail.deinit(gpa);
    inline for (texts) |entry| @field(mail, entry[0]) = try gpa.dupe(
        u8,
        statement.column_text(entry[1]),
    );
    switch (mail.kind()) {
        .child_end => mail.child_end = try read_child_end(statement, gpa),
        .notice => if (statement.column_type(14) != .null) {
            mail.notice_run = try gpa.dupe(u8, statement.column_text(14));
        },
        else => {},
    }
    return mail;
}

fn read_child_end(statement: *sqlite.Statement, gpa: std.mem.Allocator) Error!ChildEnd {
    const run = statement.column_text(14);
    if (run.len == 0 or statement.column_type(16) != .integer) return error.BadRow;
    const status = std.meta.stringToEnum(EndStatus, statement.column_text(15)) orelse
        return error.BadRow;
    const verdict: ?ReviewVerdict = switch (statement.column_type(19)) {
        .null => null,
        else => std.meta.stringToEnum(ReviewVerdict, statement.column_text(19)) orelse
            return error.BadRow,
    };
    const tip = if (statement.column_type(17) == .null) null else statement.column_text(17);
    const owned_run = try gpa.dupe(u8, run);
    errdefer gpa.free(owned_run);
    return .{
        .run = owned_run,
        .status = status,
        .verdict = verdict,
        .exit = statement.column_int(16),
        .tip = if (tip) |value| try gpa.dupe(u8, value) else null,
    };
}

/// Takes the unread rows of `recipient` by oldest id (urgent first), at
/// most `limit`, and marks them read and delivered in the same transaction. Replies to the
/// recipient's own open calls stay unread: `reply_wait` takes them.
pub fn mail_take(db: Db, gpa: std.mem.Allocator, recipient: []const u8, limit: u32) Error![]Mail {
    return mail_take_ordered(db, gpa, recipient, limit, .{});
}

pub fn mail_take_ordered(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
    order: MailOrder,
) Error![]Mail {
    return take_mail(db, gpa, recipient, limit, order, .all);
}
/// Takes unread rows for an idle main session, including non-scheduler replies to earlier calls
/// (`msg{call=true}` answered after the caller went idle). Scheduler RPC replies stay untouched.
pub fn mail_take_idle(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
) Error![]Mail {
    return take_mail(db, gpa, recipient, limit, .{}, .idle_with_replies);
}

/// Whether this run has a child row, regardless of its state or whether it is in memory.
pub fn run_has_child(db: Db, parent: []const u8) Error!bool {
    var statement = try db.prepare("SELECT 1 FROM run WHERE parent = ?1 LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, parent);
    return statement.step();
}

/// The parent of run `id`; null: no such run.
pub fn run_parent(db: Db, gpa: std.mem.Allocator, id: []const u8) Error!?[]const u8 {
    var statement = try db.prepare("SELECT parent FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_text(0));
}

/// The session of run `id`; null: no such run.
pub fn run_session(db: Db, gpa: std.mem.Allocator, id: []const u8) Error!?[]const u8 {
    var statement = try db.prepare("SELECT session FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_text(0));
}

/// Takes the unread rows of `recipient` that are not calls: a busy agent's next request
/// gets them. Its calls stay unread for the mail watch and the oracle.
pub fn notice_take(db: Db, gpa: std.mem.Allocator, recipient: []const u8, limit: u32) Error![]Mail {
    return notice_take_ordered(db, gpa, recipient, limit, .{});
}

pub fn notice_take_ordered(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
    order: MailOrder,
) Error![]Mail {
    return take_mail(db, gpa, recipient, limit, order, .no_call);
}

pub const STEER_PREFIX = "[ymir steer from ";
const STEER_SQL = MAIL_KIND_SQL ++ " = 'steer'";
const MailSelection = enum { all, steer, no_call, idle_with_replies };
/// Waits leave these rows unread. The agent takes them at its next request boundary.
pub fn steer_pending(db: Db, recipient: []const u8) Error!bool {
    var statement = try db.prepare("SELECT 1 FROM mail WHERE recipient = ?1 AND read = 0 AND " ++
        "reply_to = 0 AND " ++ STEER_SQL ++ " LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    return statement.step();
}

pub fn steer_take(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
) Error![]Mail {
    return take_mail(db, gpa, recipient, limit, .{}, .steer);
}

fn take_mail(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
    order: MailOrder,
    comptime selection: MailSelection,
) Error![]Mail {
    try db.begin_immediate();
    errdefer db.rollback();
    const mails = try take_mail_locked(db, gpa, recipient, limit, order, selection);
    errdefer Mail.free_all(gpa, mails);
    try db.commit();
    return mails;
}

fn take_mail_locked(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
    order: MailOrder,
    comptime selection: MailSelection,
) Error![]Mail {
    const max = @min(limit, ROWS_MAX);
    var mails: std.ArrayList(Mail) = .empty;
    errdefer {
        for (mails.items) |*mail| mail.deinit(gpa);
        mails.deinit(gpa);
    }
    {
        const reply_filter = if (selection == .idle_with_replies)
            "(reply_to = 0 OR sender <> 'scheduler')"
        else
            "reply_to = 0";
        const scan = "SELECT " ++ MAIL_COLUMNS ++ " FROM mail WHERE recipient " ++
            "= ?1 AND read = 0 AND " ++ reply_filter ++ " AND " ++ WAKE_SQL ++
            " = 0" ++ (switch (selection) {
            .all, .idle_with_replies => "",
            .steer => " AND " ++ STEER_SQL,
            .no_call => " AND (call = 0 OR (id = ?5 AND " ++ CALL_UNROUTED_OPEN ++ "))",
        }) ++ MAIL_HOLD_MATCH;
        const sql = if (selection == .no_call)
            "SELECT * FROM (" ++ scan ++ " ORDER BY id = ?5 DESC, " ++ MAIL_ORDER_KEYS ++
                " LIMIT ?2)" ++ MAIL_ORDER_SQL
        else
            scan ++ MAIL_ORDER_SQL ++ " LIMIT ?2";
        var statement = try db.prepare(sql);
        defer statement.finalize();
        try statement.bind_text(1, recipient);
        try statement.bind_int(2, max);
        try statement.bind_text(3, order.targets_json);
        try statement.bind_int(4, @intFromBool(order.hold_matches));
        if (selection == .no_call) try statement.bind_int(5, order.call_id);
        while (try statement.step()) {
            var mail = try mail_row(&statement, gpa);
            mails.append(gpa, mail) catch |err| {
                mail.deinit(gpa);
                return err;
            };
        }
    }
    {
        var statement = try db.prepare("UPDATE mail SET read = 1, " ++ DELIVERED_NOW ++
            " WHERE id = ?1");
        defer statement.finalize();
        for (mails.items) |*mail| {
            try statement.bind_int(1, mail.id);
            _ = try statement.step();
            statement.reset();
            mail.read = true;
            mail.delivered = true;
        }
    }
    return mails.toOwnedSlice(gpa);
}

pub const WaitMailTake = struct {
    recipient: []const u8,
    call_id: i64,
    limit: u32,
    expired: bool,
};

pub const WaitMailDelivery = union(enum) { inbox: []Mail, reply: Mail };

/// The caller holds a write transaction through selection, rendering and publication storage.
/// The delivery result is owned by the caller's arena. Publish the new fingerprint on commit.
pub fn poll_wait_mail_locked(
    db: Db,
    arena: std.mem.Allocator,
    args: WaitMailTake,
    previous: *?MailFingerprint,
) Error!?WaitMailDelivery {
    const current = if (args.expired) null else try pending_fingerprint(db, args.recipient);
    var result: ?WaitMailDelivery = null;
    if (current == null or !std.meta.eql(previous.*, current)) {
        if (args.call_id != 0) {
            if (try mail_reply_take(db, arena, args.call_id)) |reply| result = .{ .reply = reply };
        } else {
            const order = try mail_order_get(db, arena);
            const rows = try take_mail_locked(db, arena, args.recipient, args.limit, order, .all);
            if (rows.len != 0) result = .{ .inbox = rows };
        }
    }
    if (result == null) previous.* = current;
    return result;
}

/// A row of the `request` table: an op from a process that has no wire (the app, the command
/// line). Strings live in the arena given to `request_rows_take`.
pub const RequestRow = struct {
    seq: i64,
    op: []const u8,
    sender: []const u8,
    run: []const u8,
    body: []const u8,
    /// The `reply` key the sender reads; empty: no answer wanted.
    reply: []const u8,
};

/// Writes one `request` row. Ring the scheduler after this returns.
pub fn request_row_post(db: Db, row: RequestRow, now_ms: i64) Error!void {
    var statement = try db.prepare(
        "INSERT INTO request (at, op, sender, run, body, reply) VALUES (?1, ?2, ?3, ?4, ?5, ?6)",
    );
    defer statement.finalize();
    try statement.bind_int(1, now_ms);
    try statement.bind_text(2, row.op);
    try statement.bind_text(3, row.sender);
    try statement.bind_text(4, row.run);
    try statement.bind_text(5, row.body);
    try statement.bind_text(6, row.reply);
    _ = try statement.step();
}

/// Optional ownership filter used when multiple live hosts share one project.db.
/// Only request rows whose sender or run belongs to the calling host are claimed and deleted.
pub const RequestOwnerFilter = struct {
    context: *const anyopaque,
    owns_fn: *const fn (context: *const anyopaque, sender: []const u8, run: []const u8) bool,
};

/// Takes the `request` rows in order, at most `limit`, and deletes them in the same
/// transaction: a row is served once.
pub fn request_rows_take(db: Db, arena: std.mem.Allocator, limit: u32) Error![]RequestRow {
    return request_rows_take_owned(db, arena, limit, null);
}

/// Takes up to `limit` `request` rows matching `owner_filter` (or all rows when null) and deletes
/// only the claimed rows inside the same transaction so other live hosts keep their own rows.
pub fn request_rows_take_owned(
    db: Db,
    arena: std.mem.Allocator,
    limit: u32,
    owner_filter: ?RequestOwnerFilter,
) Error![]RequestRow {
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var rows: std.ArrayList(RequestRow) = .empty;
    const max_rows = @min(limit, ROWS_MAX);
    {
        var statement = try db.prepare(
            "SELECT seq, op, sender, run, body, reply FROM request ORDER BY seq LIMIT ?1",
        );
        defer statement.finalize();
        try statement.bind_int(1, if (owner_filter != null) ROWS_MAX else max_rows);
        while (try statement.step()) {
            const sender = statement.column_text(2);
            const run = statement.column_text(3);
            if (owner_filter) |filter| {
                if (!filter.owns_fn(filter.context, sender, run)) continue;
            }
            try rows.append(arena, .{
                .seq = statement.column_int(0),
                .op = try arena.dupe(u8, statement.column_text(1)),
                .sender = try arena.dupe(u8, sender),
                .run = try arena.dupe(u8, run),
                .body = try arena.dupe(u8, statement.column_text(4)),
                .reply = try arena.dupe(u8, statement.column_text(5)),
            });
            if (rows.items.len >= max_rows) break;
        }
    }
    if (rows.items.len > 0) {
        if (owner_filter == null) {
            var statement = try db.prepare("DELETE FROM request WHERE seq <= ?1");
            defer statement.finalize();
            try statement.bind_int(1, rows.items[rows.items.len - 1].seq);
            _ = try statement.step();
        } else {
            var statement = try db.prepare("DELETE FROM request WHERE seq = ?1");
            defer statement.finalize();
            for (rows.items) |row| {
                statement.reset();
                try statement.bind_int(1, row.seq);
                _ = try statement.step();
            }
        }
    }
    try db.commit();
    committed = true;
    return rows.items;
}

/// Writes the answer to a `request` row under its key: "ok", else why not.
pub fn reply_row_put(db: Db, key: []const u8, body: []const u8, now_ms: i64) Error!void {
    var statement = try db.prepare(
        "INSERT OR REPLACE INTO reply (key, at, body) VALUES (?1, ?2, ?3)",
    );
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_int(2, now_ms);
    try statement.bind_text(3, body);
    _ = try statement.step();
}

/// Takes the answer under `key` (and deletes it); null: none yet.
pub fn reply_row_take(db: Db, gpa: std.mem.Allocator, key: []const u8) Error!?[]u8 {
    const body = body: {
        var statement = try db.prepare("SELECT body FROM reply WHERE key = ?1");
        defer statement.finalize();
        try statement.bind_text(1, key);
        if (!try statement.step()) return null;
        break :body try gpa.dupe(u8, statement.column_text(0));
    };
    errdefer gpa.free(body);
    var statement = try db.prepare("DELETE FROM reply WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, key);
    _ = try statement.step();
    return body;
}

/// The count of unread rows for `recipient`, replies included: the scheduler's wake check.
pub fn mail_unread(db: Db, recipient: []const u8) Error!u32 {
    var statement = try db.prepare("SELECT count(*) FROM mail WHERE recipient = ?1 AND read = 0");
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    _ = try statement.step();
    return @intCast(statement.column_int(0));
}

pub const Unread = struct { recipient: []const u8, count: u32 };

/// The recipients with `prefix` that have unread rows. It goes from one recipient to the next in
/// the `mail_to` index and counts unread rows only: rows already read cost nothing.
pub fn mail_unread_counts(db: Db, arena: std.mem.Allocator, prefix: []const u8) Error![]Unread {
    var statement = try db.prepare(
        \\WITH RECURSIVE who(name) AS (
        \\ SELECT min(recipient) FROM mail WHERE recipient >= ?1
        \\ UNION ALL
        \\ SELECT (SELECT min(recipient) FROM mail WHERE recipient > name) FROM who
        \\ WHERE substr(name, 1, length(?1)) = ?1)
        \\SELECT name, (SELECT count(*) FROM mail WHERE recipient = name AND read = 0) FROM who
        \\ WHERE substr(name, 1, length(?1)) = ?1
    );
    defer statement.finalize();
    try statement.bind_text(1, prefix);
    var rows: std.ArrayList(Unread) = .empty;
    while (try statement.step()) {
        const count: u32 = @intCast(statement.column_int(1));
        if (count == 0) continue;
        try rows.append(arena, .{
            .recipient = try arena.dupe(u8, statement.column_text(0)),
            .count = count,
        });
    }
    return rows.items;
}

/// The oldest unread rows of `recipient`, at most `limit`, with their id, time, sender, text and
/// call mark only: the app's list of held mail. Nothing is marked read.
pub fn mail_unread_heads(
    db: Db,
    arena: std.mem.Allocator,
    recipient: []const u8,
    limit: u32,
) Error![]Mail {
    var statement = try db.prepare("SELECT sender, text, call, id, at FROM mail " ++
        "WHERE recipient = ?1 AND read = 0 ORDER BY id LIMIT ?2");
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    try statement.bind_int(2, limit);
    var rows: std.ArrayList(Mail) = try .initCapacity(arena, limit);
    while (try statement.step()) {
        if (rows.items.len == limit) break;
        rows.appendAssumeCapacity(.{
            .event_kind = .notice,
            .sender = try arena.dupe(u8, statement.column_text(0)),
            .text = try arena.dupe(u8, statement.column_text(1)),
            .call = statement.column_int(2) != 0,
            .id = statement.column_int(3),
            .at = statement.column_int(4),
        });
    }
    return rows.items;
}

/// Answers whether an unread row waits for `recipient`: from `sender` (empty: anyone),
/// or the reply to call `reply_to` (0: not a reply wait). Returns the sender of the row.
pub fn mail_pending(
    db: Db,
    buffer: []u8,
    recipient: []const u8,
    sender: []const u8,
    reply_to: i64,
) Error!?[]const u8 {
    var statement = try db.prepare(
        \\SELECT sender FROM mail WHERE read = 0 AND recipient = ?1 AND
        \\ (CASE WHEN ?3 != 0 THEN reply_to = ?3 ELSE reply_to = 0 AND (?2 = '' OR sender = ?2) END)
        \\ ORDER BY id LIMIT 1
    );
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    try statement.bind_text(2, sender);
    try statement.bind_int(3, reply_to);
    if (!try statement.step()) return null;
    const text = statement.column_text(0);
    if (text.len > buffer.len) return error.BadRow;
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

/// The caller and the scheduler derive the same key from the durable request sequence.
pub fn control_key(gpa: std.mem.Allocator, seq: i64) Error![]u8 {
    return gpa.print("scheduler-{d}", .{seq});
}

/// Takes the answer to a scheduler call. It is never a row of the mail table.
pub fn reply_take(db: Db, gpa: std.mem.Allocator, call_id: i64) Error!?Mail {
    const key = try control_key(gpa, call_id);
    defer gpa.free(key);
    const text = try reply_row_take(db, gpa, key) orelse return null;
    return .{ .event_kind = .reply, .reply_to = call_id, .text = text };
}

/// The reply to a mail call, marked read; null while none came.
pub fn mail_reply_take(db: Db, gpa: std.mem.Allocator, call_id: i64) Error!?Mail {
    // The read ends before the update. An open read holds its snapshot; when another
    // connection wrote since, its upgrade to a write fails at once with SQLITE_BUSY, with no
    // busy wait.
    var mail = found: {
        var statement = try db.prepare("SELECT " ++ MAIL_COLUMNS ++
            " FROM mail WHERE reply_to = ?1 ORDER BY id LIMIT 1");
        defer statement.finalize();
        try statement.bind_int(1, call_id);
        if (!try statement.step()) return null;
        break :found try mail_row(&statement, gpa);
    };
    errdefer mail.deinit(gpa);
    var mark = try db.prepare("UPDATE mail SET read = 1, " ++ DELIVERED_NOW ++ " WHERE id = ?1");
    defer mark.finalize();
    try mark.bind_int(1, mail.id);
    _ = try mark.step();
    mail.read = true;
    mail.delivered = true;
    return mail;
}

/// Marks mail `id` read; its first delivery time stays.
pub fn mail_mark(db: Db, id: i64) Error!void {
    var statement = try db.prepare("UPDATE mail SET read = 1, " ++ DELIVERED_NOW ++
        " WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    _ = try statement.step();
}

/// Marks a mail row failed with its reason (an unknown recipient, an ended run).
pub fn mail_fail(db: Db, id: i64, reason: []const u8) Error!void {
    var statement = try db.prepare("UPDATE mail SET failed = ?2, read = 1 WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_int(1, id);
    try statement.bind_text(2, reason);
    _ = try statement.step();
}

// ---- bells -----------------------------------------------------------------------------

/// Records that `who` listens on the bell at `port`.
pub fn bell_put(db: Db, port: u16, who: []const u8, pid: i64) Error!void {
    var statement = try db.prepare(
        "INSERT OR REPLACE INTO bell (port, who, pid) VALUES (?1, ?2, ?3)",
    );
    defer statement.finalize();
    try statement.bind_int(1, port);
    try statement.bind_text(2, who);
    try statement.bind_int(3, pid);
    _ = try statement.step();
}

pub fn bell_drop(db: Db, port: u16) Error!void {
    var statement = try db.prepare("DELETE FROM bell WHERE port = ?1");
    defer statement.finalize();
    try statement.bind_int(1, port);
    _ = try statement.step();
}

/// The bell ports of `who`, at most `out.len`.
pub fn bell_ports(db: Db, who: []const u8, out: []u16) Error![]u16 {
    var statement = try db.prepare("SELECT port FROM bell WHERE who = ?1 ORDER BY port LIMIT ?2");
    defer statement.finalize();
    try statement.bind_text(1, who);
    try statement.bind_int(2, @intCast(@min(out.len, ROWS_MAX)));
    var count: usize = 0;
    while (try statement.step()) : (count += 1) {
        out[count] = std.math.cast(u16, statement.column_int(0)) orelse return error.BadRow;
    }
    return out[0..count];
}

/// Whether `pid` holds the only bell rows of `who`. The rows of processes that are gone (a
/// host that crashed or was killed) are deleted first: they do not count as another holder.
pub fn bell_alone(db: Db, who: []const u8, pid: i64, liveness: Liveness) Error!bool {
    _ = try bell_prune(db, liveness);
    var statement = try db.prepare("SELECT count(*) FROM bell WHERE who = ?1 AND pid != ?2");
    defer statement.finalize();
    try statement.bind_text(1, who);
    try statement.bind_int(2, pid);
    if (!try statement.step()) return error.BadRow;
    return statement.column_int(0) == 0;
}

/// Answers whether a process id is alive (the seam lets tests decide).
pub const Liveness = struct {
    context: *const anyopaque,
    alive_fn: *const fn (context: *const anyopaque, pid: i64) bool,

    pub fn alive(liveness: Liveness, pid: i64) bool {
        return liveness.alive_fn(liveness.context, pid);
    }
};

/// Deletes the bell rows of processes that are gone; returns how many.
pub fn bell_prune(db: Db, liveness: Liveness) Error!u32 {
    var dead: [ROWS_MAX]u16 = undefined;
    var count: u32 = 0;
    {
        var statement = try db.prepare("SELECT port, pid FROM bell LIMIT ?1");
        defer statement.finalize();
        try statement.bind_int(1, ROWS_MAX);
        while (try statement.step()) {
            if (liveness.alive(statement.column_int(1))) continue;
            dead[count] = std.math.cast(u16, statement.column_int(0)) orelse continue;
            count += 1;
        }
    }
    for (dead[0..count]) |port| try bell_drop(db, port);
    return count;
}

// ---- mail routing ----------------------------------------------------------------------
// A forwarded call keeps its routing in kv: `fwd:<new id>` names the original call, who
// forwarded it and its origin; `route:<call id>` says where the call went (a forward or an
// oracle). Only these functions read or write the two key forms.

pub const Forward = struct {
    /// The call the forward answers in the end.
    original: i64,
    by: []const u8,
    origin: []const u8,
};

pub const Route = union(enum) {
    forward: i64,
    oracle: []const u8,
};

const ROUTE_KEY_BYTES = 32;

fn kv_put(db: Db, key: []const u8, value: []const u8) Error!void {
    var statement = try db.prepare("INSERT OR REPLACE INTO kv (key, value) VALUES (?1, ?2)");
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_text(2, value);
    _ = try statement.step();
}

/// The value of `key` copied into `buffer` (cut at its size); null when there is none.
fn kv_get(db: Db, buffer: []u8, key: []const u8) Error!?[]const u8 {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return null;
    const value = statement.column_text(0);
    const n = @min(value.len, buffer.len);
    @memcpy(buffer[0..n], value[0..n]);
    return buffer[0..n];
}

// ---- request ids ----------------------------------------------------------------------

/// The longest request id. A request id names one effect of one caller (docs/subagents.md,
/// decision 11): a repeat with the same id finds the first effect and adds nothing.
pub const REQUEST_ID_BYTES_MAX: u32 = 128;
/// The longest first result that a request id keeps.
pub const REQUEST_RESULT_BYTES_MAX: u32 = 65536;
/// The longest kv key of a request id: the owner, the id and the target.
const REQUEST_KEY_BYTES_MAX = 1024;

/// A request id has 1 to 128 bytes and no space or control byte: its kv key joins its
/// parts with tabs.
pub fn request_id_valid(id: []const u8) bool {
    if (id.len == 0 or id.len > REQUEST_ID_BYTES_MAX) return false;
    for (id) |byte| if (byte <= ' ' or byte == 127) return false;
    return true;
}

/// The kv key of request `id` of `owner` for `target` ("" when the effect has one target).
/// A key past its limit is a `Constraint` error.
fn request_key(
    buffer: *[REQUEST_KEY_BYTES_MAX]u8,
    owner: []const u8,
    id: []const u8,
    target: []const u8,
) Error![]const u8 {
    std.debug.assert(request_id_valid(id));
    return std.mem.print(buffer, "request:{s}\t{s}\t{s}", .{ owner, id, target }) catch
        error.Constraint;
}

/// The first result kept for request `id` of `owner`, owned by `gpa`; null: none yet.
pub fn request_result_get(
    db: Db,
    gpa: std.mem.Allocator,
    owner: []const u8,
    id: []const u8,
) Error!?[]u8 {
    var buffer: [REQUEST_KEY_BYTES_MAX]u8 = undefined;
    const key = try request_key(&buffer, owner, id, "");
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, key);
    if (!try statement.step()) return null;
    return try gpa.dupe(u8, statement.column_text(0));
}

/// Keeps `result` as the first result of request `id` of `owner`; a kept result stays.
pub fn request_result_put(
    db: Db,
    owner: []const u8,
    id: []const u8,
    result: []const u8,
) Error!void {
    if (result.len > REQUEST_RESULT_BYTES_MAX) return error.Constraint;
    var buffer: [REQUEST_KEY_BYTES_MAX]u8 = undefined;
    const key = try request_key(&buffer, owner, id, "");
    var statement = try db.prepare("INSERT OR IGNORE INTO kv (key, value) VALUES (?1, ?2)");
    defer statement.finalize();
    try statement.bind_text(1, key);
    try statement.bind_text(2, result);
    _ = try statement.step();
}

pub const MailOnce = struct {
    id: i64,
    /// False: a repeat of the request; the mail of the first call is `id`.
    first: bool,
};

/// `mail_send` under request id `id` of the sender, one key per recipient: the first call
/// sends, a repeat finds the mail of the first call and sends nothing. The mail and its key
/// commit together, so a crash leaves both or neither.
pub fn mail_send_once(db: Db, mail: Mail, id: []const u8, now_ms: i64) Error!MailOnce {
    var buffer: [REQUEST_KEY_BYTES_MAX]u8 = undefined;
    const key = try request_key(&buffer, mail.sender, id, mail.recipient);
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var found = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer found.finalize();
    try found.bind_text(1, key);
    if (try found.step()) {
        const first_id = std.fmt.parseInt(i64, found.column_text(0), 10) catch
            return error.BadRow;
        try db.commit();
        committed = true;
        return .{ .id = first_id, .first = false };
    }
    const sent = try mail_send(db, mail, now_ms);
    var number: [24]u8 = undefined;
    try kv_put(db, key, std.mem.print(&number, "{d}", .{sent}) catch unreachable);
    try db.commit();
    committed = true;
    return .{ .id = sent, .first = true };
}

/// The row of run `id` in `gpa`; null: no such run.
pub fn run_get(db: Db, gpa: std.mem.Allocator, id: []const u8) Error!?Run {
    var statement = try db.prepare("SELECT data FROM run WHERE id = ?1");
    defer statement.finalize();
    try statement.bind_text(1, id);
    if (!try statement.step()) return null;
    return try Run.decode(gpa, statement.column_text(0));
}

pub fn forward_put(db: Db, id: i64, forward: Forward) Error!void {
    var key: [ROUTE_KEY_BYTES]u8 = undefined;
    var value: [512]u8 = undefined;
    const text = std.mem.print(
        &value,
        "{d}\t{s}\t{s}",
        .{ forward.original, forward.by, forward.origin },
    ) catch return error.Constraint;
    try kv_put(db, std.mem.print(&key, "fwd:{d}", .{id}) catch unreachable, text);
}

/// The forward of mail `id`; its strings live in `buffer`.
pub fn forward_get(db: Db, buffer: []u8, id: i64) Error!?Forward {
    var key: [ROUTE_KEY_BYTES]u8 = undefined;
    const value = (try kv_get(
        db,
        buffer,
        std.mem.print(&key, "fwd:{d}", .{id}) catch unreachable,
    )) orelse return null;
    var fields = std.mem.splitScalar(u8, value, '\t');
    const original = std.fmt.parseInt(
        i64,
        fields.next() orelse return error.BadRow,
        10,
    ) catch return error.BadRow;
    const by = fields.next() orelse return error.BadRow;
    const origin = fields.next() orelse return error.BadRow;
    return .{ .original = original, .by = by, .origin = origin };
}

pub fn route_put(db: Db, id: i64, route: Route) Error!void {
    var key: [ROUTE_KEY_BYTES]u8 = undefined;
    var value: [256]u8 = undefined;
    const text = switch (route) {
        .forward => |to| std.mem.print(&value, "forward:{d}", .{to}) catch unreachable,
        .oracle => |name| std.mem.print(
            &value,
            "oracle:{s}",
            .{name},
        ) catch return error.Constraint,
    };
    try kv_put(db, std.mem.print(&key, "route:{d}", .{id}) catch unreachable, text);
}

/// Where call `id` went; an oracle name lives in `buffer`.
pub fn route_get(db: Db, buffer: []u8, id: i64) Error!?Route {
    var key: [ROUTE_KEY_BYTES]u8 = undefined;
    const value = (try kv_get(
        db,
        buffer,
        std.mem.print(&key, "route:{d}", .{id}) catch unreachable,
    )) orelse return null;
    const colon = std.mem.findScalar(u8, value, ':') orelse return error.BadRow;
    const RouteKind = std.meta.Tag(Route);
    const kind = std.meta.stringToEnum(RouteKind, value[0..colon]) orelse return error.BadRow;
    return switch (kind) {
        .forward => .{ .forward = std.fmt.parseInt(
            i64,
            value[colon + 1 ..],
            10,
        ) catch return error.BadRow },
        .oracle => .{ .oracle = value[colon + 1 ..] },
    };
}

// ---- oracle routing --------------------------------------------------------------------
// `oracle_handler:<recipient>` names the oracle that answers the recipient's calls now; a
// call the oracle took has `route:<id>` = `oracle:<oracle>`. They are rows, so a restart of
// any process keeps the cycle.

const HANDLER_KEY_BYTES = 160;
const ORACLE_ROUTE_BYTES = 160;

/// The rows of `mail` that are calls to `?1` that nobody answered and no handler took.
const CALL_WAITS =
    "recipient = ?1 AND call = 1 AND reply_to = 0 AND " ++ CALL_UNROUTED_OPEN;

/// The calls of the recipient routed to an oracle (`?2`: the route value, or `oracle:%`) and
/// still unanswered.
const ROUTED_OPEN =
    \\FROM kv JOIN mail m ON m.id = CAST(substr(kv.key, 7) AS INTEGER)
    \\ WHERE kv.key LIKE 'route:%' AND kv.value LIKE ?2 AND m.recipient = ?1
    \\ AND NOT EXISTS (SELECT 1 FROM mail r WHERE r.reply_to = m.id)
;

pub const Waiting = struct {
    /// The waiting calls, at most the size of the caller's buffer, in id order.
    ids: []i64,
    /// Wall ms of the oldest one; 0 when none waits.
    oldest_at_ms: i64,
};

/// The calls to `recipient` that wait for an answer and for a handler.
pub fn calls_waiting(db: Db, recipient: []const u8, ids: []i64) Error!Waiting {
    var statement = try db.prepare("SELECT id, at FROM mail WHERE " ++ CALL_WAITS ++
        " ORDER BY id LIMIT ?2");
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    try statement.bind_int(2, @intCast(@min(ids.len, ROWS_MAX)));
    var count: usize = 0;
    var oldest: i64 = 0;
    while (try statement.step()) : (count += 1) {
        ids[count] = statement.column_int(0);
        const at = statement.column_int(1);
        if (count == 0 or at < oldest) oldest = at;
    }
    return .{ .ids = ids[0..count], .oldest_at_ms = oldest };
}

/// An unanswered call to a recipient: its sender and its mail id.
pub const OpenCall = struct { sender: []const u8, id: i64 };

/// The oldest unanswered call of each sender to `recipient`, at most ROWS_MAX senders. The
/// senders live in `arena`.
pub fn calls_open(db: Db, arena: std.mem.Allocator, recipient: []const u8) Error![]OpenCall {
    var statement = try db.prepare(
        \\SELECT sender, MIN(id) FROM mail WHERE recipient = ?1 AND call = 1 AND reply_to = 0
        \\ AND failed = '' AND NOT EXISTS (SELECT 1 FROM mail r WHERE r.reply_to = mail.id)
        \\ GROUP BY sender ORDER BY sender LIMIT ?2
    );
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    try statement.bind_int(2, ROWS_MAX);
    var out: std.ArrayList(OpenCall) = .empty;
    while (try statement.step()) {
        try out.append(arena, .{
            .sender = try arena.dupe(u8, statement.column_text(0)),
            .id = statement.column_int(1),
        });
    }
    return out.items;
}

fn handler_key(buffer: []u8, recipient: []const u8) Error![]const u8 {
    return std.mem.print(buffer, "oracle_handler:{s}", .{recipient}) catch error.Constraint;
}

/// The oracle that answers the calls of `recipient` now, copied into `buffer`; null: none.
pub fn oracle_handler(db: Db, buffer: []u8, recipient: []const u8) Error!?[]const u8 {
    var key: [HANDLER_KEY_BYTES]u8 = undefined;
    return kv_get(db, buffer, try handler_key(&key, recipient));
}

/// Makes `oracle` the handler of the calls of `recipient` ("": none, the calls are main's
/// again). The unanswered calls that an earlier oracle took go back to the recipient: no
/// route, unread. With `previous` set, only that handler may be replaced: a retiring oracle
/// cannot end its replacement. Returns the count of calls routed back; null: refused.
pub fn oracle_set(
    db: Db,
    recipient: []const u8,
    oracle: []const u8,
    previous: []const u8,
) Error!?u32 {
    var key_buffer: [HANDLER_KEY_BYTES]u8 = undefined;
    const key = try handler_key(&key_buffer, recipient);
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var active_buffer: [ORACLE_ROUTE_BYTES]u8 = undefined;
    const active = (try kv_get(db, &active_buffer, key)) orelse "";
    if (previous.len > 0 and !std.mem.eql(u8, active, previous)) return null;
    var back: u32 = 0;
    if (!std.mem.eql(u8, active, oracle)) {
        var ids: [ROWS_MAX]i64 = undefined;
        {
            var statement = try db.prepare("SELECT m.id " ++ ROUTED_OPEN ++ " LIMIT ?3");
            defer statement.finalize();
            try statement.bind_text(1, recipient);
            try statement.bind_text(2, "oracle:%");
            try statement.bind_int(3, ROWS_MAX);
            while (try statement.step()) : (back += 1) ids[back] = statement.column_int(0);
        }
        var drop = try db.prepare("DELETE FROM kv WHERE key = 'route:' || ?1");
        defer drop.finalize();
        var unread = try db.prepare("UPDATE mail SET read = 0, delivered = 0 WHERE id = ?1");
        defer unread.finalize();
        for (ids[0..back]) |id| {
            try drop.bind_int(1, id);
            _ = try drop.step();
            drop.reset();
            try unread.bind_int(1, id);
            _ = try unread.step();
            unread.reset();
        }
        if (oracle.len == 0) {
            var statement = try db.prepare("DELETE FROM kv WHERE key = ?1");
            defer statement.finalize();
            try statement.bind_text(1, key);
            _ = try statement.step();
        } else {
            try kv_put(db, key, oracle);
        }
    }
    try db.commit();
    committed = true;
    return back;
}

/// The oracle's one mail read: only the waiting calls to `recipient`, and only while
/// `oracle` is their handler. Each call taken gets its route row and is marked read in the
/// same transaction; plain mail stays for the recipient.
pub fn oracle_take(
    db: Db,
    gpa: std.mem.Allocator,
    recipient: []const u8,
    oracle: []const u8,
    limit: u32,
) Error![]Mail {
    var key_buffer: [HANDLER_KEY_BYTES]u8 = undefined;
    const key = try handler_key(&key_buffer, recipient);
    var route_buffer: [ORACLE_ROUTE_BYTES]u8 = undefined;
    const route = std.mem.print(
        &route_buffer,
        "oracle:{s}",
        .{oracle},
    ) catch return error.Constraint;
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var mails: std.ArrayList(Mail) = .empty;
    errdefer {
        for (mails.items) |*mail| mail.deinit(gpa);
        mails.deinit(gpa);
    }
    var active_buffer: [ORACLE_ROUTE_BYTES]u8 = undefined;
    const active = (try kv_get(db, &active_buffer, key)) orelse "";
    if (oracle.len > 0 and std.mem.eql(u8, active, oracle)) {
        {
            var statement = try db.prepare("SELECT " ++ MAIL_COLUMNS ++ " FROM mail WHERE " ++
                CALL_WAITS ++ ORACLE_ORDER_SQL ++ " LIMIT ?2");
            defer statement.finalize();
            try statement.bind_text(1, recipient);
            try statement.bind_int(2, @min(limit, ROWS_MAX));
            while (try statement.step()) {
                var mail = try mail_row(&statement, gpa);
                mails.append(gpa, mail) catch |err| {
                    mail.deinit(gpa);
                    return err;
                };
            }
        }
        var put = try db.prepare("INSERT INTO kv (key, value) VALUES ('route:' || ?1, ?2)");
        defer put.finalize();
        var mark = try db.prepare("UPDATE mail SET read = 1, " ++ DELIVERED_NOW ++
            " WHERE id = ?1");
        defer mark.finalize();
        for (mails.items) |*mail| {
            try put.bind_int(1, mail.id);
            try put.bind_text(2, route);
            _ = try put.step();
            put.reset();
            try mark.bind_int(1, mail.id);
            _ = try mark.step();
            mark.reset();
            mail.read = true;
            mail.delivered = true;
        }
    }
    try db.commit();
    committed = true;
    return mails.toOwnedSlice(gpa);
}

/// Sends `mail`, the reply of oracle `oracle` to call `mail.reply_to`, only while `oracle`
/// handles that call: `oracle` is the handler of the call's recipient and the call is routed
/// to it. The check and the send are one transaction, so a newer oracle cannot take the call
/// between them. Returns the mail id; null: the call is routed to another handler.
pub fn oracle_reply(db: Db, mail: Mail, oracle: []const u8, now_ms: i64) Error!?i64 {
    std.debug.assert(mail.reply_to != 0);
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    {
        var statement = try db.prepare(
            \\SELECT 1 FROM mail m
            \\ JOIN kv h ON h.key = 'oracle_handler:' || m.recipient AND h.value = ?2
            \\ JOIN kv r ON r.key = 'route:' || m.id AND r.value = 'oracle:' || ?2
            \\ WHERE m.id = ?1 AND m.call = 1
        );
        defer statement.finalize();
        try statement.bind_int(1, mail.reply_to);
        try statement.bind_text(2, oracle);
        if (!try statement.step()) return null;
    }
    const id = try mail_send(db, mail, now_ms);
    try db.commit();
    committed = true;
    return id;
}

/// The count of the calls to `recipient` that `oracle` took and nobody answered yet.
pub fn oracle_routed_open(db: Db, recipient: []const u8, oracle: []const u8) Error!u32 {
    var route_buffer: [ORACLE_ROUTE_BYTES]u8 = undefined;
    const route = std.mem.print(
        &route_buffer,
        "oracle:{s}",
        .{oracle},
    ) catch return error.Constraint;
    var statement = try db.prepare("SELECT count(*) " ++ ROUTED_OPEN);
    defer statement.finalize();
    try statement.bind_text(1, recipient);
    try statement.bind_text(2, route);
    _ = try statement.step();
    return @intCast(statement.column_int(0));
}

// ---- run links -------------------------------------------------------------------------

/// `link`: an abnormal end of one cancels the other. `monitor`: `a` watches `b` and gets a
/// `[ymir down]` mail when `b` ends.
pub const LinkKind = enum { link, monitor };

pub fn link_add(db: Db, a: []const u8, b: []const u8, kind: LinkKind) Error!void {
    var statement = try db.prepare("INSERT OR IGNORE INTO link (a, b, kind) VALUES (?1, ?2, ?3)");
    defer statement.finalize();
    try statement.bind_text(1, a);
    try statement.bind_text(2, b);
    try statement.bind_text(3, @tagName(kind));
    _ = try statement.step();
}

/// The runs that monitor `id`, at most `ROWS_MAX`. Owned by `gpa`.
pub fn monitors_of(db: Db, gpa: std.mem.Allocator, id: []const u8) Error![][]u8 {
    var statement = try db.prepare(
        "SELECT a FROM link WHERE b = ?1 AND kind = 'monitor' ORDER BY a LIMIT ?2",
    );
    defer statement.finalize();
    try statement.bind_text(1, id);
    try statement.bind_int(2, ROWS_MAX);
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |item| gpa.free(item);
        out.deinit(gpa);
    }
    while (try statement.step()) {
        const copy = try gpa.dupe(u8, statement.column_text(0));
        out.append(gpa, copy) catch |err| {
            gpa.free(copy);
            return err;
        };
    }
    return out.toOwnedSlice(gpa);
}

// ---- claims ----------------------------------------------------------------------------

/// The kv key of the claims (bus.zig): one JSON text of the holds and the wants.
pub const KEY_BUS = "bus";
pub const CLAIM_PATHS_MAX = Bus.CLAIMS_MAX;

/// Relative claims share one spelling with the scheduler's path claims.
pub fn claim_pattern(
    arena: std.mem.Allocator,
    cwd: []const u8,
    path: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (std.fs.path.isAbsolute(path) or cwd.len == 0) return path;
    var rest = path;
    for (0..@divFloor(path.len, 2)) |_| {
        rest = std.mem.cutPrefix(u8, rest, "./") orelse break;
    }
    return arena.print("{s}/{s}", .{ std.mem.trimEnd(u8, cwd, "/"), rest });
}

/// The holder uses the session's orchestrator id. The process identity lets a later host
/// release a dead runner's holds without confusing it with a new process of the same pid.
pub const StandaloneClaimant = struct { holder: []const u8, process: lifeline.Ident };
const KEY_STANDALONE_CLAIMANT = "standalone_claimant";
const CLAIMANT_BYTES_MAX = 512;

fn encode_claimant(claimant: StandaloneClaimant, buffer: []u8) Error![]const u8 {
    var ident: [lifeline.IDENT_BYTES_MAX]u8 = undefined;
    return std.mem.print(buffer, "{s}\t{s}", .{
        claimant.process.write(&ident), claimant.holder,
    }) catch error.Constraint;
}

pub const StandaloneClaimError = Error || Bus.ClaimError || error{SchedulerStateUnknown};

/// The empty-state check and the holds use one write transaction. No scheduler (or other
/// direct runner) can write state between the check and the grant.
pub fn claim_standalone(
    db: Db,
    arena: std.mem.Allocator,
    claimant: StandaloneClaimant,
    patterns: []const []const u8,
    priority: i64,
    now_ms: i64,
) StandaloneClaimError!void {
    if (patterns.len > CLAIM_PATHS_MAX) return error.TooManyClaims;
    var owner_buffer: [CLAIMANT_BYTES_MAX]u8 = undefined;
    const owner = try encode_claimant(claimant, &owner_buffer);
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    try check_standalone_claim(db, owner, claimant);
    var bus = try bus_load(db, arena);
    if (bus.wants.items.len != 0) return error.SchedulerStateUnknown;
    if (bus.holds.items.len > CLAIM_PATHS_MAX) return error.SchedulerStateUnknown;
    for (bus.holds.items) |hold| {
        if (!std.mem.eql(u8, hold.who, claimant.holder)) return error.SchedulerStateUnknown;
    }
    for (patterns) |pattern| {
        const result = try bus.claim(claimant.holder, pattern, priority, now_ms);
        std.debug.assert(result.granted);
    }
    try kv_put(db, KEY_STANDALONE_CLAIMANT, owner);
    try bus_save(db, &bus, now_ms);
    try db.commit();
    committed = true;
}

fn check_standalone_claim(
    db: Db,
    owner: []const u8,
    claimant: StandaloneClaimant,
) StandaloneClaimError!void {
    var statement = try db.prepare(
        "SELECT NOT (EXISTS(SELECT 1 FROM bell WHERE who != ?4 OR pid != ?5) " ++
            "OR EXISTS(SELECT 1 FROM request) OR EXISTS(SELECT 1 FROM run) " ++
            "OR EXISTS(SELECT 1 FROM kv WHERE key = ?1 AND value != ?2) " ++
            "OR (EXISTS(SELECT 1 FROM kv WHERE key = ?3) " ++
            "AND NOT EXISTS(SELECT 1 FROM kv WHERE key = ?1)))",
    );
    defer statement.finalize();
    try statement.bind_text(1, KEY_STANDALONE_CLAIMANT);
    try statement.bind_text(2, owner);
    try statement.bind_text(3, KEY_BUS);
    try statement.bind_text(4, claimant.holder);
    try statement.bind_int(5, claimant.process.pid);
    if (!try statement.step()) return error.BadRow;
    if (statement.column_int(0) != 1) return error.SchedulerStateUnknown;
}

/// Releases a standalone runner's claims after the agent has stopped. A failed grant or
/// an old process cannot release another process's holds.
pub fn claim_standalone_release(
    db: Db,
    arena: std.mem.Allocator,
    claimant: StandaloneClaimant,
    now_ms: i64,
) Error![]const Bus.Note {
    var buffer: [CLAIMANT_BYTES_MAX]u8 = undefined;
    return release_standalone(db, arena, try encode_claimant(claimant, &buffer), now_ms);
}

/// The host checks for a runner that died before it could release its claims.
pub fn claim_standalone_reap(
    db: Db,
    arena: std.mem.Allocator,
    io: std.Io,
    now_ms: i64,
) Error![]const Bus.Note {
    var buffer: [CLAIMANT_BYTES_MAX]u8 = undefined;
    const owner = try kv_get(db, &buffer, KEY_STANDALONE_CLAIMANT) orelse return &.{};
    const parts = std.mem.cutScalar(u8, owner, '\t') orelse return error.BadRow;
    const process = lifeline.parse(parts[0]) orelse return error.BadRow;
    if (!standalone_process_gone(io, process)) return &.{};
    return release_standalone(db, arena, owner, now_ms);
}

fn standalone_process_gone(io: std.Io, process: lifeline.Ident) bool {
    if (builtin.os.tag != .macos and builtin.os.tag != .linux) return false;
    if (lifeline.identify(io, process.pid)) |current| return current.start != process.start;
    // An inaccessible process is not a dead process.
    return std.c.errno(std.c.kill(process.pid, @fromBackingInt(0))) == .SRCH;
}

fn release_standalone(
    db: Db,
    arena: std.mem.Allocator,
    owner: []const u8,
    now_ms: i64,
) Error![]const Bus.Note {
    var buffer: [CLAIMANT_BYTES_MAX]u8 = undefined;
    const observed = try kv_get(db, &buffer, KEY_STANDALONE_CLAIMANT) orelse return &.{};
    if (!std.mem.eql(u8, owner, observed)) return &.{};
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    const current = try kv_get(db, &buffer, KEY_STANDALONE_CLAIMANT) orelse return &.{};
    if (!std.mem.eql(u8, owner, current)) return &.{};
    const parts = std.mem.cutScalar(u8, owner, '\t') orelse return error.BadRow;
    var bus = try bus_load(db, arena);
    _ = try bus.release(parts[1], "", now_ms);
    try bus_save(db, &bus, now_ms);
    var statement = try db.prepare("DELETE FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, KEY_STANDALONE_CLAIMANT);
    _ = try statement.step();
    try db.commit();
    committed = true;
    return bus.notes.items;
}

/// The claims in `arena`; an empty bus when kv has none.
pub fn bus_load(db: Db, arena: std.mem.Allocator) Error!Bus {
    var statement = try db.prepare("SELECT value FROM kv WHERE key = ?1");
    defer statement.finalize();
    try statement.bind_text(1, KEY_BUS);
    const text = if (try statement.step()) try arena.dupe(u8, statement.column_text(0)) else "";
    return Bus.decode(arena, text);
}

/// Saves the claims and sends the notes of the change as mail from ymir. The caller rings
/// the recipients after the commit.
fn bus_save(db: Db, bus: *Bus, now_ms: i64) Error!void {
    try kv_put(db, KEY_BUS, try bus.encode());
    for (bus.notes.items) |note| {
        _ = try mail_send(db, .{
            .event_kind = if (note.urgent) .urgent else .notice,
            .priority = if (note.urgent) .interrupt else .normal,
            .sender = SENDER_YMIR,
            .recipient = note.to,
            .text = note.text,
            .urgent = note.urgent,
        }, now_ms);
    }
}

/// `who` claims `pattern` (bus.zig `claim`) in one transaction. The texts of the result live
/// in `arena`.
pub fn claim_take(
    db: Db,
    arena: std.mem.Allocator,
    who: []const u8,
    pattern: []const u8,
    priority: i64,
    now_ms: i64,
) (Error || Bus.ClaimError)!Bus.ClaimResult {
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var bus = try bus_load(db, arena);
    const result = try bus.claim(who, pattern, priority, now_ms);
    try bus_save(db, &bus, now_ms);
    try db.commit();
    committed = true;
    return result;
}

pub const Released = struct {
    /// The holds let go.
    count: u32,
    /// The notes sent as mail: the caller rings their recipients.
    notes: []const Bus.Note,
};

/// `who` lets `pattern` go ("": every claim of `who`, as when its run ended) in one
/// transaction; the queue is granted again.
pub fn claim_release(
    db: Db,
    arena: std.mem.Allocator,
    who: []const u8,
    pattern: []const u8,
    now_ms: i64,
) Error!Released {
    try db.begin_immediate();
    var committed = false;
    defer if (!committed) db.rollback();
    var bus = try bus_load(db, arena);
    const count = try bus.release(who, pattern, now_ms);
    try bus_save(db, &bus, now_ms);
    try db.commit();
    committed = true;
    return .{ .count = count, .notes = bus.notes.items };
}

const testing = std.testing;

pub const TestDb = struct {
    tmp: testing.TmpDir,
    db: Db,

    pub fn init() !TestDb {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [256]u8 = undefined;
        var refusal: store.Refusal = .{};
        const db = try store.open(.project, try path_of(&buffer, &tmp), .read_write, &refusal);
        return .{ .tmp = tmp, .db = db };
    }

    /// Closes the file and opens it again, as a restart does.
    pub fn reopen(t: *TestDb) !void {
        t.db.close();
        var buffer: [256]u8 = undefined;
        var refusal: store.Refusal = .{};
        t.db = try store.open(.project, try path_of(&buffer, &t.tmp), .read_write, &refusal);
    }

    fn path_of(buffer: []u8, tmp: *const testing.TmpDir) ![:0]const u8 {
        return std.mem.printSentinel(buffer, ".zig-cache/tmp/{s}/project.db", .{&tmp.sub_path}, 0);
    }

    pub fn deinit(t: *TestDb) void {
        t.db.close();
        t.tmp.cleanup();
    }
};

// reference: src/project_db/schema.odin:83-89,132-140 (app-created mail and version)
test "project sharing: app version 6 delivers legacy and typed mail" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buffer: [256]u8 = undefined;
    const path = try TestDb.path_of(&buffer, &tmp);
    const legacy_sql = "INSERT INTO mail(at, sender, recipient, text, urgent) " ++
        "VALUES (1, 'yw_a', 'yw_b', 'from the app', 1)";
    {
        var app = try Db.open(path, .read_write_create);
        defer app.close();
        try app.exec(
            \\CREATE TABLE mail (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
            \\ sender TEXT NOT NULL, recipient TEXT NOT NULL, text TEXT NOT NULL,
            \\ urgent INTEGER NOT NULL DEFAULT 0, call INTEGER NOT NULL DEFAULT 0,
            \\ reply_to INTEGER NOT NULL DEFAULT 0, read INTEGER NOT NULL DEFAULT 0,
            \\ hops INTEGER NOT NULL DEFAULT 0, chain TEXT NOT NULL DEFAULT '');
            \\CREATE INDEX mail_to ON mail (recipient, read);
            \\CREATE INDEX mail_reply ON mail (reply_to);
            \\ALTER TABLE mail ADD COLUMN delivered INTEGER NOT NULL DEFAULT 0;
            \\ALTER TABLE mail ADD COLUMN failed TEXT NOT NULL DEFAULT '';
            \\CREATE INDEX mail_sender ON mail (sender, id);
        );
        try app.set_user_version(6);
        try app.exec(legacy_sql);
    }
    var refusal: store.Refusal = .{};
    var db = try store.open(.project, path, .read_write, &refusal);
    defer db.close();
    try testing.expectEqual(6, try db.user_version());
    try db.exec(legacy_sql); // An app can still insert without the extension columns.
    _ = try mail_send(db, .{
        .event_kind = .notice,
        .sender = SENDER_YMIR,
        .recipient = "yw_b",
        .text = "typed notice",
        .notice_run = "yw_a",
    }, 2);
    const delivered = try mail_take(db, gpa, "yw_b", 3);
    defer Mail.free_all(gpa, delivered);
    try testing.expectEqual(3, delivered.len);
    for (delivered[0..2]) |mail| {
        try testing.expectEqual(MailKind.message, mail.kind());
        try testing.expectEqual(MailPriority.interrupt, mail.priority);
        try testing.expectEqualStrings("from the app", mail.text);
    }
    try testing.expectEqual(MailKind.notice, delivered[2].kind());
    try testing.expectEqualStrings("yw_a", delivered[2].notice_run orelse "");
}

// no reference test: git grep -n -E 'test_.*claim|claim.*scheduler' a0301b53d -- src
test "subagents db: only the live standalone process can keep its holds" {
    const io = testing.io;
    // skip: process identity lookup unsupported on this OS.
    const process = lifeline.self(io) orelse return error.SkipZigTest;
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var t = try TestDb.init();
    defer t.deinit();
    const live: StandaloneClaimant = .{ .holder = "sup:s_claim", .process = process };
    var dead = live;
    dead.process.start += 1;
    try claim_standalone(t.db, arena, live, &.{"/a"}, 0, 1);
    try claim_standalone(t.db, arena, live, &.{"/b"}, 0, 2);
    try testing.expectError(
        error.SchedulerStateUnknown,
        claim_standalone(t.db, arena, dead, &.{"/c"}, 0, 3),
    );
    _ = try claim_standalone_reap(t.db, arena, io, 4);
    _ = try claim_standalone_release(t.db, arena, dead, 5);
    try testing.expectEqual(2, (try bus_load(t.db, arena)).holds.items.len);

    // Emulate a dead process with a pid now used by a different process.
    var buffer: [CLAIMANT_BYTES_MAX]u8 = undefined;
    try kv_put(t.db, KEY_STANDALONE_CLAIMANT, try encode_claimant(dead, &buffer));
    try testing.expect(!(try claim_take(t.db, arena, "yw_wait", "/a", 0, 6)).granted);
    const notes = try claim_standalone_reap(t.db, arena, io, 7);
    try testing.expectEqual(1, notes.len);
    try testing.expectEqualStrings("yw_wait", notes[0].to);
    const bus = try bus_load(t.db, arena);
    try testing.expectEqual(1, bus.holds.items.len);
    try testing.expectEqualStrings("yw_wait", bus.holds.items[0].who);
    try testing.expectEqual(0, bus.wants.items.len);
    try testing.expectEqual(null, try kv_get(t.db, &buffer, KEY_STANDALONE_CLAIMANT));
}

// no reference test: git grep -n 'MailKind\|child_end' a0301b53d -- src/subagent_host
test "orchestrator stall A1: mail kind round trips and unknown kind is rejected" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    const id = try mail_send(t.db, .{
        .event_kind = .urgent,
        .priority = .interrupt,
        .sender = "yw_a",
        .recipient = "yw_b",
        .text = "[ymir finding] text does not set the kind",
        .urgent = true,
    }, 1);
    {
        var row = try t.db.prepare("SELECT kind FROM mail WHERE id = ?1");
        defer row.finalize();
        try row.bind_int(1, id);
        try testing.expect(try row.step());
        try testing.expectEqualStrings("urgent", row.column_text(0));
    }
    var typed = (try mail_get(t.db, gpa, id)) orelse return error.TestUnexpectedResult;
    defer typed.deinit(gpa);
    try testing.expectEqual(MailKind.urgent, typed.kind());
    try t.db.exec("UPDATE mail SET kind = 'future_kind'");
    try testing.expectError(error.BadRow, mail_get(t.db, gpa, id));
}

// no reference test: git grep -inE 'routing.*kv|route_get' a0301b53d -- '*_test.odin'
test "subagents db: routing lives in kv behind a typed API" {
    var t = try TestDb.init();
    defer t.deinit();
    var buffer: [256]u8 = undefined;
    try testing.expectEqual(@as(?Forward, null), try forward_get(t.db, &buffer, 5));
    try forward_put(t.db, 9, .{ .original = 5, .by = "yw_b", .origin = "writer" });
    const forward = (try forward_get(t.db, &buffer, 9)).?;
    try testing.expectEqual(@as(i64, 5), forward.original);
    try testing.expectEqualStrings("yw_b", forward.by);
    try testing.expectEqualStrings("writer", forward.origin);
    try route_put(t.db, 5, .{ .forward = 9 });
    try testing.expectEqual(@as(i64, 9), (try route_get(t.db, &buffer, 5)).?.forward);
    try route_put(t.db, 5, .{ .oracle = "yw_o" });
    try testing.expectEqualStrings("yw_o", (try route_get(t.db, &buffer, 5)).?.oracle);
    // The keys are the kv forms other readers know.
    var statement = try t.db.prepare("SELECT key, value FROM kv ORDER BY key");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("fwd:9", statement.column_text(0));
    try testing.expectEqualStrings("5\tyw_b\twriter", statement.column_text(1));
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("route:5", statement.column_text(0));
    try testing.expectEqualStrings("oracle:yw_o", statement.column_text(1));
}

test "subagents db: a run row survives a reopen and loads live runs only" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    var a: Run = .{ .created_ms = 1 };
    defer a.deinit(gpa);
    try a.set(gpa, "id", "yw_a");
    try a.set(gpa, "parent", "sup:s1");
    a.state = .sleeping;
    a.wait_kind = .reply;
    try run_put(t.db, gpa, &a, "s1", "full answer");
    var b: Run = .{ .created_ms = 2 };
    defer b.deinit(gpa);
    try b.set(gpa, "id", "yw_b");
    b.state = .done;
    try run_put(t.db, gpa, &b, "", null);
    a.state = .running;
    try run_put(t.db, gpa, &a, "s1", null);
    const live = try run_load(t.db, gpa, true);
    defer {
        for (live) |*run| run.deinit(gpa);
        gpa.free(live);
    }
    try testing.expectEqual(@as(usize, 1), live.len);
    try testing.expectEqual(run_module.State.running, live[0].state);
    const answer = (try run_answer(t.db, gpa, "yw_a")).?;
    defer gpa.free(answer);
    try testing.expectEqualStrings("full answer", answer);
    const all = try run_load(t.db, gpa, false);
    defer {
        for (all) |*run| run.deinit(gpa);
        gpa.free(all);
    }
    try testing.expectEqual(@as(usize, 2), all.len);
    // The orchestrator is the root session's id, not the parent's mail name.
    var statement = try t.db.prepare("SELECT session FROM run WHERE id = 'yw_a'");
    defer statement.finalize();
    try testing.expect(try statement.step());
    try testing.expectEqualStrings("s1", statement.column_text(0));
}

test "subagents db: a run row longer than the stack buffer is written whole" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    var run: Run = .{ .created_ms = 1 };
    defer run.deinit(gpa);
    try run.set(gpa, "id", "yw_long");
    const long = try gpa.alloc(u8, RUN_DATA_STACK_BYTES + 100);
    defer gpa.free(long);
    @memset(long, 'x');
    try run.set(gpa, "error", long);
    try run_put(t.db, gpa, &run, "", null);
    const all = try run_load(t.db, gpa, false);
    defer {
        for (all) |*loaded| loaded.deinit(gpa);
        gpa.free(all);
    }
    try testing.expectEqual(@as(usize, 1), all.len);
    try testing.expectEqualStrings(long, all[0].@"error");
}

// reference: src/subagent_host/mail_state_test.odin:22
test "subagents db: mail is taken once, urgent first; a delivered call is not answered" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    _ = try mail_send(t.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_b",
        .text = "one",
    }, 10);
    _ = try mail_send(
        t.db,
        .{
            .event_kind = .urgent,
            .priority = .interrupt,
            .sender = "yw_a",
            .recipient = "yw_b",
            .text = "two",
            .urgent = true,
        },
        11,
    );
    const call = try mail_send(
        t.db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_a",
            .recipient = "yw_b",
            .text = "why?",
            .call = true,
        },
        12,
    );
    const taken = try mail_take(t.db, gpa, "yw_b", 10);
    defer Mail.free_all(gpa, taken);
    try testing.expectEqual(@as(usize, 3), taken.len);
    try testing.expectEqualStrings("two", taken[0].text);
    try testing.expectEqualStrings("one", taken[1].text);
    try testing.expectEqual(MailKind.call, taken[2].kind());
    try testing.expect(taken[2].delivered);
    const again = try mail_take(t.db, gpa, "yw_b", 10);
    defer Mail.free_all(gpa, again);
    try testing.expectEqual(@as(usize, 0), again.len);
    try testing.expectEqual(@as(?Mail, null), try mail_reply_take(t.db, gpa, call));
    _ = try mail_send(
        t.db,
        .{
            .event_kind = .reply,
            .priority = .interrupt,
            .sender = "yw_b",
            .recipient = "yw_a",
            .text = "because",
            .reply_to = call,
        },
        13,
    );
    try testing.expectEqual(@as(u32, 1), try mail_unread(t.db, "yw_a"));
    const plain = try mail_take(t.db, gpa, "yw_a", 10);
    defer Mail.free_all(gpa, plain);
    try testing.expectEqual(@as(usize, 0), plain.len);
    var reply = (try mail_reply_take(t.db, gpa, call)).?;
    defer reply.deinit(gpa);
    try testing.expectEqualStrings("because", reply.text);
    try testing.expectEqual(MailKind.reply, reply.kind());
    try testing.expectError(error.Constraint, mail_send(
        t.db,
        .{
            .event_kind = .message,
            .sender = "a",
            .recipient = "b",
            .text = "x",
            .hops = HOPS_MAX + 1,
        },
        14,
    ));
}

fn alive_odd(_: *const anyopaque, pid: i64) bool {
    return @mod(pid, 2) == 1;
}

// no reference test: git grep -niE 'saved wait|typed.*wait' a0301b53d -- '*_test.odin'
test "typed subagent wait: delivery promotes an unrelated end to first class" {
    const gpa = std.testing.allocator;
    var refusal: store.Refusal = undefined;
    var db = try store.open(.project, ":memory:", .read_write, &refusal);
    defer db.close();
    const plain = try mail_send(db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = "yw_p",
    }, 1);
    const ended = try mail_send(db, .{
        .event_kind = .child_end,
        .sender = SENDER_YMIR,
        .recipient = "yw_p",
        .child_end = .{ .run = "yw_b", .status = .pass, .exit = 0 },
    }, 2);
    const inbox = try mail_take_ordered(db, gpa, "yw_p", 2, .{
        .targets_json = "{\"targets\":[\"yw_c\"]}",
    });
    defer Mail.free_all(gpa, inbox);
    try std.testing.expectEqual(2, inbox.len);
    try std.testing.expectEqual(ended, inbox[0].id);
    try std.testing.expectEqual(plain, inbox[1].id);
    try std.testing.expectEqual(.normal, inbox[0].priority);
}

// no reference test: git grep -ni 'fingerprint' a0301b53d -- '*_test.odin'.
// reference: src/subagent_host/mail_state_test.odin:169-179 (non-urgent decision wakes the wait)
test "legacy project mail: a non-urgent app decision interrupts a wait" {
    var fixture = try TestDb.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const body = "[ymir decision] The user chose plan B";
    try fixture.db.exec("INSERT INTO mail (at, sender, recipient, text, urgent) " ++
        "VALUES (1, 'peer', 'sup1', '" ++ body ++ "', 0)");
    var previous: ?MailFingerprint = null;
    const ready = (try wait_interrupt(fixture.db, memory.allocator(), .{
        .recipient = "sup1",
        .targets_json = "{\"targets\":[]}",
    }, &previous)) orelse return error.NoInterrupt;
    try testing.expectEqual(MailKind.decision, ready.row.kind());
    try testing.expectEqual(MailPriority.interrupt, ready.row.priority);
    try testing.expect(!ready.row.urgent);
    try testing.expectEqualStrings(body, ready.row.text);
}

test "typed subagent wait: unchanged pending IDs skip the second mail pass" {
    var fixture = try TestDb.init();
    defer fixture.deinit();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const inbox: WaitInbox = .{ .recipient = "yw_p", .targets_json = "{\"targets\":[]}" };
    const id = try mail_send(fixture.db, .{
        .event_kind = .message,
        .sender = "yw_other",
        .recipient = inbox.recipient,
    }, 1);
    var previous: ?MailFingerprint = null;
    try testing.expect((try wait_interrupt(fixture.db, arena, inbox, &previous)) == null);
    try testing.expectEqual(1, (previous orelse return error.NoFingerprint).count);
    // Only the test changes a stored class. A second mail pass would now see this interrupt.
    {
        var promote = try fixture.db.prepare("UPDATE mail SET priority = 'interrupt' WHERE id=?1");
        defer promote.finalize();
        try promote.bind_int(1, id);
        _ = try promote.step();
    }
    try testing.expect((try wait_interrupt(fixture.db, arena, inbox, &previous)) == null);
    _ = try mail_send(fixture.db, .{
        .event_kind = .message,
        .sender = "yw_other",
        .recipient = inbox.recipient,
    }, 2);
    const ready = (try wait_interrupt(fixture.db, arena, inbox, &previous)) orelse
        return error.NoInterrupt;
    try testing.expectEqual(id, ready.row.id);
}

const WaitSnapshotReview = struct {
    const DatabaseHandle = @FieldType(Db, "handle");
    const Trace = *const fn (c_uint, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.c) c_int;
    extern fn sqlite3_trace_v2(DatabaseHandle, c_uint, Trace, *WaitSnapshotReview) c_int;
    extern fn sqlite3_sql(?*anyopaque) ?[*:0]const u8;

    const profile: c_uint = 2;
    const recipient = "yw_parent";
    const oracle = "s_oracle";
    writer: Db,
    taken: usize = 0,
    failure: ?Error = null,

    fn completed(
        _: c_uint,
        context: ?*anyopaque,
        statement: ?*anyopaque,
        _: ?*anyopaque,
    ) callconv(.c) c_int {
        const probe: *WaitSnapshotReview = @ptrCast(@alignCast(context orelse return 0));
        const sql = std.mem.span(sqlite3_sql(statement) orelse return 0);
        if (!std.mem.startsWith(u8, sql, "SELECT id FROM mail WHERE recipient")) return 0;
        if (probe.taken > 0 or probe.failure != null) return 0;
        const gpa = testing.allocator;
        const mails = oracle_take(probe.writer, gpa, recipient, oracle, 1) catch |err| {
            probe.failure = err;
            return 0;
        };
        defer Mail.free_all(gpa, mails);
        probe.taken = mails.len;
        return 0;
    }
};

// no reference test: git grep -ni 'fingerprint' a0301b53d -- '*_test.odin'.
test "wait review: an oracle take cannot poison the fingerprint miss" {
    const Probe = WaitSnapshotReview;
    var fixture = try TestDb.init();
    defer fixture.deinit();
    var path: [256]u8 = undefined;
    var refusal: store.Refusal = .{};
    const filename = try TestDb.path_of(&path, &fixture.tmp);
    var writer = try store.open(.project, filename, .read_write, &refusal);
    defer writer.close();
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    _ = try oracle_set(writer, Probe.recipient, Probe.oracle, "");
    const id = try mail_send(writer, .{
        .call = true,
        .event_kind = .call,
        .sender = "yw_child",
        .recipient = Probe.recipient,
    }, 1);
    var probe: Probe = .{ .writer = writer };
    const inbox: WaitInbox = .{
        .recipient = Probe.recipient,
        .targets_json = "{\"targets\":[\"yw_child\"]}",
    };
    var previous: ?MailFingerprint = null;
    const trace = Probe.sqlite3_trace_v2(fixture.db.handle, Probe.profile, Probe.completed, &probe);
    try testing.expectEqual(0, trace);
    const first = try wait_interrupt(fixture.db, arena, inbox, &previous);
    const untrace = Probe.sqlite3_trace_v2(fixture.db.handle, 0, Probe.completed, &probe);
    try testing.expectEqual(0, untrace);
    try testing.expectEqual(null, probe.failure);
    try testing.expectEqual(1, probe.taken);
    const order: MailOrder = .{
        .targets_json = inbox.targets_json,
        .hold_matches = true,
        .call_id = id,
    };
    const routed = try notice_take_ordered(fixture.db, arena, Probe.recipient, 1, order);
    try testing.expectEqual(0, routed.len);
    try testing.expectEqual(1, try oracle_set(writer, Probe.recipient, "", Probe.oracle));
    const returned = (try wait_interrupt(fixture.db, arena, inbox, &previous)) orelse
        return error.ReturnedCallMissed;
    try testing.expectEqual(id, returned.row.id);
    try testing.expectEqual(id, (first orelse return error.InconsistentSnapshot).row.id);
    const end_id = try mail_send(writer, .{
        .event_kind = .child_end,
        .sender = SENDER_YMIR,
        .recipient = Probe.recipient,
        .child_end = .{ .run = "yw_child", .status = .pass, .exit = 0 },
    }, 2);
    const notice = try notice_take_ordered(fixture.db, arena, Probe.recipient, 1, order);
    try testing.expectEqual(1, notice.len);
    try testing.expectEqual(id, notice[0].id);
    const held = (try mail_get(fixture.db, arena, end_id)) orelse return error.NoEnd;
    try testing.expect(!held.read);
}

test "subagents db: bells by owner, and rows of dead processes are pruned" {
    var t = try TestDb.init();
    defer t.deinit();
    try bell_put(t.db, 5001, "yw_a", 11);
    try bell_put(t.db, 5002, "yw_a", 12);
    try bell_put(t.db, 5003, "yw_b", 13);
    var ports: [8]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{ 5001, 5002 }, try bell_ports(t.db, "yw_a", &ports));
    const liveness: Liveness = .{ .context = undefined, .alive_fn = alive_odd };
    try testing.expectEqual(@as(u32, 1), try bell_prune(t.db, liveness));
    try testing.expectEqualSlices(u16, &.{5001}, try bell_ports(t.db, "yw_a", &ports));
}

// reference: src/subagent_observe/observe_test.odin:82
// The reference decides the pin prune by scheduler_identity (src/subagent_host/scheduler.odin:144):
// a scheduler row of a process that runs no more is no other live scheduler.
test "subagents db: scheduler is alone when other bell rows of its name are gone processes" {
    var t = try TestDb.init();
    defer t.deinit();
    const liveness: Liveness = .{ .context = undefined, .alive_fn = alive_odd };
    try bell_put(t.db, 5001, "scheduler", 11);
    try testing.expect(try bell_alone(t.db, "scheduler", 11, liveness));
    // A host that was killed left its row: it is no other live scheduler.
    try bell_put(t.db, 5002, "scheduler", 12);
    try bell_put(t.db, 5004, "sup:s_1", 13);
    try testing.expect(try bell_alone(t.db, "scheduler", 11, liveness));
    var ports: [8]u16 = undefined;
    try testing.expectEqualSlices(u16, &.{5001}, try bell_ports(t.db, "scheduler", &ports));
    // Another host that runs: not alone.
    try bell_put(t.db, 5003, "scheduler", 13);
    try testing.expect(!try bell_alone(t.db, "scheduler", 11, liveness));
}

test "subagents db: claims live in kv bus; busy claim waits, holder gets mail, release grants" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var t = try TestDb.init();
    defer t.deinit();
    try testing.expect((try claim_take(t.db, arena, "yw_a", "src/", 0, 1)).granted);
    const busy = try claim_take(t.db, arena, "yw_b", "src/a.zig", 0, 2);
    try testing.expect(!busy.granted);
    try testing.expectEqualStrings("yw_a", busy.holder);
    try testing.expect((try claim_take(t.db, arena, "yw_b", "docs/", 0, 3)).granted);
    // The claims are the kv row; the claim table stays empty.
    try t.reopen();
    var bus = try bus_load(t.db, arena);
    try testing.expectEqual(@as(usize, 2), bus.holds.items.len);
    try testing.expectEqual(@as(usize, 1), bus.wants.items.len);
    var rows = try t.db.prepare("SELECT count(*) FROM claim");
    defer rows.finalize();
    try testing.expect(try rows.step());
    try testing.expectEqual(@as(i64, 0), rows.column_int(0));
    // The run of yw_a ends: its hold goes and yw_b gets the path.
    const released = try claim_release(t.db, arena, "yw_a", "", 4);
    try testing.expectEqual(@as(u32, 1), released.count);
    try testing.expectEqual(@as(usize, 1), released.notes.len);
    try testing.expectEqualStrings("yw_b", released.notes[0].to);
    bus = try bus_load(t.db, arena);
    try testing.expectEqual(@as(usize, 2), bus.holds.items.len);
    try testing.expectEqual(@as(usize, 0), bus.wants.items.len);
    // The mail from ymir: the holder heard who waits, and the waiter heard its turn (urgent).
    const mails_a = try mail_take(t.db, testing.allocator, "yw_a", 8);
    defer Mail.free_all(testing.allocator, mails_a);
    try testing.expectEqual(@as(usize, 1), mails_a.len);
    try testing.expectEqualStrings("yw_b waits for src/a.zig, which you hold: release it (claim " ++
        "release) once you are done with it.", mails_a[0].text);
    const mails_b = try mail_take(t.db, testing.allocator, "yw_b", 8);
    defer Mail.free_all(testing.allocator, mails_b);
    try testing.expectEqual(@as(usize, 1), mails_b.len);
    try testing.expect(mails_b[0].urgent);
    try testing.expectEqualStrings(SENDER_YMIR, mails_b[0].sender);
}

// reference: src/agent_core/oracle_test.odin:76
test "subagents db: oracle takes waiting calls; end routes back to main; survives restart" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    const main = "sup:s1";
    _ = try mail_send(t.db, .{
        .event_kind = .message,
        .sender = "yw_a",
        .recipient = main,
        .text = "a note",
    }, 5);
    const a = try mail_send(
        t.db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_a",
            .recipient = main,
            .text = "which db?",
            .call = true,
        },
        10,
    );
    const b = try mail_send(
        t.db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_b",
            .recipient = main,
            .text = "which port?",
            .call = true,
            .urgent = true,
        },
        20,
    );
    var ids: [8]i64 = undefined;
    const waiting = try calls_waiting(t.db, main, &ids);
    try testing.expectEqual(@as(usize, 2), waiting.ids.len);
    try testing.expectEqual(@as(i64, 10), waiting.oldest_at_ms);
    // No handler row: the oracle takes nothing.
    const none = try oracle_take(t.db, gpa, main, "o_1", 8);
    try testing.expectEqual(@as(usize, 0), none.len);
    gpa.free(none);
    try testing.expectEqual(@as(?u32, 0), try oracle_set(t.db, main, "o_1", ""));
    const taken = try oracle_take(t.db, gpa, main, "o_1", 8);
    defer Mail.free_all(gpa, taken);
    try testing.expectEqual(@as(usize, 2), taken.len);
    for (taken) |mail| try testing.expect(mail.call);
    try testing.expectEqual(b, taken[0].id);
    try testing.expectEqual(a, taken[1].id);
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("o_1", (try route_get(t.db, &buffer, a)).?.oracle);
    try testing.expectEqual(@as(usize, 0), (try calls_waiting(t.db, main, &ids)).ids.len);
    try testing.expectEqual(@as(u32, 2), try oracle_routed_open(t.db, main, "o_1"));
    // The plain mail stays main's.
    const plain = try mail_take(t.db, gpa, main, 8);
    defer Mail.free_all(gpa, plain);
    try testing.expectEqual(@as(usize, 1), plain.len);
    try testing.expectEqualStrings("a note", plain[0].text);
    _ = try mail_send(
        t.db,
        .{
            .event_kind = .reply,
            .priority = .interrupt,
            .sender = main,
            .recipient = "yw_a",
            .text = "project.db",
            .reply_to = a,
        },
        30,
    );
    try testing.expectEqual(@as(u32, 1), try oracle_routed_open(t.db, main, "o_1"));

    try t.reopen();
    try testing.expectEqualStrings("o_1", (try oracle_handler(t.db, &buffer, main)).?);
    try testing.expectEqual(@as(u32, 1), try oracle_routed_open(t.db, main, "o_1"));
    // Another oracle cannot end this one.
    try testing.expectEqual(@as(?u32, null), try oracle_set(t.db, main, "", "o_2"));
    try testing.expectEqual(@as(?u32, 1), try oracle_set(t.db, main, "", "o_1"));
    try testing.expectEqual(@as(?[]const u8, null), try oracle_handler(t.db, &buffer, main));
    try testing.expectEqual(@as(?Route, null), try route_get(t.db, &buffer, b));
    try testing.expectEqual(@as(u32, 0), try oracle_routed_open(t.db, main, "o_1"));
    // The unanswered call is main's again; the answered one keeps its route.
    const back = try mail_take(t.db, gpa, main, 8);
    defer Mail.free_all(gpa, back);
    try testing.expectEqual(@as(usize, 1), back.len);
    try testing.expectEqual(b, back[0].id);
    try testing.expectEqualStrings("o_1", (try route_get(t.db, &buffer, a)).?.oracle);
}

// reference: src/agent_core/question_runtime_test.odin:71
test "subagents db: the newest oracle owns main's calls; an older oracle's reply is refused" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    const main = "sup:s1";
    const call = try mail_send(
        t.db,
        .{
            .event_kind = .call,
            .priority = .interrupt,
            .sender = "yw_a",
            .recipient = main,
            .text = "which db?",
            .call = true,
        },
        10,
    );
    try testing.expectEqual(@as(?u32, 0), try oracle_set(t.db, main, "o_1", ""));
    const first = try oracle_take(t.db, gpa, main, "o_1", 8);
    defer Mail.free_all(gpa, first);
    try testing.expectEqual(@as(usize, 1), first.len);
    // A newer oracle takes the token: the call that the older one took is routed again.
    try testing.expectEqual(@as(?u32, 1), try oracle_set(t.db, main, "o_2", ""));
    var buffer: [64]u8 = undefined;
    try testing.expectEqualStrings("o_2", (try oracle_handler(t.db, &buffer, main)).?);
    // The older oracle's reply is refused and writes no row.
    const reply: Mail = .{
        .event_kind = .reply,
        .priority = .interrupt,
        .sender = main,
        .recipient = "yw_a",
        .text = "project.db",
        .reply_to = call,
    };
    try testing.expectEqual(@as(?i64, null), try oracle_reply(t.db, reply, "o_1", 20));
    try testing.expectEqual(@as(u32, 0), try mail_unread(t.db, "yw_a"));
    // The newest oracle takes the call and its reply goes out.
    const second = try oracle_take(t.db, gpa, main, "o_2", 8);
    defer Mail.free_all(gpa, second);
    try testing.expectEqual(@as(usize, 1), second.len);
    try testing.expect(try oracle_reply(t.db, reply, "o_2", 30) != null);
    try testing.expectEqual(@as(u32, 1), try mail_unread(t.db, "yw_a"));
}

test "subagents db: changes_cursor_get and changes_cursor_set persist per reader" {
    var t: TestDb = try .init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(?[]const u8, null), try changes_cursor_get(t.db, arena, "yw_1"));
    try changes_cursor_set(t.db, "yw_1", "1000:mail:1", 1000);
    try changes_cursor_set(t.db, "s_main", "2000:run:yw_1", 2000);
    try testing.expectEqualStrings("1000:mail:1", (try changes_cursor_get(t.db, arena, "yw_1")).?);
    try testing.expectEqualStrings(
        "2000:run:yw_1",
        (try changes_cursor_get(t.db, arena, "s_main")).?,
    );
    try changes_cursor_set(t.db, "yw_1", "3000:check:yw_1:2", 3000);
    try testing.expectEqualStrings(
        "3000:check:yw_1:2",
        (try changes_cursor_get(t.db, arena, "yw_1")).?,
    );
}

test "subagents db: run_load_children filters by parent and orders by created then id" {
    var t: TestDb = try .init();
    defer t.deinit();
    const gpa = testing.allocator;

    var c2: Run = .{ .state = .done, .created_ms = 200 };
    defer c2.deinit(gpa);
    try c2.set(gpa, "id", "yw_00000000000000b2");
    try c2.set(gpa, "parent", "yw_parent_a");
    try run_put(t.db, gpa, &c2, "s1", null);

    var c1: Run = .{ .state = .done, .created_ms = 100 };
    defer c1.deinit(gpa);
    try c1.set(gpa, "id", "yw_00000000000000b1");
    try c1.set(gpa, "parent", "yw_parent_a");
    try run_put(t.db, gpa, &c1, "s1", null);

    var other: Run = .{ .state = .done, .created_ms = 50 };
    defer other.deinit(gpa);
    try other.set(gpa, "id", "yw_00000000000000c1");
    try other.set(gpa, "parent", "yw_parent_b");
    try run_put(t.db, gpa, &other, "s1", null);

    const rows = try run_load_children(t.db, gpa, "yw_parent_a");
    defer {
        for (rows) |*r| r.deinit(gpa);
        gpa.free(rows);
    }
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("yw_00000000000000b1", rows[0].id);
    try testing.expectEqualStrings("yw_00000000000000b2", rows[1].id);
}

test "subagents db: request_rows_take_owned claims only matching host senders" {
    var t: TestDb = try .init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try request_row_post(t.db, .{
        .seq = 0,
        .op = "control",
        .sender = "sup:s_host_a",
        .run = "",
        .body = "{\"op\":\"start\"}",
        .reply = "",
    }, 1);
    try request_row_post(t.db, .{
        .seq = 0,
        .op = "control",
        .sender = "sup:s_host_b",
        .run = "",
        .body = "{\"op\":\"start\"}",
        .reply = "",
    }, 2);
    try request_row_post(t.db, .{
        .seq = 0,
        .op = "control",
        .sender = "sup:s_host_a",
        .run = "",
        .body = "{\"op\":\"cancel\"}",
        .reply = "",
    }, 3);
    const Filter = struct {
        target: []const u8,
        fn owns(ctx: *const anyopaque, sender: []const u8, _: []const u8) bool {
            const self: *const @This() = @ptrCast(@alignCast(ctx));
            return std.mem.eql(u8, sender, self.target);
        }
    };
    const host_b: Filter = .{ .target = "sup:s_host_b" };
    const b_rows = try request_rows_take_owned(t.db, arena, 16, .{
        .context = &host_b,
        .owns_fn = Filter.owns,
    });
    try testing.expectEqual(@as(usize, 1), b_rows.len);
    try testing.expectEqualStrings("sup:s_host_b", b_rows[0].sender);

    // Host A's two rows remain intact in order.
    const remaining = try request_rows_take(t.db, arena, 16);
    try testing.expectEqual(@as(usize, 2), remaining.len);
    try testing.expectEqualStrings("sup:s_host_a", remaining[0].sender);
    try testing.expectEqualStrings("sup:s_host_a", remaining[1].sender);
}

test "subagents db: a handoff keeps the whole body and the newest one answers" {
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect(try handoff_latest(t.db, arena, "yw_a") == null);
    const reader: HandoffReader = .{ .id = "sup:s_a", .session = "s_a" };
    try testing.expectEqual(0, (try handoff_list(t.db, arena, reader, .{})).len);
    // A read makes no table: a read-only connection reads a file that has none.
    try testing.expect(!try handoff_table_exists(t.db));
    const filler: [9000]u8 = @splat('x');
    const body = "line one\nline two\n\n- finding a\n- finding b\n" ++ filler;
    try handoff_put(t.db, .{
        .run = "yw_a",
        .status = .issues,
        .summary = "first",
        .body = "old body",
        .created_at = 10,
    });
    try handoff_put(t.db, .{
        .run = "yw_a",
        .status = .pass,
        .summary = "line one\nline two",
        .body = body,
        .issues_json = "[\"i1\"]",
        .not_checked_json = "[\"n1\",\"n2\"]",
        .artifacts_json = "[\"docs/a.md\"]",
        .created_at = 20,
    });
    try handoff_put(t.db, .{ .run = "yw_b", .status = .blocked, .created_at = 30 });
    // The schema call is safe to repeat, and the rows stay after a restart.
    try handoff_schema_ensure(t.db);
    try t.reopen();
    const latest = try handoff_latest(t.db, arena, "yw_a") orelse return error.TestNoHandoff;
    try testing.expectEqual(run_module.Report.pass, latest.status);
    try testing.expectEqualStrings("line one\nline two", latest.summary);
    try testing.expectEqualStrings(body, latest.body);
    try testing.expectEqualStrings("[\"i1\"]", latest.issues_json);
    try testing.expectEqualStrings("[\"n1\",\"n2\"]", latest.not_checked_json);
    try testing.expectEqualStrings("[\"docs/a.md\"]", latest.artifacts_json);
    try testing.expectEqual(20, latest.created_at);
    // A body over the limit is refused whole: no cut row.
    const large = try arena.alloc(u8, HANDOFF_BODY_BYTES_MAX + 1);
    @memset(large, 'y');
    try testing.expectError(error.HandoffTooLarge, handoff_put(t.db, .{
        .run = "yw_c",
        .status = .pass,
        .body = large,
        .created_at = 40,
    }));
    try testing.expect(try handoff_latest(t.db, arena, "yw_c") == null);
}

test "subagents db: a session route pin is set, read and removed" {
    var t = try TestDb.init();
    defer t.deinit();
    var buffer: [ROUTE_PIN_BYTES_MAX]u8 = undefined;
    try testing.expect(try route_pin_get(t.db, &buffer, "s_one") == null);
    try route_pin_put(t.db, "s_one", "anthropic/model-a\thigh");
    const pin = try route_pin_get(t.db, &buffer, "s_one") orelse return error.TestNoPin;
    try testing.expectEqualStrings("anthropic/model-a\thigh", pin);
    try testing.expect(try route_pin_get(t.db, &buffer, "s_two") == null);
    try route_pin_put(t.db, "s_one", "");
    try testing.expect(try route_pin_get(t.db, &buffer, "s_one") == null);
    const large: [ROUTE_PIN_BYTES_MAX + 1]u8 = @splat('m');
    try testing.expectError(error.RoutePinTooLarge, route_pin_put(t.db, "s_one", &large));
}

test "subagents db: only a live subagent run of kind code is a raw code lane" {
    const gpa = testing.allocator;
    var t = try TestDb.init();
    defer t.deinit();
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Row = struct {
        id: []const u8,
        role: run_module.Role,
        kind: run_module.TaskKind,
        state: run_module.State,
        parent: []const u8 = "sup:s_main",
    };
    const rows = [_]Row{
        .{ .id = "yw_queued", .role = .subagent, .kind = .code, .state = .queued },
        .{ .id = "yw_done", .role = .subagent, .kind = .code, .state = .done },
        .{ .id = "yw_review", .role = .reviewer, .kind = .review, .state = .running },
        .{ .id = "yw_flow", .role = .workflow, .kind = .code, .state = .running },
        .{ .id = "yw_orch", .role = .orchestrator, .kind = .code, .state = .running },
        .{ .id = "yw_look", .role = .subagent, .kind = .investigate, .state = .running },
        .{ .id = "yw_sleeps", .role = .subagent, .kind = .code, .state = .sleeping },
        .{
            .id = "yw_other",
            .role = .subagent,
            .kind = .code,
            .state = .running,
            .parent = "yw_flow",
        },
    };
    for (rows, 1..) |row, index| {
        try run_put(t.db, gpa, &.{
            .id = row.id,
            .parent = row.parent,
            .task = "t",
            .role = row.role,
            .kind = row.kind,
            .state = row.state,
            .created_ms = @intCast(index),
        }, "s_main", null);
    }
    const live = try run_live_raw_code_child_ids(t.db, arena, "sup:s_main");
    try testing.expectEqual(2, live.len);
    try testing.expectEqualStrings("yw_queued", live[0]);
    try testing.expectEqualStrings("yw_sleeps", live[1]);
}
