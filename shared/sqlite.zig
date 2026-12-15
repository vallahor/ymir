//! A thin binding of the SQLite C API: only the calls the stores use.
//!
//! The declarations follow the SQLite C interface (https://sqlite.org/c3ref/intro.html).
//! They are written by hand, not translated from sqlite3.h, so the build needs no header.

const std = @import("std");
const assert = std.debug.assert;

const c = struct {
    const sqlite3 = opaque {};
    const sqlite3_stmt = opaque {};

    const OK = 0;
    const ROW = 100;
    const DONE = 101;

    const OPEN_READONLY: c_int = 0x00000001;
    const OPEN_READWRITE: c_int = 0x00000002;
    const OPEN_CREATE: c_int = 0x00000004;
    const OPEN_FULLMUTEX: c_int = 0x00010000;
    const OPEN_NOFOLLOW: c_int = 0x01000000;
    const OPEN_URI: c_int = 0x00000040;
    const PREPARE_NO_VTAB: c_uint = 0x04;

    const INTEGER = 1;
    const FLOAT = 2;
    const TEXT = 3;
    const BLOB = 4;
    const NULL = 5;

    /// SQLITE_TRANSIENT: SQLite copies the bound bytes before the bind call returns.
    /// The C type is a function pointer with the value -1; the parameter is declared as
    /// `isize` below, because a function pointer of -1 is not a valid Zig pointer and both
    /// pass in the same integer register.
    const TRANSIENT: isize = -1;

    extern fn sqlite3_libversion() [*:0]const u8;
    extern fn sqlite3_libversion_number() c_int;
    extern fn sqlite3_open_v2(
        filename: [*:0]const u8,
        db: *?*sqlite3,
        flags: c_int,
        vfs: ?[*:0]const u8,
    ) c_int;
    extern fn sqlite3_close_v2(db: *sqlite3) c_int;
    extern fn sqlite3_db_filename(*sqlite3, [*:0]const u8) ?[*:0]const u8;
    extern fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
    extern fn sqlite3_busy_timeout(db: *sqlite3, ms: c_int) c_int;
    extern fn sqlite3_sleep(ms: c_int) c_int;
    extern fn sqlite3_exec(
        db: *sqlite3,
        sql: [*:0]const u8,
        callback: ?*const anyopaque,
        context: ?*anyopaque,
        error_message: ?*?[*:0]u8,
    ) c_int;
    extern fn sqlite3_changes64(db: *sqlite3) i64;
    extern fn sqlite3_get_autocommit(db: *sqlite3) c_int;
    extern fn sqlite3_last_insert_rowid(db: *sqlite3) i64;
    extern fn sqlite3_prepare_v2(
        db: *sqlite3,
        sql: [*]const u8,
        sql_len: c_int,
        statement: *?*sqlite3_stmt,
        tail: ?*?[*]const u8,
    ) c_int;
    extern fn sqlite3_prepare_v3(
        db: *sqlite3,
        sql: [*]const u8,
        sql_len: c_int,
        flags: c_uint,
        statement: *?*sqlite3_stmt,
        tail: *?[*]const u8,
    ) c_int;
    extern fn sqlite3_stmt_readonly(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_set_authorizer(
        db: *sqlite3,
        callback: ?Authorize,
        context: ?*anyopaque,
    ) c_int;
    extern fn sqlite3_limit(db: *sqlite3, category: c_int, value: c_int) c_int;
    extern fn sqlite3_finalize(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_reset(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_clear_bindings(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_step(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_db_handle(statement: *sqlite3_stmt) *sqlite3;
    extern fn sqlite3_bind_parameter_count(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_bind_null(statement: *sqlite3_stmt, index: c_int) c_int;
    extern fn sqlite3_bind_int64(statement: *sqlite3_stmt, index: c_int, value: i64) c_int;
    extern fn sqlite3_bind_double(statement: *sqlite3_stmt, index: c_int, value: f64) c_int;
    extern fn sqlite3_bind_text(
        statement: *sqlite3_stmt,
        index: c_int,
        text: [*]const u8,
        len: c_int,
        destructor: isize,
    ) c_int;
    extern fn sqlite3_bind_blob(
        statement: *sqlite3_stmt,
        index: c_int,
        bytes: ?*const anyopaque,
        len: c_int,
        destructor: isize,
    ) c_int;
    extern fn sqlite3_column_count(statement: *sqlite3_stmt) c_int;
    extern fn sqlite3_column_name(statement: *sqlite3_stmt, column: c_int) ?[*:0]const u8;
    extern fn sqlite3_column_type(statement: *sqlite3_stmt, column: c_int) c_int;
    extern fn sqlite3_column_int64(statement: *sqlite3_stmt, column: c_int) i64;
    extern fn sqlite3_column_double(statement: *sqlite3_stmt, column: c_int) f64;
    extern fn sqlite3_column_text(statement: *sqlite3_stmt, column: c_int) ?[*]const u8;
    extern fn sqlite3_column_blob(statement: *sqlite3_stmt, column: c_int) ?[*]const u8;
    extern fn sqlite3_column_bytes(statement: *sqlite3_stmt, column: c_int) c_int;
    extern fn sqlite3_db_mutex(db: *sqlite3) ?*anyopaque;
    extern fn sqlite3_mutex_enter(mutex: ?*anyopaque) void;
    extern fn sqlite3_mutex_leave(mutex: ?*anyopaque) void;
    extern fn sqlite3_progress_handler(
        db: *sqlite3,
        instructions: c_int,
        callback: ?*const fn (context: ?*anyopaque) callconv(.c) c_int,
        context: ?*anyopaque,
    ) void;
};

/// One error per primary result code that a caller can act on; the rest is `Sqlite`.
/// `Db.error_message` gives the text of the last failure on that connection.
pub const Error = error{
    Sqlite,
    Busy,
    Locked,
    NoMemory,
    ReadOnly,
    Interrupted,
    IoFailed,
    Corrupt,
    Full,
    CantOpen,
    Constraint,
    Mismatch,
    Misuse,
    Range,
    NotADatabase,
    TooBig,
    Authorization,
    ExtraStatement,
};

fn check(code: c_int) Error!void {
    if (code == c.OK) return;
    // Extended codes keep the primary code in the low byte.
    return switch (code & 0xff) {
        5 => error.Busy,
        6 => error.Locked,
        7 => error.NoMemory,
        8 => error.ReadOnly,
        9 => error.Interrupted,
        10 => error.IoFailed,
        11 => error.Corrupt,
        13 => error.Full,
        14 => error.CantOpen,
        18 => error.TooBig,
        19 => error.Constraint,
        20 => error.Mismatch,
        23 => error.Authorization,
        21 => error.Misuse,
        25 => error.Range,
        26 => error.NotADatabase,
        else => error.Sqlite,
    };
}

/// The runtime library version, for example "3.51.0".
pub fn library_version() []const u8 {
    return std.mem.span(c.sqlite3_libversion());
}

pub fn library_version_number() c_int {
    return c.sqlite3_libversion_number();
}

/// Suspends the calling thread for at least `ms` milliseconds.
pub fn sleep_ms(ms: u31) void {
    _ = c.sqlite3_sleep(ms);
}

pub const OpenMode = enum {
    read_only,
    /// As `read_only`, and a symbolic link in the path is refused.
    read_only_no_follow,
    read_write,
    read_write_create,
    /// As `read_write_create`, and a symbolic link in the path is refused.
    read_write_create_no_follow,
};

/// The longest statement text `prepare` accepts; SQLite takes the length as a C int.
pub const SQL_BYTES_MAX: u32 = std.math.maxInt(i32);

/// The virtual machine instructions between two checks of an `Interrupt`.
const INTERRUPT_INSTRUCTIONS: c_int = 1000;

/// What stops a long statement from another thread. `io`: the cancelation of the task that
/// runs the statement; `flag`: set by another thread. A stopped statement fails with
/// error.Interrupted.
pub const Interrupt = struct {
    io: ?std.Io = null,
    flag: ?*const std.atomic.Value(bool) = null,

    pub fn requested(interrupt: *const Interrupt) bool {
        if (interrupt.flag) |flag| {
            if (flag.load(.acquire)) return true;
        }
        const io = interrupt.io orelse return false;
        io.checkCancel() catch |err| switch (err) {
            error.Canceled => {
                // Keep the request: the task's next cancelation point sees it too.
                io.recancel();
                return true;
            },
        };
        return false;
    }

    fn progress(context: ?*anyopaque) callconv(.c) c_int {
        const interrupt: *const Interrupt = @ptrCast(@alignCast(context.?));
        return @intFromBool(interrupt.requested());
    }
};

/// See SQLite's authorizer action codes. The strings are borrowed for the callback.
pub const Authorize = *const fn (
    context: ?*anyopaque,
    action: c_int,
    first: ?[*:0]const u8,
    second: ?[*:0]const u8,
    database: ?[*:0]const u8,
    origin: ?[*:0]const u8,
) callconv(.c) c_int;

pub const Db = struct {
    /// The C handle, owned by this value until `close`.
    handle: *c.sqlite3,

    /// Opens a connection in full mutex mode: the system SQLite is built with
    /// SQLITE_THREADSAFE=2, where one connection used by two threads crashes.
    pub fn open(path: [:0]const u8, mode: OpenMode) Error!Db {
        const flags: c_int = c.OPEN_FULLMUTEX | switch (mode) {
            .read_only => c.OPEN_READONLY,
            .read_only_no_follow => c.OPEN_READONLY | c.OPEN_NOFOLLOW,
            .read_write => c.OPEN_READWRITE,
            .read_write_create => c.OPEN_READWRITE | c.OPEN_CREATE,
            .read_write_create_no_follow => c.OPEN_READWRITE | c.OPEN_CREATE | c.OPEN_NOFOLLOW,
        };
        return open_flags(path, flags);
    }

    /// A private workspace that also interprets read-only URI filenames in ATTACH.
    pub fn open_workspace() Error!Db {
        const flags = c.OPEN_FULLMUTEX | c.OPEN_READWRITE | c.OPEN_CREATE | c.OPEN_URI;
        return open_flags(":memory:", flags);
    }

    /// Opens an existing file read-only without following symbolic links.
    pub fn open_read_only_no_follow(path: [:0]const u8) Error!Db {
        return open_flags(path, c.OPEN_FULLMUTEX | c.OPEN_READONLY | c.OPEN_NOFOLLOW);
    }

    /// A read-only view of a checkpointed database. The caller checks that no journal
    /// contains newer data. The path is a filename, never caller-supplied URI options.
    pub fn open_checkpoint(
        arena: std.mem.Allocator,
        path: [:0]const u8,
    ) (Error || error{OutOfMemory})!Db {
        return open_uri(arena, path, "?immutable=1");
    }

    /// A read-only view of the committed data of a database in WAL mode while its writer
    /// runs: the WAL index is read from a read-only `-shm` and rebuilt in memory, so no file
    /// is made or changed. A missing `-shm` or a hot rollback journal is an error.
    pub fn open_committed(
        arena: std.mem.Allocator,
        path: [:0]const u8,
    ) (Error || error{OutOfMemory})!Db {
        return open_uri(arena, path, "?mode=ro&readonly_shm=1");
    }

    /// `path` as a URI filename with `query`: the path is a filename, never URI options.
    fn open_uri(
        arena: std.mem.Allocator,
        path: [:0]const u8,
        query: []const u8,
    ) (Error || error{OutOfMemory})!Db {
        var uri: std.ArrayList(u8) = .empty;
        defer uri.deinit(arena);
        try uri.appendSlice(arena, "file:");
        for (path) |byte| switch (byte) {
            '%' => try uri.appendSlice(arena, "%25"),
            '?' => try uri.appendSlice(arena, "%3F"),
            '#' => try uri.appendSlice(arena, "%23"),
            else => try uri.append(arena, byte),
        };
        try uri.appendSlice(arena, query);
        try uri.append(arena, 0);
        return open_flags(
            uri.items[0 .. uri.items.len - 1 :0],
            c.OPEN_FULLMUTEX | c.OPEN_READONLY | c.OPEN_NOFOLLOW | c.OPEN_URI,
        );
    }

    fn open_flags(path: [:0]const u8, flags: c_int) Error!Db {
        var handle: ?*c.sqlite3 = null;
        const code = c.sqlite3_open_v2(path.ptr, &handle, flags, null);
        if (code != c.OK) {
            // SQLite returns a handle even on most failures; it must still be closed.
            if (handle) |h| _ = c.sqlite3_close_v2(h);
            try check(code);
            unreachable;
        }
        return .{ .handle = handle orelse return error.NoMemory };
    }

    /// Closes the connection. Statements that are still open keep it alive until they
    /// are finalized (sqlite3_close_v2), so close never fails.
    pub fn close(db: *Db) void {
        const code = c.sqlite3_close_v2(db.handle);
        assert(code == c.OK);
        db.* = undefined;
    }

    /// The main database's file name, or an empty slice for an in-memory database.
    pub fn filename(db: Db) []const u8 {
        return if (c.sqlite3_db_filename(db.handle, "main")) |name| std.mem.span(name) else "";
    }

    /// The message of the last failed call on this connection. Valid until the next call.
    pub fn error_message(db: Db) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(db.handle));
    }

    /// Statements on this connection stop when `interrupt` asks for it. `interrupt` must
    /// stay valid until the connection closes.
    pub fn interrupt_with(db: Db, interrupt: *const Interrupt) void {
        c.sqlite3_progress_handler(
            db.handle,
            INTERRUPT_INSTRUCTIONS,
            Interrupt.progress,
            @constCast(interrupt),
        );
    }

    pub fn progress_handler(
        db: Db,
        instructions: u31,
        callback: *const fn (?*anyopaque) callconv(.c) c_int,
        context: *anyopaque,
    ) void {
        c.sqlite3_progress_handler(db.handle, instructions, callback, context);
    }

    pub fn busy_timeout(db: Db, timeout_ms: u31) Error!void {
        try check(c.sqlite3_busy_timeout(db.handle, timeout_ms));
    }

    /// Runs one or more statements that take no parameters and return no rows.
    pub fn exec(db: Db, sql: [:0]const u8) Error!void {
        try check(c.sqlite3_exec(db.handle, sql.ptr, null, null, null));
    }

    /// Compiles the first statement of `sql`.
    pub fn prepare(db: Db, sql: []const u8) Error!Statement {
        if (sql.len > SQL_BYTES_MAX) return error.TooBig;
        var handle: ?*c.sqlite3_stmt = null;
        try check(c.sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &handle, null));
        // An empty or comment-only text compiles to no statement.
        return .{ .handle = handle orelse return error.Misuse };
    }

    /// Use only on a private connection. The policy stays active during automatic reprepare.
    pub fn set_authorizer(db: Db, callback: ?Authorize, context: ?*anyopaque) Error!void {
        try check(c.sqlite3_set_authorizer(db.handle, callback, context));
    }

    /// Bounds the bytes of a string, blob, or row on this connection.
    pub fn limit_value_bytes(db: Db, bytes: u31) void {
        _ = c.sqlite3_limit(db.handle, 0, bytes); // SQLITE_LIMIT_LENGTH
    }

    /// Prepares exactly one read-only statement with virtual tables disabled. The connection must
    /// also have an authorizer: SQLite calls some operations read-only even though they change
    /// connection state.
    pub fn prepare_read(db: Db, sql: [:0]const u8) Error!Statement {
        return db.prepare_read_options(sql, false);
    }

    /// Prepares exactly one read-only statement, optionally allowing authorizer-checked virtual
    /// tables (such as SQLite's built-in read-only `json_each`).
    pub fn prepare_read_options(db: Db, sql: [:0]const u8, allow_vtab: bool) Error!Statement {
        if (sql.len >= SQL_BYTES_MAX) return error.TooBig;
        if (std.mem.findScalar(u8, sql, 0) != null) return error.Misuse;
        var handle: ?*c.sqlite3_stmt = null;
        var tail: ?[*]const u8 = null;
        const flags: c_uint = if (allow_vtab) 0 else c.PREPARE_NO_VTAB;
        try check(c.sqlite3_prepare_v3(
            db.handle,
            sql.ptr,
            @intCast(sql.len + 1),
            flags,
            &handle,
            &tail,
        ));
        var statement: Statement = .{ .handle = handle orelse return error.Misuse };
        errdefer statement.finalize();
        if (c.sqlite3_stmt_readonly(statement.handle) == 0) return error.ReadOnly;
        const offset = @intFromPtr(tail.?) - @intFromPtr(sql.ptr);
        try check_sql_tail(sql[offset..]);
        return statement;
    }

    pub fn changes(db: Db) i64 {
        return c.sqlite3_changes64(db.handle);
    }

    pub fn last_insert_rowid(db: Db) i64 {
        return c.sqlite3_last_insert_rowid(db.handle);
    }

    /// PRAGMA user_version: the schema version that every store checks on open.
    pub fn user_version(db: Db) Error!u32 {
        var statement = try db.prepare("PRAGMA user_version");
        defer statement.finalize();
        const has_row = try statement.step();
        assert(has_row);
        const version = statement.column_int(0);
        if (version < 0) return error.Mismatch;
        return std.math.cast(u32, version) orelse error.Mismatch;
    }

    /// Takes the connection's own mutex, the one every SQLite call on it takes. In full
    /// mutex mode it is recursive, so the holder's own calls go on while another thread's
    /// calls wait: hold it around a multi-statement transaction, so that no statement of
    /// another thread lands inside it and its ROLLBACK undoes none of theirs.
    pub fn lock(db: Db) void {
        c.sqlite3_mutex_enter(c.sqlite3_db_mutex(db.handle));
    }

    pub fn unlock(db: Db) void {
        c.sqlite3_mutex_leave(c.sqlite3_db_mutex(db.handle));
    }

    /// Pins one read snapshot across statements on a shared connection. End with rollback.
    pub fn begin_read(db: Db) Error!void {
        db.lock();
        db.exec("BEGIN") catch |err| {
            db.unlock();
            return err;
        };
    }

    /// Locks the connection and starts a write transaction. End it with `commit` or
    /// `rollback`. On an error from `commit`, the caller must still roll back.
    pub fn begin_immediate(db: Db) Error!void {
        db.lock();
        db.exec("BEGIN IMMEDIATE") catch |err| {
            db.unlock();
            return err;
        };
    }

    /// Unlocks on success only. On error, `rollback` cleans up and unlocks once.
    pub fn commit(db: Db) Error!void {
        try db.exec("COMMIT");
        db.unlock();
    }

    pub fn rollback(db: Db) void {
        defer db.unlock();
        db.rollback_open();
    }

    /// Rolls back the open transaction. A failed statement may already have ended it;
    /// nothing is left to roll back then.
    fn rollback_open(db: Db) void {
        if (c.sqlite3_get_autocommit(db.handle) != 0) return;
        db.exec("ROLLBACK") catch |err| std.log.warn("sqlite: the rollback failed: {t}", .{err});
    }

    /// A transaction is open on the connection: it is not in autocommit mode.
    pub fn in_transaction(db: Db) bool {
        return c.sqlite3_get_autocommit(db.handle) == 0;
    }

    pub fn set_user_version(db: Db, version: u32) Error!void {
        var buffer: [48]u8 = undefined;
        const sql = std.fmt.bufPrintSentinel(
            &buffer,
            "PRAGMA user_version = {d}",
            .{version},
            0,
        ) catch
            unreachable;
        try db.exec(sql);
    }
};

// Match SQLite's trailing whitespace and comments without compiling a second statement.
fn check_sql_tail(tail: []const u8) Error!void {
    var rest = tail;
    while (rest.len != 0) {
        switch (rest[0]) {
            ' ', '\t', '\n', '\r', 0x0c, ';' => rest = rest[1..],
            '-' => {
                if (!std.mem.startsWith(u8, rest, "--")) return error.ExtraStatement;
                const newline = std.mem.findScalar(u8, rest, '\n') orelse return;
                rest = rest[newline + 1 ..];
            },
            '/' => {
                if (!std.mem.startsWith(u8, rest, "/*")) return error.ExtraStatement;
                const end = std.mem.find(u8, rest[2..], "*/") orelse return;
                rest = rest[end + 4 ..];
            },
            else => return error.ExtraStatement,
        }
    }
}

pub const ColumnType = enum { integer, float, text, blob, null };

/// A compiled statement. Parameter and column indexes are 1-based for binds and
/// 0-based for columns, as in the C API.
pub const Statement = struct {
    handle: *c.sqlite3_stmt,

    pub fn finalize(statement: *Statement) void {
        // The return value repeats the last step error, which the caller already got.
        _ = c.sqlite3_finalize(statement.handle);
        statement.* = undefined;
    }

    /// Makes the statement ready to run again; the bindings stay.
    pub fn reset(statement: Statement) void {
        // The return value repeats the last step error, which the caller already got.
        _ = c.sqlite3_reset(statement.handle);
    }

    pub fn clear_bindings(statement: Statement) void {
        const code = c.sqlite3_clear_bindings(statement.handle);
        assert(code == c.OK);
    }

    /// Runs one step: true when a row is ready, false when the statement is done.
    pub fn step(statement: Statement) Error!bool {
        const code = c.sqlite3_step(statement.handle);
        if (code == c.ROW) return true;
        if (code == c.DONE) return false;
        try check(code);
        unreachable;
    }

    /// The message of the last failed call on the statement's connection.
    pub fn error_message(statement: Statement) []const u8 {
        return std.mem.span(c.sqlite3_errmsg(c.sqlite3_db_handle(statement.handle)));
    }

    pub fn parameter_count(statement: Statement) u32 {
        return @intCast(c.sqlite3_bind_parameter_count(statement.handle));
    }

    fn parameter(statement: Statement, index: u32) c_int {
        assert(index >= 1);
        assert(index <= c.sqlite3_bind_parameter_count(statement.handle));
        return @intCast(index);
    }

    pub fn bind_null(statement: Statement, index: u32) Error!void {
        try check(c.sqlite3_bind_null(statement.handle, statement.parameter(index)));
    }

    pub fn bind_int(statement: Statement, index: u32, value: i64) Error!void {
        try check(c.sqlite3_bind_int64(statement.handle, statement.parameter(index), value));
    }

    pub fn bind_float(statement: Statement, index: u32, value: f64) Error!void {
        try check(c.sqlite3_bind_double(statement.handle, statement.parameter(index), value));
    }

    /// SQLite copies the text, so `text` may be freed after the call.
    pub fn bind_text(statement: Statement, index: u32, text: []const u8) Error!void {
        if (text.len > std.math.maxInt(i32)) return error.TooBig;
        try check(c.sqlite3_bind_text(
            statement.handle,
            statement.parameter(index),
            text.ptr,
            @intCast(text.len),
            c.TRANSIENT,
        ));
    }

    /// SQLite copies the bytes, so `bytes` may be freed after the call.
    pub fn bind_blob(statement: Statement, index: u32, bytes: []const u8) Error!void {
        if (bytes.len > std.math.maxInt(i32)) return error.TooBig;
        try check(c.sqlite3_bind_blob(
            statement.handle,
            statement.parameter(index),
            bytes.ptr,
            @intCast(bytes.len),
            c.TRANSIENT,
        ));
    }

    /// The number of columns of a result row.
    pub fn column_count(statement: Statement) u32 {
        return @intCast(c.sqlite3_column_count(statement.handle));
    }

    /// The name of a result column, valid until reprepare or finalization.
    pub fn column_name(statement: Statement, index: u32) []const u8 {
        const name = c.sqlite3_column_name(statement.handle, statement.column(index)) orelse
            return "";
        return std.mem.span(name);
    }

    fn column(statement: Statement, index: u32) c_int {
        assert(index < c.sqlite3_column_count(statement.handle));
        return @intCast(index);
    }

    pub fn column_type(statement: Statement, index: u32) ColumnType {
        return switch (c.sqlite3_column_type(statement.handle, statement.column(index))) {
            c.INTEGER => .integer,
            c.FLOAT => .float,
            c.TEXT => .text,
            c.BLOB => .blob,
            c.NULL => .null,
            else => unreachable,
        };
    }

    pub fn column_int(statement: Statement, index: u32) i64 {
        return c.sqlite3_column_int64(statement.handle, statement.column(index));
    }

    pub fn column_float(statement: Statement, index: u32) f64 {
        return c.sqlite3_column_double(statement.handle, statement.column(index));
    }

    /// The text of a column, valid until the next step, reset or finalize.
    /// NULL reads as an empty slice.
    pub fn column_text(statement: Statement, index: u32) []const u8 {
        const i = statement.column(index);
        const ptr = c.sqlite3_column_text(statement.handle, i) orelse return "";
        // The length is read after the pointer, as the C API requires.
        const len: usize = @intCast(c.sqlite3_column_bytes(statement.handle, i));
        return ptr[0..len];
    }

    /// The bytes of a column, valid until the next step, reset or finalize.
    /// NULL and an empty blob read as an empty slice.
    pub fn column_blob(statement: Statement, index: u32) []const u8 {
        const i = statement.column(index);
        const ptr = c.sqlite3_column_blob(statement.handle, i) orelse return "";
        const len: usize = @intCast(c.sqlite3_column_bytes(statement.handle, i));
        return ptr[0..len];
    }
};
