//! The GUI owns one key in the shared global database.
const std = @import("std");
const state_db = @import("state_db");
pub const schema = @import("state.zig");
pub const bridge = @import("state_bridge.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const FILE_BYTES_MAX = schema.MAX_BYTES;
const LOOSE = "state.json";
const SELECT_STATE = "SELECT octet_length(value), CASE WHEN octet_length(value) <= ?1 " ++
    "THEN value END FROM kv WHERE key='state'";

pub const Persistence = @import("persistence.zig").Persistence;
pub const state_root = @import("persistence.zig").state_root;

pub const PRIVATE_DIR: Dir.Permissions = if (@hasDecl(Dir.Permissions, "fromMode"))
    .fromMode(0o700)
else
    .default_dir;
const PRIVATE_FILE: Dir.Permissions = if (@hasDecl(Dir.Permissions, "fromMode"))
    .fromMode(0o600)
else
    .default_file;
pub const Error = error{
    InvalidState,
    UnknownEnum,
    UnsupportedVersion,
    StateTooLarge,
    StateReadFailed,
    StateWriteFailed,
    OutOfMemory,
};
pub const OpenError = Dir.CreateDirPathOpenError || state_db.OpenError || error{
    NameTooLong,
    BadPathName,
};

pub const Store = struct {
    dir: Dir,
    db: ?state_db.Db,

    pub fn open(io: Io, path: []const u8) OpenError!Store {
        if (path.len >= std.fs.max_path_bytes) return error.NameTooLong;
        if (std.mem.findScalar(u8, path, 0) != null) return error.BadPathName;
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const db_path = std.mem.printSentinel(&buffer, "{s}/ymir.db", .{path}, 0) catch
            return error.NameTooLong;
        const dir = try Dir.cwd().createDirPathOpen(io, path, .{ .permissions = PRIVATE_DIR });
        errdefer dir.close(io);
        var refusal: state_db.Refusal = .{};
        const db = state_db.open(.ymir, db_path, .read_write, &refusal) catch |err| blk: {
            // A loose file must not hide a locked, corrupt, or inaccessible database.
            if (dir.statFile(io, "ymir.db", .{ .follow_symlinks = false })) |_| {
                return err;
            } else |stat_err| switch (stat_err) {
                error.FileNotFound => {},
                else => return err,
            }
            std.log.warn("GUI database unavailable ({t}); using state.json", .{err});
            break :blk null;
        };
        return .{ .dir = dir, .db = db };
    }

    pub fn close(store: *Store, io: Io) void {
        if (store.db) |*db| db.close();
        store.dir.close(io);
        store.* = undefined;
    }

    pub fn load(store: *Store, io: Io, arena: Allocator) Error!schema.State {
        if (store.db) |db| {
            if (try database_state(db, arena)) |state| {
                store.retire_seed(io);
                return state;
            }
        }
        const state = (try seed_state(store.dir, io, arena)) orelse return .{};
        if (store.db != null) {
            // Store the validated schema, not ignored fields from the incoming file.
            // Do not retire the seed until the new authoritative copy commits.
            try store.save(io, arena, &state);
            store.retire_seed(io);
        }
        return state;
    }

    fn retire_seed(store: *Store, io: Io) void {
        store.dir.rename(LOOSE, store.dir, LOOSE ++ ".migrated", io) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("GUI state committed; cannot retire {s}: {t}", .{ LOOSE, err }),
        };
    }

    pub fn save(store: *Store, io: Io, gpa: Allocator, state: *const schema.State) Error!void {
        const bytes = try encode(gpa, state);
        defer gpa.free(bytes);
        return store.write(io, bytes);
    }

    /// `bytes`: a state from `encode`.
    pub fn write(store: *Store, io: Io, bytes: []const u8) Error!void {
        if (store.db) |db| return put(io, db, bytes);
        var file = store.dir.createFileAtomic(io, LOOSE, .{
            .replace = true,
            .permissions = PRIVATE_FILE,
        }) catch return error.StateWriteFailed;
        defer file.deinit(io);
        file.file.writeStreamingAll(io, bytes) catch return error.StateWriteFailed;
        file.replace(io) catch return error.StateWriteFailed;
    }
};

pub const StartAtError = error{
    /// The GUI state exists and is damaged or cannot be read.
    StateUnreadable,
    /// The GUI writes its state now and no consistent committed value could be read.
    PreferenceUnavailable,
    OutOfMemory,
};

/// One-shot clients read the committed preference, but never create GUI storage, migrate a
/// seed or create or change a SQLite side file. With no journal data the database is read
/// through an immutable view; while a journal holds data (the GUI runs), through a read-only
/// view of the committed WAL. A read that gets no consistent value is
/// `error.PreferenceUnavailable`, never a silent default.
pub fn start_at(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
) StartAtError!@import("state_settings.zig").StartAt {
    const path = @import("persistence.zig").state_root(arena, io, env) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.StateUnreadable,
    };
    const dir = Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return .launch,
        else => return error.StateUnreadable,
    };
    defer dir.close(io);
    if (dir.statFile(io, "ymir.db", .{ .follow_symlinks = false })) |_| {
        const busy = !journals_empty(dir, io);
        // The URI views refuse a link in any component (macOS /var, /tmp), so they open
        // through the real path of the folder already open.
        const real = dir.realPathFileAlloc(io, ".", arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.StateUnreadable,
        };
        const db_path = try std.fs.path.join(arena, &.{ real, "ymir.db" });
        const db_path_z = try arena.dupeSentinel(u8, db_path, 0);
        const opened = if (busy)
            state_db.Db.open_committed(arena, db_path_z)
        else
            state_db.Db.open_checkpoint(arena, db_path_z);
        var db = opened catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return if (busy) error.PreferenceUnavailable else error.StateUnreadable,
        };
        defer db.close();
        const state = database_state(db, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return if (busy) error.PreferenceUnavailable else error.StateUnreadable,
        };
        if (state) |found| return found.settings.start_at;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.StateUnreadable,
    }
    const seed = seed_state(dir, io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.StateUnreadable,
    };
    return if (seed) |state| state.settings.start_at else .launch;
}

/// True when no journal of ymir.db holds data, so the immutable view is the database.
fn journals_empty(dir: Dir, io: Io) bool {
    for ([_][]const u8{ "ymir.db-wal", "ymir.db-journal" }) |name| {
        const stat = dir.statFile(
            io,
            name,
            .{ .follow_symlinks = false },
        ) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return false,
        };
        if (stat.size != 0) return false;
    }
    return true;
}

fn database_state(db: state_db.Db, arena: Allocator) Error!?schema.State {
    // Check length before SQLite materializes the blob in the result row.
    var row = db.prepare(SELECT_STATE) catch return error.StateReadFailed;
    defer row.finalize();
    row.bind_int(1, FILE_BYTES_MAX) catch return error.StateReadFailed;
    if (row.step() catch return error.StateReadFailed) {
        if (row.column_int(0) > FILE_BYTES_MAX) return error.StateTooLarge;
        return try parse(arena, row.column_blob(1));
    }
    return null;
}

fn seed_state(dir: Dir, io: Io, arena: Allocator) Error!?schema.State {
    const read = dir.readFileAlloc(io, LOOSE, arena, .limited(FILE_BYTES_MAX + 1));
    const bytes = read catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return error.StateTooLarge,
        else => return error.StateReadFailed,
    };
    if (bytes.len > FILE_BYTES_MAX) return error.StateTooLarge;
    return try parse(arena, bytes);
}

pub fn encode(gpa: Allocator, state: *const schema.State) Error![]u8 {
    const bytes = schema.encode(gpa, state) catch |err| switch (err) {
        error.TooLarge => return error.StateTooLarge,
        else => |rest| return rest,
    };
    errdefer gpa.free(bytes);
    if (bytes.len > FILE_BYTES_MAX) return error.StateTooLarge;
    return bytes;
}

pub fn parse(arena: Allocator, bytes: []const u8) Error!schema.State {
    return schema.decode(arena, bytes) catch |err| switch (err) {
        error.TooLarge => error.StateTooLarge,
        else => |rest| rest,
    };
}

fn put(io: Io, db: state_db.Db, bytes: []const u8) Error!void {
    var stmt = db.prepare("INSERT OR REPLACE INTO kv(key,value,at) " ++
        "VALUES('state',?1,?2)") catch return error.StateWriteFailed;
    defer stmt.finalize();
    stmt.bind_blob(1, bytes) catch return error.StateWriteFailed;
    const now_ms = Io.Timestamp.now(io, .real).toMilliseconds();
    stmt.bind_int(2, now_ms) catch return error.StateWriteFailed;
    if (stmt.step() catch return error.StateWriteFailed) return error.StateWriteFailed;
}

test "GUI state bounds a SQLite text value in bytes before materializing it" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var store = try Store.open(io, try tmp.dir.realPathFileAlloc(io, ".", arena));
    defer store.close(io);
    try store.db.?.exec("INSERT INTO kv VALUES('state',CAST(zeroblob(1048577) AS TEXT),0)");
    // SQL length(TEXT) reports zero for a string that begins with NUL.
    var row = try store.db.?.prepare(SELECT_STATE);
    defer row.finalize();
    try row.bind_int(1, FILE_BYTES_MAX);
    try testing.expect(try row.step());
    try testing.expectEqual(FILE_BYTES_MAX + 1, row.column_int(0));
    try testing.expectEqual(.null, row.column_type(1));
    try testing.expectError(error.StateTooLarge, store.load(io, arena));
}

test {
    _ = schema;
    _ = bridge;
    _ = @import("state_store_test.zig");
}
