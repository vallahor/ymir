//! Spill files: the whole text of a tool result that was cut. They live in one folder per
//! harness and go after SPILL_DAYS days.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;

/// Days a spill file is kept.
pub const SPILL_DAYS: u32 = 7;
/// The most folder entries one cleanup looks at.
const ENTRIES_MAX: u32 = 10_000;

pub const Spill = struct {
    io: Io,
    dir: []const u8,
    /// A number in the file names that keeps runs apart.
    run: u64,
    number: std.atomic.Value(u64) = .init(0),

    /// Writes `bytes` to a new spill file named for `kind`. The path is in `arena`; null when
    /// the harness has no spill folder or the file could not be written (the cut then names
    /// no file).
    pub fn write(spill: *Spill, arena: std.mem.Allocator, kind: []const u8, bytes: []const u8) error{OutOfMemory}!?[]const u8 {
        assert(kind.len > 0);
        if (spill.dir.len == 0) return null;
        const number = spill.number.fetchAdd(1, .monotonic) + 1;
        const path = try std.fmt.allocPrint(arena, "{s}{c}{s}-{d}-{d}.log", .{ spill.dir, std.fs.path.sep, kind, spill.run, number });
        Io.Dir.cwd().createDirPath(spill.io, spill.dir) catch |err| return lost(path, err);
        Io.Dir.cwd().writeFile(spill.io, .{ .sub_path = path, .data = bytes }) catch |err| return lost(path, err);
        return path;
    }

    const WriteError = Io.Dir.CreateDirPathError || Io.Dir.WriteFileError;

    fn lost(path: []const u8, err: WriteError) ?[]const u8 {
        std.log.debug("spill: {s}: {t}", .{ path, err });
        return null;
    }
};

/// Removes the files in `dir` last changed more than SPILL_DAYS before `now`. Gives the count
/// removed; a folder that does not exist has none.
pub fn remove_old(io: Io, dir: []const u8, now: Io.Timestamp) u32 {
    var folder = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return 0;
    defer folder.close(io);
    const keep_ns: i96 = @as(i96, SPILL_DAYS) * std.time.ns_per_day;
    var entries = folder.iterate();
    var removed: u32 = 0;
    var seen: u32 = 0;
    while (seen < ENTRIES_MAX) : (seen += 1) {
        const entry = (entries.next(io) catch break) orelse break;
        if (entry.kind != .file) continue;
        const stat = folder.statFile(io, entry.name, .{}) catch continue;
        if (now.nanoseconds - stat.mtime.nanoseconds <= keep_ns) continue;
        folder.deleteFile(io, entry.name) catch continue;
        removed += 1;
    }
    return removed;
}

const testing = std.testing;

test "harness spill: a file is written and goes after SPILL_DAYS" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);
    const dir = try std.fs.path.join(arena, &.{ base, "spill" });
    var spill: Spill = .{ .io = io, .dir = dir, .run = 7 };
    const path = (try spill.write(arena, "tool", "whole text")).?;
    try testing.expect(std.mem.endsWith(u8, path, "tool-7-1.log"));
    const now = Io.Timestamp.now(io, .real);
    // Six days on: kept.
    try testing.expectEqual(@as(u32, 0), remove_old(io, dir, .{ .nanoseconds = now.nanoseconds + 6 * std.time.ns_per_day }));
    try testing.expectEqualStrings("whole text", try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(64)));
    // Eight days on: removed.
    try testing.expectEqual(@as(u32, 1), remove_old(io, dir, .{ .nanoseconds = now.nanoseconds + 8 * std.time.ns_per_day }));
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
    try testing.expectEqual(@as(u32, 0), remove_old(io, "/no/such/ymir/folder", now));
}
