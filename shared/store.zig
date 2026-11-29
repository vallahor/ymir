//! Opens the server's SQLite files at their one known schema version.
//!
//! - An empty file gets the schema of its kind and its `user_version` in one transaction.
//! - Project v6 gains nullable typed-mail columns if needed. Recognized v7 files also open.
//! - Other versions are refused for writing before any write, with a message naming both versions.
//! - A read-only open reads a file at any version and writes nothing; `Refusal.newer` says
//!   when a newer ymir wrote it.
//! - Files without a version (consent databases, a worker run's session.db) get each missing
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
    const s = schema.of(kind);
    refusal.* = .{ .known = s.version };
    // A consent store is never written through a link at its name.
    const write_mode: sqlite.OpenMode = switch (kind) {
        .trust, .mcp, .plugins => .read_write_create_no_follow,
        .project, .session, .run_session, .planner, .host, .ymir => .read_write_create,
    };
    var db = try Db.open(path, if (mode == .read_only) .read_only else write_mode);
    errdefer db.close();
    try db.busy_timeout(if (mode == .read_only) READ_ONLY_BUSY_TIMEOUT_MS else BUSY_TIMEOUT_MS);

    // The version first: a refused file gets no write, not even the journal mode.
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
                try use_wal(db);
                try create(db, s, refusal);
                if (kind == .project) try extend_project_mail(db, refusal);
                return db;
            }
            found = now.version;
            refusal.found = found;
        }
        if (kind == .project and found == TYPED_PROJECT_VERSION) {
            if ((try mail_columns(db)).count() != MAIL_COLUMNS.len) return error.VersionNewer;
        } else {
            try check_version(s, found);
        }
        try use_wal(db);
        if (kind == .project and found == s.version) try extend_project_mail(db, refusal);
        return db;
    }
    try check_version(s, version);
    // Check every existing object before making any, so a refused file stays unchanged.
    for (s.objects) |object| _ = try ensure_check(db, object, refusal);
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
