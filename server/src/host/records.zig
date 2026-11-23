//! Crash records: one file per runner the host started, `<dir>/<host pid>-<group>`, made at
//! start and removed at reap. The host is crash-only: a host that ends cleanly leaves none;
//! the next host ends the process groups that a dead host left and removes their records.
//! Windows: a runner's job object ends with the host, so there are no records.

const std = @import("std");
const builtin = @import("builtin");
const c = std.c;

const IS_POSIX = builtin.os.tag != .windows;
/// Records read at a start; the rest wait for the next start.
const RECORDS_MAX = 4096;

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
    if (!IS_POSIX or dir.len == 0) return;
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(io, dir) catch return;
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
    if (!IS_POSIX or dir.len == 0) return;
    var folder = std.Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer folder.close(io);
    var prefix_buffer: [24]u8 = undefined;
    const prefix = std.mem.print(&prefix_buffer, "{d}-", .{self_pid()}) catch return;
    var iterator = folder.iterate();
    var count: u32 = 0;
    while (count < RECORDS_MAX) : (count += 1) {
        const entry = (iterator.next(io) catch return) orelse return;
        if (std.mem.startsWith(u8, entry.name, prefix)) remove(io, folder, entry.name);
    }
}
