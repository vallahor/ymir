//! Reads the GUI's `start_at` preference from `ymir.db` (or seed `state.json`) for one-shot CLI
//! runs without importing the GUI state store or schema.
const std = @import("std");
const state_db = @import("state_db");
const paths = @import("state_paths");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;

const FILE_BYTES_MAX = 1 << 20;
const LOOSE = "state.json";
const SELECT_STATE = "SELECT octet_length(value), CASE WHEN octet_length(value) <= ?1 " ++
    "THEN value END FROM kv WHERE key='state'";

pub const StartAt = enum {
    launch,
    git_root,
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
) StartAtError!StartAt {
    const path = state_root(arena, io, env) catch |err| switch (err) {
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
        const found = database_start_at(db, arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return if (busy) error.PreferenceUnavailable else error.StateUnreadable,
        };
        if (found) |pref| return pref;
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.StateUnreadable,
    }
    const seed = seed_start_at(dir, io, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.StateUnreadable,
    };
    return seed orelse .launch;
}

fn state_root(
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
) (paths.Error || Dir.RealPathFileAllocError)![]const u8 {
    const override = paths.state_override(null, env);
    const folders: paths.Folders = if (override == null)
        try paths.native_folders(arena, env)
    else
        .{ .home = "" };
    const cwd = if (override != null and !paths.is_absolute(.native, override.?))
        try Dir.cwd().realPathFileAlloc(io, ".", arena)
    else
        "";
    return (try paths.state_layout(arena, .native, folders, override, cwd)).root;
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

const ReadError = error{ StateUnreadable, OutOfMemory };

fn database_start_at(db: state_db.Db, arena: Allocator) ReadError!?StartAt {
    var row = db.prepare(SELECT_STATE) catch return error.StateUnreadable;
    defer row.finalize();
    row.bind_int(1, FILE_BYTES_MAX) catch return error.StateUnreadable;
    if (row.step() catch return error.StateUnreadable) {
        if (row.column_int(0) > FILE_BYTES_MAX) return error.StateUnreadable;
        return try parse_start_at(arena, row.column_blob(1));
    }
    return null;
}

fn seed_start_at(dir: Dir, io: Io, arena: Allocator) ReadError!?StartAt {
    const read = dir.readFileAlloc(io, LOOSE, arena, .limited(FILE_BYTES_MAX + 1));
    const bytes = read catch |err| switch (err) {
        error.FileNotFound => return null,
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.StateUnreadable,
    };
    if (bytes.len > FILE_BYTES_MAX) return error.StateUnreadable;
    return try parse_start_at(arena, bytes);
}

fn parse_start_at(arena: Allocator, bytes: []const u8) ReadError!StartAt {
    const parse_res = std.json.parseFromSlice(std.json.Value, arena, bytes, .{});
    const parsed = parse_res catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.StateUnreadable,
    };
    const root = switch (parsed.value) {
        .object => |obj| obj,
        else => return error.StateUnreadable,
    };
    if (root.get("version")) |v| {
        if (v != .integer or v.integer != 1) return error.StateUnreadable;
    }
    const settings_val = root.get("settings") orelse return .launch;
    const settings = switch (settings_val) {
        .object => |obj| obj,
        else => return error.StateUnreadable,
    };
    const pref_val = settings.get("start_at") orelse return .launch;
    if (pref_val != .string) return error.StateUnreadable;
    return std.meta.stringToEnum(StartAt, pref_val.string) orelse error.StateUnreadable;
}
