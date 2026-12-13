//! Direct read-only SQLite WAL observation of project.db and session.db, plus non-creating
//! writer-lock probing. Talks only to shared/sqlite.zig and the local filesystem; never imports
//! server code and never creates, writes, or mutates any database or lock file.

const std = @import("std");
const builtin = @import("builtin");
const sqlite = @import("sqlite");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const assert = std.debug.assert;
const is_windows = builtin.os.tag == .windows;

/// Suffix appended to the resolved `session.db` path by the server's writer lock.
pub const LOCK_SUFFIX = ".writer-lock";
/// Fixed record size of the writer-lock file: "\n", pid padded with spaces, "\n".
pub const HOLDER_BYTES: u32 = 24;
/// Maximum valid session identifier length (matches runner validation).
pub const SESSION_ID_BYTES_MAX: u32 = 128;
pub const DEFAULT_LIST_LIMIT: u32 = 100;
pub const MAX_LIST_LIMIT: u32 = 1000;
pub const DEFAULT_POLL_LIMIT: u32 = 256;
pub const MAX_POLL_LIMIT: u32 = 4096;

const READ_ONLY_BUSY_TIMEOUT_MS: u31 = 100;
const UNLOCK_TRIES_MAX: u32 = 1000;

/// Closed set of writer-lock probe outcomes.
pub const LockStatus = enum {
    /// No writer holds the lock (missing lock file or unlocked lock file).
    free,
    /// Another process currently holds the exclusive writer lock.
    held,
    /// Lock file state could not be verified safely (unsafe permissions, symlink, or OS error).
    unknown,
};

pub const LockProbe = struct {
    status: LockStatus,
    holder_pid: ?u32 = null,
};

/// Closed set of session kinds recorded in `project.db`.
pub const SessionKind = enum {
    user,
    run,
};

pub const SessionSummary = struct {
    id: []const u8,
    kind: SessionKind,
    title: []const u8,
    parent: []const u8,
    backend: []const u8,
    created: i64,
    last_seq: i64,
    last_active: i64,
    lock: LockProbe,
};

pub const SessionMeta = struct {
    id: []const u8,
    parent: []const u8,
    fork_seq: i64,
    fork_item: []const u8,
    created: i64,
    title: []const u8,
};

pub const StoredEvent = struct {
    seq: i64,
    type: []const u8,
    turn: []const u8,
    item: []const u8,
    author: []const u8,
    at: i64,
    data: []const u8,
};

pub const ListOptions = struct {
    limit: u32 = DEFAULT_LIST_LIMIT,
    /// Optional filter on session kind; null returns all kinds.
    kind: ?SessionKind = null,
};

pub const PathError = error{
    InvalidPath,
    InvalidSessionId,
    OutOfMemory,
};

pub const ListError = PathError || sqlite.Error;
pub const OpenError = PathError || sqlite.Error;
pub const QueryError = sqlite.Error || error{OutOfMemory};

/// True when `id` is 1 to 128 bytes of `[A-Za-z0-9_-]`.
pub fn valid_session_id(id: []const u8) bool {
    if (id.len == 0 or id.len > SESSION_ID_BYTES_MAX) return false;
    for (id) |byte| {
        if (!(std.ascii.isAlphanumeric(byte) or byte == '_' or byte == '-')) return false;
    }
    return true;
}

/// Builds `<root>/.ymir/local/project.db`. Caller owns the returned slice.
pub fn project_db_path(gpa: Allocator, root: []const u8) PathError![]u8 {
    if (root.len == 0 or std.mem.findScalar(u8, root, 0) != null) return error.InvalidPath;
    return std.fs.path.join(gpa, &.{ root, ".ymir", "local", "project.db" });
}

/// Builds `<root>/.ymir/local/sessions/<session_id>/session.db`. Caller owns the returned slice.
pub fn session_db_path(gpa: Allocator, root: []const u8, session_id: []const u8) PathError![]u8 {
    if (root.len == 0 or std.mem.findScalar(u8, root, 0) != null) return error.InvalidPath;
    if (!valid_session_id(session_id)) return error.InvalidSessionId;
    return std.fs.path.join(gpa, &.{
        root,
        ".ymir",
        "local",
        "sessions",
        session_id,
        "session.db",
    });
}

/// Strictly non-creating, non-mutating writer-lock probe for `db_path`.
/// Missing folders or missing `.writer-lock` files report `.free` without creating anything.
pub fn probe_session_lock(
    gpa: Allocator,
    io: Io,
    db_path: []const u8,
) error{OutOfMemory}!LockProbe {
    const name = resolve_lock_name(gpa, io, db_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Missing => return .{ .status = .free, .holder_pid = null },
        error.Unsafe => return .{ .status = .unknown, .holder_pid = null },
    };
    defer gpa.free(name);
    if (is_windows) {
        return windows_probe(gpa, name);
    }
    return posix_probe(name);
}

/// Lists sessions from `<root>/.ymir/local/project.db` read-only, attaching each session's
/// writer-lock status. Returns an empty slice cleanly when `project.db` does not exist.
/// All returned slices live in `arena`.
/// Lists sessions from `<root>/.ymir/local/project.db` read-only and discovers any
/// standalone sessions under `<root>/.ymir/local/sessions/<id>/session.db` not yet indexed in
/// `project.db`, attaching each session's writer-lock status. Returns an empty slice cleanly
/// when neither exists. All returned slices live in `arena`.
pub fn list_sessions(
    arena: Allocator,
    io: Io,
    root: []const u8,
    options: ListOptions,
) ListError![]SessionSummary {
    const limit = @min(options.limit, MAX_LIST_LIMIT);
    const db_path = try project_db_path(arena, root);
    if (limit == 0) return &.{};

    var rows: std.ArrayList(SessionSummary) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;

    var maybe_db = try open_project_db_if_present(arena, io, db_path);
    defer if (maybe_db) |*db| db.close();

    if (maybe_db) |db| {
        try read_indexed_sessions(arena, io, root, db, options, limit, &rows, &seen);
    }

    // Standalone `ymir-server --run` sessions write `sessions/<id>/session.db` even when no
    // host has inserted a row into `project.db`. Discover them strictly read-only.
    if (options.kind == null or options.kind == .user) {
        try discover_unindexed_sessions(arena, io, root, maybe_db, &rows, &seen);
    }

    std.mem.sort(SessionSummary, rows.items, {}, session_summary_desc);
    if (rows.items.len > limit) rows.shrinkRetainingCapacity(limit);
    return rows.toOwnedSlice(arena);
}

fn session_summary_desc(_: void, a: SessionSummary, b: SessionSummary) bool {
    if (a.last_active != b.last_active) return a.last_active > b.last_active;
    if (a.created != b.created) return a.created > b.created;
    return std.mem.order(u8, a.id, b.id) == .lt;
}

fn open_project_db_if_present(
    arena: Allocator,
    io: Io,
    db_path: []const u8,
) ListError!?sqlite.Db {
    std.Io.Dir.cwd().access(io, db_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => {},
    };
    const path_z = try arena.dupeSentinel(u8, db_path, 0);
    return open_read_only(path_z) catch |err| switch (err) {
        error.CantOpen => {
            std.Io.Dir.cwd().access(io, db_path, .{}) catch |acc_err| switch (acc_err) {
                error.FileNotFound => return null,
                else => {},
            };
            return err;
        },
        else => return err,
    };
}

fn read_indexed_sessions(
    arena: Allocator,
    io: Io,
    root: []const u8,
    db: sqlite.Db,
    options: ListOptions,
    limit: u32,
    rows: *std.ArrayList(SessionSummary),
    seen: *std.StringHashMapUnmanaged(void),
) ListError!void {
    var stmt = if (options.kind != null)
        try db.prepare(
            "SELECT id, kind, title, parent, backend, created, last_seq, last_active " ++
                "FROM session WHERE kind = ?1 " ++
                "ORDER BY last_active DESC, created DESC LIMIT ?2",
        )
    else
        try db.prepare(
            "SELECT id, kind, title, parent, backend, created, last_seq, last_active " ++
                "FROM session ORDER BY last_active DESC, created DESC LIMIT ?1",
        );
    defer stmt.finalize();

    if (options.kind) |kind| {
        try stmt.bind_text(1, @tagName(kind));
        try stmt.bind_int(2, limit);
    } else {
        try stmt.bind_int(1, limit);
    }

    while (try stmt.step()) {
        const kind_text = stmt.column_text(1);
        const kind = std.meta.stringToEnum(SessionKind, kind_text) orelse continue;
        const id = try arena.dupe(u8, stmt.column_text(0));
        const title = try arena.dupe(u8, stmt.column_text(2));
        const parent = try arena.dupe(u8, stmt.column_text(3));
        const backend = try arena.dupe(u8, stmt.column_text(4));
        const created = stmt.column_int(5);
        const last_seq = stmt.column_int(6);
        const last_active = stmt.column_int(7);

        const lock: LockProbe = if (valid_session_id(id)) blk: {
            const sdb = session_db_path(arena, root, id) catch break :blk .{
                .status = .unknown,
                .holder_pid = null,
            };
            break :blk try probe_session_lock(arena, io, sdb);
        } else .{ .status = .unknown, .holder_pid = null };

        try seen.put(arena, id, {});
        try rows.append(arena, .{
            .id = id,
            .kind = kind,
            .title = title,
            .parent = parent,
            .backend = backend,
            .created = created,
            .last_seq = last_seq,
            .last_active = last_active,
            .lock = lock,
        });
    }
}

fn project_has_session(db: sqlite.Db, session_id: []const u8) bool {
    var stmt = db.prepare("SELECT 1 FROM session WHERE id = ?1 LIMIT 1") catch return false;
    defer stmt.finalize();
    stmt.bind_text(1, session_id) catch return false;
    return stmt.step() catch false;
}

fn discover_unindexed_sessions(
    arena: Allocator,
    io: Io,
    root: []const u8,
    maybe_project_db: ?sqlite.Db,
    rows: *std.ArrayList(SessionSummary),
    seen: *std.StringHashMapUnmanaged(void),
) error{OutOfMemory}!void {
    const sessions_dir_path = try std.fs.path.join(arena, &.{ root, ".ymir", "local", "sessions" });
    var dir = std.Io.Dir.cwd().openDir(io, sessions_dir_path, .{ .iterate = true }) catch return;
    defer dir.close(io);

    var iter = dir.iterate();
    while (iter.next(io) catch null) |entry| {
        if (entry.kind != .directory) continue;
        if (!valid_session_id(entry.name)) continue;
        if (seen.contains(entry.name)) continue;
        if (maybe_project_db) |pdb| {
            if (project_has_session(pdb, entry.name)) continue;
        }

        const sdb = session_db_path(arena, root, entry.name) catch continue;
        const sdb_z = try arena.dupeSentinel(u8, sdb, 0);
        var sdb_conn = open_read_only(sdb_z) catch continue;
        defer sdb_conn.close();

        const summary = read_unindexed_summary(arena, io, sdb, sdb_conn, entry.name) catch continue;
        try seen.put(arena, summary.id, {});
        try rows.append(arena, summary);
    }
}

fn read_unindexed_summary(
    arena: Allocator,
    io: Io,
    sdb_path: []const u8,
    db: sqlite.Db,
    fallback_id: []const u8,
) QueryError!SessionSummary {
    var id: []const u8 = try arena.dupe(u8, fallback_id);
    var title: []const u8 = "";
    var parent: []const u8 = "";
    var created: i64 = 0;

    if (db.prepare("SELECT id, parent, created, title FROM meta WHERE k = 0")) |meta_stmt_val| {
        var meta_stmt = meta_stmt_val;
        defer meta_stmt.finalize();
        if (try meta_stmt.step()) {
            const meta_id = meta_stmt.column_text(0);
            if (meta_id.len > 0) id = try arena.dupe(u8, meta_id);
            parent = try arena.dupe(u8, meta_stmt.column_text(1));
            created = meta_stmt.column_int(2);
            title = try arena.dupe(u8, meta_stmt.column_text(3));
        }
    } else |_| {}

    var last_seq: i64 = 0;
    var last_at: i64 = 0;
    if (db.prepare("SELECT COALESCE(MAX(seq), 0), COALESCE(MAX(at), 0) FROM event")) |ev_stmt_val| {
        var ev_stmt = ev_stmt_val;
        defer ev_stmt.finalize();
        if (try ev_stmt.step()) {
            last_seq = ev_stmt.column_int(0);
            last_at = ev_stmt.column_int(1);
        }
    } else |_| {}

    const lock = try probe_session_lock(arena, io, sdb_path);
    return .{
        .id = id,
        .kind = .user,
        .title = title,
        .parent = parent,
        .backend = "",
        .created = created,
        .last_seq = last_seq,
        .last_active = @max(last_at, created),
        .lock = lock,
    };
}
/// Live passive read-only WAL observer for one `session.db`.
pub const SessionObserver = struct {
    gpa: Allocator,
    io: Io,
    db: sqlite.Db,
    db_path: []u8,
    last_seq: i64 = 0,

    /// Opens `<root>/.ymir/local/sessions/<session_id>/session.db` read-only.
    pub fn open(
        gpa: Allocator,
        io: Io,
        root: []const u8,
        session_id: []const u8,
    ) OpenError!SessionObserver {
        const path = try session_db_path(gpa, root, session_id);
        defer gpa.free(path);
        return open_path(gpa, io, path);
    }

    /// Opens an explicit `session.db` path read-only.
    pub fn open_path(
        gpa: Allocator,
        io: Io,
        db_path: []const u8,
    ) OpenError!SessionObserver {
        if (db_path.len == 0 or std.mem.findScalar(u8, db_path, 0) != null) {
            return error.InvalidPath;
        }
        const owned_path = try gpa.dupe(u8, db_path);
        errdefer gpa.free(owned_path);
        const path_z = try gpa.dupeSentinel(u8, db_path, 0);
        defer gpa.free(path_z);
        var db = try open_read_only(path_z);
        errdefer db.close();
        return .{
            .gpa = gpa,
            .io = io,
            .db = db,
            .db_path = owned_path,
            .last_seq = 0,
        };
    }

    pub fn close(observer: *SessionObserver) void {
        observer.db.close();
        observer.gpa.free(observer.db_path);
        observer.* = undefined;
    }

    /// Reads the `meta` row (`k = 0`) of this session. All strings live in `arena`.
    pub fn read_meta(observer: *const SessionObserver, arena: Allocator) QueryError!?SessionMeta {
        var stmt = try observer.db.prepare(
            "SELECT id, parent, fork_seq, fork_item, created, title FROM meta WHERE k = 0",
        );
        defer stmt.finalize();
        if (!try stmt.step()) return null;
        return .{
            .id = try arena.dupe(u8, stmt.column_text(0)),
            .parent = try arena.dupe(u8, stmt.column_text(1)),
            .fork_seq = stmt.column_int(2),
            .fork_item = try arena.dupe(u8, stmt.column_text(3)),
            .created = stmt.column_int(4),
            .title = try arena.dupe(u8, stmt.column_text(5)),
        };
    }

    /// Reads committed events with `seq > after_seq`, ordered by `seq ASC`, bounded by `limit`.
    /// Updates `observer.last_seq` to the highest seq observed. All strings live in `arena`.
    pub fn poll_events(
        observer: *SessionObserver,
        arena: Allocator,
        after_seq: i64,
        limit: u32,
    ) QueryError![]StoredEvent {
        const capped = @min(limit, MAX_POLL_LIMIT);
        if (capped == 0) return &.{};

        var stmt = try observer.db.prepare(
            "SELECT seq, type, turn, item, author, at, data " ++
                "FROM event WHERE seq > ?1 ORDER BY seq ASC LIMIT ?2",
        );
        defer stmt.finalize();
        try stmt.bind_int(1, after_seq);
        try stmt.bind_int(2, capped);

        var events: std.ArrayList(StoredEvent) = .empty;
        while (try stmt.step()) {
            const seq = stmt.column_int(0);
            if (seq > observer.last_seq) observer.last_seq = seq;
            try events.append(arena, .{
                .seq = seq,
                .type = try arena.dupe(u8, stmt.column_text(1)),
                .turn = try arena.dupe(u8, stmt.column_text(2)),
                .item = try arena.dupe(u8, stmt.column_text(3)),
                .author = try arena.dupe(u8, stmt.column_text(4)),
                .at = stmt.column_int(5),
                .data = try arena.dupe(u8, stmt.column_text(6)),
            });
        }
        return events.toOwnedSlice(arena);
    }

    /// Convenience wrapper that polls events after `observer.last_seq`.
    pub fn poll_next(
        observer: *SessionObserver,
        arena: Allocator,
        limit: u32,
    ) QueryError![]StoredEvent {
        return observer.poll_events(arena, observer.last_seq, limit);
    }

    /// Non-creating writer-lock probe on this observer's `session.db`.
    pub fn probe_lock(observer: *const SessionObserver) error{OutOfMemory}!LockProbe {
        return probe_session_lock(observer.gpa, observer.io, observer.db_path);
    }
};

fn open_read_only(path_z: [:0]const u8) sqlite.Error!sqlite.Db {
    var db = try sqlite.Db.open(path_z, .read_only);
    errdefer db.close();
    try db.busy_timeout(READ_ONLY_BUSY_TIMEOUT_MS);
    try db.exec("PRAGMA query_only = 1");
    return db;
}

const ResolveError = error{ OutOfMemory, Missing, Unsafe };

/// Resolves `<real(db_path)>.writer-lock` without creating any file or folder.
fn resolve_lock_name(gpa: Allocator, io: Io, db_path: []const u8) ResolveError![:0]u8 {
    if (db_path.len == 0 or std.mem.findScalar(u8, db_path, 0) != null) return error.Unsafe;
    const cwd = std.Io.Dir.cwd();
    if (cwd.realPathFileAlloc(io, db_path, gpa)) |resolved_z| {
        defer gpa.free(resolved_z);
        return std.mem.concatWithSentinel(gpa, u8, &.{ resolved_z, LOCK_SUFFIX }, 0);
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => {
            const resolved = try resolve_through_parent(gpa, io, db_path);
            defer gpa.free(resolved);
            return std.mem.concatWithSentinel(gpa, u8, &.{ resolved, LOCK_SUFFIX }, 0);
        },
        else => return error.Unsafe,
    }
}
fn resolve_through_parent(gpa: Allocator, io: Io, db_path: []const u8) ResolveError![]u8 {
    const folder = std.fs.path.dirname(db_path) orelse return error.Missing;
    const name = std.fs.path.basename(db_path);
    if (name.len == 0) return error.Unsafe;
    const cwd = std.Io.Dir.cwd();
    const real_folder = cwd.realPathFileAlloc(io, folder, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.FileNotFound, error.NotDir => return error.Missing,
        else => return error.Unsafe,
    };
    defer gpa.free(real_folder);
    return std.fs.path.join(gpa, &.{ real_folder, name });
}

fn parse_holder_pid(bytes: []const u8) ?u32 {
    const trimmed = std.mem.trim(u8, bytes, " \n\r\t");
    if (trimmed.len == 0) return null;
    const pid = std.fmt.parseInt(u32, trimmed, 10) catch return null;
    return if (pid > 0) pid else null;
}

fn posix_probe(name: [:0]const u8) LockProbe {
    const c = std.c;
    const LOCK_SH: c_int = 1;
    const LOCK_NB: c_int = 4;
    const LOCK_UN: c_int = 8;

    const flags: c.O = .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NOFOLLOW = true,
        .NONBLOCK = true,
    };
    const fd = c.open(name.ptr, flags);
    if (fd < 0) {
        const err = c._errno().*;
        if (err == @backingInt(c.E.NOENT) or err == @backingInt(c.E.NOTDIR)) {
            return .{ .status = .free, .holder_pid = null };
        }
        return .{ .status = .unknown, .holder_pid = null };
    }
    defer _ = c.close(fd);

    const opened = posix_fd_id(fd) orelse return .{ .status = .unknown, .holder_pid = null };
    if (opened.mode & c.S.IFMT != c.S.IFREG) return .{ .status = .unknown, .holder_pid = null };
    if (opened.uid != c.geteuid()) return .{ .status = .unknown, .holder_pid = null };
    if (opened.nlink != 1) return .{ .status = .unknown, .holder_pid = null };
    if (opened.mode & 0o077 != 0) return .{ .status = .unknown, .holder_pid = null };

    // Shared non-blocking lock: conflicts only with an active LOCK_EX writer, never with
    // concurrent read-only probes, and never writes or mutates the lock file.
    if (c.flock(fd, LOCK_SH | LOCK_NB) == 0) {
        var tries: u32 = 0;
        while (c.flock(fd, LOCK_UN) != 0 and tries < UNLOCK_TRIES_MAX) : (tries += 1) {
            if (c._errno().* != @backingInt(c.E.INTR)) break;
        }
        return .{ .status = .free, .holder_pid = null };
    }
    const err = c._errno().*;
    const is_would_block = err == @backingInt(c.E.AGAIN) or
        (@hasField(c.E, "WOULDBLOCK") and err == @backingInt(@field(c.E, "WOULDBLOCK")));
    if (is_would_block) {
        var buf: [HOLDER_BYTES - 1]u8 = undefined;
        const count = c.pread(fd, &buf, buf.len, 1);
        const pid: ?u32 = if (count > 0)
            parse_holder_pid(buf[0..@intCast(count)])
        else
            null;
        return .{ .status = .held, .holder_pid = pid };
    }
    return .{ .status = .unknown, .holder_pid = null };
}

const PosixFileId = struct {
    mode: u32,
    uid: u32,
    nlink: u64,
};

fn posix_fd_id(fd: std.c.fd_t) ?PosixFileId {
    assert(fd >= 0);
    if (comptime builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{
            .TYPE = true,
            .MODE = true,
            .NLINK = true,
            .UID = true,
        };
        if (std.c.statx(fd, "", linux.AT.EMPTY_PATH, mask, &status) != 0) return null;
        return .{
            .mode = status.mode,
            .uid = status.uid,
            .nlink = status.nlink,
        };
    } else {
        var status: std.c.Stat = undefined;
        if (std.c.fstat(fd, &status) != 0) return null;
        return .{
            .mode = @intCast(status.mode),
            .uid = status.uid,
            .nlink = @intCast(status.nlink),
        };
    }
}

const win_lock = if (is_windows) struct {
    const windows = std.os.windows;
    const HANDLE = windows.HANDLE;
    const DWORD = u32;
    const BOOL = c_int;

    const GENERIC_READ: DWORD = 0x8000_0000;
    const FILE_SHARE_READ: DWORD = 0x1;
    const FILE_SHARE_WRITE: DWORD = 0x2;
    const OPEN_EXISTING: DWORD = 3;
    const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
    const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
    const FILE_ATTRIBUTE_REPARSE_POINT: DWORD = 0x400;
    const FILE_FLAG_OPEN_REPARSE_POINT: DWORD = 0x0020_0000;
    const LOCKFILE_FAIL_IMMEDIATELY: DWORD = 0x1;

    const OVERLAPPED = extern struct {
        Internal: usize = 0,
        InternalHigh: usize = 0,
        Offset: DWORD = 0,
        OffsetHigh: DWORD = 0,
        hEvent: ?HANDLE = null,
    };

    const FILETIME = extern struct { low: DWORD, high: DWORD };

    const BY_HANDLE_FILE_INFORMATION = extern struct {
        dwFileAttributes: DWORD,
        ftCreationTime: FILETIME,
        ftLastAccessTime: FILETIME,
        ftLastWriteTime: FILETIME,
        dwVolumeSerialNumber: DWORD,
        nFileSizeHigh: DWORD,
        nFileSizeLow: DWORD,
        nNumberOfLinks: DWORD,
        nFileIndexHigh: DWORD,
        nFileIndexLow: DWORD,
    };

    extern "kernel32" fn CreateFileW(
        lpFileName: [*:0]const u16,
        dwDesiredAccess: DWORD,
        dwShareMode: DWORD,
        lpSecurityAttributes: ?*anyopaque,
        dwCreationDisposition: DWORD,
        dwFlagsAndAttributes: DWORD,
        hTemplateFile: ?HANDLE,
    ) callconv(.winapi) HANDLE;
    extern "kernel32" fn CloseHandle(hObject: HANDLE) callconv(.winapi) BOOL;
    extern "kernel32" fn GetFileInformationByHandle(
        hFile: HANDLE,
        info: *BY_HANDLE_FILE_INFORMATION,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn LockFileEx(
        hFile: HANDLE,
        dwFlags: DWORD,
        dwReserved: DWORD,
        nNumberOfBytesToLockLow: DWORD,
        nNumberOfBytesToLockHigh: DWORD,
        lpOverlapped: *OVERLAPPED,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn UnlockFileEx(
        hFile: HANDLE,
        dwReserved: DWORD,
        nNumberOfBytesToUnlockLow: DWORD,
        nNumberOfBytesToUnlockHigh: DWORD,
        lpOverlapped: *OVERLAPPED,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(
        hFile: HANDLE,
        lpBuffer: [*]u8,
        n: DWORD,
        read: ?*DWORD,
        lpOverlapped: ?*OVERLAPPED,
    ) callconv(.winapi) BOOL;
} else struct {};

fn windows_probe(gpa: Allocator, name: []const u8) error{OutOfMemory}!LockProbe {
    comptime assert(is_windows);
    const windows = std.os.windows;
    const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, name) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidUtf8 => return .{ .status = .unknown, .holder_pid = null },
    };
    defer gpa.free(wide);

    const handle = win_lock.CreateFileW(
        wide.ptr,
        win_lock.GENERIC_READ,
        win_lock.FILE_SHARE_READ | win_lock.FILE_SHARE_WRITE,
        null,
        win_lock.OPEN_EXISTING,
        win_lock.FILE_ATTRIBUTE_NORMAL | win_lock.FILE_FLAG_OPEN_REPARSE_POINT,
        null,
    );
    if (handle == windows.INVALID_HANDLE_VALUE) {
        return switch (windows.kernel32.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND => .{ .status = .free, .holder_pid = null },
            else => .{ .status = .unknown, .holder_pid = null },
        };
    }
    defer _ = win_lock.CloseHandle(handle);

    var info: win_lock.BY_HANDLE_FILE_INFORMATION = undefined;
    if (win_lock.GetFileInformationByHandle(handle, &info) == 0) {
        return .{ .status = .unknown, .holder_pid = null };
    }
    const bad_attrs = win_lock.FILE_ATTRIBUTE_DIRECTORY | win_lock.FILE_ATTRIBUTE_REPARSE_POINT;
    if (info.dwFileAttributes & bad_attrs != 0 or info.nNumberOfLinks != 1) {
        return .{ .status = .unknown, .holder_pid = null };
    }

    var lock_ov: win_lock.OVERLAPPED = .{};
    if (win_lock.LockFileEx(
        handle,
        win_lock.LOCKFILE_FAIL_IMMEDIATELY,
        0,
        1,
        0,
        &lock_ov,
    ) != 0) {
        var unlock_ov: win_lock.OVERLAPPED = .{};
        _ = win_lock.UnlockFileEx(handle, 0, 1, 0, &unlock_ov);
        return .{ .status = .free, .holder_pid = null };
    }

    if (windows.kernel32.GetLastError() == .LOCK_VIOLATION) {
        var buf: [HOLDER_BYTES - 1]u8 = undefined;
        var read_ov: win_lock.OVERLAPPED = .{ .Offset = 1 };
        var count: win_lock.DWORD = 0;
        const pid: ?u32 = if (win_lock.ReadFile(
            handle,
            &buf,
            @intCast(buf.len),
            &count,
            &read_ov,
        ) != 0 and count > 0)
            parse_holder_pid(buf[0..count])
        else
            null;
        return .{ .status = .held, .holder_pid = pid };
    }
    return .{ .status = .unknown, .holder_pid = null };
}
