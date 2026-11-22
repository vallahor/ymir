//! A client's path held inside the project folder. The text check refuses what leaves the root
//! by its words (an absolute path, a drive letter, a `..` part); the opens then go part by part
//! from the root's handle and never follow a symbolic link, at the last part or at a folder on the
//! way. So a link (or a folder swapped for one) never takes a read out of the project.

const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const Io = std.Io;

/// How the platform reads path text: Windows takes `\` as a separator and `C:` as a drive.
pub const Platform = enum { posix, windows };

pub const NATIVE: Platform = if (builtin.os.tag == .windows) .windows else .posix;

/// The longest path and the most parts of one path.
pub const PATH_BYTES_MAX = 1024;
pub const PARTS_MAX = 128;

pub const TextError = error{ TooLong, Absolute, Drive, Parent, NulByte, TooDeep };

/// `Refused`: a part is missing, is a link or has the wrong kind, or it does not open.
pub const OpenError = TextError || error{ Refused, Canceled };

/// The parts of `path` (relative to the root; empty or `.` is the root) in `buffer`, without
/// empty and `.` parts; an error when the text could leave the root on `platform`.
pub fn parts_of(path: []const u8, platform: Platform, buffer: *[PARTS_MAX][]const u8) TextError![]const []const u8 {
    if (path.len > PATH_BYTES_MAX) return error.TooLong;
    if (std.mem.findScalar(u8, path, 0) != null) return error.NulByte;
    const separators: []const u8 = switch (platform) {
        .posix => "/",
        .windows => "/\\",
    };
    if (path.len > 0 and std.mem.findScalar(u8, separators, path[0]) != null) return error.Absolute;
    var count: u32 = 0;
    var parts = std.mem.splitAny(u8, path, separators);
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) return error.Parent;
        switch (platform) {
            .posix => {},
            // A colon names a drive (`C:`) or a stream (`a.txt:s`): never a plain part.
            .windows => if (std.mem.findScalar(u8, part, ':') != null) return error.Drive,
        }
        if (count == PARTS_MAX) return error.TooDeep;
        buffer[count] = part;
        count += 1;
    }
    return buffer[0..count];
}

/// An error when `path` could leave the root on this platform.
pub fn check_text(path: []const u8) TextError!void {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    _ = try parts_of(path, NATIVE, &buffer);
}

/// The kind of `path` under `root` with no link followed: `.directory` for the root itself.
/// A link at any part is refused.
pub fn kind_of(io: Io, root: Io.Dir, path: []const u8) OpenError!Io.File.Kind {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of(path, NATIVE, &buffer);
    if (parts.len == 0) return .directory;
    const parent = try open_folders(io, root, parts[0 .. parts.len - 1]);
    defer parent.close(io);
    const kind = try kind_no_follow(io, parent, parts[parts.len - 1]);
    if (kind == .sym_link) return error.Refused;
    return kind;
}

/// The regular file `path` under `root`, opened for reading with no link followed at any part.
/// The caller closes it.
pub fn open_file(io: Io, root: Io.Dir, path: []const u8) OpenError!Io.File {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of(path, NATIVE, &buffer);
    if (parts.len == 0) return error.Refused;
    const parent = try open_folders(io, root, parts[0 .. parts.len - 1]);
    defer parent.close(io);
    const name = parts[parts.len - 1];
    // A fifo or a device would block the open or the read: only a regular file opens.
    if (try kind_no_follow(io, parent, name) != .file) return error.Refused;
    const file = parent.openFile(io, name, .{ .follow_symlinks = false, .allow_directory = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    errdefer file.close(io);
    // The part may have changed between the stat and the open.
    const stat = file.stat(io) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    if (stat.kind != .file) return error.Refused;
    return file;
}

/// A new handle of the folder `parts` under `root`, opened part by part with no link followed.
fn open_folders(io: Io, root: Io.Dir, parts: []const []const u8) OpenError!Io.Dir {
    assert(parts.len < PARTS_MAX);
    var dir = root.openDir(io, ".", .{}) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    for (parts) |part| {
        const next = dir.openDir(io, part, .{ .follow_symlinks = false }) catch |err| {
            dir.close(io);
            return switch (err) {
                error.Canceled => error.Canceled,
                else => error.Refused,
            };
        };
        dir.close(io);
        dir = next;
        // On Windows a link opens as itself: its kind refuses it.
        const stat = dir.stat(io) catch |err| {
            dir.close(io);
            return switch (err) {
                error.Canceled => error.Canceled,
                else => error.Refused,
            };
        };
        if (stat.kind != .directory) {
            dir.close(io);
            return error.Refused;
        }
    }
    return dir;
}

/// The kind of `name` in `dir`; a link is `.sym_link`, never its target's kind.
fn kind_no_follow(io: Io, dir: Io.Dir, name: []const u8) OpenError!Io.File.Kind {
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.Canceled => return error.Canceled,
        else => return error.Refused,
    };
    return stat.kind;
}

const testing = std.testing;

test "search confine: the text check per platform: separators, drives, .. and the limits" {
    var buffer: [PARTS_MAX][]const u8 = undefined;
    const parts = try parts_of("src//./a.zig", .posix, &buffer);
    try testing.expectEqual(2, parts.len);
    try testing.expectEqualStrings("a.zig", parts[1]);
    try testing.expectEqual(0, (try parts_of("", .posix, &buffer)).len);
    try testing.expectEqual(0, (try parts_of(".", .windows, &buffer)).len);
    try testing.expectError(error.Absolute, parts_of("/etc/passwd", .posix, &buffer));
    try testing.expectError(error.Absolute, parts_of("\\x", .windows, &buffer));
    try testing.expectError(error.Absolute, parts_of("\\\\server\\share", .windows, &buffer));
    try testing.expectError(error.Parent, parts_of("src/../../x", .posix, &buffer));
    try testing.expectError(error.Parent, parts_of("src\\..\\x", .windows, &buffer));
    // On POSIX a backslash is a byte of a name, so `..\x` is one part, not a parent.
    try testing.expectEqual(1, (try parts_of("..\\x", .posix, &buffer)).len);
    try testing.expectError(error.Drive, parts_of("C:\\x", .windows, &buffer));
    try testing.expectError(error.Drive, parts_of("C:x", .windows, &buffer));
    try testing.expectError(error.Drive, parts_of("a.txt:stream", .windows, &buffer));
    try testing.expectEqual(1, (try parts_of("a:b", .posix, &buffer)).len);
    try testing.expectError(error.NulByte, parts_of("a\x00b", .posix, &buffer));
    var long: [PATH_BYTES_MAX + 1]u8 = @splat('a');
    try testing.expectError(error.TooLong, parts_of(&long, .posix, &buffer));
    var deep: [2 * PARTS_MAX + 1]u8 = @splat('/');
    for (0..PARTS_MAX + 1) |index| deep[2 * index] = 'a';
    try testing.expectError(error.TooDeep, parts_of(&deep, .posix, &buffer));
}

test "search confine: a link to a file outside and a linked folder on the way are refused" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "project/src");
    try tmp.dir.createDirPath(io, "outside");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/secret.zig", .data = "fn secret() void {}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "project/src/a.zig", .data = "fn a() void {}\n" });
    try tmp.dir.symLink(io, "../outside/secret.zig", "project/link.zig", .{});
    try tmp.dir.symLink(io, "../outside", "project/linked", .{ .is_directory = true });
    var root = try tmp.dir.openDir(io, "project", .{});
    defer root.close(io);

    const file = try open_file(io, root, "src/a.zig");
    file.close(io);
    try testing.expectEqual(Io.File.Kind.directory, try kind_of(io, root, "src"));
    try testing.expectEqual(Io.File.Kind.directory, try kind_of(io, root, ""));
    try testing.expectError(error.Refused, open_file(io, root, "link.zig"));
    try testing.expectError(error.Refused, kind_of(io, root, "link.zig"));
    try testing.expectError(error.Refused, open_file(io, root, "linked/secret.zig"));
    try testing.expectError(error.Refused, kind_of(io, root, "linked"));
    try testing.expectError(error.Refused, open_file(io, root, "src"));
    try testing.expectError(error.Refused, open_file(io, root, "gone.zig"));
    try testing.expectError(error.Parent, open_file(io, root, "../outside/secret.zig"));
}
