//! Folds the write-ahead log (WAL) of a session.db into its database.
//!
//! A WAL holds committed rows. SQLite alone moves them (a TRUNCATE checkpoint): no function
//! here deletes or changes a `-wal` or `-shm` file. A database that is live, locked or read by
//! another connection keeps its WAL, and a later fold tries again.
//!
//! - `truncate_wal`: the fold on a connection that its owner has open (`Writer.close`).
//! - `fold_file`: the fold of one database that no process writes; it takes the writer lock.
//! - `fold_folder`: one bounded round over the runs or the sessions of a project.

const std = @import("std");
const sqlite = @import("../store/sqlite.zig");
const store = @import("../store/store.zig");
const paths = @import("../platform/paths.zig");
const lock = @import("lock.zig");

/// The longest wait for a reader or a writer of the same file.
pub const BUSY_WAIT_MS: u31 = 100;
/// The most entries of one runs or sessions folder that a round looks at.
pub const ENTRIES_MAX: u32 = 1 << 16;

const DB_NAME = "session.db";

/// Moves every row of the WAL into the database and cuts the WAL to zero bytes. False: a
/// reader or a writer uses the WAL, which then stays valid. `error.Locked`: a statement of
/// this connection is still open.
pub fn truncate_wal(db: sqlite.Db) sqlite.Error!bool {
    try db.busy_timeout(BUSY_WAIT_MS);
    var statement = try db.prepare("PRAGMA wal_checkpoint(TRUNCATE)");
    defer statement.finalize();
    if (!try statement.step()) return false;
    return statement.column_int(0) == 0;
}

pub const Outcome = enum {
    folded,
    /// The WAL is missing or has no bytes: nothing was opened.
    empty,
    /// A process holds the writer lock: nothing was opened.
    live,
    /// Another connection uses the WAL: it stays.
    busy,
    /// The database did not open or the checkpoint failed: the WAL stays.
    failed,
};

pub const FileResult = struct {
    outcome: Outcome,
    before: store.DbDiskBytes = .{},
    after: store.DbDiskBytes = .{},
};

/// Folds the WAL of the database at `db_path` when no process holds its writer lock.
pub fn fold_file(
    gpa: std.mem.Allocator,
    io: std.Io,
    db_path: []const u8,
) error{OutOfMemory}!FileResult {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (store.db_disk_bytes(io, arena, db_path).wal == 0) return .{ .outcome = .empty };
    const path = try arena.dupeSentinel(u8, db_path, 0);
    var writer_lock = lock.WriterLock.acquire(gpa, io, path) catch |err| switch (err) {
        error.Busy => return .{ .outcome = .live },
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer writer_lock.release();
    // Measured under the lock: the last writer can have folded or grown the WAL.
    const before = store.db_disk_bytes(io, arena, path);
    if (before.wal == 0) return .{ .outcome = .empty };
    // SQLite deletes the WAL of a database file that is missing or empty.
    if (before.main == 0) return .{ .outcome = .failed, .before = before, .after = before };
    const outcome: Outcome = if (truncate_file(path)) |whole|
        if (whole) .folded else .busy
    else |err| failed: {
        std.log.warn("session: the WAL of {s} was not folded: {t}", .{ path, err });
        break :failed .failed;
    };
    return .{
        .outcome = outcome,
        .before = before,
        .after = store.db_disk_bytes(io, arena, path),
    };
}

/// Opens the file as it is: no create, no schema check and no migration.
fn truncate_file(path: [:0]const u8) sqlite.Error!bool {
    var db: sqlite.Db = try .open(path, .read_write);
    defer db.close();
    return truncate_wal(db);
}

pub const Folder = enum { runs, sessions };

/// The work of one round. The first database is folded also when its WAL alone passes
/// `wal_bytes_max`, so that each round makes progress.
pub const Limits = struct {
    databases_max: u32 = 512,
    wal_bytes_max: u64 = 2 << 30,
};

pub const Report = struct {
    folded: u32 = 0,
    live: u32 = 0,
    busy: u32 = 0,
    failed: u32 = 0,
    /// Databases with a WAL that this round did not reach.
    left: u32 = 0,
    bytes_before: u64 = 0,
    bytes_after: u64 = 0,
    wal_before: u64 = 0,
    wal_after: u64 = 0,

    /// The disk space that came back (database, WAL and WAL index).
    pub fn reclaimed(report: Report) u64 {
        return report.bytes_before -| report.bytes_after;
    }
};

const Candidate = struct {
    path: []const u8,
    wal_bytes: u64,

    fn larger(_: void, a: Candidate, b: Candidate) bool {
        return a.wal_bytes > b.wal_bytes;
    }
};

/// Folds the databases of the ended runs or sessions of the project at `root`, the largest WAL
/// first, until a limit. A missing folder gives an empty report.
pub fn fold_folder(
    gpa: std.mem.Allocator,
    io: std.Io,
    root: []const u8,
    folder: Folder,
    limits: Limits,
) paths.Error!Report {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const state = try paths.project_file(arena, .native, root, .state);
    const candidates = try find_candidates(
        arena,
        io,
        try paths.join(arena, .native, &.{ state, @tagName(folder) }),
    );
    std.mem.sort(Candidate, candidates, {}, Candidate.larger);
    var report: Report = .{};
    var tried: u32 = 0;
    var wal_bytes: u64 = 0;
    for (candidates) |candidate| {
        const fits = wal_bytes == 0 or wal_bytes +| candidate.wal_bytes <= limits.wal_bytes_max;
        if (tried >= limits.databases_max or !fits) {
            report.left += 1;
            continue;
        }
        const result = try fold_file(gpa, io, candidate.path);
        switch (result.outcome) {
            .empty => continue,
            .live => {
                report.live += 1;
                continue;
            },
            .folded => {
                report.folded += 1;
                wal_bytes +|= result.before.wal;
            },
            .busy => report.busy += 1,
            .failed => report.failed += 1,
        }
        tried += 1;
        report.bytes_before +|= result.before.total();
        report.bytes_after +|= result.after.total();
        report.wal_before +|= result.before.wal;
        report.wal_after +|= result.after.wal;
    }
    return report;
}

/// The databases in the subfolders of `folder` whose WAL has bytes. A linked folder is not read.
fn find_candidates(
    arena: std.mem.Allocator,
    io: std.Io,
    folder: []const u8,
) paths.Error![]Candidate {
    var found: std.ArrayList(Candidate) = .empty;
    var dir = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch |err| {
        if (err != error.FileNotFound) log_folder(folder, err);
        return found.items;
    };
    defer dir.close(io);
    var entries = dir.iterate();
    for (0..ENTRIES_MAX) |_| {
        const next = entries.next(io) catch |err| {
            log_folder(folder, err);
            break;
        };
        const entry = next orelse break;
        if (entry.kind != .directory) continue;
        const path = try paths.join(arena, .native, &.{ folder, entry.name, DB_NAME });
        const wal_bytes = store.db_disk_bytes(io, arena, path).wal;
        if (wal_bytes > 0) try found.append(arena, .{ .path = path, .wal_bytes = wal_bytes });
    } else std.log.warn("session: {s} has more than {d} entries", .{ folder, ENTRIES_MAX });
    return found.items;
}

const ReadError = std.Io.Dir.OpenError || std.Io.Dir.Iterator.Error;

fn log_folder(folder: []const u8, err: ReadError) void {
    std.log.warn("session: {s} was not read: {t}", .{ folder, err });
}

test {
    _ = @import("fold_test.zig");
}
