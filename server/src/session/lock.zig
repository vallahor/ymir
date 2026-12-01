//! The session writer lock: one writer per session.db at a time, held on the file
//! "<resolved path>.writer-lock" next to it. Every runner kind takes it before it reads
//! `MAX(seq)` or writes the file, so a second writer never takes a seq that another one owns.
//!
//! - Unix: `flock(LOCK_EX | LOCK_NB)` on a regular file of the user (mode 0600, one link, no
//!   group or other bits), opened without following links.
//! - Windows: `LockFileEx` on byte 0 of the file, opened without following reparse points.
//!
//! The lock file holds the holder's pid: 24 bytes at offset 0, "\n", the pid padded with
//! spaces, "\n" (blank: no holder). Byte 0 is never data, because Windows locks it; a reader
//! reads from offset 1. Never delete a lock file: another writer may hold its inode already.
//!
//! `WriterLock.acquire_file` takes the same kind of lock on a named file: the host takes
//! "<state>/run/host/server.lock" with it, so one host at a time serves a state folder.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const paths = @import("../platform/paths.zig");

pub const HOLDER_BYTES: u32 = 24;
pub const LOCK_SUFFIX = ".writer-lock";

pub const AcquireError = error{
    /// Another holder has the lock, or the lock file is not safe to use (a link, another
    /// owner, open bits): unsafe counts as busy, never as permission to write history.
    Busy,
    OutOfMemory,
};

const is_windows = builtin.os.tag == .windows;

pub const WriterLock = struct {
    handle: Handle,

    const Handle = if (is_windows) std.os.windows.HANDLE else std.c.fd_t;

    /// Takes the writer lock of the database at `db_path` without waiting.
    pub fn acquire(
        gpa: std.mem.Allocator,
        io: std.Io,
        db_path: []const u8,
    ) AcquireError!WriterLock {
        const name = try lock_name(gpa, io, db_path);
        defer gpa.free(name);
        return acquire_name(gpa, name);
    }

    /// Takes the lock file at `lock_path` itself (no suffix, no link resolution) without
    /// waiting: a lock that guards something other than a database, such as the host's
    /// state folder.
    pub fn acquire_file(gpa: std.mem.Allocator, lock_path: []const u8) AcquireError!WriterLock {
        if (lock_path.len == 0 or std.mem.findScalar(u8, lock_path, 0) != null) return error.Busy;
        const name = try gpa.dupeSentinel(u8, lock_path, 0);
        defer gpa.free(name);
        return acquire_name(gpa, name);
    }

    fn acquire_name(gpa: std.mem.Allocator, name: [:0]const u8) AcquireError!WriterLock {
        const handle = if (is_windows)
            try windows_part.acquire(gpa, name)
        else
            try posix_part.acquire(name);
        var lock: WriterLock = .{ .handle = handle };
        lock.write_holder(current_pid());
        return lock;
    }

    /// Writes "no holder" and releases the lock.
    pub fn release(lock: *WriterLock) void {
        lock.write_holder(0);
        if (is_windows) windows_part.release(lock.handle) else posix_part.release(lock.handle);
        lock.* = undefined;
    }

    fn write_holder(lock: WriterLock, pid: u32) void {
        const record = holder_record(pid);
        // Best effort: the record only tells who holds the lock.
        if (is_windows) windows_part.write_at_zero(
            lock.handle,
            &record,
        ) else posix_part.write_at_zero(lock.handle, &record);
    }
};

/// True when another holder has the lock of `db_path` (or its lock file is unsafe).
pub fn busy(gpa: std.mem.Allocator, io: std.Io, db_path: []const u8) error{OutOfMemory}!bool {
    var lock = WriterLock.acquire(gpa, io, db_path) catch |err| switch (err) {
        error.Busy => return true,
        error.OutOfMemory => return error.OutOfMemory,
    };
    lock.release();
    return false;
}

/// Non-creating lock probe: true only when the lock file exists and another holder owns it
/// (or the existing lock file is unsafe). Missing folders or missing lock files report false
/// without creating a lock file.
pub fn probe_busy(gpa: std.mem.Allocator, io: std.Io, db_path: []const u8) error{OutOfMemory}!bool {
    const name = lock_name(gpa, io, db_path) catch |err| switch (err) {
        error.Busy => return false,
        error.OutOfMemory => return error.OutOfMemory,
    };
    defer gpa.free(name);
    std.Io.Dir.cwd().access(io, name, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => {},
    };
    var lock = WriterLock.acquire_name(gpa, name) catch |err| switch (err) {
        error.Busy => return true,
        error.OutOfMemory => return error.OutOfMemory,
    };
    lock.release();
    return false;
}

/// The pid that the holder of `db_path`'s lock wrote; 0 when not known.
pub fn holder(gpa: std.mem.Allocator, io: std.Io, db_path: []const u8) u32 {
    const name = lock_name(gpa, io, db_path) catch return 0;
    defer gpa.free(name);
    return holder_of_name(gpa, name);
}

/// The pid that the holder of the lock file at `lock_path` wrote; 0 when not known.
pub fn file_holder(gpa: std.mem.Allocator, lock_path: []const u8) u32 {
    const name = gpa.dupeSentinel(u8, lock_path, 0) catch return 0;
    defer gpa.free(name);
    return holder_of_name(gpa, name);
}

fn holder_of_name(gpa: std.mem.Allocator, name: [:0]const u8) u32 {
    var buffer: [HOLDER_BYTES - 1]u8 = undefined;
    const count = if (is_windows)
        windows_part.read_holder(gpa, name, &buffer)
    else
        posix_part.read_holder(name, &buffer);
    assert(count <= buffer.len);
    const text = std.mem.trim(u8, buffer[0..count], " \n\r\t");
    return std.fmt.parseInt(u32, text, 10) catch 0;
}

/// "\n", the pid padded with spaces, "\n"; pid 0 leaves the middle blank.
pub fn holder_record(pid: u32) [HOLDER_BYTES]u8 {
    comptime assert(HOLDER_BYTES >= 10 + 2);
    var record: [HOLDER_BYTES]u8 = @splat(' ');
    record[0] = '\n';
    record[HOLDER_BYTES - 1] = '\n';
    if (pid > 0) _ = std.mem.print(record[1 .. HOLDER_BYTES - 1], "{d}", .{pid}) catch unreachable;
    assert(record[0] == '\n');
    assert(record[HOLDER_BYTES - 1] == '\n');
    return record;
}

/// "<resolved path>.writer-lock", with links resolved; a missing file resolves through its
/// folder. Owned by the caller, zero-terminated.
fn lock_name(
    gpa: std.mem.Allocator,
    io: std.Io,
    db_path: []const u8,
) error{ OutOfMemory, Busy }![:0]u8 {
    if (db_path.len == 0 or std.mem.findScalar(u8, db_path, 0) != null) return error.Busy;
    const resolved = paths.real_path(gpa, io, db_path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => resolved_through_parent(gpa, io, db_path) catch |parent_err| switch (parent_err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.Busy,
        },
    };
    defer gpa.free(resolved);
    return std.mem.concatWithSentinel(gpa, u8, &.{ resolved, LOCK_SUFFIX }, 0);
}

fn resolved_through_parent(gpa: std.mem.Allocator, io: std.Io, db_path: []const u8) ![]u8 {
    const os = paths.Os.native;
    const folder = paths.parent(os, db_path) orelse return error.BadName;
    const base = db_path[folder.len..];
    const name = std.mem.trimStart(u8, base, if (os == .windows) "\\/" else "/");
    if (name.len == 0) return error.BadName;
    const real_folder = try paths.real_path(gpa, io, folder);
    defer gpa.free(real_folder);
    return paths.join(gpa, os, &.{ real_folder, name });
}

fn current_pid() u32 {
    if (is_windows) return windows_part.GetCurrentProcessId();
    const pid = std.c.getpid();
    assert(pid > 0);
    return @intCast(pid);
}

const posix_part = struct {
    const c = std.c;
    const LOCK_EX: c_int = 2;
    const LOCK_NB: c_int = 4;
    const LOCK_UN: c_int = 8;
    const UNLOCK_TRIES_MAX: u32 = 1000;

    fn acquire(name: [:0]const u8) AcquireError!c.fd_t {
        const flags: c.O = .{
            .ACCMODE = .RDWR,
            .CREAT = true,
            .CLOEXEC = true,
            .NOFOLLOW = true,
            .NONBLOCK = true,
        };
        const fd = c.open(name.ptr, flags, @as(c.mode_t, 0o600));
        if (fd < 0) return error.Busy;
        errdefer _ = c.close(fd);
        const opened = fd_id(fd) orelse return error.Busy;
        if (opened.mode & c.S.IFMT != c.S.IFREG) return error.Busy;
        if (opened.uid != c.geteuid()) return error.Busy;
        if (opened.nlink != 1) return error.Busy;
        if (opened.mode & 0o077 != 0) return error.Busy;
        if (c.flock(fd, LOCK_EX | LOCK_NB) != 0) return error.Busy;
        // The name must still lead to the locked file (no swap between open and flock).
        const entry = name_id(name) orelse {
            _ = c.flock(fd, LOCK_UN);
            return error.Busy;
        };
        if (entry.dev != opened.dev or entry.ino != opened.ino) {
            _ = c.flock(fd, LOCK_UN);
            return error.Busy;
        }
        return fd;
    }

    /// The fields of a file's status that the lock checks.
    const FileId = struct { mode: u32, uid: u32, nlink: u64, dev: u64, ino: u64 };
    const IS_LINUX = @import("builtin").os.tag == .linux;

    /// Linux C libraries expose `statx`; the other systems `fstat` and `fstatat`.
    fn statx_id(dirfd: c.fd_t, name: [*:0]const u8, flags: u32) ?FileId {
        const linux = std.os.linux;
        var status: linux.Statx = undefined;
        const mask: linux.STATX = .{
            .TYPE = true,
            .MODE = true,
            .NLINK = true,
            .UID = true,
            .INO = true,
        };
        if (c.statx(dirfd, name, flags, mask, &status) != 0) return null;
        return .{
            .mode = status.mode,
            .uid = status.uid,
            .nlink = status.nlink,
            .dev = (@as(u64, status.dev_major) << 32) | status.dev_minor,
            .ino = status.ino,
        };
    }

    fn stat_id(status: c.Stat) FileId {
        return .{
            .mode = @intCast(status.mode),
            .uid = status.uid,
            .nlink = @intCast(status.nlink),
            .dev = @bitCast(@as(i64, @intCast(status.dev))),
            .ino = @intCast(status.ino),
        };
    }

    fn fd_id(fd: c.fd_t) ?FileId {
        assert(fd >= 0);
        if (IS_LINUX) return statx_id(fd, "", std.os.linux.AT.EMPTY_PATH);
        var status: c.Stat = undefined;
        if (c.fstat(fd, &status) != 0) return null;
        return stat_id(status);
    }

    fn name_id(name: [:0]const u8) ?FileId {
        if (IS_LINUX) return statx_id(c.AT.FDCWD, name.ptr, std.os.linux.AT.SYMLINK_NOFOLLOW);
        var status: c.Stat = undefined;
        if (c.fstatat(c.AT.FDCWD, name.ptr, &status, c.AT.SYMLINK_NOFOLLOW) != 0) return null;
        return stat_id(status);
    }

    fn release(fd: c.fd_t) void {
        assert(fd >= 0);
        // A child forked before close may share this open file description: unlock first.
        var tries: u32 = 0;
        while (c.flock(fd, LOCK_UN) != 0) : (tries += 1) {
            if (std.c._errno().* != @backingInt(c.E.INTR) or tries >= UNLOCK_TRIES_MAX) {
                @panic("session writer lock: unlock failed");
            }
        }
        _ = c.close(fd);
    }

    fn write_at_zero(fd: c.fd_t, record: []const u8) void {
        assert(fd >= 0);
        assert(record.len == HOLDER_BYTES);
        _ = c.pwrite(fd, record.ptr, record.len, 0);
    }

    fn read_holder(name: [:0]const u8, buffer: []u8) usize {
        const flags: c.O = .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true };
        const fd = c.open(name.ptr, flags);
        if (fd < 0) return 0;
        defer _ = c.close(fd);
        const count = c.pread(fd, buffer.ptr, buffer.len, 1);
        if (count <= 0) return 0;
        assert(@as(usize, @intCast(count)) <= buffer.len);
        return @intCast(count);
    }
};

const windows_part = struct {
    const windows = std.os.windows;
    const HANDLE = windows.HANDLE;
    const DWORD = u32;
    const BOOL = c_int;

    // winbase.h, fileapi.h, winnt.h
    const GENERIC_READ: DWORD = 0x8000_0000;
    const GENERIC_WRITE: DWORD = 0x4000_0000;
    const FILE_SHARE_READ: DWORD = 0x1;
    const FILE_SHARE_WRITE: DWORD = 0x2;
    const OPEN_EXISTING: DWORD = 3;
    const OPEN_ALWAYS: DWORD = 4;
    const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
    const FILE_ATTRIBUTE_DIRECTORY: DWORD = 0x10;
    const FILE_ATTRIBUTE_REPARSE_POINT: DWORD = 0x400;
    const FILE_FLAG_OPEN_REPARSE_POINT: DWORD = 0x0020_0000;
    const LOCKFILE_FAIL_IMMEDIATELY: DWORD = 0x1;
    const LOCKFILE_EXCLUSIVE_LOCK: DWORD = 0x2;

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
    extern "kernel32" fn WriteFile(
        hFile: HANDLE,
        lpBuffer: [*]const u8,
        n: DWORD,
        written: ?*DWORD,
        lpOverlapped: ?*OVERLAPPED,
    ) callconv(.winapi) BOOL;
    extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;

    fn open(
        gpa: std.mem.Allocator,
        name: []const u8,
        access: DWORD,
        disposition: DWORD,
    ) error{ OutOfMemory, Busy }!HANDLE {
        const wide = std.unicode.utf8ToUtf16LeAllocZ(gpa, name) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidUtf8 => return error.Busy,
        };
        defer gpa.free(wide);
        // No security attributes: the handle is not inherited.
        const handle = CreateFileW(
            wide.ptr,
            access,
            FILE_SHARE_READ | FILE_SHARE_WRITE,
            null,
            disposition,
            FILE_ATTRIBUTE_NORMAL | FILE_FLAG_OPEN_REPARSE_POINT,
            null,
        );
        if (handle == windows.INVALID_HANDLE_VALUE) return error.Busy;
        return handle;
    }

    fn acquire(gpa: std.mem.Allocator, name: []const u8) AcquireError!HANDLE {
        const handle = try open(gpa, name, GENERIC_READ | GENERIC_WRITE, OPEN_ALWAYS);
        errdefer _ = CloseHandle(handle);
        var info: BY_HANDLE_FILE_INFORMATION = undefined;
        if (GetFileInformationByHandle(handle, &info) == 0) return error.Busy;
        if (info.dwFileAttributes & (FILE_ATTRIBUTE_DIRECTORY | FILE_ATTRIBUTE_REPARSE_POINT) != 0)
            return error.Busy;
        if (info.nNumberOfLinks != 1) return error.Busy;
        var overlapped: OVERLAPPED = .{};
        if (LockFileEx(
            handle,
            LOCKFILE_EXCLUSIVE_LOCK | LOCKFILE_FAIL_IMMEDIATELY,
            0,
            1,
            0,
            &overlapped,
        ) == 0) return error.Busy;
        return handle;
    }

    fn release(handle: HANDLE) void {
        assert(handle != windows.INVALID_HANDLE_VALUE);
        var overlapped: OVERLAPPED = .{};
        _ = UnlockFileEx(handle, 0, 1, 0, &overlapped);
        _ = CloseHandle(handle);
    }

    fn write_at_zero(handle: HANDLE, record: []const u8) void {
        assert(handle != windows.INVALID_HANDLE_VALUE);
        assert(record.len == HOLDER_BYTES);
        var overlapped: OVERLAPPED = .{};
        var written: DWORD = 0;
        _ = WriteFile(handle, record.ptr, @intCast(record.len), &written, &overlapped);
    }

    fn read_holder(gpa: std.mem.Allocator, name: []const u8, buffer: []u8) usize {
        const handle = open(gpa, name, GENERIC_READ, OPEN_EXISTING) catch return 0;
        defer _ = CloseHandle(handle);
        var overlapped: OVERLAPPED = .{ .Offset = 1 };
        var count: DWORD = 0;
        if (ReadFile(handle, buffer.ptr, @intCast(buffer.len), &count, &overlapped) == 0) return 0;
        assert(count <= buffer.len);
        return count;
    }
};

const testing = std.testing;

test "session lock: one holder, holder pid, release" {
    var dir = testing.tmpDir(.{});
    defer dir.cleanup();
    const io = testing.io;
    const folder = try dir.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(folder);
    const db_path = try paths.join(testing.allocator, paths.Os.native, &.{ folder, "session.db" });
    defer testing.allocator.free(db_path);

    try testing.expect(!try busy(testing.allocator, io, db_path));
    var lock = try WriterLock.acquire(testing.allocator, io, db_path);
    try testing.expectError(error.Busy, WriterLock.acquire(testing.allocator, io, db_path));
    try testing.expect(try busy(testing.allocator, io, db_path));
    try testing.expectEqual(current_pid(), holder(testing.allocator, io, db_path));
    lock.release();
    try testing.expectEqual(@as(u32, 0), holder(testing.allocator, io, db_path));
    try testing.expect(!try busy(testing.allocator, io, db_path));
}

test "session lock: holder record" {
    try testing.expectEqualStrings("\n1234                  \n", &holder_record(1234));
    try testing.expectEqualStrings("\n                      \n", &holder_record(0));
}
