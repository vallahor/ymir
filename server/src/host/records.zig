//! Crash records: one file per runner the host started, `<dir>/<host pid>-<group>`, made at
//! start and removed at reap. The host is crash-only: a host that ends cleanly leaves none;
//! the next host ends the process groups that a dead host left and removes their records.
//! Windows: a runner's job object ends with the host, so there are no process records.
//! `worker_roots` lists the projects whose schedulers the host opened.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const IS_POSIX = builtin.os.tag != .windows;
/// Records read at a start; the rest wait for the next start.
const RECORDS_MAX = 4096;
const WORKER_ROOTS = "worker_roots";

const ReadRootsError = std.Io.Dir.OpenError || std.Io.Dir.ReadFileAllocError;

/// The roots of the schedulers the last host opened. Null: no crash record.
pub fn read_worker_roots(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: []const u8,
    limit: usize,
) ReadRootsError!?[]u8 {
    if (dir.len == 0) return null;
    var folder = std.Io.Dir.cwd().openDir(io, dir, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => |other| return other,
    };
    defer folder.close(io);
    return folder.readFileAlloc(io, WORKER_ROOTS, gpa, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |other| return other,
    };
}

const WriteRootsError = std.Io.Dir.OpenError || std.Io.Dir.CreateFileAtomicError ||
    std.Io.Writer.Error || std.Io.File.Atomic.ReplaceError;

/// Replace the record in one operation. A crash cannot leave part of a path.
pub fn write_worker_roots(
    io: std.Io,
    dir: []const u8,
    roots: []const []const u8,
) WriteRootsError!void {
    if (dir.len == 0) return;
    var folder = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer folder.close(io);
    var atomic = try folder.createFileAtomic(io, WORKER_ROOTS, .{ .replace = true });
    defer atomic.deinit(io);
    var buffer: [4096]u8 = undefined;
    var writer = atomic.file.writer(io, &buffer);
    for (roots) |root| {
        if (std.mem.findScalar(u8, root, '\n') != null) continue;
        try writer.interface.writeAll(root);
        try writer.interface.writeByte('\n');
    }
    try writer.interface.flush();
    try atomic.replace(io);
}

/// The record path; null: it does not fit `buffer`, so that runner has no record.
fn record_name(buffer: []u8, dir: []const u8, owner: i64, group: i64) ?[:0]const u8 {
    return std.mem.printSentinel(
        buffer,
        "{s}/{d}-{d}",
        .{ dir, owner, group },
        0,
    ) catch |err| switch (err) {
        error.NoSpaceLeft => null,
    };
}

/// Removes one record; a failure leaves it for the next start and logs.
fn remove(io: std.Io, folder: std.Io.Dir, name: []const u8) void {
    folder.deleteFile(io, name) catch |err| std.log.warn(
        "host: the crash record {s} was not removed: {t}",
        .{ name, err },
    );
}

fn self_pid() i64 {
    return if (IS_POSIX) c.getpid() else 0;
}

fn alive(pid: i64) bool {
    if (!IS_POSIX or pid <= 0) return false;
    if (c.kill(@intCast(pid), @fromBackingInt(@intCast(0))) == 0) return true;
    return std.posix.errno(-1) == .PERM;
}

/// Makes the folder and ends what a dead host left: each record whose owner is gone has its
/// group killed and its file removed.
pub fn start(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) void {
    _ = gpa;
    if (dir.len == 0) return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch |err| {
        std.log.warn("host: the crash records folder was not made: {t}", .{err});
        return;
    };
    if (!IS_POSIX) return;
    var folder = cwd.openDir(io, dir, .{ .iterate = true }) catch return;
    defer folder.close(io);
    var iterator = folder.iterate();
    var count: u32 = 0;
    while (count < RECORDS_MAX) : (count += 1) {
        const entry = (iterator.next(io) catch return) orelse return;
        const dash = std.mem.findScalar(u8, entry.name, '-') orelse continue;
        const owner = std.fmt.parseInt(i64, entry.name[0..dash], 10) catch continue;
        const group = std.fmt.parseInt(i64, entry.name[dash + 1 ..], 10) catch continue;
        if (owner == self_pid() or alive(owner)) continue;
        if (group > 1) _ = c.kill(@intCast(-group), c.SIG.KILL);
        remove(io, folder, entry.name);
    }
}

/// A runner started in its own session: its group is its pid.
pub fn add(io: std.Io, dir: []const u8, pid: i64) void {
    _ = io;
    if (!IS_POSIX or dir.len == 0 or pid <= 0) return;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = record_name(&buffer, dir, self_pid(), pid) orelse return;
    const fd = c.open(
        path,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
        @as(c.mode_t, 0o600),
    );
    if (fd >= 0) _ = c.close(fd);
}

/// The runner was reaped: its record goes.
pub fn drop(io: std.Io, dir: []const u8, pid: i64) void {
    _ = io;
    if (!IS_POSIX or dir.len == 0 or pid <= 0) return;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const path = record_name(&buffer, dir, self_pid(), pid) orelse return;
    _ = c.unlink(path);
}

/// A clean end: every runner was reaped, so records of this host that are left go.
pub fn finish(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) void {
    _ = gpa;
    if (dir.len == 0) return;
    var folder = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer folder.close(io);
    folder.deleteFile(io, WORKER_ROOTS) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("host: the worker roots record was not removed: {t}", .{err}),
    };
    if (!IS_POSIX) return;
    var prefix_buffer: [24]u8 = undefined;
    const prefix = std.mem.print(&prefix_buffer, "{d}-", .{self_pid()}) catch return;
    var iterator = folder.iterate();
    var count: u32 = 0;
    while (count < RECORDS_MAX) : (count += 1) {
        const entry = (iterator.next(io) catch return) orelse return;
        if (std.mem.startsWith(u8, entry.name, prefix)) remove(io, folder, entry.name);
    }
}
