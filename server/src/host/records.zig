//! The host's process records and the project roots of the schedulers it opened.
const std = @import("std");
pub const groups = @import("../process/group_records.zig");
const SUBAGENT_ROOTS = "subagent_roots";

const ReadRootsError = std.Io.Dir.OpenError || std.Io.Dir.ReadFileAllocError;

/// The roots of the schedulers the last host opened. Null: no crash record.
pub fn read_subagent_roots(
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
    return folder.readFileAlloc(io, SUBAGENT_ROOTS, gpa, .limited(limit)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => |other| return other,
    };
}

const WriteRootsError = std.Io.Dir.OpenError || std.Io.Dir.CreateFileAtomicError ||
    std.Io.Writer.Error || std.Io.File.Atomic.ReplaceError;

/// Replace the record in one operation. A crash cannot leave part of a path.
pub fn write_subagent_roots(
    io: std.Io,
    dir: []const u8,
    roots: []const []const u8,
) WriteRootsError!void {
    if (dir.len == 0) return;
    var folder = try std.Io.Dir.cwd().openDir(io, dir, .{});
    defer folder.close(io);
    var atomic = try folder.createFileAtomic(io, SUBAGENT_ROOTS, .{ .replace = true });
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
    folder.deleteFile(io, SUBAGENT_ROOTS) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("host: cannot remove subagent roots: {t}", .{err}),
    };
    groups.sweep(io, dir);
}

/// One bounded scan per job. Only the host thread writes pending or owns the thread handle.
pub const Reaper = struct {
    busy: std.atomic.Value(bool) = .init(false),
    pending: bool = false,
    thread: ?std.Thread = null,

    pub fn soon(r: *Reaper, io: std.Io, dir: []const u8) void {
        if (dir.len == 0) return;
        r.pending = true;
        r.schedule(io, dir);
    }

    /// Called between host dispatches, including the periodic idle check.
    pub fn schedule(r: *Reaper, io: std.Io, dir: []const u8) void {
        if (!r.pending or r.busy.load(.acquire)) return;
        r.join();
        r.busy.store(true, .release);
        r.thread = std.Thread.spawn(.{}, run, .{ r, io, dir }) catch |err| {
            r.busy.store(false, .release);
            std.log.warn("host: cannot start the orphan sweep: {t}", .{err});
            return;
        };
        r.pending = false;
    }

    pub fn join(r: *Reaper) void {
        if (r.thread) |thread| thread.join();
        r.thread = null;
    }

    fn run(r: *Reaper, io: std.Io, dir: []const u8) void {
        defer r.busy.store(false, .release);
        groups.sweep(io, dir);
    }
};

test "host records: a pending reap starts a separate scan" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const dir = path[0..try tmp.dir.realPath(io, &path)];
    var r: Reaper = .{};
    defer r.join();
    // Model a pass that has not returned yet. Reap requests cannot start another thread.
    r.busy.store(true, .release);
    r.soon(io, dir);
    r.soon(io, dir);
    try testing.expect(r.thread == null);
    try testing.expect(r.pending);
    r.busy.store(false, .release);
    r.schedule(io, dir);
    try testing.expect(r.thread != null);
    try testing.expect(!r.pending);
    r.join();
    try testing.expect(!r.busy.load(.acquire));
    r.schedule(io, dir);
    try testing.expect(r.thread == null);
}
