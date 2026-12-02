//! ymir's env file (`~/.ymir/env`, or `YMIR_ENV_FILE`): one `KEY=value` per line, read by the
//! user only. It holds
//! the provider keys and the login tokens, in the format the reference reads and writes: a
//! write takes `<env>.lock`, reads the file again, changes only its own keys, then writes the
//! header and the keys in order to a temporary file and renames it over the file. A change
//! that another process made meanwhile stays.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const FileLock = @import("../platform/file_lock.zig");
const secret_mask = @import("../agent/secret_mask.zig");

/// The first line of a written file.
pub const HEADER = "# ymir's provider keys and login tokens (Settings → Providers). " ++
    "Shell variables win over these.\n";
/// The most bytes of the file that are read; a larger file gives no values.
pub const FILE_BYTES_MAX: u32 = 64 << 10;
/// The most keys of the file.
pub const KEYS_MAX: u32 = 1024;
/// The longest wait for `<env>.lock`.
pub const LOCK_TIMEOUT_MS: u32 = 5000;
/// The most changes of one write.
pub const CHANGES_MAX: u32 = 16;

/// The file's values: owned by the arena that read them.
pub const Values = std.array_hash_map.String([]const u8);

/// One key to write; a null or empty value removes the key.
pub const Change = struct { name: []const u8, value: ?[]const u8 };

pub const WriteError = error{ OutOfMemory, LockTimeout, LockUnavailable, FileSystem };

/// The variable that names the env file instead of `~/.ymir/env`.
pub const PATH_ENV = "YMIR_ENV_FILE";

/// The env file's path, found as the reference finds it (a0301b53d src/agent/envfile.odin:23):
/// `explicit` (the value of `PATH_ENV`) when it is not empty, else `<home>/.ymir/env`,
/// whatever the state folder is.
pub fn file_path(
    arena: std.mem.Allocator,
    explicit: ?[]const u8,
    home: ?[]const u8,
) error{OutOfMemory}![]const u8 {
    if (explicit) |value| {
        if (value.len > 0) return arena.dupe(u8, value);
    }
    return arena.print("{s}/.ymir/env", .{home orelse ""});
}

/// The values of the file text: `KEY=value` lines, `export ` and quotes allowed, `#` starts a
/// comment line. A later line of a key wins; an empty value is no value.
pub fn parse(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Values {
    var values: Values = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const entry = secret_mask.env_entry(line) orelse continue;
        const value = std.mem.trimEnd(u8, entry.value, " \t\r");
        try put(arena, &values, entry.name, value);
    }
    return values;
}

/// Puts or (an empty value) removes `name`; the values' count stays under `KEYS_MAX`.
fn put(
    arena: std.mem.Allocator,
    values: *Values,
    name: []const u8,
    value: []const u8,
) error{OutOfMemory}!void {
    if (value.len == 0) {
        _ = values.orderedRemove(name);
        return;
    }
    if (values.count() >= KEYS_MAX and values.get(name) == null) return;
    try values.put(arena, name, value);
}

/// The values of the file at `path`; a file that does not read gives none.
pub fn load(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{OutOfMemory}!Values {
    const limit: std.Io.Limit = .limited(FILE_BYTES_MAX);
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, limit) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => "",
    };
    return parse(arena, text);
}

/// The file's text: the header, then the keys in byte order.
pub fn render(scratch: std.mem.Allocator, values: *const Values) error{OutOfMemory}![]const u8 {
    const names = try scratch.dupe([]const u8, values.keys());
    std.mem.sortUnstable([]const u8, names, {}, less_than);
    var out: std.Io.Writer.Allocating = .init(scratch);
    const w = &out.writer;
    w.writeAll(HEADER) catch return error.OutOfMemory;
    for (names) |name| {
        w.print("{s}={s}\n", .{ name, values.get(name).? }) catch return error.OutOfMemory;
    }
    return out.written();
}

fn less_than(_: void, left: []const u8, right: []const u8) bool {
    return std.mem.lessThan(u8, left, right);
}

/// The path of the env lock: `<env>.lock`.
pub fn lock_path(scratch: std.mem.Allocator, path: []const u8) error{OutOfMemory}![]const u8 {
    return std.mem.concat(scratch, u8, &.{ path, ".lock" });
}

/// Takes `<env>.lock` (5 s at most).
pub fn lock(
    scratch: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
) error{ OutOfMemory, LockTimeout, LockUnavailable }!FileLock {
    return FileLock.acquire(io, try lock_path(scratch, path), LOCK_TIMEOUT_MS) catch |err|
        switch (err) {
            error.Timeout => error.LockTimeout,
            error.Unavailable => error.LockUnavailable,
        };
}

/// Writes `changes` under `<env>.lock`; the file's other keys stay as the file has them now.
/// Returns the values written (in `scratch`).
pub fn write(
    scratch: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    changes: []const Change,
) WriteError!Values {
    if (std.fs.path.dirname(path)) |folder| {
        std.Io.Dir.cwd().createDirPath(io, folder) catch return error.FileSystem;
    }
    var held = try lock(scratch, io, path);
    defer held.release(io);
    return write_locked(scratch, io, path, changes);
}

/// `write` for a caller that holds `<env>.lock`.
pub fn write_locked(
    scratch: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    changes: []const Change,
) WriteError!Values {
    assert(changes.len <= CHANGES_MAX);
    var values = try load(scratch, io, path);
    for (changes) |change| {
        assert(change.name.len > 0);
        try put(scratch, &values, change.name, std.mem.trim(u8, change.value orelse "", " \t"));
    }
    const text = try render(scratch, &values);
    const folder = std.fs.path.dirname(path) orelse ".";
    const now = std.Io.Timestamp.now(io, .real).nanoseconds;
    const temporary = try std.mem.concat(scratch, u8, &.{
        folder,
        try scratch.print("/.ymir-env-{d}-{d}.tmp", .{ process_id(), now }),
    });
    const cwd = std.Io.Dir.cwd();
    const file = cwd.createFile(io, temporary, .{
        .exclusive = true,
        .permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600),
    }) catch return error.FileSystem;
    defer cwd.deleteFile(io, temporary) catch {};
    {
        defer file.close(io);
        file.writeStreamingAll(io, text) catch return error.FileSystem;
    }
    cwd.rename(temporary, cwd, path, io) catch return error.FileSystem;
    return values;
}

fn process_id() u32 {
    if (builtin.os.tag == .windows) return std.os.windows.GetCurrentProcessId();
    return @intCast(std.c.getpid());
}

const testing = std.testing;

fn temp_path(arena: std.mem.Allocator, tmp: *testing.TmpDir, name: []const u8) ![]const u8 {
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return std.fs.path.join(arena, &.{ base, name });
}

test "env file: parse reads export, quotes and comments; a later line wins; empty is none" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const values = try parse(
        arena_state.allocator(),
        "# note\nexport A=\"1\"\nB = '2'\nC=3\nC=4\nD=\nnot a line\n",
    );
    try testing.expectEqualStrings("1", values.get("A").?);
    try testing.expectEqualStrings("2", values.get("B").?);
    try testing.expectEqualStrings("4", values.get("C").?);
    try testing.expect(values.get("D") == null);
    try testing.expectEqual(3, values.count());
}

test "env file: a write keeps the other process's keys, sorts them and drops comments" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const path = try temp_path(arena, &tmp, "env");
    try tmp.dir.writeFile(io, .{ .sub_path = "env", .data = "# mine\nZ_KEY=z\nOLD=o\n" });
    _ = try write(arena, io, path, &.{
        .{ .name = "A_KEY", .value = " a " },
        .{ .name = "OLD", .value = null },
    });
    var buffer: [512]u8 = undefined;
    const written = try tmp.dir.readFile(io, "env", &buffer);
    try testing.expectEqualStrings(HEADER ++ "A_KEY=a\nZ_KEY=z\n", written);
    // No temporary file stays; the lock file does.
    var walker = tmp.dir.iterate();
    for (0..2) |_| {
        const entry = (try walker.next(io)) orelse return error.MissingFile;
        try testing.expect(!std.mem.startsWith(u8, entry.name, ".ymir-env-"));
    }
    try testing.expectEqual(null, try walker.next(io));
    if (builtin.os.tag != .windows) {
        const stat = try tmp.dir.statFile(io, "env", .{});
        try testing.expectEqual(0o600, stat.permissions.toMode() & 0o777);
    }
}

// reference: src/agent/envfile.odin:23 (a0301b53d): YMIR_ENV_FILE when set, else
// HOME/.ymir/env; an empty YMIR_ENV_FILE counts as unset there too.
test "env file: the path is YMIR_ENV_FILE, else HOME/.ymir/env" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("/x/my.env", try file_path(arena, "/x/my.env", "/home/u"));
    try testing.expectEqualStrings("/home/u/.ymir/env", try file_path(arena, null, "/home/u"));
    try testing.expectEqualStrings("/home/u/.ymir/env", try file_path(arena, "", "/home/u"));
}
