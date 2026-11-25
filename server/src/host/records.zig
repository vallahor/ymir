//! The host's process records and the project roots of the schedulers it opened.
const std = @import("std");
pub const groups = @import("../process/group_records.zig");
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

/// Ensure runners have a records directory before they start. PID-only legacy records
/// do not establish identity and are never used to signal a process.
pub fn start(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) void {
    _ = gpa;
    if (dir.len == 0) return;
    std.Io.Dir.cwd().createDirPath(io, dir) catch |err| {
        std.log.warn("host: cannot make the records folder: {t}", .{err});
        return;
    };
    groups.sweep(io, dir);
}

pub fn finish(gpa: std.mem.Allocator, io: std.Io, dir: []const u8) void {
    _ = gpa;
    if (dir.len == 0) return;
    var folder = std.Io.Dir.cwd().openDir(io, dir, .{}) catch return;
    defer folder.close(io);
    folder.deleteFile(io, WORKER_ROOTS) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("host: cannot remove worker roots: {t}", .{err}),
    };
    groups.sweep(io, dir);
}

/// At most one scan runs. A reap during a scan requests another pass. Only the host
/// thread calls `soon` and `join`; the state and the immutable arguments cross threads.
pub const Reaper = struct {
    const State = enum(u8) { idle, busy, again };
    state: std.atomic.Value(State) = .init(.idle),
    thread: ?std.Thread = null,

    pub fn soon(r: *Reaper, io: std.Io, dir: []const u8) void {
        if (dir.len == 0) return;
        if (r.state.swap(.again, .acq_rel) != .idle) return;
        r.join();
        r.thread = std.Thread.spawn(.{}, run, .{ r, io, dir }) catch |err| {
            r.state.store(.idle, .release);
            std.log.warn("host: cannot start the orphan sweep: {t}", .{err});
            return;
        };
    }

    pub fn join(r: *Reaper) void {
        if (r.thread) |thread| thread.join();
        r.thread = null;
    }

    fn run(r: *Reaper, io: std.Io, dir: []const u8) void {
        while (true) {
            r.state.store(.busy, .release);
            groups.sweep(io, dir);
            if (r.state.cmpxchgStrong(.busy, .idle, .acq_rel, .acquire) == null) return;
        }
    }
};
