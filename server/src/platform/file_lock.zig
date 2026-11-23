//! A lock on a named file that the reference takes too, so that both never race on the
//! shared state folder: a write lock on the whole file (`fcntl(F_SETLK)` on POSIX,
//! `LockFileEx` on Windows) on a file opened for the user only, tried every 10 ms until the
//! timeout. A POSIX record lock belongs to the process, so a table of the held paths also
//! keeps the other threads of this process out.

const FileLock = @This();

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;

file: std.Io.File,
/// The slot of the path in the table of held paths.
slot: u32,

pub const Error = error{
    /// Another process or thread held the lock until the timeout.
    Timeout,
    /// The lock file does not open, or the lock call fails for another reason.
    Unavailable,
};

/// The wait between two tries.
pub const RETRY_MS: u32 = 10;
/// The most paths that the threads of this process hold at one time.
pub const HELD_MAX: u32 = 32;

const is_windows = builtin.os.tag == .windows;

/// The hashes of the held paths; 0: a free slot. Only under `held_mutex`.
var held: [HELD_MAX]u64 = @splat(0);
var held_mutex: std.Io.Mutex = .init;

/// Takes the lock of `path`, waits at most `timeout_ms`.
pub fn acquire(io: std.Io, path: []const u8, timeout_ms: u32) Error!FileLock {
    assert(path.len > 0);
    const key = key_of(path);
    const start = std.Io.Timestamp.now(io, .awake);
    // Each pass is one try; the timeout bounds the loop.
    while (true) {
        if (claim(io, key)) |slot| {
            if (open_locked(io, path)) |file| {
                return .{ .file = file, .slot = slot };
            } else |err| {
                free(io, slot);
                switch (err) {
                    error.Busy => {},
                    error.Unavailable => return error.Unavailable,
                }
            }
        }
        const waited = start.untilNow(io, .awake).toMilliseconds();
        if (waited >= timeout_ms) return error.Timeout;
        io.sleep(.fromMilliseconds(RETRY_MS), .awake) catch return error.Timeout;
    }
}

/// Releases the lock: closing the file ends the record lock.
pub fn release(lock: *FileLock, io: std.Io) void {
    if (is_windows) lock.file.unlock(io);
    lock.file.close(io);
    free(io, lock.slot);
    lock.* = undefined;
}

fn key_of(path: []const u8) u64 {
    const hash = std.hash.Wyhash.hash(0, path);
    return if (hash == 0) 1 else hash;
}

/// A free slot for `key`; null when a thread of this process holds the path (or the table is
/// full: the caller tries again).
fn claim(io: std.Io, key: u64) ?u32 {
    assert(key != 0);
    held_mutex.lockUncancelable(io);
    defer held_mutex.unlock(io);
    var free_slot: ?u32 = null;
    for (&held, 0..) |entry, index| {
        if (entry == key) return null;
        if (entry == 0 and free_slot == null) free_slot = @intCast(index);
    }
    const slot = free_slot orelse return null;
    held[slot] = key;
    return slot;
}

fn free(io: std.Io, slot: u32) void {
    assert(slot < HELD_MAX);
    held_mutex.lockUncancelable(io);
    defer held_mutex.unlock(io);
    assert(held[slot] != 0);
    held[slot] = 0;
}

fn open_locked(io: std.Io, path: []const u8) error{ Busy, Unavailable }!std.Io.File {
    const file = std.Io.Dir.cwd().createFile(io, path, .{
        .read = true,
        .truncate = false,
        .permissions = if (is_windows) .default_file else .fromMode(0o600),
    }) catch return error.Unavailable;
    errdefer file.close(io);
    if (is_windows) {
        const locked = file.tryLock(io, .exclusive) catch return error.Unavailable;
        if (!locked) return error.Busy;
        return file;
    }
    const c = std.c;
    var record: c.Flock = std.mem.zeroes(c.Flock);
    record.type = c.F.WRLCK;
    record.whence = std.posix.SEEK.SET;
    const result = c.fcntl(file.handle, c.F.SETLK, &record);
    if (result != 0) {
        return switch (c.errno(result)) {
            .ACCES, .AGAIN => error.Busy,
            else => error.Unavailable,
        };
    }
    return file;
}

const testing = std.testing;

test "file lock: a second taker waits for the timeout, then takes the released lock" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const base_len = try tmp.dir.realPath(io, &path_buffer);
    const path = try std.mem.print(path_buffer[base_len..], "{s}/env.lock", .{
        path_buffer[0..base_len],
    });
    var first = try acquire(io, path, 5000);
    try testing.expectError(error.Timeout, acquire(io, path, 30));
    first.release(io);
    var second = try acquire(io, path, 0);
    second.release(io);
}

test "file lock: a lock file in a missing folder is unavailable" {
    try testing.expectError(
        error.Unavailable,
        acquire(testing.io, "/nonexistent-ymir-folder/env.lock", 1000),
    );
}
