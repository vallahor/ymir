//! Opens the server's SQLite files at their one known schema version.
//!
//! - An empty file gets the schema of its kind and its `user_version` in one transaction.
//! - Pre-v6 project files migrate forward to v6; pre-v4 session files migrate forward to v4;
//!   v4 ymir files migrate forward to v5.
//! - Project v6 gains nullable typed-mail columns if needed. Recognized v7 files also open.
//! - Other versions are refused for writing before any write, with a message naming both versions.
//! - A read-only open reads a file at any version and writes nothing; `Refusal.newer` says
//!   when a newer ymir wrote it.
//! - Files without a version (consent databases, a subagent run's session.db) get each missing
//!   table on open; a table that exists with another definition is refused.
//! - Read-write connections use WAL and synchronous NORMAL; read-only opens create nothing.

const std = @import("std");
const sqlite = @import("sqlite");
pub const schema = @import("schema.zig");

pub const Db = sqlite.Db;
pub const SqlError = sqlite.Error;
pub const Kind = schema.Kind;

pub const Mode = enum {
    /// Never creates the file or any object; the connection is query only.
    read_only,
    /// Creates the file and its schema when the file is missing or empty.
    read_write,
};

pub const OpenError = sqlite.Error || error{
    /// The file's version is above the known one: a newer writer made it.
    VersionNewer,
    /// The file's version is below the known one, or it has objects but no version.
    VersionOlder,
    /// An object exists with another definition than the known one.
    ObjectMismatch,
};

/// What `open` found: the file's version and, when it refuses a file, why; `message` turns a
/// refusal into the user's text.
pub const Refusal = struct {
    found: u32 = 0,
    known: u32 = 0,
    /// The mismatched object, for `ObjectMismatch`; points into a static schema.
    object: []const u8 = "",

    /// True when a newer ymir wrote the file; a read-only open still reads it.
    pub fn newer(r: Refusal) bool {
        return r.found > r.known;
    }

    /// The user's message for `err` on `path`; written into `buffer`.
    pub fn message(r: Refusal, buffer: []u8, err: OpenError, path: []const u8) []const u8 {
        const result = switch (err) {
            error.VersionNewer => std.mem.print(buffer, "{s}: schema version {d} is newer than " ++
                "this ymir knows ({d}); a newer ymir wrote it. Update ymir; " ++
                "the file was not changed.", .{ path, r.found, r.known }),
            error.VersionOlder => std.mem.print(buffer, "{s}: schema version {d} is older than " ++
                "this ymir knows ({d}); the file was not changed.", .{ path, r.found, r.known }),
            error.ObjectMismatch => std.mem.print(buffer, "{s}: {s} has another definition than " ++
                "this ymir knows; the file was not changed.", .{ path, r.object }),
            else => std.mem.print(
                buffer,
                "{s}: cannot open the database ({s})",
                .{ path, @errorName(err) },
            ),
        };
        return result catch buffer[0..0];
    }
};

/// How long a connection waits on another writer's lock before a call fails with Busy.
pub const BUSY_TIMEOUT_MS: u31 = 3000;
const READ_ONLY_BUSY_TIMEOUT_MS: u31 = 50;

/// Opens `path` as a database of `kind`. On a refusal, `refusal` says why.
pub fn open(kind: Kind, path: [:0]const u8, mode: Mode, refusal: *Refusal) OpenError!Db {
    const timeout_ms = if (mode == .read_only) READ_ONLY_BUSY_TIMEOUT_MS else BUSY_TIMEOUT_MS;
    return open_with_timeout(kind, path, mode, timeout_ms, refusal);
}

/// As `open`, with an explicit SQLite busy timeout in milliseconds.
pub fn open_with_timeout(
    kind: Kind,
    path: [:0]const u8,
    mode: Mode,
    busy_timeout_ms: u31,
    refusal: *Refusal,
) OpenError!Db {
    const s = schema.of(kind);
    refusal.* = .{ .known = s.version };
    // A consent store is never opened through a symbolic link in its path.
    const open_mode: sqlite.OpenMode = switch (kind) {
        .mcp, .plugins => if (mode == .read_only)
            .read_only_no_follow
        else
            .read_write_create_no_follow,
        .project, .session, .run_session, .planner, .host, .ymir => if (mode == .read_only)
            .read_only
        else
            .read_write_create,
    };
    var db = try Db.open(path, open_mode);
    errdefer db.close();
    try db.busy_timeout(busy_timeout_ms);
    try db.exec("PRAGMA temp_store = MEMORY; PRAGMA cache_size = -16384");
    const version = try db.user_version();
    refusal.found = version;
    if (mode == .read_only) {
        // Reads only, so any version is safe to read; the caller checks what it needs.
        try db.exec("PRAGMA query_only = 1");
        return db;
    }
    if (s.versioned) {
        var found = version;
        if (found == 0) {
            // Another connection may commit the schema between two reads: the objects and
            // the version are read again in one statement, so they come from one snapshot.
            const now = try snapshot_state(db);
            if (now.objects == 0) {
                try db.exec("PRAGMA auto_vacuum = INCREMENTAL");
                try use_wal(db);
                try create(db, s, refusal);
                if (kind == .project) {
                    try extend_project_mail(db, refusal);
                    try extend_project_run(db, refusal);
                    try extend_project_run_summary(db, refusal);
                }
                return db;
            }
            found = now.version;
            refusal.found = found;
        }
        if (kind == .project and found == TYPED_PROJECT_VERSION) {
            if ((try mail_columns(db)).count() != MAIL_COLUMNS.len) return error.VersionNewer;
        } else if (kind == .project and found >= 1 and found < s.version) {
            try use_wal(db);
            try migrate_project(db, s, refusal);
            try extend_project_mail(db, refusal);
            try extend_project_run(db, refusal);
            try extend_project_run_summary(db, refusal);
            try drop_legacy_net_tables(db);
            return db;
        } else if (kind == .session and found >= 1 and found < s.version) {
            try use_wal(db);
            try migrate_session(db, s, refusal);
            return db;
        } else if (kind == .ymir and found >= 4 and found < s.version) {
            try use_wal(db);
            try migrate_ymir(db, s, refusal);
            return db;
        } else {
            try check_version(s, found);
        }
        try use_wal(db);
        if (kind == .project and found == s.version) {
            try extend_project_mail(db, refusal);
            try extend_project_run(db, refusal);
        }
        if (kind == .project and (found == s.version or found == TYPED_PROJECT_VERSION)) {
            try extend_project_run_summary(db, refusal);
        }
        if (kind == .project) try drop_legacy_net_tables(db);
        if (kind == .planner and found == s.version) try extend_planner_step(db, refusal);
        return db;
    }
    try check_version(s, version);
    // Check every existing object before making any, so a refused file stays unchanged.
    for (s.objects) |object| _ = try ensure_check(db, object, refusal);
    if ((try snapshot_state(db)).objects == 0) {
        try db.exec("PRAGMA auto_vacuum = INCREMENTAL");
    }
    try use_wal(db);
    try db.begin_immediate();
    errdefer db.rollback();
    for (s.objects) |object| try ensure_in(db, object, refusal);
    try db.commit();
    return db;
}

/// Makes `object` when it is missing (a table made on first use); the file's version stays.
/// An existing object with another definition fails with ObjectMismatch.
pub fn ensure(db: Db, object: schema.Object, refusal: *Refusal) OpenError!void {
    if (try ensure_check(db, object, refusal)) return;
    try db.begin_immediate();
    errdefer db.rollback();
    try ensure_in(db, object, refusal);
    try db.commit();
}

// Version 7 already has typed mail, with NOT NULL on kind and priority. Keep its stamp:
// an app without typed mail must not mistake the file for one it can insert into.
const TYPED_PROJECT_VERSION = 7;
const MailColumn = enum { kind, priority, run, status, exit, tip, verdict };
const MailColumns = std.EnumSet(MailColumn);
const MAIL_COLUMNS = std.enums.values(MailColumn);

fn mail_columns(db: Db) OpenError!MailColumns {
    var statement = try db.prepare("SELECT name FROM pragma_table_info('mail') WHERE " ++
        "name IN ('kind','priority','run','status','exit','tip','verdict')");
    defer statement.finalize();
    var found: MailColumns = .empty;
    for (MAIL_COLUMNS) |_| {
        if (!try statement.step()) break;
        const column = std.meta.stringToEnum(MailColumn, statement.column_text(0)) orelse
            return error.Mismatch;
        found.insert(column);
    }
    return found;
}

fn extend_project_mail(db: Db, refusal: *Refusal) OpenError!void {
    if ((try mail_columns(db)).count() == MAIL_COLUMNS.len) return;
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    try check_version(schema.of(.project), version);
    // Another connection can finish the extension while this one waits for the write lock.
    const found = try mail_columns(db);
    inline for (MAIL_COLUMNS) |column| {
        if (!found.contains(column)) {
            const sql_type = if (column == .exit) "INTEGER" else "TEXT";
            try db.exec("ALTER TABLE mail ADD COLUMN " ++ @tagName(column) ++ " " ++ sql_type);
        }
    }
    try db.commit();
}

/// One-time cleanup of the removed Petri-net tables from existing project.db files.
/// Idempotent: returns without a write transaction when none of the three tables exist.
fn drop_legacy_net_tables(db: Db) OpenError!void {
    const has_net = try table_exists(db, "net_run") or
        try table_exists(db, "net_event") or
        try table_exists(db, "net_claim");
    if (!has_net) return;
    try db.begin_immediate();
    errdefer db.rollback();
    try db.exec("DROP TABLE IF EXISTS net_claim");
    try db.exec("DROP TABLE IF EXISTS net_event");
    try db.exec("DROP TABLE IF EXISTS net_run");
    try db.commit();
}

const RunCostColumn = enum { cost_reported, cost_estimate };
const RunCostColumns = std.EnumSet(RunCostColumn);
const RUN_COST_COLUMNS = std.enums.values(RunCostColumn);

fn run_cost_columns(db: Db) OpenError!RunCostColumns {
    var statement = try db.prepare("SELECT name FROM pragma_table_info('run') WHERE " ++
        "name IN ('cost_reported','cost_estimate')");
    defer statement.finalize();
    var found: RunCostColumns = .empty;
    for (RUN_COST_COLUMNS) |_| {
        if (!try statement.step()) break;
        const column = std.meta.stringToEnum(RunCostColumn, statement.column_text(0)) orelse
            return error.Mismatch;
        found.insert(column);
    }
    return found;
}

fn extend_project_run(db: Db, refusal: *Refusal) OpenError!void {
    if (!try table_exists(db, "run")) return;
    if ((try run_cost_columns(db)).count() == RUN_COST_COLUMNS.len) return;
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    try check_version(schema.of(.project), version);
    const found = try run_cost_columns(db);
    var added_reported = false;
    inline for (RUN_COST_COLUMNS) |column| {
        if (!found.contains(column)) {
            switch (column) {
                .cost_reported => {
                    try db.exec(
                        "ALTER TABLE run ADD COLUMN cost_reported REAL NOT NULL DEFAULT 0",
                    );
                    added_reported = true;
                },
                .cost_estimate => {
                    try db.exec("ALTER TABLE run ADD COLUMN cost_estimate REAL");
                },
            }
        }
    }
    if (added_reported) {
        try db.exec(
            "UPDATE run SET cost_reported = coalesce(json_extract(data, '$.cost'), 0) " ++
                "WHERE cost_reported = 0 AND coalesce(json_extract(data, '$.cost'), 0) > 0",
        );
    }
    try db.commit();
}

const RunSummaryColumn = enum { kind, strategy, source, turns, stall_ms, false_pass };
const RunSummaryColumns = std.EnumSet(RunSummaryColumn);
const RUN_SUMMARY_COLUMNS = std.enums.values(RunSummaryColumn);

fn run_summary_columns(db: Db) OpenError!RunSummaryColumns {
    var statement = try db.prepare(
        "SELECT name FROM pragma_table_info('run_summary') WHERE " ++
            "name IN ('kind','strategy','source','turns','stall_ms','false_pass')",
    );
    defer statement.finalize();
    var found: RunSummaryColumns = .empty;
    for (RUN_SUMMARY_COLUMNS) |_| {
        if (!try statement.step()) break;
        const column = std.meta.stringToEnum(RunSummaryColumn, statement.column_text(0)) orelse
            return error.Mismatch;
        found.insert(column);
    }
    return found;
}

fn extend_project_run_summary(db: Db, refusal: *Refusal) OpenError!void {
    if (!try table_exists(db, "run_summary")) return;
    if ((try run_summary_columns(db)).count() == RUN_SUMMARY_COLUMNS.len) return;
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    if (version != TYPED_PROJECT_VERSION) {
        try check_version(schema.of(.project), version);
    }
    const found = try run_summary_columns(db);
    inline for (RUN_SUMMARY_COLUMNS) |column| {
        if (!found.contains(column)) {
            const ddl = switch (column) {
                .kind => "ALTER TABLE run_summary ADD COLUMN kind TEXT NOT NULL DEFAULT ''",
                .strategy => "ALTER TABLE run_summary ADD COLUMN " ++
                    "strategy TEXT NOT NULL DEFAULT ''",
                .source => "ALTER TABLE run_summary ADD COLUMN source TEXT NOT NULL DEFAULT ''",
                .turns => "ALTER TABLE run_summary ADD COLUMN turns INTEGER NOT NULL DEFAULT 0",
                .stall_ms => "ALTER TABLE run_summary ADD COLUMN " ++
                    "stall_ms INTEGER NOT NULL DEFAULT 0",
                .false_pass => "ALTER TABLE run_summary ADD COLUMN false_pass INTEGER",
            };
            try db.exec(ddl);
        }
    }
    try db.commit();
}

fn step_has_kind(db: Db) OpenError!bool {
    var statement = try db.prepare(
        "SELECT 1 FROM pragma_table_info('step') WHERE name = 'kind' LIMIT 1",
    );
    defer statement.finalize();
    return statement.step();
}

fn extend_planner_step(db: Db, refusal: *Refusal) OpenError!void {
    if (try step_has_kind(db)) return;
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    try check_version(schema.of(.planner), version);
    if (!try step_has_kind(db)) {
        try db.exec("ALTER TABLE step ADD COLUMN kind TEXT NOT NULL DEFAULT ''");
    }
    try db.commit();
}

const TASK_CONTEXT_V4_SQL: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS task_context_task (
    \\ id TEXT PRIMARY KEY, project_id TEXT NOT NULL, owner TEXT NOT NULL, publisher TEXT NOT NULL,
    \\ generation INTEGER NOT NULL DEFAULT 1, version INTEGER NOT NULL DEFAULT 0,
    \\ planner_store TEXT NOT NULL, planner_id TEXT NOT NULL,
    \\ created INTEGER NOT NULL, expires INTEGER NOT NULL, hard_expires INTEGER NOT NULL,
    \\ closed INTEGER NOT NULL DEFAULT 0);
    \\CREATE TABLE IF NOT EXISTS task_context_bundle (
    \\ task TEXT NOT NULL, generation INTEGER NOT NULL, version INTEGER NOT NULL,
    \\ schema INTEGER NOT NULL DEFAULT 1, hash TEXT NOT NULL, idem TEXT NOT NULL,
    \\ bytes INTEGER NOT NULL, created INTEGER NOT NULL,
    \\ PRIMARY KEY(task,version), UNIQUE(task,generation,idem));
    \\CREATE TABLE IF NOT EXISTS task_context_record (
    \\ task TEXT NOT NULL, version INTEGER NOT NULL, position INTEGER NOT NULL,
    \\ key TEXT NOT NULL, kind TEXT NOT NULL, summary TEXT NOT NULL, hash TEXT NOT NULL,
    \\ data BLOB NOT NULL, bytes INTEGER NOT NULL,
    \\ PRIMARY KEY(task,version,key), UNIQUE(task,version,position));
    \\CREATE INDEX IF NOT EXISTS task_context_expiry ON task_context_task(expires);
;

const POLICY_EVENT_V4_SQL: [:0]const u8 =
    \\CREATE TABLE IF NOT EXISTS policy_event (id INTEGER PRIMARY KEY AUTOINCREMENT, at INTEGER NOT NULL,
    \\ run TEXT NOT NULL DEFAULT '', call_id TEXT NOT NULL, tool TEXT NOT NULL, action TEXT NOT NULL,
    \\ decision TEXT NOT NULL CHECK(decision IN ('deny','ask','sandbox_deny')), rule TEXT NOT NULL DEFAULT '',
    \\ layer TEXT NOT NULL DEFAULT '',
    \\ answer TEXT NOT NULL DEFAULT '' CHECK(answer IN ('','allow_once','allow_session','allow_project','deny','timeout','unattended')),
    \\ answered_by TEXT NOT NULL DEFAULT '', answered_at INTEGER NOT NULL DEFAULT 0, note TEXT NOT NULL DEFAULT '')
;

fn table_exists(db: Db, name: []const u8) OpenError!bool {
    var statement = try db.prepare("SELECT 1 FROM sqlite_schema WHERE type = 'table' AND name = ?1 LIMIT 1");
    defer statement.finalize();
    try statement.bind_text(1, name);
    return statement.step();
}

const MailStateColumn = enum { delivered, failed };
const MailStateColumns = std.EnumSet(MailStateColumn);

fn mail_state_columns(db: Db) OpenError!MailStateColumns {
    var statement = try db.prepare("SELECT name FROM pragma_table_info('mail') WHERE name IN ('delivered','failed')");
    defer statement.finalize();
    var found: MailStateColumns = .empty;
    for (std.enums.values(MailStateColumn)) |_| {
        if (!try statement.step()) break;
        const column = std.meta.stringToEnum(MailStateColumn, statement.column_text(0)) orelse
            return error.Mismatch;
        found.insert(column);
    }
    return found;
}

/// Migrates a v1..v5 project.db forward to v6 inside one transaction.
fn migrate_project(db: Db, s: schema.Schema, refusal: *Refusal) OpenError!void {
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    if (version == s.version or version == TYPED_PROJECT_VERSION) {
        try db.commit();
        return;
    }
    if (version > s.version) return error.VersionNewer;
    if (version == 0) return error.VersionOlder;
    if (version < 4) {
        try db.exec(TASK_CONTEXT_V4_SQL);
    }
    if (version < 5 and try table_exists(db, "mail")) {
        const found = try mail_state_columns(db);
        if (!found.contains(.delivered)) {
            try db.exec("ALTER TABLE mail ADD COLUMN delivered INTEGER NOT NULL DEFAULT 0");
        }
        if (!found.contains(.failed)) {
            try db.exec("ALTER TABLE mail ADD COLUMN failed TEXT NOT NULL DEFAULT ''");
        }
        try db.exec("CREATE INDEX IF NOT EXISTS mail_sender ON mail (sender, id)");
    }
    try db.set_user_version(s.version);
    try db.commit();
}

/// Migrates a v1..v3 session.db forward to v4 inside one transaction.
fn migrate_session(db: Db, s: schema.Schema, refusal: *Refusal) OpenError!void {
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    if (version == s.version) {
        try db.commit();
        return;
    }
    if (version > s.version) return error.VersionNewer;
    if (version == 0) return error.VersionOlder;
    if (version < 2) {
        try db.exec("DROP TABLE IF EXISTS vault");
    }
    if (version < 4) {
        try db.exec(POLICY_EVENT_V4_SQL);
    }
    try db.set_user_version(s.version);
    try db.commit();
}

/// Migrates a v4 ymir.db forward to v5 inside one transaction.
fn migrate_ymir(db: Db, s: schema.Schema, refusal: *Refusal) OpenError!void {
    try db.begin_immediate();
    errdefer db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    if (version == s.version) {
        try db.commit();
        return;
    }
    if (version > s.version) return error.VersionNewer;
    if (version < 4) return error.VersionOlder;
    if (version < 5) {
        for (schema.ymir_v5) |object| try ensure_in(db, object, refusal);
    }
    try db.set_user_version(s.version);
    try db.commit();
}

fn check_version(s: schema.Schema, version: u32) OpenError!void {
    if (version > s.version) return error.VersionNewer;
    if (version < s.version) return error.VersionOlder;
}

/// The wait between two tries of the WAL switch.
const WAL_RETRY_MS: u31 = 2;

/// While another connection switches the same new file to WAL, the pragma fails with Busy at
/// once: SQLite does not call the busy handler there. So it is tried again for about
/// `BUSY_TIMEOUT_MS`.
fn use_wal(db: Db) OpenError!void {
    const tries_max = BUSY_TIMEOUT_MS / WAL_RETRY_MS;
    for (0..tries_max) |_| {
        if (db.exec("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL")) |_| {
            return;
        } else |err| switch (err) {
            error.Busy, error.Locked => sqlite.sleep_ms(WAL_RETRY_MS),
            else => |rest| return rest,
        }
    }
    return error.Busy;
}

const SnapshotState = struct { objects: i64, version: u32 };

fn snapshot_state(db: Db) OpenError!SnapshotState {
    var statement = try db.prepare("SELECT (SELECT count(*) FROM sqlite_schema), " ++
        "(SELECT user_version FROM pragma_user_version)");
    defer statement.finalize();
    const has_row = try statement.step();
    std.debug.assert(has_row);
    const version = std.math.cast(u32, statement.column_int(1)) orelse return error.Mismatch;
    return .{ .objects = statement.column_int(0), .version = version };
}

fn object_count(db: Db) OpenError!i64 {
    var statement = try db.prepare("SELECT count(*) FROM sqlite_schema");
    defer statement.finalize();
    _ = try statement.step();
    return statement.column_int(0);
}

/// Makes the whole schema in one transaction. Another process may make the same file at the
/// same time: the emptiness is checked again under the write lock.
fn create(db: Db, s: schema.Schema, refusal: *Refusal) OpenError!void {
    try db.begin_immediate();
    {
        errdefer db.rollback();
        if (try object_count(db) == 0) {
            for (s.objects) |object| try db.exec(object.sql);
            try db.set_user_version(s.version);
            try db.commit();
            return;
        }
    }
    db.rollback();
    const version = try db.user_version();
    refusal.found = version;
    return check_version(s, version);
}

/// True when `object` exists with the known definition; false when it is missing.
fn ensure_check(db: Db, object: schema.Object, refusal: *Refusal) OpenError!bool {
    var statement = try db.prepare("SELECT sql FROM sqlite_schema WHERE name = ?1");
    defer statement.finalize();
    try statement.bind_text(1, object.name);
    if (!try statement.step()) return false;
    if (std.mem.eql(u8, statement.column_text(0), object.sql)) return true;
    refusal.object = object.name;
    return error.ObjectMismatch;
}

/// `ensure` inside the caller's transaction.
fn ensure_in(db: Db, object: schema.Object, refusal: *Refusal) OpenError!void {
    if (try ensure_check(db, object, refusal)) return;
    try db.exec(object.sql);
}
