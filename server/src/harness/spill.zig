//! Spill files: the whole text of a tool result that was cut, a background job's whole output
//! and a gate runner step's log and exit file. They live in the session's spill folder
//! `<temp>/ymir-out/<session id>`, outside the project. The root `ymir-out` must be this
//! user's own closed folder; else nothing spills. A prune at a runner's start removes a
//! session folder whose newest file is older than SPILL_DAYS: a session used within the week
//! keeps all its files.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;
const private = @import("../store/private.zig");
const secret_mask = @import("../agent/secret_mask.zig");

/// Days a session's spill folder is kept after its newest file.
pub const SPILL_DAYS: u32 = 7;
/// The folder of the session spill folders, in the temp folder.
pub const ROOT_FOLDER = "ymir-out";
/// A spill file is open to its owner only: it can hold a command's secrets.
pub const FILE_PERMISSIONS: Io.File.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    .fromMode(0o600);
/// The most folder entries one prune looks at, per folder.
const ENTRIES_MAX: u32 = 10_000;

pub const Spill = struct {
    io: Io,
    dir: []const u8,
    /// A number in the file names that keeps runs apart.
    run: u64,
    number: std.atomic.Value(u64) = .init(0),
    /// The secret values masked in each file besides the shapes; null: the shapes only. Must
    /// outlive the spill.
    secrets: ?*secret_mask.Known = null,

    /// Writes `bytes`, its secrets masked, to a new spill file named for `kind`. The path is in
    /// `arena`; null when the harness has no spill folder or the file could not be written (the
    /// cut then names no file).
    pub fn write(
        spill: *Spill,
        arena: std.mem.Allocator,
        kind: []const u8,
        bytes: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        assert(kind.len > 0);
        if (spill.dir.len == 0) return null;
        const number = spill.number.fetchAdd(1, .monotonic) + 1;
        const path = try arena.print(
            "{s}{c}{s}-{d}-{d}.log",
            .{ spill.dir, std.fs.path.sep, kind, spill.run, number },
        );
        return spill.store(arena, path, bytes);
    }

    /// Writes `bytes`, its secrets masked, to a new spill file `<name>-<hex>.txt`, the name a
    /// command's spill file has: `name` is the call's spill name (`Procs.SpillName`). The path
    /// is in `arena`; null as for `write`.
    pub fn write_call(
        spill: *Spill,
        arena: std.mem.Allocator,
        name: []const u8,
        bytes: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        assert(name.len > 0);
        if (spill.dir.len == 0) return null;
        const number = spill.number.fetchAdd(1, .monotonic) + 1;
        const now = Io.Timestamp.now(spill.io, .real).nanoseconds;
        const stamp: u64 = @intCast(@max(0, now));
        const path = try arena.print(
            "{s}{c}{s}-{x}.txt",
            .{ spill.dir, std.fs.path.sep, name, stamp +% number },
        );
        return spill.store(arena, path, bytes);
    }

    fn store(
        spill: *Spill,
        arena: std.mem.Allocator,
        path: []const u8,
        bytes: []const u8,
    ) error{OutOfMemory}!?[]const u8 {
        const masked = try secret_mask.replace(arena, bytes, spill.secrets);
        Io.Dir.cwd().createDirPath(spill.io, spill.dir) catch |err| return lost(path, err);
        Io.Dir.cwd().writeFile(
            spill.io,
            .{
                .sub_path = path,
                .data = masked.text,
                .flags = .{ .permissions = FILE_PERMISSIONS },
            },
        ) catch |err| return lost(path, err);
        return path;
    }

    const WriteError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;

    fn lost(path: []const u8, err: WriteError) ?[]const u8 {
        std.log.debug("spill: {s}: {t}", .{ path, err });
        return null;
    }
};

/// The root of the spill folders in temp folder `temp`, in `arena`: `<temp>/ymir-out`, made
/// when it is missing. "" when it is not this user's own closed folder.
pub fn root_of(arena: std.mem.Allocator, io: Io, temp: []const u8) error{OutOfMemory}![]const u8 {
    const root = try std.fs.path.join(arena, &.{ temp, ROOT_FOLDER });
    return if (private_folder(arena, io, root)) root else "";
}

/// The spill folder of session `session` in root `root` (`root_of`), in `arena`. "" when
/// there is no root: then nothing spills.
pub fn session_folder(
    arena: std.mem.Allocator,
    root: []const u8,
    session: []const u8,
) error{OutOfMemory}![]const u8 {
    if (root.len == 0) return "";
    return std.fs.path.join(arena, &.{ root, session });
}

/// Makes folder `path` (mode 0700 on POSIX) when it is missing. True when it is a folder, not a
/// link, of this user and closed to group and others. A folder of another user, or one open to
/// others, is refused, never changed. On Windows the temp folder is the user's own.
fn private_folder(arena: std.mem.Allocator, io: Io, path: []const u8) bool {
    if (builtin.os.tag == .windows) {
        Io.Dir.cwd().createDirPath(io, path) catch return false;
        return true;
    }
    const path_z = arena.dupeSentinel(u8, path, 0) catch return false;
    // EEXIST: another runner made it meanwhile; the check below decides.
    _ = std.c.mkdir(path_z, 0o700);
    return private.own_closed_folder(path_z);
}

/// Removes the session folders in `root` whose newest file was last changed more than
/// SPILL_DAYS before `now`, and the loose files that old. Gives the count removed; a root that
/// does not exist has none.
pub fn prune(io: Io, root: []const u8, now: Io.Timestamp) u32 {
    if (root.len == 0) return 0;
    var folder = Io.Dir.cwd().openDir(io, root, .{ .iterate = true }) catch return 0;
    defer folder.close(io);
    const before = now.nanoseconds - @as(i96, SPILL_DAYS) * std.time.ns_per_day;
    var entries = folder.iterate();
    var removed: u32 = 0;
    var seen: u32 = 0;
    while (seen < ENTRIES_MAX) : (seen += 1) {
        const entry = (entries.next(io) catch break) orelse break;
        const stat = folder.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        const newest = switch (entry.kind) {
            .directory => newest_in(io, folder, entry.name, stat.mtime.nanoseconds) orelse continue,
            else => stat.mtime.nanoseconds,
        };
        if (newest >= before) continue;
        switch (entry.kind) {
            .directory => folder.deleteTree(io, entry.name) catch continue,
            else => folder.deleteFile(io, entry.name) catch continue,
        }
        removed += 1;
    }
    return removed;
}

/// The newest change time of the entries of folder `name` in `parent`; `folder_ns` (the
/// folder's own time) when it is empty; null when the folder does not open.
fn newest_in(io: Io, parent: Io.Dir, name: []const u8, folder_ns: i96) ?i96 {
    var folder = parent.openDir(io, name, .{ .iterate = true }) catch return null;
    defer folder.close(io);
    var newest: ?i96 = null;
    var entries = folder.iterate();
    var seen: u32 = 0;
    while (seen < ENTRIES_MAX) : (seen += 1) {
        const entry = (entries.next(io) catch return null) orelse break;
        const stat = folder.statFile(io, entry.name, .{ .follow_symlinks = false }) catch continue;
        newest = @max(newest orelse stat.mtime.nanoseconds, stat.mtime.nanoseconds);
    }
    return newest orelse folder_ns;
}

const testing = std.testing;

test "harness spill: the session folder is <temp>/ymir-out/<session>; the prune removes a folder whose newest file is older than SPILL_DAYS" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try root_of(arena, io, temp);
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ temp, ROOT_FOLDER }), root);
    const recent = try session_folder(arena, root, "s_recent");
    try testing.expectEqualStrings(try std.fs.path.join(arena, &.{ root, "s_recent" }), recent);
    try testing.expectEqualStrings("", try session_folder(arena, "", "s_recent"));

    var spill: Spill = .{ .io = io, .dir = recent, .run = 7 };
    const path = (try spill.write(arena, "tool", "whole text")).?;
    try testing.expect(std.mem.endsWith(u8, path, "tool-7-1.log"));
    // A folder whose newest file is eight days old, with an older file in it.
    const now = Io.Timestamp.now(io, .real);
    const old = try session_folder(arena, root, "s_old");
    var old_spill: Spill = .{ .io = io, .dir = old, .run = 1 };
    for ([_]i96{ 9, 8 }) |days| {
        const old_path = (try old_spill.write(arena, "tool", "old text")).?;
        var file = try Io.Dir.cwd().openFile(io, old_path, .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(
            io,
            .{ .modify_timestamp = .{
                .new = .{ .nanoseconds = now.nanoseconds - days * std.time.ns_per_day },
            } },
        );
    }
    try testing.expectEqual(@as(u32, 1), prune(io, root, now));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, old, .{}));
    try testing.expectEqualStrings(
        "whole text",
        try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)),
    );
    // Six days on the recent folder stays; eight days on it goes too.
    try testing.expectEqual(
        @as(u32, 0),
        prune(io, root, .{ .nanoseconds = now.nanoseconds + 6 * std.time.ns_per_day }),
    );
    try testing.expectEqual(
        @as(u32, 1),
        prune(io, root, .{ .nanoseconds = now.nanoseconds + 8 * std.time.ns_per_day }),
    );
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, recent, .{}));
    try testing.expectEqual(@as(u32, 0), prune(io, "/no/such/ymir/folder", now));
}

test "harness spill: a spill file holds the text with its secrets masked" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var known: secret_mask.Known = .{};
    defer known.deinit(testing.allocator);
    try known.add(testing.allocator, "hunter2" ++ "xyz", "my_key");
    known.sort();
    var spill: Spill = .{ .io = io, .dir = try tmp.dir.realPathFileAlloc(
        io,
        ".",
        arena,
    ), .run = 1, .secrets = &known };
    // The parts keep a whole token out of the source.
    const path = (try spill.write(arena, "tool", "a ghp" ++ "_ab12ab12ab12ab12ab12 b hunter2" ++
        "xyz c")).?;
    try testing.expectEqualStrings(
        "a [secret: github_token] b [secret: my_key] c",
        try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256)),
    );
}

test "harness spill: a spill file is open to its owner only (0600)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", arena);
    var spill: Spill = .{ .io = io, .dir = dir, .run = 1 };
    const paths = [_][]const u8{
        (try spill.write(arena, "tool", "text")).?,
        (try spill.write_call(arena, "c1_3", "text")).?,
    };
    for (paths) |path| {
        const stat = try Io.Dir.cwd().statFile(io, path, .{});
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
}

test "harness spill: a root open to others is refused: nothing spills" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const temp = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const root = try std.fs.path.join(arena, &.{ temp, ROOT_FOLDER });
    try tmp.dir.createDir(io, ROOT_FOLDER, .fromMode(0o755));
    const root_z = try arena.dupeSentinel(u8, root, 0);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(root_z, 0o755));
    try testing.expectEqualStrings("", try root_of(arena, io, temp));
}
